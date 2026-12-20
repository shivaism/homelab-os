#!/usr/bin/env bash
# Checks the greenboot required check (sshd, chronyd, and, with the data disk mounted,
# photos-review, Vaultwarden and Caddy), with system tools stubbed.
# Usage: scripts/test-greenboot.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
check="$repo/rootfs/etc/greenboot/check/required.d/50-homelab-services.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/secrets" "$work/data"

cat > "$work/bin/systemctl" <<'STUB'
#!/bin/bash
# systemctl is-active --quiet <unit>
[ "${3:-}" = "${INACTIVE_UNIT:-none}" ] && exit 3
exit 0
STUB
cat > "$work/bin/mountpoint" <<'STUB'
#!/bin/bash
[ "${STUB_MOUNTED:-1}" = 1 ]
STUB
cat > "$work/bin/curl" <<'STUB'
#!/bin/bash
# The URL is the last argument.
url="${*: -1}"
echo "$url" >> "$CURL_LOG"
case "$url" in
    *:8000/alive) [ -z "${VAULTWARDEN_DOWN:-}" ] ;;
    *:2020/health) [ -z "${CADDY_DOWN:-}" ] ;;
    *) exit 1 ;;
esac
STUB
printf '#!/bin/bash\nexit 0\n' > "$work/bin/sleep"
chmod +x "$work/bin/"*

export CURL_LOG="$work/curl.log"
printf 'BOOT_IMAGE=/vmlinuz root=/dev/vda3 console=ttyS0\n' > "$work/cmdline"
printf 'BOOT_IMAGE=/vmlinuz root=/dev/vda3 homelab.boot_test=1\n' > "$work/cmdline-test"

run_check() {
    : > "$CURL_LOG"
    PATH="$work/bin:$PATH" \
        HOMELAB_SECRETS_DIR="$work/secrets" \
        HOMELAB_DATA_ROOT="$work/data" \
        HOMELAB_CMDLINE="${CMDLINE:-$work/cmdline}" \
        HOMELAB_CADDY_HEALTH_URL="http://127.0.0.1:2020/health" \
        HOMELAB_VAULTWARDEN_ALIVE_URL="http://127.0.0.1:8000/alive" \
        bash "$check"
}

# 1. Healthy, Cloudflare token not enrolled yet: Caddy is not required and not probed.
run_check > "$work/out" || fail "healthy boot without a Cloudflare token failed"
grep -q ':8000/alive' "$CURL_LOG" || fail "Vaultwarden was not probed"
! grep -q ':2020/health' "$CURL_LOG" || fail "Caddy was probed before its token was enrolled"

# 2. Caddy down, token not enrolled: still passes (fresh install).
CADDY_DOWN=1 run_check > "$work/out" || fail "Caddy down before enrolment rolled the image back"

# 3. Token enrolled: Caddy is required.
: > "$work/secrets/cloudflare_token.cred"
run_check > "$work/out" || fail "healthy boot with a Cloudflare token failed"
grep -q ':2020/health' "$CURL_LOG" || fail "Caddy was not probed after enrolment"
if CADDY_DOWN=1 run_check > "$work/out"; then
    fail "Caddy down after enrolment did not fail the check"
fi
grep -q 'caddy' "$work/out" || fail "failure output does not name Caddy"

# 4. Vaultwarden down fails the check whenever the data disk is mounted.
if VAULTWARDEN_DOWN=1 run_check > "$work/out"; then
    fail "Vaultwarden down did not fail the check"
fi
grep -q 'vaultwarden' "$work/out" || fail "failure output does not name Vaultwarden"

# 5. A system unit being inactive fails it.
if INACTIVE_UNIT=sshd.service run_check > "$work/out"; then
    fail "inactive sshd did not fail the check"
fi
if INACTIVE_UNIT=photos-review.service run_check > "$work/out"; then
    fail "inactive photos-review did not fail the check"
fi

# 6. Data disk missing: only sshd and chronyd are required, so a good image is never
# rolled back for a missing disk, and no container endpoint is probed.
STUB_MOUNTED=0 VAULTWARDEN_DOWN=1 CADDY_DOWN=1 INACTIVE_UNIT=photos-review.service run_check > "$work/out" \
    || fail "missing data disk failed the check"
[ ! -s "$CURL_LOG" ] || fail "container endpoints were probed with the data disk missing"

# 7. The CI boot test's kernel argument skips the container endpoints entirely.
CMDLINE="$work/cmdline-test" VAULTWARDEN_DOWN=1 CADDY_DOWN=1 run_check > "$work/out" \
    || fail "container endpoints were required under homelab.boot_test=1"
[ ! -s "$CURL_LOG" ] || fail "container endpoints were probed under homelab.boot_test=1"
if CMDLINE="$work/cmdline-test" INACTIVE_UNIT=sshd.service run_check > "$work/out"; then
    fail "inactive sshd passed under homelab.boot_test=1"
