#!/usr/bin/env bash
# Unit tests for miniflux-summarise:
#   - Eligibility filtering (already summarised, too short, too old)
#   - Gemini JSON parsing and HTML escaping of special characters
#   - PUT /v1/entries/{id} handling (201 Created) and --dry-run mode
#   - Missing GEMINI_API_KEY rejection
#
# Usage: scripts/test-miniflux-summarise.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/homelab/miniflux-summarise"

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
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

work = Path(sys.argv[1])
now = datetime.now(timezone.utc)
fresh = (now - timedelta(hours=2)).isoformat().replace("+00:00", "Z")
old = (now - timedelta(hours=72)).isoformat().replace("+00:00", "Z")
long_body = "<p>" + ("Detailed technical analysis of systems and kernels. " * 20) + "</p>"

ENTRIES = [
    {"id": 1, "title": "Eligible Entry", "published_at": fresh, "content": long_body},
    {
        "id": 2,
        "title": "Already Summarised",
        "published_at": fresh,
        "content": "<blockquote><p><strong>AI Summary</strong> &mdash; Existing</p></blockquote>" + long_body,
    },
    {"id": 3, "title": "Too Short", "published_at": fresh, "content": "<p>Short note.</p>"},
    {"id": 4, "title": "Too Old", "published_at": old, "content": long_body},
]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):  # noqa: A002
        return

    def _read_json(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode("utf-8")
        return json.loads(raw)

    def do_GET(self):
        if self.path.startswith("/v1/entries"):
            if self.headers.get("X-Auth-Token") != "test-mf-key":
                self.send_response(401)
                self.end_headers()
                return
            from urllib.parse import parse_qs, urlsplit
            qs = parse_qs(urlsplit(self.path).query)
            limit = int(qs.get("limit", ["50"])[0])
            offset = int(qs.get("offset", ["0"])[0])
            source = ENTRIES
            if (work / "paged.flag").exists():
                source = [
                    {"id": 100 + i, "title": f"Filler {i}", "published_at": fresh, "content": "<p>Short</p>"}
                    for i in range(52)
                ] + [
                    {"id": 999, "title": "Page 2 Entry", "published_at": fresh, "content": long_body},
                    {"id": 998, "title": "Fail Entry", "published_at": fresh, "content": long_body},
                ]
            page = source[offset : offset + limit]
            body = json.dumps({"total": len(source), "entries": page}).encode("utf-8")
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
            req_body = self._read_json()
            if (work / "retry_once.flag").exists() and not (work / "retry_once.seen").exists():
                (work / "retry_once.seen").write_text("1", encoding="utf-8")
                body = b'{"error":{"code":503,"status":"UNAVAILABLE"}}'
                self.send_response(503)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if (work / "always_503.flag").exists():
                body = b'{"error":{"code":503,"status":"UNAVAILABLE"}}'
                self.send_response(503)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if (work / "always_401.flag").exists():
                body = b'{"error":{"code":401,"status":"UNAUTHENTICATED"}}'
                self.send_response(401)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if "Fail Entry" in req_body["messages"][1]["content"]:
                fail_count = work / "fail.count"
                fail_count.write_text(
                    str((int(fail_count.read_text()) if fail_count.exists() else 0) + 1),
                    encoding="utf-8",
                )
                self.send_response(200)
                self.send_header("Content-Length", "999")
                self.end_headers()
                self.wfile.write(b"{")
                self.wfile.flush()
                self.close_connection = True
                return
            reply = json.dumps({
                "overview": "Overview with <script>alert(1)</script> & details.",
                "points": ["Point <b>one</b>", "Point two"],
            })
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
        if self.path.startswith("/v1/entries/"):
            if self.headers.get("X-Auth-Token") != "test-mf-key":
                self.send_response(401)
                self.end_headers()
                return
            entry_id = self.path.rsplit("/", 1)[-1]
            payload = self._read_json()
            with (work / "puts.jsonl").open("a", encoding="utf-8") as fh:
                fh.write(json.dumps({"id": entry_id, "payload": payload}) + "\n")
            self.send_response(201)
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

# --- 1. --dry-run summarises without writing PUTs ---
: > "$work/puts.jsonl"
out="$(MINIFLUX_AI_ENV="$work/ai.env" "$script" --dry-run)"
grep -qx 'miniflux-summarise: summarised=1 skipped=3 failed=0' <<< "$out" \
    || fail "unexpected dry-run summary: $out"
[ ! -s "$work/puts.jsonl" ] || fail "--dry-run sent PUT requests"

# --- 2. Live run prepends escaped AI summary on eligible entry ---
out="$(MINIFLUX_AI_ENV="$work/ai.env" "$script")"
grep -qx 'miniflux-summarise: summarised=1 skipped=3 failed=0' <<< "$out" \
    || fail "unexpected live summary: $out"
[ "$(wc -l < "$work/puts.jsonl" | tr -d ' ')" = "1" ] \
    || fail "expected exactly 1 PUT request: $(cat "$work/puts.jsonl")"
python3 - "$work/puts.jsonl" <<'PY'
import json
import sys
from pathlib import Path

rec = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()[0])
assert rec["id"] == "1", rec
content = rec["payload"]["content"]
assert content.startswith("<blockquote><p><strong>AI Summary</strong> &mdash; "), content
assert "&lt;script&gt;alert(1)&lt;/script&gt; &amp; details." in content, content
assert "<script>" not in content, content
assert "&lt;b&gt;one&lt;/b&gt;" in content, content
assert "Detailed technical analysis of systems and kernels." in content, content
PY

