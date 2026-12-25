# ADR 0017: Single sign-in for household and administrator apps

- Status: **Proposed** (`homelab-dpp`). Research only. Nothing is built or tested on a device.
- Related rules: `BR-01`, `BR-02`, `BR-03`
- Related ADRs: [0003](0003-networking-and-access.md), [0009](0009-immich-photos.md), [0010](0010-music-spotify-and-ai-curation.md), [0014](0014-torrent-control-plane-tcp-bridge.md)
- Evidence: a link marks a cited fact, checked on 2026-12-25. **Reasoned** marks a conclusion that no source states and no test confirms.

## Context

The owner asked for one sign-in for all apps, such as sign in with Google, in place of a password in each app. Tailscale is already the first gate: a device must be in the tailnet, and only administrators can open the administrator apps. The app sign-in is the second gate.

## Recommendation

**Use Google sign-in for Immich only. Do not run an identity server now.**

| Group | Sign-in |
| :--- | :--- |
| Immich | "Sign in with Google", directly from Immich to Google. Keep the Immich password as the break-glass login. |
| Jellyfin | Own accounts. Approve new devices with a Quick Connect code. |
| Navidrome | Own accounts. Use one API key for each phone app that accepts one. Look at Google again later. |
| Radarr, Sonarr, Lidarr, Prowlarr, qBittorrent, Bazarr | Own password in the password manager. Sign-in is on from the first start. |

Reasons (reasoned):

- No option gives one sign-in for all pinned apps. Only Immich and Bazarr support OpenID Connect (OIDC) at the versions in this plan.
- An identity server is one more critical service to update, back up, and recover, and today it would serve two apps.

## Sign-in support for each app

Versions are from [images.json](../../config/images.json). ADR 0009 names no Immich version, so this table uses the current stable version.

