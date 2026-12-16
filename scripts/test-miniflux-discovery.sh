#!/usr/bin/env bash
# Unit tests for miniflux-discovery:
#   - --dry-run writes no output Atom XML, no state files, and triggers no Miniflux refresh
#   - Live run parses Atom + RSS 2.0 feeds, deduplicates URLs, sends interests + the
#     tech cap + paginated Karakeep library to Gemini, writes Atom XML, and calls
#     PUT /v1/feeds/{id}/refresh
#   - Re-run skips previously picked URLs via seen-urls.json while preserving rolling feed entries
#   - Transient Gemini 503 defers cleanly (exit 0) without clobbering existing Atom XML
#   - A cut-off or malformed Gemini reply is retried (3 attempts); the run fails only after
#     the last one, naming the finish reason, and leaves the Atom XML alone
#
# Usage: scripts/test-miniflux-discovery.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/homelab/miniflux-discovery"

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

ATOM_FEED = """<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>Small Web</title>
  <entry>
    <title>Homelab Storage &amp; ZFS Deep Dive</title>
    <link rel="alternate" href="https://blog.example/zfs"/>
    <summary>&lt;p&gt;Benchmarking NVMe mirrors.&lt;/p&gt;</summary>
  </entry>
  <entry>
    <title>Roman Frontier Logistics</title>
    <link rel="alternate" href="https://history.example/rome"/>
    <summary>Supply lines in antiquity.</summary>
  </entry>
  <entry>
    <title>Random Cat Photo</title>
    <link rel="alternate" href="https://cats.example/pic"/>
    <summary>Cute cat.</summary>
  </entry>
  <entry>
    <title>Seoul Neighborhood Cafes</title>
    <link rel="alternate" href="https://seoul.example/cafes"/>
    <summary>Living in Korea notes.</summary>
  </entry>
</feed>
"""

RSS_FEED = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0">
  <channel>
    <title>Extra</title>
    <item>
      <title>Longevity &amp; VO2max</title>
      <link>https://fit.example/vo2</link>
      <description>Zone 2 training data.</description>
    </item>
    <item>
      <title>Duplicate ZFS Entry</title>
      <link>https://blog.example/zfs</link>
      <description>Should be deduplicated.</description>
    </item>
  </channel>
