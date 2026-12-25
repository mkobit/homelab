# ADR 0005: Network security verification and hardening

Status: **Accepted** (`homelab-6ws.4`, resolved via EGM review)

## Context and scope

[ADR 0003](0003-networking-and-access.md) sets the network architecture for Tailscale remote access (`BR-01`) and torrent VPN isolation (`BR-02`).
This document records an Elephant-Goldfish Model (EGM) security review from two perspectives: Hostile Design Critic and Implementation Readiness.
It verifies the controls in ADR 0003, closes concrete bypass and leak gaps, and supplies copy-ready policies, firewall rules, and VM tests.

## Security audit findings summary

The table below lists the six critical or high-severity gaps found in ADR 0003 and their required mitigations.

| ID | Rule | Severity | Finding | Required mitigation |
| :--- | :--- | :--- | :--- | :--- |
| `SEC-01` | `BR-01` | Critical | Single `tag:nas` + Caddy exposes all virtual hosts on `:443` to `autogroup:shared` friends. | Isolate remote friend access on a dedicated `tag:media-share` Tailscale node or per-zone sidecars. |
| `SEC-02` | `BR-01` | Critical | NixOS `networking.firewall.filterForward` defaults to `false`, allowing `PREROUTING` DNAT bypass. | Enable `filterForward = true`, drop external `ct status dnat`, and ban `0.0.0.0` bindings in CI. |
| `SEC-03` | `BR-01` | High | Allowing `tailscale0` in `trustedInterfaces` or as an exit node permits LAN RFC1918 pivoting. | Drop RFC1918, CGNAT, and link-local egress from `tailscale0` to LAN in `nftables` `forward`. |
| `SEC-04` | `BR-01` | Medium | Tailscale policy HuJSON has no `keyExpiryDisabled` key; re-tagged nodes keep 180-day expiry. | Enroll tagged nodes with pre-tagged auth keys and monitor key expiry in health checks. |
| `SEC-05` | `BR-02` | Critical | Podman uses `aardvark-dns` on bridge gateways, not `127.0.0.11`, risking ISP DNS leaks. | Disable bridge DNS on VPN networks or move `wg0` into `netns@vpn` with explicit `/etc/netns/vpn/resolv.conf`. |
| `SEC-06` | `BR-02` | Critical | `dependsOn` starts containers before VPN readiness, and `127.0.0.1` differs across netns boundaries. | Couple lifecycle with `BindsTo=` + readiness gates and bridge `*arr` via the restricted control bridge proposed in [ADR 0014](0014-torrent-control-plane-tcp-bridge.md). |

## Tailscale ACLs and HTTPS exposure (`BR-01`)

### Trust boundaries and policy gaps

Tailscale policies enforce zero-trust identity boundaries only when node identities match trust zones.
ADR 0003 assumes one `tag:nas` node can safely serve `autogroup:admin`, `group:family`, `tag:travel-tv`, and `autogroup:shared` friends.
That single-node assumption fails under hostile review because Tailscale grants filter IP addresses and TCP ports, not HTTP `Host` headers.

1. **Node sharing blast radius (`autogroup:shared`)**: Sharing `tag:nas` lets an external friend connect to `<nas-ip>:443` with any forged `Host` header.
   Any admin app or Immich virtual host on that `:443` socket becomes reachable unless application middleware blocks it.
   Dedicated node isolation eliminates that failure mode by placing friend-shared media on a separate `tag:media-share` node.
2. **Legacy `acls` vs modern `grants`**: ADR 0003 does not specify the policy schema.
   Use modern `grants` with explicit `src`, `dst`, `ip`, and `via` fields because legacy `acls` cannot constrain exit-node paths with `via`.
3. **Tag ownership privilege escalation (`tagOwners`)**: Restrict `tagOwners` for every infrastructure tag exclusively to `["autogroup:admin"]`.
   Never include `group:family` or individual non-admin accounts in `tagOwners`, or a compromised phone could claim `tag:nas`.
   Remember that tagged devices lose user ownership (`autogroup:self`) and cannot initiate connections to external shared-in nodes.
4. **Travel TV compromise (`tag:travel-tv`)**: Treat the travel Google TV box on hotel Wi-Fi as an untrusted endpoint.
   Grant `tag:travel-tv` access only to `tag:media` on `tcp:443` and optional exit-node internet via `tag:nas`.
   Never grant `tag:travel-tv` access to `tag:photos`, `tag:admin-apps`, `tag:nas` SSH, or `group:family` client devices.
5. **Key expiry enforcement**: Tailscale policy HuJSON does not control node key expiry.
   Authenticate `tag:nas`, service sidecars, and `tag:travel-tv` initially with pre-tagged auth keys so key expiry defaults to disabled.
   Confirm `Key expiry: Disabled` in the Tailscale Admin Console and alert if `tailscale status --json` reports any finite `KeyExpiry`.

### HTTPS exposure decision matrix

ADR 0003 left two HTTPS options open: per-service Tailscale sidecars versus a single `tag:nas` node with Caddy and wildcard DNS-01.
The table below compares both options across security and operational boundaries.

