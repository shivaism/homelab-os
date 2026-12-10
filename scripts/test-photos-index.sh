#!/usr/bin/env bash
# Checks photos-index on a small temporary archive. It must index only the files that aren't in
# the manifest yet, report exact duplicates, skip non-media files, leave the manifest alone on a
# dry run, and add nothing when run again. Needs python3.
#
# Usage: scripts/test-photos-index.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
index="$repo/rootfs/usr/bin/photos-index"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

export PHOTOS_ROOT="$work/Photos" PHOTOS_STATE="$work/State"
mkdir -p "$PHOTOS_ROOT/2020/01" "$PHOTOS_ROOT/album" "$PHOTOS_STATE"
printf 'same bytes' > "$PHOTOS_ROOT/2020/01/a.jpg"
printf 'same bytes' > "$PHOTOS_ROOT/album/b.jpg"
printf 'video bytes' > "$PHOTOS_ROOT/2020/01/c.mov"
printf 'not media' > "$PHOTOS_ROOT/2020/01/notes.txt"
printf 'hidden' > "$PHOTOS_ROOT/2020/01/.hidden.jpg"

# a.jpg is already in the manifest, from an earlier ingest.
known_sha="$(python3 -c "import hashlib,sys;print(hashlib.sha256(b'same bytes').hexdigest())")"
printf '{"orig": "%s", "sha": "%s", "rel": "2020/01/a.jpg"}\n' "$known_sha" "$known_sha" > "$PHOTOS_STATE/manifest"

# A dry run reports, and writes nothing.
python3 "$index" --dry-run > "$work/dry.log"
[ "$(wc -l < "$PHOTOS_STATE/manifest" | tr -d ' ')" = 1 ] || fail "a dry run changed the manifest"
grep -q "would index 2 file(s)" "$work/dry.log" || fail "dry run did not count the two new files"

# The real run indexes the two new media files, and reports the duplicate.
python3 "$index" > "$work/run.log"
[ "$(wc -l < "$PHOTOS_STATE/manifest" | tr -d ' ')" = 3 ] || fail "expected 3 manifest lines after the run"
grep -q '"rel": "album/b.jpg"' "$PHOTOS_STATE/manifest" || fail "album/b.jpg was not indexed"
grep -q '"rel": "2020/01/c.mov"' "$PHOTOS_STATE/manifest" || fail "c.mov was not indexed"
grep -q "duplicate: 2020/01/a.jpg = album/b.jpg" "$work/run.log" || fail "the duplicate was not reported"

# Incremental run skips re-hashing already-indexed files, while --verify refreshes modified ones.
printf 'edited in place' > "$PHOTOS_ROOT/2020/01/c.mov"
python3 "$index" > "$work/inc.log"
grep -q "refreshed" "$work/inc.log" && fail "plain run re-hashed an already-indexed file"
python3 "$index" --verify > "$work/verify.log"
grep -q "refreshed 1 modified manifest line(s)" "$work/verify.log" || fail "--verify did not refresh modified file"

# Compaction: entries whose archived file is gone, and lines that don't parse, are
# dropped by a real run and only reported by a dry run.
printf '{"orig": "gone", "sha": "gone", "rel": "2020/01/vanished.jpg"}\n' >> "$PHOTOS_STATE/manifest"
printf 'not json at all\n' >> "$PHOTOS_STATE/manifest"
python3 "$index" --dry-run > "$work/prune-dry.log"
[ "$(wc -l < "$PHOTOS_STATE/manifest" | tr -d ' ')" = 5 ] || fail "a dry run pruned the manifest"
grep -q "would prune 2 stale manifest line(s)" "$work/prune-dry.log" \
    || fail "the dry run did not report the stale lines"
python3 "$index" > "$work/prune.log"
[ "$(wc -l < "$PHOTOS_STATE/manifest" | tr -d ' ')" = 3 ] || fail "compaction left the stale lines in place"
grep -q "pruned 2 stale manifest line(s)" "$work/prune.log" \
    || fail "the run did not report the pruned lines"

# Reused rel path: an earlier superseded entry for the same rel is pruned rather than
# having its sha overwritten to match the newer file.
printf '{"orig": "old_orig", "sha": "old_sha", "rel": "2020/01/a.jpg"}\n' >> "$PHOTOS_STATE/manifest"
mv "$PHOTOS_STATE/manifest" "$work/m.tmp"
{ printf '{"orig": "old_orig", "sha": "old_sha", "rel": "2020/01/a.jpg"}\n'; cat "$work/m.tmp"; } \
    | head -n 4 > "$PHOTOS_STATE/manifest"
python3 "$index" > "$work/dedup.log"
grep -q "pruned 1 stale manifest line(s)" "$work/dedup.log" \
    || fail "photos-index did not prune superseded duplicate rel line: $(cat "$work/dedup.log")"
if grep -q '"orig": "old_orig"' "$PHOTOS_STATE/manifest"; then
    fail "photos-index retained superseded entry for reused rel"
fi

echo "photos-index: PASS"
