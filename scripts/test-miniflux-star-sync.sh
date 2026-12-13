#!/usr/bin/env bash
# Unit tests for miniflux-star-sync:
#   - --dry-run logs matches without calling Karakeep/Miniflux writes or creating state
#   - Live run POSTs new starred entries, PATCHes pre-existing archived/unfavourited ones,
#     skips non-HTTP URLs, and records sync timestamps in synced-stars.json
#   - Re-run within 30-day TTL is idempotent (0 writes)
#   - Manual unstar prunes entry from state; 30-day TTL expiry unstars via PUT and clears state
#   - Pagination (>50 entries) + partial failure persists succeeded entries and exits 1
#
# Usage: scripts/test-miniflux-star-sync.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/homelab/miniflux-star-sync"

work="$(mktemp -d)"
server_pid=""
cleanup() {
    if [ -n "$server_pid" ]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

python3 - "$work" <<'PY' &
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

work = Path(sys.argv[1])
req_log = work / "reqs.jsonl"

BASE_ENTRIES = [
    {"id": 1, "title": "New Star", "url": "https://example.com/new"},
    {"id": 2, "title": "Existing Archived Star", "url": "https://example.com/existing"},
    {"id": 3, "title": "Non HTTP", "url": "ftp://example.com/file"},
]

# Read-state fixtures (enabled by readstate.flag): entry 501 matches bm_read only
# after trailing-slash normalisation; 502 has no bookmark; 503 is not HTTP.
READ_ENTRIES = [
    {"id": 501, "url": "https://article.example/read-one/"},
    {"id": 502, "url": "https://unknown.example/not-saved"},
    {"id": 503, "url": "ftp://example.invalid/file"},
]
BOOKMARKS = [
    {
        "id": "bm_read",
        "content": {"url": "https://article.example/read-one"},
        "archived": False,
        "favourited": False,
    },
    {
        "id": "bm_done",
        "content": {"url": "https://done.example/already"},
        "archived": False,
        "favourited": True,
    },
]
archived_ids = set()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):  # noqa: A002
        return

    def _read_json(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode("utf-8") if length else ""
        return json.loads(raw) if raw else {}

    def _record(self, method, path, body):
        with req_log.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps({"method": method, "path": path, "body": body}) + "\n")

    def do_GET(self):
        parsed = urlsplit(self.path)
        if parsed.path == "/v1/entries":
            if self.headers.get("X-Auth-Token") != "test-mf-key":
                self.send_response(401)
                self.end_headers()
                return
            qs = parse_qs(parsed.query)
            if qs.get("starred") != ["true"]:
                if (
                    (work / "readstate.flag").exists()
                    and qs.get("status") == ["read"]
                    and qs.get("feed_id") == ["42"]
                ):
                    body = json.dumps({"total": len(READ_ENTRIES), "entries": READ_ENTRIES}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                self.send_response(400)
                self.end_headers()
                return
            limit = int(qs.get("limit", ["50"])[0])
            offset = int(qs.get("offset", ["0"])[0])
            source = [
                e for e in BASE_ENTRIES
                if not ((work / "unstar_entry1.flag").exists() and e["id"] == 1)
            ]
            if (work / "paged.flag").exists():
                source += [
                    {"id": 100 + i, "title": f"Invalid {i}", "url": ""}
                    for i in range(50)
                ] + [
                    {"id": 998, "title": "Fail Star", "url": "https://fail.example/post"},
                    {"id": 999, "title": "Page 2 Star", "url": "https://example.com/page2"},
                ]
            page = source[offset : offset + limit]
            body = json.dumps({"total": len(source), "entries": page}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if parsed.path == "/v1/feeds":
            if self.headers.get("X-Auth-Token") != "test-mf-key":
                self.send_response(401)
                self.end_headers()
                return
            feeds = []
            if (work / "readstate.flag").exists():
                feeds = [
                    {
                        "id": 42,
                        "title": "Read Later",
                        "feed_url": "https://keep.shiva.co/api/v1/rss/lists/abc?token=x",
                    },
                    {
                        "id": 43,
                        "title": "Blog",
                        "feed_url": "https://www.strongerbyscience.com/feed/",
                    },
                ]
            body = json.dumps(feeds).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if parsed.path == "/api/v1/bookmarks":
            if self.headers.get("Authorization") != "Bearer test-kk-token":
                self.send_response(401)
                self.end_headers()
                return
            qs = parse_qs(parsed.query)
            assert qs.get("archived") == ["false"], qs
            assert qs.get("listId") == ["abc"], qs
            visible = [bm for bm in BOOKMARKS if bm["id"] not in archived_ids]
            body = json.dumps({"bookmarks": visible, "nextCursor": None}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        if self.path == "/api/v1/bookmarks":
            if self.headers.get("Authorization") != "Bearer test-kk-token":
                self.send_response(401)
                self.end_headers()
                return
            payload = self._read_json()
            self._record("POST", self.path, payload)
            url = payload.get("url", "")
            if "fail.example" in url:
                self.send_response(500)
                self.end_headers()
                self.wfile.write(b"upstream error")
                return
            if url.endswith("/existing"):
                code = 200
                resp = {"id": "bm_existing", "favourited": False, "archived": True}
            else:
                code = 201
                bm_id = "bm_page2" if url.endswith("/page2") else "bm_new"
                resp = {"id": bm_id, "favourited": True, "archived": False}
            body = json.dumps(resp).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()

    def do_PATCH(self):
        if self.path.startswith("/api/v1/bookmarks/"):
            if self.headers.get("Authorization") != "Bearer test-kk-token":
                self.send_response(401)
                self.end_headers()
                return
            payload = self._read_json()
            self._record("PATCH", self.path, payload)
            if payload.get("archived") is True:
                archived_ids.add(self.path.rsplit("/", 1)[-1])
            body = json.dumps({"id": self.path.rsplit("/", 1)[-1], **payload}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()

    def do_PUT(self):
        if self.path.startswith("/v1/entries/") and self.path.endswith("/bookmark"):
            if self.headers.get("X-Auth-Token") != "test-mf-key":
                self.send_response(401)
                self.end_headers()
                return
            self._record("PUT", self.path, {})
            self.send_response(204)
            self.end_headers()
            return
        self.send_response(404)
        self.end_headers()


server = HTTPServer(("127.0.0.1", 0), Handler)
(work / "port").write_text(str(server.server_port), encoding="utf-8")
server.serve_forever()
PY
server_pid="$!"

for _ in $(seq 1 50); do
    [ -s "$work/port" ] && break
    sleep 0.1
done
[ -s "$work/port" ] || fail "mock server did not start"
port="$(cat "$work/port")"

cat > "$work/ai.env" <<EOF
MINIFLUX_API_KEY=test-mf-key
MINIFLUX_URL=http://127.0.0.1:${port}
EOF
printf 'test-kk-token\n' > "$work/kk.token"

export MINIFLUX_AI_ENV="$work/ai.env"
export KARAKEEP_TOKEN_FILE="$work/kk.token"
export KARAKEEP_API_URL="http://127.0.0.1:${port}/api/v1"
export MINIFLUX_STAR_STATE="$work/state/synced-stars.json"
export MINIFLUX_NOW="10000000"

# --- 1. --dry-run sends no writes and creates no state file ---
: > "$work/reqs.jsonl"
out="$("$script" --dry-run)"
printf '%s\n' "$out" | grep -qxF 'miniflux-star-sync (dry-run): synced=2 unstarred=0 skipped=1 failed=0' \
    || fail "unexpected dry-run summary: $out"
[ ! -s "$work/reqs.jsonl" ] || fail "--dry-run sent requests: $(cat "$work/reqs.jsonl")"
[ ! -e "$MINIFLUX_STAR_STATE" ] || fail "--dry-run created state file"

# --- 2. Live run POSTs new + PATCHes existing archived/unfavourited entry ---
: > "$work/reqs.jsonl"
out="$("$script")"
printf '%s\n' "$out" | grep -qxF 'miniflux-star-sync: synced=2 unstarred=0 skipped=1 failed=0' \
    || fail "unexpected live summary: $out"

python3 - "$work/reqs.jsonl" "$MINIFLUX_STAR_STATE" <<'PY'
import json
import sys
from pathlib import Path

reqs = [json.loads(line) for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()]
expected = [
    (
        "POST",
        "/api/v1/bookmarks",
        {"type": "link", "url": "https://example.com/new", "favourited": True, "title": "New Star"},
    ),
    (
        "POST",
        "/api/v1/bookmarks",
        {
            "type": "link",
            "url": "https://example.com/existing",
            "favourited": True,
            "title": "Existing Archived Star",
        },
    ),
    ("PATCH", "/api/v1/bookmarks/bm_existing", {"favourited": True, "archived": False}),
]
got = [(r["method"], r["path"], r["body"]) for r in reqs]
assert got == expected, f"got={got}\nexp={expected}"

state = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
assert state == {"1": 10000000, "2": 10000000}, state
PY

# --- 3. Within-TTL re-run performs zero writes ---
: > "$work/reqs.jsonl"
out="$(MINIFLUX_NOW=11000000 "$script")"
printf '%s\n' "$out" | grep -qxF 'miniflux-star-sync: synced=0 unstarred=0 skipped=3 failed=0' \
    || fail "re-run within TTL was not idempotent: $out"
[ ! -s "$work/reqs.jsonl" ] || fail "within-TTL re-run made unexpected requests: $(cat "$work/reqs.jsonl")"

# --- 4. Manual unstar + 30-day TTL expiry dry-run, then live unstar + state prune ---
touch "$work/unstar_entry1.flag"
: > "$work/reqs.jsonl"
out="$(MINIFLUX_NOW=12600000 "$script" --dry-run)"
printf '%s\n' "$out" | grep -qxF 'miniflux-star-sync (dry-run): synced=0 unstarred=1 skipped=1 failed=0' \
    || fail "unexpected TTL dry-run summary: $out"
[ ! -s "$work/reqs.jsonl" ] || fail "TTL --dry-run sent requests: $(cat "$work/reqs.jsonl")"

: > "$work/reqs.jsonl"
out="$(MINIFLUX_NOW=12600000 "$script")"
printf '%s\n' "$out" | grep -qxF 'miniflux-star-sync: synced=0 unstarred=1 skipped=1 failed=0' \
    || fail "unexpected TTL live summary: $out"

python3 - "$work/reqs.jsonl" "$MINIFLUX_STAR_STATE" <<'PY'
import json
import sys
from pathlib import Path

reqs = [json.loads(line) for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()]
got = [(r["method"], r["path"], r["body"]) for r in reqs]
assert got == [("PUT", "/v1/entries/2/bookmark", {})], got

state = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
assert state == {}, state
PY

# --- 5. Pagination + partial failure persists succeeded page-2 ID and exits 1 ---
rm -f "$work/unstar_entry1.flag"
printf '{"1": 12600000, "2": 12600000}\n' > "$MINIFLUX_STAR_STATE"
touch "$work/paged.flag"
: > "$work/reqs.jsonl"
rc=0
out="$(MINIFLUX_NOW=12600000 "$script" 2> "$work/sync.err")" || rc=$?
[ "$rc" -eq 1 ] || fail "expected exit 1 on failed page-2 bookmark, got $rc"
printf '%s\n' "$out" | grep -qxF 'miniflux-star-sync: synced=1 unstarred=0 skipped=53 failed=1' \
    || fail "unexpected paged/failure summary: $out"
grep -q 'entry 998 failed' "$work/sync.err" || fail "missing error log for entry 998"

python3 - "$MINIFLUX_STAR_STATE" <<'PY'
import json
import sys
from pathlib import Path

state = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert state == {"1": 12600000, "2": 12600000, "999": 12600000}, state
PY

# --- 6. Read-state phase archives unarchived Karakeep bookmarks for read feed entries ---
rm -f "$work/paged.flag"
touch "$work/readstate.flag"

# Dry-run plans the archive without PATCHing.
: > "$work/reqs.jsonl"
out="$(MINIFLUX_NOW=13000000 "$script" --dry-run)"
grep -qF 'dry-run: archive bm_read <- https://article.example/read-one/' <<<"$out" \
    || fail "read-state dry-run did not plan the archive: $out"
grep -qxF 'miniflux-star-sync (dry-run): read-state archived=1 of 2 read entries' <<<"$out" \
    || fail "unexpected read-state dry-run summary: $out"
[ ! -s "$work/reqs.jsonl" ] || fail "read-state --dry-run sent writes: $(cat "$work/reqs.jsonl")"

# Live run archives bm_read (matched via trailing-slash normalisation) and nothing else.
: > "$work/reqs.jsonl"
out="$(MINIFLUX_NOW=13000000 "$script")"
grep -qxF 'miniflux-star-sync: synced=0 unstarred=0 skipped=3 failed=0' <<<"$out" \
    || fail "unexpected star summary in read-state run: $out"
grep -qxF 'miniflux-star-sync: read-state archived=1 of 2 read entries' <<<"$out" \
    || fail "unexpected read-state summary: $out"

python3 - "$work/reqs.jsonl" "$MINIFLUX_STAR_STATE" <<'PY'
import json
import sys
from pathlib import Path

reqs = [json.loads(line) for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()]
patches = [(r["path"], r["body"]) for r in reqs if r["method"] == "PATCH"]
assert ("/api/v1/bookmarks/bm_read", {"archived": True}) in patches, patches
assert all(path != "/api/v1/bookmarks/bm_done" for path, _ in patches), patches

state = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
assert state == {"1": 12600000, "2": 12600000}, state
PY

# Re-run is idempotent: the archived bookmark drops out of the unarchived lookup.
: > "$work/reqs.jsonl"
out="$(MINIFLUX_NOW=13000000 "$script")"
grep -qxF 'miniflux-star-sync: read-state archived=0 of 2 read entries' <<<"$out" \
    || fail "read-state re-run was not idempotent: $out"
! grep -q 'bm_read' "$work/reqs.jsonl" || fail "re-run re-archived bm_read"

echo "PASS: all miniflux-star-sync checks passed"
