#!/usr/bin/env bash
# Unit tests for karakeep-organise:
#   - dry-run performs zero SQLite rule writes and zero mutating Karakeep API calls
#   - seeds Rule Engine rules (addedToList -> addTag) with rule.tagId NULL, excluding "Other Bookmarks"
#   - backfills missing tags on items already in matched nested lists without calling Gemini
#   - deduplicates items in both parent "Bookmarks" and a child list without calling Gemini
#   - skips "Read Later"-only, "Other Bookmarks"-only, unsettled (<60s), recent pending-crawl,
#     and other users' items
#   - archives settled unlisted items with no tag and no Gemini call
#   - classifies settled items in parent "Bookmarks" via Gemini strict enum, attaches tag, adds
#     to nested list, and removes parent "Bookmarks"
#   - idempotent on re-run (no duplicate rules)
#
# Usage: scripts/test-karakeep-organise.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/homelab/karakeep-organise"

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

printf 'super-secret-karakeep-token\n' > "$work/token"
cat > "$work/karakeep.env" <<'EOF'
NEXTAUTH_SECRET=test-nextauth-secret
MEILI_MASTER_KEY=test-meili-master-key-1234
OPENAI_API_KEY=AQ.test-gemini-key
INFERENCE_TEXT_MODEL=gemini-3.5-flash-lite
EOF

db="$work/db.db"
sqlite3 "$db" <<'SQL'
CREATE TABLE user (
  id TEXT PRIMARY KEY NOT NULL,
  name TEXT NOT NULL,
  email TEXT NOT NULL UNIQUE
);
CREATE TABLE bookmarkLists (
  id TEXT PRIMARY KEY NOT NULL,
  name TEXT NOT NULL,
  icon TEXT NOT NULL,
  createdAt INTEGER NOT NULL,
  userId TEXT NOT NULL,
  parentId TEXT,
  type TEXT NOT NULL DEFAULT 'manual',
  query TEXT,
  description TEXT,
  rssToken TEXT,
  public INTEGER DEFAULT 0 NOT NULL
);
CREATE UNIQUE INDEX bookmarkLists_userId_id_idx ON bookmarkLists (userId, id);
CREATE TABLE bookmarkTags (
  id TEXT PRIMARY KEY NOT NULL,
  name TEXT NOT NULL,
  createdAt INTEGER NOT NULL,
  userId TEXT NOT NULL,
  normalizedName TEXT,
  UNIQUE(userId, name)
);
CREATE UNIQUE INDEX bookmarkTags_userId_id_idx ON bookmarkTags (userId, id);
CREATE TABLE bookmarks (
  id TEXT PRIMARY KEY NOT NULL,
  createdAt INTEGER NOT NULL,
  archived INTEGER DEFAULT 0 NOT NULL,
  favourited INTEGER DEFAULT 0 NOT NULL,
  userId TEXT NOT NULL,
  title TEXT,
  note TEXT,
  summary TEXT,
  type TEXT NOT NULL DEFAULT 'text'
);
CREATE TABLE bookmarkLinks (
  id TEXT PRIMARY KEY NOT NULL,
  url TEXT NOT NULL,
  title TEXT,
  description TEXT,
  htmlContent TEXT,
  crawlStatus TEXT DEFAULT 'pending',
  publisher TEXT,
  author TEXT
);
CREATE TABLE bookmarkTexts (
  id TEXT PRIMARY KEY NOT NULL,
  text TEXT,
  sourceUrl TEXT
);
CREATE TABLE bookmarkAssets (
  id TEXT PRIMARY KEY NOT NULL,
  assetType TEXT NOT NULL,
  assetId TEXT NOT NULL,
  content TEXT,
  metadata TEXT,
  fileName TEXT,
  sourceUrl TEXT
);
CREATE TABLE bookmarksInLists (
  bookmarkId TEXT NOT NULL,
  listId TEXT NOT NULL,
  addedAt INTEGER,
  PRIMARY KEY (bookmarkId, listId)
);
CREATE TABLE tagsOnBookmarks (
  bookmarkId TEXT NOT NULL,
  tagId TEXT NOT NULL,
  attachedAt TEXT,
  attachedBy TEXT,
  PRIMARY KEY (bookmarkId, tagId)
);
CREATE TABLE ruleEngineRules (
  id TEXT PRIMARY KEY NOT NULL,
  enabled INTEGER DEFAULT 1 NOT NULL,
  name TEXT NOT NULL,
  description TEXT,
  event TEXT NOT NULL,
  condition TEXT NOT NULL,
  userId TEXT NOT NULL,
  tagId TEXT,
  FOREIGN KEY (userId) REFERENCES user(id) ON DELETE CASCADE,
  FOREIGN KEY (userId, tagId) REFERENCES bookmarkTags(userId, id) ON DELETE CASCADE
);
CREATE TABLE ruleEngineActions (
  id TEXT PRIMARY KEY NOT NULL,
  userId TEXT NOT NULL,
  ruleId TEXT NOT NULL,
  action TEXT NOT NULL,
  listId TEXT,
  tagId TEXT,
  FOREIGN KEY (userId) REFERENCES user(id) ON DELETE CASCADE,
  FOREIGN KEY (ruleId) REFERENCES ruleEngineRules(id) ON DELETE CASCADE,
  FOREIGN KEY (userId, tagId) REFERENCES bookmarkTags(userId, id) ON DELETE CASCADE,
  FOREIGN KEY (userId, listId) REFERENCES bookmarkLists(userId, id) ON DELETE CASCADE
);

