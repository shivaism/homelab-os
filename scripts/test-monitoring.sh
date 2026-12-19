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

printf 'vault.example.com\n' > "$work/health-dir/cert-host"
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
    *"is-active"*"github-export.timer"*|*"is-active"*"homelab-drive-sync.timer"*) exit 1 ;;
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
# nft: the host firewall table is "loaded" unless STUB_NFT_RC says otherwise.
cat > "$work/bin/nft" <<'EOF'
#!/bin/bash
exit "${STUB_NFT_RC:-0}"
EOF
cat > "$work/bin/curl" <<'EOF'
#!/bin/bash
printf 'argv: %s\n' "$*" >> "$CURL_LOG"
prev=""
need_stdin=0
for a in "$@"; do
    if [ "$prev" = "-K" ] || [ "$prev" = "--config" ]; then
        if [ "$a" = "-" ]; then
            cat >> "${CURL_CONFIG_LOG:-/dev/null}"
        elif [ -r "$a" ]; then
            cat "$a" >> "${CURL_CONFIG_LOG:-/dev/null}"
        fi
        prev=""
        continue
    fi
    case "$a" in
        -K|--config) prev="$a" ;;
        --data-binary) need_stdin=1 ;;
    esac
done
if [ "$need_stdin" = 1 ]; then
    cat >> "${CURL_STDIN_LOG:-/dev/null}"
fi
case "$*" in
    *dns-query*)
        if [ -n "${STUB_DOH_JSON:-}" ]; then
            printf '%s\n' "$STUB_DOH_JSON"
        fi
        ;;
esac
exit 0
EOF
cat > "$work/bin/notify-stub" <<'EOF'
#!/bin/bash
printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$NOTIFY_LOG"
exit "${NOTIFY_RC:-0}"
EOF
if ! stat -c %Y "$work" >/dev/null 2>&1; then
    cat > "$work/bin/stat" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-c" ] && [ "${2:-}" = "%Y" ]; then
    /usr/bin/stat -f %m "$3"
    exit $?
fi
if [ "${1:-}" = "-c" ] && [ "${2:-}" = "%s" ]; then
    /usr/bin/stat -f %z "$3"
    exit $?
fi
exec /usr/bin/stat "$@"
EOF
fi
# ostree: `admin config-diff` prints the file named by STUB_OSTREE_DIFF (empty by default).
cat > "$work/bin/ostree" <<'EOF'
#!/bin/bash
[ "${STUB_OSTREE_RC:-0}" = 0 ] || exit "$STUB_OSTREE_RC"
[ -z "${STUB_OSTREE_DIFF:-}" ] || cat "$STUB_OSTREE_DIFF"
EOF
# findmnt: the filesystem type of /usr, empty when it is not a mount point.
cat > "$work/bin/findmnt" <<'EOF'
#!/bin/bash
printf '%s\n' "${STUB_USR_FSTYPE:-}"
EOF
# bootc: only `status --json`, with the booted image digest from STUB_DIGEST.
cat > "$work/bin/bootc" <<'EOF'
#!/bin/bash
printf '{"status":{"booted":{"image":{"imageDigest":"%s"}}}}\n' "${STUB_DIGEST:-sha256:one}"
EOF
cat > "$work/bin/journalctl" <<'EOF'
#!/bin/bash
exit 0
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
grep -q 'mirror:' "$work/health-state/status.txt" || fail "mirror note missing from status.txt"
grep -q 'completed no file for' "$NOTIFY_LOG" || fail "stalled gotohp alert did not fire while unit was activating"

# --- Test 1a: a missing host firewall table raises a high-priority alert ---
: > "$NOTIFY_LOG"
rm -rf "$work/health-state/alerts"
PATH="$work/bin:$PATH" \
STUB_NFT_RC=1 \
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
grep -q 'host firewall table (inet homelab) is not loaded' "$NOTIFY_LOG" || fail "missing firewall did not alert: $(cat "$NOTIFY_LOG")"
grep -q '^  ❌ host firewall: NOT loaded$' "$work/health-state/status.txt" || fail "missing firewall not shown as ❌: $(cat "$work/health-state/status.txt")"

# --- Test 1a2: skipped host-only firewall overrides (firewall-load's marker) raise a high alert ---
: > "$NOTIFY_LOG"
rm -rf "$work/health-state/alerts"
: > "$work/firewall-marker"
PATH="$work/bin:$PATH" \
HOMELAB_FIREWALL_MARKER="$work/firewall-marker" \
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
grep -q 'firewall-local.nft has errors and was not applied' "$NOTIFY_LOG" || fail "skipped firewall overrides did not alert: $(cat "$NOTIFY_LOG")"
grep -q '^  ❌ host firewall: local overrides NOT applied$' "$work/health-state/status.txt" || fail "skipped overrides not shown: $(cat "$work/health-state/status.txt")"
rm -f "$work/firewall-marker"

# --- Test 1e: /etc drift and /usr overlay checks ---
# The baseline is recorded on the first run, a later change alerts, --accept-etc-drift clears
# it, a new image starts a new baseline, and a writable /usr overlay alerts.
mkdir -p "$work/etc/ssh" "$work/etc/cron.d" "$work/etc-state"
printf 'PermitRootLogin no\n' > "$work/etc/ssh/sshd_config"
printf 'M    ssh/sshd_config\n' > "$work/diff-1"
etc_run() {
    : > "$NOTIFY_LOG"
    rm -rf "$work/etc-state/alerts"
    PATH="$work/bin:$PATH" \
    NOTIFY_LOG="$NOTIFY_LOG" \
    CURL_LOG="$CURL_LOG" \
    HOMELAB_LIB="$libexec/lib.sh" \
    HOMELAB_HEALTH_STATE="$work/etc-state" \
    HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" \
    HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" \
    HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" \
    HOMELAB_ETC_ROOT="$work/etc" \
    HOMELAB_ETC_IGNORE_FILE="$work/etc-ignore" \
        "$libexec/homelab-health" "$@"
}

STUB_OSTREE_DIFF="$work/diff-1" etc_run
[ -s "$work/etc-state/etc-baseline" ] || fail "no /etc baseline was recorded"
grep -q 'baseline recorded' "$work/etc-state/status.txt" || fail "the first run did not say it recorded a baseline"
if grep -q 'etc-drift\|/etc changed' "$NOTIFY_LOG"; then fail "the first run alerted: $(cat "$NOTIFY_LOG")"; fi

STUB_OSTREE_DIFF="$work/diff-1" etc_run
grep -q '/etc drift: none' "$work/etc-state/status.txt" || fail "an unchanged /etc was not reported as clean"
[ ! -s "$NOTIFY_LOG" ] || fail "an unchanged /etc alerted: $(cat "$NOTIFY_LOG")"

# The same listed file with different content, plus a new file.
printf 'PermitRootLogin yes\n' > "$work/etc/ssh/sshd_config"
printf 'A    cron.d/evil\n' | cat "$work/diff-1" - > "$work/diff-2"
printf '* * * * * root x\n' > "$work/etc/cron.d/evil"
STUB_OSTREE_DIFF="$work/diff-2" etc_run
grep -q '^high.*~ssh/sshd_config' "$NOTIFY_LOG" || fail "a changed file did not alert: $(cat "$NOTIFY_LOG")"
grep -q '+cron.d/evil' "$NOTIFY_LOG" || fail "a new file was not named: $(cat "$NOTIFY_LOG")"
if grep -q 'PermitRootLogin' "$NOTIFY_LOG"; then fail "the alert included file contents"; fi

# A pattern in the ignore file silences a path; a bad pattern does not.
printf '# comment\n^cron\\.d/\n' > "$work/etc-ignore"
STUB_OSTREE_DIFF="$work/diff-2" etc_run
if grep -q 'cron.d/evil' "$NOTIFY_LOG"; then fail "an ignored path was reported: $(cat "$NOTIFY_LOG")"; fi
grep -q '~ssh/sshd_config' "$NOTIFY_LOG" || fail "ignoring one path hid another"
printf '[unclosed\n' > "$work/etc-ignore"
STUB_OSTREE_DIFF="$work/diff-2" etc_run 2>/dev/null
grep -q '+cron.d/evil' "$NOTIFY_LOG" || fail "an invalid ignore pattern hid a change"
rm -f "$work/etc-ignore"

