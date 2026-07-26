#!/usr/bin/env python3
"""
Claude Code -> Litefuse Stop-hook collector, v2.

Source: https://litefuse.ai/integrations/claude-code/litefuse_hook.py

Implements litefuse-agent-trace-spec.md v1.2 (the pi extension is the
reference implementation; this is the offline/transcript-parsing port):

  Claude Code — Turn N                  (AGENT root; trace name = root name)
  ├── plan (1 tool) #1                  (GENERATION — one per API call,
  │                                      rows merged by message.id)
  ├── tool: bash (grep) #2              (TOOL — agent_plan_step links to plan)
  ├── plan (1 tool) #3
  ├── tool (1 subagent) #4              (TOOL — Task delegation)
  │   └── subagent                      (AGENT container, parsed from the
  │       ├── plan (2 tools) #1          subagents/agent-<id>.jsonl transcript;
  │       ├── tool: read (a.ts) #2       local step numbering from #1)
  │       └── subagent response
  └── response                          (GENERATION — final text answer)

  #N is ONE chronological step counter per agent container, shared by
  generations and tools. All metadata is flat `agent_*` keys (no nested
  per-agent namespace). Lowercase observation names. No "user message"
  EVENT. Root span type is `agent`. Trace headers ride on every span.

Transport: raw OTLP/HTTP JSON to <host>/api/public/otel/v1/traces.
Zero dependencies — runs on any system python3, no venv, no SDK.

Config (LITEFUSE_* preferred, LANGFUSE_* accepted as ecosystem fallback):
  LITEFUSE_PUBLIC_KEY / LITEFUSE_SECRET_KEY          — primary target
  LITEFUSE_BASE_URL | LITEFUSE_HOST                  — default https://litefuse.cloud
  LITEFUSE_TRACING_ENVIRONMENT                       — default "production"
  LITEFUSE_EXTRA_TARGETS                             — JSON array of extra targets
  LITEFUSE_USER_ID                                   — trace user_id, falls back to $USER
  CLAUDE_CODE_LITEFUSE_DISABLED=true                 — kill switch
  CLAUDE_CODE_LITEFUSE_DEBUG=true                    — verbose log
  CLAUDE_CODE_LITEFUSE_MAX_CHARS                     — truncation, default 1000000

Fail-open: every error goes to ~/.claude/state/litefuse_hook.log and the
hook exits 0 — it never blocks Claude Code.

Delivery is durable across interruptions: a turn's spans are written to an
on-disk outbox (~/.claude/state/litefuse_outbox/) before state advances, so
killing this process mid-send (e.g. the user closing Claude Code) cannot
lose them. Every invocation drains any leftover outbox batches first; a
SessionEnd hook (registered separately, see claude-settings.json) also
drains it on exit with a longer timeout so a send interrupted by exit gets
one more chance before the process goes away. Span/trace ids are
deterministic hashes of transcript content, so re-sending an already-
delivered batch is a safe no-op, not a duplicate.
"""

import base64
import getpass
import hashlib
import json
import os
import socket
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Set, Tuple

STATE_DIR = Path.home() / ".claude" / "state"
LOG_FILE = STATE_DIR / "litefuse_hook.log"
STATE_FILE = STATE_DIR / "litefuse_state.json"
LOCK_FILE = STATE_DIR / "litefuse_state.lock"
OUTBOX_DIR = STATE_DIR / "litefuse_outbox"

DEBUG = (os.environ.get("CLAUDE_CODE_LITEFUSE_DEBUG")
         or os.environ.get("CC_LANGFUSE_DEBUG") or "").lower() == "true"

# Child (subagent) mode, spec §2.6: when another agent's collector spawned
# this Claude Code process as a subagent tool, it exports a W3C traceparent
# pointing at its subagent TOOL span. We then join that trace — each turn
# becomes a `subagent` container under that span — and emit no trace headers
# (the trace belongs to the parent process).
import re as _re
_tp = _re.match(r"^00-([0-9a-f]{32})-([0-9a-f]{16})-[0-9a-f]{2}$",
                os.environ.get("LITEFUSE_TRACEPARENT") or "")
CHILD: Optional[Dict[str, str]] = (
    {"trace_id": _tp.group(1), "parent_span_id": _tp.group(2)} if _tp else None)
MAX_CHARS = int(os.environ.get("CLAUDE_CODE_LITEFUSE_MAX_CHARS")
                or os.environ.get("CC_LANGFUSE_MAX_CHARS") or "1000000")
SEND_TIMEOUT_S = 10
MAX_SUBAGENT_DEPTH = 5
AGENT_TAG = "claude-code"
TRACE_NAME_PREFIX = "Claude Code"


def _log(level: str, message: str) -> None:
    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        with open(LOG_FILE, "a", encoding="utf-8") as f:
            f.write(f"{ts} [{level}] {message}\n")
    except Exception:
        pass


def debug(msg: str) -> None:
    if DEBUG:
        _log("DEBUG", msg)


def info(msg: str) -> None:
    _log("INFO", msg)


# ---------------- Config / targets ----------------
@dataclass
class Target:
    public_key: str
    secret_key: str
    base_url: str
    environment: str


def load_targets() -> List[Target]:
    targets: List[Target] = []
    seen: Set[str] = set()

    def add(pk: Any, sk: Any, url: Any, env: Any) -> None:
        p, s = str(pk or ""), str(sk or "")
        if not p or not s:
            return
        u = str(url or "https://litefuse.cloud").rstrip("/")
        key = f"{p}|{u}"
        if key in seen:
            return
        seen.add(key)
        targets.append(Target(p, s, u, str(env or "default")))

    e = os.environ
    pk = e.get("LITEFUSE_PUBLIC_KEY") or e.get("LANGFUSE_PUBLIC_KEY")
    sk = e.get("LITEFUSE_SECRET_KEY") or e.get("LANGFUSE_SECRET_KEY")
    host = (e.get("LITEFUSE_BASE_URL") or e.get("LITEFUSE_HOST")
            or e.get("LANGFUSE_BASE_URL") or e.get("LANGFUSE_HOST")
            or "https://litefuse.cloud")
    if pk and sk:
        add(pk, sk, host,
            e.get("LITEFUSE_TRACING_ENVIRONMENT")
            or e.get("LANGFUSE_TRACING_ENVIRONMENT") or "production")

    try:
        extra = json.loads(e.get("LITEFUSE_EXTRA_TARGETS") or "[]")
        if isinstance(extra, list):
            for t in extra:
                if isinstance(t, dict):
                    add(t.get("publicKey"), t.get("secretKey"),
                        t.get("baseUrl"), t.get("environment"))
    except Exception:
        pass
    return targets


def resolve_user_id() -> str:
    uid = os.environ.get("LITEFUSE_USER_ID") or os.environ.get("CC_LANGFUSE_USER_ID")
    if uid:
        return uid
    try:
        return getpass.getuser()
    except Exception:
        try:
            return socket.gethostname()
        except Exception:
            return "claude-code"


