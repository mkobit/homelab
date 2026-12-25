# ADR 0003: Tailscale overlay, Eero LAN, and VPN isolation

Status: **Accepted** (`homelab-xf8.3`)

> [ADR 0005](0005-network-security-verification.md) defines the access zones and supersedes the torrent control-plane guidance below.

## Context

`BR-01` requires zero open router ports and no public reverse proxy.
The home network runs an Eero mesh with out-of-the-box settings (flat LAN, no custom VLANs).
Household users and travel/guest devices need secure, low-friction access to photos (Immich), music, ebooks, and movies/TV (Jellyfin), while torrent traffic stays strictly isolated (`BR-02`).

## Tailscale topology and ACLs

- Use one shared tailnet. Household members use enrolled phones and other devices to access the services their identity permits.
- Apply the [tailnet policy](../../config/tailscale/policy.hujson) for household, admin, travel, and shared access. The host uses `tag:nas`. App sidecars use the access-zone tags defined in ADR 0005.
- Connect the host by Ethernet to the main Eero gateway. Verify direct Tailscale connections from enrolled clients on the home LAN.

## Private HTTPS

Use Tailscale Serve on service sidecars, as accepted in `homelab-xf8.3`. An enrolled phone or other authorized device opens the app at its MagicDNS HTTPS name. The app listens on loopback on the host. ADR 0005 describes how the sidecars enforce access by zone. Jellyfin has one more path on the home network, as described below.

## Jellyfin on the home network

