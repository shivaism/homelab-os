#!/usr/bin/env bash
# Checks direct-to-Drive github-export decisions with GitHub, git, and rclone stubbed out:
#   - topic grouping (group-* -> <topic>/<repo>, untagged -> unsorted/<repo>, workspace ignored)
#   - owned forks exported unconditionally and .git stripped
#   - incremental skips (pushed_at unchanged; non-default branch push with unchanged primary HEAD)
#   - Drive folder relocations (legacy flat .export seeding, topic change, repo rename)
#   - deleted GitHub repo preservation and collision displacement (.deleted-<id>-*)
#   - manual non-repo folders preserved outside repo paths, overwritten on exact repo path match
#   - NVMe state rebuild from remote .export files
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
export_script="$here/rootfs/usr/libexec/homelab/github-export"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
export WORK="$work"

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/creds" "$work/state" "$work/runtime" "$work/drive" "$work/remotes"
printf 'token\n' > "$work/creds/github_token"
printf '[personal]\ntype = drive\n' > "$work/creds/rclone-personal.conf"

if ! command -v flock >/dev/null 2>&1; then
    printf '#!/bin/bash\nexit 0\n' > "$work/bin/flock"
fi
cat > "$work/bin/date" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-Is" ]; then
    exec /bin/date "+%Y-%m-%dT%H:%M:%S%z"
fi
exec /bin/date "$@"
EOF

cat > "$work/bin/curl" <<'EOF'
#!/bin/bash
case "$*" in
    *page=1*) cat "$WORK/repos.json" ;;
    *) printf '[]\n' ;;
esac
EOF

cat > "$work/bin/git" <<'EOF'
#!/bin/bash
set -euo pipefail
case "${1:-}" in
    clone)
        shift
        pos=()
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --quiet) shift ;;
                --depth) shift 2 ;;
                *) pos+=("$1"); shift ;;
            esac
        done
        full="${pos[0]#https://github.com/}"
        full="${full%.git}"
        name="${full#*/}"
        dest="${pos[1]}"
        echo "$full" >> "$WORK/git.clones"
        cp -R "$WORK/remotes/$name" "$dest"
        mkdir -p "$dest/.git"
        ;;
    -C)
        src="$2"
        if [ -e "$src/.unborn" ]; then
            exit 128
        fi
        cat "$src/.sha"
        ;;
    *) exit 1 ;;
esac
EOF

cat > "$work/bin/rclone" <<'EOF'
#!/usr/bin/env python3
import os, shutil, sys

drive = os.path.join(os.environ["WORK"], "drive")
calls_log = os.path.join(os.environ["WORK"], "rclone.calls")
args = sys.argv[1:]
with open(calls_log, "a") as f:
    f.write(" ".join(args) + "\n")

cmd = args[0]
rest = []
flags = set()
i = 1
while i < len(args):
    a = args[i]
    if a in ("--config", "--include", "--log-level"):
        flags.add(a)
        i += 2
    elif a.startswith("-"):
        flags.add(a)
        i += 1
    else:
        rest.append(a)
        i += 1

def to_local(p):
    prefix = "personal:Projects"
    if p == prefix:
        return drive
    if p.startswith(prefix + "/"):
        return os.path.join(drive, p[len(prefix) + 1:])
    return p

if cmd == "mkdir":
    os.makedirs(to_local(rest[0]), exist_ok=True)
elif cmd == "lsf":
    base = to_local(rest[0])
    out = []
    if os.path.isdir(base):
        for cur, _, files in os.walk(base):
            rel_dir = os.path.relpath(cur, base)
            depth = 0 if rel_dir == "." else rel_dir.count(os.sep) + 1
            if depth <= 2 and ".export" in files:
                out.append(".export" if rel_dir == "." else f"{rel_dir}/.export")
    for line in sorted(out):
        print(line)
elif cmd == "cat":
    p = to_local(rest[0])
    if not os.path.isfile(p):
        sys.exit(1)
    with open(p, "rb") as f:
        sys.stdout.buffer.write(f.read())
elif cmd == "copyto":
    src, dst = to_local(rest[0]), to_local(rest[1])
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copy2(src, dst)
elif cmd == "moveto":
    src, dst = to_local(rest[0]), to_local(rest[1])
    if not os.path.exists(src):
        sys.exit(1)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.move(src, dst)
elif cmd == "move":
    src, dst = to_local(rest[0]), to_local(rest[1])
    if not os.path.isdir(src):
        sys.exit(1)
    os.makedirs(dst, exist_ok=True)
    for root, dirs, files in os.walk(src):
        rel = os.path.relpath(root, src)
        tdir = dst if rel == "." else os.path.join(dst, rel)
        os.makedirs(tdir, exist_ok=True)
        for fn in files:
            shutil.move(os.path.join(root, fn), os.path.join(tdir, fn))
    shutil.rmtree(src)