# Accepting takes the current state as the baseline.
STUB_OSTREE_DIFF="$work/diff-2" etc_run --accept-etc-drift >/dev/null
STUB_OSTREE_DIFF="$work/diff-2" etc_run
[ ! -s "$NOTIFY_LOG" ] || fail "an accepted change still alerted: $(cat "$NOTIFY_LOG")"

# A change the image caused (a new digest) is a new baseline, not an alert.
printf 'A    cron.d/other\n' > "$work/diff-3"
STUB_DIGEST=sha256:two STUB_OSTREE_DIFF="$work/diff-3" etc_run
[ ! -s "$NOTIFY_LOG" ] || fail "a new image alerted instead of starting a new baseline: $(cat "$NOTIFY_LOG")"
head -n 1 "$work/etc-state/etc-baseline" | grep -q 'image sha256:two' || fail "the baseline did not move to the new image"

# A failing ostree is said at low priority, not ignored and not urgent.
STUB_OSTREE_RC=1 etc_run
grep -q '^low.*config-diff' "$NOTIFY_LOG" || fail "a failing config-diff was not reported: $(cat "$NOTIFY_LOG")"

# A writable /usr overlay alerts; a plain mount does not.
STUB_USR_FSTYPE=overlay etc_run
grep -q '^high.*writable overlay' "$NOTIFY_LOG" || fail "a /usr overlay did not alert: $(cat "$NOTIFY_LOG")"
STUB_USR_FSTYPE=xfs etc_run
if grep -q 'overlay' "$NOTIFY_LOG"; then fail "a plain /usr alerted"; fi

# --- Test 1c: a blocked Miniflux PostgreSQL upgrade raises an alert ---
: > "$NOTIFY_LOG"
rm -rf "$work/health-state/alerts"
mkdir -p "$work/data/Apps/miniflux/postgres"
printf '18 1\n' > "$work/data/Apps/miniflux/postgres/upgrade-blocked"
PATH="$work/bin:$PATH" \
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
grep -q 'Miniflux PostgreSQL major upgrade failed' "$NOTIFY_LOG" || fail "blocked pg upgrade did not alert: $(cat "$NOTIFY_LOG")"
rm -f "$work/data/Apps/miniflux/postgres/upgrade-blocked"

# --- Test 1d: the weekly container update outcome ---
# A run with a failed update alerts with the container name, a clean run is only a summary line,
# and a last run more than 9 days ago alerts that the updates stopped.
cat > "$work/bin/journalctl" <<'EOF'
#!/bin/bash
case "$*" in
    *_UID=901*podman-auto-update.service*) cat "$STUB_UPDATE_LOG" ;;
esac
EOF
chmod +x "$work/bin/journalctl"
health_update_run() {
    : > "$NOTIFY_LOG"
    rm -rf "$work/health-state/alerts"
    PATH="$work/bin:$PATH" \
    NOTIFY_LOG="$NOTIFY_LOG" \
    CURL_LOG="$CURL_LOG" \
    STUB_UPDATE_LOG="$work/update.log" \
    HOMELAB_LIB="$libexec/lib.sh" \
    HOMELAB_HEALTH_STATE="$work/health-state" \
    HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" \
    HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" \
    HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" \
        "$libexec/homelab-health"
}
# update_log <age in seconds> <status of caddy>: a journal as `journalctl -o short-unix` prints it
update_log() {
    local t=$(($(date +%s) - $1))
    {
        printf '%s.100000 homelab podman[10]: UNIT             CONTAINER             IMAGE                      POLICY    UPDATED\n' "$t"
        printf '%s.100001 homelab podman[10]: caddy.service    1234abcd (caddy)      ghcr.io/example/caddy      registry  %s\n' "$t" "$2"
        printf '%s.100002 homelab podman[10]: other.service    5678ef01 (other)      docker.io/example/other    registry  false\n' "$t"
    } > "$work/update.log"
}
update_log 3600 failed
health_update_run
grep -q 'container update failed and was rolled back (caddy): caddy.service' "$NOTIFY_LOG" || fail "failed update did not alert: $(cat "$NOTIFY_LOG")"
update_log 3600 true
health_update_run
grep -q 'container update' "$NOTIFY_LOG" && fail "a clean update alerted: $(cat "$NOTIFY_LOG")"
grep -qF '✅ container updates (caddy): 1 updated in the last run' "$work/health-state/status.txt" || fail "missing update summary: $(cat "$work/health-state/status.txt")"
update_log $((10 * 86400)) true
health_update_run
grep -q 'Container updates have not run for 10 days (caddy)' "$NOTIFY_LOG" || fail "stale updates did not alert: $(cat "$NOTIFY_LOG")"
: > "$work/update.log"
health_update_run
grep -qi 'container update' "$NOTIFY_LOG" && fail "an empty journal alerted: $(cat "$NOTIFY_LOG")"
printf '#!/bin/bash\nexit 0\n' > "$work/bin/journalctl"
chmod +x "$work/bin/journalctl"

# --- Test 1b: activating gotohp with last week's "done" status does not fire a false stall alert ---
printf '{"state":"done","ok":true,"started":"2026-01-01T00:00:00","finished":"2026-01-01T00:05:00","files_total":0,"archive_total":24,"confirmed":24,"archive_removed":0,"uploaded":"0","skipped":"0","failed":"0"}\n' > "$gotohp_json"
: > "$NOTIFY_LOG"
rm -rf "$work/health-state/alerts"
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
[ ! -s "$NOTIFY_LOG" ] || fail "false gotohp-stalled alert fired on done status: $(cat "$NOTIFY_LOG")"
grep -q 'mirror: running, status unreadable' "$work/health-state/status.txt" \
    || fail "expected mirror: running, status unreadable note for pre-heartbeat done status"

# --- Test 2: homelab-notify passes ntfy-topic via -K (not argv), sends body on stdin, and rejects empty topic ---
printf 'super-secret-topic\n' > "$work/alerting/ntfy-topic"
CURL_CONFIG_LOG="$work/curl-config.log"
CURL_STDIN_LOG="$work/curl-stdin.log"
: > "$CURL_LOG"
: > "$CURL_CONFIG_LOG"
: > "$CURL_STDIN_LOG"
PATH="$work/bin:$PATH" CURL_LOG="$CURL_LOG" CURL_CONFIG_LOG="$CURL_CONFIG_LOG" \
    CURL_STDIN_LOG="$CURL_STDIN_LOG" HOMELAB_ALERTING_DIR="$work/alerting" \
    "$libexec/homelab-notify" low "Test title" "Test body"
[ -s "$CURL_LOG" ] || fail "homelab-notify did not invoke curl"
if grep -q 'super-secret-topic' "$CURL_LOG"; then
    fail "ntfy-topic leaked into curl argv"
fi
grep -q 'url = "https://ntfy.sh/super-secret-topic"' "$CURL_CONFIG_LOG" \
    || fail "curl did not receive ntfy topic URL via -K"
[ "$(cat "$CURL_STDIN_LOG")" = "Test body" ] || fail "curl did not receive message body on stdin"
# report (the weekly digest) never goes to ntfy: email only.
: > "$CURL_LOG"
PATH="$work/bin:$PATH" CURL_LOG="$CURL_LOG" CURL_CONFIG_LOG="$CURL_CONFIG_LOG" \
    CURL_STDIN_LOG="$CURL_STDIN_LOG" HOMELAB_ALERTING_DIR="$work/alerting" \
    "$libexec/homelab-notify" report "Weekly Report" "ssh login from 203.0.113.9"
[ -s "$CURL_LOG" ] && fail "the weekly report was sent to ntfy"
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
grep -q $'^report\tWeekly Report\t' "$NOTIFY_LOG" || fail "expected undated Weekly Report subject"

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

# --- Test 5: vaultwarden-signups & karakeep-signups/prepare ---
if PATH="$work/bin:$PATH" STUB_MOUNTED=0 "$libexec/vaultwarden-signups" "$work/vw.env"; then
    fail "vaultwarden-signups should exit non-zero when /var/srv/data is not mounted"
