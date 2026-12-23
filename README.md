# homelab-os

Immutable operating system for my homelab server, built as a [bootc](https://containers.github.io/bootc/) image on [Fedora bootc](https://docs.fedoraproject.org/en-US/bootc/) and published to GitHub Container Registry (`ghcr.io/shivaism/homelab-os:stable`).

## Contents

- [Overview](#overview) — [Repository Layout](#repository-layout)
- [Installation](#installation) — [Install Steps](#install-steps) · [Post-Install Setup](#post-install-setup)
- [Storage](#storage) — [Data Disk](#data-disk) · [Host State](#host-state) · [Network Shares](#network-shares)
- [Backups](#backups) — [Google Accounts](#google-accounts) · [GitHub Export](#github-export) · [Drive Sync](#drive-sync) · [Nightly Backups](#nightly-backups) · [Offsite Mirror](#offsite-mirror) · [Cold Backup](#cold-backup) · [Recovery](#recovery)
- [Photos](#photos) — [Review and Ingest](#review-and-ingest) · [Google Photos Upload](#google-photos-upload)
- [Services](#services) — [Caddy](#caddy) · [Vaultwarden](#vaultwarden) · [Karakeep](#karakeep) · [Miniflux](#miniflux) · [Beszel](#beszel) · [Cloudflare Tunnel](#cloudflare-tunnel)
- [SSH Access](#ssh-access) — [Admin Keys](#admin-keys) · [Router Key](#router-key) · [Automation Account](#automation-account)
- [Monitoring](#monitoring) — [Alerts](#alerts) · [Drive Health](#drive-health) · [Scheduled Tasks](#scheduled-tasks)
- [Maintenance](#maintenance) — [Upgrades](#upgrades) · [Image Builds](#image-builds)
- [Network](#network) — [Topology](#topology) · [DNS](#dns) · [Host Firewall](#host-firewall) · [Runbooks](#runbooks)

---

## Overview

`homelab-os` defines the entire operating system for my home server in git: base packages, systemd services and timers, rootless Podman quadlets, SSH and `sudo` policy, and the scripts that run daily operations. On a single box, it hosts core services (Vaultwarden, Karakeep, Miniflux, Beszel, Caddy, and Cloudflare Tunnel), manages the permanent photo archive and Google Photos upload pipeline, serves LAN shares over Samba, monitors host and router health, and runs nightly backups across Google Drive, GitHub, OpenWrt devices, and offline USB media.

Building the host as an immutable `bootc` container image eliminates configuration drift and makes rebuilds predictable:

- **Declarative, tested changes:** Every OS and service change goes through git, CI linting, container smoke tests, a QEMU boot test, and Cosign signing before reaching the server.
- **Atomic upgrades and rollback:** Weekly updates stage and apply as whole OSTree deployments, and `greenboot` automatically rolls back to the previous image if a boot check fails (including Vaultwarden and Caddy not answering).
- **Clean state separation:** Because the OS itself is stateless, recovering from a failed boot drive only requires installing `:stable` and restoring `/var/lib/homelab/` and `/var/srv/data/`.

Because this repository and its published image are **public**, neither contains secrets, passwords, private keys, or real IP addresses. Real LAN and WAN addresses live in the private `network-topology` repository.

- **In the image:** packages, systemd units, rootless quadlets, `sshd` policy, authorised public keys, and service users (`rootfs/usr/lib/sysusers.d/homelab.conf`).
- **On the host only:** console break-glass and Samba passwords, encrypted `systemd-creds` secrets (`/var/lib/homelab/secrets/`), alerting config, network allow-lists, and data disk contents.

### Repository Layout

On the running system, `/usr/libexec/homelab/` holds unit-run scripts, `/usr/bin/` holds interactive commands and third-party binaries, `/usr/lib/homelab/` holds shared Python modules, and `/usr/share/homelab/` holds static image data.

| Path | Purpose |
|---|---|
| `Containerfile` | Base OS (`fedora-bootc:latest`), packages, enabled units, third-party binaries, and `/usr/bin/homelab-upgrade` symlink |
| `containers/caddy/` | Custom `caddy-cloudflare` image (`xcaddy` + Cloudflare DNS plugin) |
| `rootfs/usr/lib/sysusers.d/homelab.conf` | All accounts (including `shiva`) created at boot — never add users with `useradd` in `Containerfile` (bootc preserves local `/etc/passwd`) |
| `rootfs/usr/lib/tmpfiles.d/` | Boot-time directories, including `/var/lib/homelab/` |
| `rootfs/usr/lib/sysctl.d/` | Lowers `net.ipv4.ip_unprivileged_port_start` to 80 so rootless services can bind low ports |
| `rootfs/etc/ssh/`, `rootfs/usr/share/homelab/ssh/authorised_keys/` | `sshd` policy and per-user public keys |
| `rootfs/etc/sudoers.d/` | Passwordless admin sudo (`shiva`) and read-only automation rules (`agent`) |
| `rootfs/etc/containers/` | Cosign signature policy, public key, and rootless quadlets (`caddy`, `vaultwarden`, `beszel`, `cloudflared`, `karakeep`, `miniflux`) |
| `rootfs/etc/greenboot/` | Boot health checks that roll back failed upgrades, and the boot-OK marker hook the CI boot test waits for |
| `rootfs/etc/sysconfig/nftables.conf` | Host input firewall (`table inet homelab`): second layer behind the router |
| `rootfs/etc/systemd/system/` | All units, timers, path triggers, `var-srv-data.mount`, and masked `boot.automount` |
| `rootfs/etc/systemd/user/` | User units and timers for rootless container accounts (`podman-image-prune.service`, `podman-image-prune.timer`) |
| `rootfs/etc/samba/smb.conf` | SMB3 shares (`Photos`, `Scratch`, `Outbox`) |
| `rootfs/usr/libexec/homelab/` | Unit helper scripts for backups, sync, photos, monitoring, credentials, and upgrades (`lib.sh`, `agent-*`, `homelab-*`, etc.) |
| `rootfs/usr/bin/` | Interactive CLIs: `cold-backup`, `photos-ingest`, `photos-index` |
| `rootfs/usr/lib/homelab/photos_common.py` | Shared photo rules, EXIF batching, and JSONL helpers |
| `rootfs/usr/share/homelab/` | `caddy/Caddyfile`, `cloudflared/ingress.yml`, `container-users` (the rootless container users roster: UID, name, subordinate-ID start), `excludes/`, `health/`, `mail/msmtprc.example`, `photos-review/` UI |
| `.github/workflows/`, `scripts/` | CI build, lint, Caddy, and `keepalive.yml` workflows, `.github/renovate.json`, `.github/dependabot.yml`, fingerprinting, package diffs, smoke and QEMU boot tests, image promotion, `install-cosign.sh`, `sign-image.sh`, and unit tests (`test-install-cosign.sh`, `test-greenboot.sh`, etc.) |

---

## Installation

Assumes an Intel J6412 with a 256 GB NVMe (OS target) and a 2 TB SATA SSD (data disk). Ensure all admin SSH public keys are merged into `rootfs/usr/share/homelab/ssh/authorised_keys/shiva` before installing.

### Install Steps

1. **Boot a Fedora Workstation live USB** and install Podman if missing (`sudo dnf install -y podman`).
2. **Install to the NVMe** — double-check `lsblk -o NAME,SIZE,MODEL` so you do not wipe the SATA SSD:
   ```bash
   sudo podman run --rm --privileged --pid=host \
     -v /dev:/dev -v /var/lib/containers:/var/lib/containers \
     --security-opt label=type:unconfined_t \
     ghcr.io/shivaism/homelab-os:stable \
     bootc install to-disk /dev/<nvme-device>
   ```
3. **First boot:**
   - Remove the live USB and SSH in as `shiva` (root login is off and `sudo` is passwordless; examples below assume a local `~/.ssh/config` alias `homelab` pointing to `shiva@<server-address>`).
   - Verify `bootc status` tracks `:stable`.
   - Set `shiva`'s console break-glass password with `sudo passwd shiva`, and store it in Vaultwarden once set up.
4. **Format and mount the data disk:**

   > [!WARNING]
   > **Destructive step:** Skip `mkfs.ext4` if you are reusing an existing data disk (e.g., during an NVMe-only rebuild). Only run `systemctl start var-srv-data.mount homelab-data-dirs.service`.

   ```bash
   lsblk -o NAME,SIZE,MODEL,LABEL
   sudo mkfs.ext4 -L data /dev/disk/by-id/<sata-ssd-id>   # brand-new disk ONLY
   sudo systemctl start var-srv-data.mount homelab-data-dirs.service
   findmnt /var/srv/data && ls -l /var/srv/data /var/srv/data/Photos
   ```
5. **Verify the signature policy:** The first pull must succeed, and the second must fail with a policy error:
   ```bash
   sudo podman pull ghcr.io/shivaism/caddy-cloudflare:latest
   sudo podman pull docker.io/library/alpine:latest
   ```

### Post-Install Setup

Enabled units gate cleanly until their credentials or config exist, while `smb.service`, `homelab-drive-sync.timer`, and `github-export.timer` ship disabled until enabled during setup. Configure components in this order:

1. [Drive Health](#drive-health) — run initial long SMART tests before storing data
2. [Network Shares](#network-shares) — set Samba passwords and enable `smb.service`
3. [Drive Sync](#drive-sync) — configure `personal` rclone credential, run initial pull, and enable `homelab-drive-sync.timer`
4. [Nightly Backups](#nightly-backups) — configure `homelab` rclone credential, restic password, and `restic init`; install the Oracle pull key (`oracle_backup_ed25519.cred`) and `oracle-backup.env`
5. [Router Key](#router-key) — install server key on router and AP and configure `/root/.ssh/config`
6. [Alerts](#alerts) — set ntfy topic, healthchecks.io ping key, and Gmail app password
7. [Caddy](#caddy) — encrypt Cloudflare token, set allow-list + `caddy.env`, verify router DNS
8. [Vaultwarden](#vaultwarden) — open signups once, create account at `vault.shiva.co`, close them, and back up `credential.secret` as an attachment
9. [Karakeep](#karakeep) — route tunnel DNS, encrypt `karakeep.env.cred` (plus optional Gemini key), open signups once to create the account at `keep.shiva.co`, and mint device API keys
10. [Miniflux](#miniflux) — encrypt `miniflux.env.cred`, import OPML at `read.shiva.co`, wire Karakeep saving, and optionally enable Gemini summaries
11. [Photos](#photos) — run `photos-index` and set up FolderSync profiles
12. [GitHub Export](#github-export) — encrypt fine-grained token and enable `github-export.timer`
13. [Google Photos Upload](#google-photos-upload) — encrypt `gotohp.config`
14. [Beszel](#beszel) — create hub admin, configure server + router and AP agents
15. *(Optional)* **Router NTP:** ensure `confdir /etc/chrony.d` is present in `/etc/chrony.conf`, add `server <router-address> iburst prefer` to `/etc/chrony.d/homelab-router.conf`, and run `sudo systemctl restart chronyd`.

---

## Storage

| Location | Contents | Backed up by |
|---|---|---|
| `/var/srv/data/` (SATA SSD) | Service state/dumps, documents, photo archive | Restic (`Apps/`, `Documents/`), Cold backup, Google Photos (`Photos/`) |
| `/var/lib/homelab/` (NVMe, `0755`; `secrets/` and `alerting/` `0700`) | Encrypted secrets, alerting config, host config, router and Oracle VM snapshots | Restic, Cold backup (excluding `credential.secret`) |
| `/var/lib/drive-sync`, `/var/lib/github-export`, `/var/lib/homelab-health`, container storage | Rebuildable runtime state, caches, and container images | None |

### Data Disk

`/var/srv/data` is mounted by `var-srv-data.mount` (after fsck, with `nofail` so a missing disk does not block boot). `homelab-data-dirs.service` creates top-level folders with their owners only after the mount succeeds.

```text
/var/srv/data/
├── Apps/<name>/            # live container and pipeline state (NEVER share over Samba)
│   ├── dumps/              # consistent nightly DB dumps (e.g. Vaultwarden)
│   └── photos/             # manifest and .ingest-* state files
├── Documents/              # daily one-way Google Drive pull (Main Account, incl. Projects/), backed up by restic and cold backup
├── Photos/YYYY/MM/         # permanent photo archive, sorted by capture date
└── Scratch/Photos/         # staging area shared over Samba
    ├── Inbox/              # phone uploads awaiting dating/ingest
    └── Outbox/             # copies for Pixel XL backup ([Outbox] share)
```

### Host State

Root-owned host configuration and secrets created by `rootfs/usr/lib/tmpfiles.d/homelab-dirs.conf`:

```text
/var/lib/homelab/
├── secrets/        # 0700: router_ed25519(.pub), credential.secret, *.cred (systemd-creds)
├── alerting/       # 0700: ntfy-topic, healthchecks-ping-key, alert-email, msmtprc
├── backups/        # 0755: routers/<alias>/<stamp>, oracle/ (0700, pulled nightly by homelab-oracle-backup.timer)
└── config/         # 0755: caddy-allowed.caddyfile, caddy.env, beszel-agent.env,
                    #       oracle-backup.env, firewall-local.nft (empty by default),
                    #       cloudflared-access.env (opt), photos-review.env (opt), discovery.env (opt),
                    #       etc-drift-ignore (opt)
```

`homelab-creds-sync.service` runs early in boot (before `sysinit.target`) to keep `/var/lib/systemd/credential.secret` and its backup copy `/var/lib/homelab/secrets/credential.secret` in sync. It uses plain `0400` copies (not links, which `systemd-creds` rejects) and fails loudly if the two ever diverge—resolve by hand using the Vaultwarden attachment copy as tiebreaker.

### Network Shares

`rootfs/etc/samba/smb.conf` shares `Photos`, `Scratch`, and `Outbox` (all RW, never `Apps/` or `Documents/`) over **SMB3** (`server min protocol = SMB3_00`, `server smb encrypt = desired`, `server signing = mandatory`). Only the home LAN and VPN can reach TCP 445 via router firewall rules.

<details>
<summary>One-time setup</summary>

1. Set Samba passwords (use alphanumeric-only for `foldersync` and `pixel` to avoid FolderSync/macOS mangling; store in Vaultwarden once set up):
   ```bash
   sudo smbpasswd -a shiva
   sudo smbpasswd -a foldersync
   sudo smbpasswd -a pixel
   sudo systemctl enable --now smb.service
   ```
2. Verify router firewall allows `lan → homelab` and explicit `vpn → homelab` rules (HTTPS, DNS, TCP 445).
3. **macOS Finder:** `Go → Connect to Server` → `smb://homelab/Photos` (also `Scratch`) as `shiva`.
4. **Phones (FolderSync, mobile SMB sync app):**
   - Primary phone upload profile → SMB server `homelab`, share `Scratch`, user `foldersync`, path `Photos/Inbox` (flat, delete after upload).
   - Pixel XL outbox profile → share `Outbox`, user `pixel`, root `/` (isolated from `Inbox` and `Apps/photos`).

</details>

---

## Backups

### Google Accounts

Data protection and photo backups span three separate Google accounts:

| Account | Role |
|---|---|
| **Main Account** | Personal Google Drive (pulled daily into `/var/srv/data/Documents/`; receives `github-export` under `Projects/`), Gmail, Contacts, and primary Google Photos (via Pixel XL) |
| **Backup Account** | Dedicated Drive holding the encrypted nightly restic repository (`Backups/`) |
| **Mirror Account** | Offsite mirror of Main Account's Drive/Gmail/Contacts (on the Oracle VM) and weekly `gotohp` photo archive uploads |

Nightly jobs run in sequence so external changes are staged locally before backups snapshot them:

```text
00:15 github-export ──► 00:30 photos-ingest ──► 01:00 drive-sync ──► 01:30 vaultwarden-dump ──► 01:32 karakeep-dump
                                                                                                         │
   02:00 restic-backup ◄── 01:45 router-backup ◄── 01:35 oracle pull ◄── 01:33 miniflux-dump ◄───────────┘
```

### GitHub Export

`github-export.timer` runs `github-export` daily at `00:15` as `docs-sync` (ships disabled). It exports primary-branch snapshots—without `.git`, using `rclone sync --checksum --links`—of **all** owned GitHub repos, including owned forks and private repos with no exclude list, directly to `personal:Projects/<topic>/<repo>` (from the alphabetically first `group-<topic>` tag) or `personal:Projects/unsorted/<repo>`. Once enabled, it pings its `github-export` healthchecks.io check on success (healthchecks.io alerts when pings stop).

- **Incremental & move tracking:** Unchanged repos skip cloning via `pushed_at`; non-default-branch pushes skip `rclone sync` when primary `HEAD` matches the prior commit SHA. Each repo's `.export` file on Drive records `id`, `repo`, `commit`, and `pushed_at` so `/var/lib/github-export` can rebuild from Drive after an NVMe wipe. Renames or topic moves relocate cleanly via `rclone moveto`, repos deleted from GitHub stay preserved in `Projects/`, and manual non-repo folders outside repo paths are kept untouched (unless a newly created GitHub repo takes that exact path).
- **Credentials & privacy:** Uses `github_token.cred` and `rclone-personal.conf.cred` via tmpfs (`RuntimeDirectory=`). All owned repos—including private repos and forks—upload to Main Drive, mirror to Mirror Drive (on the Oracle VM), pull down via `drive-sync` to `restic`, and copy to unencrypted USB `cold-backup`.

<details>
<summary>One-time setup</summary>

1. Ensure `rclone-personal.conf.cred` is configured (see [Drive Sync](#drive-sync)) and create a fine-grained GitHub PAT (*All repositories*, read-only *Metadata* and *Contents*).
2. Encrypt on the server, enable the timer, and test:
   ```bash
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host \
     --name=github_token - /var/lib/homelab/secrets/github_token.cred && unset TOKEN
   sudo systemctl enable --now github-export.timer
   sudo systemctl start github-export.service && journalctl -u github-export.service
   ```

</details>

### Drive Sync

`homelab-drive-sync.timer` runs a one-way nightly pull at `01:00` as `docs-sync` (ships disabled), syncing the Main Account's Google Drive—including `Projects/`—into `/var/srv/data/Documents/` via `rclone sync` after `github-export` (`00:15`) and before `restic-backup` (`02:00`).

- **Safety & flags:** Uses `--track-renames` (so moved repos rename locally without re-downloading), `--max-delete 1000`, `--links` (`.rclonelink` symlinks), `--drive-export-formats docx,xlsx,pptx`, and `--fast-list`. Shares `.tree.lock` with `cold-backup`, stores transient token copies in tmpfs (`RuntimeDirectory=`), and pings its `drive-sync` check on success.
- **Large reorganisations:** If a large Drive cleanup ever trips `--max-delete`, inspect with `--dry-run` and override once with `MAX_DELETE=-1`.

<details>
<summary>One-time setup</summary>

1. On your Mac, create a standalone remote named `personal` (type `drive`, full `drive` scope):
   ```bash
   rclone --config ~/rclone-personal.conf config
   scp ~/rclone-personal.conf homelab:rclone-personal.conf && rm ~/rclone-personal.conf
   ```
2. On the server, encrypt and shred the plaintext, run a dry run or initial pull, verify `Documents/`, then enable the timer:
   ```bash
   sudo systemd-creds encrypt --with-key=host --name=rclone-personal.conf \
     ~/rclone-personal.conf /var/lib/homelab/secrets/rclone-personal.conf.cred && shred -u ~/rclone-personal.conf

   sudo systemctl start homelab-drive-sync.service && journalctl -u homelab-drive-sync.service -n 30
   sudo systemctl enable --now homelab-drive-sync.timer
   ```

</details>

### Nightly Backups

These backup timers (`homelab-vaultwarden-dump.timer`, `homelab-karakeep-dump.timer`, `homelab-miniflux-dump.timer`, `homelab-router-backup.timer`, `homelab-oracle-backup.timer`, `homelab-restic-backup.timer`, `homelab-restic-check.timer`, and `homelab-restic-drill.timer`) ship enabled and skip cleanly until configured (`homelab-router-backup.service` gates on `/root/.ssh/config`; restic and the oracle pull gate on their encrypted credentials and, for the oracle pull, `/var/lib/homelab/config/oracle-backup.env`).

- **Vaultwarden dump (`homelab-vaultwarden-dump.timer`, 01:30):** Runs `sqlite3 .backup` as `vaultwarden` into `Apps/vaultwarden/dumps/db.sqlite3`, verifies `PRAGMA integrity_check`, and pings healthchecks.io.
- **Karakeep dump (`homelab-karakeep-dump.timer`, 01:32):** Runs `sqlite3 .backup` as `karakeep` into `Apps/karakeep/dumps/db.db`, verifies `PRAGMA integrity_check`, and pings healthchecks.io.
- **Miniflux dump (`homelab-miniflux-dump.timer`, 01:33):** Runs `pg_dump -Fc` inside `miniflux-postgres` into `Apps/miniflux/dumps/miniflux.dump`, verifies the archive TOC with `pg_restore --list`, and pings healthchecks.io.
- **Router backups (`homelab-router-backup.timer`, 01:45):** SSHes to the router and AP (root's SSH aliases `router` and `wifi`), collects `sysupgrade -b` archives plus release, board, and package metadata into `/var/lib/homelab/backups/routers/<alias>/<stamp>` (keeping 3 locally), and alerts **urgent** if `nft list tables` lacks `inet fw4`. It also compares each new archive with the previous snapshot and alerts **high** the night after a change to the firewall, DHCP/DNS (`dnsmasq` overrides), network, `dropbear`, `uhttpd` or `rpcd` config, `authorized_keys`, `passwd`/`shadow`, `rc.local` or root's crontab (the alert names the files, never their contents; the first run has nothing to compare with). Unreachable devices are skipped; devices without a firewall package (the AP, which bridges into the router) are skipped by design ("does not apply" in the journal). Custom files must be listed in `/etc/sysupgrade.conf`; restore on a reflashed device with `sysupgrade -r`.
- **Restic (`homelab-restic-backup.timer`, 02:00; `homelab-restic-check.timer`, Sunday 05:00; `homelab-restic-drill.timer`, 2nd of the month 06:30):** Backs up `/var/srv/data/Apps`, `/var/srv/data/Documents`, and `/var/lib/homelab` to the Backup Account's Drive (`Backups/`). Excludes caches and `/usr/share/homelab/excludes/restic` (skipping live `vaultwarden/db.sqlite3*`, `karakeep/data/db.db*`, and `miniflux/postgres` in favour of their dumps, plus the rebuildable `karakeep/meili/` index while keeping `karakeep/data/assets/`; Beszel's DB is snapshotted live). Keeps 7 daily, 4 weekly, and 6 monthly snapshots (`forget` nightly; the `prune` that repacks data on Drive runs weekly, before the check); runs are capped at 90 minutes. Jobs that meet a held repository lock wait for it inside restic (`--retry-lock`). The weekly check verifies the repository structure and re-reads a rotating twelfth of the data packs (`--read-data-subset=n/12`, `n` from the ISO week), so every pack is read within twelve weeks. The monthly **restore drill** restores the latest snapshot's database dumps and `/var/lib/homelab/secrets` into tmpfs and verifies them (`restic-restore-drill`: SQLite `integrity_check` and tables for Vaultwarden and Karakeep, the `PGDMP` header for Miniflux, dumps newer than 48 h, `credential.secret` and the `*.cred` files present); only a pass pings its `restore-drill` check, which healthchecks.io expects monthly.
- **Oracle pull (`homelab-oracle-backup.timer`, 01:35 KST / 16:35 UTC):** Streams the VM's staged backup over `wg-home` (`vm-backup-stream` on the VM, staged nightly at 16:05 UTC), verifies every manifest checksum plus the stage's freshness (<26 h) and its required baseline trees, then swaps it into `/var/lib/homelab/backups/oracle/` under the exclusive stage lock (cold-backup holds it shared). It extracts without the VM's owners or set-id bits, and the downloaded archive and any partial extraction (both plaintext) are deleted on every exit. Runs before restic, so the night's pull rides the same night's off-site snapshot. One-time setup: the pull key as `oracle_backup_ed25519.cred` and `oracle-backup.env` with `ORACLE_BACKUP_HOST=<vm-tunnel-address>`.

<details>
<summary>One-time setup: restic</summary>

1. On your Mac, create a standalone rclone remote named `homelab` (type `drive`, scope **`drive.file`** — option 3, NOT full access) signed into the Backup Account (`<backup-account-email>`), then copy it to the server:
   ```bash
   rclone --config ~/rclone.conf config
   scp ~/rclone.conf homelab:rclone.conf && rm ~/rclone.conf
   ```
2. Generate a repository password (`openssl rand -base64 32`), store it in Vaultwarden **and on paper**, then encrypt both credentials and initialise on the server:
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

### Offsite Mirror

The Oracle VM (documented in the public [oracle-os](https://github.com/shivaism/oracle-os) repository) runs two independent offsite jobs not managed or monitored by this server:

- **`repo-copy` (daily 03:00 UTC):** Pulls the raw encrypted restic repository from the Backup Account's Drive onto the VM (ciphertext only; the VM has no restic password).
- **Google account mirrors (nightly):** One-way copy of the Main Account's Drive, Gmail, and Contacts into the Mirror Account (protecting Gmail/Contacts, which aren't in restic, and surviving loss of the Main Account).

The VM monitors itself and pings its own healthchecks.io heartbeat.

### Cold Backup

Manual, unencrypted USB copy (`sudo cold-backup`) onto exFAT drives labelled `COLD-BACKUP`, readable on macOS, Windows, and Linux with no extra software or restic password. Only the Vaultwarden dump is encrypted (by the master password on paper).

- **32 GB flash stick:** `sudo cold-backup` (`Apps/`, `Documents/`, `state/` — i.e., `/var/lib/homelab/`).
- **2 TB SSD:** `sudo cold-backup --photos` (adds `Photos/`; add `--verify` to checksum-verify the archive, ~1h).
- **Excludes (`/usr/share/homelab/excludes/cold-backup`):** live Vaultwarden, Karakeep, Miniflux (`miniflux/postgres`), and Beszel DBs, Karakeep's rebuildable Meilisearch index (`karakeep/meili/`), plus `state/secrets/credential.secret` (so `.cred` files stay ciphertext until fetched from Vaultwarden).
- **Safeguards:** Refuses any volume containing unexpected top-level files, checksum-verifies the small set automatically, writes `RECOVER.txt` and `manifest.txt`, and flushes and unmounts on success (leaving the drive mounted and alerting on failure). Rotate the two drives on a roughly monthly calendar reminder.

<details>
<summary>One-time setup: formatting a cold-backup drive</summary>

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

1. **Install the OS and mount `/var/srv/data`:** Follow [Install Steps](#install-steps) 1–3, then mount `/var/srv/data` (**do not run `mkfs.ext4`** if reusing an intact data disk).
2. **Restore `/var/lib/homelab/` and `credential.secret`:**
   - **From restic (preferred):** On your Mac, create a temporary `homelab` rclone config for the Backup Account (see [Nightly Backups](#nightly-backups) setup step 1), copy it to the server as `/tmp/rclone.conf`, and restore using your paper restic password:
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
   - **From cold backup (USB):** Cold backups exclude `credential.secret`. Extract `credential.secret` from Vaultwarden first (see below), copy `state/` to `/var/lib/homelab/`, install `credential.secret` using the manual restore commands below, and reboot.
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
   - For Karakeep, stop the pod, restore `dumps/db.db` with UID `905` ownership and SELinux context, clear any stale Meilisearch index, restart, and click *Admin → Background Jobs → Reindex All Bookmarks* in the web UI:
     ```bash
     sudo systemctl --user -M karakeep@ stop karakeep-pod.service
     sudo install -o 905 -g 905 -m 0644 /var/srv/data/Apps/karakeep/dumps/db.db \
       /var/srv/data/Apps/karakeep/data/db.db
     sudo rm -rf /var/srv/data/Apps/karakeep/meili/*
     sudo restorecon -RF /var/srv/data/Apps/karakeep
     sudo systemctl --user -M karakeep@ start karakeep-pod.service
     ```
   - For Miniflux, stop the app container while leaving `miniflux-postgres` running, restore `dumps/miniflux.dump` with `pg_restore`, then start `miniflux.service`:
     ```bash
     sudo systemctl --user -M miniflux@ stop miniflux.service
     sudo systemctl --user -M miniflux@ start miniflux-postgres.service
     sudo systemd-run --user -M miniflux@ --wait --pipe --quiet \
       /usr/bin/podman exec -i miniflux-postgres \
       pg_restore --clean --if-exists --no-owner --role=miniflux -U miniflux -d miniflux \
       < /var/srv/data/Apps/miniflux/dumps/miniflux.dump
     sudo systemctl --user -M miniflux@ start miniflux.service
     ```
   - After restoring `Documents/` on a fresh NVMe, verify `Documents/` before enabling `homelab-drive-sync.timer` (it pulls one-way from Drive and deletes local files absent on Drive).
4. **Restore `Photos/` and recreate host-only state outside `/var/lib/homelab/`:**
   - **Photos, Gmail, Contacts:** Restore `Photos/` from the cold-backup SSD (preferred) or Google Takeout (Main/Mirror Accounts). Gmail and Contacts recover from the Mirror Account.
   - **Console break-glass password:** Set `sudo passwd shiva`.
   - **Samba:** Run `smbpasswd -a` for `shiva`, `foldersync`, and `pixel`, then `sudo systemctl enable --now smb.service` (`smb.service.d/homelab.conf` sets SELinux `samba_export_all_rw` automatically).
   - **Router SSH:** Recreate `/root/.ssh/config` and symlink `/root/.ssh/router_ed25519` to `/var/lib/homelab/secrets/router_ed25519` (see [Router Key](#router-key)).
   - **Router NTP (optional):** Ensure `confdir /etc/chrony.d` is in `/etc/chrony.conf`, add `server <router-address> iburst prefer` in `/etc/chrony.d/homelab-router.conf`, and run `sudo systemctl restart chronyd`.

**Opening Vaultwarden without the server:** Copy `Apps/vaultwarden/dumps/db.sqlite3` and `attachments/` into `./data` on any machine with Docker and run `docker run -d -p 8080:80 -v "$PWD/data:/data" vaultwarden/server:latest` — fastest way to retrieve `credential.secret`. Test a scratch restore every few months.

<details>
<summary>Backing up and restoring credential.secret</summary>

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

</details>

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

### Review and Ingest

1. **Upload:** Run FolderSync on the phone (flat into `Scratch/Photos/Inbox`, delete after upload).
2. **Date undated/messenger files:** Open `https://photos.shiva.co` (LAN/VPN). Lists files needing dates (WhatsApp/WeChat or missing EXIF dates), supports batch dating and optional GPS pinning (Leaflet, installed into `/usr/share/homelab/photos-review/vendor/leaflet/` at image build time from the newest stable release ≥7 days old via `scripts/resolve-npm-version.sh`, verified against npm `dist.integrity` with `sha384` SRI hashes stamped into `index.html`, on OSM tiles). Saving a date files that file at once, with the same rules as `photos-ingest` (`file_into_archive`): into `Photos/YYYY/MM`, the `manifest` and `Outbox`, or removed as a duplicate. The page's button also triggers `photos-ingest` via `homelab-photos-ingest.path`.
3. **Ingest:** `homelab-photos-ingest.timer` runs nightly at `00:30` (or on demand via the review page button / `sudo photos-ingest [--dry-run]`). Index an existing archive first with `sudo photos-index [--dry-run] [--verify]`.
4. **Pixel XL backup:** Pull `Outbox` via FolderSync, wait until Google Photos shows the batch backed up in the Main Account (compare counts), then run **Free Up Space** (FolderSync clears `Outbox` on its next run). Keep the Pixel XL on a restricted network.

**Behaviour & isolation:**

- **Shared rules (`photos_common.py`):** Non-media files, dotfiles, symlinks, subfolders, and files modified in the last minute are skipped. Camera originals with usable EXIF dates (`DateTimeOriginal`/`CreateDate`/`MediaCreateDate`, 1990–2099) file automatically; WhatsApp (`IMG/VID-YYYYMMDD-WA*`) and WeChat (`mmexport*`) files always require review.
- **Duplicates & safety:** Deduplicated by original pre-review SHA-256 against `manifest` (verifying the archived copy on disk hasn't been modified over Samba). Outbox receives copies (not hard links). All three tools share `.ingest.lock` and run unprivileged as `photos` (`photos-review` can write only what `photos-ingest` can: `Photos/`, `Scratch/Photos/` and `Apps/photos/`; `photos-ingest` runs with `PrivateNetwork=yes` and isolated `HOME=/nonexistent`).
- **Thumbnails & config:** `vipsthumbnail` for images, `ffmpegthumbnailer` for supported videos, cached in `/var/cache/photos-review/` (pruned after 30 days). Optional overrides (`PHOTOS_REVIEW_BIND`, `PHOTOS_REVIEW_HOSTS`) go in `/var/lib/homelab/config/photos-review.env`.
- **Missing files / audits:** Re-copy missing batches from `Photos/YYYY/MM/` to `Scratch/Photos/Outbox/`. Periodically audit Google Photos via [Google Takeout](https://takeout.google.com).

### Google Photos Upload

Uploads `/var/srv/data/Photos/` weekly to the Mirror Account using [gotohp-cli](https://github.com/xob0t/gotohp) as the `gotohp` user (read-only archive access, encrypted config decrypted into RAM per run).

- **Updates:** The image ships `/usr/bin/gotohp-cli`, the only copy, so bootc rollback covers it. CI picks the newest release at least 7 days old (`scripts/resolve-release-version.sh`) and the build verifies it against `SHA256SUMS.txt` (upstream is unsigned, so this guards against a corrupt download only); the weekly image rebuild is the update channel.
- **Ledger & probes:** `homelab-gotohp-upload.timer` (Tuesday 05:30) keeps a stat ledger (`/var/lib/gotohp/state/upload-ledger`) of confirmed files so quiet weeks take minutes. Each incremental run re-offers 24 ledgered files as a low-rate hash-check probe (recorded in `last-probe-skip`).
- **Run cap:** Because Google throttles sustained feeds after ~30 minutes (480 req/min quota), every run stops feeding cleanly after 30 minutes (`GOTOHP_UPLOAD_RUN_CAP_MINUTES`, `0` disables) and drains large backlogs across runs.
- **Manual full walk:** Remove `/var/lib/gotohp/state/last-full-walk` (and set `GOTOHP_UPLOAD_RUN_CAP_MINUTES=0` in a drop-in to walk everything in one run).
- **Manual extra runs:** For a backlog the weekly schedule drains too slowly (e.g. a trip's batch — flagged by the digest's photo-upload counts), start extra runs with `sudo systemctl start homelab-gotohp-upload.service`: safe to fire blindly (oneshot; an active run is not double-started) and it leaves the Tuesday timer untouched. Space manual runs at least 24 h apart — the account refills only about a day's worth of upload budget (~700-800 files) no matter how long it sat quiet, so a run inside that window is refused outright. Bursts therefore drain at ~800 files per run; repeat on following days until the feed is clear.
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

Core web services run as rootless Podman quadlets (digest-pinned, updated weekly via Renovate through the Thursday `bootc` upgrade window with greenboot rollback, and health-checked via `Notify=healthy`) behind Caddy, alongside the native `photos-review` systemd service.

### Caddy

Rootless container (`caddy`, UID 901, `Network=host` for real client IPs) serving `*.shiva.co` with a Cloudflare DNS-01 wildcard cert, HSTS/security headers, and `admin off` (read-only health endpoint on `127.0.0.1:2020/health`).

- **Access policy:** All external sites below are restricted to LAN and VPN clients (`@home`).
- **Tunnel origin:** Caddy's loopback origin (`http://127.0.0.1:8081`) serves only explicitly allowed paths to the local [Cloudflare Tunnel](#cloudflare-tunnel)—currently `vault.shiva.co` client API endpoints (`/api/*`, `/identity/*`, `/notifications/*`, `/icons/*`, `/attachments/*`, `/sends/*`, `/events/*`, `/.well-known/*`, `/alive`), `keep.shiva.co` API-key client endpoints (`/api/*`, `/assets*`, with `/api/auth/*`, `/api/oauth/*`, password-exchange, signup, key management, and `Cookie` headers blocked), `read.shiva.co` Miniflux API-key client endpoints (`/v1/*`, `/proxy/*`, `/healthcheck`, with user/API-key management—except `mark-all-as-read`—plus `Cookie` and `Authorization` headers blocked), and `dashboard.shiva.co`'s read-only, log-stripped Beszel dashboard view (gated by Cloudflare Access at the edge).

| Site | Upstream | Notes |
|---|---|---|
| `vault.shiva.co` | `127.0.0.1:8000` | Vaultwarden |
| `keep.shiva.co` | `127.0.0.1:3000` | Karakeep |
| `read.shiva.co` | `127.0.0.1:3010` | Miniflux |
| `photos.shiva.co` | `127.0.0.1:8765` | `photos-review` |
| `wifi.shiva.co` | `http://AP_ADDRESS` | Access point admin |
| `router.shiva.co` | `https://ROUTER_ADDRESS` | Router admin |
| `dashboard.shiva.co` | `127.0.0.1:8090` | Beszel hub |

<details>
<summary>One-time setup</summary>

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
3. Re-run `homelab-caddy-config.service` (ensures `caddy` UID 901 owns `caddy-allowed.caddyfile` for `:ro,z` relabelling), then restart and verify Caddy:
   ```bash
   sudo systemctl restart homelab-caddy-config.service
   sudo systemctl --user -M caddy@ restart caddy.service && sudo systemctl --user -M caddy@ status caddy.service
   ```

</details>

### Vaultwarden

Rootless container (`vaultwarden`, UID 902, isolated network namespace publishing `127.0.0.1:8000:8000`). State lives in `/var/srv/data/Apps/vaultwarden`, the admin page is disabled (no `ADMIN_TOKEN`), and signups are always off (`SIGNUPS_ALLOWED=false` in the quadlet). Bitwarden mobile/desktop apps and browser extensions sync off-VPN through the homelab's API-only [Cloudflare Tunnel](#cloudflare-tunnel), while the browser web vault requires LAN or WireGuard.

<details>
<summary>One-time setup</summary>

On a rebuild the restored database already holds the account, so skip this. On a brand-new install only:

1. Open signups with a temporary quadlet drop-in, then restart:
   ```bash
   sudo install -d /etc/containers/systemd/users/902/vaultwarden.container.d
   printf '[Container]\nEnvironment=SIGNUPS_ALLOWED=true\n' | sudo tee /etc/containers/systemd/users/902/vaultwarden.container.d/signups.conf
   sudo systemctl --user -M vaultwarden@ daemon-reload && sudo systemctl --user -M vaultwarden@ restart vaultwarden.service
   ```
2. Open `https://vault.shiva.co`, create your account (`<your-email>`), and enable 2FA immediately.
3. Close signups again: `sudo rm -r /etc/containers/systemd/users/902/vaultwarden.container.d`, then the same `daemon-reload` and `restart`. `homelab-health`'s `/etc` drift check flags the drop-in while it exists.

</details>

### Karakeep

Rootless Podman pod (`karakeep`, UID 905, `karakeep.pod` publishing `127.0.0.1:3000:3000`) bundling `karakeep`, headless `karakeep-chrome`, and `meilisearch`, which tracks `:latest` via Renovate digest pins with the other containers and migrates its index in place at start (`MEILI_UPGRADE_DB=true`; the index is rebuildable and excluded from backups). If a Meilisearch upgrade ever leaves search broken (the container fails its health check and Karakeep search errors), stop the pod, clear the index with `sudo rm -rf /var/srv/data/Apps/karakeep/meili/*`, start it, and click *Admin → Background Jobs → Reindex All Bookmarks*. State lives in `/var/srv/data/Apps/karakeep` (`data/db.db`, `data/assets/`, `meili/`, and nightly `dumps/db.db`). Signups are always off (`DISABLE_SIGNUPS=true` in the quadlet). Mobile apps and browser extensions sync off-VPN using pre-minted **API keys only** (`Authorization: Bearer <token>`) over the [Cloudflare Tunnel](#cloudflare-tunnel), while the web UI, cookie sessions, password logins, signups, and key management stay restricted to LAN or WireGuard.

Optional Google Gemini inference is pre-wired (`OPENAI_BASE_URL=https://generativelanguage.googleapis.com/v1beta/openai`, `INFERENCE_TEXT_MODEL=gemini-3.5-flash-lite`, `INFERENCE_IMAGE_MODEL=gemini-3.5-flash-lite`, `INFERENCE_ENABLE_AUTO_TAGGING=false`) and remains inactive until `OPENAI_API_KEY` is included in `karakeep.env.cred` (override models or `OPENAI_BASE_URL` in `karakeep.env.cred`). Built-in global auto-tagging is disabled so unlisted/archived items stay untagged and `homelab-karakeep-organise.timer` controls filing; manual AI summarisation remains available when `OPENAI_API_KEY` is set.

`homelab-karakeep-organise.timer` (twice daily at `06:00` and `18:00`, gated on `karakeep.env.cred` and `karakeep_prune_token.cred`) manages list-to-tag sync and inbox filing: it seeds Karakeep's built-in Rule Engine (`addedToList → addTag`) for every nested manual list under `Bookmarks` that has a tag of the same name (giving instant tagging when saving directly to a nested list), backfills missing tags on existing nested-list items, archives settled, non-favourited items saved with no manual list (untagged), and classifies settled items saved to parent `Bookmarks` via Gemini (`gemini-3.5-flash-lite` strict 1-of-N enum) — attaching the chosen tag, filing into the matching nested list, and removing the item from parent `Bookmarks`. Untagged nested lists such as `Other Bookmarks` are left untouched.

`homelab-karakeep-prune.timer` (Sundays `00:45`, gated on `karakeep_prune_token.cred`) deletes non-favourited archived items belonging to no manual list once they have been archived for more than 30 days, through Karakeep's loopback API (cleaning up cached assets and Meilisearch). Karakeep keeps no archive time, so the job records when it first saw each candidate archived (`/var/lib/homelab-karakeep-prune/archived-since`); unarchiving, listing or favouriting an item drops it from that file, and items already archived when the file was first created get a full 30 days from then.

<details>
<summary>One-time setup</summary>

1. From your workstation, point `keep.shiva.co` at the tunnel:
   ```bash
   cloudflared tunnel route dns homelab keep.shiva.co
   ```
2. On the server, generate `NEXTAUTH_SECRET` and `MEILI_MASTER_KEY` (`openssl rand -base64 36`), optionally add `OPENAI_API_KEY` for Gemini tagging, encrypt into `karakeep.env.cred`, and start the pod:
   ```bash
   bash -c '
     printf "Paste Gemini API key (optional, hidden) and press Enter: " >&2
     IFS= read -rs GEMINI_KEY && echo >&2
     {
       printf "NEXTAUTH_SECRET=%s\n" "$(openssl rand -base64 36)"
       printf "MEILI_MASTER_KEY=%s\n" "$(openssl rand -base64 36)"
       [ -n "$GEMINI_KEY" ] && printf "OPENAI_API_KEY=%s\n" "$GEMINI_KEY"
     } | sudo systemd-creds encrypt --with-key=host --name=karakeep.env - /var/lib/homelab/secrets/karakeep.env.cred
   '
   sudo systemctl start homelab-karakeep-creds.service
   sudo systemctl --user -M karakeep@ start karakeep-pod.service
   ```
3. *(Brand-new install only; a rebuild restores the account.)* Open signups with a temporary drop-in, create your admin account at `https://keep.shiva.co` on LAN/VPN, then remove the drop-in and restart again:
   ```bash
   sudo install -d /etc/containers/systemd/users/905/karakeep.container.d
   printf '[Container]\nEnvironment=DISABLE_SIGNUPS=false\n' | sudo tee /etc/containers/systemd/users/905/karakeep.container.d/signups.conf
   sudo systemctl --user -M karakeep@ daemon-reload && sudo systemctl --user -M karakeep@ restart karakeep.service
   # ...create the account, then:
   sudo rm -r /etc/containers/systemd/users/905/karakeep.container.d
   sudo systemctl --user -M karakeep@ daemon-reload && sudo systemctl --user -M karakeep@ restart karakeep.service
   ```
4. At `https://keep.shiva.co/settings/api-keys`, mint a separate API key for each mobile app and browser extension (save them in Vaultwarden), and sign in on clients using server URL `https://keep.shiva.co` and **Use an API key instead**.
5. *(Optional)* **Bookmark organisation & archive auto-prune (`homelab-karakeep-organise.timer` and `homelab-karakeep-prune.timer`):** Both share one dedicated API key stored in `karakeep_prune_token.cred`. Create an API key at `https://keep.shiva.co/settings/api-keys` (grant *User account → Read*, *Bookmarks → Read/write*, and *Lists → Read/write*), encrypt it on the server, and — once committed, pushed, and applied via `sudo homelab-upgrade` — test both scripts with `--dry-run`:
   ```bash
   bash -c '
     printf "Paste Karakeep automation API key (hidden) and press Enter: " >&2
     IFS= read -rs PRUNE_KEY && echo >&2
     [ -n "$PRUNE_KEY" ] || { echo "Empty key, aborting" >&2; exit 1; }
     printf "%s" "$PRUNE_KEY" | sudo systemd-creds encrypt --with-key=host \
       --name=karakeep_prune_token - /var/lib/homelab/secrets/karakeep_prune_token.cred
   '
   sudo systemd-run --wait --pipe -p User=karakeep \
     -p LoadCredentialEncrypted=karakeep.env:/var/lib/homelab/secrets/karakeep.env.cred \
     -p LoadCredentialEncrypted=karakeep_prune_token:/var/lib/homelab/secrets/karakeep_prune_token.cred \
     /usr/libexec/homelab/karakeep-organise --dry-run
   sudo systemd-run --wait --pipe -p User=karakeep \
     -p LoadCredentialEncrypted=karakeep_prune_token:/var/lib/homelab/secrets/karakeep_prune_token.cred \
     /usr/libexec/homelab/karakeep-prune --dry-run
   ```

</details>

### Miniflux

Rootless Podman pod (`miniflux`, UID 907, `miniflux.pod` publishing `127.0.0.1:3010:8080`) bundling `miniflux` (hardened read-only Go binary) and `postgres:alpine`, which follows the newest PostgreSQL release and upgrades itself across major versions (see below). State lives in `/var/srv/data/Apps/miniflux` (`postgres/` and nightly `dumps/miniflux.dump`). Web and Android clients sync off-VPN using **`X-Auth-Token` API keys only** (`/v1/*`, `/proxy/*`, `/healthcheck`, with `Cookie` and HTTP Basic `Authorization` stripped) over the [Cloudflare Tunnel](#cloudflare-tunnel), while the Miniflux web UI, password login, and user/API-key management stay restricted to LAN or WireGuard at `https://read.shiva.co`. Includes built-in full-text scraping (`Fetch original content`), native Karakeep integration and local Karakeep RSS feed (`INTEGRATION_ALLOW_PRIVATE_NETWORKS=1`, `FETCHER_ALLOW_PRIVATE_NETWORKS=1`), and optional Gemini AI summaries (`homelab-miniflux-summarise.timer`, hourly at `:05`) prepended directly into unread entries so mobile and web clients cache them offline (permanent per-entry failures consume a retry budget — 2 attempts by default — before the entry is skipped until it ages out), plus twice-daily Karakeep sync (`homelab-miniflux-star-sync.timer`, `06:00`/`18:00`, reuses `miniflux_ai.env.cred` and `karakeep_prune_token.cred`): starred Miniflux articles become unarchived Karakeep favourites (unstarred in Miniflux after 30 days), and entries read in Miniflux from the Karakeep RSS feed archive their matching unarchived bookmarks, closing the read-later loop, and a daily Gemini-curated Small Web discovery feed (`homelab-miniflux-discovery.timer`, `17:50`, candidates are drawn round-robin across `DISCOVERY_FEEDS`, URLs Gemini repeatedly rejects are skipped after `DISCOVERY_MAX_ATTEMPTS` presentations (default 3), technology/software picks are capped at `DISCOVERY_TECH_MAX` (default 4), 12 items are surfaced daily, and a cut-off or malformed Gemini reply is retried twice, 3 seconds apart, before the run fails), serving `https://read.shiva.co/discovery/smallweb.xml` via Caddy `:443` (LAN/VPN-only), configurable via `/var/lib/homelab/config/discovery.env`. The discovery job runs as a `DynamicUser` (it parses untrusted feeds, so it never shares Caddy's UID) and a root `ExecStartPost=+` refuses symlinks, preserves `container_file_t` via `chcon --reference`, and atomically moves the finished feed into `/var/lib/homelab-discovery/`.

**PostgreSQL major upgrades.** A new major version cannot open the previous one's data directory, so `miniflux-postgres` starts through `/usr/share/homelab/miniflux-postgres/entrypoint.sh` (with `restore.sh` run by the image's init step). When the image is newer than the data it:

1. checks the nightly dump (`dumps/miniflux.dump`: present, no more than 48 h old, readable) and, if any check fails, exits without touching anything, leaving the data untouched and the unit failed (alerted `urgent` by `homelab-health`) until fixed or rolled back via `bootc rollback`;
2. moves the old data directory aside as `postgres/pgdata.pg<old>.<time>` (kept 35 days, excluded from backups with the rest of `postgres/`);
3. lets the image `initdb` a fresh cluster and restores the dump into it. Changes since the last dump (at most a day, usually a few hours after the Thursday 04:00 `bootc` upgrade window) are lost; feeds refetch on their own.

If the restore fails, or the new image is rolled back, the next start puts the old data back and refuses to retry for 6 days (`postgres/upgrade-blocked`); `homelab-health` then raises `miniflux-pg-upgrade`. To retry sooner, delete that file. `scripts/test-miniflux-pg-upgrade.sh` proves 16 → 17 → newest and the failure paths against real images in CI.

<details>
<summary>One-time setup</summary>

1. From your workstation, point `read.shiva.co` at the tunnel:
   ```bash
   cloudflared tunnel route dns homelab read.shiva.co
   ```
2. On the server, generate a URI-safe `POSTGRES_PASSWORD` (`openssl rand -hex 32`) and admin password, encrypt into `miniflux.env.cred`, decrypt, and start the pod:
   ```bash
   bash -c '
     printf "Choose Miniflux admin password (min 12 chars, hidden): " >&2
     IFS= read -rs ADMIN_PW && echo >&2
     {
       printf "POSTGRES_PASSWORD=%s\n" "$(openssl rand -hex 32)"
       printf "ADMIN_USERNAME=shiva\n"
       printf "ADMIN_PASSWORD=%s\n" "$ADMIN_PW"
     } | sudo systemd-creds encrypt --with-key=host --name=miniflux.env - /var/lib/homelab/secrets/miniflux.env.cred
   '
   sudo systemctl start homelab-miniflux-creds.service
   sudo systemctl --user -M miniflux@ start miniflux-pod.service
   ```
3. On LAN/VPN, open `https://read.shiva.co`, sign in, import your OPML export from The Old Reader, and enable **Fetch original content** on snippet-only feeds.
4. Under **Settings → Integrations → Karakeep**, set endpoint `https://keep.shiva.co/api/v1/bookmarks` and a Karakeep API key for one-click (`s`) saving.
5. *(Optional)* **Offline Gemini summaries (`homelab-miniflux-summarise.timer`):** Under **Settings → API Keys**, create a Miniflux API key, encrypt it alongside `GEMINI_API_KEY` into `miniflux_ai.env.cred` (shared non-secret Gemini defaults come from `/usr/share/homelab/karakeep/defaults.env`), and test with `--dry-run`:
   ```bash
   bash -c '
     printf "Paste Miniflux API key (hidden): " >&2
     IFS= read -rs MF_KEY && echo >&2
     printf "Paste Gemini API key (hidden): " >&2
     IFS= read -rs GEMINI_KEY && echo >&2
     {
       printf "MINIFLUX_API_KEY=%s\n" "$MF_KEY"
       printf "GEMINI_API_KEY=%s\n" "$GEMINI_KEY"
     } | sudo systemd-creds encrypt --with-key=host --name=miniflux_ai.env - /var/lib/homelab/secrets/miniflux_ai.env.cred
   '
   sudo systemd-run --wait --pipe -p User=miniflux \
     -p StateDirectory=homelab-miniflux-summarise \
     -p LoadCredentialEncrypted=miniflux_ai.env:/var/lib/homelab/secrets/miniflux_ai.env.cred \
     /usr/libexec/homelab/miniflux-summarise --dry-run
   ```
6. Connect web/Android clients (**ReactFlux**, **Capy Reader**, or **ReadYou**) to `https://read.shiva.co` using an `X-Auth-Token` API key from **Settings → API Keys** (works both on LAN/VPN and off-VPN via the tunnel).

</details>

### Beszel

Host metrics and systemd service monitoring for the server, router, and AP alongside `homelab-health`. The hub runs as rootless container `beszel` (UID 903, `127.0.0.1:8090`, served at `dashboard.shiva.co`), using split-horizon exposure: LAN/VPN (`:443`) serves full admin access and logs plus agent WebSockets, while `cloudflared` (`:8081`, gated by Cloudflare Access) serves a read-only view with `/api/beszel/systemd/*`, `/api/beszel/containers/*`, agent tokens, system mutations, and `/_/` blocked. The server runs `beszel-agent.service` (native binary as a `DynamicUser` with no capabilities, in the `systemd-journal` group: active/failed systemd unit status and recent `journalctl` logs, but no SMART panel, since smartd and `homelab-health` cover the drives; SSH bound to `127.0.0.1:45876`). By default, all active and failed systemd units appear in the UI; optionally set `SERVICE_PATTERNS="homelab-*,..."` in `/var/lib/homelab/config/beszel-agent.env` to filter the list.

<details>
<summary>One-time setup: hub, server agent, and OpenWrt router/AP agents</summary>

1. Open `https://dashboard.shiva.co` immediately and create the admin account.
2. **Server agent:** Click **Add System** to get `KEY` and `TOKEN`, then on the server:
   ```bash
   echo 'KEY="<public-key>"' | sudo tee /var/lib/homelab/config/beszel-agent.env
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host \
     --name=beszel_token - /var/lib/homelab/secrets/beszel_token.cred && unset TOKEN
   sudo systemctl start beszel-agent.service
   ```
3. **Router and AP agents (OpenWrt 25.12, `aarch64`):**
   - Create `0700` `/etc/beszel-agent/` and `0600` `/etc/beszel-agent/beszel-agent.env` with `KEY`, `TOKEN`, `HUB_URL="https://dashboard.shiva.co"`, and `FILESYSTEM`:
     - Router (`128 MB` NAND): `FILESYSTEM="ubiblock0_2"`, `AGENT_BIN="/usr/bin/beszel-agent"`.
     - AP (`16 MB` SPI-NOR / `256 MB` RAM): `FILESYSTEM="/overlay"`, `AGENT_BIN="/tmp/beszel-agent"`, `GOMEMLIMIT="40MiB"`, `GOGC="50"`, `OOM_SCORE_ADJ="500"`.
   - Install `0755` `/etc/init.d/beszel-agent` (`USE_PROCD=1`, `START=99`, `EXTRA_COMMANDS="run"`): sets `DATA_DIR=/etc/beszel-agent` (since OpenWrt symlinks `/var` → `/tmp`, so the 48-byte `fingerprint` must live on flash), sleeps `30 s` on cold boot (`uptime < 60`) for WAN + NTP sync, downloads `beszel-agent_linux_arm64.tar.gz` verified against `beszel_<ver>_checksums.txt` from GitHub `releases/latest` whenever `$AGENT_BIN` is missing (with `procd` `respawn 3600 30 0`), applies `GOMEMLIMIT`/`GOGC`/`/proc/$$/oom_score_adj`, and binds `LISTEN=127.0.0.1:45876` (outbound WebSocket to `HUB_URL`).
   - Add `/etc/beszel-agent`, `/etc/init.d/beszel-agent`, `/etc/rc.local`, and `/etc/crontabs/root` to `/etc/sysupgrade.conf` — **omit** `/usr/bin/beszel-agent` so nightly `router-backup` archives stay ~20 KB.
   - Re-enable `/etc/init.d/beszel-agent` from `/etc/rc.local` (no Beszel update cron needed — binaries refresh across `owut` sysupgrades or AP reboots; on 256 MB APs, pair biweekly `owut upgrade` with `attendedsysupgrade.owut.pre_install=/etc/beszel-agent/pre-upgrade.sh` to stop the agent and free `/tmp/beszel-agent` before flashing while keeping the router manual), and leave Beszel UI alert rules unconfigured (`router-backup`, `homelab-health`, and `vm-health` handle alerts; the AP may be powered off intentionally).

</details>

### Cloudflare Tunnel

Rootless container (`cloudflared`, UID 904, `Network=host`) making an outbound connection to Cloudflare edge using decrypted credentials prepared by `homelab-cloudflared-creds.service` (`cloudflared-prepare`) and routing allowed paths from `/usr/share/homelab/cloudflared/ingress.yml` to Caddy's loopback origin (`http://127.0.0.1:8081`). The `dashboard.shiva.co` rule also has cloudflared validate the Cloudflare Access JWT itself (`originRequest.access`), so a removed or misconfigured Access policy at the edge cannot expose Beszel's login; `cloudflared-prepare` fills the team name and application AUD tag from the host-only `/var/lib/homelab/config/cloudflared-access.env` and **drops the rule (the hostname answers 404) when that file is missing or invalid**. Nothing runs until `/var/lib/homelab/secrets/cloudflared.json.cred` is enrolled; once enrolled, `homelab-health` probes `https://vault.shiva.co/alive`, `https://keep.shiva.co/api/health`, and `https://read.shiva.co/healthcheck` through Cloudflare's edge every hour.

<details>
<summary>Cloudflare Access enforcement and edge rate limiting for the public Beszel view</summary>

1. In Cloudflare Zero Trust, open the self-hosted Access application for `dashboard.shiva.co` and note the **Application Audience (AUD) Tag** (64 hex characters) and your team name (`<team>` in `<team>.cloudflareaccess.com`).
2. On the server, create the host-only file and restart the credentials unit and the tunnel:
   ```bash
   sudo tee /var/lib/homelab/config/cloudflared-access.env >/dev/null <<'EOF'
   ACCESS_TEAM_NAME=<team>
   ACCESS_AUD_TAG=<64-hex-aud-tag>
   EOF
   sudo systemctl restart homelab-cloudflared-creds.service
   sudo systemctl --user -M cloudflared@ restart cloudflared.service
   ```
   Verify the rule is present and the dashboard still loads through Access: `sudo grep -c audTag /run/cloudflared/config.yml` (expect `1`). A request that reaches the tunnel without a valid Access token now gets a 403 from cloudflared before it touches Caddy.
3. **Rate-limit the login endpoints at the edge** (Cloudflare dashboard → *Security → WAF → Rate limiting rules*; the Free plan allows one rule, period 10 s). Create a rule named `homelab-login-limit` on the `shiva.co` zone, with *Custom filter expression*:
   ```text
   (http.request.method eq "POST" and (
       http.request.uri.path eq "/identity/connect/token" or
       http.request.uri.path eq "/api/collections/users/auth-with-password"))
   ```
   Characteristic **IP**, **5** requests per **10 seconds**, action **Block**, duration **10 seconds** (the Free plan's maximum). This sits in front of Vaultwarden's own per-IP login limiter (`LOGIN_RATELIMIT_*`, which sees the visitor through `CF-Connecting-IP`) and Beszel's PocketBase login. Test it: ten rapid `curl -s -o /dev/null -w '%{http_code}\n' -X POST https://vault.shiva.co/identity/connect/token` calls should turn from `400` to `429` or `403`.

</details>

<details>
<summary>Exposing another service through the tunnel</summary>

Keeping the same encrypted credentials and tunnel:

1. Add a `handle @<service>` block inside `http://:8081` in `rootfs/usr/share/homelab/caddy/Caddyfile`.
2. Add the matching `hostname` (and optional `path` regex) rule targeting `http://127.0.0.1:8081` above `- service: http_status:404` in `rootfs/usr/share/homelab/cloudflared/ingress.yml`.
3. Create the DNS CNAME (`cloudflared tunnel route dns homelab <service>.shiva.co`) and leave the router without a `server=/<service>.shiva.co/...` override so LAN and VPN clients continue hitting Caddy directly.

</details>

<details>
<summary>One-time setup</summary>

1. From your workstation (`brew install cloudflared`), log in to Cloudflare, create the tunnel, and point `vault.shiva.co` (and optionally `dashboard.shiva.co`, gated behind a Cloudflare Access self-hosted application first) at it:
   ```bash
   cloudflared tunnel login
   cloudflared tunnel create homelab
   cloudflared tunnel route dns homelab vault.shiva.co
   # Optional (pair with a Cloudflare Access policy on dashboard.shiva.co):
   cloudflared tunnel route dns homelab dashboard.shiva.co
   ```
2. Stream `~/.cloudflared/<tunnel-id>.json` over SSH directly into `systemd-creds encrypt` and start the units:
   ```bash
   ssh homelab '
     sudo systemd-creds encrypt --with-key=host --name=cloudflared.json \
       - /var/lib/homelab/secrets/cloudflared.json.cred &&
     sudo systemctl restart homelab-cloudflared-creds.service &&
     sudo systemctl --user -M cloudflared@ restart cloudflared.service
   ' < ~/.cloudflared/<tunnel-id>.json
   ```
3. Verify readiness: `curl -fsS http://127.0.0.1:20241/ready`.

</details>

---

## SSH Access

`rootfs/etc/ssh/sshd_config.d/10-homelab.conf` enforces key-only auth, `PermitRootLogin no`, `X11Forwarding no`, `AllowUsers shiva agent`, and reads keys from `/usr/share/homelab/ssh/authorised_keys/%u` (managed in git). `shiva` has passwordless `sudo` via `rootfs/etc/sudoers.d/shiva`; `shiva`'s local password is only for physical console login (keyboard + monitor) as the break-glass fallback if SSH is unavailable.

> [!WARNING]
> Always test SSH config or key changes from a second terminal before closing your active session.

### Admin Keys

- **Add/remove a device:** Generate `ssh-keygen -t ed25519 -C "<device-name>" -f ~/.ssh/homelab`, add or delete the single `.pub` line in `rootfs/usr/share/homelab/ssh/authorised_keys/shiva`, merge, upgrade, and reboot.
- **Emergency revoke (before reboot):**
  ```bash
  sudo bootc usr-overlay
  sudoedit /usr/share/homelab/ssh/authorised_keys/shiva
  sudo systemctl restart sshd
  ```
  Then merge the removal and upgrade so it persists past reboot.
- **Verify policy:** `sudo sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|authorizedkeysfile|allowusers) '`

### Router Key

Service key `/var/lib/homelab/secrets/router_ed25519` (root `0600`, no passphrase, backed up by restic) for automated router backups and manual `sudo ssh router` / `sudo ssh wifi`.

<details>
<summary>One-time setup</summary>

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
   # Must be the wg-home tunnel address: the VM refuses this key from public addresses.
   Host oracle-status
       HostName <vm-tunnel-address>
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

### Automation Account

`agent` (UID 1001) is a read-only inspection account confined by `ForceCommand` (`/usr/libexec/homelab/agent-shell`) with all forwarding disabled (`Match User agent` with `DisableForwarding yes`, which also covers Unix-socket forwarding that `ssh -N` would otherwise allow, plus key restrictions). `rootfs/etc/sudoers.d/agent` permits only validated wrappers (`/usr/libexec/homelab/agent-status`, `/usr/libexec/homelab/agent-journal`), read-only `bootc status`, and `NOEXEC` `smartctl` commands. Revoke by removing its key and dropping it from `AllowUsers`.

---

## Monitoring

### Alerts

- **Delivery (`homelab-notify`):** Logs every alert to the journal, sends `urgent`/`high`/`default`/`low` to ntfy, and emails `urgent`/`high`/`default` alerts via Gmail SMTP (`msmtp`). The weekly digest uses `report`, which is email only: it names SSH logins, source addresses and bans, and an ntfy.sh topic is readable by anyone who learns its name.
- **Health checks (`homelab-health.timer`):** Runs hourly, repeats active alerts daily, writes `/var/lib/homelab-health/status.txt`, and pings its `homelab-health` heartbeat.
- **Backups (healthchecks.io):** Each backup job pings its own check when it succeeds (`healthchecks-ping <slug>`, run as `ExecStartPost=+`, except `routers`, which `router-backup` invokes itself only when at least one device was backed up): `restic`, `oracle`, `drive-sync`, `routers`, `github-export`, `vaultwarden-dump`, `karakeep-dump`, `miniflux-dump` and `restore-drill`. healthchecks.io alerts when a check's pings stop, so a stale backup is caught even when the server itself is down. Checks are created by their first ping (`?create=1`), so a job that is not set up yet has no check and cannot alert; a job that runs and fails is also a failed unit, which `homelab-health` reports.
- **Weekly digest (`homelab-digest.timer`):** Runs Thursdays at `19:00`, emailing `/var/lib/homelab-health/status.txt` combined with a 7-day `Security` summary covering Vaultwarden auth failures, homelab SSH/Samba/`sudo` failures and SSH logins, router local auth bans, and optional `oracle-status` VM metrics.
- **Noise control:** Probes and cert reads require 3 consecutive hourly failures before alerting; disk usage has 2% hysteresis (alerts >80%, clears ≤78%). Monitoring never triggers greenboot rollbacks.

| Alert | Priority | Source |
|---|---|---|
| SMART health failed, unit failed, probe down 3h, upgrade failed | `urgent` | `homelab-health`, `homelab-boot-report` |
| Backup or server heartbeat late (a check's pings stopped) | healthchecks.io's own channels | healthchecks.io |
| Router firewall (`inet fw4`) missing; greenboot failed (reported next boot) | `urgent` | `router-backup`, `/etc/greenboot/red.d` |
| Router or AP config changed since the last nightly backup (firewall, DHCP/DNS, network, SSH/web login, keys, accounts, boot or cron scripts) | `high` | `router-backup` |
| SMART warning; host firewall table not loaded or its host-only overrides skipped; booted OS image >45d old (`bootc-stale`); disk >80%; data disk unmounted; cert ≤14d/unreadable; inbox >7d; gotohp stalled ≥3h; ≥5 Vaultwarden or ≥3 local auth failures in 1h; `/etc` differs from its baseline; `/usr` is a writable overlay | `high` | `smartd`, `homelab-health` |
| Photo upload failed; cold backup failed | `high` | `gotohp-upload` / `gotohp-upload-notify`, `cold-backup` |
| Booted image changed, upgrade applied; Miniflux PostgreSQL major upgrade blocked | `default` | `homelab-boot-report`, `homelab-health` |
| Weekly digest (`Weekly Report (dd-mmm)`), email only | `report` | `homelab-digest` |
| Photo upload finished; cold backup finished (ntfy only) | `low` | `gotohp-upload`, `cold-backup` |

- **Tamper checks (`homelab-health`):** `check_config_drift` records what `ostree admin config-diff` says differs from the image's `/etc` defaults (path plus SHA-256) the first time it runs and after every new image, then alerts `high` on any later difference. The baseline is trust on first use, so it cannot see an `/etc` that was already altered when it was taken, and a change made between an upgrade and the reboot into it is absorbed into the new image's baseline. After a deliberate change, accept it with `sudo /usr/libexec/homelab/homelab-health --accept-etc-drift`. Files that legitimately churn go in the host-only `/var/lib/homelab/config/etc-drift-ignore` (one extended regex per line, matched against the path relative to `/etc`; a pattern that is not valid ignores nothing). `check_usr_overlay` alerts `high` while `/usr` is a writable overlay mount, which is what `bootc usr-overlay` (used by the emergency key revoke above) leaves until the next reboot. If `ostree admin config-diff` itself fails, a `low` alert says the check is blind. The router side of this is in [Nightly Backups](#nightly-backups).

To watch a new backup, give its unit `ExecStartPost=+/usr/libexec/homelab/healthchecks-ping <slug>`. Add HTTP probes to `/usr/share/homelab/health/probes` (includes `caddy-health`, `vaultwarden`, `karakeep`, `miniflux`, `beszel-hub`, and `internet`).

<details>
<summary>One-time setup: ntfy, healthchecks.io, and email alerts</summary>

1. Configure ntfy, and healthchecks.io with the project's ping key (healthchecks.io → project Settings → Ping key; its integrations, email or ntfy, decide where a late check alerts):
   ```bash
   echo '<ntfy-topic>' | sudo tee /var/lib/homelab/alerting/ntfy-topic
   read -rs KEY && printf '%s\n' "$KEY" | sudo tee /var/lib/homelab/alerting/healthchecks-ping-key >/dev/null && unset KEY
   ```
   Each check appears on its first ping with a 1-day period and 1-hour grace. Then set `homelab-health` to a 1-hour period with 30 minutes' grace, the daily backups to 2 hours' grace, and `restore-drill` to a 30-day period with 5 days' grace.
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

### Drive Health

- **Scheduled SMART tests (`rootfs/etc/smartd.conf`):** Runs daily 04:00 tests (short Mon–Sat, long Sun), warns on 4°C temperature jumps or 50°C/60°C thresholds (`-W 4,50,60`), and queues alerts via `smart-notify` for `homelab-smart-alert.path` (`smart-alert-send`, keeping `smartd` inside its `fsdaemon_t` SELinux sandbox).
- **Presence checks:** `homelab-health` verifies every drive in `/usr/share/homelab/health/expected-drives` (`/dev/nvme0`, `/dev/disk/by-label/data`) is present and passing.
- **New-drive burn-in:** Before storing data on a new drive, start an asynchronous long test (`sudo smartctl -t long /dev/sda`), verify completion with `sudo smartctl -l selftest /dev/sda`, and inspect `sudo smartctl -x /dev/nvme0` / `/dev/sda`.

### Scheduled Tasks

All times in server local time (KST, UTC+9). Inspect with `systemctl list-timers --all`. Sorted by when they run: hourly jobs, then daily jobs by time of day, then weekly jobs by weekday (Monday to Sunday), then monthly jobs.

| Time | Unit | Notes |
|---|---|---|
| Hourly (+5m post-boot) | `homelab-health.timer` | Health checks, alerts, status snapshot, heartbeat |
| Hourly (:05) | `homelab-miniflux-summarise.timer` | Prepends Gemini AI summaries to recent unread Miniflux articles |
| Daily 00:15 | `github-export.timer` | Direct-to-Drive export of all GitHub repos (ships disabled) |
| Daily 00:30 | `homelab-photos-ingest.timer` | Ingests dated photos (also triggered on demand via `homelab-photos-ingest.path`) |
| Daily (~00:30) | `logrotate.timer` | System log rotation (ships with the base image) |
| Daily 01:00 | `homelab-drive-sync.timer` | One-way Google Drive pull into `Documents/` (ships disabled) |
| Daily 01:30 | `homelab-vaultwarden-dump.timer` | Consistent SQLite dump before restic |
| Daily 01:32 | `homelab-karakeep-dump.timer` | Consistent Karakeep SQLite dump before restic |
| Daily 01:33 | `homelab-miniflux-dump.timer` | Consistent Miniflux PostgreSQL dump before restic |
| Daily 01:35 (+0–5m) | `homelab-oracle-backup.timer` | Pulls the VM's staged backup over `wg-home` before restic |
| Daily 01:45 | `homelab-router-backup.timer` | Router and AP `sysupgrade` snapshots before restic |
| Daily 02:00 | `homelab-restic-backup.timer` | Restic backup + forget (90m cap, finishes by 03:30) |
| Daily 04:00 | `smartd.service` | SMART self-tests (short Mon–Sat, long Sun) |
| Daily 17:50 | `homelab-miniflux-discovery.timer` | Curates daily Small Web discovery Atom feed via Gemini (12/day default, tech capped at 4) |
| Twice daily (06:00, 18:00) | `homelab-miniflux-star-sync.timer` | Syncs starred Miniflux articles into Karakeep favourites; archives Read Later items read in Miniflux; unstars in Miniflux after 30d |
| Twice daily (06:00, 18:00) | `homelab-karakeep-organise.timer` | Seeds list→tag rules, archives unlisted items, and files `Bookmarks` items via Gemini |
| Mon ~01:00 | `fstrim.timer` | Weekly SSD trim |
| Tue 05:30 | `homelab-gotohp-upload.timer` | Weekly Mirror Account photo archive upload |
| Thu 04:00 (+0–10m) | `bootc-fetch-apply-updates.timer` | Weekly unattended OS upgrade (~2h after Wed 17:00 UTC CI rebuild) |
| Thu 19:00 | `homelab-digest.timer` | Emails weekly status summary |
| Sun 00:45 | `homelab-karakeep-prune.timer` | Deletes unlisted items archived >30d ago (skips favourited and listed bookmarks) |
| Sun 05:00 (+0–30m) | `podman-image-prune.timer` | Prunes unused rootless Podman images older than 14 days (keeps rollback images; user timer for rootless container accounts) |
| Sun 05:00 | `homelab-restic-check.timer` | Weekly restic prune, then an integrity check plus a rotating 1/12 read of the data packs |
| 2nd 06:30 | `homelab-restic-drill.timer` | Monthly restore drill: restores the dumps and secrets from the latest snapshot and verifies them |

---

## Maintenance

### Upgrades

```bash
sudo homelab-upgrade              # verify :stable amd64 digest, stage, finalise, 10s countdown, reboot
bootc status                      # current, staged, and rollback deployments
sudo bootc rollback               # roll back to previous deployment (then reboot)
sudo bootc switch ghcr.io/shivaism/homelab-os:sha-<good-commit>   # pin a known-good build
```

`homelab-upgrade` compares `:stable`'s amd64 manifest digest with the staged digest (from `bootc status --json`), finalises early (`ostree admin finalize-staged` while `/boot` is writable), ensures pending is index 0, records the expected digest for `homelab-boot-report`, and reboots after a 10s countdown (`Ctrl-C` cancels while leaving the upgrade queued; `MISMATCH` never reboots). Unattended, it first waits up to 30 minutes for any running `homelab-*` or `github-export` job (any oneshot still `activating`) to finish.

**Automatic upgrades:**

- `rootfs/etc/systemd/system/bootc-fetch-apply-updates.timer` (full timer unit replacement — don't add a drop-in `OnCalendar=`) triggers updates every Thursday at 04:00 KST, while `rootfs/etc/systemd/system/bootc-fetch-apply-updates.service.d/homelab.conf` overrides `ExecStart=` to run `homelab-upgrade --unattended` (reboots only if `:stable` changed).
- **`boot.automount` is masked** (`/dev/null`) to prevent idle unmounts from breaking OSTree `/boot` remounts ([upstream issue #86](https://github.com/cgwalters-forge/tracker/issues/86)). Verify with `findmnt /boot` (ext4, not autofs).
- **Greenboot rollback:** `rootfs/etc/greenboot/check/required.d/` requires `sshd` and `chronyd`, and, when the data disk is mounted, `photos-review`, Vaultwarden (`127.0.0.1:8000/alive`) and, once the Cloudflare token is enrolled, Caddy (`127.0.0.1:2020/health`), rolling back automatically on persistent boot failure. The container endpoints are what catch an image whose rootless Podman, quadlet generator or SELinux policy is broken while `sshd` is fine; each gets 90 s, so the check unit has a 420 s start budget and waits for the network (`After=network-online.target`, `Wants=network-online.target` in `greenboot-healthcheck.service.d/homelab.conf`). Only `greenboot` is installed (not the OSTree-only `greenboot-default-health-checks`). Pause auto-upgrades with `sudo systemctl disable --now bootc-fetch-apply-updates.timer`.

### Image Builds

Published tags on `ghcr.io/shivaism/homelab-os`:

| Tag | Meaning |
|---|---|
| `:stable` | Channel the server tracks |
| `:sha-<short>` | Per-commit build for pinning/rollback (commits that don't change the image aren't published) |
| `:sha-<short>-<date>` | Rebuild of an already-published commit with different bytes (e.g., newer Fedora packages from the weekly rebuild or a forced publish) |

- **OS builds (`build.yml`):** Tracks `quay.io/fedora/fedora-bootc:latest` (weekly rebuild Wed 17:00 UTC), resolves 7-day-cooled, unpinned `beszel-agent`, `gotohp-cli`, `Leaflet`, and `Tide` releases at build time, and checks out `shivaism/client-setup` via `CLIENT_SETUP_DEPLOY_KEY` for Fish config and `xterm-ghostty` terminfo. `scripts/image-fingerprint.sh` hashes files, modes, ownership, symlinks, and RPMs against `org.homelab.image-fingerprint` on `:stable` and skips publishing unchanged images (override via `workflow_dispatch` `force=true`). Docs, tests, and lint-only changes skip OS builds.
- **Caddy & lint (`build-caddy.yml`, `lint.yml`):** `Caddyfile` is validated in `lint.yml`; `build-caddy.yml` rebuilds `caddy-cloudflare` weekly (Tuesdays 17:00 UTC, ahead of Wednesday's Renovate PR; `caddy-dns/cloudflare` uses a 7-day cooldown) or on `containers/caddy/**` and shared publish/signing/resolver script changes.
- **Dependabot (`dependabot.yml`, `dependabot-auto-merge.yml`):** weekly PRs (Mondays 06:00 KST) for the pinned GitHub Actions and the Python lint tools, with a 14-day cooldown. All PRs (including major updates) get auto-merge enabled and merge once the `lint` and `build` checks pass. This needs "Allow auto-merge" in the repo settings, `sha_pinning_required` ("Require actions to be pinned to a full-length commit SHA"), and a branch rule on `main` that requires those two checks.
- **Container updates (`.github/renovate.json`):** Quadlet images in `rootfs/etc/containers/systemd/users/*/*.container` are digest-pinned (`Image=...@sha256:...`) and updated by Renovate (custom regex manager using `managerFilePatterns`) with a 7-day cooldown on third-party images (`0 days` on our already-cooled `caddy-cloudflare`). Updates batch into one PR on Wednesdays before `05:00 UTC`, auto-merge once checks pass, flow through the QEMU boot test into the signed `:stable` OS image, and apply in Thursday's `bootc` reboot window (covered by greenboot rollback). `podman-auto-update` is not enabled; `podman-image-prune.timer` cleans up unused images older than 14 days.
- **Gates & notifications:** `scripts/smoke-test.sh` gates every publish, and `scripts/package-diff.sh` prints package diffs in the job summary. Optional `NTFY_TOPIC` repo secret sends publish notifications.
- **Boot test and promotion:** A publish is two-stage. The unsigned candidate is pushed as `:sha-<short>`, `scripts/build-qcow2.sh` turns it into an amd64 disk with `bootc-image-builder`, and `scripts/boot-test.sh` boots it under QEMU (KVM if the runner has it, otherwise TCG) with a blank `data`-labelled volume attached. It passes only if `greenboot` went green (the `50-homelab-boot-ok` hook prints a `HOMELAB-OS-BOOT-OK` marker on the console and checks `greenboot-healthcheck.service`'s journal, with `scripts/boot-test.sh` requiring `greenboot_errors=0`; unit-tested by `scripts/test-greenboot.sh` in `lint.yml`), no unit other than `smartd.service` (no SMART drive in a VM; `BOOT_TEST_IGNORE_UNITS`) had failed, and `sshd` answered. The boot runs with `homelab.boot_test=1`, which makes the greenboot check skip the rootless container endpoints (CI cannot pull and start those images). Only then does the separate `sign-and-promote` job (`environment: signing`, scoped to `main`) download a checksum-verified `cosign` binary, sign the candidate digest, verify it, and move `:stable`. The `skip_boot_test` dispatch input (requires `force`) bypasses the boot test in an emergency, and the console log is uploaded as an artifact either way.
- **Scheduled builds & keepalive (`keepalive.yml`):** GitHub Actions auto-disables scheduled workflows after 60 days without commits. A weekly `keepalive.yml` job (Mondays 06:00 UTC) re-enables `build.yml` and `build-caddy.yml`, prunes GHCR version tags older than 28 days (keeping `:stable`/`:latest` and the five newest others), and pushes an empty commit if `main` has been idle for 40 days (floored at 30). `homelab-health` also alerts at `high` priority (`bootc-stale`) if the booted OS image is over 45 days old.
- **External credentials & expiries:**
  - Any custom Google Cloud OAuth consent screen (e.g., for `rclone` remotes) must be set to **In production**; in **Testing** mode refresh tokens expire after 7 days.
  - Changing the Google password revokes Gmail app passwords (`gmail_app_password.cred` used by `msmtp`) and invalidates `gotohp`'s `oauth_token` cookie (`gotohp.config.cred`).
  - GitHub enforces an expiration date on fine-grained personal access tokens (`github_token.cred` used by `github-export`), so rotate it before expiry.
- **Signing:** Both `homelab-os` and `caddy-cloudflare` are signed by digest in a dedicated `sign-and-promote` job (`environment: signing`, restricted to `main`) using a checksum-verified `cosign` binary (`scripts/install-cosign.sh`, tested by `scripts/test-install-cosign.sh`), `scripts/sign-image.sh`, and `scripts/promote-image.sh` with legacy `.sig` attachments (`--new-bundle-format=false --use-signing-config=false` for `containers/image` compatibility; `COSIGN_PRIVATE_KEY` / `COSIGN_PASSWORD` secrets stored in the `signing` environment; public key at `rootfs/etc/containers/homelab-image-signing.pub`). `rootfs/etc/containers/policy.json` rejects unlisted images, requires signatures for our images, accepts images already in local `containers-storage` (they were verified when pulled, and the boot test's `bootc-image-builder` reads the candidate from there), and explicitly allows unsigned official `vaultwarden/server`, `henrygd/beszel`, `cloudflare/cloudflared`, `karakeep-app/karakeep`, `karakeep-app/karakeep-chrome`, `getmeili/meilisearch`, `miniflux/miniflux`, and `library/postgres`.
  ```bash
  cosign verify --new-bundle-format=false --key rootfs/etc/containers/homelab-image-signing.pub ghcr.io/shivaism/homelab-os:stable
  cosign verify --new-bundle-format=false --key rootfs/etc/containers/homelab-image-signing.pub ghcr.io/shivaism/caddy-cloudflare:latest
  ```

<details>
<summary>Rotating the signing key</summary>

Two-step rotation avoids locking out the running server:

1. Generate a new key pair (`cosign generate-key-pair`), commit the new `.pub` alongside the old one (or trust both keys temporarily in `rootfs/etc/containers/policy.json`), push to `main`, and upgrade the server so it trusts both keys.
2. Update `COSIGN_PRIVATE_KEY` and `COSIGN_PASSWORD` in the `signing` environment's GitHub secrets, switch `policy.json` to the new key, push to `main` (re-signs `homelab-os`), and manually trigger `build-caddy.yml` via `workflow_dispatch` (pushing `policy.json` does not trigger `build-caddy.yml`) so `caddy-cloudflare:latest` re-signs with the new key too.

</details>

---

## Network

Real addresses live in the private `network-topology` repository (never commit them here): `<router-address>`, `<server-address>`, `<ap-address>`, `<oracle-address>`, `<vpn-client-subnet>`.

### Topology

```mermaid
flowchart TB
    Clients["Client Devices — Laptops, Chromebook, Phones (client-setup)"]

    subgraph Offsite["Edge & Offsite"]
        CF["Cloudflare Edge — DNS, Access, Tunnel (shiva.co)"]
        VM["Oracle VM — Witness (oracle-os: WireGuard, Mirrors, vm-health)"]
    end

    subgraph Home["Home Network — Zero Inbound WAN Ports (network-topology)"]
        Router["OpenWrt Router — Floor (VLANs, fw4, Split-Horizon dnsmasq)"]
        AP["OpenWrt Wi-Fi AP (Bridge + Beszel Agent)"]

        subgraph Server["Homelab Server — Workhorse (homelab-os)"]
            Caddy["Caddy (:443 LAN/VPN, :8081 Tunnel Origin)"]
            Services["Vaultwarden · Karakeep · Miniflux · Beszel Hub · photos-review · Samba"]
            Jobs["Nightly Backups · Sync · gotohp · homelab-health"]
        end

        Pixel["Pixel XL (Restricted LAN)"]
    end

    subgraph Storage["Offsite Cloud & Cold Media"]
        MainG["Main Google Account (Drive, Gmail, Contacts, Photos)"]
        BackupG["Backup Google Account (Encrypted Restic Drive)"]
        MirrorG["Mirror Google Account (Account Mirrors & gotohp Photos)"]
        USB["Cold-Backup USB Drives (exFAT)"]
    end

    Clients -- "Off-VPN: vault, keep & read APIs, Access dashboard" --> CF
    Clients -- "Off-VPN: wg-clients (:47123/udp)" --> VM
    Clients -- "LAN: *.shiva.co (:443), SMB (:445), SSH" --> Router

    CF -- "Outbound cloudflared tunnel" --> Caddy
    VM -- "wg-home (:47124/udp): VPN, VM backup, Beszel" --> Router

    Router -- "Bridge (ap-mgmt)" --> AP
    Router -- "Allow-listed LAN & VPN" --> Caddy

    Caddy --> Services
    Services -- "SMB Outbox" --> Pixel
    Pixel -- "Original-quality upload" --> MainG

    Jobs -- "github-export & drive-sync" --> MainG
    Jobs -- "Nightly restic (Apps, Docs, state, router & VM)" --> BackupG
    Jobs -- "Weekly gotohp upload" --> MirrorG
    Jobs -- "Manual cold-backup" --> USB

    VM -. "restic-copy (ciphertext pull)" .-> BackupG
    VM -. "One-way Drive, Gmail & Contacts mirrors (Main to Mirror)" .-> MirrorG
```

- **OpenWrt router** handles VLAN routing (`main`, `homelab`, `IoT`, `guest`, `ap-mgmt`), DHCP/DNS, and firewalling (the server adds its own input filter, see [Host Firewall](#host-firewall)). No inbound WAN ports are opened on the home router; interactive VPN remote access enters through the Oracle VM over `wg-home`, while allowed public service endpoints (`vault.shiva.co` client API sync, `keep.shiva.co` API-key client sync, `read.shiva.co` API-key client sync, and `dashboard.shiva.co`'s Access-gated read-only/no-logs Beszel view) connect outbound from the homelab server via its Cloudflare Tunnel.
- **WireGuard VPN** terminates on the Oracle VM and tunnels into the router (`vpn` interface, with `route_allowed_ips` set). Clients keep `<vpn-client-subnet>` source IPs; router allows VPN → homelab only for DNS, HTTPS, Samba (TCP 445), and laptop SSH.
- **Wi-Fi AP** sits on its management VLAN, reachable by the server via the router (`AP_ADDRESS`).

### DNS

| Name | Answered by | Result |
|---|---|---|
| `*.shiva.co` | Router (`address='/shiva.co/<server-address>'`) | `<server-address>` (no public wildcard in Cloudflare) |
| `vault.shiva.co` | Router locally (`<server-address>`); Cloudflare tunnel CNAME off-VPN | Split-horizon: direct LAN/VPN locally, API-only tunnel off-VPN |
| `keep.shiva.co` | Router locally (`<server-address>`); Cloudflare tunnel CNAME off-VPN | Split-horizon: direct LAN/VPN locally, API-key-only tunnel off-VPN |
| `read.shiva.co` | Router locally (`<server-address>`); Cloudflare tunnel CNAME off-VPN | Split-horizon: direct LAN/VPN locally, API-key-only tunnel off-VPN |
| `dashboard.shiva.co` | Router locally (`<server-address>`); Cloudflare tunnel CNAME off-VPN | Split-horizon: full access + local agent WebSockets on LAN/VPN; Access-gated read-only/no-logs view off-VPN |
| `vpn.shiva.co` | Router `server=` → Cloudflare CNAME → `oracle.shiva.co` | `<oracle-address>` |
| Other public names | Router `server=` → Cloudflare | Public record |

Every public `shiva.co` name that should bypass `<server-address>` locally needs **both** a Cloudflare record and a `server=/<name>/127.0.0.1#5453` line on the router (`127.0.0.1#5453` is `https-dns-proxy`, the router's DNS-over-HTTPS upstream; without the `server=` line, `address='/shiva.co/...'` routes it to the server). Do **not** add `server=/vault.shiva.co/...`, `server=/keep.shiva.co/...`, `server=/read.shiva.co/...`, or `server=/dashboard.shiva.co/...` lines on the router so LAN and VPN clients (and local Beszel agents) hit `<server-address>` directly.

### Host Firewall

`rootfs/etc/sysconfig/nftables.conf` loads `table inet homelab` through `nftables.service`: a second layer behind the router, which still decides which VLANs reach the server. Input policy is `drop`; established traffic, loopback, ICMP and DHCP/DHCPv6 replies are accepted, and TCP `22`, `80`, `443`, `445` plus UDP `443` (HTTP/3) are accepted only from the `allowed4`/`allowed6` sets. Outbound traffic is not filtered, and everything else that listens (Vaultwarden, Karakeep, Miniflux, Beszel, `photos-review`) is bound to loopback.

The sets start as the private ranges (`10/8`, `172.16/12`, `192.168/16`, `fc00::/7`, `fe80::/10`), which already drops any public source address. To narrow them to the real VLAN and VPN subnets (use the same ones as `caddy-allowed.caddyfile`), put this in the host-only `/var/lib/homelab/config/firewall-local.nft` (created empty at boot), then `sudo systemctl restart nftables.service`:

```nft
flush set inet homelab allowed4
add element inet homelab allowed4 { <main-vlan>/24, <homelab-vlan>/24, <vpn-client-subnet>/24 }
```

> [!WARNING]
> The ISP offers no IPv6, so there is normally nothing to allow-list for it; if that ever changes, check `ip -6 addr show scope global` on the server first. If the LAN hands out a delegated IPv6 prefix and clients reach the server over it (Samba by hostname on macOS often does), add that prefix to `allowed6` the same way, or those clients are dropped. `nftables.service` applies the shipped rules and then `firewall-local.nft` through `/usr/libexec/homelab/firewall-load` (not an `include`, which `nft` cannot read under SELinux); a syntax error in `firewall-local.nft` is logged (`journalctl -u nftables.service`) and the file is skipped, while the shipped rules stay loaded. Because those allow every private range, a skipped file leaves `/run/homelab-firewall-local.failed`, which `homelab-health` raises as a `high` alert until a reload succeeds; it also raises `high` if the table is missing altogether. Dropped packets are logged at a low rate: `journalctl -k -g HOMELAB-DROP`. To switch the filter off in an emergency: `sudo nft delete table inet homelab` (until the next reload or boot).

### Runbooks

```bash
dig +short vault.shiva.co && dig +short vpn.shiva.co    # expect <server-address>, then <oracle-address>
curl -sI https://vault.shiva.co | head -n 1             # trusted TLS from LAN/VPN
```

- **Add internal service:** Add a matcher/handle in `Caddyfile` (router wildcard already covers `*.shiva.co`).
- **Add public service:** Add Cloudflare record + `uci add_list dhcp.@dnsmasq[0].server='/<name>/127.0.0.1#5453'` on router + restart `dnsmasq`.
- **Remove public name:** Delete Cloudflare record, remove router `server=` line, and add empty `uci add_list dhcp.@dnsmasq[0].address='/<name>/'` (returns NXDOMAIN instead of falling back to `<server-address>`).
- **Change server / AP IP:** Update router `address` lines (for server), `caddy.env` (`ROUTER_ADDRESS`/`AP_ADDRESS`), restart Caddy, and update `network-values.md`.
