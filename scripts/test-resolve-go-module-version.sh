#!/usr/bin/env bash
# Tests scripts/resolve-go-module-version.sh against a fixture Go proxy and a fixed clock.
set -euo pipefail

cd "$(dirname "$0")/.."
script="scripts/resolve-go-module-version.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mod="example.com/plugin"
root="$work/proxy/$mod/@v"
mkdir -p "$root"

# Fixed clock: 2026-12-01T00:00:00Z. With a 7-day cooldown, the cutoff is 2026-11-24T00:00:00Z.
now=1796083200

printf 'v0.2.1\nv0.2.3\nv0.2.4\nv0.3.0-rc.1\nv0.10.0\nv0.2.10\n' > "$root/list"
printf '{"Version":"v0.2.1","Time":"2026-01-10T00:00:00Z"}\n' > "$root/v0.2.1.info"
printf '{"Version":"v0.2.3","Time":"2026-03-01T00:00:00Z"}\n' > "$root/v0.2.3.info"
printf '{"Version":"v0.2.4","Time":"2026-11-20T00:00:00Z"}\n' > "$root/v0.2.4.info"
printf '{"Version":"v0.10.0","Time":"2026-11-30T00:00:00Z"}\n' > "$root/v0.10.0.info"
printf '{"Version":"v0.2.10","Time":"2026-02-01T00:00:00Z"}\n' > "$root/v0.2.10.info"
printf '{"Version":"v0.3.0-rc.1","Time":"2026-01-01T00:00:00Z"}\n' > "$root/v0.3.0-rc.1.info"

export GO_MODULE="$mod" GO_PROXY_URL="file://$work/proxy" GO_NOW_EPOCH="$now"

# 1. v0.10.0 is too new, v0.2.4 is the highest mature stable version. Sorting is semantic, so v0.2.10
#    would win over v0.2.4 if it were old enough; it is 2026-02-01, so it is the mature winner.
got="$(GITHUB_OUTPUT='' "$script")" || fail "resolver failed"
[ "$got" = "v0.2.10" ] || fail "expected v0.2.10 (highest mature stable), got '$got'"

# 2. GITHUB_OUTPUT gets a version= line.
out="$work/github-output"
GITHUB_OUTPUT="$out" "$script" >/dev/null || fail "resolver failed when writing GITHUB_OUTPUT"
grep -qx 'version=v0.2.10' "$out" || fail "GITHUB_OUTPUT missing version=v0.2.10: $(cat "$out")"

# 3. A 365-day cooldown leaves nothing mature enough: fail.
if GO_MIN_AGE_DAYS=365 GITHUB_OUTPUT='' "$script" >/dev/null 2>&1; then
    fail "resolver succeeded with no mature version"
fi

# 4. Missing module: fail.
if GO_PROXY_URL="file://$work/missing" GITHUB_OUTPUT='' "$script" >/dev/null 2>&1; then
    fail "resolver succeeded with a missing proxy listing"
fi

echo "PASS: resolve-go-module-version picks the highest mature stable version"
