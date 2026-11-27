# homelab-os

The operating system for my homelab server, built as a
[bootc](https://containers.github.io/bootc/) image on
[Fedora bootc](https://docs.fedoraproject.org/en-US/bootc/).

CI builds the image from the `Containerfile` and publishes it to GitHub
Container Registry. The server installs from that image and follows it for
updates.

- Image: `ghcr.io/shivaism/homelab-os`

| Tag | Meaning |
|---|---|
| `:stable` | What the server tracks |
| `:sha-<short>` | One per published build, for pinning or rolling back. A commit that doesn't change the image isn't published, so it has no `:sha-` tag |
| `:sha-<short>-<date>` | A rebuild of a commit whose image was already published, with different bytes — newer Fedora packages, or a newer Caddy — from the weekly rebuild or a forced re-publish. `:sha-<short>` keeps meaning what that commit first published |

## Repository layout

The tree follows one rule: `/usr/libexec/homelab/` holds what systemd units run,
`/usr/bin/` holds what you type at a shell (plus third-party binaries), and
`/usr/share/homelab/` holds static data the image ships.

| Path | Purpose |
|---|---|
| **Image** | |
| `Containerfile` | The OS: base image, packages, services, users |
| `rootfs/usr/lib/sysusers.d/homelab.conf` | Service users, such as `photos`, created at boot (see [Image contents](#image-contents)) |
| `rootfs/etc/ssh/` | The `sshd` policy (see [SSH access](#ssh-access)) |
| `rootfs/usr/share/homelab/ssh/authorized_keys/` | The authorized keys `sshd` reads, one file per user |
| `rootfs/etc/containers/` | The signature policy and the image's public key (see [Image builds and signing](#image-builds-and-signing)) |
| `rootfs/etc/greenboot/` | The boot health checks that can roll an upgrade back (see [Automatic upgrades](#automatic-upgrades)) |
| `rootfs/etc/systemd/system/` | The units and timers for everything below, plus `var-srv-data.mount` and the masked `boot.automount` |
| `rootfs/usr/libexec/homelab/` | The scripts the units run |
| `rootfs/usr/lib/tmpfiles.d/` | Directories created at boot, including `/var/lib/homelab/` |
| **Storage and sync** | |
| `rootfs/etc/samba/smb.conf` | The Samba shares (see [Network shares](#network-shares)) |
| `rootfs/usr/libexec/homelab/drive-*` | The Drive sync: change check, bisync, watcher (see [Drive sync](#drive-sync)) |
| `restic-backup`, `vaultwarden-dump`, `router-backup` | The backup jobs, in `rootfs/usr/libexec/homelab/` (see [Backups](#backups)) |
| `rootfs/usr/bin/cold-backup` | The manual cold backup to a USB drive, with its exclude list (see [Cold backup](#cold-backup)) |
| `rootfs/usr/libexec/homelab/github-export` | Exports GitHub repos into `Documents/Projects/`, with its timer and exclude list (see [GitHub project export](#github-project-export)) |
| **Photos** | |
| `rootfs/usr/bin/photos-ingest`, `photos-index` | The ingest and index commands (see [Photos](#photos)) |
| `rootfs/usr/libexec/homelab/photos-review` | The review page's server, with its HTML and JavaScript in `rootfs/usr/share/homelab/photos-review/` |
| `rootfs/usr/libexec/homelab/gotohp-*` | The weekly upload of the archive to Google Photos (see [Google Photos upload (gotohp)](#google-photos-upload-gotohp)) |
| **Monitoring and alerts** | |
| `rootfs/usr/libexec/homelab/homelab-notify` | Sends one alert to the journal, to ntfy, and by email |
| `rootfs/usr/libexec/homelab/homelab-health` | The hourly checks, driven by `rootfs/usr/share/homelab/health/` (see [Monitoring and alerts](#monitoring-and-alerts)) |
| `rootfs/etc/smartd.conf`, `smart-notify` | Drive health monitoring and its alerts (see [Drive health](#drive-health)) |
| `rootfs/usr/share/homelab/mail/msmtprc.example` | The email alert template |
| **Upgrades** | |
| `rootfs/usr/libexec/homelab/homelab-upgrade`, `homelab-upgrade-verify` | The upgrade helper, and the boot-time check that emails the result (see [Upgrades](#upgrades)) |
| `rootfs/etc/systemd/system/bootc-fetch-apply-updates.timer` | The weekly upgrade timer, a full replacement for the stock one (see [Automatic upgrades](#automatic-upgrades)) |
| **Services** | |
| `rootfs/etc/containers/systemd/users/` | The quadlets for Caddy, Vaultwarden and Beszel (see [Services](#services)) |
| `rootfs/usr/share/homelab/caddy/Caddyfile` | Caddy's config (see [Caddy](#caddy)) |
| `rootfs/etc/sudoers.d/agent`, `agent-status`, `agent-journal` | The automation account's rights (see [Automation account](#automation-account)) |
| **CI** | |
| `.github/workflows/build.yml` | Builds on pull requests, publishes from `main` when the image changes, rebuilds weekly (see [Image builds and signing](#image-builds-and-signing)) |
| `scripts/image-fingerprint.sh` | Fingerprints the image contents, to skip publishing unchanged images |
| `scripts/smoke-test.sh`, `scripts/check-docs.sh`, `scripts/test-*.sh` | The checks CI runs on every build |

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

**Users.** Every account, including the admin `shiva`, is defined in
`rootfs/usr/lib/sysusers.d/homelab.conf` and created at boot. Add new users
there, not with `useradd` or in the Containerfile. On bootc, `/etc/passwd` and
`/etc/shadow` keep local changes, so once you've set a password on the server, a
user added to the image with `useradd` may never reach it.

**Cockpit.** Cockpit's web console on port 9090 accepts your account password and
includes a terminal — a deliberate second way in that doesn't need your SSH key.
The router keeps the port private, so keep the sudo password strong. To close it
later, bind Cockpit to localhost and reach it through `ssh -L 9090:localhost:9090`,
or remove it.

## Storage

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

Three of these directories are shared over Samba: `Documents/`, `Photos/` and
`Scratch/`. See [Network shares](#network-shares).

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
        ├── Outbox/         # copies of new files, synced to the Pixel XL
        ├── manifest        # JSON lines: original and archived SHA-256 of each file, for duplicate checks
        └── .review         # JSON lines: which inbox files have been dated, and their hashes
```

- **Documents** sync both ways with the Main Account, so you can edit them in
  Drive Web, the mobile app, or over Samba from your desktop and laptop. The restic
  snapshots go to the Backup Account.
  - A change made on the server syncs shortly after the last save. A watcher
    starts a sync a few seconds after activity stops. Changes made in Drive are
    picked up by a check that runs once a minute, since the server can't see them
    directly.
  - Syncs don't overlap. systemd skips a start while a sync is already running,
    so a request that lands during a run is dropped rather than queued. The change
    isn't lost: a Drive-side one is picked up by the next check, a local one by the
    hourly backstop or your next edit.
  - `Projects/` is excluded from the watcher. It's exported on its own
    schedule, so it wouldn't trigger a sync.
- **Photos** follow the flow described in [Photos](#photos) below.

### Network shares

Three folders are shared over SMB: `Documents` (read-write), `Photos` (the archive,
read-write) and `Scratch` (the photo uploads and outbox, read-write). Never share `Apps/`,
which holds service state and database dumps, including Vaultwarden's. The config is
`rootfs/etc/samba/smb.conf` in the repo. Only the home network and the VPN can connect.
The router is the firewall, since the host has none. Its zone forwarding (`lan` and `vpn`
to `homelab`) controls who can reach the shares.

The shares are in the image, but the server needs these steps once.

1. **Set the Samba passwords.** You'll be asked for each one twice. Use the admin password
   for `shiva`, and a new one for the phone's `foldersync` account, kept in Vaultwarden:

   ```bash
   sudo smbpasswd -a shiva
   sudo smbpasswd -a foldersync
   ```

   Use letters and digits only for the `foldersync` password. Other characters can be mistyped or
   mangled between the terminal, FolderSync and macOS, which makes logins fail with no clear reason.
   Keep the password in Vaultwarden and re-enter it on the phone after any reset.

2. **Check the router's zone forwarding.** The `lan` zone must forward to `homelab` (under
   Network → Firewall → Zones). The `vpn` zone doesn't forward to `homelab` as a whole. Its
   traffic reaches the server only through explicit rules: HTTPS, DNS, and Samba (TCP 445) from any
   VPN client.

3. **Start Samba:**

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
bisync. The sync runs as the `docs-sync` user and has three parts:

- `homelab-drive-changes.timer` checks Drive once a minute for changes made in Drive
  or the mobile app, and asks for a sync through `homelab-drive-sync.path` only when
  something changed. A quiet Drive costs one small request a minute and a token
  refresh about once an hour; the check never writes to Drive. The sync saves the
  change position as it starts and keeps it once the run succeeds, so edits made
  during a run are picked up by the next check, and the run's own transfers don't
  start another one.
- `homelab-drive-sync.timer` runs the sync every hour, as a backstop for a check that failed.
  Each sync lists the whole Drive. With `--fast-list` that takes about 13 seconds on the
  current Drive; without it, it took about two and a half minutes.
- `homelab-drive-watch.service` starts a sync a few seconds after a change under
  `Documents/` stops. It skips `Projects/`. A change during a running sync is
  ignored — it's usually the sync's own download — so a local edit made then waits
  for your next edit or the hourly backstop.
- `drive-sync` is the script that runs bisync. A failed run stops early rather than
  deleting anything: `--max-delete 20` aborts a run that would delete more than 20 files.
  It's a file count, not a percentage, so moving a large folder looks like deletions and
  aborts too — raise the number deliberately before moving a big tree. The GitHub
  export takes the same tree lock as the sync, so the two never run at once, and it
  raises the guard for its own removals (see
  [GitHub project export](#github-project-export)). A lock file left by a run that
  was killed is cleared by the next run, once the process that took it is gone; a
  lock held by a live process is never removed. Any failure past the start of
  listing — a transient Drive error, a killed run, the delete guard — leaves bisync
  wedged, demanding a resync from every later run. The sync recovers itself: the run
  that finds the wedge follows its failed attempt with a resync on its own. The one
  exception is the `--max-delete` safety abort, whose deletions are exactly what the
  guard is holding back: it leaves a marker, and the wedge stays for a human to
  decide on until an explicit `drive-sync resync` succeeds.

Google Docs, Sheets and Slides are exported to `docx`, `xlsx` and `pptx`. Edited Office files
stay Office files; they aren't converted back into Google Docs. Symlinks are stored in Drive as small text files with a `.rclonelink` extension, and turned back into symlinks on the server. If a file changes on both
sides, bisync keeps both copies, renamed `name.conflict1` and `name.conflict2` — it never
picks a winner or deletes either.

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
   sudo systemd-run --wait --pipe -p User=docs-sync -p Group=docs-sync -p UMask=0002 -p CacheDirectory=drive-sync -p StateDirectory=drive-sync -p Environment=HOME=/var/lib/drive-sync -p LoadCredentialEncrypted=rclone-personal.conf:/var/lib/homelab/secrets/rclone-personal.conf.cred /usr/libexec/homelab/drive-sync resync
   ```

   The first run copies the whole Drive, which is about 6 GB, so it takes a while. Check the
   result in `Documents/` before you turn on the timers.

4. Turn on the timer and the watcher:

   ```bash
   sudo systemctl enable --now homelab-drive-sync.timer homelab-drive-changes.timer \
       homelab-drive-sync.path homelab-drive-watch.service
   ```

   The first change check only saves the current change position. Anything changed before
   then is picked up by the backstop sync, which starts shortly after you enable the timer.

### Homelab state: `/var/lib/homelab/`

The root-owned host configuration and secrets live in one directory, outside the
shared data disk, split by sensitivity into four subdirectories. Other jobs keep
their own state directories beside it — `/var/lib/homelab-health`,
`/var/lib/drive-sync`, `/var/lib/github-export` — and the restic backup covers
`/var/lib/homelab` but not those. The tmpfiles rule in
`rootfs/usr/lib/tmpfiles.d/homelab-dirs.conf` creates the directories at boot, with
these modes.

```
/var/lib/homelab/
├── secrets/                     # 0700: keys and encrypted values
│   ├── router_ed25519(.pub)         # the server's outbound key for the routers
│   ├── credential.secret             # systemd-creds host key, copied here by homelab-creds-sync
│   ├── rclone.conf                  # Google OAuth tokens, read via RCLONE_CONFIG
│   ├── restic_password              # read via RESTIC_PASSWORD_FILE
│   ├── gmail_app_password.cred      # systemd-creds encrypted, read by msmtp
│   └── *.cred                       # systemd-creds encrypted values, one per secret
├── alerting/                    # 0700: where alerts go
│   ├── ntfy-topic
│   ├── healthchecks-url
│   ├── alert-email
│   └── msmtprc
├── backups/                     # 0755: router snapshots, for restic
│   └── routers/<alias>/<stamp>
└── config/                      # 0755: host settings the services read
    ├── caddy-allowed.caddyfile
    ├── caddy.env
    ├── beszel-agent.env
    ├── github-export-exclude    # optional
    └── photos-review.env        # optional
```

The files in `secrets/` are put there by the setup steps in this README. The
systemd-creds host key is there too, as a plain copy: `homelab-creds-sync.service`
keeps `/var/lib/systemd/credential.secret` and the copy in `secrets/` in step, so
the nightly restic backup captures the key while `systemd-creds` keeps reading
its own file at the default path. A link can't do this job: `systemd-creds`
requires the key to be a `0400` regular file with exactly one link — it refuses
to follow a symlink ("Too many levels of symbolic links") and refuses a file
with more than one link ("Operation not permitted"). A rebuild therefore
restores decryption from restic alone: the boot-time unit copies the restored
file back to the default path. If the two copies ever diverge, the unit fails
instead of picking one — resolve it by hand, with the Vaultwarden copy as the
tiebreaker. The SSH host key is the exception: it lives at `/etc/ssh` and is
regenerated when the OS disk is rebuilt. Keep a copy of `credential.secret` in
Vaultwarden anyway (see [Recovery](#recovery)).

On a server installed before that unit existed, do this once:

```bash
sudo systemctl enable --now homelab-creds-sync.service
sudo systemd-creds decrypt --name=restic_password /var/lib/homelab/secrets/restic_password.cred   # sanity check
```

The unit cleans up any symlink or hard link an earlier revision of this setup
created, then copies whichever side exists onto the missing one.

## Backups

**Status.** The backup jobs are in the image, and their timers are enabled. Until
the repository is set up (see [Setting up restic](#setting-up-restic)), the restic
units skip cleanly instead of failing, and so does the Vaultwarden dump until
Vaultwarden has created its database. The router backups need the
router key on the devices (see [Router key](#router-key)).

Restic runs nightly and backs up three paths:

```bash
restic backup /var/srv/data/Apps /var/srv/data/Documents /var/lib/homelab \
  --exclude-caches --exclude-file /usr/share/homelab/excludes/restic
```

- **`Apps/`** includes each service's `dumps/` directory, and skips
  directories that contain a `CACHEDIR.TAG` file. Those directories hold caches.
- **`Documents/`** is backed up in full, including the exported `Projects/`
  trees. Restic deduplicates them, so each night stores only what changed.
- **`/var/lib/homelab/`** holds the secrets, alerting settings, and host config, and
  it's backed up in full.
- **`/usr/share/homelab/excludes/restic`** lists any other paths to skip, one pattern
  per line. It lives in `rootfs/usr/share/homelab/` in the repo. It skips the live
  Vaultwarden database (`vaultwarden/db.sqlite3*`): a live copy can be torn, and the
  consistent nightly dump in `Apps/vaultwarden/dumps/` is what a restore should use.

**Router backups.** `homelab-router-backup.timer` runs nightly, before restic. For the router
and the access point (`router` and `wifi` in root's SSH config, using the router key), it
saves each device's `sysupgrade -b` archive, the release and board details, and the list of
packages the user chose. Snapshots go to `/var/lib/homelab/backups/routers/<alias>/<stamp>`,
the newest 3 are kept locally, and restic covers the rest. A device that is powered off — the
access point while travelling, say — is skipped with a line in the journal rather than failing
the night's run; a run where no device is reachable backs nothing up, and the staleness check
alerts on it after 26 hours. After collecting, the job also checks that each device's
firewall table is actually loaded (`nft list tables` must list `inet fw4`) and alerts
urgent when it is not: the config files can be correct while the running ruleset is
empty — a firewall restart that died mid-load leaves no table, every traffic check then
passes, and outbound from the network dies for lack of masquerade. The archives hold the settings,
the keys and the Wi-Fi and VPN secrets, so they stay encrypted in the restic repository.
The image rebuild script, which turns a snapshot into a flashable image, is not written yet.

- **Restore** is one step on a reflashed router: copy the archive back, then run
  `sysupgrade -r`. The archive holds the config and the secrets, so nothing needs
  decrypting or editing.
- **Custom files** must be listed in the router's `/etc/sysupgrade.conf`, such as
  scripts and the AmneziaWG config. A file that isn't listed isn't in the archive.
- **Test a restore** once on a spare router, or after a reset. An untested backup
  isn't a backup.

The database services with a dump job write a consistent copy into `dumps/` before
the backup runs — Vaultwarden is the one today. Beszel's hub database has no dump
job and no exclusion, so restic snapshots it live.

**Vaultwarden.** `homelab-vaultwarden-dump.timer` runs each night, as the
`vaultwarden` user. It writes `Apps/vaultwarden/dumps/db.sqlite3` with `sqlite3 .backup`,
which copes with the database being in use. The copy must pass `PRAGMA integrity_check`
before it replaces the previous dump, and a success is recorded with `backup-succeeded`,
so the health check alerts if the dump stops running. The live database is not what
restic should back up; the dump is.

Retention keeps 7 daily, 4 weekly and 6 monthly snapshots. A `restic check` runs
weekly.

Because documents are in restic, a file deleted in Drive or on the server can be
restored from an earlier snapshot, even after Drive's trash is emptied.

### Offsite copy on the Oracle VM

The Oracle VM, not the homelab, makes the third copy of the repository, alongside
the Backup Account's Drive copy. Its `repo-copy` job pulls the repository from the
Backup Account's Drive every day at 03:00 UTC, late enough to pick up the night's
backup from this server, and stores the raw encrypted files on its state volume.
Nothing runs on the homelab for this: there is no unit or timer for it in this
image, and it has no entry in `/usr/share/homelab/health/expected-backups`, so
`homelab-health` doesn't monitor it. The VM never holds the repository password, so
it holds only ciphertext. Its setup, and its guard rails — deleted files kept 30
days, a cap on mass deletions, a hash check against the source — are in the
[oracle-vps](https://github.com/shivaism/oracle-vps) repo's README.

The VM is also the mirror hub for the Google accounts: each night it copies the
Main Account's Drive, mail and contacts, one-way, into the Mirror Account (see the
oracle-vps README). The traffic passes through the VM, not the homelab, so nothing
here runs or monitors it. The mirrors matter because restic doesn't cover these at
all: Gmail and Contacts have no other copy outside Google, and the Drive mirror
gives the documents a copy that survives losing the Main Account entirely. The
Mirror Account therefore holds several copies at once — the photos from gotohp,
plus the mirrored Drive, mail and contacts. Deleted Drive files and mail go to the
Mirror Account's trash for 30 days; a deleted contact is deleted for good.

The VM watches itself: an hourly check emails its own failures and pings a
healthchecks.io heartbeat, so a VM that stops running — and with it the restic
copy and the mirrors — is noticed from the outside. That's the piece
`homelab-health` can't cover from in here.

### Cold backup

The two automated copies both need something to open: the restic repository
needs its password, and the VM copy lives behind the VM. The cold backup is the
copy that opens without either: a manual, occasional rsync onto a USB drive
plugged into the server, kept at home. Its contents are plain files — mount the
drive on any macOS, Windows or Linux machine and read them. Only the
Vaultwarden dump is encrypted, and that by the Vaultwarden master password,
which is on paper with the drive (see [Recovery](#recovery)).

Two drives share the job:

- **The 32 GB flash stick** holds the restic set: `Apps/`, `Documents/` and the
  homelab state (as `state/`). Run `sudo cold-backup`.
- **The 2 TB SSD** holds the same plus the photo archive. Run
  `sudo cold-backup --photos`, and add `--verify` to checksum-check the archive
  too — it reads both sides, so it takes about an hour.

The script finds the drive by its volume label `COLD-BACKUP` and refuses
anything else, so a wrong drive can never be the target. The backup is manual
by design — `homelab-health` doesn't watch it — so keep a calendar reminder,
roughly monthly.

Each drive holds one plain copy, updated in place: the first run creates it,
and later runs transfer only what changed, so an update of the small set takes
minutes. The two drives are the two generations — you back them up at different
times, so they hold two ages of the data, and restic's snapshots reach back
further than either. The price of a plain mirror: a deletion or corruption on
the server is copied on the next run too, so after a bad month the copy to
trust is the older drive or the restic history, not the newest one.

Excluded on purpose:

- The live Vaultwarden database: only the nightly dump in
  `Apps/vaultwarden/dumps/` is consistent, and that dump is what a restore uses.
  This matches the restic excludes.
- The live beszel database: the hub writes to it constantly, so any copy of it is
  torn and would fail the backup's checksum verify on every run. Beszel has no
  nightly dump, and its metrics history is replaceable — restic still snapshots
  it best-effort, so this exclusion is the cold backup's own.
- `state/secrets/credential.secret`, the systemd-creds host key. With it, the
  drive would decrypt every `.cred` file it holds; it stays in the Vaultwarden
  vault (see [Recovery](#recovery)), so the `.cred` files on the drive are
  ciphertext until it is fetched from there.

Every successful run also rewrites `RECOVER.txt` — what's here, what's
excluded, how to restore, including the Vaultwarden steps — and `manifest.txt`
with the dates, the rsync stats and the skipped symlinks, written for a future
reader who has neither this README nor the server.

The drives are exFAT: it mounts everywhere with no extra software, which is the
point of a cold copy, and it stores no permissions or symlinks — everything
lands world-readable, and symlinks are skipped and counted in the manifest.

**First-time setup for a new drive.**

1. Plug the drive into the server and identify it by size and `TRAN=usb` in
   `lsblk -d -o NAME,SIZE,MODEL,TRAN`. Formatting erases the whole disk and,
   unlike cold-backup itself, has no guards, so check twice that `sdX` is the
   drive you mean. Partition it GPT and label it exFAT on the server itself —
   bringing a drive into service should not need any other machine:

   ```bash
   printf 'label: gpt\ntype=linux\n' | sudo sfdisk /dev/sdX
   sudo mkfs.exfat -L COLD-BACKUP /dev/sdX1
   ```

   `mkfs.exfat` comes from `exfatprogs`, which is in the image; `sfdisk`
   comes with util-linux. The label is the exact 11 characters exFAT allows.

2. Plug it into the server and start with a dry run. It mounts the drive,
   checks the space and the volume's layout, and shows what would be copied
   without writing anything:

   ```bash
   sudo cold-backup --dry-run
   ```

3. Run the first backup. It creates the copy on the empty drive. On the SSD,
   the first run should also verify the archive:

   ```bash
   sudo cold-backup                     # the flash stick
   sudo cold-backup --photos --verify   # the SSD; the archive copy takes a while
   ```

After that, a run is just `sudo cold-backup` (or `sudo cold-backup --photos` on
the SSD): plug the drive in, run it, and wait for the "drive can be unplugged"
line. A failed run alerts through `homelab-notify` and leaves the drive mounted
to inspect. Test a restore from the drive occasionally, like the restic
restore test in [Recovery](#recovery): mount it on the Mac, restore the
Vaultwarden dump into a throwaway container, and open a couple of documents.

### Setting up restic

The repository lives in a `Backups` folder at the top of the Backup Account's Google Drive.
The rclone remote uses the `drive.file` scope, so its token can only see files that rclone
creates, not the rest of the Drive. Don't use the full `drive` scope.

Google Photos on that account counts against the same storage quota, so check that there's
room for the repository before the first backup.

1. On the Mac, create the rclone remote. The remote must be named `homelab`:

   ```bash
   brew install rclone
   rclone config
   ```

   Choose a new remote named `homelab`, type `drive`, and scope `drive.file` (option 3).
   Leave the other options at their defaults, and sign in as the Backup Account (<backup-account-email>) in the
   browser.

2. Copy the config to the server and encrypt it there, then delete the plaintext.
   Copy only the `homelab` remote, not the whole file: the Mac's `rclone.conf` holds
   every remote's token, including the personal one with full Drive access, and the
   encrypted credential would carry all of it.

   ```bash
   awk 'BEGIN { s = 0 } /^\[/ { s = ($0 == "[homelab]") } s { print }' \
       ~/.config/rclone/rclone.conf > ~/rclone.conf
   scp ~/rclone.conf homelab:rclone.conf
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

The timers are enabled in the image, so they run from the next upgrade on. Until the
repository is set up, each run skips — its unit checks for the credentials the setup
creates, and does nothing while they're missing, so a not-yet-set-up server doesn't
accumulate a failed unit and an alert every night.

Container images and the rclone bisync cache aren't backed up. The photo archive
isn't in restic either; see [Known gaps](#known-gaps) for why. The cold backup
SSD holds its second copy (see [Cold backup](#cold-backup)), and
[Photos](#photos) covers what protects it otherwise.

## Photos

The phone is the only camera, and the Pixel XL is the Google Photos backup. It backs
up to the Main Account only. The Mirror Account's copy is made on the server: the
weekly gotohp upload sends the archive to it (see [Google Photos upload](#google-photos-upload-gotohp)).
The server is the hub, and the library on the server is the permanent archive.

```
Phone ──FolderSync──► Scratch/Photos/Inbox ──photos-ingest──► Photos/YYYY/MM (permanent)
                                                          └─► Scratch/Photos/Outbox (copies)
                                                  FolderSync (two-way, manual)
                                                        │
                                                    Pixel XL
                                                 Main Account

Photos/YYYY/MM ──gotohp-upload, weekly──► Mirror Account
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
   The page also lists the files in `Inbox` and `Outbox`. Its **Ingest photos** button starts
   the same `photos-ingest` run as the timer, through `homelab-photos-ingest.path`, and shows
   whether it succeeded and its output.
3. **Ingest on the server.** `homelab-photos-ingest.timer` runs it every hour. To run it by hand, use `sudo photos-ingest`, or `sudo photos-ingest --dry-run` first to see what it would do. Before the first run, index the existing archive: `sudo photos-index --dry-run`, then `sudo photos-index`. Without the index, a phone upload of a photo already in the archive is filed a second time. An index run also drops manifest entries whose archived file is gone, so the manifest doesn't grow without bound.
   It switches to the `photos` user straight away, so it never parses files as root.
4. **Pull the batch onto the Pixel XL.** Turn it on and charge it. Run its
   FolderSync profile, which copies the outbox from the server into a folder that
   Google Photos backs up. Wait until the batch shows as backed up in the Main Account.
5. **Free up space.** Once the Main Account shows the batch as backed up, use Google
   Photos' **Free Up Space**. The FolderSync profile then removes the deleted
   files from the outbox on its next run. The Mirror Account's copy follows from
   the server archive on the next weekly upload.

**What the review page does.** Saving a date writes the date, time zone offset and
any location into the file's EXIF with ExifTool, so Google Photos sees the right
date after upload. The date is written as local wall time; photos also get the
time-zone offset tags, which video formats don't have, so a video's absolute
instant is only as good as the viewer's time zone. The save is recorded in
`Scratch/Photos/.review`, which lets `photos-ingest` know the file has been dated;
if the file changes afterwards, it's listed again.

It warns, without blocking the save, if the date you choose is later than the
date in a WhatsApp or WeChat filename. Those dates mark when the file was saved or
received, which is the latest the photo could have been taken.

Still images get thumbnails from `vipsthumbnail`; videos get one from
`ffmpegthumbnailer` when Fedora's ffmpeg can decode the codec, otherwise a
placeholder.

To date a batch, tick several files and save once: the date, time, offset and
location apply to all of them. The page keeps the date, time and offset between
files, and remembers the last offset. The location is cleared once a batch has
saved, so the next batch isn't stamped with it by accident. If you leave the time
blank, it asks before saving midnight.

**What `photos-ingest` does.** For each file at the top level of `Scratch/Photos/Inbox/`:

- Files that aren't photos or videos are left alone. So are dotfiles, such as the
  `._` files macOS creates over Samba, and anything in a subfolder. Configure
  FolderSync to upload flat, with no subfolders.
- Voice notes and other audio (`.opus`, `.ogg`) aren't archived. They stay in
  `Scratch/Photos/Inbox/`, and the stale-inbox alert counts them, so delete them by hand once
  you've listened.
- A file is filed only if it's been reviewed and is unchanged since, or it has a
  real capture date and its name isn't a WhatsApp or WeChat one. A capture date is
  the first usable of `DateTimeOriginal`, `CreateDate` or `MediaCreateDate`, from
  1990 onward. Zero dates (`0000:00:00`) don't count. WhatsApp and WeChat files always
  need review, because their dates record when they were saved, and WeChat videos
  can carry a date that isn't the capture time. The rule lives in both
  `photos-ingest` and `photos-review`; if a kind of WeChat file turns out to
  carry a reliable capture date, lift the exception in both. Anything else stays in `Scratch/Photos/Inbox/`
  and is listed as needing a date. The rule doesn't depend on the phone's make or
  model, so a new phone needs no changes.
- A file whose original content has already been archived is removed from the
  inbox. Duplicates are detected from the content as it arrived, so a WhatsApp
  re-forward is caught even after it has been dated. The archived copy is
  checked on disk before the inbox copy is removed.
- Any other file is moved into `Photos/YYYY/MM/`, using its EXIF capture date. A file
  with no usable date stays in `Scratch/Photos/Inbox/`. A name clash keeps both files, with a
  short hash added to the new name.
- A copy of the file is placed in `Scratch/Photos/Outbox/`. It's a copy, not a hard link, so the phone's account can't reach the archive through it.
- Files modified in the last minute are skipped, in case the upload is still
  running.

The script and the review page share a lock, so a save and an ingest run can't
overlap. A save refuses with a message while the lock is held — an archive index
(`photos-index`) can hold it for hours — instead of hanging. Each ingest run also
drops `.review` entries for files that have left the inbox.

**The review tool.**

- **Where it lives.** Code at `/usr/libexec/homelab/photos-review`, its pages at
  `/usr/share/homelab/photos-review/`;
  data in `/var/srv/data/Scratch/Photos/` (the inbox, `.review` and `manifest`); the
  archive it files into is `/var/srv/data/Photos/`. The thumbnail cache is
  `/var/cache/photos-review/`, managed by systemd and never backed up; thumbnails
  unused for 30 days are removed.
- **How it runs.** As the unprivileged `photos` user, in a systemd sandbox where only
  the Scratch tree and the thumbnail cache are writable — the archive is read-only —
  and it parses files other people sent you, so it doesn't run as root.
- **How to reach it.** The `photos-review` service listens on loopback port 8765;
  Caddy serves it at `https://photos.shiva.co` under the same allow-list as Homepage
  and Vaultwarden. Nothing reaches port 8765 directly from the network.
- **Hostnames.** The page answers the server's IP addresses, its hostname,
  `localhost` and `photos.shiva.co` — Caddy forwards the requested name in the Host
  header, and the default list is set in the unit. Anything else gets a 403, which
  stops other websites reaching the page through DNS rebinding.
- **Configuration.** `PHOTOS_REVIEW_BIND` or `PHOTOS_REVIEW_HOSTS` in the optional
  `/var/lib/homelab/config/photos-review.env`, then `sudo systemctl restart
  photos-review`. Check state with `systemctl status photos-review`, logs with
  `journalctl -u photos-review`.
- **Limits.** No login, and the host has no firewall, so the router is the only
  protection. Saves must be JSON from the page itself, so another website can't
  change your photos through your browser. The page loads Leaflet from cdnjs, with
  integrity checks, and map tiles from OpenStreetMap, so the browser needs internet
  access.

**Rules for the Pixel XL:**

- **Never free up space before the Main Account has the batch.** Free Up Space
  removes the only local copy on the phone, so run it only after the Main Account
  shows the batch as backed up. The sync alone isn't enough. The Google Photos
  backup is what counts, and the Mirror Account's copy follows from the server
  archive on the next weekly gotohp upload.
- **Never clear the outbox early.** It's the source for the next batch, and the
  library under `YYYY/MM/` is the copy of record.
- **Check the Main Account.** Before you free up space, compare the batch's file
  count in the Main Account with the count in the outbox.
- **Check storage.** The Main Account needs room for the whole batch; the Mirror
  Account needs room for the whole archive, since gotohp uploads all of it.
- **Keep the Pixel XL on a restricted network.** It no longer gets security
  updates, so keep it away from your general devices.

**If something goes missing.** The library is the safety net. If a batch never
reached the Main Account and the phone still has the files, back them up
before freeing space. If the space is already freed, copy those files from
`Photos/YYYY/MM/` into `Scratch/Photos/Outbox/` again. The next FolderSync run sends them to the Pixel
XL; back them up to the Main Account, and the Mirror Account's copy follows from
the archive on the next weekly upload.

**Checking the Google Photos copy.** Google's API no longer lets rclone or other
tools read your full library, so this check is manual. Every few months, export
each account's library from [Google Takeout](https://takeout.google.com), and compare
them with `Photos/YYYY/MM/` by file name, date and size. Copy anything missing into
place: from the export into `Photos/YYYY/MM/`, or from there into `Scratch/Photos/Outbox/` if
the Pixel XL needs it.

### Google Photos upload (gotohp)

[gotohp-cli](https://github.com/xob0t/gotohp), an unofficial Google Photos client, uploads the
photo archive (`/var/srv/data/Photos`, recursively) once a week, to the Mirror Account. This
is the Mirror Account's copy of the photos: the Pixel XL backs up to the Main Account only
(see [Photos](#photos)), and this weekly upload stands in for the second backup it used to
make. It skips files the account already has, so each run only adds what's new. The first
run uploads everything, which can take a long time; the wrapper's ledger keeps every run
after that short (see The ledger below).

- **Image.** The image ships gotohp-cli at `/usr/bin/gotohp-cli`, downloaded from the latest
  release at build time and checked against the release's `SHA256SUMS.txt`.
- **Updates.** `homelab-gotohp-update.timer` checks weekly, half an hour
  before the upload. A newer release is installed into `/var/lib/gotohp/bin/`, which the upload job prefers. The check is against the release's
  checksums only. The release has no signature, so a compromised release would pass. Each
  update sends a low-priority ntfy alert.
- **Uploads.** `homelab-gotohp-upload.timer` runs `gotohp-upload` as the `gotohp` user, which
  can read the archive through the `photos` group. A failed run sends a high-priority alert,
  and a successful one a low-priority summary with the counts. Per-file upload failures are
  mostly transient (a burst of API errors once cost 206 of 15,240 files in a batch, and every
  one uploaded fine when retried), so a batch that loses files does not stop the batches after
  it: the run walks the whole archive, reports the failures at the end, and exits nonzero.
- **The ledger.** The CLI's skip asks Google, for each file, whether that content is already
  in the account — which means a full read of the archive, because every file must be hashed
  before the question can be asked. The wrapper keeps a ledger in the state directory of
  files the account has confirmed, keyed by size, mtime and path; a file whose stat still
  matches is not handed to the CLI at all, so a week with nothing new takes minutes instead
  of hours. A record is written only for a file the CLI reported success for, so the ledger
  never claims more than Google confirmed, and anything else falls back to the hash check: a
  lost ledger, a changed file or a restored backup costs one full walk, nothing more.
- **The full walk and its probe.** A run ignores the ledger and re-checks the whole archive
  only when the full-walk stamp is missing — the first run, or
  `/var/lib/gotohp/state/last-full-walk` removed by hand to force one. Nothing schedules a
  walk, for a structural reason: the CLI offers files as fast as Google refuses them. The
  account's hash check and its commits share a service whose 429 bodies document a
  480-requests-a-minute-per-user quota, and a walk runs far above it for a day or more — the
  first full walk did exactly that, collapsing from a 1.4% to a 78% failure rate as the
  throttles tightened. A scheduled walk would be a day of refusals that say nothing the
  ledger did not already know. A hand-forced walk still works — the re-offers dedup, the
  ledger takes the survivors, the rest retry incrementally — but it runs under the same run
  cap as every run (below), so a forced walk offers a 25-minute sample of the archive, not
  the whole thing; set `GOTOHP_UPLOAD_RUN_CAP_MINUTES=0` in a drop-in for the unit to truly
  walk everything. Instead, every incremental run feeds a probe: a couple of dozen
  ledger-confirmed files ride at the front of the feed, at a rate low enough for the hash
  check to actually answer. A skip among them is logged and marked in
  `/var/lib/gotohp/state/last-probe-skip` — the signal that the account answers again — and
  it also means a small ledger loss would now be caught by the check instead of a walk.
  While the account is throttled, the probes come back as dedup'd uploads instead and no
  skip is seen. The full-walk stamp is written when the walk starts offering files, not
  when it finishes: an interrupted walk has still had its attempt, so a timer run never
  walks again on its own, and forcing another one means removing the stamp again. The
  stamp is not gated on the walk's outcome — per-file failures are transient, and a file
  that failed and was never confirmed is simply absent from the ledger, so the next run,
  a short incremental one, feeds exactly the files that failed. A
  file the ledger already confirmed keeps its entry when a re-offer of it fails: the account
  has the content, and a forced walk is what re-checks that. One behavior change to know: a
  photo deleted from the Mirror Account comes back only when a walk is forced by hand —
  there is no automatic account-side check while the CLI cannot pace itself under Google's
  quotas.
- **The run cap.** Google lets a sustained feed run for roughly its first half-hour and then
  refuses everything: the clean phase has lasted 31 minutes at ~490 files a minute and 40
  minutes at ~45, so its length is stable while its rate is not. Every run therefore stops
  feeding after 25 minutes (`GOTOHP_UPLOAD_RUN_CAP_MINUTES`, 0 disables) and ends
  successfully: the ledger keeps what was confirmed, and the rest waits for the next run. A
  large backlog drains over several runs — start the unit by hand on the days between the
  weekly runs until the residue is gone. A capped run's uploaded, skipped and failed counts
  read "unknown", because a stopped CLI call never prints its summary; the offered count and
  the per-file error log stay exact. The probe rides at the front of the feed, so a capped
  run still asks the account's hash check its couple of dozen questions.
- **Weekly report.** The Thursday email's mirror-job line carries the last finished run's
  outcome: how many files were uploaded (on quiet weeks that is the probe's couple of dozen
  re-offers, which dedup against the account), how many were skipped as already backed up
  (out of the archive total), how many vanished from the archive since the previous run — a
  data-loss canary for the copy of record, expected to read zero every week — and, from the
  last full walk, how many files the Mirror Account had lost and the run re-uploaded, with
  that check's age. The full walk derives the mirror count from the CLI's skip count: a
  ledger-confirmed file comes back skipped when the account still holds it, re-uploaded
  when it doesn't, and failed when the attempt failed — failures are subtracted, so an
  upload that failed is not counted as a deletion. The count is only written when the walk
  either saw at least one skip or had nothing ledger-confirmed to re-offer: while the
  account's hash check answers nothing, a re-offer of confirmed content is
  indistinguishable from a loss, and reporting every re-offer as a deletion would mark the
  whole ledger gone; until then the last count simply ages. It is
  written to `/var/lib/gotohp/state/mirror-deletions` with its epoch,
  so the count and its age survive the incremental weeks between full walks.
- **Visibility.** The CLI is silent without a terminal, so the wrapper counts its per-file
  debug stream and reports for it: the journal gets a heartbeat every 5 minutes (progress,
  run time, how long since a file last completed, how many have failed so far, an ETA), and
  the wrapper keeps a small status file at `/var/lib/gotohp/state/upload-status.json` that
  `homelab-health` reads — while a run is active it holds the progress, which shows up in
  the digest, and a run that completes no file for 3 hours raises a high alert; once the run
  ends it holds the outcome: uploaded, skipped, the archive total, how many the ledger
  confirmed, and how many files vanished from the archive. When a run had failures, its
  per-file error lines — path and error text, nothing the archive doesn't already say — are
  kept at `/var/lib/gotohp/state/last-errors.log`, with the most common reasons tallied into
  the journal, until the next run without failures removes the file. There is no run-time
  limit: a stopped or killed run loses nothing, because the next one skips what the account
  already has.
- **Credentials.** They're encrypted with the host key, in
  `/var/lib/homelab/secrets/gotohp.config.cred`, the same way as the restic and rclone secrets.
  systemd decrypts them into RAM for each run. The CLI runs from a RAM copy, which is removed
  when the run ends. Restic backs the encrypted file up.

**Set up the credentials (once).** The image holds no credentials, so the upload job skips
until they exist. Do this on the server, with a sign-in done on another machine.

1. Get the `oauth_token` cookie from Google's Embedded Setup sign-in page, as described in the
   [gotohp README](https://github.com/xob0t/gotohp#sign-in). Do this on a machine with a browser.
2. Save only the cookie value in a file on the server, readable by you alone. Then build the
   CLI config in RAM (`/dev/shm`), encrypt it, and remove the plaintext:

   ```bash
   chmod 600 ~/gotohp-token.txt
   sudo /usr/bin/gotohp-cli --config /dev/shm/gotohp.config creds add - < ~/gotohp-token.txt
   sudo /usr/bin/gotohp-cli --config /dev/shm/gotohp.config creds set you@example.com
   sudo systemd-creds encrypt --with-key=host --name=gotohp.config \
       /dev/shm/gotohp.config /var/lib/homelab/secrets/gotohp.config.cred
   sudo shred -u /dev/shm/gotohp.config ~/gotohp-token.txt
   ```

   Replace `you@example.com` with the Mirror Account's address.
3. Start one upload to check it, and follow the log:

   ```bash
   sudo systemctl start homelab-gotohp-upload.service
   journalctl -u homelab-gotohp-upload.service -f
   ```

   The run prints a heartbeat every 5 minutes. A first full upload can run for days; the
   heartbeats — and the growing "last file" gap, which the health check alerts on after 3
   hours — are how you tell progress from a stall.

**Notes.**

- To change the credentials, repeat step 2 and then run the upload to check them.
- If the archive isn't readable by the `photos` group, the upload fails with a permission error.
  Check with `ls -ld /var/srv/data/Photos`.
- To upload a different folder, change `source_dir` in `rootfs/usr/libexec/homelab/gotohp-upload`
  and rebuild the image.
- To check for an update now: `sudo systemctl start homelab-gotohp-update.service`.

## Recovery

Keep these on paper, in a safe, away from the server:

- The restic repository password
- The Vaultwarden master password
- The 2FA recovery codes for each account (Google, the domain registrar, the DNS provider)

Keep a cold backup drive current: a plain-file copy on a USB drive, separate
from the server, readable without any password (see [Cold backup](#cold-backup)).
The restic repository itself stays protected by its paper password. Keep your
Vaultwarden vault synced to at least one device, and check that it includes the
`credential.secret` attachment and the plaintext secret values.

**The Vaultwarden copy of `credential.secret`.** Restic holds the key from the
nightly backup on, so the vault is the copy for when restic itself is
unreachable. Store it as a file attachment on a dedicated item, not pasted into
notes — the file is binary, and attachments preserve the exact bytes. Record the
file's size and SHA-256 in the item's notes, and verify a downloaded attachment
against them before relying on the copy:

```bash
sudo sha256sum /var/lib/systemd/credential.secret    # on the server; note the hash
```

The file is root-only, so stage a readable copy on the server, fetch it, and
delete both copies once the upload verifies:

```bash
# on the server
sudo cp /var/lib/systemd/credential.secret /tmp/
sudo chown shiva:shiva /tmp/credential.secret && sudo chmod 600 /tmp/credential.secret
```

```bash
# on the Mac
scp homelab:/tmp/credential.secret .
shasum -a 256 credential.secret          # must match the hash in the item's notes
# upload the file as an attachment on the item in the web vault, then delete the copy:
rm ./credential.secret
```

```bash
# on the server, once the attachment is in the vault
sudo shred -u /tmp/credential.secret
```

To restore by hand, install the downloaded attachment at the default path and let
the boot-time `homelab-creds-sync` unit make the `secrets/` copy:

```bash
sudo install -m 400 ./credential.secret /var/lib/systemd/credential.secret
sudo systemctl start homelab-creds-sync.service      # or just reboot
```

The `0400` mode isn't arbitrary: the constraints `systemd-creds` enforces are in
[Homelab state](#homelab-state-varlibhomelab).

A rebuild goes in this order:

1. Install the image, then mount the data disk.
2. Restore `/var/lib/homelab/` from restic, using the password from paper. The
   restored `credential.secret` decrypts the `.cred` files; the boot-time
   `homelab-creds-sync` unit copies it back to `/var/lib/systemd/`.
3. Restore the service data and dumps. Restore Vaultwarden first, if you use it.
4. Start the services. The restored `.cred` files decrypt without re-entering values.

The vault also opens away from the server, which is the point of the plain
cold copy: the drive's `Apps/vaultwarden/` holds the nightly dump and the
attachments folder, and together they are a complete Vaultwarden data
directory. On any machine with Docker, rename the dump to `db.sqlite3`, put
the `attachments/` folder beside it, and run `vaultwarden/server` with that
folder mounted at `/data`; the web vault opens on localhost, and the master
password — plus 2FA, or its paper recovery codes — is all the login needs.
Neither the server nor any `.cred` file is involved. This is the fastest way
to fetch `credential.secret` when the server is gone.

The photo library isn't in restic. If the server is lost, the first-choice
source is the cold backup SSD (see [Cold backup](#cold-backup)): a plain,
faithful copy of `Photos/YYYY/MM/`. If that's unavailable, rebuild from Google
Takeout — the Main Account holds everything the Pixel XL has backed up, and the
Mirror Account holds the archive that gotohp uploaded — noting that a Google
library is a managed copy, not a file archive. Anything still on the phone or
in Google Photos on the Pixel XL is also a source.

Gmail and Contacts aren't in restic at all; their only second copy is the VM's
nightly mirror into the Mirror Account (see
[Offsite copy on the Oracle VM](#offsite-copy-on-the-oracle-vm)).

Test a restore into a scratch directory every few months, including
`credential.secret` and one database.

## Monitoring and alerts

Every alert goes through `homelab-notify`, which writes to the journal, sends to ntfy,
and for urgent, high and default alerts also sends email. Priorities map to the phone's
notification levels.

| Alert | Priority | Source |
|---|---|---|
| Backup failed, or no success in 26 hours | urgent | `homelab-health`, via `backup-succeeded` |
| SMART health check failed | urgent | `homelab-health`'s own check |
| systemd unit failed | urgent | `homelab-health` (`systemctl --failed`) |
| Service not responding for 3 hours | urgent | `homelab-health` probes |
| Router firewall table not loaded | urgent | `router-backup`'s nightly check |
| Boot failed greenboot checks | urgent | `/etc/greenboot/red.d`, reported on the next boot |
| SMART warning, or a failure `smartd` noticed | high | `smartd`, which always sends at high |
| Filesystem over 80% | high | `homelab-health` |
| Data disk not mounted | high | `homelab-health` |
| Certificate expires within 14 days, or can't be read | high | `homelab-health` |
| Photos in `Scratch/Photos/Inbox/` over a week old | high | `homelab-health` |
| GitHub export hasn't succeeded in 26 hours | high | `homelab-health` |
| Booted image changed (an upgrade) | default | `homelab-boot-report` |
| Upgrade did not apply after a reboot | urgent | `homelab-upgrade-verify` |
| Upgrade applied | default | `homelab-upgrade-verify` |
| Weekly status summary, subject "Weekly Report (dd-mmm)", Thursday 19:00 | default | `homelab-digest` |

An alert repeats once a day until its problem clears. The health checks run hourly,
so a failed unit alerts within an hour. A service probe must fail three hourly
runs in a row before its alert, since one failed probe may be a blip.

**Set up on the server:**

1. Set the ntfy topic, keeping it out of the repo:

   ```bash
   echo 'your-topic-name' | sudo tee /var/lib/homelab/alerting/ntfy-topic
   ```

2. Create a check at healthchecks.io with a 60-minute period and a 30-minute grace
   period. Store its ping URL outside the repo:

   ```bash
   echo 'https://hc-ping.com/your-uuid' | sudo tee /var/lib/homelab/alerting/healthchecks-url
   ```

3. Test it: `sudo systemctl start homelab-health.service`, then check the journal
   with `journalctl -t homelab-notify`.

**Email alerts (Gmail):** urgent, high and default alerts are also emailed, through
Gmail's SMTP server. Gmail needs an app password, which requires 2-Step Verification on the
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
`/usr/share/homelab/health/probes`. The file also carries the internet canary
(`internet https://example.com`), which alerts urgent after three hours without
outbound connectivity: failing together with the local services, the server has lost
its network; failing alone, the loss is upstream of the server.

The status summary is in `/var/lib/homelab-health/status.txt`, organised into sections —
Storage, Services, Backups, Photos, Alerts — with one emoji-tagged line per check: ✅
healthy, ⚠️ degraded but below the alert threshold, ❌ a problem, ℹ️ informational, 🔄
happening right now. The Photos section carries the photo upload's last-run outcome, not
just in-run progress. `homelab-digest` emails this snapshot every Thursday with the subject
`Weekly Report (<dd-mmm>)`, where the date is the snapshot's. Monitoring is never a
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
The ntfy topic is set during [Monitoring and alerts](#monitoring-and-alerts) setup.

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

The mount and the directories it creates are described in
[Data disk](#data-disk-varsrvdata). If the disk is missing, the server still boots,
and services that depend on the data stay down. Check with:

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
`docker.io/library/alpine` isn't in the policy — and a rejected pull stores nothing,
so there is no test image to remove. If the first pull fails, don't
go on: the policy or the key is wrong, so fix it before upgrading. See
[Image builds and signing](#image-builds-and-signing).

### 6. Finish the one-time setup

These steps need the server running, so they come after the install. Each one
links to its own section. The image's jobs skip cleanly until their setup is
done, so an unconfigured server doesn't fail everything at once — but the
router backup alerts every night until step 5 is done.

1. **[Drive health](#drive-health):** a long self-test on each drive, before
   you store data on it.
2. **[Network shares](#network-shares):** the Samba passwords for `shiva` and
   `foldersync`, and start Samba.
3. **[Drive sync](#drive-sync):** the rclone `personal` remote, its encrypted
   credential, and the first resync.
4. **[Setting up restic](#setting-up-restic):** the rclone `homelab` remote,
   the repository password, and `restic init`.
5. **[Router key](#router-key):** the server's key on both routers, and root's
   SSH config. Until it's done, the nightly router backup fails.
6. **[Monitoring and alerts](#monitoring-and-alerts):** the ntfy topic, the
   healthchecks.io URL, and the Gmail app password for email alerts.
7. **[Caddy](#caddy):** the Cloudflare token, the allow-list, and the DNS
   records.
8. **[Photos](#photos):** `photos-index` before the first ingest, and the
   FolderSync profiles on the phone and the Pixel XL.
9. **[GitHub project export](#github-project-export):** the fine-grained
   token, and the timer.
10. **[Google Photos upload (gotohp)](#google-photos-upload-gotohp):** the
    gotohp credentials.
11. **[Beszel](#beszel):** the hub account, the server agent's key and token,
    and the routers' agents.
12. **[Dynamic DNS](#dynamic-dns):** on the router — the Cloudflare token and
    the updater.

## SSH access

Authorized keys live in the repo at
`rootfs/usr/share/homelab/ssh/authorized_keys/<user>`, one public key per line.
The server reads that file directly, so a key only works once its change is in
an image the server has booted into. The `sshd` policy is in
`rootfs/etc/ssh/sshd_config.d/10-homelab.conf`: keys only, no root login, and
only the `shiva` and `agent` accounts may log in (see
[Automation account](#automation-account)).

Test every change from a second terminal before closing the one you're in: a
mistake in the keys file can lock you out. Keep the Fedora live USB for recovery.

### Managing keys

**Add a device.**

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

**Remove a device.** Delete its line in a PR, then merge, upgrade and reboot, as
above. Its key stops working after the reboot. Do this when you replace a device,
sell it, or lose it.

**Revoke a compromised key.** Don't wait for the normal cycle. Remove the key
from the repo and merge the change right away. Then revoke it on the server
without waiting for an upgrade:

```bash
sudo bootc usr-overlay      # makes /usr writable until the next reboot; check `bootc usr-overlay --help`
sudo vi /usr/share/homelab/ssh/authorized_keys/shiva   # delete the compromised line
sudo systemctl restart sshd
```

The overlay doesn't survive a reboot. Upgrade and reboot as soon as the repo
change is built, so the server matches the repo again.

**Check the configuration.**

```bash
sudo sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|authorizedkeysfile|allowusers) '
```

Expected: `passwordauthentication no`, `kbdinteractiveauthentication no`,
`permitrootlogin no`, `authorizedkeysfile /usr/share/homelab/ssh/authorized_keys/%u`,
and `allowusers shiva agent`.

### Router key

The server logs in to the two OpenWrt devices with its own key, `homelab-router`. It's
used for backups and manual access, and nothing else.

- **Where it lives.** The private key is `/var/lib/homelab/secrets/router_ed25519`,
  owned by root with mode `600`. It has no passphrase, since it's a service key, like the
  automation key. Like the other secrets, it's covered by the restic backup.
- **Where it's accepted.** The public key is on the router (`<router-address>`) and the access
  point (`<ap-address>`), in `/etc/dropbear/authorized_keys`. Both devices run OpenWrt, so
  the key is added through **System → Administration → SSH-Keys** in LuCI, or as a plain
  line in that file. Don't add a `from=` option: dropbear rejects it, and the line is then
  ignored. Password logins should be off on both devices.
- **Set up, once.** Root needs an SSH config alias per device and the key the
  devices accept. Put the private key in `/var/lib/homelab/secrets/router_ed25519`,
  link it into `/root/.ssh/`, and give `/root/.ssh/config` an alias for each device
  (`router`, `wifi`) naming its address, user and `IdentityFile`, with `BatchMode yes`
  and `StrictHostKeyChecking accept-new` for the first connection. Until that's done,
  the nightly router backup fails — that's the alert telling you the setup is missing.
  The aliases are also the manual way in: `sudo ssh router` or `sudo ssh wifi` (the
  `sudo`, because the key is root-owned).
- **Test it.**
  ```bash
  sudo ssh -i /var/lib/homelab/secrets/router_ed25519 -o IdentitiesOnly=yes -o PasswordAuthentication=no root@<router-address> true && echo "server key login ok"
  ```
- **Revoke it.** Delete its line from `/etc/dropbear/authorized_keys` on both devices,
  and delete the private key from the server. If the key may be compromised, do this
  first, before anything else.

### Automation account

The `agent` account is for read-only checks, so an automation tool can inspect the
server without your admin login. It isn't in `wheel`, has no password, and logs in
with its own key only. The key's entry in `authorized_keys` is restricted: no port
forwarding and no terminal.

Its sudo rights are listed in `rootfs/etc/sudoers.d/agent`. They cover service status,
journal reads, `bootc status`, and SMART reads. They don't allow service restarts,
SMART tests, or package or config changes. Service status and journal reads go through
`/usr/libexec/homelab/agent-status` and `/usr/libexec/homelab/agent-journal` (accepting
only `<unit>` or `-u <unit>` / `-b`, with `--no-pager`), because sudo
can't limit a command's extra options on its own. The SMART rules name the device patterns
exactly, so a trailing option like `-t short` doesn't match. If a check needs another
device or command form, add it to the sudoers file by name, not with a trailing `*`.

To revoke it, remove its line from `rootfs/usr/share/homelab/ssh/authorized_keys/agent`
and from `AllowUsers` in the SSH config, then upgrade the server.

## Maintenance

### Scheduled tasks

Everything that runs on a timer, in server time (Korea, UTC+9). Nothing else runs on a
schedule — `homelab-drive-watch.service` runs continuously instead, and starts the sync
when `Documents/` goes quiet. Times are chosen so that the heavy jobs don't overlap, and the weekly reboot
has nothing else running around it.

| Time | Task | Notes |
|---|---|---|
| Every minute | `homelab-drive-changes.timer`: Drive change watch | Ships disabled; enabled by the Drive setup. Triggers `homelab-drive-sync`, whose hourly backstop `homelab-drive-sync.timer` ships disabled with it |
| Every hour after boot | `homelab-health.timer`: health checks | First run 5 minutes after each boot |
| Hourly | `homelab-photos-ingest.timer`: file dated photos from the inbox | Enabled; harmless until the photo workflow is in use |
| Daily, about 00:30 | `logrotate` | System default |
| Daily | `podman-auto-update.timer`: container image auto-update | Global for every user manager; this is how new Caddy, Vaultwarden and Beszel images reach the server |
| Daily 01:30 | `homelab-vaultwarden-dump.timer`: database dump | Consistent copy for restic |
| Daily 01:45 | `homelab-router-backup.timer`: router and access point snapshots | Saves each device's `sysupgrade -b` archive; restic waits for it, so the snapshots are included that night; alerts if a device's firewall table is not loaded (see [Backups](#backups)) |
| Daily 02:00 | `homelab-restic-backup.timer`: restic backup to Google Drive | Capped at 90 minutes, so it ends by 03:30 |
| Daily 03:40 | `github-export.timer`: GitHub repo export | Runs once the timer is enabled (see [GitHub project export](#github-project-export)) |
| Tuesday 05:00 | `homelab-gotohp-update.timer`: gotohp-cli update check | Weekly. Installs a newer release if there is one, before the upload (see [Google Photos upload](#google-photos-upload-gotohp)) |
| Tuesday 05:30 | `homelab-gotohp-upload.timer`: photo archive upload to Google Photos | Weekly. Skips until the credentials are added; no run-time limit, a stalled run is caught by the health check (see [Google Photos upload](#google-photos-upload-gotohp)) |
| Sunday 05:00 | `homelab-restic-check.timer`: restic check | Weekly |
| Monday, about 01:00 | `fstrim` | Weekly, for the SSDs |
| Thursday 04:00 (up to 10 minutes late) | `bootc-fetch-apply-updates.timer`: weekly upgrade | Reboots about 04:10 |
| Thursday 19:00 | `homelab-digest.timer`: weekly status summary | Emails the latest health snapshot under "Weekly Report (dd-mmm)"; includes the upgrade result |

**Why this order.** CI rebuilds the image on Wednesday at 17:00 UTC, which is Thursday 02:00
KST, so the upgrade at 04:00 picks up the newest build. The dump and the router snapshots run first, so
restic at 02:00 backs up complete copies. Restic is capped to finish before 03:30, which leaves
the 04:00 upgrade clear. The hourly health check can overlap with the reboot.
It's quick, and an overlap doesn't matter.

**Changing a time.** Edit the relevant `.timer` file in `rootfs/etc/systemd/system/`,
and keep this table in step with it. The weekly upgrade's timer is a full unit at
`rootfs/etc/systemd/system/bootc-fetch-apply-updates.timer`, which replaces the stock one.

Check what's scheduled and when it last ran:

```bash
systemctl list-timers --all
```

### Upgrades

```bash
homelab-upgrade              # upgrade to the current :stable, verify it, then reboot
bootc status                 # current, staged and rollback deployments
sudo bootc upgrade --check   # is a newer image available?
sudo bootc rollback          # go back to the previous image, then reboot
sudo bootc switch ghcr.io/shivaism/homelab-os:sha-<GOOD_COMMIT>   # pin a known-good build
```

`homelab-upgrade` is the normal way to upgrade. It's on the default PATH through
`/usr/bin/homelab-upgrade`, a symlink made at image build time (`/usr` is read-only on
the running system, so it can't be created on the server). It runs as root. The raw
`bootc upgrade` still works, but it doesn't check what it queued, so use the helper
unless you need to.

The helper does four things, and prints each step as it goes:

1. **Finds the target.** It reads the amd64 digest that `:stable` points to in the
   registry, and prints the digest the server is running now.
2. **Runs `bootc upgrade`,** showing its output as it runs.
3. **Checks the queued image.** It compares the digest `bootc` queued with the target.
   If they differ, it stops and doesn't reboot.
4. **Finalises and reboots.** It finalises the staged image while the system is
   running, and makes the new deployment the default if needed. It records the expected
   digest for the boot-time check. Then it counts down from 10 seconds: **Enter**
   reboots straight away, **Ctrl-C** cancels. Cancelling leaves the upgrade queued, so
   it applies at the next boot.

**Why it finalises early.** At shutdown, OSTree can't remount `/boot` read-write, so
the staged image used to be dropped and the server rebooted into the old one.
Finalising while the system is running avoids that. The `/boot` automount is also
masked (see below).

**Why the digests look different.** The registry's `:stable` tag points to an index
listing one image per platform: `cosign` and the registry report the index digest,
`bootc` the amd64 image inside it. The helper compares the amd64 digest, so the two
numbers match even though they differ.

**If it says MISMATCH,** don't reboot. Run `sudo bootc status` and check the staged
deployment, then run the helper again, since `:stable` may have moved on.

After a reboot, `sudo bootc status | grep imageDigest | head -1` shows the running
digest; the boot-time check also emails the result.

#### Automatic upgrades

The server upgrades itself weekly, with up to 10 minutes of random delay (see
[Scheduled tasks](#scheduled-tasks) for the time). CI rebuilds the image two hours
before the upgrade, so the upgrade picks up the newest build. If the server is off at
the scheduled time, it runs at the next boot.

The timer is `bootc-fetch-apply-updates.timer`, scheduled inline in
`rootfs/etc/systemd/system/bootc-fetch-apply-updates.timer`
(`OnCalendar=Wed *-*-* 19:00:00 UTC`, `RandomizedDelaySec=10m`). That file is a full
replacement for the distribution's unit, so its default intervals don't apply. Don't
add a drop-in for the schedule: a drop-in *appends*, so a second `OnCalendar=` would
schedule the upgrade twice.

The service runs `homelab-upgrade --unattended`: the same four steps, without the
countdown; if the finalise fails, the run ends without rebooting. If the server is
already on the target digest, nothing reboots — the usual case. If a boot fails, greenboot rolls back to the previous image.

**The `/boot` automount.** systemd generates an automount for the ESP, and it sits in
front of OSTree's `/boot` bind mount. When that automount idles out it's torn down,
and OSTree's remount of `/boot` fails. The image masks it with `boot.automount`
pointing to `/dev/null`, so `/boot` stays a plain mount — a workaround for the
upstream [tracker issue](https://github.com/cgwalters-forge/tracker/issues/86).
Check it after an upgrade: `systemctl status boot.automount` (should say masked) and
`findmnt /boot` (should show ext4, not autofs). Greenboot makes `/boot` read-write
for its own checks and sets it back afterwards; that's expected.

**Notifications.** After the reboot, the boot-time check (`homelab-upgrade-verify`)
emails either `Upgrade applied` or an urgent `Upgrade did not apply`, which gives the
expected and booted digests. The boot report also emails `Homelab image changed` when
the digest changes. A failed run shows up as a failed unit in the next hourly health
check. The weekly status summary includes the outcome.

Check the timer and the previous run:

```bash
systemctl list-timers bootc-fetch-apply-updates.timer
journalctl -u bootc-fetch-apply-updates.service -b -1   # the previous run
```

**Rollback.** After each boot, greenboot runs the required checks in
`rootfs/etc/greenboot/check/required.d/`: `sshd`, `cockpit.socket` and `chronyd`, and
`photos-review` when the data disk is mounted, each with 60 seconds to start. If the
checks keep failing, greenboot rolls back to the previous image. Check the outcome
with `journalctl -u greenboot-healthcheck.service -b` and `bootc status`.

**Pausing.** `sudo systemctl disable --now bootc-fetch-apply-updates.timer` stops
automatic upgrades; re-enable it with `sudo systemctl enable --now
bootc-fetch-apply-updates.timer`. To upgrade now, run `homelab-upgrade`.

**Before you rely on it,** run one manual upgrade and one `bootc rollback` on the
server, so you've seen both work.

### Image builds and signing

Nothing updates automatically except the weekly rebuild. The image tracks
`fedora-bootc:latest` in the `FROM` line, so each weekly build picks up Fedora package
fixes, and a new Fedora release when
one is published, without a commit. The server has no test copy, so a new release is
the riskiest kind of change, and this policy accepts that risk; to pin a release
again, change the `FROM` line to the release number, such as `fedora-bootc:46`.

CI publishes only when the image contents changed. It fingerprints the image (every
file and symlink on the root filesystem, plus the installed packages) and compares
the result with the `org.homelab.image-fingerprint` label on the published `:stable`,
read with `skopeo` (metadata only). If they match, nothing is pushed, so the server
sees no new image and doesn't reboot. The job summary shows the decision and the
fingerprint. The check fails open: if the published image can't be read or has no
label, CI publishes. **Force a publish** from the Actions
tab by running the workflow manually with `force` set to true.

`scripts/image-fingerprint.sh` defines what's covered, and lists the excluded paths
at the top — runtime and build noise such as files Docker injects, dnf history and
account-creation dates. Each build uploads the per-file list as the
`fingerprint-files-<sha>` artifact; if the fingerprint changes without a real change,
download two lists, diff them, and add the varying file to the exclusions.

Each publish is gated:

1. **The smoke test** runs against the built image before anything is published: the
   tools exist, `sshd` accepts its config, the units, the caddy quadlet and the
   service users are valid, the photo scripts parse and their shared data files
   round-trip, and the signature policy names the image being published. A failing
   check fails the build. The job summary shows the results, and the **package
   changes** since the last main build, so a major version jump is visible.
2. **Greenboot** rolls the server back if the services it requires don't start after
   an upgrade (see [Upgrades](#upgrades)).

**What the smoke test doesn't cover.** It doesn't boot the image, so a service that
fails only at start-up isn't caught. Greenboot covers the services it requires, and
the rollback covers the rest.

**When Fedora releases a new version,** nothing needs changing in the repo. Watch
the next weekly build's job summary for major version jumps; the server takes the
new image in its next weekly upgrade. To apply a change sooner, run `homelab-upgrade`.

**Publish notifications.** To get a phone notification for each publish, install the
ntfy app, subscribe to a topic with a long, random name, and add that name as the
`NTFY_TOPIC` repository secret. Keep the topic private: anyone who knows it can read
the notifications.

**Documentation changes don't build.** Pushes and pull requests that only change
Markdown files skip CI, since they can't change the image.

The GitHub Actions are pinned to commit SHAs, with the version in a comment. To
update one, find the commit for the new tag, then change both the SHA and the
comment:

```bash
gh api repos/actions/checkout/commits/v7 --jq .sha
```

**Signing.** CI signs both published images with a key pair that lives outside the repo: the
private key is a GitHub secret (`COSIGN_PRIVATE_KEY`, with `COSIGN_PASSWORD`), the
public key is in the image at `rootfs/etc/containers/homelab-image-signing.pub`, and
the server uses it to check signatures. Each signature is made over the image's
digest, not its tag, so it can't be moved to a different image.

The signature policy, `rootfs/etc/containers/policy.json`, rejects any image that
isn't listed. It accepts `homelab-os` and `caddy-cloudflare` only when they're signed
with this key, and the Vaultwarden (`docker.io/vaultwarden/server`) and Beszel hub
(`docker.io/henrygd/beszel`) images without a signature, since they aren't built
here. Podman and `bootc` read the policy on every
pull, so the server needs no setup beyond installing the image.

Verify an image from the repo folder, with `cosign` installed:

```bash
cosign verify --key rootfs/etc/containers/homelab-image-signing.pub ghcr.io/shivaism/homelab-os:stable
cosign verify --key rootfs/etc/containers/homelab-image-signing.pub ghcr.io/shivaism/caddy-cloudflare:latest
```

A signed image prints its signature details and exits with status 0. Anything else
means the image wasn't signed with this key, and it shouldn't be installed or run.
On the server, [Fresh installation](#fresh-installation) step 5 checks that the
policy works.

Nothing needs doing for normal updates: CI signs each publish, and a failed signing
step fails the publish, so an unsigned image never reaches the server. If an upgrade
fails, check the signing step in that build's CI log.

**If the policy blocks an upgrade,** the server stays on its current image, so
nothing breaks. Roll back with `bootc rollback`, or fix the policy and upgrade again.

Less common changes:

- **Adding an image to the policy.** Add an entry to `policy.json`. Vaultwarden and
  the Beszel hub are already there with `insecureAcceptAnything`, because their
  official images aren't built here; use that only for images you've checked
  yourself, and the same key for your own. Until an image is listed, the server
  rejects it.
- **Renaming or moving an image.** The key still works, but the policy names the
  image path, so update the scope in `policy.json` and every image reference in the
  quadlets and the README in the same change.
- **Restoring the key.** If the `COSIGN_PRIVATE_KEY` secret is deleted or
  overwritten, re-add it from your password manager with `gh secret set`. The secret
  can't be read back, so that copy is the only backup.
- **Rotating the key.** If the key or its password may have leaked, generate a new
  pair with `cosign generate-key-pair`, update both secrets and
  `homelab-image-signing.pub`, and push to `main` so both images are re-signed. A
  server keeps trusting the old key until it upgrades to an image with the new public
  key, so rotate in one go.
- **Updating cosign.** When Dependabot opens a PR for `sigstore/cosign-installer`,
  check the signing step in the next build's log before you rely on that build; a
  major cosign release may change the key format.

## Network, DNS and routing

How the home network, the DNS names and the server's routing fit together. This section uses
placeholders for every address. The real values live in the private file
`~/Projects/network-topology/network-values.md`, which isn't in any repo. Substitute them when
you run a command, and never copy them into this repo.

| Placeholder | Meaning |
|---|---|
| `<router-address>` | The router's address on the homelab VLAN |
| `<server-address>` | The homelab server's address on the homelab VLAN |
| `<ap-address>` | The Wi-Fi access point's management address |
| `<home-wan-address>` | The home connection's public address, kept current by the router's DDNS |
| `<oracle-address>` | The Oracle VM's reserved public address |

### Topology

- The router runs OpenWrt. It routes between the VLANs, runs DHCP and DNS for each one, and
  forwards only what the firewall rules allow.
- VLANs: main client, homelab (the server), IoT, guest, and the access point's management
  network. The VLAN IDs and subnets are in the private values file.
- Remote access is WireGuard, terminated on the Oracle VM, not on the router. The router's peer
  for the VM has `route_allowed_ips` set, so the router creates the route back to the client subnet.
  Without it, replies to clients are lost. Clients connect to
  the VM, which forwards their traffic over a WireGuard tunnel to the router. The router's `vpn`
  interface is that tunnel. Clients keep their own source address, so the server's allow-list
  sees the client subnet `<vpn-client-subnet>`. The router accepts only DNS, web (the router's own
  interface and the server's HTTPS), Samba for any VPN client, and SSH to the server for the
  laptop, and the VM forwards only that. Full-tunnel clients reach the
  internet through the VM, which NATs them out its public interface. The network-values file has the addresses.
  Adding or removing a VPN client is done on the VM; the steps are in the
  [oracle-vps](https://github.com/shivaism/oracle-vps) README.
- The Wi-Fi access point sits on a trunk port that doesn't carry the homelab VLAN. The server
  reaches the access point by its management address, through the router. The route is the
  router's, so DNS doesn't affect it.
- The Oracle VM is outside the home network. It has a reserved public address and serves the
  public names that point to it.

### DNS: who answers what

| Name | Answered by | Result |
|---|---|---|
| `*.shiva.co` | The router, for every client | The server (`<server-address>`) |
| `gateway.shiva.co` | The router, forwarded upstream | `<home-wan-address>`, kept current by DDNS |
| `vpn.shiva.co` | Cloudflare: CNAME to `oracle.shiva.co`, which is an A record for the Oracle VM. The router forwards it upstream | `<oracle-address>` |
| Any other public name | Cloudflare, through the router's upstream | Whatever the Cloudflare zone says |

Internal names get no public records. Cloudflare has no `*.shiva.co` wildcard, so a name
without a record returns no answer from outside. Public names here are records in Cloudflare,
not wildcards on the server.

The router's `dnsmasq` rules, in order of precedence:

1. `address='/shiva.co/<server-address>'` answers every `shiva.co` name with the server.
2. `server='/vpn.shiva.co/...'` and `server='/gateway.shiva.co/...'` forward those names
   upstream. Verified on the router: these answers beat the `shiva.co` rule, so the public names
   resolve correctly.

The rule that matters most: a public name must have a `server=` line on the router, or it
resolves to the server. A new public name needs two things: a record in Cloudflare and a
`server=` line on the router.

### Dynamic DNS

The home connection has a dynamic public IP. The OpenWrt gateway router runs a
DDNS updater that keeps the Cloudflare DNS records pointing at the current
address. The server doesn't run the updater, so nothing on it changes when the
IP does.

The updater uses the `ddns-scripts` package with its Cloudflare provider. It
keeps one record current, `gateway`, which holds the home connection's public
address. There is no `*.<zone>` wildcard in Cloudflare: every other public name
is its own record there. `vpn.<zone>` is a CNAME to `oracle.<zone>`, the Oracle VM
where the VPN terminates, so it doesn't follow the home address. Anything else
points where its own record says.

| Record | Type | Points to |
|---|---|---|
| `gateway.<zone>` | A | The current public address, updated by the router |
| `vpn.<zone>` | CNAME | `oracle.<zone>` |
| Any other public name | — | Whatever its own Cloudflare record says |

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
  quickly. The names that are CNAMEs to it, such as `vpn`, follow whatever the
  `gateway` record says. A short TTL means clients re-check often, which is fine for a
  low-traffic homelab.
- **During an IP change,** everything that depends on the home address fails until
  the updater notices the change and the new record propagates — including the VPN,
  whose tunnel to the router runs over the home connection. Expect a short outage
  each time the IP changes.
- **If the updater can't reach Cloudflare,** the records keep the old address.
  Check `logread -e ddns` first when public access or the VPN stops working.
- **Caddy needs no changes** when the IP changes. Its allow-list matches the
  client's address, not the server's public one.

### Checks

From a home device, after a DHCP renewal or a DNS cache flush:

```bash
dig +short vault.shiva.co
dig +short vpn.shiva.co
```

Expected: the server's address, then the Oracle VM's address.

On the router (OpenWrt has `nslookup`, not `dig`):

```bash
nslookup vpn.shiva.co 127.0.0.1
nslookup vault.shiva.co 127.0.0.1
```

Checking a site through its proxy:

```bash
curl -skI --resolve vault.shiva.co:443:<server-address> https://vault.shiva.co | head -1
```

After Caddy is set up, the proxied sites should answer with a trusted certificate from
the home network or the VPN, and not resolve from anywhere else:

```bash
curl -sI https://vault.shiva.co | head -n 1
curl -sI https://photos.shiva.co | head -n 1
```

### Break-glass access to Cockpit

If Caddy is down, reach Cockpit through an SSH tunnel to the server:

```bash
ssh -L 9090:127.0.0.1:9090 homelab
```

Then open `https://localhost:9090`. The `localhost` origin is listed in `cockpit.conf` for this.

### Runbooks

**Add an internal service.** Add a site block to the Caddyfile, with a `shiva.co` name, the
`public_tls` and `home_networks` imports, and a loopback upstream. Nothing changes on the
router: the `shiva.co` rule already covers it.

**Add a public service.** Add the record in Cloudflare, pointing to the Oracle VM or the
gateway. On the router, add a `server=/<name>/127.0.0.1#5453` line, then restart dnsmasq. Check
the answer with `nslookup` on the router.

**Remove a public name.** Delete its record in Cloudflare, then check that the name no longer
answers there. On the router, remove its `server=` line if it has one. Then add an empty
`address` line for it, `uci add_list dhcp.@dnsmasq[0].address='/<name>/'`, which makes it
return NXDOMAIN. Without that line, the `shiva.co` override would send the name to the server.
Restart dnsmasq and check with `nslookup` on the router.

**Change the server's address.** Update the router's `address` lines, then the Caddy
environment file where the router and AP addresses are set. Update the private values file too.

**Change the access point's address.** Update `AP_ADDRESS` in `caddy.env`, then restart Caddy.

### Known limits

- Clients that cached an old answer keep it until their cache expires.
- VPN clients get the router as their DNS server, and the router's firewall allows DNS from the
  VPN zone. Check that each client profile sets it.

## Services

The names below resolve as described in [Network, DNS and routing](#network-dns-and-routing).

### Beszel

Beszel shows host metrics for the server and both routers: CPU, memory, disks, temperatures,
network, SMART, systemd services, and history. It runs next to `homelab-health`, which stays the
source of the alerts the image raises. Beszel's own alerts go to the channels you set in its UI.

**What runs where.** The hub is a rootless container, `beszel` (UID 903), listening on
127.0.0.1:8090, and Caddy serves it at `dashboard.shiva.co` to the home networks. The server's agent is
`beszel-agent.service`, a system service, so it can read SMART and systemd state. The routers run the
same agent binary, installed by hand. The hub and the server's agent track the latest release: the hub
updates through Podman's daily auto-update, and the server's agent updates with the weekly image build.
The routers' agents don't update by themselves, so check them after a hub update.

**Setup, once.**

1. The hub starts at boot. From the home network, open `https://dashboard.shiva.co` and create the admin
   account straight away, before anything else can reach the page. The first account on a new hub
   is the one that sets it up.
2. In the hub, add the server as a system with **Add System**. The Create System dialog shows the
   public key (`KEY`) and the token (`TOKEN`) for that system. Copy both: the token is used once, in
   step 3, and it's a secret, so don't paste it into chat or commit it. Don't run the install command the
   dialog shows: the server already has the agent, so only these two values are needed.
3. On the server, store the public key in the host config, then encrypt the token onto the server and
   delete the plaintext:

   ```bash
   echo 'KEY="<public key from the hub>"' | sudo tee /var/lib/homelab/config/beszel-agent.env
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host \
     --name=beszel_token - /var/lib/homelab/secrets/beszel_token.cred && unset TOKEN
   sudo systemctl start beszel-agent.service
   ```

   The agent skips, cleanly, until the token exists. After it starts, the server shows as online in the hub.
4. On each router, install the agent. Check the architecture first (`uname -m`, which is `aarch64` on
   both routers). Fetch the latest release, and check the archive against that release's checksum file
   before installing it:

   ```bash
   cd /tmp
   tag="$(wget -qO- https://api.github.com/repos/henrygd/beszel/releases/latest | jsonfilter -e '@.tag_name')"
   base="https://github.com/henrygd/beszel/releases/download/${tag}"
   wget -qO sums.txt "${base}/beszel_${tag#v}_checksums.txt"
   wget -qO agent.tar.gz "${base}/beszel-agent_linux_arm64.tar.gz"
   grep 'beszel-agent_linux_arm64.tar.gz$' sums.txt | sed 's#beszel-agent_linux_arm64.tar.gz$#agent.tar.gz#' | sha256sum -c -
   tar -xzf agent.tar.gz beszel-agent
   mv beszel-agent /usr/bin/beszel-agent
   ```

   If the router's `wget` can't fetch HTTPS, install `ca-bundle` with `apk add ca-bundle`. The routers run
   OpenWrt 25.12, which uses `apk`, not `opkg`.

   Add the router as its own system in the hub, since each system has its own key and token. Then write
   `/etc/beszel-agent.env` with `KEY`, `TOKEN` and `HUB_URL="https://dashboard.shiva.co"`, and
   `FILESYSTEM="ubiblock0_2"`. The last one names the device the agent reports disk I/O for. Without it,
   the agent logs a warning and picks a device itself. On OpenWrt, `ubiblock0_2` is the read-only system
   image, because the agent can't see the writable `/overlay` volume. Make the file readable by root only
   (`chmod 0600`). Add a procd init script at `/etc/init.d/beszel-agent`:

   ```sh
   #!/bin/sh /etc/rc.common
   START=99
   USE_PROCD=1

   start_service() {
   	. /etc/beszel-agent.env
   	procd_open_instance
   	procd_set_param command /usr/bin/beszel-agent
   	procd_set_param env KEY="$KEY" TOKEN="$TOKEN" HUB_URL="$HUB_URL" LISTEN=127.0.0.1:45876 FILESYSTEM="$FILESYSTEM"
   	procd_set_param respawn
   	procd_set_param stdout 1
   	procd_set_param stderr 1
   	procd_close_instance
   }
   ```

   Make the init script executable with `chmod 0755 /etc/init.d/beszel-agent`.

   **Keep it through sysupgrades.** A sysupgrade, whether attended sysupgrade or owut, rebuilds the
   system from the new release and keeps only the files listed in `/etc/sysupgrade.conf`. Add these
   lines to that file:

   ```
   /usr/bin/beszel-agent
   /etc/beszel-agent.env
   /etc/init.d/beszel-agent
   /etc/crontabs/root
   ```

   **Start it at boot.** Don't rely on the init script's enable links, since they may not survive a
   sysupgrade. Add this line to `/etc/rc.local`, above the final `exit 0` if there is one. `/etc/rc.local`
   is kept by sysupgrade, and the line is safe to run on every boot:

   ```sh
   [ -x /usr/bin/beszel-agent ] && /etc/init.d/beszel-agent enable && /etc/init.d/beszel-agent start
   ```

   Then start it now with `/etc/init.d/beszel-agent start`.

   **Keep it updated.** Add this weekly cron job to `/etc/crontabs/root`, then restart cron with
   `/etc/init.d/cron restart`. It runs the agent's own `update` command, which the agent's docs list,
   and restarts the agent. If the update fails, the old binary keeps running.

   ```
   0 4 * * 0 /usr/bin/beszel-agent update && /etc/init.d/beszel-agent restart
   ```

   **Notice if it goes missing.** In the Beszel UI, turn on the "system down" alert for both routers.
   A router whose agent is lost during an upgrade then shows as offline there.
5. The routers reach the hub through Caddy, so their addresses must be on the allow-listed networks in
   `/var/lib/homelab/config/caddy-allowed.caddyfile`. From a router, `wget -qO- https://dashboard.shiva.co`
   should print the page, not a 403. The routers only make outgoing connections, so no port forwarding is needed.

**Upgrading.** The hub and the server's agent update themselves. The routers' agents update through
their weekly cron job. After a hub update, check that the routers' agents are online in the hub, and
run the install steps again on a router that isn't.

### Caddy

Caddy is the reverse proxy for the home services. It runs as a rootless container, as the
`caddy` user. Each service answers under one name, `<service>.shiva.co`. Caddy gets the certificates from
Let's Encrypt, through a DNS challenge on Cloudflare, so no device needs anything installed.
The names resolve to the server only on the home network and the VPN, through the router.

| Names | Access | Upstream |
|---|---|---|
| `vault.shiva.co` | VPN and home network only | Vaultwarden, `127.0.0.1:8000` |
| `home.shiva.co` | VPN and home network only | Homepage, `127.0.0.1:3001` |
| `photos.shiva.co` | VPN and home network only | Photo review, `127.0.0.1:8765` |
| `cockpit.shiva.co` | VPN and home network only | Cockpit, `127.0.0.1:9090` |
| `wifi.shiva.co` | VPN and home network only | Access point admin, `AP_ADDRESS` in `caddy.env` |
| `router.shiva.co` | VPN and home network only | Router admin, `ROUTER_ADDRESS` in `caddy.env` |
| `dashboard.shiva.co` | VPN and home network only | Beszel hub, `127.0.0.1:8090` |

Unknown names aren't served. Public names aren't served here either: they point to the
Oracle VM.

**Certificate transparency.** The certificate is a wildcard for `*.shiva.co`, so the public logs
show only that wildcard, not the individual service names. The sites still require the VPN or
home network.

**Setup, once.**

1. **Create the Cloudflare token credential.** In Cloudflare, make an API token scoped
   to *Zone → DNS → Edit* for the `shiva.co` zone. Keep it separate from the router's
   DDNS token, so each can be revoked alone (the router's is at
   [Dynamic DNS](#dynamic-dns)). Then encrypt it onto the server and delete the plaintext:

   ```bash
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host \
     --name=cloudflare_token - /var/lib/homelab/secrets/cloudflare_token.cred && unset TOKEN
   ```

2. **Set the allow-list.** Start the preparation service, which creates the allow-list if
   it's missing, then add your networks:

   ```bash
   sudo systemctl start homelab-caddy-config.service
   sudo vi /var/lib/homelab/config/caddy-allowed.caddyfile
   ```

   This step doesn't need the token, and neither does the container: without a token,
   Caddy still starts, and the allow-list fails closed to loopback only. The token is
   decrypted at every boot by `homelab-caddy-creds.service`, which skips until the
   credential above exists.

   Then set the router and access point addresses, which the Caddyfile reads:

   ```bash
   sudo vi /var/lib/homelab/config/caddy.env
   ```

   Add `ROUTER_ADDRESS=<router-address>` and `AP_ADDRESS=<ap-address>`, one per line. Without
   them, the router-admin and access point sites return 502. The rest of the setup doesn't
   depend on them. Restart Caddy after editing the file.

   Until you add your networks, only loopback can reach the sites. The file looks like this,
   with your own ranges in place of the placeholders:

   ```
   (home_networks) {
   	@home remote_ip <main-vlan>/24 <vpn-subnet>/24 <homelab-vlan>/24 <ap-mgmt-subnet>/24
   }
   ```

   List the main client VLAN, the VPN client subnet, the homelab VLAN and the access
   point's management network. Beszel's agents on the routers — and the server's own
   agent, whose hub address resolves to the server on the homelab VLAN — reach the
   hub through Caddy from those networks (see [Beszel](#beszel)). Your ranges live
   only in this host file, not in the repo.
3. **Point the names at the server.** The DNS rules are in
   [DNS: who answers what](#dns-who-answers-what): the router answers the whole
   `shiva.co` domain with the server, and each public name needs its own `server=`
   line on the router, or it gets the server's address too.

   ```bash
   uci add_list dhcp.@dnsmasq[0].server='/vpn.shiva.co/127.0.0.1#5453'
   uci add_list dhcp.@dnsmasq[0].server='/gateway.shiva.co/127.0.0.1#5453'
   uci commit dhcp && /etc/init.d/dnsmasq restart
   ```
   Check the `shiva.co` line with `uci show dhcp` before restarting; add it only if
   it's missing. Then check that the public names still resolve to public addresses:
   `dig +short vpn.shiva.co @<router-address>` should print the Oracle VM's address.
   If it prints the server's address, dnsmasq is giving the whole-domain answer
   precedence over the `server` lines, and the public names need their own `address`
   lines instead.
4. **No port forwarding is needed.** Internal names have no public records, so nothing on the
   internet reaches the server through the router. VPN clients reach it through the tunnel.

**Checking it.**

```bash
sudo systemctl --user -M caddy@ status caddy.service
```

The curl checks through the proxy are in [Checks](#checks), under
[Network, DNS and routing](#network-dns-and-routing).

The Caddy image includes the Cloudflare DNS plugin, and the decrypted token is mounted into
the container. Both are required: the Let's Encrypt DNS challenge for the `shiva.co`
certificates goes through Cloudflare, so removing either stops issuance and renewal.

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

**Backups.** The database is dumped nightly for restic; see [Backups](#backups).

### GitHub project export

Coding projects live on GitHub. The server keeps a readable copy of each one in
`/var/srv/data/Documents/Projects/<repo>/`, next to the documents, so they're
reachable in Drive. The export is one-way: each run overwrites only the files whose
contents changed, so edits
made in Drive are overwritten on the next export.

The `github-export.timer` runs `github-export` daily. For each
repo it clones shallowly, and copies the default branch's working tree in with rsync, changing only the files whose contents differ. The tree holds files only, with no `.git` directory, and each repo
carries a small `.export` file naming the repo and the commit it came from.

- **Which repos.** Every owned repo with a `group-*` topic is exported, except the
  `archive` group. A copy whose repo later leaves the listing — deleted, renamed, or
  excluded — stays in `Projects/` until you remove it by hand; the export only
  removes archived repos' copies, the legacy group layout, and files a repo has
  dropped (see Removals below). Repos held back by name are listed in
  `rootfs/usr/share/homelab/excludes/github-export`, which the laptop clone also
  reads, so server and laptop agree; a host can add more in
  `/var/lib/homelab/config/github-export-exclude`. Either file takes one repo per
  line, as `name` or `owner/name`.
- **Removals.** The export never deletes a file just because the folder doesn't
  have it in the repo. For each repo it keeps a list of the files it wrote, in
  `/var/lib/github-export/<repo>.files`, and removes a file only when it's on that
  list and the repo no longer has it. Any other file in the folder is kept, whatever
  its name. A repo's list starts on its first export after this change, so removals
  for it begin then. The removals count toward the Drive sync's delete guard, which
  the sync raises by exactly the count the export recorded; the export caps its own
  removals at 1,000 files per run.
- **What it costs.** Each repo records the `pushed_at` stamp from its last
  export, so an unchanged repo isn't cloned again. The stamps and the
  last-success time live in `/var/lib/github-export/`.
- **Ownership.** Files are owned by the `docs-sync` service user, which also runs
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
   ls /var/srv/data/Documents/Projects/*
   ```

## Known gaps

- **Scheduled rebuilds stop after 60 days without repo activity.** GitHub
  disables scheduled workflows on repos with no commits for 60 days. Re-enable
  the workflow from the Actions tab if that happens, or push a commit.
- **Most services aren't defined yet.** Caddy, Vaultwarden and Beszel are. Homepage
  still needs its quadlet, and its backup dump step.
- **The photo workflow isn't configured yet.** The Samba shares are in the image, but
  they need their passwords, and the router's zone forwarding has to stay in place. See
  [Network shares](#network-shares). The FolderSync profiles on the phone and on the Pixel XL
  still need setting up too.
- **The photo tools haven't run on the server.** They've been tested with stub
  tools on a Mac. On the server, check that ExifTool reads and writes dates, that
  `vipsthumbnail` makes HEIC thumbnails, which video codecs `ffmpegthumbnailer`
  can read, that video dates land where Google Photos expects, and that the
  systemd sandbox doesn't block anything. Test with one file of each type first.
- **The Drive change check hasn't run on the server yet.** Its decisions are tested
  with stubs, and the Changes API was checked against the account with a probe. On
  the server, check that an edit made in Drive or the phone app starts a sync within
  about a minute: `journalctl -u homelab-drive-changes.service` shows each check, and
  `journalctl -u homelab-drive-sync.service` shows the run it starts.
- **The photo archive has no offsite copy.** `Photos/` (about 779 GB) isn't in restic, by
  choice for now: the Drive account has less free space than the archive needs. The cold
  backup SSD holds a second copy at home (see [Cold backup](#cold-backup)), so a disk failure
  on the server no longer loses the archive — but a fire or theft would take both. See
  [Recovery](#recovery) for what to do after a loss, and revisit once there's an offsite copy.