fi
[ ! -e "$work/vw.env" ] || fail "vaultwarden-signups wrote env file despite unmounted disk"

PATH="$work/bin:$PATH" VAULTWARDEN_DATA_MOUNT="$work/data" VAULTWARDEN_DB="$work/missing-vw.db" \
    "$libexec/vaultwarden-signups" "$work/vw.env"
grep -qx 'SIGNUPS_ALLOWED=true' "$work/vw.env" || fail "vaultwarden-signups should allow signups when db is absent"

if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 "$work/vw-empty.db" 'CREATE TABLE users (uuid TEXT PRIMARY KEY);'
    PATH="$work/bin:$PATH" VAULTWARDEN_DATA_MOUNT="$work/data" VAULTWARDEN_DB="$work/vw-empty.db" \
        "$libexec/vaultwarden-signups" "$work/vw.env"
    grep -qx 'SIGNUPS_ALLOWED=true' "$work/vw.env" || fail "vaultwarden-signups should allow signups with 0 users"

    sqlite3 "$work/vw-one.db" 'CREATE TABLE users (uuid TEXT PRIMARY KEY); INSERT INTO users (uuid) VALUES ("u1");'
    PATH="$work/bin:$PATH" VAULTWARDEN_DATA_MOUNT="$work/data" VAULTWARDEN_DB="$work/vw-one.db" \
        "$libexec/vaultwarden-signups" "$work/vw.env"
    grep -qx 'SIGNUPS_ALLOWED=false' "$work/vw.env" || fail "vaultwarden-signups should lock signups once a user exists"

    printf 'corrupt' > "$work/vw-bad.db"
    PATH="$work/bin:$PATH" VAULTWARDEN_DATA_MOUNT="$work/data" VAULTWARDEN_DB="$work/vw-bad.db" \
        "$libexec/vaultwarden-signups" "$work/vw.env"
    grep -qx 'SIGNUPS_ALLOWED=false' "$work/vw.env" || fail "vaultwarden-signups did not fail closed on corrupt db"
fi

if PATH="$work/bin:$PATH" STUB_MOUNTED=0 KARAKEEP_DATA_MOUNT="$work/data" "$libexec/karakeep-signups" "$work/kk.env"; then
    fail "karakeep-signups should exit non-zero when /var/srv/data is not mounted"
fi
[ ! -e "$work/kk.env" ] || fail "karakeep-signups wrote env file despite unmounted disk"

PATH="$work/bin:$PATH" KARAKEEP_DATA_MOUNT="$work/data" KARAKEEP_DB="$work/missing-karakeep.db" \
    "$libexec/karakeep-signups" "$work/kk.env"
grep -qx 'DISABLE_SIGNUPS=false' "$work/kk.env" || fail "karakeep-signups should allow signups when db.db is absent"

if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 "$work/kk-empty.db" 'CREATE TABLE "user" (id TEXT PRIMARY KEY);'
    PATH="$work/bin:$PATH" KARAKEEP_DATA_MOUNT="$work/data" KARAKEEP_DB="$work/kk-empty.db" \
        "$libexec/karakeep-signups" "$work/kk.env"
    grep -qx 'DISABLE_SIGNUPS=false' "$work/kk.env" || fail "karakeep-signups should allow signups with 0 users"

    sqlite3 "$work/kk-one.db" 'CREATE TABLE "user" (id TEXT PRIMARY KEY); INSERT INTO "user" (id) VALUES ("u1");'
    PATH="$work/bin:$PATH" KARAKEEP_DATA_MOUNT="$work/data" KARAKEEP_DB="$work/kk-one.db" \
        "$libexec/karakeep-signups" "$work/kk.env"
    grep -qx 'DISABLE_SIGNUPS=true' "$work/kk.env" || fail "karakeep-signups should lock signups once a user exists"
fi

mkdir -p "$work/kk-creds" "$work/kk-run"
printf 'NEXTAUTH_SECRET=test-nextauth-secret\nMEILI_MASTER_KEY=test-meili-master-key\nOPENAI_API_KEY=test-gemini-key\n' \
    > "$work/kk-creds/karakeep.env"
KARAKEEP_RUN_DIR="$work/kk-run" CREDENTIALS_DIRECTORY="$work/kk-creds" \
    "$libexec/karakeep-prepare"
grep -qx 'MEILI_MASTER_KEY=test-meili-master-key' "$work/kk-run/meili.env" \
    || fail "karakeep-prepare did not write MEILI_MASTER_KEY to meili.env"
if grep -qE 'NEXTAUTH_SECRET|OPENAI_API_KEY' "$work/kk-run/meili.env"; then
    fail "karakeep-prepare leaked Karakeep/AI secrets into meili.env"
fi
cmp -s "$work/kk-creds/karakeep.env" "$work/kk-run/karakeep.env" \
    || fail "karakeep-prepare did not copy karakeep.env"

printf 'MEILI_MASTER_KEY=test-meili-master-key\n' > "$work/kk-creds/karakeep.env"
if KARAKEEP_RUN_DIR="$work/kk-run" CREDENTIALS_DIRECTORY="$work/kk-creds" \
    "$libexec/karakeep-prepare" 2>/dev/null; then
    fail "karakeep-prepare accepted missing NEXTAUTH_SECRET"
fi
printf 'NEXTAUTH_SECRET=test-nextauth-secret\nMEILI_MASTER_KEY=short\n' > "$work/kk-creds/karakeep.env"
if KARAKEEP_RUN_DIR="$work/kk-run" CREDENTIALS_DIRECTORY="$work/kk-creds" \
    "$libexec/karakeep-prepare" 2>/dev/null; then
    fail "karakeep-prepare accepted short MEILI_MASTER_KEY"
fi

# miniflux-prepare & miniflux-dump
mkdir -p "$work/mf-app-creds" "$work/mf-app-run"
printf 'POSTGRES_PASSWORD=pg_pass_uri_safe_1234\nADMIN_USERNAME=shiva\nADMIN_PASSWORD=miniflux_admin_pass\n' \
    > "$work/mf-app-creds/miniflux.env"
MINIFLUX_RUN_DIR="$work/mf-app-run" CREDENTIALS_DIRECTORY="$work/mf-app-creds" \
    "$libexec/miniflux-prepare"
grep -qx 'POSTGRES_DB=miniflux' "$work/mf-app-run/postgres.env" \
    || fail "miniflux-prepare did not write POSTGRES_DB to postgres.env"
grep -qx 'POSTGRES_USER=miniflux' "$work/mf-app-run/postgres.env" \
    || fail "miniflux-prepare did not write POSTGRES_USER to postgres.env"
grep -qx 'POSTGRES_PASSWORD=pg_pass_uri_safe_1234' "$work/mf-app-run/postgres.env" \
    || fail "miniflux-prepare did not write POSTGRES_PASSWORD to postgres.env"
if grep -qE 'ADMIN_USERNAME|ADMIN_PASSWORD' "$work/mf-app-run/postgres.env"; then
    fail "miniflux-prepare leaked admin credentials into postgres.env"
fi
grep -qx 'DATABASE_URL=postgres://miniflux:pg_pass_uri_safe_1234@127.0.0.1:5432/miniflux?sslmode=disable' "$work/mf-app-run/miniflux.env" \
    || fail "miniflux-prepare did not write DATABASE_URL to miniflux.env"
grep -qx 'ADMIN_USERNAME=shiva' "$work/mf-app-run/miniflux.env" \
    || fail "miniflux-prepare did not write ADMIN_USERNAME to miniflux.env"
grep -qx 'ADMIN_PASSWORD=miniflux_admin_pass' "$work/mf-app-run/miniflux.env" \
    || fail "miniflux-prepare did not write ADMIN_PASSWORD to miniflux.env"

printf 'ADMIN_USERNAME=shiva\nADMIN_PASSWORD=miniflux_admin_pass\n' > "$work/mf-app-creds/miniflux.env"
if MINIFLUX_RUN_DIR="$work/mf-app-run" CREDENTIALS_DIRECTORY="$work/mf-app-creds" \
    "$libexec/miniflux-prepare" 2>/dev/null; then
    fail "miniflux-prepare accepted missing POSTGRES_PASSWORD"
