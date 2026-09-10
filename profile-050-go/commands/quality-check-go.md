---
description: Run every Go quality-check tool (crap4go, golangci-lint, gosec, semgrep, gremlins) over the whole repo, not just touched files.
allowed-tools: Bash(bash /sandbox/.claude/hooks/quality-check-go-all.sh)
---

## Full-codebase Go quality sweep

!`bash /sandbox/.claude/hooks/quality-check-go-all.sh`

Review the output above. For each module with findings, fix the root cause,
then tell the user which tools were clean and which still need work.
