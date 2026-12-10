#!/usr/bin/env bash
# Checks the review page's serving rules and its ingest requests: the page has no inline script, /app.js is served
# with the script's exact contents, and other paths aren't served from the static folder.
# Starts photos-review on a temporary folder. Needs python3 and curl.
#
# Usage: scripts/test-photos-review.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
static="$repo/rootfs/usr/share/homelab/photos-review"
port=$((18000 + RANDOM % 1000))
host="photos.shiva.co"

work="$(mktemp -d)"
pid=""
cleanup() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/Scratch/Inbox" "$work/Scratch/Outbox" "$work/State"
echo "not a photo" > "$work/Scratch/Inbox/held.jpg"
echo "not a photo" > "$work/Scratch/Outbox/copy.jpg"
PHOTOS_SCRATCH="$work/Scratch" PHOTOS_STATE="$work/State" PHOTOS_REVIEW_STATIC="$static" \
    PHOTOS_REVIEW_CACHE="$work/cache" PHOTOS_REVIEW_PORT="$port" PHOTOS_REVIEW_HOSTS="$host" \
    python3 "$repo/rootfs/usr/libexec/homelab/photos-review" 2> "$work/log" &
pid=$!
for _ in $(seq 1 50); do
    curl -s -o /dev/null -H "Host: $host" "http://127.0.0.1:$port/" && break
    sleep 0.2
done

get() { curl -s -H "Host: $host" -o "$work/body" -w "%{http_code} %{content_type}" "http://127.0.0.1:$port$1"; }
post() { curl -s -H "Host: $host" -H "Content-Type: $2" -d '{}' -o "$work/body" -w "%{http_code}" -X POST "http://127.0.0.1:$port$1"; }

status="$(get /)"
[ "${status%% *}" = 200 ] || fail "the page did not load ($status)"
grep -q '<script src="/app.js"></script>' "$work/body" || fail "the page doesn't load /app.js"
grep -q '<script>' "$work/body" && fail "the page still has an inline script, which the CSP blocks"

status="$(get /app.js)"
[ "$status" = "200 application/javascript; charset=utf-8" ] || fail "/app.js returned '$status'"
cmp -s "$work/body" "$static/app.js" || fail "/app.js doesn't match the file in the repo"
grep -q "referrerPolicy: 'strict-origin-when-cross-origin'" "$static/app.js" \
    || fail "the map tiles don't send a referrer, which OpenStreetMap requires"

for path in /photos-review /app.py /%2e%2e/photos-review; do
    status="$(get "$path")"
    [ "${status%% *}" = 404 ] || fail "$path was served ($status)"
done

# The folder listing shows both folders.
status="$(get /api/listing)"
[ "${status%% *}" = 200 ] || fail "/api/listing returned '$status'"
grep -q '"name": "held.jpg"' "$work/body" || fail "the listing misses the Inbox file"
grep -q '"name": "copy.jpg"' "$work/body" || fail "the listing misses the Outbox file"

# Ingest: only a JSON POST asks for a run, a second request waits for the first, and the
# run's state comes back from the status file that the ingest unit writes.
status="$(get /api/ingest)"
grep -q '"queued": false' "$work/body" || fail "an ingest was queued at start ($status)"
status="$(post /api/ingest text/plain)"
[ "$status" = 415 ] || fail "a non-JSON ingest request was accepted ($status)"
status="$(post /api/ingest application/json)"
[ "$status" = 202 ] || fail "the ingest was not requested ($status)"
[ -f "$work/State/.ingest-request" ] || fail "the request file was not written in PHOTOS_STATE"
[ ! -e "$work/Scratch/.ingest-request" ] || fail "request file leaked into Samba Scratch"
status="$(post /api/ingest application/json)"
[ "$status" = 409 ] || fail "a second request while one is queued was accepted ($status)"

# The ingest unit's status script, run as systemd would run it. Its state shows on the page.
status_script="$repo/rootfs/usr/libexec/homelab/photos-ingest-status"
PHOTOS_STATE="$work/State" sh "$status_script" running
get /api/ingest > /dev/null
grep -q '"state": "running"' "$work/body" || fail "a running ingest was not shown"
PHOTOS_STATE="$work/State" SERVICE_RESULT=success sh "$status_script"
get /api/ingest > /dev/null
grep -q '"ok": true' "$work/body" || fail "a successful ingest was not shown as OK"
PHOTOS_STATE="$work/State" SERVICE_RESULT=exit-code sh "$status_script"
get /api/ingest > /dev/null
grep -q '"ok": false' "$work/body" || fail "a failed ingest was not shown as failed"

