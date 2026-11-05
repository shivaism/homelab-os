# Runbooks

Two planned changes: the documents mirror (runbook 1) and a ladder for bringing the
routers into IaC (runbook 2). The file is tracked in git. Some of what it describes
is now in the image; each runbook says which parts are still planned.
Account naming: **A** = personal Drive (documents bisync), **B** = secondary account
(documents mirror), **C** = restic target (`homelab:Backups`).

> The Oracle VM runbooks — the append-only rest-server offsite target, other uses of
> the VM, and remote access through it — live in the `oracle-vps` repo's RUNBOOKS.md:
> each of them is executed on or against the VM, which that repo defines.

---

## 1. Documents mirror to Google Account B (one-way, now)

### Design decisions

- **Direction**: one-way `rclone sync personal: → gdriveb:` — Account B is a replica
  of Account A's Drive. Remote-to-remote (streams through the server); the local
  `documents/` tree is untouched, so no contention with the bisync, watcher, or Samba.
  Includes `Projects/`, because the source is `personal:` itself.
- **Deletions propagate** (true mirror), guarded by `--max-delete`, a **file count** in
  both bisync and plain sync (corrected from an earlier note that claimed a percentage;
  bisync's `--max-delete` counts files too) — the bisync uses `--max-delete 20`.
- **Least-privileged token**: `drive.file` scope on Account B suffices (rclone only
  touches files it created there). Own config file `rclone-mirror.conf`, revocable
  alone, per the existing token-isolation principle.
- **Stateless**: no bisync workdir, no `StateDirectory=` — just a cache dir for the
  writable rclone.conf copy (tokens refresh, same pattern as `drive-sync`).
- **Cadence**: every 6 hours (`OnBootSec` + `OnUnitActiveSec`), not 15 minutes — a
  replica doesn't need Drive-edit freshness and it quarters the API load.
- **Two-way later** (planned): re-mint the `gdriveb` token with full `drive` scope,
  swap `sync` for `bisync` with an initial `--resync` (trivial, because B is then a
  byte-identical replica — nothing to reconcile), add `StateDirectory=`/workdir, move
  the leg onto the 15-minute cadence. The one-way phase makes the upgrade low-risk.

### Files (when implemented)

- `rootfs/usr/libexec/homelab/drive-mirror` — ~15 lines: copy the cred to the cache
  dir, `exec rclone sync personal: gdriveb: --config ... --max-delete 25
  --drive-export-formats docx,xlsx,pptx --log-level INFO`.
- `homelab-drive-mirror.service` — same sandbox block as `drive-sync.service`, minus
  `ReadWritePaths` and `StateDirectory`; `User=docs-sync`.
- `homelab-drive-mirror.timer` — ships **disabled** (like `homelab-drive-sync.timer`),
  enabled once the credential exists.

### Runbook — token setup (Mac + server, done once)

1. On the Mac, create the remote in its own config (remote must be named `gdriveb`):

   ```bash
   rclone --config ~/rclone-mirror.conf config
   ```

   Type `drive`, scope `drive.file` (option 3), sign in as Account B.
2. Copy to the server and encrypt, then delete the plaintext (same flow as the other
   tokens):

   ```bash
   scp ~/rclone-mirror.conf homelab:rclone-mirror.conf
   # on the server:
   sudo systemd-creds encrypt --with-key=host --name=rclone-mirror.conf \
     ~/rclone-mirror.conf /var/lib/homelab/secrets/rclone-mirror.conf.cred
   shred -u ~/rclone-mirror.conf    # on both machines
   ```
3. First run, watched — the initial run pushes the whole tree to B and may take a
   while:

   ```bash
   sudo systemd-run --wait --pipe -p CacheDirectory=drive-mirror \
     -p LoadCredentialEncrypted=rclone-mirror.conf:/var/lib/homelab/secrets/rclone-mirror.conf.cred \
     /usr/libexec/homelab/drive-mirror
   ```
4. Enable the timer: `sudo systemctl enable --now homelab-drive-mirror.timer`.

### Notes

- **Account concentration**: B now holds the documents mirror; C holds restic. The
  two offsite copies remain on separate accounts, as intended.

---

## 2. OpenWrt routers into the IaC perimeter (planned ladder)

Goal: the two routers' configuration lives in git, is checked against reality, and
can be re-derived instead of hand-maintained. Three tiers, in increasing commitment;
recommended to climb in order. Throughout, the homelab is the control node and all
traffic is homelab → router, outbound-initiated — consistent with the
unreachable-router model in the `oracle-vps` remote-access runbook.

### Tier 1 — Drift detection (done: 2026-11)

The nightly router-backup job already SSHes to each router and captures
`sysupgrade -b`, the package list (`apk` — OpenWrt has moved off opkg — not
`opkg list-installed` as this runbook used to say), and the firmware release.
`router-drift` runs after it: it redacts secret-bearing options out of the
snapshot, compares with the committed baseline in the private
`network-topology` repo (fetched nightly through the GitHub API), and alerts
via `homelab-notify` on divergence. Secrets are never committed anywhere; the
unredacted record stays in the restic-encrypted snapshots. The baseline's
home in a dedicated private repo, rather than this one, is because this repo's
image is public and the configs hold real IPs and hostnames.

### Tier 2 — Declarative apply (push)

`router-apply` on the homelab (libexec, house style): SSHes to a router and
converges its config to the committed state — `uci import`/`batch` plus service
reloads, with a `--diff` mode showing what would change before applying. First
resident: the failover watchdog from the `oracle-vps` remote-access runbook, and the
AWG configs. The script also self-heals its own `/etc/sysupgrade.conf` listing.
Deliberate changes become: edit git → `router-apply` → commit; Tier 1 drift
detection verifies the apply landed.

Off-the-shelf alternative: Ansible over SSH (idempotency, check mode). For a fleet
of two, likely not worth its ceremony: OpenWrt has no Python, so it runs in
`raw`/shell mode or needs `python3-light` installed. **Decided (2026-10): bespoke
scripts, no Ansible for now.** Trigger to revisit: the fleet grows (roughly, a
fourth or fifth bespoke script wishing it were a framework), or hands other than
yours start touching router config.

### Tier 3 — Image builds (the bootc philosophy, applied to routers)

The OpenWrt Image Builder runs in a container; takes a `files/` overlay (full
config tree) and a package list (including `amneziawg-*`), and emits flashable
sysupgrade images per device profile. Pipeline mirrors the bootc one:

- Versioned CI builds, one profile per router.
- Config baked into the image — files in the image survive firmware upgrades
  natively, permanently solving the `/etc/sysupgrade.conf` fragility.
- **Canary rollout across the two routers**: flash router 1, verify (healthcheck
  ping, tunnel, watchdog), then flash router 2.
- **Keep-settings wrinkle, decide deliberately**: `sysupgrade` defaults to keeping
  settings, which fights "config comes from the image". Proposal: routine upgrades
  keep settings (Tier 1 drift detection watching), plus a periodic or event-driven
  `sysupgrade -n` full reflash that re-derives everything from the image — the
  greenboot-equivalent "return to declared state".
- **Secrets**: never bake WG private keys or tokens into images. Keys stay on the
  devices; the nightly router backup captures them (restic-encrypted), and the
  committed config references them.

Middle option skipped deliberately: ASU (Attended Sysupgrade) builds custom
*package* sets but not config files — half of Tier 3, without the control.

### Sequencing

Tier 1 is done (2026-11). Tier 2 when the watchdog is built. Tier 3 when router
config churn justifies the flash-and-canary workflow.