elif cmd == "sync":
    if "--checksum" not in flags or "--links" not in flags:
        sys.exit("sync missing --checksum or --links")
    src, dst = to_local(rest[0]), to_local(rest[1])
    if os.path.exists(dst):
        shutil.rmtree(dst)
    shutil.copytree(src, dst, symlinks=True)
else:
    sys.exit(f"unexpected rclone cmd: {cmd}")
EOF
chmod +x "$work/bin/"*

run_export() {
    : > "$work/git.clones"
    : > "$work/rclone.calls"
    if ! env WORK="$work" PATH="$work/bin:$PATH" \
            STATE_DIRECTORY="$work/state" CREDENTIALS_DIRECTORY="$work/creds" \
            RUNTIME_DIRECTORY="$work/runtime" GITHUB_EXPORT_REMOTE="personal:Projects" \
            bash "$export_script" > "$work/log" 2>&1; then
        cat "$work/log" >&2
        fail "github-export failed"
    fi
}

make_repo() {
    local name="$1" sha="$2" content="$3"
    rm -rf "$work/remotes/$name"
    mkdir -p "$work/remotes/$name"
    printf '%s\n' "$sha" > "$work/remotes/$name/.sha"
    printf '%s\n' "$content" > "$work/remotes/$name/file.txt"
}

# Pre-seed:
# - legacy flat repo at Projects/legacy-app (v1 .export with no id + legacy .pushed_at)
# - manual non-repo folders outside repo paths + one colliding with a future repo manual-app
mkdir -p "$work/drive/legacy-app" "$work/drive/notes" "$work/drive/tools/scratch" "$work/drive/tools/manual-app"
printf 'legacy-content\n' > "$work/drive/legacy-app/app.txt"
printf '{"repo":"me/legacy-app","commit":"sha-legacy-1"}\n' > "$work/drive/legacy-app/.export"
printf '2026-01-01T00:00:00Z\n' > "$work/state/legacy-app.pushed_at"
printf 'my notes\n' > "$work/drive/notes/readme.txt"
printf 'manual scratch\n' > "$work/drive/tools/scratch/todo.txt"
printf 'old draft\n' > "$work/drive/tools/manual-app/draft.txt"

make_repo demo sha-demo-1 "demo-v1"
make_repo my-fork sha-fork-1 "fork-v1"
mkdir -p "$work/remotes/unborn"
touch "$work/remotes/unborn/.unborn"
make_repo legacy-app sha-legacy-1 "legacy-content"

cat > "$work/repos.json" <<'EOF'
[
  {"id":101,"name":"demo","full_name":"me/demo","pushed_at":"2026-01-01T00:00:00Z","topics":["workspace","group-tools"]},
  {"id":102,"name":"my-fork","full_name":"me/my-fork","pushed_at":"2026-01-01T00:00:00Z","topics":[],"fork":true},
  {"id":103,"name":"unborn","full_name":"me/unborn","pushed_at":"2026-01-01T00:00:00Z","topics":["group-tools"]},
  {"id":104,"name":"legacy-app","full_name":"me/legacy-app","pushed_at":"2026-01-01T00:00:00Z","topics":["group-infra"]}
]
EOF

# 1. Initial export + legacy flat migration + manual folder preservation.
run_export
[ -f "$work/drive/tools/demo/file.txt" ] || fail "demo not exported to tools/demo"
[ ! -e "$work/drive/tools/demo/.git" ] || fail ".git leaked into export"
[ "$(jq -r .id "$work/drive/tools/demo/.export")" = "101" ] || fail "demo .export missing numeric id"
[ -f "$work/drive/unsorted/my-fork/file.txt" ] || fail "owned fork not exported to unsorted/my-fork"
[ ! -e "$work/drive/tools/unborn" ] || fail "unborn repo created a folder"
[ ! -e "$work/drive/legacy-app" ] || fail "legacy flat folder was not moved"
[ -f "$work/drive/infra/legacy-app/app.txt" ] || fail "legacy-app was not migrated to infra/legacy-app"
[ "$(jq -r .id "$work/drive/infra/legacy-app/.export")" = "104" ] || fail "migrated legacy .export missing id"
if grep -qxF "me/legacy-app" "$work/git.clones"; then
    fail "legacy-app with unchanged pushed_at should have moved without cloning"
fi
[ -f "$work/drive/notes/readme.txt" ] || fail "manual top-level folder deleted"
[ -f "$work/drive/tools/scratch/todo.txt" ] || fail "manual topic subfolder deleted"

# 2. Unchanged pushed_at: zero clones and zero rclone syncs.
run_export
[ ! -s "$work/git.clones" ] || fail "unchanged run cloned repos: $(cat "$work/git.clones")"
if grep -q '^sync ' "$work/rclone.calls"; then
    fail "unchanged run invoked rclone sync"
