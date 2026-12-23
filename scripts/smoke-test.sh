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
# built, so the signature policy can be checked against it. NET_ADMIN lets `nft -c` open
# its netlink socket (the check only parses the rules in the container's own network
# namespace; it changes nothing).
if ! docker run --rm -i --cap-add NET_ADMIN -e HOMELAB_SCOPE="${HOMELAB_SCOPE:-ghcr.io/shivaism/homelab-os}" \
    --entrypoint /bin/bash "$image" -s > "$results" 2>&1 <<'CHECKS'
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
for tool in sshd fish tic chronyd exiftool vipsthumbnail ffmpegthumbnailer restic rclone \
            sqlite3 nft podman sudo setpriv python3 jq git curl tar bootc msmtp gotohp-cli mkfs.exfat; do
    check "tool $tool" command -v "$tool"
done

# sshd accepts the config, including the homelab drop-in.
check_sshd() {
    mkdir -p /run/sshd
    ssh-keygen -q -t ed25519 -N '' -f /tmp/smoke_hostkey
    sshd -t -o HostKey=/tmp/smoke_hostkey
}
check "sshd config" check_sshd

# The host firewall parses. Its include of the host-only override file needs the (empty)
# file the tmpfiles rule creates at boot, so make that here.
check_firewall() {
    grep -q '^f /var/lib/homelab/config/firewall-local.nft ' /usr/lib/tmpfiles.d/homelab-dirs.conf
    mkdir -p /var/lib/homelab/config
    : > /var/lib/homelab/config/firewall-local.nft
    nft -c -f /etc/sysconfig/nftables.conf
    # The rules the server depends on to stay reachable.
    grep -q 'tcp dport { 22, 80, 443, 445 }' /etc/sysconfig/nftables.conf
    systemctl is-enabled nftables.service
    # nft can't read /var/lib under SELinux, so the override file goes through firewall-load
    # (an include of it made the unit fail on every boot).
    ! grep -q '^include' /etc/sysconfig/nftables.conf
    grep -q '^ExecStart=/usr/libexec/homelab/firewall-load$' /etc/systemd/system/nftables.service.d/homelab.conf
    test -x /usr/libexec/homelab/firewall-load
}
check "host firewall" check_firewall

# Interactive Fish shell config and Ghostty terminfo from client-setup, plus Tide installed at build time.
check_shell() {
    test -f /etc/fish/config.fish
    test -f /etc/fish/conf.d/_tide_init.fish
    test -f /etc/fish/functions/fish_prompt.fish
    test -f /etc/fish/functions/_tide_print_item.fish
    find /etc/fish -name '*.fish' -exec fish --no-execute {} +
    infocmp xterm-ghostty >/dev/null
}
check "fish shell and terminfo" check_shell

# Units we ship parse and their dependencies resolve. find covers every unit in
# /etc/systemd/system — services, timers, paths and the mount — so a unit added later is
# checked without this list being edited; the masked boot.automount is a symlink, which
# -type f skips. The stock upgrade service is verified too, so its ExecStart drop-in from
# rootfs/etc/systemd/system/ is read and parsed; the timer alone doesn't reach it.
check_units() {
    find /etc/systemd/system -maxdepth 1 -type f \
        \( -name '*.service' -o -name '*.timer' -o -name '*.path' -o -name '*.mount' \) -print0 \
        | xargs -0 systemd-analyze verify
    systemd-analyze verify \
        /usr/lib/systemd/system/bootc-fetch-apply-updates.service \
        /usr/lib/systemd/system/smb.service \
        /usr/lib/systemd/system/greenboot-healthcheck.service
}
check "unit files" check_units

# Unused rootless Podman images are pruned weekly (keeping 14 days for rollback), and all
# container quadlets are digest-pinned via Renovate rather than using podman auto-update.
check_image_prune_and_quadlets() {
    test -f /etc/systemd/user/podman-image-prune.service
    test -f /etc/systemd/user/podman-image-prune.timer
    systemd-analyze calendar 'Sun *-*-* 05:00:00' > /dev/null
    ! grep -rn '^AutoUpdate=' /etc/containers/systemd/users/
}
check "image prune schedule and quadlets" check_image_prune_and_quadlets

