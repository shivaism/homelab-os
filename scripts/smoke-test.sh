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
# of output on failure.
if ! docker run --rm -i --entrypoint /bin/sh "$image" -s > "$results" 2>&1 <<'CHECKS'
check() {
    name="$1"; shift
    if out="$("$@" 2>&1)"; then
        echo "PASS $name"
    else
        echo "FAIL $name: $(printf '%s' "$out" | tail -n 3 | tr '\n' ' ')"
    fi
}

# Every tool the server or the photo workflow runs.
for tool in sshd chronyd exiftool vipsthumbnail ffmpegthumbnailer restic rclone \
            sqlite3 podman sudo python3 jq bootc msmtp; do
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
        /etc/systemd/system/homelab-data-dirs.service \
        /etc/systemd/system/var-srv-data.mount \
        /etc/systemd/system/homelab-health.service \
        /etc/systemd/system/homelab-health.timer \
        /etc/systemd/system/homelab-digest.service \
        /etc/systemd/system/homelab-digest.timer \
        /etc/systemd/system/homelab-boot-report.service
}
check "unit files" check_units

# The photo service user and its group membership are defined. The image's
# passwd and group files are copied first, so the membership of shiva resolves.
check_sysusers() {
    rm -rf /tmp/smoke_root && mkdir -p /tmp/smoke_root/etc
    cp /etc/passwd /etc/group /tmp/smoke_root/etc/
    systemd-sysusers --root=/tmp/smoke_root /usr/lib/sysusers.d/homelab.conf
    grep -q '^photos:' /tmp/smoke_root/etc/passwd
    grep -q '^photos:.*shiva' /tmp/smoke_root/etc/group
}
check "service users" check_sysusers

# The photo scripts are installed and parse.
check_scripts() {
    bash -n /usr/bin/photos-ingest
    python3 -c 'import ast; ast.parse(open("/usr/bin/photos-review").read())'
    test -f /usr/share/photos-review/index.html
}
check "photo scripts" check_scripts

# greenboot is a package of services and scripts, not a command, so check the package.
check "greenboot package" rpm -q greenboot

# The greenboot checks are installed and executable.
check "greenboot checks" test -x /etc/greenboot/check/required.d/50-homelab-services.sh

# smartd monitors every drive with our schedule, and its alert script is installed.
# No drives exist in CI, so this checks the config text, not a live run.
check_smart() {
    grep -q '^DEVICESCAN .*-s (S/../\[1-6\]/04|L/../../7/04)' /etc/smartd.conf
    test -x /usr/libexec/homelab/smart-notify
    bash -n /usr/libexec/homelab/smart-notify
}
check "smartd config" check_smart

# The monitoring scripts are installed and parse, and the files they read exist.
check_monitoring() {
    for script in /usr/libexec/homelab/homelab-notify /usr/libexec/homelab/homelab-health \
                  /usr/libexec/homelab/homelab-digest /usr/libexec/homelab/homelab-boot-report \
                  /usr/libexec/homelab/backup-succeeded /etc/greenboot/red.d/50-homelab-boot-failed; do
        test -x "$script"
        bash -n "$script"
    done
    test -f /usr/share/homelab/health/expected-backups
    test -f /usr/share/homelab/health/probes
    test -s /usr/share/homelab/health/cert-host
    test -f /usr/share/homelab/mail/msmtprc.example
    test -f /usr/lib/tmpfiles.d/homelab-dirs.conf
    test -f /usr/share/homelab/restic-excludes
}
check "monitoring scripts" check_monitoring

# The signature policy parses, and the public key it names is in the image. Without
# the key, every pull would fail, so the build must catch this.
check_signing() {
    python3 -c 'import json; json.load(open("/etc/containers/policy.json"))'
    key="$(python3 -c 'import json; print(json.load(open("/etc/containers/policy.json"))["transports"]["docker"]["ghcr.io/shivaism/homelab-os"][0]["keyPath"])')"
    test -s "$key"
    grep -q 'BEGIN PUBLIC KEY' "$key"
}
check "signature policy" check_signing
check "monitoring scripts" check_monitoring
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
