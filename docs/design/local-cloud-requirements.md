# Local cloud requirements for apps, media, and networking

The home system runs private apps and keeps media and other data under the owner's control. The owner uses the apps from a phone and other enrolled devices. This document defines the first music and video outcomes and the network and operating requirements that apply to them. Proposed designs still require the approvals recorded in their ADRs.

## Functional requirements

| ID | Requirement | Acceptance evidence and Bead |
| :--- | :--- | :--- |
| FR-01 | Open an authorized home app by its private HTTPS name from an enrolled phone or another authorized device. | Open the app from home Wi-Fi and verify another enrolled device can use it. Where remote use is in scope, repeat over cellular through Tailscale. Check an enrolled identity without the required grant and a client outside the tailnet. `homelab-6ws.2`, `homelab-vu1` |
| FR-02 | Browse and play the local music library from an enrolled phone. | Play an album or playlist and verify playback across successive tracks. Repeat access from another authorized device. `homelab-m80.6` |
| FR-03 | Import selected Spotify playlist metadata on a schedule and match tracks against the local library. | Add a test track, observe the next sync, play a matched local track, and find unmatched tracks in the wishlist. Repeat the operation and verify there are no duplicates. Keep track order and apply the approved rules for removals. Keep the last successful playlist if a sync fails. `homelab-m80.7`, `homelab-m80.8`, `homelab-m80.11` |
| FR-04 | Download eligible music requests from approved sources and import verified files into the local library. | Follow a request through staging, validation, import, and playback. Reject a mismatched file and show the failure. Repeat a successful request and verify that it does not create another library item. `homelab-m80.9`, `homelab-m80.10`, `homelab-m80.12` |
| FR-05 | Browse, watch, and resume movies and TV on enrolled devices. | Play a movie and an episode on the enrolled phone and an enrolled TV or other household device. Verify VA-API on supported hardware. `homelab-rw8.17` |
| FR-06 | Download and import eligible movie and TV requests so they appear in Jellyfin. | Follow one permitted movie request and one permitted episode request through acquisition, library import, and playback. Verify failures are visible and repeated requests do not create duplicates. Verify the downloader, media managers, and Jellyfin use the configured paths for the same staged and imported files. Keep each service's access scoped. Accept a verified copy when a hardlink is unavailable. `homelab-rw8.17.1`, `homelab-rw8.18`, `homelab-rw8.19` |
| FR-07 | Fetch English subtitles automatically and make them available in the player. | Start with a movie and an episode without subtitles. Verify the correct English track appears and displays in Jellyfin. `homelab-rw8.17.2` |
| FR-08 | Let the approved media managers send requests to the torrent client and receive status through the authenticated, reviewed control path. Keep administrative interfaces available only to authorized administrators. | Verify the approved managers can use the control path and that an unauthorized household, travel, or shared identity cannot reach the administrative interfaces. `homelab-rw8.12`, `homelab-4u6`, `homelab-rw8.13`, `homelab-rw8.20` |

## Nonfunctional requirements

| ID | Requirement | Acceptance evidence and Bead |
| :--- | :--- | :--- |
| NFR-01 | Keep remote app access inside Tailscale. Use private HTTPS, loopback-only app listeners, and the approved access grants. Keep router ports closed and public ingress disabled. | Check service bindings and the tailnet policy, then verify the allowed and denied cases from FR-01. `BR-01`, `homelab-6ws.2` |
| NFR-02 | Isolate torrent traffic in a VPN namespace. The killswitch must stop torrent traffic, including DNS and IPv6 leakage, before the VPN is ready and while the tunnel is down. Keep non-torrent apps outside the tunnel. | Run the VPN and firewall VM tests. Before live acquisition, verify fail-closed behavior before startup readiness, during tunnel loss and restart, and after recovery and confirm a non-torrent app remains reachable. `BR-02`, `homelab-rw8.5`, `homelab-rw8.21` |
| NFR-03 | Keep secrets out of Git and the Nix store. Use SOPS and runtime secret files for service credentials. | Verify the secret scan and inspect evaluated service configuration without printing secrets. `BR-03`, `homelab-6ws.3` |
| NFR-04 | Keep app and automation services independently configurable. Keep the launch profile within the worksheet's power, noise, and temperature limits. | Verify per-service toggles and read-only access to the music library from the playback service. Confirm that inspecting the music catalog does not wake the data HDDs. Record the enabled apps and sidecars, disk state, and wall power ahead of the UPS. The worksheet limit at spun-down idle is 30 W. `homelab-fk3.10` |
| NFR-05 | Protect irreplaceable data with ZFS, clean UPS shutdown, and offsite backups of the data and recoverable app state. Keep replaceable media, staged downloads, and replaceable subtitles outside the offsite backup set. Use the backup tiers in [ADR 0004](0004-backups-and-volume-isolation.md#tiers-and-cold-storage). | Verify clean shutdown, backup contents, and alert delivery before importing irreplaceable household data. `BR-04`–`BR-06`, `homelab-6ws.16`, `homelab-fk3.10` |
| NFR-06 | Verify recovery at first use and on a schedule. | Restore a representative file sample and database in isolation. Confirm human access to break-glass credentials, record results, and alert on recurring failures. `BR-07`, `homelab-fk3.2`, `homelab-fk3.9`, `homelab-m80.13` |
| NFR-07 | Use off-the-shelf apps in v1 that let the household own its data: self-hosted, with usual file formats and a full export. Prefer apps with a documented API, so that automation and MCP servers can be added later. Build a custom tool only if nothing suitable exists. | For each app, record its API documentation and export path before live use. Keep API access inside the tailnet, with one least-privilege key for each app. `BR-01`, `BR-03`, `homelab-s63` |

## Design sources

- [Project goal and business rules](../../AGENTS.md#project-overview)
- [Private networking](0003-networking-and-access.md), [network security and access zones](0005-network-security-verification.md), and [current tailnet policy](../../config/tailscale/policy.hujson)
- [Proposed torrent control path](0014-torrent-control-plane-tcp-bridge.md) and [music design](0010-music-spotify-and-ai-curation.md)
- [Backup and volume design](0004-backups-and-volume-isolation.md), [module architecture](0006-agentic-workflow-ci-and-module-architecture.md), and [hardware acceptance checklist](../hardware-worksheet.md)
