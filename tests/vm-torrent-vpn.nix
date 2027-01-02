# NixOS VM test for torrentStack systemd/netns wiring, BR-02 killswitch, and IP leak-check.
{
  pkgs,
  firewallModule ? ../modules/firewall.nix,
  vpnNetnsModule ? ../modules/vpn-netns.nix,
  torrentStackModule ? ../modules/torrent-stack.nix,
  tailscaleSidecarModule ? ../modules/tailscale-sidecar.nix,
  alertingModule ? ../modules/alerting.nix,
}:

let
  fixtureImage = pkgs.dockerTools.buildImage {
    name = "localhost/arr-network-fixture";
    tag = "test";
    copyToRoot = pkgs.busybox;
    config.Cmd = [
      "/bin/sleep"
      "3600"
    ];
  };
in
pkgs.testers.runNixOSTest {
  name = "homelab-torrent-vpn";

  nodes = {
    nas =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      {
        imports = [
          firewallModule
          vpnNetnsModule
          torrentStackModule
          tailscaleSidecarModule
          alertingModule
        ];

        assertions =
          map
            (svc: {
              assertion =
                config.homelab.tailscaleSidecars.${svc}.upstreamHost == "127.0.0.1"
                && config.homelab.tailscaleSidecars.${svc}.tags == [ "tag:admin-apps" ];
              message = "${svc} sidecar must use 127.0.0.1 and tag:admin-apps";
            })
            [
              "qbittorrent"
              "prowlarr"
              "radarr"
              "sonarr"
              "lidarr"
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
          # There are no secret files, so the alert units do nothing.
          alerting.enable = true;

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
            qbittorrent = {
              enable = true;
              tailscaleSidecar.enable = true;
            };
            prowlarr = {
              enable = true;
              useVpnNamespace = true;
              tailscaleSidecar.enable = true;
            };
            radarr.tailscaleSidecar.enable = true;
            sonarr.tailscaleSidecar.enable = true;
            lidarr.tailscaleSidecar.enable = true;
            leakCheck = {
              enable = true;
              ipCheckUrl = "http://192.168.2.1:8081/ip";
            };
          };
        };

        systemd = {
          # Prevent offline VM boot from attempting OCI image pulls from lscr.io.
          services = {
            podman-qbittorrent = {
              wantedBy = lib.mkForce [ "wg-netns.service" ];
              # Record when the real unit dependencies allow startup, then skip the OCI pull.
              serviceConfig.ExecCondition = pkgs.writeShellScript "check-qbittorrent-startup" ''
                touch /run/qbittorrent-startup-allowed
                exit 1
              '';
            };
            podman-prowlarr = {
              wantedBy = lib.mkForce [ "wg-netns.service" ];
              # Record when the real unit dependencies allow startup, then skip the OCI pull.
              serviceConfig.ExecCondition = pkgs.writeShellScript "check-prowlarr-startup" ''
                touch /run/prowlarr-startup-allowed
                exit 1
              '';
            };
            podman-radarr.wantedBy = lib.mkForce [ ];
            podman-sonarr.wantedBy = lib.mkForce [ ];
            podman-lidarr.wantedBy = lib.mkForce [ ];
          };

          tmpfiles.rules = [
            "d /var/lib/media/downloads 0755 root root -"
            "d /var/lib/media/movies 0755 root root -"
          ];

          # The test controls when the leak check starts.
          timers.vpn-ip-leak-check.wantedBy = lib.mkForce [ ];
        };

        # A running manager with the real networks and an offline image.
        virtualisation.oci-containers.containers.radarr = {
          image = lib.mkForce "localhost/arr-network-fixture:test";
          imageFile = fixtureImage;
          pull = "never";
        };

        environment.systemPackages = with pkgs; [
          bash
          curl
          iproute2
          jq
          netcat
          nftables
          procps
          socat
          wireguard-tools
        ];
      };

    vpn_peer =
      { lib, pkgs, ... }:
      {
        virtualisation.vlans = [
          2
          1
        ]; # eth1 = simulated ISP/WAN (VLAN 2), eth2 = LAN (VLAN 1)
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
    import time
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/slow":
                time.sleep(600)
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

    ThreadingHTTPServer(("", 8081), Handler).serve_forever()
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

    with subtest("Torrent startup waits for a reachable WireGuard peer and recovers via retry"):
        nas.fail("systemctl start podman-qbittorrent.service")
        nas.fail("test -e /run/qbittorrent-startup-allowed")
        nas.fail("test -e /run/prowlarr-startup-allowed")
        nas.fail("ip -n vpn link show dev wg0")
        nas.fail("systemctl is-active --quiet qbt-control-proxy.socket")
        assert nas.succeed("systemctl show -p Restart --value wg-netns.service").strip() == "on-failure"
        assert nas.succeed("systemctl show -p StartLimitBurst --value wg-netns.service").strip() == "4"
        assert nas.succeed("systemctl show -p RestartPreventExitStatus --value wg-netns.service").strip() == "78"
        nas.wait_until_succeeds(
            "test \"$(systemctl show -p NRestarts --value wg-netns.service)\" -ge 1",
            timeout=30,
        )
        nas.succeed(f"curl --fail --max-time 5 http://{peer_wan_ip}:8081/ip")

        vpn_peer.succeed(
            "cat <<'EOF' > /run/wg-peer.conf\n" + peer_conf + "EOF\n"
            "ip link add wg0 type wireguard\n"
            "wg setconf wg0 /run/wg-peer.conf\n"
            "ip addr add 10.200.0.1/24 dev wg0\n"
            "ip link set wg0 up"
        )
        # Do not start podman-qbittorrent manually; the bounded retry brings up wg-netns and dependents.
        nas.wait_for_unit("wg-netns.service", timeout=90)
        nas.wait_until_succeeds("test -e /run/qbittorrent-startup-allowed", timeout=30)
        nas.wait_until_succeeds("test -e /run/prowlarr-startup-allowed", timeout=30)
        nas.wait_for_unit("qbt-control-proxy.socket")

    with subtest("torrentStack systemd unit wiring"):
        for unit, memory, uid in [
            ("podman-qbittorrent.service", "2g", "2108"),
            ("podman-prowlarr.service", "1g", "2106"),
        ]:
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
            for limit in [
                f"--user={uid}:{uid}",
                "--cap-drop=ALL",
                "--security-opt=no-new-privileges",
                "--read-only",
                f"--memory={memory}",
            ]:
                assert limit in unit_script, f"Expected {limit} in {unit} ({exec_path})"

    # Print a marker and keep the connection open. Listen on all addresses, as the real apps do.
    def serve(machine, name, port, properties=""):
        machine.succeed(
            f"systemd-run --unit=fake-{name} {properties} ${pkgs.socat}/bin/socat "
            f"TCP4-LISTEN:{port},reuseaddr,fork SYSTEM:'echo {name}-ok; ${pkgs.coreutils}/bin/sleep 600'"
        )

    def connect(address, port, prefix=""):
        return f"{prefix} sh -c 'timeout 3 nc {address} {port} </dev/null | grep -q -- -ok'"

    # Fail the connection, and prove that its packets arrived at the firewall.
    def assert_blocked(machine, interface, address, port, prefix="", netns=""):
        nas.succeed(
            f"{netns} nft 'add table inet probe; flush table inet probe; "
            "add chain inet probe pre { type filter hook prerouting priority -350; }; "
            f"add rule inet probe pre iifname {interface} ip daddr {address} tcp dport {port} counter'"
        )
        machine.fail(connect(address, port, prefix))
        rules = json.loads(nas.succeed(f"{netns} nft --json list table inet probe"))
        assert sum_nft_counters(rules) > 0, f"No packet to {address}:{port} arrived on {interface}"

    in_vpn = "--property=NetworkNamespacePath=/run/netns/vpn"
    serve(nas, "qbt", 8080, in_vpn)
    serve(nas, "prowlarr", 9696, in_vpn)
    nas.succeed("systemctl start podman-radarr.service")
    radarr = "podman exec radarr"
    run_fixture = "podman run --rm --pull never --network"
    fixture_image = "localhost/arr-network-fixture:test"

    with subtest("Managers and host processes reach the control listeners"):
        for port in [8080, 9696]:
            nas.succeed(connect("127.0.0.1", port))
            nas.succeed(connect("10.89.103.1", port, radarr))
        nas.succeed(connect("qbittorrent", 8080, radarr))
        nas.succeed(connect("prowlarr", 9696, radarr))

    with subtest("Other bridges, LAN, WAN, and VPN peers cannot reach the control listeners"):
        for network, interface in [("app-sonarr", "br-sonarr"), ("podman", "podman0")]:
            assert_blocked(nas, interface, "10.89.103.1", 8080, f"{run_fixture} {network} {fixture_image}")
        for gateway, peer_if, nas_if in [("192.168.1.1", "eth2", "eth1"), ("192.168.2.2", "eth1", "eth2")]:
            vpn_peer.succeed(f"ip route replace 10.89.103.1/32 via {gateway} dev {peer_if}")
            assert_blocked(vpn_peer, nas_if, "10.89.103.1", 8080)
        assert_blocked(vpn_peer, "wg0", "10.200.0.2", 8080, netns="ip netns exec vpn")

    with subtest("Manager egress is limited to TCP 443 on public addresses"):
        public_ip = "198.51.100.10"
        private_ips = [peer_wan_ip, "100.64.0.10", "169.254.10.10", "192.0.0.10", "198.18.0.10"]
        serve(vpn_peer, "https", 443)
        serve(vpn_peer, "other", 8443)
        for address in [public_ip, *private_ips[1:]]:
            vpn_peer.succeed(f"ip addr add {address}/32 dev eth1")
            nas.succeed(f"ip route add {address}/32 via {peer_wan_ip} dev eth2")
        nas.succeed(connect(public_ip, 443, radarr))
        for address, port in [(public_ip, 8443), *((ip, 443) for ip in private_ips)]:
            nas.succeed(connect(address, port))
            assert_blocked(nas, "br-radarr", address, port, radarr)

    with subtest("IPv6 disabled in netns/vpn"):
        assert nas.succeed("ip netns exec vpn sysctl -n net.ipv6.conf.all.disable_ipv6").strip() == "1"
        assert nas.succeed("ip netns exec vpn sysctl -n net.ipv6.conf.default.disable_ipv6").strip() == "1"
        assert nas.succeed("ip netns exec vpn sysctl -n net.ipv6.conf.all.accept_ra").strip() == "0"
        v6_addrs = nas.succeed("ip -n vpn -6 addr show").strip()
        assert v6_addrs == "", f"Expected zero IPv6 addresses in netns/vpn, got: {v6_addrs!r}"

    def run_check_with(url):
        nas.succeed(
            "mkdir -p /run/systemd/system/vpn-ip-leak-check.service.d && "
            f"printf '[Service]\nEnvironment=IP_CHECK_URL={url}\n' "
            ">/run/systemd/system/vpn-ip-leak-check.service.d/url.conf && systemctl daemon-reload"
        )

    with subtest("Leak-check passes when WG is up and exit IP differs from host ISP IP"):
        nas.succeed("systemctl start vpn-ip-leak-check.service")

    with subtest("The VPN units and the leak check send alerts when they fail"):
        for unit in ["netns@vpn", "wg-netns", "vpn-ip-leak-check"]:
            on_failure = nas.succeed(f"systemctl show -p OnFailure --value {unit}.service").strip()
            assert on_failure == f"homelab-alert@{unit}.service.service", on_failure

    with subtest("A failed leak check fails its unit"):
        run_check_with("http://192.168.2.1:8081/same-ip")
        nas.fail("systemctl start vpn-ip-leak-check.service")
        nas.succeed("systemctl is-failed vpn-ip-leak-check.service")
        nas.succeed("systemctl reset-failed vpn-ip-leak-check.service")

    with subtest("A VPN stop during a leak check is not a failure"):
        run_check_with("http://192.168.2.1:8081/slow")
        nas.succeed("systemctl start --no-block vpn-ip-leak-check.service")
        nas.wait_until_succeeds(f"ss -Htn state established dst {peer_wan_ip}:8081 | grep -q .", timeout=30)
        nas.succeed("timeout 8 systemctl stop wg-netns.service")
        nas.fail("ip -n vpn link show dev wg0")
        state = nas.succeed("systemctl show -p ActiveState -p Result vpn-ip-leak-check.service").split()
        assert sorted(state) == ["ActiveState=inactive", "Result=success"], state
        nas.succeed("rm -r /run/systemd/system/vpn-ip-leak-check.service.d && systemctl daemon-reload")
        nas.succeed("systemctl start wg-netns.service")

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
        nas.succeed("systemd-run --unit=held-stream ${pkgs.socat}/bin/socat -u TCP:127.0.0.1:8080 STDOUT")
        nas.wait_until_succeeds("journalctl -u held-stream | grep -q qbt-ok", timeout=30)
        nas.succeed("systemctl is-active --quiet held-stream.service")
        nas.succeed("systemctl stop wg-netns.service")

        # The simulated web UI still runs, so only the VPN stop can close the stream.
        nas.succeed("systemctl is-active --quiet fake-qbt.service")
        nas.wait_until_fails("systemctl is-active --quiet held-stream.service", timeout=10)
        nas.fail(connect("127.0.0.1", 8080))
        nas.fail(connect("10.89.103.1", 8080, radarr))
        # The leak check is skipped, and it does not start the VPN.
        nas.succeed("systemctl start vpn-ip-leak-check.service")
        nas.wait_until_succeeds("journalctl -u vpn-ip-leak-check | grep -q \"Skipped due to 'exec-condition'\"", timeout=30)
        nas.fail("systemctl is-active --quiet wg-netns.service")

        nas.succeed(connect(public_ip, 443))
        nas.fail(connect(public_ip, 443, "ip netns exec vpn"))
        nas.fail("ip -n vpn link show dev wg0")
        nas.fail(f"ip netns exec vpn nc -z -w 2 {peer_wan_ip} 9999")
        nas.succeed(f"printf leak | ip netns exec vpn nc -u -w 1 {peer_wan_ip} 9999 || true")

        counters = json.loads(vpn_peer.succeed("nft --json list table inet leak-trap"))
        leaked_packets = sum_nft_counters(counters)
        assert leaked_packets == 0, f"Expected 0 leaked WAN packets, observed {leaked_packets}"

        # Run check-ip-leak.sh directly because vpn-ip-leak-check.service does not run without the VPN.
        nas.fail(
            "IP_CHECK_URL=http://192.168.2.1:8081/ip "
            "VPN_NAMESPACE=vpn "
            "VPN_INTERFACE=wg0 "
            "VPN_RESOLV_CONF=/etc/netns/vpn/resolv.conf "
            "bash ${../scripts/vpn/check-ip-leak.sh}"
        )

    with subtest("The control listeners return with the VPN"):
        # Earlier subtests already triggered 3+ starts inside the 5-minute StartLimitBurst window.
        nas.succeed("systemctl reset-failed wg-netns.service || true")
        nas.succeed("systemctl start wg-netns.service")
        nas.succeed(connect("10.89.103.1", 8080, radarr))

    with subtest("qBittorrent and Prowlarr recover after a failed VPN restart"):
        nas.succeed("rm -f /run/qbittorrent-startup-allowed /run/prowlarr-startup-allowed")
        vpn_peer.succeed("ip link del wg0")
        nas.fail("systemctl restart wg-netns.service")
        nas.fail("test -e /run/qbittorrent-startup-allowed")
        nas.fail("test -e /run/prowlarr-startup-allowed")
        vpn_peer.succeed(
            "ip link add wg0 type wireguard\n"
            "wg setconf wg0 /run/wg-peer.conf\n"
            "ip addr add 10.200.0.1/24 dev wg0\n"
            "ip link set wg0 up"
        )
        nas.succeed("systemctl reset-failed wg-netns.service || true")
        nas.succeed("systemctl start wg-netns.service")
        nas.wait_for_unit("wg-netns.service")
        nas.wait_for_unit("qbt-control-proxy.socket")
        nas.wait_until_succeeds("test -e /run/qbittorrent-startup-allowed", timeout=30)
        nas.wait_until_succeeds("test -e /run/prowlarr-startup-allowed", timeout=30)
        nas.succeed(connect("10.89.103.1", 8080, radarr))

    with subtest("Tailscale sidecars wire loopback upstreams for torrentStack services"):
        expected_sidecars = {
            "qbittorrent": 8080,
            "prowlarr": 9696,
            "radarr": 7878,
            "sonarr": 8989,
            "lidarr": 8686,
        }
        for svc, port in expected_sidecars.items():
            nas.wait_for_unit(f"tailscale-sidecar-{svc}.service")
            nas.wait_for_unit(f"tailscale-sidecar-{svc}-serve.service")
            nas.wait_for_unit(f"tailscale-sidecar-{svc}-key-expiry-check.timer")
            nas.succeed(f"systemctl is-enabled tailscale-sidecar-{svc}.service")
            nas.succeed(f"test -S /run/tailscale-sidecar-{svc}/tailscaled.sock")
            serve_exec = nas.succeed(
                f"systemctl show -p ExecStart --value tailscale-sidecar-{svc}-serve.service"
            )
            serve_script = serve_exec.split(";")[0].strip().split("path=")[1].split()[0]
            content = nas.succeed(f"cat {serve_script}")
            assert f"http://127.0.0.1:{port}" in content, (
                f"Expected loopback upstream http://127.0.0.1:{port} in {svc} serve script"
            )

    with subtest("The control listeners are closed while the firewall is not loaded"):
        # The proxy is active after the connection above, and it also holds the listening socket.
        nas.succeed("systemctl is-active --quiet qbt-control-proxy.service")
        nas.succeed("systemctl stop nftables.service")
        nas.fail("ss -Hltn 'sport = :8080' | grep .")
        nas.fail("systemctl is-active --quiet podman-radarr.service")
        nas.succeed("systemctl start nftables.service")
        nas.wait_for_unit("qbt-control-proxy.socket")
        nas.wait_for_unit("app-path-radarr-qbittorrent.socket")
        # This fixture starts manually to keep the VM offline.
        nas.succeed("systemctl start podman-radarr.service")
        nas.succeed(connect("10.89.103.1", 8080, radarr))
  '';
}
