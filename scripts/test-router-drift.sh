#!/usr/bin/env bash
# Checks router-drift's decisions with curl, git and homelab-notify replaced by
# stubs, so it never reaches GitHub or sends anything. Checks: init extracts the
# live state with secrets redacted; a matching baseline stays quiet; a diverged
# one alerts and saves the diff; the alert clears when the state matches again;
# a failed fetch falls back to the cached baseline; and seed pushes the
# candidates as the repo's first commit, refusing unredacted secrets.
#
# Usage: scripts/test-router-drift.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
drift="$repo/rootfs/usr/libexec/homelab/router-drift"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# A fake router snapshot: config files, one of them holding a wifi password.
device="$work/device"
mkdir -p "$device/etc/config"
cat > "$device/etc/config/system" <<'CONF'
config system
	option hostname 'homelab'
	option timezone 'KST'

config zone 'home'
	option name 'home'
CONF
cat > "$device/etc/config/wireless" <<'CONF'
config wifi-iface 'main'
	option ssid 'home-network'
	option key 'the-real-wifi-password'
CONF
printf '/etc/config\n/etc/sysupgrade.conf\n' > "$device/etc/sysupgrade.conf"
printf 'busybox\n' > "$device/world"
printf 'VERSION=24.10\n' > "$device/openwrt_release"

take_snapshot() {
    local dir
    dir="$work/backups/router/$(date +%s)"
    mkdir -p "$dir"
    tar -czf "$dir/settings.tar.gz" -C "$device" etc
    cp "$device/world" "$device/openwrt_release" "$dir/"
    ln -sfn "$(basename "$dir")" "$work/backups/router/latest"
}

# A fake repository tarball, served by the curl stub. baseline/router is built
# from $1.
build_repo_tarball() {
    rm -rf "$work/reporoot"
    mkdir -p "$work/reporoot/network-topology-abc123"
    cp -R "$1" "$work/reporoot/network-topology-abc123/baseline"
    tar -czf "$work/repo.tgz" -C "$work/reporoot" network-topology-abc123
    export FAKE_REPO_TARBALL="$work/repo.tgz"
}

# Stubs. Every call is logged.
mkdir -p "$work/bin"
cat > "$work/bin/date" <<'STUB'
#!/bin/sh
echo 2026-11-02T00:00:00+09:00
STUB
cat > "$work/bin/curl" <<'STUB'
#!/bin/bash
out=""
prev=""
for arg in "$@"; do
    [ "$prev" = "-o" ] && out="$arg"
    prev="$arg"
done
echo "curl" >> "$CALLS"
if [ -n "${FAKE_CURL_FAIL:-}" ]; then
    echo "curl: (7) Failed to connect" >&2
    exit 7
fi
cp "$FAKE_REPO_TARBALL" "$out"
STUB
cat > "$work/bin/homelab-notify" <<'STUB'
#!/bin/bash
echo "notify $1 $2" >> "$CALLS"
STUB
cat > "$work/bin/git" <<'STUB'
#!/bin/bash
echo "git $*" >> "$CALLS"
if [ "$1" = clone ]; then mkdir -p "${@: -1}"; exit 0; fi
if [ "$1" = "-C" ]; then
    dir="$2"; shift 2
    case "$1" in
        rev-parse) exit 1 ;;   # the fake remote is always empty: seed's happy path
        commit) echo "$*" >> "$dir/.gitlog"; exit 0 ;;
        add) echo "add" >> "$dir/.gitlog"; exit 0 ;;
        push) echo "pushed" >> "$dir/.gitlog"; exit 0 ;;
    esac
fi
exit 1
STUB
chmod +x "$work/bin/"*

mkdir -p "$work/creds" "$work/state" "$work/backups"
printf 'github-token-value\n' > "$work/creds/github_token"
printf 'See the homelab-os README.\n' > "$work/README-template.md"

export PATH="$work/bin:$PATH"
export CALLS="$work/calls" ROUTER_BACKUPS="$work/backups" BASELINE_DIR="$work/state" \
    ROUTER_DEVICES=router CREDENTIALS_DIRECTORY="$work/creds" \
    README_TEMPLATE="$work/README-template.md" HOMELAB_NOTIFY="$work/bin/homelab-notify"

run_mode() { local mode="$1"; shift; : > "$CALLS"; env "$@" bash "$drift" "$mode" >/dev/null 2>"$work/log"; echo "== $mode rc=$?" >> /tmp/drift-all.log; cat "$work/log" >> /tmp/drift-all.log; }

# 1. init: candidates are redacted, and the non-secret config survives.
take_snapshot
run_mode init
[ -f "$work/state/candidates/router/etc/config/system" ] || fail "init did not extract the config"
grep -q "hostname 'homelab'" "$work/state/candidates/router/etc/config/system" \
    || fail "init lost a non-secret option"
grep -q "key '_redacted_'" "$work/state/candidates/router/etc/config/wireless" \
    || fail "init did not redact the wifi password"
if grep -qR "the-real-wifi-password" "$work/state/candidates"; then
    fail "the wifi password leaked into the candidates"
fi

# A baseline that matches the device, from the candidates.
mkdir -p "$work/baseline"
cp -R "$work/state/candidates/router" "$work/baseline/router"
build_repo_tarball "$work/baseline"

# 2. check with a matching baseline: quiet.
run_mode check
grep -q "matches the baseline" "$work/log" || fail "a matching state was not reported as clean"
if grep -q "notify" "$CALLS"; then
    fail "a matching state sent an alert"
fi
[ ! -e "$work/backups/drift-router.diff" ] || fail "a matching state left a diff behind"

# 3. The device changes (a new firewall rule): check alerts and saves the diff.
cat >> "$device/etc/config/system" <<'CONF'

config rule
	option name 'new-allow'
CONF
take_snapshot
run_mode check
grep -q "notify high Router drift: router" "$CALLS" || fail "drift did not alert"
[ -f "$work/backups/drift-router.diff" ] || fail "drift did not save the diff"
grep -q "new-allow" "$work/backups/drift-router.diff" || fail "the diff does not show the change"

# 4. The device matches again: the alert clears, quietly noted.
cat > "$device/etc/config/system" <<'CONF'
config system
	option hostname 'homelab'
	option timezone 'KST'

config zone 'home'
	option name 'home'
CONF
take_snapshot
run_mode check
grep -q "notify low Router drift resolved" "$CALLS" || fail "resolved drift was not reported"
[ ! -e "$work/backups/drift-router.diff" ] || fail "the resolved diff file was left behind"

# 5. A failed fetch falls back to the cached baseline and still compares.
cat >> "$device/etc/config/system" <<'CONF'

config rule
	option name 'newer-allow'
CONF
take_snapshot
run_mode check FAKE_CURL_FAIL=yes
grep -q "using the cached baseline" "$work/log" || fail "a failed fetch was not handled"
grep -q "notify high Router drift: router" "$CALLS" || fail "the cached-baseline check did not alert"

# 6. seed: pushes the candidates as the repo's first commit, and refuses a leak.
run_mode seed
grep -q "seeded" "$work/log" || { cat "$work/log"; fail "seed did not push"; }
grep -q "git clone" "$CALLS" || fail "seed did not clone"
if grep -q "the-real-wifi-password" "$work/log"; then
    fail "seed logged a secret"
fi

printf "option password 'leaked-secret'\n" \
    > "$work/state/candidates/router/etc/config/dropbear"
run_mode seed || true
grep -q "refusing to seed" "$work/log" || fail "seed did not refuse an unredacted secret"

echo "router-drift rules: PASS"