# --- 3. Reuses defaults.env URL/model with standalone GEMINI_API_KEY (no karakeep.env) ---
cat > "$work/ai-standalone.env" <<EOF
MINIFLUX_API_KEY=test-mf-key
GEMINI_API_KEY=test-gemini-key
MINIFLUX_URL=http://127.0.0.1:${port}
EOF
cat > "$work/karakeep-defaults.env" <<EOF
OPENAI_BASE_URL=http://127.0.0.1:${port}/v1beta/openai
INFERENCE_TEXT_MODEL=gemini-3.5-flash-lite
EOF
out="$(
    MINIFLUX_AI_ENV="$work/ai-standalone.env" \
    KARAKEEP_DEFAULTS_ENV="$work/karakeep-defaults.env" \
    "$script" --dry-run
)"
grep -qx 'miniflux-summarise: summarised=1 skipped=3 failed=0' <<< "$out" \
    || fail "unexpected defaults-reuse summary: $out"

# --- 4. Missing GEMINI_API_KEY fails cleanly ---
printf 'MINIFLUX_API_KEY=test-mf-key\n' > "$work/bad.env"
if MINIFLUX_AI_ENV="$work/bad.env" KARAKEEP_DEFAULTS_ENV="$work/missing-defaults.env" "$script" 2>/dev/null; then
    fail "accepted missing GEMINI_API_KEY"
fi

# --- 5. Paginates beyond 50 unread entries and survives a connection drop on one entry ---
touch "$work/paged.flag"
: > "$work/puts.jsonl"
out="$(MINIFLUX_AI_ENV="$work/ai.env" "$script" 2> "$work/sum.err")"
grep -qx 'miniflux-summarise: summarised=1 skipped=52 failed=1' <<< "$out" \
    || fail "unexpected paginated/error-resilience summary: $out"
grep -q '"id": "999"' "$work/puts.jsonl" || fail "page 2 entry 999 was not summarised"
grep -q 'entry 998 failed' "$work/sum.err" || fail "missing failure log for dropped connection on 998"

rm -f "$work/paged.flag"

# --- 6. Transient HTTP 503 succeeds on retry ---
touch "$work/retry_once.flag"
out="$(MINIFLUX_AI_ENV="$work/ai.env" "$script" --dry-run)"
grep -qx 'miniflux-summarise: summarised=1 skipped=3 failed=0' <<< "$out" \
    || fail "unexpected retry-once summary: $out"
