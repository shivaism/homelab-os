#!/usr/bin/env bash
# Checks that drive-sync clears rclone's lock file only when the PID that took it is gone. A live
# lock is left alone. rclone is stubbed, so nothing is synced.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
script="$here/rootfs/usr/libexec/homelab/drive-sync"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/creds" "$work/state" "$work/cache"
printf '[personal]\ntype = drive\n' > "$work/creds/rclone-personal.conf"

# rclone stub: records its arguments and succeeds.
cat > "$work/bin/rclone" <<'EOF'
#!/bin/bash
echo "$*" >> "$WORK/rclone.calls"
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

run_sync() {
    env WORK="$work" PATH="$work/bin:$PATH" \
        CREDENTIALS_DIRECTORY="$work/creds" STATE_DIRECTORY="$work/state" \
        CACHE_DIRECTORY="$work/cache" \
        bash "$script" sync > "$work/log" 2>&1 || { cat "$work/log" >&2; fail "drive-sync exited with an error"; }
}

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

# 2. The lock's PID is alive (this shell): the lock is kept, and rclone is not run for it.
rm -f "$work/rclone.calls"
write_lock "$$"
run_sync
[ -e "$lock" ] || fail "a lock held by a live process was removed"

echo "ok: drive-sync clears only stale rclone locks"
