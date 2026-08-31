---
name: azdo-pr-review
description: "Review an Azure DevOps pull request: fetch existing PR comments/metadata, run a sequential multi-perspective review (functionality, standard, clean-code/complexity, performance, breaking-changes, observability, test-coverage, security), then post findings back to the PR as line comments only after explicit user confirmation. Trigger when the user gives an Azure DevOps PR URL (dev.azure.com or *.visualstudio.com /_git/.../pullrequest/N) and asks to review it."
argument-hint: "<azure-devops-pr-url>"
allowed-tools:
  - Read
  - Write
  - Bash
  - Skill
  - Agent
  - AskUserQuestion
---

<objective>
Given an Azure DevOps PR URL, pull its existing review comments and branch metadata, run 8
review perspectives one after another (each a fresh subagent, so later perspectives see the
diff with clean context but also see what earlier perspectives already found), then post each
new finding back to the PR as an inline comment — but only after the user explicitly confirms.
</objective>

<context>
Assumes the current working directory is the checked-out repository for the PR (the diff every
perspective inspects is whatever is on disk / in git, not fetched from Azure DevOps).

Auth: set `AZURE_DEVOPS__PAT` in the environment to a PAT with Code (Read & Write) scope before
running.

Script: `/sandbox/.claude/skills/azdo-pr-review/scripts/azdo_pr.py` (stdlib-only Python, no `az`
CLI or extra deps needed).

This skill is language-agnostic. Test-coverage tooling is detected per-repo (see perspective 7);
static tools used elsewhere (`semgrep`, `lizard`) work across languages already. Whatever
language a given PR happens to be in is incidental — don't hardcode assumptions about it.
</context>

<flow>
1. **Fetch existing PR data.**
   ```
   python3 scripts/azdo_pr.py fetch "<pr-url>"
   ```
   Writes `.pr/<pr-id>-existing-<timestamp>.json` (plain overwrite semantics — no merge with
   older snapshots) containing `pr` metadata (title, sourceBranch, targetBranch, status) and
   `comments` (existing threads: file, line, status, author, content). Prints the path written.

2. **Detect repo stack once, cheaply** (no subagent needed — a few `ls`/`find -maxdepth 2`
   checks in the repo root for `pom.xml`, `build.gradle*`, `package.json`,
   `pyproject.toml`/`setup.py`/`requirements.txt`, `go.mod`). Note whatever's found — it's passed
   into every subagent's prompt as context, and drives which coverage command perspective 7 uses.

3. **Initialize the shared findings file** at `.pr/<pr-id>-review-<timestamp>.json`:

   ```json
   { "findings": [], "open_questions": [] }
   ```

   This file is the running memory across all 8 perspectives — every perspective's subagent
   reads it (via the path you give it) to avoid re-flagging what a previous perspective already
   caught, but perspectives never write to it themselves (see step 4c) — that keeps merges
   reliable.

