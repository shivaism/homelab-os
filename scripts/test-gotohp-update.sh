#!/usr/bin/env bash
# Checks the decisions in gotohp-update: install, skip when current, upgrade, 7-day release and
# asset cooldown, yanked-release rollback, and refusal of a bad checksum, a missing checksum, or
# a malformed tag. The releases are local files, so nothing is downloaded from GitHub.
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
    GOTOHP_FALLBACK_BIN="$work/no-fallback" \
    GOTOHP_FALLBACK_VERSION_FILE="$work/no-fallback-ver" \
    GOTOHP_NOTIFY=0 \
        bash "$updater" > "$work/out" 2>&1
}

# Runs the updater via the releases JSON feed with a fixed clock (2023-11-14T22:13:20Z).
run_feed_update() {
    GOTOHP_RELEASES_URL="file://$work/releases.json" \
    GOTOHP_NOW_EPOCH=1700000000 \
    GOTOHP_MIN_AGE_DAYS=7 \
    GOTOHP_BASE="file://$work/releases" \
    GOTOHP_BIN_DIR="$work/bin" \
    GOTOHP_VERSION_FILE="$work/bin/version" \
    GOTOHP_FALLBACK_BIN="$work/no-fallback" \
    GOTOHP_FALLBACK_VERSION_FILE="$work/no-fallback-ver" \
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

# 7. Fresh build (no installed binary): skips 2-day-old v1.2.0 and picks 14-day-old v1.1.0.
# Cutoff for GOTOHP_NOW_EPOCH=1700000000 (2023-11-14T22:13:20Z) minus 7d is 2023-11-07T22:13:20Z.
rm -rf "${work:?}/bin"
make_release v1.2.0 "binary 1.2.0"
make_release v1.2.1 "binary 1.2.1"
make_release v1.2.2 "binary 1.2.2"
cat > "$work/releases.json" <<'EOF'
[
  {
    "tag_name": "v1.2.0", "draft": false, "prerelease": false,
    "published_at": "2023-11-12T22:00:00Z",
    "assets": [
      {"name": "gotohp-cli_amd64", "updated_at": "2023-11-12T22:00:00Z"},
      {"name": "SHA256SUMS.txt", "updated_at": "2023-11-12T22:00:00Z"}
    ]
  },
  {
    "tag_name": "v1.1.0", "draft": false, "prerelease": false,
    "published_at": "2023-10-31T22:00:00Z",
    "assets": [
      {"name": "gotohp-cli_amd64", "updated_at": "2023-10-31T22:00:00Z"},
      {"name": "SHA256SUMS.txt", "updated_at": "2023-10-31T22:00:00Z"}
    ]
  }
]
EOF
run_feed_update || { cat "$work/out"; fail "fresh feed install failed"; }
[ "$(version)" = "v1.1.0" ] || fail "fresh build picked immature v1.2.0 instead of v1.1.0"

# 8. Installed host holds when latest is <7d old — even if an older intermediate release (v1.2.0)
# is now >=7d old after being superseded by v1.2.1 (2d old).
cat > "$work/releases.json" <<'EOF'
[
  {
    "tag_name": "v1.2.1", "draft": false, "prerelease": false,
    "published_at": "2023-11-12T22:00:00Z",
    "assets": [
      {"name": "gotohp-cli_amd64", "updated_at": "2023-11-12T22:00:00Z"},
      {"name": "SHA256SUMS.txt", "updated_at": "2023-11-12T22:00:00Z"}
    ]
  },
  {
    "tag_name": "v1.2.0", "draft": false, "prerelease": false,
    "published_at": "2023-11-05T22:00:00Z",
    "assets": [
      {"name": "gotohp-cli_amd64", "updated_at": "2023-11-05T22:00:00Z"},
      {"name": "SHA256SUMS.txt", "updated_at": "2023-11-05T22:00:00Z"}
    ]
  },
  {
    "tag_name": "v1.1.0", "draft": false, "prerelease": false,
    "published_at": "2023-10-31T22:00:00Z",
    "assets": [
      {"name": "gotohp-cli_amd64", "updated_at": "2023-10-31T22:00:00Z"},
      {"name": "SHA256SUMS.txt", "updated_at": "2023-10-31T22:00:00Z"}
    ]
  }
]
EOF
run_feed_update || { cat "$work/out"; fail "holding on superseded release failed"; }
grep -q "holding v1.2.1 until it is 7d old" "$work/out" || fail "did not hold on immature v1.2.1"
[ "$(version)" = "v1.1.0" ] || fail "upgraded onto superseded intermediate v1.2.0"

# 9. Asset-swap protection: v1.2.1 published 10d ago with a 1d-old binary asset stays held;
# once the asset updated_at is also >=7d old, the upgrade proceeds.
cat > "$work/releases.json" <<'EOF'
[
  {
    "tag_name": "v1.2.1", "draft": false, "prerelease": false,
    "published_at": "2023-11-04T22:00:00Z",
    "assets": [
      {"name": "gotohp-cli_amd64", "updated_at": "2023-11-13T22:00:00Z"},
      {"name": "SHA256SUMS.txt", "updated_at": "2023-11-04T22:00:00Z"}
    ]
  },
  {
    "tag_name": "v1.1.0", "draft": false, "prerelease": false,
    "published_at": "2023-10-31T22:00:00Z",
    "assets": [
      {"name": "gotohp-cli_amd64", "updated_at": "2023-10-31T22:00:00Z"},
      {"name": "SHA256SUMS.txt", "updated_at": "2023-10-31T22:00:00Z"}
    ]
  }
]
EOF
run_feed_update || { cat "$work/out"; fail "asset-swap cooldown failed"; }
grep -q "holding v1.2.1 until it is 7d old" "$work/out" || fail "did not hold when asset updated_at was <7d"
[ "$(version)" = "v1.1.0" ] || fail "upgraded despite fresh asset swap"

cat > "$work/releases.json" <<'EOF'
[
  {
    "tag_name": "v1.2.1", "draft": false, "prerelease": false,
    "published_at": "2023-11-04T22:00:00Z",
    "assets": [
      {"name": "gotohp-cli_amd64", "updated_at": "2023-11-04T22:00:00Z"},
      {"name": "SHA256SUMS.txt", "updated_at": "2023-11-04T22:00:00Z"}
    ]
  },
  {
    "tag_name": "v1.1.0", "draft": false, "prerelease": false,
    "published_at": "2023-10-31T22:00:00Z",
    "assets": [
      {"name": "gotohp-cli_amd64", "updated_at": "2023-10-31T22:00:00Z"},
      {"name": "SHA256SUMS.txt", "updated_at": "2023-10-31T22:00:00Z"}
    ]
  }
]
EOF
run_feed_update || { cat "$work/out"; fail "mature upgrade failed"; }
[ "$(installed)" = "binary 1.2.1" ] || fail "mature v1.2.1 binary not installed"
[ "$(version)" = "v1.2.1" ] || fail "mature v1.2.1 version not updated"

# 10. Yanked release rollback: if installed v1.2.1 is removed upstream while v1.2.2 is 1d old,
# immediately roll back to mature v1.1.0 rather than keeping the yanked version.
cat > "$work/releases.json" <<'EOF'
[
  {
    "tag_name": "v1.2.2", "draft": false, "prerelease": false,
    "published_at": "2023-11-13T22:00:00Z",
    "assets": [
      {"name": "gotohp-cli_amd64", "updated_at": "2023-11-13T22:00:00Z"},
      {"name": "SHA256SUMS.txt", "updated_at": "2023-11-13T22:00:00Z"}
    ]
  },
  {
    "tag_name": "v1.1.0", "draft": false, "prerelease": false,
    "published_at": "2023-10-31T22:00:00Z",
    "assets": [
      {"name": "gotohp-cli_amd64", "updated_at": "2023-10-31T22:00:00Z"},
      {"name": "SHA256SUMS.txt", "updated_at": "2023-10-31T22:00:00Z"}
    ]
  }
]
EOF
run_feed_update || { cat "$work/out"; fail "yanked rollback failed"; }
[ "$(installed)" = "binary two" ] || fail "yanked v1.2.1 did not roll back to v1.1.0"
[ "$(version)" = "v1.1.0" ] || fail "yanked rollback did not update version to v1.1.0"

echo "PASS gotohp-update"
