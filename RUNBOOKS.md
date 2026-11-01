# Runbooks

Five sections: two planned changes (runbooks 1–2), the remote-access design
(runbook 4), a ladder for bringing the routers into IaC (runbook 5), and a list of
further ideas for the OCI VM (section 3). The file is tracked in git. Some of what
it describes is now in the image; each runbook says which parts are still planned.
Account naming: **A** = personal Drive (documents bisync), **B** = secondary account
(documents mirror), **C** = restic target (`gdrive:Backups`).

---

## 1. Offsite backup to an Oracle Cloud VM (restic → rest-server)

> **Note (2026-11).** The offsite copy already works, differently: the homelab
> copies its restic repository to the Oracle VM over SFTP, by hand. There is no
> rest-server on the VM yet. This runbook describes the planned append-only
> rest-server hardening of that target, and stays here for when that work
> happens. What runs today is described in the README, under "Offsite copy to
> the Oracle VM".

### Design decisions

- **Target**: restic's REST server (`rest-server`) on the OCI VM, in `--append-only`
  mode behind Caddy. Append-only is the point of the second target: a compromised
  homelab (which holds working credentials for Account C) cannot delete the offsite
  copies. Retention on the OCI repo is applied by logging into the VM, not by the
  homelab.
- **VM shape**: the existing Ampere A1 instance (2 OCPU / 12 GB), which sits within the
  Always Free envelope (4 OCPU / 24 GB per tenancy). The account is PAYG, which keeps
  Always Free resources free and removes the two free-tier pain points: A1 "out of
  capacity" errors and idle-instance reclamation (both apply to free-tier accounts,
  not PAYG). rest-server itself is I/O forwarding — negligible CPU/RAM; the shape
  constraint is quota, not workload.
- **Staying free on PAYG**: charges only occur beyond Always Free limits. Checks before
  and after changes: total A1 usage ≤ 4 OCPU / 24 GB, total boot + block volumes
  ≤ 200 GB, egress ≤ 10 TB/month. Set a **budget alert at $1** (Budgets → alert rule)
  so any accidental charge emails instead of billing silently.
- **Data flow**: `restic copy` from the Account C repo (`rclone:gdrive:Backups`) to the
  OCI repo, not a second local backup. The nightly 02:00 backup stays the single
  writer; the copy job streams Google → server → OCI and is incremental (snapshots
  already copied are skipped).
- **Credentials**: same repository password as the Account C repo (stored once in
  Vaultwarden + paper). A separate basic-auth password protects the rest-server
  endpoint. Both live as `systemd-creds` files; the OCI repo URL (which embeds the
  basic-auth credentials) is loaded as a credential, never written into the unit.
- **Retention**: OCI repo keeps longer than the primary — suggested
  `--keep-daily 14 --keep-weekly 8 --keep-monthly 12`, applied by hand on the VM
  (append-only blocks `forget` from the homelab by design). Prune quarterly.
- **Known conflict**: append-only vs automated retention is a deliberate trade — the
  safer choice costs a manual quarterly prune over SSH.

### Runbook — the VM (done once, outside the bootc image)

1. **Use the existing Ampere instance.** No new VM needed. Confirm no other A1
   instance or block volume in the tenancy is consuming the free envelope, then set
   the $1 budget alert.
2. **DNS**: point `restic.<your-domain>` at the VM's IP (A record). A *reserved*
   public IP survives instance recreation, so DNS doesn't silently break.
3. **Firewall**: OCI security list allows ingress 443 (TCP, anywhere) and 22 (from
   home). Everything else blocked.
4. **Install rest-server** on the VM (binary from the `restic/rest-server` GitHub
   releases; v0.14.0 ships `linux_arm64.tar.gz` with a signed `SHA256SUMS`), with a
   systemd unit roughly:

   ```ini
   [Service]
   ExecStart=/usr/local/bin/rest-server --append-only \
       --data /var/lib/restic --htpasswd /etc/restic/htpasswd
   ```

   Create the htpasswd with one user (e.g. `homelab`) and a generated password:
   `htpasswd -B -n homelab` (bcrypt). Store that password in Vaultwarden.
