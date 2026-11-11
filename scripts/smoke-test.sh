#!/usr/bin/env bash
# Checks a built image without booting it. Prints one PASS or FAIL line per check,
# and exits non-zero if any check fails or the image can't be run. CI runs it
# before anything is published, so a failing image never reaches the server.
#
# Usage: scripts/smoke-test.sh <image>
set -uo pipefail

image="${1:?usage: smoke-test.sh <image>}"
results="$(mktemp)"
trap 'rm -f "$results"' EXIT

# The checks run inside the image. Each prints PASS or FAIL, with the last lines
# of output on failure. HOMELAB_SCOPE is the registry path of the image being
# built, so the signature policy can be checked against it.
if ! docker run --rm -i -e HOMELAB_SCOPE="${HOMELAB_SCOPE:-ghcr.io/shivaism/homelab-os}" \
    --entrypoint /bin/sh "$image" -s > "$results" 2>&1 <<'CHECKS'
# A function's result is only its last command's status, so a failing grep or test in
# the middle of a check is swallowed and the check passes vacuously. The check runs in
# a subshell with set -e set explicitly. Its status is read outside an if, because a
# shell ignores set -e in an if condition, including in the subshell (bash does this).
set -eu
check() {
    name="$1"; shift
    set +e
    out="$( (set -e; "$@") 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        echo "PASS $name"
    else
        echo "FAIL $name: $(printf '%s' "$out" | tail -n 3 | tr '\n' ' ')"
    fi
}

# Every tool the server or the photo workflow runs.
for tool in sshd chronyd exiftool vipsthumbnail ffmpegthumbnailer restic rclone \
            sqlite3 podman sudo python3 jq git curl tar bootc msmtp gotohp-cli mkfs.exfat; do
    check "tool $tool" command -v "$tool"
done

# sshd accepts the config, including the homelab drop-in.
check_sshd() {
    mkdir -p /run/sshd
    ssh-keygen -q -t ed25519 -N '' -f /tmp/smoke_hostkey
    sshd -t -o HostKey=/tmp/smoke_hostkey
}
check "sshd config" check_sshd

# Units we ship parse and their dependencies resolve.
check_units() {
    systemd-analyze verify \
        /etc/systemd/system/photos-review.service \
        /etc/systemd/system/homelab-photos-ingest.service \
        /etc/systemd/system/homelab-photos-ingest.timer \
        /etc/systemd/system/homelab-photos-ingest.path \
        /etc/systemd/system/homelab-data-dirs.service \
        /etc/systemd/system/homelab-creds-sync.service \
        /etc/systemd/system/var-srv-data.mount \
        /etc/systemd/system/homelab-health.service \
        /etc/systemd/system/homelab-health.timer \
        /etc/systemd/system/homelab-digest.service \
        /etc/systemd/system/homelab-digest.timer \
        /etc/systemd/system/homelab-boot-report.service \
        /etc/systemd/system/homelab-upgrade-verify.service \
        /etc/systemd/system/beszel-agent.service \
        /etc/systemd/system/homelab-caddy-config.service \
        /etc/systemd/system/homelab-caddy-creds.service \
        /etc/systemd/system/homelab-restic-backup.service \
        /etc/systemd/system/homelab-restic-backup.timer \
        /etc/systemd/system/homelab-restic-check.service \
        /etc/systemd/system/homelab-restic-check.timer \
        /etc/systemd/system/homelab-vaultwarden-dump.service \
        /etc/systemd/system/homelab-vaultwarden-dump.timer \
        /etc/systemd/system/homelab-router-backup.service \
        /etc/systemd/system/homelab-router-backup.timer \
        /etc/systemd/system/homelab-router-drift.service \
        /etc/systemd/system/homelab-router-drift.timer \
        /etc/systemd/system/bootc-fetch-apply-updates.timer \
        /etc/systemd/system/homelab-drive-sync.service \
        /etc/systemd/system/homelab-drive-sync.timer \
        /etc/systemd/system/homelab-drive-watch.service \
        /etc/systemd/system/homelab-drive-changes.service \
        /etc/systemd/system/homelab-drive-changes.timer \
        /etc/systemd/system/homelab-drive-sync.path \
        /etc/systemd/system/github-export.service \
        /etc/systemd/system/github-export.timer \
        /etc/systemd/system/homelab-gotohp-update.service \
        /etc/systemd/system/homelab-gotohp-update.timer \
        /etc/systemd/system/homelab-gotohp-upload.service \
        /etc/systemd/system/homelab-gotohp-upload.timer
}
check "unit files" check_units
check "creds key sync" bash -n /usr/libexec/homelab/creds-key-sync

