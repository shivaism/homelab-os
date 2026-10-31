#!/usr/bin/env bash
# Checks the decisions in drive-changes, with curl, rclone and systemctl replaced by stubs, so it
# never reaches Google or the sync unit. Checks: the first run only saves a position; no changes
# does nothing; changes while a sync runs do nothing; changes with an idle sync ask for one; a
# failed sync waits before asking again; mark saves the position; the token is reused until it
# is old, and a run's start and commit keep the position right. Needs jq.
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
    *) if [ "${FAKE_CHANGES:-no}" = yes ]; then echo '{"changes":[{"fileId":"x"}]}'; else echo '{"changes":[]}'; fi ;;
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

echo "drive-changes decisions: PASS"
