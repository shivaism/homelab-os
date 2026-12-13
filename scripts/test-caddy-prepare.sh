#!/usr/bin/env bash
# Checks that caddy-prepare creates the three host-only Caddy snippets with fail-closed
# defaults, never overwrites ones the host has edited, and keeps the photos login private.
# Usage: scripts/test-caddy-prepare.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/homelab/caddy-prepare"
caddyfile="$repo/rootfs/usr/share/homelab/caddy/Caddyfile"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

CADDY_CONFIG_DIR="$work/config" bash "$script" config

grep -q '@home remote_ip 127.0.0.1/32' "$work/config/caddy-allowed.caddyfile" || fail "home allow-list is not loopback-only"
grep -q '(lan_networks)' "$work/config/caddy-lan.caddyfile" || fail "lan snippet missing"
grep -q '@lan remote_ip 127.0.0.1/32' "$work/config/caddy-lan.caddyfile" || fail "lan allow-list is not loopback-only"
grep -q '(photos_auth)' "$work/config/caddy-photos-auth.caddyfile" || fail "photos auth snippet missing"
grep -q 'respond .* 403' "$work/config/caddy-photos-auth.caddyfile" || fail "photos auth does not fail closed by default"
[ -f "$work/config/caddy.env" ] || fail "caddy.env missing"
[ "$(mode "$work/config/caddy-photos-auth.caddyfile")" = 600 ] || fail "photos auth file is not 0600"
[ "$(mode "$work/config/caddy-lan.caddyfile")" = 644 ] || fail "lan file is not 0644"

# A second run leaves edited files alone.
printf '(lan_networks) {\n\t@lan remote_ip 192.0.2.0/24\n}\n' > "$work/config/caddy-lan.caddyfile"
# shellcheck disable=SC2016  # a literal placeholder hash, nothing should expand
printf '(photos_auth) {\n\tbasic_auth {\n\t\tshiva $2a$14$abc\n\t}\n}\n' > "$work/config/caddy-photos-auth.caddyfile"
CADDY_CONFIG_DIR="$work/config" bash "$script" config
grep -q '192.0.2.0/24' "$work/config/caddy-lan.caddyfile" || fail "an edited lan file was overwritten"
grep -q 'basic_auth' "$work/config/caddy-photos-auth.caddyfile" || fail "an edited photos auth file was overwritten"
[ "$(mode "$work/config/caddy-photos-auth.caddyfile")" = 600 ] || fail "photos auth file lost its 0600 mode"

# The Caddyfile uses the new snippets for exactly the sites that must stay off the VPN.
for site in router wifi photos; do
    awk -v s="handle @$site {" '$0 ~ s { f = 1 } f && /handle @(home|lan) \{/ { print $2; exit }' "$caddyfile" \
        | grep -qx '@lan' || fail "$site is not behind @lan in the Caddyfile"
done
grep -q 'import photos_auth' "$caddyfile" || fail "photos-review has no login import"
for f in lan.caddyfile photos-auth.caddyfile; do
    grep -q "/etc/caddy/$f" "$caddyfile" || fail "Caddyfile does not import $f"
    grep -q "/etc/caddy/$f" "$repo/rootfs/etc/containers/systemd/users/901/caddy.container" \
        || fail "caddy quadlet does not mount $f"
done

echo "PASS caddy-prepare lan and photos-auth snippets"
