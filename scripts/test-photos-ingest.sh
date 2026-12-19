#!/usr/bin/env bash
# Checks photos-ingest's filing rules on a temporary inbox. A WhatsApp file is held even with
# a real date. A file with a real date is filed by month. A file with no date is held. A
# copy of an archived file is removed from the inbox. Needs exiftool and python3.
#
# Usage: scripts/test-photos-ingest.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
ingest="$repo/rootfs/usr/bin/photos-ingest"
fixture="$repo/scripts/tiny.jpg"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

export PHOTOS_ROOT="$work/Photos"
export PHOTOS_SCRATCH="$work/Scratch"
export PHOTOS_STATE="$work/State"
inbox="$PHOTOS_SCRATCH/Inbox"
mkdir -p "$inbox" "$PHOTOS_STATE"

fail() { echo "FAIL: $*" >&2; exit 1; }

# add_photo <name> [<capture date>]: a copy of the fixture, with a date if one is given.
# Stage exiftool writes on a short temp name first so testing near-NAME_MAX (250-byte)
# filenames on ext4 does not exceed 255 bytes when exiftool appends "_exiftool_tmp".
add_photo() {
    cp "$fixture" "$work/staged.jpg"
    if [ -n "${2:-}" ]; then
        exiftool -q -overwrite_original -DateTimeOriginal="$2" "$work/staged.jpg"
    fi
    mv "$work/staged.jpg" "$inbox/$1"
    # photos-ingest skips files modified in the last minute, so backdate this one.
    touch -t 202001010000 "$inbox/$1"
}

run_ingest() {
    python3 "$ingest" 2> "$work/log"
}

add_photo IMG-20240105-WA0001.jpg "2019:06:01 12:00:00"
add_photo holiday.jpg "2021:07:04 10:00:00"
add_photo nodate.jpg
run_ingest

[ -f "$PHOTOS_ROOT/2021/07/holiday.jpg" ] || fail "a dated file was not filed by month"
[ ! -e "$inbox/holiday.jpg" ] || fail "a filed file is still in the inbox"
[ -f "$inbox/IMG-20240105-WA0001.jpg" ] || fail "a WhatsApp file was filed instead of held"
[ -f "$inbox/nodate.jpg" ] || fail "a file with no date was filed instead of held"
grep -q "needs a date (open photos-review): IMG-20240105-WA0001.jpg" "$work/log" \
    || fail "the WhatsApp file was not reported as needing a date"
grep -q "needs a date (open photos-review): nodate.jpg" "$work/log" \
    || fail "the undated file was not reported as needing a date"
[ "$(wc -l < "$PHOTOS_STATE/manifest" | tr -d ' ')" = 1 ] || fail "manifest should list one file"
[ ! -e "$PHOTOS_SCRATCH/manifest" ] || fail "manifest was written inside Samba-shared Scratch"

# The outbox holds a copy, not a link: editing the outbox file leaves the archive alone.
[ -f "$PHOTOS_SCRATCH/Outbox/holiday.jpg" ] || fail "holiday.jpg was not copied into the outbox"
[ ! "$PHOTOS_SCRATCH/Outbox/holiday.jpg" -ef "$PHOTOS_ROOT/2021/07/holiday.jpg" ] \
    || fail "the outbox file is a hard link to the archive"
cmp -s "$PHOTOS_SCRATCH/Outbox/holiday.jpg" "$PHOTOS_ROOT/2021/07/holiday.jpg" \
    || fail "the outbox copy does not match the archive"


# The same content again: it's a duplicate of the archived copy, so it leaves the inbox.
add_photo holiday-copy.jpg "2021:07:04 10:00:00"
run_ingest

[ ! -e "$inbox/holiday-copy.jpg" ] || fail "a duplicate was left in the inbox"
[ "$(find "$PHOTOS_ROOT" -type f | wc -l | tr -d ' ')" = 1 ] || fail "a duplicate was archived"

