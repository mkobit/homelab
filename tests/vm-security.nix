# NixOS VM security verification test (BR-01 and BR-02).
{
  pkgs,
  firewallModule ? ../modules/firewall.nix,
  vpnNetnsModule ? ../modules/vpn-netns.nix,
}:

pkgs.testers.runNixOSTest {
  name = "homelab-network-security";

  nodes = {
    nas =
      { pkgs, ... }:
      {
        imports = [
          firewallModule
          vpnNetnsModule
        ];

        virtualisation.vlans = [
          1
          2
        ]; # eth1 = Eero LAN (VLAN 1), eth2 = WAN (VLAN 2)

        homelab.firewall = {
          lanInterfaces = [ "eth1" ];
          wanInterfaces = [ "eth2" ];
          vpnBridgeInterfaces = [ "podman-vpn" ];
        };

        homelab.vpnNetns = {
          enable = true;
          autoStart = false; # Test writes ephemeral /run/wg-vpn.conf at runtime after boot.
          configFile = "/run/wg-vpn.conf";
          addresses = [ "10.200.0.2/24" ];
          dnsServers = [ "10.200.0.1" ];
          boundServices = [ "qbt-sim" ];
          controlProxy.ports.qbt = 8080;
        };

        environment.systemPackages = with pkgs; [
          curl
          iproute2
          jq
          netcat
          nftables
          socat
          wireguard-tools
        ];

        # Simulated torrent daemon bound to wg-netns via homelab.vpnNetns.boundServices (BindsTo=).
        systemd.services.qbt-sim = {
          description = "Simulated qBittorrent inside netns/vpn";
          serviceConfig = {
            ExecStart =
              let
                replyScript = pkgs.writeShellScript "qbt-http-reply" ''
                  printf 'HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nqbt-ok'
                '';
              in
              pkgs.writeShellScript "qbt-sim-run" ''
                exec ${pkgs.socat}/bin/socat \
                  TCP-LISTEN:8080,bind=127.0.0.1,reuseaddr,fork \
                  EXEC:${replyScript}
              '';
            Restart = "no";
          };
        };

        # Simulated Tailscale UDP 41641 socket
        systemd.services.tailscale-udp-probe = {
          description = "Simulated Tailscale UDP 41641 responder";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig = {
            ExecStart = pkgs.writeShellScript "tailscale-udp-probe-run" ''
              exec ${pkgs.socat}/bin/socat UDP4-LISTEN:41641,reuseaddr,fork SYSTEM:'printf ok'
            '';
          };
        };
      };

    lan_client =
      { pkgs, ... }:
      {
        virtualisation.vlans = [ 1 ]; # VLAN 1 = Eero LAN
        environment.systemPackages = with pkgs; [
          curl
          iproute2
          jq
          netcat
          socat
        ];
      };

    vpn_peer =
      { pkgs, ... }:
      {
        virtualisation.vlans = [ 2 ]; # VLAN 2 = simulated ISP/WAN
        networking.firewall.enable = false;
        environment.systemPackages = with pkgs; [
          iproute2
          jq
          netcat
          nftables
          socat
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
    lan_client.wait_for_unit("multi-user.target")
    vpn_peer.wait_for_unit("multi-user.target")

    nas_lan_ip = nas.succeed(
        "ip --json -4 addr show dev eth1 | jq -r '.[0].addr_info[0].local'"
    ).strip()
    nas_wan_ip = nas.succeed(
        "ip --json -4 addr show dev eth2 | jq -r '.[0].addr_info[0].local'"
    ).strip()
    peer_wan_ip = vpn_peer.succeed(
        "ip --json -4 addr show dev eth1 | jq -r '.[0].addr_info[0].local'"
    ).strip()

    # Generate ephemeral WireGuard keys at runtime (keeps Git free of static keys)
    nas_priv = nas.succeed("wg genkey").strip()
    nas_pub = nas.succeed(f"printf '%s' '{nas_priv}' | wg pubkey").strip()
    peer_priv = vpn_peer.succeed("wg genkey").strip()
    peer_pub = vpn_peer.succeed(f"printf '%s' '{peer_priv}' | wg pubkey").strip()

    # Configure simulated remote WireGuard peer and tunnel HTTP responder on vpn_peer
    peer_conf = (
        "[Interface]\n"
        f"PrivateKey = {peer_priv}\n"
        "ListenPort = 51820\n\n"
        "[Peer]\n"
        f"PublicKey = {nas_pub}\n"
        "AllowedIPs = 10.200.0.2/32\n"
    )
    vpn_peer.succeed(
        "cat <<'EOF' > /run/wg-peer.conf\n" + peer_conf + "EOF\n"
        "ip link add wg0 type wireguard\n"
        "wg setconf wg0 /run/wg-peer.conf\n"
        "ip addr add 10.200.0.1/24 dev wg0\n"
        "ip link set wg0 up"
    )
    vpn_peer.succeed(
        "systemd-run --unit=vpn-tunnel-http "
        "${pkgs.socat}/bin/socat TCP-LISTEN:80,bind=10.200.0.1,reuseaddr,fork "
        "EXEC:${pkgs.writeShellScript "vpn-http-reply" "printf 'HTTP/1.1 200 OK\\r\\nContent-Length: 6\\r\\n\\r\\nvpn-ok'"}"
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

    # Write WireGuard config on nas and start wg-netns + qbt-sim + control proxy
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
    nas.succeed("systemctl start qbt-sim.service")
    nas.wait_for_unit("wg-netns.service")
    nas.wait_for_unit("qbt-sim.service")
    nas.wait_for_unit("qbt-control-proxy.socket")

    with subtest("BR-01: LAN blocks SSH/HTTPS/control ports and allows only UDP 41641"):
        nas.succeed(
            "systemd-run --unit=fake-ssh ${pkgs.bash}/bin/bash -c "
            "'exec ${pkgs.socat}/bin/socat TCP-LISTEN:22,reuseaddr,fork SYSTEM:\"printf ssh\"'"
        )
        nas.succeed(
            "systemd-run --unit=fake-https ${pkgs.bash}/bin/bash -c "
            "'exec ${pkgs.socat}/bin/socat TCP-LISTEN:443,reuseaddr,fork SYSTEM:\"printf https\"'"
        )
        lan_client.fail(f"nc -z -w 2 {nas_lan_ip} 22")
        lan_client.fail(f"nc -z -w 2 {nas_lan_ip} 443")
        lan_client.fail(f"nc -z -w 2 {nas_lan_ip} 8080")
        resp = lan_client.succeed(f"printf ping | socat -t 2 - UDP4:{nas_lan_ip}:41641")
        assert "ok" in resp, f"Expected UDP 41641 response, got: {resp!r}"

    with subtest("BR-01: host nftables forward chain neutralizes Podman PREROUTING DNAT bypass"):
        nas.succeed(
            "ip netns add sim-container\n"
            "ip link add br-podman type bridge\n"
            "ip addr add 10.88.0.1/24 dev br-podman\n"
            "ip link set br-podman up\n"
            "ip link add veth-host type veth peer name veth-cont\n"
            "ip link set veth-host master br-podman up\n"
            "ip link set veth-cont netns sim-container\n"
            "ip -n sim-container link set lo up\n"
            "ip -n sim-container addr add 10.88.0.10/24 dev veth-cont\n"
            "ip -n sim-container link set veth-cont up\n"
            "ip -n sim-container route add default via 10.88.0.1"
        )
        nas.succeed(
            "systemd-run --unit=sim-cont-web --property=NetworkNamespacePath=/run/netns/sim-container "
            "${pkgs.socat}/bin/socat TCP-LISTEN:8080,bind=10.88.0.10,reuseaddr,fork "
            "EXEC:${pkgs.writeShellScript "sim-cont-reply" "printf 'HTTP/1.1 200 OK\\r\\nContent-Length: 7\\r\\n\\r\\nleaked!'"}"
        )
        # Simulate permissive netavark PREROUTING DNAT and netavark forward accept
        netavark_nft = (
            "table inet netavark {\n"
            "  chain prerouting {\n"
            "    type nat hook prerouting priority dstnat; policy accept;\n"
            f"    ip daddr {nas_lan_ip} tcp dport 8080 dnat ip to 10.88.0.10:8080\n"
            "  }\n"
            "  chain forward {\n"
            "    type filter hook forward priority filter; policy accept;\n"
            "    iifname \"eth1\" oifname \"br-podman\" accept\n"
            "  }\n"
            "}\n"
        )
        nas.succeed("nft -f - <<'EOF'\n" + netavark_nft + "EOF")
        lan_client.fail(f"curl -sf --max-time 2 http://{nas_lan_ip}:8080")

    with subtest("BR-02: control plane works via loopback proxy and is unreachable from LAN"):
        binds_to = nas.succeed("systemctl show -p BindsTo --value qbt-sim.service").strip()
        assert "wg-netns.service" in binds_to, f"Expected wg-netns.service in BindsTo, got: {binds_to!r}"
        listeners = nas.succeed("ss -Hltn 'sport = :8080' | awk '{print $4}'").split()
        assert listeners == ["127.0.0.1:8080"], f"Unexpected control listeners: {listeners!r}"
        out = nas.succeed("curl -sf http://127.0.0.1:8080/")
        assert "qbt-ok" in out, f"Unexpected control-plane response: {out!r}"
        nas.wait_for_unit("qbt-control-proxy.service")
        lan_client.fail(f"nc -z -w 2 {nas_lan_ip} 8080")

    with subtest("BR-02: VPN namespace routes via wg0 and blocks IPv6, DNS, and LAN"):
        vpn_out = nas.succeed("ip netns exec vpn curl -sf --max-time 3 http://10.200.0.1/")
        assert "vpn-ok" in vpn_out, f"Unexpected VPN tunnel output: {vpn_out!r}"

        assert nas.succeed("ip netns exec vpn sysctl -n net.ipv6.conf.all.disable_ipv6").strip() == "1"
        assert nas.succeed("ip netns exec vpn sysctl -n net.ipv6.conf.all.accept_ra").strip() == "0"
        v6_addrs = nas.succeed("ip -n vpn -6 addr show").strip()
        assert v6_addrs == "", f"Expected zero IPv6 addresses in netns/vpn, got: {v6_addrs!r}"

        resolv = nas.succeed("ip netns exec vpn cat /etc/resolv.conf").strip()
        assert resolv == "nameserver 10.200.0.1", f"Unexpected resolv.conf: {resolv!r}"

        nas.fail(f"ip netns exec vpn nc -z -w 2 {nas_lan_ip} 41641")
        nas.fail(f"ip netns exec vpn nc -z -w 2 {nas_wan_ip} 22")

    with subtest("BR-02: killswitch stops dependent services and leaks zero packets on VPN down"):
        nas.succeed(
            "ip netns add sim-vpn-bridge\n"
            "ip link add podman-vpn type veth peer name eth0-vpn\n"
            "ip addr add 10.89.99.1/24 dev podman-vpn\n"
            "ip link set podman-vpn up\n"
            "ip link set eth0-vpn netns sim-vpn-bridge\n"
            "ip -n sim-vpn-bridge link set lo up\n"
            "ip -n sim-vpn-bridge addr add 10.89.99.10/24 dev eth0-vpn\n"
            "ip -n sim-vpn-bridge link set eth0-vpn up\n"
            "ip -n sim-vpn-bridge route add default via 10.89.99.1"
        )
        nas.fail(f"ip netns exec sim-vpn-bridge nc -z -w 2 {peer_wan_ip} 9999")
        nas.succeed(f"printf leak | ip netns exec sim-vpn-bridge nc -u -w 1 {peer_wan_ip} 9999 || true")

        nas.succeed("systemctl stop wg-netns.service")
        nas.fail("systemctl is-active --quiet qbt-sim.service")
        nas.fail("systemctl is-active --quiet qbt-control-proxy.service")
        nas.fail("curl -sf --max-time 2 http://127.0.0.1:8080/")
        nas.fail("systemctl is-active --quiet wg-netns.service")

        nas.fail(f"ip netns exec vpn nc -z -w 2 {peer_wan_ip} 9999")
        nas.succeed(f"printf leak | ip netns exec vpn nc -u -w 1 {peer_wan_ip} 9999 || true")

        counters = json.loads(vpn_peer.succeed("nft --json list table inet leak-trap"))
        leaked_packets = sum_nft_counters(counters)
        assert leaked_packets == 0, f"Expected 0 leaked WAN packets, observed {leaked_packets}"

    with subtest("BR-01, BR-02: host dhcpcd denies container veth and bridge interfaces"):
        dhcpcd_conf_path = nas.succeed(
            "systemctl show -p ExecStart --value dhcpcd.service | grep -oE '/nix/store/[^ ;]+dhcpcd[.]conf'"
        ).strip()
        dhcpcd_conf = nas.succeed(f"cat {dhcpcd_conf_path}")
        denied = set()
        for line in dhcpcd_conf.splitlines():
            if line.startswith("denyinterfaces "):
                denied.update(line.split()[1:])
        for pattern in ("veth*", "podman*", "br-*", "podman-vpn"):
            assert pattern in denied, f"Expected {pattern!r} in denyinterfaces, got: {sorted(denied)!r}"
        if nas.execute("systemctl is-active --quiet dhcpcd.service")[0] == 0:
            dhcpcd_log = nas.succeed("journalctl -u dhcpcd.service --no-pager")
            for iface in ("veth-host", "br-podman", "podman-vpn"):
                assert f"{iface}:" not in dhcpcd_log, (
                    f"Expected dhcpcd to ignore {iface}, got log:\n{dhcpcd_log}"
                )
  '';
}