# The photo service user and its group membership are defined. The image's
# passwd and group files are copied first, so the membership of shiva resolves.
# The pinned UIDs are asserted too: dynamic users are allocated from the system
# pool downwards, and if one ever took 901 or 902 first, caddy and vaultwarden
# would silently get other UIDs, and their quadlet directories would never match.
check_sysusers() {
    rm -rf /tmp/smoke_root && mkdir -p /tmp/smoke_root/etc
    cp /etc/passwd /etc/group /tmp/smoke_root/etc/
    systemd-sysusers --root=/tmp/smoke_root /usr/lib/sysusers.d/*.conf
    grep -q '^shiva:[^:]*:1000:.*:/usr/bin/fish$' /tmp/smoke_root/etc/passwd
    grep -q '^agent:[^:]*:1001:' /tmp/smoke_root/etc/passwd
    grep -q '^foldersync:' /tmp/smoke_root/etc/passwd
    grep -q '^pixel:' /tmp/smoke_root/etc/passwd
    grep -q '^gotohp:' /tmp/smoke_root/etc/passwd
    grep -q '^photos:' /tmp/smoke_root/etc/passwd
    grep -q '^photos:.*shiva' /tmp/smoke_root/etc/group
    grep -q '^docs-sync:' /tmp/smoke_root/etc/passwd
    grep -q '^docs-sync:.*shiva' /tmp/smoke_root/etc/group
    grep -q '^caddy:[^:]*:901:' /tmp/smoke_root/etc/passwd
    grep -q '^vaultwarden:[^:]*:902:' /tmp/smoke_root/etc/passwd
    grep -q '^beszel:[^:]*:903:' /tmp/smoke_root/etc/passwd
    grep -q '^cloudflared:[^:]*:904:' /tmp/smoke_root/etc/passwd
    grep -q '^karakeep:[^:]*:905:' /tmp/smoke_root/etc/passwd
    grep -q '^miniflux:[^:]*:907:' /tmp/smoke_root/etc/passwd
}
check "service users" check_sysusers

# The rootless container users' subordinate ID ranges.
check_subuid() {
    for entry in 'caddy:2000000:65536' 'vaultwarden:2065536:65536' 'beszel:2131072:65536' 'cloudflared:2196608:65536' 'karakeep:2262144:65536' 'miniflux:2393216:65536'; do
        grep -q "^${entry}\$" /etc/subuid
        grep -q "^${entry}\$" /etc/subgid
    done
}
check "subuid range" check_subuid

# The quadlets become systemd units only at boot, so a broken one fails late. Run the
# user-mode generator directly against each per-user directory and check its exit status.
check_quadlet_for() {
    local uid="$1" unit="$2" quadlet out
    quadlet="$(command -v quadlet 2>/dev/null || true)"
    [ -x "$quadlet" ] || quadlet=/usr/lib/systemd/system-generators/quadlet
    [ -x "$quadlet" ] || quadlet=/usr/libexec/podman/quadlet
    test -s "/etc/containers/systemd/users/$uid/$unit"
    out="$(QUADLET_UNIT_DIRS="/etc/containers/systemd/users/$uid" "$quadlet" --user --dryrun)"
    printf '%s' "$out" | grep -q 'ExecStart=.*podman'
}
check "caddy quadlet" check_quadlet_for 901 caddy.container

# Every shipped script in /usr/libexec/homelab, /usr/bin/photos-*, /usr/bin/cold-backup,
# and /usr/lib/homelab/*.py is present, executable (where applicable), and parses cleanly.
check_scripts() {
    local s
    for s in /usr/libexec/homelab/* /usr/bin/photos-ingest /usr/bin/photos-index /usr/bin/cold-backup; do
        test -x "$s"
        if head -n 1 "$s" | grep -q python; then
            python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "$s"
        else
            bash -n "$s"
        fi
    done
    for s in /usr/lib/homelab/*.py; do
        python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "$s"
    done
    test -f /usr/share/homelab/photos-review/index.html
}
check "shipped scripts" check_scripts

# Leaflet is installed at build time with freshly stamped SRI hashes in index.html.
# Legacy PNG assets under images/ are optional (Leaflet 2.x replaces them with SVGs).
check_photos_review() {
    local static="/usr/share/homelab/photos-review"
    local leaflet="$static/vendor/leaflet"
    ! grep -q '__LEAFLET_' "$static/index.html"
    for f in LICENSE leaflet.js leaflet.css; do
        test -s "$leaflet/$f"
    done
    if [ -d "$leaflet/images" ]; then
        for f in layers.png layers-2x.png marker-icon.png marker-icon-2x.png marker-shadow.png; do
            test -s "$leaflet/images/$f"
        done
    fi
    python3 - "$static" <<'PYEOF'
import base64, hashlib, re, sys
from pathlib import Path
static = Path(sys.argv[1])
html = (static / "index.html").read_text(encoding="utf-8")
pins = re.findall(r'(?:href|src)="/vendor/leaflet/([^"]+)"\s+integrity="sha384-([^"]+)"', html)
if len(pins) != 2:
    sys.exit(f"expected 2 Leaflet SRI pins, got {pins}")
for rel, want in pins:
    got = base64.b64encode(hashlib.sha384((static / "vendor/leaflet" / rel).read_bytes()).digest()).decode()
    if got != want:
        sys.exit(f"{rel}: sha384-{got} is not the pinned sha384-{want}")
PYEOF
}
check "photos-review and leaflet" check_photos_review

# The manifest is JSON-lines, so any file name round-trips.
# Exercise photos-ingest's parsing with a file name that holds spaces and a
# newline: it must be recognised as an already-archived duplicate.
check_ingest_formats() {
    # photos-ingest switches to the photos user when run as root, so the user
    # must exist here and own the tree it writes to.
    getent passwd photos >/dev/null || useradd photos
    root=/tmp/ingest_root
    scratch="$root/Scratch/Photos"
    state="$root/Apps/photos"
    rm -rf "$root" && mkdir -p "$scratch/Inbox" "$scratch/Outbox" "$state" "$root/2024/01"
    name="$(printf 'a  b\nc.jpg')"
    printf 'x' > "$scratch/Inbox/$name"
    printf 'x' > "$root/2024/01/$name"
    # photos-ingest skips files modified in the last minute, so age the file.
    touch -d '1 hour ago' "$scratch/Inbox/$name"
    sha="$(sha256sum < "$scratch/Inbox/$name" | cut -d' ' -f1)"
    printf '{"orig":"%s","sha":"%s","rel":"2024/01/a  b\\nc.jpg"}\n' "$sha" "$sha" > "$state/manifest"
    chown -R photos "$root"
    # Capture, don't pipe: in a pipeline the status is grep's, so an ingest that
    # printed the duplicate line and then crashed would pass.
    out="$(PHOTOS_ROOT=$root PHOTOS_SCRATCH=$scratch PHOTOS_STATE=$state /usr/bin/photos-ingest --dry-run 2>&1)"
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
    # The green.d hook prints the marker that scripts/boot-test.sh waits for.
    test -x /etc/greenboot/green.d/50-homelab-boot-ok
    bash -n /etc/greenboot/green.d/50-homelab-boot-ok
    grep -q 'HOMELAB-OS-BOOT-OK' /etc/greenboot/green.d/50-homelab-boot-ok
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

# Monitoring config files and greenboot failure hook (libexec scripts are covered by check_scripts).
check_monitoring() {
    test -x /etc/greenboot/red.d/50-homelab-boot-failed
    bash -n /etc/greenboot/red.d/50-homelab-boot-failed
    test -f /usr/share/homelab/health/expected-drives
    test -f /usr/share/homelab/health/probes
    test -s /usr/share/homelab/health/cert-host
    test -f /usr/share/homelab/mail/msmtprc.example
    test -f /usr/lib/tmpfiles.d/homelab-dirs.conf
    test -f /usr/share/homelab/excludes/restic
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
    test -s /usr/share/homelab/ssh/authorised_keys/agent
    visudo -cf /etc/sudoers.d/agent
}
check "automation account" check_agent

# The admin account has passwordless sudo with 0440 mode and valid sudoers syntax.
check_admin_sudo() {
    test -s /etc/sudoers.d/shiva
    test "$(stat -c '%a' /etc/sudoers.d/shiva)" = 440
    visudo -cf /etc/sudoers.d/shiva
    visudo -cf /etc/sudoers
}
check "admin sudoers" check_admin_sudo

# Vaultwarden: the user and its quadlet are present and parse.
check_vaultwarden() {
    grep -q '^u vaultwarden 902 ' /usr/lib/sysusers.d/homelab.conf
    check_quadlet_for 902 vaultwarden.container
}
check "vaultwarden units" check_vaultwarden

# Beszel: the hub's quadlet parses as a unit, and the agent binary is installed where its unit
# runs it. The agent is checked against the release checksum at build time, so a file here is enough.
check_beszel() {
    grep -q '^u beszel 903 ' /usr/lib/sysusers.d/homelab.conf
    test -s /etc/containers/systemd/users/903/beszel.container
    test -x /usr/bin/beszel-agent
    check_quadlet_for 903 beszel.container
}
check "beszel units" check_beszel

# Cloudflare Tunnel: static ingress config is present and its rootless quadlet parses.
check_cloudflared() {
    grep -q '^u cloudflared 904 ' /usr/lib/sysusers.d/homelab.conf
    test -s /etc/containers/systemd/users/904/cloudflared.container
    test -s /usr/share/homelab/cloudflared/ingress.yml
    check_quadlet_for 904 cloudflared.container
}
check "cloudflared units" check_cloudflared

# Karakeep: the user, pod, and its three container quadlets are present and parse.
check_karakeep() {
    grep -q '^u karakeep 905 ' /usr/lib/sysusers.d/homelab.conf
    test -s /etc/containers/systemd/users/905/karakeep.pod
    test -s /etc/containers/systemd/users/905/karakeep-chrome.container
    test -s /etc/containers/systemd/users/905/karakeep-meilisearch.container
    test -s /usr/share/homelab/karakeep/defaults.env
    ! grep -q '^EnvironmentFile=-' /etc/containers/systemd/users/905/*.container
    check_quadlet_for 905 karakeep.container
}
check "karakeep units" check_karakeep

# Miniflux: the user, pod, and its two container quadlets are present and parse.
check_miniflux() {
    grep -q '^u miniflux 907 ' /usr/lib/sysusers.d/homelab.conf
    test -s /etc/containers/systemd/users/907/miniflux.pod
    test -s /etc/containers/systemd/users/907/miniflux-postgres.container
    test -s /etc/containers/systemd/users/907/miniflux.container
    ! grep -q '^EnvironmentFile=-' /etc/containers/systemd/users/907/*.container
    # The upgrade wrapper and restore step the postgres quadlet mounts must exist and parse.
    test -s /usr/share/homelab/miniflux-postgres/entrypoint.sh
    test -s /usr/share/homelab/miniflux-postgres/restore.sh
    sh -n /usr/share/homelab/miniflux-postgres/entrypoint.sh
    sh -n /usr/share/homelab/miniflux-postgres/restore.sh
    grep -q '^Entrypoint=/bin/sh$' /etc/containers/systemd/users/907/miniflux-postgres.container
    check_quadlet_for 907 miniflux-postgres.container
    check_quadlet_for 907 miniflux.container
}
check "miniflux units" check_miniflux

check "rsync" command -v rsync
check "upgrade command link" test "$(readlink /usr/bin/homelab-upgrade)" = /usr/libexec/homelab/homelab-upgrade

# /boot is a plain bind mount, not an automount. The automount is masked, because it
# drops staged upgrades at shutdown (see the README, Automatic upgrades).
check_boot_mask() {
    test -L /etc/systemd/system/boot.automount
    test "$(readlink /etc/systemd/system/boot.automount)" = /dev/null
}
check "boot automount masked" check_boot_mask

# Samba shares the photo archive and the scratch area, and the phone's login
# exists and is in the photos group.
check_samba() {
    testparm -s /etc/samba/smb.conf >/dev/null
    grep -q '^\[Photos\]' /etc/samba/smb.conf
    grep -q '^\[Scratch\]' /etc/samba/smb.conf
    grep -q '^\[Outbox\]' /etc/samba/smb.conf
    grep -q '^u foldersync - ' /usr/lib/sysusers.d/homelab.conf
    grep -q '^m foldersync photos' /usr/lib/sysusers.d/homelab.conf
    grep -q '^u pixel - ' /usr/lib/sysusers.d/homelab.conf
    grep -q '^m pixel photos' /usr/lib/sysusers.d/homelab.conf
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