# The photo service user and its group membership are defined. The image's
# passwd and group files are copied first, so the membership of shiva resolves.
# The pinned UIDs are asserted too: dynamic users are allocated from the system
# pool downwards, and if one ever took 901 or 902 first, caddy and vaultwarden
# would silently get other UIDs, and their quadlet directories would never match.
check_sysusers() {
    rm -rf /tmp/smoke_root && mkdir -p /tmp/smoke_root/etc
    cp /etc/passwd /etc/group /tmp/smoke_root/etc/
    systemd-sysusers --root=/tmp/smoke_root /usr/lib/sysusers.d/homelab.conf
    grep -q '^photos:' /tmp/smoke_root/etc/passwd
    grep -q '^photos:.*shiva' /tmp/smoke_root/etc/group
    grep -q '^docs-sync:' /tmp/smoke_root/etc/passwd
    grep -q '^docs-sync:.*shiva' /tmp/smoke_root/etc/group
    grep -q '^caddy:[^:]*:901:' /tmp/smoke_root/etc/passwd
    grep -q '^vaultwarden:[^:]*:902:' /tmp/smoke_root/etc/passwd
    grep -q '^beszel:[^:]*:903:' /tmp/smoke_root/etc/passwd
}
check "service users" check_sysusers

# The caddy user's subordinate ID range, needed for its rootless containers.
check_subuid() {
    grep -q '^caddy:2000000:65536$' /etc/subuid
    grep -q '^caddy:2000000:65536$' /etc/subgid
}
check "subuid range" check_subuid

# The caddy quadlet becomes a systemd unit only at boot, so a broken one fails
# late. quadlet ignores file arguments and scans its unit dirs, and as root it
# skips the per-user subdirectories, so the quadlet is checked from a copy in
# the system dir. --dryrun prints the generated unit to stdout.
check_quadlet() {
    quadlet="$(command -v quadlet 2>/dev/null || true)"
    [ -x "$quadlet" ] || quadlet=/usr/lib/systemd/system-generators/quadlet
    [ -x "$quadlet" ] || quadlet=/usr/libexec/podman/quadlet
    cp /etc/containers/systemd/users/901/caddy.container /etc/containers/systemd/caddy-smoke.container
    # if, not "$?" after the fact: set -e would abort before rc was captured.
    if "$quadlet" --dryrun | grep -q 'ExecStart=.*podman'; then
        rc=0
    else
        rc=1
    fi
    rm -f /etc/containers/systemd/caddy-smoke.container
    return "$rc"
}
check "caddy quadlet" check_quadlet

# The photo scripts are installed and parse.
check_scripts() {
    bash -n /usr/bin/photos-ingest
    python3 -c 'import ast; ast.parse(open("/usr/libexec/homelab/photos-review").read())'
    test -f /usr/share/homelab/photos-review/index.html
}
check "photo scripts" check_scripts

# The .review and manifest files are JSON-lines, so any file name round-trips.
# Exercise photos-ingest's parsing with a file name that holds spaces and a
# newline: it must be recognised as an already-archived duplicate.
check_ingest_formats() {
    # photos-ingest switches to the photos user when run as root, so the user
    # must exist here and own the tree it writes to.
    getent passwd photos >/dev/null || useradd photos
    root=/tmp/ingest_root
    scratch="$root/Scratch/Photos"
    rm -rf "$root" && mkdir -p "$scratch/Inbox" "$scratch/Outbox" "$root/2024/01"
    name="$(printf 'a  b\nc.jpg')"
    printf 'x' > "$scratch/Inbox/$name"
    printf 'x' > "$root/2024/01/$name"
    # photos-ingest skips files modified in the last minute, so age the file.
    touch -d '1 hour ago' "$scratch/Inbox/$name"
    sha="$(sha256sum < "$scratch/Inbox/$name" | cut -d' ' -f1)"
    printf '{"reviewed":"%s","orig":"%s","name":"a  b\\nc.jpg"}\n' "$sha" "$sha" > "$scratch/.review"
    printf '{"orig":"%s","sha":"%s","rel":"2024/01/a  b\\nc.jpg"}\n' "$sha" "$sha" > "$scratch/manifest"
    chown -R photos "$root"
    # Capture, don't pipe: in a pipeline the status is grep's, so an ingest that
    # printed the duplicate line and then crashed would pass.
    out="$(PHOTOS_ROOT=$root PHOTOS_SCRATCH=$scratch /usr/bin/photos-ingest --dry-run 2>&1)"
    printf '%s' "$out" | grep -q 'duplicate, removing'
}
check "photo data formats" check_ingest_formats

