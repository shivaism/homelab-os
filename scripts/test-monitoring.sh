#!/usr/bin/env bash
# Unit tests for monitoring, alerting, and service helpers:
#   - homelab-health (gotohp status JSON non-corruption + Type=oneshot activating detection)
#   - homelab-notify (ntfy URL via -K stdin, invalid topic rejected)
#   - homelab-digest (single-read, valid and invalid date handling)
#   - homelab-boot-report (keeps previous booted-digest when notify fails)
#   - vaultwarden-signups (fails closed when data disk is unmounted)
#   - agent-status & agent-journal (rejects options/invalid unit names)
#
# Usage: scripts/test-monitoring.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
libexec="$repo/rootfs/usr/libexec/homelab"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/health-dir" "$work/health-state" \
    "$work/alerting" "$work/secrets" "$work/gotohp-state" "$work/data"

printf 'example.com\n' > "$work/health-dir/cert-host"
: > "$work/health-dir/expected-drives"
: > "$work/health-dir/expected-backups"
: > "$work/health-dir/probes"

# Stubs for homelab-health
cat > "$work/bin/mountpoint" <<'EOF'
#!/bin/bash
[ "${STUB_MOUNTED:-1}" = 1 ]
EOF
cat > "$work/bin/df" <<'EOF'
#!/bin/bash
printf 'Use%%\n 42%%\n'
EOF
cat > "$work/bin/smartctl" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$work/bin/systemctl" <<'EOF'
#!/bin/bash
case "$*" in
    *"--failed"*) exit 0 ;;
    *"ActiveState"*"homelab-gotohp-upload.service"*) echo "${STUB_GOTOHP_STATE:-inactive}" ;;
    *"is-active"*"github-export.timer"*) exit 1 ;;
    *) exit 0 ;;
esac
EOF
cat > "$work/bin/timeout" <<'EOF'
#!/bin/bash
shift
exec "$@"
EOF
cat > "$work/bin/openssl" <<'EOF'
#!/bin/bash
case "$1" in
    s_client) echo "DUMMY CERT" ;;
    x509)
        case "$*" in
            *-enddate*) echo "notAfter=Dec 31 23:59:59 2099 GMT" ;;
            *-checkend*) exit 0 ;;
        esac
        ;;
esac
EOF
cat > "$work/bin/logger" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$work/bin/date" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-d" ] && [ "${3:-}" = "+%s" ]; then
    python3 -c 'import datetime, sys; print(int(datetime.datetime.fromisoformat(sys.argv[1]).timestamp()))' "$2" 2>/dev/null || exit 1
    exit 0
fi
exec /bin/date "$@"
EOF
cat > "$work/bin/curl" <<'EOF'
#!/bin/bash
printf 'argv: %s\n' "$*" >> "$CURL_LOG"
exit 0
EOF
cat > "$work/bin/notify-stub" <<'EOF'
#!/bin/bash
printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$NOTIFY_LOG"
exit "${NOTIFY_RC:-0}"
EOF
chmod +x "$work/bin/"*

# --- Test 1: homelab-health check_gotohp does not corrupt upload-status.json and detects Type=oneshot activating ---
gotohp_json="$work/gotohp-state/upload-status.json"
printf '{"state":"running","started":"2026-01-01T00:00:00","updated":"2026-01-01T00:00:00","files_done":5,"files_total":100,"files_failed":0}\n' > "$gotohp_json"
before_json="$(cat "$gotohp_json")"

NOTIFY_LOG="$work/notify.log"
CURL_LOG="$work/curl.log"
: > "$NOTIFY_LOG"
: > "$CURL_LOG"

PATH="$work/bin:$PATH" \
STUB_GOTOHP_STATE=activating \
NOTIFY_LOG="$NOTIFY_LOG" \
CURL_LOG="$CURL_LOG" \
HOMELAB_LIB="$libexec/lib.sh" \
HOMELAB_HEALTH_STATE="$work/health-state" \
HOMELAB_NOTIFY="$work/bin/notify-stub" \
HOMELAB_HEALTH_DIR="$work/health-dir" \
HOMELAB_ALERTING_DIR="$work/alerting" \
HOMELAB_SECRETS_DIR="$work/secrets" \
HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
HOMELAB_DATA_ROOT="$work/data" \
    "$libexec/homelab-health"

