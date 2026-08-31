#!/usr/bin/env bash
set -euo pipefail

# holmes-config.yaml ships with elasticsearch/data disabled so the toolset is
# inert until this profile is active.
yq -i '.toolsets."elasticsearch/data".enabled = true' /sandbox/.holmes/config.yaml
yq -i '.toolsets."elasticsearch/cluster".enabled = true' /sandbox/.holmes/config.yaml

holmes toolset refresh