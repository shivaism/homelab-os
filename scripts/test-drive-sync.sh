#!/usr/bin/env bash
# Checks drive-sync's one-way rclone sync flags, runtime config copy, --dry-run,
# MAX_DELETE override, actionable --max-delete failure hint, and resync rejection.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
script="$here/rootfs/usr/libexec/homelab/drive-sync"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/creds" "$work/state" "$work/runtime" "$work/docs"
printf '[personal]\ntype = drive\n' > "$work/creds/rclone-personal.conf"

if ! command -v flock >/dev/null 2>&1; then
    printf '#!/bin/bash\nexit 0\n' > "$work/bin/flock"
fi
cat > "$work/bin/date" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-Is" ]; then
    exec /bin/date "+%Y-%m-%dT%H:%M:%S%z"
fi
exec /bin/date "$@"
EOF

cat > "$work/bin/rclone" <<'EOF'
#!/bin/bash
echo "$*" >> "$WORK/rclone.calls"
if [ "${FAIL_MAX_DELETE:-0}" = "1" ]; then
    echo "ERROR : Fatal error: max-delete limit exceeded" >&2
    exit 8
fi
exit 0
EOF
chmod +x "$work/bin/"*

run_sync() {
    env WORK="$work" PATH="$work/bin:$PATH" \
        CREDENTIALS_DIRECTORY="$work/creds" STATE_DIRECTORY="$work/state" \
        RUNTIME_DIRECTORY="$work/runtime" DRIVE_SYNC_DEST="$work/docs" \
        bash "$script" "$@" > "$work/log" 2>&1 || { cat "$work/log" >&2; fail "drive-sync exited with an error"; }
}

# 1. Default run uses one-way sync with expected flags and runtime config copy.
run_sync
grep -q "^sync personal: $work/docs " "$work/rclone.calls" || fail "expected one-way rclone sync call"
grep -q -- "--config $work/runtime/rclone-personal.conf" "$work/rclone.calls" || fail "did not use runtime config copy"
grep -q -- "--drive-export-formats docx,xlsx,pptx" "$work/rclone.calls" || fail "missing --drive-export-formats"
grep -q -- "--max-delete 1000" "$work/rclone.calls" || fail "missing default --max-delete 1000"
grep -q -- "--track-renames" "$work/rclone.calls" || fail "missing --track-renames"
grep -q -- "--links" "$work/rclone.calls" || fail "missing --links"
grep -q -- "--fast-list" "$work/rclone.calls" || fail "missing --fast-list"
if grep -q -- "--dry-run" "$work/rclone.calls"; then
    fail "unexpected --dry-run on normal run"
fi

# 2. --dry-run and MAX_DELETE override pass through.
: > "$work/rclone.calls"
MAX_DELETE=250 run_sync --dry-run
grep -q -- "--max-delete 250" "$work/rclone.calls" || fail "MAX_DELETE override not applied"
grep -q -- "--dry-run" "$work/rclone.calls" || fail "--dry-run not passed through"

# 3. --max-delete failure prints actionable hint.
: > "$work/rclone.calls"
if FAIL_MAX_DELETE=1 env WORK="$work" PATH="$work/bin:$PATH" \
        CREDENTIALS_DIRECTORY="$work/creds" STATE_DIRECTORY="$work/state" \
        RUNTIME_DIRECTORY="$work/runtime" DRIVE_SYNC_DEST="$work/docs" \
        bash "$script" > "$work/log" 2>&1; then
    fail "expected drive-sync to fail on max-delete"
fi
grep -q "MAX_DELETE=-1" "$work/log" || fail "missing MAX_DELETE=-1 recovery hint"

# 4. Legacy resync mode is rejected without invoking rclone.
: > "$work/rclone.calls"
if env WORK="$work" PATH="$work/bin:$PATH" \
        CREDENTIALS_DIRECTORY="$work/creds" STATE_DIRECTORY="$work/state" \
        RUNTIME_DIRECTORY="$work/runtime" DRIVE_SYNC_DEST="$work/docs" \
        bash "$script" resync > "$work/log" 2>&1; then
    fail "expected resync to be rejected"
fi
[ ! -s "$work/rclone.calls" ] || fail "resync invoked rclone"
grep -q "one-way pull" "$work/log" || fail "missing one-way pull explanation on resync"

echo "ok: drive-sync runs one-way pull with --track-renames, --max-delete, and runtime config"
