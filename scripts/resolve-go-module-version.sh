#!/usr/bin/env bash
# Prints the highest stable version of a Go module that has been published for at least
# GO_MIN_AGE_DAYS (default 7). Publish times come from the Go module proxy, so this works for
# repos that publish tags without GitHub releases. In GitHub Actions the result is written to
# $GITHUB_OUTPUT as `version=<tag>`; otherwise it is printed to stdout.
#
# Usage: GO_MODULE=github.com/owner/name scripts/resolve-go-module-version.sh
#
# Only vX.Y.Z versions are considered. Test overrides (see scripts/test-resolve-go-module-version.sh):
# GO_PROXY_URL replaces https://proxy.golang.org (file:// is fine), and GO_NOW_EPOCH fixes the clock.
set -euo pipefail

module="${GO_MODULE:?GO_MODULE must be set to the module path}"
proxy="${GO_PROXY_URL:-https://proxy.golang.org}"
min_age_days="${GO_MIN_AGE_DAYS:-7}"
now_epoch="${GO_NOW_EPOCH:-$(date +%s)}"

die() {
    echo "resolve-go-module-version: $*" >&2
    exit 1
}

fetch() {
    curl --proto '=https,file' --proto-redir '=https,file' --retry 5 --retry-delay 10 -fsSL "$1"
}

cutoff=$(( now_epoch - min_age_days * 86400 ))
list="$(fetch "$proxy/$module/@v/list")" || die "could not list versions of $module"

best=""
while IFS= read -r v; do
    [[ "$v" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    published="$(fetch "$proxy/$module/@v/$v.info" | jq -r '.Time')" || die "could not read $v.info"
    published_epoch="$(date -u -d "$published" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$published" +%s)" ||
        die "could not parse the publish time of $v"
    [ "$published_epoch" -le "$cutoff" ] || continue
    if [ -z "$best" ] || [ "$(printf '%s\n%s\n' "$best" "$v" | sort -V | tail -n 1)" = "$v" ]; then
        best="$v"
    fi
done <<< "$list"

[ -n "$best" ] || die "no $module release at least ${min_age_days}d old"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "version=$best" >> "$GITHUB_OUTPUT"
else
    echo "$best"
fi
