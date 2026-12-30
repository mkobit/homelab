# NixOS modules

## Overview

Each file is one NixOS module. [The NAS host](../hosts/nas/README.md) imports most of them. [flake.nix](../flake.nix) adds the firewall module.

## Interface

| Module | Options or effect | Citation |
| --- | --- | --- |
| App credentials | `homelab.appCredentials.*`, off by default. See [App credentials](../docs/app-credentials.md) | [modules/app-credentials.nix:options.homelab.appCredentials] |
| App networks | `homelab.appNetworks.*`, one bridge for each app and the paths between apps | [modules/app-networks.nix:options.homelab.appNetworks] |
| Backups | `homelab.backups.*`, on by default | [modules/backups.nix:options.homelab.backups] |
| Bazarr | `homelab.bazarr.*`, loopback port 6767 | [modules/bazarr.nix:options.homelab.bazarr] |
| Firewall | `homelab.firewall.*`, `nftables` table `homelab-fw` | [modules/firewall.nix:options.homelab.firewall] [modules/firewall.nix:homelab-fw] |
| Jellyfin | `homelab.jellyfin.*`, loopback port 8096, optional LAN access | [modules/jellyfin.nix:options.homelab.jellyfin] |
| Navidrome | `homelab.navidrome.*`, loopback port 4533 | [modules/navidrome.nix:options.homelab.navidrome] |
| OCI policy | Assertions on all OCI containers, no options | [modules/oci-policy.nix:ociImage.isPinned] |
| Secrets | `homelab.secrets.*` for `sops-nix`, on by default | [modules/secrets.nix:options.homelab.secrets] |
| ZFS storage | `sanoid` snapshots and conditional `disko` layout | [modules/storage-zfs.nix:services.sanoid] [modules/storage-zfs.nix:disko.devices] |
| Tailscale | Host daemon and key-expiry timer | [modules/tailscale.nix:services.tailscale] |
| Tailscale sidecars | `homelab.tailscaleSidecars.<name>` | [modules/tailscale-sidecar.nix:options.homelab.tailscaleSidecars] |
| Torrent stack | `homelab.torrentStack.*` containers | [modules/torrent-stack.nix:options.homelab.torrentStack] |
| VPN namespace | `homelab.vpnNetns.*` WireGuard namespace | [modules/vpn-netns.nix:options.homelab.vpnNetns] |

The flake exports only some of these as `nixosModules`. It does not export the secrets, ZFS storage, or VPN namespace modules. [flake.nix:nixosModules]

## Invariants

