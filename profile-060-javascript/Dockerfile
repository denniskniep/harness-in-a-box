FROM openshell-sandbox-base

USER root

# TypeScript/JavaScript language server binary for the typescript-lsp plugin.
# Pin typescript@6: TypeScript 7 (native port) dropped lib/tsserver.js, which
# typescript-language-server still requires at initialize. TS6 is the last
# JS-based release that ships it.
# eslint is the quality gate's fallback linter when a project hasn't installed
# its own; hooks prefer the project-local node_modules/.bin/eslint.
RUN npm install -g typescript-language-server typescript@6 eslint@9

USER 1000

# Quality gate hooks: eslint/tsc/npm-audit/semgrep over the whole npm package,
# mirroring the Go/Java/Rust profiles. See quality-defer-lib.sh.
COPY --chown=1000:1000 hooks/ /sandbox/.claude/hooks/

RUN /sandbox/.local/bin/claude plugin install typescript-lsp@claude-plugins-official
