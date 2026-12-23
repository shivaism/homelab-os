#!/usr/bin/env bash
# Prints the newest stable version of an npm package that is at least NPM_MIN_AGE_DAYS (default 7)
# old. Newer versions must cool down first, so a bad upstream release is not adopted on the day it
# ships. In GitHub Actions the result is written to $GITHUB_OUTPUT as `version=<ver>`; otherwise it
# is printed to stdout.
#
# Usage: NPM_PACKAGE=leaflet [NPM_MAJOR=1] scripts/resolve-npm-version.sh
#
# Only stable X.Y.Z versions present in .versions are accepted (prereleases and unpublished entries
# that remain only in .time are skipped). When NPM_MAJOR is set, only versions in that major line
# are considered.
#
# Test overrides (see scripts/test-resolve-npm-version.sh): NPM_REGISTRY_URL replaces the npm
# registry packument URL (file:// is fine), and NPM_NOW_EPOCH fixes the clock.
set -euo pipefail

pkg="${NPM_PACKAGE:?NPM_PACKAGE must be set to an npm package name}"
registry_url="${NPM_REGISTRY_URL:-https://registry.npmjs.org/${pkg}}"
min_age_days="${NPM_MIN_AGE_DAYS:-7}"
major="${NPM_MAJOR:-}"
now_epoch="${NPM_NOW_EPOCH:-$(date +%s)}"

die() {
    echo "resolve-npm-version: $*" >&2
    exit 1
}

[[ "$min_age_days" =~ ^[0-9]+$ ]] || die "NPM_MIN_AGE_DAYS must be a non-negative integer"
[[ "$now_epoch" =~ ^[0-9]+$ ]] || die "NPM_NOW_EPOCH must be a non-negative integer"
if [ -n "$major" ] && ! [[ "$major" =~ ^[0-9]+$ ]]; then
    die "NPM_MAJOR must be a non-negative integer"
fi

# Fetch the full packument (do not request the abbreviated install metadata, which omits .time).
json="$(curl --proto '=https,file' --proto-redir '=https,file' --retry 5 --retry-delay 10 -fsSL "$registry_url")" ||
    die "could not fetch packument from $registry_url"

cutoff=$(( now_epoch - min_age_days * 86400 ))
# npm .time entries include fractional seconds (e.g. .403Z), which jq's fromdateiso8601 rejects.
version="$(printf '%s' "$json" | jq -r --argjson cutoff "$cutoff" --arg major "$major" '
    . as $doc
    | [ ($doc.versions // {} | keys[])
        | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
        | select($major == "" or startswith($major + "."))
        | . as $v
        | (($doc.time[$v] // "") | if type == "string" then sub("\\.[0-9]+Z$"; "Z") else "" end | try fromdateiso8601 catch null) as $pub
        | select($pub != null and $pub <= $cutoff)
        | $v ]
    | sort_by(split(".") | map(tonumber))
    | last // empty')" || die "could not parse the npm packument"

if [ -n "$major" ]; then
    [ -n "$version" ] || die "no stable $pkg ${major}.x release at least ${min_age_days}d old"
else
    [ -n "$version" ] || die "no stable $pkg release at least ${min_age_days}d old"
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "version=$version" >> "$GITHUB_OUTPUT"
else
    echo "$version"
fi
