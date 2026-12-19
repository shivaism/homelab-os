#!/usr/bin/env bash
# Checks creds-key-sync, homelab-upgrade, and homelab-boot-report with system tools stubbed:
#   - creds-key-sync: copies missing side, breaks hard links in place without deleting a lone key,
#     replaces symlinks/empty files, and fails loudly on diverging copies.
#   - homelab-upgrade: skips when current, aborts on digest mismatch, parses ostree deployment
#     indices (ignoring Version: lines), promotes pending to index 0, writes upgrade-expect, reboots.
#   - homelab-boot-report: alerts default on match, urgent on mismatch, and retries if notify fails.
#
# Usage: scripts/test-upgrade.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
libexec="$repo/rootfs/usr/libexec/homelab"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/sys" "$work/sec" "$work/state"

# Portable stat -c '%h' shim when running on non-GNU hosts (macOS).
if ! stat -c '%h' "$work" >/dev/null 2>&1; then
    cat > "$work/bin/stat" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-c" ] && [ "${2:-}" = "%h" ]; then
    /usr/bin/stat -f '%l' "$3"
    exit $?
fi
exec /usr/bin/stat "$@"
EOF
    chmod +x "$work/bin/stat"
fi

run_creds() {
    PATH="$work/bin:$PATH" \
        CREDS_SYS_KEY="$work/sys/credential.secret" \
        CREDS_BACKUP_KEY="$work/sec/credential.secret" \
        bash "$libexec/creds-key-sync"
}

# --- 1. creds-key-sync: sys -> sec, sec -> sys, hardlink break in place, divergence refusal ---
printf 'secret-one' > "$work/sys/credential.secret"
run_creds
cmp -s "$work/sys/credential.secret" "$work/sec/credential.secret" || fail "creds-key-sync did not copy sys -> sec"

# Single-sided hardlinked sys (with no sec) must break link in place rather than deleting the lone key.
rm -f "$work/sec/credential.secret"
ln "$work/sys/credential.secret" "$work/sys/extra.bak"
run_creds
[ -s "$work/sys/credential.secret" ] || fail "creds-key-sync deleted a single-sided hardlinked sys key"
cmp -s "$work/sys/credential.secret" "$work/sec/credential.secret" || fail "creds-key-sync did not sync after breaking hardlink"
rm -f "$work/sys/extra.bak"

# Symlink on sys is replaced from valid sec copy.
ln -sf /nonexistent "$work/sys/credential.secret"
run_creds
[ ! -L "$work/sys/credential.secret" ] || fail "creds-key-sync left a symlink on sys"
cmp -s "$work/sys/credential.secret" "$work/sec/credential.secret" \
    || fail "creds-key-sync did not replace symlinked sys key from sec"

# Diverging copies fail without overwriting either file.
chmod 600 "$work/sec/credential.secret"
printf 'secret-two' > "$work/sec/credential.secret"
if run_creds 2>/dev/null; then
    fail "creds-key-sync succeeded when copies differed"
fi
[ "$(cat "$work/sys/credential.secret")" = "secret-one" ] || fail "divergent sys key was overwritten"
[ "$(cat "$work/sec/credential.secret")" = "secret-two" ] || fail "divergent sec key was overwritten"

# --- 2. homelab-upgrade ---
old_digest="sha256:1111111111111111111111111111111111111111111111111111111111111111"
new_digest="sha256:2222222222222222222222222222222222222222222222222222222222222222"

cat > "$work/bin/curl" <<EOF
#!/bin/bash
case "\$*" in
    *ghcr.io/token*) printf '{"token":"t"}\n' ;;
    *manifests/stable*)
        cat > /dev/null
        printf '{"manifests":[{"platform":{"architecture":"amd64"},"digest":"%s"}]}\n' "\$WANT_DIGEST"
        ;;
