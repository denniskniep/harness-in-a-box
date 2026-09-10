---
description: Run every Java quality-check tool (crap4java, semgrep, spotbugs, pitest) over the whole repo, not just touched files.
allowed-tools: Bash(bash /sandbox/.claude/hooks/quality-check-java-all.sh)
---

## Full-codebase Java quality sweep

!`bash /sandbox/.claude/hooks/quality-check-java-all.sh`

Review the output above. For each module with findings, fix the root cause,
then tell the user which tools were clean and which still need work.