after_json="$(cat "$gotohp_json")"
[ "$before_json" = "$after_json" ] || fail "homelab-health modified upload-status.json: $after_json"
grep -q 'mirror job:' "$work/health-state/status.txt" || fail "mirror job note missing from status.txt"
grep -q 'completed no file for' "$NOTIFY_LOG" || fail "stalled gotohp alert did not fire while unit was activating"

# --- Test 2: homelab-notify keeps ntfy-topic out of curl argv and rejects empty topic ---
printf 'super-secret-topic\n' > "$work/alerting/ntfy-topic"
: > "$CURL_LOG"
PATH="$work/bin:$PATH" CURL_LOG="$CURL_LOG" HOMELAB_ALERTING_DIR="$work/alerting" \
    "$libexec/homelab-notify" low "Test title" "Test body"
if grep -q 'super-secret-topic' "$CURL_LOG"; then
    fail "ntfy-topic leaked into curl argv"
fi
: > "$work/alerting/ntfy-topic"
if PATH="$work/bin:$PATH" CURL_LOG="$CURL_LOG" HOMELAB_ALERTING_DIR="$work/alerting" \
    "$libexec/homelab-notify" low "Test title" "Test body" 2>/dev/null; then
    fail "homelab-notify should fail when ntfy-topic is empty"
fi
rm -f "$work/alerting/ntfy-topic"

# --- Test 3: homelab-digest leaves subject undated on invalid date ---
printf 'Checked not-a-date 00:00 UTC\n  ✅ all good\n' > "$work/digest-status.txt"
: > "$NOTIFY_LOG"
NOTIFY_LOG="$NOTIFY_LOG" HOMELAB_HEALTH_STATUS="$work/digest-status.txt" \
    HOMELAB_NOTIFY="$work/bin/notify-stub" "$libexec/homelab-digest"
grep -q $'^default\tWeekly Report\t' "$NOTIFY_LOG" || fail "expected undated Weekly Report subject"

# --- Test 4: homelab-boot-report preserves booted-digest when notify fails ---
cat > "$work/bin/bootc" <<'EOF'
#!/bin/bash
printf '{"status":{"booted":{"image":{"imageDigest":"sha256:bbbbbbbbbbbbbbbbbbbbbbbb"}}}}\n'
EOF
chmod +x "$work/bin/bootc"
mkdir -p "$work/boot-state"
printf 'sha256:aaaaaaaaaaaaaaaaaaaaaaaa\n' > "$work/boot-state/booted-digest"
PATH="$work/bin:$PATH" NOTIFY_LOG="$NOTIFY_LOG" NOTIFY_RC=1 \
    HOMELAB_LIB="$libexec/lib.sh" \
    HOMELAB_HEALTH_STATE="$work/boot-state" \
    HOMELAB_NOTIFY="$work/bin/notify-stub" \
    "$libexec/homelab-boot-report"
[ "$(cat "$work/boot-state/booted-digest")" = "sha256:aaaaaaaaaaaaaaaaaaaaaaaa" ] \
    || fail "homelab-boot-report overwrote booted-digest despite notify failure"

# --- Test 5: vaultwarden-signups fails closed when data disk is unmounted ---
if PATH="$work/bin:$PATH" STUB_MOUNTED=0 "$libexec/vaultwarden-signups" "$work/vw.env"; then
    fail "vaultwarden-signups should exit non-zero when /var/srv/data is not mounted"
fi
[ ! -e "$work/vw.env" ] || fail "vaultwarden-signups wrote env file despite unmounted disk"

# --- Test 6: agent-status & agent-journal reject options and bad unit names ---
if "$libexec/agent-status" --host=evil.example 2>/dev/null; then
    fail "agent-status accepted --host flag"
fi
if "$libexec/agent-status" foo bar 2>/dev/null; then
    fail "agent-status accepted multiple arguments"
fi
if "$libexec/agent-journal" -u -f 2>/dev/null; then
    fail "agent-journal accepted -f as unit name"
fi

echo "PASS: all monitoring and service helper checks passed"
