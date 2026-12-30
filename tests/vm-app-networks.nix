# NixOS VM test for the app networks and the paths between apps (ADR 0016, BR-01).
{
  pkgs,
  firewallModule ? ../modules/firewall.nix,
  appNetworksModule ? ../modules/app-networks.nix,
}:

let
  inherit (pkgs) lib;

  modules = [
    firewallModule
    appNetworksModule
  ];

  failures =
    config:
    map (failed: failed.message) (
      lib.filter (item: !item.assertion && lib.hasInfix "etwork" item.message)
        (import (pkgs.path + "/nixos/lib/eval-config.nix") {
          inherit (pkgs.stdenv.hostPlatform) system;
          modules = modules ++ [ config ];
        }).config.assertions
    );
  # A container that is not in the app list.
  unlisted = options: {
    virtualisation.oci-containers.containers.unlisted = {
      image = fixtureName;
    }
    // options;
  };
  app = number: {
    inherit number;
    port = 9000 + number;
  };

  # Each app answers with its name. It listens on all addresses, as the real apps do.
  fixtureImage = pkgs.dockerTools.buildImage {
    name = "localhost/app-network-fixture";
    tag = "test";
    copyToRoot = pkgs.busybox;
  };
  fixtureName = "${fixtureImage.imageName}:${fixtureImage.imageTag}";
  container = name: number: {
    image = fixtureName;
    imageFile = fixtureImage;
    pull = "never";
    ports = [ "127.0.0.1:${toString (9000 + number)}:${toString (9000 + number)}" ];
    cmd = [
      "/bin/sh"
      "-c"
      "mkdir -p /www && echo ${name}-ok > /www/index.html && exec httpd -f -p ${toString (9000 + number)} -h /www"
    ];
  };
in
# Each container needs its own network, so a new app cannot join podman0 by mistake.
assert
  failures (unlisted {
    networks = [ "own" ];
  }) == [ ];
assert
  failures (unlisted {
    extraOptions = [ "--network=ns:/run/netns/vpn" ];
  }) == [ ];
assert lib.all
  (
    network:
    failures (unlisted {
      networks = [ network ];
    }) != [ ]
  )
  [
    "podman"
    "host"
    "private"
    "default"
    "container:alpha"
    "own,podman"
    "app-alpha"
  ];
assert lib.all (options: failures (unlisted options) != [ ]) [
  { }
  { extraOptions = [ "--network=host" ]; }
  { extraOptions = [ "--network=bridge:ip=10.88.0.5" ]; }
  {
    networks = [ "own" ];
    extraOptions = [ "--net=host" ];
  }
  {
    networks = [ "own" ];
    extraOptions = [
      "--network"
      "host"
    ];
  }
  {
    networks = [ "own" ];
    extraOptions = [ "--pod=shared" ];
  }
];
# An app in the list cannot join the network of another app.
assert
  failures {
    homelab.appNetworks.apps.unlisted = app 110;
    virtualisation.oci-containers.containers.unlisted = {
      image = fixtureName;
      networks = [ "app-other" ];
    };
  } != [ ];
assert lib.any (lib.hasInfix "different number") (failures {
  homelab.appNetworks.apps = {
    one = app 110;
    two = app 110;
  };
});
# Both paths would have the unit name app-path-a-b-c.
assert lib.any (lib.hasInfix "different unit name") (failures {
  homelab.appNetworks = {
    apps = {
      a = app 110;
      b-c = app 111;
      a-b = app 112;
      c = app 113;
    };
    paths = [
      {
        source = "a";
        destination = "b-c";
      }
      {
        source = "a-b";
        destination = "c";
      }
    ];
  };
});
# An app without a number must stay in one network namespace.
assert lib.all
  (
    { bad, options }:
    bad == (
      failures {
        homelab.appNetworks.apps.unlisted = {
          number = null;
          port = 9110;
        };
        virtualisation.oci-containers.containers.unlisted = {
          image = fixtureName;
        }
        // options;
      } != [ ]
    )
  )
  [
    {
      bad = false;
      options.extraOptions = [ "--network=ns:/run/netns/vpn" ];
    }
    {
      bad = true;
      options = { };
    }
    {
      bad = true;
      options.networks = [ "own" ];
    }
  ];

