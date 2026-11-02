# network-topology

The IaC perimeter for the home network. The homelab server is the control node;
all traffic is homelab → router, outbound-initiated. This repo is **private**,
because the committed files hold real hostnames, IPs and network layout — but it
must still hold no secrets (see the redaction rule below).

## Contents

| Path | What |
|---|---|
| `baseline/<device>/` | The drift-detection baseline for each OpenWrt device: the redacted `/etc/config/*`, `/etc/sysupgrade.conf`, the package list, and the firmware release. Checked nightly by the homelab's `router-drift` job against the device's live state |

Later, as the router IaC ladder climbs (see the homelab-os RUNBOOKS):

- `apply/` — Tier 2: the declarative state `router-apply` converges the routers to.
- `images/` — Tier 3: OpenWrt Image Builder recipes, one profile per device.
- `watchdog/` — the remote-access failover script, when the OCI VPN runbook happens.

## The redaction rule

Everything under `baseline/` passes through `router-drift`'s redaction before it is
committed: the value of any option whose name carries a secret-shaped word — keys,
pre-shared keys, wifi passphrases, passwords, tokens, anything with `auth` in it —
is replaced with `_redacted_`, and a credential embedded in a value instead of the
name (a `user:password@host` URL) is caught by its shape. A peer's `public_key` is
the deliberate exception and stays visible. Secrets are **never** tracked here,
even though the repo is private. The unredacted record lives in the
nightly `sysupgrade -b` archive on the homelab, which restic encrypts at rest.
Secrets are changed deliberately, so a rotated secret produces no drift alert; if
you want the rotation on the record, note it in the commit message.

## How drift detection works

Nightly, after the router backup, `router-drift` on the homelab fetches this
repo's `baseline/` files through the GitHub API (using the export token), caches
the last good copy, and compares it with the state it just backed up. On
divergence it alerts via ntfy and saves the diff on the server. The baseline here
is the source of truth: the routers are expected to match it.

## Accepting drift

1. Read the diff the alert points at (`/var/lib/homelab/backups/routers/drift-<device>.diff`).
2. If the change was deliberate — or you decide to keep it — update the files
   under `baseline/<device>/` here and commit. The easiest way to see exactly what
   changed, already redacted: run `sudo /usr/libexec/homelab/router-drift init` on
   the server, which extracts the live state into candidate files under
   `/var/lib/homelab/config/router-baseline/` for copying here.
3. If it wasn't deliberate, revert the change on the device (by hand for now;
   `router-apply` takes over this part at Tier 2).

## Bootstrap

The first baseline flows server → here, once: run `router-drift init` on the
server, copy the candidate files into `baseline/<device>/`, review the redaction,
commit. From then on, this repo is authoritative and the server never seeds the
baseline again.
