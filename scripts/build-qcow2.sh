#!/usr/bin/env bash
# Builds an amd64 qcow2 from a published homelab-os image with bootc-image-builder, for the
# pre-promotion boot test. Needs rootful podman and sudo.
#
# Usage: scripts/build-qcow2.sh <image> <absolute-output-dir> [extra-kernel-args]
# The disk lands in <output-dir>/qcow2/disk.qcow2.
set -euo pipefail

image="${1:?usage: build-qcow2.sh <image> <absolute-output-dir> [extra-kernel-args]}"
out="${2:?output dir required}"
extra_kargs="${3:-}"

case "$out" in
    /*) ;;
    *) echo "output dir must be absolute: $out" >&2; exit 2 ;;
esac

config="$(mktemp)"
trap 'rm -f "$config"' EXIT
# console=ttyS0 is the serial port QEMU's -serial file: captures for the boot test.
printf '[customizations.kernel]\nappend = "console=ttyS0,115200%s"\n' "${extra_kargs:+ $extra_kargs}" > "$config"

mkdir -p "$out"
# The builder is not digest-pinned. Every run records the exact digest it ran, so a
# behaviour change in the builder can be traced; override with BUILDER_IMAGE=<ref@sha256:...>
# to pin it once a digest is known good.
builder_image="${BUILDER_IMAGE:-quay.io/centos-bootc/bootc-image-builder:latest}"
# apparmor=unconfined: on Ubuntu 26.04 runners the builder's read-write mount of the
# containers storage was denied ("permission denied") under the default container profile.
sudo podman pull "$builder_image"
sudo podman image inspect --format 'builder image digest: {{.RepoDigests}}' "$builder_image"
sudo podman pull --arch=amd64 "$image"
sudo podman run --rm --privileged \
    --security-opt label=type:unconfined_t \
    --security-opt apparmor=unconfined \
    -v "$out:/output" \
    -v "$config:/config.toml:ro" \
    -v /var/lib/containers/storage:/var/lib/containers/storage \
    "$builder_image" \
    --type qcow2 \
    --rootfs ext4 \
    --target-arch amd64 \
    --config /config.toml \
    "$image"
sudo chown -R "$(id -u):$(id -g)" "$out"
test -s "$out/qcow2/disk.qcow2"