| Security or operational property | Option A: Per-zone Tailscale sidecars (`tailscale serve`) | Option B: Single `tag:nas` + Caddy + wildcard DNS-01 |
| :--- | :--- | :--- |
| Node sharing isolation | Strong; share only `tag:media-share` with friends. | Weak; `:443` exposes all Caddy virtual hosts unless split by port or external sidecar. |
| Admin vs family isolation | Enforced at Tailscale `grants` layer (`tag:admin-apps` vs `tag:photos`). | Enforced only by Caddy host routing unless admin binds a separate port (`tcp:8443`). |
| External secrets and DNS footprint | Zero domain cost, zero DNS API token in SOPS, zero public DNS records. | Requires ~$10/yr domain, DNS-01 API token in SOPS, and public `100.x.x.x` wildcard records. |
| Native app TLS UX | Automatic trusted `*.ts.net` certs for Jellyfin, Immich, and web browsers. | Custom domain `*.home.example` certs; cleaner URLs if domain ownership is already wanted. |
| Memory and node overhead | ~25–35 MB RAM per sidecar (~4 zone nodes = ~100–140 MB of 32 GB RAM). | ~30 MB total for one `tailscaled` plus Caddy (~25 MB). |
| Tailscale identity headers | `tailscale serve` strips spoofed headers and injects `Tailscale-User-Login`. | Requires `caddy-tailscale` or Tailscale local-socket WhoIs middleware to trust headers. |

**Recommendation**: Adopt **Option A (one host node plus four per-zone Tailscale sidecars using `tailscale serve`)** as the default architecture:

- `tag:nas`: Host SSH (`autogroup:admin` only) and optional exit node (`--advertise-exit-node`, no `--advertise-routes`).
- `tag:photos`: Immich (`group:family` and `autogroup:admin`, `tcp:443`).
- `tag:media`: Jellyfin and Navidrome (`group:family`, `tag:travel-tv`, and `autogroup:admin`, `tcp:443`).
- `tag:media-share`: Isolated Jellyfin-only sidecar for `autogroup:shared` remote friends (`tcp:443`).
- `tag:admin-apps`: Sonarr, Radarr, Prowlarr, and admin dashboards (`autogroup:admin` only, `tcp:443`).
Use subpath routing or split multi-app zones into separate sidecars if an app needs root `/`, and measure `PkgWatt` in Phase 1.

If the operator chooses Option B for custom domain URLs (`*.home.example`), enforce two hard conditions:
First, run `tag:media-share` as a separate Tailscale sidecar for remote friends instead of sharing `tag:nas`.
Second, serve `tag:admin-apps` (or Caddy port `:8443`) separately from `:443` so `group:family` grants cannot reach `*arr` or qBittorrent APIs.

### SSH access and host `sshd` controls

Tailscale SSH (`tailscale up --ssh`) and OpenSSH (`sshd`) cannot both own `tailscale0:22` without operational conflicts.
Compare the two models before enabling SSH in NixOS:

- **Tailscale SSH (`"action": "check"`, `checkPeriod: "12h"`)**: Eliminates static SSH user keys and forces interactive IdP re-authentication every 12 hours.
  Restrict `"ssh"` rules strictly to `autogroup:admin` targeting `tag:nas` as `autogroup:nonroot` (never direct `root` login).
  Keep host `sshd` disabled on `eth0` and bound to `127.0.0.1` or physical console only, while retaining `/etc/ssh/ssh_host_ed25519_key` for `sops-nix` ([ADR 0002](0002-secrets-and-custody.md)).
- **OpenSSH on `tailscale0:22` with YubiKey FIDO2 (`ed25519-sk`)**: Removes Tailscale's control plane from SSH user authentication.
  Configure `PasswordAuthentication = false`, `KbdInteractiveAuthentication = false`, `PermitRootLogin = "no"`, and `AllowUsers` for the operator account.

**Recommendation**: Start with **Tailscale SSH in `"check"` mode** (`autogroup:nonroot` + `sudo`) for Day-1 bring-up, and migrate to `tailscale0` OpenSSH with YubiKey `ed25519-sk` once hardware tokens arrive in Phase 3.
Never allow SSH over the Eero LAN interface (`eth0` / `lanIf`) in production; use local console access for Tailscale outages.

### Tailscale policy template (HuJSON)

Save this policy in the Tailscale Admin Console (or GitOps CI sync) and replace the placeholder emails before applying.
Note that `"tests"` and `"sshTests"` use concrete member identities because the Tailscale validator rejects broad autogroups inside `sshTests[].src`.
Verify `autogroup:shared` behavior in the Tailscale Admin Console **Preview** tab whenever modifying grants.

