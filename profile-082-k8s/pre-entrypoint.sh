#!/usr/bin/env bash
set -euo pipefail

# holmes-config.yaml ships with kubernetes/* disabled so the toolset is
# inert until this profile is active.
yq -i '.toolsets."kubernetes/core".enabled = true' /sandbox/.holmes/config.yaml
yq -i '.toolsets."kubernetes/logs".enabled = true' /sandbox/.holmes/config.yaml