# greenboot is a package of services and scripts, not a command, so check the package.
check "greenboot package" rpm -q greenboot

# The greenboot checks are installed, executable, and parse: a typo here fails every
# boot and rolls the server back, so it must be caught before the image is published.
check_greenboot() {
    test -x /etc/greenboot/check/required.d/50-homelab-services.sh
    bash -n /etc/greenboot/check/required.d/50-homelab-services.sh
    # The drop-in gives the checks the start budget their waits need; without it the
    # stock 90s limit kills them mid-run on a slow boot.
    test -f /etc/systemd/system/greenboot-healthcheck.service.d/homelab.conf
}
check "greenboot checks" check_greenboot

# smartd monitors every drive with our schedule, and its alert script is installed.
# No drives exist in CI, so this checks the config text, not a live run.
check_smart() {
    grep -q '^DEVICESCAN .*-s (S/../../1/04|S/../../2/04|S/../../3/04|S/../../4/04|S/../../5/04|S/../../6/04|L/../../7/04)' /etc/smartd.conf
    grep -q '^/dev/' /usr/share/homelab/health/expected-drives
    test -x /usr/libexec/homelab/smart-notify
    bash -n /usr/libexec/homelab/smart-notify
}
check "smartd config" check_smart

# The monitoring scripts are installed and parse, and the files they read exist.
check_monitoring() {
    for script in /usr/libexec/homelab/homelab-notify /usr/libexec/homelab/homelab-health \
                  /usr/libexec/homelab/homelab-digest /usr/libexec/homelab/homelab-boot-report \
                  /usr/libexec/homelab/caddy-prepare \
                  /usr/libexec/homelab/backup-succeeded /etc/greenboot/red.d/50-homelab-boot-failed; do
        test -x "$script"
        bash -n "$script"
    done
    test -f /usr/share/homelab/health/expected-backups
    test -f /usr/share/homelab/health/expected-drives
    test -f /usr/share/homelab/health/probes
    test -s /usr/share/homelab/health/cert-host
    test -f /usr/share/homelab/mail/msmtprc.example
    test -f /usr/lib/tmpfiles.d/homelab-dirs.conf
    test -f /usr/share/homelab/restic-excludes
}
check "monitoring scripts" check_monitoring

# The signature policy parses, names the image being published, and the public
# key it names is in the image. Without the key, every pull would fail, so the
# build must catch this. HOMELAB_SCOPE is the registry path of the image; if
# the repository is renamed, the policy must be updated in the same change.
check_signing() {
    python3 - "$HOMELAB_SCOPE" <<'PYEOF'
import json, sys
scope = sys.argv[1]
scopes = json.load(open("/etc/containers/policy.json"))["transports"]["docker"]
if scope not in scopes:
    sys.exit(f"policy.json has no scope for {scope}")
rule = scopes[scope][0]
if rule.get("type") != "sigstoreSigned":
    sys.exit(f"{scope} is not sigstoreSigned in policy.json")
key = rule.get("keyPath", "")
try:
    data = open(key, "rb").read()
except OSError as exc:
    sys.exit(f"cannot read {key}: {exc}")
if b"BEGIN PUBLIC KEY" not in data:
    sys.exit(f"{key} is not a public key")
PYEOF
}
check "signature policy" check_signing

# The automation account exists, its key is in the image, and its sudo rules parse.
check_agent() {
    grep -q '^u agent 1001 ' /usr/lib/sysusers.d/homelab.conf
    test -s /usr/share/homelab/ssh/authorized_keys/agent
    test -x /usr/libexec/homelab/agent-journal
    bash -n /usr/libexec/homelab/agent-journal
    visudo -cf /etc/sudoers.d/agent
}
check "automation account" check_agent

