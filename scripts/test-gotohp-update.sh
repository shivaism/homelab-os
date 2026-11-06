#!/usr/bin/env bash
# Checks the decisions in gotohp-update: install, skip when current, upgrade, and refusal of a
# bad checksum, a missing checksum, or a malformed tag. The releases are local files, so nothing
# is downloaded from GitHub.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
updater="$here/rootfs/usr/libexec/homelab/gotohp-update"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# A fake release: the binary and its checksum file, under <releases>/<tag>/.
make_release() {
    local tag="$1" content="$2" sums="${3:-}"
    mkdir -p "$work/releases/$tag"
    printf '%s\n' "$content" > "$work/releases/$tag/gotohp-cli_amd64"
    if [ -z "$sums" ]; then
        sums="$(sha256sum "$work/releases/$tag/gotohp-cli_amd64" | awk '{ print $1 }')  gotohp-cli_amd64"
    fi
    printf '%s\n' "$sums" > "$work/releases/$tag/SHA256SUMS.txt"
}

# Runs the updater against the fake releases, for one tag. Its output goes to $work/out.
run_update() {
    GOTOHP_TAG="$1" \
    GOTOHP_BASE="file://$work/releases" \
    GOTOHP_BIN_DIR="$work/bin" \
    GOTOHP_VERSION_FILE="$work/bin/version" \
    GOTOHP_NOTIFY=0 \
        bash "$updater" > "$work/out" 2>&1
}

installed() { tr -d '\n' < "$work/bin/gotohp-cli"; }
version() { tr -d '\n' < "$work/bin/version"; }

make_release v1.0.0 "binary one"
make_release v1.1.0 "binary two"

# 1. A fresh install writes the binary and its version.
run_update v1.0.0 || { cat "$work/out"; fail "fresh install failed"; }
[ "$(installed)" = "binary one" ] || fail "fresh install: wrong binary"
[ "$(version)" = "v1.0.0" ] || fail "fresh install: wrong version"
[ -x "$work/bin/gotohp-cli" ] || fail "fresh install: binary not executable"

# 2. The same tag again does nothing.
run_update v1.0.0 || { cat "$work/out"; fail "same-tag run failed"; }
grep -q "nothing to do" "$work/out" || fail "same-tag run did not report up to date"

# 3. A newer tag replaces the binary.
run_update v1.1.0 || { cat "$work/out"; fail "upgrade failed"; }
[ "$(installed)" = "binary two" ] || fail "upgrade: binary not replaced"
[ "$(version)" = "v1.1.0" ] || fail "upgrade: version not updated"

# 4. A checksum that doesn't match keeps the installed binary and version.
make_release v1.2.0 "binary three" "$(printf '%064d' 0)  gotohp-cli_amd64"
if run_update v1.2.0; then fail "bad checksum was accepted"; fi
grep -q "checksum mismatch" "$work/out" || fail "bad checksum: no mismatch message"
[ "$(installed)" = "binary two" ] || fail "bad checksum: binary changed"
[ "$(version)" = "v1.1.0" ] || fail "bad checksum: version changed"

# 5. A checksum file with no line for the binary is refused.
make_release v1.3.0 "binary four" "$(printf '%064d' 1)  some-other-file"
if run_update v1.3.0; then fail "missing checksum line was accepted"; fi
grep -q "no checksum for gotohp-cli_amd64" "$work/out" || fail "missing checksum: wrong message"
[ "$(installed)" = "binary two" ] || fail "missing checksum: binary changed"

# 6. A tag that isn't a version is refused before anything is downloaded.
if run_update latest; then fail "tag 'latest' was accepted"; fi
grep -q "unexpected release tag" "$work/out" || fail "bad tag: wrong message"

echo "PASS gotohp-update"
