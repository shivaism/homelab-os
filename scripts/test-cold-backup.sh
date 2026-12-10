#!/usr/bin/env bash
# Checks the cold backup's decisions: when a volume is refused, what rsync is asked to do, and
# what gets written on success versus failure. rsync, lsblk, mount, umount and the other
# system tools are stubbed, so nothing is really copied or mounted: the stub rsync copies with
# cp, can be told to fail a verify, and can be told to exit 23 with only skipped symlinks in
# its log.
#
# Usage: scripts/test-cold-backup.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/bin/cold-backup"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/scratch" "$work/drive" "$work/tree-sync" \
    "$work/apps/vaultwarden/dumps" "$work/docs/notes" "$work/state/secrets" "$work/photos/2026/01"
: >"$work/rsync.log"
: >"$work/mount.log"
: >"$work/notify.log"
printf '{"blockdevices":[{"name":"/dev/nvme0n1p1","fstype":"vfat","label":null,"mountpoint":"/boot/efi"},{"name":"/dev/sdb1","fstype":"exfat","label":"COLD-BACKUP","mountpoint":null}]}\n' >"$work/lsblk.out"

# The stub rsync records its invocation, then imitates it: a sync copies with cp, a verify
# (-c) says nothing when the copy is fine and one mismatch line when the trigger file exists,
# --dry-run does nothing, and the RSYNC_23 trigger makes it exit 23 with a log holding only
# skipped symlinks.
cat >"$work/bin/rsync" <<'EOF'
#!/bin/bash
echo "rsync $*" >>"$RSYNC_LOG"
src=""
dest=""
for a in "$@"; do
    src="$dest"
    dest="$a"
done
dry=0
verify=0
for a in "$@"; do
    case "$a" in
        --dry-run) dry=1 ;;
        -c) verify=1 ;;
    esac
done
if [ "$verify" = 1 ]; then
    # rsync 3.5.x prints the skip lines on stdout during a dry run, not stderr.
    if [ -f "$RSYNC_23" ]; then
        echo 'skipping non-regular file "some/link"'
        exit 23
    fi
    if [ -f "$VERIFY_FAIL" ]; then
        echo ">f+++++++++ differing/file.txt"
    fi
    exit 0
fi
if [ -f "$RSYNC_23" ]; then
    echo "skipping non-regular file 'some/link'" >&2
    echo "rsync error: some files/attrs could not be transferred (code 23) at main.c(1500) [sender=3.2.7]" >&2
    exit 23
fi
if [ "$dry" = 1 ]; then
    exit 0
fi
mkdir -p "$dest"
cp -R "$src/." "$dest/"
EOF

# The discovery call carries the full column list.
cat >"$work/bin/lsblk" <<'EOF'
#!/bin/bash
cat "$LSBLK_OUT"
EOF

cat >"$work/bin/mount" <<'EOF'
#!/bin/bash
echo "mount $*" >>"$MOUNT_LOG"
EOF
cat >"$work/bin/umount" <<'EOF'
#!/bin/bash
echo "umount $*" >>"$MOUNT_LOG"
EOF
cat >"$work/bin/flock" <<'EOF'
#!/bin/bash
echo "flock $*" >>"$MOUNT_LOG"
EOF
cat >"$work/bin/mountpoint" <<'EOF'
#!/bin/bash
if [ "${UNMOUNTED_DATA:-0}" = 1 ] && [ "${2:-}" = "$COLD_DATA_MOUNT" ]; then
    exit 1
fi
exit 0
EOF
cat >"$work/bin/id" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-u" ]; then
    echo 0
    exit 0
fi
exec /usr/bin/id "$@"
EOF
cat >"$work/bin/date" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-Is" ]; then
    echo '2026-11-10T12:00:00+09:00'
    exit 0
fi
exec /bin/date "$@"
EOF
cat >"$work/bin/df" <<'EOF'
#!/bin/bash
echo "avail"
echo "${DF_AVAIL:-1099511627776}"
EOF
# Apparent sizes, computed portably: the test trees are tiny.
cat >"$work/bin/du" <<'EOF'
#!/bin/bash
total=0
while IFS= read -r -d '' f; do
    total=$(( total + $(wc -c <"$f") ))