# Vaultwarden: the user, its quadlet, and the signup script are present and parse.
# The quadlet gets the same dry-run as caddy's: it only becomes a unit at boot, so
# a broken one must fail here.
check_vaultwarden() {
    grep -q '^u vaultwarden 902 ' /usr/lib/sysusers.d/homelab.conf
    test -s /etc/containers/systemd/users/902/vaultwarden.container
    quadlet="$(command -v quadlet 2>/dev/null || true)"
    [ -x "$quadlet" ] || quadlet=/usr/lib/systemd/system-generators/quadlet
    [ -x "$quadlet" ] || quadlet=/usr/libexec/podman/quadlet
    cp /etc/containers/systemd/users/902/vaultwarden.container /etc/containers/systemd/vaultwarden-smoke.container
    if "$quadlet" --dryrun | grep -q 'ExecStart=.*podman'; then
        rc=0
    else
        rc=1
    fi
    rm -f /etc/containers/systemd/vaultwarden-smoke.container
    return "$rc"
}
check "vaultwarden units" check_vaultwarden

# Beszel: the hub's quadlet parses as a unit, and the agent binary is installed where its unit
# runs it. The agent is checked against the release checksum at build time, so a file here is enough.
check_beszel() {
    grep -q '^u beszel 903 ' /usr/lib/sysusers.d/homelab.conf
    test -s /etc/containers/systemd/users/903/beszel.container
    test -x /usr/bin/beszel-agent
    quadlet="$(command -v quadlet 2>/dev/null || true)"
    [ -x "$quadlet" ] || quadlet=/usr/lib/systemd/system-generators/quadlet
    [ -x "$quadlet" ] || quadlet=/usr/libexec/podman/quadlet
    cp /etc/containers/systemd/users/903/beszel.container /etc/containers/systemd/beszel-smoke.container
    if "$quadlet" --dryrun | grep -q 'ExecStart=.*podman'; then
        rc=0
    else
        rc=1
    fi
    rm -f /etc/containers/systemd/beszel-smoke.container
    return "$rc"
}
check "beszel units" check_beszel

check "vaultwarden dump" bash -n /usr/libexec/homelab/vaultwarden-dump
check "restic backup" bash -n /usr/libexec/homelab/restic-backup
check "router backup" bash -n /usr/libexec/homelab/router-backup
check "router drift" bash -n /usr/libexec/homelab/router-drift
check "drive sync" bash -n /usr/libexec/homelab/drive-sync
check "drive watch" bash -n /usr/libexec/homelab/drive-watch
check "drive changes" bash -n /usr/libexec/homelab/drive-changes
check "gotohp upload" bash -n /usr/libexec/homelab/gotohp-upload
check "gotohp update" bash -n /usr/libexec/homelab/gotohp-update
check "cold backup" bash -n /usr/bin/cold-backup
check "photo index" test -x /usr/bin/photos-index
check "inotify" command -v inotifywait
check "rsync" command -v rsync

# The GitHub repo export is installed, parses, and its units are listed in
# check_units above.
check_github_export() {
    bash -n /usr/libexec/homelab/github-export
    test -x /usr/libexec/homelab/github-export
}
check "github export" check_github_export

# The upgrade helper is installed and parses.
check "upgrade helper" bash -n /usr/libexec/homelab/homelab-upgrade
check "upgrade verify" bash -n /usr/libexec/homelab/homelab-upgrade-verify
check "upgrade command link" test "$(readlink /usr/bin/homelab-upgrade)" = /usr/libexec/homelab/homelab-upgrade

# /boot is a plain bind mount, not an automount. The automount is masked, because it
# drops staged upgrades at shutdown (see the README, Automatic upgrades).
check_boot_mask() {
    test -L /etc/systemd/system/boot.automount
    test "$(readlink /etc/systemd/system/boot.automount)" = /dev/null
}
check "boot automount masked" check_boot_mask

# Samba shares the documents, the photo archive and the scratch area, and the phone's login
# exists and is in the photos group. Samba's own check can't run here: its config includes a
# host file that the image doesn't have.
check_samba() {
    grep -q '^\[Documents\]' /etc/samba/smb.conf
    grep -q '^\[Photos\]' /etc/samba/smb.conf
    grep -q '^\[Scratch\]' /etc/samba/smb.conf
    grep -q '^u foldersync - ' /usr/lib/sysusers.d/homelab.conf
    grep -q '^m foldersync photos' /usr/lib/sysusers.d/homelab.conf
    test -f /etc/systemd/system/smb.service.d/homelab.conf
}
check "samba shares" check_samba
CHECKS
then
    echo "FAIL container: the image could not be run" >> "$results"
fi

cat "$results"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
        echo "### Smoke test"
        echo '```'
        cat "$results"
        echo '```'
    } >> "$GITHUB_STEP_SUMMARY"
fi

# Fail on any FAIL line, and on an empty result, which means nothing ran.
if [ ! -s "$results" ] || grep -q '^FAIL' "$results"; then
    exit 1
fi