[ -f "$work/retry_once.seen" ] || fail "mock server did not receive initial 503 attempt"
rm -f "$work/retry_once.flag" "$work/retry_once.seen"

# --- 7. Persistent HTTP 503 defers cleanly without failing unit ---
touch "$work/always_503.flag"
out="$(MINIFLUX_AI_ENV="$work/ai.env" "$script" --dry-run 2> "$work/503.err")"
grep -qx 'miniflux-summarise: summarised=0 skipped=3 failed=0 deferred=1' <<< "$out" \
    || fail "unexpected persistent-503 summary: $out"
grep -q 'deferred (transient)' "$work/503.err" || fail "missing transient deferral log"
rm -f "$work/always_503.flag"

# --- 8. Non-transient HTTP 401 still exits 1 ---
touch "$work/always_401.flag"
rc=0
out="$(MINIFLUX_AI_ENV="$work/ai.env" "$script" --dry-run 2> "$work/401.err")" || rc=$?
[ "$rc" -eq 1 ] || fail "expected exit 1 on HTTP 401, got $rc"
grep -qx 'miniflux-summarise: summarised=0 skipped=3 failed=1' <<< "$out" \
    || fail "unexpected 401 summary: $out"
grep -q 'HTTP 401' "$work/401.err" || fail "missing HTTP 401 log"
rm -f "$work/always_401.flag"

# --- 9. Retry budget: two attempts per entry, then skipped as exhausted until age-out ---
rm -f "$work/paged.flag" "$work/fail.count"
touch "$work/paged.flag"

: > "$work/puts.jsonl"
out="$(MINIFLUX_AI_ENV="$work/ai.env" MINIFLUX_SUMMARY_STATE="$work/state/retries.json" "$script" 2> "$work/r1.err")"
grep -qx 'miniflux-summarise: summarised=1 skipped=52 failed=1' <<<"$out" \
    || fail "unexpected first-attempt summary: $out"
grep -q 'entry 998 failed' "$work/r1.err" || fail "missing failure log on first attempt"
! grep -q 'exhausted retry budget' "$work/r1.err" || fail "budget exhausted too early"

python3 - "$work/state/retries.json" "$work/fail.count" <<'PY'
import json
import sys
from pathlib import Path

state = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert set(state) == {"998"} and state["998"]["n"] == 1, state
assert Path(sys.argv[2]).read_text(encoding="utf-8") == "1"
PY

out="$(MINIFLUX_AI_ENV="$work/ai.env" MINIFLUX_SUMMARY_STATE="$work/state/retries.json" "$script" 2> "$work/r2.err")"
grep -qx 'miniflux-summarise: summarised=1 skipped=52 failed=1' <<<"$out" \
    || fail "unexpected retry summary: $out"
grep -q 'entry 998 exhausted retry budget (2 attempts)' "$work/r2.err" \
    || fail "missing exhaustion log on retry"

: > "$work/puts.jsonl"
out="$(MINIFLUX_AI_ENV="$work/ai.env" MINIFLUX_SUMMARY_STATE="$work/state/retries.json" "$script" 2> "$work/r3.err")"
grep -qx 'miniflux-summarise: summarised=1 skipped=53 failed=0' <<<"$out" \
    || fail "unexpected exhausted-skip summary: $out"
grep -qx 'miniflux-summarise: exhausted=1' <<<"$out" || fail "missing exhausted counter line"

python3 - "$work/state/retries.json" "$work/fail.count" "$work/puts.jsonl" <<'PY'
import json
import sys
from pathlib import Path

state = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert set(state) == {"998"} and state["998"]["n"] == 2, state
# The exhausted entry must not have reached Gemini a third time.
assert Path(sys.argv[2]).read_text(encoding="utf-8") == "2"
puts = [json.loads(line) for line in Path(sys.argv[3]).read_text(encoding="utf-8").splitlines()]
assert [p["id"] for p in puts] == ["999"], puts
PY

rm -f "$work/paged.flag"

echo "PASS: all miniflux-summarise checks passed"