fi

# 3. Non-primary-branch push (pushed_at bumped, primary HEAD SHA unchanged): clones once, skips rclone sync.
sed 's/"2026-01-01T00:00:00Z"/"2026-01-02T00:00:00Z"/' "$work/repos.json" > "$work/repos.next"
mv "$work/repos.next" "$work/repos.json"
run_export
grep -qxF "me/demo" "$work/git.clones" || fail "expected git clone on pushed_at bump"
if grep -q '^sync ' "$work/rclone.calls"; then
    fail "identical HEAD SHA still ran rclone sync"
fi
[ "$(jq -r .pushed_at "$work/drive/tools/demo/.export")" = "2026-01-02T00:00:00Z" ] || fail ".export pushed_at not updated"

# 4. Topic move + repo rename with unchanged pushed_at: moves via rclone moveto with zero clones.
cat > "$work/repos.json" <<'EOF'
[
  {"id":101,"name":"demo-v2","full_name":"me/demo-v2","pushed_at":"2026-01-02T00:00:00Z","topics":["workspace","group-apps"]},
  {"id":102,"name":"my-fork","full_name":"me/my-fork","pushed_at":"2026-01-02T00:00:00Z","topics":[],"fork":true},
  {"id":104,"name":"legacy-app","full_name":"me/legacy-app","pushed_at":"2026-01-02T00:00:00Z","topics":["group-infra"]}
]
EOF
run_export
[ ! -s "$work/git.clones" ] || fail "topic/name move with unchanged pushed_at cloned repos"
[ ! -e "$work/drive/tools/demo" ] || fail "old demo path remained after move"
[ -f "$work/drive/apps/demo-v2/file.txt" ] || fail "renamed/re-grouped demo-v2 missing"

# 5. Deleted repo remains untouched; new repo at same path moves deleted repo aside;
#    manual non-repo folder at exact repo path is overwritten.
make_repo my-fork sha-fork-new "brand-new-fork"
make_repo manual-app sha-manual-1 "repo-now-owns-this"
cat > "$work/repos.json" <<'EOF'
[
  {"id":101,"name":"demo-v2","full_name":"me/demo-v2","pushed_at":"2026-01-02T00:00:00Z","topics":["workspace","group-apps"]},
  {"id":104,"name":"legacy-app","full_name":"me/legacy-app","pushed_at":"2026-01-02T00:00:00Z","topics":["group-infra"]}
]
EOF
run_export
[ -f "$work/drive/unsorted/my-fork/file.txt" ] || fail "deleted repo my-fork was removed"

cat > "$work/repos.json" <<'EOF'
[
  {"id":101,"name":"demo-v2","full_name":"me/demo-v2","pushed_at":"2026-01-02T00:00:00Z","topics":["workspace","group-apps"]},
  {"id":104,"name":"legacy-app","full_name":"me/legacy-app","pushed_at":"2026-01-02T00:00:00Z","topics":["group-infra"]},
  {"id":202,"name":"my-fork","full_name":"me/my-fork","pushed_at":"2026-01-03T00:00:00Z","topics":[]},
  {"id":203,"name":"manual-app","full_name":"me/manual-app","pushed_at":"2026-01-03T00:00:00Z","topics":["group-tools"]}
]
EOF
run_export
[ "$(cat "$work/drive/unsorted/my-fork/file.txt")" = "brand-new-fork" ] || fail "new my-fork did not export"
displaced="$(find "$work/drive/unsorted" -maxdepth 1 -type d -name 'my-fork.deleted-102-*' | head -n1)"
[ -n "$displaced" ] || fail "deleted my-fork was overwritten instead of displaced"
[ "$(cat "$displaced/file.txt")" = "fork-v1" ] || fail "displaced my-fork lost its content"
[ "$(cat "$work/drive/tools/manual-app/file.txt")" = "repo-now-owns-this" ] || fail "new repo did not replace manual folder"
[ ! -e "$work/drive/tools/manual-app/draft.txt" ] || fail "stale file left in repo-owned folder"
[ -f "$work/drive/notes/readme.txt" ] || fail "manual top-level folder lost"
[ -f "$work/drive/tools/scratch/todo.txt" ] || fail "manual topic subfolder lost"

# 6. NVMe state wipe recovery: rebuilds state from Drive .export files with zero git clones.
rm -rf "$work/state"/*
run_export
[ ! -s "$work/git.clones" ] || fail "NVMe state recovery re-cloned unchanged repos"
[ -f "$work/state/101.path" ] || fail "state/101.path not rebuilt"
[ "$(cat "$work/state/101.path")" = "apps/demo-v2" ] || fail "state/101.path has wrong value"

echo "ok: github-export direct-to-Drive grouping, incremental skips, moves, and recovery pass"
