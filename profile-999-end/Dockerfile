FROM openshell-sandbox-base

USER 1000

COPY --chown=1000:1000  entrypoint.sh /sandbox/entrypoint.sh

COPY --chown=1000:1000  install-skills.sh /sandbox/install-skills.sh
RUN /sandbox/install-skills.sh


COPY --chown=1000:1000  claude-config.json /sandbox/.claude.json
COPY --chown=1000:1000  claude-CLAUDE.md /sandbox/.claude/CLAUDE.md

COPY --chown=1000:1000  claude-statusline.sh /sandbox/.claude/statusline.sh

# Final step of the docker pipeline: disable every plugin baked in by the
# base image and every profile layer. A plugin is inert until the active
# profile's pre-entrypoint.sh (see profile-*/pre-entrypoint.sh) explicitly
# re-enables it at container start -- this keeps the image deterministic
# (all profiles always layered on) without exposing unactivated profiles'
# plugins.
RUN /sandbox/.local/bin/claude plugin disable --all