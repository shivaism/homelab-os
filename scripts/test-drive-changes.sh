#!/usr/bin/env bash
# Checks the decisions in drive-changes, with curl, rclone and systemctl replaced by stubs, so it
# never reaches Google or the sync unit. Checks: the first run only saves a position; no changes
# does nothing; changes while a sync runs do nothing; changes with an idle sync ask for one; a
# failed sync waits before asking again; mark saves the position; the token is reused until it
# is old, and a run's start and commit keep the position right; an expired position is re-read
# with a sync asked for, and a network failure is not mistaken for an expired one. Needs jq.
#
# Usage: scripts/test-drive-changes.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/homelab/drive-changes"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# Stubs. Their behaviour comes from environment variables, and every call is logged.
mkdir -p "$work/bin"
cat > "$work/bin/curl" <<'STUB'
#!/bin/bash
cat > /dev/null
url="${*: -1}"
echo "curl ${url##*/}" >> "$CALLS"
case "$url" in
    *startPageToken*) printf '{"startPageToken":"%s"}\n' "$FAKE_START" ;;
    *)
        # A Google answer the script should treat as a rejected position, a server
        # error it should ride out, or a network failure it should not. The code is
        # appended after a newline, the way curl's -w '\n%{http_code}' prints it.
        if [ -n "${FAKE_CHANGES_CODE:-}" ]; then
            printf '{"error":{"code":%s,"message":"stub"}}\n%s' "$FAKE_CHANGES_CODE" "$FAKE_CHANGES_CODE"
            exit 0
        fi
        if [ -n "${FAKE_CHANGES_NETFAIL:-}" ]; then
            echo "curl: (7) Failed to connect" >&2
            exit 7
        fi
        if [ "${FAKE_CHANGES:-no}" = yes ]; then printf '{"changes":[{"fileId":"x"}]}\n200'; else printf '{"changes":[]}\n200'; fi ;;
esac
STUB
cat > "$work/bin/rclone" <<'STUB'
#!/bin/bash
# Only "about" is used. It writes a fresh token to the config it is given, as rclone does.
config=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --config) config="$2"; shift ;;
    esac
    shift
done
echo "rclone about" >> "$CALLS"
sed -i.bak 's/"access_token":"[^"]*"/"access_token":"fresh"/' "$config"
STUB
cat > "$work/bin/systemctl" <<'STUB'
#!/bin/bash
case "$*" in
    *ActiveState*) echo "${FAKE_ACTIVE:-inactive}" ;;
    *Result*) echo "${FAKE_RESULT:-success}" ;;
esac
STUB
chmod +x "$work/bin/"*

state="$work/state"
creds="$work/creds"
mkdir -p "$state" "$creds"
cat > "$creds/rclone-personal.conf" <<'CONF'
[personal]
type = drive
scope = drive
token = {"access_token":"old","token_type":"Bearer","refresh_token":"r","expiry":"2000-01-01T00:00:00Z"}
CONF

export PATH="$work/bin:$PATH"
export STATE_DIRECTORY="$state" CREDENTIALS_DIRECTORY="$creds" CALLS="$work/calls"
export FAKE_START=100

# run <mode> [VAR=value ...]: runs drive-changes with the stubs, and the given variables set.
run() { local mode="$1"; shift; : > "$CALLS"; env "$@" bash "$script" "$mode" 2> "$work/log"; }
calls_to() { grep -c "$1" "$CALLS" || true; }

# 1. First run: saves the position and asks for nothing.
run check
[ "$(cat "$state/changes-position")" = 100 ] || fail "first run did not save the position"
[ ! -e "$state/trigger" ] || fail "first run asked for a sync"

# 2. No changes: nothing is asked for.
echo 100 > "$state/changes-position"
run check FAKE_CHANGES=no
[ ! -e "$state/trigger" ] || fail "no changes still asked for a sync"

# 3. Changes while the sync runs: nothing is asked for; the check waits for the next minute.
run check FAKE_CHANGES=yes FAKE_ACTIVE=activating
[ ! -e "$state/trigger" ] || fail "a sync was asked for while one was running"

# 4. Changes, idle sync that last succeeded: a sync is asked for.
run check FAKE_CHANGES=yes FAKE_RESULT=success
[ -e "$state/trigger" ] || fail "changes did not ask for a sync"
rm -f "$state/trigger" "$state/last-trigger"

