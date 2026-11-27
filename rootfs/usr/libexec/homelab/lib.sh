#!/bin/bash
# Shared helpers sourced by homelab scripts under /usr/libexec/homelab.

# unit_busy <unit>: returns 0 while a systemd unit is active or transitioning
# (including Type=oneshot units, whose ActiveState is "activating" while running).
unit_busy() {
    case "$(systemctl show -p ActiveState --value "$1" 2>/dev/null || true)" in
        active|activating|deactivating|reloading) return 0 ;;
        *) return 1 ;;
    esac
}

# int_or_zero <value>: prints <value> if it is a non-negative integer, else 0.
int_or_zero() {
    case "${1:-}" in
        ''|*[!0-9]*) printf '0\n' ;;
        *) printf '%s\n' "$1" ;;
    esac
}

# booted_digest / staged_digest: read image digests unambiguously from bootc JSON.
booted_digest() {
    bootc status --json 2>/dev/null | jq -r '.status.booted.image.imageDigest // empty'
}

staged_digest() {
    bootc status --json 2>/dev/null | jq -r '.status.staged.image.imageDigest // empty'
}
