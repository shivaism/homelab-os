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
| `.github/workflows/build.yml` | CI: builds on pull requests, publishes from `main` when the image changes, rebuilds weekly |
| `scripts/image-fingerprint.sh` | Fingerprints the image contents, to skip publishing unchanged images |
| `rootfs/usr/bin/photos-ingest` | Files dated photos from `inbox/` into the archive and outbox |
| `rootfs/usr/bin/photos-review` | Web page for dating inbox photos and videos, and writing their EXIF |
| `rootfs/usr/share/photos-review/` | The review page's HTML and JavaScript |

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

## Storage and backups

> **Status: planned.** This describes the target layout. The tmpfiles rules,
> the data-directory unit, and the backup jobs aren't in the repo yet.

Data falls into three areas, by where it lives and how it's protected.

| Location | What | Backup |
|---|---|---|
| `/var/srv/data/` (SATA SSD) | Service state and dumps, documents, photos | See below |
| `/var/lib/secrets/` (NVMe, root only) | Keys, encrypted credentials, tool configs | Restic |
| Container images, caches, rclone bisync state | Rebuildable | None |

### Data disk: `/var/srv/data`

The data disk is mounted by `var-srv-data.mount`, and it's shared over Samba, so
only put data here that's safe to share.

```
/var/srv/data/
├── services/<name>/        # live state for each service
│   └── dumps/              # consistent copies of databases, overwritten each night
├── documents/              # two-way sync with Google account A, backed up by restic
│   └── code-view/          # generated Forgejo checkouts, exported one-way
└── photos/                 # archive laid out like Google Photos, plus two staging folders
    ├── YYYY/MM/            # permanent archive, sorted by capture date
    ├── inbox/              # uploads from the phone, dated in photos-review, then ingested
    ├── outbox/             # hard links to new files, synced to the Pixels
    ├── manifest            # original and archived SHA-256 of each file, for duplicate checks
    └── .review             # which inbox files have been dated, and their hashes
```

- **Documents** sync both ways with Google account A, so you can edit them in
  Drive Web, the mobile app, or over Samba from your desktop and laptop. Account
  B holds the restic snapshots.
  - A change made on the server syncs shortly after the last save. A watcher
    starts a sync a few seconds after activity stops. Changes made in Drive are
    picked up by a timer every 15 minutes, since the server can't see them
    directly.
  - Syncs don't overlap. A lock file makes a second run wait for the first.
  - `code-view/` is excluded from the watcher. It's exported on its own
    schedule, so it wouldn't trigger a sync.
- **`code-view`** holds plain-file checkouts of each Forgejo repo. It's exported
  from Git, so edits made in Drive are overwritten on the next export.
