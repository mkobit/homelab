# ADR 0003: Tailscale overlay, Eero LAN, and VPN isolation

Status: **Accepted** (`homelab-xf8.3`)

> [ADR 0005](0005-network-security-verification.md) defines the access zones and supersedes the torrent control-plane guidance below.

## Context

`BR-01` requires zero open router ports and no public reverse proxy.
The home network runs an Eero mesh with out-of-the-box settings (flat LAN, no custom VLANs).
Household users (user + wife) and travel/guest devices need secure, low-friction access to photos (Immich), music, ebooks, and movies/TV (Jellyfin), while torrent traffic stays strictly isolated (`BR-02`).

## Tailscale topology and ACLs

- Use one shared tailnet. Household members use enrolled phones and other devices to access the services their identity permits.
- Apply the [tailnet policy](../../config/tailscale/policy.hujson) for household, admin, travel, and shared access. The host uses `tag:nas`. App sidecars use the access-zone tags defined in ADR 0005.
- Connect the host by Ethernet to the main Eero gateway. Verify direct Tailscale connections from enrolled clients on the home LAN.

## Private HTTPS

Use Tailscale Serve on service sidecars, as accepted in `homelab-xf8.3`. An enrolled phone or other authorized device opens the app at its MagicDNS HTTPS name. The app listens on loopback on the host. ADR 0005 describes how the sidecars enforce access by zone.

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
- **Accepted decision (`Prowlarr` and `*arr` stack, `homelab-h89.1`)**: Run `Prowlarr` inside the `BR-02` VPN namespace by default with a NixOS option seam to test outside if a tracker blocks VPN IPs. Support `qBittorrent`, `Prowlarr`, `Radarr`, `Sonarr`, `Lidarr`, and `Bazarr` with individual per-service `enable` toggles and `autogroup:admin`-only Tailscale access.
