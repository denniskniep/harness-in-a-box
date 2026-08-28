#!/usr/bin/env python3
"""Read/write Azure DevOps PR review comments. Auth: AZURE_DEVOPS_PAT (or AZURE_DEVOPS_EXT_PAT) env var.

Usage:
  azdo_pr.py fetch <pr-url>                       -> writes .pr/<id>-existing-<ts>.json
  azdo_pr.py post  <pr-url> <review-json-path>     -> posts each finding as a line comment
  azdo_pr.py --selftest                            -> offline sanity check
"""
import base64
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

API_VERSION = "7.1"

PR_URL_RE = re.compile(
    r"https://(?:dev\.azure\.com/(?P<org1>[^/]+)|(?P<org2>[^./]+)\.visualstudio\.com)"
    r"/(?P<project>[^/]+)/_git/(?P<repo>[^/]+)/pullrequest/(?P<id>\d+)"
)


def parse_pr_url(url):
    m = PR_URL_RE.search(url)
    if not m:
        raise ValueError(f"not a recognized Azure DevOps PR URL: {url}")
    org = m.group("org1") or m.group("org2")
    return {
        "organization": urllib.parse.unquote(org),
        "project": urllib.parse.unquote(m.group("project")),
        "repository": urllib.parse.unquote(m.group("repo")),
        "id": int(m.group("id")),
    }


def _pat():
    pat = os.environ.get("AZURE_DEVOPS__PAT") 
    if not pat:
        sys.exit("Missing PAT: set AZURE_DEVOPS__PAT env var.")
    return pat


def _request(url, method="GET", body=None):
    token = base64.b64encode(f":{_pat()}".encode()).decode()
    headers = {"Authorization": f"Basic {token}", "Content-Type": "application/json"}
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req) as resp:
            return json.loads(resp.read())
    except urllib.error.HTTPError as e:
        raise SystemExit(f"{method} {url} -> {e.code}: {e.read().decode()}")


def _repo_base(pr):
    org = urllib.parse.quote(pr["organization"], safe="")
    project = urllib.parse.quote(pr["project"], safe="")
    repo = urllib.parse.quote(pr["repository"], safe="")
    return f"https://dev.azure.com/{org}/{project}/_apis/git/repositories/{repo}"


def fetch(pr_url):
    pr = parse_pr_url(pr_url)
    base = f"{_repo_base(pr)}/pullRequests/{pr['id']}"
    detail = _request(f"{base}?api-version={API_VERSION}")
    threads = _request(f"{base}/threads?api-version={API_VERSION}")["value"]

    comments = []
    for t in threads:
        if t.get("isDeleted"):
            continue
        ctx = t.get("threadContext") or {}
        line = None
        if ctx.get("rightFileStart"):
            line = ctx["rightFileStart"]["line"]
        elif ctx.get("leftFileStart"):
            line = ctx["leftFileStart"]["line"]
        posts = [
            {
                "author": c["author"]["displayName"],
                "content": c["content"],
                "publishedDate": c.get("publishedDate"),
            }
            for c in t.get("comments", [])
            if not c.get("isDeleted") and c.get("commentType") != "system"
        ]
        if not posts:
            continue
        comments.append(
            {
                "threadId": t["id"],
                "status": t.get("status"),
                "file": ctx.get("filePath"),
                "line": line,
                "comments": posts,
            }
        )

    out = {
        "pr": {
            "id": pr["id"],
            "url": pr_url,
            "organization": pr["organization"],
            "project": pr["project"],
            "repository": pr["repository"],
            "title": detail.get("title"),
            "status": detail.get("status"),
            "sourceBranch": detail.get("sourceRefName"),
            "targetBranch": detail.get("targetRefName"),
        },
        "comments": comments,
    }

    from datetime import datetime, timezone

    ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    Path(".pr").mkdir(exist_ok=True)
    out_path = Path(f".pr/{pr['id']}-existing-{ts}.json")
    out_path.write_text(json.dumps(out, indent=2))
    print(str(out_path))


