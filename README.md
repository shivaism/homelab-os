# homelab-os

The operating system for my homelab server, built as a
[bootc](https://containers.github.io/bootc/) image on
[Fedora bootc](https://docs.fedoraproject.org/en-US/bootc/).

CI builds the image from the `Containerfile` and publishes it to GitHub
Container Registry. The server installs from that image and follows it for
updates.

- Image: `ghcr.io/shivaism/homelab-os`
- Tags: `:stable` (what the server tracks) and `:sha-<short>` (one per published
  build, for pinning or rolling back). A commit that doesn't change the image
  isn't published, so it has no `:sha-` tag.

## Repository layout

| Path | Purpose |
|---|---|
| `Containerfile` | The OS: base image, packages, services, users |
| `rootfs/` | Files copied into the image: SSH policy, authorized keys, units, scripts and config |
| `rootfs/usr/lib/sysusers.d/homelab.conf` | Service users, such as `photos`, created at boot |
| `rootfs/etc/smartd.conf` | Drive health monitoring and self-test schedule |
| `rootfs/usr/libexec/homelab/homelab-notify` | Sends one alert to the journal and to ntfy |
| `rootfs/usr/libexec/homelab/homelab-upgrade` | Upgrades to `:stable`, checks the digest, finalises, and reboots |
| `rootfs/usr/libexec/homelab/homelab-upgrade-verify` | After a reboot, checks that the expected image is running, and emails the result |
| `rootfs/etc/systemd/system/boot.automount` | Masks the `/boot` automount, which drops staged upgrades |
| `rootfs/usr/libexec/homelab/vaultwarden-dump` | Nightly consistent copy of the Vaultwarden database, for restic |
| `rootfs/usr/libexec/homelab/homelab-health` | Checks disks, units, SMART, backups, certificates, services, and photos |
| `rootfs/usr/libexec/homelab/smart-notify` | Passes smartd warnings to `homelab-notify` |
| `rootfs/usr/share/homelab/health/expected-drives` | The drives `homelab-health` requires to be present and SMART-healthy |
| `rootfs/etc/systemd/system/homelab-data-dirs.service` | Creates the data disk's directory layout, with owners, once it's mounted |
| `.github/workflows/build.yml` | CI: builds on pull requests, publishes from `main` when the image changes, rebuilds weekly |
| `scripts/image-fingerprint.sh` | Fingerprints the image contents, to skip publishing unchanged images |
| `rootfs/usr/bin/photos-ingest` | Files dated photos from `Scratch/Photos/Inbox/` into the archive and `Scratch/Photos/Outbox/` |
| `rootfs/usr/bin/photos-review` | Web page for dating inbox photos and videos, and writing their EXIF |
| `rootfs/usr/share/photos-review/` | The review page's HTML and JavaScript |
| `rootfs/usr/libexec/homelab/github-export` | Exports GitHub repos into `Documents/Projects/` |
| `rootfs/etc/systemd/system/github-export.service` | The export job, run as the `sync` user |
| `rootfs/etc/systemd/system/github-export.timer` | Runs the export every day at 03:40 |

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

**Users.** The admin account, `shiva`, is created in the Containerfile. Service
accounts are defined in `rootfs/usr/lib/sysusers.d/homelab.conf` and created at
boot. Add new service users there, not with `useradd`. On bootc, `/etc/passwd` and
`/etc/shadow` keep local changes, so once you've set a password on the server, a
user added to the image with `useradd` may never reach it.

**Cockpit.** Cockpit's web console listens on port 9090 and accepts your account
password. It includes a terminal, so it's a second way in that doesn't need your
SSH key. That's a deliberate choice for convenience. The router keeps port 9090
private, so keep the sudo password strong. To close it later, bind Cockpit to
localhost and reach it through `ssh -L 9090:localhost:9090`, or remove it.

## Storage

> **Status: partly planned.** The data disk mount and the directory unit are in
> the repo. The secrets tmpfiles rules and the backup and sync jobs aren't yet.

Data falls into three areas, by where it lives and how it's protected.

| Location | What | Backup |
|---|---|---|
| `/var/srv/data/` (SATA SSD) | Service state and dumps, documents, photos | See below |
| `/var/lib/homelab/` (NVMe, root only) | Secrets, alerting settings, and host config | Restic |
| Container images, caches, rclone bisync state | Rebuildable | None |

### Data disk: `/var/srv/data`

The data disk is mounted by `var-srv-data.mount`, after an fsck. Then
`homelab-data-dirs.service` creates the top-level directories, with the right
owners. It only runs once the disk is mounted, so it never creates them on the OS
disk by mistake.

Three directories are shared over Samba: `Documents/`, `Photos/` (the archive) and
`Scratch/` (photo uploads waiting to be dated, and the photo outbox for the Pixels). Never share
`Apps/`, which holds service state and database dumps, including Vaultwarden's.

```
/var/srv/data/
├── Apps/<name>/        # live state for each service
│   └── dumps/              # consistent copies of databases, overwritten each night
├── Documents/              # two-way sync with the Main Account, backed up by restic
│   └── Projects/          # generated GitHub checkouts, exported one-way
├── Photos/                 # the permanent archive, laid out like Google Photos
│   └── YYYY/MM/            # sorted by capture date
└── Scratch/                # staging areas, shared over Samba
    └── Photos/             # photo staging
        ├── Inbox/          # uploads from the phone, dated in photos-review, then ingested
        ├── Outbox/         # hard links to new files, synced to the Pixel XL
        ├── manifest        # JSON lines: original and archived SHA-256 of each file, for duplicate checks
        └── .review         # JSON lines: which inbox files have been dated, and their hashes
```

- **Documents** sync both ways with the Main Account, so you can edit them in
  Drive Web, the mobile app, or over Samba from your desktop and laptop. The restic
  snapshots go to the Backup Account, and a read-only copy of `Documents` goes to the
  Mirror Account (see [Drive mirror](#drive-mirror)).
  - A change made on the server syncs shortly after the last save. A watcher
    starts a sync a few seconds after activity stops. Changes made in Drive are
    picked up by a timer every 15 minutes, since the server can't see them
    directly.
  - Syncs don't overlap. A lock file makes a second run wait for the first.
  - `Projects/` is excluded from the watcher. It's exported on its own
    schedule, so it wouldn't trigger a sync.
- **`Projects`** holds plain-file checkouts of each GitHub repo. It's exported
  from Git, so edits made in Drive are overwritten on the next export. See
  [GitHub project export](#github-project-export).
- **Photos** follow the flow described in [Photos](#photos) below.

### Renaming the data folders

The data folders were renamed to capitalised names: `Apps`, `Documents`, `Photos` and
`Scratch` at the top level, with `Scratch/Photos`, `Scratch/Photos/Inbox` and
`Scratch/Photos/Outbox` below. The Samba shares have the same names. Existing servers need
this one-time rename. Run the moves on the server **right before** the upgrade, and then
run `sudo /usr/libexec/homelab/homelab-upgrade` straight away, since that reboots. The new
boot then finds the folders where it expects them. The running services keep working until
that reboot, so don't leave a gap between the moves and the upgrade:

```bash
sudo mv /var/srv/data/apps /var/srv/data/Apps
sudo mv /var/srv/data/documents /var/srv/data/Documents
sudo mv /var/srv/data/photos /var/srv/data/Photos
sudo mv /var/srv/data/scratch /var/srv/data/Scratch
sudo mv /var/srv/data/Scratch/photos /var/srv/data/Scratch/Photos
sudo mv -T /var/srv/data/Scratch/Photos/inbox /var/srv/data/Scratch/Photos/Inbox
sudo mv -T /var/srv/data/Scratch/Photos/outbox /var/srv/data/Scratch/Photos/Outbox
```

After the reboot into the new image, three follow-ups:

- **Drive sync:** bisync keeps its state per local path, so the first run after the rename
  needs a resync. Run the resync command from the Drive sync section again, and check the
  result before the timers run.
- **Restic:** the paths in the backup have changed, so the first backup after the rename
  reads all the files again. Deduplication keeps the upload small.
- **Mac:** reconnect the shares using the new names, `smb://homelab/Documents` and so on.

### Network shares

Three folders are shared over SMB: `Documents` (read-write), `Photos` (the archive,
read-write) and `Scratch` (the photo uploads and outbox, read-write). The config is
`rootfs/etc/samba/smb.conf` in the repo. Only the home network and the VPN can connect.
The router is the firewall, since the host has none. Its zone forwarding (`lan` and `vpn`
to `homelab`) controls who can reach the shares.

The shares are in the image, but the server needs these steps once. The first two
change the photo folders, so do them after the upgrade that includes this change.

1. **Move the photo staging folders.** The inbox and outbox move out of `Photos/`, so the
   archive holds only the archive. Stop uploads first (pause FolderSync on the phone):

   ```bash
   sudo install -d -m 2775 -o photos -g photos /var/srv/data/Scratch/Photos
   sudo mv -T /var/srv/data/Photos/Inbox /var/srv/data/Scratch/Photos/Inbox
   sudo mv -T /var/srv/data/Photos/Outbox /var/srv/data/Scratch/Photos/Outbox
   sudo mv /var/srv/data/Photos/manifest /var/srv/data/Photos/.review /var/srv/data/Photos/.ingest.lock /var/srv/data/Scratch/Photos/
   ```

   The `-T` flags are there because the boot-time setup already creates empty `Inbox` and
   `Outbox` folders in the new location. Without them, the move would nest the folders
   inside those. If a folder isn't empty, the move fails, so check what's in it first.

   Check the result with `ls -la /var/srv/data/Photos /var/srv/data/Scratch/Photos`. Then run
   `sudo photos-ingest --dry-run` to confirm it still finds the inbox.

2. **Set the Samba passwords.** You'll be asked for each one twice. Use the admin password
   for `shiva`, and a new one for the phone's `foldersync` account, kept in Vaultwarden:

   ```bash
   sudo smbpasswd -a shiva
   sudo smbpasswd -a foldersync
   ```

3. **Check the router's zone forwarding.** The `lan` and `vpn` zones must forward to
   `homelab` (under Network → Firewall → Zones). They already do, so Samba needs no
   traffic rule. A rule is only needed if that forwarding is removed.

4. **Start Samba:**

   ```bash
   sudo systemctl enable --now smb.service
   ```

**Connecting from the Mac.** In Finder, choose **Go → Connect to Server**, and enter
`smb://homelab/Documents` (or the server's address, if the name doesn't resolve). Sign in
as `shiva` with the Samba password. Repeat for `Photos` and `Scratch` as needed.

**Connecting the phone.** In FolderSync, add an account of type SMB: server `homelab`,
share `Scratch`, user `foldersync`. For the upload profile, use the remote folder
`Photos/Inbox`, upload flat, and delete from the phone after upload. The Pixel XL's outbox
profile uses the same account, with the remote folder `Photos/Outbox`.

### Drive sync

`Documents/` syncs both ways with the personal Google Drive (Main Account), using rclone
bisync. The sync runs as the `sync` user and has three parts:

- `homelab-drive-sync.timer` runs the sync every 15 minutes, which picks up changes made in
  Drive.
- `homelab-drive-watch.service` starts a sync a few seconds after a change under
  `Documents/` stops. It skips `Projects/`.
- `drive-sync` is the script that runs bisync. A failed run stops early rather than
  deleting anything: `--max-delete 10` aborts a run that would delete more than 10% of the
  files.

Google Docs, Sheets and Slides are exported to `docx`, `xlsx` and `pptx`. Edited Office files
stay Office files; they aren't converted back into Google Docs. If a file changes on both
sides, bisync keeps both copies, with a `.conflict` suffix.

The sync token has full access to the account, because a two-way sync has to write to Drive.
It's separate from the restic one, so either can be revoked alone.

**Setup, once.** Run these after the image with these units is on the server.

1. On the Mac, create the rclone remote in its own config file, so your existing remotes
   stay as they are. The remote must be named `personal`:

   ```bash
   rclone --config ~/rclone-personal.conf config
   ```

   Choose a new remote named `personal`, type `drive`, and scope `drive` (option 1, full
   access). Leave the other options at their defaults, and sign in as the Main Account in the browser.

2. Copy that file to the server, encrypt it there, and delete the plaintext on both machines:

   ```bash
   scp ~/rclone-personal.conf homelab:rclone-personal.conf && rm ~/rclone-personal.conf
   ```

   On the server:

   ```bash
   sudo systemd-creds encrypt --with-key=host --name=rclone-personal.conf ~/rclone-personal.conf /var/lib/homelab/secrets/rclone-personal.conf.cred && shred -u ~/rclone-personal.conf
   ```

3. Run the first sync as a resync. It's the riskiest step, because it decides what happens to
   files present on both sides. Read the log when it finishes:

   ```bash
   sudo systemd-run --wait --pipe -p User=sync -p Group=sync -p CacheDirectory=drive-sync -p StateDirectory=drive-sync -p Environment=HOME=/var/lib/drive-sync -p LoadCredentialEncrypted=rclone-personal.conf:/var/lib/homelab/secrets/rclone-personal.conf.cred /usr/libexec/homelab/drive-sync resync
   ```

   The first run copies the whole Drive, which is about 6 GB, so it takes a while. Check the
   result in `Documents/` before you turn on the timers.

4. Turn on the timer and the watcher:

   ```bash
   sudo systemctl enable --now homelab-drive-sync.timer homelab-drive-watch.service
   ```

### Drive mirror

`Documents` is mirrored one way to a second Google account, the Mirror Account, each night at 03:30
KST, by `drive-mirror`. The mirror only receives copies. The job reads `Documents` and can't
write to it, so nothing comes back from the Mirror Account. The Mirror Account is a read-only copy in practice:
don't edit files there, since the next run overwrites them.

- **Deletions** in `Documents` are deleted in the Mirror Account too. They go to the Mirror Account's Drive
  trash, which Google empties after 30 days. A run that would delete more than 50 files stops
  and fails, so check it before you let it run again.
- **Scope:** the mirror's token uses `drive.file`, so it can only change files that rclone
  creates in the Mirror Account, not anything else in that account.
- **Storage:** all of `Documents` counts toward the Mirror Account's storage, which Google Photos backups also use. Check there's room before
  the first run.

**Setup, once.** Run these after the image with these units is on the server.

1. On the Mac, create the rclone remote in its own config file. The remote must be named
   `mirror`:

   ```bash
   rclone --config ~/rclone-mirror.conf config
   ```

   Choose a new remote named `mirror`, type `drive`, and scope `drive.file` (option 3). Leave
   the other options at their defaults, and sign in as the Mirror Account in the browser.

2. Copy the file to the server, and delete the plaintext on the Mac:

   ```bash
   scp ~/rclone-mirror.conf homelab:rclone-mirror.conf && rm ~/rclone-mirror.conf
   ```

3. On the server, encrypt it and delete the plaintext:

   ```bash
   sudo systemd-creds encrypt --with-key=host --name=rclone-mirror.conf ~/rclone-mirror.conf /var/lib/homelab/secrets/rclone-mirror.conf.cred && shred -u ~/rclone-mirror.conf
   ```

4. Run the first copy by hand, and check the log. It copies all of `Documents`, which takes a
   while:

   ```bash
   sudo systemd-run --wait --pipe -p User=sync -p Group=sync -p CacheDirectory=drive-mirror -p StateDirectory=drive-mirror -p Environment=HOME=/var/lib/drive-mirror -p LoadCredentialEncrypted=rclone-mirror.conf:/var/lib/homelab/secrets/rclone-mirror.conf.cred /usr/libexec/homelab/drive-mirror
   ```

5. Turn on the timer. The health check only starts reporting the mirror after this:

   ```bash
   sudo systemctl enable --now homelab-drive-mirror.timer
   ```

### Homelab state: `/var/lib/homelab/`

All host-specific state lives in one root-owned directory, outside the shared data
disk. The three subdirectories split it by sensitivity. The tmpfiles rule in
`rootfs/usr/lib/tmpfiles.d/homelab-dirs.conf` creates them at boot, with these modes.

```
/var/lib/homelab/
├── secrets/                     # 0700: keys and encrypted values
│   ├── ssh_host_ed25519_key(.pub)   # linked from /etc/ssh
│   ├── id_ed25519_homelab(.pub)     # the server's outbound key, for the routers
│   ├── credential.secret            # systemd-creds host key, linked from /var/lib/systemd
│   ├── rclone.conf                  # Google OAuth tokens, read via RCLONE_CONFIG
│   ├── restic_password              # read via RESTIC_PASSWORD_FILE
│   ├── gmail_app_password.cred      # systemd-creds encrypted, read by msmtp
│   └── *.cred                       # systemd-creds encrypted values, one per secret
├── alerting/                    # 0700: where alerts go
│   ├── ntfy-topic
│   ├── healthchecks-url
│   ├── alert-email
│   └── msmtprc
└── config/                      # 0755: host settings the services read
    ├── caddy-allowed.caddyfile
    └── photos-review.env        # optional
```

The symlinks are created at boot by a tmpfiles rule. The real files stay in
`/var/lib/homelab/`, so backups always capture the actual keys, not links.

### Backups

**Status.** The Vaultwarden dump and the restic job are in the image. Restic isn't running
until the repository is set up (see [Setting up restic](#setting-up-restic)), and the
router backup job isn't built yet.

Restic runs nightly and backs up three paths:

```bash
restic backup /var/srv/data/Apps /var/srv/data/Documents /var/lib/homelab \
  --exclude-caches --exclude-file /usr/share/homelab/restic-excludes
```

- **`Apps/`** includes each service's `dumps/` directory, and skips
  directories that contain a `CACHEDIR.TAG` file. Those directories hold caches.
- **`Documents/`** is backed up in full, including the exported `Projects/`
  trees. Restic deduplicates them, so each night stores only what changed.
- **`/var/lib/homelab/`** holds the secrets, alerting settings, and host config, and
  it's backed up in full.
- **`/usr/share/homelab/restic-excludes`** lists any other paths to skip, one pattern
  per line. It lives in `rootfs/usr/share/homelab/` in the repo.

**Router configs (planned).** The two routers will be backed up by the server, not by
hand. A nightly job will SSH to each router with the server's outbound key, run
`sysupgrade -b` on it, and copy the archive to
`/var/lib/homelab/backups/routers/<name>/`. Restic will cover that path with the rest
of `/var/lib/homelab`, so the archives go off-site with everything else.

- **Restore** is one step on a reflashed router: copy the archive back, then run
  `sysupgrade -r`. The archive holds the config and the secrets, so nothing needs
  decrypting or editing.
- **Custom files** must be listed in the router's `/etc/sysupgrade.conf`, such as
  scripts and the AmneziaWG config. A file that isn't listed isn't in the archive.
- **Test a restore** once on a spare router, or after a reset. An untested backup
  isn't a backup.

Each database service writes a consistent copy into `dumps/` before the backup
runs. Restic never backs up a live database file.

**Vaultwarden.** `homelab-vaultwarden-dump.timer` runs at 01:30 KST each night, as the
`vaultwarden` user. It writes `Apps/vaultwarden/dumps/db.sqlite3` with `sqlite3 .backup`,
which copes with the database being in use. The copy must pass `PRAGMA integrity_check`
before it replaces the previous dump, and a success is recorded with `backup-succeeded`,
so the health check alerts if the dump stops running. The live database is not what
restic should back up; the dump is.

| Target | Method |
|---|---|
| Backup Account (`<backup-account-email>`), `Backups` folder | Restic, nightly |
| External drive | `restic copy`, run only when the drive is mounted |

Retention keeps 7 daily, 4 weekly and 6 monthly snapshots. A `restic check` runs
weekly.

Because documents are in restic, a file deleted in Drive or on the server can be
restored from an earlier snapshot, even after Drive's trash is emptied.

#### Setting up restic

The repository lives in a `Backups` folder at the top of the Backup Account's Google Drive.
The rclone remote uses the `drive.file` scope, so its token can only see files that rclone
creates, not the rest of the Drive. Don't use the full `drive` scope.

Google Photos on that account counts against the same storage quota, so check that there's
room for the repository before the first backup.

1. On the Mac, create the rclone remote. The remote must be named `gdrive`:

   ```bash
   brew install rclone
   rclone config
   ```

   Choose a new remote named `gdrive`, type `drive`, and scope `drive.file` (option 3).
   Leave the other options at their defaults, and sign in as the Backup Account (<backup-account-email>) in the
   browser.

2. Copy the config to the server and encrypt it there, then delete the plaintext:

   ```bash
   scp ~/.config/rclone/rclone.conf homelab:rclone.conf
   ```

   On the server:

   ```bash
   sudo systemd-creds encrypt --with-key=host --name=rclone.conf ~/rclone.conf /var/lib/homelab/secrets/rclone.conf.cred && shred -u ~/rclone.conf
   ```

3. Generate the repository password on the Mac, and store it in Vaultwarden and on paper
   (see [Recovery](#recovery)). Then encrypt it on the server:

   ```bash
   openssl rand -base64 32
   ```

   On the server, paste the password at the prompt:

   ```bash
   read -rs RESTIC_PW && printf %s "$RESTIC_PW" | sudo systemd-creds encrypt --with-key=host --name=restic_password - /var/lib/homelab/secrets/restic_password.cred && unset RESTIC_PW
   ```

4. Create the repository. The same command runs any restic command. Replace `init` with
   `snapshots` to list them:

   ```bash
   sudo systemd-run --wait --pipe -p CacheDirectory=restic -p LoadCredentialEncrypted=restic_password:/var/lib/homelab/secrets/restic_password.cred -p LoadCredentialEncrypted=rclone.conf:/var/lib/homelab/secrets/rclone.conf.cred /usr/libexec/homelab/restic-backup init
   ```

5. Run the first backup now, and check its log:

   ```bash
   sudo systemctl start homelab-restic-backup.service && journalctl -u homelab-restic-backup.service --no-pager | tail -20
   ```

   The first backup uploads everything, so it may take longer than the 90-minute cap. Restic
   keeps the data it has already uploaded, so later runs should pick up where it stopped.

The timers are enabled in the image, so they run from the next upgrade on. Before that, run
`sudo systemctl enable --now homelab-restic-backup.timer homelab-restic-check.timer`.

Container images and the rclone bisync cache aren't backed up. The photo library
isn't in restic either. It's protected by the Pixel XL's Google Photos backups and
by the library itself, as described under [Photos](#photos).

### Photos

The phone is the only camera, and the Pixel XL is the Google Photos backup. It's
signed in to both Google accounts, and a batch goes to each account in turn. The
server is the hub, and the library on the server is the permanent archive.

```
Phone ──FolderSync──► Scratch/Photos/Inbox ──photos-ingest──► Photos/YYYY/MM (permanent)
                                                          └─► Scratch/Photos/Outbox (hard links)
                                                  FolderSync (two-way, manual)
                                                        │
                                                    Pixel XL
                                       Main Account, then Mirror Account
```

**The steps, all manual:**

1. **Upload from the phone.** Run FolderSync on the phone. It uploads new photos
   and videos to `Scratch/Photos/Inbox/` over Samba, logged in as `foldersync`, then deletes
   each one from the phone after it uploads.
2. **Date the new files.** Open the review page at `https://photos.shiva.co` from
   the home network or the VPN. It lists the files that need a date: WhatsApp, WeChat
   and any other file without a camera date. For each one, set the date, time and
   time zone offset, and optionally pin a location on the map. Save it. Camera
   originals aren't listed, since they already have their dates.
3. **Ingest on the server.** Run `sudo photos-ingest`, or `sudo photos-ingest --dry-run` first to see what it would do.
   It switches to the `photos` user straight away, so it never parses files as root.
4. **Pull the batch onto the Pixel XL.** Turn it on and charge it. Run its
   FolderSync profile, which copies the outbox from the server into a folder that
   Google Photos backs up. With Google Photos set to the Main Account, wait until the
   batch shows as backed up.
5. **Back up to the Mirror Account.** Switch Google Photos to the Mirror Account, and wait until the
   batch shows as backed up there too. Don't free up space in between.
6. **Free up space.** Once both accounts show the batch as backed up, use Google
   Photos' **Free Up Space**. The FolderSync profile then removes the deleted
   files from the outbox on its next run.

**What the review page does.** When you save a date, it writes the date, time
zone offset and any location into the file's EXIF with ExifTool, so Google Photos
sees the right date after upload. Videos get their date in UTC, as the format
requires. It also records the file in `Scratch/Photos/.review`, which lets
`photos-ingest` know the file has been dated. If the file changes after review,
it's listed again.

It warns, without blocking the save, if the date you choose is later than the
date in a WhatsApp or WeChat filename. Those dates mark when the file was saved or
received, which is the latest the photo could have been taken.

Thumbnails come from `vipsthumbnail`, which handles JPEG, PNG, WebP and HEIC.
Videos get a thumbnail from `ffmpegthumbnailer` when Fedora's ffmpeg can decode the
codec. Otherwise they show a placeholder.

To date a batch, tick several files and save once: the date, time, offset and
location apply to all of them. The page keeps the date, time and offset between
files, and remembers the last offset. If you leave the time blank, it asks before
saving midnight.

**What `photos-ingest` does.** For each file at the top level of `Scratch/Photos/Inbox/`:

- Files that aren't photos or videos are left alone. So are dotfiles, such as the
  `._` files macOS creates over Samba, and anything in a subfolder. Configure
  FolderSync to upload flat, with no subfolders.
- Voice notes and other audio (`.opus`, `.ogg`) aren't archived. They stay in
  `Scratch/Photos/Inbox/`, and the stale-inbox alert counts them, so delete them by hand once
  you've listened.
- A file is filed only if it's been reviewed and is unchanged since, or it has a
  real capture date and its name isn't a WhatsApp or WeChat one. A capture date is
  `DateTimeOriginal`, or `CreateDate` or `MediaCreateDate` for videos, from 1990
  onward. Zero dates (`0000:00:00`) don't count. WhatsApp and WeChat files always
  need review, because their dates record when they were saved, and WeChat videos
  can carry a date that isn't the capture time. Anything else stays in `Scratch/Photos/Inbox/`
  and is listed as needing a date. The rule doesn't depend on the phone's make or
  model, so a new phone needs no changes.
- A file whose original content has already been archived is removed from the
  inbox. Duplicates are detected from the content as it arrived, so a WhatsApp
  re-forward is caught even after it has been dated. The archived copy is
  checked on disk before the inbox copy is removed.
- Any other file is moved into `Photos/YYYY/MM/`, using its EXIF capture date. A file
  with no usable date stays in `Scratch/Photos/Inbox/`. A name clash keeps both files, with a
  short hash added to the new name.
- A hard link to the file is placed in `Scratch/Photos/Outbox/`.
- Files modified in the last minute are skipped, in case the upload is still
  running.

The script and the review page share a lock, so a save and an ingest run can't
overlap. Each ingest run also drops `.review` entries for files that have left the
inbox.

**The review tool.**

- **Where it lives.** The code is in the image, at `/usr/bin/photos-review` and
  `/usr/share/photos-review/`. Its data is in `/var/srv/data/Scratch/Photos/` (the inbox,
  `.review` and `manifest`), and the archive it files into is `/var/srv/data/Photos/`. The thumbnail cache is in
  `/var/cache/photos-review/`, which systemd manages and which is never backed up.
  Thumbnails unused for 30 days are removed.
- **How it runs.** As the unprivileged `photos` user, in a systemd sandbox where
  only the photo tree and the cache are writable. It parses files other people
  sent you, so it doesn't run as root.
- **How to reach it.** It runs as the `photos-review` service on port 8765, and
  it listens on loopback only. Caddy serves it at `https://photos.shiva.co`, and
  Caddy's allow-list applies, the same as for Homepage and Vaultwarden. Nothing
  can reach port 8765 directly from the network.
- **Hostnames.** The page answers requests to the server's IP addresses, its own
  hostname, `localhost`, and `photos.shiva.co`. Caddy keeps the requested name in
  the Host header, so the name must be listed. It's set in the unit. Anything else
  gets a 403. This stops other websites from reaching the page through DNS rebinding.
- **Configuration.** Set `PHOTOS_REVIEW_BIND` or `PHOTOS_REVIEW_HOSTS` in
  `/var/lib/homelab/config/photos-review.env` to override the defaults. The file is
  optional. Then run `sudo systemctl restart photos-review`.
- **Operating it.** Check its state with `systemctl status photos-review`, and
  read its log with `journalctl -u photos-review`.
- **Limits.** There's no login, and the host has no firewall, so the router is the
  only protection. Saves must be JSON from the page itself, so another website
  can't change your photos through your browser. The page loads Leaflet from
  cdnjs, with integrity checks, and map tiles from OpenStreetMap, so the browser
  needs internet access.

**Rules for the Pixel XL:**

- **Never free up space before both accounts have the batch.** Free Up Space
  removes the only local copy on the phone, so run it only after the Main Account and
  the Mirror Account both show the batch as backed up. The sync alone isn't enough. The
  Google Photos backup is what counts.
- **Never clear the outbox early.** It's the source for the next batch, and the
  library under `YYYY/MM/` is the copy of record.
- **Check each account.** Before you free up space, compare the batch's file count
  in the Main Account and in the Mirror Account with the count in the outbox.
- **Check storage.** Each account needs room for the whole batch.
- **Keep the Pixel XL on a restricted network.** It no longer gets security
  updates, so keep it away from your general devices.

**If something goes missing.** The library is the safety net. If a batch never
reached one of the accounts and the phone still has the files, back them up
before freeing space. If the space is already freed, hard-link those files from
`Photos/YYYY/MM/` into `Scratch/Photos/Outbox/` again. The next FolderSync run sends them to the Pixel
XL, and then back them up to each account in turn.

**Checking the Google Photos copy.** Google's API no longer lets rclone or other
tools read your full library, so this check is manual. Every few months, export
your library from [Google Takeout](https://takeout.google.com), and compare it
with `Photos/YYYY/MM/` by file name, date and size. Copy anything missing into
place: from the export into `Photos/YYYY/MM/`, or from there into `Scratch/Photos/Outbox/` if
the Pixel XL needs it.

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
2. Restore `/var/lib/homelab/` from restic, using the password from paper.
3. Restore the service data and dumps. Restore Vaultwarden first, if you use it.
4. Start the services. The restored `.cred` files decrypt without re-entering values.

The photo library isn't in restic. If the server is lost, rebuild `Photos/YYYY/MM/`
from Google Takeout, which holds everything the Pixel XL has backed up. Anything
still on the phone or in Google Photos on the Pixel XL is also a source.

Test a restore into a scratch directory every few months, including
`credential.secret` and one database.

## Monitoring and alerts

Every alert goes through `homelab-notify`, which writes to the journal, sends to ntfy,
and for urgent and high alerts also sends email. Priorities map to the phone's
notification levels.

| Alert | Priority | Source |
|---|---|---|
| Backup failed, or no success in 26 hours | urgent | `homelab-health`, via `backup-succeeded` |
| SMART health check failed | urgent | `homelab-health`, and `smartd` |
| systemd unit failed | urgent | `homelab-health` (`systemctl --failed`) |
| Service not responding for 3 hours | urgent | `homelab-health` probes |
| Boot failed greenboot checks | urgent | `/etc/greenboot/red.d`, reported on the next boot |
| SMART warning | high | `smartd` |
| Filesystem over 80% | high | `homelab-health` |
| Data disk not mounted | high | `homelab-health` |
| Certificate expires within 14 days, or can't be read | high | `homelab-health` |
| Photos in `Scratch/Photos/Inbox/` over a week old | high | `homelab-health` |
| GitHub export hasn't succeeded in 26 hours | high | `homelab-health` |
| Booted image changed (an upgrade) | default | `homelab-boot-report` |
| Upgrade did not apply after a reboot | urgent | `homelab-upgrade-verify` |
| Upgrade applied | default | `homelab-upgrade-verify` |
| Weekly status summary, Thursday 19:00 | default | `homelab-digest` |

An alert repeats once a day until its problem clears. The health checks run hourly,
so a failed unit alerts within an hour. A service probe must fail three hourly
runs in a row before its alert, since one failed probe may be a blip.

**Set up on the server:**

1. Set the ntfy topic (see the SMART section).
2. Create a check at healthchecks.io with a 60-minute period and a 30-minute grace
   period. Store its ping URL outside the repo:

   ```bash
   echo 'https://hc-ping.com/your-uuid' | sudo tee /var/lib/homelab/alerting/healthchecks-url
   ```

3. Test it: `sudo systemctl start homelab-health.service`, then check the journal
   with `journalctl -t homelab-notify`.

**Email alerts (Gmail):** urgent and high alerts are also emailed, through Gmail's
SMTP server. Gmail needs an app password, which requires 2-Step Verification on the
account.

1. Create an app password at `https://myaccount.google.com/apppasswords`. Give it a
   name such as `homelab`, and copy the 16-character password.
2. Encrypt the password on the server. It's read from the encrypted file at send time,
   and never written to disk in plain text:

   ```bash
   read -rs APP_PASSWORD && printf %s "$APP_PASSWORD" | sudo systemd-creds encrypt --with-key=host --name=gmail_app_password - /var/lib/homelab/secrets/gmail_app_password.cred
   unset APP_PASSWORD
   ```

3. Create the mail config from the template, and replace both `<your-gmail-address>`
   placeholders with your Gmail address:

   ```bash
   sudo install -m 0600 /usr/share/homelab/mail/msmtprc.example /var/lib/homelab/alerting/msmtprc
   sudoedit /var/lib/homelab/alerting/msmtprc
   ```

4. Set the address that receives alerts. It can be the same Gmail address:

   ```bash
   echo 'you@example.com' | sudo tee /var/lib/homelab/alerting/alert-email
   ```

5. Test it. Then check the mail log in the journal with `journalctl -t msmtp` if it
   doesn't arrive:

   ```bash
   sudo /usr/libexec/homelab/homelab-notify urgent "Test alert" "Email test"
   ```

**Adding a backup:** list its name in `/usr/share/homelab/health/expected-backups`, and
have the backup job run `backup-succeeded <name>` after it succeeds.

**Adding a service probe:** add a `name URL` line to
`/usr/share/homelab/health/probes`.

The status summary is in `/var/lib/homelab-health/status.txt`. Monitoring is never a
greenboot check, so an alert can't roll the OS back.

### Drive health

The drives were bought used, so `smartd` watches both the NVMe and the SATA SSD.
Its config is `rootfs/etc/smartd.conf`:

- A self-test runs at 04:00 every day: a short test Monday to Saturday, and a long
  test on Sunday in place of the short one.
- Temperature warnings at 50°C and 60°C.
- Any warning or failure goes to the journal, and to ntfy when a topic is set.

`homelab-health` also verifies each drive listed in
`/usr/share/homelab/health/expected-drives` is present and passes its SMART
health check. A drive that disappears from the scan alerts, instead of quietly
dropping out of the checks. The file lists `/dev/nvme0` and `/dev/sda`; check
the names on your server with `lsblk` and change the file in the repo if yours
differ. Drives found by the scan but not listed are still watched by `smartd`.

To set the ntfy topic on the server, keep it out of the repo:

```bash
echo 'your-topic-name' | sudo tee /var/lib/homelab/alerting/ntfy-topic
```

Check the results after install, and after each long test:

```bash
sudo smartctl -x /dev/nvme0        # NVMe: Percentage Used, Media and Data Integrity Errors
sudo smartctl -x /dev/sda          # SATA SSD: Reallocated_Sector_Ct, Current_Pending_Sector, UDMA_CRC_Error_Count
sudo smartctl -l selftest /dev/sda # self-test history
```

Run a long test on each drive before storing data on it (`sudo smartctl -t long /dev/sda`),
and check the result when it finishes. Adjust device names to match the server.

SMART only gives early warning. A warning doesn't roll back the OS, since it's a
data-disk problem. Restic backups are the real safety net.

## Fresh installation

These steps assume an Intel J6412 with a 256 GB NVMe for the OS and a 2 TB SATA
SSD for data. The installer writes only to the NVMe.

No install config file is needed. The image defines the `shiva` user, and its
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
sudo systemctl start var-srv-data.mount homelab-data-dirs.service
```

The image mounts the data disk at `/var/srv/data` on each boot, using the
`data` label, after an fsck. `homelab-data-dirs.service` then creates
`Apps/`, `Documents/`, `Photos/` and `Scratch/Photos/` (with `Inbox/` and `Outbox/`, owned by
the `photos` user). If the disk is missing, the server still boots, and services
that depend on the data stay down. Check with:

```bash
findmnt /var/srv/data
ls -l /var/srv/data /var/srv/data/Photos
```

### 5. Check the signature policy

The server enforces the signature policy from the image, so a pull that succeeds
means the policy accepted the signature. Check that a signed image pulls, and that
an unlisted one doesn't:

```bash
sudo podman pull ghcr.io/shivaism/caddy-cloudflare:latest
sudo podman pull docker.io/library/alpine:latest
```

The first should succeed. The second should fail with a policy error, because
Docker Hub images aren't in the policy. Then remove the test image:
`sudo podman rmi docker.io/library/alpine:latest`. If the first pull fails, don't
go on: the policy or the key is wrong, so fix it before upgrading. See
[Image signing](#image-signing).

### 6. Finish the one-time setup

These steps need the server running, so they come after the install. Each one
links to its own section.

- **[Caddy](#caddy):** the Cloudflare token, the allow-list, DNS records, and port
  forwards.
- **[Monitoring and alerts](#monitoring-and-alerts):** the ntfy topic, the
  healthchecks.io URL, and the Gmail app password for email alerts.
- **[Photos](#photos):** the Samba share and the FolderSync profiles.
- **[Drive health](#drive-health):** a long self-test on each drive, before
  you store data on it.

## SSH access

Authorized keys live in the repo at
`rootfs/usr/share/homelab/ssh/authorized_keys/<user>`, one public key per line.
The server reads that file directly, so a key only works once its change is in
an image the server has booted into. The `sshd` policy is in
`rootfs/etc/ssh/sshd_config.d/10-homelab.conf`: keys only, no root login, and
only the `shiva` account may log in.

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
sudo sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|authorizedkeysfile|allowusers) '
```

Expected: `passwordauthentication no`, `kbdinteractiveauthentication no`,
`permitrootlogin no`, `authorizedkeysfile /usr/share/homelab/ssh/authorized_keys/%u`,
and `allowusers shiva`.

### Precautions

Test a new login from a second terminal first. Mistakes in this file can lock
you out. Keep the Fedora live USB for recovery.

## Maintenance

```bash
homelab-upgrade              # upgrade to the current :stable, verify it, then reboot
bootc status                 # current, staged and rollback deployments
sudo bootc upgrade --check   # is a newer image available?
sudo bootc rollback          # go back to the previous image, then reboot
sudo bootc switch ghcr.io/shivaism/homelab-os:sha-<GOOD_COMMIT>   # pin a known-good build
```

`homelab-upgrade` is the normal way to upgrade. It's on the default PATH through
`/usr/bin/homelab-upgrade`, a symlink made at image build time (`/usr` is read-only on
the running system, so it can't be created on the server). It runs as root. The raw `bootc upgrade` still
works, but it doesn't check what it queued, so use the helper unless you need to.

### Scheduled tasks

Everything that runs on a timer, in server time (Korea, UTC+9). Nothing else runs on a
schedule. Times are chosen so that the heavy jobs don't overlap, and the weekly reboot
has nothing else running around it.

| Time | Task | Notes |
|---|---|---|
| Every hour, on the hour | `homelab-health.timer`: health checks | Also 5 minutes after each boot |
| Daily, about 00:30 | `logrotate` | System default |
| Daily 01:30 | `homelab-vaultwarden-dump.timer`: database dump | Consistent copy for restic |
| Daily 06:00 | `homelab-restic-backup.timer`: restic backup to Google Drive | Capped at 90 minutes, so it ends by 07:30 |
| Daily 03:30 | `homelab-drive-mirror.timer`: one-way copy of Documents to the Mirror Account | Runs once its timer is enabled (see [Drive mirror](#drive-mirror)) |
| Daily 03:40 | `github-export.timer`: GitHub repo export | Runs once the timer is enabled (see [GitHub project export](#github-project-export)) |
| Sunday 01:00 | RAID check | No RAID here, so it does nothing |
| Sunday 09:00 | `homelab-restic-check.timer`: restic check | Weekly |
| Monday, about 01:00 | `fstrim` | Weekly, for the SSDs |
| Thursday 04:00 (up to 10 minutes late) | `bootc-fetch-apply-updates.timer`: weekly upgrade | Reboots about 04:10 |
| Thursday 19:00 | `homelab-digest.timer`: weekly status summary | Includes the upgrade result |

**Why this order.** CI rebuilds the image on Wednesday at 17:00 UTC, which is Thursday 02:00
KST, so the upgrade at 04:00 picks up the newest build. The database dump (01:30), the
Drive mirror (03:30) and the GitHub export (03:40) all run before restic, so the restic
backup at 06:00 takes a complete, current copy. It starts after the 04:00 upgrade window,
and it's capped at 90 minutes, so it ends by 07:30. The weekly restic check runs on Sunday
at 09:00, after the backup, so the two never overlap. The hourly health check at 04:00 can
overlap with the reboot. It's quick, and an overlap doesn't matter.

**Changing a time.** Edit the relevant `.timer` file in `rootfs/etc/systemd/system/`,
and keep this table in step with it. The weekly upgrade's timer is a full unit at
`rootfs/etc/systemd/system/bootc-fetch-apply-updates.timer`, which replaces the stock one.

Check what's scheduled and when it last ran:

```bash
systemctl list-timers --all
```

### Upgrading by hand

`homelab-upgrade` does four things, and prints each step as it goes:

1. **Finds the target.** It reads the image that `:stable` points to in the registry,
   and records the amd64 digest. It also prints the digest the server is running now.
2. **Runs `bootc upgrade`,** showing its output as it runs.
3. **Checks the queued image.** It compares the digest `bootc` queued with the target.
   If they differ, it stops and doesn't reboot.
4. **Finalises and reboots.** It finalises the staged image while the system is running,
   and makes the new deployment the default if needed. It records the expected digest
   for the boot-time check. Then it counts down from 10 seconds. Press **Enter** to
   reboot straight away, or **Ctrl-C** to cancel. Cancelling leaves the upgrade queued,
   so it applies at the next boot.

Expect the output to look like this:

```
[18:02:11] Step 1/4: finding the target
[18:02:11] Booted now: sha256:...
[18:02:12] Target (amd64 image in :stable): sha256:...
[18:02:12] Step 2/4: running bootc upgrade. Its output follows.
...
[18:02:40] Step 3/4: checking the queued image
[18:02:40] OK: the queued image is the target.
[18:02:40] Step 4/4: finalise, check the default, and reboot
[18:02:41] Finalising the staged image (ostree admin finalize-staged)
[18:02:43] Default deployment: sha256:...
[18:02:43] Recorded the expected digest for the boot-time check.
```

**Why it finalises early.** The usual place for this step is shutdown. At shutdown,
OSTree can't remount `/boot` read-write, so the staged image was dropped, and the server
rebooted into the old one. Finalising while the system is running avoids that. The
`/boot` automount is also masked (see [Automatic upgrades](#automatic-upgrades)).

**Why the digests look different.** The registry's `:stable` tag points to an index,
which lists one image per platform. `cosign` and the registry report the index digest.
`bootc` reports the amd64 image inside it. The helper compares the amd64 digest, so
the two numbers match even though they differ.

**If it says MISMATCH,** don't reboot. Run `sudo bootc status` and check the staged
deployment. Then run the helper again, since `:stable` may have moved on.

After a reboot, `sudo bootc status | grep imageDigest | head -1` shows the running digest.
The boot-time check also emails the result, so you don't need to check by hand.

### Automatic upgrades

The server upgrades itself every Thursday at 04:00 KST (Wednesday 19:00 UTC), with up
to 10 minutes of random delay. CI rebuilds the image two hours earlier, at 02:00 KST, so
the upgrade picks up the newest build. If the server is off at the scheduled time, it
runs at the next boot.

The timer is `bootc-fetch-apply-updates.timer`, and its schedule is in
`rootfs/etc/systemd/system/bootc-fetch-apply-updates.timer.d/schedule.conf`. The
distribution's default intervals are cleared, so it runs only on that schedule.

The service runs `homelab-upgrade --unattended` (see
[Upgrading by hand](#upgrading-by-hand)) in place of the stock `bootc upgrade --apply`,
which can't finalise a staged image at shutdown. The run goes like this:

1. **Target.** The helper reads the amd64 digest that `:stable` points to.
2. **Nothing to do.** If the server is already on that digest, the run ends. Nothing
   reboots. This is the usual case.
3. **Stage and check.** Otherwise it runs `bootc upgrade`, then checks that the queued
   digest matches the target. A mismatch ends the run without rebooting.
4. **Finalise.** It finalises the staged image while the system is running, and makes
   the new deployment the default if needed. If that fails, the run ends without rebooting.
5. **Reboot.** It records the expected digest, waits 10 seconds, and reboots.
6. **Check.** Greenboot runs its required checks. If they keep failing, greenboot rolls
   back to the previous image.

**The `/boot` automount.** systemd generates an automount for the ESP, and it sits in
front of OSTree's `/boot` bind mount. When that automount idles out, it's torn down, and
OSTree's remount of `/boot` fails. The image masks it with `boot.automount` pointing to
`/dev/null`, so `/boot` stays a plain mount. This is a workaround for the upstream issue
that causes the problem: see the [tracker issue](https://github.com/cgwalters-forge/tracker/issues/86).
Check it after an upgrade with `systemctl status boot.automount` (it should say masked)
and `findmnt /boot` (it should show ext4, not autofs).

**Greenboot and `/boot`.** Greenboot makes `/boot` read-write for its own checks, and
sets it back to read-only afterwards. That's expected.

**Notifications.** After the reboot, the boot-time check (`homelab-upgrade-verify`)
emails either `Upgrade applied` or an urgent `Upgrade did not apply`, which gives the
expected and booted digests. The boot report also emails `Homelab image changed` when
the digest changes. A failed run shows up as a failed unit in the next hourly health
check. The status summary is sent on Thursdays at 19:00 KST, after the upgrade, so it
includes the outcome.

Check the timer and the previous run:

```bash
systemctl list-timers bootc-fetch-apply-updates.timer
journalctl -u bootc-fetch-apply-updates.service -b -1   # the previous run
```

**Rollback.** After each boot, greenboot runs health checks. The required checks
are in `rootfs/etc/greenboot/check/required.d/`. They test `sshd`, `cockpit.socket`
and `chronyd`, and `photos-review` when the data disk is mounted. Each unit gets 60
seconds to start. If the checks keep failing, greenboot rolls back to the
previous image. Check the outcome with:

```bash
journalctl -u greenboot-healthcheck.service -b
bootc status
```

**Pausing automatic upgrades.** To stop them, run
`sudo systemctl disable --now bootc-fetch-apply-updates.timer`. Re-enable it
with `sudo systemctl enable --now bootc-fetch-apply-updates.timer`. To upgrade
now, run `sudo /usr/libexec/homelab/homelab-upgrade`, or `homelab-upgrade` once it's
on your PATH.

**Before you rely on it,** run one manual upgrade and one `bootc rollback` on
the server, so you've seen both work.

### Repo maintenance

Nothing updates automatically except the weekly rebuild. Each rebuild installs
the latest Fedora packages, so packages stay current without any changes here.
Check these by hand:

| What | When | How |
|---|---|---|
| Fedora release | By hand | The image is pinned to Fedora 45. Moving to a new release is a manual change to the `FROM` line. See [Fedora release tracking](#fedora-release-tracking) |
| GitHub Actions pins | Every few months | See below |
| Fedora packages | Automatic | Weekly rebuild, plus a merge when you change something |

### Fedora release tracking

The image is pinned to Fedora 45, with `fedora-bootc:45` in the `FROM` line. The
weekly build doesn't move to a new release, so the image changes only when you change
the pin. Each publish is still gated, and a server that fails after an upgrade rolls
back:

1. **The smoke test** runs against the built image before anything is published.
   It checks that the tools exist, `sshd` accepts its config, the units, the
   caddy quadlet and the service users are valid, the photo scripts parse and
   their shared data files round-trip, and the signature policy names the image
   being published. A failing check fails the build, so nothing is published.
   The results appear in the job summary.
2. **The package changes** section of the job summary lists what changed in the
   installed packages since the last main build, so a major version jump is
   visible.
3. **A notification** is sent on each publish, if you've set the `NTFY_TOPIC`
   secret (see below).
4. **Greenboot** rolls the server back if the services it requires don't start
   after an upgrade. See [Automatic upgrades](#automatic-upgrades).

**Moving to a new Fedora release.** To move from 45 to 46, for example:

1. Build and test the new release on a spare machine or VM first. The server has
   no test copy.
2. Change the `FROM` line to the new release, and update the release numbers in
   this README. Open a PR, or commit to `main` as usual, and let the build run.
3. Check the smoke test result, and the package changes in the job summary, for
   major version jumps.
4. The server picks up the new image in its next weekly upgrade. Greenboot rolls it
   back if the required services don't start.

**Notifications.** To get a phone notification for each publish, install the ntfy
app, subscribe to a topic with a long, random name, and add that name as the
`NTFY_TOPIC` repository secret. Keep the topic name private: anyone who knows it
can read the notifications.

**What the smoke test doesn't cover.** It doesn't boot the image, so a service
that fails only at start-up, or a change in behaviour, isn't caught. Greenboot
covers the services it requires, and the rollback covers the rest.

#### Weekly rebuild

CI rebuilds the image every Thursday at 02:00 KST (Wednesday 17:00 UTC). This
picks up Fedora package fixes even when nothing in the repo has changed.

CI publishes only when the image contents changed. It fingerprints the image
(every file and symlink on the root filesystem, plus the installed packages)
and compares the result with the `org.homelab.image-fingerprint` label on the
published `:stable`. It reads that label with `skopeo`, which fetches only the
image's metadata, not the image. If they match, nothing is pushed, so the server
sees no new image and doesn't reboot. The job summary shows the decision and the
fingerprint.

The check fails open. If the published image can't be read, or has no label, CI
publishes. It only skips when the fingerprints match exactly.

**Force a publish** from the Actions tab: run the workflow manually with
`force` set to true.

`scripts/image-fingerprint.sh` defines what's covered, and lists the excluded
paths at the top. They're runtime and build noise, such as files Docker injects,
dnf history and account-creation dates. Each build uploads the per-file list as
an artifact, `fingerprint-files-<sha>`. If the fingerprint changes without a real
change, download two lists and diff them to find the file that varies, then add
it to the exclusions. The server applies new images in its weekly upgrade (see
[Automatic upgrades](#automatic-upgrades)).

**Documentation changes don't build.** Pushes and pull requests that only change
Markdown files skip CI, since they can't change the image.

#### Server OS upgrade

Once a change is merged and `:stable` is published, the server picks it up in
its next weekly upgrade. To apply it sooner, run `homelab-upgrade` (see
[Upgrading by hand](#upgrading-by-hand)). If a boot fails, greenboot rolls back on its
own; to roll back by hand, run `sudo bootc rollback` and reboot.

### GitHub Actions

The actions are pinned to commit SHAs, with the version in a comment. To update
one, find the commit for the new tag, then change both the SHA and the comment:

```bash
gh api repos/actions/checkout/commits/v7 --jq .sha
```

### Image signing

CI signs both published images with a key pair that lives outside the repo. The
private key is a GitHub secret. The public key is in the image, at
`rootfs/etc/containers/homelab-image-signing.pub`, and the server uses it to check
signatures. Each signature is made over the image's digest, not its tag, so it
can't be moved to a different image.

The signature policy is in the image, at `rootfs/etc/containers/policy.json`. It
rejects any image that isn't listed. It accepts `homelab-os` and
`caddy-cloudflare` only when they're signed with this key. Podman and `bootc` read
the policy on every pull, so the server needs no setup beyond installing the image.

#### First-time setup

These steps are done once. They're already complete for the current key.

**Create the key.** On a workstation, in a folder outside the repo and outside any
synced folder:

```bash
cosign generate-key-pair
```

It asks for a password, and writes `homelab-image-signing.key` (encrypted) and `homelab-image-signing.pub`. Then:

1. Store `homelab-image-signing.key` and its password in your password manager, and delete the
   files from disk.
2. Add both as secrets to the `homelab-os` repo, from the repo folder:

   ```bash
   gh secret set COSIGN_PRIVATE_KEY < /path/to/homelab-image-signing.key
   gh secret set COSIGN_PASSWORD
   ```

   The second command prompts for the password.
3. Copy `homelab-image-signing.pub` to `rootfs/etc/containers/homelab-image-signing.pub`, and commit it.

Don't run a build until both the secrets and the public key are in place. Without the
key, the signing step fails. Without the key file, the policy can't be read, so every
pull fails. The smoke test checks that the public key is in the image.

**Sign the current images.** Images published before this key existed have no
signature. After the key is in place, a push to `main` signs both images. Then verify
them.

**Verify an image.** From the repo folder, with `cosign` installed:

```bash
cosign verify --key rootfs/etc/containers/homelab-image-signing.pub ghcr.io/shivaism/homelab-os:stable
cosign verify --key rootfs/etc/containers/homelab-image-signing.pub ghcr.io/shivaism/caddy-cloudflare:latest
```

A signed image prints its signature details and exits with status 0. Anything else
means the image wasn't signed with this key, and it shouldn't be installed or run.

**Check the policy on the server.** Once the server is installed, follow
[Fresh installation](#fresh-installation), step 5.

#### Ongoing

Nothing needs doing for normal updates. CI signs each publish, and the server checks
each pull against the policy. If a signing step fails, the publish fails with it, so
an unsigned image never reaches the server. If an upgrade fails, check the signing
step in the CI log for that build.

#### Future actions

- **Adding an image to the policy.** Do this when a new service image comes from
  another registry, such as Vaultwarden, or when you publish a new image
  of your own. Add an entry for it to `policy.json`. For your own images, use the
  same key. Use `insecureAcceptAnything` only for images you've checked yourself.
  Until then, the server rejects the image.
- **Renaming or moving an image.** Do this if you rename or transfer a repo, or
  change the owner of a published image. The key still works, but the policy names
  the image path, so update the scope in `policy.json` and every image reference in
  the quadlets and the README in the same change.
- **Restoring the key.** Do this if the `COSIGN_PRIVATE_KEY` secret is deleted or
  overwritten. Re-add it from your password manager with `gh secret set`. The secret
  can't be read back, so the password manager copy is the only backup.
- **Rotating the key.** Do this if the key or its password may have leaked, or if
  you lose the password and the key file. Generate a new pair, update both secrets
  and `homelab-image-signing.pub`, and push to `main` so both images are re-signed. A server
  keeps trusting the old key until it upgrades to an image with the new public key,
  so rotate in one go.
- **Updating cosign.** Do this when Dependabot opens a PR to update
  `sigstore/cosign-installer`. Check the signing step in the next build's log before
  you rely on that build. A major cosign release may change the key format.

**If the policy blocks an upgrade.** The server stays on its current image, so
nothing breaks. Roll back with `bootc rollback`, or fix the policy and upgrade again.

### Automation account

The `agent` account is for read-only checks, so an automation tool can inspect the
server without your admin login. It isn't in `wheel`, has no password, and logs in
with its own key only. The key's entry in `authorized_keys` is restricted: no port
forwarding and no terminal.

Its sudo rights are listed in `rootfs/etc/sudoers.d/agent`. They cover service status,
journal reads, `bootc status`, and SMART reads. They don't allow service restarts,
SMART tests, or package or config changes. The journal rules aren't fully constrained,
since sudo matches arguments as text, so review them if the list grows.

To revoke it, remove its line from `rootfs/usr/share/homelab/ssh/authorized_keys/agent`
and from `AllowUsers` in the SSH config, then upgrade the server.

### Vaultwarden

Vaultwarden runs as a rootless container, as the `vaultwarden` user, and Caddy serves
it at `vault.shiva.co` on the home network and the VPN. Its database and attachments
are in `/var/srv/data/Apps/vaultwarden`.

**Creating your account.** Signups are on until the vault has its first account, then
off after the next restart. So:

1. Restart the service after the upgrade, if it isn't already running:
   `sudo systemctl --user -M vaultwarden@ restart vaultwarden.service`.
2. Open `https://vault.shiva.co`, and create your account with `<your-email>`.
3. Turn on two-factor authentication straight away, with a passkey or an
   authenticator app.
4. Restart the service once more, so signups turn off:
   `sudo systemctl --user -M vaultwarden@ restart vaultwarden.service`.

The admin page is off, since there's no admin token. Use the normal web vault to manage
the account.

Once the first account exists, the registration endpoint refuses new accounts, even
if the create-account form still loads in the browser. Check the setting on the server
with `cat /run/user/902/vaultwarden-signups.env`, which should show `SIGNUPS_ALLOWED=false`.

**Backups.** A nightly dump at 01:30 KST writes a consistent copy of the database to
`Apps/vaultwarden/dumps/db.sqlite3`. See [Backups](#backups). The live database
isn't the backup.

## Services

### Dynamic DNS

The home connection has a dynamic public IP. The OpenWrt gateway router runs a
DDNS updater that keeps the Cloudflare DNS records pointing at the current
address. The server doesn't run the updater, so nothing on it changes when the
IP does.

The updater uses the `ddns-scripts` package with its Cloudflare provider. It
keeps one record current, `gateway`, which holds the home connection's public
address. Every other public name is a wildcard CNAME that points to it:

| Record | Type | Points to |
|---|---|---|
| `gateway.<zone>` | A | The current public address, updated by the router |
| `*.<zone>` | CNAME | `gateway.<zone>` |

Names such as `code`, `vpn` and `vault` resolve through the wildcard, so each
needs no record of its own. Add an explicit record only where a name must
differ from the wildcard.

**Setup, once, on the router.**

1. **Create a separate Cloudflare token.** Use *Zone → DNS → Edit*, limited to
   the zone. Don't reuse the Caddy token, so each one can be revoked on its own.
2. **Install the updater.** Check the package names for your OpenWrt release,
   then install `ddns-scripts` and its Cloudflare provider:
   ```bash
   opkg update && opkg install ddns-scripts ddns-scripts-cloudflare
   ```
   On newer OpenWrt releases that use `apk`, use `apk add` with the same package names.
3. **Configure a service section** in `/etc/config/ddns`, one per record. Check
   the option names against the `ddns-scripts` documentation for your version:
   ```
   config service 'code'
       option enabled '1'
       option service_name 'cloudflare.com-v4'
       option domain 'gateway.<zone>'
       option username '<zone>'
       option password '<api-token>'
       option use_https '1'
       option ip_source 'web'
       option check_interval '10'
       option check_unit 'minutes'
   ```
4. **Keep the token on the router only.** Don't put it in this repo. The router
   config, including the token, goes into the nightly router backup (see
   [Backups](#backups)). Restic encrypts it there.
5. **Start it and check the result:**
   ```bash
   /etc/init.d/ddns restart
   logread -e ddns
   ```
   Then compare the record with the router's current WAN address. The two should match.

**Operating it.**

- **TTL.** Keep the TTL on the `gateway` record short, so a new IP is picked up
  quickly. The wildcard CNAME follows whatever the `gateway` record says. A short TTL means clients re-check often, which is fine for a
  low-traffic homelab.
- **During an IP change,** every name behind the wildcard, including `code` and
  the VPN endpoint, fails until the updater notices the change and the new record
  propagates. Expect a short outage each
  time the IP changes.
- **If the updater can't reach Cloudflare,** the records keep the old address.
  Check `logread -e ddns` first when public access or the VPN stops working.
- **Caddy needs no changes** when the IP changes. Its allow-list matches the
  client's address, not the server's public one.

### Caddy

Caddy is the reverse proxy for every web service. It runs as a rootless container,
as the `caddy` user, using our own build with the Cloudflare DNS plugin. It
gets one wildcard certificate for `*.shiva.co` through a Cloudflare DNS challenge,
so names don't need to be reachable from the internet to get a certificate.

| Name | Access | Upstream |
|---|---|---|
| `vault.shiva.co` | VPN and home network only | Vaultwarden, `127.0.0.1:8000` |
| `home.shiva.co` | VPN and home network only | Homepage, `127.0.0.1:3001` |
| `photos.shiva.co` | VPN and home network only | Photo review, `127.0.0.1:8765` |

Other names under `shiva.co` get the certificate and a 404.

**Setup, once.**

1. **Create a Cloudflare token.** In the Cloudflare dashboard, create an API token
   with *Zone → DNS → Edit*, limited to the `shiva.co` zone only.
2. **Encrypt the token on the server.** Read it from the terminal, so it doesn't
   reach shell history:
   ```bash
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host --name=cloudflare_token - /var/lib/homelab/secrets/cloudflare_token.cred
   unset TOKEN
   ```
3. **Set the allow-list.** Start the preparation service, which creates the
   allow-list if it's missing, then add your networks:
   ```bash
   sudo systemctl start homelab-caddy-creds.service
   sudo vi /var/lib/homelab/config/caddy-allowed.caddyfile
   ```
   Until you add your networks, only loopback can reach the VPN-only sites. The
   file looks like this, with your own ranges in place of the placeholders:
   ```
   (home_networks) {
   	@home remote_ip <main-vlan>/24 <vpn-subnet>/24
   }
   ```
   List the main client VLAN and the VPN client subnet, and nothing else. Your
   ranges live only in this host file, not in the repo.
4. **Make the image public.** In GitHub, set the `caddy-cloudflare` package to
   public, as with `homelab-os`, so the server can pull it without a login.
5. **Set the DNS records.** The router's DDNS updater keeps the `gateway` A record
   current, and a wildcard CNAME (`*`) points to it, so `code` needs no record of
   its own. Keep both records DNS only, with the proxy off. See
   [Dynamic DNS](#dynamic-dns). The wildcard also resolves `vault`, `home` and
   `photos` publicly. The Caddy allow-list blocks them from outside, and step 6
   keeps them internal for home and VPN clients. Don't add public records for
   `vault`, `home` or `photos`. Those names should resolve only on your internal DNS,
   which needs to be set up first (see below).
6. **Internal DNS.** Point `vault.shiva.co`, `home.shiva.co` and `photos.shiva.co` to the server's
   home-network address on your internal resolver. The VPN clients need this too,
   so they can reach the names over the tunnel.
7. **Forward the ports.** On your router, forward TCP 80 and 443 to the server.
   Port 80 redirects to HTTPS, and certificates use DNS, so port 80 is only for
   redirects.
8. **Reboot.** The port setting and the user services start at boot.

**Checking it.**

```bash
sudo systemctl --user -M caddy@ status caddy.service
curl -sI https://vault.shiva.co | head -n 1
curl -sI https://photos.shiva.co | head -n 1
```

From the home network or the VPN, `vault` and `home` should answer. From anywhere
else they should return 403. Until the upstream services exist, the proxied names
return 502, which is expected.

**Where it lives.** The quadlet is in `/etc/containers/systemd/users/901/`, which
is the directory for the `caddy` user's UID. The Caddyfile is in
`/usr/share/homelab/caddy/`. The token and the allow-list are never in the image.

**Updates.** The Caddy container tracks latest, and Podman's daily auto-update
pulls each new build. A new image that fails to start rolls back to the previous
one. Check Caddy after an update with the commands above.

### GitHub project export

Coding projects live on GitHub. The server keeps a readable copy of each one in
`/var/srv/data/Documents/Projects/`, next to the documents, so they're
reachable in Drive. The export is one-way: each run replaces the tree, so edits
made in Drive are overwritten on the next export.

The `github-export.timer` runs `github-export` every day at 03:40. For each
repo it clones shallowly, writes the default branch out with `git archive`, and
swaps it in. The tree holds files only, with no `.git` directory, and each repo
carries a small `.export` file naming the repo and the commit it came from.

- **Which repos.** The same rule `github-init.sh` uses on the workstation: every
  owned repo with a `group-*` topic is exported, including the `experiments`
  group. To hold one back, name it in
  `/var/lib/homelab/config/github-export-exclude`, one repo per line (either
  `name` or `owner/name`). The file is optional.
- **What it costs.** Each repo records the `pushed_at` stamp from its last
  export, so an unchanged repo isn't cloned again. The stamps and the
  last-success time live in `/var/lib/github-export/`.
- **Ownership.** Files are owned by the `sync` service user, which also runs
  the export. The admin account is in its group, so it can read and manage the
  files.
- **Alerts.** `homelab-health` raises a high alert if no export has succeeded
  for 26 hours. The check only runs once the timer is enabled, and a failed run
  also shows up as a failed unit.
- **Private repos.** Their contents land in `Documents/`, which the Drive sync
  pushes to Google and restic backs up. Don't export a repo whose contents you
  don't want in Drive and in backups.

**Setup, once.**

1. **Create a fine-grained personal access token** at
   `https://github.com/settings/personal-access-tokens/new`. Set the resource
   owner to your account, repository access to *All repositories*, and the
   permissions to *Metadata: Read-only* and *Contents: Read-only*. Nothing else.
2. **Encrypt the token on the server.** Read it from the terminal, so it doesn't
   reach shell history:
   ```bash
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host --name=github_token - /var/lib/homelab/secrets/github_token.cred
   unset TOKEN
   ```
3. **Enable the timer.** It ships disabled, so a server without the token setup
   gets no failed unit every day:
   ```bash
   sudo systemctl enable --now github-export.timer
   ```
4. **Test it.**
   ```bash
   sudo systemctl start github-export.service
   journalctl -u github-export.service
   ls /var/srv/data/Documents/Projects
   ```

## Known gaps

- **Scheduled rebuilds stop after 60 days without repo activity.** GitHub
  disables scheduled workflows on repos with no commits for 60 days. Re-enable
  the workflow from the Actions tab if that happens, or push a commit.
- **Most services aren't defined yet.** Caddy and Vaultwarden are. Homepage
  still needs its quadlet, and its backup dump step.
- **Restic isn't set up yet.** The service, timers and script are in the image, but the
  repository, its password and the Google token must be created first. See
  [Setting up restic](#setting-up-restic).
- **The photo workflow isn't configured yet.** The Samba shares are in the image, but
  they need their passwords, the router rule, and the migration of the existing photo
  folders. See [Network shares](#network-shares). The FolderSync profiles on the phone and
  on the Pixel XL still need setting up too.
- **The photo tools haven't run on the server.** They've been tested with stub
  tools on a Mac. On the server, check that ExifTool reads and writes dates, that
  `vipsthumbnail` makes HEIC thumbnails, which video codecs `ffmpegthumbnailer`
  can read, that video dates land where Google Photos expects, and that the
  systemd sandbox doesn't block anything. Test with one file of each type first.
- **The GitHub export hasn't run against real repos.** It's been written but not
  run on the server. After the token setup, check that the repo list matches
  what `github-init.sh` clones, that private repos clone, and that a repo with
  spaces or unusual names in its files exports whole.
- **Messenger files always need review.** WhatsApp and WeChat files are never
  trusted automatically, even when they carry a date. If you later find that a
  kind of WeChat file has a reliable capture date, the exception can be lifted in
  `photos-ingest` and `photos-review`, which share the same rule.
- **The review page has no login.** It's meant for the homelab network only.
- **Cockpit accepts password logins.** See [Image contents](#image-contents).
- **Signature enforcement is untested on a server.** The policy is in the image,
  but it hasn't run on an installed server yet. Test it with
  [Fresh installation](#fresh-installation), step 5, and fix the policy if a test
  fails.
- **Drive changes are polled.** Edits made in Drive or the mobile app are picked
  up by a 15-minute timer. Google Drive's Changes API could report them within
  about a minute, with a cheap check that starts a sync only when something
  changed. Explore this once the basic sync is working, and test it against the
  account before relying on it.

## Checklist

- [ ] No secrets, keys, passwords or real hostnames in the diff (public keys are fine)
- [ ] Any key change adds or removes exactly the lines you intended
- [ ] `build` check passes on the pull request (it doesn't run for Markdown-only changes)
- [ ] New service users go in `rootfs/usr/lib/sysusers.d/`, not `useradd`
- [ ] Commit messages follow the conventional commits style used here
- [ ] Changes that affect the server are noted in the PR, with the steps to
      apply them
