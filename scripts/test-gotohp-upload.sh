#!/usr/bin/env bash
# Checks the visibility decisions in gotohp-upload, and the ledger: that a run keeps and
# mirrors the status file for homelab-health, that the per-file debug stream is counted —
# success lines dropped, error lines tallied by reason into the journal and kept as
# last-errors.log — that success and failure are notified with the CLI's counts, that
# confirmed files are ledgered and then not fed to the CLI again, that a changed or failed
# file is re-fed, that a failed batch does not stop the remaining batches, that a failed
# file the ledger already confirmed keeps its entry while a never-confirmed one is retried
# by the next run, that a full walk writes the stamp when it starts offering files so even
# an interrupted walk leaves it behind, that a removed stamp forces a full walk, that a
# long archive is split into several CLI calls with the
# counts summed across them, that a file vanished from the archive is reported exactly once,
# and that a full walk turns the CLI's skip count — minus the failures — into the
# mirror-deletion count, that a probe of confirmed files logs and marks a skip — the hash
# check answering at probe pace — and triggers nothing, and that a probe with no skips
# writes no marker, and that a run stops feeding cleanly when its run cap fires, keeping
# what it confirmed, and that the probes lead the feed so a capped run still probes. The
# CLI, the clock, sleep and the notifications are stubbed.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
script="$here/rootfs/usr/libexec/homelab/gotohp-upload"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/runtime" "$work/creds" "$work/state" "$work/photos/2026/01"
printf 'token\n' >"$work/creds/gotohp.config"
for i in 1 2 3 4 5; do printf 'photo %d\n' "$i" >"$work/photos/2026/01/p$i.jpg"; done
: >"$work/notify.log"
: >"$work/args.log"
: >"$work/remote"

# The stub CLI imitates the real one against a pretend account: one --log-level debug line
# per file it was handed on stderr — success, or error — and the summary JSON the real CLI
# ends with. The pretend account is $STUB_REMOTE, one path per line: a path already in it
# comes back skipped, a new one is uploaded and joins it, and a failed path never joins it,
# so the computed summary's counters mean what the real CLI's mean. A path fails when it is
# listed in $FAIL_PATHS, or — when $FAIL_PATHS is unset — when it is the last path of a call
# and $EXIT_CODE is nonzero; the wrapper cannot tell a skip from an upload there, so the
# debug line says "upload success" either way, as the real stream does. A path with a space
# is quoted, the way slog quotes a value that needs it; other paths stay unquoted. It
# records how many paths each call carried, holds until $RELEASE appears so a heartbeat can
# happen while it runs, and can delete a file mid-run to exercise the vanished-path handling
# in a later batch. With $STUB_RELEASE_MID set it also holds before its second result line,
# so a run-length-cap test can kill it mid-call at a deterministic point. An unset $SUMMARY
# means the summary is computed from the call; an empty one means no summary at all, like a
# run killed before it could print one; a set one is handed through verbatim.
cat >"$work/bin/gotohp-cli" <<'EOF'
#!/usr/bin/env bash
collect=0; skip=0
paths=()
for a in "$@"; do
    if [ "$skip" -eq 1 ]; then skip=0; continue; fi
    case "$a" in
        --config) skip=1 ;;
        upload) collect=1 ;;
        --*) collect=0 ;;
        *) if [ "$collect" -eq 1 ]; then paths+=("$a"); fi ;;
    esac
done
echo "${#paths[@]} paths" >>"$ARGS_LOG"
succeeded=0; skipped=0; failed=0
for i in "${!paths[@]}"; do
    p="${paths[$i]}"
    if [ -n "${STUB_RELEASE_MID:-}" ] && [ "$i" -eq 1 ]; then
        while [ ! -e "$RELEASE" ]; do
            sleep 1
        done
    fi
    case "$p" in *" "*) pq="\"$p\"" ;; *) pq="$p" ;; esac
    if [ -n "${FAIL_PATHS:-}" ] && grep -qxF "$p" "$FAIL_PATHS"; then
        printf 'time=2026-11-11T05:30:00+09:00 level=ERROR msg="upload error" path=%s error="stub failure"\n' "$pq" >&2
        failed=$(( failed + 1 ))
    elif [ -z "${FAIL_PATHS:-}" ] && [ "$EXIT_CODE" != 0 ] && [ "$i" -eq $(( ${#paths[@]} - 1 )) ]; then
        printf 'time=2026-11-11T05:30:00+09:00 level=ERROR msg="upload error" path=%s error="stub failure"\n' "$pq" >&2
        failed=$(( failed + 1 ))
    elif grep -qxF "$p" "$STUB_REMOTE"; then
        printf 'time=2026-11-11T05:30:00+09:00 level=INFO msg="upload success" path=%s\n' "$pq" >&2
        skipped=$(( skipped + 1 ))
    else
        printf 'time=2026-11-11T05:30:00+09:00 level=INFO msg="upload success" path=%s\n' "$pq" >&2
        succeeded=$(( succeeded + 1 ))
        printf '%s\n' "$p" >>"$STUB_REMOTE"
    fi
done
[ -n "${DELETE_ONE:-}" ] && rm -f "$DELETE_ONE"
while [ ! -e "$RELEASE" ]; do
    sleep 1
done
if [ -n "${SUMMARY+x}" ]; then
    printf '%s\n' "$SUMMARY"
else
    printf '{"total":%d,"succeeded":%d,"failed":%d,"skipped":%d}\n' "${#paths[@]}" "$succeeded" "$failed" "$skipped"
fi
exit "$EXIT_CODE"
EOF

# Small sleeps really sleep; the wrapper's long heartbeat ticks become instant, so the test
# does not take minutes. Fractional arguments (the wrapper's drain poll) sleep too.
cat >"$work/bin/sleep" <<'EOF'
#!/bin/bash
case "${1:-0}" in *[!0-9]*) exec /bin/sleep "$@" ;; esac
if [ "$1" -le 2 ]; then exec /bin/sleep "$@"; fi
EOF

# The clock the wrapper sees: a fixed now, and a fixed epoch for any -d lookup, so elapsed and
# since are always 0 and the ETA branch stays out.
cat >"$work/bin/date" <<'EOF'
#!/bin/bash
case "${1:-}" in
    +%Y-*) echo '2026-11-11T05:30:00' ;;
    +%s) echo 1762839000 ;;
    -d) case "$2" in
            @*) echo 12:34 ;;
            *) echo 1762839000 ;;
        esac ;;
    *) exec /bin/date "$@" ;;
