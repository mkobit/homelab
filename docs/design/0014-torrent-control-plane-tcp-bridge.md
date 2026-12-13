# ADR 0014: Loopback TCP bridge for torrent and `*arr` control plane

- Status: Proposed (awaiting human approval in `homelab-t19`)
- Related rules: `BR-01`, `BR-02`, `BR-03`
- Related issues: `homelab-rw8.12` (blocks `homelab-rw8.13`), `homelab-rw8.5`
- Related ADRs: [ADR 0003](0003-networking-and-access.md), [ADR 0005](0005-network-security-verification.md)

## Context

[modules/vpn-netns.nix](../../modules/vpn-netns.nix) and [modules/torrent-stack.nix](../../modules/torrent-stack.nix) isolate `qbittorrent` (`:8080`) and `prowlarr` (`:9696`, when `useVpnNamespace = true`) inside `netns/vpn` (`--network=ns:/run/netns/vpn`).
Both services currently expose control proxies only on Unix domain sockets:

- `qbt-control-proxy.socket` at `/run/qbt-control/webui.sock` (`0660`, group `qbt-ctrl`)
- `prowlarr-control-proxy.socket` at `/run/prowlarr-control/webui.sock` (`0660`, group `qbt-ctrl`)

Two consumers cannot use these Unix sockets:

1. **`*arr` containers (`radarr`, `sonarr`, `lidarr`)**: `mkArrContainer` in [modules/torrent-stack.nix](../../modules/torrent-stack.nix) mounts only `/config`, `/data/<mediaSubdir>`, and `/data/downloads`.
   Sonarr, Radarr, and Lidarr speak TCP only and cannot connect to Unix domain sockets or to host `127.0.0.1` from inside a bridged container namespace.
2. **Tailscale sidecars (`homelab-rw8.13`)**: [modules/tailscale-sidecar.nix](../../modules/tailscale-sidecar.nix) runs on the host and proxies `tailscale serve` to `http://127.0.0.1:<port>` (`upstreamHost = "127.0.0.1"`).

## Options considered

### Option A: Dual-endpoint `systemd-socket-proxyd` (`127.0.0.1` + `--internal` Podman control bridge `10.89.98.0/29`) (Selected)

Extend the existing `systemd-socket-proxyd` pattern (`NetworkNamespacePath = "/run/netns/vpn"`) with TCP socket listeners governed by the lifecycle below:

1. **Host loopback TCP (`127.0.0.1:8080`, `127.0.0.1:9696`)**:
   - Bind `qbt-control-tcp-proxy.socket` to `127.0.0.1:8080` and `prowlarr-control-tcp-proxy.socket` to `127.0.0.1:9696` (when `prowlarr.useVpnNamespace = true`).
   - Serves [modules/tailscale-sidecar.nix](../../modules/tailscale-sidecar.nix) (`upstreamHost = "127.0.0.1"`) and admin `ssh -L` tunnels directly.
   - Retain `/run/qbt-control/webui.sock` and `/run/prowlarr-control/webui.sock` for existing host-local consumers and [tests/vm-security.nix](../../tests/vm-security.nix).
