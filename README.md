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
| `rootfs/` | Files copied into the image: SSH policy, authorized keys, data disk mount, greenboot checks, upgrade schedule |
| `renovate.json` | Renovate config: tracks the Fedora release and the sops pin |
| `.github/workflows/build.yml` | CI: builds on pull requests, publishes from `main` when the image changes, rebuilds weekly |
| `.github/workflows/automerge-sops.yml` | Merges clean sops upgrade PRs after their build passes |
| `scripts/image-fingerprint.sh` | Fingerprints the image contents, to skip publishing unchanged images |
| `scripts/bump-sops.sh` | Updates the pinned sops version and checksum together |
| `scripts/renovate-post-upgrade.sh` | Renovate's post-upgrade hook. Runs `bump-sops.sh` for sops only |
| `scripts/automerge-sops.sh` | The checks and merge behind `automerge-sops.yml` |

## Image contents

The image is public, so it must hold no secrets and no per-host data.

- **In the image:** packages, services, the `shiva` admin user (no password),
  the SSH policy, and the authorized public keys. Public keys are safe to commit.
- **Not in the image:** the sudo password, private keys, service secrets, data
  disk setup, and backup credentials. These are supplied at install time or on
  the host.

Never commit passwords, tokens, private keys, or real hostnames or IP addresses
to this repo. Keep any local files that hold passwords or private keys outside
the repo.

## Fresh installation

These steps assume an Intel J6412 with a 256 GB NVMe for the OS and a 2 TB SATA
SSD for data. The installer writes only to the NVMe.