esac
EOF
cat > "$work/bin/bootc" <<'EOF'
#!/bin/bash
case "$*" in
    "status --json")
        printf '{"status":{"booted":{"image":{"imageDigest":"%s"}},"staged":{"image":{"imageDigest":"%s"}}}}\n' \
            "$BOOTED_DIGEST" "${STAGED_DIGEST:-}"
        ;;
    upgrade) echo "Staging upgrade..." ;;
esac
EOF
cat > "$work/bin/ostree" <<'EOF'
#!/bin/bash
echo "ostree $*" >> "$CALLS"
case "$*" in
    "admin finalize-staged") rm -f "$STAGED_MARKER" ;;
    "admin set-default 1") echo 0 > "$PENDING_IDX" ;;
    "admin status")
        if [ "$(cat "$PENDING_IDX")" = 0 ]; then
            printf '  fedora aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.0 (pending)\n    Version: 45.20261102.0\n* fedora bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.0\n    Version: 45.20261025.0\n'
        else
            printf '* fedora bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.0\n    Version: 45.20261025.0\n  fedora aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.0 (pending)\n    Version: 45.20261102.0\n'
        fi
        ;;
esac
EOF
printf '#!/bin/bash\nexit 0\n' > "$work/bin/mount"
printf '#!/bin/bash\nexit 0\n' > "$work/bin/sleep"
cat > "$work/bin/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "$CALLS"
EOF
cat > "$work/bin/notify" <<'EOF'
#!/bin/bash
printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$NOTIFY_LOG"
exit "${NOTIFY_RC:-0}"
EOF
chmod +x "$work/bin/"*

export CALLS="$work/calls" NOTIFY_LOG="$work/notify.log"
export STAGED_MARKER="$work/staged-deployment" PENDING_IDX="$work/pending-idx"

# 2a. Already on target: invoke through a symlink (as /usr/bin/homelab-upgrade does) to verify lib.sh lookup.
ln -sf "$libexec/homelab-upgrade" "$work/bin/homelab-upgrade"
: > "$CALLS"
PATH="$work/bin:$PATH" BOOTED_DIGEST="$new_digest" WANT_DIGEST="$new_digest" \
    HOMELAB_HEALTH_STATE="$work/state" HOMELAB_OSTREE_STAGED="$STAGED_MARKER" \
    "$work/bin/homelab-upgrade" --unattended > "$work/up.out"
[ ! -s "$CALLS" ] || fail "already-current upgrade still ran ostree/reboot"

# 2b. Digest mismatch: aborts before reboot or writing upgrade-expect.
if PATH="$work/bin:$PATH" BOOTED_DIGEST="$old_digest" WANT_DIGEST="$new_digest" STAGED_DIGEST="$old_digest" \
    HOMELAB_HEALTH_STATE="$work/state" HOMELAB_OSTREE_STAGED="$STAGED_MARKER" \
    bash "$libexec/homelab-upgrade" --unattended > "$work/up.out" 2>&1; then
    fail "mismatched staged digest did not fail homelab-upgrade"
fi
[ ! -e "$work/state/upgrade-expect" ] || fail "mismatch wrote upgrade-expect"
grep -q "reboot" "$CALLS" && fail "mismatch triggered reboot"

# 2c. Valid upgrade with pending at index 1 (below a Version: line): promotes index 1 -> 0 and reboots.
touch "$STAGED_MARKER"
echo 1 > "$PENDING_IDX"
: > "$CALLS"
PATH="$work/bin:$PATH" BOOTED_DIGEST="$old_digest" WANT_DIGEST="$new_digest" STAGED_DIGEST="$new_digest" \
    HOMELAB_HEALTH_STATE="$work/state" HOMELAB_OSTREE_STAGED="$STAGED_MARKER" \
    bash "$libexec/homelab-upgrade" --unattended > "$work/up.out"
grep -q '^ostree admin finalize-staged$' "$CALLS" || fail "did not finalise staged deployment"
grep -q '^ostree admin set-default 1$' "$CALLS" || fail "did not promote pending index 1 (Version: line may have skewed awk)"
grep -q '^systemctl reboot$' "$CALLS" || fail "did not reboot after staging valid upgrade"
[ "$(cat "$work/state/upgrade-expect")" = "$new_digest" ] || fail "upgrade-expect was not written"

