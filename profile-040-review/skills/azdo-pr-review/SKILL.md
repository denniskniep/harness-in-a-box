---
name: azdo-pr-review
description: "Review an Azure DevOps pull request: fetch existing PR comments/metadata, run /review with that context, then post the findings back to the PR as line comments. Trigger when the user gives an Azure DevOps PR URL (dev.azure.com or *.visualstudio.com /_git/.../pullrequest/N) and asks to review it."
argument-hint: "<azure-devops-pr-url>"
allowed-tools:
  - Read
  - Write
  - Bash
  - Skill
---

<objective>
Given an Azure DevOps PR URL, pull its existing review comments and branch metadata, run the
`/review` skill with that context so it doesn't repeat known findings, then post each new
finding back to the PR as an inline comment.
</objective>

<context>
Assumes the current working directory is the checked-out repository for the PR (the diff
`/review` inspects is whatever is on disk / in git, not fetched from Azure DevOps).

Auth: set `AZURE_DEVOPS__PAT` in the environment to a PAT with
Code (Read & Write) scope before running.

Script: `/sandbox/.claude/skills/azdo-pr-review/scripts/azdo_pr.py` (stdlib-only Python, no `az` CLI or extra deps needed).
</context>

<flow>
1. **Fetch existing PR data.**
   ```
   python3 scripts/azdo_pr.py fetch "<pr-url>"
   ```
   Writes `.pr/<pr-id>-existing-<timestamp>.json` (plain overwrite semantics — no merge with
   older snapshots) containing `pr` metadata (title, sourceBranch, targetBranch, status) and
   `comments` (existing threads: file, line, status, author, content). Prints the path written.

2. **Run `/review` with that context.** Invoke the `review` skill, telling it about the PR's
   source/target branch (from step 1's `pr.sourceBranch`/`pr.targetBranch`) and pointing it at
   the existing-comments file so it treats those as already-known/handled and focuses on new
   issues. Instruct it to write its findings to `.pr/<pr-id>-review-<timestamp>.json` as a JSON
   array of objects shaped exactly like:

   ```json
   [
     {
       "file": "path/to/File.java",
       "line": 26,
       "summary": "...",
       "failure_scenario": "..."
     }
   ]
   ```

   If `/review` doesn't natively write that file, write it yourself from its findings after it
   returns — same array shape, `file` relative to repo root, `line` a single 1-indexed number.

3. This is a PR in a Azure DevOps repo, not GitHub — gh pr won't work.

4. **Post findings to Azure DevOps.**
   ```
   python3 scripts/azdo_pr.py post "<pr-url>" .pr/<pr-id>-review-<timestamp>.json
   ```
   Creates one new comment thread per finding, anchored to `file`:`line` on the PR's latest
   iteration. Prints the created thread id per finding — report these back to the user.
   </flow>

<notes>
- If step 2 finds nothing new, skip step 3 and say so — don't post an empty-findings run.
- `post` anchors comments using the *current* diff on disk via the PR's latest iteration; if
  the local checkout is behind the PR's actual latest push, line numbers can drift. Re-fetch /
  pull first if unsure.
</notes>
