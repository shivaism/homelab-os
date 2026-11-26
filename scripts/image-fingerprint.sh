#!/usr/bin/env bash
# Prints one SHA-256 that covers an image's contents: every file and symlink on
# the root filesystem, each file's and directory's mode and type, the symlink
# targets, and the list of installed packages. If anything in the image changes,
# the output changes. CI uses it to skip publishing an image that is identical to
# the published one.
#
# Excluded paths hold runtime or build-time noise, not image contents:
#   /proc /sys /dev /run /tmp                kernel and runtime mounts
#   /etc/hostname /etc/hosts /etc/resolv.conf /.dockerenv
#                                            injected by Docker into the container
#                                            that computes the fingerprint
#   /var/cache /var/log /var/tmp             build leftovers
#   /var/lib/dnf /usr/lib/sysimage/libdnf5   dnf history, with timestamps
#   RPM database files                       the package list below covers them
#                                            (/usr/share/rpm on this image)
#   /usr/lib/fontconfig/cache                rebuilt with timestamps on every install;
#                                            the font files themselves are covered
#   /etc/shadow /etc/shadow-                 hold the day each account was created
#
# Usage:
#   scripts/image-fingerprint.sh <image>          print the fingerprint
#   scripts/image-fingerprint.sh --list <image>   print the per-file lines it's
#                                                 built from, to diff two builds
set -euo pipefail

list=false
if [ "${1:-}" = "--list" ]; then
    list=true
    shift
fi
image="${1:?usage: image-fingerprint.sh [--list] <image>}"

lines() {
    # A fixed hostname and no network keep Docker's injected files stable, and
    # they're excluded anyway.
    docker run --rm -i --network none --hostname fingerprint \
        --entrypoint /bin/sh "$image" -s <<'SCRIPT'
set -eu
skip='-path /proc -o -path /sys -o -path /dev -o -path /run -o -path /tmp
      -o -path /etc/hostname -o -path /etc/hosts -o -path /etc/resolv.conf -o -path /.dockerenv
      -o -path /var/cache -o -path /var/log -o -path /var/tmp
      -o -path /var/lib/dnf -o -path /usr/lib/sysimage/libdnf5
      -o -path /usr/lib/sysimage/rpm -o -path /var/lib/rpm -o -path /usr/share/rpm
      -o -path /usr/lib/fontconfig/cache
      -o -path /etc/shadow -o -path /etc/shadow-'
find / -xdev \( $skip \) -prune -o -type f -print0 | sort -z | xargs -0 sha256sum
# One walk carries the modes, the types and the symlink targets: %l is empty for
# everything that isn't a symlink. This used to be two walks, one for the modes and
# one for the targets; merging them changes the fingerprint's bytes, so the first
# build after this change publishes once even though nothing in the image changed.
find / -xdev \( $skip \) -prune -o \( -type d -o -type f -o -type l \) -printf '%m %y %p %l\n' | sort
rpm -qa --qf '%{NAME}-%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH} %{SIGMD5}\n' | sort
SCRIPT
}

if $list; then
    lines
else
    lines | sha256sum | cut -d' ' -f1
fi