5. **Install Caddy** on the VM, Caddyfile:

   ```
   restic.<your-domain> {
       reverse_proxy localhost:8000
   }
   ```

   Caddy obtains the Let's Encrypt certificate automatically. rest-server listens on
   localhost only.
6. **Create the OCI repository** — from the homelab, via the wrapper (see below), run
   `restic init` against the OCI repo.

### Runbook — the homelab side (in-repo work, when implemented)

1. **`restic-backup`** gains a `copy` subcommand: `restic copy --from-repo
   rclone:gdrive:Backups` to the OCI repo (destination via `RESTIC_REPOSITORY`),
   using `--from-password-file` for the source and the loaded URL credential for the
   destination. Needs three credentials loaded: `restic_password`,
   `rclone.conf`, and the new `restic-oci-url`.
2. **Units**: `homelab-restic-copy.service` + `.timer`, after the primary backup
   completes (e.g. timer at 03:00 with `After=`/`Requires=` on
   `homelab-restic-backup.service`, or midday — anything clear of the 04:00 upgrade).
   Same discipline as the primary: `RuntimeMaxSec=90min`, `Nice=10`,
   `IOSchedulingClass=idle`, and an `ExecStartPost` recording
   `backup-succeeded restic-oci`.
3. **Health**: an `expected-backups`-style entry for the OCI repo so `homelab-health`
   alerts when copies stop landing; extend the weekly check timer to `restic check`
   the OCI repo too (reads are allowed under append-only).
4. **Smoke test**: copy check in `scripts/smoke-test.sh` where the restic checks live.

### First-run verification

```bash
# on the homelab, through the wrapper:
restic-run copy                      # copies existing snapshots
restic-run snapshots --repo <oci>    # confirm via the OCI repo
# on the VM, quarterly:
restic forget --prune --keep-daily 14 --keep-weekly 8 --keep-monthly 12
```

### Portability (the answer to "what if Oracle reduces the free quota again")

The repo is a plain directory of restic files — nothing ties it to the VM. If the
instance is reclaimed, the quota shrinks below 2 OCPU / 12 GB, or the account is
closed, the migration is: stand up any Linux box, `rsync` the repo directory over,
point Caddy/DNS at it, and update the `restic-oci-url` credential on the homelab.
Same password, same snapshots. Keep the VM disposable (rest-server + Caddy only) so
the exit stays cheap.

**One-time exercise, after the first real data lands:** copy the repo directory to
the Mac (or any spare machine) and run `restic snapshots` against it using the
password from Vaultwarden. This proves the exit path works before it's needed.

Worst case of an OCI policy change is losing one of three copies (local, Account C
Drive, OCI) — a temporary return to the two-copy status quo, not data loss.

### Caveats

- OCI free tier egress (10 TB/month) dwarfs the nightly incremental.
- The VM is outside the IaC perimeter — hand-configured once, documented here so it
  isn't tribal knowledge.
