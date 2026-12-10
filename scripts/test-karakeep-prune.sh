#!/usr/bin/env bash
# Unit tests for karakeep-prune:
#   - dry-run logs without mutating
#   - deletes items in "Read Later" only (any type: link, text, asset)
#   - removes items from "Read Later" only when they belong to another manual list
#   - ignores smart list membership when checking other lists
#   - skips favourited items, items added within 60 days, and other users' items
#   - aborts before deleting when match count exceeds MAX_DELETE
#   - never passes the Bearer token on curl argv
#
# Usage: scripts/test-karakeep-prune.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/homelab/karakeep-prune"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin"
printf 'super-secret-prune-token\n' > "$work/token"

cat > "$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf 'argv: %s\n' "$*" >> "$CURL_ARGV_LOG"
url=""
method="GET"
write_code=0
prev=""
cfg=""
for a in "$@"; do
    if [ "$prev" = "-K" ]; then
        if [ "$a" = "-" ]; then
            cfg="$(cat)"
        elif [ -r "$a" ]; then
            cfg="$(cat "$a")"
        fi
        prev=""
        continue
    fi
    if [ "$prev" = "-X" ]; then
        method="$a"
        prev=""
        continue
    fi
    if [ "$prev" = "-w" ]; then
        write_code=1
        prev=""
        continue
    fi
    case "$a" in
        -K|-X|-w) prev="$a" ;;
    esac
done
url="$(printf '%s\n' "$cfg" | sed -n 's/^url = "\(.*\)"$/\1/p' | tail -n 1)"
printf '%s %s\n' "$method" "$url" >> "$CURL_REQ_LOG"
case "$method:$url" in
    GET:*/users/me)
        printf '{"id":"u1","email":"u1@example.com"}\n'
        ;;
    DELETE:*)
        [ "$write_code" = 1 ] && printf '204'
        ;;
    *)
        exit 1
        ;;
esac
EOF
chmod +x "$work/bin/curl"

db="$work/db.db"
sqlite3 "$db" <<'SQL'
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
CREATE TABLE bookmarks (
  id TEXT PRIMARY KEY NOT NULL,
  createdAt INTEGER NOT NULL,
  archived INTEGER DEFAULT 0 NOT NULL,
  favourited INTEGER DEFAULT 0 NOT NULL,
  userId TEXT NOT NULL,
  type TEXT NOT NULL DEFAULT 'text'
);
CREATE TABLE bookmarksInLists (
  bookmarkId TEXT NOT NULL,
  listId TEXT NOT NULL,
  addedAt INTEGER,
  PRIMARY KEY (bookmarkId, listId)
);

INSERT INTO bookmarkLists (id, name, icon, createdAt, userId, type) VALUES
  ('rl1', 'Read Later', 'bookmark', 1000, 'u1', 'manual'),
  ('arch1', 'Archive', 'folder', 1000, 'u1', 'manual'),
  ('smart1', 'Smart Recent', 'sparkles', 1000, 'u1', 'smart'),
  ('rl2', 'Read Later', 'bookmark', 1000, 'u2', 'manual');

INSERT INTO bookmarks (id, createdAt, favourited, userId, type) VALUES
  ('bm_del_link', 4000000, 0, 'u1', 'link'),
  ('bm_del_note', 4000000, 0, 'u1', 'text'),
  ('bm_multi', 4000000, 0, 'u1', 'asset'),
  ('bm_recent_add', 1000000, 0, 'u1', 'link'),
  ('bm_fav', 4000000, 1, 'u1', 'link'),
  ('bm_other_user', 4000000, 0, 'u2', 'link');

INSERT INTO bookmarks (id, createdAt, archived, favourited, userId, type) VALUES
  ('bm_archived_rl', 4000000, 1, 0, 'u1', 'link');

INSERT INTO bookmarksInLists (bookmarkId, listId, addedAt) VALUES
  ('bm_del_link', 'rl1', 4000000),
  ('bm_del_link', 'smart1', 4000000),
  ('bm_del_note', 'rl1', 4000000),
  ('bm_multi', 'rl1', 4000000),
  ('bm_multi', 'arch1', 4000000),
  ('bm_recent_add', 'rl1', 9500000),
  ('bm_fav', 'rl1', 4000000),
  ('bm_archived_rl', 'rl1', 4000000),
  ('bm_other_user', 'rl2', 4000000);
SQL

export PATH="$work/bin:$PATH"
export CURL_ARGV_LOG="$work/argv.log"
export CURL_REQ_LOG="$work/req.log"
export KARAKEEP_DB="$db"
export KARAKEEP_TOKEN_FILE="$work/token"
export KARAKEEP_NOW="10000000"

# 1. Dry-run makes no DELETE calls and prints the exact summary.
: > "$CURL_ARGV_LOG"
: > "$CURL_REQ_LOG"
out="$("$script" --dry-run)"
printf '%s\n' "$out" | grep -qF 'would delete 2, would remove 1' \
    || fail "unexpected dry-run summary: $out"
if grep -q '^DELETE ' "$CURL_REQ_LOG"; then
    fail "dry-run performed DELETE requests: $(cat "$CURL_REQ_LOG")"
fi

# 2. MAX_DELETE guard aborts before any DELETE calls.
: > "$CURL_REQ_LOG"
if MAX_DELETE=2 "$script" > /dev/null 2>&1; then
    fail "karakeep-prune did not abort when total exceeded MAX_DELETE=2"
fi
if grep -q '^DELETE ' "$CURL_REQ_LOG"; then
    fail "MAX_DELETE guard ran DELETE requests before aborting"
fi

# 3. Real run deletes single-list items and removes multi-list items from Read Later only.
: > "$CURL_ARGV_LOG"
: > "$CURL_REQ_LOG"
out="$("$script")"
printf '%s\n' "$out" | grep -qF 'deleted 2, removed 1' \
    || fail "unexpected run summary: $out"

grep -qxF 'DELETE http://127.0.0.1:3000/api/v1/bookmarks/bm_del_link' "$CURL_REQ_LOG" \
    || fail "missing delete for bm_del_link: $(cat "$CURL_REQ_LOG")"
grep -qxF 'DELETE http://127.0.0.1:3000/api/v1/bookmarks/bm_del_note' "$CURL_REQ_LOG" \
    || fail "missing delete for bm_del_note: $(cat "$CURL_REQ_LOG")"
grep -qxF 'DELETE http://127.0.0.1:3000/api/v1/lists/rl1/bookmarks/bm_multi' "$CURL_REQ_LOG" \
    || fail "missing list-remove for bm_multi: $(cat "$CURL_REQ_LOG")"
[ "$(grep -c '^DELETE ' "$CURL_REQ_LOG")" -eq 3 ] \
    || fail "unexpected number of DELETE calls: $(cat "$CURL_REQ_LOG")"

if grep -q 'super-secret-prune-token' "$CURL_ARGV_LOG"; then
    fail "Bearer token leaked into curl argv"
fi

echo "PASS: all karakeep-prune checks passed"
