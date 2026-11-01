#!/usr/bin/env bash
# Checks the decisions in drive-watch. inotifywait and systemctl are replaced by stubs, and the
# test plays a script of file events and sync states into the watcher. Checks: a local edit with
# no sync running starts one; a burst during a sync starts nothing; a burst that starts before a
# sync and runs into it starts nothing; a burst right after a sync starts one. Needs a POSIX
# system with mkfifo.
#
# Usage: scripts/test-drive-watch.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/homelab/drive-watch"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin"
# inotifywait: passes on whatever the test writes to the events pipe.
cat > "$work/bin/inotifywait" <<'STUB'
#!/bin/bash
exec cat "$EVENTS"
STUB
# systemctl: reports the sync state the test set, and records each start.
cat > "$work/bin/systemctl" <<'STUB'
#!/bin/bash
case "$*" in
    *ActiveState*) cat "$STATE" ;;
    *Result*) cat "$RESULT" ;;
    *start*) echo start >> "$CALLS" ;;
esac
STUB
chmod +x "$work/bin/"*

export PATH="$work/bin:$PATH"
export EVENTS="$work/events" STATE="$work/state" RESULT="$work/result" CALLS="$work/calls" DRIVE_WATCH_QUIET=1
echo success > "$work/result"
mkfifo "$EVENTS"

# play <lines...>: plays a script into the watcher. "event" is a file change, "active" and
# "inactive" set the sync's state, and "wait" lets the quiet period pass.
play() {
    local line
    : > "$CALLS"
    echo inactive > "$STATE"
    bash "$script" > "$work/log" 2>&1 &
    local watcher=$!
    {
        for line in "$@"; do
            case "$line" in
                event) echo change ;;
                active|inactive) echo "$line" > "$STATE" ;;
                wait) sleep 2 ;;
            esac
        done
    } > "$EVENTS"
    wait "$watcher"
}

starts() { wc -l < "$CALLS" | tr -d ' '; }

# 1. An edit with no sync running starts one.
play event wait
[ "$(starts)" = 1 ] || fail "an idle edit did not start a sync (starts: $(starts))"

# 2. An edit during a sync starts nothing.
play active event wait inactive wait
[ "$(starts)" = 0 ] || fail "an edit during a sync started another (starts: $(starts))"

# 3. An edit that starts before a sync and runs into it starts nothing: the sync's downloads.
play event active event wait inactive wait
[ "$(starts)" = 0 ] || fail "a burst that overlapped a sync started another (starts: $(starts))"

# 4. An edit after a sync has finished starts one.
play active inactive wait event wait
[ "$(starts)" = 1 ] || fail "an edit after a sync did not start one (starts: $(starts))"

# 5. An edit after a failed sync starts nothing, so a broken sync doesn't run on every save.
echo failed > "$work/result"
play event wait
[ "$(starts)" = 0 ] || fail "an edit after a failed sync started one (starts: $(starts))"
echo success > "$work/result"

echo "drive-watch decisions: PASS"