- **Terraform/OpenTofu for the OCI + DNS layer — considered and deferred (2026-10)**:
  the tenancy's resources (instance, reserved IP, security list) and the Cloudflare
  record are exactly what the OCI and Cloudflare providers are for, and this is the
  only place Terraform legitimately fits the stack — it cannot manage the OpenWrt
  routers. Deferred because the tenancy is one instance and one DNS record; trigger
  to revisit: the OCI layer grows past that (e.g. runbook 3's ideas materialize).

---

## 2. Documents mirror to Google Account B (one-way, now)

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
- **README correction needed** (separate change, not yet made): the "Documents"
  bullet says *"Account B holds the restic snapshots"* — that target is Account C.

---

## 3. Other uses of the OCI VM — ideas for later, not committed

Context: the new Always Free cap is 2 OCPU / 12 GB total, so there is no room for a
second A1 instance — every idea below shares the one VM. The test for each candidate:
*if this VM were deleted tonight, what breaks, and how long to rebuild?* Anything
failing that test (stateful apps of record, media, home automation) stays off it.
Dependency direction must remain homelab → OCI → internet, outbound only: OCI may
never be something the homelab needs to boot or function. (Runbook 4's remote-access
tunnel is a conscious, mitigated exception — see its break-glass fallback.)

Ideas 1 (tunnel host) and 2 (VPN endpoint) were promoted into runbook 4. Remaining:

1. **Outside-in monitoring.** Alerting currently dies with the homelab. A cron on the
   VM probing the homelab's services and DNS — plus a tiny status page — adds the
   vantage point that can't exist from inside. Complements healthchecks.io as the
   dead-man's switch; can also verify from outside that the nightly offsite copy
   actually landed.
2. **Secondary DNS.** Only if the DNS story has a single point of failure worth
   fixing: a hidden secondary (NSD/PowerDNS as slave) is classic redundancy for
   near-zero resource cost.
3. **Self-hosted GitHub Actions runner** — probably drop entirely. The image already
   builds on GitHub's own runners, and the homelab is x86_64 (Intel J6412), so the
   ARM VM offers no native-arch benefit: it could only build the amd64 image under
   qemu emulation (very slow) or produce an arm64 image that would never be deployed.
   The one residual value — deeper testing than build-time lint (a bootc image run as
   a podman container) — works just as well as a CI job on GitHub's own amd64
   runners, without adding a long-lived credential to the box holding
   `/var/lib/restic`. If ever revisited, isolate hard: dedicated user or rootless
   podman, never the same trust domain as the backup server.

---

## 5. OpenWrt routers into the IaC perimeter (planned ladder)

Goal: the two routers' configuration lives in git, is checked against reality, and
can be re-derived instead of hand-maintained. Three tiers, in increasing commitment;
recommended to climb in order. Throughout, the homelab is the control node and all
traffic is homelab → router, outbound-initiated — consistent with the unreachable-
router model in runbook 4.

### Tier 1 — Drift detection (read-only, fold into the router-backup job)

The nightly router-backup job already SSHes to each router for
`sysupgrade -b`. Extend it to also fetch `/etc/config/*`, `/etc/sysupgrade.conf`, and
`opkg list-installed`, and diff against a committed baseline in the homelab repo.
Divergence → `homelab-notify` alert (same pattern as `expected-backups`).

Value: git becomes the record of what the routers should look like, checked nightly.
Catches forgotten hand-edits. ~30 lines added to a job that already exists.

### Tier 2 — Declarative apply (push)

`router-apply` on the homelab (libexec, house style): SSHes to a router and
converges its config to the committed state — `uci import`/`batch` plus service
reloads, with a `--diff` mode showing what would change before applying. First
resident: the failover watchdog from runbook 4, and the AWG configs. The script also
self-heals its own `/etc/sysupgrade.conf` listing. Deliberate changes become: edit
git → `router-apply` → commit; Tier 1 drift detection verifies the apply landed.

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

Tier 1 now: the router-backup job it builds on exists (highest value per line). Tier 2 when
the watchdog is built. Tier 3 when router config churn justifies the flash-and-
canary workflow.

---

## 4. Remote access via an OCI VPN endpoint (planned design)

Move the AmneziaWG server from the gateway router to the OCI VM. Inbound, nothing
reaches the router at all; clients reach the home LAN through OCI, and the home
router only ever dials *out* to OCI. Clients stay split-tunnel: only home-LAN
destinations ride the tunnel; everything else goes direct from the client.

### Design decisions

- **Split-tunnel, not full tunnel.** Client `AllowedIPs` = home LAN ranges (+ LAN
  DNS). Full-tunnel-through-home was rejected: it adds latency to all browsing,
  burns home upload bandwidth, and counts OCI egress for no benefit. The security
  goal — no inbound path to the router — is fully met by the split design.
- **Latency**: OCI region is Chuncheon, home is Seoul (~80 km). Expected added RTT is
  a few milliseconds — negligible next to remote-desktop latency itself.
- **Trust shift, accepted**: tunneled traffic transits Oracle instead of (only) the
  home ISP. AmneziaWG's obfuscation stays worthwhile — the DPI that matters is on the
  *client's* network (hotels, airports), which this move does not change.
- **Two failure domains for remote access, accepted with mitigation**: client → OCI →
  router. If either hop fails, no remote access — mitigated by the break-glass
  fallback below. The homelab itself never depends on OCI to function.
- **Zero WAN exposure**: after cutover, the router listens on nothing; the home→OCI
  leg is outbound-initiated with persistent keepalive, so a changing home IP doesn't
  matter and no port-forward exists to maintain.

### Topology

```
clients (phone/laptop)
   │  AWG, split-tunnel: AllowedIPs = LAN ranges + LAN DNS
   ▼
OCI VM ── awg-go, one interface, two peers (clients + home router)
   │      ip_forward on; nftables forwards between peers, no NAT into LAN
   │      MTU tuned on both legs (double encapsulation)
   ▼ (AWG/WG site-to-site, outbound-initiated from home, keepalive)
router (OpenWrt) ── routes client subnet into the LAN; listens on nothing
   ▼
homelab, PCs, …
```

- One AWG interface on the VM can carry both peers, distinguished by `AllowedIPs`:
  client peers get the tunnel subnet, the router peer gets the home LAN ranges.
- **Why the site-to-site leg terminates on the router, not the homelab**: the tunnel
  endpoint must not share a failure domain with the thing most likely to need
  fixing remotely. Homelab-down-while-away is the likeliest fallback scenario; with
  the leg on the router, the tunnel still works and the homelab can be fixed
  remotely, so break-glass stays rare. Terminating on the homelab (better patch
  story, IaC-managed) would make every failed upgrade a break-glass event, and
  needs a LAN static route or NAT that breaks the no-NAT rule. Related precision:
  "zero WAN attack surface" means zero *listening/authenticated* surface — the
  router's tunnel port still processes unauthenticated packets through the AWG
  parser (as it does today), so router AWG packages staying current still matters.
- Separate keypairs per peer; keys are hand-managed on the VM (outside the IaC
  perimeter, documented here).
- The OCI side forwards, it never NATs into the LAN — clients should see LAN hosts as
  themselves.

### Break-glass fallback (non-negotiable part of the design)

The router keeps its AWG *server* config (keys, interface, peers) intact but inert:
the OpenWrt firewall rule accepting inbound UDP to the AWG port from the WAN zone is
disabled, so nothing reaches the daemon. "Break-glass" is re-enabling that one rule —
the config must never need re-provisioning, because there is no remote path to do it.

Two layers make the fallback real, because a disabled rule needs some other path:

1. **Automatic failover watchdog on the router** (preferred): a small OpenWrt script
   (init + cron) probes the *tunnel path* — a ping across the site-to-site tunnel to
   the VM's tunnel IP, which fails when OCI is down *or* the tunnel is broken, i.e.
   the actual condition under which clients lose their path. A public-endpoint probe
   would miss the second case, so it must not be used. After ~15 minutes of failure
   it enables the router's own AWG allow rule (an nftables rule it owns directly,
   with no cross-device admin access) and alerts via ntfy ("fallback is live");
   after ~10 minutes of stable recovery it re-disables the rule and alerts again.
   Probing continues during fallback, so recovery is automatic and symmetric.
   Placement rationale: the likeliest fallback scenario is the homelab being broken,
   and a homelab watchdog would die with it; the router is up whenever the LAN is
   up — the same always-on property that made it the tunnel endpoint — and if the
   router is down, remote access is moot anyway, so the watchdog's failure domain
   matches its function. It also makes the router the single writer for all
   home-IP state: DDNS and the fallback rule. Costs, taken consciously: the script
   lives outside the IaC perimeter, must be listed in `/etc/sysupgrade.conf`
   (custom files are lost on firmware upgrades otherwise), and gets no
   greenboot-style gating — keep it ~30 lines and boring, and have the router ping
   healthchecks.io so external monitoring catches a broken script.
