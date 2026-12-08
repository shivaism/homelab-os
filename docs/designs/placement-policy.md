# Service Placement Policy

A standing policy for choosing which platform hosts each service — the OpenWrt router, the `homelab-os` server, and the Oracle VM — so placement is decided once from principles instead of re-litigated per service. Future design docs should cite it and answer it explicitly, the way they already answer the backup doctrine. The Oracle VM's backup and Beszel-agent designs (written 2026-11/2026-12 while the VM moved to the public [`oracle-os`](https://github.com/shivaism/oracle-os) image; the design docs retired with the private `oracle-vps` repository after the migration) are the cases that made the pattern worth writing down.

## Contents

- [Overview](#overview)
- [Roles](#roles)
- [Placement Questions](#placement-questions)
- [Default Placement](#default-placement)
- [Platform Constraints](#platform-constraints)
- [Transit Workloads](#transit-workloads)
- [Standing Invariants](#standing-invariants)
- [Worked Examples](#worked-examples)
- [Adding a Platform](#adding-a-platform)
- [Governance](#governance)

---

## Overview

The estate has converged on a shape worth naming: a **floor** that is true before and without everything else, a **workhorse** that holds the data and serves the household, and a **witness** that lives offsite and sees the truth when the house cannot. The principle that separates the last two:

> Content can be briefly unavailable without a disaster; coordination cannot.

Monitoring, remote access, sync, mirrors, and keys are coordination. If coordination dies *during* an outage, the outage becomes a disaster — so coordination lives offsite and content stays on-site. The standing test for any proposed service is the Thursday `04:00` upgrade window: *while the server reboots, what still works?* DNS and DHCP, the WireGuard entry point, the Google account mirrors, and external `healthchecks.io` + `vm-health` alerting. Every service that grows that list belongs offsite; everything else is a candidate for the server.

## Roles

| Role | Platform | Essence | Tenants |
|---|---|---|---|
| **Floor** | Router | Must hold before and without everything else | `dnsmasq` (split-horizon DNS, DoH upstream), DHCP, `fw4`, chrony NTP, CrowdSec and banIP at the edge, the `wg-home` peer |
| **Workhorse** | Server | Holds the data, serves the household at LAN speed | Caddy, Vaultwarden, Karakeep, the photos pipeline, Samba, `drive-sync`, every backup producer, `homelab-health` |
| **Witness** | VM | Independent of the house; sees the truth when the house cannot | WireGuard entry point, Google account mirrors, `repo-copy`, `vm-health`, and `beszel-agent` (SSH-mode sensor polled over `wg-home`) |

The AP is a satellite: it bridges into the router, runs a Beszel agent, and carries nothing else — permanently.

Two words used throughout: a **witness** observes, reports on, or unlocks other platforms; a **patient** is a service whose downtime is tolerable because it is content or convenience, not coordination. Every placement question below is a way of asking which one a service is.

## Placement Questions

Ask in order. The first question with a decisive answer wins; later questions refine what the earlier ones grant.

1. **Must it run before or without the server?** Anything that must be true for the network to exist — DNS, DHCP, firewalling, NTP, first-hop routing — is Floor and lives on the router. Keep this set nearly empty on purpose: the router's value is not having features.
2. **Must it survive the server's worst day?** Reboots, hardware death, house power loss, WAN loss from the server's side. Services needed *to fix* the server, or that protect the household *while* the server is down, go on the VM.
3. **Is it a witness or a patient?** A witness must not share a failure domain with what it watches, and its own dead-man's switch must sit outside every platform in the estate (healthchecks.io fills this today for both the server and the VM). A patient may live anywhere convenient.
4. **Where does its data already live?** Data gravity beats placement preference. Bulk local data (photos, media, downloads) belongs where the disks are; a 100 GB VM never becomes a waypoint for household data. Small deltas and ciphertext may travel; primary payloads do not.
5. **How large is the blast radius?** Anything holding modify-scoped credentials to an external account belongs on the platform with the least other stuff and the strictest sandboxing — per-job users, per-job `.cred` tokens, fail-closed guards — which is the VM's existing pattern. The Main/Backup/Mirror Google account split is the same principle applied to identities.
6. **Can the platform's rebuild model carry it?** The server rebuilds from the bootc image plus `/var/lib/homelab/` and `/var/srv/data/`; the VM rebuilds from the imported `oracle-os` seed image (converging to `:stable` on first boot) plus the staged backup and Vaultwarden; the router rebuilds from a sysupgrade archive. A service that cannot be expressed in its platform's infrastructure-as-code and restored from the existing chain is a snowflake: reject it or redesign it.
7. **What does it cost to manage from the Mac?** The VM is the cheapest to change (git, SSH); the server costs an image CI cycle; the router costs the most of all (console paste limits, `uci` quirks, sysupgrade discipline). Cost is a tiebreaker, not a reason.

## Default Placement

**When no question vetoes, a new service lands on the server.** The server is where the plumbing already exists — `lib.sh`, `backup-succeeded` stamps, probes and `expected-backups`, rootless quadlets, the restic and cold-backup chains — and where mistakes are cheapest to undo.

The VM is **not** the default landing zone. Admission to the VM is deliberate, granted only by questions 2, 3, or 5, because the VM is a single Always Free instance whose loss would hurt in several ways at once; every additional tenant compounds that. The router's admission bar is effectively "are you DNS, DHCP, firewall, NTP, or a WireGuard endpoint?" — otherwise no.

## Platform Constraints

| | Router / AP | Server | VM |
|---|---|---|---|
| Resources | 16 MB flash, small RAM (AP: 256 MB) | 256 GB NVMe + 2 TB SSD, low-power J6412 (4 cores) | 2 OCPU, 12 GB RAM, ~100 GB total (boot + state), ARM-only |
| Packaging | procd init scripts, nothing else | Rootless Podman quadlets or native systemd units | Native static binaries under systemd; **no container runtime, by design** |
| State model | Config only, everything in `sysupgrade -b` reach | `/var/srv/data` + `/var/lib/homelab`, both in the backup chains | `/var/srv/state` on a separate volume, staged into the homelab backup chain |
| Change cost | Highest: console paste limits, `uci` quirks, sysupgrade discipline | Medium: image CI cycle | Lowest: git, SSH; image content rides `oracle-os` CI |
| Failure domain | House power, WAN | House power, WAN, hardware, upgrades | Oracle account, Cloudflare (for published UIs), `wg-home` (for home↔VM traffic) |
| Never | Stateful services, anything over a few MB, anything needing a real distro | Services that must survive the server's own death; things better served at the edge | Data gravity, transcoding, bursty compute, anything whose loss would be catastrophic on its own |

Note the asymmetry in the failure-domain row: the server's failure domain *contains* the router's. Anything the router hosts must therefore be something the household can live without when the house is dark — which again argues for keeping the Floor nearly empty.

## Transit Workloads

Workloads that move data between two offsite endpoints are **transit workloads**, and they default to the VM. The account mirrors (Drive, Gmail, Contacts) and `repo-copy` are the proof cases. The rule has three clauses:

- **Both endpoints offsite → VM by default.** Reasons, each independently sufficient: blast-radius isolation (external-account credentials belong on the platform with the least other stuff); the home WAN never carries the bulk; protection must not pause during a house outage; Oracle's 10 TB/month egress dwarfs the household link; and the per-job user/`.cred`/fail-closed sandbox pattern already exists there.
- **One endpoint in the house → server.** `drive-sync` pulls Documents onto the server's disk; downloads and ingests land on the server's disks. Data gravity wins, and the VM must not become a relay for household data.
- **The VM accumulates no primary data.** It keeps checkpoints (mirror state) and redundant ciphertext copies (`repo-copy` holds the restic repository, whose home is the Backup Account's Drive), both rebuildable from sources that live elsewhere. Payloads whose only copy would live on the VM do not belong on the VM.

Two boundary clarifications:

- **"Touches the cloud" is not the criterion.** Indexer queries, metadata lookups, and API chatter are control traffic, not transit. Volume, direction, and accumulation decide.
- **Messaging places by availability and audience, not by cloud involvement.** A relay that must survive the house going dark and carries small traffic goes on the VM — or stays an external service (healthchecks.io, ntfy.sh), which the next invariant prefers. An interactive endpoint for LAN users goes on the server, with an edge or VPN path only if off-VPN use is genuinely wanted.

## Standing Invariants

These hold regardless of placement:

1. **Backup route at birth.** A service's design states where its persistent state lives and which chain carries it: restic → Drive, VM stage → homelab pull → restic → cold backup, or "replaceable, backed up by nothing" with the justification (Beszel metrics earned this exemption). Services with databases adopt the `vaultwarden-dump` pattern — a consistent nightly dump as the service user, live databases excluded from the cold copy — as more database-backed services arrive.
2. **Recovery independence.** A service's recovery path must not require its own platform. Vaultwarden is the exemplar: its dump opens in Docker on any laptop. No platform may hold the only copy of the key to its own state; rebuild keys live in Vaultwarden and on paper.
3. **Exposure shape.** Loopback listener → outbound tunnel → edge authentication. Inbound ports only for what truly needs them (WireGuard UDP). A service picks its audiences deliberately: LAN-only, edge-only, or the Vaultwarden shape (LAN UI plus edge API) when off-VPN access is wanted.
4. **Witnesses never live on the watched**, and every witness has a witness one level out that no platform in the estate controls.
5. **No twin stateful services.** Running two copies of the same stateful service is a trap — they disagree exactly when it matters. Redundancy comes from an external third party (heartbeats) or from stateless duplication (DNS), never from reconciliation.
6. **Packaging follows the platform.** Quadlets on the server, native binaries on the VM, procd on the router. A service that can only be packaged one way does not get to pick its platform.
7. **Retirement rides with placement.** Every new service ships with a note naming what it replaces or obsoletes; "temporary" placements get a retirement gate, or they become permanent drift.
8. **Headroom.** The 80%-disk alarms protect the current workload; each platform also retains capacity for the *next* service — on the VM especially, which cannot be grown for free.

## Worked Examples

### Current Estate

| Service | Placement | Deciding question |
|---|---|---|
| DNS, DHCP, `fw4`, NTP, edge CrowdSec/banIP | Router | 1 — must run without everything else |
| Beszel agent on router and AP | Router / AP | 3 — witness's sensors; the satellite carries nothing else |
| Caddy, Vaultwarden, Karakeep, Beszel hub, photos pipeline, Samba | Server | 4 — data gravity, LAN-speed UI (plus API-key-only `cloudflared` sync for Karakeep and split-horizon read-only/no-logs `cloudflared` + Access view for Beszel), and alerting stays with `healthchecks.io` / `vm-health` |
| `drive-sync`, restic, cold backup, router backup | Server | 4 — backup producers sit where the data is |
| WireGuard entry point | VM | 2 — access coordination must survive the house |
| Google account mirrors, `repo-copy` | VM | Transit — both endpoints offsite |
| `beszel-agent` on VM | VM | Sensor on a witness host (SSH mode polled over `wg-home`; zero secrets or LAN reachability) |
| `vm-health` | VM | 3 — the VM's own witness |

### Candidates (2026–2027)

Marked as candidates: none of these is built, and the placement below is the policy's prediction, not a commitment.

| Candidate | Placement | Reasoning |
|---|---|---|
| Home Assistant | Server | A patient with LAN latency to devices and (likely) USB radios. See the tension note below. |
| FreshRSS | Server | Patient with a small database; declare a dump route per invariant 1; adopt the Vaultwarden shape only if off-VPN reading is genuinely wanted. (Karakeep filled the bookmark/read-it-later slot.) |
| \*arr stack (Sonarr, Radarr, Prowlarr, and friends) | Server | Data gravity dominates: downloads land on the server's disks and are organised there. Indexer and metadata traffic is chatter, not transit. Schedule bulk pulls so new arrivals get same-night restic protection (before `02:00`). |
| Usenet downloader | Server | Same gravity; bulk inbound on the household link, so shape it into quiet hours. |
| AIOStreams | Server | Control-plane passenger: it resolves streams and hands the client a URL — media bytes flow client-to-CDN directly and never pass through it. Tiny traffic; publish at the edge only if off-VPN playback is wanted. |

**The Home Assistant tension.** If its automations ever become coordination the household depends on during an outage (heating, access), that conflicts with the server's failure domain — but moving it to the VM would be worse, since every device command would traverse `wg-home`, the very link that breaks during house outages. The resolution is a rule rather than a placement: Home Assistant stays a patient on the server, and nothing safety-relevant may depend on it.

**The resource consequence.** This list is the first credible push against the J6412's four cores and the server's RAM. That is not yet a reason to add a platform — see below — but it is the reason to keep the headroom invariant honest.

## Adding a Platform

A fourth platform is justified only by a **new failure domain** the existing three do not cover, or a **resource axis the existing platforms cannot relieve**. "This service is awkward where it lives" is not a reason; it is a reason to redesign the service. The honest future candidates:

- A second, geographically separate witness (a cheap VPS running only monitoring), if monitoring ever needs to survive the Oracle account itself.
- A second on-prem box for media transcoding or bulk storage, if the \*arr/media workload saturates the J6412 — the VM cannot relieve this (free tier exhausted, no disk), so the choice is a new box or a slower queue.

## Governance

A design document proposing a new service must state, explicitly:

1. its placement class (Floor, Workhorse, Witness, transit) and which placement question granted it;
2. the backup route for its persistent state, per invariant 1;
3. its exposure shape, per invariant 3;
4. what it retires or replaces, per invariant 7;
5. its headroom cost on the chosen platform, per invariant 8.

A proposal that cannot answer these is not ready for `/egm-draft`. This policy changes by the same route: an edit to this document, reviewed like any other change to the estate's shared doctrine.