# The ingest unit's run wrapper tees the run's output to both stdout/journal and .ingest-log,
# and exits with the run's status.
printf '#!/bin/sh\necho ingest-ran\necho ingest-warning >&2\nexit 3\n' > "$work/fake-ingest"
chmod +x "$work/fake-ingest"
rc=0
PHOTOS_STATE="$work/State" PHOTOS_INGEST="$work/fake-ingest" \
    bash "$repo/rootfs/usr/libexec/homelab/photos-ingest-run" > "$work/journal-out" 2>&1 || rc=$?
[ "$rc" = 3 ] || fail "the wrapper exited $rc, not the run's status 3"
grep -q "ingest-ran" "$work/State/.ingest-log" || fail "the run's output is missing from .ingest-log"
grep -q "ingest-warning" "$work/State/.ingest-log" || fail "the run's error output is missing from .ingest-log"
grep -q "ingest-ran" "$work/journal-out" || fail "the run's output did not reach stdout/journal"

# index.html keeps #status outside #editor so warnings remain visible after save.
python3 - "$static/index.html" <<'PY'
import sys
html = open(sys.argv[1], encoding="utf-8").read()
status_pos = html.index('id="status"')
editor_pos = html.index('id="editor"')
assert status_pos < editor_pos, "status element must sit outside #editor"
PY

# Security boundaries: unknown Host, cross-site Origin, path traversal, and symlink on /thumb/.
bad_host_code="$(curl -s -H "Host: evil.example" -o /dev/null -w "%{http_code}" "http://127.0.0.1:$port/")"
[ "$bad_host_code" = 403 ] || fail "unknown Host was not rejected with 403 ($bad_host_code)"

bad_origin_code="$(curl -s -H "Host: $host" -H "Origin: https://evil.example" -H "Content-Type: application/json" \
    -d '{}' -o /dev/null -w "%{http_code}" -X POST "http://127.0.0.1:$port/api/ingest")"
[ "$bad_origin_code" = 403 ] || fail "cross-site Origin was not rejected with 403 ($bad_origin_code)"

ln -s /etc/passwd "$work/Scratch/Inbox/sym.jpg"
for bad_thumb in "/thumb/..%2fetc%2fpasswd" "/thumb/sym.jpg"; do
    tcode="$(curl -s -H "Host: $host" -o /dev/null -w "%{http_code}" "http://127.0.0.1:$port$bad_thumb")"
    [ "$tcode" = 404 ] || fail "bad thumb path $bad_thumb was not 404 ($tcode)"
done
rm -f "$work/Scratch/Inbox/sym.jpg"

# Stale running status (>60s old with unlocked .ingest.lock) reports interrupted.
printf '{"state":"running","started":"2020-01-01T00:00:00"}\n' > "$work/State/.ingest-status"
get /api/ingest > /dev/null
grep -q '"state": "interrupted"' "$work/body" || fail "stale running state did not report interrupted: $(cat "$work/body")"

# POST /api/save validation, GPS tag formatting (video vs image), .review recording, and IngestBusy lock.
kill "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
pid=""

mkdir -p "$work/stub-bin"
cat > "$work/stub-bin/exiftool" <<'EOF'
#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
if "-j" in args:
    path = args[-1]
    if path.endswith(".mp4"):
        print(json.dumps([{"SourceFile": path, "DateTimeOriginal": "2024/05"}]))
    else:
        print(json.dumps([{"SourceFile": path, "DateTimeOriginal": "2024/05"}]))
elif "-overwrite_original" in args:
    with open(args[-2] if args[-1].startswith("-") else args[-1], "ab") as fh:
        fh.write(b"\0")
    log_path = __import__("os").environ.get("EXIFTOOL_ARG_LOG")
    if log_path:
        with open(log_path, "a", encoding="utf-8") as log:
            log.write("\t".join(args) + "\n")
EOF
chmod +x "$work/stub-bin/exiftool"

printf 'video bytes' > "$work/Scratch/Inbox/VID-20240501-WA0001.mp4"
printf 'img bytes' > "$work/Scratch/Inbox/IMG-20240501-WA0001.jpg"
export EXIFTOOL_ARG_LOG="$work/exiftool.args"
: > "$EXIFTOOL_ARG_LOG"