fi
printf 'POSTGRES_PASSWORD=short\nADMIN_USERNAME=shiva\nADMIN_PASSWORD=miniflux_admin_pass\n' > "$work/mf-app-creds/miniflux.env"
if MINIFLUX_RUN_DIR="$work/mf-app-run" CREDENTIALS_DIRECTORY="$work/mf-app-creds" \
    "$libexec/miniflux-prepare" 2>/dev/null; then
    fail "miniflux-prepare accepted short POSTGRES_PASSWORD"
fi
printf 'POSTGRES_PASSWORD=has/slash_not_uri_safe_123\nADMIN_USERNAME=shiva\nADMIN_PASSWORD=miniflux_admin_pass\n' > "$work/mf-app-creds/miniflux.env"
if MINIFLUX_RUN_DIR="$work/mf-app-run" CREDENTIALS_DIRECTORY="$work/mf-app-creds" \
    "$libexec/miniflux-prepare" 2>/dev/null; then
    fail "miniflux-prepare accepted non-URI-safe POSTGRES_PASSWORD"
fi
printf 'POSTGRES_PASSWORD=pg_pass_uri_safe_1234\nADMIN_USERNAME=\nADMIN_PASSWORD=miniflux_admin_pass\n' > "$work/mf-app-creds/miniflux.env"
if MINIFLUX_RUN_DIR="$work/mf-app-run" CREDENTIALS_DIRECTORY="$work/mf-app-creds" \
    "$libexec/miniflux-prepare" 2>/dev/null; then
    fail "miniflux-prepare accepted empty ADMIN_USERNAME"
fi
printf 'POSTGRES_PASSWORD=pg_pass_uri_safe_1234\nADMIN_USERNAME=shiva\nADMIN_PASSWORD=short\n' > "$work/mf-app-creds/miniflux.env"
if MINIFLUX_RUN_DIR="$work/mf-app-run" CREDENTIALS_DIRECTORY="$work/mf-app-creds" \
    "$libexec/miniflux-prepare" 2>/dev/null; then
    fail "miniflux-prepare accepted short ADMIN_PASSWORD"
fi

mkdir -p "$work/mf-dumps"
cat > "$work/bin/pg-exec-stub" <<'EOF'
#!/bin/bash
case "$1" in
    pg_dump)
        if [ "${STUB_PG_DUMP_FAIL:-0}" = 1 ]; then
            exit 1
        fi
        printf 'PGDMP_DUMMY_DATA\n'
        ;;
    pg_restore)
        cat >/dev/null
        if [ "${STUB_PG_TOC_BAD:-0}" = 1 ]; then
            printf 'not a custom archive\n'
        else
            printf '; Archive created at 2026-12-10\n; Format: CUSTOM\n'
        fi
        ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$work/bin/pg-exec-stub"
PATH="$work/bin:$PATH" MINIFLUX_DUMP_DIR="$work/mf-dumps" MINIFLUX_PG_EXEC="$work/bin/pg-exec-stub" \
    "$libexec/miniflux-dump" >/dev/null
grep -qx 'PGDMP_DUMMY_DATA' "$work/mf-dumps/miniflux.dump" \
    || fail "miniflux-dump did not write verified dump"
if PATH="$work/bin:$PATH" STUB_PG_TOC_BAD=1 MINIFLUX_DUMP_DIR="$work/mf-dumps" MINIFLUX_PG_EXEC="$work/bin/pg-exec-stub" \
    "$libexec/miniflux-dump" 2>/dev/null; then
    fail "miniflux-dump succeeded despite corrupt TOC"
fi
grep -qx 'PGDMP_DUMMY_DATA' "$work/mf-dumps/miniflux.dump" \
    || fail "miniflux-dump did not preserve previous dump after verification failure"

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

# --- Test 7: gotohp-upload-notify & smart-notify/smart-alert-send root handoffs ---
mkdir -p "$work/gotohp-run" "$work/smart/homelab-alerts"
printf 'low\0Photo upload finished\0uploaded 3\0' > "$work/gotohp-run/pending-notify"
: > "$NOTIFY_LOG"
NOTIFY_LOG="$NOTIFY_LOG" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    RUNTIME_DIRECTORY="$work/gotohp-run" SERVICE_RESULT=success \
    "$libexec/gotohp-upload-notify"
grep -q $'^low\tPhoto upload finished\tuploaded 3$' "$NOTIFY_LOG" \
    || fail "gotohp-upload-notify did not deliver pending notification"
[ ! -e "$work/gotohp-run/pending-notify" ] || fail "pending-notify was not cleaned up"

: > "$NOTIFY_LOG"
NOTIFY_LOG="$NOTIFY_LOG" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    RUNTIME_DIRECTORY="$work/gotohp-run" SERVICE_RESULT=oom-kill \
    "$libexec/gotohp-upload-notify"
grep -q 'stopped unexpectedly (oom-kill)' "$NOTIFY_LOG" \
    || fail "gotohp-upload-notify did not alert on unexpected service termination"

HOMELAB_SMART_ALERT_DIR="$work/smart/homelab-alerts" \
    SMARTD_FAILTYPE=Temperature SMARTD_DEVICESTRING=/dev/sda SMARTD_MESSAGE="52 Celsius" \
    "$libexec/smart-notify"
[ "$(find "$work/smart/homelab-alerts" -name '*.alert' | wc -l | tr -d ' ')" = 1 ] \
    || fail "smart-notify did not queue an alert file"
: > "$NOTIFY_LOG"
NOTIFY_LOG="$NOTIFY_LOG" NOTIFY_RC=1 HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_SMART_ALERT_DIR="$work/smart/homelab-alerts" \
    HOMELAB_HEALTH_STATE="$work/health-state" \
    "$libexec/smart-alert-send"
[ "$(find "$work/smart/homelab-alerts" -name '*.alert' | wc -l | tr -d ' ')" = 0 ] \
    || fail "smart-alert-send left failed alert in DirectoryNotEmpty queue"
[ "$(find "$work/health-state/smart-pending" -name '*.alert' | wc -l | tr -d ' ')" = 1 ] \
    || fail "smart-alert-send did not move failed alert to smart-pending"
: > "$NOTIFY_LOG"
PATH="$work/bin:$PATH" NOTIFY_LOG="$NOTIFY_LOG" NOTIFY_RC=0 \
    CURL_LOG="$CURL_LOG" HOMELAB_LIB="$libexec/lib.sh" \
    HOMELAB_HEALTH_STATE="$work/health-state" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" \
    "$libexec/homelab-health"
grep -q $'^high\tSMART Temperature\t/dev/sda: 52 Celsius$' "$NOTIFY_LOG" \
    || fail "homelab-health did not retry pending SMART alert"
[ "$(find "$work/health-state/smart-pending" -name '*.alert' | wc -l | tr -d ' ')" = 0 ] \
    || fail "homelab-health did not remove delivered pending SMART alert"

# --- Test 8: per-backup gating, ordering, cert formatting, and symlinked expected-drives resolution ---
cp "$repo/rootfs/usr/share/homelab/health/expected-backups" "$work/health-dir/expected-backups"
touch "$work/secrets/restic_password.cred" "$work/secrets/rclone.conf.cred"
mkdir -p "$work/health-state/backups"
touch "$work/health-state/backups/restic"
mkdir -p "$work/dev/disk/by-label"
touch "$work/dev/sdb1" "$work/dev/sdb"
ln -s "../../sdb1" "$work/dev/disk/by-label/data"
printf '%s\n' "$work/dev/disk/by-label/data" > "$work/health-dir/expected-drives"
cat > "$work/bin/readlink" <<EOF
#!/bin/bash
echo "$work/dev/sdb1"
EOF
cat > "$work/bin/lsblk" <<'EOF'
#!/bin/bash
echo "sdb"
EOF
cat > "$work/bin/smartctl" <<EOF
#!/bin/bash
case "\$*" in
    --scan) echo "/dev/sdb -d sat # /dev/sdb, ATA device" ;;
    "-H /dev/sdb") echo "SMART overall-health self-assessment test result: PASSED" ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$work/bin/readlink" "$work/bin/lsblk" "$work/bin/smartctl"