# 2d. Unattended upgrade defers reboot if any homelab job (here the drill, which the old fixed
#     list missed) stays busy past the wait budget.
cat > "$work/bin/systemctl" <<'EOF'
#!/bin/bash
# A running oneshot job shows as "activating" in list-units.
if [ "$1" = "list-units" ]; then
    case "$*" in
        *--state=activating*) echo "homelab-restic-drill.service loaded activating start Monthly restore drill" ;;
    esac
    exit 0
fi
echo "systemctl $*" >> "$CALLS"
EOF
chmod +x "$work/bin/systemctl"
touch "$STAGED_MARKER"
echo 1 > "$PENDING_IDX"
: > "$CALLS"
rm -f "$work/state/upgrade-expect"
PATH="$work/bin:$PATH" BOOTED_DIGEST="$old_digest" WANT_DIGEST="$new_digest" STAGED_DIGEST="$new_digest" \
    HOMELAB_HEALTH_STATE="$work/state" HOMELAB_OSTREE_STAGED="$STAGED_MARKER" \
    HOMELAB_UPGRADE_WAIT_SECS=0 HOMELAB_UPGRADE_POLL_SECS=0 \
    bash "$libexec/homelab-upgrade" --unattended > "$work/up.out"
if grep -q '^systemctl reboot$' "$CALLS"; then
    fail "unattended upgrade rebooted while a homelab job was busy"
fi
[ ! -e "$work/state/upgrade-expect" ] || fail "deferred upgrade wrote upgrade-expect without rebooting"

# --- 3. homelab-boot-report ---
# 3a. Notify failure preserves upgrade-expect for retry.
printf '%s\n' "$new_digest" > "$work/state/upgrade-expect"
: > "$NOTIFY_LOG"
PATH="$work/bin:$PATH" BOOTED_DIGEST="$old_digest" NOTIFY_RC=1 \
    HOMELAB_LIB="$libexec/lib.sh" HOMELAB_HEALTH_STATE="$work/state" HOMELAB_NOTIFY="$work/bin/notify" \
    bash "$libexec/homelab-boot-report"
[ -f "$work/state/upgrade-expect" ] || fail "failed notify removed upgrade-expect"

# 3b. Mismatch reports urgent and clears upgrade-expect once notified.
: > "$NOTIFY_LOG"
PATH="$work/bin:$PATH" BOOTED_DIGEST="$old_digest" NOTIFY_RC=0 \
    HOMELAB_LIB="$libexec/lib.sh" HOMELAB_HEALTH_STATE="$work/state" HOMELAB_NOTIFY="$work/bin/notify" \
    bash "$libexec/homelab-boot-report"
grep -q $'^urgent\tUpgrade did not apply\t' "$NOTIFY_LOG" || fail "mismatch did not send urgent alert"
[ ! -e "$work/state/upgrade-expect" ] || fail "upgrade-expect was not cleared after urgent report"

# 3c. Match reports default and records booted-digest.
printf '%s\n' "$new_digest" > "$work/state/upgrade-expect"
: > "$NOTIFY_LOG"
PATH="$work/bin:$PATH" BOOTED_DIGEST="$new_digest" NOTIFY_RC=0 \
    HOMELAB_LIB="$libexec/lib.sh" HOMELAB_HEALTH_STATE="$work/state" HOMELAB_NOTIFY="$work/bin/notify" \
    bash "$libexec/homelab-boot-report"
grep -q $'^default\tUpgrade applied\t' "$NOTIFY_LOG" || fail "matching boot did not send Upgrade applied"
[ "$(cat "$work/state/booted-digest")" = "$new_digest" ] || fail "booted-digest was not updated"

echo "PASS: creds-key-sync, homelab-upgrade, and homelab-boot-report"
