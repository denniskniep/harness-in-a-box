#!/usr/bin/env bash
set -euo pipefail

if [ -d /sandbox/pre-entrypoint.d ]; then
    for script in /sandbox/pre-entrypoint.d/*.sh; do
        [ -f "$script" ] && bash "$script"
    done
fi

# Always-on base plugins (installed by install-skills.sh, not profile-gated)
# were disabled by Dockerfile.end at the end of the image build; re-enable
# them unconditionally here since no profile pre-entrypoint.sh covers them.
/sandbox/.local/bin/claude plugin enable security-guidance
/sandbox/.local/bin/claude plugin enable ponytail

# Clean architecture / SOLID guidance skill: same always-on treatment as the
# plugins above (see profile-000-begin/Dockerfile) -- active in every sandbox
# regardless of language profile, not just profile-050-go/profile-070-java.
/sandbox/activate-skills.sh "clean-architecture"

mkdir -p /sandbox/logs

unset NODE_USE_ENV_PROXY

# Change to Workingdir
cd "/sandbox/development/$PROJECT_NAME"

# Merge host-uploaded settings into image-baked settings.
# extra keys win (model, theme, env, etc.); image keys not in extra are preserved.
python3 - <<'EOF'
import json, os
SETTINGS = '/sandbox/.claude/settings.json'
EXTRA    = '/sandbox/claude-settings-extra.json'
if os.path.isfile(SETTINGS) and os.path.isfile(EXTRA):
    base  = json.load(open(SETTINGS))
    extra = json.load(open(EXTRA))
    base.update(extra)
    json.dump(base, open(SETTINGS, 'w'), indent=2)
EOF

# Virtual GTK GUI (only present when the playwright profile is layered in)
if command -v Xvfb &>/dev/null; then
    Xvfb :99 -screen 0 1024x768x24 -ac +extension GLX +render -noreset > /sandbox/logs/xvfb.log 2>&1 &
fi

git config --global --add safe.directory "/sandbox/development/$PROJECT_NAME"

exec "$@"