: > "$NOTIFY_LOG"
PATH="$work/bin:$PATH" NOTIFY_LOG="$NOTIFY_LOG" CURL_LOG="$CURL_LOG" \
    HOMELAB_HEALTH_STATE="$work/health-state" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    "$libexec/homelab-health"
[ ! -s "$NOTIFY_LOG" ] || fail "unconfigured routers/vaultwarden fired false alerts or by-label SMART failed: $(cat "$NOTIFY_LOG")"
grep -qF '✅ certificate *.example.com: expires 2099-12-31' "$work/health-state/status.txt" \
    || fail "expected wildcard cert expiry in YYYY-MM-DD: $(cat "$work/health-state/status.txt")"
grep -qF 'ℹ️ drive sync: timer not enabled' "$work/health-state/status.txt" \
    || fail "drive sync note missing or wrong label: $(cat "$work/health-state/status.txt")"
grep -qF 'ℹ️ github export: timer not enabled' "$work/health-state/status.txt" \
    || fail "github export note missing or wrong label"
grep -qF 'ℹ️ vaultwarden: setup not done' "$work/health-state/status.txt" \
    || fail "vaultwarden backup was not skipped cleanly"
grep -qF 'ℹ️ karakeep: setup not done' "$work/health-state/status.txt" \
    || fail "karakeep backup was not skipped cleanly"
grep -qF 'ℹ️ miniflux: setup not done' "$work/health-state/status.txt" \
    || fail "miniflux backup was not skipped cleanly"
grep -qF 'ℹ️ routers: setup not done' "$work/health-state/status.txt" \
    || fail "routers was not skipped cleanly"
awk '/restic:/{r=NR} /drive sync:/{ds=NR} /routers:/{rt=NR} /github export:/{g=NR} /vaultwarden:/{v=NR} /karakeep:/{k=NR} /miniflux:/{mf=NR} END{exit !(r && ds && rt && g && v && k && mf && r < ds && ds < rt && rt < g && g < v && v < k && k < mf)}' \
    "$work/health-state/status.txt" || fail "Backups order wrong: $(cat "$work/health-state/status.txt")"
grep -q 'by-label/data: passed' "$work/health-state/status.txt" || fail "by-label drive did not resolve to /dev/sdb"

PATH="$work/bin:$PATH" STUB_MOUNTED=0 NOTIFY_LOG="$NOTIFY_LOG" CURL_LOG="$CURL_LOG" \
    HOMELAB_HEALTH_STATE="$work/health-state" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    "$libexec/homelab-health"
grep -qF 'ℹ️ github export: timer not enabled' "$work/health-state/status.txt" \
    || fail "check_exports should run even when data disk is unmounted: $(cat "$work/health-state/status.txt")"
rm -rf "$work/health-state/alerts"

# --- Test 9: cloudflared-prepare config assembly and end-to-end HTTPS probes ---
mkdir -p "$work/cf-creds" "$work/cf-run"
printf '{"AccountTag":"acct","TunnelSecret":"sec","TunnelID":"11111111-2222-3333-4444-555555555555"}\n' \
    > "$work/cf-creds/cloudflared.json"
# The dashboard rule is only rendered with valid Cloudflare Access settings
# (scripts/test-cloudflared-prepare.sh covers the fail-closed cases).
printf 'ACCESS_TEAM_NAME=testteam\nACCESS_AUD_TAG=%s\n' \
    "$(printf 'ab%.0s' $(seq 1 32))" > "$work/cf-access.env"
CLOUDFLARED_RUN_DIR="$work/cf-run" \
    CLOUDFLARED_INGRESS_FILE="$repo/rootfs/usr/share/homelab/cloudflared/ingress.yml" \
    CLOUDFLARED_ACCESS_ENV="$work/cf-access.env" \
    CREDENTIALS_DIRECTORY="$work/cf-creds" \
    "$libexec/cloudflared-prepare"
cmp -s "$work/cf-creds/cloudflared.json" "$work/cf-run/credentials.json" \
    || fail "cloudflared-prepare did not copy credentials.json"
grep -qx 'tunnel: 11111111-2222-3333-4444-555555555555' "$work/cf-run/config.yml" \
    || fail "cloudflared-prepare did not prepend TunnelID"
grep -qx 'credentials-file: /etc/cloudflared/credentials.json' "$work/cf-run/config.yml" \
    || fail "cloudflared-prepare missing credentials-file"
grep -qx 'metrics: 127.0.0.1:20241' "$work/cf-run/config.yml" \
    || fail "cloudflared-prepare missing metrics endpoint"
grep -qF 'hostname: vault.shiva.co' "$work/cf-run/config.yml" \
    || fail "cloudflared-prepare missing ingress rules"
grep -qF 'hostname: dashboard.shiva.co' "$work/cf-run/config.yml" \
    || fail "cloudflared-prepare missing dashboard.shiva.co ingress rule"
grep -qF 'hostname: keep.shiva.co' "$work/cf-run/config.yml" \
    || fail "cloudflared-prepare missing keep.shiva.co ingress rule"
grep -qF 'hostname: read.shiva.co' "$work/cf-run/config.yml" \
    || fail "cloudflared-prepare missing read.shiva.co ingress rule"

cp "$repo/rootfs/usr/share/homelab/health/probes" "$work/health-dir/probes"
: > "$CURL_LOG"
PATH="$work/bin:$PATH" NOTIFY_LOG="$NOTIFY_LOG" CURL_LOG="$CURL_LOG" \
    HOMELAB_HEALTH_STATE="$work/health-state" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    "$libexec/homelab-health"
if grep -qE 'dns-query|--resolve' "$CURL_LOG"; then
    fail "homelab-health used DoH/--resolve without cloudflared.json.cred: $(cat "$CURL_LOG")"
fi
grep -q 'https://vault.shiva.co/alive' "$CURL_LOG" || fail "missing vaultwarden HTTPS probe"
grep -q 'https://keep.shiva.co/api/health' "$CURL_LOG" || fail "missing karakeep HTTPS probe"
grep -q 'https://dashboard.shiva.co/' "$CURL_LOG" || fail "missing beszel-hub HTTPS probe"
grep -q 'https://read.shiva.co/healthcheck' "$CURL_LOG" || fail "missing miniflux HTTPS probe"
awk '/failed units:/{fu=NR} /  ✅ internet$/{in_r=NR} /  ✅ vaultwarden$/{vw=NR} /  ✅ karakeep$/{kk=NR} /  ✅ caddy-health$/{ch=NR} /  ✅ beszel-hub$/{bh=NR} /  ✅ miniflux$/{mf=NR} /certificate \*\.example\.com: expires 2099-12-31/{ct=NR} END{exit !(fu && in_r && vw && kk && ch && bh && mf && ct && fu < in_r && in_r < vw && vw < kk && kk < ch && ch < bh && bh < mf && mf < ct)}' \
    "$work/health-state/status.txt" || fail "Services order wrong: $(cat "$work/health-state/status.txt")"
grep -q '^  ✅ host firewall$' "$work/health-state/status.txt" || fail "loaded firewall not shown as ✅: $(cat "$work/health-state/status.txt")"

touch "$work/secrets/cloudflared.json.cred"
: > "$CURL_LOG"
PATH="$work/bin:$PATH" STUB_DOH_JSON='{"Answer":[{"type":1,"data":"203.0.113.10"}]}' \
    NOTIFY_LOG="$NOTIFY_LOG" CURL_LOG="$CURL_LOG" \
    HOMELAB_HEALTH_STATE="$work/health-state" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    "$libexec/homelab-health"
grep -qF 'https://1.1.1.1/dns-query?name=vault.shiva.co&type=A' "$CURL_LOG" \
    || fail "homelab-health did not resolve vault.shiva.co via DoH: $(cat "$CURL_LOG")"
grep -qF -- '--resolve vault.shiva.co:443:203.0.113.10 https://vault.shiva.co/alive' "$CURL_LOG" \
    || fail "homelab-health did not probe Cloudflare edge IP via --resolve: $(cat "$CURL_LOG")"
grep -qF 'https://1.1.1.1/dns-query?name=keep.shiva.co&type=A' "$CURL_LOG" \
    || fail "homelab-health did not resolve keep.shiva.co via DoH: $(cat "$CURL_LOG")"
