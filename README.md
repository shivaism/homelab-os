# homelab-os

The operating system for my homelab server, built as a
[bootc](https://containers.github.io/bootc/) image on
[Fedora bootc](https://docs.fedoraproject.org/en-US/bootc/).

CI builds the image from the `Containerfile` and publishes it to GitHub
Container Registry. The server installs from that image and follows it for
updates.

- Image: `ghcr.io/shivaism/homelab-os`
- Tags: `:stable` (what the server tracks) and `:sha-<short>` (one per commit,
  for pinning or rolling back)

## Repository layout

| Path | Purpose |
|---|---|
| `Containerfile` | The OS: base image, packages, services, users |
| `scripts/bump-sops.sh` | Updates the pinned sops version and checksum together |
| `renovate.json` | Renovate config: tracks the sops pin |
| `.github/workflows/build.yml` | CI: builds on pull requests, publishes from `main` |

## What the image contains, and what it doesn't

The image is public, so it must hold no secrets and no per-host data.

- **In the image:** packages, services, the `shiva` admin user (no password),
  and the tools for backups, secrets and storage.
- **Not in the image:** SSH public keys, the sudo password, service secrets,
  data disk setup, and backup credentials. These are supplied at install time or
  on the host.

Never commit passwords, tokens, private keys, or real hostnames or IP addresses
to this repo. Keep install-time files (such as a `config.toml` with your key and
password hash) outside the repo.

## Installing on a new server

These steps assume an Intel J6412 with a 256 GB NVMe for the OS and a 2 TB SATA
SSD for data. The installer writes only to the NVMe.

### 1. Prepare the install config (outside this repo)

Create `config.toml` in a directory outside the repo, for example
`~/homelab-install/config.toml`:

```toml
[[customizations.user]]
name = "shiva"
key = "<your ed25519 public key>"
groups = ["wheel"]
password = "<hashed password>"
```

- Use your **public** key only (the `.pub` file).
- Generate the hashed password with `openssl passwd -6` and paste the output
  in. Don't store the plain password anywhere.
- Check the bootc-image-builder docs for the current `config.toml` format, since
  it changes between releases.

### 2. Build the installer ISO

Run this on a Linux machine with rootful Podman (a Linux VM works). It needs
privileges that macOS doesn't provide.

```bash
sudo podman run --rm -it --privileged --pull=newer \
  --security-opt label=type:unconfined_t \
  -v "$HOME/homelab-install/config.toml:/config.toml:ro" \
  -v "$HOME/homelab-install/output:/output" \
  -v /var/lib/containers/storage:/var/lib/containers/storage \
  quay.io/centos-bootc/bootc-image-builder:latest \
  --type iso \
  --config /config.toml \
  ghcr.io/shivaism/homelab-os:stable
```

Check the [bootc-image-builder](https://github.com/osbuild/bootc-image-builder)
README for current flags before you run this.

### 3. Install

1. Write the ISO to a USB stick and boot the server from it.
2. Check the disk names with `lsblk`. The NVMe is the OS target. **Don't select
   the SATA SSD**, since the install erases the disk you choose.
3. Install to the NVMe only, then reboot.
4. From your workstation, SSH in as `shiva` with your key. Confirm the install
   with `bootc status`. It should show the image tracking `stable`.

### 4. Set up the data disk (once)

Create the filesystem on the SATA SSD by hand. This erases the disk, so check
the device name first:

```bash
lsblk -o NAME,SIZE,MODEL,LABEL
sudo mkfs.ext4 -L data /dev/disk/by-id/<SATA_SSD_ID>
sudo mkdir -p /var/srv/data
```

The data disk mount unit is not in the image yet. Until it is, mount it by
hand after each boot.

## Day-to-day operations on the server

```bash
bootc status                 # current, staged and rollback deployments
sudo bootc upgrade --check   # is a newer image available?
sudo bootc upgrade           # stage the newest image
sudo systemctl reboot        # boot into it
sudo bootc rollback          # go back to the previous image, then reboot
sudo bootc switch ghcr.io/shivaism/homelab-os:sha-<GOOD_COMMIT>   # pin a known-good build
```

Run upgrades by hand for now, and watch each one. The image enables
`bootc-fetch-apply-updates.timer`, which downloads and reboots on its own. Keep
using manual upgrades until several have gone through cleanly.

## Maintaining the repo

### Renovate (automatic)

Renovate watches the sops pin and the base image and opens pull requests when
they change. It also keeps the Dependency Dashboard issue up to date. Check the
dashboard now and then.

For each Renovate PR:

1. Read the diff. Major version bumps need more attention.
2. Wait for the `build` check to pass. Pull request builds never publish.
3. Merge it. The merge to `main` publishes a new `:stable` image.

### Updating sops manually

```bash
scripts/bump-sops.sh              # use the latest release
scripts/bump-sops.sh v3.13.4      # or a specific version
```

The script updates `SOPS_VERSION` and `SOPS_SHA256` together and checks the
binary against the release's published checksum. Review the diff, then commit
both lines in the same commit.

### Updating the Fedora base image

1. Check the [Fedora release schedule](https://fedoraproject.org/wiki/Releases)
   and pick the release to move to. Stay on a currently supported release.
2. Change the `FROM` line in `Containerfile`.
3. Open a PR and wait for the build to pass. Check the build logs for package
   names that changed between releases.
4. Merge. Then upgrade the server with `sudo bootc upgrade` and reboot.

Test the new release on a pull request before you move the server to it.

### Weekly rebuild

CI rebuilds and publishes `:stable` every Monday at 02:00 UTC, even when nothing
in the repo has changed. This picks up Fedora package fixes. The server still
needs `sudo bootc upgrade` to apply them.

### Updating GitHub Actions

Renovate proposes updates to the actions, including the SHA pins. Review them
the same way as other Renovate PRs. Don't replace a SHA pin with a tag.

### Upgrading the server to a new image

Once a change is merged and `:stable` is published, run
`sudo bootc upgrade` on the server, check the services, then reboot. If a boot
fails, use `sudo bootc rollback` and reboot.

## Known gaps

- **Scheduled rebuilds stop after 60 days without repo activity.** GitHub
  disables scheduled workflows on repos with no commits for 60 days. Re-enable
  the workflow from the Actions tab if that happens, or push a commit.
- **The data disk mount is not in the image yet.** See the install steps above.
- **No service definitions yet.** Caddy, Vaultwarden and the other services are
  still to be added as quadlets.
- **No backups yet.** A restic service and timer are still to be added.

## Checklist before you change anything

- [ ] No secrets, keys, passwords or real hostnames in the diff
- [ ] `build` check passes on the pull request
- [ ] Commit messages follow the conventional commits style used here
- [ ] Changes that affect the server are noted in the PR, with the steps to
      apply them