Status of this section: **Proposed**. The owner approved the direction in `homelab-rw8.17.4`: Jellyfin is open on the home network for the TV and uses Tailscale away from home. The Security/Design gate must approve the detail below and in [ADR 0005](0005-network-security-verification.md#jellyfin-lan-exception-br-01).

### Access paths

| Location | Path | Protection |
| :--- | :--- | :--- |
| Home TV | `http://<LAN address>:8096` | LAN interface, address, and source range rules, then a Jellyfin account |
| Away from home, and administration by convention | `https://jellyfin.<tailnet>.ts.net` | Tailscale grants and TLS, then a Jellyfin account |

- LAN access is off by default. After hardware procurement and the first setup steps in [Jellyfin accounts](#jellyfin-accounts), set `homelab.jellyfin.lanAccess` to an address, an interface, and source ranges. The module does not contain real values.
- Give the NAS a static address or a DHCP reservation. Do not add a router port, and keep UPnP port mappings for the NAS off (`BR-01`).
- Start with a source range of only the TV address (`/32`). Make the range wider only if phone casting is necessary, because the phone and the Cast device must also connect. A `/32` range is not authentication: a different LAN device can take the TV address.
- LAN traffic uses plain HTTP. A device on the home network can capture passwords and session tokens. Thus, use only the restricted TV account on this path. This includes a phone that casts Jellyfin, because it must use the LAN HTTP address.
- Administration through Tailscale is a rule for people, not a technical control. The LAN path also accepts administrator credentials, and the administrator password is the only barrier.
- All other services stay closed on the LAN. Automatic server discovery (UDP 7359) also stays closed, so type the server address on the TV one time.

### TV device and casting

Recommendation: use the Jellyfin Android TV app on a Google TV device as the primary path. Use casting from a phone for YouTube, and as an optional path for Jellyfin.

| Question | Finding | Confidence |
| :--- | :--- | :--- |
| Does a Cast receiver need HTTPS with a public certificate? | Google requires HTTPS for the page of a published receiver, but [permits HTTP for the content](https://developers.google.com/cast/docs/registration). A Jellyfin member states that Jellyfin [serves its receiver over HTTP, so TLS is optional](https://github.com/jellyfin/jellyfin/issues/17707). One reporter in that issue still could not cast with an HTTP address, and another contributor disagrees. | Medium. Test on a device. |
| Must Google DNS resolve the server name? | Yes, if the URL has a name. A Jellyfin member confirms that the server name must be [resolvable by Google DNS](https://github.com/jellyfin/jellyfin-android/issues/2290), and Jellyfin [documents the DNS limit](https://jellyfin.org/docs/general/post-install/networking/). The reports say that an IP address avoids the lookup. | High for names, medium for the IP address |
| Can a phone cast with the Tailscale URL? | Not expected. The receiver connects to the server itself, and a standard Cast device is not in the tailnet. Use the LAN IP address in the phone app. | Medium, from the two rows above |
| Can a browser cast from the LAN page? | No. Google requires [HTTPS for a web sender](https://developers.google.com/cast/docs/web_sender). Use the Android app. | High for the rule |
| Does the Android TV app work with HTTP on the LAN? | The app [permits cleartext traffic](https://github.com/jellyfin/jellyfin-androidtv/blob/v0.20.3/app/src/main/AndroidManifest.xml) in v0.20.3. It connects directly and does not use a Cast receiver. With an IP address, it needs no DNS or certificate. | High from source. Playback is not tested. |
| What is the current Google device? | Google [ended Chromecast production in 2024](https://blog.google/products/google-nest/chromecast-history/) and replaced it with the Google TV Streamer (4K), which has an [Ethernet port](https://blog.google/products-and-platforms/devices/google-nest/google-tv-streamer/). The [store page](https://store.google.com/us/product/google_tv_streamer_specs?hl=en-US) lists 10/100/1000 Mbps, but it does not load in all tools. The US price [increased by $50 to $149.99](https://9to5google.com/2026/08/31/google-tv-streamer-increase/) in August 2026. A [report from October 2026](https://9to5google.com/2026/10/09/next-gen-google-tv-streamer/) describes a new model from one unnamed source, with no date. | High for the end of Chromecast. Check the model and price again before purchase. |

Do these checks with a borrowed or existing Google TV or Cast device before you buy hardware. A temporary Jellyfin server on a workstation is sufficient, and the NAS is not necessary.

1. Connect the Android TV app to an `http://<LAN address>:8096` server. Play a movie and an episode, and select a subtitle track.
2. Cast from the Android app with the same LAN IP address. This result decides if Jellyfin casting is available without a public name and certificate.
3. Cast from YouTube to the same device.
4. If you want a Google TV kids profile, check that it can run the Jellyfin app. Google documents [allowed apps and a kids lock](https://support.google.com/googletv/answer/10070481?hl=en), but this repository has no confirmation for Jellyfin.

If check 2 fails, do not add a public name or certificate as a workaround. Use the Android TV app, or open a new decision.

### Jellyfin accounts

Nix does not configure Jellyfin accounts. An administrator does these steps in the Jellyfin dashboard and on the TV.

| Account | Use | Settings |
| :--- | :--- | :--- |
| Administrator | Dashboard only. By convention, use only the Tailscale HTTPS URL. | Long, random, unique password. Hide it from login screens. Do not sign in on a TV. |
| Home TV | Shared, signed in on the TV | Not an administrator. Remote connections, media deletion, downloads, and remote control of other users off. |
| Travel TV | The [travel TV runbook](../travel-tv-runbook.md) | Separate account with remote connections on. |

1. Set `homelab.jellyfin.tailscaleSidecar.enable = false` (the default is `true`) and `homelab.jellyfin.lanAccess.enable = false` until the setup is complete. On a new instance, the first-run wizard accepts requests without authentication. A LAN device, or a family or travel TV device that can reach `tag:media`, could create the administrator account. Through an SSH tunnel to `127.0.0.1:8096`, complete the wizard, the accounts, and step 6. SSH port forwarding through Tailscale is not tested in this tailnet, so test it during bring-up. Then enable the sidecar, do the check after step 6, and set `lanAccess.enable`. Set both to `false` before you restore or reset the Jellyfin configuration.
2. For the home TV account, give access only to child-appropriate libraries. Keep other titles in a different library.
3. Set the maximum parental rating, and block items with no rating or an unrecognized rating. The owner selects the rating. Jellyfin documents these [user settings](https://jellyfin.org/docs/general/server/users/adding-managing-users/).
4. Use a long random administrator password. Do not use the failed sign-in limit as a control. In the review test of the pinned version (10.11.11) with a limit of 3, the log showed `Disabling user`, but the correct password still worked, also after a restart. If an upgrade corrects this, a limit lets a LAN device disable an account with incorrect passwords.
5. Keep automatic sign-in on in the TV app, so that the TV opens the library without a password. Adults use a separate account on their own devices.
6. In **Networking > Known proxies**, add the address that Jellyfin sees for Tailscale Serve. This is expected to be the Podman bridge gateway. Set **Local networks** to the LAN range and the container bridge range, and do not include the Tailscale ranges `100.64.0.0/10` and `fd7a:115c:a1e0::/48`. Save the settings, and then restart Jellyfin.

Step 6 is what keeps the home TV account off the tailnet path. Jellyfin uses the client address for the remote access setting and the internet bitrate limit. Without a known proxy, it [ignores forwarded addresses](https://jellyfin.org/docs/general/post-install/networking/reverse-proxy/), and a Tailscale client looks local. In the review test, Jellyfin gave the TV account HTTP 403 from tailnet addresses only after the known proxy was set and Jellyfin was restarted. Before the restart, the TV account could still sign in from a tailnet address. After step 6, confirm that the home TV account cannot sign in through Tailscale.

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
