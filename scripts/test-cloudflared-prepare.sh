#!/usr/bin/env bash
# Checks that cloudflared-prepare renders the access-gated ingress rule only when valid
# Cloudflare Access settings exist, and fails closed (drops the rule) otherwise.
# Usage: scripts/test-cloudflared-prepare.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/homelab/cloudflared-prepare"
ingress="$repo/rootfs/usr/share/homelab/cloudflared/ingress.yml"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

printf '{"AccountTag":"a","TunnelSecret":"s","TunnelID":"11111111-2222-3333-4444-555555555555"}\n' > "$work/cloudflared.json"
aud="$(printf 'ab%.0s' $(seq 1 32))"

render() {
    rm -rf "$work/run"
    CREDENTIALS_DIRECTORY="$work" CLOUDFLARED_RUN_DIR="$work/run" \
        CLOUDFLARED_INGRESS_FILE="$ingress" CLOUDFLARED_ACCESS_ENV="$work/access.env" \
        bash "$script" 2> "$work/err"
    # The rendered file is mode 0400.
    cat "$work/run/config.yml"
}

# 1. No settings file: the dashboard rule is gone, the rest stay, and the catch-all is last.
rm -f "$work/access.env"
out="$(render)"
printf '%s\n' "$out" | grep -q 'hostname: dashboard.shiva.co' && fail "dashboard rule kept without Access settings"
printf '%s\n' "$out" | grep -q '@ACCESS_' && fail "placeholder leaked into the config"
printf '%s\n' "$out" | grep -q 'BEGIN access-gated' && fail "marker leaked into the config"
for h in vault keep read; do
    printf '%s\n' "$out" | grep -q "hostname: $h.shiva.co" || fail "$h rule missing"
done
[ "$(printf '%s\n' "$out" | grep -E '^[[:space:]]+(- )?service:' | tail -n 1 | awk '{print $NF}')" = http_status:404 ] \
    || fail "catch-all is not last"
grep -q 'no valid Cloudflare Access settings' "$work/err" || fail "no warning logged"

# 2. Malformed settings fail closed too.
printf 'ACCESS_TEAM_NAME=myteam\nACCESS_AUD_TAG=nothex\n' > "$work/access.env"
out="$(render)"
printf '%s\n' "$out" | grep -q 'hostname: dashboard.shiva.co' && fail "dashboard rule kept with a bad AUD tag"
printf 'ACCESS_TEAM_NAME=bad team;x\nACCESS_AUD_TAG=%s\n' "$aud" > "$work/access.env"
out="$(render)"
printf '%s\n' "$out" | grep -q 'hostname: dashboard.shiva.co' && fail "dashboard rule kept with a bad team name"

# 3. Valid settings: the rule is present with the values filled in.
printf 'ACCESS_TEAM_NAME=myteam\nACCESS_AUD_TAG="%s"\n' "$aud" > "$work/access.env"
out="$(render)"
printf '%s\n' "$out" | grep -q 'hostname: dashboard.shiva.co' || fail "dashboard rule missing with valid settings"
printf '%s\n' "$out" | grep -q 'required: true' || fail "access.required missing"
printf '%s\n' "$out" | grep -q 'teamName: "myteam"' || fail "team name not filled in"
printf '%s\n' "$out" | grep -qF -- "- \"$aud\"" || fail "AUD tag not filled in"
printf '%s\n' "$out" | grep -q '@ACCESS_' && fail "placeholder left in the config"
printf '%s\n' "$out" | grep -q 'tunnel: 11111111-2222-3333-4444-555555555555' || fail "tunnel id missing"

echo "PASS cloudflared-prepare access gating"
