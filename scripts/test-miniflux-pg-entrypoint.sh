#!/usr/bin/env bash
# Checks the decisions in the Miniflux Postgres entrypoint wrapper (first install, current
# major, upgrade, refusals, undoing an unfinished upgrade, rollback, cleanup), with the image's
# entrypoint and pg_restore stubbed. The real thing against real images is
# scripts/test-miniflux-pg-upgrade.sh.
# Usage: scripts/test-miniflux-pg-entrypoint.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/share/homelab/miniflux-postgres/entrypoint.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin"
cat > "$work/bin/entry" <<'EOF'
#!/bin/sh
printf 'entry args=%s restore=%s file=%s\n' "$*" "${HOMELAB_PG_RESTORE:-}" "${HOMELAB_PG_RESTORE_FILE:-}" > "$ENTRY_LOG"
EOF
cat > "$work/bin/pg_restore" <<'EOF'
#!/bin/sh
exit "${STUB_RESTORE_LIST_RC:-0}"
EOF
chmod +x "$work/bin/"*

reset() {  # $1 = data version on disk ("" for none)
    rm -rf "$work/data" "$work/dumps" "$work/stage"
    mkdir -p "$work/data" "$work/dumps"
    if [ -n "$1" ]; then
        mkdir -p "$work/data/pgdata"
        printf '%s\n' "$1" > "$work/data/pgdata/PG_VERSION"
        echo "rows" > "$work/data/pgdata/payload"
    fi
    printf 'PGDMP-fake' > "$work/dumps/miniflux.dump"
    : > "$work/entry.log"
}

run() {  # $1 = image major; extra env via the caller
    PATH="$work/bin:$PATH" PGDATA="$work/data/pgdata" PG_MAJOR="$1" \
        HOMELAB_PG_DUMP="$work/dumps/miniflux.dump" HOMELAB_PG_RESTORE_FILE="$work/stage" \
        HOMELAB_PG_ENTRYPOINT="$work/bin/entry" HOMELAB_PG_CHOWN=true ENTRY_LOG="$work/entry.log" \
        sh "$script" postgres > "$work/out" 2> "$work/err"
}
started() { grep -q '^entry args=postgres' "$work/entry.log"; }

# 1. First install: no data directory, starts the image as usual, no restore.
reset ""
run 18 || fail "first install failed: $(cat "$work/err")"
started || fail "first install did not start the image"
grep -q 'restore= ' "$work/entry.log" || fail "first install asked for a restore"

# 2. Current major: starts; old copies past the keep time are removed, recent ones kept.
reset 18
mkdir -p "$work/data/pgdata.pg16.old" "$work/data/pgdata.pg16.recent"
touch -t 202001010000 "$work/data/pgdata.pg16.old"
run 18 || fail "current major failed: $(cat "$work/err")"
started || fail "current major did not start"
[ ! -e "$work/data/pgdata.pg16.old" ] || fail "an old copy was not cleaned up"
[ -d "$work/data/pgdata.pg16.recent" ] || fail "a recent copy was removed"

# 3. Upgrade: data moved aside, sentinel written, dump staged, restore requested.
reset 16
run 18 || fail "upgrade failed: $(cat "$work/err")"
started || fail "upgrade did not start the image"
grep -q 'restore=1' "$work/entry.log" || fail "upgrade did not request the restore"
grep -q "file=$work/stage" "$work/entry.log" || fail "restore file not passed"
[ -s "$work/stage" ] || fail "dump not staged"
[ ! -e "$work/data/pgdata" ] || fail "the old data directory was not moved away"
old="$(sed -n 1p "$work/data/upgrade-in-progress")"
[ "$(sed -n 2p "$work/data/upgrade-in-progress")" = 18 ] || fail "sentinel lacks the target major"
[ -f "$work/data/$old/payload" ] || fail "old data not kept as $old"

