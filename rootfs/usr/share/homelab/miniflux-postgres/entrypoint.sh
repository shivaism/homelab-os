#!/bin/sh
# Wraps the official postgres image's entrypoint so a new PostgreSQL major version upgrades
# itself, using the nightly Miniflux dump. Run as: /bin/sh entrypoint.sh postgres
#
# A major version cannot open the previous major's data directory, and pg_upgrade needs both
# versions' binaries, which the image does not have. Instead, when the image is newer than
# the data directory:
#   1. check the dump (present, recent, readable); if not, refuse to start without touching
#      anything, so podman auto-update rolls back to the old image (data unchanged);
#   2. move the old data directory aside (pgdata.pg<old>.<time>, kept for HOMELAB_PG_KEEP_DAYS);
#   3. start with an empty directory, so the image runs initdb and then restore.sh, which
#      loads the dump into the new cluster and writes .homelab-restore-complete.
# If the restore did not finish, the next start puts the old directory back and refuses to
# retry for HOMELAB_PG_RETRY_DAYS. If the new image is rolled back after a successful upgrade,
# the old directory is put back too (losing what was written since).
#
# Written for the busybox sh of the alpine image: nothing beyond POSIX and find/cp/mv/chown.
set -u

PGDATA="${PGDATA:-/var/lib/postgresql/data/pgdata}"
base="${PGDATA%/*}"
name="${PGDATA##*/}"
dump="${HOMELAB_PG_DUMP:-/dumps/miniflux.dump}"
stage="${HOMELAB_PG_RESTORE_FILE:-/tmp/homelab-restore.dump}"
max_age_hours="${HOMELAB_PG_DUMP_MAX_AGE_HOURS:-48}"
retry_days="${HOMELAB_PG_RETRY_DAYS:-6}"
keep_days="${HOMELAB_PG_KEEP_DAYS:-35}"
entry="${HOMELAB_PG_ENTRYPOINT:-docker-entrypoint.sh}"
chown_cmd="${HOMELAB_PG_CHOWN:-chown postgres:postgres}"
major="${PG_MAJOR:-}"
sentinel="$base/upgrade-in-progress"
blocked="$base/upgrade-blocked"
now="$(date +%s)"
stamp="$(date +%Y%m%d%H%M%S)"

log() { echo "homelab-pg: $*" >&2; }
die() { log "$*"; exit 1; }

[ -n "$major" ] || die "PG_MAJOR is not set"

# An earlier upgrade was started. If its restore finished, it is done; if not, undo it.
if [ -f "$sentinel" ]; then
    old_dir="$(sed -n 1p "$sentinel")"
    target="$(sed -n 2p "$sentinel")"
    if [ -e "$PGDATA/.homelab-restore-complete" ]; then
        log "the upgrade to PostgreSQL $target finished earlier"
        rm -f "$sentinel" "$blocked"
    else
        log "the upgrade to PostgreSQL ${target:-?} did not finish; putting $old_dir back"
        [ -n "$old_dir" ] && [ -d "$base/$old_dir" ] || die "cannot undo it: $base/$old_dir is missing"
        rm -rf "$PGDATA" || die "cannot remove the partial data directory"
        mv "$base/$old_dir" "$PGDATA" || die "cannot move $old_dir back"
        printf '%s %s\n' "${target:-0}" "$now" > "$blocked"
        rm -f "$sentinel"
    fi
fi

cur=""
[ -f "$PGDATA/PG_VERSION" ] && cur="$(cat "$PGDATA/PG_VERSION")"

# First install: nothing to upgrade, the image runs initdb itself.
if [ -z "$cur" ]; then
    exec "$entry" "$@"
fi

case "$cur$major" in
    *[!0-9]*) die "unexpected PostgreSQL version (data $cur, image $major)" ;;
esac

if [ "$cur" -eq "$major" ]; then
    # Healthy and current: drop old copies that have outlived their keep time.
    find "$base" -maxdepth 1 -name "$name.pg*" -mtime "+$keep_days" -exec rm -rf {} \; 2>/dev/null
    exec "$entry" "$@"
fi

if [ "$cur" -gt "$major" ]; then
    # The image was rolled back to an older major than the data. Use the copy made before
    # the upgrade, if there is one.
    prev=""
    for d in "$base/$name.pg$major."*; do
        [ -d "$d" ] && prev="$d"
    done
    [ -n "$prev" ] || die "the data is PostgreSQL $cur but the image is $major, and there is no older copy"
    log "image is older than the data; putting the PostgreSQL $major copy back (changes since the upgrade are lost)"
    mv "$PGDATA" "$base/$name.pg$cur.rolledback.$stamp" || die "cannot move the newer data aside"
    mv "$prev" "$PGDATA" || die "cannot move the older copy back"
    printf '%s %s\n' "$cur" "$now" > "$blocked"
    exec "$entry" "$@"
fi

# cur < major: upgrade through the dump.
if [ -f "$blocked" ]; then
    read -r bmajor bts < "$blocked" || true
    if [ "${bmajor:-}" = "$major" ] && [ $((now - ${bts:-0})) -lt $((retry_days * 86400)) ]; then
        die "the upgrade to PostgreSQL $major failed recently; not retrying until $retry_days days have passed"
    fi
fi

[ -s "$dump" ] || die "no dump at $dump; not upgrading PostgreSQL $cur to $major"
[ -n "$(find "$dump" -mmin "-$((max_age_hours * 60))" 2>/dev/null)" ] \
    || die "the dump is older than ${max_age_hours}h; not upgrading PostgreSQL $cur to $major"
pg_restore --list "$dump" > /dev/null 2>&1 || die "the dump cannot be read; not upgrading PostgreSQL $cur to $major"

# The restore runs as the postgres user, which cannot read the root-owned dump directly.
if ! { cp "$dump" "$stage" && $chown_cmd "$stage" && chmod 0600 "$stage"; }; then
    die "cannot stage the dump"
fi

old_dir="$name.pg$cur.$stamp"
printf '%s\n%s\n' "$old_dir" "$major" > "$sentinel" || die "cannot write $sentinel"
mv "$PGDATA" "$base/$old_dir" || { rm -f "$sentinel"; die "cannot move the old data directory aside"; }
log "upgrading PostgreSQL $cur to $major from $dump; the old data is kept in $old_dir"

HOMELAB_PG_RESTORE=1
HOMELAB_PG_RESTORE_FILE="$stage"
export HOMELAB_PG_RESTORE HOMELAB_PG_RESTORE_FILE
exec "$entry" "$@"