INSERT INTO user (id, name, email) VALUES ('u1', 'Test User', 'u1@example.com');
INSERT INTO user (id, name, email) VALUES ('u2', 'Other User', 'u2@example.com');

INSERT INTO bookmarkLists (id, name, icon, createdAt, userId, parentId, type) VALUES
  ('lst_root', 'Bookmarks', '📁', 1000, 'u1', NULL, 'manual'),
  ('lst_rl', 'Read Later', '🔖', 1000, 'u1', NULL, 'manual'),
  ('lst_infra', 'Infra', '🖥', 1000, 'u1', 'lst_root', 'manual'),
  ('lst_shop', 'Shopping', '🛒', 1000, 'u1', 'lst_root', 'manual'),
  ('lst_tech', 'Tech', '💻', 1000, 'u1', 'lst_root', 'manual'),
  ('lst_other', 'Other Bookmarks', '📦', 1000, 'u1', 'lst_root', 'manual'),
  ('lst_u2', 'Bookmarks', '📁', 1000, 'u2', NULL, 'manual');

INSERT INTO bookmarkTags (id, name, createdAt, userId, normalizedName) VALUES
  ('tag_infra', 'Infra', 1000, 'u1', 'infra'),
  ('tag_shop', 'Shopping', 1000, 'u1', 'shopping'),
  ('tag_tech', 'Tech', 1000, 'u1', 'tech');

-- Pre-seed an actionless leftover rule for lst_infra to confirm repair cleans it up cleanly.
INSERT INTO ruleEngineRules (id, enabled, name, description, event, condition, userId, tagId) VALUES
  ('hl_lt_lst_infra', 1, 'Stale rule', NULL, '{"type":"addedToList","listIds":["lst_infra"]}', '{"type":"alwaysTrue"}', 'u1', NULL);

-- NOW = 10000000
INSERT INTO bookmarks (id, createdAt, userId, title, type) VALUES
  ('bm_unlisted_link', 9990000, 'u1', 'Kubernetes Docs', 'link'),
  ('bm_parent_link', 9990000, 'u1', 'Kubernetes Guide', 'link'),
  ('bm_parent_text', 9990000, 'u1', 'Rust notes', 'text'),
  ('bm_nested_untagged', 9990000, 'u1', 'Mechanical keyboard', 'link'),
  ('bm_dup_parent_nested', 9990000, 'u1', 'Linux kernel post', 'link'),
  ('bm_dup_parent_other', 9990000, 'u1', 'Misc page', 'link'),
  ('bm_rl_only', 9990000, 'u1', 'Weekend read', 'link'),
  ('bm_other_only', 9990000, 'u1', 'Misc archive', 'link'),
  ('bm_fresh', 9999980, 'u1', 'Too fresh', 'link'),
  ('bm_pending_crawl', 9999000, 'u1', 'Still crawling', 'link'),
  ('bm_other_user', 9990000, 'u2', 'Other user bookmark', 'text');

INSERT INTO bookmarks (id, createdAt, archived, favourited, userId, title, type) VALUES
  ('bm_archived_unlisted', 9990000, 1, 0, 'u1', 'Archived unlisted item', 'link'),
  ('bm_fav_unlisted', 9990000, 0, 1, 'u1', 'Favourited unlisted item', 'link');

