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

# The firewall-table check. Only the fw4 line matters: banIP's and CrowdSec's own
# tables are irrelevant, and an empty list is the failure that matters most.
if fw4_missing 'table inet fw4
table inet banIP
table ip crowdsec'; then
    fail "a present fw4 table was called missing"
fi
fw4_missing 'table inet banIP
table ip crowdsec' || fail "a missing fw4 table was not noticed"
fw4_missing '' || fail "an empty table list was not noticed"

# The strip: CrowdSec's runtime database is removed from a collected archive,
# and an archive without it is left byte-identical.
strip_dir="$(mktemp -d)"
mkdir -p "$strip_dir/etc/crowdsec/data" "$strip_dir/etc/config"
echo db > "$strip_dir/etc/crowdsec/data/crowdsec.db"
echo cfg > "$strip_dir/etc/config/crowdsec"
tar -czf "$strip_dir/settings.tar.gz" -C "$strip_dir" etc
strip_runtime_members "$strip_dir/settings.tar.gz"
if tar -tzf "$strip_dir/settings.tar.gz" | grep -q "crowdsec/data"; then
    fail "the strip left the runtime database in the archive"
fi
tar -tzf "$strip_dir/settings.tar.gz" | grep -q "etc/config/crowdsec" \
    || fail "the strip removed more than the runtime database"
echo other > "$strip_dir/etc/config/other"
rm -rf "$strip_dir/etc/crowdsec/data"
tar -czf "$strip_dir/plain.tar.gz" -C "$strip_dir" etc
tar -tzf "$strip_dir/plain.tar.gz" > "$strip_dir/plain.before"
strip_runtime_members "$strip_dir/plain.tar.gz"
tar -tzf "$strip_dir/plain.tar.gz" > "$strip_dir/plain.after"
diff "$strip_dir/plain.before" "$strip_dir/plain.after" >/dev/null \
    || fail "the strip altered an archive without runtime members"
rm -rf "$strip_dir"

echo "router-backup: PASS"