fi

# 8. The green.d hook prints the marker the boot test waits for, naming failed units.
green="$repo/rootfs/etc/greenboot/green.d/50-homelab-boot-ok"
cat > "$work/bin/systemctl" <<'STUB'
#!/bin/bash
for u in ${FAILED_UNITS:-}; do printf '%s loaded failed failed test\n' "$u"; done
STUB
cat > "$work/bin/journalctl" <<'STUB'
#!/bin/bash
unit="" pri=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -u) unit="${2:-}"; shift 2 ;;
        -p) pri="${2:-}"; shift 2 ;;
        *) shift ;;
    esac
done
if [ "$unit" = "greenboot-healthcheck.service" ]; then
    if [ "$pri" = "err" ]; then
        [ -z "${GB_PRI_ERR:-}" ] || printf '%s\n' "$GB_PRI_ERR"
    else
        [ -z "${GB_JOURNAL:-}" ] || printf '%s\n' "$GB_JOURNAL"
    fi
elif [ -n "$unit" ]; then
    echo "boom from $unit"
fi
exit 0
STUB
printf '#!/bin/bash\nexit 0\n' > "$work/bin/logger"
chmod +x "$work/bin/"*
PATH="$work/bin:$PATH" HOMELAB_CONSOLE="$work/console" bash "$green"
grep -qx 'HOMELAB-OS-BOOT-OK failed_units=0 greenboot_errors=0' "$work/console" || fail "wrong console marker: $(cat "$work/console")"
: > "$work/console"
FAILED_UNITS="smartd.service foo.service" PATH="$work/bin:$PATH" HOMELAB_CONSOLE="$work/console" bash "$green"
grep -qx 'HOMELAB-OS-BOOT-OK failed_units=2 (smartd.service,foo.service) greenboot_errors=0' "$work/console" \
    || fail "wrong console marker with failures: $(cat "$work/console")"

# 8b. With journalctl available, each failed unit's log follows the marker on its own lines.
: > "$work/console"
FAILED_UNITS="foo.service" PATH="$work/bin:$PATH" HOMELAB_CONSOLE="$work/console" bash "$green"
grep -qx 'HOMELAB-OS-BOOT-OK failed_units=1 (foo.service) greenboot_errors=0' "$work/console" || fail "marker missing with journal detail: $(cat "$work/console")"
grep -qx 'HOMELAB-OS-FAILED-UNIT foo.service' "$work/console" || fail "failed-unit line missing"
grep -q '^HOMELAB-OS-UNIT-LOG boom from' "$work/console" || fail "unit log line missing: $(cat "$work/console")"

# 8c. greenboot-healthcheck errors (stderr ERROR lines and syslog err+ lines) are counted and deduplicated; WARN is ignored.
: > "$work/console"
GB_JOURNAL="$(printf ' WARN  greenboot::greenboot > wanted script runner error:\n ERROR greenboot::greenboot > wanted script 01_test.sh failed!')" \
    PATH="$work/bin:$PATH" HOMELAB_CONSOLE="$work/console" bash "$green"
grep -qx 'HOMELAB-OS-BOOT-OK failed_units=0 greenboot_errors=1' "$work/console" \
    || fail "wanted.d ERROR not counted (or WARN counted): $(cat "$work/console")"
grep -q '^HOMELAB-OS-GREENBOOT-ERROR  ERROR greenboot::greenboot > wanted script 01_test.sh failed!$' "$work/console" \
    || fail "missing greenboot error detail line: $(cat "$work/console")"
if grep -q 'WARN' "$work/console"; then fail "WARN line leaked into greenboot errors: $(cat "$work/console")"; fi

: > "$work/console"
GB_PRI_ERR="native syslog failure" \
    PATH="$work/bin:$PATH" HOMELAB_CONSOLE="$work/console" bash "$green"
grep -qx 'HOMELAB-OS-BOOT-OK failed_units=0 greenboot_errors=1' "$work/console" \
    || fail "syslog err line not counted: $(cat "$work/console")"
grep -qx 'HOMELAB-OS-GREENBOOT-ERROR native syslog failure' "$work/console" \
    || fail "missing syslog err detail line: $(cat "$work/console")"

: > "$work/console"
dup=" ERROR greenboot::greenboot > duplicate error"
GB_PRI_ERR="$dup" GB_JOURNAL="$dup" \
    PATH="$work/bin:$PATH" HOMELAB_CONSOLE="$work/console" bash "$green"
grep -qx 'HOMELAB-OS-BOOT-OK failed_units=0 greenboot_errors=1' "$work/console" \
    || fail "duplicate greenboot error not deduplicated: $(cat "$work/console")"

echo "PASS greenboot required check"
