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

booted_timestamp() {
    bootc status --json 2>/dev/null | jq -r '.status.booted.image.timestamp // empty'
}

# Shared journal auth-failure patterns and counters used by homelab-health and homelab-digest.
# shellcheck disable=SC2034
HOMELAB_VW_AUTH_RE='\[vaultwarden::api::(identity|core::accounts)\]\[ERROR\]'
HOMELAB_SSH_AUTH_RE='Failed (password|publickey)|Invalid user |not allowed because|Connection closed by invalid user|maximum authentication attempts'
HOMELAB_SMB_AUTH_RE='NT_STATUS_(WRONG_PASSWORD|LOGON_FAILURE|NO_SUCH_USER)|authentication for user .* FAILED'
HOMELAB_SUDO_AUTH_RE='authentication failure|command not allowed|NOT in sudoers'

_count_journal_matches() {
    local since="$1" pattern="$2" count
    shift 2
    if ! command -v journalctl >/dev/null 2>&1; then
        printf '0\n'
        return 0
    fi
    count="$({ journalctl "$@" --since "$since" --no-pager 2>/dev/null || true; } | grep -cE "$pattern" || true)"
    int_or_zero "$count"
}

count_vaultwarden_auth_failures() {
    _count_journal_matches "$1" "$HOMELAB_VW_AUTH_RE" SYSLOG_IDENTIFIER=systemd-vaultwarden
}

count_ssh_auth_failures() {
    _count_journal_matches "$1" "$HOMELAB_SSH_AUTH_RE" -u sshd.service
}

count_smb_auth_failures() {
    _count_journal_matches "$1" "$HOMELAB_SMB_AUTH_RE" -u smb.service
}

count_sudo_auth_failures() {
    _count_journal_matches "$1" "$HOMELAB_SUDO_AUTH_RE" SYSLOG_IDENTIFIER=sudo
}
