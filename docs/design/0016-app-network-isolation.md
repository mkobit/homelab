# ADR 0016: One network for each app

- Status: Accepted (`homelab-jmk`, owner decision 2026-12-25). Steps 1, 2 and 3 are built.
- Related rules: `BR-01`, `BR-02`
- Related ADRs: [ADR 0005](0005-network-security-verification.md), [ADR 0009](0009-immich-photos.md), [ADR 0014](0014-torrent-control-plane-tcp-bridge.md)

## Context

The owner decided that each app gets its own network, and that only the necessary paths are open. This ADR selects the method and lists the paths.

Containers on the same bridge can open every port of each other. The host firewall cannot stop this, because nftables `inet` rules [do not see traffic that a bridge forwards](https://docs.kernel.org/networking/bridge.html).

The state before this ADR:

| App | Network | Other apps that it could open |
| :--- | :--- | :--- |
| Radarr, Sonarr, Lidarr | `podman-arr` and `podman-arr-ctrl` ([torrent-stack.nix:101, 139](../../modules/torrent-stack.nix)) | Each other and Prowlarr, on all ports. qBittorrent, through the control socket. |
| Prowlarr | `podman-arr` ([torrent-stack.nix:372](../../modules/torrent-stack.nix)) | Radarr, Sonarr, and Lidarr, on all ports |
| qBittorrent | `netns/vpn` ([torrent-stack.nix:353](../../modules/torrent-stack.nix)) | None. VPN-mode Prowlarr shares this namespace. |
| Bazarr, Jellyfin, Navidrome | Default bridge `podman0`, because no network is set ([bazarr.nix:182](../../modules/bazarr.nix), [jellyfin.nix:400](../../modules/jellyfin.nix), [navidrome.nix:103](../../modules/navidrome.nix)) | Each other, on all ports |

Other routes between apps are closed:

- **Other bridges:** the `forward` chains drop this traffic ([firewall.nix:63, 346](../../modules/firewall.nix)).
- **Bridge gateway address:** the `input` chain accepts only DNS and the control ports from a bridge ([firewall.nix:53, 70](../../modules/firewall.nix)).
- **Tailscale sidecars:** they are host processes that connect to `127.0.0.1` ([tailscale-sidecar.nix:204](../../modules/tailscale-sidecar.nix)). Containers cannot open host loopback or tailnet addresses. Host processes can open every published loopback port, and this ADR does not change that.
- **DNS:** `podman-arr` resolves the names of its own members only. `podman0` has no container DNS.

`podman0` also had no internet access, because no host set `mediaBridgeInterfaces` ([firewall.nix:79](../../modules/firewall.nix)). Thus Bazarr could not do its work: it could not open Radarr, Sonarr, or a subtitle site.

## Necessary paths

All paths are TCP. All other paths between apps stay closed.

| Source | Destination | Port | Purpose |
| :--- | :--- | :--- | :--- |
| Prowlarr | Radarr, Sonarr, Lidarr | 7878, 8989, 8686 | Write the indexer settings |
| Radarr, Sonarr, Lidarr | Prowlarr | 9696 | Search, and download `.torrent` files |
| Radarr, Sonarr, Lidarr | qBittorrent (VPN) | 8080 | Add and monitor downloads |
| Bazarr | Radarr, Sonarr | 7878, 8989 | Read the library and receive events |
| Immich server | Its own Postgres, Valkey, and optional ML | 5432, 6379, 3003 | Internal parts of one app |
| Host and sidecars | Each web UI | Published loopback port | User access |

- **Prowlarr and the managers need both directions.** Prowlarr has [one URL for each direction](https://github.com/Prowlarr/Prowlarr/blob/develop/src/NzbDrone.Core/Applications/Radarr/RadarrSettings.cs), and [writes its own address into the manager](https://github.com/Prowlarr/Prowlarr/blob/develop/src/NzbDrone.Core/Applications/Radarr/Radarr.cs). In Prowlarr VPN mode, only the direction from the managers is available (ADR 0014).
- **Radarr, Sonarr, and Lidarr do not need each other.** The only link found is an optional import list that [copies from a second instance of the same app](https://github.com/Radarr/Radarr/blob/develop/src/NzbDrone.Core/ImportLists/Radarr/RadarrSettings.cs).
- **qBittorrent does not need Prowlarr.** The manager [downloads the file and sends it, or sends a magnet link](https://github.com/Radarr/Radarr/blob/develop/src/NzbDrone.Core/Download/TorrentClientBase.cs).
- **Bazarr starts all its connections.** It uses the [manager address and port](https://wiki.bazarr.media/Getting-Started/Setup-Guide/), and also [opens the event stream](https://github.com/morpheus65535/bazarr/blob/master/bazarr/app/signalr_client.py) itself. It does not need Lidarr, Prowlarr, or qBittorrent.
- **Jellyfin and Navidrome need no other app.** They read files. Library refresh calls from the managers to Jellyfin are optional and stay closed.

| Internet access | Apps |
| :--- | :--- |
| DNS and TCP 443 to public addresses | Radarr, Sonarr, Lidarr, Prowlarr, Bazarr (subtitle sites), Jellyfin (metadata). Immich server, only if it uses [Google sign-in](https://docs.immich.app/administration/oauth) or the optional [version check](https://docs.immich.app/administration/system-settings). |
| None at first | Navidrome (artist data is optional), Postgres, Valkey. Local ML needs TCP 443 to download models. |
| VPN only | qBittorrent |

## Podman behavior

The locked nixpkgs has Podman 6.2.1 and netavark 2.1.0.

- Since netavark 2.0, [bridge networks are strictly isolated by default](https://github.com/containers/netavark/blob/v2.1.0/RELEASE_NOTES.md). Older guides that recommend `isolate=true` are out of date. `isolate=true` is now weaker than the default, because it permits traffic to networks with `isolate=false`.
- Since netavark 2.1, an isolated container [can open a port that another network publishes](https://github.com/containers/netavark/blob/v2.1.0/RELEASE_NOTES.md) on a host address. Only the repository firewall stops this.
- A container in two networks can open all ports in both networks, and it resolves names in both.
- A drop in one nftables table is final. An accept in `homelab-fw` cannot cancel a netavark isolation drop, so direct rules between two bridges need `isolate=false` on both.
- netavark [does not set up published ports on an `--internal` network](https://github.com/containers/netavark/blob/v2.1.0/src/network/bridge.rs). Thus an app with a web UI needs a normal bridge, and the firewall must limit its internet access.

### Test result

A VM test on 2026-12-25 used the locked Podman and netavark, test listeners, and [firewall.nix](../../modules/firewall.nix). Each probe ran two times: with the repository firewall, and with only the netavark rules.

| Connection | With the repository firewall | netavark only |
| :--- | :--- | :--- |
| Two containers on one bridge (own bridge or `podman0`) | Open | Open |
| Default bridge to default bridge | Closed | Closed |
| Default bridge to `isolate=false` | Closed | Closed |
| `isolate=false` to default bridge | Closed | No TCP connection. The rules drop only the replies. |
| `isolate=false` to `isolate=false` | Closed | Open |
| `isolate=true` to `isolate=false` | Closed | Open |
| Container in two networks to a container in the second network | Open | Open |
| Container to a port that another network publishes on a host address | Closed | **Open** |
| Host socket on the gateway of the source app, listed port | Open | Open |
| Host socket, unlisted port | Closed | **Open** |
| Host socket on the gateway of a different app | Closed | **Open** |

Thus netavark separates the bridges, but only the repository firewall protects the host sockets and the ports on host addresses. If the firewall does not load, each app can open all sockets. At the start of the test VM, the sockets listened approximately 0.7 seconds before the firewall was ready. The present qBittorrent sockets also do not wait for the firewall.

The test did not prove the DNS points: the firewall gave the test bridges no DNS access, so all lookups timed out. The `--internal` point comes from the source code only. The test bridge had host sockets but no internet access, so the two together are not tested.

## Options

| Option | Result | Decision |
| :--- | :--- | :--- |
| One shared bridge | All ports are open between all apps. The firewall cannot see the traffic. | Rejected |
| One bridge for each pair | Five more bridges for the paths above. Both directions and all ports are open in each pair. | Rejected |
| One bridge for each app, with `forward` rules | Limits ports and direction, but needs fixed container addresses, `isolate=false`, and names set by hand | Rejected |
| One bridge for each app, with each destination port published on the gateway of the source app | Needs no proxy. But the source bridge must exist before the destination starts, and the path depends on new netavark behavior. | Rejected |
| One bridge for each app, with host sockets | Limits source, port, and direction. Keeps the strict default. Uses the ADR 0014 pattern. Adds a small proxy for each destination. | **Recommended** |
| `isolate` options only | `strict` closes all paths and cannot open one port | Keep the default as a second layer |
| `--internal` only | No internet access and no published ports | Use only for the Immich database side |

## Decision

Give each app its own bridge. Open each necessary path with a host socket on the gateway address of the source app.

```text
Radarr --> its own gateway:9696 --> systemd proxy --> 127.0.0.1:9696 --> Prowlarr
Bazarr --> its own gateway:7878 --> systemd proxy --> 127.0.0.1:7878 --> Radarr
```

- **One list:** the path table becomes one Nix list of source, destination, and port. The networks, sockets, and firewall rules all come from it. A path exists only when both apps are enabled, so the enable toggles continue to work.
- **Firewall:** the `input` chains accept a port only from the bridge, range, and gateway of the source app. Internet access is a separate setting for each app, and uses the current HTTPS-only rules. Each socket, also those for qBittorrent, has `BindsTo=` and `After=nftables.service`, because only the firewall protects it. The present `controlBridges` option also stops all internet access from its bridge, so the input ports need a separate option.
- **Names:** a fixed host entry in each source container points, for example, `prowlarr` to its gateway. Settings that use a container name stay the same.
- **qBittorrent:** its socket listens on the gateway of each manager. This replaces `podman-arr` and `podman-arr-ctrl`. The VPN namespace does not change. The managers must change the qBittorrent address from `10.89.98.1` to a fixed host name. Prowlarr in VPN mode is an exception: it shares the namespace with qBittorrent, so these two apps are not separate. Its proxy connects to the loopback control socket of ADR 0014. The control sockets listen on loopback only, because another address would open every VPN port.
- **Bazarr:** it gets its own bridge, with paths to Radarr and Sonarr and TCP 443. It does not join a manager network.
- **Immich:** Postgres and Valkey use one internal network with the server, and need fixed host entries if that network has no DNS. ML also joins it, and needs its own bridge with TCP 443 if it downloads models. The server also has its own normal bridge for its web UI. No other app joins these networks.
- **Default bridge:** no app uses `podman0`. An evaluation check rejects a container without an explicit network.

The proxy hides the source address, so each destination sees only its own gateway. That address is private, so an app that trusts local addresses would not ask for a password. Thus each destination must always require sign-in (`AUTH__REQUIRED=Enabled` for Prowlarr and the managers). If one app is compromised, it can still attack the listed ports, and it can use the API keys that it holds.

## Threat review for each app

Do this review before you add an app, a path, a shared folder, or internet access. Assume that an attacker controls the app. Then answer these questions, and add or change the row of the app in the table:

1. **Known problems:** what does the [image scan](0013-supply-chain-security.md#vulnerability-scanning-trivy-advisory-mode) find in the pinned image? Which advisories does the project publish, and does the pinned version have the fixes?
2. **Way in:** who can open the app, and what content from strangers does it read?
3. **Way out:** which apps, which internet addresses, and which DNS server can it open?
4. **Shared folders:** which folders can it write, and which other apps read them? A shared folder connects two apps, and the firewall cannot see it.
5. **Secrets:** which keys does it hold, and what do they permit in other apps?
6. **Container:** does it run as root, or with capabilities or devices that it does not need?

Give each open problem one result: fix it, accept it with a reason, or keep the app off. Each closed path needs a VM test.

| App | Content from strangers | Can open | If an attacker controls it | Open problems |
| :--- | :--- | :--- | :--- | :--- |
| Radarr, Sonarr, Lidarr | Search results, metadata, downloaded files | Prowlarr, qBittorrent, HTTPS | Change or delete its own library and, by default, the downloads. Use the keys of Prowlarr and qBittorrent. | Old images until PR #86 (`homelab-71b`). No capability limits (`homelab-9dn`). Proposed: keep Lidarr off until its .NET fixes arrive. |
| Prowlarr | Search results | Radarr, Sonarr, Lidarr, HTTPS | Send bad search results to the managers. Use their keys, and thus change their libraries. | The same image and capability problems |
| qBittorrent | Peers and downloaded files | Internet, only through the VPN | Change all downloads, which the managers then import | No capability limits (`homelab-9dn`) |
| Bazarr | Subtitle files | Radarr, Sonarr, HTTPS | Change or delete movies and TV. Use the keys of Radarr and Sonarr. | Three medium advisories without a stable fix in 1.6.3. Write access to the video folders (`homelab-rw8.24`). Proposed: keep it off until the next stable version. |
| Jellyfin | All media files and subtitles, metadata | HTTPS | Read all libraries. Change its accounts and history. It cannot change media. | No capability limits. With hardware transcoding, it can use the graphics device. |
| Navidrome | Music files | Nothing | Read the music. Change its accounts and playlists. | None known |
| Immich (`immich-server`, `immich-postgres`, `immich-valkey`, optional `immich-machine-learning`) | Uploaded photos, videos, EXIF/XMP metadata, and optional shared albums from household users | Internal `immich-internal` bridge to its own Postgres (`5432`), Valkey (`6379`), and optional ML (`3003`); DNS and TCP `443` only when `allowInternet = true` (default `false`) | Read or change household photos, accounts, and DB state. Cannot reach other apps or host loopback ports. | Pinned `v4.0.1` / `19-vectorchord1.5.0` / `valkey:9` digests in `config/images.json` (advisory Trivy scan on PR). `immich-postgres` keeps minimal entrypoint capabilities (`CHOWN`, `DAC_OVERRIDE`, `FOWNER`, `SETGID`, `SETUID`). With VA-API enabled, `immich-server` can access `/dev/dri/renderD128`. Kept `enable = false` by default until bare-metal deploy. |

Limits that apply to all apps:

- **HTTPS out is a way to send data out.** The firewall cannot limit it to named sites, because their addresses change. Give an app internet access only if it needs it.
- **DNS is also a way to send data out**, for each app that has internet access.
- **All containers share the kernel of the host.** A kernel problem can break the isolation, so host updates are part of the protection.
- **Host processes can open all web UIs on loopback.** Thus each app must require sign-in.

## How to verify

Extend `vm-torrent-vpn` and `vm-bazarr` with offline containers and the real networks:

1. Each path in the table connects.
2. Each app fails to open each app that is not in its list, by container address, by its own gateway, and by the gateways of other apps. Count packets before the filters, as ADR 0014 does, so a missing route cannot give a false pass.
3. Use test listeners, not the real apps, to prove a path. The pinned Radarr 5.28.0 and Lidarr 2.14.5 cannot sign in to qBittorrent 5.3.2, and the cause is not the network.
4. An unlisted port on a permitted destination fails, and the reverse direction fails unless it is in the table.
5. A port published on a host address stays closed to other containers.
6. With one app disabled, its network and sockets do not exist.
7. Stop the firewall. Each app on a managed bridge and each proxy socket must stop. If the firewall fails to load, they must stay stopped. Start the firewall again. Apps with automatic startup and their paths must return. VPN control sockets return only when the VPN is active.
8. Each app resolves the names of its permitted destinations, and no other app names.

## Implementation steps

Each step is one issue, and each needs an independent security review.

1. **Built** in [app-networks.nix](../../modules/app-networks.nix), with the test [vm-app-networks.nix](../../tests/vm-app-networks.nix). Add the shared network list and the check for an explicit network. Move Jellyfin and Navidrome to their own bridges, which need no paths.
2. **Built.** Move Prowlarr and the managers to their own bridges, with sockets. Remove the two old bridges, and update ADR 0005 and ADR 0014.
3. **Built.** Move Bazarr to its own bridge, with the two paths and TCP 443. Remove the old Bazarr option from the torrent stack.
4. **Built (`homelab-4te.2`, `homelab-4te.3`).** Immich uses its own UI bridge (`immich-ui`, isolated by default) and internal database bridge (`immich-internal`, `internal = true`, `dns_enabled = false`), with no shared network to any other app.

Do steps 1 to 3 before more apps are enabled.

## Owner decision

On 2026-12-25 the owner approved one bridge for each app, with host sockets for the paths in the table. The alternative was one bridge for each pair: it has no proxies, but it opens all ports in both directions between the two apps.