```jsonc
{
  // Household member groups (replace with real Tailscale account emails)
  "groups": {
    "group:family": [
      "family@example.com"
    ]
  },

  // Only admins can assign or rotate infrastructure tags
  "tagOwners": {
    "tag:nas": ["autogroup:admin"],
    "tag:photos": ["autogroup:admin"],
    "tag:media": ["autogroup:admin"],
    "tag:media-share": ["autogroup:admin"],
    "tag:admin-apps": ["autogroup:admin"],
    "tag:travel-tv": ["autogroup:admin"]
  },

  // Allow tag:nas to serve as an exit node without manual console approval
  "autoApprovers": {
    "exitNode": ["tag:nas"]
  },

  // Deny-by-default network grants
  "grants": [
    // 1. Admins: full access to NAS and all service nodes
    {
      "src": ["autogroup:admin"],
      "dst": [
        "tag:nas",
        "tag:photos",
        "tag:media",
        "tag:media-share",
        "tag:admin-apps"
      ],
      "ip": ["*"]
    },

    // 2. Admins and travel TV: internet exit-node access only via tag:nas
    {
      "src": ["autogroup:admin", "tag:travel-tv"],
      "dst": ["autogroup:internet"],
      "via": ["tag:nas"],
      "ip": ["*"]
    },

    // 3. Household family: HTTPS only to Immich (tag:photos) and media (tag:media)
    // Exit-node access (autogroup:internet via tag:nas) is denied by default for group:family
    {
      "src": ["group:family"],
      "dst": ["tag:photos", "tag:media"],
      "ip": ["tcp:443"]
    },

    // 4. Travel TV: HTTPS only to media (never Immich, admin apps, or SSH)
    {
      "src": ["tag:travel-tv"],
      "dst": ["tag:media"],
      "ip": ["tcp:443"]
    },

    // 5. Remote friends (Node Sharing): HTTPS only to isolated Jellyfin share node
    {
      "src": ["autogroup:shared"],
      "dst": ["tag:media-share"],
      "ip": ["tcp:443"]
    }
  ],

  // Tailscale SSH: admins only, non-root login, interactive re-auth every 12h
  // autogroup:shared cannot appear in ssh rules and is denied by default
  "ssh": [
    {
      "action": "check",
      "checkPeriod": "12h",
      "src": ["autogroup:admin"],
      "dst": ["tag:nas"],
      "users": ["autogroup:nonroot"]
    }
  ],

  // Automated policy assertions evaluated on every policy save
  "tests": [
    {
      "src": "owner@example.com",
      "accept": [
        "tag:nas:22",
        "tag:photos:443",
        "tag:media:443",
        "tag:admin-apps:443"
      ]
    },
    {
      "src": "family@example.com",
      "proto": "tcp",
      "accept": [
        "tag:photos:443",
        "tag:media:443"
      ],
      "deny": [
        "tag:nas:22",
        "tag:nas:443",
        "tag:admin-apps:443",
        "tag:admin-apps:8989",
        "tag:media-share:443"
      ]
    },
    {
      "src": "tag:travel-tv",
      "proto": "tcp",
      "accept": [
        "tag:media:443"
      ],
      "deny": [
        "tag:photos:443",
        "tag:nas:22",
        "tag:admin-apps:443",
        "tag:media-share:443"
      ]
    }
  ],

  "sshTests": [
    {
      "src": "owner@example.com",
      "dst": ["tag:nas"],
      "check": ["autogroup:nonroot"],
      "deny": ["root"]
    },
    {
      "src": "family@example.com",
      "dst": ["tag:nas"],
      "deny": ["autogroup:nonroot", "root"]
    }
  ]
}
```

## Host `nftables` and Podman `PREROUTING` defenses (`BR-01`)

### Why container DNAT bypasses host input chains

Rootful Podman (`netavark`) inserts `PREROUTING` destination NAT (`dnat`) rules when a container publishes a port on `0.0.0.0`.
In Netfilter, `PREROUTING` runs before the kernel routing decision.
Once `dnat` rewrites the destination IP from the host LAN address to a container bridge IP (`10.88.0.x`), the kernel routes the packet through the `forward` hook instead of `input`.
All host `input` protections in `table inet nixos-fw` are skipped.

Two NixOS defaults amplify that risk if left unconfigured:

1. **`networking.firewall.filterForward` defaults to `false`**: Without `filterForward = true` or a separate `forward` base chain with `policy drop`, forwarded packets traverse `table inet netavark` (`accept`) directly into containers.
2. **`route_localnet` exposure**: Publishing `-p 127.0.0.1:PORT:PORT` relies on `route_localnet` on the container bridge.
   If `net.ipv4.conf.all.route_localnet=1` or `eth0.route_localnet=1` is ever set, LAN attackers can route packets targeting `127.0.0.0/8` into localhost listeners.

### How multiple `nftables` `forward` chains enforce defense in depth

