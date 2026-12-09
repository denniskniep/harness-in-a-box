#!/usr/bin/env bash
set -euo pipefail

# claude.sh can't pass --upload alongside a trailing command on
# `sandbox create`, so uploads (including claude-settings-extra.json) are
# staged into a host tmp dir bind-mounted here instead; copy everything to
# its real target path before anything else (including pre-entrypoint.d
# scripts, which may depend on an uploaded file) runs.
if [ -d /sandbox/.upload-staging ]; then
    while IFS= read -r -d '' f; do
        dest="/${f#/sandbox/.upload-staging/}"
        mkdir -p "$(dirname "$dest")"
        cp "$f" "$dest"
    done < <(find /sandbox/.upload-staging -mindepth 1 -type f -print0)
fi

if [ -d /sandbox/pre-entrypoint.d ]; then
    for script in /sandbox/pre-entrypoint.d/*.sh; do
        [ -f "$script" ] && bash "$script"
    done
fi

# Always-on base plugins (installed by install-skills.sh, not profile-gated)
# were disabled by Dockerfile.end at the end of the image build; re-enable
# them unconditionally here since no profile pre-entrypoint.sh covers them.
/sandbox/enable-plugin.sh security-guidance
/sandbox/enable-plugin.sh ponytail

# Clean architecture / SOLID guidance skill: same always-on treatment as the
# plugins above (see profile-000-begin/Dockerfile) -- active in every sandbox
# regardless of language profile, not just profile-050-go/profile-070-java.
/sandbox/activate-skills.sh "clean-architecture"

mkdir -p /sandbox/logs

unset NODE_USE_ENV_PROXY

# Change to Workingdir
cd "/sandbox/development/$PROJECT_NAME"

# Pre-accept the folder-trust dialog for the workdir and every other mount the
# user chose to expose (config.yaml mounts). Everything in this sandbox is
# user-supplied by definition, so there is nothing else for them to review.
python3 - <<'EOF'
import json, os, re
p = '/sandbox/.claude.json'
d = json.load(open(p)) if os.path.isfile(p) else {}
projects = d.setdefault('projects', {})
dirs = {os.getcwd()}
for line in open('/proc/self/mountinfo'):
    mnt = re.sub(r'\\([0-7]{3})', lambda m: chr(int(m.group(1), 8)), line.split()[4])
    if mnt == '/sandbox' or mnt.startswith('/sandbox/'):
        while mnt.startswith('/sandbox') and os.path.isdir(mnt):
            dirs.add(mnt)
            mnt = os.path.dirname(mnt)
for path in dirs:
    projects.setdefault(path, {})['hasTrustDialogAccepted'] = True
json.dump(d, open(p, 'w'), indent=2)
EOF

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

# Restore the model last selected in this workdir. The sidecar lives in the
# .claude/projects volume (per-workdir), so it survives sandbox recreation;
# the PostModelSwitch hook in claude-settings.json keeps it up to date.
if [ -s /sandbox/.claude/projects/.last-model ] && [ -f /sandbox/.claude/settings.json ]; then
    python3 - "$(cat /sandbox/.claude/projects/.last-model)" <<'EOF'
import json, sys
p = '/sandbox/.claude/settings.json'
d = json.load(open(p))
d['model'] = sys.argv[1]
json.dump(d, open(p, 'w'), indent=2)
EOF
fi

# Virtual GTK GUI (only present when the playwright profile is layered in)
if command -v Xvfb &>/dev/null; then
    Xvfb :99 -screen 0 1024x768x24 -ac +extension GLX +render -noreset > /sandbox/logs/xvfb.log 2>&1 &
fi

git config --global --add safe.directory "/sandbox/development/$PROJECT_NAME"

exec "$@"