INSERT INTO bookmarkLinks (id, url, title, description, htmlContent, crawlStatus) VALUES
  ('bm_unlisted_link', 'https://kubernetes.io/docs/', 'Kubernetes Docs', 'Cluster orchestration', NULL, 'success'),
  ('bm_parent_link', 'https://kubernetes.io/docs/concepts/', 'Kubernetes Guide', 'Cluster orchestration', NULL, 'success'),
  ('bm_nested_untagged', 'https://example.com/kbd', 'Mechanical keyboard', NULL, NULL, 'success'),
  ('bm_dup_parent_nested', 'https://example.com/linux', 'Linux kernel post', NULL, NULL, 'success'),
  ('bm_dup_parent_other', 'https://example.com/misc', 'Misc page', NULL, NULL, 'success'),
  ('bm_rl_only', 'https://example.com/read', 'Weekend read', NULL, NULL, 'success'),
  ('bm_other_only', 'https://example.com/other', 'Misc archive', NULL, NULL, 'success'),
  ('bm_fresh', 'https://example.com/fresh', 'Too fresh', NULL, NULL, 'success'),
  ('bm_pending_crawl', 'https://example.com/pending', 'Still crawling', NULL, NULL, 'pending'),
  ('bm_archived_unlisted', 'https://example.com/archived', 'Archived unlisted item', NULL, NULL, 'success'),
  ('bm_fav_unlisted', 'https://example.com/fav', 'Favourited unlisted item', NULL, NULL, 'success');

INSERT INTO bookmarkTexts (id, text, sourceUrl) VALUES
  ('bm_parent_text', 'Ownership and lifetimes in Rust programming.', NULL),
  ('bm_other_user', 'Ignore me', NULL);

INSERT INTO bookmarksInLists (bookmarkId, listId, addedAt) VALUES
  ('bm_parent_link', 'lst_root', 9990000),
  ('bm_parent_text', 'lst_root', 9990000),
  ('bm_pending_crawl', 'lst_root', 9999000),
  ('bm_nested_untagged', 'lst_shop', 9990000),
  ('bm_dup_parent_nested', 'lst_root', 9990000),
  ('bm_dup_parent_nested', 'lst_tech', 9990000),
  ('bm_dup_parent_other', 'lst_root', 9990000),
  ('bm_dup_parent_other', 'lst_other', 9990000),
  ('bm_rl_only', 'lst_rl', 9990000),
  ('bm_other_only', 'lst_other', 9990000);

INSERT INTO tagsOnBookmarks (bookmarkId, tagId, attachedBy) VALUES
  ('bm_dup_parent_nested', 'tag_tech', 'human');
SQL

req_log="$work/http_requests.log"
port_file="$work/port"

python3 - "$work" "$req_log" "$port_file" <<'PYEOF' &
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import urlsplit

work = Path(sys.argv[1])
req_log = Path(sys.argv[2])
port_file = Path(sys.argv[3])


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def _read_body(self):
        length = int(self.headers.get("Content-Length", "0"))
        return self.rfile.read(length).decode("utf-8") if length else ""

    def _record(self, method, path, body):
        with req_log.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps({"method": method, "path": path, "body": body}) + "\n")

    def do_GET(self):
        path = urlsplit(self.path).path
        self._record("GET", path, "")
        if path == "/api/v1/users/me":
            if self.headers.get("Authorization") != "Bearer super-secret-karakeep-token":
                self.send_response(401)
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"id":"u1"}')
            return
        if path.startswith("/api/v1/bookmarks/") and path.endswith("/content"):
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps({"content": "Article text for classification"}).encode())
            return
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        path = urlsplit(self.path).path
        body = self._read_body()
        self._record("POST", path, body)
        if path == "/v1beta/models/gemini-3.5-flash-lite:generateContent":
            if self.headers.get("x-goog-api-key") != "AQ.test-gemini-key":
                self.send_response(401)
                self.end_headers()
                return
            req = json.loads(body)
            enum_vals = req["generationConfig"]["responseSchema"]["properties"]["tag"]["enum"]
            assert enum_vals == ["Infra", "Shopping", "Tech"], f"bad enum: {enum_vals}"
            prompt = req["contents"][0]["parts"][0]["text"]
            if "safety-block.example" in prompt:
                resp = {"candidates": [{"finishReason": "SAFETY", "content": {"parts": []}}]}
            else:
                tag = "Infra" if "kubernetes.io" in prompt else "Tech"
                resp = {"candidates": [{"content": {"parts": [
                    {"thought": True, "text": "thinking..."},
                    {"text": json.dumps({"tag": tag})},
                ]}}]}
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(resp).encode())
            return
        if path.startswith("/api/v1/bookmarks/") and path.endswith("/tags"):
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"attached":[]}')
            return
        self.send_response(404)
        self.end_headers()

    def do_PUT(self):
        path = urlsplit(self.path).path
        body = self._read_body()
        self._record("PUT", path, body)
        self.send_response(204)
        self.end_headers()

    def do_PATCH(self):
        path = urlsplit(self.path).path
        body = self._read_body()
        self._record("PATCH", path, body)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"archived":true}')

    def do_DELETE(self):
        path = urlsplit(self.path).path
        body = self._read_body()
        self._record("DELETE", path, body)
        self.send_response(204)
        self.end_headers()


