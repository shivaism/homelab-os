#!/usr/bin/env bash
# Checks the visibility decisions in gotohp-upload: the status file the run keeps and mirrors
# for homelab-health, the heartbeat lines it writes to the journal, that the per-file debug
# stream is counted and dropped rather than logged or stored, and that success and failure
# are notified with the CLI's final counts. The CLI, the clock, sleep and the notifications
# are stubbed.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
script="$here/rootfs/usr/libexec/homelab/gotohp-upload"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/runtime" "$work/creds" "$work/state" "$work/photos/2026/01"
printf 'token\n' >"$work/creds/gotohp.config"
for i in 1 2 3 4 5; do printf 'photo %d\n' "$i" >"$work/photos/2026/01/p$i.jpg"; done
: >"$work/notify.log"

# The stub CLI imitates the real one's --log-level debug stream: one line per processed file,
# uploads and skips alike, on stderr. It holds until $RELEASE appears, so a heartbeat can
# happen while it runs, then prints the summary JSON the real CLI ends with and exits with
# $EXIT_CODE.
cat >"$work/bin/gotohp-cli" <<'EOF'
#!/bin/bash
for i in 1 2 3 4 5; do
    printf 'time=2026-11-11T05:30:00+09:00 level=INFO msg="upload success" path="/photos/p%d.jpg"\n' "$i" >&2
done
while [ ! -e "$RELEASE" ]; do
    sleep 1
done
if [ -n "$SUMMARY" ]; then
    printf '%s\n' "$SUMMARY"
fi
exit "$EXIT_CODE"
EOF

# Small sleeps really sleep; the wrapper's long heartbeat ticks become instant, so the test
# does not take minutes. Fractional arguments (the test's own polls) sleep too.
cat >"$work/bin/sleep" <<'EOF'
#!/bin/bash
case "${1:-0}" in *[!0-9]*) exec /bin/sleep "$@" ;; esac
if [ "$1" -le 2 ]; then exec /bin/sleep "$@"; fi
EOF

# The clock the wrapper sees: a fixed now, and a fixed epoch for any -d lookup, so elapsed and
# since are always 0 and the ETA branch stays out.
cat >"$work/bin/date" <<'EOF'
#!/bin/bash
case "${1:-}" in
    +%Y-*) echo '2026-11-11T05:30:00' ;;
    +%s) echo 1762839000 ;;
    -d) case "$2" in
            @*) echo 12:34 ;;
            *) echo 1762839000 ;;
        esac ;;
    *) exec /bin/date "$@" ;;
esac
EOF

cat >"$work/bin/notify" <<'EOF'
#!/bin/bash
echo "notify $*" >>"$NOTIFY_LOG"
EOF

# The stubs must be executable, or exec skips them and the real tools answer instead.
chmod +x "$work/bin"/*

export PATH="$work/bin:$PATH"
export NOTIFY_LOG="$work/notify.log"
export RELEASE="$work/release"
export CREDENTIALS_DIRECTORY="$work/creds"
export RUNTIME_DIRECTORY="$work/runtime"
export GOTOHP_UPLOAD_BIN="$work/bin/gotohp-cli"
export GOTOHP_UPLOAD_SOURCE="$work/photos"
export GOTOHP_UPLOAD_STATUS="$work/state/upload-status.json"
export GOTOHP_UPLOAD_NOTIFY="$work/bin/notify"
export GOTOHP_UPLOAD_HEARTBEAT=1

status="$GOTOHP_UPLOAD_STATUS"
live="$RUNTIME_DIRECTORY/upload-status.json"

# --- a full run: heartbeats while it works, counts at the end, no per-file noise ---
rm -f "$RELEASE"
export EXIT_CODE=0
export SUMMARY='{"total":5,"succeeded":3,"failed":0,"skipped":2}'
bash "$script" >"$work/out" 2>&1 &
wpid=$!

# The persistent status is what homelab-health reads, so wait for the mirror, which proves
# both the count and the 5-minute copy reached it.
for _ in $(seq 1 100); do
    grep -q '"files_done":5' "$status" 2>/dev/null && break
    /bin/sleep 0.1
done
grep -q '"files_done":5' "$status" || fail "the heartbeat did not mirror the counted files to the status file"
grep -q '"state":"running"' "$live" || fail "the live status is not running during the run"
grep -q 'gotohp-upload:' "$work/out" || fail "no heartbeat reached the journal"
touch "$RELEASE"
wait "$wpid" || { cat "$work/out"; fail "the upload run failed"; }

grep -q "starting: 5 files" "$work/out" || fail "the start line is missing"
if grep -q 'upload success' "$work/out"; then
    fail "per-file debug output leaked into the journal"
fi
grep -q '5/5 files (100%)' "$work/out" || fail "the heartbeat did not report the progress"
grep -q '"state":"done","ok":true,"started":"2026-11-11T05:30:00"' "$status" \
    || { cat "$status" >&2; fail "the final status does not record the success"; }
grep -q '"uploaded":"3","skipped":"2","failed":"0"' "$status" \
    || fail "the final status does not hold the CLI's counts"
grep -q "notify low Photo upload finished" "$work/notify.log" \
    || fail "the success was not notified"
grep -q "uploaded 3, skipped 2, failed 0" "$work/notify.log" \
    || fail "the success notification lacks the counts"

# --- a failing run: notified high, the status records it, the counts still reported ---
export EXIT_CODE=1
export SUMMARY='{"total":5,"succeeded":3,"failed":2,"skipped":0}'
if bash "$script" >"$work/out2" 2>&1; then
    fail "a failing upload run succeeded"
fi
grep -q "failed: exit 1" "$work/out2" || fail "the failure was not reported in the journal"
grep -q "notify high Photo upload failed" "$work/notify.log" || fail "the failure was not notified high"
grep -q '"ok":false' "$status" || fail "the status does not record the failure"

# --- a run killed before any summary: still notified, and it exits with the CLI's code ---
export EXIT_CODE=143
export SUMMARY=''
rc=0
bash "$script" >"$work/out3" 2>&1 || rc=$?
[ "$rc" -eq 143 ] || fail "the wrapper exited $rc, not the CLI's 143"
grep -q "notify high Photo upload failed" "$work/notify.log" || fail "the killed run was not notified high"
grep -q '"uploaded":"unknown"' "$status" || fail "the missing summary was not recorded as unknown"

echo "PASS gotohp-upload"
