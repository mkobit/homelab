# ADR 0014: Loopback TCP bridge for torrent and `*arr` control plane

- Status: Accepted (owner, `homelab-t19`, 2026-12-25). Built in `homelab-4u6`. Tests on the real host are still necessary.
- Related rules: `BR-01`, `BR-02`, `BR-03`
- Related issues: `homelab-rw8.12`, `homelab-rw8.13` (Tailscale sidecars)
- Related ADRs: [ADR 0003](0003-networking-and-access.md), [ADR 0005](0005-network-security-verification.md)

## Context

qBittorrent runs in `netns/vpn`, which has no route to the host or to a container bridge.
Radarr, Sonarr, and Lidarr speak TCP only, and they must control qBittorrent. Tailscale sidecars and admin SSH tunnels need a port on `127.0.0.1`.
The managers must also find Prowlarr by name and reach the internet.

## Decision

```text
Radarr, Sonarr, Lidarr --(podman-arr-ctrl)--> 10.89.98.1:8080 --+
SSH tunnel, sidecar, host process ----------> 127.0.0.1:8080 ---+--> systemd proxy --> 127.0.0.1:8080 in netns/vpn

Radarr, Sonarr, Lidarr, Prowlarr --(podman-arr)--> each other by name, DNS on 10.89.97.1, internet TCP 443
```

### Control sockets

[modules/vpn-netns.nix](../../modules/vpn-netns.nix) makes one systemd socket and one `systemd-socket-proxyd` service for each web UI in the namespace.

- Each socket listens on `127.0.0.1` and, when a manager is enabled, on the bridge gateway `10.89.98.1`. `FreeBind=` lets it listen before Podman creates the bridge.
- The proxy gets the open socket from systemd and connects from inside the namespace. Thus no route or `veth` pair joins the namespace to the host.
- The sockets open after `wg-netns.service` is ready. A VPN stop closes the sockets and the active streams.
- The proxy uses `Requisite=`, so a connection cannot start a stopped VPN.
- The leak check has an order dependency only, and `ExecCondition=` skips it while the VPN is stopped. Thus its timer cannot start a stopped VPN or cancel a VPN stop.
- `wg-netns.service` still needs a WireGuard handshake. Without one, qBittorrent and its control sockets do not start.

These TCP sockets replace the Unix sockets, which had no users.

### Networks

[modules/torrent-stack.nix](../../modules/torrent-stack.nix) writes the Podman network files to `/etc/containers/networks`. `podman system prune` deletes unused networks, so each container restores the files before it starts.

| Network | Interface and range | Members | Access |
| :--- | :--- | :--- | :--- |
| `podman-arr-ctrl` (internal, no DNS) | `br-arr-ctrl`, `10.89.98.0/29` | Radarr, Sonarr, Lidarr | Control sockets on `10.89.98.1` |
| `podman-arr` (DNS) | `podman-arr`, `10.89.97.0/24` | Radarr, Sonarr, Lidarr, default-mode Prowlarr | Each other, DNS on the gateway, TCP 443 on public IPv4 addresses |

In Prowlarr VPN mode, Prowlarr is only in the namespace, and the managers use `http://10.89.98.1:9696`. Prowlarr cannot connect to the managers in this mode, so add each indexer in the managers by hand.

Bazarr stays on the default Podman network, so it cannot connect to Radarr or Sonarr.

### Firewall

[modules/firewall.nix](../../modules/firewall.nix) gets the two bridges from the torrent stack, so no manual interface setting is necessary. `nixos-fw` and `homelab-fw` have the same rules.

- `input`: accept the control ports only from `br-arr-ctrl`, its range, and to its gateway. Accept DNS only from `podman-arr` to its gateway. The policy drops all other traffic.
- `forward`: drop all traffic into and out of `br-arr-ctrl`, before the rule that accepts established traffic. For `podman-arr`, drop private, CGNAT, link-local, and other special-purpose destinations, accept TCP 443 to the internet, and drop all other traffic, before the media bridge rules.
- In `netns/vpn`, drop connections to the web UI ports that do not come from loopback. The apps listen on all addresses by default, and a VPN peer must not reach them.

### Authentication

Any local process can open the loopback sockets, so the app password is the protection (accepted in `homelab-t19`).

- **qBittorrent** sees each proxied client as `127.0.0.1`. The pinned version requires a sign-in from loopback by default. Do not turn on "Bypass authentication for clients on localhost" or the subnet whitelist. After five failed sign-ins from any client, it blocks all clients for one hour.
- **Prowlarr, Radarr, Sonarr, and Lidarr** get `<APP>__AUTH__REQUIRED=Enabled`, which overrides a saved exception for local addresses.

Setup steps in the apps:

1. Read the temporary qBittorrent password in the container log, and set a permanent password.
2. In Prowlarr and in each manager, set the sign-in method, user name, and password immediately after the first start. Before this step, the app gives its API key to each client that can connect.
3. In each manager, set the download client to host `10.89.98.1`, port `8080`, with the qBittorrent user name and password.
4. Connect Prowlarr to the managers with `http://prowlarr:9696` and `http://radarr:7878`, `http://sonarr:8989`, or `http://lidarr:8686`.

## Rejected option

A `socat` container in a shared Podman pod adds one more image to maintain and joins the lifecycles of the managers.

## Verification

[vm-torrent-vpn.nix](../../tests/vm-torrent-vpn.nix), [vm-security.nix](../../tests/vm-security.nix), and [vm-arr-media-paths.nix](../../tests/vm-arr-media-paths.nix) check the access rules, the egress limits, and the VPN stop. The negative tests count packets before the filters, so a missing route cannot give a false pass.

On the real host, also check that qBittorrent and Prowlarr reject an API request without a sign-in on each path, and that real indexers work with TCP 443 only.
