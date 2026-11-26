#!/usr/bin/env bash
# Fails when the README has fallen behind the code it documents: every timer and path
# unit shipped in rootfs/etc/systemd/system must be named in README.md, and every site
# name the Caddyfile serves must appear in the README's Caddy table. The README names
# units in backticks and sites in plain text, so a fixed-string search covers both.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
readme="$repo/README.md"
missing=0

# The scheduled tasks table documents the timers, and the sync sections document the
# path units. A unit added without a README mention fails here.
while IFS= read -r -d '' unit; do
    name="$(basename "$unit")"
    if ! grep -qF -- "$name" "$readme"; then
        echo "README.md does not mention $name" >&2
        missing=1
    fi
done < <(find "$repo/rootfs/etc/systemd/system" -maxdepth 1 -type f \
    \( -name '*.timer' -o -name '*.path' \) -print0 | sort -z)

# One site per service name, so the README's Caddy table must list them all.
while IFS= read -r site; do
    if ! grep -qF -- "$site" "$readme"; then
        echo "README.md does not mention the Caddy site $site" >&2
        missing=1
    fi
done < <(grep -hoE 'host [a-z0-9.-]+\.shiva\.co' "$repo/rootfs/usr/share/homelab/caddy/Caddyfile" \
    | awk '{ print $2 }' | sort -u)

exit "$missing"