# 5. Changes after a failed sync, asked for recently: waits.
echo "$(( $(date +%s) - 60 ))" > "$state/last-trigger"
run check FAKE_CHANGES=yes FAKE_RESULT=failed
[ ! -e "$state/trigger" ] || fail "a failed sync was retried before the wait was over"

# 6. Changes after a failed sync, last asked for long ago: asks again.
echo "$(( $(date +%s) - 4000 ))" > "$state/last-trigger"
run check FAKE_CHANGES=yes FAKE_RESULT=failed
[ -e "$state/trigger" ] || fail "a failed sync was not retried after the wait"
rm -f "$state/trigger" "$state/last-trigger"

# 7. start saves a pending position and leaves the current one alone; commit keeps it.
echo 100 > "$state/changes-position"
run start FAKE_START=205
[ "$(cat "$state/changes-position.pending")" = 205 ] || fail "start did not save the pending position"
[ "$(cat "$state/changes-position")" = 100 ] || fail "start changed the current position early"
run commit
[ "$(cat "$state/changes-position")" = 205 ] || fail "commit did not keep the pending position"
[ ! -e "$state/changes-position.pending" ] || fail "commit left the pending position behind"

# A commit with nothing pending changes nothing (a run that failed before start, for example).
run commit
[ "$(cat "$state/changes-position")" = 205 ] || fail "commit with nothing pending changed the position"

# 8. The token is reused while it is young, and refreshed when it is old.
echo "$(date +%s) young" > "$state/access-token"
echo 205 > "$state/changes-position"
run check
[ "$(calls_to 'rclone about')" = 0 ] || fail "a young token was refreshed"
echo "$(( $(date +%s) - 4000 )) old" > "$state/access-token"
run check
[ "$(calls_to 'rclone about')" = 1 ] || fail "an old token was not refreshed"

# 9. An expired position (Google answers 410) is re-read from startPageToken, and a
#    sync is asked for, since anything could have changed in the gap.
echo 205 > "$state/changes-position"
run check FAKE_CHANGES_CODE=410 FAKE_START=300
[ "$(cat "$state/changes-position")" = 300 ] || fail "an expired position was not re-read"
[ -e "$state/trigger" ] || fail "an expired position did not ask for a sync"
rm -f "$state/trigger" "$state/last-trigger"

# 10. A transient network failure rides out brief blips (exiting 0) while leaving the
#     position and trigger alone, and fails the unit once consecutive failures reach the cap.
echo 300 > "$state/changes-position"
echo 0 > "$state/last-trigger"
rm -f "$state/changes-fails"
run check FAKE_CHANGES_NETFAIL=yes DRIVE_CHANGES_MAX_FAILS=2
[ "$(cat "$state/changes-position")" = 300 ] || fail "a network failure changed the position"
[ ! -e "$state/trigger" ] || fail "a network failure asked for a sync"
[ "$(cat "$state/changes-fails")" = 1 ] || fail "first transient failure was not counted"
if run check FAKE_CHANGES_NETFAIL=yes DRIVE_CHANGES_MAX_FAILS=2; then
    fail "sustained network failures did not fail the check"
fi
# Next clean 200 clears the failure counter.
run check FAKE_CHANGES=no
[ ! -e "$state/changes-fails" ] || fail "a clean check did not clear changes-fails"

# 11. A 5xx is Drive trouble, not an expired position: asks for nothing, re-reads nothing,
#     and fails once the consecutive-failure cap is reached.
if run check FAKE_CHANGES_CODE=500 DRIVE_CHANGES_MAX_FAILS=1; then
    fail "a 5xx at the failure cap did not fail the check"
fi
[ "$(cat "$state/changes-position")" = 300 ] || fail "a 5xx changed the position"
[ ! -e "$state/trigger" ] || fail "a 5xx asked for a sync"
[ "$(calls_to 'startPageToken')" = 0 ] || fail "a 5xx re-read the position"

# 12. A rate limit behaves like any other non-410 error.
rm -f "$state/changes-fails"
if run check FAKE_CHANGES_CODE=429 DRIVE_CHANGES_MAX_FAILS=1; then
    fail "a rate limit at the failure cap did not fail the check"
fi
[ "$(cat "$state/changes-position")" = 300 ] || fail "a rate limit changed the position"
[ ! -e "$state/trigger" ] || fail "a rate limit asked for a sync"

echo "drive-changes decisions: PASS"