grep -qF -- '--resolve keep.shiva.co:443:203.0.113.10 https://keep.shiva.co/api/health' "$CURL_LOG" \
    || fail "homelab-health did not probe Karakeep Cloudflare edge IP via --resolve: $(cat "$CURL_LOG")"
grep -qF 'https://1.1.1.1/dns-query?name=read.shiva.co&type=A' "$CURL_LOG" \
    || fail "homelab-health did not resolve read.shiva.co via DoH: $(cat "$CURL_LOG")"
grep -qF -- '--resolve read.shiva.co:443:203.0.113.10 https://read.shiva.co/healthcheck' "$CURL_LOG" \
    || fail "homelab-health did not probe Miniflux Cloudflare edge IP via --resolve: $(cat "$CURL_LOG")"
grep -qF '  ✅ vaultwarden' "$work/health-state/status.txt" \
    || fail "expected vaultwarden pass in status.txt: $(cat "$work/health-state/status.txt")"

PATH="$work/bin:$PATH" STUB_DOH_JSON='{}' \
    NOTIFY_LOG="$NOTIFY_LOG" CURL_LOG="$CURL_LOG" \
    HOMELAB_HEALTH_STATE="$work/health-state" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    "$libexec/homelab-health"
grep -qF '⚠️ vaultwarden: not responding (1)' "$work/health-state/status.txt" \
    || fail "expected vaultwarden warning on empty DoH response: $(cat "$work/health-state/status.txt")"
: > "$work/health-dir/probes"

# --- Test 10: Security section in homelab-digest + 1h auth failure spike alert in homelab-health ---
cat > "$work/bin/journalctl" <<'EOF'
#!/bin/bash
case "$*" in
    *systemd-vaultwarden*7\ days\ ago*)
        printf '[2026-11-29 01:00:00][vaultwarden::api::identity][ERROR] Username or password is incorrect. Try again. IP: 203.0.113.9. Username: a@b\n'
        printf '[2026-11-29 01:00:01][vaultwarden::api::web][INFO] 200 OK IP: 203.0.113.1.\n'
        ;;
    *systemd-vaultwarden*1\ hour\ ago*)
        for _ in 1 2 3 4 5; do
            printf '[2026-11-29 01:00:00][vaultwarden::api::identity][ERROR] Username or password is incorrect. Try again. IP: 203.0.113.9.\n'
        done
        ;;
    *sshd.service*7\ days\ ago*)
        printf 'Nov 29 01:00:00 homelab sshd-session[1]: Invalid user admin from 192.0.2.99 port 1234\n'
        printf 'Nov 29 01:01:00 homelab sshd-session[2]: Accepted publickey for shiva from 192.0.2.10 port 1235 ssh2\n'
        printf 'Nov 29 01:02:00 homelab sshd-session[3]: Accepted publickey for shiva from 192.0.2.10 port 1236 ssh2\n'
        ;;
esac
EOF
cat > "$work/bin/ssh" <<'EOF'
#!/bin/bash
printf '✅ active VPN peers: 1 (laptop)\n✅ oracle SSH logins: 0\n✅ oracle crowdsec SSH bans: 12\n'
EOF
chmod +x "$work/bin/journalctl" "$work/bin/ssh"

mkdir -p "$work/rtar/etc/banip"
printf '198.51.100.1 # added on 2020-01-01 00:00:00\n198.51.100.2 # added on 2099-01-01 00:00:00\n' \
    > "$work/rtar/etc/banip/banip.blocklist"
tar -czf "$work/router-settings.tar.gz" -C "$work/rtar" etc
printf 'Host oracle-status\n  HostName vpn.shiva.co\n' > "$work/oracle-ssh.conf"
printf 'Checked 2026-11-29 13:00 KST\nAlerts\n  ✅ none\n\nStorage\n  ✅ /var: 3%% used\n' \
    > "$work/sec-status.txt"

: > "$NOTIFY_LOG"
PATH="$work/bin:$PATH" NOTIFY_LOG="$NOTIFY_LOG" \
    HOMELAB_HEALTH_STATUS="$work/sec-status.txt" \
    HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_ROUTER_SSH_CONFIG="$work/oracle-ssh.conf" \
    HOMELAB_ROUTER_BACKUP_ARCHIVE="$work/router-settings.tar.gz" \
    HOMELAB_CUTOFF_YMD=2026-11-22 \
    "$libexec/homelab-digest"
grep -qF '⚠️ vaultwarden auth failures: 1 (203.0.113.9)' "$NOTIFY_LOG" \
    || fail "digest missing vaultwarden auth failures line: $(cat "$NOTIFY_LOG")"
grep -qF '⚠️ homelab auth failures: 1 (ssh:1, smb:0, sudo:0)' "$NOTIFY_LOG" \
    || fail "digest missing homelab auth failures breakdown: $(cat "$NOTIFY_LOG")"
grep -qF '✅ homelab SSH logins: 2 (shiva@192.0.2.10)' "$NOTIFY_LOG" \
    || fail "digest missing homelab SSH logins line: $(cat "$NOTIFY_LOG")"
grep -qF '⚠️ router local auth bans: 1 (198.51.100.2)' "$NOTIFY_LOG" \
    || fail "digest missing router local auth bans line: $(cat "$NOTIFY_LOG")"
grep -qF '✅ active VPN peers: 1 (laptop)' "$NOTIFY_LOG" \
    || fail "digest missing active VPN peers line: $(cat "$NOTIFY_LOG")"
grep -qF '✅ oracle crowdsec SSH bans: 12' "$NOTIFY_LOG" \
    || fail "digest missing oracle VM summary lines: $(cat "$NOTIFY_LOG")"
awk '/(\t|^)Alerts$/{a=NR} /^Security$/{s=NR} /^Storage$/{st=NR} END{exit !(a && s && st && a < s && s < st)}' "$NOTIFY_LOG" \
    || fail "Digest section ordering wrong (expected Alerts < Security < Storage): $(cat "$NOTIFY_LOG")"

: > "$NOTIFY_LOG"
rm -rf "$work/health-state/alerts"
PATH="$work/bin:$PATH" NOTIFY_LOG="$NOTIFY_LOG" CURL_LOG="$CURL_LOG" \
    HOMELAB_HEALTH_STATE="$work/health-state" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    "$libexec/homelab-health"
grep -q $'^high\t.*\tVaultwarden recorded 5 failed auth attempts in the past hour$' "$NOTIFY_LOG" \
    || fail "homelab-health did not alert on 1h Vaultwarden auth spike: $(cat "$NOTIFY_LOG")"

# backup pending counts regular media files in Photos missing from upload-ledger.
mkdir -p "$work/data/Scratch/Photos/Inbox" "$work/data/Photos/2026" "$work/data/Photos/.tmp"
printf 'a' > "$work/data/Photos/2026/confirmed.jpg"
printf 'bb' > "$work/data/Photos/2026/pending1.heic"
printf 'ccc' > "$work/data/Photos/2026/pending2.MP4"
printf 'x' > "$work/data/Photos/2026/.hidden.jpg"
printf 'x' > "$work/data/Photos/.tmp/hidden.jpg"
printf 'x' > "$work/data/Photos/2026/ignore.txt"
python3 - "$work/gotohp-state/upload-ledger" "$work/data/Photos/2026/confirmed.jpg" <<'PY'
import os, sys
entries = []
for p in sys.argv[2:]:
    pb = os.fsencode(p)
    st = os.lstat(pb)
    entries.append(b"%d\t%d.%09d0\t%s\0" % (
        st.st_size, st.st_mtime_ns // 1_000_000_000, st.st_mtime_ns % 1_000_000_000, pb
    ))
with open(sys.argv[1], "wb") as f:
    f.write(b"".join(entries))
PY
PATH="$work/bin:$PATH" NOTIFY_LOG="$NOTIFY_LOG" CURL_LOG="$CURL_LOG" \
    HOMELAB_HEALTH_STATE="$work/health-state" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    "$libexec/homelab-health"
grep -qE '✅ mirror: [0-9]+h ago \(0 uploaded\)$' "$work/health-state/status.txt" \
    || fail "expected compact mirror status hiding zero counts: $(cat "$work/health-state/status.txt")"
