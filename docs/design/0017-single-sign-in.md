# ADR 0017: Single sign-in for household and administrator apps

- Status: **Accepted** (`homelab-dpp`, owner decision 2026-12-25). The credentials from sops are built (`homelab-7v7`). Nothing is tested on a device.
- Related: `BR-01`, `BR-02`, `BR-03`, and ADRs [0003](0003-networking-and-access.md), [0009](0009-immich-photos.md), [0010](0010-music-spotify-and-ai-curation.md), [0014](0014-torrent-control-plane-tcp-bridge.md)
- Evidence: a link marks a cited fact, checked on 2026-12-25. **Reasoned** marks a conclusion that no source states and no test confirms.

## Context

The owner asked for one sign-in for all apps, such as sign in with Google, in place of a password in each app. Tailscale is already the first gate: a device must be in the tailnet, and only administrators can open the administrator apps. The app sign-in is the second gate.

## Recommendation

**Connect each app directly to Google when its pinned stable version supports it. Use own passwords for the other apps. Do not run an identity server or a sign-in proxy.**

| App | Sign-in |
| :--- | :--- |
| Immich | Google first, when the app is added. Keep the password as the break-glass login. |
| Bazarr | Google second. The pinned version supports it. |
| Radarr | Google third, after the update in PR #86. Until then, own password. |
| Jellyfin | Own accounts. Approve new devices with a Quick Connect code. |
| Navidrome | Own accounts, with one API key for each phone app that accepts one. |
| Sonarr, Lidarr, Prowlarr, qBittorrent | Own password in the password manager. Sonarr joins when version 5 is stable and pinned. |

Reasons (reasoned): no option covers all apps, mainly because of the TV and phone clients. A direct connection adds no service to update, back up, and recover, and each app checks the user itself.

## Sign-in support for each app

Versions are from [images.json](../../config/images.json). ADR 0009 names no Immich version, so this table uses the current stable version.

