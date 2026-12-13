#!/usr/bin/env bash
# Runs the Miniflux Postgres upgrade wrapper against real postgres images, with the same
# wrapper, mounts and environment as the quadlet: 16 -> 17 -> newest, then the failure paths
# (a dump that lists fine but fails to restore, a missing dump). Needs docker; CI runs it.
# Usage: scripts/test-miniflux-pg-upgrade.sh
set -euo pipefail

command -v docker >/dev/null || { echo "SKIP: docker is not available"; exit 0; }

repo="$(cd "$(dirname "$0")/.." && pwd)"
share="$repo/rootfs/usr/share/homelab/miniflux-postgres"
work="$(mktemp -d)"
pw="$(openssl rand -hex 16)"
cleanup() { docker rm -f pgtest >/dev/null 2>&1 || true; rm -rf "$work" 2>/dev/null || sudo rm -rf "$work"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; docker logs pgtest 2>&1 | tail -n 40 >&2 || true; exit 1; }

FIRST="${PG_TEST_FIRST:-16}"; SECOND="${PG_TEST_SECOND:-17}"
data="$work/data"; dumps="$work/dumps"

reset() { docker rm -f pgtest >/dev/null 2>&1 || true; sudo rm -rf "$data" "$dumps"; mkdir -p "$data" "$dumps"; }

start() {  # image tag
    docker rm -f pgtest >/dev/null 2>&1 || true
    docker run -d --name pgtest --entrypoint /bin/sh \
        -e POSTGRES_DB=miniflux -e POSTGRES_USER=miniflux -e POSTGRES_PASSWORD="$pw" \
        -e PGDATA=/var/lib/postgresql/data/pgdata \
        -v "$data:/var/lib/postgresql/data" -v "$dumps:/dumps:ro" \
        -v "$share/entrypoint.sh:/homelab/entrypoint.sh:ro" \
        -v "$share/restore.sh:/docker-entrypoint-initdb.d/10-homelab-restore.sh:ro" \
        "docker.io/library/postgres:$1" /homelab/entrypoint.sh postgres > /dev/null
}
ready() {  # waits until accepting TCP connections; fails if the container exits first
    for _ in $(seq 1 120); do
        [ "$(docker inspect -f '{{.State.Running}}' pgtest)" = true ] || return 1
        docker exec pgtest pg_isready -h 127.0.0.1 -U miniflux -d miniflux >/dev/null 2>&1 && return 0
        sleep 1
    done
    return 1
}
exited() {  # waits for the container to stop; prints its exit code
    for _ in $(seq 1 120); do
        [ "$(docker inspect -f '{{.State.Running}}' pgtest)" = false ] && { docker inspect -f '{{.State.ExitCode}}' pgtest; return 0; }
        sleep 1
    done
    return 1
}
sql() { docker exec -i pgtest psql -v ON_ERROR_STOP=1 -U miniflux -d miniflux -Atq "$@"; }
major() { sql -c "select current_setting('server_version_num')::int/10000"; }
dump() { docker exec pgtest pg_dump -U miniflux -d miniflux -Fc > "$dumps/miniflux.dump"; }
seed() {
    sql <<'SQL'
create extension if not exists hstore;
create table feeds(id serial primary key, url text, meta hstore);
insert into feeds(url, meta) values ('https://example.com/a', 'k=>v1'), ('https://example.com/b', 'k=>v2'), ('https://example.com/c', 'k=>v3');
create table padding as select g as id, md5(g::text) || md5((g*7)::text) as junk from generate_series(1, 60000) g;
SQL
}
feeds() { sql -c "select count(*) from feeds"; }
check_data() { # expected feed count
    [ "$(feeds)" = "$1" ] || fail "expected $1 feeds, got $(feeds)"
    [ "$(sql -c "select meta->'k' from feeds where id = 1")" = v1 ] || fail "hstore value lost"
    [ "$(sql -c "select count(*) from padding")" = 60000 ] || fail "padding rows lost"
}

echo "== 1. fresh $FIRST through the wrapper, seed, dump"
reset; start "$FIRST-alpine"; ready || fail "$FIRST did not start"
[ "$(major)" = "$FIRST" ] || fail "wrong first major: $(major)"
seed; check_data 3; dump
[ -s "$dumps/miniflux.dump" ] || fail "no dump written"
docker stop pgtest >/dev/null

echo "== 2. $FIRST -> $SECOND by dump and restore"
start "$SECOND-alpine"; ready || fail "$SECOND did not start after the upgrade"
[ "$(major)" = "$SECOND" ] || fail "not upgraded: $(major)"
check_data 3
compgen -G "$data/pgdata.pg$FIRST.*" >/dev/null || fail "the $FIRST data directory was not kept"
sql -c "insert into feeds(url, meta) values ('https://example.com/d', 'k=>v4')"
dump
echo "== 2b. restart on $SECOND: finished upgrade, nothing repeated"
docker restart pgtest >/dev/null; ready || fail "restart failed"
check_data 4
[ ! -e "$data/upgrade-in-progress" ] || fail "sentinel left after a finished upgrade"
docker stop pgtest >/dev/null

echo "== 3. $SECOND -> newest"
start alpine; ready || fail "newest alpine did not start after the upgrade"
newest="$(major)"; echo "newest major: $newest"
[ "$newest" -gt "$SECOND" ] || fail "alpine is not newer than $SECOND ($newest)"
check_data 4
docker stop pgtest >/dev/null

echo "== 4. a dump that lists but fails to restore: the old data comes back"
reset; start "$FIRST-alpine"; ready || fail "setup $FIRST failed"; seed; dump; docker stop pgtest >/dev/null
size="$(stat -c %s "$dumps/miniflux.dump")"
printf '\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff' \
    | dd of="$dumps/miniflux.dump" bs=1 seek=$((size * 6 / 10)) conv=notrunc status=none
docker run --rm -v "$dumps:/d:ro" "docker.io/library/postgres:$SECOND-alpine" pg_restore --list /d/miniflux.dump >/dev/null \
    || fail "test setup: the damaged dump no longer lists (the damage hit the table of contents)"
start "$SECOND-alpine"; rc="$(exited)" || fail "the upgrade neither finished nor failed"
[ "$rc" != 0 ] || fail "the container exited cleanly after a failed restore"
start "$SECOND-alpine"; rc="$(exited)" || fail "the second start did not exit"
[ "$rc" != 0 ] || fail "the upgrade was retried at once"
docker logs pgtest 2>&1 | grep -q 'did not finish' || fail "the undo was not logged"
[ -e "$data/upgrade-blocked" ] || fail "no retry block"
start "$FIRST-alpine"; ready || fail "the rollback to $FIRST did not start"
check_data 3
docker stop pgtest >/dev/null

echo "== 5. no dump: refuses and leaves the data alone"
rm -f "$dumps/miniflux.dump"; sudo rm -f "$data/upgrade-blocked"
start "$SECOND-alpine"; rc="$(exited)" || fail "did not exit without a dump"
[ "$rc" != 0 ] || fail "upgraded without a dump"
start "$FIRST-alpine"; ready || fail "the old image could not start after a refusal"
check_data 3

echo "PASS miniflux postgres upgrade ($FIRST -> $SECOND -> $newest)"