if grep -q 'backup pending:' "$work/health-state/status.txt"; then
    fail "homelab-health should not walk Photos hourly for backup pending"
fi
awk '/^Alerts$/{a=NR} /^Storage$/{s=NR} /^Backups$/{b=NR} /^Photos$/{p=NR} /^Services$/{sv=NR} END{exit !(a && s && b && p && sv && a < s && s < b && b < p && p < sv)}' \
    "$work/health-state/status.txt" || fail "status.txt section ordering wrong: $(cat "$work/health-state/status.txt")"

: > "$NOTIFY_LOG"
PATH="$work/bin:$PATH" NOTIFY_LOG="$NOTIFY_LOG" \
    HOMELAB_HEALTH_STATUS="$work/health-state/status.txt" \
    HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_DATA_ROOT="$work/data" \
    HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    HOMELAB_ROUTER_BACKUP_ARCHIVE="$work/no-router-tar" \
    "$libexec/homelab-digest"
grep -qF '⏳ backup pending: 2 of 3' "$NOTIFY_LOG" \
    || fail "homelab-digest missing ⏳ backup pending: 2 of 3: $(cat "$NOTIFY_LOG")"
awk '/inbox files over a week:/{i=NR} /✅ mirror:/{m=NR} /backup pending:/{bp=NR} END{exit !(i && m && bp && i < m && m < bp)}' \
    "$NOTIFY_LOG" || fail "digest Photos line ordering wrong: $(cat "$NOTIFY_LOG")"

printf '{"state":"done","ok":true,"started":"2026-01-01T00:00:00","finished":"2026-01-01T00:05:00","files_total":139,"archive_total":200,"confirmed":61,"archive_removed":2,"uploaded":"139","skipped":"0","failed":"5"}\n' > "$gotohp_json"
python3 - "$work/gotohp-state/upload-ledger" \
    "$work/data/Photos/2026/confirmed.jpg" \
    "$work/data/Photos/2026/pending1.heic" \
    "$work/data/Photos/2026/pending2.MP4" <<'PY'
import os, sys
entries = []
for p in sys.argv[2:]:
    pb = os.fsencode(p)
    st = os.lstat(pb)
    entries.append(b"%d\t%d.%09d0\t%s\0" % (
        st.st_size, st.st_mtime_ns // 1_000_000_000, st.st_mtime_ns % 1_000_000_000, pb
    ))
with open(sys.argv[1], "wb") as f:
    f.write(b"".join(entries))
PY
PATH="$work/bin:$PATH" NOTIFY_LOG="$NOTIFY_LOG" CURL_LOG="$CURL_LOG" \
    HOMELAB_HEALTH_STATE="$work/health-state" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    "$libexec/homelab-health"
grep -qE '⚠️ mirror: [0-9]+h ago \(139 uploaded, 5 failed, 2 deleted\)$' "$work/health-state/status.txt" \
    || fail "expected warning mirror status with non-zero failed/deleted: $(cat "$work/health-state/status.txt")"
: > "$NOTIFY_LOG"
PATH="$work/bin:$PATH" NOTIFY_LOG="$NOTIFY_LOG" \
    HOMELAB_HEALTH_STATUS="$work/health-state/status.txt" \
    HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_DATA_ROOT="$work/data" \
    HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    HOMELAB_ROUTER_BACKUP_ARCHIVE="$work/no-router-tar" \
    "$libexec/homelab-digest"
grep -qF '✅ backup pending: 0 of 3' "$NOTIFY_LOG" \
    || fail "homelab-digest missing ✅ backup pending: 0 of 3: $(cat "$NOTIFY_LOG")"

# --- Test 11: Additional security, backup, notify, and health regressions ---
# 11a. gotohp-upload-notify refuses symlinked pending-notify.
ln -s /etc/passwd "$work/gotohp-run/pending-notify"
: > "$NOTIFY_LOG"
NOTIFY_LOG="$NOTIFY_LOG" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    RUNTIME_DIRECTORY="$work/gotohp-run" SERVICE_RESULT=success \
    "$libexec/gotohp-upload-notify"
[ ! -s "$NOTIFY_LOG" ] || fail "gotohp-upload-notify followed symlinked pending-notify"
rm -f "$work/gotohp-run/pending-notify"

# 11b. agent-shell allows read-only commands and rejects interactive/curl/shell injection.
mkdir -p "$work/agent-bin"
cat > "$work/agent-bin/sudo" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" > "$AGENT_EXEC_LOG"
EOF
cat > "$work/agent-bin/cat" <<'EOF'
#!/bin/bash
printf 'cat %s\n' "$*" > "$AGENT_EXEC_LOG"
EOF
chmod +x "$work/agent-bin/sudo" "$work/agent-bin/cat"
export AGENT_EXEC_LOG="$work/agent-exec.log"

SSH_ORIGINAL_COMMAND="sudo /usr/libexec/homelab/agent-status sshd.service" \
    AGENT_SUDO="$work/agent-bin/sudo" "$libexec/agent-shell"
grep -qx '/usr/libexec/homelab/agent-status sshd.service' "$AGENT_EXEC_LOG" \
    || fail "agent-shell rejected valid agent-status"

SSH_ORIGINAL_COMMAND="cat /var/lib/homelab-health/status.txt" \
    AGENT_CAT="$work/agent-bin/cat" AGENT_HEALTH_STATUS="$work/health-state/status.txt" \
    "$libexec/agent-shell"
grep -qx "cat $work/health-state/status.txt" "$AGENT_EXEC_LOG" \
    || fail "agent-shell rejected valid status read"

for bad_cmd in "" "curl http://127.0.0.1:8765" "sudo /usr/bin/bash" "uptime; id" "sudo agent-status --host=x"; do
    if SSH_ORIGINAL_COMMAND="$bad_cmd" AGENT_SUDO="$work/agent-bin/sudo" "$libexec/agent-shell" 2>/dev/null; then
        fail "agent-shell allowed forbidden command: $bad_cmd"
    fi
done