</rss>
"""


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
        path = parsed.path
        if path == "/smallweb.xml":
            body = ATOM_FEED.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/atom+xml")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/extra.rss":
            body = RSS_FEED.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/rss+xml")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/api/v1/bookmarks":
            if self.headers.get("Authorization") != "Bearer test-kk-token":
                self.send_response(401)
                self.end_headers()
                return
            qs = parse_qs(parsed.query)
            assert qs.get("archived") == ["false"], qs
            if qs.get("cursor") == ["page2"]:
                resp = {
                    "bookmarks": [
                        {
                            "content": {"title": "Bronze Age Trade"},
                            "favourited": False,
                            "tags": [{"name": "History"}],
                        },
                    ],
                    "nextCursor": None,
                }
            else:
                resp = {
                    "bookmarks": [
                        {
                            "title": "WireGuard Mesh Notes",
                            "favourited": True,
                            "tags": [{"name": "Infra"}],
                        },
                    ],
                    "nextCursor": "page2",
                }
            body = json.dumps(resp).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/v1/feeds":
            if self.headers.get("X-Auth-Token") != "test-mf-key":
                self.send_response(401)
                self.end_headers()
                return
            body = json.dumps(
                [
                    {
                        "id": 42,
                        "title": "Homelab Small Web Discovery",
                        "feed_url": "https://read.shiva.co/discovery/smallweb.xml",
                        "category": {"title": "Discovery"},
                    },
                    {
                        "id": 43,
                        "title": "Karakeep Unlisted",
                        "feed_url": "https://keep.shiva.co/api/v1/rss/lists/abc?token=x",
                        "category": {"title": "Read Later"},
                    },
                    {
                        "id": 44,
                        "title": "Stronger by Science",
                        "feed_url": "https://www.strongerbyscience.com/feed/",
                        "category": {"title": "Deep Reads"},
                    },
                ]
            ).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        if self.path == "/v1beta/openai/chat/completions":
            if self.headers.get("Authorization") != "Bearer test-gemini-key":
                self.send_response(401)
                self.end_headers()
                return
            if (work / "always_503.flag").exists():
                body = b'{"error":{"code":503,"status":"UNAVAILABLE"}}'
                self.send_response(503)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            req = self._read_json()
            prompt = req["messages"][1]["content"]
            assert "★ WireGuard Mesh Notes [Infra]" in prompt, prompt
            assert "Bronze Age Trade [History]" in prompt, prompt
            assert "Stronger by Science (Deep Reads)" in prompt, prompt
            assert "Homelab Small Web Discovery" not in prompt, prompt
            assert "Karakeep Unlisted" not in prompt, prompt
            assert "Indian politics" in prompt, prompt
            assert "At most 4 of the picks" in prompt, prompt
            self._record("POST", self.path, {"prompt": prompt})

            # Unusable replies on demand: bad_replies holds how many are left, bad_mode says how
            # they fail ("length": cut off with finish_reason=length; "badjson": stops mid-JSON).
            bad = work / "bad_replies"
            if bad.exists() and int(bad.read_text() or "0") > 0:
                bad.write_text(str(int(bad.read_text()) - 1))
                if (work / "bad_mode").read_text().strip() == "length":
                    reply, finish = '{"picks": [{"id": 1, "reason": "Fits', "length"
                else:
                    reply, finish = '{"picks": [{"id": 1, "reason": "Fits"}', "stop"
                body = json.dumps(
                    {"choices": [{"finish_reason": finish, "message": {"content": reply}}]}
                ).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            def pick(marker):
                for line in prompt.splitlines():
                    if marker in line:
                        return int(line.split("]")[0][1:])
                raise AssertionError(f"marker {marker!r} missing from prompt: {prompt}")

            if "[5]" in prompt:
                picks = [
                    {"id": pick("blog.example"), "reason": "Matches homelabbing & ZFS <infra>."},
                    {"id": pick("fit.example"), "reason": "Matches longevity & VO2max."},
                ]
            elif "seoul.example" in prompt:
                picks = [{"id": pick("seoul.example"), "reason": "Matches living in Korea."}]
            else:
                picks = [{"id": 1, "reason": "Fits interests."}]
            reply = json.dumps({"picks": picks})
            body = json.dumps({"choices": [{"message": {"content": reply}}]}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()

    def do_PUT(self):
        if self.path == "/v1/feeds/42/refresh":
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
GEMINI_API_KEY=test-gemini-key
MINIFLUX_URL=http://127.0.0.1:${port}
GEMINI_BASE_URL=http://127.0.0.1:${port}/v1beta/openai
EOF
cat > "$work/discovery.env" <<EOF
DISCOVERY_FEEDS=http://127.0.0.1:${port}/smallweb.xml,http://127.0.0.1:${port}/extra.rss
DISCOVERY_MAX_ITEMS=2
EOF
printf 'test-kk-token\n' > "$work/kk.token"

export MINIFLUX_AI_ENV="$work/ai.env"
export DISCOVERY_ENV_FILE="$work/discovery.env"
export KARAKEEP_DEFAULTS_ENV="$work/missing-defaults.env"
export KARAKEEP_TOKEN_FILE="$work/kk.token"
export KARAKEEP_API_URL="http://127.0.0.1:${port}/api/v1"
export DISCOVERY_OUTPUT="$work/out/smallweb.xml"
export DISCOVERY_STATE_DIR="$work/state"
export DISCOVERY_NOW="10000000"
# No pause between Gemini retries: the tests below force several.
export DISCOVERY_GEMINI_RETRY_DELAY="0"

# --- 1. --dry-run sends no refresh and creates no output or state files ---
: > "$work/reqs.jsonl"
out="$("$script" --dry-run)"
printf '%s\n' "$out" | grep -qxF 'miniflux-discovery (dry-run): candidates=5 picked=2 kept=2' \
    || fail "unexpected dry-run summary: $out"
[ ! -e "$DISCOVERY_OUTPUT" ] || fail "--dry-run created Atom output"
[ ! -e "$DISCOVERY_STATE_DIR/seen-urls.json" ] || fail "--dry-run created seen-urls.json"
! grep -q '"PUT"' "$work/reqs.jsonl" || fail "--dry-run refreshed Miniflux"

# --- 2. Live run writes valid Atom XML, state files, and triggers refresh ---
: > "$work/reqs.jsonl"
out="$("$script")"
printf '%s\n' "$out" | grep -qxF 'miniflux-discovery: candidates=5 picked=2 kept=2' \
    || fail "unexpected live summary: $out"

python3 - "$DISCOVERY_OUTPUT" "$work/reqs.jsonl" <<'PY'
import json
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

root = ET.fromstring(Path(sys.argv[1]).read_text(encoding="utf-8"))
ns = {"a": "http://www.w3.org/2005/Atom"}
entries = root.findall("a:entry", ns)
assert len(entries) == 2, len(entries)
urls = [e.findtext("a:id", "", ns) for e in entries]
assert urls == ["https://blog.example/zfs", "https://fit.example/vo2"], urls
content0 = entries[0].findtext("a:content", "", ns)
assert "<strong>Discovery Pick</strong>" in content0, content0
assert "&lt;infra&gt;" in content0, content0

reqs = [json.loads(line) for line in Path(sys.argv[2]).read_text(encoding="utf-8").splitlines()]
assert any(r["method"] == "PUT" and r["path"] == "/v1/feeds/42/refresh" for r in reqs), reqs
prompts = [r["body"]["prompt"] for r in reqs if r["method"] == "POST"]
assert prompts, "no Gemini prompt recorded"
candidate_lines = [line for line in prompts[0].splitlines() if line.startswith("[")]
# Round-robin: the second feed's item is interleaved as candidate 2, not appended last.
assert "blog.example" in candidate_lines[0], candidate_lines
assert "fit.example" in candidate_lines[1], candidate_lines
PY

# --- 3. Immediate re-run skips previously seen URLs and appends new pick ---
: > "$work/reqs.jsonl"
out="$(DISCOVERY_NOW=10003600 "$script")"
printf '%s\n' "$out" | grep -qxF 'miniflux-discovery: candidates=3 picked=1 kept=3' \
    || fail "unexpected second-run summary: $out"
grep -q 'https://seoul.example/cafes' "$DISCOVERY_OUTPUT" || fail "missing 3rd entry in rolling Atom"

# --- 4. Transient Gemini 503 exits 0 cleanly without overwriting Atom XML ---
touch "$work/always_503.flag"
before_xml="$(cat "$DISCOVERY_OUTPUT")"
out="$(DISCOVERY_NOW=10007200 "$script" 2> "$work/503.err")"
printf '%s\n' "$out" | grep -qxF '' || true
grep -q 'deferred (transient Gemini error)' "$work/503.err" || fail "missing deferred warning on 503"
[ "$(cat "$DISCOVERY_OUTPUT")" = "$before_xml" ] || fail "503 run altered existing Atom XML"
rm -f "$work/always_503.flag"

# --- 5. Unpicked candidates accrue one strike per presentation and drop out after 3 ---
python3 - "$work/state/attempts.json" <<'PY'
import json
import sys
from pathlib import Path

attempts = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
# Picked URLs (zfs, vo2, seoul) were removed; rome and cats were presented twice.
assert attempts == {
    "https://history.example/rome": {"n": 2, "ts": 10003600},
    "https://cats.example/pic": {"n": 2, "ts": 10003600},
}, attempts
PY

python3 - "$work/state/attempts.json" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
attempts = json.loads(path.read_text(encoding="utf-8"))
attempts["https://cats.example/pic"]["n"] = 3
path.write_text(json.dumps(attempts, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY

: > "$work/reqs.jsonl"
out="$(DISCOVERY_NOW=10010800 "$script")"
printf '%s\n' "$out" | grep -qxF 'miniflux-discovery: candidates=1 picked=1 kept=4' \
    || fail "unexpected third-strike summary: $out"

python3 - "$work/state/attempts.json" "$work/reqs.jsonl" <<'PY'
import json
import sys
from pathlib import Path

attempts = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert attempts == {"https://cats.example/pic": {"n": 3, "ts": 10003600}}, attempts
reqs = [json.loads(line) for line in Path(sys.argv[2]).read_text(encoding="utf-8").splitlines()]
prompt = next(r["body"]["prompt"] for r in reqs if r["method"] == "POST")
assert "history.example" in prompt, prompt
assert "cats.example" not in prompt, prompt
PY
grep -q 'history.example/rome' "$DISCOVERY_OUTPUT" || fail "rome missing from Atom after third-strike run"

# --- 6. Candidate cap is shared round-robin, so a large first feed cannot starve the rest ---
rm -rf "$work/state"
printf 'DISCOVERY_FEEDS=http://127.0.0.1:%s/smallweb.xml,http://127.0.0.1:%s/extra.rss\nDISCOVERY_MAX_ITEMS=2\nDISCOVERY_MAX_CANDIDATES=3\n' "$port" "$port" \
    > "$work/discovery.env"
: > "$work/reqs.jsonl"
out="$(DISCOVERY_NOW=10020000 "$script")"
printf '%s\n' "$out" | grep -qxF 'miniflux-discovery: candidates=3 picked=1 kept=1' \
    || fail "unexpected starved-cap summary: $out"

python3 - "$work/reqs.jsonl" <<'PY'
import json
import sys
from pathlib import Path

reqs = [json.loads(line) for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()]
prompt = next(r["body"]["prompt"] for r in reqs if r["method"] == "POST")
assert "fit.example" in prompt, prompt
assert "cats.example" not in prompt, prompt
PY

# --- 7. A cut-off or malformed Gemini reply is retried, and only fails after 3 attempts ---
posts() { grep -c '"method": "POST"' "$work/reqs.jsonl" || true; }

# 7a. One reply cut off at max_tokens (finish_reason=length), then a good one: the run succeeds.
printf '1' > "$work/bad_replies"; printf 'length' > "$work/bad_mode"
: > "$work/reqs.jsonl"
DISCOVERY_NOW=10030000 "$script" > "$work/7a.out" 2> "$work/7a.err" || fail "run did not recover from one cut-off reply: $(cat "$work/7a.err")"
grep -q 'unusable Gemini reply, retrying (1/3)' "$work/7a.err" || fail "7a: missing retry message: $(cat "$work/7a.err")"
grep -q 'cut off at max_tokens=4096' "$work/7a.err" || fail "7a: missing cut-off reason: $(cat "$work/7a.err")"
[ "$(posts)" = 2 ] || fail "7a: expected 2 Gemini calls, saw $(posts)"
grep -qE 'picked=[1-9]' "$work/7a.out" || fail "7a: recovered run picked nothing: $(cat "$work/7a.out")"

# 7b. Two malformed replies (valid JSON never closes), then a good one: still succeeds.
printf '2' > "$work/bad_replies"; printf 'badjson' > "$work/bad_mode"
: > "$work/reqs.jsonl"
DISCOVERY_NOW=10040000 "$script" > "$work/7b.out" 2> "$work/7b.err" || fail "run did not recover from two malformed replies: $(cat "$work/7b.err")"
grep -q 'retrying (1/3)' "$work/7b.err" || fail "7b: missing first retry message: $(cat "$work/7b.err")"
grep -q 'retrying (2/3)' "$work/7b.err" || fail "7b: missing second retry message: $(cat "$work/7b.err")"
[ "$(posts)" = 3 ] || fail "7b: expected 3 Gemini calls, saw $(posts)"

# 7c. Three bad replies in a row fail the run, name the finish reason, and leave the Atom alone.
printf '3' > "$work/bad_replies"
: > "$work/reqs.jsonl"
before_xml="$(cat "$DISCOVERY_OUTPUT")"
if DISCOVERY_NOW=10050000 "$script" > "$work/7c.out" 2> "$work/7c.err"; then
    fail "7c: run succeeded with three malformed replies"
fi
grep -q 'Gemini ranking failed' "$work/7c.err" || fail "7c: missing failure message: $(cat "$work/7c.err")"
grep -q 'finish_reason=stop' "$work/7c.err" || fail "7c: failure does not name the finish reason: $(cat "$work/7c.err")"
grep -q 'gave up after 3 attempts' "$work/7c.err" || fail "7c: missing give-up message: $(cat "$work/7c.err")"
[ "$(posts)" = 3 ] || fail "7c: expected 3 Gemini calls, saw $(posts)"
[ "$(cat "$DISCOVERY_OUTPUT")" = "$before_xml" ] || fail "7c: failed run altered existing Atom XML"
rm -f "$work/bad_replies" "$work/bad_mode"

# --- 8. With DISCOVERY_MAX_ITEMS unset, Gemini is asked for the documented 12 ---
printf 'DISCOVERY_FEEDS=http://127.0.0.1:%s/smallweb.xml,http://127.0.0.1:%s/extra.rss\n' "$port" "$port" \
    > "$work/discovery.env"
rm -rf "$work/state"
: > "$work/reqs.jsonl"
DISCOVERY_NOW=10060000 "$script" --dry-run > /dev/null 2> "$work/8.err" || fail "8: dry-run failed: $(cat "$work/8.err")"
grep -q 'Select up to 12 of the strongest' "$work/reqs.jsonl" || fail "8: default item cap is not 12"

echo "PASS: all miniflux-discovery checks passed"
