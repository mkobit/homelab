# Travel TV runbook

This runbook explains how to prepare, connect, stream, and download media offline on the travel Google TV box (Onn 4K Pro).
All remote access stays inside Tailscale over `tcp:443` (`BR-01`).
Do not change [policy.hujson](../config/tailscale/policy.hujson) to add SMB, SFTP, SSH, or other ports for the travel device.

For live device enrollment and hardware verification steps, see Beads issue `homelab-rw8.6`.
For network access zones and security boundaries, see [ADR 0003](design/0003-networking-and-access.md) and [ADR 0005](design/0005-network-security-verification.md).

## Access scope

Treat the travel TV box on hotel Wi-Fi as an untrusted endpoint.
The current [policy.hujson](../config/tailscale/policy.hujson) enforces these rules for `tag:travel-tv`:

| Destination | Port / path | Result |
| :--- | :--- | :--- |
| `tag:media` | `tcp:443` | Allowed (Jellyfin HTTPS) |
| `autogroup:internet` | `via tag:nas` | Allowed (optional exit node) |
| `tag:photos` | `tcp:443` | Denied |
| `tag:admin-apps` | `tcp:443` | Denied |
| `tag:media-share` | `tcp:443` | Denied |
| `tag:nas` | `tcp:22` | Denied |
| SMB / SFTP | Any | Denied (not in policy) |

## Prerequisites

Prepare these items before you travel:

1. Onn 4K Pro Google TV box with a compatible USB flash drive or SSD formatted for Android TV (`exFAT` or `FAT32`).
2. Tailscale app installed on the Onn 4K Pro.
3. Official Jellyfin for Android TV app installed for live streaming.
4. VLC for Android or Kodi installed for offline USB playback.
5. TV Bro installed for hotel captive-portal login.
   Install TV Bro while on home Wi-Fi or a phone hotspot because hotel Wi-Fi blocks the app store before login.
6. A dedicated Jellyfin travel user account (for example, `travel-tv`).

## Enroll the travel TV with a pre-tagged auth key

