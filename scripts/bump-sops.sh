#!/usr/bin/env bash
# Sets SOPS_VERSION and SOPS_SHA256 in the Containerfile together, so the
# pinned checksum always matches the pinned version.
#
# Usage: scripts/bump-sops.sh [vX.Y.Z]
#   No argument: use the latest release from GitHub.
set -euo pipefail

cd "$(dirname "$0")/.."

repo="getsops/sops"
version="${1:-}"

if [[ -z "$version" ]]; then
  version="$(curl -fsSL "https://api.github.com/repos/${repo}/releases/latest" |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["tag_name"])')"
fi

if [[ ! "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: version must look like v3.13.3, got '${version}'" >&2
  exit 1
fi

base="https://github.com/${repo}/releases/download/${version}"
asset="sops-${version}.linux.amd64"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

curl -fsSL "${base}/sops-${version}.checksums.txt" -o "${tmp}/checksums.txt"
curl -fsSL "${base}/${asset}" -o "${tmp}/sops"

# Take the checksum from the release's published list, then check that the
# binary we downloaded actually hashes to it.
expected="$(awk -v a="$asset" '$2 == a { print $1 }' "${tmp}/checksums.txt")"
if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
  echo "error: no checksum for ${asset} in the release's checksum file" >&2
  exit 1
fi

actual="$(shasum -a 256 "${tmp}/sops" | awk '{ print $1 }')"
if [[ "$actual" != "$expected" ]]; then
  echo "error: downloaded binary does not match the published checksum" >&2
  exit 1
fi

# sed -i.bak works on both macOS and Linux; the backup is removed right away.
sed -i.bak -E \
  -e "s/^ARG SOPS_VERSION=.*/ARG SOPS_VERSION=${version}/" \
  -e "s/^ARG SOPS_SHA256=.*/ARG SOPS_SHA256=${expected}/" \
  Containerfile
rm -f Containerfile.bak

echo "Containerfile now pins sops ${version} (${expected})"
