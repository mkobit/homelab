# ADR 0014: Loopback TCP bridge for torrent and `*arr` control plane

- Status: Proposed (awaiting human approval in `homelab-t19`). Nothing in the design below is built, except where the text says so.
- Related rules: `BR-01`, `BR-02`, `BR-03`
- Related issues: `homelab-rw8.12` (blocks `homelab-rw8.13`), `homelab-4u6` (implementation), `homelab-rw8.5`
- Related ADRs: [ADR 0003](0003-networking-and-access.md), [ADR 0005](0005-network-security-verification.md)

## Context

[modules/vpn-netns.nix](../../modules/vpn-netns.nix) and [modules/torrent-stack.nix](../../modules/torrent-stack.nix) isolate `qbittorrent` (`:8080`) inside `netns/vpn` (`--network=ns:/run/netns/vpn`).
`prowlarr` (`:9696`) runs outside the VPN by default. This placement is Accepted (`homelab-rw8.20`). With `useVpnNamespace = true`, it also runs in `netns/vpn`.
Services in the namespace expose control proxies only on Unix domain sockets:

- `qbt-control-proxy.socket` at `/run/qbt-control/webui.sock` (`0660`, group `qbt-ctrl`)
- `prowlarr-control-proxy.socket` at `/run/prowlarr-control/webui.sock` (`0660`, group `qbt-ctrl`), only in VPN mode

Two consumers cannot use these Unix sockets:

1. **`*arr` containers (`radarr`, `sonarr`, `lidarr`)**: They speak TCP only and do not mount the sockets. From inside a bridged container, they also cannot connect to host `127.0.0.1`.
2. **Tailscale sidecars (`homelab-rw8.13`)**: [modules/tailscale-sidecar.nix](../../modules/tailscale-sidecar.nix) runs on the host and proxies `tailscale serve` to `http://127.0.0.1:<port>` (`upstreamHost = "127.0.0.1"`).

## Options considered

### Option A: Dual-endpoint `systemd-socket-proxyd` (`127.0.0.1` + `--internal` Podman control bridge `10.89.98.0/29`) (Selected)

Extend the existing `systemd-socket-proxyd` pattern (`NetworkNamespacePath = "/run/netns/vpn"`) with TCP socket listeners:

1. **Host loopback TCP**:
   - Bind `qbt-control-tcp-proxy.socket` to `127.0.0.1:8080`. In Prowlarr VPN mode, also bind `prowlarr-control-tcp-proxy.socket` to `127.0.0.1:9696`.
   - These listeners serve the Tailscale sidecars and admin `ssh -L` tunnels.
   - Keep the Unix sockets for existing host-local consumers and [tests/vm-security.nix](../../tests/vm-security.nix).
