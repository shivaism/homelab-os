#!/usr/bin/env bash
# Checks the snapshot pruning, the unreachable-device skip decision, and the firewall-table
# check in router-backup.
# Only the newest snapshots are kept, and the latest link and in-progress .tmp- folders are
# left alone. Needs GNU find, so it runs on Linux.
#
# Usage: scripts/test-router-backup.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"

# Sourcing loads the functions without running a backup.
# shellcheck disable=SC1091
. "$repo/rootfs/usr/libexec/homelab/router-backup"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# make_snapshots <dir> <count>: stamp folders dated 2024-01-01 onward, oldest first.
make_snapshots() {
    local dir="$1" n
    mkdir -p "$dir"
    for n in $(seq 1 "$2"); do
        mkdir "$dir/2024010$n-0000"
        touch -t "2024010${n}0000" "$dir/2024010$n-0000"
    done
}

count_snapshots() {
    find "$1" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*-[0-9]*' | wc -l | tr -d ' '
}

# Nine snapshots, plus an in-progress folder and the latest link, with keep 7.
dir="$work/wifi"
make_snapshots "$dir" 9
mkdir "$dir/.tmp-abc123"
touch -t 202301010000 "$dir/.tmp-abc123"
ln -s 20240109-0000 "$dir/latest"

prune_snapshots "$dir" 7

[ "$(count_snapshots "$dir")" = 7 ] || fail "expected 7 snapshots, found $(count_snapshots "$dir")"
[ ! -e "$dir/20240101-0000" ] || fail "the oldest snapshot was kept"
[ ! -e "$dir/20240102-0000" ] || fail "the second-oldest snapshot was kept"
[ -d "$dir/20240103-0000" ] || fail "a snapshot inside the newest seven was removed"
[ -d "$dir/20240109-0000" ] || fail "the newest snapshot was removed"
[ -d "$dir/.tmp-abc123" ] || fail "an in-progress folder was removed"
[ -L "$dir/latest" ] || fail "the latest link was removed"

# Running again changes nothing.
prune_snapshots "$dir" 7
[ "$(count_snapshots "$dir")" = 7 ] || fail "a second prune changed the count"

# Fewer snapshots than the limit: nothing is removed.
short="$work/router"
make_snapshots "$short" 3
prune_snapshots "$short" 7
[ "$(count_snapshots "$short")" = 3 ] || fail "snapshots were removed below the limit"

# A powered-off device is a normal state, so the signatures of an unreachable device skip
# it, and anything else — a denied key, a broken ssh service, no error at all — does not.
for msg in \
    'ssh: connect to host 192.168.1.2 port 22: Connection refused' \
    'ssh: connect to host 192.168.1.2 port 22: Connection timed out' \
    'ssh: connect to host 192.168.1.2 port 22: No route to host' \
    'ssh: connect to host 192.168.1.2 port 22: Network is unreachable' \
    'ssh: connect to host 192.168.1.2 port 22: Host is down'
do
    unreachable "$msg" || fail "an unreachable device was not skipped: $msg"
done
if unreachable 'ubuntu@192.168.1.2: Permission denied (publickey)'; then
    fail "an auth failure was treated as unreachable"
fi
if unreachable 'kex_exchange_identification: Connection closed by remote host'; then
    fail "a broken ssh service was treated as unreachable"
fi
if unreachable ''; then
    fail "an empty ssh error was treated as unreachable"
fi

# The firewall-table check. Only the fw4 line matters: banIP's own
# table is irrelevant, and an empty list is the failure that matters most.
if fw4_missing 'table inet fw4
table inet banIP'; then
    fail "a present fw4 table was called missing"
fi
fw4_missing 'table inet banIP' || fail "a missing fw4 table was not noticed"
fw4_missing '' || fail "an empty table list was not noticed"

# Config drift between settings archives. make_archive <name> <firewall> [authorized_keys]
# builds an archive shaped like sysupgrade -b output (members without a leading "./").
make_archive() {
    local name="$1" root="$work/arc-$1"
    rm -rf "$root"
    mkdir -p "$root/etc/config" "$root/etc/dropbear"
    printf '%s\n' "$2" > "$root/etc/config/firewall"
    printf 'unrelated %s\n' "$name" > "$root/etc/config/system"
    printf 'root:x:0:0\n' > "$root/etc/passwd"
    if [ -n "${3:-}" ]; then printf '%s\n' "$3" > "$root/etc/dropbear/authorized_keys"; fi
    tar -C "$root" -czf "$work/$name.tar.gz" etc
}

make_archive same-a "config zone lan" "ssh-ed25519 AAAA test"
make_archive same-b "config zone lan" "ssh-ed25519 AAAA test"
[ -z "$(archive_drift "$work/same-a.tar.gz" "$work/same-b.tar.gz")" ] \
    || fail "identical watched files were reported as changed, or an unwatched file was watched"

make_archive changed "config zone wan" ""
drift="$(archive_drift "$work/same-a.tar.gz" "$work/changed.tar.gz" | paste -sd' ' -)"
[ "$drift" = "etc/config/firewall etc/dropbear/authorized_keys" ] \
    || fail "a changed firewall and a removed key were not both reported: '$drift'"

# End to end: backup_device alerts the night after a change, and not on the first run, nor when
# nothing changed. ssh and the notifier are stubbed.
base="$work/backups"
mkdir -p "$work/meta"
printf 'DISTRIB_RELEASE=test\n' > "$work/meta/openwrt_release"
printf '{}\n' > "$work/meta/board.json"
printf 'base-files\n' > "$work/meta/world"
printf 'base-files-1\n' > "$work/meta/installed.txt"
printf 'table inet fw4\n' > "$work/meta/nft-tables"
printf '0\n' > "$work/meta/nft.rc"
tar -C "$work/meta" -cf "$work/meta.tar" .
cat > "$work/notify-stub" <<'EOF'
#!/bin/bash
printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$NOTIFY_LOG"
EOF
chmod +x "$work/notify-stub"
export NOTIFY_LOG="$work/notify.log"
: > "$NOTIFY_LOG"
notify="$work/notify-stub"
remote() {
    case "$*" in
        *sysupgrade*) cat "$STUB_ARCHIVE" ;;
        *hb-bundle*) cat "$work/meta.tar" ;;
    esac
}

stamp=20260101-0100; STUB_ARCHIVE="$work/same-a.tar.gz" backup_device router >/dev/null
[ ! -s "$NOTIFY_LOG" ] || fail "the first backup alerted: $(cat "$NOTIFY_LOG")"
stamp=20260102-0100; STUB_ARCHIVE="$work/same-b.tar.gz" backup_device router >/dev/null
[ ! -s "$NOTIFY_LOG" ] || fail "an unchanged backup alerted: $(cat "$NOTIFY_LOG")"
stamp=20260103-0100; STUB_ARCHIVE="$work/changed.tar.gz" backup_device router >/dev/null
grep -q '^high.*Router config changed: router' "$NOTIFY_LOG" || fail "a config change did not alert: $(cat "$NOTIFY_LOG")"
grep -q 'etc/config/firewall' "$NOTIFY_LOG" || fail "the alert did not name the changed file"
if grep -q 'zone wan' "$NOTIFY_LOG"; then fail "the alert included file contents"; fi
stamp=20260104-0100; STUB_ARCHIVE="$work/changed.tar.gz" backup_device router >/dev/null
[ "$(wc -l < "$NOTIFY_LOG" | tr -d ' ')" = 1 ] || fail "the same change alerted twice"

echo "router-backup: PASS"
