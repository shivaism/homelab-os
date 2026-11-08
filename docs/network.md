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
- Remote access is WireGuard, terminated on the Oracle VM, not on the router. The router's peer
  for the VM has `route_allowed_ips` set, so the router creates the route back to the client subnet.
  Without it, replies to clients are lost. Clients connect to
  the VM, which forwards their traffic over a WireGuard tunnel to the router. The router's `vpn`
  interface is that tunnel. Clients keep their own source address, so the server's allow-list
  sees the client subnet `<vpn-client-subnet>`. The router accepts only HTTPS to the server and DNS
  from that subnet, and the VM forwards only the same. The network-values file has the addresses.
- The Wi-Fi access point sits on a trunk port that doesn't carry the homelab VLAN. The server
  reaches the access point by its management address, through the router. The route is the
  router's, so DNS doesn't affect it.
- The Oracle VM is outside the home network. It has a reserved public address and serves the
  public names that point to it.

## DNS: who answers what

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

## Services

Each service answers under one `shiva.co` name. Caddy serves each from its own site block.

| Name | Upstream |
|---|---|
| `vault.shiva.co` | Vaultwarden, loopback |
| `home.shiva.co` | Homepage, loopback |
| `photos.shiva.co` | Photo review, loopback |
| `cockpit.shiva.co` | Cockpit, loopback |
| `wifi.shiva.co` | Access point admin, `<ap-address>` |
| `router.shiva.co` | Router admin, `<router-address>` |

Unknown names aren't served. Caddy reads the router and access point addresses from
`/var/lib/homelab/config/caddy.env` on the server.

## Certificates and trust

- Certificates come from Let's Encrypt, through a DNS challenge on Cloudflare, using the token
  that `caddy-prepare` decrypts at boot. Devices need nothing installed.
- One wildcard certificate covers `*.shiva.co`, so the public Certificate Transparency logs show
  only the wildcard, not the individual service names. The sites still require the VPN or home network.
- The health check reads the certificate Caddy serves for `vault.shiva.co`, and alerts within 14
  days of expiry. If renewal fails, that's what runs out.

## Access rules

- Internal sites accept requests from the home networks and the VPN client subnet only. The
  allow-list is in the host file `/var/lib/homelab/config/caddy-allowed.caddyfile`. It lists the main client
  VLAN, the VPN client subnet, and the server, router and access point addresses, which
  Beszel's agents use to reach the hub.
- The router forwards no internal names to the internet, and internal names have no public
  records, so the sites aren't reachable from outside.

## Checks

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

## Break-glass access to Cockpit

If Caddy is down, reach Cockpit through an SSH tunnel to the server:

```bash
ssh -L 9090:127.0.0.1:9090 homelab
```

Then open `https://localhost:9090`. The `localhost` origin is listed in `cockpit.conf` for this.

## Runbooks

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

## Known limits

- Clients that cached an old answer keep it until their cache expires.
- VPN clients get the router as their DNS server, and the router's firewall allows DNS from the
  VPN zone. Check that each client profile sets it.
