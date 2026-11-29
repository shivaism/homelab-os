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
- [Services](#services) (`Caddy`, `Vaultwarden`, `Beszel`, `Cloudflare Tunnel`)
- [SSH access](#ssh-access) (`Managing keys`, `Router key`, `Automation account`)
- [Monitoring and maintenance](#monitoring-and-maintenance) (`Monitoring and alerts`, `Drive health`, `Scheduled tasks`, `Upgrades`)
- [Image builds and signing](#image-builds-and-signing)
- [Network, DNS and routing](#network-dns-and-routing) (`Topology`, `DNS`, `Checks and runbooks`)
- [Known gaps](#known-gaps)

---

## Overview and layout

This repository and its published image are **public**, so neither contains secrets, passwords, private keys, or real IP addresses. Real LAN/WAN addresses live privately in `~/Projects/network-topology/network-values.md` (stored on the server's `Documents` share, so it is synced to Drive and backed up by restic and cold backup).

- **In the image:** packages, systemd units, rootless quadlets, `sshd` policy, authorized public keys, and service users (`rootfs/usr/lib/sysusers.d/homelab.conf`).
- **On the host only:** console break-glass and Samba passwords, encrypted `systemd-creds` secrets (`/var/lib/homelab/secrets/`), alerting config, network allow-lists, and data disk contents.

**Google accounts:** Data protection and photo backups span three separate Google accounts:

| Account | Role |
|---|---|
| **Main Account** | Personal Google Drive (two-way synced with `/var/srv/data/Documents/`), Gmail, Contacts, and primary Google Photos (via Pixel XL) |
| **Backup Account** | Dedicated Drive holding the encrypted nightly restic repository (`Backups/`) |
| **Mirror Account** | Offsite mirror of Main Account's Drive/Gmail/Contacts (via `oracle-vps`) and weekly `gotohp` photo archive uploads |

**Filesystem convention:** `/usr/libexec/homelab/` holds unit-run scripts, `/usr/bin/` holds interactive commands and third-party binaries, `/usr/lib/homelab/` holds shared Python modules, and `/usr/share/homelab/` holds static image data.

| Path | Purpose |
|---|---|
| `Containerfile` | Base OS (`fedora-bootc:latest`), packages, enabled units, third-party binaries, and `/usr/bin/homelab-upgrade` symlink |
| `containers/caddy/` | Custom `caddy-cloudflare` image (`xcaddy` + Cloudflare DNS plugin) |
| `rootfs/usr/lib/sysusers.d/homelab.conf` | All accounts (including `shiva`) created at boot — never add users with `useradd` in `Containerfile` (bootc preserves local `/etc/passwd`) |
| `rootfs/usr/lib/tmpfiles.d/` | Boot-time directories, including `/var/lib/homelab/` |
| `rootfs/etc/ssh/`, `rootfs/usr/share/homelab/ssh/authorized_keys/` | `sshd` policy and per-user public keys |
| `rootfs/etc/sudoers.d/` | Passwordless admin sudo (`shiva`) and read-only automation rules (`agent`) |
| `rootfs/etc/containers/` | Cosign signature policy, public key, and rootless quadlets (`caddy`, `vaultwarden`, `beszel`, `cloudflared`) |
| `rootfs/etc/greenboot/` | Boot health checks that roll back failed upgrades |
| `rootfs/etc/systemd/system/` | All units, timers, path triggers, `var-srv-data.mount`, and masked `boot.automount` |
| `rootfs/etc/samba/smb.conf` | SMB3 shares (`Documents`, `Photos`, `Scratch`, `Outbox`) |
| `rootfs/usr/libexec/homelab/` | Unit scripts: `lib.sh`, `agent-status`, `agent-journal`, `backup-succeeded`, `drive-*`, `restic-backup`, `vaultwarden-*`, `router-backup`, `github-export`, `photos-*`, `gotohp-*`, `homelab-*`, `caddy-prepare`, `cloudflared-prepare`, `creds-key-sync`, `subuids-sync`, `smart-*` |
| `rootfs/usr/bin/` | Interactive CLIs: `cold-backup`, `photos-ingest`, `photos-index` |
| `rootfs/usr/lib/homelab/photos_common.py` | Shared photo rules, EXIF batching, and JSONL helpers |
| `rootfs/usr/share/homelab/` | `caddy/Caddyfile`, `cloudflared/ingress.yml`, `excludes/`, `health/`, `mail/msmtprc.example`, `photos-review/` UI |
| `.github/workflows/`, `scripts/` | CI build/lint/Caddy workflows, fingerprinting, package diffs, smoke tests, and unit tests |

---

## Fresh installation

Assumes an Intel J6412 with a 256 GB NVMe (OS target) and a 2 TB SATA SSD (data disk). Ensure all admin SSH public keys are merged into `rootfs/usr/share/homelab/ssh/authorized_keys/shiva` before installing.

<details>
<summary>Installation steps (live USB → NVMe → first boot → data disk → policy check)</summary>

1. **Boot a Fedora Workstation live USB** and install Podman if missing (`sudo dnf install -y podman`).
2. **Install to the NVMe** — double-check `lsblk -o NAME,SIZE,MODEL` so you don't wipe the SATA SSD:
   ```bash
   sudo podman run --rm --privileged --pid=host \
     -v /dev:/dev -v /var/lib/containers:/var/lib/containers \
     --security-opt label=type:unconfined_t \
     ghcr.io/shivaism/homelab-os:stable \
     bootc install to-disk /dev/<nvme-device>
   ```
3. **First boot:** Remove the USB, SSH in as `shiva` (root login is off and `sudo` is passwordless; examples below assume a local `~/.ssh/config` alias `homelab` pointing to `shiva@<server-address>`), verify `bootc status` tracks `:stable`, and set `shiva`'s console break-glass password with `sudo passwd shiva` (store in Vaultwarden once step 8 is complete).
4. **Format and mount the data disk:**

   > [!WARNING]
   > **Destructive step:** Skip `mkfs.ext4` if you are reusing an existing data disk (e.g., during an NVMe-only rebuild). Only run `systemctl start var-srv-data.mount homelab-data-dirs.service`.

   ```bash
   lsblk -o NAME,SIZE,MODEL,LABEL
   sudo mkfs.ext4 -L data /dev/disk/by-id/<sata-ssd-id>   # brand-new disk ONLY
   sudo systemctl start var-srv-data.mount homelab-data-dirs.service
   findmnt /var/srv/data && ls -l /var/srv/data /var/srv/data/Photos
   ```
5. **Verify the signature policy:** The first pull must succeed, the second must fail with a policy error:
   ```bash
   sudo podman pull ghcr.io/shivaism/caddy-cloudflare:latest
   sudo podman pull docker.io/library/alpine:latest
   ```

</details>

**Post-install one-time setup order** (all unconfigured units skip cleanly until their credentials/config exist):

1. [Drive health](#drive-health) — run initial long SMART tests before storing data
2. [Network shares](#network-shares) — set Samba passwords and enable `smb.service`
3. [Drive sync](#drive-sync) — configure `personal` rclone credential and initial resync
4. [Backups](#backups) — configure `homelab` rclone credential, restic password, and `restic init`
5. [Router key](#router-key) — install server key on router and AP and configure `/root/.ssh/config`
6. [Monitoring and alerts](#monitoring-and-alerts) — set ntfy topic, healthchecks.io URL, and Gmail app password
7. [Caddy](#caddy) — encrypt Cloudflare token, set allow-list + `caddy.env`, verify router DNS
8. [Vaultwarden](#vaultwarden) — create account at `vault.shiva.co`, lock signups, and back up `credential.secret` as an attachment
9. [Photos](#photos) — run `photos-index` and set up FolderSync profiles
10. [GitHub project export](#github-project-export) — encrypt fine-grained token and enable timer
11. [Google Photos upload (gotohp)](#google-photos-upload-gotohp) — encrypt `gotohp.config`
12. [Beszel](#beszel) — create hub admin, configure server + router and AP agents

---

## Storage and sync

| Location | Contents | Backed up by |
|---|---|---|
| `/var/srv/data/` (SATA SSD) | Service state/dumps, documents, photo archive | Restic (`Apps/`, `Documents/`), Cold backup, Google Photos (`Photos/`) |
| `/var/lib/homelab/` (NVMe, `0755`; `secrets/` and `alerting/` `0700`) | Encrypted secrets, alerting config, host config, router snapshots | Restic, Cold backup (excluding `credential.secret`) |
| `/var/lib/drive-sync`, `/var/lib/github-export`, `/var/lib/homelab-health`, container storage | Rebuildable runtime state, caches, and container images | None |

### Data disk

`/var/srv/data` is mounted by `var-srv-data.mount` (after fsck, `nofail` so a missing disk doesn't block boot). `homelab-data-dirs.service` creates top-level folders with owners only after the mount succeeds.

```text
/var/srv/data/
├── Apps/<name>/            # live container and pipeline state (NEVER share over Samba)
│   ├── dumps/              # consistent nightly DB dumps (e.g. Vaultwarden)
│   └── photos/             # manifest, .review, and .ingest-* state files
├── Documents/              # two-way Google Drive sync (Main Account), backed up by restic
│   └── Projects/           # one-way GitHub checkouts (excluded from local watcher)
├── Photos/YYYY/MM/         # permanent photo archive, sorted by capture date
└── Scratch/Photos/         # staging area shared over Samba
    ├── Inbox/              # phone uploads awaiting dating/ingest
    └── Outbox/             # copies for Pixel XL backup ([Outbox] share)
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

`rootfs/etc/samba/smb.conf` shares `Documents`, `Photos`, `Scratch`, and `Outbox` (all RW, never `Apps/`) over **SMB3** (`server min protocol = SMB3_00`, `server smb encrypt = desired`, `server signing = mandatory`). Only the home LAN and VPN can reach TCP 445 via router firewall rules.

<details>
<summary>One-time setup: Samba & client connection</summary>

1. Set Samba passwords (use alphanumeric-only for `foldersync` and `pixel` to avoid FolderSync/macOS mangling; store in Vaultwarden once set up):
   ```bash
   sudo smbpasswd -a shiva
   sudo smbpasswd -a foldersync
   sudo smbpasswd -a pixel
   sudo systemctl enable --now smb.service
   ```
2. Verify router firewall allows `lan → homelab` and explicit `vpn → homelab` rules (HTTPS, DNS, TCP 445).
3. **macOS Finder:** `Go → Connect to Server` → `smb://homelab/Documents` (also `Photos`, `Scratch`) as `shiva`.
4. **Phones (FolderSync, mobile SMB sync app):** Primary phone upload profile → SMB server `homelab`, share `Scratch`, user `foldersync`, path `Photos/Inbox` (flat, delete after upload). Pixel XL outbox profile → share `Outbox`, user `pixel`, root `/` (isolated from `Inbox` and `Apps/photos`).

</details>

### Drive sync

Two-way sync between `/var/srv/data/Documents/` and the Main Account's Google Drive using `rclone bisync` as `docs-sync`:

- `homelab-drive-changes.timer` polls Drive's Changes API once a minute (read-only, 50-minute cached token) and triggers `homelab-drive-sync.path` only when Drive changed. `drive-changes start` / `commit` bracket each sync so edits made mid-run aren't missed.
- `homelab-drive-sync.timer` runs hourly as a backstop (`--fast-list`, ~13s).
- `homelab-drive-watch.service` watches `Documents/` (skipping `Documents/Projects/`) and triggers a sync after edits settle; events overlapping a running sync are ignored.
- **Safety & recovery:** `--max-delete 20` aborts mass deletions and writes a sticky marker at `/var/lib/drive-sync/max-delete-abort` that holds syncs until you run the manual `drive-sync resync` command below (a successful resync clears the marker automatically). Interrupted runs self-recover via `--recover --resilient` without running a destructive `--resync`; stale `.lck` files whose PID is no longer `rclone` are cleared automatically. Shares `.tree.lock` with `github-export` and `cold-backup`.
- Google Docs/Sheets/Slides export to `docx`/`xlsx`/`pptx`; symlinks store as `.rclonelink`; conflicts keep both `.conflict1` and `.conflict2`.

<details>
<summary>One-time setup: Drive sync (and manual resync command)</summary>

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
     -p CacheDirectory=drive-sync -p CacheDirectoryMode=0700 \
     -p StateDirectory=drive-sync -p StateDirectoryMode=0700 \
     -p Environment=HOME=/var/lib/drive-sync \
     -p LoadCredentialEncrypted=rclone-personal.conf:/var/lib/homelab/secrets/rclone-personal.conf.cred \
     /usr/libexec/homelab/drive-sync resync

   sudo systemctl enable --now homelab-drive-sync.timer homelab-drive-changes.timer \
     homelab-drive-sync.path homelab-drive-watch.service
   ```

</details>

### GitHub project export

`github-export.timer` runs `github-export` daily (as `docs-sync`) to mirror owned GitHub repos with any `group-*` topic (except `group-archive`) into `/var/srv/data/Documents/Projects/<repo>/` (one-way, shallow clone + `rsync -rlc` without `.git`, skipped when `pushed_at` is unchanged). Once enabled, `homelab-health` alerts after 26h without success.

- **Excludes:** `rootfs/usr/share/homelab/excludes/github-export` and optional `/var/lib/homelab/config/github-export-exclude` (`name` or `owner/name` per line).
- **Safe removals:** Tracks exported files in `/var/lib/github-export/<repo>.files` so user-added files are never deleted; removes archived repos' copies, caps removals at 1,000/run, and records bulk removals for `drive-sync` to raise `--max-delete`.
- **Private repos:** Exported files sync to Drive and restic—exclude anything that shouldn't live there.

<details>
<summary>One-time setup: GitHub project export</summary>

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

All backup timers ship enabled and skip cleanly until configured (`homelab-router-backup.service` gates on `/root/.ssh/config`; restic/gotohp gate on their encrypted credentials).

- **Vaultwarden dump (`homelab-vaultwarden-dump.timer`, 01:30):** Runs `sqlite3 .backup` as `vaultwarden` into `Apps/vaultwarden/dumps/db.sqlite3`, verifies `PRAGMA integrity_check`, and stamps `backup-succeeded`.
- **Router backups (`homelab-router-backup.timer`, 01:45):** SSHes to the router and AP (root's SSH aliases `router` and `wifi`), collects `sysupgrade -b` archives + release/board/package metadata into `/var/lib/homelab/backups/routers/<alias>/<stamp>` (keeping 3 locally), and alerts **urgent** if `nft list tables` lacks `inet fw4`. Devices without a firewall package (the AP, which bridges into the router) are skipped by design — the journal says "does not apply".
  - Unreachable devices are skipped; custom files must be listed in `/etc/sysupgrade.conf`; restore on a reflashed device with `sysupgrade -r`.
- **Restic (`homelab-restic-backup.timer`, 02:00; `homelab-restic-check.timer`, Sunday 05:00):** Backs up `/var/srv/data/Apps`, `/var/srv/data/Documents`, and `/var/lib/homelab` to the Backup Account's Drive (`Backups/`).
  - Excludes caches and `/usr/share/homelab/excludes/restic` (skipping live `vaultwarden/db.sqlite3*` in favor of the dump; Beszel's DB is snapshotted live). Keeps 7 daily, 4 weekly, 6 monthly snapshots; capped at 90 minutes.

<details>
<summary>One-time setup: restic</summary>

1. On your Mac, create a standalone rclone remote named `homelab` (type `drive`, scope **`drive.file`** — option 3, NOT full access) signed into the Backup Account (`<backup-account-email>`), then copy it to the server:
   ```bash
   rclone --config ~/rclone.conf config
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

The Oracle VM (documented in the private [oracle-vps](https://github.com/shivaism/oracle-vps) repository) runs two independent offsite jobs not managed or monitored by this server:

- **`repo-copy` (daily 03:00 UTC):** Pulls the raw encrypted restic repository from the Backup Account's Drive onto the VM (ciphertext only; VM has no restic password).
- **Google account mirrors (nightly):** One-way copy of the Main Account's Drive, Gmail, and Contacts into the Mirror Account (protecting Gmail/Contacts, which aren't in restic, and surviving loss of the Main Account).

The VM monitors itself and pings its own healthchecks.io heartbeat.

### Cold backup

Manual, unencrypted USB copy (`sudo cold-backup`) onto exFAT drives labeled `COLD-BACKUP` (readable on macOS/Windows/Linux with no software or restic password). Only the Vaultwarden dump is encrypted (by the master password on paper).

- **32 GB flash stick:** `sudo cold-backup` (`Apps/`, `Documents/`, `state/` — i.e. `/var/lib/homelab/`)
- **2 TB SSD:** `sudo cold-backup --photos` (adds `Photos/`; add `--verify` to checksum-verify the archive, ~1h)
- **Excludes (`/usr/share/homelab/excludes/cold-backup`):** live Vaultwarden & Beszel DBs, and `state/secrets/credential.secret` (so `.cred` files stay ciphertext until fetched from Vaultwarden).
- Refuses any volume containing unexpected top-level files; checksum-verifies the small set automatically; writes `RECOVER.txt` and `manifest.txt`; flushes & unmounts on success (leaves mounted + alerts on failure). Rotate the two drives on a roughly monthly calendar reminder.

<details>
<summary>One-time setup: formatting a new cold-backup drive</summary>

```bash
lsblk -d -o NAME,SIZE,MODEL,TRAN          # confirm TRAN=usb and size!
printf 'label: gpt\ntype=linux\n' | sudo sfdisk /dev/<usb-device>
sudo mkfs.exfat -L COLD-BACKUP /dev/<usb-device>1
sudo cold-backup --dry-run
sudo cold-backup                           # or: sudo cold-backup --photos --verify
```

</details>

### Recovery

> [!IMPORTANT]
> **Keep on paper in a safe:** restic repository password, Vaultwarden master password, and 2FA recovery codes (Google, registrar, Cloudflare). Keep Vaultwarden synced to a client device with `credential.secret` attached (binary attachment + SHA-256 recorded in notes).

**Rebuild sequence:**

1. **Install the OS and mount `/var/srv/data`:** Follow `Fresh installation` steps 1–3, then mount `/var/srv/data` (**do not run `mkfs.ext4`** if reusing an intact data disk).
2. **Restore `/var/lib/homelab/` and `credential.secret`:**
   - **From restic (preferred):** On your Mac, create a temporary `homelab` rclone config for the Backup Account (see *One-time setup: restic* step 1), copy it to the server as `/tmp/rclone.conf`, and restore using your paper restic password:
     ```bash
     sudo RCLONE_CONFIG=/tmp/rclone.conf restic -r rclone:homelab:Backups restore latest \
       --target / --include /var/lib/homelab
     sudo shred -u /tmp/rclone.conf
     ```
     Because the fresh install generated its own `/var/lib/systemd/credential.secret`, remove it so `homelab-creds-sync.service` copies the restored `/var/lib/homelab/secrets/credential.secret` into place cleanly instead of failing on divergence:
     ```bash
     sudo rm -f /var/lib/systemd/credential.secret
     sudo systemctl start homelab-creds-sync.service
     ```
   - **From cold backup (USB):** Cold backups exclude `credential.secret`. Extract `credential.secret` from Vaultwarden first (see below), copy `state/` to `/var/lib/homelab/`, install `credential.secret` with the restore commands below, and reboot.
3. **Restore `Apps/` and `Documents/`** (skip if reusing an intact data disk):
   - Restore `/var/srv/data/Apps` and `/var/srv/data/Documents` from restic (or USB).
   - For Vaultwarden, stop the service, restore the consistent dump with UID `902` ownership and SELinux context, then restart:
     ```bash
     sudo systemctl --user -M vaultwarden@ stop vaultwarden.service
     sudo install -o 902 -g 902 -m 0644 /var/srv/data/Apps/vaultwarden/dumps/db.sqlite3 \
       /var/srv/data/Apps/vaultwarden/db.sqlite3
     sudo restorecon -RF /var/srv/data/Apps/vaultwarden
     sudo systemctl --user -M vaultwarden@ start vaultwarden.service
     ```
   - If restoring `Documents/` on a fresh NVMe (no prior `/var/lib/drive-sync/` state), run the manual `drive-sync resync` command from *Drive sync* before enabling the sync timers.
4. **Restore `Photos/` and recreate host-only state outside `/var/lib/homelab/`:**
   - Restore `Photos/` from the cold-backup SSD (preferred) or Google Takeout (Main/Mirror Accounts). Gmail/Contacts recover from the Mirror Account.
   - Recreate host state not stored in `/var/lib/homelab/`: `sudo passwd shiva` (console break-glass), `smbpasswd` (`shiva`, `foldersync`, and `pixel`) + enable `smb.service` (`smb.service.d/homelab.conf` sets SELinux `samba_export_all_rw` automatically), `/root/.ssh/config` + symlink to `/var/lib/homelab/secrets/router_ed25519` (see *Router key*), and optional router NTP (`confdir /etc/chrony.d` in `/etc/chrony.conf` + `server <router-address> iburst prefer` in `/etc/chrony.d/homelab-router.conf`, then `sudo systemctl restart chronyd`).

**Opening Vaultwarden without the server:** Copy `Apps/vaultwarden/dumps/db.sqlite3` and `attachments/` into `./data` on any machine with Docker and run `docker run -d -p 8080:80 -v "$PWD/data:/data" vaultwarden/server:latest` — fastest way to retrieve `credential.secret`. Test a scratch restore every few months.

**Backing up `credential.secret` to Vaultwarden:**

```bash
# On server: stage and print SHA-256
sudo sha256sum /var/lib/systemd/credential.secret
sudo cp /var/lib/systemd/credential.secret /tmp/ && sudo chown shiva:shiva /tmp/credential.secret && sudo chmod 600 /tmp/credential.secret
```

```bash
# On Mac: copy, verify hash, upload as Vaultwarden attachment, then delete locally
scp homelab:/tmp/credential.secret . && shasum -a 256 credential.secret && rm ./credential.secret
```

```bash
# On server: shred staged copy
sudo shred -u /tmp/credential.secret
```

**Manual `credential.secret` restore onto a rebuilt server:**

```bash
sudo rm -f /var/lib/homelab/secrets/credential.secret
sudo install -m 400 ./credential.secret /var/lib/systemd/credential.secret
sudo systemctl start homelab-creds-sync.service
```

---

## Photos

The server's `/var/srv/data/Photos/YYYY/MM/` is the permanent archive. A dedicated **Pixel XL** (unlimited original-quality Google Photos uploads; kept on a restricted network as an EOL Android device) backs up to the Main Account, while `gotohp` uploads the archive weekly to the Mirror Account.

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
3. **Ingest:** `homelab-photos-ingest.timer` runs hourly (or manually: `sudo photos-ingest [--dry-run]`). Index an existing archive first with `sudo photos-index [--dry-run] [--verify]`.
4. **Pixel XL backup:** Pull `Outbox` via FolderSync, wait until Google Photos shows the batch backed up in the Main Account (compare counts), then run **Free Up Space** (FolderSync clears `Outbox` on its next run). Keep the Pixel XL on a restricted network.

**Key behavior & isolation:**

- **Shared rules (`photos_common.py`):** Non-media files, dotfiles, symlinks, subfolders, and files modified in the last minute are skipped. Camera originals with usable EXIF dates (`DateTimeOriginal`/`CreateDate`/`MediaCreateDate`, 1990–2099) file automatically; WhatsApp (`IMG/VID-YYYYMMDD-WA*`) and WeChat (`mmexport*`) files always require review.
- **Duplicates & safety:** Deduplicated by original pre-review SHA-256 against `manifest` (verifying the archived copy on disk hasn't been modified over Samba). Outbox receives copies (not hard links). All three tools share `.ingest.lock` and run unprivileged as `photos` (`photos-review` mounts `Photos/` read-only; `photos-ingest` runs with `PrivateNetwork=yes` and isolated `HOME=/nonexistent`).
- **Thumbnails & config:** `vipsthumbnail` for images, `ffmpegthumbnailer` for supported videos, cached in `/var/cache/photos-review/` (pruned after 30 days). Optional overrides (`PHOTOS_REVIEW_BIND`, `PHOTOS_REVIEW_HOSTS`) go in `/var/lib/homelab/config/photos-review.env`.
- **Missing files / audits:** Re-copy missing batches from `Photos/YYYY/MM/` to `Scratch/Photos/Outbox/`. Periodically audit Google Photos via [Google Takeout](https://takeout.google.com).

### Google Photos upload (gotohp)

Uploads `/var/srv/data/Photos/` weekly to the Mirror Account using [gotohp-cli](https://github.com/xob0t/gotohp) as the `gotohp` user (read-only archive access, encrypted config decrypted into RAM per run).

- **Updates:** Image ships `/usr/bin/gotohp-cli`; `homelab-gotohp-update.timer` (Tuesday 05:00) installs newer releases into `/var/lib/gotohp/bin/` (verified by `SHA256SUMS.txt` only — upstream is unsigned). Both image builds and the updater require a release and its assets to be at least 7 days old (`GOTOHP_MIN_AGE_DAYS=7`) before adopting them, holding on the current binary while newer releases cool down and rolling back if the installed release is yanked.
- **Ledger & probes:** `homelab-gotohp-upload.timer` (Tuesday 05:30) keeps a stat ledger (`/var/lib/gotohp/state/upload-ledger`) of confirmed files so quiet weeks take minutes. Each incremental run re-offers 24 ledgered files as a low-rate hash-check probe (recorded in `last-probe-skip`).
- **Run cap:** Because Google throttles sustained feeds after ~30 minutes (480 req/min quota), every run stops feeding cleanly after 25 minutes (`GOTOHP_UPLOAD_RUN_CAP_MINUTES`, `0` disables) and drains large backlogs across runs.
- **Manual full walk:** Remove `/var/lib/gotohp/state/last-full-walk` (and set `GOTOHP_UPLOAD_RUN_CAP_MINUTES=0` in a drop-in to walk everything in one run).
- **Visibility:** Logs 5-minute heartbeats to the journal, writes live progress/outcome to `/var/lib/gotohp/state/upload-status.json` (monitored by `homelab-health` for 3h stalls and included in the weekly digest alongside archive-deletion and mirror-deletion counts), and keeps per-file errors in `last-errors.log`.

<details>
<summary>One-time setup: gotohp</summary>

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

Core web services run as rootless Podman quadlets (auto-updated daily with `Notify=healthy` rollback protection) behind Caddy, alongside the native `photos-review` systemd service.

### Caddy

Rootless container (`caddy`, UID 901, `Network=host` for real client IPs) serving `*.shiva.co` with a Cloudflare DNS-01 wildcard cert, HSTS/security headers, and `admin off` (read-only health endpoint on `127.0.0.1:2020/health`). Every external site below is restricted to LAN and VPN clients (`@home`); only paths explicitly allowed in Caddy's loopback tunnel origin (`http://127.0.0.1:8081`, currently `vault.shiva.co` client API paths `/api/*`, `/identity/*`, `/notifications/*`, `/icons/*`, `/attachments/*`, `/sends/*`, `/events/*`, `/.well-known/*`, `/alive`) are served to the local [Cloudflare Tunnel](#cloudflare-tunnel).

| Site | Upstream | Notes |
|---|---|---|
| `vault.shiva.co` | `127.0.0.1:8000` | Vaultwarden |
| `photos.shiva.co` | `127.0.0.1:8765` | `photos-review` |
| `wifi.shiva.co` | `http://AP_ADDRESS` | Access point admin |
| `router.shiva.co` | `https://ROUTER_ADDRESS` | Router admin |
| `dashboard.shiva.co` | `127.0.0.1:8090` | Beszel hub |

<details>
<summary>One-time setup: Caddy</summary>

1. Create a Cloudflare API token (*Zone → DNS → Edit* for `shiva.co`) and encrypt it:
   ```bash
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host \
     --name=cloudflare_token - /var/lib/homelab/secrets/cloudflare_token.cred && unset TOKEN
   ```
2. Decrypt the token, edit the allow-list (fails closed to loopback until edited), and set the router and AP addresses (bare IPs, no scheme or port):
   ```bash
   sudo systemctl restart homelab-caddy-creds.service
   sudoedit /var/lib/homelab/config/caddy-allowed.caddyfile
   sudoedit /var/lib/homelab/config/caddy.env
   ```
   Example `/var/lib/homelab/config/caddy-allowed.caddyfile`:
   ```caddyfile
   (home_networks) {
       @home remote_ip <main-vlan>/24 <vpn-client-subnet>/24 <homelab-vlan>/24 <ap-mgmt-subnet>/24
   }
   ```
   Example `/var/lib/homelab/config/caddy.env` (bare IP addresses only):
   ```env
   ROUTER_ADDRESS=<router-address>
   AP_ADDRESS=<ap-address>
   ```
3. Re-run `homelab-caddy-config.service` (ensures `caddy` UID 901 owns `caddy-allowed.caddyfile` for `:ro,z` relabeling), then restart and verify Caddy:
   ```bash
   sudo systemctl restart homelab-caddy-config.service
   sudo systemctl --user -M caddy@ restart caddy.service && sudo systemctl --user -M caddy@ status caddy.service
   ```

</details>

### Vaultwarden

Rootless container (`vaultwarden`, UID 902, isolated network namespace publishing `127.0.0.1:8000:8000`). State lives in `/var/srv/data/Apps/vaultwarden`. Admin page is disabled (no `ADMIN_TOKEN`). `vaultwarden-signups` checks `/var/srv/data` is mounted (failing closed if not) and automatically sets `SIGNUPS_ALLOWED=false` once the first user exists. Bitwarden mobile/desktop apps and browser extensions sync off-VPN through the homelab's API-only [Cloudflare Tunnel](#cloudflare-tunnel), while the browser web vault requires LAN or WireGuard.

<details>
<summary>One-time setup: Vaultwarden account creation</summary>

1. Restart Vaultwarden (`sudo systemctl --user -M vaultwarden@ restart vaultwarden.service`), open `https://vault.shiva.co`, create your account (`<your-email>`), and enable 2FA immediately.
2. Restart again to lock signups and verify: `sudo cat /run/user/902/vaultwarden-signups.env` → `SIGNUPS_ALLOWED=false`.

</details>

### Beszel

Host metrics and systemd service monitoring for the server, router, and AP alongside `homelab-health`. The hub runs as rootless container `beszel` (UID 903, `127.0.0.1:8090`, served at `dashboard.shiva.co`); the server runs `beszel-agent.service` (native binary as root for SMART metrics, active/failed systemd unit status, and recent `journalctl` logs; SSH bound to `127.0.0.1:45876`). By default, all active and failed systemd units appear in the UI; optionally set `SERVICE_PATTERNS="homelab-*,..."` in `/var/lib/homelab/config/beszel-agent.env` to filter the list.

<details>
<summary>One-time setup: Beszel (hub, server agent, and OpenWrt router and AP agents)</summary>

1. Open `https://dashboard.shiva.co` immediately and create the admin account.
2. **Server agent:** Click **Add System** to get `KEY` and `TOKEN`, then on the server:
   ```bash
   echo 'KEY="<public-key>"' | sudo tee /var/lib/homelab/config/beszel-agent.env
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host \
     --name=beszel_token - /var/lib/homelab/secrets/beszel_token.cred && unset TOKEN
   sudo systemctl start beszel-agent.service
   ```
3. **Router and AP agents (OpenWrt 25.12, `aarch64`):**
   ```sh
   cd /tmp
   tag="$(wget -qO- https://api.github.com/repos/henrygd/beszel/releases/latest | jsonfilter -e '@.tag_name')"
   base="https://github.com/henrygd/beszel/releases/download/${tag}"
   wget -qO sums.txt "${base}/beszel_${tag#v}_checksums.txt"
   wget -qO agent.tar.gz "${base}/beszel-agent_linux_arm64.tar.gz"
   grep 'beszel-agent_linux_arm64.tar.gz$' sums.txt | sed 's#beszel-agent_linux_arm64.tar.gz$#agent.tar.gz#' | sha256sum -c -
   tar -xzf agent.tar.gz beszel-agent && mv beszel-agent /usr/bin/beszel-agent
   ```
   - Create `0600` `/etc/beszel-agent.env` with `KEY`, `TOKEN`, `HUB_URL="https://dashboard.shiva.co"`, and `FILESYSTEM="ubiblock0_2"` (OpenWrt rootfs device; adjust if your board differs).
   - Create `0755` `/etc/init.d/beszel-agent` (`USE_PROCD=1`, `START=99`, sourcing `/etc/beszel-agent.env`, running `/usr/bin/beszel-agent` with `LISTEN=127.0.0.1:45876`, `respawn`). Binding to loopback is intentional: the agent connects outbound to `HUB_URL` over WebSocket.
   - Add `/usr/bin/beszel-agent`, `/etc/beszel-agent.env`, `/etc/init.d/beszel-agent`, `/etc/crontabs/root` to `/etc/sysupgrade.conf`.
   - Add `[ -x /usr/bin/beszel-agent ] && /etc/init.d/beszel-agent enable && /etc/init.d/beszel-agent start` to `/etc/rc.local`.
   - Add weekly update cron to `/etc/crontabs/root`: `0 4 * * 0 /usr/bin/beszel-agent update && /etc/init.d/beszel-agent restart` and restart `cron`.
   - Enable "system down" alerts for both the router and AP in the Beszel UI and verify `wget -qO- https://dashboard.shiva.co` isn't 403 (confirming Caddy allows the device's IP).

</details>

### Cloudflare Tunnel

Rootless container (`cloudflared`, UID 904, `Network=host`) making an outbound connection to Cloudflare edge using decrypted credentials prepared by `homelab-cloudflared-creds.service` (`cloudflared-prepare`) and routing allowed paths from `/usr/share/homelab/cloudflared/ingress.yml` to Caddy's loopback origin (`http://127.0.0.1:8081`). Nothing runs until `/var/lib/homelab/secrets/cloudflared.json.cred` is enrolled; once enrolled, `homelab-health` probes `https://vault.shiva.co/alive` through Cloudflare's edge every hour.

To expose another homelab service through this tunnel later (keeping the same encrypted credentials and tunnel):

1. Add a `handle @<service>` block inside `http://:8081` in `rootfs/usr/share/homelab/caddy/Caddyfile`.
2. Add the matching `hostname` (and optional `path` regex) rule targeting `http://127.0.0.1:8081` above `- service: http_status:404` in `rootfs/usr/share/homelab/cloudflared/ingress.yml`.
3. Create the DNS CNAME (`cloudflared tunnel route dns homelab <service>.shiva.co`) and leave the router without a `server=/<service>.shiva.co/...` override so LAN and VPN clients continue hitting Caddy directly.

<details>
<summary>One-time setup: Cloudflare Tunnel</summary>

1. From your workstation (`brew install cloudflared`), log in to Cloudflare, create the tunnel, and point `vault.shiva.co` at it:
   ```bash
   cloudflared tunnel login
   cloudflared tunnel create homelab
   cloudflared tunnel route dns homelab vault.shiva.co
   ```
2. Stream `~/.cloudflared/<tunnel-id>.json` over SSH directly into `systemd-creds encrypt` and start the units:
   ```bash
   ssh shiva@homelab.local '
     sudo systemd-creds encrypt --with-key=host --name=cloudflared.json \
       - /var/lib/homelab/secrets/cloudflared.json.cred &&
     sudo systemctl restart homelab-cloudflared-creds.service &&
     sudo systemctl --user -M cloudflared@ restart cloudflared.service
   ' < ~/.cloudflared/<tunnel-id>.json
   ```
3. Verify readiness: `curl -fsS http://127.0.0.1:20241/ready`.

</details>

---

## SSH access

`rootfs/etc/ssh/sshd_config.d/10-homelab.conf` enforces key-only auth, `PermitRootLogin no`, `X11Forwarding no`, `AllowUsers shiva agent`, and reads keys from `/usr/share/homelab/ssh/authorized_keys/%u` (managed in git). `shiva` has passwordless `sudo` via `rootfs/etc/sudoers.d/shiva`; `shiva`'s local password is only for physical console login (keyboard + monitor) as the break-glass fallback if SSH is unavailable.

> [!WARNING]
> Always test SSH config or key changes from a second terminal before closing your active session.

### Managing keys

- **Add/remove a device:** Generate `ssh-keygen -t ed25519 -C "<device-name>" -f ~/.ssh/homelab`, add/delete the single `.pub` line in `rootfs/usr/share/homelab/ssh/authorized_keys/shiva`, merge, upgrade, and reboot.
- **Emergency revoke (before reboot):**
  ```bash
  sudo bootc usr-overlay
  sudoedit /usr/share/homelab/ssh/authorized_keys/shiva
  sudo systemctl restart sshd
  ```
  Then merge the removal and upgrade so it persists past reboot.
- **Verify policy:** `sudo sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|authorizedkeysfile|allowusers) '`

### Router key

Service key `/var/lib/homelab/secrets/router_ed25519` (root `0600`, no passphrase, backed up by restic) for automated router backups and manual `sudo ssh router` / `sudo ssh wifi`.

<details>
<summary>One-time setup: router and AP SSH key</summary>

1. Generate the key on the server and link it into `/root/.ssh/`:
   ```bash
   sudo ssh-keygen -t ed25519 -N "" -C "homelab-router-backup" -f /var/lib/homelab/secrets/router_ed25519
   sudo install -d -m 700 /root/.ssh
   sudo ln -s /var/lib/homelab/secrets/router_ed25519 /root/.ssh/router_ed25519
   sudo cat /var/lib/homelab/secrets/router_ed25519.pub
   ```
2. Append the `.pub` line to `/etc/dropbear/authorized_keys` on both the router and AP (no `from=` option — dropbear rejects it).
3. Create `/root/.ssh/config` (`0600`) with both aliases:
   ```sshconfig
   Host router
       HostName <router-address>
       User root
       IdentityFile /root/.ssh/router_ed25519
       BatchMode yes
       StrictHostKeyChecking accept-new

   Host wifi
       HostName <ap-address>
       User root
       IdentityFile /root/.ssh/router_ed25519
       BatchMode yes
       StrictHostKeyChecking accept-new

   # Optional: lets weekly homelab-digest read /run/vm-health/security.txt on the Oracle VM.
   Host oracle-status
       HostName vpn.shiva.co
       User homelab-status
       IdentityFile /var/lib/homelab/secrets/router_ed25519
       IdentitiesOnly yes
       StrictHostKeyChecking accept-new
   ```
4. Test and pin both host keys in `/root/.ssh/known_hosts`:
   ```bash
   sudo ssh router true && sudo ssh wifi true && echo ok
   ```

</details>

- **Revoke:** Delete the public key from both the router and AP's `/etc/dropbear/authorized_keys` first, then delete the private key.

### Automation account

`agent` (UID 1001) is a read-only inspection account with SSH forwarding disabled (`Match User agent` + key restrictions). `rootfs/etc/sudoers.d/agent` permits only validated wrappers (`/usr/libexec/homelab/agent-status`, `/usr/libexec/homelab/agent-journal`), read-only `bootc status`, and `NOEXEC` `smartctl` commands. Revoke by removing its key and dropping it from `AllowUsers`.

---

## Monitoring and maintenance

### Monitoring and alerts

- **Delivery (`homelab-notify`):** Logs every alert to the journal, sends all priorities to ntfy, and emails `urgent`/`high`/`default` alerts via Gmail SMTP (`msmtp`).
- **Health checks (`homelab-health.timer`):** Runs hourly, repeats active alerts daily, writes `/var/lib/homelab-health/status.txt` (combined with a 7-day `Security` summary — Vaultwarden auth failures, homelab SSH/Samba/`sudo` failures + SSH logins, router local auth bans, and optional `oracle-status` VM metrics — and emailed Thursdays by `homelab-digest.timer`), and pings healthchecks.io.
- **Noise control:** Probes and cert reads require 3 consecutive hourly failures before alerting; disk usage has 2% hysteresis (alerts >80%, clears ≤78%). Monitoring never triggers greenboot rollbacks.

| Alert | Priority | Source |
|---|---|---|
| Backup missing/stale (>26h), SMART health failed, unit failed, probe down 3h, upgrade failed | `urgent` | `homelab-health`, `homelab-upgrade-verify` |
| Router firewall (`inet fw4`) missing; greenboot failed (reported next boot) | `urgent` | `router-backup`, `/etc/greenboot/red.d` |
| SMART warning; disk >80%; data disk unmounted; cert ≤14d/unreadable; inbox >7d; GitHub export >26h; gotohp stalled ≥3h; ≥5 Vaultwarden or ≥3 local auth failures in 1h | `high` | `smartd`, `homelab-health` |
| Photo upload failed; cold backup failed | `high` | `gotohp-upload` / `gotohp-upload-notify`, `cold-backup` |
| Booted image changed, upgrade applied, weekly digest (`Weekly Report (dd-mmm)`) | `default` | `homelab-boot-report`, `homelab-upgrade-verify`, `homelab-digest` |
| Photo upload finished; `gotohp` updated / update failed; cold backup finished (ntfy only) | `low` | `gotohp-upload`, `gotohp-update`, `cold-backup` |

Add backups to `/usr/share/homelab/health/expected-backups` (calling `backup-succeeded <name>`) and HTTP probes to `/usr/share/homelab/health/probes` (includes `caddy-health`, `vaultwarden`, `beszel-hub`, and `internet`).

<details>
<summary>One-time setup: ntfy, healthchecks.io, and Email alerts</summary>

1. Configure ntfy and healthchecks.io (60m period, 30m grace):
   ```bash
   echo '<ntfy-topic>' | sudo tee /var/lib/homelab/alerting/ntfy-topic
   echo 'https://hc-ping.com/<hc-uuid>' | sudo tee /var/lib/homelab/alerting/healthchecks-url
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

- **Scheduled SMART tests (`rootfs/etc/smartd.conf`):** Runs daily 04:00 tests (short Mon–Sat, long Sun), warns on 4°C temperature jumps or 50°C/60°C thresholds (`-W 4,50,60`), and queues alerts via `smart-notify` for `homelab-smart-alert.path` (`smart-alert-send`, keeping `smartd` inside its `fsdaemon_t` SELinux sandbox).
- **Presence checks:** `homelab-health` verifies every drive in `/usr/share/homelab/health/expected-drives` (`/dev/nvme0`, `/dev/disk/by-label/data`) is present and passing.
- **New-drive burn-in:** Before storing data on a new drive, start an asynchronous long test (`sudo smartctl -t long /dev/sda`), verify completion with `sudo smartctl -l selftest /dev/sda`, and inspect `sudo smartctl -x /dev/nvme0` / `/dev/sda`.

### Scheduled tasks

All times in server local time (KST, UTC+9). `homelab-drive-watch.service` runs continuously. Inspect with `systemctl list-timers --all`.

| Time | Unit | Notes |
|---|---|---|
| Every minute | `homelab-drive-changes.timer` | Polls Drive Changes API; triggers `homelab-drive-sync.path` (ships disabled) |
| Hourly | `homelab-drive-sync.timer` | Drive bisync backstop (ships disabled) |
| Hourly (+5m post-boot) | `homelab-health.timer` | Health checks, alerts, status snapshot, heartbeat |
| Hourly | `homelab-photos-ingest.timer` | Ingests dated photos (also triggered on demand via `homelab-photos-ingest.path`) |
| Daily (~00:30) | `logrotate.timer` | System log rotation |
| Daily | `podman-auto-update.timer` | Global user auto-update for Caddy, Vaultwarden, and Beszel |
| Daily 01:30 | `homelab-vaultwarden-dump.timer` | Consistent SQLite dump before restic |
| Daily 01:45 | `homelab-router-backup.timer` | Router and AP `sysupgrade` snapshots before restic |
| Daily 02:00 | `homelab-restic-backup.timer` | Restic backup + prune (90m cap, finishes by 03:30) |
| Daily 03:40 | `github-export.timer` | GitHub repo export (ships disabled) |
| Daily 04:00 | `smartd.service` | SMART self-tests (short Mon–Sat, long Sun) |
| Sun 05:00 | `homelab-restic-check.timer` | Weekly restic repository integrity verify |
| Mon ~01:00 | `fstrim.timer` | Weekly SSD trim |
| Tue 05:00 | `homelab-gotohp-update.timer` | Weekly `gotohp-cli` update check |
| Tue 05:30 | `homelab-gotohp-upload.timer` | Weekly Mirror Account photo archive upload |
| Thu 04:00 (+0–10m) | `bootc-fetch-apply-updates.timer` | Weekly unattended OS upgrade (~2h after Wed 17:00 UTC CI rebuild) |
| Thu 19:00 | `homelab-digest.timer` | Emails weekly status summary |

### Upgrades

```bash
sudo homelab-upgrade              # verify :stable amd64 digest, stage, finalize, 10s countdown, reboot
bootc status                      # current, staged, and rollback deployments
sudo bootc rollback               # roll back to previous deployment (then reboot)
sudo bootc switch ghcr.io/shivaism/homelab-os:sha-<good-commit>   # pin a known-good build
```

`homelab-upgrade` compares `:stable`'s amd64 manifest digest with the staged digest (from `bootc status --json`), finalizes early (`ostree admin finalize-staged` while `/boot` is writable), ensures pending is index 0, records the expected digest for `homelab-upgrade-verify`, and reboots after a 10s countdown (`Ctrl-C` cancels while leaving the upgrade queued; `MISMATCH` never reboots).

**Automatic upgrades:**

- `rootfs/etc/systemd/system/bootc-fetch-apply-updates.timer` (full unit replacement — don't add a drop-in `OnCalendar=`) runs `homelab-upgrade --unattended` every Thursday at 04:00 KST. Reboots only if `:stable` changed.
- **`boot.automount` is masked** (`/dev/null`) to prevent idle unmounts from breaking OSTree `/boot` remounts ([upstream issue #86](https://github.com/cgwalters-forge/tracker/issues/86)). Verify with `findmnt /boot` (ext4, not autofs).
- **Greenboot rollback:** `rootfs/etc/greenboot/check/required.d/` checks `sshd`, `chronyd`, and `photos-review` (when data disk mounted), rolling back automatically on persistent boot failure. Pause auto-upgrades with `sudo systemctl disable --now bootc-fetch-apply-updates.timer`.

---

## Image builds and signing

- **OS builds (`build.yml`):** Tracks `quay.io/fedora/fedora-bootc:latest` (weekly rebuild Wed 17:00 UTC). `scripts/image-fingerprint.sh` hashes files, modes, ownership, symlinks, and RPMs against `org.homelab.image-fingerprint` on `:stable` and skips publishing unchanged images (override via `workflow_dispatch` `force=true`). Docs, tests, and lint-only changes skip OS builds.
- **Caddy & lint (`build-caddy.yml`, `lint.yml`):** `Caddyfile` is validated in `lint.yml`; `build-caddy.yml` rebuilds `caddy-cloudflare` monthly or on `containers/caddy/**` changes.
- **Gates & notifications:** `scripts/smoke-test.sh` gates every publish, and `scripts/package-diff.sh` prints package diffs in the job summary. Optional `NTFY_TOPIC` repo secret sends publish notifications.
- **Signing:** Both `homelab-os` and `caddy-cloudflare` are signed by digest with cosign v2 (`COSIGN_PRIVATE_KEY` / `COSIGN_PASSWORD` secrets; public key at `rootfs/etc/containers/homelab-image-signing.pub`). `rootfs/etc/containers/policy.json` rejects unlisted images, requires signatures for our images, and explicitly allows unsigned official `vaultwarden/server`, `henrygd/beszel`, and `cloudflare/cloudflared`.
  ```bash
  cosign verify --key rootfs/etc/containers/homelab-image-signing.pub ghcr.io/shivaism/homelab-os:stable
  cosign verify --key rootfs/etc/containers/homelab-image-signing.pub ghcr.io/shivaism/caddy-cloudflare:latest
  ```
- **Key rotation (two-step to avoid locking out the running server):**
  1. Generate a new key pair (`cosign generate-key-pair`), commit the new `.pub` alongside the old one (or trust both keys temporarily in `rootfs/etc/containers/policy.json`), push to `main`, and upgrade the server so it trusts both keys.
  2. Update `COSIGN_PRIVATE_KEY` / `COSIGN_PASSWORD` in GitHub secrets, switch `policy.json` to the new key, push to `main` (re-signs `homelab-os`), and manually trigger `build-caddy.yml` via `workflow_dispatch` (pushing `policy.json` does not trigger `build-caddy.yml`) so `caddy-cloudflare:latest` re-signs with the new key too.

---

## Network, DNS and routing

Real addresses live privately in `~/Projects/network-topology/network-values.md` (stored on the server's `Documents` share; never commit them): `<router-address>`, `<server-address>`, `<ap-address>`, `<oracle-address>`, `<vpn-client-subnet>`.

### Topology

- **OpenWrt router** handles VLAN routing (`main`, `homelab`, `IoT`, `guest`, `ap-mgmt`), DHCP/DNS, and firewalling (the server has no host firewall). No inbound WAN ports are opened on the home router; interactive VPN remote access enters through the Oracle VM (`oracle-vps`) over `wg-home`, while allowed public service endpoints (currently `vault.shiva.co` client API sync) connect outbound from the homelab server via its Cloudflare Tunnel.
- **WireGuard VPN** terminates on the Oracle VM (`oracle-vps`) and tunnels into the router (`vpn` interface, with `route_allowed_ips` set). Clients keep `<vpn-client-subnet>` source IPs; router allows VPN → homelab only for DNS, HTTPS, Samba (TCP 445), and laptop SSH.
- **Wi-Fi AP** sits on its management VLAN, reachable by the server via the router (`AP_ADDRESS`).

### DNS

| Name | Answered by | Result |
|---|---|---|
| `*.shiva.co` | Router (`address='/shiva.co/<server-address>'`) | `<server-address>` (no public wildcard in Cloudflare) |
| `vault.shiva.co` | Router locally (`<server-address>`); Cloudflare tunnel CNAME off-VPN | Split-horizon: direct LAN/VPN locally, API-only tunnel off-VPN |
| `vpn.shiva.co` | Router `server=` → Cloudflare CNAME → `oracle.shiva.co` | `<oracle-address>` |
| Other public names | Router `server=` → Cloudflare | Public record |

Every public `shiva.co` name that should bypass `<server-address>` locally needs **both** a Cloudflare record and a `server=/<name>/127.0.0.1#5453` line on the router (`127.0.0.1#5453` is `https-dns-proxy`, the router's DNS-over-HTTPS upstream; without the `server=` line, `address='/shiva.co/...'` routes it to the server). Do **not** add a `server=/vault.shiva.co/...` line on the router so LAN and VPN clients hit `<server-address>` directly.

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
