#!/usr/bin/env bash
# Checks the restic check rotation, the restore drill command, and the drill's verifier,
# with restic stubbed out.
# Usage: scripts/test-restic-drill.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
libexec="$repo/rootfs/usr/libexec/homelab"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/creds" "$work/cache" "$work/run"
printf 'pw\n' > "$work/creds/restic_password"
printf '[homelab]\ntype = drive\n' > "$work/creds/rclone.conf"

cat > "$work/bin/restic" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$RESTIC_LOG"
EOF
cat > "$work/bin/verify-stub" <<'EOF'
#!/bin/bash
printf '%s\n' "$1" >> "$VERIFY_LOG"
exit "${VERIFY_RC:-0}"
EOF
chmod +x "$work/bin/"*
export RESTIC_LOG="$work/restic.log" VERIFY_LOG="$work/verify.log"

run_restic_backup() {
    : > "$RESTIC_LOG"; : > "$VERIFY_LOG"
    PATH="$work/bin:$PATH" CREDENTIALS_DIRECTORY="$work/creds" CACHE_DIRECTORY="$work/cache" \
        RUNTIME_DIRECTORY="$work/run" RESTIC_DRILL_VERIFY="$work/bin/verify-stub" \
        bash "$libexec/restic-backup" "$@"
}

# 1. The weekly check reads a rotating twelfth, every subset within twelve weeks.
seen=""
for week in 01 02 03 04 05 06 07 08 09 10 11 12 13 52 53; do
    RESTIC_CHECK_WEEK="$week" run_restic_backup check
    arg="$(grep -o -- '--read-data-subset=[0-9]*/12' "$RESTIC_LOG")" || fail "week $week: no --read-data-subset"
    seen="$seen $arg"
done
for n in 1 2 3 4 5 6 7 8 9 10 11 12; do
    case " $seen " in *" --read-data-subset=$n/12 "*) ;; *) fail "subset $n/12 never read across weeks 01-12" ;; esac
done
RESTIC_CHECK_WEEK=08 run_restic_backup check
grep -q 'check --read-data-subset=9/12' "$RESTIC_LOG" || fail "week 08 (octal-looking) was not read as 8"

# 2. The drill restores the dumps and the credentials into the runtime directory, then verifies.
run_restic_backup drill
for path in /var/srv/data/Apps/vaultwarden/dumps /var/srv/data/Apps/karakeep/dumps \
    /var/srv/data/Apps/miniflux/dumps /var/lib/homelab/secrets; do
    grep -qF -- "--include $path" "$RESTIC_LOG" || fail "drill does not restore $path"
done
grep -q "restore latest --target $work/run/drill" "$RESTIC_LOG" || fail "drill does not restore into the runtime directory"
grep -qF -- '--exclude-xattr security.selinux' "$RESTIC_LOG" || fail "drill does not exclude security.selinux xattrs"
[ "$(cat "$VERIFY_LOG")" = "$work/run/drill" ] || fail "verifier was not run on the restored tree"
[ ! -e "$work/run/drill" ] || fail "the plaintext restore was left behind"
if VERIFY_RC=1 run_restic_backup drill; then fail "a failing verifier did not fail the drill"; fi
[ ! -e "$work/run/drill" ] || fail "the plaintext restore was left behind after a failure"

# 3. The verifier.
tree="$work/tree"
apps="$tree/var/srv/data/Apps"
mkdir -p "$apps/vaultwarden/dumps" "$apps/karakeep/dumps" "$apps/miniflux/dumps" "$tree/var/lib/homelab/secrets"
sqlite3 "$apps/vaultwarden/dumps/db.sqlite3" 'create table users(id integer); insert into users values (1);'
sqlite3 "$apps/karakeep/dumps/db.db" 'create table bookmarks(id integer);'
printf 'PGDMP\001\016\000fake' > "$apps/miniflux/dumps/miniflux.dump"
printf 'secret' > "$tree/var/lib/homelab/secrets/credential.secret"
: > "$tree/var/lib/homelab/secrets/restic_password.cred"

verify() { bash "$libexec/restic-restore-drill" "$tree" > "$work/out" 2> "$work/err"; }

verify || fail "a healthy restore failed the verifier: $(cat "$work/err")"
grep -q 'restore drill passed' "$work/out" || fail "no pass line"

# 3a. A damaged dump.
cp "$apps/vaultwarden/dumps/db.sqlite3" "$work/vw.good"
head -c 100 /dev/urandom > "$apps/vaultwarden/dumps/db.sqlite3"
verify && fail "a corrupt Vaultwarden dump passed"
grep -q 'vaultwarden' "$work/err" || fail "failure does not name vaultwarden"
cp "$work/vw.good" "$apps/vaultwarden/dumps/db.sqlite3"

# 3b. A missing dump, a wrong header, a missing host key.
mv "$apps/karakeep/dumps/db.db" "$work/kk.good"
verify && fail "a missing Karakeep dump passed"
mv "$work/kk.good" "$apps/karakeep/dumps/db.db"
printf 'NOTPG' > "$apps/miniflux/dumps/miniflux.dump"
verify && fail "a bad miniflux dump passed"
printf 'PGDMP\001\016\000fake' > "$apps/miniflux/dumps/miniflux.dump"
mv "$tree/var/lib/homelab/secrets/credential.secret" "$work/cs.good"
verify && fail "a missing credential.secret passed"
mv "$work/cs.good" "$tree/var/lib/homelab/secrets/credential.secret"
verify || fail "restoring the files did not make the verifier pass again"

# 3c. A stale dump: older than the allowed age.
touch -t 202001010000 "$apps/miniflux/dumps/miniflux.dump"
verify && fail "a stale miniflux dump passed"
grep -q 'older than' "$work/err" || fail "stale failure does not say so"

echo "PASS restic check rotation and restore drill"
