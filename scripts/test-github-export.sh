#!/usr/bin/env bash
# Checks that the GitHub export removes only the files it wrote on an earlier run and the repo has
# since dropped. Files the folder has for any other reason are kept, whatever their names. GitHub,
# git and the data-disk check are stubbed, so nothing is downloaded or mounted.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
export_script="$here/rootfs/usr/libexec/homelab/github-export"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export WORK="$work"

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/creds" "$work/state" "$work/drive" "$work/projects"
printf 'token\n' > "$work/creds/github_token"

# Stubs. mountpoint succeeds. curl returns the repo list in $WORK/repos.json. git clones from
# $WORK/repo, a plain folder of the repo's files, and reports a fixed commit.
printf '#!/bin/bash\nexit 0\n' > "$work/bin/mountpoint"
cat > "$work/bin/curl" <<'EOF'
#!/bin/bash
cat "$WORK/repos.json"
EOF
cat > "$work/bin/git" <<'EOF'
#!/bin/bash
case "$1" in
    clone) cp -R "$WORK/repo" "${*: -1}" ;;
    -C)
        case "$2" in *unborn.src) exit 128 ;; esac
        echo 0123456789abcdef0123456789abcdef01234567
        ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$work/bin/"*

# The repo's pushed_at stamp decides whether the export runs again, so each version gets a new one.
set_pushed() {
    printf '[{"name":"demo","full_name":"me/demo","pushed_at":"%s","topics":["group-tools"]}]\n' "$1" \
        > "$work/repos.json"
}

run_export() {
    if ! env PATH="$work/bin:$PATH" \
            PROJECTS_ROOT="$work/projects" STATE_DIRECTORY="$work/state" \
            DRIVE_STATE_DIR="$work/drive" CREDENTIALS_DIRECTORY="$work/creds" \
            EXCLUDE_FILE="$work/no-exclude" \
            bash "$export_script" > "$work/log" 2>&1; then
        cat "$work/log" >&2
        fail "the export run failed"
    fi
}

present() { [ -f "$work/projects/demo/$1" ] || fail "$1 is missing from the folder"; }
absent() { [ ! -e "$work/projects/demo/$1" ] || fail "$1 should have been removed"; }

# Version 1 of the repo, and the folder already holds two files the repo doesn't have.
mkdir -p "$work/repo/sub" "$work/projects/demo/sub"
echo a > "$work/repo/a.txt"
echo b > "$work/repo/sub/b.txt"
echo mine > "$work/projects/demo/mine.txt"
echo notes > "$work/projects/demo/sub/notes.md"
set_pushed 2026-01-01T00:00:00Z
run_export
present a.txt
present sub/b.txt
present mine.txt
present sub/notes.md
[ -f "$work/projects/demo/.export" ] || fail "the .export marker was not written"
[ ! -e "$work/projects/demo/.git" ] || fail "the .git directory was copied"

# Version 2: the repo drops sub/b.txt and adds c.txt. The export removes only the dropped file.
rm "$work/repo/sub/b.txt"
echo c > "$work/repo/c.txt"
set_pushed 2026-02-01T00:00:00Z
run_export
absent sub/b.txt
present a.txt
present c.txt
present mine.txt
present sub/notes.md
[ "$(cat "$work/drive/mass-delete")" = 1 ] || fail "single removal was not recorded in mass-delete"

# A file the export never wrote, with a name the repo could use later, is left alone too.
echo later > "$work/projects/demo/b.txt"
set_pushed 2026-03-01T00:00:00Z
run_export
present b.txt
present a.txt
present c.txt

# Version 3: file -> directory replacement (a.txt becomes a.txt/nested.txt) and malformed
# empty group- topic / null pushed_at repos do not wedge or shift fields.
rm "$work/repo/a.txt"
mkdir -p "$work/repo/a.txt"
echo nested > "$work/repo/a.txt/nested.txt"
cat > "$work/repos.json" <<'EOF'
[
  {"name":"empty-topic","full_name":"me/empty-topic","pushed_at":"2026-04-01T00:00:00Z","topics":["group-"]},
  {"name":"unpushed","full_name":"me/unpushed","pushed_at":null,"topics":["group-tools"]},
  {"name":"unborn","full_name":"me/unborn","pushed_at":"2026-04-01T00:00:00Z","topics":["group-tools"]},
  {"name":"demo","full_name":"me/demo","pushed_at":"2026-04-01T00:00:00Z","topics":["group-tools"]}
]
EOF
run_export
present a.txt/nested.txt
[ ! -e "$work/projects/empty-topic" ] || fail "repo with bare group- topic was exported"
[ ! -e "$work/projects/unpushed" ] || fail "repo with null pushed_at was exported"
[ ! -e "$work/projects/unborn" ] || fail "0-commit unborn repo broke export or created a folder"
[ "$(cat "$work/drive/mass-delete")" = 2 ] || fail "cumulative removals below 20 were not accumulated"

# Version 4: directory -> file replacement (a.txt/nested.txt becomes regular file a.txt).
rm -rf "$work/repo/a.txt"
echo back-to-file > "$work/repo/a.txt"
set_pushed 2026-05-01T00:00:00Z
run_export
present a.txt
[ "$(cat "$work/projects/demo/a.txt")" = "back-to-file" ] || fail "directory->file replacement failed"

echo "ok: github-export keeps files it did not write"