# ---------------- File locking + state ----------------
class FileLock:
    def __init__(self, path: Path, timeout_s: float = 2.0):
        self.path = path
        self.timeout_s = timeout_s
        self._fh = None

    def __enter__(self):
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        self._fh = open(self.path, "a+", encoding="utf-8")
        try:
            import fcntl
            deadline = time.time() + self.timeout_s
            while True:
                try:
                    fcntl.flock(self._fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.time() > deadline:
                        break
                    time.sleep(0.05)
        except Exception:
            pass
        return self

    def __exit__(self, exc_type, exc, tb):
        try:
            import fcntl
            fcntl.flock(self._fh.fileno(), fcntl.LOCK_UN)
        except Exception:
            pass
        try:
            self._fh.close()
        except Exception:
            pass


def load_state() -> Dict[str, Any]:
    try:
        if not STATE_FILE.exists():
            return {}
        return json.loads(STATE_FILE.read_text(encoding="utf-8"))
    except Exception:
        return {}


def save_state(state: Dict[str, Any]) -> None:
    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        tmp = STATE_FILE.with_suffix(".tmp")
        tmp.write_text(json.dumps(state, indent=2, sort_keys=True), encoding="utf-8")
        os.replace(tmp, STATE_FILE)
    except Exception as exc:
        debug(f"save_state failed: {exc}")


def state_key(session_id: str, transcript_path: str) -> str:
    return hashlib.sha256(f"{session_id}::{transcript_path}".encode()).hexdigest()


@dataclass
class SessionState:
    offset: int = 0
    buffer: str = ""
    turn_count: int = 0
    # User-message UUIDs already emitted as traces — dedup across firings
    # when we rewind the offset to recover a deferred (in-progress) turn.
    emitted_user_uuids: List[str] = field(default_factory=list)


def load_session_state(global_state: Dict[str, Any], key: str) -> SessionState:
    s = global_state.get(key, {})
    raw = s.get("emitted_user_uuids") or []
    return SessionState(
        offset=int(s.get("offset", 0)),
        buffer=str(s.get("buffer", "")),
        turn_count=int(s.get("turn_count", 0)),
        emitted_user_uuids=list(raw) if isinstance(raw, list) else [],
    )


def write_session_state(global_state: Dict[str, Any], key: str, ss: SessionState) -> None:
    global_state[key] = {
        "offset": ss.offset,
        "buffer": ss.buffer,
        "turn_count": ss.turn_count,
        "emitted_user_uuids": ss.emitted_user_uuids,
        "updated": datetime.now(timezone.utc).isoformat(),
    }


# ---------------- Hook payload ----------------
def read_hook_payload() -> Dict[str, Any]:
    try:
        data = sys.stdin.read()
        return json.loads(data) if data.strip() else {}
    except Exception:
        return {}


def extract_session_and_transcript(payload: Dict[str, Any]) -> Tuple[Optional[str], Optional[Path]]:
    session_id = (payload.get("sessionId") or payload.get("session_id")
                  or payload.get("session", {}).get("id"))
    transcript = (payload.get("transcriptPath") or payload.get("transcript_path")
                  or payload.get("transcript", {}).get("path"))
    transcript_path = None
    if transcript:
        try:
            transcript_path = Path(transcript).expanduser().resolve()
        except Exception:
            transcript_path = None
    return session_id, transcript_path


# ---------------- Transcript helpers ----------------
def parse_ts(s: Any) -> Optional[datetime]:
    if not isinstance(s, str) or not s:
        return None
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00"))
    except Exception:
        return None


def get_row_ts(row: Dict[str, Any]) -> Optional[datetime]:
    return parse_ts(row.get("timestamp"))


def get_content(msg: Dict[str, Any]) -> Any:
    if not isinstance(msg, dict):
        return None
    if isinstance(msg.get("message"), dict):
        return msg["message"].get("content")
    return msg.get("content")


def get_role(msg: Dict[str, Any]) -> Optional[str]:
    t = msg.get("type")
    if t in ("user", "assistant"):
        return t
    m = msg.get("message")
    if isinstance(m, dict) and m.get("role") in ("user", "assistant"):
        return m["role"]
    return None


def is_tool_result(msg: Dict[str, Any]) -> bool:
    if get_role(msg) != "user":
        return False
    content = get_content(msg)
    if isinstance(content, list):
        return any(isinstance(x, dict) and x.get("type") == "tool_result" for x in content)
    return False


def iter_tool_results(content: Any) -> List[Dict[str, Any]]:
    if isinstance(content, list):
        return [x for x in content if isinstance(x, dict) and x.get("type") == "tool_result"]
    return []


def iter_tool_uses(content: Any) -> List[Dict[str, Any]]:
    if isinstance(content, list):
        return [x for x in content if isinstance(x, dict) and x.get("type") == "tool_use"]
    return []


def extract_text(content: Any) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = [x.get("text", "") if isinstance(x, dict) and x.get("type") == "text"
                 else (x if isinstance(x, str) else "") for x in content]
        return "\n".join(p for p in parts if p)
    return ""


def get_model(msg: Dict[str, Any]) -> str:
    m = msg.get("message")
    if isinstance(m, dict):
        return m.get("model") or "claude"
    return "claude"


def get_message_id(msg: Dict[str, Any]) -> Optional[str]:
    m = msg.get("message")
    if isinstance(m, dict):
        mid = m.get("id")
        if isinstance(mid, str) and mid:
            return mid
    return None


def get_msg_field(row: Dict[str, Any], key: str, default: Any = None) -> Any:
    m = row.get("message") if isinstance(row, dict) else None
    return m.get(key, default) if isinstance(m, dict) else default


def get_usage(row: Dict[str, Any]) -> Dict[str, Any]:
    u = get_msg_field(row, "usage")
    return u if isinstance(u, dict) else {}


def usage_details_of(row: Dict[str, Any]) -> Dict[str, int]:
    """Anthropic-style usage keys per spec §5.1: input / output /
    cache_read_input_tokens / cache_creation_input_tokens. Only the four
    canonical counters — the ephemeral cache breakdown is already summed in
    cache_creation_input_tokens and would double-count."""
    u = get_usage(row)
    out: Dict[str, int] = {}
    mapping = {"input_tokens": "input", "output_tokens": "output",
               "cache_read_input_tokens": "cache_read_input_tokens",
               "cache_creation_input_tokens": "cache_creation_input_tokens"}
    for src, dst in mapping.items():
        v = u.get(src)
        if isinstance(v, int):
            out[dst] = v
    return out


def is_api_error(row: Dict[str, Any]) -> bool:
    if not isinstance(row, dict):
        return False
    return bool(row.get("isApiErrorMessage") or row.get("apiErrorStatus") or row.get("error"))


def serialize(v: Any, max_chars: int = MAX_CHARS) -> Tuple[str, bool, int]:
    """Value -> (text, truncated, orig_len) for input/output attributes."""
    if isinstance(v, str):
        s = v
    else:
        try:
            s = json.dumps(v, ensure_ascii=False, default=str)
        except Exception:
            s = str(v)
    orig = len(s)
    if orig > max_chars:
        return s[:max_chars] + "…", True, orig
    return s, False, orig


def normalize_tool_result_content(content: Any) -> Any:
    """tool_result.content: keep text faithfully, replace image base64 with
    a size placeholder."""
    if isinstance(content, str) or not isinstance(content, list):
        return content
    out: List[Any] = []
    for b in content:
        if not isinstance(b, dict):
            out.append(b)
            continue
        t = b.get("type")
        if t == "text":
            out.append({"type": "text", "text": b.get("text", "")})
        elif t == "image":
            src = b.get("source") or {}
            data = src.get("data", "")
            out.append({"type": "image", "source": {
                "type": src.get("type"), "media_type": src.get("media_type"),
                "data_len_b64": len(data) if isinstance(data, str) else None}})
        else:
            out.append({"type": t} if t else b)
    return out


def normalize_assistant_content(content: Any) -> Any:
    """Assistant content with block structure preserved (thinking / text /
    tool_use — spec §4.2) and noise stripped."""
    if isinstance(content, str) or not isinstance(content, list):
        return content
    out: List[Any] = []
    for b in content:
        if not isinstance(b, dict):
            out.append(b)
            continue
        t = b.get("type")
        if t == "text":
            out.append({"type": "text", "text": b.get("text", "")})
        elif t == "thinking":
            out.append({"type": "thinking", "thinking": b.get("thinking", "")})
        elif t == "tool_use":
            out.append({"type": "tool_use", "id": b.get("id"),
                        "name": b.get("name"), "input": b.get("input")})
        else:
            out.append({"type": t} if t else b)
    return out


def tool_use_result_summary(tur: Any) -> Dict[str, Any]:
    """Flat, small summary of the per-tool toolUseResult payload."""
    if not isinstance(tur, dict):
        return {}
    out: Dict[str, Any] = {}
    for k in ("interrupted", "isImage", "noOutputExpected", "code", "codeText",
              "bytes", "appliedLimit", "appliedOffset", "agentId", "agentType",
              "backgroundTaskId", "assistantAutoBackgrounded", "itemCount",
              "status", "totalDurationMs", "totalTokens", "totalToolUseCount"):
        if k in tur:
            out[k] = tur[k]
    if isinstance(tur.get("command"), str):
        out["command"] = tur["command"][:300]
    if isinstance(tur.get("stdout"), str):
        out["stdout_len"] = len(tur["stdout"])
    if isinstance(tur.get("stderr"), str):
        out["stderr_len"] = len(tur["stderr"])
        if tur["stderr"]:
            out["has_stderr"] = True
    return out


# ---------------- Turn assembly ----------------
@dataclass
class AssistantRow:
    msg: Dict[str, Any]
    ts: Optional[datetime] = None


@dataclass
class ToolResultEntry:
    content: Any
    timestamp: Optional[datetime] = None
    is_error: bool = False
    source_row: Optional[Dict[str, Any]] = None


@dataclass
class InjectedRow:
    """Harness-injected user row (isMeta — skill expansion, auto-continue …)
    arriving mid-turn. Not a user turn (spec §1.1): it continues the current
    one and feeds the next API call's input."""
    text: str
    ts: Optional[datetime] = None
    source_tool_use_id: Optional[str] = None


@dataclass
class Turn:
    user_msg: Dict[str, Any]
    user_ts: Optional[datetime]
    assistant_rows: List[AssistantRow] = field(default_factory=list)
    tool_results_by_id: Dict[str, ToolResultEntry] = field(default_factory=dict)
    system_rows: List[Dict[str, Any]] = field(default_factory=list)
    injected_rows: List[InjectedRow] = field(default_factory=list)


def _rows_end_with_text(assistant_rows: List[AssistantRow]) -> bool:
    """True iff the last assistant row carries a `text` block — i.e. the
    in-progress turn already reached a final response."""
    if not assistant_rows:
        return False
    content = assistant_rows[-1].msg.get("message", {}).get("content")
    if not isinstance(content, list):
        return True
    return "text" in [b.get("type") for b in content if isinstance(b, dict)]


def build_turns(rows: List[Dict[str, Any]]) -> List[Turn]:
    turns: List[Turn] = []
    current_user: Optional[Dict[str, Any]] = None
    current_user_ts: Optional[datetime] = None
    assistant_rows: List[AssistantRow] = []
    tool_results: Dict[str, ToolResultEntry] = {}
    system_rows: List[Dict[str, Any]] = []
    injected_rows: List[InjectedRow] = []
    seen_row_uuids: Set[str] = set()

    def flush() -> bool:
        nonlocal current_user, current_user_ts, assistant_rows, tool_results
        nonlocal system_rows, injected_rows
        if current_user is None or not assistant_rows:
            return False
        turns.append(Turn(user_msg=current_user, user_ts=current_user_ts,
                          assistant_rows=list(assistant_rows),
                          tool_results_by_id=dict(tool_results),
                          system_rows=list(system_rows),
                          injected_rows=list(injected_rows)))
        return True

    for row in rows:
        ru = row.get("uuid") if isinstance(row, dict) else None
        if isinstance(ru, str):
            if ru in seen_row_uuids:
                continue
            seen_row_uuids.add(ru)

        ts = get_row_ts(row)
        rt = row.get("type") if isinstance(row, dict) else None

        if rt == "system":
            if row.get("subtype") == "stop_hook_summary":
                continue
            system_rows.append(row)
            continue

        # Context compaction writes a synthetic user row with the summary.
        # It is NOT a new user turn — record it as a compaction marker so
        # it becomes a `context compaction` event in the current trace.
        if (get_role(row) == "user" and row.get("isCompactSummary")
                and current_user is not None):
            system_rows.append({"_compact_summary": True,
                                "timestamp": row.get("timestamp"),
                                "uuid": row.get("uuid"),
                                "summary": extract_text(get_content(row))[:2000]})
            continue

        if is_tool_result(row):
            for tr in iter_tool_results(get_content(row)):
                tid = tr.get("tool_use_id")
                if tid:
                    tool_results[str(tid)] = ToolResultEntry(
                        content=tr.get("content"), timestamp=ts,
                        is_error=bool(tr.get("is_error")), source_row=row)
            continue

        role = get_role(row)
        if role == "user":
            # Harness-injected user rows (isMeta — skill expansions carry a
            # sourceToolUseID, auto-continue is plain isMeta) are NOT user
            # turns (spec §1.1). While the current turn is still mid-flight
            # (no final text yet) they are continuations that feed the next
            # API call's input. Once a turn has its final text, fall through
            # and start a new turn — the live incremental path has already
            # emitted the completed turn by then.
            if (row.get("isMeta") and current_user is not None
                    and assistant_rows and not _rows_end_with_text(assistant_rows)):
                injected_rows.append(InjectedRow(
                    text=extract_text(get_content(row)),
                    ts=ts,
                    source_tool_use_id=row.get("sourceToolUseID")))
                continue

            # Merge consecutive user rows (multi-row inputs: text + image
            # attachments) instead of starting a phantom turn.
            if current_user is not None and not assistant_rows and not tool_results:
                cur_c, new_c = get_content(current_user), get_content(row)
                merged: List[Any] = []
                for piece in (cur_c, new_c):
                    if isinstance(piece, list):
                        merged.extend(piece)
                    elif isinstance(piece, str):
                        merged.append({"type": "text", "text": piece})
                    elif piece is not None:
                        merged.append(piece)
                cu = dict(current_user)
                m = dict(current_user.get("message", {}) or {})
                m["content"] = merged
                cu["message"] = m
                current_user = cu
                if current_user_ts is None and ts is not None:
                    current_user_ts = ts
                continue

            flushed = flush()
            current_user = row
            current_user_ts = ts
            assistant_rows = []
            tool_results = {}
            injected_rows = []
            if flushed:
                system_rows = []
            continue

        if role == "assistant":
            if current_user is None:
                continue
            assistant_rows.append(AssistantRow(msg=row, ts=ts))
            continue

    flush()
    return turns


def is_turn_complete(turn: Turn) -> bool:
    """A well-formed turn's LAST assistant row contains a `text` block (the
    final response). Used to defer in-progress turns when the Stop hook
    fires mid-turn."""
    return _rows_end_with_text(turn.assistant_rows)


def summarize_user_content(content: Any) -> Dict[str, Any]:
    """Block composition of the user prompt for trace metadata (spec §4.1:
    image inputs must leave a block summary). Sparse — {} when text-only."""
    if not isinstance(content, list):
        return {}
    text_blocks = image_blocks = 0
    media_types: List[str] = []
    for b in content:
        if not isinstance(b, dict):
            continue
        if b.get("type") == "text":
            text_blocks += 1
        elif b.get("type") == "image":
            image_blocks += 1
            mt = (b.get("source") or {}).get("media_type")
            if isinstance(mt, str):
                media_types.append(mt)
    if not image_blocks:
        return {}
    return {"text_blocks": text_blocks, "image_blocks": image_blocks,
            "image_media_types": media_types or None}


# ---------------- API-call grouping ----------------
@dataclass
class ApiCall:
    """One Anthropic API call = consecutive assistant rows sharing a
    message.id (Claude Code splits one response into one row per content
    block). One ApiCall = one GENERATION observation (spec §3.1)."""
    rows: List[AssistantRow] = field(default_factory=list)

    @property
    def content(self) -> List[Any]:
        blocks: List[Any] = []
        for ar in self.rows:
            c = get_content(ar.msg)
            if isinstance(c, list):
                blocks.extend(c)
            elif isinstance(c, str) and c:
                blocks.append({"type": "text", "text": c})
        return blocks

    @property
    def model(self) -> str:
        return get_model(self.rows[0].msg)

    @property
    def message_id(self) -> Optional[str]:
        return get_message_id(self.rows[0].msg)

    @property
    def ts_first(self) -> Optional[datetime]:
        for ar in self.rows:
            if ar.ts:
                return ar.ts
        return None

    @property
    def ts_last(self) -> Optional[datetime]:
        for ar in reversed(self.rows):
            if ar.ts:
                return ar.ts
        return None

    def usage(self) -> Dict[str, int]:
        for ar in reversed(self.rows):
            ud = usage_details_of(ar.msg)
            if ud:
                return ud
        return {}

    def raw_usage(self) -> Dict[str, Any]:
        for ar in reversed(self.rows):
            u = get_usage(ar.msg)
            if u:
                return u
        return {}

    def field_any(self, key: str) -> Any:
        for ar in reversed(self.rows):
            v = get_msg_field(ar.msg, key)
            if v is not None:
                return v
        return None

    def row_any(self, key: str) -> Any:
        for ar in self.rows:
            v = ar.msg.get(key)
            if v is not None:
                return v
        return None

    def is_error(self) -> bool:
        return any(is_api_error(ar.msg) for ar in self.rows)


def group_api_calls(rows: List[AssistantRow]) -> List[ApiCall]:
    calls: List[ApiCall] = []
    cur_mid: Any = object()
    for ar in rows:
        mid = get_message_id(ar.msg)
        if calls and mid is not None and mid == cur_mid:
            calls[-1].rows.append(ar)
        else:
            calls.append(ApiCall(rows=[ar]))
            cur_mid = mid
    return calls


# ---------------- Naming (spec §3) ----------------
def clip(s: str, n: int = 24) -> str:
    return s if len(s) <= n else s[:n - 1] + "…"


def bash_exe(command: Any) -> str:
    """Executable name for the tool span name: skips env assignments,
    flags, quoted strings and shell wrappers."""
    if not isinstance(command, str):
        return ""
    skip = {"cd", "export", "sudo", "time", "env", "exec", "nohup", "command",
            "do", "done", "then", "fi", "if", "while", "for", "in", "read"}
    import re
    for line in command.split("\n"):
        for word in re.split(r"[\s;|&()]+", line):
            if (not word or "=" in word or "/" in word or len(word) < 2
                    or word.startswith("-") or word.startswith('"')
                    or word.startswith("'") or word in skip):
                continue
            if re.match(r"^[A-Za-z][A-Za-z0-9._+-]*$", word):
                return clip(word)
    return ""


def _basename(p: Any) -> str:
    if not isinstance(p, str) or not p:
        return ""
    return clip(p.rstrip("/").rsplit("/", 1)[-1] or p)


def tool_key_info(name: str, args: Any) -> str:
    """Compact, noun-style key info for the tool span name (spec §3.3)."""
    if not isinstance(args, dict):
        return ""
    n = name.lower()
    if n == "bash":
        return bash_exe(args.get("command"))
    if n in ("read", "write", "edit", "multiedit"):
        return _basename(args.get("file_path"))
    if n == "notebookedit":
        return _basename(args.get("notebook_path"))
    if n in ("grep", "glob"):
        return clip(str(args.get("pattern") or "")) or _basename(args.get("path"))
    if n == "ls":
        return _basename(args.get("path"))
    if n == "webfetch":
        url = args.get("url")
        if isinstance(url, str):
            try:
                from urllib.parse import urlparse
                return clip(urlparse(url).netloc or url)
            except Exception:
                return clip(url)
        return ""
    if n == "websearch":
        return clip(str(args.get("query") or ""))
    if n == "skill":
        return clip(str(args.get("skill") or ""))
    if n == "todowrite":
        todos = args.get("todos")
        return f"{len(todos)} items" if isinstance(todos, list) else ""
    # Custom / MCP tools: the most identifying short field available.
    for key in ("file_path", "path", "pattern", "query", "name", "skill",
                "title", "description"):
        v = args.get(key)
        if isinstance(v, str) and v:
            return _basename(v) if key in ("file_path", "path") else clip(v)
    return ""


def gen_name(tool_count: int, has_text: bool, thinking_chars: int,
             step: int, is_last_call: bool, is_subagent: bool) -> str:
    if tool_count > 0:
        return f"plan ({tool_count} {'tool' if tool_count == 1 else 'tools'}) #{step}"
    if has_text and is_last_call:
        return "subagent response" if is_subagent else "response"
    if has_text:
        return f"generation #{step}"
    if thinking_chars > 0:
        return f"think #{step}"
    return f"generation #{step}"


# ---------------- OTLP encoding ----------------
def span_id_of(seed: str) -> str:
    return hashlib.sha256(seed.encode("utf-8")).hexdigest()[:16]


def trace_id_of(seed: str) -> str:
    return hashlib.sha256(seed.encode("utf-8")).hexdigest()[:32]


def _ns(ts: Optional[datetime]) -> Optional[str]:
    if ts is None:
        return None
    if ts.tzinfo is None:
        ts = ts.replace(tzinfo=timezone.utc)
    return str(int(ts.timestamp() * 1_000_000_000))


def attrs_of(d: Dict[str, Any]) -> List[Dict[str, Any]]:
    out: List[Dict[str, Any]] = []
    for k, v in d.items():
        if v is None:
            continue
        if isinstance(v, bool):
            val: Dict[str, Any] = {"boolValue": v}
        elif isinstance(v, int):
            val = {"intValue": v}
        elif isinstance(v, float):
            val = {"doubleValue": v}
        elif isinstance(v, (list, tuple)):
            val = {"arrayValue": {"values": [{"stringValue": str(x)} for x in v]}}
        else:
            val = {"stringValue": str(v)}
        out.append({"key": k, "value": val})
    return out


def meta_json(meta: Dict[str, Any]) -> Optional[str]:
    """Flatten to top-level `agent_*` keys (spec §6.2). Values stay objects
    or scalars — never pre-serialized JSON strings."""
    out = {f"agent_{k}": v for k, v in meta.items() if v is not None}
    return json.dumps(out, ensure_ascii=False, default=str) if out else None


def make_span(trace_id: str, span_id: str, parent_id: Optional[str], name: str,
              start: Optional[datetime], end: Optional[datetime],
              attributes: Dict[str, Any]) -> Dict[str, Any]:
    if start is None:
        start = end or datetime.now(timezone.utc)
    if end is None or end < start:
        end = start
    span: Dict[str, Any] = {
        "traceId": trace_id,
        "spanId": span_id,
        "name": name,
        "kind": 1,
        "startTimeUnixNano": _ns(start),
        "endTimeUnixNano": _ns(end),
        "attributes": attrs_of(attributes),
    }
    if parent_id:
        span["parentSpanId"] = parent_id
    return span


MAX_BATCH_BYTES = 800_000  # stay under the ingest endpoint's body limit


def _post_batch(t: Target, spans: List[Dict[str, Any]]) -> bool:
    body = json.dumps({"resourceSpans": [{
        "resource": {"attributes": attrs_of({"service.name": "claude-code"})},
        "scopeSpans": [{
            "scope": {"name": "claude-code-litefuse-hook", "version": "2.0.0"},
            "spans": [dict(s, attributes=s["attributes"] + attrs_of(
                {"langfuse.environment": t.environment})) for s in spans],
        }],
    }]}).encode("utf-8")
    auth = base64.b64encode(f"{t.public_key}:{t.secret_key}".encode()).decode()
    req = urllib.request.Request(
        f"{t.base_url}/api/public/otel/v1/traces", data=body, method="POST",
        headers={"Authorization": f"Basic {auth}",
                 "Content-Type": "application/json",
                 "x-langfuse-ingestion-version": "4"})
    try:
        with urllib.request.urlopen(req, timeout=SEND_TIMEOUT_S) as resp:
            debug(f"sent {len(spans)} span(s) ({len(body)}B) -> {t.base_url} HTTP {resp.status}")
            return True
    except urllib.error.HTTPError as exc:
        if exc.code == 413 and len(spans) > 1:
            mid = len(spans) // 2
            ok1 = _post_batch(t, spans[:mid])
            ok2 = _post_batch(t, spans[mid:])
            return ok1 and ok2
        _log("WARN", f"send failed: {t.base_url} {exc}")
        return False
    except Exception as exc:
        _log("WARN", f"send failed: {t.base_url} {exc}")
        return False


def send_spans(targets: List[Target], spans: List[Dict[str, Any]]) -> bool:
    """True iff every span reached every configured target. Callers use this
    to decide whether it's safe to drop the batch from the outbox."""
    if not spans:
        return True
    ok = True
    for t in targets:
        batch: List[Dict[str, Any]] = []
        batch_bytes = 0
        for s in spans:
            size = len(json.dumps(s))
            if batch and batch_bytes + size > MAX_BATCH_BYTES:
                if not _post_batch(t, batch):
                    ok = False
                batch, batch_bytes = [], 0
            batch.append(s)
            batch_bytes += size
        if batch and not _post_batch(t, batch):
            ok = False
    return ok


# ---------------- Durable outbox ----------------
# Spans are queued here before a send is attempted, so a process kill mid-
# send (network stall, or Claude Code exiting) can't lose them: the batch
# just waits for the next drain instead of vanishing.
def outbox_write(batch_id: str, spans: List[Dict[str, Any]]) -> None:
    OUTBOX_DIR.mkdir(parents=True, exist_ok=True)
    path = OUTBOX_DIR / f"{batch_id}.json"
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(spans), encoding="utf-8")
    os.replace(tmp, path)