pkgs.testers.runNixOSTest {
  name = "homelab-app-networks";

  nodes.nas =
    { pkgs, ... }:
    {
      imports = modules;

      homelab = {
        firewall.wanInterfaces = [ "wan0" ];
        appNetworks = {
          apps = {
            alpha = app 111 // {
              internet = true;
            };
            beta = app 112;
            gamma = app 113;
          };
          paths = [
            {
              source = "alpha";
              destination = "beta";
            }
            # The app "disabled" is not in the list, so these paths must not exist.
            {
              source = "alpha";
              destination = "disabled";
            }
            {
              source = "disabled";
              destination = "gamma";
            }
          ];
        };
      };

      virtualisation.podman.enable = true;
      virtualisation.oci-containers = {
        backend = "podman";
        containers = {
          alpha = container "alpha" 111;
          beta = container "beta" 112;
          gamma = container "gamma" 113;
        };
      };
      environment.systemPackages = [ pkgs.nftables ];
    };

  testScript = ''
    import json

    nas.start()
    nas.wait_for_unit("multi-user.target")
    ports = {"alpha": 9111, "beta": 9112, "gamma": 9113}
    gateways = {"alpha": "10.89.111.1", "beta": "10.89.112.1", "gamma": "10.89.113.1"}
    for name, port in ports.items():
        nas.wait_for_unit(f"podman-{name}.service")
        nas.wait_until_succeeds(f"curl -sf --max-time 3 http://127.0.0.1:{port}/ | grep -qx {name}-ok", timeout=60)
    addresses = {
        name: nas.succeed(f"podman inspect {name} --format '{{{{(index .NetworkSettings.Networks \"app-{name}\").IPAddress}}}}'").strip()
        for name in ports
    }

    def fetch(source, host, port):
        return f"podman exec {source} wget -q -T 1 -O - http://{host}:{port}/"

    # Open a TCP connection only, because an HTTP error also makes wget fail.
    def connect(address, port):
        return f"nc -z -w 1 {address} {port}"

    # Fail the connection, and prove that its packets arrived at the firewall.
    def assert_blocked(source, address, port, interface=None, command=None):
        nas.succeed(
            "nft 'add table inet probe; flush table inet probe; "
            "add chain inet probe pre { type filter hook prerouting priority -350; }; "
            f"add rule inet probe pre iifname {interface or f"br-{source}"} ip daddr {address} tcp dport {port} counter'"
        )
        nas.fail(command or f"podman exec {source} {connect(address, port)}")
        rules = json.loads(nas.succeed("nft --json list table inet probe"))["nftables"]
        packets = [
            part["counter"]["packets"] for item in rules for part in item.get("rule", {}).get("expr", []) if "counter" in part
        ]
        assert sum(packets) > 0, f"No packet from {source} to {address}:{port} arrived"

    with subtest("The listed path works with the name of the destination"):
        # The first connection also starts the proxy.
        assert "beta-ok" in nas.wait_until_succeeds(fetch("alpha", "beta", 9112), timeout=30)
        nas.succeed(f"podman exec alpha {connect('beta', 9112)}")

    with subtest("All other paths are closed: other apps, the reverse direction, and other ports"):
        for source in ports:
            for destination, port in ports.items():
                if source == destination:
                    continue
                assert_blocked(source, addresses[destination], port)
                assert_blocked(source, gateways[destination], port)
                if (source, destination) != ("alpha", "beta"):
                    assert_blocked(source, gateways[source], port)
        # This path is permitted, but only on the gateway of its source.
        assert_blocked("gamma", gateways["alpha"], 9112)
        nas.succeed("systemd-run --unit=other ${pkgs.busybox}/bin/httpd -f -p 9200 -h /etc")
        nas.wait_for_open_port(9200)
        assert_blocked("alpha", gateways["alpha"], 9200)

    with subtest("Apps do not know the names of other apps"):
        # Control: the DNS server of the network answers.
        nas.succeed("podman exec alpha timeout 5 nslookup alpha | grep -F 10.89.111.")
        for source, name in [("alpha", "gamma"), ("beta", "alpha"), ("gamma", "beta")]:
            nas.fail(f"podman exec {source} timeout 5 nslookup {name} | grep -F 10.89.{ports[name] - 9000}.")
            nas.fail(f"podman exec {source} grep -w {name} /etc/hosts")

    with subtest("A container on the default Podman network cannot use a path"):
        assert_blocked(
            "default", gateways["alpha"], 9112, "podman0",
            "podman run --rm --pull never localhost/app-network-fixture:test "
            + connect(gateways["alpha"], 9112),
        )

    with subtest("A port that a container publishes on a host address is closed to other apps"):
        host_ip = nas.succeed("ip -4 -o addr show dev eth1").split()[3].split("/")[0]
        nas.succeed(
            f"podman run -d --pull never --network app-gamma -p {host_ip}:9300:9300 "
            "localhost/app-network-fixture:test httpd -f -p 9300 -h /etc"
        )
        nas.wait_until_succeeds(f"curl -s --max-time 3 http://{host_ip}:9300/", timeout=30)
        assert_blocked("alpha", host_ip, 9300)

    with subtest("Only an app with internet access can open TCP 443, and only on a public address"):
        nas.succeed(
            "ip netns add internet && ip link add wan0 type veth peer name eth0 netns internet && "
            "ip addr add 192.0.2.1/24 dev wan0 && ip link set wan0 up && "
            "ip -n internet addr add 192.0.2.2/24 dev eth0 && ip -n internet addr add 192.168.77.1/32 dev eth0 && "
            "ip -n internet link set eth0 up && ip -n internet route add default via 192.0.2.1 && "
            "ip route add 192.168.77.1/32 via 192.0.2.2"
        )
        for port in (80, 443):
            nas.succeed(
                f"systemd-run --unit=internet-{port} --property=NetworkNamespacePath=/run/netns/internet "
                f"${pkgs.busybox}/bin/httpd -f -p {port} -h /etc"
            )
        nas.wait_until_succeeds("curl -s --max-time 3 http://192.0.2.2:443/hostname", timeout=30)
        nas.succeed("podman exec alpha wget -q -T 3 -O - http://192.0.2.2:443/hostname")
        assert_blocked("alpha", "192.0.2.2", 80)
        assert_blocked("alpha", "192.168.77.1", 443)
        assert_blocked("beta", "192.0.2.2", 443)
        assert_blocked("gamma", "192.0.2.2", 443)

    with subtest("Paths of a disabled app have no unit, address, or name"):
        nas.succeed("systemctl cat app-path-alpha-beta.socket")
        nas.fail("systemctl cat app-path-alpha-disabled.socket")
        nas.fail("systemctl cat app-path-disabled-gamma.socket")
        nas.fail("podman exec alpha grep -w disabled /etc/hosts")
        nas.fail("ls /etc/containers/networks | grep disabled")

    with subtest("An app starts again after a Podman prune"):
        nas.succeed("systemctl stop podman-beta.service && podman network prune -f")
        nas.fail("test -e /etc/containers/networks/app-beta.json")
        nas.succeed("systemctl start podman-beta.service")
        nas.wait_until_succeeds(fetch("alpha", "beta", 9112), timeout=30)

    with subtest("Apps and sockets stop with the firewall and recover when it starts"):
        nas.succeed("systemctl stop nftables.service")
        for name in ports:
            nas.fail(f"podman ps --format '{{{{.Names}}}}' | grep -Fx {name}")
        nas.fail("systemctl is-active --quiet app-path-alpha-beta.socket")
        nas.fail("ss -Hltn 'sport = :9112' | grep -F 10.89.111.1")
        nas.succeed(
            "mkdir -p /run/systemd/system/nftables.service.d && "
            "printf '[Service]\nExecStart=\nExecStart=/run/current-system/sw/bin/false\n' "
            ">/run/systemd/system/nftables.service.d/fail.conf && systemctl daemon-reload"
        )
        nas.fail("systemctl start app-path-alpha-beta.socket")
        nas.fail("systemctl start podman-alpha.service")
        nas.fail("podman ps --format '{{.Names}}' | grep -Fx alpha")
        nas.succeed("rm -r /run/systemd/system/nftables.service.d && systemctl daemon-reload")
        nas.succeed("systemctl start nftables.service")
        nas.wait_for_unit("app-path-alpha-beta.socket")
        nas.wait_until_succeeds(fetch("alpha", "beta", 9112), timeout=30)

    with subtest("BR-01, BR-02: host dhcpcd denies Podman veth and app bridge interfaces"):
        dhcpcd_conf_path = nas.succeed(
            "systemctl show -p ExecStart --value dhcpcd.service | grep -oE '/nix/store/[^ ;]+dhcpcd[.]conf'"
        ).strip()
        dhcpcd_conf = nas.succeed(f"cat {dhcpcd_conf_path}")
        denied = set()
        for line in dhcpcd_conf.splitlines():
            if line.startswith("denyinterfaces "):
                denied.update(line.split()[1:])
        for pattern in ("veth*", "podman*", "br-*", "br-alpha", "br-beta", "br-gamma"):
            assert pattern in denied, f"Expected {pattern!r} in denyinterfaces, got: {sorted(denied)!r}"
        if nas.execute("systemctl is-active --quiet dhcpcd.service")[0] == 0:
            dhcpcd_log = nas.succeed("journalctl -u dhcpcd.service --no-pager")
            for iface in ("veth", "podman0", "br-alpha", "br-beta", "br-gamma"):
                assert f"{iface}" not in dhcpcd_log, (
                    f"Expected dhcpcd to ignore {iface}, got log:\n{dhcpcd_log}"
                )
  '';
}
