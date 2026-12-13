#!/bin/bash
# Greenboot required checks. If these fail on repeated boots, greenboot rolls the
# server back to the previous image. Keep them to what the server must do.
#
# Each unit gets a short grace period, because services start a moment after boot.
# Overrides below exist for scripts/test-greenboot.sh; the server uses the defaults.
set -u

secrets_dir="${HOMELAB_SECRETS_DIR:-/var/lib/homelab/secrets}"
data_root="${HOMELAB_DATA_ROOT:-/var/srv/data}"
caddy_health_url="${HOMELAB_CADDY_HEALTH_URL:-http://127.0.0.1:2020/health}"
vaultwarden_alive_url="${HOMELAB_VAULTWARDEN_ALIVE_URL:-http://127.0.0.1:8000/alive}"

cmdline="${HOMELAB_CMDLINE:-/proc/cmdline}"
# The CI boot test (scripts/boot-test.sh) passes homelab.boot_test=1: its VM cannot pull and
# start the rootless container images, so only the system units are required there.
boot_test=0
grep -qw 'homelab.boot_test=1' "$cmdline" 2>/dev/null && boot_test=1

failed=0

wait_active() {
    local unit="$1"
    for _ in $(seq 1 30); do
        systemctl is-active --quiet "$unit" && return 0
        sleep 2
    done
    echo "required unit not active: $unit"
    failed=1
}

# wait_http <name> <url>: the rootless containers are not systemd system units, so their
# loopback health endpoints are the check. They start after user@UID.service, so this
# allows 90 s, which also covers one RestartSec=30s retry of a quadlet that lost the race
# with the data disk or the network at boot.
wait_http() {
    local name="$1" url="$2"
    for _ in $(seq 1 45); do
        curl -fsS -m 3 -o /dev/null "$url" 2>/dev/null && return 0
        sleep 2
    done
    echo "required service not answering: $name ($url)"
    failed=1
}

wait_active sshd.service
wait_active chronyd.service

# The data disk is optional (nofail). Only require the services that live on it when the
# disk is mounted, so a missing disk can't roll back a good image.
if mountpoint -q "$data_root"; then
    wait_active photos-review.service
    # A new image that boots with a broken rootless-Podman, quadlet generator or SELinux
    # policy keeps sshd up while every container is down. Vaultwarden has no setup
    # prerequisites, so it is required whenever the disk is mounted. Caddy is skipped
    # until the Cloudflare token has been enrolled, matching its own start condition.
    if [ "$boot_test" = 0 ]; then
        wait_http vaultwarden "$vaultwarden_alive_url"
        if [ -e "$secrets_dir/cloudflare_token.cred" ]; then
            wait_http caddy "$caddy_health_url"
        fi
    fi
fi

exit "$failed"