# 3b. The next start after the restore wrote its marker: the upgrade is finished.
mkdir -p "$work/data/pgdata"; printf '18\n' > "$work/data/pgdata/PG_VERSION"; touch "$work/data/pgdata/.homelab-restore-complete"
run 18 || fail "start after a finished upgrade failed: $(cat "$work/err")"
[ ! -e "$work/data/upgrade-in-progress" ] || fail "sentinel left after a finished upgrade"
started || fail "did not start after a finished upgrade"

# 4. Unfinished upgrade (no marker): put the old data back, block retries, refuse to start.
reset 16
run 18 || fail "setup upgrade failed"
mkdir -p "$work/data/pgdata"; printf '18\n' > "$work/data/pgdata/PG_VERSION"   # partial new cluster
: > "$work/entry.log"
if run 18; then fail "an unfinished upgrade was retried at once"; fi
grep -q 'did not finish' "$work/err" || fail "no undo message: $(cat "$work/err")"
[ "$(cat "$work/data/pgdata/PG_VERSION")" = 16 ] || fail "old data not put back"
[ -f "$work/data/pgdata/payload" ] || fail "old payload lost"
[ ! -e "$work/data/upgrade-in-progress" ] || fail "sentinel not cleared after the undo"
grep -q '^18 ' "$work/data/upgrade-blocked" || fail "retry block not written"
started && fail "image started during a blocked upgrade"
# ...and the old image (the rollback) starts on the restored data.
run 16 || fail "the old image could not start on the restored data: $(cat "$work/err")"
started || fail "old image did not start"

# 5. While blocked, the new image refuses; once the block is old enough it tries again.
reset 16
printf '18 %s\n' "$(date +%s)" > "$work/data/upgrade-blocked"
if run 18; then fail "upgrade ran during the retry block"; fi
grep -q 'failed recently' "$work/err" || fail "no retry-block message"
[ -f "$work/data/pgdata/payload" ] || fail "data touched during a block"
printf '18 %s\n' "$(( $(date +%s) - 7 * 86400 ))" > "$work/data/upgrade-blocked"
run 18 || fail "upgrade did not retry after the block expired: $(cat "$work/err")"
grep -q 'restore=1' "$work/entry.log" || fail "no restore after the block expired"

# 6. Refusals leave the data untouched.
reset 16; rm -f "$work/dumps/miniflux.dump"
if run 18; then fail "upgraded without a dump"; fi
[ -f "$work/data/pgdata/payload" ] && [ ! -e "$work/data/upgrade-in-progress" ] || fail "data touched without a dump"
reset 16; touch -t 202001010000 "$work/dumps/miniflux.dump"
if run 18; then fail "upgraded with a stale dump"; fi
grep -q 'older than' "$work/err" || fail "no stale-dump message"
[ -f "$work/data/pgdata/payload" ] || fail "data touched with a stale dump"
reset 16
if STUB_RESTORE_LIST_RC=1 run 18; then fail "upgraded with an unreadable dump"; fi
[ -f "$work/data/pgdata/payload" ] || fail "data touched with an unreadable dump"
reset 16; : > "$work/dumps/miniflux.dump"
if run 18; then fail "upgraded with an empty dump"; fi

# 7. Rolled back after a successful upgrade: the older copy is put back.
reset 16
run 18 || fail "setup upgrade failed"
mkdir -p "$work/data/pgdata"; printf '18\n' > "$work/data/pgdata/PG_VERSION"; touch "$work/data/pgdata/.homelab-restore-complete"
run 16 || fail "rollback failed: $(cat "$work/err")"
[ "$(cat "$work/data/pgdata/PG_VERSION")" = 16 ] || fail "older copy not put back after a rollback"
[ -f "$work/data/pgdata/payload" ] || fail "older payload missing after a rollback"
compgen -G "$work/data/pgdata.pg18.rolledback*" >/dev/null || fail "newer data not kept"
# Newer data with no older copy: refuse.
reset 18
if run 16; then fail "an older image started on newer data"; fi

echo "PASS miniflux postgres entrypoint"