2. **`--internal` Podman control bridge (`podman-arr-ctrl`, `10.89.98.0/29`)**:
   - Create an `--internal` Podman bridge network `podman-arr-ctrl` (`10.89.98.0/29`, gateway `10.89.98.1`, Linux interface `br-arr-ctrl` set with `--interface-name=br-arr-ctrl`, no default route, no NAT/WAN egress), matching [ADR 0005](0005-network-security-verification.md).
   - Attach `radarr`, `sonarr`, and `lidarr` to `podman-arr-ctrl` (and to `podman-arr` for outbound `tcp:443` metadata lookups).
   - Never attach `qbittorrent`, `prowlarr`, `jellyfin`, `immich`, `navidrome`, `lanIf`, or `tailscale0` to `podman-arr-ctrl`.
   - Bind `arr-ctrl-qbt-proxy.socket` to `10.89.98.1:8080` (with `FreeBind = true` on both bridge listeners) and `arr-ctrl-prowlarr-proxy.socket` to `10.89.98.1:9696` (when `prowlarr.useVpnNamespace = true`).
   - Configure `*arr` download-client and indexer URLs to `http://10.89.98.1:8080` and `http://10.89.98.1:9696` (or `http://prowlarr:9696` on `podman-arr` when `prowlarr.useVpnNamespace = false`).

   - Validate the interface name, subnet, gateway, and internal setting on a pre-existing Podman network before using it. Fail setup if it differs from the declared network. [Podman network creation](https://docs.podman.io/en/latest/markdown/podman-network-create.1.html#interface-name-name).

### VPN lifecycle and readiness

- Start enabled VPN workloads and their host-side Unix and TCP sockets from `wg-netns.service`. Order them after the WireGuard service and bind their lifecycle to it with `BindsTo=` and `PartOf=`. Use `DefaultDependencies=no` on these socket units to avoid an ordering cycle with `sockets.target`. Explicitly order them before and conflict them with `shutdown.target`. [systemd socket dependencies](https://www.freedesktop.org/software/systemd/man/latest/systemd.socket.html#Automatic%20Dependencies).
- Start the proxy services by socket activation. Use `Requisite=` and `After=` on the corresponding socket and VPN units so an incoming connection cannot start an inactive VPN, including during teardown. Propagate stops from the socket and VPN to the proxy so it closes inherited descriptors and active connections. Keep automatic jobs, including the leak check, from pulling in a stopped VPN. [systemd unit dependencies](https://www.freedesktop.org/software/systemd/man/latest/systemd.unit.html#Requisite=).
- For SEC-06, readiness means verified fail-closed isolation. Before dependent services start, verify that the namespace has only loopback and the configured WireGuard interface, that WireGuard is up and carries the IPv4 default route, that IPv6 and router advertisements are disabled, that DNS uses the tunnel, and that the output policy drops everything except loopback and IPv4 through WireGuard. Fail startup if verification fails. A missing handshake leaves tunnel egress unavailable and allows local control-plane access after isolation passes. Keep the separate exit-IP check for VPN connectivity. [WireGuard namespace integration](https://www.wireguard.com/netns/).
- Bind qBittorrent and VPN-mode Prowlarr only to namespace loopback, including when they reuse existing persistent configuration. The host TCP path permits any local process to open a connection. Require application authentication on all paths, including API authentication for Prowlarr, and retain the Unix socket permissions for consumers that use those paths. Human approval in `homelab-t19` includes acceptance of this host-local access change.

### Prowlarr placement

Set `useVpnNamespace = false` by default. In this mode, attach Prowlarr only to the DNS-enabled `podman-arr` egress bridge with the Podman name or alias `prowlarr`. Radarr, Sonarr, and Lidarr use `http://prowlarr:9696` there. Allow WAN TCP 443 and use host-managed encrypted DNS. Block forwarding to private, CGNAT, and link-local networks. Keep Prowlarr's host publication on `127.0.0.1` for admin access and future Tailscale sidecars. Prowlarr must listen on its container bridge address in this mode.

Allow explicit VPN opt-in for public indexers only. In that mode, attach Prowlarr only to the VPN namespace, set its persistent bind address to namespace loopback, and expose its Unix and TCP proxies. Apply the bind configuration for the selected mode on an existing deployment as well as a new one. [ADR 0005](0005-network-security-verification.md#control-plane-isolation-for-arr-and-prowlarr).

### Option B: Pod-local `socat` ambassador container

Keep `systemd-socket-proxyd` on `127.0.0.1` + `/run/*-control/webui.sock`, place `*arr` containers in a shared Podman pod, and run a pinned `socat` container that mounts `/run/*-control/webui.sock` and forwards pod-local `127.0.0.1:<port>` to the Unix socket.

Rejected as primary because it introduces an extra OCI image to pin and maintain ([ADR 0013](0013-supply-chain-security.md)), couples `*arr` container lifecycles into one pod, and requires container UID/GID alignment with `qbt-ctrl` (`0660`).

## Security invariants (`BR-01`, `BR-02`, `BR-03`)

1. **Zero `0.0.0.0` or LAN/WAN exposure (`BR-01`)**:
   - All `.socket` units bind explicitly to `127.0.0.1:<port>` or `10.89.98.1:<port>`.
   - Container `ports` on `radarr`, `sonarr`, `lidarr`, and `bazarr` remain `"127.0.0.1:${port}:${port}"`.
   - [modules/firewall.nix](../../modules/firewall.nix) keeps `iifname != "lo" ip daddr 127.0.0.0/8 drop` and `iifname != { "lo", "tailscale0" } ct status dnat drop`.
   - In both `networking.firewall.extraInputRules` and the `homelab-fw` input chain, allow the bridge listeners only for `iifname "br-arr-ctrl" ip saddr 10.89.98.0/29 ip daddr 10.89.98.1 tcp dport <enabled proxy ports>`. Drop other traffic to those listener addresses and ports before any broader accept in `homelab-fw`, including host access to the bridge address. Host clients use the separate loopback listeners.
   - Drop routed traffic into and out of `br-arr-ctrl` in `homelab-fw` forward before any broader accept, including established traffic.
2. **Zero non-VPN path for torrent traffic (`BR-02`)**:
   - `qbittorrent` and VPN-isolated `prowlarr` remain `--network=ns:/run/netns/vpn` with `BindsTo = [ "wg-netns.service" ]`.
   - `systemd-socket-proxyd` inherits the host listening socket descriptor and relays TCP streams to namespace loopback. The VPN namespace has no host or control-bridge veth or IP route.
   - Stopping `wg-netns.service` closes every VPN control listener and active proxy stream, stops VPN workloads, and removes the tunnel.
3. **Required localhost authentication (`SEC-06`)**
   - `systemd-socket-proxyd` connects from `127.0.0.1` inside `netns/vpn`. Set `WebUI\LocalHostAuth=true` and `WebUI\AuthSubnetWhitelistEnabled=false` in qBittorrent so proxied clients must authenticate. Store credentials via SOPS (`BR-03`). [qBittorrent 5.1.0 preferences](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.0/src/base/preferences.cpp#L717-L733), [WebUI authentication logic](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.0/src/webui/webapplication.cpp#L698-L705).

## Security gate review checklist

- [ ] Confirm `ListenStream = "127.0.0.1:8080"` / `"127.0.0.1:9696"` and `"10.89.98.1:8080"` / `"10.89.98.1:9696"` satisfy `BR-01` and [scripts/ci/check-policy-invariants.sh](../../scripts/ci/check-policy-invariants.sh).
- [ ] Confirm `podman-arr-ctrl` (`--internal`, `10.89.98.0/29`) `nftables` `input` and `forward` rules in [modules/firewall.nix](../../modules/firewall.nix) block LAN/WAN/other-bridge access to `10.89.98.1:{8080,9696}`.
- [ ] Confirm `FreeBind = true` on `10.89.98.1` sockets does not widen bind scope beyond `10.89.98.1`.
- [ ] From an allowed client, verify the running qBittorrent returns HTTP 403 for a protected read-only API request without a session and succeeds for the same request with a valid session. Check `127.0.0.1:8080`, `10.89.98.1:8080`, and `/run/qbt-control/webui.sock`. [qBittorrent 5.1.0 API authorization](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.0/src/webui/webapplication.cpp#L323-L327).
- [ ] With listeners active, test authorized container access through `br-arr-ctrl` and host access through `127.0.0.1`. Verify that LAN, WAN, Tailscale, and unrelated bridge paths cannot reach the bridge listeners. Give negative test clients an explicit route through the NAS and confirm the test traffic reaches the firewall.
- [ ] Verify bind addresses and authentication against the pinned applications with runtime credentials. Repeat after restart with persistent app configuration. Use simulated services for topology and lifecycle tests only.
- [ ] Verify cold boot and manual startup, refusal on failed isolation checks, local control access with no handshake and zero non-VPN egress, and successful VPN egress with a working peer. Inspect the namespace for loopback-only application listeners.
- [ ] Stop WireGuard with an active proxy stream. Verify workload, listener, and stream teardown. Attempt connections on all proxy paths and verify that WireGuard stays stopped. Verify that an explicit start and a restart restore access.
- [ ] Test default Prowlarr discovery and API access from `podman-arr`, host loopback publication, bounded egress, and the VPN opt-in paths. Cover the VPN and firewall assertions in [vm-torrent-vpn.nix](../../tests/vm-torrent-vpn.nix) and [vm-security.nix](../../tests/vm-security.nix).
