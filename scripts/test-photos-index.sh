#!/usr/bin/env bash
# Checks photos-index on a small temporary archive. It must index only the files that aren't in
# the manifest yet, report exact duplicates, skip non-media files, leave the manifest alone on a
# dry run, and add nothing when run again. Needs python3.
#
# Usage: scripts/test-photos-index.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
index="$repo/rootfs/usr/libexec/homelab/photos-index"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

export PHOTOS_ROOT="$work/Photos" PHOTOS_SCRATCH="$work/Scratch"
mkdir -p "$PHOTOS_ROOT/2020/01" "$PHOTOS_ROOT/album" "$PHOTOS_SCRATCH"
printf 'same bytes' > "$PHOTOS_ROOT/2020/01/a.jpg"
printf 'same bytes' > "$PHOTOS_ROOT/album/b.jpg"
printf 'video bytes' > "$PHOTOS_ROOT/2020/01/c.mov"
printf 'not media' > "$PHOTOS_ROOT/2020/01/notes.txt"
printf 'hidden' > "$PHOTOS_ROOT/2020/01/.hidden.jpg"

# a.jpg is already in the manifest, from an earlier ingest.
known_sha="$(python3 -c "import hashlib,sys;print(hashlib.sha256(b'same bytes').hexdigest())")"
printf '{"orig": "%s", "sha": "%s", "rel": "2020/01/a.jpg"}\n' "$known_sha" "$known_sha" > "$PHOTOS_SCRATCH/manifest"

# A dry run reports, and writes nothing.
python3 "$index" --dry-run > "$work/dry.log"
[ "$(wc -l < "$PHOTOS_SCRATCH/manifest" | tr -d ' ')" = 1 ] || fail "a dry run changed the manifest"
grep -q "would index 2 file(s)" "$work/dry.log" || fail "dry run did not count the two new files"

# The real run indexes the two new media files, and reports the duplicate.
python3 "$index" > "$work/run.log"
[ "$(wc -l < "$PHOTOS_SCRATCH/manifest" | tr -d ' ')" = 3 ] || fail "expected 3 manifest lines after the run"
grep -q '"rel": "album/b.jpg"' "$PHOTOS_SCRATCH/manifest" || fail "album/b.jpg was not indexed"
grep -q '"rel": "2020/01/c.mov"' "$PHOTOS_SCRATCH/manifest" || fail "c.mov was not indexed"
grep -q "duplicate: 2020/01/a.jpg = album/b.jpg" "$work/run.log" || fail "the duplicate was not reported"

# A second run adds nothing.
python3 "$index" > /dev/null
[ "$(wc -l < "$PHOTOS_SCRATCH/manifest" | tr -d ' ')" = 3 ] || fail "a second run added entries"

echo "photos-index: PASS"
