#!/usr/bin/env bash
# Checks that drive-sync clears rclone's lock file only when the PID that took it is gone (a
# live lock is left alone), passes --recover --resilient on plain syncs without running a
# destructive --resync on failure, and holds syncs behind max-delete-abort until an explicit
# resync clears it. rclone is stubbed, so nothing is synced.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
script="$here/rootfs/usr/libexec/homelab/drive-sync"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/creds" "$work/state" "$work/cache"
printf '[personal]\ntype = drive\n' > "$work/creds/rclone-personal.conf"

# rclone stub: records its arguments, and behaves as $WORK tells it to. A plain run consults
# $WORK/fail-mode; a resync run succeeds unless $WORK/resync-fails exists. The listing files
# it writes and removes mimic what rclone bisync does to its workdir: a run that gets past
# the start of listing rotates the prior .lst to .lst-old, so a failure there leaves the
# workdir without the .lst a plain sync needs.
cat > "$work/bin/rclone" <<'EOF'
#!/bin/bash
echo "$*" >> "$WORK/rclone.calls"
cache="$WORK/cache"
p1="$cache/var_srv_data_Documents..personal_.path1.lst"
p2="$cache/var_srv_data_Documents..personal_.path2.lst"
wedge() {
    rm -f -- "$p1" "$p2"
    printf 'old\n' > "${p1}-old"
    printf 'old\n' > "${p2}-old"
    printf 'new\n' > "${p1}-new"
    printf 'err\n' > "${p1}-err"
}
if [[ "$*" == *--resync* ]]; then
    if [ -e "$WORK/resync-fails" ]; then
        echo "ERROR : Bisync critical error: the resync failed" >&2
        exit 7
    fi
    if [ -e "$WORK/resync-max-delete" ]; then
        echo "ERROR : Bisync critical error: --max-delete counter has been exceeded, Safety abort!" >&2
        exit 7
    fi
    printf 'listing\n' > "$p1"
    printf 'listing\n' > "$p2"
    exit 0
fi
case "$(cat "$WORK/fail-mode" 2>/dev/null)" in
    listing)
        wedge
        echo "INFO  : Building Path1 and Path2 listings"
        echo "ERROR : Bisync critical error: directory not found" >&2
        exit 7
        ;;
    max-delete)
        wedge
        echo "ERROR : Bisync critical error: --max-delete counter has been exceeded, Safety abort!" >&2
        exit 7
        ;;
    no-prior)
        # The workdir is already wedged (or was never initialized): rclone aborts before
        # listing starts, touching nothing.
        echo "ERROR : Bisync critical error: cannot find prior Path1 or Path2 listings" >&2
        exit 7
        ;;
    pre-listing)
        # A failure before listing starts leaves the prior listings in place.
        echo "ERROR : didn't find section in config file" >&2
        exit 7
        ;;
    *)
        printf 'listing\n' > "$p1"
        printf 'listing\n' > "$p2"
        exit 0
        ;;
esac
EOF
chmod +x "$work/bin/rclone"

# A lock file in the same shape rclone writes.
write_lock() {
    local pid="$1"
    cat > "$work/cache/var_srv_data_Documents..personal_.lck" <<EOF
{
	"Session": "/var/cache/drive-sync/var_srv_data_Documents..personal_",
	"PID": "$pid",
	"TimeRenewed": "2026-11-07T16:42:14.251490039+09:00",
	"TimeExpires": "2226-09-20T16:42:14.251490136+09:00"
}
EOF
}

# Listings as a successful run leaves them, so a plain sync has a prior state to compare with.
seed_listings() {
    printf 'listing\n' > "$work/cache/var_srv_data_Documents..personal_.path1.lst"
    printf 'listing\n' > "$work/cache/var_srv_data_Documents..personal_.path2.lst"
}

run_sync() {
    env WORK="$work" PATH="$work/bin:$PATH" \
        CREDENTIALS_DIRECTORY="$work/creds" STATE_DIRECTORY="$work/state" \
        CACHE_DIRECTORY="$work/cache" \
        bash "$script" "${1:-sync}" > "$work/log" 2>&1 || { cat "$work/log" >&2; fail "drive-sync exited with an error"; }
}

run_sync_expect_fail() {
    if env WORK="$work" PATH="$work/bin:$PATH" \
        CREDENTIALS_DIRECTORY="$work/creds" STATE_DIRECTORY="$work/state" \
        CACHE_DIRECTORY="$work/cache" \
        bash "$script" "${1:-sync}" > "$work/log" 2>&1; then
        cat "$work/log" >&2
        fail "drive-sync was expected to fail but exited 0"
    fi
}

# ncalls: how many rclone invocations the current run made.
ncalls() { wc -l < "$work/rclone.calls"; }

lock="$work/cache/var_srv_data_Documents..personal_.lck"

# A PID that has exited, so it is certainly gone.
bash -c 'exit 0' &
dead_pid=$!
wait "$dead_pid"