Do not enroll the travel TV with a personal user account.
Personal accounts inherit `group:family` or `autogroup:admin` grants.
A pre-tagged auth key assigns `tag:travel-tv` immediately and disables node key expiry ([ADR 0005](design/0005-network-security-verification.md#trust-boundaries-and-policy-gaps)).

1. In the Tailscale Admin Console, open **Settings > Keys > Generate auth key**.
   See [Tailscale auth keys](https://tailscale.com/kb/1085/auth-keys).
2. Configure the key with these options:
   - **Reusable**: Off (one-off key).
   - **Ephemeral**: Off.
   - **Pre-approved**: On (if device approval is enabled).
   - **Tags**: `tag:travel-tv`.
3. Never commit the auth key to Git (`BR-03`).
4. Sign in on the Onn 4K Pro Tailscale app using the auth key.
   If the Android TV UI does not accept a pasted key directly, enter the key via `adb` during home setup (`homelab-rw8.6`).
5. Confirm in the Tailscale Admin Console that the device shows:
   - Tag: `tag:travel-tv`.
   - Key expiry: `Disabled`.
6. Verify that the device can reach `tag:media:443` and cannot reach `tag:photos:443`, `tag:admin-apps:443`, or `tag:nas:22`.

## Configure the travel Jellyfin account

Create a dedicated non-admin Jellyfin account for travel use:

1. Open the Jellyfin admin dashboard (`Dashboard > Users > Add`).
2. Set a unique strong password.
3. Under **Access**, select only the movie and TV libraries intended for travel.
4. Under **Permissions**, set:
   - **Allow media downloads**: Enabled (used for offline download workarounds).
   - **Allow remote control of other users**: Disabled.
   - **Allow user to manage the server**: Disabled.
5. Under **Playback / Streaming**, set **Internet streaming bitrate limit** to `8` Mbps (or `4` Mbps for slow hotel Wi-Fi).

> [!IMPORTANT]
> Jellyfin's **Internet streaming bitrate limit** applies only to live streaming and forces transcoding when the source exceeds the cap.
> It does **not** throttle or transcode direct file downloads.
> Direct downloads transfer the original source file over HTTPS (`tcp:443`) and can saturate home upload bandwidth.

## Connect to hotel Wi-Fi (captive portal)

Android TV does not include a built-in web browser for hotel login pages.
Use TV Bro to complete the captive portal before starting Tailscale:

1. Disconnect or pause Tailscale if it is already active.
2. Open **Settings > Network & Internet** on the Onn 4K Pro and connect to the hotel Wi-Fi.
   The TV will report **Connected without internet**.
3. Open **TV Bro**.
4. Navigate to a plain HTTP URL such as `http://neverssl.com` or `http://example.com`.
5. Complete the hotel terms, room number, or passcode prompt with the TV remote.
6. Confirm a normal webpage loads in TV Bro.
7. Enable Tailscale on the Onn 4K Pro.
8. Optionally enable the `tag:nas` exit node if you want all travel TV internet traffic routed through home.
   Leave the exit node off if hotel Wi-Fi speed or latency makes direct connections faster for streaming `tag:media:443`.

If the hotel blocks TV Bro from opening the login page, use a travel router (WISP mode) or authenticate the TV's Wi-Fi MAC address from another device.

## Stream live over Tailscale (`tcp:443`)

For live viewing when hotel Wi-Fi is stable:

1. Connect the Jellyfin for Android TV app to the `tag:media` MagicDNS HTTPS URL on port `443`.
2. Sign in with the travel Jellyfin account.
3. Target `4`–`8` Mbps streaming bitrate so the AMD APU transcodes with VA-API (`/dev/dri/renderD128`) without overloading hotel Wi-Fi or home upload bandwidth.
4. Keep AV1 hardware decode disabled on Vega hardware.

## Offline download during dinner

### Jellyfin Android TV download limitation

> [!WARNING]
> The official **Jellyfin for Android TV** app (`jellyfin/jellyfin-androidtv`) does **not** natively support offline downloads or offline playback.
> It requires an active connection to the Jellyfin server.

During verification against upstream Jellyfin repositories and docs:

- Official Android TV client ([jellyfin/jellyfin-androidtv](https://github.com/jellyfin/jellyfin-androidtv)): designed for live ten-foot streaming only, with no native offline download library.
- Issue `#2066` (*It should be possible to play downloaded media when the server is unavailable*): tracks offline access in the **mobile** Android app ([jellyfin/jellyfin-android#2066](https://github.com/jellyfin/jellyfin-android/issues/2066)), not the Android TV app.
- Android TV scoped storage restricts standard mobile APKs from writing downloaded files directly to removable USB storage.
- Server-side `MaxBitrate` limits apply only to live streaming, not direct downloads ([jellyfin/jellyfin](https://github.com/jellyfin/jellyfin)).

Because [policy.hujson](../config/tailscale/policy.hujson) intentionally allows only `tcp:443` to `tag:media` (no SMB or SFTP), use one of the HTTPS-only workflows below.

### Recommended workflow: Download via HTTPS on another device, copy to USB

This is the most reliable workflow for hotel stays and keeps the remote-control experience simple:

1. Before dinner, connect an enrolled phone, tablet, or laptop to Tailscale.
2. Open the Jellyfin HTTPS URL on `tag:media` (`tcp:443`) in a web browser, or use the **Jellyfin for Android** mobile app / **Findroid**.
3. Sign in with the travel Jellyfin account and download the selected movies or episodes.
   Direct downloads pull the original files over `tcp:443`, so plan download time around file size and home upload speed.
4. Copy the downloaded video files (and `.srt` subtitles, if separate) onto the USB flash drive or SSD.
5. Plug the USB drive into the Onn 4K Pro.
6. Open **VLC for Android** or **Kodi** and play the files from USB with no server connection required.

### Optional workflow: Sideload a mobile client on the Onn 4K Pro

If you do not want to copy files from a second device, you can sideload a mobile Jellyfin client onto the Onn 4K Pro:

- **Findroid** ([jarnedemeulemeester/findroid](https://github.com/jarnedemeulemeester/findroid)): native Android client with offline download and Direct Play support (ExoPlayer/mpv).
- **Jellyfin for Android** ([jellyfin/jellyfin-android](https://github.com/jellyfin/jellyfin-android)): official mobile app with file downloads.

Be aware of two limitations before using this option:

1. Both apps are built for touchscreens, so D-pad remote navigation is cumbersome.
2. Android TV scoped storage may limit downloads to internal app storage instead of the external USB drive.

## Sources

- [jellyfin/jellyfin-androidtv](https://github.com/jellyfin/jellyfin-androidtv) — official Jellyfin for Android TV repository
- [jellyfin/jellyfin-android#2066](https://github.com/jellyfin/jellyfin-android/issues/2066) — offline playback issue in the mobile Android client
- [jarnedemeulemeester/findroid](https://github.com/jarnedemeulemeester/findroid) — third-party Android client with offline downloads
- [Jellyfin Android TV client page](https://jellyfin.org/docs/general/clients/jellyfin-for-android-tv/) — official client distribution channels
- [Tailscale auth keys](https://tailscale.com/kb/1085/auth-keys) — pre-approved and tagged auth key enrollment
