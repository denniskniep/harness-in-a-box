FROM openshell-sandbox-base

USER 1000

# -------------
# GSD  (https://github.com/open-gsd/gsd-core)
# -------------

RUN npx @opengsd/gsd-core@1.9.0 --claude --global
RUN /sandbox/deactivate-skills.sh "gsd"
RUN /sandbox/deactivate-agents.sh "gsd"