# The archived copy changed after it was recorded (an in-place edit over Samba): the inbox
# copy is not deleted as a duplicate. It is filed as a new file, so no photo is lost.
add_photo holiday-again.jpg "2021:07:04 10:00:00"
printf 'edited in place' > "$PHOTOS_ROOT/2021/07/holiday.jpg"
run_ingest
grep -q "no longer matches the manifest" "$work/log" || fail "the changed archived copy was not reported"
[ -f "$PHOTOS_ROOT/2021/07/holiday-again.jpg" ] || fail "the inbox copy was lost when the archived copy had changed"
[ "$(cat "$PHOTOS_ROOT/2021/07/holiday.jpg")" = "edited in place" ] || fail "the changed archived copy was overwritten"

# After the fresh copy took over the stale entry, the same content again is an
# ordinary duplicate — not another filed copy piling up.
add_photo holiday-third.jpg "2021:07:04 10:00:00"
run_ingest
[ ! -e "$inbox/holiday-third.jpg" ] || fail "holiday-third.jpg remained in the inbox"
[ ! -e "$PHOTOS_ROOT/2021/07/holiday-third.jpg" ] \
    || fail "after an in-place edit, the next upload was archived instead of deduplicated"

# A duplicate entry whose archived file has vanished must not disable duplicate
# detection forever: the next upload of that content files a fresh copy and takes
# over the entry, so a third upload is a duplicate again instead of piling up.
add_photo holiday-vanish.jpg "2021:08:05 10:00:00"
run_ingest
[ -f "$PHOTOS_ROOT/2021/08/holiday-vanish.jpg" ] || fail "holiday-vanish.jpg was not filed"
rm -f "$PHOTOS_ROOT/2021/08/holiday-vanish.jpg"
add_photo holiday-vanish-again.jpg "2021:08:05 10:00:00"
run_ingest
[ -f "$PHOTOS_ROOT/2021/08/holiday-vanish-again.jpg" ] || fail "the upload after a vanished archive copy was not filed"
add_photo holiday-vanish-third.jpg "2021:08:05 10:00:00"
run_ingest
[ ! -e "$inbox/holiday-vanish-third.jpg" ] || fail "holiday-vanish-third.jpg remained in the inbox"
[ ! -e "$PHOTOS_ROOT/2021/08/holiday-vanish-third.jpg" ] \
    || fail "duplicates were archived instead of deduplicated after the entry was refreshed"

# Colliding multi-byte UTF-8 names near NAME_MAX (255 bytes) truncate safely by bytes without Errno 36.
long_utf8="$(python3 -c 'print("가" * 82 + ".jpg")')"
add_photo "$long_utf8" "2021:09:01 10:00:00"
run_ingest
[ -f "$PHOTOS_ROOT/2021/09/$long_utf8" ] || fail "initial long UTF-8 photo was not filed"
add_photo "$long_utf8" "2021:09:02 10:00:00"
run_ingest
[ ! -e "$inbox/$long_utf8" ] || fail "colliding long UTF-8 photo was not filed"
[ "$(find "$PHOTOS_ROOT/2021/09" -type f | wc -l | tr -d ' ')" = 2 ] \
    || fail "colliding long UTF-8 photo did not create a second unique file"

# A file changed in the last minute waits for the next run, and the run says so.
add_photo just-saved.jpg "2021:07:04 10:00:00"
touch "$inbox/just-saved.jpg"
run_ingest
[ -e "$inbox/just-saved.jpg" ] || fail "a file changed in the last minute was filed early"
grep -q "waiting, changed in the last minute: just-saved.jpg" "$work/log" \
    || fail "the run did not report the file it left waiting"

# An outbox write failure exits non-zero so systemd marks the unit failed instead of hiding it.
chmod 0555 "$PHOTOS_SCRATCH/Outbox"
add_photo outbox-fail.jpg "2021:10:01 10:00:00"
if run_ingest; then
    chmod 0755 "$PHOTOS_SCRATCH/Outbox"
    fail "photos-ingest exited 0 when copying into Outbox failed"
