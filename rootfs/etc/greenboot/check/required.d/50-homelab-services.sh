#!/bin/bash
# Greenboot required check. If this fails on repeated boots, greenboot rolls the
# server back to the previous image. Keep it to services you can't do without.
set -u

failed=0

for unit in sshd.service; do
    if ! systemctl is-active --quiet "$unit"; then
        echo "required service not active: $unit"
        failed=1
    fi
done

if ! systemctl is-active --quiet cockpit.socket; then
    echo "required socket not active: cockpit.socket"
    failed=1
fi

exit "$failed"