def drain_outbox(targets: List[Target]) -> Tuple[int, int]:
    """Send every queued batch, oldest first. Returns (sent, still_pending)."""
    try:
        paths = sorted(OUTBOX_DIR.glob("*.json"))
    except Exception:
        return 0, 0
    sent = pending = 0
    for path in paths:
        try:
            spans = json.loads(path.read_text(encoding="utf-8"))
        except Exception as exc:
            debug(f"outbox batch unreadable, dropping {path.name}: {exc}")
            try:
                path.unlink()
            except Exception:
                pass
            continue
        if send_spans(targets, spans):
            try:
                path.unlink()
            except Exception:
                pass
            sent += 1
        else:
            pending += 1
    return sent, pending


# ---------------- Emission ----------------
PLUS_1MS = timedelta(milliseconds=1)


class TurnEmitter:
    def __init__(self, session_id: str, turn_num: int, turn: Turn,
                 transcript_path: Path, user_id: str):
        self.session_id = session_id
        self.turn_num = turn_num
        self.turn = turn
        self.transcript_path = transcript_path
        self.user_id = user_id
        self.spans: List[Dict[str, Any]] = []

        seed = f"cc:{session_id}:{(turn.user_msg or {}).get('uuid') or turn_num}"
        self.trace_id = CHILD["trace_id"] if CHILD else trace_id_of(f"trace:{seed}")
        self.root_span_id = span_id_of(f"root:{seed}")
        self.seed = seed

        self.user_text, self.user_trunc, self.user_orig = serialize(
            extract_text(get_content(turn.user_msg)))
        self.models = sorted({c.model for c in group_api_calls(turn.assistant_rows)})
        self.tags = [AGENT_TAG] + [f"model:{m}" for m in self.models]
        self.trace_name = f"{TRACE_NAME_PREFIX} — Turn {turn_num}"

    def trace_headers(self) -> Dict[str, Any]:
        """Spec §7.3: headers ride on every span (idempotent). A child
        (subagent) process emits none — the trace belongs to the parent."""
        if CHILD:
            return {}
        return {
            "langfuse.trace.name": self.trace_name,
            "langfuse.trace.input": self.user_text or None,
            "langfuse.trace.tags": self.tags,
            "session.id": self.session_id,
            "user.id": self.user_id,
        }

    # -- container step emission (used by the root turn AND subagent runs) --
    def emit_steps(self, turn: Turn, parent_id: str, seed: str,
                   is_subagent: bool, depth: int) -> Dict[str, Any]:
        counter = 0
        api_calls = 0
        tool_calls = 0
        final_text = ""
        ended_with_response = False
        prev_end = turn.user_ts
        latest_ts = turn.user_ts

        self._emit_system_events(turn, parent_id, seed)

        calls = group_api_calls(turn.assistant_rows)
        for ci, call in enumerate(calls):
            counter += 1
            api_calls += 1
            step = counter
            blocks = call.content
            tool_uses = iter_tool_uses(blocks)
            text = extract_text(blocks)
            thinking_chars = sum(len(b.get("thinking", "")) for b in blocks
                                 if isinstance(b, dict) and b.get("type") == "thinking")
            if text:
                final_text = text
            # Spec §8: a turn is properly closed only by a `response` (text,
            # no tool calls) as its LAST API call.
            ended_with_response = (ci == len(calls) - 1 and bool(text)
                                   and not tool_uses)

            # start = previous activity end + 1ms (real wall-clock ordering,
            # spec §7.1); end = last row timestamp of this API message.
            ts_first, ts_last = call.ts_first, call.ts_last
            if prev_end is not None:
                gen_start = prev_end + PLUS_1MS
                if ts_first is not None and gen_start > ts_first:
                    gen_start = ts_first
            else:
                gen_start = ts_first
            gen_end = ts_last or gen_start

            name = gen_name(len(tool_uses), bool(text), thinking_chars, step,
                            ci == len(calls) - 1, is_subagent)

            out_norm = normalize_assistant_content(blocks)
            out_text, out_trunc, out_orig = serialize(out_norm)
            gen_input = self._gen_input(calls, ci, turn)
            in_text, in_trunc, in_orig = serialize(gen_input) if gen_input is not None else ("", False, 0)

            meta: Dict[str, Any] = {
                "turn_number": self.turn_num,
                "step_index": step,
                "provider": "anthropic",
                "stop_reason": call.field_any("stop_reason"),
                "message_id": call.message_id,
                "request_id": call.row_any("requestId"),
                "tool_call_count": len(tool_uses) or None,
                "thinking_chars": thinking_chars or None,
                "row_count": len(call.rows) if len(call.rows) > 1 else None,
                "service_tier": call.raw_usage().get("service_tier"),
                "input_truncated": in_trunc or None,
                "input_orig_len": in_orig if in_trunc else None,
                "output_truncated": out_trunc or None,
                "output_orig_len": out_orig if out_trunc else None,
            }
            if gen_start and gen_end:
                meta["api_duration_ms"] = int((gen_end - gen_start).total_seconds() * 1000)

            attributes: Dict[str, Any] = {
                **self.trace_headers(),
                "langfuse.observation.type": "generation",
                "langfuse.observation.model.name": call.model,
                "langfuse.observation.input": in_text or None,
                "langfuse.observation.output": out_text or None,
                "langfuse.observation.metadata": meta_json(meta),
            }
            ud = call.usage()
            if ud:
                attributes["langfuse.observation.usage_details"] = json.dumps(ud)
            if call.is_error():
                attributes["langfuse.observation.level"] = "ERROR"
                err = str(call.row_any("error") or call.row_any("apiErrorStatus") or "api error")
                attributes["langfuse.observation.status_message"] = err[:500]

            self.spans.append(make_span(
                self.trace_id, span_id_of(f"gen:{seed}:{step}"), parent_id,
                name, gen_start, gen_end, attributes))

            prev_end = gen_end or prev_end
            if gen_end and (latest_ts is None or gen_end > latest_ts):
                latest_ts = gen_end

            # ---- tools requested by this plan ----
            tool_start = (gen_end + PLUS_1MS) if gen_end else None
            latest_tool_end: Optional[datetime] = None
            for tu in tool_uses:
                counter += 1
                tool_calls += 1
                tend = self._emit_tool(turn, tu, parent_id, seed, counter, step,
                                       tool_start, depth)
                if tend and (latest_tool_end is None or tend > latest_tool_end):
                    latest_tool_end = tend
            if latest_tool_end:
                prev_end = latest_tool_end
                if latest_ts is None or latest_tool_end > latest_ts:
                    latest_ts = latest_tool_end

        return {"api_calls": api_calls, "tool_calls": tool_calls,
                "steps": counter, "final_text": final_text,
                "ended_with_response": ended_with_response, "end_ts": latest_ts}

    def _gen_input(self, calls: List[ApiCall], ci: int, turn: Turn) -> Any:
        """Best-effort generation input from the transcript: the first call
        sees the user prompt; call N sees the tool results produced by call
        N-1 (the rest of the context isn't recorded in the transcript)."""
        if ci == 0:
            return {"role": "user", "content": self.user_text}
        items: List[Dict[str, Any]] = []
        for tu in iter_tool_uses(calls[ci - 1].content):
            tid = str(tu.get("id") or "")
            tr = turn.tool_results_by_id.get(tid)
            if tr is None:
                continue
            t, _, _ = serialize(normalize_tool_result_content(tr.content))
            items.append({"type": "tool_result", "tool_use_id": tid, "content": t})
        # Harness-injected continuations (skill expansions, auto-continue)
        # that landed between the previous call and this one are part of
        # this call's input.
        prev_end = calls[ci - 1].ts_last
        cur_start = calls[ci].ts_first
        for ir in turn.injected_rows:
            if ir.ts is None or (prev_end and ir.ts <= prev_end):
                continue
            if cur_start and ir.ts > cur_start:
                continue
            t, _, _ = serialize(ir.text)
            item: Dict[str, Any] = {"type": "injected_user_message", "content": t}
            if ir.source_tool_use_id:
                item["source_tool_use_id"] = ir.source_tool_use_id
            items.append(item)
        return ({"role": "user", "content": items} if items
                else {"role": "user", "content": "(no tool results from previous message)"})

    def _emit_tool(self, turn: Turn, tu: Dict[str, Any], parent_id: str,
                   seed: str, step: int, plan_step: int,
                   tool_start: Optional[datetime], depth: int) -> Optional[datetime]:
        tid = str(tu.get("id") or f"step{step}")
        tool_name = tu.get("name") or "unknown"
        args = tu.get("input")
        tr = turn.tool_results_by_id.get(tid)
        tool_end = tr.timestamp if (tr and tr.timestamp) else tool_start
        span_id = span_id_of(f"tool:{seed}:{tid}")

        # Delegation tools (Task in older Claude Code, Agent in current
        # builds): the robust signal is an agentId in the toolUseResult.
        tur = (tr.source_row.get("toolUseResult") if (tr and tr.source_row) else None)
        agent_id = tur.get("agentId") if isinstance(tur, dict) else None
        is_delegation = bool(agent_id)

        if is_delegation:
            display = f"tool (1 subagent) #{step}"
        else:
            ki = tool_key_info(tool_name, args)
            display = (f"tool: {tool_name.lower()} ({ki}) #{step}" if ki
                       else f"tool: {tool_name.lower()} #{step}")

        in_text, in_trunc, in_orig = serialize(args if args is not None else "")
        out_obj = normalize_tool_result_content(tr.content) if tr else None
        out_text, out_trunc, out_orig = serialize(out_obj) if out_obj is not None else ("", False, 0)

        # Subagent subtree (spec §2.5): container AGENT span under this very
        # tool span, child steps re-numbered from #1, parsed from the
        # subagents/agent-<id>.jsonl transcript. Recursive.
        sub_stats: Optional[Dict[str, Any]] = None
        if is_delegation and depth < MAX_SUBAGENT_DEPTH:
            try:
                sub_stats = self._emit_subagent(
                    span_id, seed, str(agent_id),
                    (tur or {}).get("agentType"), args, depth + 1)
            except Exception as exc:
                debug(f"subagent emit failed ({agent_id}): {exc}")

        details = tool_use_result_summary(tur)
        meta: Dict[str, Any] = {
            "turn_number": self.turn_num,
            "step_index": step,
            "plan_step": plan_step,
            "tool_name": tool_name,
            "tool_call_id": tid,
            "is_error": (tr.is_error if tr else None) or None,
            "details": details or None,
            "input_truncated": in_trunc or None,
            "input_orig_len": in_orig if in_trunc else None,
            "output_truncated": out_trunc or None,
            "output_orig_len": out_orig if out_trunc else None,
        }
        if tool_start and tool_end:
            meta["duration_ms"] = int((tool_end - tool_start).total_seconds() * 1000)

        attributes: Dict[str, Any] = {
            **self.trace_headers(),
            "langfuse.observation.type": "tool",
            "langfuse.observation.input": in_text or None,
            "langfuse.observation.output": out_text or None,
            "langfuse.observation.metadata": meta_json(meta),
        }
        if tr is not None and tr.is_error:
            attributes["langfuse.observation.level"] = "ERROR"
            preview = (tr.content if isinstance(tr.content, str)
                       else json.dumps(tr.content, ensure_ascii=False, default=str))
            attributes["langfuse.observation.status_message"] = str(preview)[:500]
        elif tr is None:
            attributes["langfuse.observation.level"] = "WARNING"
            attributes["langfuse.observation.status_message"] = "turn ended before tool completed"

        # The delegation tool span must contain its subagent subtree
        # (parent interval ⊇ child interval) even when the parent's
        # tool_result row landed before the last subagent row was written.
        if sub_stats and sub_stats.get("end_ts") and tool_end:
            if sub_stats["end_ts"] > tool_end:
                tool_end = sub_stats["end_ts"]

        self.spans.append(make_span(self.trace_id, span_id, parent_id, display,
                                    tool_start, tool_end, attributes))
        return tool_end

    def _emit_subagent(self, tool_span_id: str, seed: str, agent_id: str,
                       agent_type: Optional[str], task_input: Any,
                       depth: int) -> Optional[Dict[str, Any]]:
        sub_path = self._find_subagent_transcript(agent_id)
        if sub_path is None:
            debug(f"subagent transcript not found for {agent_id}")
            return None

        description = None
        try:
            meta_path = sub_path.with_suffix(".meta.json")
            if meta_path.exists():
                m = json.loads(meta_path.read_text())
                agent_type = agent_type or m.get("agentType")
                description = m.get("description")
        except Exception:
            pass

        rows: List[Dict[str, Any]] = []
        try:
            with open(sub_path, encoding="utf-8") as f:
                for line in f:
                    line = line.strip()
                    if line:
                        try:
                            rows.append(json.loads(line))
                        except Exception:
                            continue
        except Exception as exc:
            debug(f"subagent transcript read failed: {exc}")
            return None

        sub_turns = build_turns(rows)
        if not sub_turns:
            return None

        sub_seed = f"{seed}:sub:{agent_id}"
        container_id = span_id_of(f"container:{sub_seed}")
        start_ts = sub_turns[0].user_ts
        prompt = ""
        if isinstance(task_input, dict):
            prompt = str(task_input.get("prompt") or task_input.get("description") or "")
        if not prompt:
            prompt = extract_text(get_content(sub_turns[0].user_msg))
        prompt_text, _, _ = serialize(prompt)

        total = {"api_calls": 0, "tool_calls": 0, "steps": 0,
                 "final_text": "", "end_ts": start_ts}
        # A subagent transcript is normally a single turn; chain stats if more.
        for st in sub_turns:
            stats = self.emit_steps(st, container_id, f"{sub_seed}:{total['steps']}",
                                    True, depth)
            total["api_calls"] += stats["api_calls"]
            total["tool_calls"] += stats["tool_calls"]
            total["steps"] += stats["steps"]
            if stats["final_text"]:
                total["final_text"] = stats["final_text"]
            if stats["end_ts"] and (total["end_ts"] is None or stats["end_ts"] > total["end_ts"]):
                total["end_ts"] = stats["end_ts"]

        out_text, _, _ = serialize(total["final_text"] or "")
        cmeta: Dict[str, Any] = {
            "subagent": True,
            "subagent_id": agent_id,
            "subagent_type": agent_type,
            "subagent_description": description,
            "api_calls": total["api_calls"],
            "tool_calls": total["tool_calls"],
            "steps": total["steps"],
        }
        if start_ts and total["end_ts"]:
            cmeta["duration_ms"] = int((total["end_ts"] - start_ts).total_seconds() * 1000)

        self.spans.append(make_span(
            self.trace_id, container_id, tool_span_id, "subagent",
            start_ts, total["end_ts"], {
                **self.trace_headers(),
                "langfuse.observation.type": "agent",
                "langfuse.observation.input": prompt_text or None,
                "langfuse.observation.output": out_text or None,
                "langfuse.observation.metadata": meta_json(cmeta),
            }))
        return total

    def _find_subagent_transcript(self, agent_id: str) -> Optional[Path]:
        fname = f"agent-{agent_id}.jsonl"
        candidates = [
            self.transcript_path.parent / self.transcript_path.stem / "subagents" / fname,
            self.transcript_path.parent / fname,
        ]
        for c in candidates:
            try:
                if c.exists():
                    return c
            except Exception:
                continue
        return None

    def _emit_system_events(self, turn: Turn, parent_id: str, seed: str) -> None:
        """API errors / retries / rate limits -> ERROR events; context
        compaction -> `context compaction` event. Informational system rows
        are skipped (an observation needs input/output to exist, §4.4)."""
        for idx, sr in enumerate(turn.system_rows):
            ts = parse_ts(sr.get("timestamp"))
            if ts is None:
                continue
            ev_id = span_id_of(f"ev:{seed}:{sr.get('uuid') or idx}")

            if sr.get("_compact_summary"):
                self.spans.append(make_span(
                    self.trace_id, ev_id, parent_id, "context compaction",
                    ts, ts, {
                        **self.trace_headers(),
                        "langfuse.observation.type": "event",
                        "langfuse.observation.output": sr.get("summary") or None,
                        "langfuse.observation.metadata": meta_json(
                            {"turn_number": self.turn_num}),
                    }))
                continue

            subtype = sr.get("subtype") or "system"
            if "compact" in str(subtype):
                self.spans.append(make_span(
                    self.trace_id, ev_id, parent_id, "context compaction",
                    ts, ts, {
                        **self.trace_headers(),
                        "langfuse.observation.type": "event",
                        "langfuse.observation.output": extract_text(sr.get("content")) or str(subtype),
                        "langfuse.observation.metadata": meta_json(
                            {"turn_number": self.turn_num}),
                    }))
                continue

            lvl = (sr.get("level") or "").upper()
            is_err = bool(sr.get("error") or sr.get("apiErrorStatus") or lvl == "ERROR")
            retry = sr.get("retryAttempt")
            if not is_err and retry is None:
                continue
            name = (f"api retry #{retry}: {subtype}" if retry is not None
                    else f"api error: {subtype}")
            msg = str(sr.get("error") or sr.get("apiErrorStatus")
                      or sr.get("content") or subtype)
            self.spans.append(make_span(
                self.trace_id, ev_id, parent_id, name, ts, ts, {
                    **self.trace_headers(),
                    "langfuse.observation.type": "event",
                    "langfuse.observation.level": "ERROR",
                    "langfuse.observation.status_message": msg[:500],
                    "langfuse.observation.output": msg[:2000],
                    "langfuse.observation.metadata": meta_json({
                        "turn_number": self.turn_num,
                        "subtype": subtype,
                        "retry_attempt": retry,
                        "max_retries": sr.get("maxRetries"),
                        "retry_in_ms": sr.get("retryInMs"),
                    }),
                }))

    # -- root --
    def emit(self) -> int:
        turn = self.turn
        stats = self.emit_steps(turn, self.root_span_id, self.seed,
                                bool(CHILD), 0)

        final_text, ft_trunc, ft_orig = serialize(stats["final_text"] or "")
        turn_start = turn.user_ts or (turn.assistant_rows[0].ts if turn.assistant_rows else None)
        turn_end = stats["end_ts"] or turn_start

        ctx = turn.user_msg or {}
        tmeta: Dict[str, Any] = {
            "turn_number": self.turn_num,
            "session_id": self.session_id,
            "cwd": ctx.get("cwd"),
            "model": self.models[-1] if self.models else None,
            "provider": "anthropic",
            "api_calls": stats["api_calls"],
            "tool_calls": stats["tool_calls"],
            "steps": stats["steps"],
            "message_count": 1 + len(turn.assistant_rows) + len(turn.tool_results_by_id),
            "git_branch": ctx.get("gitBranch"),
            "claude_code_version": ctx.get("version"),
            "permission_mode": ctx.get("permissionMode"),
            "entrypoint": ctx.get("entrypoint"),
            "transcript_path": str(self.transcript_path),
            "user_uuid": ctx.get("uuid"),
            "prompt_id": ctx.get("promptId"),
            "prompt_truncated": self.user_trunc or None,
            "prompt_orig_len": self.user_orig if self.user_trunc else None,
            "final_text_truncated": ft_trunc or None,
            "final_text_orig_len": ft_orig if ft_trunc else None,
        }
        if turn_start and turn_end:
            tmeta["duration_ms"] = int((turn_end - turn_start).total_seconds() * 1000)
        # Spec §4.1: image inputs leave a block summary in metadata.
        for k, v in summarize_user_content(get_content(turn.user_msg or {})).items():
            tmeta[k] = v

        attributes: Dict[str, Any] = {
            **self.trace_headers(),
            "langfuse.observation.type": "agent",
            "langfuse.observation.input": self.user_text or None,
            "langfuse.observation.output": final_text or None,
        }
        if CHILD:
            # Child container owns no trace-level fields (spec §2.6).
            tmeta["subagent"] = True
            attributes["langfuse.observation.metadata"] = meta_json(tmeta)
        else:
            attributes["langfuse.trace.output"] = final_text or None
            attributes["langfuse.trace.metadata"] = meta_json(tmeta)
        # Spec §8: a turn that didn't terminate in a `response` (interrupted
        # mid tool-loop, killed, …) closes with WARNING — intermediate
        # narration text doesn't count as the final answer.
        if not stats["ended_with_response"]:
            attributes["langfuse.observation.level"] = "WARNING"
            attributes["langfuse.observation.status_message"] = \
                "turn ended without a final text response"

        self.spans.append(make_span(
            self.trace_id, self.root_span_id,
            CHILD["parent_span_id"] if CHILD else None,
            "subagent" if CHILD else self.trace_name,
            turn_start, turn_end, attributes))
        return len(self.spans)


