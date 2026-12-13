# ADR 0003: Tailscale overlay, Eero LAN, and VPN isolation

Status: **Accepted** (`homelab-xf8.3`)

> **Note**: [docs/design/0005-network-security-verification.md](0005-network-security-verification.md) supersedes the `group:family -> tag:nas` and `*arr -> 127.0.0.1` guidance in this ADR.

## Context

`BR-01` requires zero open router ports and no public reverse proxy.
The home network runs an Eero mesh with out-of-the-box settings (flat LAN, no custom VLANs).
Household users (user + wife) and travel/guest devices need secure, low-friction access to photos (Immich), music, ebooks, and movies/TV (Jellyfin), while torrent traffic stays strictly isolated (`BR-02`).

## Tailscale topology and ACLs

- **Shared tailnet**: Use one Tailscale tailnet (Free tier supports 3 users / 100 devices) with the wife invited as a member user (`group:family`).
- **Tags and grants**:
  - `tag:nas` (`autogroup:admin`, key expiry disabled): NAS host / service sidecars.
  - `tag:travel-tv` (`autogroup:admin`, key expiry disabled): Travel Google TV box.
  - `autogroup:admin` -> `tag:nas:*` (SSH and admin UIs).
  - `group:family` -> `tag:nas` media/HTTPS ports only (no SSH or admin UIs).
  - `tag:travel-tv` -> `tag:nas` Jellyfin/music ports only (plus exit-node access if enabled).
  - Remote friends: Tailscale **Node Sharing** on an isolated media node only (never Immich or admin).
- **Eero LAN performance**: Connect the NAS via Ethernet to the main Eero gateway, allow UDP `41641` on the host firewall so Tailscale builds direct local tunnels without WAN hairpinning, and keep household devices off Eero Guest Wi-Fi.

## HTTPS exposure options (decision needed)

1. **Per-service Tailscale sidecars (`tailscale serve`)**: Clean root URLs (`https://immich.<tailnet>.ts.net`) with zero external domain cost and clean node sharing (~20–30 MB RAM per sidecar).
2. **Single `tag:nas` + Caddy + wildcard domain (DNS-01)**: One Tailscale node and clean subdomains, requires ~$10/yr domain and DNS API token in SOPS.

## Torrent VPN isolation (`BR-02`)

Torrent traffic must never share the host's home IP or leak onto the LAN, while non-torrent services (Jellyfin, Immich, Navidrome, and media organizers) must stay outside the VPN tunnel so local playback and Tailscale access are never disrupted.

### Architecture

- **Isolated network namespace**: Run the torrent client (e.g. qBittorrent) attached to a dedicated `gluetun` WireGuard container (`network_mode: service:gluetun`) or a dedicated NixOS kernel network namespace (`NetworkNamespacePath=`).
  - Only `lo` and the WireGuard tunnel (`tun0` / `wg0`) exist inside that namespace; there is no direct route to `eth0` or the home Eero LAN.
- **Hard killswitch (defense in depth)**:
  1. Disable IPv6 inside the VPN namespace to prevent IPv6 SLAAC leaks.
  2. Route DNS strictly through the VPN provider's DNS inside the namespace (block `127.0.0.11` / host DNS leaks).
  3. Add host `nftables` `forward` rules dropping any non-tunnel egress from the VPN container/namespace subnet, so even a container firewall failure cannot leak packets out of `eth0`.
  4. Couple torrent container startup to `gluetun` health (`service_healthy`) so a VPN container restart does not leave the torrent client running without a tunnel.
- **Control-plane access (`*arr` -> torrent client)**: Media managers (e.g. Sonarr/Radarr) reach the torrent client's WebUI API only over `127.0.0.1` (mapped on the `gluetun` pod) or an internal loopback bridge, never exposed to LAN or Tailscale `group:family`.
- **Automated leak check**: Periodically verify the torrent namespace's external IP differs from the host's ISP IP before downloads run.
- **Accepted decision (`Prowlarr` and `*arr` stack, `homelab-h89.1`)**: Run `Prowlarr` on the `podman-arr` egress bridge by default, with explicit VPN opt-in for public indexers as defined in [ADR 0014](0014-torrent-control-plane-tcp-bridge.md#prowlarr-placement). Support `qBittorrent`, `Prowlarr`, `Radarr`, `Sonarr`, `Lidarr`, and `Bazarr` with individual per-service `enable` toggles and `autogroup:admin`-only Tailscale access.
