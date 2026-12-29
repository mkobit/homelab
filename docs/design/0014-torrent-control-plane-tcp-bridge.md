# ADR 0014: Loopback TCP bridge for torrent and `*arr` control plane

- Status: Accepted (owner, `homelab-t19`, 2026-12-25). Built in `homelab-4u6`. [ADR 0016](0016-app-network-isolation.md) replaced its two shared networks (`homelab-and`). Tests on the real host are still necessary.
- Related rules: `BR-01`, `BR-02`, `BR-03`
- Related issues: `homelab-rw8.12`, `homelab-rw8.13` (Tailscale sidecars)
- Related ADRs: [ADR 0003](0003-networking-and-access.md), [ADR 0005](0005-network-security-verification.md)

## Context

qBittorrent runs in `netns/vpn`, which has no route to the host or to a container bridge.
Radarr, Sonarr, and Lidarr speak TCP only, and they must control qBittorrent. Tailscale sidecars and admin SSH tunnels need a port on `127.0.0.1`.
The managers must also find Prowlarr by name and reach the internet.

## Decision

```text
Radarr, Sonarr, Lidarr --> qbittorrent:8080 (own gateway) --> path proxy --+
SSH tunnel, sidecar, host process ---------------------------> 127.0.0.1:8080 --> control proxy --> 127.0.0.1:8080 in netns/vpn
```

### Control sockets

[modules/vpn-netns.nix](../../modules/vpn-netns.nix) makes one systemd socket and one `systemd-socket-proxyd` service for each web UI in the namespace.

- Each socket listens on `127.0.0.1` only. The managers use the path sockets of [ADR 0016](0016-app-network-isolation.md), which connect to this port.
- The proxy gets the open socket from systemd and connects from inside the namespace. Thus no route or `veth` pair joins the namespace to the host.
- The sockets open after `wg-netns.service` is ready. A VPN stop closes the sockets and the active streams. The path sockets of the managers stay open, but each connection closes immediately.
- The proxy uses `Requisite=`, so a connection cannot start a stopped VPN.
- The leak check has an order dependency only, and `ExecCondition=` skips it while the VPN is stopped. Thus its timer cannot start a stopped VPN or cancel a VPN stop.
- `wg-netns.service` still needs a WireGuard handshake. Without one, qBittorrent and its control sockets do not start.

These TCP sockets replace the Unix sockets, which had no users.

### Networks

Each manager and default-mode Prowlarr has its own bridge. [modules/app-networks.nix](../../modules/app-networks.nix) has the list of paths and makes the networks, sockets, names, and firewall rules.

In Prowlarr VPN mode, Prowlarr is only in the namespace, and the managers use `http://prowlarr:9696`. Prowlarr cannot connect to the managers in this mode, so add each indexer in the managers by hand.

Bazarr also has its own bridge, with paths to Radarr and Sonarr only.

### Firewall

The rules for the app bridges are in ADR 0016. `nixos-fw` and `homelab-fw` have the same rules.

- In `netns/vpn`, drop connections to the web UI ports that do not come from loopback. The apps listen on all addresses by default, and a VPN peer must not reach them.

### Authentication

Any local process can open the loopback sockets, so the app password is the protection (accepted in `homelab-t19`).

- **qBittorrent** sees each proxied client as `127.0.0.1`. The pinned version requires a sign-in from loopback by default. Do not turn on "Bypass authentication for clients on localhost" or the subnet whitelist. After five failed sign-ins from any client, it blocks all clients for one hour.
- **Prowlarr, Radarr, Sonarr, and Lidarr** get `<APP>__AUTH__REQUIRED=Enabled`, which overrides a saved exception for local addresses.

Setup steps in the apps:

1. Read the temporary qBittorrent password in the container log, and set a permanent password.
2. In Prowlarr and in each manager, set the sign-in method, user name, and password immediately after the first start. Before this step, the app gives its API key to each client that can connect.
3. In each manager, set the download client to host `qbittorrent`, port `8080`, with the qBittorrent user name and password.
4. Connect Prowlarr to the managers with `http://prowlarr:9696` and `http://radarr:7878`, `http://sonarr:8989`, or `http://lidarr:8686`.

## Rejected option

A `socat` container in a shared Podman pod adds one more image to maintain and joins the lifecycles of the managers.

## Verification

[vm-torrent-vpn.nix](../../tests/vm-torrent-vpn.nix), [vm-security.nix](../../tests/vm-security.nix), and [vm-arr-media-paths.nix](../../tests/vm-arr-media-paths.nix) check the access rules, the egress limits, and the VPN stop. The negative tests count packets before the filters, so a missing route cannot give a false pass.

On the real host, also check that qBittorrent and Prowlarr reject an API request without a sign-in on each path, and that real indexers work with TCP 443 only.