fi
chmod 0755 "$PHOTOS_SCRATCH/Outbox"
grep -q "could not copy into outbox: outbox-fail.jpg" "$work/log" \
    || fail "outbox write failure was not logged"

# Reused archive path: deleting photo A and archiving photo B at the same path must not
# cause a re-upload of photo A to be deleted as a duplicate.
add_photo reused.jpg "2022:01:02 10:00:00"
run_ingest
[ -f "$PHOTOS_ROOT/2022/01/reused.jpg" ] || fail "initial reused.jpg was not archived"
rm -f "$PHOTOS_ROOT/2022/01/reused.jpg"

add_photo reused.jpg "2022:01:03 10:00:00"
run_ingest
[ -f "$PHOTOS_ROOT/2022/01/reused.jpg" ] || fail "second reused.jpg was not archived"

add_photo reused-back.jpg "2022:01:02 10:00:00"
run_ingest
[ -f "$PHOTOS_ROOT/2022/01/reused-back.jpg" ] \
    || fail "re-uploaded photo A was wrongly deleted as a duplicate after path reuse"

# A dated WhatsApp file is still held, even if a .review file from before photos-review
# filed on save names it: photos-ingest no longer reads .review.
cp "$fixture" "$inbox/IMG-20230505-WA0002.jpg"
wa_orig="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$inbox/IMG-20230505-WA0002.jpg")"
exiftool -q -overwrite_original -DateTimeOriginal="2023:05:04 09:00:00" "$inbox/IMG-20230505-WA0002.jpg"
wa_rev="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$inbox/IMG-20230505-WA0002.jpg")"
printf '{"reviewed":"%s","orig":"%s","name":"IMG-20230505-WA0002.jpg"}\n' "$wa_rev" "$wa_orig" > "$PHOTOS_STATE/.review"
touch -t 202001010000 "$inbox/IMG-20230505-WA0002.jpg"
run_ingest
[ -f "$inbox/IMG-20230505-WA0002.jpg" ] || fail "a dated WhatsApp file was filed on a .review entry"

# photos-review files a dated file with file_into_archive, recording the hash it arrived
# with as orig, so re-forwarding the original WhatsApp copy is removed as a duplicate.
python3 - "$repo/rootfs/usr/lib/homelab" "$inbox/IMG-20230505-WA0002.jpg" "$wa_orig" <<'PY2'
import os, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from photos_common import file_into_archive, read_manifest, sha256
f, orig = Path(sys.argv[2]), sys.argv[3]
state, scratch = Path(os.environ["PHOTOS_STATE"]), Path(os.environ["PHOTOS_SCRATCH"])
copies, archived = read_manifest(state / "manifest")
outcome, rel, problems = file_into_archive(
    f, sha256(f), orig, "2023/05", root=Path(os.environ["PHOTOS_ROOT"]),
    outbox=scratch / "Outbox", manifest=state / "manifest", copies=copies,
    archived_sha=archived, log=lambda m: None)
assert (outcome, rel, problems) == ("added", "2023/05/IMG-20230505-WA0002.jpg", []), (outcome, rel, problems)
PY2
[ -f "$PHOTOS_ROOT/2023/05/IMG-20230505-WA0002.jpg" ] || fail "the reviewed WhatsApp photo was not filed"
[ -f "$PHOTOS_SCRATCH/Outbox/IMG-20230505-WA0002.jpg" ] || fail "the reviewed WhatsApp photo was not copied into the outbox"
grep -qF "\"orig\": \"$wa_orig\", \"sha\": \"$wa_rev\"" "$PHOTOS_STATE/manifest" \
    || fail "the manifest does not record the reviewed file's original hash"
cp "$fixture" "$inbox/IMG-20230505-WA0003.jpg"
touch -t 202001010000 "$inbox/IMG-20230505-WA0003.jpg"
run_ingest
[ ! -e "$inbox/IMG-20230505-WA0003.jpg" ] || fail "re-forwarded WhatsApp duplicate was not removed"

echo "photos-ingest rules: PASS"