2. **A human at home**: the backstop for "router up but watchdog script broken" —
   the residual risk of putting logic on the least-managed device. Talk-through to
   re-enable the rule.

A second independent remote-access channel (e.g. Tailscale on the router) would also
work, but adds a third-party trust relationship; start with the watchdog, add more
only if it proves insufficient.

Test the whole path from home *before* leaving on a trip: block OCI artificially,
watch the watchdog flip the rule, connect via the fallback profile, and roll back.
Being locked out while away is the failure mode this exists to prevent. Expect to
need the fallback when OCI is down or the quota/account situation changes (see
runbook 1, Portability).

### DNS after the move

- **Clients need no DDNS.** Client profiles point at `vpn.<your-domain>` → OCI's
  public IP. Reserve the IP on the instance (don't rely on the ephemeral one — it
  changes if the instance is recreated, which is exactly the scenario being hedged).
- **Keep the router's Cloudflare DDNS running, always**, with a changed role: the
  break-glass client profile must resolve the *home* IP on the day it's needed, and
  the record must survive the homelab being down — which is exactly the scenario
  that makes the fallback necessary. Single writer: the router, as today. Consider
  renaming the record (e.g. `fallback.<your-domain>`) so it's clearly consumed by
  the fallback path only. The privacy cost of publishing the home IP drops to
  nearly zero after the cutover: the router listens on nothing, so a discovered IP
  reveals an unreachable host — the record is a beacon with no door behind it.
  With the watchdog on the router (see Break-glass), the router is the single
  writer for all home-IP state: DDNS and the fallback rule.