4. **Run the 8 perspectives strictly in order, one subagent at a time** (never in parallel —
   each needs to see what came before). For each perspective below:

   a. Spawn one `Agent` call, foreground (`run_in_background: false`), general-purpose. Give it:
   - PR title, source branch, target branch (from step 1's `pr.*`)
   - the detected stack (step 2)
   - path to `.pr/<pr-id>-existing-<timestamp>.json` — tell it to skip anything already
     covered by an existing (non-resolved) comment thread
   - path to `.pr/<pr-id>-review-<timestamp>.json` — tell it to Read this first; it contains
     every finding/question from earlier perspectives, for context and dedup
   - any answered `open_questions` so far (see 4d) as clarified intent
   - instructions to determine the diff itself: `git diff origin/<target>...HEAD` (running
     `git fetch origin <target>` first if `origin/<target>` isn't available locally)
   - the perspective-specific instructions below
   - a writing-style requirement for every `description`, `failure_scenario`,
     `recommended_fix`, and `question` string: plain, simple language, per ASD-STE100
     (Simplified Technical English) and ISO 24495-1:2023 (Plain Language) — short sentences
     (~20 words max), one idea per sentence, active voice, common everyday words over jargon,
     no noun-stacking, no vague pronouns ("it"/"this" without a clear referent), spell out any
     technical term the reader needs on first use. Markdown is allowed (and encouraged for
     code snippets in `recommended_fix`) — it renders in the Azure DevOps comment.
   - a criticality scale each finding must be rated against, from the PR reviewer's point of
     view (how much this should block merging), not the abstract severity of the bug class:
     - **Critical** — will break production, causes data loss/corruption, or is an exploitable
       security hole. Should block the merge.
     - **High** — a real bug, security weakness, or reliability risk, but not immediately
       catastrophic. Should be fixed before or shortly after merging.
     - **Normal** — a genuine quality issue (missing test, unclear code, minor perf concern)
       worth fixing, not merge-blocking.
     - **NitPick** — style/preference/optional polish; the author can take it or leave it.
   - a hard requirement: **return ONLY a JSON object as your final answer**, no prose, shaped
     exactly as:
     ```json
     {
       "findings": [
         {
           "file": "...",
           "line": 1,
           "criticality": "Critical|High|Normal|NitPick",
           "description": "...",
           "recommended_fix": "...",
           "failure_scenario": "..."
         }
       ],
       "open_questions": [{ "question": "..." }]
     }
     ```
     (empty arrays if it found nothing to add; `failure_scenario` may be omitted if not
     applicable, e.g. for a NitPick)
   - explicit permission to find nothing: returning empty `findings`/`open_questions` is a
     completely normal, good outcome — most perspectives on most PRs should find nothing.
     Never invent a finding or question just to have something to say. Saying nothing beats
     posting something low-value or wrong.

   b. **Perspectives, in this order:**
   1. **Functionality & intent** — Determine what behavior change the PR is meant to
      accomplish from its title/description/diff. Only raise a finding for a clear mismatch
      between apparent intent and implementation. If you can't tell whether something (an
      edge case, a removed check, a changed default) is deliberate, don't guess — raise an
      open question instead.
   2. **Standard code review** — general correctness: bugs, null/exception handling,
      resource leaks, off-by-one errors, API misuse, deviations from existing repo
      conventions.
   3. **Clean code & complexity** — readability, duplication, naming, structure, AND
      complexity. Run `lizard` over the changed files (paths from
      `git diff --name-only origin/<target>...HEAD`) and flag functions it reports as overly
      complex, plus anything convoluted lizard's metric wouldn't catch.
   4. **Performance & scalability** — N+1 queries, unbounded loops/collections, quadratic-or-
      worse algorithms, unnecessary allocations/copies, blocking calls on hot paths.
   5. **Breaking changes & compatibility** — public API/interface signature changes,
      serialization/schema changes, config changes, removed/renamed endpoints — anything that
      could break existing callers or needs a migration/versioning note.
   6. **Observability & logging** — missing or excessive logging around new branches and
      error paths, wrong log levels, secrets/PII in logs, inconsistency with surrounding
      logging/metrics/tracing conventions.
   7. **Test coverage & edge cases** — using the detected stack from step 2, run the
      matching coverage command without modifying the project's build files:
      - Maven (`pom.xml`): `mvn org.jacoco:jacoco-maven-plugin:0.8.12:prepare-agent test org.jacoco:jacoco-maven-plugin:0.8.12:report`, read `target/site/jacoco/jacoco.xml`
      - Gradle (`build.gradle*`): `./gradlew test jacocoTestReport` if the jacoco plugin is
        already applied, else `./gradlew test`
      - npm (`package.json`): existing coverage script, else `npm test -- --coverage`
      - Python (`pyproject.toml`/`setup.py`/`requirements.txt`): `pytest --cov`
      - Go (`go.mod`): `go test ./... -cover`
      - none detected, or the command fails because the runtime isn't in this sandbox: skip
        execution, note the limitation as an open question, and fall back to static edge-case
        analysis of the diff only (nulls, empty collections, boundary values, error paths).
        Flag changed/new lines with no coverage and missing edge-case tests visible in the diff.

      This perspective is not just a coverage-number check. Regardless of what the coverage
      command reports (even 100% line coverage), separately read the diff and judge whether
      tests for the PR's core functionality actually exist: new/changed public functions,
      branches, and error paths need a test that asserts real behavior, not just one that
      executes the line. High coverage with only trivial/smoke assertions, or a changed
      code path with zero new/updated test, is still a finding — file it under this
      perspective regardless of the coverage tool's outcome.
   8. **Security** — run exactly `semgrep <changed-files>` over the changed files
      Search for OWASP-style findings, PLUS manual review for
      business-logic security issues static tools can't see (missing authz checks, IDOR,
      trust-boundary violations, privilege escalation paths). Only report genuine, PR-relevant
      issues — don't dump raw tool output.

   c. When the subagent returns, parse its JSON. Append its `findings` (tag each with
   `"perspective": "<name>"`) and `open_questions` (same tag, plus `"status": "open"`) onto
   the shared file's arrays yourself — read the current file, append, write it back. Never let
   a subagent write this file directly.

   d. **After every perspective** (not just functionality), check the shared file for
   `open_questions` with `"status": "open"`. If there are any, ask the user about them now
   (via `AskUserQuestion`, one at a time or grouped if closely related) before spawning the
   next perspective's subagent. Record the answer back onto that question's entry
   (`"status": "answered", "answer": "..."`) and include it as clarified intent in every
   subsequent perspective's prompt (step 4a).

5. **Summarize and confirm before posting.** Once all 8 perspectives are done, read the final
   `.pr/<pr-id>-review-<timestamp>.json`, present the user a consolidated summary grouped by
   criticality (Critical/High first) then perspective (counts + one-line gist of each finding),
   and explicitly ask via `AskUserQuestion` whether to post all of them, post a subset, or skip
   posting. Do not proceed to step 6 without an explicit yes.

6. **Post findings to Azure DevOps** (only after confirmation, and only the findings the user
   approved):
   ```
   python3 scripts/azdo_pr.py post "<pr-url>" .pr/<pr-id>-review-<timestamp>.json
   ```
   (If the user approved only a subset, write that subset to a separate file first and point
   `post` at it instead.) Creates one new comment thread per finding, anchored to `file`:`line`
   on the PR's latest iteration. Prints the created thread id per finding — report these back to
   the user.
   </flow>

<notes>
- If every perspective finds nothing new, skip steps 5-6 and say so — don't ask the user to
  confirm an empty post. A clean review with zero findings is a valid, good result, not a
  failure to find something.
- `post` anchors comments using the *current* diff on disk via the PR's latest iteration; if the
  local checkout is behind the PR's actual latest push, line numbers can drift. Re-fetch / pull
  first if unsure.
- This is a PR in an Azure DevOps repo, not GitHub — `gh pr` won't work.
</notes>
