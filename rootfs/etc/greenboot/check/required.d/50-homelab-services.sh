#!/bin/bash
# Greenboot required checks. If these fail on repeated boots, greenboot rolls the
# server back to the previous image. Keep them to what the server must do.
#
# Each unit gets a short grace period, because services start a moment after boot.
set -u

failed=0

wait_active() {
    local unit="$1" i
    for i in $(seq 1 30); do
        systemctl is-active --quiet "$unit" && return 0
        sleep 2
    done
    echo "required unit not active: $unit"
    failed=1
}

wait_active sshd.service
wait_active cockpit.socket
wait_active chronyd.service

# The data disk is optional (nofail). Only require the photo service when the disk
# is mounted, so a missing disk can't roll back a good image.
if mountpoint -q /var/srv/data; then
    wait_active photos-review.service
fi

exit "$failed"
