# ADR 0014: Loopback TCP bridge for torrent and `*arr` control plane

- Status: Proposed (awaiting Security gate review for `homelab-rw8.12`)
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

Extend the existing `systemd-socket-proxyd` pattern (`NetworkNamespacePath = "/run/netns/vpn"`, `BindsTo = [ "wg-netns.service" ]`) with TCP socket listeners:

1. **Host loopback TCP (`127.0.0.1:8080`, `127.0.0.1:9696`)**:
   - Bind `qbt-control-tcp-proxy.socket` to `127.0.0.1:8080` and `prowlarr-control-tcp-proxy.socket` to `127.0.0.1:9696` (when `prowlarr.useVpnNamespace = true`).
   - Serves [modules/tailscale-sidecar.nix](../../modules/tailscale-sidecar.nix) (`upstreamHost = "127.0.0.1"`) and admin `ssh -L` tunnels directly.
   - Retain `/run/qbt-control/webui.sock` and `/run/prowlarr-control/webui.sock` for existing host-local consumers and [tests/vm-security.nix](../../tests/vm-security.nix).
2. **`--internal` Podman control bridge (`podman-arr-ctrl`, `10.89.98.0/29`)**:
   - Create an `--internal` Podman bridge network `podman-arr-ctrl` (`10.89.98.0/29`, gateway `10.89.98.1`, no default route, no NAT/WAN egress), matching [ADR 0005](0005-network-security-verification.md).
   - Attach `radarr`, `sonarr`, and `lidarr` to `podman-arr-ctrl` (and to `podman-arr` for outbound `tcp:443` metadata lookups).
   - Never attach `qbittorrent`, `jellyfin`, `immich`, `navidrome`, `lanIf`, or `tailscale0` to `podman-arr-ctrl`.
   - Bind `arr-ctrl-qbt-proxy.socket` to `10.89.98.1:8080` (with `FreeBind = true` and `BindsTo = [ "wg-netns.service" ]`) and `arr-ctrl-prowlarr-proxy.socket` to `10.89.98.1:9696` (when `prowlarr.useVpnNamespace = true`).
   - Configure `*arr` download-client and indexer URLs to `http://10.89.98.1:8080` and `http://10.89.98.1:9696` (or `http://prowlarr:9696` on `podman-arr` when `prowlarr.useVpnNamespace = false`).

### Option B: Pod-local `socat` ambassador container

Keep `systemd-socket-proxyd` on `127.0.0.1` + `/run/*-control/webui.sock`, place `*arr` containers in a shared Podman pod, and run a pinned `socat` container that mounts `/run/*-control/webui.sock` and forwards pod-local `127.0.0.1:<port>` to the Unix socket.

Rejected as primary because it introduces an extra OCI image to pin and maintain ([ADR 0013](0013-supply-chain-security.md)), couples `*arr` container lifecycles into one pod, and requires container UID/GID alignment with `qbt-ctrl` (`0660`).

## Security invariants (`BR-01`, `BR-02`, `BR-03`)

1. **Zero `0.0.0.0` or LAN/WAN exposure (`BR-01`)**:
   - All `.socket` units bind explicitly to `127.0.0.1:<port>` or `10.89.98.1:<port>`.
   - Container `ports` on `radarr`, `sonarr`, `lidarr`, and `bazarr` remain `"127.0.0.1:${port}:${port}"`.
   - [modules/firewall.nix](../../modules/firewall.nix) keeps `iifname != "lo" ip daddr 127.0.0.0/8 drop` and `iifname != { "lo", "tailscale0" } ct status dnat drop`.
   - `homelab-fw` `input` allows `iifname "podman-arr-ctrl" ip saddr 10.89.98.0/29 ip daddr 10.89.98.1 tcp dport { 8080, 9696 } accept` only; `forward` drops traffic from `podman-arr-ctrl` to `lanIf`, `wanIf`, and other bridges.
2. **Zero non-VPN path for torrent traffic (`BR-02`)**:
   - `qbittorrent` and VPN-isolated `prowlarr` remain `--network=ns:/run/netns/vpn` with `BindsTo = [ "wg-netns.service" ]`.
   - `systemd-socket-proxyd` passes only the accepted stream file descriptor across the namespace boundary; no veth pair, IP route, or `ip_forward` connects `netns/vpn` to the host or `podman-arr-ctrl`.
   - Stopping `wg-netns.service` stops all `*-proxy.service` units and drops `netns/vpn` traffic.
3. **Required localhost authentication (`SEC-06`)**
   - `systemd-socket-proxyd` connects from `127.0.0.1` inside `netns/vpn`. Set `WebUI\LocalHostAuth=true` and `WebUI\AuthSubnetWhitelistEnabled=false` in qBittorrent so proxied clients must authenticate. Store credentials via SOPS (`BR-03`). [qBittorrent 5.1.0 preferences](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.0/src/base/preferences.cpp#L717-L733), [WebUI authentication logic](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.0/src/webui/webapplication.cpp#L698-L705).

## Security gate review checklist

- [ ] Confirm `ListenStream = "127.0.0.1:8080"` / `"127.0.0.1:9696"` and `"10.89.98.1:8080"` / `"10.89.98.1:9696"` satisfy `BR-01` and [scripts/ci/check-policy-invariants.sh](../../scripts/ci/check-policy-invariants.sh).
- [ ] Confirm `podman-arr-ctrl` (`--internal`, `10.89.98.0/29`) `nftables` `input` and `forward` rules in [modules/firewall.nix](../../modules/firewall.nix) block LAN/WAN/other-bridge access to `10.89.98.1:{8080,9696}`.
- [ ] Confirm `FreeBind = true` on `10.89.98.1` sockets does not widen bind scope beyond `10.89.98.1`.
- [ ] From an allowed client, verify the running qBittorrent returns HTTP 403 for a protected read-only API request without a session and succeeds for the same request with a valid session. Check `127.0.0.1:8080`, `10.89.98.1:8080`, and `/run/qbt-control/webui.sock`. [qBittorrent 5.1.0 API authorization](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.0/src/webui/webapplication.cpp#L323-L327).
- [ ] Confirm `tests/vm-torrent-vpn.nix` and `tests/vm-security.nix` assertions to add on implementation: `*arr` reachability to `10.89.98.1:8080`, `127.0.0.1:8080` reachability for `tailscale-sidecar`, LAN rejection of `10.89.98.1:8080`, and teardown on `systemctl stop wg-netns.service`.