# 1. The lock's PID is gone: the lock is removed, and the sync runs.
write_lock "$dead_pid"
run_sync
[ ! -e "$lock" ] || fail "a stale lock was not removed"
grep -q bisync "$work/rclone.calls" || fail "the sync did not run after clearing the stale lock"
grep -q "removed a stale rclone lock" "$work/log" || fail "the removal was not logged"

# 2. PID reuse: a live non-rclone process (this shell) is treated as stale and cleared,
#    while a live process whose /proc/<pid>/comm is "rclone" is kept (tested on Linux).
rm -f "$work/rclone.calls"
write_lock "$$"
run_sync
[ ! -e "$lock" ] || fail "a stale lock whose PID was reused by a non-rclone process was not removed"

if [ -r "/proc/$$/comm" ]; then
    # Use a zero-child FIFO read rather than copying /bin/sleep: Ubuntu 26.04's uutils
    # coreutils rejects an unknown argv[0] ("rclone"), and spawning a child sleep leaves an
    # orphaned process holding CI's stdout pipe open after kill.
    mkfifo "$work/rclone.fifo"
    printf '#!/bin/bash\nread -r _ <> "%s/rclone.fifo"\n' "$work" > "$work/rclone"
    chmod +x "$work/rclone"
    "$work/rclone" &
    live_rclone_pid=$!
    rm -f "$work/rclone.calls"
    write_lock "$live_rclone_pid"
    run_sync
    kill "$live_rclone_pid" 2>/dev/null || true
    wait "$live_rclone_pid" 2>/dev/null || true
    [ -e "$lock" ] || fail "a lock held by a live rclone process was removed"
fi

# 3. A plain sync while max-delete-abort exists refuses immediately without calling rclone.
rm -f "$work/rclone.calls" "$work/cache"/* "$work/state"/*
seed_listings
printf 'max-delete\n' > "$work/state/max-delete-abort"
run_sync_expect_fail
[ ! -e "$work/rclone.calls" ] || fail "a sync blocked by max-delete-abort still invoked rclone"

# 4. A mid-run failure never runs an automatic --resync (which would overwrite Drive edits
#    and resurrect deletions), and preserves mass-delete for the next plain --recover run.
rm -f "$work/rclone.calls" "$work/cache"/* "$work/state"/*
seed_listings
printf '5\n' > "$work/state/mass-delete"
echo listing > "$work/fail-mode"
run_sync_expect_fail
[ "$(ncalls)" -eq 1 ] || fail "a failed sync made $(ncalls) rclone calls instead of 1"
grep -q -- '--recover --resilient' "$work/rclone.calls" || fail "plain sync did not pass --recover --resilient"
grep -q -- '--max-delete 25' "$work/rclone.calls" || fail "plain sync did not apply mass-delete raise"
if grep -q -- '--resync' "$work/rclone.calls"; then
    fail "a failed sync ran a destructive automatic --resync"
fi
[ -e "$work/state/mass-delete" ] || fail "a failed sync consumed the mass-delete raise"
rm -f "$work/fail-mode" "$work/rclone.calls"
run_sync
[ "$(ncalls)" -eq 1 ] || fail "the next sync made $(ncalls) rclone calls"
[ ! -e "$work/state/mass-delete" ] || fail "the successful sync did not consume mass-delete"

# 5. A --max-delete safety abort writes max-delete-abort, and later plain syncs refuse
#    before calling rclone until an explicit resync clears it.
rm -f "$work/rclone.calls" "$work/cache"/* "$work/state"/*
seed_listings
echo max-delete > "$work/fail-mode"
run_sync_expect_fail
[ "$(ncalls)" -eq 1 ] || fail "a max-delete abort made $(ncalls) rclone calls"
[ -e "$work/state/max-delete-abort" ] || fail "the max-delete abort left no marker"
rm -f "$work/rclone.calls" "$work/fail-mode"
run_sync_expect_fail
[ ! -e "$work/rclone.calls" ] || fail "the run after a max-delete abort called rclone"

# 6. An explicit resync clears the marker from a max-delete wedge, and a failed one does not
#    nest a recovery inside itself.
rm -f "$work/rclone.calls"
run_sync resync
[ "$(ncalls)" -eq 1 ] || fail "an explicit resync made $(ncalls) rclone calls"
grep -q -- '--resync' "$work/rclone.calls" || fail "explicit resync did not pass --resync"
[ ! -e "$work/state/max-delete-abort" ] || fail "a successful explicit resync kept the marker"
rm -f "$work/rclone.calls"
touch "$work/resync-fails"
run_sync_expect_fail resync
[ "$(ncalls)" -eq 1 ] || fail "a failed explicit resync made $(ncalls) rclone calls"

# 7. An explicit resync that itself trips --max-delete writes max-delete-abort.
rm -f "$work/rclone.calls" "$work/resync-fails"
touch "$work/resync-max-delete"
run_sync_expect_fail resync
[ "$(ncalls)" -eq 1 ] || fail "the aborted resync made $(ncalls) rclone calls"
[ -e "$work/state/max-delete-abort" ] || fail "the aborted resync left no marker"

echo "ok: drive-sync clears only stale locks, uses --recover --resilient, and holds max-delete aborts"