- Bazarr and Jellyfin reject a listen address other than `127.0.0.1`. [modules/bazarr.nix:listenAddress] [modules/jellyfin.nix:listenAddress]
- Jellyfin LAN access is off by default. It needs a private IPv4 address, an interface in `lanInterfaces`, and private source ranges. [modules/jellyfin.nix:lanAccess]
- The firewall opens one LAN TCP port, and only for Jellyfin LAN access. [modules/firewall.nix:jellyfinLanInputRule]
- Sidecar upstreams must be `127.0.0.1`, have at least one `tag:` value, and use unique host names. [modules/tailscale-sidecar.nix:upstreamHost] [modules/tailscale-sidecar.nix:enabledHostnames]
- `tailscale0` must not be a trusted interface. [modules/tailscale.nix:trustedInterfaces]
- The input and forward chains in `homelab-fw` use policy `drop`. [modules/firewall.nix:policy drop]
- The Bazarr sidecar tags must be exactly `tag:admin-apps`. [modules/bazarr.nix:tag:admin-apps]
- Jellyfin state directories must not overlap the media root, and AV1 decode must stay off with VA-API. [modules/jellyfin.nix:pathsOverlap] [modules/jellyfin.nix:enableAv1Decode]
- Libraries are read-only in Jellyfin. [modules/jellyfin.nix:librarySubdirs]
- Navidrome has a fixed `127.0.0.1` binding, a read-only music mount, no capabilities, and the fixed sidecar tag `tag:music`. [modules/navidrome.nix:containers.navidrome] [modules/navidrome.nix:tag:music]
- A host without Immich must set `homelab.backups.prepare.postgresql = false`, or the prepare step fails. [modules/backups.nix:postgresql]
- Backup jobs must have no `pruneOpts`, must not list replaceable media roots, must include the staged path of each dataset in `zfsDatasets`, must list each parent dataset before its children with no duplicate staged path, and must set exactly one of `repository` or `repositoryFile`. [modules/backups.nix:pruneOpts] [modules/backups.nix:forbiddenRoots] [modules/backups.nix:stagedDatasets] [modules/backups.nix:stagedPathsAreVisible] [modules/backups.nix:repositoryFile]
- The VPN namespace needs a config file, addresses, and DNS servers other than `127.0.0.53`. [modules/vpn-netns.nix:assertions]
- qBittorrent and VPN-mode Prowlarr need `homelab.vpnNetns.enable`. [modules/torrent-stack.nix:vpnNeeded]
- Prowlarr runs outside the VPN by default and publishes on loopback port 9696. Set `prowlarr.useVpnNamespace` to run it in the VPN namespace. [modules/torrent-stack.nix:useVpnNamespace]
- Only Radarr, Sonarr, and Lidarr have a path to qBittorrent. Prowlarr must not get one. In VPN mode, Prowlarr shares the namespace with qBittorrent, so these two apps can open each other. [modules/app-networks.nix:qbittorrent]
- Containers on an `httpsBridges` bridge can reach only the gateway DNS server and TCP 443 on public IPv4 addresses. Traffic of an `isolatedBridges` bridge is never routed. [modules/firewall.nix:httpsBridgeForwardRules] [modules/firewall.nix:isolatedBridgeForwardRules]
- Prowlarr, Radarr, Sonarr, and Lidarr always require a sign-in, also for local addresses, after you set the sign-in method. [modules/torrent-stack.nix:__AUTH__REQUIRED]
- `homelab-fw` allows Tailscale ingress only on TCP 22 and 443 and ICMP. [modules/firewall.nix:tailscaleInputRules]
- UDP 41641 is open on all interfaces while `lanInterfaces` is empty and `wanInterfaces` is empty. [modules/firewall.nix:lanUdp41641Rule]
- Forwarded traffic from a VPN bridge is dropped, except UDP to the set VPN endpoints. [modules/firewall.nix:vpnEndpointForwardRules] [modules/firewall.nix:vpnBridgeInterfaces]
- Two data devices give a `mirror`; three or more give `raidz1`. [modules/storage-zfs.nix:poolMode]
- Each container needs a named network or a network namespace. An app in `homelab.appNetworks.apps` must use only its own network. The check does not stop two other containers from sharing a network. [modules/app-networks.nix:hasOwnNetwork]
- An app can open another app only if `homelab.appNetworks.paths` lists the pair and both apps are enabled. [modules/app-networks.nix:activePaths]
- The app, control, and LAN sockets listen only while `nftables.service` is active. [modules/app-networks.nix:bindsTo] [modules/vpn-netns.nix:nftables.service] [modules/jellyfin.nix:nftables.service]
- A deployment starts a new socket, but it does not apply a changed port or bridge number to a socket that runs. Restart that socket. [modules/app-networks.nix:sockets.target]
- With `homelab.appCredentials`, a Tailscale sidecar and the Jellyfin LAN socket open only after the setup unit of their app is successful. qBittorrent and Bazarr start only after their sign-in settings are written. [modules/app-credentials.nix:sidecarUnits] [modules/app-credentials.nix:prepareUnit]
- With `homelab.appCredentials`, each enabled app must have a setup method. [modules/app-credentials.nix:methods]
- Radarr, Sonarr, Lidarr, Prowlarr, Bazarr, and qBittorrent run as `puid`, with no root user, no capabilities, a read-only system, and a memory limit. They cannot change the owner of a file, so `puid` must own the config folders and be able to use the media folders. After a restore or a change of `puid`, run `chown -R` on the config folders. NixOS reserves the number with a locked account. [lib/linuxserver.nix:--read-only] [modules/torrent-stack.nix:limits] [modules/bazarr.nix:linuxserver.nix]
- Containers must use pinned images. [modules/oci-policy.nix:assertions]

## Side effects