done < <(find "$2" -type f -print0)
echo "$total"
EOF
cat >"$work/bin/notify" <<'EOF'
#!/bin/bash
echo "notify $*" >>"$NOTIFY_LOG"
EOF
# prescan's walk needs GNU find's -printf. CI and the server have it; a Mac may only have
# gfind or bfs, and its own find may be a shell function the script cannot inherit, so a
# shim to the first one available is added when plain PATH lookup cannot do it.
if ! env find . -maxdepth 0 -printf '' >/dev/null 2>&1; then
    gnu="$(command -v gfind || command -v bfs || true)"
    if [ -z "$gnu" ]; then
        echo "FAIL: no GNU find (gfind) or bfs in PATH for the -printf walk" >&2
        exit 1
    fi
    printf '#!/bin/sh\nexec %s "$@"\n' "$gnu" >"$work/bin/find"
fi

# The stubs must be executable, or exec skips them and the real system tools answer instead.
chmod +x "$work/bin"/*

export COLD_LABEL="COLD-BACKUP"
export COLD_MOUNT="$work/drive"
export COLD_DATA_MOUNT="$work/data-root"
export COLD_LOCK="$work/lock"
export COLD_APPS="$work/apps"
export COLD_DOCS="$work/docs"
export COLD_STATE="$work/state"
export COLD_PHOTOS="$work/photos"
export COLD_EXCLUDES="$repo/rootfs/usr/share/homelab/excludes/cold-backup"
export COLD_TREE_LOCK="$work/tree-sync/.tree.lock"
export ORACLE_STAGE_LOCK="$work/oracle.lock"
: > "$ORACLE_STAGE_LOCK"
export COLD_NOTIFY="$work/bin/notify"
export RSYNC_LOG="$work/rsync.log"
export MOUNT_LOG="$work/mount.log"
export NOTIFY_LOG="$work/notify.log"
export VERIFY_FAIL="$work/verify-fail"
export RSYNC_23="$work/rsync-23"
export LSBLK_OUT="$work/lsblk.out"
export DF_AVAIL="1099511627776"
export PATH="$work/bin:$PATH"

# Sourcing loads the functions without running a backup.
# shellcheck disable=SC1090
. "$script"

# The functions write their scratch files here.
# shellcheck disable=SC2034
scratch="$work/scratch"

make_sources() {
    echo dump >"$work/apps/vaultwarden/dumps/db.sqlite3"
    echo live >"$work/apps/vaultwarden/db.sqlite3"
    echo doc >"$work/docs/notes/a.txt"
    echo cfg >"$work/state/secrets/config.txt"
    echo img >"$work/photos/2026/01/p.jpg"
}

reset_drive() {
    rm -rf "$work/drive"
    mkdir "$work/drive"
    : >"$work/rsync.log"
    : >"$work/mount.log"
    : >"$work/notify.log"
    rm -f "$VERIFY_FAIL" "$RSYNC_23"
}

run_backup() {
    bash "$script" "$@" >"$work/out" 2>&1
}

sync_calls() {
    grep -c '^rsync -rt ' "$work/rsync.log" || true
}

verify_calls() {
    grep -c '^rsync -n -r -c -i' "$work/rsync.log" || true
}

# --- the volume gate: the drive may hold only what the script writes, plus OS noise ---
mkdir "$work/drive/Apps" "$work/drive/Documents" "$work/drive/state" "$work/drive/Photos"
printf 'x' >"$work/drive/RECOVER.txt"
printf 'x' >"$work/drive/manifest.txt"
if ! ( check_layout ) 2>/dev/null; then
    fail "check_layout refused the layout the script itself writes"
fi
: >"$work/drive/stray-file"
if ( check_layout ) 2>/dev/null; then
    fail "check_layout accepted a volume with a stray file"
fi
rm "$work/drive/stray-file"
mkdir "$work/drive/.Trashes" "$work/drive/.fseventsd"
if ! ( check_layout ) 2>/dev/null; then
    fail "check_layout refused the noise macOS leaves on removable drives"
fi
rm -rf "$work/drive/.Trashes" "$work/drive/.fseventsd"

# --- the prescan ---
prescan "$COLD_APPS" "$COLD_DOCS" "$COLD_STATE"
[ "$symlink_count" = 0 ] || fail "found symlinks in a tree with none"

ln -s a.txt "$work/docs/notes/link"
prescan "$COLD_DOCS" 2>/dev/null
[ "$symlink_count" = 1 ] || fail "a symlink was not counted"
rm "$work/docs/notes/link"
symlink_count=0

mkfifo "$work/state/secrets/pipe"
if ( prescan "$COLD_STATE" ) 2>/dev/null; then
    fail "prescan accepted a FIFO"
fi
rm "$work/state/secrets/pipe"

# Root-anchored excludes skip irregular files at the root path, without excluding nested user paths.
mkfifo "$work/state/secrets/credential.secret"
if ! ( prescan "$COLD_STATE" ) 2>/dev/null; then
    fail "prescan rejected an irregular file at an excluded root-anchored path"
fi
rm "$work/state/secrets/credential.secret"
mkdir -p "$work/docs/notes/secrets"
mkfifo "$work/docs/notes/secrets/credential.secret"
if ( prescan "$COLD_DOCS" ) 2>/dev/null; then
    fail "root-anchored /secrets/credential.secret wrongly excluded a nested Documents path"
fi
rm -rf "$work/docs/notes/secrets"

# --- a full run without photos ---
make_sources
reset_drive
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "the first run failed"
fi
[ -f "$work/drive/Apps/vaultwarden/dumps/db.sqlite3" ] || fail "Apps was not copied"
[ -f "$work/drive/Documents/notes/a.txt" ] || fail "Documents was not copied"
[ -f "$work/drive/state/secrets/config.txt" ] || fail "the homelab state was not copied"
[ -f "$work/drive/RECOVER.txt" ] || fail "no RECOVER.txt was written"
[ -f "$work/drive/manifest.txt" ] || fail "no manifest was written"
grep -q "photos included: false" "$work/drive/manifest.txt" || fail "the manifest claims photos were included"
grep -q "symlinks skipped: 0" "$work/drive/manifest.txt" || fail "the manifest miscounts symlinks"
[ "$(sync_calls)" = 3 ] || fail "expected 3 transfers, got $(sync_calls)"
[ "$(verify_calls)" = 3 ] || fail "expected 3 verify passes, got $(verify_calls)"
grep -q -- "--exclude-from=$repo/rootfs/usr/share/homelab/excludes/cold-backup" "$work/rsync.log" || fail "the excludes file was not passed to rsync"
grep -q -- "--modify-window=2" "$work/rsync.log" || fail "rsync was not given a modify window"
grep -q -- "--delete" "$work/rsync.log" || fail "rsync was not told to delete"
grep -q -- "--delete-excluded" "$work/rsync.log" || fail "rsync was not told to delete-excluded"
if grep -q -- "--dry-run" "$work/rsync.log"; then
    fail "a plain run passed --dry-run to rsync"
fi
grep -q "umount" "$work/mount.log" || fail "the drive was not unmounted"
grep -q " low " "$work/notify.log" || fail "no success notification was sent"

# The excludes file's root-anchored patterns are the contract with the drive's contents.
grep -q '^/vaultwarden/db.sqlite3\*$' "$COLD_EXCLUDES" || fail "the excludes file lost the Vaultwarden pattern"
grep -q '^/beszel/data.db\*$' "$COLD_EXCLUDES" || fail "the excludes file lost the beszel pattern"
grep -q '^/beszel/auxiliary.db\*$' "$COLD_EXCLUDES" || fail "the excludes file lost the beszel auxiliary.db pattern"
grep -q '^/karakeep/data/db\.db\*$' "$COLD_EXCLUDES" || fail "the excludes file lost the Karakeep db pattern"
grep -q '^/karakeep/meili$' "$COLD_EXCLUDES" || fail "the excludes file lost the Karakeep meili pattern"
grep -q '^/secrets/credential.secret$' "$COLD_EXCLUDES" || fail "the excludes file lost the credential.secret exclusion"

# The tree lock is taken for the Documents transfer, and the stage lock for the state
# copy (the oracle pull swaps that tree; see oracle-backup-pull).
grep -q "flock -w 300 8" "$work/mount.log" || fail "the Documents transfer took no tree lock"
grep -q "flock -w 300 7" "$work/mount.log" || fail "the state transfer took no stage lock"
if ( COLD_TREE_LOCK="$work/none/.tree.lock"; run_backup ); then
    :
else
    cat "$work/out" >&2
    fail "a run without a drive-sync lock directory failed"
fi
if ( ORACLE_STAGE_LOCK="$work/none/oracle.lock"; run_backup ); then
    :
else
    cat "$work/out" >&2
    fail "a run without the oracle stage lock file failed"
fi

# --- a later run updates the copy in place ---
echo updated >"$work/docs/notes/a.txt"
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "the update run failed"
fi
[ "$(cat "$work/drive/Documents/notes/a.txt")" = "updated" ] || fail "the update did not land"
if [ -d "$work/drive/backup-a" ] || [ -d "$work/drive/backup-b" ]; then
    fail "generation directories were created although there is one copy per drive"
fi
[ "$(sync_calls)" = 12 ] || fail "expected 12 transfers after four runs, got $(sync_calls)"

# --- --photos adds the archive transfer; --verify checks it too ---
reset_drive
make_sources
if run_backup --photos; then
    :
else
    cat "$work/out" >&2
    fail "the --photos run failed"
fi
[ "$(sync_calls)" = 4 ] || fail "expected 4 transfers with --photos, got $(sync_calls)"
[ "$(verify_calls)" = 3 ] || fail "expected 3 verify passes without --verify, got $(verify_calls)"
[ -f "$work/drive/Photos/2026/01/p.jpg" ] || fail "Photos was not copied"
grep -q "photos included: true" "$work/drive/manifest.txt" || fail "the manifest claims photos were not included"
grep -q "Photos/" "$work/drive/RECOVER.txt" || fail "RECOVER.txt does not mention Photos"

reset_drive
make_sources
if run_backup --photos --verify; then
    :
else
    cat "$work/out" >&2
    fail "the --photos --verify run failed"
fi
[ "$(verify_calls)" = 4 ] || fail "expected 4 verify passes with --verify, got $(verify_calls)"

# --- a drive that holds Photos keeps expecting them ---
if run_backup; then
    fail "a run without --photos was allowed on a drive that holds Photos"
fi
grep -q "run with --photos" "$work/out" || fail "the missing --photos was not reported"

# --- --dry-run writes nothing ---
reset_drive
make_sources
if run_backup --dry-run; then
    :
else
    cat "$work/out" >&2
    fail "the dry run failed"
fi
[ "$(sync_calls)" = 3 ] || fail "expected 3 dry-run transfers, got $(sync_calls)"
[ "$(verify_calls)" = 0 ] || fail "a dry run verified, got $(verify_calls)"
grep -q -- "--dry-run" "$work/rsync.log" || fail "rsync was not told this is a dry run"
[ ! -f "$work/drive/RECOVER.txt" ] || fail "a dry run wrote RECOVER.txt"
[ ! -d "$work/drive/Apps" ] || fail "a dry run created directories"
grep -q "dry run complete" "$work/out" || fail "the dry run did not say so"

# --- a failing verification leaves the copy updated but unverified, and the manifest alone ---
reset_drive
make_sources
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "the run before the verify failure failed"
fi
umounts="$(grep -c umount "$work/mount.log" || true)"
ln -s a.txt "$work/docs/notes/link"
manifest_before="$(cat "$work/drive/manifest.txt")"
echo fresh >"$work/docs/notes/b.txt"
: >"$VERIFY_FAIL"
if run_backup; then
    fail "a run with a failing verification succeeded"
fi
grep -q "verification failed" "$work/out" || fail "the verify failure was not reported"
grep -q " high " "$work/notify.log" || fail "no failure notification was sent"
[ "$(grep -c umount "$work/mount.log" || true)" = "$umounts" ] || fail "a failed run unmounted the drive"
[ -f "$work/drive/Documents/notes/b.txt" ] || fail "the failed run transferred nothing"
[ "$(cat "$work/drive/manifest.txt")" = "$manifest_before" ] || fail "a failed run rewrote the manifest"
rm -f "$VERIFY_FAIL"
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "the retried run failed"
fi
grep -q "symlinks skipped: 1" "$work/drive/manifest.txt" || fail "the retried run did not rewrite the manifest"
rm "$work/docs/notes/link"

# --- skipped symlinks are tolerated and reported ---
reset_drive
make_sources
: >"$RSYNC_23"
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "a run with only skipped symlinks failed"
fi
grep -q "skipped or vanished" "$work/out" || fail "the skips were not reported"
[ -f "$work/drive/manifest.txt" ] || fail "a run with tolerated skips wrote no manifest"
rm -f "$RSYNC_23"

# --- the verify treats its own skip noise as noise: with -i, rsync prints the skipped
# --- symlinks on stdout, which is also the stream the differences are read from ---
reset_drive
make_sources
: >"$RSYNC_23"
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "a run whose verify printed skip lines on stdout failed"
fi
grep -q "skipped or vanished during the verify" "$work/out" || fail "the verify skips were not reported"
if grep -q "verification failed" "$work/out"; then
    fail "the verify read its own skip noise as differences"
fi
[ -f "$work/drive/manifest.txt" ] || fail "a run with verify-only skip noise wrote no manifest"
rm -f "$RSYNC_23"

# --- the space check runs before any copying ---
reset_drive
make_sources
if ( DF_AVAIL=1000; run_backup ); then
    fail "the run ignored the space check"
fi
grep -q "not enough space" "$work/out" || fail "the space failure was not reported"
[ "$(grep -c '^rsync ' "$work/rsync.log" || true)" = 0 ] || fail "rsync ran despite the space check"

# --- drive discovery ---
reset_drive
make_sources
printf '{"blockdevices":[]}\n' >"$LSBLK_OUT"
if run_backup; then
    fail "the run proceeded without a drive"
fi
grep -q "no drive with the volume label" "$work/out" || fail "a missing drive was not reported"

printf '{"blockdevices":[{"name":"/dev/sdb1","fstype":"exfat","label":"COLD-BACKUP","mountpoint":null},{"name":"/dev/sdc1","fstype":"exfat","label":"COLD-BACKUP","mountpoint":null}]}\n' >"$LSBLK_OUT"
if run_backup; then
    fail "the run proceeded with two candidate drives"
fi
grep -q "more than one" "$work/out" || fail "two candidate drives were not reported"

printf '{"blockdevices":[{"name":"/dev/sdb1","fstype":"exfat","label":"COLD-BACKUP","mountpoint":"%s"}]}\n' "$work/drive" >"$LSBLK_OUT"
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "a run against an already mounted drive failed"
fi
grep -q "already mounted" "$work/out" || fail "an already mounted drive was not reported"
printf '{"blockdevices":[{"name":"/dev/sdb1","fstype":"exfat","label":"COLD-BACKUP","mountpoint":null}]}\n' >"$LSBLK_OUT"

# --- usage errors and the dump-age warning ---
if run_backup --bogus; then
    fail "an unknown option was accepted"
fi
grep -q "unknown option" "$work/out" || fail "an unknown option was not reported"

# The rotation's --gen is gone: it must be rejected like any unknown option.
if run_backup --gen a; then
    fail "the removed --gen option was accepted"
fi
grep -q "unknown option" "$work/out" || fail "--gen was not rejected as unknown"

touch -t 202001010000 "$work/apps/vaultwarden/dumps/db.sqlite3"
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "a run with a stale dump failed"
fi
grep -q "older than 2 days" "$work/out" || fail "a stale Vaultwarden dump was not flagged"

rm "$work/apps/vaultwarden/dumps/db.sqlite3"
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "a run without a dump failed"
fi
grep -q "no Vaultwarden dump found" "$work/out" || fail "a missing dump was not flagged"

mkdir -p "$work/apps/karakeep/data" "$work/apps/karakeep/dumps"
echo live >"$work/apps/karakeep/data/db.db"
touch -t 202001010000 "$work/apps/karakeep/dumps/db.db"
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "a run with a stale Karakeep dump failed"
fi
grep -q "Karakeep dump is older than 2 days" "$work/out" || fail "a stale Karakeep dump was not flagged"

rm "$work/apps/karakeep/dumps/db.db"
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "a run without a Karakeep dump failed"
fi
grep -q "no Karakeep dump found" "$work/out" || fail "a missing Karakeep dump was not flagged"
rm -rf "$work/apps/karakeep"

mkdir -p "$work/apps/curioflow/postgres/pgdata" "$work/apps/curioflow/dumps"
echo 16 >"$work/apps/curioflow/postgres/pgdata/PG_VERSION"
touch -t 202001010000 "$work/apps/curioflow/dumps/curioflow.dump"
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "a run with a stale Curioflow dump failed"
fi
grep -q "Curioflow dump is older than 2 days" "$work/out" || fail "a stale Curioflow dump was not flagged"

rm "$work/apps/curioflow/dumps/curioflow.dump"
if run_backup; then
    :
else
    cat "$work/out" >&2
    fail "a run without a Curioflow dump failed"
fi
grep -q "no Curioflow dump found" "$work/out" || fail "a missing Curioflow dump was not flagged"
rm -rf "$work/apps/curioflow"

# --- unmounted /var/srv/data refuses before mounting or running rsync ---
reset_drive
make_sources
if UNMOUNTED_DATA=1 run_backup; then
    fail "cold-backup ran when /var/srv/data was not mounted"
fi
grep -q "data disk is not mounted" "$work/out" || fail "unmounted data disk was not reported"
[ "$(grep -c '^rsync ' "$work/rsync.log" || true)" = 0 ] || fail "rsync ran when data disk was unmounted"
[ "$(grep -c '^mount ' "$work/mount.log" || true)" = 0 ] || fail "USB drive was mounted when data disk was unmounted"

echo "cold-backup: PASS"