httpd = HTTPServer(("127.0.0.1", 0), Handler)
port_file.write_text(str(httpd.server_address[1]), encoding="utf-8")
httpd.serve_forever()
PYEOF
server_pid=$!

for _ in $(seq 1 50); do
    [ -s "$port_file" ] && break
    sleep 0.1
done
[ -s "$port_file" ] || fail "mock HTTP server did not start"
port="$(cat "$port_file")"

export KARAKEEP_API_URL="http://127.0.0.1:$port/api/v1"
export GEMINI_API_URL="http://127.0.0.1:$port/v1beta"
export KARAKEEP_DB="$db"
export KARAKEEP_TOKEN_FILE="$work/token"
export KARAKEEP_ENV_FILE="$work/karakeep.env"
export KARAKEEP_NOW="10000000"

# 1. Dry-run: zero SQLite rule writes and zero mutating Karakeep API calls.
: > "$req_log"
out="$("$script" --dry-run)"
printf '%s\n' "$out" | grep -qF 'karakeep-organise (dry-run): seeded_rules=3 tagged_nested=1 archived=1 filed=2 unparented=4' \
    || fail "unexpected dry-run summary: $out"

mut_count="$(python3 - "$req_log" <<'PYEOF'
import json, sys
reqs = [json.loads(line) for line in open(sys.argv[1])]
muts = [r for r in reqs if r["path"].startswith("/api/v1/") and r["method"] in ("POST", "PUT", "PATCH", "DELETE")]
print(len(muts))
PYEOF
)"
[ "$mut_count" -eq 0 ] || fail "dry-run performed $mut_count mutating Karakeep API calls"

rule_rows="$(sqlite3 "$db" "SELECT count(*) FROM ruleEngineRules;")"
[ "$rule_rows" -eq 1 ] || fail "dry-run modified ruleEngineRules (count=$rule_rows)"

# 2. Live run: seeds all 3 rules, backfills nested item, dedups parents, archives unlisted,
#    and classifies 2 Bookmarks items.
: > "$req_log"
out="$("$script")"
printf '%s\n' "$out" | grep -qF 'karakeep-organise: seeded_rules=3 tagged_nested=1 archived=1 filed=2 unparented=4' \
    || fail "unexpected live summary: $out"

python3 - "$db" "$req_log" <<'PYEOF'
import json
import sqlite3
import sys

db_path, req_log_path = sys.argv[1], sys.argv[2]
conn = sqlite3.connect(db_path)

rules = conn.execute(
    "SELECT id, enabled, event, condition, tagId FROM ruleEngineRules ORDER BY id"
).fetchall()
assert len(rules) == 3, f"expected 3 rules, got {len(rules)}: {rules}"
for r_id, enabled, event_raw, cond_raw, rule_tag_id in rules:
    assert enabled == 1
    assert rule_tag_id is None, f"rule.tagId must be NULL for addedToList rule: {r_id}"
    assert "lst_other" not in event_raw, f"Other Bookmarks must not be seeded: {event_raw}"
    ev = json.loads(event_raw)
    assert ev["type"] == "addedToList"
    assert json.loads(cond_raw) == {"type": "alwaysTrue"}

actions = conn.execute(
    "SELECT ruleId, action, listId, tagId FROM ruleEngineActions ORDER BY ruleId"
).fetchall()
assert len(actions) == 3, f"expected 3 actions, got {len(actions)}"
for _, act_raw, act_list_id, act_tag_id in actions:
    assert act_list_id is None
    assert act_tag_id is not None
    assert json.loads(act_raw) == {"type": "addTag", "tagId": act_tag_id}

reqs = [json.loads(line) for line in open(req_log_path)]
gemini_calls = [r for r in reqs if r["path"].startswith("/v1beta/models/")]
assert len(gemini_calls) == 2, f"expected 2 Gemini calls, got {len(gemini_calls)}"
for call in gemini_calls:
    assert "kubernetes.io/docs/concepts/" in call["body"] or "Ownership and lifetimes" in call["body"], (
        f"unexpected Gemini prompt: {call['body']}"
    )

