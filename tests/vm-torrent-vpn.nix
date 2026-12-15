# NixOS VM test for torrentStack systemd/netns wiring, BR-02 killswitch, and IP leak-check.
{
  pkgs,
  firewallModule ? ../modules/firewall.nix,
  vpnNetnsModule ? ../modules/vpn-netns.nix,
  torrentStackModule ? ../modules/torrent-stack.nix,
}:

pkgs.testers.runNixOSTest {
  name = "homelab-torrent-vpn";

  nodes = {
    nas =
      { lib, pkgs, ... }:
      {
        imports = [
          firewallModule
          vpnNetnsModule
          torrentStackModule
        ];

        virtualisation.vlans = [
          1
          2
        ]; # eth1 = LAN (VLAN 1), eth2 = WAN (VLAN 2)

        networking.interfaces.eth2.ipv4.addresses = lib.mkForce [
          {
            address = "192.168.2.2";
            prefixLength = 24;
          }
        ];

        homelab = {
          firewall = {
            lanInterfaces = [ "eth1" ];
            wanInterfaces = [ "eth2" ];
            vpnBridgeInterfaces = [ "podman-vpn" ];
          };

          vpnNetns = {
            enable = true;
            autoStart = false; # Test injects ephemeral /run/wg-vpn.conf at runtime.
            configFile = "/run/wg-vpn.conf";
            addresses = [ "10.200.0.2/24" ];
            dnsServers = [ "10.200.0.1" ];
          };

          torrentStack = {
            enable = true;
            qbittorrent.enable = true;
            prowlarr = {
              enable = true;
              useVpnNamespace = true;
            };
            leakCheck = {
              enable = true;
              ipCheckUrl = "http://192.168.2.1:8081/ip";
            };
          };
        };

        # Prevent offline VM boot from attempting OCI image pulls from lscr.io.
        systemd.services = {
          podman-qbittorrent = {
            wantedBy = lib.mkForce [ ];
            # Record when the real unit dependencies allow startup, then skip the OCI pull.
            serviceConfig.ExecCondition = pkgs.writeShellScript "check-qbittorrent-startup" ''
              touch /run/qbittorrent-startup-allowed
              exit 1
            '';
          };
          podman-prowlarr.wantedBy = lib.mkForce [ ];
          podman-radarr.wantedBy = lib.mkForce [ ];
          podman-sonarr.wantedBy = lib.mkForce [ ];
          podman-lidarr.wantedBy = lib.mkForce [ ];
        };

        # The test controls when the leak check starts.
        systemd.timers.vpn-ip-leak-check.wantedBy = lib.mkForce [ ];

        environment.systemPackages = with pkgs; [
          bash
          curl
          iproute2
          jq
          netcat
          nftables
          procps
          wireguard-tools
        ];
      };

    vpn_peer =
      { lib, pkgs, ... }:
      {
        virtualisation.vlans = [ 2 ]; # VLAN 2 = simulated ISP/WAN
        networking.firewall.enable = false;

        networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
          {
            address = "192.168.2.1";
            prefixLength = 24;
          }
        ];

        environment.systemPackages = with pkgs; [
          iproute2
          jq
          netcat
          nftables
          python3
          wireguard-tools
        ];
      };
  };

  testScript = ''
    import json

    def sum_nft_counters(obj):
        total = 0
        if isinstance(obj, dict):
            if "counter" in obj and isinstance(obj["counter"], dict):
                total += int(obj["counter"].get("packets", 0))
            for value in obj.values():
                total += sum_nft_counters(value)
        elif isinstance(obj, list):
            for item in obj:
                total += sum_nft_counters(item)
        return total

    start_all()

    nas.wait_for_unit("multi-user.target")
    nas.wait_for_unit("netns@vpn.service")
    nas.wait_for_unit("prowlarr-control-proxy.socket")
    vpn_peer.wait_for_unit("multi-user.target")

    peer_wan_ip = vpn_peer.succeed(
        "ip --json -4 addr show dev eth1 | jq -r '.[0].addr_info[0].local'"
    ).strip()
    assert peer_wan_ip == "192.168.2.1", f"Expected vpn_peer eth1 IP 192.168.2.1, got: {peer_wan_ip!r}"

    nas_wan_ip = nas.succeed(
        "ip --json -4 addr show dev eth2 | jq -r '.[0].addr_info[0].local'"
    ).strip()
    assert nas_wan_ip == "192.168.2.2", f"Expected nas eth2 IP 192.168.2.2, got: {nas_wan_ip!r}"

    # Generate ephemeral WireGuard keys at runtime (zero static keys in Git).
    nas_priv = nas.succeed("wg genkey").strip()
    nas_pub = nas.succeed(f"printf '%s' '{nas_priv}' | wg pubkey").strip()
    peer_priv = vpn_peer.succeed("wg genkey").strip()
    peer_pub = vpn_peer.succeed(f"printf '%s' '{peer_priv}' | wg pubkey").strip()

    peer_conf = (
        "[Interface]\n"
        f"PrivateKey = {peer_priv}\n"
        "ListenPort = 51820\n\n"
        "[Peer]\n"
        f"PublicKey = {nas_pub}\n"
        "AllowedIPs = 10.200.0.2/32\n"
    )
    vpn_peer.succeed(
        "nft -f - <<'EOF'\n"
        "table inet leak-trap {\n"
        "  chain input {\n"
        "    type filter hook input priority 0; policy accept;\n"
        "    iifname \"eth1\" tcp dport 9999 counter\n"
        "    iifname \"eth1\" udp dport 9999 counter\n"
        "  }\n"
        "}\n"
        "EOF"
    )

    ip_echo_server = """
    from http.server import BaseHTTPRequestHandler, HTTPServer

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/same-ip":
                body = b"192.168.2.2\\n"
            else:
                body = f"{self.client_address[0]}\\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format, *args):
            pass

    HTTPServer(("", 8081), Handler).serve_forever()
    """
    import textwrap
    ip_echo_server = textwrap.dedent(ip_echo_server).lstrip()
    vpn_peer.succeed(
        "cat <<'EOF' > /run/ip_echo.py\n" + ip_echo_server + "EOF\n"
        "systemd-run --unit=ip-echo-server python3 /run/ip_echo.py"
    )
    vpn_peer.wait_for_open_port(8081)

    nas_conf = (
        "[Interface]\n"
        f"PrivateKey = {nas_priv}\n\n"
        "[Peer]\n"
        f"PublicKey = {peer_pub}\n"
        f"Endpoint = {peer_wan_ip}:51820\n"
        "AllowedIPs = 0.0.0.0/0\n"
    )
    nas.succeed(
        "cat <<'EOF' > /run/wg-vpn.conf\n" + nas_conf + "EOF\n"
        "chmod 600 /run/wg-vpn.conf"
    )

    with subtest("Torrent startup waits for a reachable WireGuard peer"):
        nas.fail("systemctl start podman-qbittorrent.service")
        nas.fail("test -e /run/qbittorrent-startup-allowed")
        nas.fail("ip -n vpn link show dev wg0")
        nas.succeed(f"curl --fail --max-time 5 http://{peer_wan_ip}:8081/ip")

        vpn_peer.succeed(
            "cat <<'EOF' > /run/wg-peer.conf\n" + peer_conf + "EOF\n"
            "ip link add wg0 type wireguard\n"
            "wg setconf wg0 /run/wg-peer.conf\n"
            "ip addr add 10.200.0.1/24 dev wg0\n"
            "ip link set wg0 up"
        )
        nas.succeed("systemctl start podman-qbittorrent.service")
        nas.wait_for_unit("wg-netns.service")
        nas.succeed("test -e /run/qbittorrent-startup-allowed")

    with subtest("torrentStack systemd unit wiring"):
        nas.fail("systemctl cat podman-bazarr.service")
        for unit in ["podman-qbittorrent.service", "podman-prowlarr.service"]:
            binds_to = nas.succeed(f"systemctl show -p BindsTo --value {unit}").strip()
            assert "wg-netns.service" in binds_to, (
                f"Expected wg-netns.service in {unit} BindsTo, got: {binds_to!r}"
            )
            exec_start = nas.succeed(f"systemctl show -p ExecStart --value {unit}")
            exec_path = exec_start.split("path=")[1].split()[0].rstrip(";")
            unit_script = nas.succeed(f"cat {exec_path}")
            assert "--network=ns:/run/netns/vpn" in unit_script, (
                f"Expected --network=ns:/run/netns/vpn in {unit} ({exec_path})"
            )
            assert "--sysctl=net.ipv6.conf.all.disable_ipv6=1" in unit_script, (
                f"Expected --sysctl=net.ipv6.conf.all.disable_ipv6=1 in {unit} ({exec_path})"
            )

        nas.succeed("systemctl is-active --quiet prowlarr-control-proxy.socket")
        sock_mode = nas.succeed("stat -c '%a' /run/prowlarr-control/webui.sock").strip()
        assert sock_mode == "660", f"Expected prowlarr socket mode 660, got: {sock_mode!r}"

    with subtest("IPv6 disabled in netns/vpn"):
        assert nas.succeed("ip netns exec vpn sysctl -n net.ipv6.conf.all.disable_ipv6").strip() == "1"
        assert nas.succeed("ip netns exec vpn sysctl -n net.ipv6.conf.default.disable_ipv6").strip() == "1"
        assert nas.succeed("ip netns exec vpn sysctl -n net.ipv6.conf.all.accept_ra").strip() == "0"
        v6_addrs = nas.succeed("ip -n vpn -6 addr show").strip()
        assert v6_addrs == "", f"Expected zero IPv6 addresses in netns/vpn, got: {v6_addrs!r}"

    with subtest("Leak-check passes when WG is up and exit IP differs from host ISP IP"):
        nas.succeed("systemctl start vpn-ip-leak-check.service")

    with subtest("Leak-check fails on ISP IP match"):
        status, out = nas.execute(
            "IP_CHECK_URL=http://192.168.2.1:8081/same-ip "
            "VPN_NAMESPACE=vpn "
            "VPN_INTERFACE=wg0 "
            "VPN_RESOLV_CONF=/etc/netns/vpn/resolv.conf "
            "bash ${../scripts/vpn/check-ip-leak.sh} 2>&1"
        )
        assert status != 0, f"Expected non-zero exit on ISP IP match, got {status}: {out!r}"
        assert "IP leak detected" in out, f"Expected 'IP leak detected' in output, got: {out!r}"

    with subtest("Killswitch blocks egress and leak-check fails when WireGuard is down"):
        nas.succeed("systemctl stop wg-netns.service")
        nas.fail("ip -n vpn link show dev wg0")
        nas.fail(f"ip netns exec vpn nc -z -w 2 {peer_wan_ip} 9999")
        nas.succeed(f"printf leak | ip netns exec vpn nc -u -w 1 {peer_wan_ip} 9999 || true")

        counters = json.loads(vpn_peer.succeed("nft --json list table inet leak-trap"))
        leaked_packets = sum_nft_counters(counters)
        assert leaked_packets == 0, f"Expected 0 leaked WAN packets, observed {leaked_packets}"

        # Run check-ip-leak.sh directly because vpn-ip-leak-check.service has Requires=wg-netns.service.
        nas.fail(
            "IP_CHECK_URL=http://192.168.2.1:8081/ip "
            "VPN_NAMESPACE=vpn "
            "VPN_INTERFACE=wg0 "
            "VPN_RESOLV_CONF=/etc/netns/vpn/resolv.conf "
            "bash ${../scripts/vpn/check-ip-leak.sh}"
        )
  '';
}