In `nftables`, an `accept` verdict inside one base chain only ends evaluation of that chain.
The packet continues through every remaining base chain registered on the same hook in ascending numeric priority order until a chain issues `drop` or `reject`.
Defining `table inet homelab-fw` with `chain forward` at priority `filter + 10` (`10`) and `policy drop` guarantees that `netavark`'s own `forward` rules (`priority 0`) cannot permit unauthorized container ingress or VPN egress.
However, `filterForward = true` runs `nixos-fw` `forward` (`policy drop`) at `priority 0`, before `homelab-fw` (`priority 10`).
Mirror allowed forward flows (`mediaBridgeInterfaces -> lanInterfaces`, and `tailscale0 -> lanInterfaces` when exit node is enabled) in `networking.firewall.extraForwardRules` so `nixos-fw` (`priority 0`) does not drop them before `homelab-fw` (`priority 10`).

### NixOS `networking.nftables` specification

Apply these rules in the NixOS host configuration using a parameterized `lanIf` option so hardware NIC names are not hardcoded before procurement:

- **Never** add `podman0`, `podman+`, or `tailscale0` to `networking.firewall.trustedInterfaces`.
- **Never** publish container ports without a `127.0.0.1:` bind prefix; verify with a Nix module assertion and CI check.
- **Set `services.tailscale.useRoutingFeatures = "server"`** (or `"both"` if using another exit node) so `networking.firewall.checkReversePath` switches to `"loose"` instead of dropping asymmetric tunnel traffic.
- **Mirror allowed forward flows in `networking.firewall.extraForwardRules`**: With `filterForward = true`, `nixos-fw` (`priority 0`) drops forward traffic by default unless `mediaBridgeInterfaces -> lanInterfaces` (and `tailscale0 -> lanInterfaces` when exit node is enabled) are mirrored there before reaching `homelab-fw` (`priority 10`).
- **Open only UDP `41641` on the LAN interface** (`lanIf`) so household devices build direct local WireGuard tunnels on Eero without DERP WAN hairpinning.
  The only other LAN port is the optional [Jellyfin LAN exception](#jellyfin-lan-exception-br-01).
- **Keep `net.ipv4.conf.all.route_localnet = 0`** and drop non-`lo` packets targeting `127.0.0.0/8` or `::1` in `nftables`.

```nix
{ config, lib, pkgs, ... }:

let
  # Parameterize after hardware bring-up; never hardcode NIC names across modules
  lanIf = "eth0";
  mediaBridgeIf = "podman-media";
  vpnBridgeIf = "podman-vpn";
  # Only populate if using gluetun on a bridge instead of init_net kernel wg0
  vpnEndpointIps = [ /* e.g. 198.51.100.10 */ ];
  vpnEndpointPort = 51820;
in
{
  networking.nftables.enable = true;

  networking.firewall = {
    enable = true;
    filterForward = true;
    allowPing = false;
    checkReversePath = "loose";
    # Keep trustedInterfaces empty; filter tailscale0 ports explicitly below
    trustedInterfaces = [ ];
    # Mirror allowed forward flows (mediaBridgeInterfaces -> lanInterfaces, and
    # tailscale0 -> lanInterfaces when exit node is enabled) so nixos-fw (priority 0)
    # does not drop them before homelab-fw (priority 10).
    extraForwardRules = ''
      iifname "${mediaBridgeIf}" oifname "${lanIf}" accept
      iifname "tailscale0" oifname "${lanIf}" accept
    '';
  };

  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 1;
    "net.ipv4.conf.all.route_localnet" = 0;
    "net.ipv4.conf.${lanIf}.route_localnet" = 0;
  };

  networking.nftables.tables.homelab-fw = {
    family = "inet";
    content = ''
      chain input {
        type filter hook input priority filter + 10; policy drop;

        ct state invalid drop
        iifname != "lo" ip daddr 127.0.0.0/8 drop
        iifname != "lo" ip6 daddr ::1 drop

        iifname "lo" accept
        ct state { established, related } accept

        # Eero LAN: allow direct Tailscale UDP peer tunnels only (BR-01)
        iifname "${lanIf}" udp dport 41641 accept

        # Tailscale overlay: allow only explicit host ports, never full trust
        iifname "tailscale0" tcp dport { 22, 443 } accept
        iifname "tailscale0" meta l4proto { icmp, ipv6-icmp } accept

        # Allow IPv6 neighbor discovery and DHCPv6 link-local replies on LAN if IPv6 is enabled
        iifname "${lanIf}" ip6 saddr fe80::/10 icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert, nd-router-advert } accept
        iifname "${lanIf}" ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept

        # Allow container bridge DNS/NTP only if host resolver is explicitly shared with non-VPN apps
        # Keep management access isolated on dedicated bridge or unix socket
      }

      chain forward {
        # Runs after netavark (priority 0); policy drop overrides netavark accepts
        type filter hook forward priority filter + 10; policy drop;

        ct state invalid drop
        iifname != "lo" ip daddr 127.0.0.0/8 drop
        iifname != "lo" ip6 daddr ::1 drop

        ct state { established, related } accept

        # BR-01: Block ALL PREROUTING DNAT packets arriving from LAN or WAN
        iifname != { "lo", "tailscale0" } ct status dnat drop

        # BR-01: Tailscale exit node (tailscale0 -> WAN) must NEVER reach LAN RFC1918/CGNAT
        iifname "tailscale0" oifname "${lanIf}" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16, 127.0.0.0/8 } drop
        iifname "tailscale0" oifname "${lanIf}" ip6 daddr { fc00::/7, fe80::/10, ::1/128 } drop
        iifname "tailscale0" oifname "${lanIf}" accept

        # Non-VPN media bridge: allow internet metadata/updates, block LAN lateral scans
        iifname "${mediaBridgeIf}" oifname "${lanIf}" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } drop
        iifname "${mediaBridgeIf}" oifname "${lanIf}" ip6 daddr { fc00::/7, fe80::/10, ::1/128 } drop
        iifname "${mediaBridgeIf}" oifname "${lanIf}" accept

        # BR-02: Drop all IPv6 and all arbitrary egress from VPN bridge subnet
        # (If using init_net kernel wg0 -> netns@vpn, no VPN bridge exists and everything here drops)
        iifname "${vpnBridgeIf}" meta nfproto ipv6 drop
        ${lib.optionalString (vpnEndpointIps != [ ]) ''
          iifname "${vpnBridgeIf}" oifname "${lanIf}" ip daddr { ${lib.concatStringsSep ", " vpnEndpointIps} } udp dport ${toString vpnEndpointPort} accept
        ''}
        iifname "${vpnBridgeIf}" drop
      }
    '';
  };
}
```

### Jellyfin LAN exception (`BR-01`)

Status of this section: **Accepted** (owner, 2026-12-25, `homelab-rw8.17.4`). Tests on a real device are still necessary. The first choice for the TV is the Tailscale app, which needs no LAN port. This exception is the backup, and it is off by default. [ADR 0003](0003-networking-and-access.md#jellyfin-on-the-home-network) gives the TV, casting, and account decisions.

The Jellyfin container keeps its `127.0.0.1` port. When `homelab.jellyfin.lanAccess.enable` is `true`, a host systemd socket listens on one LAN address and forwards to that loopback port with `systemd-socket-proxyd`.

```text
TV -> <LAN address>:8096 -> INPUT rules -> jellyfin-lan.socket -> 127.0.0.1:8096 -> container
Tailnet client -> Tailscale Serve sidecar (HTTPS 443) -> 127.0.0.1:8096 -> container
```

A second Podman port on the LAN address was the alternative:

| Property | Host socket (selected) | Podman port on the LAN address |
| :--- | :--- | :--- |
| Netfilter path | `input`, because no DNAT rule matches the LAN address | `PREROUTING` DNAT, then `forward` |
| `ct status dnat drop` rule | No change | Needs an exception before the rule |
| Container port policy check | No change | Needs a weaker rule |
| Client address in Jellyfin | The proxy hides it, so all LAN clients look like the Podman gateway | Kept |

Controls:

1. Each listener and rule uses the set address. Evaluation fails if LAN access is on and the address or interface is missing. It also fails for a wildcard, loopback, public, or Tailscale address, an interface that is not in `lanInterfaces`, and an empty or public source range.
2. `nixos-fw` and `homelab-fw` both use policy `drop` on `input`. Both accept only this match: LAN interface, source range, LAN address, and the Jellyfin TCP port.
3. The `forward` chains have no new rule. IPv6 and UDP discovery stay closed.

The socket does not use `BindToDevice`, because systemd then waits for the interface during boot, and a missing LAN interface delays `sockets.target` and `tailscaled`; the two `input` chains restrict the interface.

One related `input` rule changes for all services. The rule that drops loopback destinations on interfaces other than `lo` also dropped container replies, because conntrack restores `127.0.0.1` before the `input` hook. As a result, no host process, which includes Tailscale Serve, could use a Podman port on `127.0.0.1`. `homelab-fw` now accepts `ct state established ct direction reply ct status dnat` before that rule. New connections from a different interface to `127.0.0.0/8` are still dropped.

Residual risks when LAN access is on:

- A device on the flat LAN can reach the Jellyfin sign-in page, and can capture HTTP traffic. The path also accepts administrator credentials. Administration through Tailscale is a convention, so the administrator password is the only barrier. The failed sign-in limit does not work on the pinned Jellyfin version.
- On an instance that is not set up, the first-run wizard accepts requests without authentication. Keep LAN access and the Tailscale sidecar off during setup, a configuration restore, and a reset. ADR 0003 gives the sequence.
- A LAN device can take the TV address, so a `/32` source range decreases exposure but does not authenticate the TV.
- Jellyfin logs do not show the address of a LAN client. If the Podman gateway is a known proxy, a LAN client can also send a false `X-Forwarded-For` value. Do not use an address in the Jellyfin log as evidence, and do not use Jellyfin address rules to protect the administrator account.

## Torrent VPN isolation and killswitch (`BR-02`)

### `gluetun` container vs kernel WireGuard `netns`

ADR 0003 allows either a `gluetun` container (`network_mode: service:gluetun`) or a NixOS kernel network namespace (`NetworkNamespacePath=`).
Hostile comparison reveals major differences in failure modes:

| Criterion | Option 1: Kernel WireGuard `wg0` in `netns@vpn` (recommended) | Option 2: `gluetun` OCI container on `podman-vpn` |
| :--- | :--- | :--- |
| Host bridge exposure inside namespace | Zero `eth0` or `veth` exists inside `netns/vpn`; UDP socket lives in `init_net`. | `eth0` exists inside container netns and routes to `podman-vpn` bridge. |
| Restart race surface | `netns@vpn` stays empty of physical routes; `BindsTo=wg-netns.service` stops torrent client immediately. | Container restart recreates netns ID; `dependsOn` alone misses healthcheck readiness and leaves stale netns risk. |
| Host `nftables` enforcement | Zero bridge egress needed in `forward`; WireGuard UDP exits directly from `init_net`. | Requires pinning provider endpoint IPs in `nftables` `forward` to block UDP/51820 spoofing. |
| Provider port-forwarding API | Static WireGuard config only; no built-in Proton/PIA dynamic port rotation script. | Built-in provider API support for dynamic forwarded port updates. |
| CPU and idle power draw | Kernel WireGuard fast path (~minimal CPU/RAM overhead). | Extra Go container + internal firewall/DNS daemon overhead. |

**Recommendation**: Use **Option 1 (NixOS kernel WireGuard in `netns@vpn`)** unless the chosen VPN provider requires `gluetun`'s dynamic port-forwarding daemon.

### Defense-in-depth against IPv6, DNS, and restart leaks

Every VPN implementation must close four specific leak paths:

1. **IPv6 SLAAC and Router Advertisement (RA) leaks**:
   - In `netns@vpn`, disable IPv6 before bringing up `wg0` (`net.ipv6.conf.all.disable_ipv6=1`, `net.ipv6.conf.default.disable_ipv6=1`, `net.ipv6.conf.all.accept_ra=0`, `net.ipv6.conf.default.accept_ra=0`).
   - In Podman, create `podman-vpn` with `ipv6_enabled = false`, pass `--sysctl net.ipv6.conf.all.disable_ipv6=1`, and set `IPV6=off` in `gluetun`.
   - Enforce `meta nfproto ipv6 drop` inside `netns@vpn` (`nftables` inside the namespace) and on `vpnBridgeIf` in host `nftables` `forward`.
2. **DNS leaks (`127.0.0.11` vs Podman `aardvark-dns` vs `systemd-resolved`)**:
   - Podman does **not** use Docker's `127.0.0.11`.
   - With `dns_enabled = true`, Podman runs `aardvark-dns` on the bridge gateway IP (`10.89.99.1:53`) and forwards queries to the host's ISP/Eero resolver.
   - With `dns_enabled = false`, Podman copies host `/etc/resolv.conf` (`127.0.0.53` or Eero `192.168.4.1`), failing or leaking on `DNS_KEEP_NAMESERVER`.
   - **Required fix**: Disable `dns_enabled` on the VPN bridge, write `/etc/netns/vpn/resolv.conf` containing **only** the VPN provider's tunnel-internal resolver (for example `nameserver 10.64.0.1`), and bind-mount `/etc/netns/vpn/resolv.conf:/etc/resolv.conf:ro` into the torrent container.
   - If using `gluetun`, set `DOT=on`, `DNS_KEEP_NAMESERVER=off`, and bind container `/etc/resolv.conf` to `127.0.0.1`.
3. **Namespace firewall killswitch (belt-and-suspenders)**:
   - Load an `nftables` table inside `netns@vpn` during `netns@vpn.service` startup **before** `wg0` or qBittorrent starts:
     `chain output { type filter hook output priority 0; policy drop; oifname "lo" accept; oifname "wg0" meta nfproto ipv4 accept; }`
   - If `wg0` disappears, packets drop inside `netns@vpn` even before hitting host `forward`.
4. **Startup and restart race mitigation (`BindsTo=` + readiness gate)**:
   - On NixOS `oci-containers`, `dependsOn` creates `After=` and `Requires=`, which neither waits for WireGuard tunnel readiness nor stops dependents if `gluetun` restarts cleanly.
   - Bind `podman-qbittorrent.service` with `bindsTo = [ "wg-netns.service" ]; requires = [ "wg-netns.service" ]; after = [ "wg-netns.service" ];` (or `podman-gluetun.service` with `partOf` + `bindsTo`).
   - Add an `ExecStartPost` check on `wg-netns.service` (or `podman-gluetun.service`) verifying `wg0` handshake or `podman healthcheck run gluetun` returns `0` before systemd marks the unit active.

### Control-plane isolation for `*arr` and `Prowlarr`

ADR 0003 states that `*arr` apps reach qBittorrent's WebUI API over `127.0.0.1`.
Two subtle implementation flaws break that assumption in rootful Podman:

1. **Loopback namespace mismatch**: Inside a bridged `sonarr` container, `127.0.0.1` refers to Sonarr's own loopback, not the host's `127.0.0.1` or `netns@vpn`'s `127.0.0.1`.
2. **Localhost authentication**. The proxy connects to qBittorrent from loopback, so qBittorrent sees a loopback client for every proxied request.
   In qBittorrent 5.1.0, `WebUI\LocalHostAuth=true` requires authentication for loopback clients when `WebUI\AuthSubnetWhitelistEnabled=false`.
   [qBittorrent 5.1.0 preferences](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.0/src/base/preferences.cpp#L717-L733), [WebUI authentication logic](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.0/src/webui/webapplication.cpp#L698-L705).

**Required control-plane architecture**:

- Listen with qBittorrent WebUI exclusively on `127.0.0.1:8080` inside `netns@vpn` with authentication **forced on** (disable localhost auth bypass; store credentials via SOPS).
- Bridge across the namespace boundary using a host `systemd-socket-proxyd` unit connected to a Unix domain socket (`/run/qbt-control/webui.sock`, `0660`, owned by a dedicated `qbt-ctrl` group) on the host and forwarding to `127.0.0.1:8080` inside `netns@vpn`.
  [ADR 0014](0014-torrent-control-plane-tcp-bridge.md) proposes the TCP listeners.
- Split `*arr` networking into two bridges so qBittorrent control stays isolated from WAN egress:
  1. **Control bridge (`--internal`, `10.89.98.0/29`)**: Attach only `sonarr`, `radarr`, and `lidarr` to reach `10.89.98.1:8080` only.
     Never attach `prowlarr`, `jellyfin`, `immich`, `navidrome`, `lanIf`, or `tailscale0` to this bridge.
     Drop any forwarding from `10.89.98.0/29` to `lanIf` or other bridges in `homelab-fw` `forward`.
  2. **Outbound `podman-arr` egress bridge**: Attach `sonarr`, `radarr`, `lidarr`, and `prowlarr` (when it is outside the VPN) for outbound WAN lookups (`tcp:443` plus encrypted `systemd-resolved` DoT DNS).
     Drop all RFC1918, CGNAT, and link-local destinations in `homelab-fw` `forward`, and mirror allowed WAN egress in `networking.firewall.extraForwardRules`.
- Admin UI access for qBittorrent goes strictly via `tag:admin-apps` (authenticated) or `ssh -L 8080:127.0.0.1:8080` from `autogroup:admin`.

**`Prowlarr` placement (Accepted, owner, 2026-12-25, `homelab-rw8.20`)**:
Run `Prowlarr` **outside** `netns@vpn` by default. It makes metadata queries only (zero P2P swarm traffic), avoids private-tracker VPN bans, and keeps `netns@vpn` minimal.
The owner accepts that the internet provider can see which search sites `Prowlarr` contacts. To hide them, set `homelab.torrentStack.prowlarr.useVpnNamespace = true`. Use this mode for public indexers only.
Never attach `Prowlarr` to the `--internal` `10.89.98.0/29` control bridge.

**State of the code on 2026-12-25**: The `10.89.98.0/29` and `podman-arr` bridges are not built. All `*arr` containers and `Prowlarr` use the default Podman bridge (`podman0`).

| Path from default-mode `Prowlarr` | Result today |
| :--- | :--- |
| Host to `127.0.0.1:9696` | Works. The LAN cannot connect. |
| `Prowlarr` to qBittorrent, or into `netns@vpn` | Blocked. The namespace has no route to a bridge, and the container does not mount the control socket. |
| `Prowlarr` to the internet | Blocked, because `homelab-fw` drops forwarded traffic. It opens only if `homelab.firewall.mediaBridgeInterfaces` contains `podman0` and `lanInterfaces` is set. |
| Egress limits after you open it | Private, CGNAT, and link-local destinations stay blocked, which includes a DNS server on the LAN. The TCP 443 limit and encrypted DNS do not exist, so all public ports are open. |
| `Radarr`, `Sonarr`, or `Lidarr` to `Prowlarr` | Works only with the container IP address, which can change. The name `prowlarr` does not resolve. |
| `Prowlarr` to other containers on `podman0` | Not blocked. Containers on one bridge can connect to each other. |

[ADR 0014](0014-torrent-control-plane-tcp-bridge.md) proposes the bridges that correct these gaps.

### `BR-02` killswitch verification checklist

Run these checks in CI VM tests and after live host bring-up before enabling any torrent downloads:

- [ ] `ip netns exec vpn sysctl -n net.ipv6.conf.all.disable_ipv6` equals `1` and `accept_ra` equals `0`.
- [ ] `ip -n vpn -6 addr` returns zero addresses (not even `fe80::` link-local).
- [ ] `ip -n vpn link` lists only `lo` and `wg0` (or `tun0` with no non-tunnel default route).
- [ ] `/etc/netns/vpn/resolv.conf` (and container `/etc/resolv.conf`) contains only the VPN tunnel DNS IP or `127.0.0.1` (`gluetun`), never `127.0.0.53`, `10.88.0.1`, or `192.168.x.x`.
- [ ] `systemctl show -p BindsTo podman-qbittorrent.service` includes `wg-netns.service` (or `podman-gluetun.service`).
- [ ] Stopping `wg-netns.service` immediately transitions `podman-qbittorrent.service` to `inactive` and drops packets inside `netns@vpn` with zero egress on `lanIf`.
- [ ] `curl -s https://am.i.mullvad.net/json` (or equivalent IP check) inside `netns@vpn` reports the VPN exit IP and differs from the host ISP IP.
- [ ] Host `nft list table inet homelab-fw` shows `policy drop` on `chain forward` and `iifname != { "lo", "tailscale0" } ct status dnat drop`.
- [ ] LAN scan from another household device to `<nas-lan-ip>:8080`, `:22`, `:443` times out or is dropped; UDP `41641` responds to Tailscale traffic.
- [ ] The same LAN scan reaches `:8096` only when `homelab.jellyfin.lanAccess` is on and the device is in its source range.
- [ ] `qbittorrent.conf` sets `WebUI\LocalHostAuth=true` and `WebUI\AuthSubnetWhitelistEnabled=false`.
- [ ] From an allowed client on each configured qBittorrent proxy path, verify the running application returns HTTP 403 for a protected read-only API request without a session and succeeds for the same request with a valid session. Check the Unix-socket proxy and, when enabled, both TCP listeners in [ADR 0014](0014-torrent-control-plane-tcp-bridge.md). [qBittorrent 5.1.0 API authorization](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.0/src/webui/webapplication.cpp#L323-L327).

## VM security test specification (`nixosTest`)

[tests/vm-security.nix](../../tests/vm-security.nix) implements a multi-node QEMU/KVM integration test using `pkgs.testers.runNixOSTest` with zero internet access (`nix flake check`-compatible).
[flake.nix](../../flake.nix) exists and wires `tests/vm-security.nix` into `checks.x86_64-linux.vm-security`, importing [modules/firewall.nix](../../modules/firewall.nix) as the shared source of truth.

The test spawns three VMs (`nas`, `lan_client`, `vpn_peer`) across two isolated VLANs (`VLAN 1` for Eero LAN, `VLAN 2` for simulated WAN/ISP) and asserts five security properties:

1. **Podman `PREROUTING` bypass blocked (`BR-01`)**: Injects a simulated `netavark` `PREROUTING` `dnat` rule and permissive `netavark` `forward` chain, then asserts `lan_client` still fails to reach the DNAT-forwarded port because `homelab-fw` `forward` enforces `ct status dnat drop`.
2. **LAN ingress lockdown (`BR-01`)**: Asserts `lan_client` cannot reach TCP `22`, `443`, or `8080` on `nas`, while UDP `41641` succeeds.
3. **Loopback and `*arr` control-plane isolation (`BR-02`)**: Asserts `lan_client` cannot route to `127.0.0.1` or `10.89.98.0/29`, while `nas` reaches qBittorrent inside `netns@vpn` via the Unix-socket proxy.
4. **IPv6, DNS, and RFC1918 leak protection (`BR-02`)**: Generates ephemeral test WireGuard keys via `wg genkey`, verifies traffic from `netns@vpn` reaches `vpn_peer` through `wg0`, and confirms IPv6, host DNS (`127.0.0.53`), and LAN subnets are unreachable inside `netns@vpn`.
5. **Killswitch on VPN teardown (`BR-02`)**: Stops `wg-netns.service`, confirms the dependent `qbittorrent-sim.service` stops automatically via `BindsTo=`, and verifies zero egress packets cross `eth2` (WAN) via `nft` counters.

[tests/vm-jellyfin.nix](../../tests/vm-jellyfin.nix) checks the Jellyfin LAN exception. A LAN client reaches Jellyfin. A different LAN port, a source address out of the range, and a non-LAN interface are rejected. LAN access returns after the interface disappears and returns. The test also checks that invalid settings fail evaluation.

## Resolved decisions

1. **HTTPS exposure pattern**: Adopt **Option A** (host `tag:nas` plus per-zone `tailscale serve` sidecars: `tag:photos`, `tag:media`, `tag:media-share`, `tag:admin-apps`).
   Split multi-app zones by subpath or dedicated sidecar as needed, and measure `PkgWatt` in Phase 1.
2. **VPN runtime**: Use **kernel WireGuard `wg0` in `netns@vpn` (Option 1)**.
   Fall back to `gluetun` only if the chosen VPN provider requires dynamic port-forwarding API rotation.
3. **`Prowlarr` placement**: Run **`Prowlarr` outside `netns@vpn`** by default, with explicit VPN opt-in (owner, 2026-12-25, `homelab-rw8.20`).
   The target is the outbound `podman-arr` egress bridge (`tcp:443` + encrypted DNS to WAN only, RFC1918 and CGNAT dropped), which is [not built yet](#control-plane-isolation-for-arr-and-prowlarr).
4. **Family exit-node access**: **Deny `group:family` exit-node access by default**.
   Grant `autogroup:internet via tag:nas` initially only to `autogroup:admin` and `tag:travel-tv`.