2. **`--internal` Podman control bridge (`podman-arr-ctrl`, `10.89.98.0/29`)**:
   - Use gateway `10.89.98.1` and a stable Linux interface name, `br-arr-ctrl` ([`--interface-name`](https://docs.podman.io/en/latest/markdown/podman-network-create.1.html#interface-name-name)). The bridge has no default route and no NAT.
   - If the Podman network exists, compare its interface name, subnet, gateway, and internal setting with the declared values. Fail setup if they differ.
   - Attach only `radarr`, `sonarr`, and `lidarr`. Never attach `qbittorrent`, `prowlarr`, `jellyfin`, `immich`, `navidrome`, `lanIf`, or `tailscale0`.
   - Bind `arr-ctrl-qbt-proxy.socket` to `10.89.98.1:8080`. In Prowlarr VPN mode, also bind `arr-ctrl-prowlarr-proxy.socket` to `10.89.98.1:9696`. Use `FreeBind = true` on both.
   - Set the `*arr` download-client URL to `http://10.89.98.1:8080`. The indexer URL is `http://prowlarr:9696` by default, or `http://10.89.98.1:9696` in Prowlarr VPN mode.

### Egress bridge for Prowlarr and the `*arr` apps

Create the DNS-enabled `podman-arr` bridge from [ADR 0005](0005-network-security-verification.md#control-plane-isolation-for-arr-and-prowlarr) with a stable Linux interface name. Attach `radarr`, `sonarr`, `lidarr`, and non-VPN `prowlarr`.

- The managers use the container name `prowlarr` on this bridge, so Prowlarr must listen on its bridge address.
- Permit DNS from this bridge to its gateway in both `input` chains. Without this rule, name lookup fails.
- Permit only TCP 443 to the WAN, and use encrypted DNS on the host. Drop private, CGNAT, and link-local destinations. The present media bridge rules permit all WAN ports, so the port limit is a new rule.
- Keep the host port of Prowlarr on `127.0.0.1` for admin access and future sidecars.

In Prowlarr VPN mode, attach Prowlarr only to the VPN namespace and bind it to namespace loopback. Apply the bind setting for the selected mode to an existing configuration also.

### VPN lifecycle and readiness

- Start and stop the host-side control sockets with `wg-netns.service` (`BindsTo=`, `PartOf=`, and `After=`). Use `DefaultDependencies=no` to prevent an ordering cycle with `sockets.target`, and add `Before=` and `Conflicts=` for `shutdown.target`. [systemd socket dependencies](https://www.freedesktop.org/software/systemd/man/latest/systemd.socket.html#Default%20Dependencies).
- Start the proxy services by socket activation with `Requisite=` and `After=`, so that a connection cannot start a stopped VPN. A stop must also close active streams. The leak check must not start a stopped VPN. [systemd unit dependencies](https://www.freedesktop.org/software/systemd/man/latest/systemd.unit.html#Requisite=).
- **Readiness change**: Today, `wg-netns.service` needs a WireGuard handshake before it is ready, so qBittorrent does not start without a VPN peer. This design proposes that readiness means verified fail-closed isolation. Before dependent services start, make sure that:
  - The namespace contains only loopback and the WireGuard interface, and the IPv4 default route uses WireGuard.
  - IPv6 and router advertisements are off, and DNS uses the tunnel.
  - The output policy drops all traffic except loopback and IPv4 through WireGuard.

  Without a handshake, tunnel egress then fails, but local control works. The external IP check stays separate. If the owner rejects this change, keep the handshake check.

### Option B: Pod-local `socat` ambassador container

Keep `systemd-socket-proxyd` on `127.0.0.1` + `/run/*-control/webui.sock`, place `*arr` containers in a shared Podman pod, and run a pinned `socat` container that mounts `/run/*-control/webui.sock` and forwards pod-local `127.0.0.1:<port>` to the Unix socket.

Rejected as primary because it introduces an extra OCI image to pin and maintain ([ADR 0013](0013-supply-chain-security.md)), couples `*arr` container lifecycles into one pod, and requires container UID/GID alignment with `qbt-ctrl` (`0660`).

## Security invariants (`BR-01`, `BR-02`, `BR-03`)

1. **Zero `0.0.0.0` or LAN/WAN exposure (`BR-01`)**:
   - All `.socket` units bind explicitly to `127.0.0.1:<port>` or `10.89.98.1:<port>`.
   - Container `ports` on `prowlarr` (outside the VPN), `radarr`, `sonarr`, `lidarr`, and `bazarr` remain `"127.0.0.1:${port}:${port}"`.
   - [modules/firewall.nix](../../modules/firewall.nix) keeps `iifname != "lo" ip daddr 127.0.0.0/8 drop` and `iifname != { "lo", "tailscale0" } ct status dnat drop`.
   - Both active `input` chains (`networking.firewall.extraInputRules` and `homelab-fw`) accept the bridge listeners only for `iifname "br-arr-ctrl" ip saddr 10.89.98.0/29 ip daddr 10.89.98.1 tcp dport <enabled proxy ports>`. Drop other traffic to those listeners before any broader accept.
   - `homelab-fw` `forward` drops all routed traffic into and out of `br-arr-ctrl` before any broader accept, which includes established traffic.
2. **Zero non-VPN path for torrent traffic (`BR-02`)**:
   - `qbittorrent` and VPN-mode `prowlarr` remain `--network=ns:/run/netns/vpn` with `BindsTo = [ "wg-netns.service" ]`.
   - `systemd-socket-proxyd` inherits the host listening socket and relays TCP streams to namespace loopback. No veth pair or IP route connects `netns/vpn` to the host or a bridge.
   - A stop of `wg-netns.service` closes each VPN control listener and active stream, stops the VPN workloads, and removes the tunnel.
3. **Required authentication (`SEC-06`)**:
   - Bind qBittorrent and VPN-mode Prowlarr only to namespace loopback, also with an existing configuration.
   - `systemd-socket-proxyd` connects from `127.0.0.1` inside `netns/vpn`. Set `WebUI\LocalHostAuth=true` and `WebUI\AuthSubnetWhitelistEnabled=false` in qBittorrent so proxied clients must authenticate. Store credentials via SOPS (`BR-03`). [qBittorrent 5.1.0 preferences](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.0/src/base/preferences.cpp#L717-L733), [WebUI authentication logic](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.0/src/webui/webapplication.cpp#L698-L705).
   - Require authentication in Prowlarr, which includes its API.
   - The TCP listeners on `127.0.0.1` let any local process open a connection. Today, the qBittorrent socket is limited to root and the `qbt-ctrl` group. Approval in `homelab-t19` includes this change.

## Security gate review checklist

- [ ] Confirm `ListenStream = "127.0.0.1:8080"` / `"127.0.0.1:9696"` and `"10.89.98.1:8080"` / `"10.89.98.1:9696"` satisfy `BR-01` and [scripts/ci/check-policy-invariants.sh](../../scripts/ci/check-policy-invariants.sh).
- [ ] Confirm `FreeBind = true` on `10.89.98.1` sockets does not widen bind scope beyond `10.89.98.1`.
- [ ] From an allowed client, verify the running qBittorrent returns HTTP 403 for a protected read-only API request without a session and succeeds for the same request with a valid session. Check `127.0.0.1:8080`, `10.89.98.1:8080`, and `/run/qbt-control/webui.sock`. [qBittorrent 5.1.0 API authorization](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.0/src/webui/webapplication.cpp#L323-L327).
- [ ] With the listeners active, test access from a manager container and from the host. Verify that LAN, WAN, Tailscale, and other bridges cannot reach the bridge listeners. Give each negative test client a route, so that the traffic reaches the firewall.
- [ ] Verify startup, refusal on failed isolation checks, and zero non-VPN egress without a handshake.
- [ ] Stop WireGuard during an active proxy stream. Verify that the workload, listeners, and stream stop, and that a new connection does not start WireGuard.
- [ ] Verify that the managers reach default-mode Prowlarr by name, that its egress is limited, and that VPN mode works.
- [ ] Extend the existing tests [vm-torrent-vpn.nix](../../tests/vm-torrent-vpn.nix) and [vm-security.nix](../../tests/vm-security.nix) for these checks.
