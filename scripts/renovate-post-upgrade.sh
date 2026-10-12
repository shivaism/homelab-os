#!/usr/bin/env bash
# Renovate post-upgrade hook. Renovate runs it for every upgrade on the branch,
# so it only acts on the dependency it knows how to update.
#
# Usage: scripts/renovate-post-upgrade.sh <depName> <newValue>
set -euo pipefail

dep_name="${1:?usage: renovate-post-upgrade.sh <depName> <newValue>}"
new_value="${2:?usage: renovate-post-upgrade.sh <depName> <newValue>}"

case "$dep_name" in
  getsops/sops)
    exec "$(dirname "$0")/bump-sops.sh" "$new_value"
    ;;
  *)
    echo "no post-upgrade step for ${dep_name}; nothing to do"
    ;;
esac
