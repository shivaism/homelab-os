#!/usr/bin/env bash
# Checks that drive-sync clears rclone's lock file only when the PID that took it is gone (a
# live lock is left alone), and that a failed run recovers a wedged bisync with a resync —
# except a --max-delete safety abort, which stays wedged behind a marker until an explicit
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

# A workdir as a killed run leaves it: no prior listing, but the rotated remains of one.
seed_wedge() {
    rm -f "$work/cache"/*
    printf 'old\n' > "$work/cache/var_srv_data_Documents..personal_.path1.lst-old"
    printf 'old\n' > "$work/cache/var_srv_data_Documents..personal_.path2.lst-old"
    printf 'new\n' > "$work/cache/var_srv_data_Documents..personal_.path1.lst-new"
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

# 3. A healthy sync: one call, no recovery, and a leftover max-delete marker is cleared.
rm -f "$work/rclone.calls" "$work/cache"/* "$work/state"/*
seed_listings
printf 'max-delete\n' > "$work/state/max-delete-abort"
run_sync
[ "$(ncalls)" -eq 1 ] || fail "a healthy sync made $(ncalls) rclone calls"
[ ! -e "$work/state/max-delete-abort" ] || fail "a healthy sync kept the max-delete marker"

# 4. A listing failure wedges bisync, and the same run recovers it with a resync. The
#    recovered run is a successful run, so it consumes github-export's mass-delete raise.
rm -f "$work/rclone.calls" "$work/cache"/* "$work/state"/*
seed_listings
printf '5\n' > "$work/state/mass-delete"
echo listing > "$work/fail-mode"
run_sync
[ "$(ncalls)" -eq 2 ] || fail "the recovery made $(ncalls) rclone calls"
sed -n '2p' "$work/rclone.calls" | grep -q -- --resync || fail "the second call was not a resync"
grep -q "recovering it with a resync" "$work/log" || fail "the recovery was not logged"
[ ! -e "$work/state/mass-delete" ] || fail "the recovered run did not consume the mass-delete raise"

# 5. A --max-delete safety abort stays wedged, and the marker makes later runs stay out of
#    it too: the deletions are what the guard is holding back, so no automatic resync.
rm -f "$work/rclone.calls" "$work/cache"/* "$work/state"/*
seed_listings
echo max-delete > "$work/fail-mode"
run_sync_expect_fail
[ "$(ncalls)" -eq 1 ] || fail "a max-delete abort made $(ncalls) rclone calls"
[ -e "$work/state/max-delete-abort" ] || fail "the max-delete abort left no marker"
rm -f "$work/rclone.calls"
echo no-prior > "$work/fail-mode"
run_sync_expect_fail
[ "$(ncalls)" -eq 1 ] || fail "the run after a max-delete abort made $(ncalls) rclone calls"

# 6. The same wedge without the marker — the run after a hard kill — recovers itself.
rm -f "$work/rclone.calls" "$work/cache"/* "$work/state"/*
seed_wedge
echo no-prior > "$work/fail-mode"
run_sync
[ "$(ncalls)" -eq 2 ] || fail "the run after a kill made $(ncalls) rclone calls"
sed -n '2p' "$work/rclone.calls" | grep -q -- --resync || fail "the run after a kill did not resync"

# 7. A failure before listing leaves the prior listings alone: no wedge, no recovery.
rm -f "$work/rclone.calls" "$work/cache"/* "$work/state"/*
seed_listings
echo pre-listing > "$work/fail-mode"
run_sync_expect_fail
[ "$(ncalls)" -eq 1 ] || fail "a pre-listing failure made $(ncalls) rclone calls"
[ -e "$work/cache/var_srv_data_Documents..personal_.path1.lst" ] || fail "a pre-listing failure removed the prior listing"
[ ! -e "$work/state/max-delete-abort" ] || fail "a pre-listing failure wrote the max-delete marker"

# 8. A fresh workdir has no prior state: the first run must be an explicit resync, so no
#    recovery happens on its failure.
rm -f "$work/rclone.calls" "$work/cache"/* "$work/state"/*
echo no-prior > "$work/fail-mode"
run_sync_expect_fail
[ "$(ncalls)" -eq 1 ] || fail "a fresh workdir's failed run made $(ncalls) rclone calls"

# 9. An explicit resync clears the marker from a max-delete wedge, and a failed one does not
#    nest a recovery inside itself.
rm -f "$work/rclone.calls" "$work/cache"/* "$work/state"/*
printf 'max-delete\n' > "$work/state/max-delete-abort"
run_sync resync
[ "$(ncalls)" -eq 1 ] || fail "an explicit resync made $(ncalls) rclone calls"
[ ! -e "$work/state/max-delete-abort" ] || fail "a successful explicit resync kept the marker"
rm -f "$work/rclone.calls"
touch "$work/resync-fails"
run_sync_expect_fail resync
[ "$(ncalls)" -eq 1 ] || fail "a failed explicit resync made $(ncalls) rclone calls"

# 10. A recovery resync that itself trips the guard leaves the marker: the wedge stays
#     for a human, and the next run does not try the resync again.
rm -f "$work/rclone.calls" "$work/cache"/* "$work/state"/* "$work/resync-fails"
seed_listings
echo listing > "$work/fail-mode"
touch "$work/resync-max-delete"
run_sync_expect_fail
[ "$(ncalls)" -eq 2 ] || fail "the recovery attempt made $(ncalls) rclone calls"
[ -e "$work/state/max-delete-abort" ] || fail "the aborted recovery left no marker"
rm -f "$work/rclone.calls"
echo no-prior > "$work/fail-mode"
rm -f "$work/resync-max-delete"
run_sync_expect_fail
[ "$(ncalls)" -eq 1 ] || fail "the run after an aborted recovery made $(ncalls) rclone calls"

echo "ok: drive-sync clears only stale rclone locks, and recovers a wedged bisync except after a max-delete abort"
