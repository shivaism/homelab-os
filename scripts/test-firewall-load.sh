#!/usr/bin/env bash
# Checks firewall-load with nft stubbed: the shipped rules load first, the override file is
# applied through stdin, and a broken override does not unload or fail the shipped rules.
# Usage: scripts/test-firewall-load.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/homelab/firewall-load"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "$work/nft" <<'EOF'
#!/bin/bash
# Records each call; with "-f -" also records stdin. NFT_FAIL_STDIN=1 makes the stdin load fail,
# NFT_FAIL_RULES=1 the shipped rules.
if [ "$1" = -f ] && [ "$2" = - ]; then
    { echo "stdin-load"; cat; echo "--end--"; } >> "$NFT_LOG"
    [ "${NFT_FAIL_STDIN:-0}" = 1 ] && exit 1
    exit 0
fi
echo "file-load $2" >> "$NFT_LOG"
[ "${NFT_FAIL_RULES:-0}" = 1 ] && exit 1
exit 0
EOF
chmod +x "$work/nft"
printf 'table inet homelab\n' > "$work/rules.nft"
export NFT_LOG="$work/log" HOMELAB_NFT="$work/nft" HOMELAB_FIREWALL_RULES="$work/rules.nft" \
    HOMELAB_FIREWALL_LOCAL="$work/local.nft" HOMELAB_FIREWALL_MARKER="$work/marker"

run() { : > "$NFT_LOG"; bash "$script" 2> "$work/err"; }

# 1. No override file, and an empty one: only the shipped rules are loaded.
run || fail "missing override failed"
[ "$(cat "$NFT_LOG")" = "file-load $work/rules.nft" ] || fail "missing override: $(cat "$NFT_LOG")"
: > "$work/local.nft"
run || fail "empty override failed"
grep -q stdin-load "$NFT_LOG" && fail "an empty override was loaded"

# 2. An override is applied after the shipped rules, through stdin.
printf 'flush set inet homelab allowed4\n' > "$work/local.nft"
run || fail "override load failed"
[ "$(sed -n 1p "$NFT_LOG")" = "file-load $work/rules.nft" ] || fail "shipped rules not first"
grep -qx 'stdin-load' "$NFT_LOG" || fail "override not applied through stdin"
grep -qx 'flush set inet homelab allowed4' "$NFT_LOG" || fail "override content not passed"
grep -q "file-load $work/local.nft" "$NFT_LOG" && fail "override was opened by nft itself"

# 3. A broken override is logged and skipped; the unit still succeeds.
NFT_FAIL_STDIN=1 run || fail "a broken override failed the unit"
grep -q 'has errors and was not applied' "$work/err" || fail "broken override not logged: $(cat "$work/err")"
[ -e "$work/marker" ] || fail "broken override left no marker for homelab-health"
run || fail "fixed override failed"
[ -e "$work/marker" ] && fail "marker survived a successful load"

# 4. Failing shipped rules fail the unit, and the override is not attempted.
if NFT_FAIL_RULES=1 run; then fail "failing shipped rules did not fail the unit"; fi
grep -q stdin-load "$NFT_LOG" && fail "override applied after the shipped rules failed"

echo "PASS firewall-load"