PATH="$work/stub-bin:$PATH" PHOTOS_SCRATCH="$work/Scratch" PHOTOS_STATE="$work/State" \
    PHOTOS_REVIEW_STATIC="$static" PHOTOS_REVIEW_CACHE="$work/cache" \
    PHOTOS_REVIEW_PORT="$port" PHOTOS_REVIEW_HOSTS="$host" \
    python3 "$repo/rootfs/usr/libexec/homelab/photos-review" 2> "$work/log2" &
pid=$!
for _ in $(seq 1 50); do
    curl -s -o /dev/null -H "Host: $host" "http://127.0.0.1:$port/" && break
    sleep 0.2
done

# GET /api/pending lists undated/WhatsApp files.
status="$(get /api/pending)"
[ "${status%% *}" = 200 ] || fail "/api/pending failed ($status)"
grep -q 'IMG-20240501-WA0001.jpg' "$work/body" || fail "/api/pending missing WhatsApp image"
grep -q 'VID-20240501-WA0001.mp4' "$work/body" || fail "/api/pending missing WhatsApp video"

# Invalid date returns 400.
bad_save="$(curl -s -H "Host: $host" -H "Content-Type: application/json" \
    -d '{"name":"IMG-20240501-WA0001.jpg","date":"2024-99-99","time":"12:00","offset":"+07:00"}' \
    -o /dev/null -w "%{http_code}" -X POST "http://127.0.0.1:$port/api/save")"
[ "$bad_save" = 400 ] || fail "invalid date did not return 400 ($bad_save)"

# Save Southern/Eastern image coordinates with signed tags + later-date warning.
ok_img="$(curl -s -H "Host: $host" -H "Content-Type: application/json" \
    -d '{"name":"IMG-20240501-WA0001.jpg","date":"2024-05-10","time":"12:00","offset":"+07:00","lat":-6.2,"lon":106.8}' \
    -w "\n%{http_code}" -X POST "http://127.0.0.1:$port/api/save")"
[ "$(printf '%s\n' "$ok_img" | tail -n 1)" = 200 ] || fail "image save failed: $ok_img"
printf '%s\n' "$ok_img" | grep -q 'saved or received' || fail "missing WhatsApp date warning: $ok_img"
grep -qF -- '-GPSLatitude*=-6.2' "$EXIFTOOL_ARG_LOG" || fail "image save missing signed -GPSLatitude*="
grep -qF '"IMG-20240501-WA0001.jpg"' "$work/State/.review" || fail "image save did not record .review"

# Save Southern/Eastern video coordinates using QuickTime GPSCoordinates.
ok_vid="$(curl -s -H "Host: $host" -H "Content-Type: application/json" \
    -d '{"name":"VID-20240501-WA0001.mp4","date":"2024-05-01","time":"12:00","offset":"+07:00","lat":-6.2,"lon":-106.8}' \
    -w "\n%{http_code}" -X POST "http://127.0.0.1:$port/api/save")"
[ "$(printf '%s\n' "$ok_vid" | tail -n 1)" = 200 ] || fail "video save failed: $ok_vid"
grep -qF -- '-Keys:GPSCoordinates=-6.2, -106.8' "$EXIFTOOL_ARG_LOG" || fail "video save missing QuickTime Keys:GPSCoordinates"

# Held .ingest.lock causes POST /api/save to return 503 IngestBusy.
python3 - "$work/State/.ingest.lock" "$port" "$host" <<'PY'
import fcntl, sys, urllib.error, urllib.request
lock_path, port, host = sys.argv[1], sys.argv[2], sys.argv[3]
with open(lock_path, "a") as fh:
    fcntl.flock(fh, fcntl.LOCK_EX)
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/api/save",
        data=b'{"name":"IMG-20240501-WA0001.jpg","date":"2024-05-01","time":"12:00","offset":"+07:00"}',
        headers={"Host": host, "Content-Type": "application/json"},
        method="POST",
    )
    try:
        urllib.request.urlopen(req, timeout=5)
        raise SystemExit("expected 503 when .ingest.lock is held")
    except urllib.error.HTTPError as exc:
        assert exc.code == 503, f"expected 503, got {exc.code}"
PY

echo "photos-review serving: PASS"