- **Photos** follow the flow described in [Photos](#photos) below.

### Secrets: `/var/lib/secrets/`

One flat directory, owned by root with mode `0700`, outside the shared data disk.

```
/var/lib/secrets/
├── ssh_host_ed25519_key(.pub)   # linked from /etc/ssh
├── id_ed25519_homelab(.pub)     # the server's outbound key, for the routers
├── credential.secret            # systemd-creds host key, linked from /var/lib/systemd
├── rclone.conf                  # Google OAuth tokens, read via RCLONE_CONFIG
├── restic_password              # read via RESTIC_PASSWORD_FILE
└── *.cred                       # systemd-creds encrypted values, one per secret
```

The symlinks are created at boot by a tmpfiles rule. The real files stay in
`/var/lib/secrets/`, so backups always capture the actual keys, not links.

### Backups

Restic runs nightly and backs up two paths:

```bash
restic backup /var/srv/data/services /var/srv/data/documents /var/lib/secrets \
  --exclude-caches --exclude-file /etc/homelab/restic-excludes
```

- **`services/`** includes each service's `dumps/` directory, and skips
  directories that contain a `CACHEDIR.TAG` file. Those directories hold caches.
- **`documents/`** is backed up in full, except `code-view/`, which is generated
  from Git. The exclude file lists `/var/srv/data/documents/code-view`.
- **`/var/lib/secrets/`** holds the keys and encrypted values, and it's backed up
  in full.
- **`/etc/homelab/restic-excludes`** lists any other paths to skip, one pattern per
  line. It lives in `rootfs/etc/homelab/` in the repo. It's empty until you need it.

Each database service writes a consistent copy into `dumps/` before the backup
runs. Vaultwarden uses `sqlite3 .backup`. Forgejo uses `forgejo dump` with
`--skip-repository`, which writes the database and configuration, and leaves the
repositories out of the dump. Restic never backs up a live database file.

Forgejo's repositories are backed up as live files. Restic deduplicates them,
so each night stores only the changes. The risk is a repository copied while a
push is writing to it. For a light-traffic server, that's unlikely. If it
matters, pause Forgejo for a few seconds before the backup runs.

| Target | Method |
|---|---|
| Google account B, `Snapshots/` folder | Restic, nightly |
| External drive | `restic copy`, run only when the drive is mounted |

Retention keeps 7 daily, 4 weekly and 6 monthly snapshots. A `restic check` runs
weekly.

Because documents are in restic, a file deleted in Drive or on the server can be
restored from an earlier snapshot, even after Drive's trash is emptied.

Container images and the rclone bisync cache aren't backed up. The photo library
isn't in restic either. It's protected by the Pixels' Google Photos backups and
by the library itself, as described under [Photos](#photos).

### Photos

The phone is the only camera, and the Pixels are the Google Photos backup. The
server is the hub between them, and the library on the server is the permanent
archive.

```
Phone ──FolderSync──► photos/inbox ──photos-ingest──► photos/YYYY/MM (permanent)
                                                  └─► photos/outbox (hard links)
                                                  FolderSync (two-way, manual)
                                                  ┌───────┴───────┐
                                                Pixel A         Pixel B
                                              (Account A)     (Account B)
```

**The steps, all manual:**

1. **Upload from the phone.** Run FolderSync on the phone. It uploads new photos
   and videos to `photos/inbox/` over Samba, then deletes each one from the
   phone after it uploads.
2. **Date the new files.** Open the review page at `http://<server>:8765` on
   the homelab network. It lists the files that need a date: WhatsApp, WeChat
   and any other file without a camera date. For each one, set the date, time and
   time zone offset, and optionally pin a location on the map. Save it. Camera
   originals aren't listed, since they already have their dates.
3. **Ingest on the server.** Run `sudo photos-ingest`, or `sudo photos-ingest --dry-run` first to see what it would do.
4. **Pull the batch onto the Pixels.** Turn on each Pixel and charge it. Run its
   FolderSync profile, which copies the outbox from the server into a folder that
   Google Photos backs up. Google Photos then uploads the new files to its account.
5. **Free up space on one Pixel.** Once both Pixels show the batch as backed up,
   use Google Photos' **Free Up Space** on either one. The FolderSync profile
   removes the deleted files from the outbox, and from the other Pixel the next
   time it runs.

**What the review page does.** When you save a date, it writes the date, time
zone offset and any location into the file's EXIF with ExifTool, so Google Photos
sees the right date after upload. Videos get their date in UTC, as the format
requires. It also records the file in `photos/.review`, which lets
`photos-ingest` know the file has been dated. If the file changes after review,
it's listed again.

It warns, without blocking the save, if the date you choose is later than the
date in a WhatsApp or WeChat filename. Those dates mark when the file was saved or
received, which is the latest the photo could have been taken.

Thumbnails are generated for photos, including HEIC. Videos show a placeholder.

**What `photos-ingest` does.** For each file in `inbox/`:

- Files that aren't photos or videos are left alone.
- A file is filed only if it's a camera original (it has a camera make and
  capture date), or it's been reviewed and is unchanged since. Anything else is
  listed as needing a date and stays in `inbox/`.
- A file whose original content has already been archived is removed from the
  inbox. Duplicates are detected from the content as it arrived, so a WhatsApp
  re-forward is caught even after it has been dated. The archived copy is
  checked on disk before the inbox copy is removed.
- Any other file is moved into `YYYY/MM/`, using its EXIF capture date. A file
  with no usable date stays in `inbox/`. A name clash keeps both files, with a
  short hash added to the new name.
- A hard link to the file is placed in `outbox/`.
- Files modified in the last minute are skipped, in case the upload is still
  running.

The script and the review page share a lock, so a save and an ingest run can't
overlap.

**The review tool.**

- **Where it lives.** The code is in the image, at `/usr/bin/photos-review` and
  `/usr/share/photos-review/`. Its data is in `/var/srv/data/photos/` (the inbox,
  the archive, `.review` and `manifest`). The thumbnail cache is in
  `/var/cache/photos-review/`, which systemd manages and which is never backed up.
- **How to reach it.** It runs as the `photos-review` service on port 8765, and
  it listens on all interfaces by default. Open `http://<server address>:8765`
  from any device on the homelab network, or over the AmneziaWG VPN if that can
  reach the VLAN.
- **Restricting the address.** To listen on one address only, set
  `PHOTOS_REVIEW_BIND` in `/etc/homelab/photos-review.env` (the file is optional),
  then run `sudo systemctl restart photos-review`.
- **Operating it.** Check its state with `systemctl status photos-review`, and
  read its log with `journalctl -u photos-review`.
- **Limits.** There's no login, and the host has no firewall, so the router is the
  only protection. The page loads Leaflet from cdnjs and map tiles from
  OpenStreetMap, so the browser needs internet access.

**Rules for the Pixels:**

- **Never clear the outbox early.** Free Up Space removes a file from the other
  Pixel as well, so run it only after both Pixels have backed up the batch.
  The sync alone isn't enough. The Google Photos backup is what counts.
- **Keep nothing on the phones after upload.** FolderSync removes files from the
  phone once they're on the server.
- **Check the counts.** Before you clear the outbox, check that both Pixels show
  the same number of files as the outbox.
- **Keep the Pixels on a restricted network.** The Pixel XL no longer gets
  security updates, so keep it away from your general devices.

**If something goes missing.** The library is the safety net. If a Pixel missed
a batch, hard-link those files from `YYYY/MM/` into `outbox/` again. The next
FolderSync run sends them to the Pixels, and the Pixel backs them up.

**Checking the Google Photos copy.** Google's API no longer lets rclone or other
tools read your full library, so this check is manual. Every few months, export
your library from [Google Takeout](https://takeout.google.com), and compare it
with `photos/YYYY/MM/` by file name, date and size. Copy anything missing into
place: from the export into `photos/YYYY/MM/`, or from there into `outbox/` if
the Pixels need it.

### Recovery

Keep these on paper, in a safe, away from the server:

- The restic repository password
- The Vaultwarden master password
- The 2FA recovery codes for each account (Google, the domain registrar, the DNS provider)

Keep an encrypted copy of the restic repository on an external drive, separate
from the server. Keep your Vaultwarden vault synced to at least one device, and
check that it includes the `credential.secret` attachment and the plaintext secret values.

A rebuild goes in this order:

1. Install the image, then mount the data disk.
2. Restore `/var/lib/secrets/` from restic, using the password from paper.
3. Restore the service data and dumps. Restore Vaultwarden first, if you use it.
4. Start the services. The restored `.cred` files decrypt without re-entering values.

The photo library isn't in restic. If the server is lost, rebuild `photos/YYYY/MM/`
from Google Takeout, which holds everything the Pixels have backed up. Anything
still on the phone or in Google Photos on the Pixels is also a source.

Test a restore into a scratch directory every few months, including
`credential.secret` and one database.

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

### Keeping the image current

Nothing updates automatically except the weekly rebuild. Each rebuild installs
the latest Fedora packages, so packages stay current without any changes here.
Check these by hand:

| What | When | How |
|---|---|---|
| Fedora release | Each April and October | Check [`releases.json`](https://fedoraproject.org/releases.json) for a new stable release |
| GitHub Actions pins | Every few months | See below |
| Fedora packages | Automatic | Weekly rebuild, plus a merge when you change something |

### Update the Fedora base image

Fedora releases roughly every six months. Move to a new release when the
previous one is near end-of-life, or when you want its newer packages.

1. Check [`releases.json`](https://fedoraproject.org/releases.json) for the
   latest **stable** release. A beta appears as `45 Beta`. Quay.io publishes
   tags such as `45` before they're stable, so don't pin one until it's listed.
2. Change the `FROM` line in `Containerfile`.
3. Open a PR and wait for the build to pass. Check the build log for package
   names that changed between releases.
4. Merge. Then upgrade the server with `sudo bootc upgrade` and reboot.

Test the new release on a pull request before you move the server to it.

### Update GitHub Actions

The actions are pinned to commit SHAs, with the version in a comment. To update
one, find the commit for the new tag, then change both the SHA and the comment:

```bash
gh api repos/actions/checkout/commits/v7 --jq .sha
```

Don't replace a SHA pin with a tag. Tags can move, and a SHA can't.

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
- **The photo workflow isn't configured yet.** It still needs a Samba share for
  `photos/inbox/` and `photos/outbox/`, FolderSync profiles on the phone and on
  each Pixel, and the directories created on the data disk.
- **The review page hasn't run on the server.** It's been tested with stub tools
  on a Mac. On the server, check that ExifTool reads and writes dates, that
  ImageMagick and `heif-convert` make HEIC thumbnails, and that video dates land
  where Google Photos expects. Test with one file of each type before a real batch.
- **The review page has no login.** It's meant for the homelab network only.
- **Drive changes are polled.** Edits made in Drive or the mobile app are picked
  up by a 15-minute timer. Google Drive's Changes API could report them within
  about a minute, with a cheap check that starts a sync only when something
  changed. Explore this once the basic sync is working, and test it against the
  account before relying on it.

## Pre-change checklist

- [ ] No secrets, keys, passwords or real hostnames in the diff (public keys are fine)
- [ ] Any key change adds or removes exactly the lines you intended
- [ ] `build` check passes on the pull request
- [ ] Commit messages follow the conventional commits style used here
- [ ] Changes that affect the server are noted in the PR, with the steps to
      apply them
