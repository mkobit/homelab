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

Use Tailscale Serve on service sidecars, as accepted in `homelab-xf8.3`. An enrolled phone or other authorized device opens the app at its MagicDNS HTTPS name. The app listens on loopback on the host. ADR 0005 describes how the sidecars enforce access by zone. Jellyfin also has an optional backup path on the home network, as described below.

## Jellyfin on the home network

Status of this section: **Accepted** (owner, 2026-12-25). [Tests on a real device](#device-tests) are still necessary.

### Access paths

| Path | Use | Protection |
| :--- | :--- | :--- |
| `https://jellyfin.<tailnet>.ts.net` | First choice, at home and away. The Tailscale app runs on the Google TV. | Tailscale grants and encryption, then a Jellyfin account |
| `http://<LAN address>:8096` | Backup only. Off by default. | LAN interface, address, and source range rules, then a Jellyfin account. No encryption. |

Turn on `homelab.jellyfin.lanAccess` only if the Tailscale app does not work well on the TV. Then obey these rules:

- Give the NAS a static address or a DHCP reservation. Do not add a router port, and keep UPnP port mappings for the NAS off (`BR-01`).
- Start with only the TV address (`/32`) as the source range. This is not authentication, because a different LAN device can take the TV address.
- Use only the restricted home TV account. A device on the home network can capture HTTP passwords and session tokens. Before you turn on LAN access, complete step 6 in [Jellyfin accounts](#jellyfin-accounts), set a new password for this account, and turn off its remote connections. Confirm that the account cannot sign in through Tailscale. When you turn LAN access off, set a new password before you turn remote connections on again.
- The LAN path also accepts administrator credentials. The administrator password is the only barrier.
- Type the server address on the TV one time, because automatic discovery (UDP 7359) stays closed.

[ADR 0005](0005-network-security-verification.md#jellyfin-lan-exception-br-01) gives the network controls and residual risks.

### Tailscale on the TV

- **App**: Tailscale supports [Android TV with Android 8.0 or later](https://tailscale.com/docs/install/android). Google TV devices run the Android TV operating system, but the Tailscale page does not name Google TV.
- **Identity**: Use `tag:travel-tv` for the home TV also. The present [tailnet policy](../../config/tailscale/policy.hujson) gives this tag only HTTPS to `tag:media` and an optional exit node, so no policy change is necessary. Keep the exit node off at home. Each TV is a separate device in the tailnet, so you can remove one TV and keep the other. To revoke one TV, remove the device and do not edit the tag grant, because the grant applies to both TVs. Do not sign in with a personal account, because the TV would get the access of that person.
- **Enrollment**: Use a one-off, pre-tagged auth key, as in the [travel TV runbook](../travel-tv-runbook.md#enroll-the-travel-tv-with-a-pre-tagged-auth-key). A tagged device has [key expiry disabled by default](https://tailscale.com/docs/features/access-control/key-expiry). If you sign in first and add the tag later, the [expiry does not change](https://tailscale.com/docs/features/tags), and the usual limit is 180 days. Make sure that the admin console shows expiry as disabled.
- **Start after a reboot**: Turn on Android always-on VPN for Tailscale. Tailscale [describes this setting for Android TV](https://tailscale.com/blog/exit-node-parents-streaming-support), but some Google TV devices possibly do not show it. Keep "Block connections without VPN" off, so that other apps work when Tailscale is down.
- **One VPN**: Android runs [one VPN app at a time](https://developer.android.com/develop/connectivity/vpn). A different VPN app on the TV stops Tailscale.
- **Casting**: Do not expect Jellyfin casting to use this path. The Cast receiver connects to the server itself, a standard Cast device is not in the tailnet, and the server name must be [resolvable by Google DNS](https://github.com/jellyfin/jellyfin-android/issues/2290). Use the Jellyfin Android TV app for Jellyfin, and casting for YouTube. Do not add a public name or certificate to make Jellyfin casting work.

### Device tests

Use a borrowed or existing Google TV device before you buy hardware. A temporary Jellyfin server on a workstation with Tailscale Serve is sufficient.

1. Install Tailscale and the Jellyfin Android TV app, version 0.20.2 or later. Connect Jellyfin to the `ts.net` HTTPS address. Play a movie and an episode at full quality, and select a subtitle track.
2. Make sure that `tailscale ping` from the server shows a direct connection to the TV, not a relay.
3. Restart the TV, and also let it sleep for one night. Jellyfin must open with no action in the Tailscale app.
4. Cast from YouTube to the same device while Tailscale is on.
5. If you want a Google TV kids profile, check that it can run Jellyfin with Tailscale on. Google documents [allowed apps and a kids lock](https://support.google.com/googletv/answer/10070481?hl=en), but this repository has no confirmation for these apps.
6. Sign in with an adult account, and then go back to the home TV account. Restart the TV. Make sure that the TV opens the home TV account, that a child cannot open the adult account without its password, and that search does not show titles from the main libraries.

If test 1, 2, or 3 fails, use the LAN backup. Its Android TV app path [permits cleartext traffic](https://github.com/jellyfin/jellyfin-androidtv/blob/v0.20.3/app/src/main/AndroidManifest.xml) in v0.20.3.

Google [ended Chromecast production in 2024](https://blog.google/products/google-nest/chromecast-history/) and replaced it with the [Google TV Streamer (4K)](https://blog.google/products-and-platforms/devices/google-nest/google-tv-streamer/). Check the model and price again before purchase.

### Jellyfin accounts

Nix does not configure Jellyfin accounts. An administrator does these steps in the Jellyfin dashboard and on the TV.

| Account | Use | Settings |
| :--- | :--- | :--- |
| Administrator | Dashboard only, and only at the Tailscale HTTPS URL | Long, random, unique password. Hide it from login screens. Do not sign in on a TV. |
| Adult, one for each | All libraries, on personal devices and on the home TV | Not an administrator. Long, unique password. Own watch history. |
| Home TV (kid-safe) | Shared. Opens by default on the TV. | Long, random, unique password, typed one time. Not an administrator. Remote connections on, with no internet bitrate limit. Media deletion, downloads, and remote control of other users off. |
| Travel TV | The [travel TV runbook](../travel-tv-runbook.md) | Separate account with remote connections on and a bitrate limit. |

1. Set `homelab.jellyfin.tailscaleSidecar.enable = false` (the default is `true`) and keep `lanAccess.enable = false` until the setup is complete. On a new instance, the first-run wizard accepts requests without authentication, so any device that can reach Jellyfin could create the administrator account. Through an SSH tunnel to `127.0.0.1:8096`, complete the wizard, the accounts, and step 6. SSH port forwarding through Tailscale is not tested in this tailnet, so test it during bring-up. Then enable the sidecar. Set both options to `false` again before you restore or reset the Jellyfin configuration.
2. Give the home TV account access only to the kids libraries. The adults select what goes there: a title is visible to this account only after an adult puts it in a kids library. All other titles go to the main libraries, which only the adults see. Use separate folders for the kids libraries, and add them to `homelab.jellyfin.librarySubdirs`. A child can later get a personal account with the same libraries and limits.
3. As a second check on the home TV account, set a maximum parental rating. The adults select the rating. Do not block items with no rating if this hides titles that an adult put in a kids library. Jellyfin documents these [user settings](https://jellyfin.org/docs/general/server/users/adding-managing-users/).
4. The failed sign-in limit works in the pinned version (12.4). In a test with a limit of 3, the server disabled the account and then refused the correct password, until an administrator enabled the account again. Any device that can open Jellyfin can cause this. Thus keep the limit off (`-1`, the default) for the administrator and the home TV account. A value of `0` or an empty field means 3.
5. Set the TV app to open the home TV account automatically, without a password. An adult can change to a personal account on the TV through the Tailscale path, but the app must ask for the password each time. If device test 6 shows that it does not, adults do not sign in on the TV.
6. In **Networking > Known proxies**, add the address that Jellyfin sees for Tailscale Serve. This is expected to be `10.89.101.1`, the gateway of the Jellyfin network ([ADR 0016](0016-app-network-isolation.md)). Set **Local networks** to the LAN range and the container bridge range, and do not include the Tailscale ranges `100.64.0.0/10` and `fd7a:115c:a1e0::/48`. Save the settings, and then restart Jellyfin.

Keep legacy authorization off (`EnableLegacyAuthorization`, off by default since version 12). A client that needs it, or that uses the `/emby` address prefix, is too old. The official Android TV and Android apps do not need it.

**Residual risk:** Jellyfin sends a video stream, and starts a transcode, without a sign-in if the client knows the item ID. The ID can be calculated from the file path. Thus library limits do not protect a title from a network client that can guess the path. The Tailscale grants and the LAN rules are the protection.

Step 6 makes the remote connection setting and the internet bitrate limit work for Tailscale clients. Without a known proxy, Jellyfin [ignores forwarded addresses](https://jellyfin.org/docs/general/post-install/networking/reverse-proxy/), and a Tailscale client looks local. In the review test, an account with remote connections off got HTTP 403 from tailnet addresses only after the known proxy was set and Jellyfin was restarted.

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
- **Accepted decision (`*arr` stack, `homelab-h89.1`, updated by the owner on 2026-12-25 in `homelab-rw8.20`)**: Run `Prowlarr` outside the VPN by default. Set `homelab.torrentStack.prowlarr.useVpnNamespace = true` to move it into the VPN namespace. The owner accepts that the internet provider can see which search sites `Prowlarr` contacts. Torrent traffic always stays in the VPN (`BR-02`). Each service has its own `enable` option, and access through Tailscale is for `autogroup:admin` only. [ADR 0005](0005-network-security-verification.md#control-plane-isolation-for-arr-and-prowlarr) gives the network limits and their present state.
