# homelab-os

Immutable operating system for my homelab server, built as a [bootc](https://containers.github.io/bootc/) image on [Fedora bootc](https://docs.fedoraproject.org/en-US/bootc/) and published to GitHub Container Registry (`ghcr.io/shivaism/homelab-os`).

| Tag | Meaning |
|---|---|
| `:stable` | Channel the server tracks |
| `:sha-<short>` | Per-commit build for pinning/rollback (commits that don't change the image aren't published) |
| `:sha-<short>-<date>` | Rebuild of an already-published commit with different bytes (e.g., newer Fedora packages from the weekly rebuild or a forced publish) |

## Contents

- [Overview and layout](#overview-and-layout)
- [Fresh installation](#fresh-installation)
- [Storage and sync](#storage-and-sync) (`Data disk`, `Homelab state`, `Network shares`, `Drive sync`, `GitHub project export`)
- [Backups and recovery](#backups-and-recovery) (`Backups`, `Offsite copy on the Oracle VM`, `Cold backup`, `Recovery`)
- [Photos](#photos) (`Review and ingest`, `Google Photos upload (gotohp)`)
- [Services](#services) (`Caddy`, `Vaultwarden`, `Beszel`, `Break-glass access to Cockpit`)
- [SSH access](#ssh-access) (`Managing keys`, `Router key`, `Automation account`)
- [Monitoring and maintenance](#monitoring-and-maintenance) (`Monitoring and alerts`, `Drive health`, `Scheduled tasks`, `Upgrades`, `Image builds and signing`)
- [Network, DNS and routing](#network-dns-and-routing) (`Topology`, `DNS`, `Dynamic DNS`, `Checks and runbooks`)
- [Known gaps](#known-gaps)

---

## Overview and layout

The image is **public**, so it contains no secrets, passwords, private keys, or real hostnames/IPs.

- **In the image:** packages, systemd units, rootless quadlets, `sshd` policy, authorized public keys, and service users (`rootfs/usr/lib/sysusers.d/homelab.conf`).
- **On the host only:** sudo/Samba passwords, encrypted `systemd-creds` secrets (`/var/lib/homelab/secrets/`), alerting config, network allow-lists, and data disk contents.

**Filesystem convention:** `/usr/libexec/homelab/` holds unit-run scripts, `/usr/bin/` holds interactive commands and third-party binaries, `/usr/lib/homelab/` holds shared Python modules, and `/usr/share/homelab/` holds static image data.

| Path | Purpose |
|---|---|
| `Containerfile` | Base OS (`fedora-bootc:latest`), packages, enabled units, third-party binaries |
| `rootfs/usr/lib/sysusers.d/homelab.conf` | All accounts (including `shiva`) created at boot — never add users with `useradd` in `Containerfile` (bootc preserves local `/etc/passwd`) |
| `rootfs/usr/lib/tmpfiles.d/` | Boot-time directories, including `/var/lib/homelab/` |
| `rootfs/etc/ssh/`, `rootfs/usr/share/homelab/ssh/authorized_keys/` | `sshd` policy and per-user public keys |
| `rootfs/etc/sudoers.d/agent`, `agent-status`, `agent-journal` | Read-only automation account rules and wrappers |
| `rootfs/etc/containers/` | Cosign signature policy, public key, and rootless quadlets (`caddy`, `vaultwarden`, `beszel`) |
| `rootfs/etc/greenboot/` | Boot health checks that roll back failed upgrades |
| `rootfs/etc/systemd/system/` | All units, timers, path triggers, `var-srv-data.mount`, and masked `boot.automount` |
| `rootfs/etc/samba/smb.conf` | SMB3 shares (`Documents`, `Photos`, `Scratch`) |
| `rootfs/usr/libexec/homelab/` | Unit scripts: `lib.sh`, `drive-*`, `restic-backup`, `vaultwarden-*`, `router-backup`, `github-export`, `photos-*`, `gotohp-*`, `homelab-*`, `caddy-prepare`, `creds-key-sync`, `subuids-sync`, `smart-*` |
| `rootfs/usr/bin/` | Interactive CLIs: `cold-backup`, `photos-ingest`, `photos-index`, symlink `homelab-upgrade` |
| `rootfs/usr/lib/homelab/photos_common.py` | Shared photo rules, EXIF batching, and JSONL helpers |
| `rootfs/usr/share/homelab/` | `caddy/Caddyfile`, `excludes/`, `health/`, `mail/msmtprc.example`, `photos-review/` UI |
| `.github/workflows/`, `scripts/` | CI build/lint/Caddy workflows, fingerprinting, smoke tests, and unit tests |

**Cockpit** listens on port 9090 with password auth + terminal as an intentional key-less fallback (kept private by the router firewall; keep `shiva`'s password strong).

---

## Fresh installation

Assumes an Intel J6412 with a 256 GB NVMe (OS target) and a 2 TB SATA SSD (data disk). Ensure all admin SSH public keys are merged into `rootfs/usr/share/homelab/ssh/authorized_keys/shiva` before installing.

<details>
<summary>Installation steps (live USB → NVMe → first boot → data disk → policy check)</summary>

1. **Boot a Fedora Workstation live USB** and install Podman if missing (`sudo dnf install -y podman`).
2. **Install to the NVMe** (double-check `lsblk -o NAME,SIZE,MODEL` so you don't wipe the SATA SSD):
   ```bash
   sudo podman run --rm --privileged --pid=host \
     -v /dev:/dev -v /var/lib/containers:/var/lib/containers \
     --security-opt label=type:unconfined_t \
     ghcr.io/shivaism/homelab-os:stable \
     bootc install to-disk /dev/<NVME_DEVICE>
   ```
3. **First boot:** Remove the USB, SSH in as `shiva` (root login is off), verify `bootc status` tracks `:stable`, and set `shiva`'s sudo password with `passwd` (store it in Vaultwarden).
4. **Format and mount the data disk** (once):
   ```bash
   lsblk -o NAME,SIZE,MODEL,LABEL
   sudo mkfs.ext4 -L data /dev/disk/by-id/<SATA_SSD_ID>
   sudo systemctl start var-srv-data.mount homelab-data-dirs.service
   findmnt /var/srv/data && ls -l /var/srv/data /var/srv/data/Photos
   ```
5. **Verify the signature policy:** The first pull must succeed, the second must fail with a policy error:
   ```bash
   sudo podman pull ghcr.io/shivaism/caddy-cloudflare:latest
   sudo podman pull docker.io/library/alpine:latest
   ```

</details>

**Post-install one-time setup order** (most units skip cleanly until configured; router backups fail until step 5):

1. [Drive health](#drive-health) — run initial long SMART tests before storing data
2. [Network shares](#network-shares) — set Samba passwords and enable `smb.service`
3. [Drive sync](#drive-sync) — configure `personal` rclone credential and initial resync
4. [Backups](#backups) — configure `homelab` rclone credential, restic password, and `restic init`
5. [Router key](#router-key) — install server key on router/AP and configure `/root/.ssh/config`
6. [Monitoring and alerts](#monitoring-and-alerts) — set ntfy topic, healthchecks.io URL, and Gmail app password
7. [Caddy](#caddy) — encrypt Cloudflare token, set allow-list + `caddy.env`, verify router DNS
8. [Photos](#photos) — run `photos-index` and set up FolderSync profiles
9. [GitHub project export](#github-project-export) — encrypt fine-grained token and enable timer
10. [Google Photos upload (gotohp)](#google-photos-upload-gotohp) — encrypt `gotohp.config`
11. [Beszel](#beszel) — create hub admin, configure server + router agents
12. [Dynamic DNS](#dynamic-dns) — configure Cloudflare DDNS on the OpenWrt router

---

## Storage and sync

| Location | Contents | Backed up by |
|---|---|---|
| `/var/srv/data/` (SATA SSD) | Service state/dumps, documents, photo archive | Restic (`Apps/`, `Documents/`), Cold backup, Google Photos (`Photos/`) |
| `/var/lib/homelab/` (NVMe, root-only) | Encrypted secrets, alerting config, host config, router snapshots | Restic, Cold backup (excluding `credential.secret`) |
| Container images, caches, bisync/export state | Rebuildable runtime state (`/var/lib/drive-sync`, `/var/lib/github-export`, `/var/lib/homelab-health`) | None |

### Data disk (`/var/srv/data`)

Mounted by `var-srv-data.mount` (after fsck, `nofail` so a missing disk doesn't block boot). `homelab-data-dirs.service` creates top-level folders with owners only after the mount succeeds.

```text
/var/srv/data/
├── Apps/<name>/            # live container state (NEVER share over Samba)
│   └── dumps/              # consistent nightly DB dumps (e.g. Vaultwarden)
├── Documents/              # two-way Google Drive sync (Main Account), backed up by restic
│   └── Projects/           # one-way GitHub checkouts (excluded from local watcher)
├── Photos/YYYY/MM/         # permanent photo archive, sorted by capture date
└── Scratch/Photos/         # staging area shared over Samba
    ├── Inbox/              # phone uploads awaiting dating/ingest
    ├── Outbox/             # copies for Pixel XL backup
    ├── manifest            # JSONL: original + archived SHA-256 per file
    └── .review             # JSONL: files dated in photos-review
```

### Homelab state

Root-owned host configuration and secrets created by `rootfs/usr/lib/tmpfiles.d/homelab-dirs.conf`:

```text
/var/lib/homelab/
├── secrets/        # 0700: router_ed25519(.pub), credential.secret, *.cred (systemd-creds)
├── alerting/       # 0700: ntfy-topic, healthchecks-url, alert-email, msmtprc
├── backups/        # 0755: routers/<alias>/<stamp>
└── config/         # 0755: caddy-allowed.caddyfile, caddy.env, beszel-agent.env,
                    #       github-export-exclude (opt), photos-review.env (opt)
```

`homelab-creds-sync.service` runs early in boot (before `sysinit.target`) to keep `/var/lib/systemd/credential.secret` and its backup copy `/var/lib/homelab/secrets/credential.secret` in sync. It uses plain `0400` copies (not links, which `systemd-creds` rejects) and fails loudly if the two ever diverge—resolve by hand using the Vaultwarden attachment copy as tiebreaker.

### Network shares

`rootfs/etc/samba/smb.conf` shares `Documents`, `Photos`, and `Scratch` (all RW, never `Apps/`) over **SMB3** (`server min protocol = SMB3_00`, `server smb encrypt = desired`, `server signing = mandatory`). Only the home LAN and VPN can reach TCP 445 via router firewall rules.

<details>
<summary>One-time setup & client connection</summary>

1. Set Samba passwords (use alphanumeric-only for `foldersync` to avoid FolderSync/macOS mangling; store in Vaultwarden):
   ```bash
   sudo smbpasswd -a shiva
   sudo smbpasswd -a foldersync
   sudo systemctl enable --now smb.service
   ```
2. Verify router firewall allows `lan → homelab` and explicit `vpn → homelab` rules (HTTPS, DNS, TCP 445).
3. **macOS Finder:** `Go → Connect to Server` → `smb://homelab/Documents` (also `Photos`, `Scratch`) as `shiva`.
4. **Phone (FolderSync):** SMB server `homelab`, share `Scratch`, user `foldersync`. Upload profile → `Photos/Inbox` (flat, delete after upload). Pixel XL outbox profile → `Photos/Outbox`.

</details>

### Drive sync

Two-way sync between `/var/srv/data/Documents/` and the Main Account's Google Drive using `rclone bisync` as `docs-sync`:

- `homelab-drive-changes.timer` polls Drive's Changes API once a minute (read-only, 50-minute cached token) and triggers `homelab-drive-sync.path` only when Drive changed. `drive-changes start` / `commit` bracket each sync so edits made mid-run aren't missed.
- `homelab-drive-sync.timer` runs hourly as a backstop (`--fast-list`, ~13s).
- `homelab-drive-watch.service` watches `Documents/` (skipping `Documents/Projects/`) and triggers a sync after edits settle; events overlapping a running sync are ignored.
- **Safety & recovery:** `--max-delete 20` aborts mass deletions (and leaves a sticky marker requiring manual `drive-sync resync`). Any other mid-run wedge self-recovers with an automatic resync; stale `.lck` files whose PID is no longer `rclone` are cleared automatically. Shares `.tree.lock` with `github-export` and `cold-backup`.
- Google Docs/Sheets/Slides export to `docx`/`xlsx`/`pptx`; symlinks store as `.rclonelink`; conflicts keep both `.conflict1` and `.conflict2`.

<details>
<summary>One-time setup</summary>

1. On your Mac, create a standalone remote named `personal` (type `drive`, full `drive` scope):
   ```bash
   rclone --config ~/rclone-personal.conf config
   scp ~/rclone-personal.conf homelab:rclone-personal.conf && rm ~/rclone-personal.conf
   ```
2. On the server, encrypt and shred the plaintext, run the initial `resync`, verify `Documents/`, then enable the units:
   ```bash
   sudo systemd-creds encrypt --with-key=host --name=rclone-personal.conf \
     ~/rclone-personal.conf /var/lib/homelab/secrets/rclone-personal.conf.cred && shred -u ~/rclone-personal.conf

   sudo systemd-run --wait --pipe -p User=docs-sync -p Group=docs-sync -p UMask=0002 \
     -p CacheDirectory=drive-sync -p StateDirectory=drive-sync -p Environment=HOME=/var/lib/drive-sync \
     -p LoadCredentialEncrypted=rclone-personal.conf:/var/lib/homelab/secrets/rclone-personal.conf.cred \
     /usr/libexec/homelab/drive-sync resync

   sudo systemctl enable --now homelab-drive-sync.timer homelab-drive-changes.timer \
     homelab-drive-sync.path homelab-drive-watch.service
   ```

</details>

### GitHub project export

`github-export.timer` runs `github-export` daily (as `docs-sync`) to mirror owned GitHub repos with any `group-*` topic (except `group-archive`) into `/var/srv/data/Documents/Projects/<repo>/` (one-way, shallow clone + `rsync -rlc` without `.git`, skipped when `pushed_at` is unchanged).

- **Excludes:** `rootfs/usr/share/homelab/excludes/github-export` (shared with laptop) and optional `/var/lib/homelab/config/github-export-exclude` (`name` or `owner/name` per line).
- **Safe removals:** Tracks exported files in `/var/lib/github-export/<repo>.files` so user-added files are never deleted; removes archived repos' copies, caps removals at 1,000/run, and records bulk removals for `drive-sync` to raise `--max-delete`.
- **Private repos:** Exported files sync to Drive and restic—exclude anything that shouldn't live there. `homelab-health` alerts after 26h without success once enabled.

<details>
<summary>One-time setup</summary>

1. Create a fine-grained GitHub PAT (*All repositories*, read-only *Metadata* and *Contents*).
2. Encrypt on the server, enable the timer, and test:
   ```bash
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host \
     --name=github_token - /var/lib/homelab/secrets/github_token.cred && unset TOKEN
   sudo systemctl enable --now github-export.timer
   sudo systemctl start github-export.service && journalctl -u github-export.service
   ```

</details>

---

## Backups and recovery

### Backups

All credential-gated backup timers ship enabled and skip cleanly until their credentials exist (`homelab-router-backup.timer` runs once `/root/.ssh/config` defines `router`/`wifi`).

- **Vaultwarden dump (`homelab-vaultwarden-dump.timer`, 01:30):** Runs `sqlite3 .backup` as `vaultwarden` into `Apps/vaultwarden/dumps/db.sqlite3`, verifies `PRAGMA integrity_check`, and stamps `backup-succeeded`.
- **Router backups (`homelab-router-backup.timer`, 01:45):** SSHes to `router` and `wifi` (root's SSH config), collects `sysupgrade -b` archives + release/board/package metadata into `/var/lib/homelab/backups/routers/<alias>/<stamp>` (keeping 3 locally), and alerts **urgent** if `nft list tables` lacks `inet fw4`. Unreachable devices are skipped; custom files must be listed in the router's `/etc/sysupgrade.conf`. Restore on a reflashed router with `sysupgrade -r`.
- **Restic (`homelab-restic-backup.timer`, 02:00; `homelab-restic-check.timer`, Sunday 05:00):** Backs up `/var/srv/data/Apps`, `/var/srv/data/Documents`, and `/var/lib/homelab` (excluding caches and `/usr/share/homelab/excludes/restic`, which skips live `vaultwarden/db.sqlite3*` in favor of the dump) to the Backup Account's Drive (`Backups/`). Keeps 7 daily, 4 weekly, 6 monthly snapshots; capped at 90 minutes. Beszel's DB is snapshotted live.

<details>
<summary>Setting up restic (one-time)</summary>

1. On your Mac, create an rclone remote named `homelab` (type `drive`, scope **`drive.file`** — option 3, NOT full access) signed into the Backup Account (`<backup-account-email>`), then copy only that section to the server:
   ```bash
   rclone config
   awk 'BEGIN { s = 0 } /^\[/ { s = ($0 == "[homelab]") } s { print }' \
     ~/.config/rclone/rclone.conf > ~/rclone.conf
   scp ~/rclone.conf homelab:rclone.conf && rm ~/rclone.conf
   ```
2. Generate a repository password (`openssl rand -base64 32`), store it in Vaultwarden **and on paper**, then encrypt both credentials and initialize on the server:
   ```bash
   sudo systemd-creds encrypt --with-key=host --name=rclone.conf \
     ~/rclone.conf /var/lib/homelab/secrets/rclone.conf.cred && shred -u ~/rclone.conf
   read -rs RESTIC_PW && printf %s "$RESTIC_PW" | sudo systemd-creds encrypt --with-key=host \
     --name=restic_password - /var/lib/homelab/secrets/restic_password.cred && unset RESTIC_PW

   # Same command runs any restic subcommand (init, snapshots, restore):
   sudo systemd-run --wait --pipe -p CacheDirectory=restic \
     -p LoadCredentialEncrypted=restic_password:/var/lib/homelab/secrets/restic_password.cred \
     -p LoadCredentialEncrypted=rclone.conf:/var/lib/homelab/secrets/rclone.conf.cred \
     /usr/libexec/homelab/restic-backup init

   sudo systemctl start homelab-restic-backup.service && journalctl -u homelab-restic-backup.service --no-pager | tail -20
   ```

</details>

### Offsite copy on the Oracle VM

The Oracle VM (documented in [oracle-vps](https://github.com/shivaism/oracle-vps)) runs two independent offsite jobs not managed or monitored by this server:

- **`repo-copy` (daily 03:00 UTC):** Pulls the raw encrypted restic repository from the Backup Account's Drive onto the VM (ciphertext only; VM has no restic password).
- **Google account mirrors (nightly):** One-way copy of the Main Account's Drive, Gmail, and Contacts into the Mirror Account (protecting Gmail/Contacts, which aren't in restic, and surviving loss of the Main Account).

The VM monitors itself and pings its own healthchecks.io heartbeat.

### Cold backup

Manual, unencrypted USB copy (`sudo cold-backup`) onto exFAT drives labeled `COLD-BACKUP` (readable on macOS/Windows/Linux with no software or restic password). Only the Vaultwarden dump is encrypted (by the master password on paper).

- **32 GB flash stick:** `sudo cold-backup` (`Apps/`, `Documents/`, `state/`)
- **2 TB SSD:** `sudo cold-backup --photos` (adds `Photos/`; add `--verify` to checksum-verify the archive, ~1h)
- **Excludes (`/usr/share/homelab/excludes/cold-backup`):** live Vaultwarden & Beszel DBs, and `state/secrets/credential.secret` (so `.cred` files stay ciphertext until fetched from Vaultwarden).
- Refuses any volume containing unexpected top-level files; checksum-verifies the small set automatically; writes `RECOVER.txt` and `manifest.txt`; flushes & unmounts on success (leaves mounted + alerts on failure). Rotate the two drives on a roughly monthly calendar reminder.

<details>
<summary>Formatting a new cold-backup drive (one-time)</summary>

```bash
lsblk -d -o NAME,SIZE,MODEL,TRAN          # confirm TRAN=usb and size!
printf 'label: gpt\ntype=linux\n' | sudo sfdisk /dev/sdX
sudo mkfs.exfat -L COLD-BACKUP /dev/sdX1
sudo cold-backup --dry-run
sudo cold-backup                           # or: sudo cold-backup --photos --verify
```

</details>

### Recovery

**Keep on paper in a safe:** restic repository password, Vaultwarden master password, and 2FA recovery codes (Google, registrar, Cloudflare). Keep Vaultwarden synced to a client device with `credential.secret` attached (binary attachment + SHA-256 recorded in notes).

**Rebuild sequence:**

1. Install the image and mount `/var/srv/data`.
2. Restore `/var/lib/homelab/` from restic (paper password). On boot, `homelab-creds-sync.service` copies `credential.secret` back to `/var/lib/systemd/credential.secret` so all `.cred` files decrypt automatically.
3. Restore `Apps/` (Vaultwarden first, using `Apps/vaultwarden/dumps/db.sqlite3`) and `Documents/`.
4. Restore `Photos/` from the cold-backup SSD (preferred) or Google Takeout (Main/Mirror accounts). Gmail/Contacts recover from the Mirror Account.

**Opening Vaultwarden without the server:** Copy `Apps/vaultwarden/dumps/db.sqlite3` (renamed to `db.sqlite3`) and `attachments/` into a folder on any machine with Docker and run `docker run -d -p 8080:80 -v "$PWD/data:/data" vaultwarden/server:latest` — fastest way to retrieve `credential.secret`. Test a scratch restore every few months.

<details>
<summary>Backing up / restoring credential.secret via Vaultwarden</summary>

```bash
# Stage and verify on server + Mac, upload as Vaultwarden attachment, then shred:
sudo sha256sum /var/lib/systemd/credential.secret
sudo cp /var/lib/systemd/credential.secret /tmp/ && sudo chown shiva:shiva /tmp/credential.secret && sudo chmod 600 /tmp/credential.secret
# Mac: scp homelab:/tmp/credential.secret . && shasum -a 256 credential.secret && rm ./credential.secret
sudo shred -u /tmp/credential.secret

# Manual restore onto a rebuilt server:
sudo install -m 400 ./credential.secret /var/lib/systemd/credential.secret
sudo systemctl start homelab-creds-sync.service
```

</details>

---

## Photos

The server's `/var/srv/data/Photos/YYYY/MM/` is the permanent archive. The Pixel XL backs up to the Main Account; `gotohp` uploads the archive weekly to the Mirror Account.

```text
Phone ──FolderSync──► Scratch/Photos/Inbox ──photos-ingest──► Photos/YYYY/MM (permanent)
                                                          └─► Scratch/Photos/Outbox (copies)
                                                                    │ FolderSync (manual)
                                                                Pixel XL → Main Account
Photos/YYYY/MM ──gotohp-upload (weekly)──► Mirror Account
```

### Review and ingest

1. **Upload:** Run FolderSync on the phone (flat into `Scratch/Photos/Inbox`, delete after upload).
2. **Date undated/messenger files:** Open `https://photos.shiva.co` (LAN/VPN). Lists files needing dates (WhatsApp/WeChat or missing EXIF dates), supports batch dating, optional Leaflet/OSM GPS pinning, and triggers `photos-ingest` via `homelab-photos-ingest.path`.
3. **Ingest:** `homelab-photos-ingest.timer` runs hourly (or manually: `sudo photos-ingest [--dry-run]`). Index an existing archive first with `sudo photos-index [--dry-run]`.
4. **Pixel XL backup:** Pull `Outbox` via FolderSync, wait until Google Photos shows the batch backed up in the Main Account (compare counts), then run **Free Up Space** (FolderSync clears `Outbox` on its next run). Keep the Pixel XL on a restricted network.

**Key behavior & isolation:**

- **Shared rules (`photos_common.py`):** Non-media files, dotfiles, symlinks, subfolders, and files modified in the last minute are skipped. Camera originals with usable EXIF dates (`DateTimeOriginal`/`CreateDate`/`MediaCreateDate`, 1990–2099) file automatically; WhatsApp (`IMG/VID-YYYYMMDD-WA*`) and WeChat (`mmexport*`) files always require review.
- **Duplicates & safety:** Deduplicated by original pre-review SHA-256 against `manifest` (verifying the archived copy on disk hasn't been modified over Samba). Outbox receives copies (not hard links). All three tools share `.ingest.lock` and run unprivileged as `photos` (`photos-review` mounts `Photos/` read-only; `photos-ingest` runs with `PrivateNetwork=yes` and isolated `HOME=/nonexistent`).
- **Thumbnails & config:** `vipsthumbnail` for images, `ffmpegthumbnailer` for supported videos, cached in `/var/cache/photos-review/` (pruned after 30 days). Optional overrides (`PHOTOS_REVIEW_BIND`, `PHOTOS_REVIEW_HOSTS`) go in `/var/lib/homelab/config/photos-review.env`.
- **Missing files / audits:** Re-copy missing batches from `Photos/YYYY/MM/` to `Scratch/Photos/Outbox/`. Periodically audit Google Photos via [Google Takeout](https://takeout.google.com).

### Google Photos upload (gotohp)

Uploads `/var/srv/data/Photos/` weekly to the Mirror Account using [gotohp-cli](https://github.com/xob0t/gotohp) as the `gotohp` user (read-only archive access, encrypted config decrypted into RAM per run).

- **Updates:** Image ships `/usr/bin/gotohp-cli`; `homelab-gotohp-update.timer` (Tuesday 05:00) installs newer releases into `/var/lib/gotohp/bin/` (verified by `SHA256SUMS.txt` only — upstream is unsigned).
- **Ledger & probes:** `homelab-gotohp-upload.timer` (Tuesday 05:30) keeps a stat ledger (`/var/lib/gotohp/state/upload-ledger`) of confirmed files so quiet weeks take minutes. Each incremental run re-offers 24 ledgered files as a low-rate hash-check probe (recorded in `last-probe-skip`).
- **Run cap & manual full walks:** Because Google throttles sustained feeds after ~30 minutes (480 req/min quota), every run stops feeding cleanly after 25 minutes (`GOTOHP_UPLOAD_RUN_CAP_MINUTES`, `0` disables) and drains large backlogs across runs. Full walks are manual only: remove `/var/lib/gotohp/state/last-full-walk` (and set `GOTOHP_UPLOAD_RUN_CAP_MINUTES=0` in a drop-in to walk everything).
- **Visibility:** Logs 5-minute heartbeats to the journal, writes live progress/outcome to `/var/lib/gotohp/state/upload-status.json` (monitored by `homelab-health` for 3h stalls and included in the weekly digest alongside archive-deletion and mirror-deletion counts), and keeps per-file errors in `last-errors.log`.

<details>
<summary>One-time setup</summary>

1. Obtain the `oauth_token` cookie per the [gotohp README](https://github.com/xob0t/gotohp#sign-in), save it to `~/gotohp-token.txt` (`chmod 600`), then encrypt and test on the server:
   ```bash
   sudo /usr/bin/gotohp-cli --config /dev/shm/gotohp.config creds add - < ~/gotohp-token.txt
   sudo /usr/bin/gotohp-cli --config /dev/shm/gotohp.config creds set <mirror-account-email>
   sudo systemd-creds encrypt --with-key=host --name=gotohp.config \
     /dev/shm/gotohp.config /var/lib/homelab/secrets/gotohp.config.cred
   sudo shred -u /dev/shm/gotohp.config ~/gotohp-token.txt
   sudo systemctl start homelab-gotohp-upload.service && journalctl -u homelab-gotohp-upload.service -f
   ```

</details>

---

## Services

All web services run as rootless Podman quadlets (auto-updated daily with `Notify=healthy` rollback protection) behind Caddy.

### Caddy

Rootless container (`caddy`, UID 901, `Network=host` for real client IPs) serving `*.shiva.co` with a Cloudflare DNS-01 wildcard cert, HSTS/security headers, and `admin off` (read-only health endpoint on `127.0.0.1:2020/health`).

| Site | Upstream | Notes |
|---|---|---|
| `vault.shiva.co` | `127.0.0.1:8000` | Vaultwarden (LAN/VPN only) |
| `home.shiva.co` | `127.0.0.1:3001` | Homepage (LAN/VPN only) |
| `photos.shiva.co` | `127.0.0.1:8765` | `photos-review` (LAN/VPN only) |
| `cockpit.shiva.co` | `127.0.0.1:9090` | Cockpit (LAN/VPN only) |
| `wifi.shiva.co` | `AP_ADDRESS:80` | Access point admin (LAN/VPN only) |
| `router.shiva.co` | `https://ROUTER_ADDRESS` | Router admin (LAN/VPN only) |
| `dashboard.shiva.co` | `127.0.0.1:8090` | Beszel hub (LAN/VPN only) |

<details>
<summary>One-time setup</summary>

1. Create a Cloudflare API token (*Zone → DNS → Edit* for `shiva.co`, separate from DDNS) and encrypt it:
   ```bash
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host \
     --name=cloudflare_token - /var/lib/homelab/secrets/cloudflare_token.cred && unset TOKEN
   ```
2. Generate and edit the allow-list (fails closed to loopback until edited), decrypt the token, and set router/AP addresses:
   ```bash
   sudo systemctl start homelab-caddy-config.service homelab-caddy-creds.service
   sudo vi /var/lib/homelab/config/caddy-allowed.caddyfile
   # (home_networks) { @home remote_ip <main-vlan>/24 <vpn-subnet>/24 <homelab-vlan>/24 <ap-mgmt-subnet>/24 }
   sudo vi /var/lib/homelab/config/caddy.env
   # ROUTER_ADDRESS=<router-address>
   # AP_ADDRESS=<ap-address>
   ```
3. Restart and verify status: `sudo systemctl --user -M caddy@ restart caddy.service && sudo systemctl --user -M caddy@ status caddy.service`.

</details>

### Vaultwarden

Rootless container (`vaultwarden`, UID 902, isolated network namespace publishing `127.0.0.1:8000:8000`). State lives in `/var/srv/data/Apps/vaultwarden`. Admin page is disabled (no `ADMIN_TOKEN`). `vaultwarden-signups` checks `/var/srv/data` is mounted (failing closed if not) and automatically sets `SIGNUPS_ALLOWED=false` once the first user exists.

<details>
<summary>One-time account creation</summary>

1. Restart Vaultwarden (`sudo systemctl --user -M vaultwarden@ restart vaultwarden.service`), open `https://vault.shiva.co`, create your account (`<your-email>`), and enable 2FA immediately.
2. Restart again to lock signups and verify: `cat /run/user/902/vaultwarden-signups.env` → `SIGNUPS_ALLOWED=false`.

</details>

### Beszel

Host metrics for the server and routers alongside `homelab-health`. The hub runs as rootless container `beszel` (UID 903, `127.0.0.1:8090`, served at `dashboard.shiva.co`); the server runs `beszel-agent.service` (system service for SMART/systemd metrics, SSH bound to `127.0.0.1:45876`).

<details>
<summary>One-time setup (hub, server agent, and OpenWrt router agents)</summary>

1. Open `https://dashboard.shiva.co` immediately and create the admin account.
2. **Server agent:** Click **Add System** to get `KEY` and `TOKEN`, then on the server:
   ```bash
   echo 'KEY="<public key>"' | sudo tee /var/lib/homelab/config/beszel-agent.env
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host \
     --name=beszel_token - /var/lib/homelab/secrets/beszel_token.cred && unset TOKEN
   sudo systemctl start beszel-agent.service
   ```
3. **Router/AP agents (OpenWrt 25.12, `aarch64`):**
   ```sh
   cd /tmp
   tag="$(wget -qO- https://api.github.com/repos/henrygd/beszel/releases/latest | jsonfilter -e '@.tag_name')"
   base="https://github.com/henrygd/beszel/releases/download/${tag}"
   wget -qO sums.txt "${base}/beszel_${tag#v}_checksums.txt"
   wget -qO agent.tar.gz "${base}/beszel-agent_linux_arm64.tar.gz"
   grep 'beszel-agent_linux_arm64.tar.gz$' sums.txt | sed 's#beszel-agent_linux_arm64.tar.gz$#agent.tar.gz#' | sha256sum -c -
   tar -xzf agent.tar.gz beszel-agent && mv beszel-agent /usr/bin/beszel-agent
   ```
   - Create `0600` `/etc/beszel-agent.env` with `KEY`, `TOKEN`, `HUB_URL="https://dashboard.shiva.co"`, `FILESYSTEM="ubiblock0_2"`.
   - Create `0755` `/etc/init.d/beszel-agent` (`USE_PROCD=1`, `START=99`, sourcing `/etc/beszel-agent.env`, running `/usr/bin/beszel-agent` with `LISTEN=127.0.0.1:45876`, `respawn`).
   - Add `/usr/bin/beszel-agent`, `/etc/beszel-agent.env`, `/etc/init.d/beszel-agent`, `/etc/crontabs/root` to `/etc/sysupgrade.conf`.
   - Add `[ -x /usr/bin/beszel-agent ] && /etc/init.d/beszel-agent enable && /etc/init.d/beszel-agent start` to `/etc/rc.local`.
   - Add weekly update cron to `/etc/crontabs/root`: `0 4 * * 0 /usr/bin/beszel-agent update && /etc/init.d/beszel-agent restart` and restart `cron`.
   - Enable "system down" alerts for both routers in the Beszel UI and verify `wget -qO- https://dashboard.shiva.co` isn't 403.

</details>

### Break-glass access to Cockpit

If Caddy is down, tunnel over SSH (`cockpit.conf` allows `localhost`):

```bash
ssh -L 9090:127.0.0.1:9090 homelab   # then open https://localhost:9090
```

---

## SSH access

`rootfs/etc/ssh/sshd_config.d/10-homelab.conf` enforces key-only auth, `PermitRootLogin no`, `X11Forwarding no`, `AllowUsers shiva agent`, and reads keys from `/usr/share/homelab/ssh/authorized_keys/%u` (managed in git). Always test changes from a second terminal before closing your session.

### Managing keys

- **Add/remove a device:** Generate `ssh-keygen -t ed25519 -C "<device-name>" -f ~/.ssh/homelab`, add/delete the single `.pub` line in `rootfs/usr/share/homelab/ssh/authorized_keys/shiva`, merge, upgrade, and reboot.
- **Emergency revoke (before reboot):**
  ```bash
  sudo bootc usr-overlay
  sudo vi /usr/share/homelab/ssh/authorized_keys/shiva
  sudo systemctl restart sshd
  ```
  Then merge the removal and upgrade so it persists past reboot.
- **Verify policy:** `sudo sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|authorizedkeysfile|allowusers) '`

### Router key

Service key `/var/lib/homelab/secrets/router_ed25519` (root `0600`, no passphrase, backed up by restic) for automated router backups and manual `sudo ssh router` / `sudo ssh wifi`.

- Add the `.pub` key to `/etc/dropbear/authorized_keys` on both OpenWrt devices (no `from=` option — dropbear rejects it).
- Link the key into `/root/.ssh/` and add `router`/`wifi` aliases in `/root/.ssh/config` (`BatchMode yes`, `StrictHostKeyChecking accept-new`).
- **Test (pins both host keys in `/root/.ssh/known_hosts`):** `sudo ssh router true && sudo ssh wifi true && echo ok`
- **Revoke:** Delete from both routers' `/etc/dropbear/authorized_keys` first, then delete the private key.

### Automation account

`agent` (UID 1001) is a read-only inspection account with SSH forwarding disabled (`Match User agent` + key restrictions). `rootfs/etc/sudoers.d/agent` permits only validated wrappers (`/usr/libexec/homelab/agent-status`, `/usr/libexec/homelab/agent-journal`), read-only `bootc status`, and `NOEXEC` `smartctl` commands. Revoke by removing its key and dropping it from `AllowUsers`.

---

## Monitoring and maintenance

### Monitoring and alerts

`homelab-notify` logs every alert to the journal, sends all priorities to ntfy, and emails `urgent`/`high`/`default` alerts via Gmail SMTP (`msmtp`). `homelab-health.timer` runs hourly, repeats active alerts daily, writes `/var/lib/homelab-health/status.txt` (emailed Thursdays by `homelab-digest.timer`), and pings healthchecks.io. Probes and cert reads require 3 consecutive hourly failures before alerting; disk usage has 2% hysteresis (alerts >80%, clears ≤78%). Monitoring never triggers greenboot rollbacks.

| Alert | Priority | Source |
|---|---|---|
| Backup missing/stale (>26h), SMART health failed, unit failed, probe down 3h, upgrade failed | `urgent` | `homelab-health`, `homelab-upgrade-verify` |
| Router firewall (`inet fw4`) missing; greenboot failed (reported next boot) | `urgent` | `router-backup`, `/etc/greenboot/red.d` |
| SMART warning; disk >80%; data disk unmounted; cert ≤14d/unreadable; inbox >7d; GitHub export >26h; gotohp stalled ≥3h | `high` | `smartd`, `homelab-health` |
| Booted image changed, upgrade applied, weekly digest (`Weekly Report (dd-mmm)`) | `default` | `homelab-boot-report`, `homelab-upgrade-verify`, `homelab-digest` |

Add backups to `/usr/share/homelab/health/expected-backups` (calling `backup-succeeded <name>`) and HTTP probes to `/usr/share/homelab/health/probes` (includes `caddy-health`, `vaultwarden`, `beszel-hub`, and `internet`).

<details>
<summary>One-time setup (ntfy, healthchecks.io, and Email alerts)</summary>

1. Configure ntfy and healthchecks.io (60m period, 30m grace):
   ```bash
   echo 'your-topic-name' | sudo tee /var/lib/homelab/alerting/ntfy-topic
   echo 'https://hc-ping.com/your-uuid' | sudo tee /var/lib/homelab/alerting/healthchecks-url
   ```
2. **Email alerts** (create a 16-char Gmail app password at `https://myaccount.google.com/apppasswords`):
   ```bash
   read -rs APP_PASSWORD && printf %s "$APP_PASSWORD" | sudo systemd-creds encrypt --with-key=host \
     --name=gmail_app_password - /var/lib/homelab/secrets/gmail_app_password.cred && unset APP_PASSWORD
   sudo install -m 0600 /usr/share/homelab/mail/msmtprc.example /var/lib/homelab/alerting/msmtprc
   sudoedit /var/lib/homelab/alerting/msmtprc   # replace both <your-gmail-address> placeholders
   echo '<your-email>' | sudo tee /var/lib/homelab/alerting/alert-email
   sudo /usr/libexec/homelab/homelab-notify urgent "Test alert" "Email test"
   ```

</details>

### Drive health

`rootfs/etc/smartd.conf` runs daily 04:00 SMART tests (short Mon–Sat, long Sun), warns at 50°C/60°C, and queues alerts via `smart-notify` for `homelab-smart-alert.path` (`smart-alert-send`, keeping `smartd` inside its `fsdaemon_t` SELinux sandbox). `homelab-health` verifies every drive in `/usr/share/homelab/health/expected-drives` (`/dev/nvme0`, `/dev/sda`) is present and passing. Before storing data on a new drive, run `sudo smartctl -t long /dev/sda` and inspect `sudo smartctl -x /dev/nvme0` / `/dev/sda`.

### Scheduled tasks

All times in server local time (KST, UTC+9). `homelab-drive-watch.service` runs continuously. Inspect with `systemctl list-timers --all`.

| Time | Unit | Notes |
|---|---|---|
| Every minute | `homelab-drive-changes.timer` | Polls Drive Changes API; triggers `homelab-drive-sync.path` (ships disabled) |
| Hourly | `homelab-drive-sync.timer` | Drive bisync backstop (ships disabled) |
| Hourly (+5m post-boot) | `homelab-health.timer` | Health checks, alerts, status snapshot, heartbeat |
| Hourly | `homelab-photos-ingest.timer` | Ingests dated photos (also triggered on demand via `homelab-photos-ingest.path`) |
| Daily (~00:30 / daily) | `logrotate`, `podman-auto-update.timer` | Log rotation; global user auto-update for Caddy/Vaultwarden/Beszel |
| Daily 01:30 / 01:45 | `homelab-vaultwarden-dump.timer`, `homelab-router-backup.timer` | Consistent DB dump and router snapshots before restic |
| Daily 02:00 | `homelab-restic-backup.timer` | Restic backup + prune (90m cap, finishes by 03:30) |
| Daily 03:40 | `github-export.timer` | GitHub repo export (ships disabled) |
| Sun 05:00 / Mon ~01:00 | `homelab-restic-check.timer`, `fstrim` | Weekly repo verify and SSD trim |
| Tue 05:00 / 05:30 | `homelab-gotohp-update.timer`, `homelab-gotohp-upload.timer` | Weekly `gotohp-cli` update check and Mirror Account upload |
| Thu 04:00 (+0–10m) | `bootc-fetch-apply-updates.timer` | Weekly unattended OS upgrade (~2h after Wed 17:00 UTC CI rebuild) |
| Thu 19:00 | `homelab-digest.timer` | Emails weekly status summary |

### Upgrades

```bash
sudo homelab-upgrade              # verify :stable amd64 digest, stage, finalise, 10s countdown, reboot
bootc status                      # current, staged, and rollback deployments
sudo bootc rollback               # roll back to previous deployment (then reboot)
sudo bootc switch ghcr.io/shivaism/homelab-os:sha-<GOOD_COMMIT>   # pin a known-good build
```

`homelab-upgrade` compares `:stable`'s amd64 manifest digest with the staged digest (from `bootc status --json`), finalises early (`ostree admin finalize-staged` while `/boot` is writable), ensures pending is index 0, records the expected digest for `homelab-upgrade-verify`, and reboots after a 10s countdown (`Ctrl-C` cancels while leaving the upgrade queued; `MISMATCH` never reboots).

#### Automatic upgrades

- `rootfs/etc/systemd/system/bootc-fetch-apply-updates.timer` (full unit replacement — don't add a drop-in `OnCalendar=`) runs `homelab-upgrade --unattended` every Thursday at 04:00 KST. Reboots only if `:stable` changed.
- **`boot.automount` is masked** (`/dev/null`) to prevent idle unmounts from breaking OSTree `/boot` remounts ([upstream issue #86](https://github.com/cgwalters-forge/tracker/issues/86)). Verify with `findmnt /boot` (ext4, not autofs).
- **Greenboot rollback:** `rootfs/etc/greenboot/check/required.d/` checks `sshd`, `cockpit.socket`, `chronyd`, and `photos-review` (when data disk mounted), rolling back automatically on persistent boot failure. Pause auto-upgrades with `sudo systemctl disable --now bootc-fetch-apply-updates.timer`.

### Image builds and signing

- **Builds:** Tracks `quay.io/fedora/fedora-bootc:latest` (weekly rebuild Wed 17:00 UTC). `scripts/image-fingerprint.sh` hashes files, modes, ownership, symlinks, and RPMs against `org.homelab.image-fingerprint` on `:stable` (via metadata inspect) and skips publishing unchanged images (override via `workflow_dispatch` `force=true`). Docs, tests, and lint-only changes skip OS builds; `Caddyfile` is validated in `lint.yml`; `build-caddy.yml` rebuilds monthly or on `containers/caddy/**` changes.
- **Gates & notifications:** `scripts/smoke-test.sh` gates every publish and prints package diffs in the job summary. Optional `NTFY_TOPIC` repo secret sends publish notifications.
- **Signing:** Both `homelab-os` and `caddy-cloudflare` are signed by digest with cosign v2 (`COSIGN_PRIVATE_KEY` / `COSIGN_PASSWORD` secrets; public key at `rootfs/etc/containers/homelab-image-signing.pub`). `rootfs/etc/containers/policy.json` rejects unlisted images, requires signatures for our images, and explicitly allows unsigned official `vaultwarden/server` and `henrygd/beszel`.
  ```bash
  cosign verify --key rootfs/etc/containers/homelab-image-signing.pub ghcr.io/shivaism/homelab-os:stable
  cosign verify --key rootfs/etc/containers/homelab-image-signing.pub ghcr.io/shivaism/caddy-cloudflare:latest
  ```
- **Key rotation:** Generate a new pair with `cosign generate-key-pair`, update both GitHub secrets and `homelab-image-signing.pub`, and push to `main` so both images re-sign in one cycle.

---

## Network, DNS and routing

Real addresses live privately in `~/Projects/network-topology/network-values.md` (never commit them): `<router-address>`, `<server-address>`, `<ap-address>`, `<home-wan-address>`, `<oracle-address>`, `<vpn-client-subnet>`.

### Topology

- **OpenWrt router** handles VLAN routing (`main`, `homelab`, `IoT`, `guest`, `ap-mgmt`), DHCP/DNS, and firewalling (the server has no host firewall).
- **WireGuard VPN** terminates on the Oracle VM (`oracle-vps`) and tunnels into the router (`vpn` interface, with `route_allowed_ips` set). Clients keep `<vpn-client-subnet>` source IPs; router allows VPN → homelab only for DNS, HTTPS, Samba (TCP 445), and laptop SSH.
- **Wi-Fi AP** sits on its management VLAN, reachable by the server via the router (`AP_ADDRESS`).

### DNS: who answers what

| Name | Answered by | Result |
|---|---|---|
| `*.shiva.co` | Router (`address='/shiva.co/<server-address>'`) | `<server-address>` (no public wildcard in Cloudflare) |
| `gateway.shiva.co` | Router `server=` → Cloudflare A record (DDNS) | `<home-wan-address>` |
| `vpn.shiva.co` | Router `server=` → Cloudflare CNAME → `oracle.shiva.co` | `<oracle-address>` |
| Other public names | Router `server=` → Cloudflare | Public record |

Every public `shiva.co` name needs **both** a Cloudflare record and a `server=/<name>/127.0.0.1#5453` line on the router (otherwise the `address='/shiva.co/...'` rule routes it to the server).

### Dynamic DNS

The OpenWrt router runs `ddns-scripts` + Cloudflare v4 to keep only `gateway.<zone>` pointed at `<home-wan-address>` (short TTL; `vpn.<zone>` points to the Oracle VM's reserved IP, not `gateway`). Expect a brief VPN tunnel blip when the home WAN IP changes. Check `logread -e ddns` if updates stall.

<details>
<summary>One-time DDNS setup on the OpenWrt router</summary>

1. Create a dedicated Cloudflare API token (*Zone → DNS → Edit*, separate from Caddy's) and install `ddns-scripts` + `ddns-scripts-cloudflare` (`apk add` on OpenWrt 25.12, or `opkg install`).
2. Add to `/etc/config/ddns` (keep token on the router only; backed up encrypted by `router-backup`):
   ```text
   config service 'gateway'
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
3. Restart and verify: `/etc/init.d/ddns restart && logread -e ddns`.

</details>

### Checks and runbooks

```bash
dig +short vault.shiva.co && dig +short vpn.shiva.co    # expect <server-address>, then <oracle-address>
curl -sI https://vault.shiva.co | head -n 1             # trusted TLS from LAN/VPN
```

- **Add internal service:** Add a matcher/handle in `Caddyfile` (router wildcard already covers `*.shiva.co`).
- **Add public service:** Add Cloudflare record + `uci add_list dhcp.@dnsmasq[0].server='/<name>/127.0.0.1#5453'` on router + restart `dnsmasq`.
- **Remove public name:** Delete Cloudflare record, remove router `server=` line, and add empty `uci add_list dhcp.@dnsmasq[0].address='/<name>/'` (returns NXDOMAIN instead of falling back to `<server-address>`).
- **Change server / AP IP:** Update router `address` lines (for server), `caddy.env` (`ROUTER_ADDRESS`/`AP_ADDRESS`), restart Caddy, and update `network-values.md`.

---

## Known gaps

- **Scheduled CI workflows auto-disable after 60 days without commits:** Re-enable from the Actions tab or push a commit.
- **Homepage quadlet not defined yet:** Caddy, Vaultwarden, and Beszel are defined; Homepage still needs its quadlet and backup dump step.
