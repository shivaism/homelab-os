#!/usr/bin/env bash
# Tests scripts/resolve-npm-version.sh against a fixture npm packument and fixed clock.
set -euo pipefail

cd "$(dirname "$0")/.."
script="scripts/resolve-npm-version.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# Fixed clock: 2026-12-01T00:00:00Z. With a 7-day cooldown, the cutoff is 2026-11-24T00:00:00Z.
now=1796083200

cat > "$work/leaflet.json" <<'JSON'
{
  "name": "leaflet",
  "versions": {
    "1.9.4": {},
    "1.10.0": {},
    "1.10.1": {},
    "1.11.0-rc.1": {},
    "2.0.0": {}
  },
  "time": {
    "1.9.4": "2023-05-18T14:43:29.403Z",
    "1.10.0": "2026-11-20T12:00:00.123Z",
    "1.10.1": "2026-11-30T12:00:00.000Z",
    "1.11.0-rc.1": "2026-11-01T00:00:00.000Z",
    "1.99.0": "2026-10-01T00:00:00.000Z",
    "2.0.0": "2026-11-10T00:00:00.500Z"
  }
}
JSON

export NPM_PACKAGE=leaflet NPM_REGISTRY_URL="file://$work/leaflet.json" NPM_NOW_EPOCH="$now"

# 1. Mature 1.x beats 1.9.4 semantically; skips <7d 1.10.1, prerelease 1.11.0-rc.1,
#    mature 2.0.0 (major pinned), and unpublished 1.99.0 (present only in .time).
got="$(NPM_MAJOR=1 GITHUB_OUTPUT='' "$script")" || fail "resolver failed on fixture packument"
[ "$got" = "1.10.0" ] || fail "expected 1.10.0, got '$got'"

# 2. Unconstrained major picks mature 2.0.0.
got="$(NPM_MAJOR='' GITHUB_OUTPUT='' "$script")" || fail "resolver failed without NPM_MAJOR"
[ "$got" = "2.0.0" ] || fail "expected 2.0.0 without NPM_MAJOR, got '$got'"

# 3. GITHUB_OUTPUT receives version=1.10.0.
out="$work/github-output"
NPM_MAJOR=1 GITHUB_OUTPUT="$out" "$script" >/dev/null || fail "resolver failed writing GITHUB_OUTPUT"
grep -qx 'version=1.10.0' "$out" || fail "GITHUB_OUTPUT missing version=1.10.0: $(cat "$out")"

# 4. Longer cooldown selects older version.
got="$(NPM_MAJOR=1 NPM_MIN_AGE_DAYS=30 GITHUB_OUTPUT='' "$script")" || fail "resolver failed with 30-day cooldown"
[ "$got" = "1.9.4" ] || fail "expected 1.9.4 with 30-day cooldown, got '$got'"

# 5. Error paths: cooldown too long, missing feed, invalid NPM_MAJOR, unset NPM_PACKAGE.
if NPM_MAJOR=1 NPM_MIN_AGE_DAYS=3650 GITHUB_OUTPUT='' "$script" >/dev/null 2>&1; then
    fail "resolver succeeded with no mature release"
fi
if NPM_REGISTRY_URL="file://$work/missing.json" GITHUB_OUTPUT='' "$script" >/dev/null 2>&1; then
    fail "resolver succeeded with a missing packument"
fi
if NPM_MAJOR=abc GITHUB_OUTPUT='' "$script" >/dev/null 2>&1; then
    fail "resolver succeeded with invalid NPM_MAJOR"
fi
if env -u NPM_PACKAGE "$script" >/dev/null 2>&1; then
    fail "resolver succeeded without NPM_PACKAGE"
fi

# 6. Malformed .time entries do not crash jq.
cat > "$work/malformed.json" <<'JSON'
{
  "name": "leaflet",
  "versions": {
    "1.9.4": {},
    "1.10.0": {},
    "1.10.1": {}
  },
  "time": {
    "1.9.4": "2023-05-18T14:43:29.403Z",
    "1.10.0": "not-a-timestamp",
    "1.10.1": 12345
  }
}
JSON
got="$(NPM_MAJOR=1 NPM_REGISTRY_URL="file://$work/malformed.json" GITHUB_OUTPUT='' "$script")" \
    || fail "resolver crashed on malformed .time entries"
[ "$got" = "1.9.4" ] || fail "expected 1.9.4 on malformed .time fixture, got '$got'"

echo "PASS: resolve-npm-version picks the newest mature stable version"
