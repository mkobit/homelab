# ADR 0003: Tailscale overlay, Eero LAN, and VPN isolation

Status: **Proposed** (pending `decision` bead sign-off)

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

- Isolate torrent client traffic inside a `gluetun` WireGuard network namespace (or dedicated kernel `netns`) with IPv6 disabled, VPN-only DNS, and host `nftables` `forward` egress drop rules.
- Open decision: whether indexers (`Prowlarr`) run inside or outside the VPN tunnel.