- App credentials: before or after each start of an app, a oneshot unit gives it the administrator and the API key from `/run/secrets/apps`. [modules/app-credentials.nix:LoadCredential]
- VPN namespace: creates the namespace, writes its `resolv.conf`, disables IPv6, loads an output killswitch, blocks VPN peers from the web UI ports, creates the WireGuard link, and checks for a handshake. [modules/vpn-netns.nix:netnsUpScript] [modules/vpn-netns.nix:vpn-ns-killswitch] [modules/vpn-netns.nix:wgVerifyScript]
- VPN namespace: for each entry in `controlProxy.ports`, a systemd socket on loopback connects to the web UI in the namespace. The sockets close when the VPN stops, and a connection cannot start the VPN. [modules/vpn-netns.nix:controlProxy] [modules/vpn-netns.nix:requisite]
- App networks: writes one Podman network file for each app, and one socket and proxy for each path. [modules/app-networks.nix:networkFile] [modules/app-networks.nix:pathUnit]
- Torrent stack: creates the config folder of each app with `tmpfiles.rules`. It creates missing media folders in `torrent-stack-media-dirs.service` only after checking that the data pool and media mount points are mounted. [modules/torrent-stack.nix:tmpfiles.rules] [modules/torrent-stack.nix:torrent-stack-media-dirs]
- Torrent stack: starts containers that write to the download and media directories. Radarr, Sonarr, and Lidarr can mount downloads read-only with `readOnlyDownloads`. [modules/torrent-stack.nix:mkArrContainer] [modules/torrent-stack.nix:readOnlyDownloads]
- ZFS storage: `sanoid` creates and prunes snapshots. [modules/storage-zfs.nix:autoprune]
- Torrent stack: when a service uses the VPN and `leakCheck.enable` is on, runs a periodic external IP check. The check calls `ipCheckUrl` from the host and from the namespace. [modules/torrent-stack.nix:vpn-ip-leak-check]
- Firewall: sets `net.ipv4.ip_forward` and `route_localnet` kernel values. [modules/firewall.nix:boot.kernel.sysctl]
- Jellyfin LAN access: a systemd socket on the LAN address forwards to the loopback port. [modules/jellyfin.nix:jellyfin-lan]
- Sidecars: each one runs a userspace `tailscaled`, keeps state under `/var/lib`, and can run `tailscale up` and `tailscale serve`. [modules/tailscale-sidecar.nix:mkServeScript]
- Sidecars: if a node is not authenticated, the serve unit skips `tailscale serve` and exits successfully. [modules/tailscale-sidecar.nix:BackendState]
- Backups: the prepare command first checks that each dataset in `requiredMounts` is mounted and that live paths are on the data pool. If not, the backup fails and no service stops. [modules/backups.nix:requiredMounts] [modules/backups.nix:mountCheck]
- ZFS storage: when `dataPoolMountpoint` is set, NixOS imports the data pool at boot. [modules/storage-zfs.nix:extraPools]
- Backups: the prepare command stops the application service, dumps the database, makes the snapshots of `zfsDatasets`, and starts the service again. The service also starts again if a step fails. [modules/backups.nix:backupPrepareCommand]
- Backups: before it stops the service, the prepare command dumps each database in `sqliteBackups` and checks its integrity. A failed check, an empty database, or a missing database that has a dump stops the backup. A database that never existed gives a warning. New dumps are readable only by root. [modules/backups.nix:sqliteDump]
- Backups with `zfsDatasets`: read-only mounts of the snapshots go under `stagingRoot` (mode `0700`), and the default `paths` use them instead of the live files. The unit runs without `PrivateTmp` so that `restic` can see the mounts. The cleanup command removes the mounts and snapshots. [modules/backups.nix:stagedPath] [modules/backups.nix:PrivateTmp] [modules/backups.nix:cleanupScript]
- ZFS storage: when device options are set, `disko` definitions describe the disk partitions and the pool. [modules/storage-zfs.nix:disko.devices]
- Bazarr, Jellyfin, and Navidrome create state directories. Bazarr also writes a `.nobackup` marker. [modules/bazarr.nix:.nobackup] [modules/jellyfin.nix:stateDirectoryRule] [modules/navidrome.nix:tmpfiles.rules]
- The OCI policy empties the short-name registry search list and turns off short-name aliases. [modules/oci-policy.nix:unqualified-search-registries] [modules/oci-policy.nix:shortnames]

## Verification

- Run: `nix flake check`
- VM tests are in [flake.nix](../flake.nix) as `checks.x86_64-linux.vm-*`.
