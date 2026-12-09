#!/usr/bin/env bash
set -euo pipefail

while IFS= read -r s; do
    /sandbox/activate-skills.sh "$s"
done < /sandbox/.matt-skills