esac
EOF

cat >"$work/bin/notify" <<'EOF'
#!/bin/bash
echo "notify $*" >>"$NOTIFY_LOG"
EOF

# The tests are single-writer, so the lock is a no-op; on the server this is util-linux flock.
printf '#!/bin/bash\nexit 0\n' >"$work/bin/flock"

# The wrapper's walk needs GNU find's -printf. CI and the server have it; a Mac may only have
# bfs or findutils, and its own find may be a shell function the wrapper cannot inherit, so a
# shim to the first one available is added when plain PATH lookup cannot do it.
if ! env find . -maxdepth 0 -printf '' >/dev/null 2>&1; then
    gnu="$(command -v gfind || command -v bfs || true)"
    if [ -z "$gnu" ]; then
        echo "FAIL: no GNU find (gfind) or bfs in PATH for the -printf walk" >&2
        exit 1
    fi
    printf '#!/bin/sh\nexec %s "$@"\n' "$gnu" >"$work/bin/find"
fi

# The stubs must be executable, or exec skips them and the real tools answer instead.
chmod +x "$work/bin"/*

export PATH="$work/bin:$PATH"
export NOTIFY_LOG="$work/notify.log"
export ARGS_LOG="$work/args.log"
export RELEASE="$work/release"
export CREDENTIALS_DIRECTORY="$work/creds"
export RUNTIME_DIRECTORY="$work/runtime"
export GOTOHP_UPLOAD_BIN="$work/bin/gotohp-cli"
export GOTOHP_UPLOAD_SOURCE="$work/photos"
export GOTOHP_UPLOAD_STATUS="$work/state/upload-status.json"
export GOTOHP_UPLOAD_NOTIFY="$work/bin/notify"
export GOTOHP_UPLOAD_HEARTBEAT=1
export STUB_REMOTE="$work/remote"
# The scenarios below reason in whole files, so the probe rides disabled; the probe
# scenarios at the end set their own count.
export GOTOHP_UPLOAD_PROBE_COUNT=0

status="$GOTOHP_UPLOAD_STATUS"
live="$RUNTIME_DIRECTORY/upload-status.json"
ledger="$work/state/upload-ledger"
stamp="$work/state/last-full-walk"
probe="$work/state/last-probe-skip"
mirror="$work/state/mirror-deletions"

ledger_lines() { tr '\0' '\n' <"$ledger" | wc -l | tr -d ' '; }
last_call() { tail -n 1 "$ARGS_LOG"; }
calls() { wc -l <"$ARGS_LOG" | tr -d ' '; }
err_lines() { wc -l <"$work/state/last-errors.log" | tr -d ' '; }

# --- a full run: heartbeats while it works, counts at the end, no per-file noise ---
# No ledger and no stamp yet, so every file is fed and the run is a full walk. Nothing is in
# the pretend account either, so every file is a real upload and none is a skip.
rm -f "$RELEASE"
export EXIT_CODE=0
unset SUMMARY
bash "$script" >"$work/out" 2>&1 &
wpid=$!

# The persistent status is what homelab-health reads, so wait for the mirror, which proves
# both the count and the 5-minute copy reached it.
for _ in $(seq 1 100); do
    grep -q '"files_done":5' "$status" 2>/dev/null && break
    /bin/sleep 0.1
done
grep -q '"files_done":5' "$status" || fail "the heartbeat did not mirror the counted files to the status file"
grep -q '"state":"running"' "$live" || fail "the live status is not running during the run"
# The first CLI call is still in flight (the stub waits for $RELEASE), so the end-of-run code
# has not run: a stamp existing now can only have been written when the walk started, which
# is what keeps an interrupted walk from letting the next timer run walk again.
[ -e "$stamp" ] || fail "the full-walk stamp was not written before the first file was offered"
grep -q 'gotohp-upload:' "$work/out" || fail "no heartbeat reached the journal"
touch "$RELEASE"
wait "$wpid" || { cat "$work/out"; fail "the upload run failed"; }

grep -q "starting: 5 files to upload of 5" "$work/out" || fail "the start line is missing"
grep -q "(full walk" "$work/out" || fail "the first run is not marked as a full walk"
if grep -q 'upload success' "$work/out"; then
    fail "per-file debug output leaked into the journal"
fi
grep -q '5/5 files (100%)' "$work/out" || fail "the heartbeat did not report the progress"
grep -q '"state":"done","ok":true,"started":"2026-11-11T05:30:00"' "$status" \
    || { cat "$status" >&2; fail "the final status does not record the success"; }
grep -q '"files_total":5,"archive_total":5,"confirmed":0,"archive_removed":0,"uploaded":"5","skipped":"0","failed":"0"' "$status" \
    || fail "the final status does not hold the CLI's counts"
grep -q "notify low Photo upload finished" "$work/notify.log" \
    || fail "the success was not notified"
grep -q "uploaded 5, skipped 0, failed 0" "$work/notify.log" \
    || fail "the success notification lacks the counts"
[ "$(calls)" = 1 ] || fail "the first run made $(calls) CLI calls, not 1"
[ "$(last_call)" = "5 paths" ] || fail "the first call carried \"$(last_call)\", not 5 paths"
[ -e "$stamp" ] || fail "a completed full walk did not write the full-walk stamp"
[ "$(ledger_lines)" = 5 ] || fail "the ledger holds $(ledger_lines) records, not 5"
tr '\0' '\n' <"$ledger" | grep -q '/photos/2026/01/p1.jpg' || fail "the ledger lost p1"
# The first full walk wrote the mirror-deletion count: nothing was ledgered, so nothing was
# fed from the ledger, and the account lost nothing.
[ "$(cat "$mirror")" = "$(printf '1762839000\t0')" ] \
    || fail "the first full walk did not write the mirror-deletion count"
mirror_s1="$(cat "$mirror")"

# --- a quiet week: everything is ledger-confirmed, so the CLI is not called at all ---
bash "$script" >"$work/out2" 2>&1
grep -q "nothing to upload: all 5 archive files are already confirmed" "$work/out2" \
    || fail "the quiet run did not say the archive was already confirmed"
[ "$(calls)" = 1 ] || fail "the quiet run called the CLI again"
[ "$(ledger_lines)" = 5 ] || fail "the quiet run changed the ledger's size"
grep -q '"files_total":0,"archive_total":5,"confirmed":5,"archive_removed":0,"uploaded":"0","skipped":"0","failed":"0"' "$status" \
    || fail "the quiet run's final status is not an empty success"
grep -q "notify low Photo upload finished" "$work/notify.log" \
    || fail "the quiet run was not notified"
grep -q "nothing to upload: all 5 archive files" "$work/notify.log" \
    || fail "the quiet run's notification lacks the reason"
[ "$(cat "$mirror")" = "$mirror_s1" ] || fail "the quiet run touched the mirror-deletion file"

# --- a new file with a space in its name: fed alone, confirmed, ledgered quoted ---
printf 'photo six\n' >"$work/photos/2026/01/p six.jpg"
bash "$script" >"$work/out3" 2>&1
grep -q "starting: 1 files to upload of 6" "$work/out3" \
    || fail "the incremental run did not feed only the new file"
grep -q "(5 confirmed by the ledger)" "$work/out3" \
    || fail "the incremental run did not name the ledger's confirmed count"
[ "$(calls)" = 2 ] || fail "the incremental run made $(calls) CLI calls, not 2"
[ "$(last_call)" = "1 paths" ] || fail "the incremental call carried \"$(last_call)\", not 1 path"
[ "$(ledger_lines)" = 6 ] || fail "the ledger holds $(ledger_lines) records, not 6"
tr '\0' '\n' <"$ledger" | grep -qF 'p six.jpg' || fail "the ledger lost the file with a space in its name"
grep -q '"files_total":1,"archive_total":6,"confirmed":5,"archive_removed":0,"uploaded":"1","skipped":"0"' "$status" \
    || fail "the incremental run's final status is wrong"

# --- a failing upload: notified high, and the failed file stays out of the ledger ---
printf 'photo 6\n' >"$work/photos/2026/01/p6.jpg"
export EXIT_CODE=1
if bash "$script" >"$work/out4" 2>&1; then
    fail "a failing upload run succeeded"
fi
grep -q "failed: exit 1" "$work/out4" || fail "the failure was not reported in the journal"
grep -q "notify high Photo upload failed" "$work/notify.log" || fail "the failure was not notified high"
grep -q "last-errors.log" "$work/notify.log" || fail "the failure notification does not name the error details"
grep -q '"ok":false' "$status" || fail "the status does not record the failure"
grep -q '"files_total":1,"archive_total":7,"confirmed":6,"archive_removed":0,"uploaded":"0","skipped":"0","failed":"1"' "$status" \
    || fail "the failing run's final status is wrong"
grep -q '"files_failed":1' "$live" || fail "the live status does not carry the failed count"
grep -q "failure reasons, most common first" "$work/out4" || fail "the failure reasons did not reach the journal"
grep -q 'error="stub failure"' "$work/out4" || fail "the error reason did not reach the journal"
[ "$(calls)" = 3 ] || fail "the failing run made $(calls) CLI calls, not 3"
[ "$(ledger_lines)" = 6 ] || fail "a failed file entered the ledger ($(ledger_lines) records)"
[ "$(err_lines)" = 1 ] || fail "last-errors.log holds $(err_lines) lines, not 1"

# --- a killed CLI: the successes it did confirm are ledgered, the rest is not ---
# p6 failed last run, so it is fed again next to the new p7; the stub confirms p6 and fails
# on p7, then exits 143 without a summary.
printf 'photo 7\n' >"$work/photos/2026/01/p7.jpg"
export EXIT_CODE=143
export SUMMARY=''
rc=0
bash "$script" >"$work/out5" 2>&1 || rc=$?
[ "$rc" -eq 143 ] || fail "the wrapper exited $rc, not the CLI's 143"
grep -q "notify high Photo upload failed" "$work/notify.log" || fail "the killed run was not notified high"
grep -q '"uploaded":"unknown"' "$status" || fail "the missing summary was not recorded as unknown"
[ "$(ledger_lines)" = 7 ] || fail "the killed run's success did not enter the ledger ($(ledger_lines) records)"
if tr '\0' '\n' <"$ledger" | grep -q 'p7.jpg'; then
    fail "the file the CLI failed on entered the ledger"
fi
[ "$(err_lines)" = 1 ] || fail "the killed run's error line did not reach last-errors.log"
unset SUMMARY

# --- the retry: only the file that never got confirmed is fed again ---
export EXIT_CODE=0
bash "$script" >"$work/out6" 2>&1
grep -q "starting: 1 files to upload of 8" "$work/out6" \
    || fail "the retry did not feed exactly the unconfirmed file"
[ "$(last_call)" = "1 paths" ] || fail "the retry call carried \"$(last_call)\", not 1 path"
grep -q '"files_total":1,"archive_total":8,"confirmed":7,"archive_removed":0,"uploaded":"1","skipped":"0"' "$status" \
    || fail "the retry run's final status is wrong"
[ "$(ledger_lines)" = 8 ] || fail "the ledger holds $(ledger_lines) records after the retry, not 8"
if [ -e "$work/state/last-errors.log" ]; then
    fail "the clean retry run left last-errors.log behind"
fi

# --- a changed file: the stat no longer matches, so it is fed again ---
# The account still has p2's content, so the CLI answers skipped and the wrapper counts it as
# a skip, not an upload.
touch "$work/photos/2026/01/p2.jpg"
bash "$script" >"$work/out7" 2>&1
grep -q "starting: 1 files to upload of 8" "$work/out7" \
    || fail "a changed file was not re-fed"
[ "$(last_call)" = "1 paths" ] || fail "the changed file's call carried \"$(last_call)\", not 1 path"
grep -q '"files_total":1,"archive_total":8,"confirmed":7,"archive_removed":0,"uploaded":"0","skipped":"1"' "$status" \
    || fail "the changed file's skip was not counted as a skip"
[ "$(ledger_lines)" = 8 ] || fail "the ledger's size changed when a file was re-confirmed"

# --- a removed stamp forces a full walk, which rewrites the ledger and re-stamps ---
# Every file is fed again, and every one comes back skipped, because the account still holds
# the whole archive. Nothing was lost, so the mirror-deletion count is 0.
rm -f "$stamp"
bash "$script" >"$work/out8" 2>&1
grep -q "starting: 8 files to upload of 8" "$work/out8" \
    || fail "the forced full walk did not feed every file"
grep -q "(full walk" "$work/out8" || fail "the forced full walk is not marked as one"
[ "$(last_call)" = "8 paths" ] || fail "the full walk call carried \"$(last_call)\", not 8 paths"
grep -q '"files_total":8,"archive_total":8,"confirmed":0,"archive_removed":0,"uploaded":"0","skipped":"8","failed":"0"' "$status" \
    || fail "the full walk's final status is wrong"
[ "$(ledger_lines)" = 8 ] || fail "the full walk left $(ledger_lines) ledger records, not 8"
[ -e "$stamp" ] || fail "the completed full walk did not write the stamp again"
[ "$(cat "$mirror")" = "$(printf '1762839000\t0')" ] \
    || fail "the full walk did not rewrite the mirror-deletion count"

# --- a long archive is split across CLI calls, and the counts are summed across them ---
# The stamp goes first: after the full walk above every file is ledger-confirmed again, and a
# quiet run would call the CLI zero times. The budget fits exactly two of these paths per
# call — two of the longest plus a small margin, but never three — so the batches are two
# files each whatever the temp directory is named. The stub deletes p6 during its first call,
# so the batch that would have carried it drops it instead: the file was walked, so it is
# counted as a matched drop, not as a mirror deletion, and its ledger record survives for the
# next run to report the removal.
rm -f "$stamp"
longest="$work/photos/2026/01/p six.jpg"
export GOTOHP_UPLOAD_ARG_BYTES=$(( (${#longest} + 2) * 2 + 5 ))
export DELETE_ONE="$work/photos/2026/01/p6.jpg"
bash "$script" >"$work/out9" 2>&1
grep -q "1 file(s) vanished since the walk" "$work/out9" \
    || fail "the vanished file was not reported"
[ "$(calls)" = 11 ] || fail "the budgeted run made $(calls) CLI calls in total, not 11 (7 earlier + 4 batches)"
[ "$(last_call)" = "1 paths" ] || fail "the last batch carried \"$(last_call)\", not 1 path"
grep -q '"files_total":8,"archive_total":8,"confirmed":0,"archive_removed":0,"uploaded":"0","skipped":"7","failed":"0"' "$status" \
    || fail "the counts were not summed across the batches"
[ "$(ledger_lines)" = 8 ] || fail "the budgeted run left $(ledger_lines) ledger records, not 8"
grep -q "notify low Photo upload finished" "$work/notify.log" \
    || fail "the budgeted run was not notified"
[ "$(cat "$mirror")" = "$(printf '1762839000\t0')" ] \
    || fail "the dropped file was counted as a mirror deletion"
unset GOTOHP_UPLOAD_ARG_BYTES DELETE_ONE

# --- a file deleted from the archive: reported once as a removal, then dropped ---
# p6 was deleted mid-run above, so the ledger still holds it but the walk no longer sees it:
# this plain run counts one archive removal — the data-loss canary — and the ledger it
# rewrites no longer carries the file, so the next run reports nothing.
bash "$script" >"$work/out10" 2>&1
grep -q "nothing to upload: all 7 archive files are already confirmed" "$work/out10" \
    || fail "the removal run did not see the shrunk archive"
[ "$(calls)" = 11 ] || fail "the removal run called the CLI again"
grep -q '"files_total":0,"archive_total":7,"confirmed":7,"archive_removed":1,"uploaded":"0","skipped":"0","failed":"0"' "$status" \
    || fail "the archive removal was not reported in the status"
[ "$(ledger_lines)" = 7 ] || fail "the removed file stayed in the ledger ($(ledger_lines) records)"
[ "$(cat "$mirror")" = "$mirror_s1" ] || fail "an incremental run touched the mirror-deletion file"

# --- the account lost a file: the full walk re-uploads it and counts one mirror deletion ---
# p3 is removed from the pretend account and p8 is new, so the full walk uploads exactly those
# two and skips the other six. Seven files were ledger-matched and six came back skipped, so
# the mirror-deletion count is 1.
rm -f "$stamp"
printf 'photo 8\n' >"$work/photos/2026/01/p8.jpg"
grep -vF "$work/photos/2026/01/p3.jpg" "$STUB_REMOTE" >"$work/remote.tmp"
mv "$work/remote.tmp" "$STUB_REMOTE"
bash "$script" >"$work/out11" 2>&1
grep -q "starting: 8 files to upload of 8" "$work/out11" \
    || fail "the mirror-deletion walk did not feed every file"
grep -q '"files_total":8,"archive_total":8,"confirmed":0,"archive_removed":0,"uploaded":"2","skipped":"6","failed":"0"' "$status" \
    || fail "the mirror-deletion walk's final status is wrong"
[ "$(ledger_lines)" = 8 ] || fail "the mirror-deletion walk left $(ledger_lines) ledger records, not 8"
[ -e "$stamp" ] || fail "the mirror-deletion walk did not write the stamp again"
[ "$(cat "$mirror")" = "$(printf '1762839000\t1')" ] \
    || fail "the lost file was not counted as a mirror deletion"
[ "$(calls)" = 12 ] || fail "the mirror-deletion walk made $(calls) CLI calls in total, not 12"

# --- the mirror knowledge survives the incremental weeks between full walks ---
bash "$script" >"$work/out12" 2>&1
grep -q "nothing to upload: all 8 archive files are already confirmed" "$work/out12" \
    || fail "the quiet run after the walk did not see the whole archive confirmed"
[ "$(calls)" = 12 ] || fail "the quiet run called the CLI again"
grep -q '"files_total":0,"archive_total":8,"confirmed":8,"archive_removed":0,"uploaded":"0","skipped":"0","failed":"0"' "$status" \
    || fail "the quiet run's final status is wrong"
[ "$(ledger_lines)" = 8 ] || fail "the quiet run changed the ledger's size"
[ "$(cat "$mirror")" = "$(printf '1762839000\t1')" ] \
    || fail "the incremental run lost the mirror-deletion knowledge"

# --- a summary claiming more skips than fed confirmed files clamps to zero ---
# A counters-disagree run must not write a negative deletion count: the stub's summary claims
# nine skips for eight fed files, and the raw arithmetic (8 matched, 9 skipped) would go
# below zero.
rm -f "$stamp"
export SUMMARY='{"total":8,"succeeded":0,"failed":0,"skipped":9}'
bash "$script" >"$work/out13" 2>&1
grep -q '"files_total":8,"archive_total":8,"confirmed":0,"archive_removed":0,"uploaded":"0","skipped":"9","failed":"0"' "$status" \
    || fail "the clamped run's final status is wrong"
[ "$(cat "$mirror")" = "$(printf '1762839000\t0')" ] \
    || fail "the impossible skip count was not clamped to zero"
[ "$(ledger_lines)" = 8 ] || fail "the clamped run left $(ledger_lines) ledger records, not 8"
[ "$(calls)" = 13 ] || fail "the clamped run made $(calls) CLI calls in total, not 13"
unset SUMMARY

# --- a full walk that sees no skips writes no mirror-deletion report ---
# The skip count is what tells a re-offer of confirmed content from a lost file: while the
# account's hash check answers nothing, every confirmed file comes back as an upload that
# dedups against the item already there, and the deletion arithmetic would report the whole
# ledger as gone. The stub's account is emptied, so every file comes back as an upload and
# no skip is seen: the walk still completes and stamps, but the previous report — marked
# here with a sentinel value — must survive untouched.
rm -f "$stamp"
mv "$STUB_REMOTE" "$work/remote.saved"
: > "$STUB_REMOTE"
printf '999\t42\n' >"$mirror"
export EXIT_CODE=0
bash "$script" >"$work/out13b" 2>&1
grep -q "starting: 8 files to upload of 8" "$work/out13b" \
    || fail "the zero-skip walk did not feed every file"
grep -q '"files_total":8,"archive_total":8,"confirmed":0,"archive_removed":0,"uploaded":"8","skipped":"0","failed":"0"' "$status" \
    || fail "the zero-skip walk's final status is wrong"
[ "$(cat "$mirror")" = "$(printf '999\t42')" ] \
    || fail "the zero-skip walk wrote a mirror-deletion report"
[ -e "$stamp" ] || fail "the zero-skip walk did not write the stamp"
[ "$(ledger_lines)" = 8 ] || fail "the zero-skip walk changed the ledger's size ($(ledger_lines) records)"
mv "$work/remote.saved" "$STUB_REMOTE"
[ "$(calls)" = 14 ] || fail "the zero-skip walk made $(calls) CLI calls in total, not 14"

# --- a failed batch does not stop the remaining batches, and the stamp survives failures ---
# The stamp is removed so this is a full walk, and the budget is shrunk so the eight files
# split into four batches of two. The stub fails the last path of every call, so every batch
# fails — and every batch must still run: the old wrapper stopped at the first failure and
# threw away the rest of the walk. The four failed files are ones the ledger already
# confirmed, so their entries stay (the account has the content; the re-offer merely
# failed), the stamp is written because the walk covered the archive, and the
# mirror-deletion count subtracts the failures instead of counting them as deletions.
rm -f "$stamp"
longest="$work/photos/2026/01/p six.jpg"
export GOTOHP_UPLOAD_ARG_BYTES=$(( (${#longest} + 2) * 2 + 5 ))
export EXIT_CODE=1
if bash "$script" >"$work/out14" 2>&1; then
    fail "a full walk with failing batches succeeded"
fi
grep -q "starting: 8 files to upload of 8" "$work/out14" \
    || fail "the failed full walk did not feed every file"
grep -q "failure reasons, most common first" "$work/out14" \
    || fail "the failed full walk did not tally the failure reasons"
grep -q 'error="stub failure"' "$work/out14" || fail "the error reason did not reach the journal"
[ "$(calls)" = 18 ] || fail "the failed full walk made $(calls) CLI calls in total, not 18 (14 earlier + 4 batches)"
[ "$(last_call)" = "2 paths" ] || fail "the last batch did not run: it carried \"$(last_call)\", not 2 paths"
grep -q '"files_total":8,"archive_total":8,"confirmed":0,"archive_removed":0,"uploaded":"0","skipped":"4","failed":"4"' "$status" \
    || fail "the failed full walk's final status is wrong"
[ "$(ledger_lines)" = 8 ] || fail "the failed full walk changed the ledger's size ($(ledger_lines) records)"
[ -e "$stamp" ] || fail "a full walk with failed files did not write the stamp"
[ "$(cat "$mirror")" = "$(printf '1762839000\t0')" ] \
    || fail "the failed files were counted as mirror deletions"
[ "$(err_lines)" = 4 ] || fail "last-errors.log holds $(err_lines) lines, not 4"
unset GOTOHP_UPLOAD_ARG_BYTES

# --- a failed re-offer of confirmed content does not un-confirm it ---
# The four files failed above, but the ledger already held them: the account has the
# content, and a transient CLI error does not change that. The next run therefore feeds
# nothing — the monthly full walk is what re-checks them — and it removes the stale
# last-errors.log on its way.
export EXIT_CODE=0
bash "$script" >"$work/out15" 2>&1
grep -q "nothing to upload: all 8 archive files are already confirmed" "$work/out15" \
    || fail "the run after the failed walk re-fed files the ledger still confirmed"
[ "$(calls)" = 18 ] || fail "the quiet run after the failed walk called the CLI"
if [ -e "$work/state/last-errors.log" ]; then
    fail "the clean run left last-errors.log behind"
fi

# --- a file the ledger never confirmed is retried after its batch failed ---
# p9 and p10 are new (no ledger entry), and the stub fails exactly those two paths. The run
# fails, the stamp is still written — the walk covered the archive — and the ledger stays at
# 8: a failed file the ledger never confirmed must not enter it. The next run then feeds
# exactly those two, as a short incremental run, and they upload.
printf 'photo 9\n' >"$work/photos/2026/01/p9.jpg"
printf 'photo 10\n' >"$work/photos/2026/01/p10.jpg"
rm -f "$stamp"
printf '%s\n%s\n' "$work/photos/2026/01/p9.jpg" "$work/photos/2026/01/p10.jpg" >"$work/fail-paths"
export FAIL_PATHS="$work/fail-paths"
export EXIT_CODE=1
if bash "$script" >"$work/out16" 2>&1; then
    fail "a run with failing new files succeeded"
fi
grep -q "starting: 10 files to upload of 10" "$work/out16" \
    || fail "the failed walk with new files did not feed every file"
grep -q '"files_total":10,"archive_total":10,"confirmed":0,"archive_removed":0,"uploaded":"0","skipped":"8","failed":"2"' "$status" \
    || fail "the failed walk with new files' final status is wrong"
[ "$(calls)" = 19 ] || fail "the failed walk with new files made $(calls) CLI calls in total, not 19"
[ "$(ledger_lines)" = 8 ] || fail "a failed never-confirmed file entered the ledger ($(ledger_lines) records)"
[ -e "$stamp" ] || fail "the failed walk with new files did not write the stamp"
[ "$(cat "$mirror")" = "$(printf '1762839000\t0')" ] \
    || fail "the failed walk with new files wrote a wrong mirror-deletion count"

export EXIT_CODE=0
unset FAIL_PATHS
bash "$script" >"$work/out17" 2>&1
grep -q "starting: 2 files to upload of 10" "$work/out17" \
    || fail "the retry after the failed walk did not feed exactly the two failed files"
grep -q '"files_total":2,"archive_total":10,"confirmed":8,"archive_removed":0,"uploaded":"2","skipped":"0","failed":"0"' "$status" \
    || fail "the retry's final status is wrong"
[ "$(calls)" = 20 ] || fail "the retry made $(calls) CLI calls in total, not 20"
[ "$(ledger_lines)" = 10 ] || fail "the ledger holds $(ledger_lines) records after the retry, not 10"
if [ -e "$work/state/last-errors.log" ]; then
    fail "the clean retry left last-errors.log behind"
fi

# --- the probe: confirmed files ride along, and a skip marks the hash check as answering ---
# Every incremental run re-offers a few ledger-confirmed files on top of the feed. The stub
# models a working hash check: a file the account still has comes back skipped. A skip among
# the probes is logged, marked, and triggers nothing — a walk is never scheduled, it only
# runs on a missing stamp. The probes are reclassified from confirmed to fed so the totals
# stay honest.
export GOTOHP_UPLOAD_PROBE_COUNT=3
export EXIT_CODE=0
bash "$script" >"$work/out18" 2>&1
grep -q "starting: 3 files to upload of 10" "$work/out18" \
    || fail "the probe run did not feed the probe files"
grep -q "(7 confirmed by the ledger)" "$work/out18" \
    || fail "the probe run did not reclassify the probes out of the confirmed count"
grep -q "the account hash check answered" "$work/out18" \
    || fail "the skipped probe did not log that the hash check answered"
grep -q '"files_total":3,"archive_total":10,"confirmed":7,"archive_removed":0,"uploaded":"0","skipped":"3","failed":"0"' "$status" \
    || fail "the probe run's final status is wrong"
[ -e "$probe" ] || fail "the skipped probe did not mark the hash check as answering"
[ "$(calls)" = 21 ] || fail "the probe run made $(calls) CLI calls in total, not 21"
[ "$(ledger_lines)" = 10 ] || fail "the probe run changed the ledger's size ($(ledger_lines) records)"

# --- a probe that sees no skips leaves no marker ---
# The stub's account is emptied, so every probe comes back as an upload — what the quota
# refusal really does at any feed rate above it. No skip, no marker, no journal line; a run
# that feeds nothing but probes still exercises the check every week.
rm -f "$probe"
: > "$STUB_REMOTE"
bash "$script" >"$work/out20" 2>&1
grep -q "starting: 3 files to upload of 10" "$work/out20" \
    || fail "the probe run with a silent hash check did not feed the probe"
grep -q '"files_total":3,"archive_total":10,"confirmed":7,"archive_removed":0,"uploaded":"3","skipped":"0","failed":"0"' "$status" \
    || fail "the silent-check probe run's final status is wrong"
if [ -e "$probe" ]; then
    fail "a probe with no skips marked the hash check as answering"
fi
if grep -q "hash check answered" "$work/out20"; then
    fail "a probe with no skips logged that the hash check answered"
fi
[ "$(calls)" = 22 ] || fail "the silent-check probe run made $(calls) CLI calls in total, not 22"

# --- the run cap: a run stops feeding mid-call and ends cleanly ---
# The clock is frozen everywhere else, so these two scenarios swap in a date stub whose
# epoch advances ten minutes per +%s call: the 25-minute cap then fires within a couple of
# one-second ticks. Each scenario resets the counter first, so the fire point stays
# deterministic. The stub holds before its second result line ($STUB_RELEASE_MID), so
# exactly one file's result exists when the cap kills the call — the ledger must hold that
# one and not the rest, the run must exit 0, and the summary counts must read unknown,
# because a killed call never prints one. A watchdog releases the stub if the cap fails to
# fire, so a regression fails the assertions instead of hanging the suite.
cat >"$work/bin/date" <<'EOF'
#!/bin/bash
case "${1:-}" in
    +%Y-*) echo '2026-11-11T05:30:00' ;;
    +%s) n="$(cat "$CAP_TICKS" 2>/dev/null)"; n="${n:-0}"
         printf '%s\n' $(( 1762839000 + n * 600 ))
         echo $(( n + 1 )) >"$CAP_TICKS" ;;
    -d) case "$2" in
            @*) echo 12:34 ;;
            *) echo 1762839000 ;;
        esac ;;
    *) exec /bin/date "$@" ;;
esac
EOF
export CAP_TICKS="$work/cap-ticks"

printf 'photo 11\n' >"$work/photos/2026/01/p11.jpg"
printf 'photo 12\n' >"$work/photos/2026/01/p12.jpg"
export GOTOHP_UPLOAD_PROBE_COUNT=0
export STUB_RELEASE_MID=1
rm -f "$RELEASE" "$CAP_TICKS"
bash "$script" >"$work/out21" 2>&1 &
wpid=$!
( /bin/sleep 20 && touch "$RELEASE" ) &
wdog=$!
for _ in $(seq 1 100); do
    grep -q '"files_done":1' "$live" 2>/dev/null && break
    /bin/sleep 0.1
done
grep -q '"files_done":1' "$live" || fail "the capped run's first file was not counted"
wait "$wpid" || { cat "$work/out21"; fail "the capped run exited nonzero"; }
kill "$wdog" 2>/dev/null || true
grep -q "run cap of 25 minute" "$work/out21" \
    || fail "the cap firing is missing from the journal"
grep -q "capped: offered 1 of 2 files" "$work/out21" \
    || fail "the capped summary is missing from the journal"
grep -q "stopped by the run cap" "$work/notify.log" \
    || fail "the capped run was not notified"
grep -q '"files_total":2,"archive_total":12,"confirmed":10,"archive_removed":0,"uploaded":"unknown","skipped":"unknown","failed":"unknown"' "$status" \
    || fail "the capped run's final status does not read unknown where the summary is missing"
[ "$(ledger_lines)" = 11 ] || fail "the capped run left $(ledger_lines) ledger records, not 11"
tr '\0' '\n' <"$ledger" | grep -q '/photos/2026/01/p11.jpg' \
    || fail "the capped run did not ledger the file it confirmed"
if tr '\0' '\n' <"$ledger" | grep -q '/photos/2026/01/p12.jpg'; then
    fail "the capped run ledgered a file whose result never arrived"
fi
[ "$(calls)" = 23 ] || fail "the capped run made $(calls) CLI calls in total, not 23"

# --- the probes lead the feed, so a capped run still probes ---
# The ledger's files go into the stub's account, so every probe comes back skipped, and the
# cap fires before the second file is offered. The one result the run sees must then be a
# probe's — which is only possible if the probes are offered first: with them appended to
# the tail, the first offered file would be p12, an upload, and it would join both the
# pretend account and the ledger.
export GOTOHP_UPLOAD_PROBE_COUNT=3
tr '\0' '\n' <"$ledger" | awk 'NR % 3 == 0' | while IFS= read -r f; do
    grep -qxF "$f" "$STUB_REMOTE" || printf '%s\n' "$f" >>"$STUB_REMOTE"
done
printf 'photo 13\n' >"$work/photos/2026/01/p13.jpg"
rm -f "$RELEASE" "$CAP_TICKS"
bash "$script" >"$work/out22" 2>&1 &
wpid=$!
( /bin/sleep 20 && touch "$RELEASE" ) &
wdog=$!
for _ in $(seq 1 100); do
    grep -q '"files_done":1' "$live" 2>/dev/null && break
    /bin/sleep 0.1
done
grep -q '"files_done":1' "$live" || fail "the capped probe run's first file was not counted"
wait "$wpid" || { cat "$work/out22"; fail "the capped probe run exited nonzero"; }
kill "$wdog" 2>/dev/null || true
grep -q "run cap of 25 minute" "$work/out22" \
    || fail "the probe run's cap firing is missing from the journal"
grep -q "starting: 5 files to upload of 13" "$work/out22" \
    || fail "the probe run's feed did not lead with the probes and the two new files"
[ "$(ledger_lines)" = 11 ] || fail "the capped probe run changed the ledger's size ($(ledger_lines) records)"
if tr '\0' '\n' <"$ledger" | grep -qE '/photos/2026/01/p1[23].jpg'; then
    fail "the capped probe run ledgered a file offered after the probe"
fi
if grep -qxF "$work/photos/2026/01/p12.jpg" "$STUB_REMOTE"; then
    fail "the capped probe run's first offered file was not a probe"
fi
grep -q '"files_total":5,"archive_total":13,"confirmed":8,"archive_removed":0,"uploaded":"unknown","skipped":"unknown","failed":"unknown"' "$status" \
    || fail "the capped probe run's final status is wrong"
[ "$(calls)" = 24 ] || fail "the capped probe run made $(calls) CLI calls in total, not 24"
unset STUB_RELEASE_MID

echo "PASS gotohp-upload"
