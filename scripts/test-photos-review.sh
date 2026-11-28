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

echo "photos-review serving: PASS"