def _latest_iteration_changes(base, pr_id):
    iterations = _request(f"{base}/pullRequests/{pr_id}/iterations?api-version={API_VERSION}")["value"]
    if not iterations:
        return None, {}
    latest = iterations[-1]["id"]
    changes = _request(
        f"{base}/pullRequests/{pr_id}/iterations/{latest}/changes?api-version={API_VERSION}"
    )
    by_path = {
        c["item"]["path"]: c["changeTrackingId"]
        for c in changes.get("changeEntries", [])
        if c.get("item", {}).get("path")
    }
    return latest, by_path


def _format_comment(f):
    description = f.get("description") or f.get("summary", "")
    tag = f"[{f.get('criticality', 'Normal')}]"
    if f.get("perspective"):
        tag += f" · {f['perspective']}"
    content = f"**{tag}** {description}"
    if f.get("recommended_fix"):
        content += f"\n\n**Recommended fix:**\n{f['recommended_fix']}"
    if f.get("failure_scenario"):
        content += f"\n\n**Failure scenario:** {f['failure_scenario']}"
    return content


def post(pr_url, review_json_path):
    pr = parse_pr_url(pr_url)
    base = _repo_base(pr)
    parsed = json.loads(Path(review_json_path).read_text())
    findings = parsed["findings"] if isinstance(parsed, dict) else parsed
    latest_iteration, change_map = _latest_iteration_changes(base, pr["id"])

    for f in findings:
        file_path = "/" + f["file"].lstrip("/")
        content = _format_comment(f)
        body = {
            "comments": [{"parentCommentId": 0, "content": content, "commentType": 1}],
            "status": 1,
            "threadContext": {
                "filePath": file_path,
                "rightFileStart": {"line": f["line"], "offset": 1},
                "rightFileEnd": {"line": f["line"], "offset": 1},
            },
        }
        change_tracking_id = change_map.get(file_path)
        if change_tracking_id and latest_iteration:
            body["pullRequestThreadContext"] = {
                "changeTrackingId": change_tracking_id,
                "iterationContext": {
                    "firstComparingIteration": 1,
                    "secondComparingIteration": latest_iteration,
                },
            }
        result = _request(
            f"{base}/pullRequests/{pr['id']}/threads?api-version={API_VERSION}",
            method="POST",
            body=body,
        )
        print(f"posted thread {result['id']} on {file_path}:{f['line']}")


def _selftest():
    modern = parse_pr_url("https://dev.azure.com/myorg/My%20Project/_git/myrepo/pullrequest/42")
    assert modern == {"organization": "myorg", "project": "My Project", "repository": "myrepo", "id": 42}, modern
    legacy = parse_pr_url("https://myorg.visualstudio.com/MyProject/_git/myrepo/pullrequest/7")
    assert legacy == {"organization": "myorg", "project": "MyProject", "repository": "myrepo", "id": 7}, legacy
    try:
        parse_pr_url("https://example.com/not/a/pr")
        assert False, "expected ValueError"
    except ValueError:
        pass

    plain = [{"file": "a.py", "line": 1}]
    wrapped = {"findings": plain, "open_questions": []}
    assert (wrapped["findings"] if isinstance(wrapped, dict) else wrapped) == plain
    assert (plain["findings"] if isinstance(plain, dict) else plain) == plain

    comment = _format_comment({
        "criticality": "Critical",
        "perspective": "security",
        "description": "Null check missing.",
        "recommended_fix": "Add a guard clause.",
        "failure_scenario": "Passing null crashes the handler.",
    })
    assert comment.startswith("**[Critical] · security** Null check missing.")
    assert "**Recommended fix:**\nAdd a guard clause." in comment
    assert "**Failure scenario:** Passing null crashes the handler." in comment
    assert _format_comment({"summary": "old-style finding"}).startswith("**[Normal]** old-style finding")

    print("selftest ok")


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        _selftest()
    elif len(sys.argv) >= 3 and sys.argv[1] == "fetch":
        fetch(sys.argv[2])
    elif len(sys.argv) >= 4 and sys.argv[1] == "post":
        post(sys.argv[2], sys.argv[3])
    else:
        sys.exit(__doc__)