### Implementation checklist

1. **VM**: install `amneziawg-go` + `amneziawg-tools` (`awg`, `awg-quick`;
   userspace, no kernel module needed on the VM). Create the interface with two
   peers; enable `net.ipv4.ip_forward`; nftables rules forwarding between the peers,
   drop everything else inbound except the AWG port and 22/443.
2. **Router**: add an AWG client interface dialing out to the VM (keepalive 25s),
   routing the client tunnel subnet to the LAN. No WAN listeners remain — remove the
   old AWG port forward/allow rule after cutover.
3. **MTU**: with two encapsulation layers, set the client interface MTU around
   1360–1380 to avoid fragmentation stalls on large transfers (SSH, restic copy).
4. **Client profiles**: one profile per device, split-tunnel `AllowedIPs`, LAN DNS
   server; keep the break-glass profile alongside (targeting the DDNS name for the
   home IP, not the static OCI endpoint).
5. **Failover watchdog**: the router script from the Break-glass section — tunnel
   ping, hysteresis (15 min failed → flip, 10 min stable → unflip), ntfy alerts on
   every transition, healthchecks.io ping, listed in `/etc/sysupgrade.conf`; ship it
   enabled from the start, not retrofitted.
6. **Verification, from home**: client ping LAN IP, SSH to the homelab, remote
   desktop to the PC; `nmap` the home IP from outside to confirm zero open ports;
   force the failover (block OCI, watch the watchdog flip the rule, connect via the
   fallback profile, roll back); then travel and confirm it works from outside.

### Interaction with the other runbooks

- Shares the VM with the rest-server (runbook 1) — restic over HTTPS (TCP/443) and
  AWG (UDP) coexist behind the same security list; no Caddy involvement for AWG.
- Composes with the router-backup job in the README: the homelab SSHes *out* to the
  routers, which already fits the unreachable-router model.
- The portability principle still holds: if the VM dies, remote access falls back to
  break-glass, and the backup repo migrates per runbook 1.