No install config file is needed. The image creates the `shiva` user, and its
SSH keys come from the repo (see [SSH access](#ssh-access)). Make sure every
device's key is merged before you install, because the server only accepts keys
that are in the image.

### 1. Boot a Fedora live environment

1. Write a Fedora Workstation live image to a USB stick, and boot the server
   from it.
2. If `podman` isn't available, install it:
   ```bash
   sudo dnf install -y podman
   ```

### 2. Install to NVMe

Check the disk names first. The NVMe is the OS target. **Don't select the SATA
SSD**, since the install erases the disk you choose.

```bash
lsblk -o NAME,SIZE,MODEL
```

Run the install from the public image. Replace `/dev/<NVME_DEVICE>` with the
NVMe device from `lsblk`, such as `/dev/nvme0n1`:

```bash
sudo podman run --rm --privileged --pid=host \
  -v /dev:/dev \
  -v /var/lib/containers:/var/lib/containers \
  --security-opt label=type:unconfined_t \
  ghcr.io/shivaism/homelab-os:stable \
  bootc install to-disk /dev/<NVME_DEVICE>
```

Check `bootc install to-disk --help` for current flags before you run this.

### 3. First boot

1. Reboot and remove the USB stick.
2. From your workstation, SSH in as `shiva` with your key. Root login is off.
3. Confirm the install with `bootc status`. It should show the image tracking
   `stable`.
4. Set your sudo password. Run this as `shiva`, without `sudo`:
   ```bash
   passwd
   ```
   Until you do this, `sudo` won't work. Store the password in your password
   manager.

### 4. Set up data disk

Create the filesystem on the SATA SSD by hand. This only needs to be done once.

Check the device name first (as this erases the disk):

```bash
lsblk -o NAME,SIZE,MODEL,LABEL
sudo mkfs.ext4 -L data /dev/disk/by-id/<SATA_SSD_ID>
sudo mkdir -p /var/srv/data
```

The image mounts the data disk at `/var/srv/data` on each boot, using the
`data` label. If the disk is missing, the server still boots, and services
that depend on the data stay down. Check the mount with:

```bash
findmnt /var/srv/data
```

## SSH access

Authorized keys live in the repo at
`rootfs/usr/share/homelab/ssh/authorized_keys/<user>`, one public key per line.
The server reads that file directly, so a key only works once its change is in
an image the server has booted into. The `sshd` policy is in
`rootfs/etc/ssh/sshd_config.d/10-homelab.conf`: keys only, no root login.

### Add a device

1. On the new device, create a key if you don't have one. Use a passphrase.
   ```bash
   ssh-keygen -t ed25519 -C "<device-name>" -f ~/.ssh/homelab
   ```
2. Copy only the **public** key (the `.pub` file) into the repo, as a single
   line, with the device name in the comment at the end:
   ```
   ssh-ed25519 AAAA... <device-name>
   ```
   Never copy the private key (the file without `.pub`).
3. Open a PR. Check that the diff adds one line, and that the key is correct.
4. Merge it, and wait for the `build` check and the publish to finish.
5. On the server, run `sudo bootc upgrade`, then `sudo systemctl reboot`.
6. From the new device, check that the login works. Keep an existing session
   open until you have.

### Remove a device

Delete its line in a PR, then merge, upgrade and reboot, as above. Its key
stops working after the reboot.

Do this when you replace a device, sell it, or lose it.

### Emergency revocation

If a private key may be compromised, don't wait for the normal cycle. Remove the
key from the repo and merge the change right away. Then revoke it on the server
without waiting for an upgrade:

```bash
sudo bootc usr-overlay      # makes /usr writable until the next reboot; check `bootc usr-overlay --help`
sudo vi /usr/share/homelab/ssh/authorized_keys/shiva   # delete the compromised line
sudo systemctl restart sshd
```

The overlay doesn't survive a reboot. Upgrade and reboot as soon as the repo
change is built, so the server matches the repo again.

### Check configuration

```bash
sudo sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|authorizedkeysfile) '
```

Expected: `passwordauthentication no`, `kbdinteractiveauthentication no`,
`permitrootlogin no`, and `authorizedkeysfile /usr/share/homelab/ssh/authorized_keys/%u`.

### Precautions

Test a new login from a second terminal first. Mistakes in this file can lock
you out. Keep the Fedora live USB for recovery.

## Day-to-day operations

```bash
bootc status                 # current, staged and rollback deployments
sudo bootc upgrade --check   # is a newer image available?
sudo bootc upgrade           # stage the newest image
sudo systemctl reboot        # boot into it
sudo bootc rollback          # go back to the previous image, then reboot
sudo bootc switch ghcr.io/shivaism/homelab-os:sha-<GOOD_COMMIT>   # pin a known-good build
```

### Automatic upgrades

The server upgrades itself every Thursday at 04:00 KST (Wednesday 19:00 UTC),
using `bootc-fetch-apply-updates.timer`. CI rebuilds the image two hours earlier,
at 02:00 KST, so the upgrade picks up the newest build. If there's nothing new, the
run does nothing. If there is, the server stages it and reboots into it.

The schedule lives in `rootfs/etc/systemd/system/bootc-fetch-apply-updates.timer.d/schedule.conf`.
If the server is off at the scheduled time, it upgrades at the next boot.

Check the timer and the last run:

```bash
systemctl list-timers bootc-fetch-apply-updates.timer
journalctl -u bootc-fetch-apply-updates.service -b -1   # the previous run
```

**Rollback.** After each boot, greenboot runs health checks. The required checks
are in `rootfs/etc/greenboot/check/required.d/`, and they currently test `sshd`
and `cockpit.socket`. If the checks keep failing, greenboot rolls back to the
previous image. Check the outcome with:

```bash
journalctl -u greenboot-healthcheck.service -b
bootc status
```

**Pausing automatic upgrades.** To stop them, run
`sudo systemctl disable --now bootc-fetch-apply-updates.timer`. Re-enable it
with `sudo systemctl enable --now bootc-fetch-apply-updates.timer`. To upgrade
now, run `sudo bootc upgrade` and then `sudo systemctl reboot`.

**Before you rely on it,** run one manual upgrade and one `bootc rollback` on
the server, so you've seen both work.

## Repo maintenance

### Renovate

Renovate opens pull requests for three things:

- **sops.** A new sops release gets a PR 7 days after it was published, so a
  fresh release has time to be flagged. The PR updates `SOPS_VERSION` and
  `SOPS_SHA256` together.
- **Fedora.** A PR appears when Fedora marks a release stable in
  [`releases.json`](https://fedoraproject.org/releases.json). Pre-release tags
  such as `45 Beta` are ignored.
- **GitHub Actions.** Updates to actions and their SHA pins.

Renovate also keeps the Dependency Dashboard issue up to date. Check it now and
then.

**sops PRs merge themselves.** The `automerge-sops` workflow merges a sops PR
once its build passes, but only if all of these hold:

- Renovate opened it, from a `renovate/` branch, and it isn't a draft.
- It changes only `Containerfile`, and only the two `ARG SOPS_*` lines.
- The new SHA-256 matches the checksum published with that release.
- The head commit is the one that passed the build.

Merging publishes a new `:stable` image. The server picks it up at the next
weekly upgrade. If a sops PR fails any check, its workflow run fails and the PR
stays open. Look at the run log, then fix it by hand or close the PR.

**Fedora and Actions PRs are never merged automatically.** For each one:

1. Read the diff. A Fedora major release is a bigger change than a package
   update, so check the build log for renamed or removed packages.
2. Wait for the `build` check to pass. Pull request builds never publish.
3. Merge it. The merge to `main` publishes a new `:stable` image.

A Fedora PR can fail to build if `releases.json` lists a release before its
`fedora-bootc` tag appears on quay.io. It stays open until the tag is published.

### Update sops manually

```bash
scripts/bump-sops.sh              # use the latest release
scripts/bump-sops.sh v3.13.4      # or a specific version
```

The script updates `SOPS_VERSION` and `SOPS_SHA256` together and checks the
binary against the release's published checksum. Review the diff, then commit
both lines in the same commit.

### Update Fedora base image

Renovate opens this PR when Fedora marks a release stable (see
[Renovate](#renovate)). To move by hand instead:

1. Check the [Fedora release schedule](https://fedoraproject.org/wiki/Releases)
   and pick the release to move to. Stay on a currently supported release.
2. Change the `FROM` line in `Containerfile`.
3. Open a PR and wait for the build to pass. Check the build logs for package
   names that changed between releases.
4. Merge. Then upgrade the server with `sudo bootc upgrade` and reboot.

Test the new release on a pull request before you move the server to it.

Renovate only proposes stable releases, and `releases.json` is the source of
truth. quay.io publishes tags such as `45` and `46` before they're stable, so
don't pin one until `releases.json` lists it as a stable release.

### Weekly rebuild

CI rebuilds the image every Thursday at 02:00 KST (Wednesday 17:00 UTC). This
picks up Fedora package fixes even when nothing in the repo has changed.

CI publishes only when the image contents changed. It fingerprints the image
(every file and symlink on the root filesystem, plus the installed packages)
and compares the result with the `org.homelab.image-fingerprint` label on the
published `:stable`. If they match, nothing is pushed, so the server sees no new
image and doesn't reboot. The job summary shows the decision and the fingerprint.

The check fails open. If the published image can't be read, or has no label, CI
publishes. It only skips when the fingerprints match exactly.

**Force a publish** from the Actions tab: run the workflow manually with
`force` set to true.

Scripts in `scripts/image-fingerprint.sh` define what's covered. The excluded
paths are listed at the top of that file. The server applies new images in its
weekly upgrade (see [Automatic upgrades](#automatic-upgrades)).

### Update GitHub Actions

Renovate proposes updates to the actions, including the SHA pins. Review them
the same way as other Renovate PRs. Don't replace a SHA pin with a tag.

### Upgrade to a new image

Once a change is merged and `:stable` is published, the server picks it up in
its next weekly upgrade. To apply it sooner, run
`sudo bootc upgrade` and reboot. If a boot fails, greenboot rolls back on its
own; to roll back by hand, run `sudo bootc rollback` and reboot.

## Known gaps

- **Scheduled rebuilds stop after 60 days without repo activity.** GitHub
  disables scheduled workflows on repos with no commits for 60 days. Re-enable
  the workflow from the Actions tab if that happens, or push a commit.
- **No service definitions yet.** Caddy, Vaultwarden and the other services are
  still to be added as quadlets.
- **No backups yet.** A restic service and timer are still to be added.

## Pre-change checklist

- [ ] No secrets, keys, passwords or real hostnames in the diff (public keys are fine)
- [ ] Any key change adds or removes exactly the lines you intended
- [ ] `build` check passes on the pull request
- [ ] Commit messages follow the conventional commits style used here
- [ ] Changes that affect the server are noted in the PR, with the steps to
      apply them
