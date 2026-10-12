#!/usr/bin/env bash
# Squash-merges a Renovate PR that only bumps sops, once its build has passed.
# Called by the automerge-sops workflow, which checks out main. This script
# never runs code from the PR. It reads the PR's diff and merges only if every
# check below passes.
#
# Exit codes:
#   0  merged, or not a PR this script handles (skipped on purpose)
#   1  a sops PR failed a safety check, so a human should look at it
#
# Usage: scripts/automerge-sops.sh <head-branch> <head-sha>
# Requires GH_TOKEN and GITHUB_REPOSITORY.
set -euo pipefail

branch="${1:?usage: automerge-sops.sh <head-branch> <head-sha>}"
head_sha="${2:?usage: automerge-sops.sh <head-branch> <head-sha>}"
repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"

skip() { echo "skip: $*"; exit 0; }
fail() { echo "error: $*" >&2; exit 1; }

case "$branch" in
  renovate/*) ;;
  *) skip "not a Renovate branch ($branch)" ;;
esac

number="$(gh pr list --repo "$repo" --head "$branch" --state open --json number --jq '.[0].number // empty')"
[ -n "$number" ] || skip "no open PR for $branch"

pr="$(gh api "repos/$repo/pulls/$number")"
author="$(jq -r .user.login <<<"$pr")"
draft="$(jq -r .draft <<<"$pr")"
pr_head="$(jq -r .head.sha <<<"$pr")"
base="$(jq -r .base.ref <<<"$pr")"

[ "$author" = "renovate[bot]" ] || skip "PR #$number was opened by $author, not Renovate"
[ "$draft" = "false" ] || skip "PR #$number is a draft"
[ "$base" = "main" ] || skip "PR #$number targets $base, not main"
# The build that passed must be for the current head. Otherwise a newer push
# hasn't been checked yet.
[ "$pr_head" = "$head_sha" ] || skip "PR #$number has moved on from $head_sha"

# The PR may change Containerfile and nothing else.
files="$(gh api --paginate "repos/$repo/pulls/$number/files" --jq '.[].filename')"
[ "$files" = "Containerfile" ] || fail "PR #$number changes files other than Containerfile: $(echo "$files" | tr '\n' ' ')"

# Every changed line must be a SOPS_VERSION or SOPS_SHA256 line.
diff="$(gh pr diff "$number" --repo "$repo")"
other="$(printf '%s\n' "$diff" | grep -E '^[+-]' | grep -vE '^(\+\+\+|---)' | grep -vE '^[+-]ARG SOPS_(VERSION|SHA256)=' || true)"
[ -z "$other" ] || fail "PR #$number changes lines other than the sops pins: $other"

added_versions="$(printf '%s\n' "$diff" | sed -n 's/^+ARG SOPS_VERSION=\(v[0-9]*\.[0-9]*\.[0-9]*\)$/\1/p')"
added_shas="$(printf '%s\n' "$diff" | sed -n 's/^+ARG SOPS_SHA256=\([0-9a-f]\{64\}\)$/\1/p')"
[ "$(printf '%s\n' "$added_versions" | grep -c .)" -eq 1 ] || fail "PR #$number does not add exactly one SOPS_VERSION"
[ "$(printf '%s\n' "$added_shas" | grep -c .)" -eq 1 ] || fail "PR #$number does not add exactly one SOPS_SHA256"

new_version="$added_versions"
new_sha="$added_shas"

# Check the new SHA-256 against the checksum list published with that release.
checksums="$(curl -fsSL "https://github.com/getsops/sops/releases/download/${new_version}/sops-${new_version}.checksums.txt")" \
  || fail "could not download the checksum list for ${new_version}"
published="$(printf '%s\n' "$checksums" | awk -v a="sops-${new_version}.linux.amd64" '$2 == a { print $1 }')"
[ "$published" = "$new_sha" ] || fail "SHA-256 in PR #$number does not match the published checksum for ${new_version}"

echo "PR #$number bumps sops to ${new_version} and checks out. Merging."
gh pr merge "$number" --repo "$repo" --squash --match-head-commit "$head_sha"