| App | OIDC | Trusted header or external sign-in | Later versions |
| :--- | :--- | :--- | :--- |
| Immich 4.0.1 | [Yes, web and phone app](https://github.com/immich-app/immich/blob/v4.0.1/docs/docs/administration/oauth.md) | None found in the documentation | Also has [passkeys](https://github.com/immich-app/immich/releases/tag/v4.0.0) |
| Jellyfin 12.4 | No, plugin only (see below) | None found. [LDAP plugin](https://jellyfin.org/docs/general/server/plugins/) | Pinned version is the latest |
| Navidrome 0.65.0 | No | [Header from trusted addresses](https://www.navidrome.org/docs/usage/integration/authentication/), off in this repository | [0.66.0](https://github.com/navidrome/navidrome/releases/tag/v0.66.0) adds OIDC with a [plugin](https://github.com/navidrome/oidc-plugin) at 0.0.2 that asks for a new maintainer |
| Radarr 5.28.0 | [No](https://github.com/Radarr/Radarr/blob/v5.28.0.10274/src/NzbDrone.Core/Authentication/AuthenticationType.cs) | `External` [turns the app sign-in off](https://wiki.servarr.com/radarr/faq) | 7.1.2 has OIDC for [one allowed user](https://github.com/Radarr/Radarr/blob/v7.1.2.11103/src/Radarr.Http/Authentication/AuthenticationBuilderExtensions.cs) |
| Sonarr 4.0.20 | [No](https://github.com/Sonarr/Sonarr/blob/v4.0.20.3014/src/NzbDrone.Core/Authentication/AuthenticationType.cs) | `External` | [5.0 pre-release has OIDC](https://github.com/Sonarr/Sonarr/blob/v5.0.0.3190/src/NzbDrone.Core/Authentication/AuthenticationType.cs) |
| Lidarr 2.14.5, Prowlarr 1.37.0 | No ([Lidarr](https://github.com/Lidarr/Lidarr/blob/v2.14.5.4836/src/NzbDrone.Core/Authentication/AuthenticationType.cs), [Prowlarr](https://github.com/Prowlarr/Prowlarr/blob/v1.37.0.5076/src/NzbDrone.Core/Authentication/AuthenticationType.cs)) | `External` | Not in [Lidarr 3.1.6](https://github.com/Lidarr/Lidarr/blob/v3.1.6.5079/src/NzbDrone.Core/Authentication/AuthenticationType.cs) or [Prowlarr 3.2.1](https://github.com/Prowlarr/Prowlarr/blob/v3.2.1.5871/src/NzbDrone.Core/Authentication/AuthenticationType.cs) |
| qBittorrent 5.3.2 | No. [Password or API key](https://github.com/qbittorrent/qBittorrent/blob/release-5.3.2/src/webui/webapplication.cpp) | Can skip sign-in for localhost or listed subnets | Pinned version is the latest |
| Bazarr 1.6.3 | [Yes, with a required list of allowed Google user IDs](https://github.com/morpheus65535/bazarr/blob/v1.6.3/bazarr/app/oidc.py) | Sign-in can be off | - |

**Jellyfin plugin**: the [original SSO plugin](https://github.com/9p4/jellyfin-plugin-sso) is archived. The most active fork found, [MaxRink](https://github.com/MaxRink/jellyfin-plugin-sso/releases), put its security fixes of November 2026 in releases for Jellyfin 12 only. Do not add a plugin: this decision does not need one.

**Danger of headers and `External`**: an app that trusts a header, or has no sign-in, accepts any client that can open its port. Tailscale Serve [removes forged identity headers](https://tailscale.com/docs/features/tailscale-serve), but another container or a host process can go around Serve. Separate app networks (`homelab-jmk`) stop only some of these paths. Do not use either method.

## Options

| Option | Google login | Assessment |
| :--- | :--- | :--- |
| **Google directly** | Yes | **Selected.** No new container. Needs the internet for a new sign-in, and one Google client for each app. |
| Sign-in proxy with Google ([oauth2-proxy](https://github.com/oauth2-proxy/oauth2-proxy) or [Tinyauth](https://github.com/tinyauthapp/tinyauth)) | Yes | The closest match to one sign-in for all browser apps, including Lidarr and Prowlarr. **Not selected**: see below. |
| Tailscale headers | Through the tailnet login | No new container, but only Navidrome can use them. [Tagged devices, such as the TV, get no header](https://tailscale.com/docs/features/tailscale-serve). Has the header danger. |
| [tsidp](https://github.com/tailscale/tsidp) 0.0.23 | Through the tailnet login | Calls itself experimental, and needs a "work in progress" switch. [Refuses tagged devices](https://github.com/tailscale/tsidp/blob/main/server/authorize.go). |
| [Pocket ID](https://github.com/pocket-id/pocket-id) 3.4.0 | No, passkeys only | One small container. Best candidate if an identity server becomes useful. Authelia is similar, but has its own passwords, and Google sign-in is [still in planning](https://www.authelia.com/roadmap/). |
| Authentik 2026.11 | [Yes](https://docs.goauthentik.io/users-sources/sources/social-logins/google/) | Too large: PostgreSQL and [at least 2 CPU cores and 2 GB of RAM](https://docs.goauthentik.io/install-config/install/docker-compose/). |

**Why not a sign-in proxy** (reasoned): the managers would need `External`. Prowlarr and the managers must open each other's ports, and the web page and the API use the same port. Thus one compromised app could open the others with no password and [read their API keys](https://github.com/Radarr/Radarr/blob/v5.28.0.10274/src/Radarr.Http/Frontend/InitializeJsonController.cs), also with separate networks. TV and phone apps cannot use the proxy's sign-in page. The proxy is also one more critical service. Tinyauth says that it has [one maintainer](https://github.com/tinyauthapp/tinyauth).

### Private addresses and redirects

The browser follows the redirect, so Google does not connect to the NAS and `BR-01` stays true (reasoned).

- Google's [rules](https://developers.google.com/identity/protocols/oauth2/web-server#uri-validation) need HTTPS, no raw IP address, and a top-level domain on the public suffix list. `https://photos.<tailnet>.ts.net` obeys them. A [community guide](https://github.com/coppiman11/immich-tailscale-funnel-oauth-guide) registers `ts.net` addresses for Immich, but it uses public Funnel. **Test this before other work.**
- Google also tells production apps to [use only domains that they own](https://developers.google.com/identity/protocols/oauth2/production-readiness/policy-compliance). Nobody can verify a `ts.net` name as their own (reasoned), so keep the Google project in `Testing`.
- The sources conflict about who can sign in during `Testing`. The guide says only listed test users. [Google](https://support.google.com/cloud/answer/15549945) says that the list and the seven-day limit do not apply to an app that asks only for name, email, and profile. Assume that any Google account can pass, and test with an account that is not on the list.
- An identity server in the tailnet accepts any redirect address, but each app container must also reach it at its `ts.net` name. That needs a new path from each app network (reasoned).

### Who gets in

- **Immich**: set `autoRegister` to `false`, so Immich [refuses unknown users](https://github.com/immich-app/immich/blob/v4.0.1/server/src/services/auth.service.ts). This does not stop linking: at the first Google sign-in, Immich links any unlinked user with the same email address, and it does not check `email_verified`. Give the administrator an email address that no Google account uses. Link each user during setup, and then check the links.
- **Bazarr**: list the allowed Google user IDs (`sub`). Each one is a full administrator. Google [never reuses an ID](https://developers.google.com/identity/openid-connect/openid-connect).
- **Radarr 7.1.2**: set one allowed user, by `sub` or by an email address that Google reports as verified. Use `sub`.

## Clients

- **Immich phone app**: Google in the browser, then back to the app. Google needs the [mobile redirect override](https://github.com/immich-app/immich/blob/v4.0.1/docs/docs/administration/oauth.md) `https://photos.<tailnet>.ts.net/api/oauth/mobile-redirect`.
- **Jellyfin on the TV**: No change. The home TV account opens automatically ([ADR 0003](0003-networking-and-access.md#jellyfin-accounts)). An adult can approve a new device with [Quick Connect](https://jellyfin.org/docs/general/server/quick-connect/), with no password on the TV.
- **Navidrome phone apps**: One [API key](https://www.navidrome.org/docs/developers/subsonic-api/) for each device. An app with only a password field can use the key as the password.

## API keys and the qBittorrent lockout

App-to-app connections use API keys, not user sign-in, so this decision does not change them. Keep the keys in sops. qBittorrent 5.3.2 accepts an API key. Sonarr 4.0.20 [can send it](https://github.com/Sonarr/Sonarr/blob/v4.0.20.3014/src/NzbDrone.Core/Download/Clients/QBittorrent/QBittorrentSettings.cs). The pinned Radarr and Lidarr cannot, but [Radarr 7.1.2](https://github.com/Radarr/Radarr/blob/v7.1.2.11103/src/NzbDrone.Core/Download/Clients/QBittorrent/QBittorrentSettings.cs) and [Lidarr 3.1.6](https://github.com/Lidarr/Lidarr/blob/v3.1.6.5079/src/NzbDrone.Core/Download/Clients/QBittorrent/QBittorrentSettings.cs) can.

Single sign-in does not prevent the lockout, because qBittorrent has no OIDC. API keys solve the important part. In the [source](https://github.com/qbittorrent/qBittorrent/blob/release-5.3.2/src/webui/webapplication.cpp), the block applies only when a client sends a password. API keys and open sessions continue to work. A person must still wait one hour, or restart qBittorrent (reasoned). Until Radarr and Lidarr are updated, their next password sign-in can still be blocked. Do not turn off the limit or the sign-in, and do not trust `X-Forwarded-For`: a manager on the control network could forge it (reasoned).

## First start without a password

`homelab.appCredentials` uses the methods in this table, and [test-images.sh](../../scripts/app-credentials/test-images.sh) proves them for each pinned image. See [App credentials](../app-credentials.md).

| App | Can settings close the window? |
| :--- | :--- |
| Radarr, Sonarr, Lidarr, Prowlarr | **Yes.** Set `<APP>__AUTH__METHOD=Forms`, and `<APP>__AUTH__APIKEY` [from sops](https://github.com/Radarr/Radarr/blob/v5.28.0.10274/src/NzbDrone.Common/Options/AuthOptions.cs). The app then has no user, so nobody can sign in. Create the user [through the API](https://github.com/Radarr/Radarr/blob/v5.28.0.10274/src/Radarr.Api.V3/Config/HostConfigController.cs) with the key. No environment variable sets the user. Do not set `<APP>__AUTH__ENABLED`, because it [selects Basic](https://github.com/Radarr/Radarr/blob/v5.28.0.10274/src/NzbDrone.Core/Configuration/ConfigFileProvider.cs). |
| qBittorrent | **Already closed** by a temporary password in the log. A first configuration file can hold the password hash and API key. |
| Bazarr | **Yes**, with a first `config.yaml` that has the sign-in type, user, password hash, and API key. The default is no sign-in. The Google client secret can come from [a file or an environment variable](https://github.com/morpheus65535/bazarr/blob/v1.6.3/bazarr/app/oidc.py). |
| Immich, Jellyfin, Navidrome | **No supported setting found, but the API can create the first administrator** (tested on 2026-12-25). The first visitor can become the administrator ([Immich](https://github.com/immich-app/immich/blob/v4.0.1/docs/docs/partials/_register-admin.md), [ADR 0003](0003-networking-and-access.md#jellyfin-accounts) for Jellyfin). The Tailscale sidecar stays off until the setup unit is successful. Immich gets its unit with `homelab-4te.2`. Navidrome has only a [developer option](https://github.com/navidrome/navidrome/blob/v0.65.0/server/initial_setup.go). |

## Outage and break-glass login

- **Google or the home internet is down, or a Google account is lost**: no new Google sign-in. Open sessions continue. Use the break-glass login. Apps with own passwords still work (reasoned).
- **Tailscale's service is down**: connected devices keep their paths for a time, because [rules are stored on each device](https://tailscale.com/kb/1091/what-happens-if-the-coordination-server-is-down). New devices cannot join.

Break-glass login:

- **Immich**: Keep password sign-in on. Open `/auth/login?autoLaunch=0`. If the password is lost, run [`immich-admin reset-admin-password`](https://github.com/immich-app/immich/blob/v4.0.1/docs/docs/administration/server-commands.md) on the NAS.
- **Bazarr**: Google sign-in [turns password sign-in off](https://github.com/morpheus65535/bazarr/blob/v1.6.3/frontend/src/pages/Settings/General/index.tsx). Keep a user and password hash in `config.yaml`. To recover, stop Bazarr on the NAS, change `auth.type` from `oidc` to `form`, and start it.
- **Radarr 7.1.2**: [Only a Google session opens the page](https://github.com/Radarr/Radarr/blob/v7.1.2.11103/src/Radarr.Http/Authentication/UiAuthorizationPolicyProvider.cs). Create the password user before the change to Google, because recovery needs it. Incomplete Google settings [fall back to password sign-in](https://github.com/Radarr/Radarr/blob/v7.1.2.11103/src/NzbDrone.Core/Authentication/AuthenticationConfigurationExtensions.cs). To recover, set `RADARR__AUTH__METHOD=Forms` and restart.

API keys work in all these cases, so automation continues. Bazarr and Radarr recovery comes from the source code and is not tested. Never use "no sign-in" as a recovery step.

## Network paths

- **Phone or browser**: TCP 443 to the app's sidecar, and the device's own internet to `accounts.google.com`.
- **`immich-server`** (new): DNS, and TCP 443 to the internet.
- **Bazarr** (new): the same. It has this path ([ADR 0016](0016-app-network-isolation.md)), and also uses it for subtitles.
- **Radarr**: the same, and it has this path ([ADR 0014](0014-torrent-control-plane-tcp-bridge.md)).

The Google hosts are `accounts.google.com`, `oauth2.googleapis.com`, `openidconnect.googleapis.com`, and `www.googleapis.com` ([Google's list](https://accounts.google.com/.well-known/openid-configuration)). Immich also downloads the profile picture from the address that Google sends in the `picture` claim. Addresses change, so a firewall rule cannot name the hosts (reasoned). No path from Google to the NAS and no new path between apps is necessary.

## Change to ADR 0009

ADR 0009 deferred OIDC to v2 and named Authentik or Authelia. Now Immich uses Google OIDC in v1 with no identity server. The rule against header sign-in stays.

## Follow-up steps

1. Test the Google redirect with a temporary Immich and Tailscale Serve on a workstation, on the web and on a phone. Include a Google account that is not a listed test user.
2. Add the Immich settings to `homelab-4te.2`. Immich 4 reads [`IMMICH_CONFIG_*` variables](https://github.com/immich-app/immich/blob/v4.0.1/docs/docs/install/environment-variables.md), so the client secret can come from sops.
3. Set up Bazarr with a first `config.yaml`. Set the sign-in method and API key for the four managers. Test the first start and the recovery in a VM. After PR #86, do the same for Radarr with Google.
4. Use the qBittorrent API key in Sonarr now, and in Radarr and Lidarr after their updates.
5. When Sonarr 5 is stable, or the Navidrome plugin has a maintainer and a stable release, add that app to Google. Look at an identity server again only if Google is no longer acceptable, or if apps need shared groups.

## Owner decision

On 2026-12-25 the owner approved this ADR and added one requirement: app credentials are configuration as code. Make each app password and API key as a random value, and keep it encrypted in sops (`BR-03`). NixOS then gives it to the app. Do not type a password into an app when the app has a method to set it from a file, an environment variable, or its API. The first-start table shows the known methods. For Immich, Jellyfin, and Navidrome, find and test a setup method through the API first. Use manual steps only if there is none.

**Google sign-in, connected directly, for each app when its pinned stable version supports it: Immich, then Bazarr, then Radarr after PR #86. Other apps keep their own passwords, with no identity server and no sign-in proxy.** If the test in step 1 fails, use Immich passkeys, and keep passwords in Bazarr and Radarr.
