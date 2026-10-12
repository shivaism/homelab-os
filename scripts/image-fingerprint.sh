#!/usr/bin/env bash
# Prints one SHA-256 that covers an image's contents: every file and symlink on
# the root filesystem, plus the list of installed packages. If anything in the
# image changes, the output changes. CI uses it to skip publishing an image that
# is identical to the published one.
#
# Excluded paths hold runtime or build-time noise, not image contents:
#   /proc /sys /dev /run /tmp      kernel and runtime mounts
#   /var/cache /var/log /var/tmp   build leftovers
#   /var/lib/dnf                   dnf history and metadata
#   RPM database files             the package list below covers what's installed
#
# Usage: scripts/image-fingerprint.sh <image>
set -euo pipefail

image="${1:?usage: image-fingerprint.sh <image>}"

docker run --rm -i --entrypoint /bin/sh "$image" -s <<'SCRIPT' | sha256sum | cut -d' ' -f1
set -eu
skip='-path /proc -o -path /sys -o -path /dev -o -path /run -o -path /tmp -o -path /var/cache -o -path /var/log -o -path /var/tmp -o -path /var/lib/dnf -o -path /usr/lib/sysimage/rpm -o -path /var/lib/rpm'
find / -xdev \( $skip \) -prune -o -type f -print0 | sort -z | xargs -0 sha256sum
find / -xdev \( $skip \) -prune -o -type l -printf '%p -> %l\n' | sort
rpm -qa --qf '%{NAME}-%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH} %{SIGMD5}\n' | sort
SCRIPT
