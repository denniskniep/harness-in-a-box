FROM openshell-sandbox-base

USER 1000

# litefuse_hook.py depends on the litefuse compose app, so it only ships with this profile
COPY --chown=1000:1000 hooks/litefuse_hook.py /sandbox/.claude/hooks/litefuse_hook.py