| App | OIDC | Trusted header or external sign-in | Later versions |
| :--- | :--- | :--- | :--- |
| Immich 4.0.1 | [Yes, web and phone app](https://github.com/immich-app/immich/blob/v4.0.1/docs/docs/administration/oauth.md) | None found in the documentation | Also has [passkeys](https://github.com/immich-app/immich/releases/tag/v4.0.0) |
| Jellyfin 10.11.11 | No, plugin only (see below) | None found. [LDAP plugin](https://jellyfin.org/docs/general/server/plugins/) | No change found in the 12.x notes |
| Navidrome 0.65.0 | No | [Header from trusted addresses](https://www.navidrome.org/docs/usage/integration/authentication/), off in this repository | [0.66.0](https://github.com/navidrome/navidrome/releases/tag/v0.66.0) adds OIDC with a [plugin](https://github.com/navidrome/oidc-plugin) at 0.0.2 that asks for a new maintainer |
| Radarr 5.28.0 | [No](https://github.com/Radarr/Radarr/blob/v5.28.0.10274/src/NzbDrone.Core/Authentication/AuthenticationType.cs) | `External` [turns the app sign-in off](https://wiki.servarr.com/radarr/faq) | [7.1.2 has OIDC](https://github.com/Radarr/Radarr/blob/v7.1.2.11103/src/NzbDrone.Core/Authentication/AuthenticationType.cs) |
| Sonarr 4.0.20 | [No](https://github.com/Sonarr/Sonarr/blob/v4.0.20.3014/src/NzbDrone.Core/Authentication/AuthenticationType.cs) | `External` | [5.0 pre-release has OIDC](https://github.com/Sonarr/Sonarr/blob/v5.0.0.3190/src/NzbDrone.Core/Authentication/AuthenticationType.cs) |
| Lidarr 2.14.5, Prowlarr 1.37.0 | No ([Lidarr](https://github.com/Lidarr/Lidarr/blob/v2.14.5.4836/src/NzbDrone.Core/Authentication/AuthenticationType.cs), [Prowlarr](https://github.com/Prowlarr/Prowlarr/blob/v1.37.0.5076/src/NzbDrone.Core/Authentication/AuthenticationType.cs)) | `External` | Not in [Lidarr 3.1.6](https://github.com/Lidarr/Lidarr/blob/v3.1.6.5079/src/NzbDrone.Core/Authentication/AuthenticationType.cs) or [Prowlarr 3.2.1](https://github.com/Prowlarr/Prowlarr/blob/v3.2.1.5871/src/NzbDrone.Core/Authentication/AuthenticationType.cs) |
| qBittorrent 5.3.2 | No. [Password or API key](https://github.com/qbittorrent/qBittorrent/blob/release-5.3.2/src/webui/webapplication.cpp) | Can skip sign-in for localhost or listed subnets | Pinned version is the latest |
| Bazarr 1.6.3 | [Yes, with a list of allowed users](https://github.com/morpheus65535/bazarr/blob/v1.6.3/bazarr/app/oidc.py) | Sign-in can be off | - |

**Jellyfin plugin**: the [original SSO plugin](https://github.com/9p4/jellyfin-plugin-sso) is archived. The most active fork found, [MaxRink](https://github.com/MaxRink/jellyfin-plugin-sso/releases), put its security fixes of November 2026 in releases for Jellyfin 12 only. Do not add a plugin to the 10.11 server.

**Danger of headers and `External`**: an app that trusts a header, or has no sign-in, accepts any client that can open its port. Tailscale Serve [removes forged identity headers](https://tailscale.com/docs/features/tailscale-serve), but another container or a host process can go around Serve. Separate app networks (`homelab-jmk`) stop the container path, but not a host process (reasoned). Do not use either method.

## Options

| Option | Google login | Assessment |
| :--- | :--- | :--- |
| **Google directly** | Yes | **Selected for Immich.** No new container. Needs the internet for a new sign-in. |
| Tailscale headers | Through the tailnet login | No new container, but only Navidrome can use them. [Tagged devices, such as the TV, get no header](https://tailscale.com/docs/features/tailscale-serve). Has the header danger. |
| [tsidp](https://github.com/tailscale/tsidp) 0.0.23 | Through the tailnet login | Calls itself experimental, and needs a "work in progress" switch. [Refuses tagged devices](https://github.com/tailscale/tsidp/blob/main/server/authorize.go). |
| [Pocket ID](https://github.com/pocket-id/pocket-id) 3.4.0 | No, passkeys only | One small container. Best candidate if an identity server becomes useful. |
| Authelia 4.39 | No, [still in planning](https://www.authelia.com/roadmap/) | Has its own users and passwords. |
| Authentik 2026.11 | [Yes](https://docs.goauthentik.io/users-sources/sources/social-logins/google/) | Too large: PostgreSQL and [at least 2 CPU cores and 2 GB of RAM](https://docs.goauthentik.io/install-config/install/docker-compose/). |
| No change | No | Safe and simple. Immich passkeys would still remove most password typing. |

### Private addresses and redirects

The browser follows the redirect, so Google does not connect to the NAS and `BR-01` stays true (reasoned).

- Google's [rules](https://developers.google.com/identity/protocols/oauth2/web-server#uri-validation) need HTTPS, no raw IP address, and a top-level domain on the public suffix list. `https://photos.<tailnet>.ts.net` obeys them. A [community guide](https://github.com/coppiman11/immich-tailscale-funnel-oauth-guide) registers `ts.net` addresses for Immich, but it uses public Funnel. **Test this before other work.**
- Google also tells production apps to [use only domains that they own](https://developers.google.com/identity/protocols/oauth2/production-readiness/policy-compliance). Nobody can verify a `ts.net` name as their own (reasoned), so keep the Google project in `Testing`. The seven-day limit and the test user list [do not apply](https://support.google.com/cloud/answer/15549945) to an app that asks only for name, email, and profile.
- Thus Google lets any Google account through, and **Immich must decide who gets in**. Set `autoRegister` to `false`. Immich then [refuses unknown users](https://github.com/immich-app/immich/blob/v4.0.1/server/src/services/auth.service.ts) and links an existing user with the same email address.
- tsidp, Pocket ID, Authelia, and Authentik would run in the tailnet and accept the redirect addresses that the administrator sets. But each app container must also reach the identity server at its `ts.net` name. The app containers have no tailnet connection, so this needs a new path from each app network (reasoned).

## Clients

| Client | How it signs in |
| :--- | :--- |
| Immich phone app | Google in the browser, then back to the app. Google needs the [mobile redirect override](https://github.com/immich-app/immich/blob/v4.0.1/docs/docs/administration/oauth.md) `https://photos.<tailnet>.ts.net/api/oauth/mobile-redirect`. |
| Jellyfin on the TV | No change. The home TV account opens automatically ([ADR 0003](0003-networking-and-access.md#jellyfin-accounts)). An adult can approve a new device with [Quick Connect](https://jellyfin.org/docs/general/server/quick-connect/), with no password on the TV. |
| Navidrome phone apps | One [API key](https://www.navidrome.org/docs/developers/subsonic-api/) for each device. An app with only a password field can use the key as the password. |

## App-to-app connections

App-to-app connections use API keys, not user sign-in, so this decision does not change them. Keep the keys in sops. qBittorrent 5.3.2 accepts an API key. Sonarr 4.0.20 [can send it](https://github.com/Sonarr/Sonarr/blob/v4.0.20.3014/src/NzbDrone.Core/Download/Clients/QBittorrent/QBittorrentSettings.cs). The pinned Radarr and Lidarr cannot, but [Radarr 7.1.2](https://github.com/Radarr/Radarr/blob/v7.1.2.11103/src/NzbDrone.Core/Download/Clients/QBittorrent/QBittorrentSettings.cs) and [Lidarr 3.1.6](https://github.com/Lidarr/Lidarr/blob/v3.1.6.5079/src/NzbDrone.Core/Download/Clients/QBittorrent/QBittorrentSettings.cs) can.

## First start without a password

| App | Can settings close the window? (from source code, not tested) |
| :--- | :--- |
| Radarr, Sonarr, Lidarr, Prowlarr | **Yes.** Set `<APP>__AUTH__METHOD=Forms`, and `<APP>__AUTH__APIKEY` [from sops](https://github.com/Radarr/Radarr/blob/v5.28.0.10274/src/NzbDrone.Common/Options/AuthOptions.cs). The app then has no user, so nobody can sign in. Create the user [through the API](https://github.com/Radarr/Radarr/blob/v5.28.0.10274/src/Radarr.Api.V3/Config/HostConfigController.cs) with the key. No environment variable sets the user. Do not set `<APP>__AUTH__ENABLED`, because it [selects Basic](https://github.com/Radarr/Radarr/blob/v5.28.0.10274/src/NzbDrone.Core/Configuration/ConfigFileProvider.cs). |
| qBittorrent | **Already closed** by a temporary password in the log. A first configuration file can hold the password hash and API key. |
| Bazarr | **Yes**, with a first `config.yaml` that has the sign-in type, user, password hash, and API key. The default is no sign-in. |
| Immich, Jellyfin, Navidrome | **No supported setting found.** The first visitor can become the administrator ([Immich](https://github.com/immich-app/immich/blob/v4.0.1/docs/docs/partials/_register-admin.md), [ADR 0003](0003-networking-and-access.md#jellyfin-accounts) for Jellyfin). Keep the Tailscale sidecar off until setup is complete. Navidrome has only a [developer option](https://github.com/navidrome/navidrome/blob/v0.65.0/server/initial_setup.go). |

## The qBittorrent lockout

Single sign-in does not prevent the lockout, because qBittorrent has no OIDC. API keys solve the important part. In the [source](https://github.com/qbittorrent/qBittorrent/blob/release-5.3.2/src/webui/webapplication.cpp), the block applies only when a client sends a password. API keys and open sessions continue to work. A person must still wait one hour, or restart qBittorrent (reasoned).

Until Radarr and Lidarr are updated, their next password sign-in can still be blocked. Do not turn off the limit or the sign-in, and do not trust `X-Forwarded-For`: a manager on the control network could forge it (reasoned).

## Outage and break-glass login

| Failure | Result (reasoned, test during setup) |
| :--- | :--- |
| Google is down, or a Google account is lost | No new Google sign-in. Open sessions continue. Use the Immich password at `/auth/login?autoLaunch=0`. All other apps work. |
| Home internet or Tailscale's service is down | Without internet, the same as above. Connected devices keep their Tailscale paths for a time, because [rules are stored on each device](https://tailscale.com/kb/1091/what-happens-if-the-coordination-server-is-down). New devices cannot join. |
| The Immich administrator password is lost | On the NAS, run [`immich-admin`](https://github.com/immich-app/immich/blob/v4.0.1/docs/docs/administration/server-commands.md) `reset-admin-password`, or `enable-password-login`. |

Keep Immich password sign-in on. Store a long, unique password for each account in the password manager. Do not link the Immich administrator account to Google.

## Network paths

| From | To | Status |
| :--- | :--- | :--- |
| Phone or browser | Immich sidecar, TCP 443 | Planned in ADR 0009 |
| Phone or browser | `accounts.google.com`, TCP 443 | The device's own internet |
| `immich-server` | DNS, and TCP 443 to `accounts.google.com`, `oauth2.googleapis.com`, `openidconnect.googleapis.com`, and `www.googleapis.com` ([Google's list](https://accounts.google.com/.well-known/openid-configuration)) | **New.** Google addresses change, so allow TCP 443 to the internet, as for the managers. |

No path from Google to the NAS and no new path between apps is necessary. The API keys use the paths in ADR 0014, with the limits from `homelab-jmk`.

## Change to ADR 0009

ADR 0009 defers OIDC to v2 and names Authentik or Authelia. If the owner accepts this ADR, Immich uses Google OIDC in v1 with no identity server. The rule against header sign-in stays.

## Follow-up steps

1. Test the Google redirect with a temporary Immich and Tailscale Serve on a workstation, on the web and on a phone.
2. Add the Immich OIDC settings to `homelab-4te.2`. Immich 4 reads [`IMMICH_CONFIG_*` variables](https://github.com/immich-app/immich/blob/v4.0.1/docs/docs/install/environment-variables.md), so the client secret can come from sops.
3. Set the sign-in method and API key for the four managers, and test the first start in a VM.
4. Use the qBittorrent API key in Sonarr now, and in Radarr and Lidarr after their updates.
5. Look at this decision again when three or more pinned apps support OIDC in stable versions, or when the Navidrome plugin has a maintainer. Compare Google directly with Pocket ID then.

## Choice for the owner

**Approve Google sign-in for Immich only, with passwords kept for break-glass and for all other apps, and no identity server now.** If the test in step 1 fails, use Immich passkeys instead.
