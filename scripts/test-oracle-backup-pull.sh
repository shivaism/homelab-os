#!/bin/bash
# Checks oracle-backup-pull: file-based download, manifest checksum verification,
# stage freshness, required baseline trees, and the exclusive-lock swap.
# Run: bash scripts/test-oracle-backup-pull.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/homelab/oracle-backup-pull"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# Shims for cross-platform runs: ssh serves a prepared archive; flock records its
# arguments; chown is a no-op; sha256sum and date map to the GNU equivalents.
mkdir -p "$work/bin"
cat > "$work/bin/ssh" <<'EOF'
#!/bin/bash
cat "${STUB_ARCHIVE:?}"
EOF
cat > "$work/bin/flock" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${FLOCK_LOG:?}"
exit 0
EOF
cat > "$work/bin/chown" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$work/bin/sha256sum" <<'EOF'
#!/bin/bash
exec shasum -a 256 "$@" 2>/dev/null || exec sha256sum "$@"
EOF
chmod +x "$work/bin/"*
ln -sf "$(command -v python3)" "$work/bin/python3"

state="$work/stage-fixture"
export STUB_ARCHIVE="$work/stage.tar.gz" FLOCK_LOG="$work/flock.log"

make_stage() {
    # $1 = the stage timestamp line for the manifest.
    rm -rf "$state"
    mkdir -p "$state/files/wireguard" "$state/dumps/gmail-mirror" \
        "$state/dumps/contacts-mirror" "$state/etc/apps"
    printf 'key material\n' > "$state/files/wireguard/clients.key"
    printf 'hello\n' > "$state/dumps/gmail-mirror/state.sqlite3"
    printf 'hello\n' > "$state/dumps/contacts-mirror/state.sqlite3"
    printf 'ciphertext\n' > "$state/etc/apps/gmail_app_password.cred"
    {
        printf 'stage %s\n' "$1"
        printf 'credential-fingerprint deadbeef\n'
        (cd "$state" && find . -type f ! -name STAGE_MANIFEST -print0 | xargs -0 sha256sum)
    } > "$state/STAGE_MANIFEST"
    tar -czf "$STUB_ARCHIVE" -C "$state" .
}

env_prefix=(
    PATH="$work/bin:$PATH" ORACLE_BACKUP_HOST="203.0.113.10"
    CREDENTIALS_DIRECTORY="$work/creds" ORACLE_PULL_SCRATCH="$work/cache"
    ORACLE_BACKUP_TARGET="$work/backups/oracle" ORACLE_STAGE_LOCK="$work/lock"
)
mkdir -p "$work/creds" && printf 'key\n' > "$work/creds/oracle_backup_ed25519"

# 1. Happy path: the archive verifies and the swap lands the tree in place.
make_stage "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
env "${env_prefix[@]}" bash "$script" > "$work/out" 2>&1 \
    || fail "the happy-path pull failed: $(cat "$work/out")"
[ -f "$work/backups/oracle/STAGE_MANIFEST" ] || fail "the swapped tree has no manifest"
[ -f "$work/backups/oracle/files/wireguard/clients.key" ] || fail "wireguard keys missing after the swap"
grep -q '^-w 300 9$' "$FLOCK_LOG" || fail "the swap did not take the exclusive lock"
[ -z "$(ls -A "$work/cache")" ] || fail "plaintext left in the scratch dir: $(ls -A "$work/cache")"
ls -d "$work/backups/oracle.old."* >/dev/null 2>&1 && fail "the previous tree was left behind"

# 2. A stale stage fails and leaves the previous tree in place.
make_stage "2020-01-01T00:00:00Z"
if env "${env_prefix[@]}" bash "$script" > "$work/out" 2>&1; then
    fail "a two-day-old stage was accepted"
fi
grep -q 'may have stopped' "$work/out" || fail "the staleness failure was not explained"
[ -f "$work/backups/oracle/files/wireguard/clients.key" ] || fail "the swap clobbered the live tree"
[ -z "$(ls -A "$work/cache")" ] || fail "a failed pull left plaintext in the scratch dir: $(ls -A "$work/cache")"

# 3. A checksum mismatch fails.
make_stage "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf 'tampered\n' >> "$state/files/wireguard/clients.key"
tar -czf "$STUB_ARCHIVE" -C "$state" .
if env "${env_prefix[@]}" bash "$script" > "$work/out" 2>&1; then
    fail "a tampered stage was accepted"
fi
grep -q 'checksum verification failed' "$work/out" || fail "the checksum failure was not explained"

# 4. A stage without the WireGuard keys fails the baseline check.
rm -rf "$state/files/wireguard"
python3 - "$state/STAGE_MANIFEST" <<'PY'
import sys
lines = [l for l in open(sys.argv[1]) if 'wireguard' not in l]
open(sys.argv[1], 'w').writelines(lines)
PY
tar -czf "$STUB_ARCHIVE" -C "$state" .
if env "${env_prefix[@]}" bash "$script" > "$work/out" 2>&1; then
    fail "a stage without the wireguard keys was accepted"
fi
grep -q 'missing files/wireguard' "$work/out" || fail "the baseline failure was not explained"

echo "PASS: oracle-backup-pull verification, freshness, baseline, and swap"