# ---------------- Main ----------------
def main_session_end(targets: List[Target]) -> int:
    """Last chance to flush anything a Stop hook queued but couldn't send —
    e.g. it was mid-POST when the user closed Claude Code. Registered with a
    longer timeout than the 1.5s SessionEnd default (see claude-settings.json)
    since this may need a real network round trip."""
    start = time.time()
    sent, pending = drain_outbox(targets)
    if sent or pending:
        info(f"session end: drained {sent} batch(es), {pending} still pending "
             f"in {time.time() - start:.2f}s")
    else:
        debug("session end: outbox empty")
    return 0


def main() -> int:
    start = time.time()
    debug("hook started")

    if (os.environ.get("CLAUDE_CODE_LITEFUSE_DISABLED") or "").lower() == "true":
        return 0

    targets = load_targets()
    if not targets:
        debug("no targets configured")
        return 0

    payload = read_hook_payload()
    hook_event = payload.get("hook_event_name") or payload.get("hookEventName") or ""

    if hook_event == "SessionEnd":
        return main_session_end(targets)

    # Retry anything a previous, interrupted run left behind before doing
    # this turn's own work — a network blip self-heals on the very next
    # Stop instead of waiting for SessionEnd (or never firing at all).
    drain_outbox(targets)

    session_id, transcript_path = extract_session_and_transcript(payload)
    if not session_id or not transcript_path or not transcript_path.exists():
        debug("missing/invalid session_id or transcript_path")
        return 0

    # Subagent transcripts are emitted as subtrees by the PARENT session's
    # Stop hook (spec §2.5) — never as standalone traces.
    if hook_event == "SubagentStop" or transcript_path.parent.name == "subagents":
        debug("subagent stop ignored (handled by parent turn)")
        return 0

    user_id = resolve_user_id()
    emitted = 0
    deferred = 0
    all_spans: List[Dict[str, Any]] = []
    batch_id: Optional[str] = None

    try:
        with FileLock(LOCK_FILE):
            state = load_state()
            key = state_key(session_id, str(transcript_path))
            ss = load_session_state(state, key)
            old_offset = ss.offset

            # Incremental read from the saved byte offset.
            try:
                with open(transcript_path, "rb") as f:
                    f.seek(ss.offset)
                    chunk = f.read()
                    new_offset = f.tell()
            except Exception as exc:
                debug(f"transcript read failed: {exc}")
                return 0
            if not chunk:
                return 0

            combined = ss.buffer + chunk.decode("utf-8", errors="replace")
            lines = combined.split("\n")
            ss.buffer = lines[-1]
            ss.offset = new_offset
            msgs: List[Dict[str, Any]] = []
            for line in lines[:-1]:
                line = line.strip()
                if line:
                    try:
                        msgs.append(json.loads(line))
                    except Exception:
                        continue

            turns = build_turns(msgs)
            if not turns:
                write_session_state(state, key, ss)
                save_state(state)
                return 0

            emitted_set = set(ss.emitted_user_uuids)
            last_idx = len(turns) - 1
            for i, t in enumerate(turns):
                uuid = (t.user_msg or {}).get("uuid")
                if uuid and uuid in emitted_set:
                    continue
                # Defer only the LAST turn when it is still in progress; the
                # next firing rewinds and re-reads the same bytes.
                if i == last_idx and not is_turn_complete(t):
                    deferred += 1
                    ss.offset = old_offset
                    break
                emitted += 1
                turn_num = ss.turn_count + emitted
                try:
                    emitter = TurnEmitter(session_id, turn_num, t,
                                          transcript_path, user_id)
                    emitter.emit()
                    all_spans.extend(emitter.spans)
                    if uuid:
                        emitted_set.add(uuid)
                except Exception as exc:
                    debug(f"emit turn failed: {exc}")

            # Durably queue before advancing state: if this process dies
            # right after, the batch is on disk and the next Stop (or
            # SessionEnd) delivers it — the transcript offset never advances
            # past spans that only ever lived in memory.
            if all_spans:
                batch_id = f"{key}-{ss.turn_count}-{os.getpid()}-{int(time.time() * 1000)}"
                try:
                    outbox_write(batch_id, all_spans)
                except Exception as exc:
                    debug(f"outbox write failed, deferring state commit: {exc}")
                    return 0

            ss.turn_count += emitted
            ss.emitted_user_uuids = list(emitted_set)
            write_session_state(state, key, ss)
            save_state(state)

        pending = 0
        if batch_id is not None:
            if send_spans(targets, all_spans):
                try:
                    (OUTBOX_DIR / f"{batch_id}.json").unlink()
                except Exception:
                    pass
            else:
                pending = 1  # left in the outbox for the next drain

        dur = time.time() - start
        suffix = f", deferred {deferred} (in-progress)" if deferred else ""
        suffix += ", send pending (queued)" if pending else ""
        info(f"processed {emitted} turn(s), {len(all_spans)} span(s){suffix} "
             f"in {dur:.2f}s (session={session_id})")
        return 0
    except Exception as exc:
        debug(f"unexpected failure: {exc}")
        return 0


if __name__ == "__main__":
    sys.exit(main())