api_muts = {(r["method"], r["path"], r["body"]) for r in reqs if r["path"].startswith("/api/v1/") and r["method"] != "GET"}
expected_muts = {
    ("PATCH", "/api/v1/bookmarks/bm_unlisted_link", json.dumps({"archived": True})),
    ("POST", "/api/v1/bookmarks/bm_nested_untagged/tags", json.dumps({"tags": [{"tagId": "tag_shop"}]})),
    ("DELETE", "/api/v1/lists/lst_root/bookmarks/bm_dup_parent_nested", ""),
    ("DELETE", "/api/v1/lists/lst_root/bookmarks/bm_dup_parent_other", ""),
    ("POST", "/api/v1/bookmarks/bm_parent_link/tags", json.dumps({"tags": [{"tagId": "tag_infra"}]})),
    ("PUT", "/api/v1/lists/lst_infra/bookmarks/bm_parent_link", ""),
    ("DELETE", "/api/v1/lists/lst_root/bookmarks/bm_parent_link", ""),
    ("POST", "/api/v1/bookmarks/bm_parent_text/tags", json.dumps({"tags": [{"tagId": "tag_tech"}]})),
    ("PUT", "/api/v1/lists/lst_tech/bookmarks/bm_parent_text", ""),
    ("DELETE", "/api/v1/lists/lst_root/bookmarks/bm_parent_text", ""),
}
assert api_muts == expected_muts, f"mismatch:\ngot={sorted(api_muts)}\nexp={sorted(expected_muts)}"
PYEOF

# 3. Apply the simulated API mutations into SQLite and re-run to verify idempotency.
sqlite3 "$db" <<'SQL'
INSERT INTO tagsOnBookmarks (bookmarkId, tagId, attachedBy) VALUES
  ('bm_nested_untagged', 'tag_shop', 'human'),
  ('bm_parent_link', 'tag_infra', 'human'),
  ('bm_parent_text', 'tag_tech', 'human');
INSERT INTO bookmarksInLists (bookmarkId, listId, addedAt) VALUES
  ('bm_parent_link', 'lst_infra', 10000000),
  ('bm_parent_text', 'lst_tech', 10000000);
UPDATE bookmarks SET archived = 1 WHERE id = 'bm_unlisted_link';
DELETE FROM bookmarksInLists WHERE listId = 'lst_root' AND bookmarkId != 'bm_pending_crawl';
SQL

: > "$req_log"
out="$("$script")"
printf '%s\n' "$out" | grep -qF 'karakeep-organise: seeded_rules=0 tagged_nested=0 archived=0 filed=0 unparented=0' \
    || fail "re-run was not idempotent: $out"
[ "$(sqlite3 "$db" "SELECT count(*) FROM ruleEngineRules;")" -eq 3 ] \
    || fail "re-run changed ruleEngineRules count"

# 4. Safety-blocked Gemini response fails only that bookmark without crashing the batch.
sqlite3 "$db" <<'SQL'
INSERT INTO bookmarks (id, createdAt, userId, title, type) VALUES
  ('bm_safety_block', 9990001, 'u1', 'Blocked item', 'link'),
  ('bm_after_block', 9990002, 'u1', 'After block', 'link');
INSERT INTO bookmarkLinks (id, url, title, description, htmlContent, crawlStatus) VALUES
  ('bm_safety_block', 'https://safety-block.example/post', 'Blocked item', NULL, NULL, 'success'),
  ('bm_after_block', 'https://kubernetes.io/docs/ok', 'After block', NULL, NULL, 'success');
INSERT INTO bookmarksInLists (bookmarkId, listId, addedAt) VALUES
  ('bm_safety_block', 'lst_root', 9990001),
  ('bm_after_block', 'lst_root', 9990002);
SQL

: > "$req_log"
rc=0
out="$("$script" 2> "$work/org.err")" || rc=$?
[ "$rc" -eq 1 ] || fail "expected exit 1 when one bookmark failed Gemini safety check, got $rc"
printf '%s\n' "$out" | grep -qF 'filed=1 unparented=1' \
    || fail "expected second bookmark to still file after safety-blocked first: $out"
grep -q 'bm_safety_block' "$work/org.err" || fail "missing error log for bm_safety_block"

echo "PASS: all karakeep-organise checks passed"