# 11c. restic-backup keeps rclone.conf in RUNTIME_DIRECTORY, removes legacy cache copy, and cleans up.
mkdir -p "$work/restic-creds" "$work/restic-cache" "$work/restic-run"
printf 'pw\n' > "$work/restic-creds/restic_password"
printf '[homelab]\ntype = drive\n' > "$work/restic-creds/rclone.conf"
printf 'stale' > "$work/restic-cache/rclone.conf"
cat > "$work/bin/restic" <<'EOF'
#!/bin/bash
[ -f "$RCLONE_CONFIG" ] || exit 1
case "$RCLONE_CONFIG" in
    "$RUNTIME_DIRECTORY"/*) ;;
    *) exit 2 ;;
esac
echo "restic $*" >> "$RESTIC_LOG"
EOF
chmod +x "$work/bin/restic"
export RESTIC_LOG="$work/restic.log"
: > "$RESTIC_LOG"
PATH="$work/bin:$PATH" CREDENTIALS_DIRECTORY="$work/restic-creds" \
    CACHE_DIRECTORY="$work/restic-cache" RUNTIME_DIRECTORY="$work/restic-run" \
    "$libexec/restic-backup" snapshots
[ ! -e "$work/restic-cache/rclone.conf" ] || fail "restic-backup left rclone.conf in cache"
[ ! -e "$work/restic-run/rclone.conf" ] || fail "restic-backup left rclone.conf after exit"
grep -qx 'restic snapshots' "$RESTIC_LOG" || fail "restic-backup did not run passthrough command"

# 11d. sqlite-dump & backup-succeeded.
if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 "$work/src.sqlite3" 'CREATE TABLE t(x INT); INSERT INTO t VALUES(1);'
    PATH="$work/bin:$PATH" "$libexec/sqlite-dump" "$work/src.sqlite3" "$work/dumps/out.sqlite3" >/dev/null
    [ "$(sqlite3 "$work/dumps/out.sqlite3" 'SELECT x FROM t;')" = 1 ] || fail "sqlite-dump did not copy data"
    printf 'not sqlite' > "$work/bad.sqlite3"
    if PATH="$work/bin:$PATH" "$libexec/sqlite-dump" "$work/bad.sqlite3" "$work/dumps/out.sqlite3" 2>/dev/null; then
        fail "sqlite-dump succeeded on invalid database"
    fi
    [ "$(sqlite3 "$work/dumps/out.sqlite3" 'SELECT x FROM t;')" = 1 ] || fail "sqlite-dump overwrote good dump"
    [ ! -e "$work/dumps/out.sqlite3.tmp" ] || fail "sqlite-dump left .tmp behind"
fi

HOMELAB_HEALTH_STATE="$work/health-state" "$libexec/backup-succeeded" test-job
[ -f "$work/health-state/backups/test-job" ] || fail "backup-succeeded did not write stamp"
if HOMELAB_HEALTH_STATE="$work/health-state" "$libexec/backup-succeeded" "../escape" 2>/dev/null; then
    fail "backup-succeeded accepted path traversal"
fi

# 11e. homelab-notify email channel + CRLF header stripping.
cat > "$work/bin/msmtp" <<'EOF'
#!/bin/bash
cat > "$MSMTP_OUT"
EOF
chmod +x "$work/bin/msmtp"
export MSMTP_OUT="$work/msmtp.out"
printf 'alerts@example.com\n' > "$work/alerting/alert-email"
printf 'from sender@example.com\n' > "$work/alerting/msmtprc"
: > "$MSMTP_OUT"
PATH="$work/bin:$PATH" HOMELAB_ALERTING_DIR="$work/alerting" \
    "$libexec/homelab-notify" low "Low title" "Low body"
[ ! -s "$MSMTP_OUT" ] || fail "homelab-notify sent email for low priority"

PATH="$work/bin:$PATH" HOMELAB_ALERTING_DIR="$work/alerting" \
    "$libexec/homelab-notify" urgent $'Bad\r\nBcc: evil@example.com' "Body line"
grep -q '^Subject: BadBcc: evil@example.com$' "$MSMTP_OUT" \
    || fail "homelab-notify did not strip header control chars: $(cat "$MSMTP_OUT")"
rm -f "$work/alerting/alert-email" "$work/alerting/msmtprc"

# 11f. homelab-boot-report preserves upgrade-expect and sends greenboot-failed.
printf 'failed boot detail\n' > "$work/boot-state/greenboot-failed"
printf 'sha256:cccccccccccccccccccccccc\n' > "$work/boot-state/upgrade-expect"
printf 'sha256:aaaaaaaaaaaaaaaaaaaaaaaa\n' > "$work/boot-state/booted-digest"
: > "$NOTIFY_LOG"
PATH="$work/bin:$PATH" NOTIFY_LOG="$NOTIFY_LOG" NOTIFY_RC=0 \
    HOMELAB_LIB="$libexec/lib.sh" \
    HOMELAB_HEALTH_STATE="$work/boot-state" \
    HOMELAB_NOTIFY="$work/bin/notify-stub" \
    "$libexec/homelab-boot-report"
grep -q $'^urgent\tBoot failed greenboot checks\t' "$NOTIFY_LOG" \
    || fail "homelab-boot-report did not send greenboot-failed alert"
[ ! -e "$work/boot-state/greenboot-failed" ] || fail "greenboot-failed was not cleared after send"
[ "$(cat "$work/boot-state/booted-digest")" = "sha256:aaaaaaaaaaaaaaaaaaaaaaaa" ] \
    || fail "homelab-boot-report updated booted-digest while upgrade-expect was pending"

# 11g. homelab-health: disk hysteresis (>80 alerts, <=78 clears), failed unit, 3-probe threshold,
#      cert <14d expiry, and SMART pending fails fast on notify failure without blocking status.txt.
cat > "$work/bin/df" <<'EOF'
#!/bin/bash
printf 'Use%%\n %s%%\n' "${STUB_DF_PCT:-42}"
EOF
cat > "$work/bin/systemctl" <<'EOF'
#!/bin/bash
case "$*" in
    *"--failed"*) [ -n "${STUB_FAILED_UNIT:-}" ] && printf '%s loaded failed failed\n' "$STUB_FAILED_UNIT"; exit 0 ;;
    *"ActiveState"*"homelab-gotohp-upload.service"*) echo "inactive" ;;
    *"is-active"*"github-export.timer"*|*"is-active"*"homelab-drive-sync.timer"*) exit 1 ;;
    *) exit 0 ;;
esac
EOF
cat > "$work/bin/openssl" <<'EOF'
#!/bin/bash
case "$1" in
    s_client) echo "DUMMY CERT" ;;
    x509)
        case "$*" in
            *-enddate*) echo "notAfter=Dec 31 23:59:59 2026 GMT" ;;
            *-checkend*) exit "${STUB_CERT_EXPIRING:-0}" ;;
        esac
        ;;
esac
EOF
cat > "$work/bin/curl" <<'EOF'
#!/bin/bash
exit "${STUB_CURL_RC:-0}"
EOF
chmod +x "$work/bin/df" "$work/bin/systemctl" "$work/bin/openssl" "$work/bin/curl"

rm -rf "$work/health-state/alerts" "$work/health-state/probes" "$work/health-state/smart-pending"
mkdir -p "$work/health-state/alerts" "$work/health-state/probes" "$work/health-state/smart-pending"
printf 'ping http://127.0.0.1:9/nope\n' > "$work/health-dir/probes"
: > "$work/health-dir/expected-drives"
: > "$work/health-dir/expected-backups"
printf 'SMART A\nbody A\n' > "$work/health-state/smart-pending/1.alert"
printf 'SMART B\nbody B\n' > "$work/health-state/smart-pending/2.alert"

: > "$NOTIFY_LOG"
PATH="$work/bin:$PATH" STUB_DF_PCT=85 STUB_FAILED_UNIT="bad.service" STUB_CERT_EXPIRING=1 \
    STUB_CURL_RC=1 NOTIFY_RC=1 NOTIFY_LOG="$NOTIFY_LOG" \
    HOMELAB_HEALTH_STATE="$work/health-state" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    "$libexec/homelab-health"
[ -f "$work/health-state/status.txt" ] || fail "status.txt was not written"
grep -q '❌ /var: 85% used' "$work/health-state/status.txt" || fail "disk >80% not flagged"
grep -q '❌ failed units: 1' "$work/health-state/status.txt" || fail "failed unit not flagged"
grep -q '❌ certificate' "$work/health-state/status.txt" || fail "expiring cert not flagged"
# With NOTIFY_RC=1, SMART retry breaks after 1.alert instead of hammering all queued alerts.
smart_tries="$(grep -c '^high	SMART ' "$NOTIFY_LOG" || true)"
[ "$smart_tries" -eq 1 ] || fail "expected SMART pending retry to stop on first notify failure, got $smart_tries"

rm -f "$work/health-state/smart-pending/"*.alert
PATH="$work/bin:$PATH" STUB_DF_PCT=85 STUB_FAILED_UNIT="bad.service" STUB_CERT_EXPIRING=1 \
    STUB_CURL_RC=1 NOTIFY_RC=0 NOTIFY_LOG="$NOTIFY_LOG" \
    HOMELAB_HEALTH_STATE="$work/health-state" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    "$libexec/homelab-health"
PATH="$work/bin:$PATH" STUB_DF_PCT=79 STUB_FAILED_UNIT="bad.service" STUB_CERT_EXPIRING=1 \
    STUB_CURL_RC=1 NOTIFY_RC=0 NOTIFY_LOG="$NOTIFY_LOG" \
    HOMELAB_HEALTH_STATE="$work/health-state" HOMELAB_NOTIFY="$work/bin/notify-stub" \
    HOMELAB_HEALTH_DIR="$work/health-dir" HOMELAB_ALERTING_DIR="$work/alerting" \
    HOMELAB_SECRETS_DIR="$work/secrets" HOMELAB_GOTOHP_STATE="$work/gotohp-state" \
    HOMELAB_DATA_ROOT="$work/data" HOMELAB_ROUTER_SSH_CONFIG="$work/no-ssh-config" \
    "$libexec/homelab-health"
grep -q '❌ /var: 79% used' "$work/health-state/status.txt" || fail "disk hysteresis failed at 79%"
grep -q 'Service ping has not responded for 3 hours' "$NOTIFY_LOG" || fail "3-hour probe threshold did not alert"

echo "PASS: all monitoring and service helper checks passed"
