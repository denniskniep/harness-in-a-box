#!/usr/bin/env bash
# Layered onto the image and run inside the sandbox before the main shell.
# Use to re-enable a plugin profile-999-end disabled, or other one-time
# container-start setup.
set -euo pipefail

# /sandbox/.local/bin/claude plugin enable my-plugin
# /sandbox/activate-skills.sh "my-skill"
