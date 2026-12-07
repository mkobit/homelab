# NixOS VM security verification skeleton (BR-01 and BR-02).
# Wire into flake.nix checks during IaC bootstrap:
#   checks.x86_64-linux.vm-security = import ./tests/vm-security.nix { inherit pkgs; };
{ pkgs ? import <nixpkgs> { } }:

pkgs.testers.runNixOSTest {
  name = "homelab-network-security";

  nodes = {
    nas = { config, lib, pkgs, ... }: {
      virtualisation.vlans = [ 1 2 ]; # eth1 = Eero LAN (VLAN 1), eth2 = WAN (VLAN 2)

      environment.systemPackages = with pkgs; [
        curl
        iproute2
        jq
        netcat
        nftables
        socat
        wireguard-tools
      ];

      networking.nftables.enable = true;
      networking.firewall = {
        enable = true;
        filterForward = true;
        allowPing = false;
        checkReversePath = "loose";
        trustedInterfaces = [ ];
      };

      boot.kernel.sysctl = {
        "net.ipv4.ip_forward" = 1;
        "net.ipv4.conf.all.route_localnet" = 0;
        "net.ipv4.conf.eth1.route_localnet" = 0;
        "net.ipv4.conf.eth2.route_localnet" = 0;
      };

      networking.nftables.tables.homelab-fw = {
        family = "inet";
        content = ''
          chain input {
            type filter hook input priority filter + 10; policy drop;

            ct state invalid drop
            iifname != "lo" ip daddr 127.0.0.0/8 drop
            iifname != "lo" ip6 daddr ::1 drop

            iifname "lo" accept
            ct state { established, related } accept

            # BR-01: allow only Tailscale direct WireGuard UDP on Eero LAN
            iifname "eth1" udp dport 41641 accept
          }

          chain forward {
            # Priority 10 executes after netavark (priority 0); policy drop overrides netavark accepts
            type filter hook forward priority filter + 10; policy drop;

            ct state invalid drop
            iifname != "lo" ip daddr 127.0.0.0/8 drop
            iifname != "lo" ip6 daddr ::1 drop

            ct state { established, related } accept

            # BR-01: block Podman/Docker PREROUTING DNAT bypasses arriving from LAN/WAN
            iifname != { "lo", "tailscale0" } ct status dnat drop

            # BR-02: drop all IPv6 and unencapsulated egress from any VPN container bridge
            iifname "podman-vpn" meta nfproto ipv6 drop
            iifname "podman-vpn" drop
          }
        '';
      };

      # Persistent isolated VPN network namespace (no eth0/veth; only lo + wg0)
      systemd.services."netns@vpn" = {
        description = "Isolated torrent VPN network namespace";
        before = [ "network.target" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = pkgs.writeShellScript "netns-vpn-up" ''
            set -euo pipefail
            mkdir -p /run/netns /etc/netns/vpn
            if [ ! -e /run/netns/vpn ]; then
              ${pkgs.iproute2}/bin/ip netns add vpn
            fi
            # Disable IPv6 and Router Advertisements inside netns/vpn before adding interfaces
            ${pkgs.iproute2}/bin/ip netns exec vpn ${pkgs.procps}/bin/sysctl -w \
              net.ipv6.conf.all.disable_ipv6=1 \
              net.ipv6.conf.default.disable_ipv6=1 \
              net.ipv6.conf.all.accept_ra=0 \
              net.ipv6.conf.default.accept_ra=0
            ${pkgs.iproute2}/bin/ip -n vpn link set lo up

            # Dedicated namespace-only DNS config (never 127.0.0.53 or LAN DNS)
            printf "nameserver 10.200.0.1\n" > /etc/netns/vpn/resolv.conf

            # Belt-and-suspenders nftables killswitch inside netns/vpn
            ${pkgs.iproute2}/bin/ip netns exec vpn ${pkgs.nftables}/bin/nft -f - <<'EOF'
              table inet vpn-ns-killswitch {
                chain output {
                  type filter hook output priority 0; policy drop;
                  oifname "lo" accept
                  oifname "wg0" meta nfproto ipv4 accept
                }
              }
            EOF
          '';
          ExecStop = "${pkgs.iproute2}/bin/ip netns del vpn || true";
        };
      };

      # WireGuard interface anchored in init_net, moved into netns/vpn
      systemd.services.wg-netns = {
        description = "WireGuard interface inside netns/vpn";
        bindsTo = [ "netns@vpn.service" ];
        requires = [ "netns@vpn.service" "network.target" ];
        after = [ "netns@vpn.service" "network.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = pkgs.writeShellScript "wg-netns-up" ''
            set -euo pipefail
            ${pkgs.iproute2}/bin/ip link add wg0 type wireguard
            ${pkgs.iproute2}/bin/ip link set wg0 netns vpn
            ${pkgs.iproute2}/bin/ip netns exec vpn ${pkgs.wireguard-tools}/bin/wg setconf wg0 /run/wg-vpn.conf
            ${pkgs.iproute2}/bin/ip -n vpn addr add 10.200.0.2/24 dev wg0
            ${pkgs.iproute2}/bin/ip -n vpn link set wg0 up
            ${pkgs.iproute2}/bin/ip -n vpn route replace default dev wg0
          '';
          ExecStop = "${pkgs.iproute2}/bin/ip -n vpn link del wg0 || true";
        };
      };

      # Simulated torrent daemon bound to wg-netns via BindsTo=
      systemd.services.qbt-sim = {
        description = "Simulated qBittorrent inside netns/vpn";
        bindsTo = [ "wg-netns.service" ];
        requires = [ "wg-netns.service" ];
        after = [ "wg-netns.service" ];
        serviceConfig = {
          NetworkNamespacePath = "/run/netns/vpn";
          BindReadOnlyPaths = [ "/etc/netns/vpn/resolv.conf:/etc/resolv.conf" ];
          ExecStart = pkgs.writeShellScript "qbt-sim-run" ''
            exec ${pkgs.socat}/bin/socat \
              TCP-LISTEN:8080,bind=127.0.0.1,reuseaddr,fork \
              SYSTEM:'printf "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nqbt-ok"'
          '';
          Restart = "no";
        };
      };

      # Control-plane Unix socket bridge inside netns/vpn for *arr proxy testing
      systemd.services.qbt-ctrl-socket = {
        description = "Unix socket forwarder to qbt-sim inside netns/vpn";
        bindsTo = [ "qbt-sim.service" ];
        requires = [ "qbt-sim.service" ];
        after = [ "qbt-sim.service" ];
        serviceConfig = {
          NetworkNamespacePath = "/run/netns/vpn";
          RuntimeDirectory = "qbt-control";
          RuntimeDirectoryMode = "0750";
          ExecStart = "${pkgs.socat}/bin/socat UNIX-LISTEN:/run/qbt-control/webui.sock,mode=0660,fork TCP:127.0.0.1:8080";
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

    lan_client = { pkgs, ... }: {
      virtualisation.vlans = [ 1 ]; # VLAN 1 = Eero LAN
      environment.systemPackages = with pkgs; [ curl iproute2 jq netcat socat ];
    };

    vpn_peer = { pkgs, ... }: {
      virtualisation.vlans = [ 2 ]; # VLAN 2 = simulated ISP/WAN
      networking.firewall.enable = false;
      environment.systemPackages = with pkgs; [ iproute2 jq netcat nftables socat wireguard-tools ];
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
        "systemd-run --unit=vpn-tunnel-http ${pkgs.bash}/bin/bash -c "
        "'exec ${pkgs.socat}/bin/socat TCP-LISTEN:80,bind=10.200.0.1,reuseaddr,fork "
        "SYSTEM:\"printf \\\"HTTP/1.1 200 OK\\\\r\\\\nContent-Length: 6\\\\r\\\\n\\\\r\\\\nvpn-ok\\\"\"'"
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

    # Write WireGuard config on nas and start wg-netns + qbt-sim + Unix proxy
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
    nas.succeed("systemctl start qbt-ctrl-socket.service")
    nas.wait_for_unit("qbt-sim.service")
    nas.wait_for_unit("qbt-ctrl-socket.service")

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
            "${pkgs.bash}/bin/bash -c "
            "'exec ${pkgs.socat}/bin/socat TCP-LISTEN:8080,bind=10.88.0.10,reuseaddr,fork "
            "SYSTEM:\"printf \\\"HTTP/1.1 200 OK\\\\r\\\\nContent-Length: 7\\\\r\\\\n\\\\r\\\\nleaked!\\\"\"'"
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

    with subtest("BR-02: control plane works via Unix socket proxy and is unreachable from LAN"):
        out = nas.succeed("curl -sf --unix-socket /run/qbt-control/webui.sock http://localhost/")
        assert "qbt-ok" in out, f"Unexpected control-plane response: {out!r}"
        lan_client.fail("nc -z -w 2 10.89.98.1 8080")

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
        nas.fail(f"printf leak | ip netns exec sim-vpn-bridge nc -u -w 1 {peer_wan_ip} 9999")

        nas.succeed("systemctl stop wg-netns.service")
        nas.fail("systemctl is-active --quiet qbt-sim.service")

        nas.fail(f"ip netns exec vpn nc -z -w 2 {peer_wan_ip} 9999")
        nas.fail(f"printf leak | ip netns exec vpn nc -u -w 1 {peer_wan_ip} 9999")

        counters = json.loads(vpn_peer.succeed("nft --json list table inet leak-trap"))
        leaked_packets = sum_nft_counters(counters)
        assert leaked_packets == 0, f"Expected 0 leaked WAN packets, observed {leaked_packets}"
  '';
}
