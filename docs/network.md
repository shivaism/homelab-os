# Network, DNS and routing

How the home network, the DNS names and the server's routing fit together. This file uses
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

## Topology

- The router runs OpenWrt. It routes between the VLANs, runs DHCP and DNS for each one, and
  forwards only what the firewall rules allow.
- VLANs: main client, homelab (the server), IoT, guest, and the access point's management
  network. The VLAN IDs and subnets are in the private values file.
- The VPN (AmneziaWG) terminates on the router, and has its own subnet, with the router as
  its gateway. VPN clients may use the router for DNS and reach its admin page on the
  router's firewall rules, and nothing else on it.
- The Wi-Fi access point sits on a trunk port that doesn't carry the homelab VLAN. The server
  reaches the access point by its management address, through the router. The route is the
  router's, so DNS doesn't affect it.
- The Oracle VM is outside the home network. It has a reserved public address and serves the
  public names that point to it.

## DNS: who answers what

| Name | Answered by | Result |
|---|---|---|
| `*.internal` | The router, for every client | The server (`<server-address>`) |
| `*.shiva.co` | The router, for every client | The server (`<server-address>`) |
| `gateway.shiva.co` | The router, forwarded upstream | `<home-wan-address>`, kept current by DDNS |
| `vpn.shiva.co` | The router, forwarded upstream (CNAME to `gateway`) | `<home-wan-address>` |
| Any other public name | Cloudflare, through the router's upstream | Whatever the Cloudflare zone says |

Internal names get no public records. Cloudflare has no `*.shiva.co` wildcard, so a name
without a record returns no answer from outside.

The router's `dnsmasq` rules, in order of precedence:

1. `local='/internal/'` keeps `.internal` queries on the router, so they're never forwarded.
2. `address='/internal/<server-address>'` answers every `.internal` name with the server.
3. `address='/shiva.co/<server-address>'` answers every `shiva.co` name with the server.
4. `server='/vpn.shiva.co/...'` and `server='/gateway.shiva.co/...'` forward those names
   upstream. Verified on the router: these answers beat the `shiva.co` rule, so the public names
   resolve correctly.

The rule that matters most: a public name must have a `server=` line on the router, or it
resolves to the server. A new public name needs two things: a record in Cloudflare and a
`server=` line on the router.

## Services

Each internal service answers under both names. Caddy serves them from one site block.

| Names | Upstream |
|---|---|
| `vault.internal`, `vault.shiva.co` | Vaultwarden, loopback |
| `home.internal`, `home.shiva.co` | Homepage, loopback |
| `photos.internal`, `photos.shiva.co` | Photo review, loopback |
| `cockpit.internal`, `cockpit.shiva.co` | Cockpit, loopback |
| `wifi.internal`, `wifi.shiva.co` | Access point admin, `<ap-address>` |
| `router-admin.internal`, `router.shiva.co` | Router admin, `<router-address>` |

Everything under `.internal` that isn't listed gets a 404. Caddy reads the router and access
point addresses from `/var/lib/homelab/config/caddy.env` on the server.

## Certificates and trust

- Internal names get certificates from Caddy's own certificate authority (`local_certs`). Public
  DNS challenges aren't used.
- Every device that uses these names must trust Caddy's root certificate once. Until it does,
  browsers warn about the certificate. The root is at
  `/var/srv/data/Apps/caddy/data/caddy/pki/authorities/local/root.crt` on the server.
- The health check watches the root certificate's expiry, not the site certificates. Caddy
  renews site certificates every few hours, so their expiry says nothing useful.

## Access rules

- Internal sites accept requests from the home networks and the VPN only. The allow-list is in
  the host file `/var/lib/homelab/config/caddy-allowed.caddyfile`.
- The router forwards no internal names to the internet, and internal names have no public
  records, so the sites aren't reachable from outside.

## Checks

From a home device, after a DHCP renewal or a DNS cache flush:

```bash
dig +short vault.internal
dig +short vpn.shiva.co
```

Expected: the server's address, then the home connection's public address.

On the router (OpenWrt has `nslookup`, not `dig`):

```bash
nslookup vpn.shiva.co 127.0.0.1
nslookup vault.internal 127.0.0.1
```

Checking a site through its proxy, without the trust check:

```bash
curl -skI --resolve vault.shiva.co:443:<server-address> https://vault.shiva.co | head -1
```

## Break-glass access to Cockpit

If Caddy is down, reach Cockpit through an SSH tunnel to the server:

```bash
ssh -L 9090:127.0.0.1:9090 homelab
```

Then open `https://localhost:9090`. The `localhost` origin is listed in `cockpit.conf` for this.

## Runbooks

**Add an internal service.** Add a site block to the Caddyfile, with both names, a
`home_networks` import and a loopback upstream. Nothing changes on the router: the `.internal`
and `shiva.co` rules already cover it.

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

## Known limits

- Clients that cached an old answer keep it until their cache expires.
- VPN clients can use the router for DNS, since the firewall allows it. Whether the VPN
  profile actually sets the router as their DNS server hasn't been checked.
- The Cloudflare plugin and token in the Caddy setup aren't used any more, and can be removed.
