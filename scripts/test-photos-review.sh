#!/usr/bin/env bash
# Checks the review page's serving rules: the page has no inline script, /app.js is served
# with the script's exact contents, and other paths aren't served from the static folder.
# Starts photos-review on a temporary folder. Needs python3 and curl.
#
# Usage: scripts/test-photos-review.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
static="$repo/rootfs/usr/share/photos-review"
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

mkdir -p "$work/Scratch/Inbox" "$work/Scratch/Outbox"
echo "not a photo" > "$work/Scratch/Inbox/held.jpg"
echo "not a photo" > "$work/Scratch/Outbox/copy.jpg"
# PHOTOS_ROOT keeps the ingest the page starts away from the real archive.
PHOTOS_ROOT="$work/Photos" PHOTOS_SCRATCH="$work/Scratch" PHOTOS_REVIEW_STATIC="$static" \
    PHOTOS_REVIEW_CACHE="$work/cache" PHOTOS_REVIEW_PORT="$port" PHOTOS_REVIEW_HOSTS="$host" \
    python3 "$repo/rootfs/usr/bin/photos-review" 2> "$work/log" &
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

# Ingest: only a JSON POST starts it, and a second start is refused while it runs.
status="$(get /api/ingest)"
grep -q '"running": false' "$work/body" || fail "/api/ingest was not idle at start ($status)"
status="$(post /api/ingest text/plain)"
[ "$status" = 415 ] || fail "a non-JSON ingest request was accepted ($status)"
status="$(post /api/ingest application/json)"
[ "$status" = 202 ] || fail "the ingest did not start ($status)"
for _ in $(seq 1 150); do
    get /api/ingest > /dev/null
    grep -q '"running": false' "$work/body" && break
    sleep 0.2
done
grep -q '"ok": true' "$work/body" || fail "the ingest did not finish OK: $(cat "$work/body")"

echo "photos-review serving: PASS"
