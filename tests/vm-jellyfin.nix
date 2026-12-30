# NixOS VM verification test for modules/jellyfin.nix (BR-01, BR-03, ADR 0005, ADR 0006).
{
  pkgs,
  firewallModule ? ../modules/firewall.nix,
  tailscaleModule ? ../modules/tailscale.nix,
  tailscaleSidecarModule ? ../modules/tailscale-sidecar.nix,
  jellyfinModule ? ../modules/jellyfin.nix,
}:

let
  inherit (pkgs) lib;

  modules = [
    firewallModule
    tailscaleModule
    tailscaleSidecarModule
    jellyfinModule
  ];

  # Return the failed Jellyfin LAN assertions for one lanAccess configuration.
  lanFailures =
    lanAccess:
    let
      evaluated = import (pkgs.path + "/nixos/lib/eval-config.nix") {
        inherit (pkgs.stdenv.hostPlatform) system;
        modules = modules ++ [
          {
            homelab.firewall.lanInterfaces = [ "lan0" ];
            homelab.jellyfin = {
              enable = true;
              inherit lanAccess;
            };
          }
        ];
      };
    in
    map (failed: failed.message) (
      lib.filter (
        item: !item.assertion && lib.hasInfix "jellyfin.lanAccess" item.message
      ) evaluated.config.assertions
    );
  validLan = {
    enable = true;
    address = "192.168.1.10";
    interface = "lan0";
    sourceRanges = [ "192.168.1.0/24" ];
  };
  rejects = text: override: lib.any (lib.hasInfix text) (lanFailures (validLan // override));

  fixtureImage = pkgs.dockerTools.buildImage {
    name = "localhost/jellyfin-scope-fixture";
    tag = "test";
    config.Env = [ "PATH=${pkgs.busybox}/bin" ];
    config.Cmd = [
      "${pkgs.busybox}/bin/httpd"
      "-f"
      "-p"
      "8096"
      "-h"
      "/data/movies"
    ];
  };

  jellyfinFixture = {
    imports = modules;

    virtualisation.oci-containers.containers.jellyfin = {
      autoStart = false;
      image = lib.mkForce "localhost/jellyfin-scope-fixture:test";
      imageFile = fixtureImage;
      pull = "never";
    };
  };
in
# BR-01: LAN access must fail evaluation unless one private address, interface, and range are set.
assert lanFailures { enable = false; } == [ ];
assert lanFailures validLan == [ ];
assert rejects "both address and interface" { address = null; };
assert rejects "both address and interface" { interface = null; };
assert lib.all (address: rejects "one private IPv4 address" { inherit address; }) [
  "0.0.0.0"
  "::"
  "[::]"
  "127.0.0.1"
  "100.64.0.1"
  "192.0.2.10"
];
assert rejects "lanAccess.interface" { interface = "wan0"; };
assert lib.all (range: rejects "sourceRanges" { sourceRanges = [ range ]; }) [
  "0.0.0.0/0"
  "192.168.0.0/8"
  "192.0.2.0/24"
];
assert rejects "sourceRanges" { sourceRanges = [ ]; };
pkgs.testers.runNixOSTest {
  name = "homelab-jellyfin";

  nodes = {
    nas =
      { lib, ... }:
      {
        imports = [ jellyfinFixture ];

        homelab.jellyfin = {
          enable = true;
          puid = 2001;
          pgid = 2002;
          cacheDir = "/var/lib/jellyfin/transcode %n cache";
          vaapi.enable = true;
          librarySubdirs = [
            "movies"
            "tv"
            "home-videos"
          ];
        };

        users.groups = {
          render.gid = lib.mkForce 611;
          video.gid = lib.mkForce 612;
        };

        systemd.tmpfiles.rules = [
          "d /var/lib/media/movies 0770 2001 2002 -"
          "d /var/lib/media/tv 0770 2001 2002 -"
          "d /var/lib/media/home-videos 0770 2001 2002 -"
          "d /var/lib/media/downloads 0755 root root -"
          "d /var/lib/media/private 0755 root root -"
          "f /var/lib/media/movies/sample 0660 2001 2002 - movie"
          "f /var/lib/media/tv/sample 0660 2001 2002 - episode"
          "f /var/lib/media/home-videos/sample 0660 2001 2002 - clip"
          "f /var/lib/media/downloads/sample 0644 root root - staged"
          "f /var/lib/media/private/sample 0644 root root - unrelated"
        ];
      };

    nas_disabled =
      { ... }:
      {
        imports = modules;

        homelab.jellyfin.enable = false;
      };

    # eth1 is the home network. eth2 is a different network.
    nas_lan =
      { config, ... }:
      {
        imports = [ jellyfinFixture ];

        virtualisation.vlans = [
          1
          2
        ];
        homelab = {
          firewall.lanInterfaces = [ "eth1" ];
          jellyfin = {
            enable = true;
            lanAccess = {
              enable = true;
              address = config.networking.primaryIPAddress;
              interface = "eth1";
              sourceRanges = [ "192.168.1.0/24" ];
            };
          };
        };
        systemd.tmpfiles.rules = [
          "d /var/lib/media/movies 0755 root root -"
          "d /var/lib/media/tv 0755 root root -"
          "f /var/lib/media/movies/sample 0644 root root - movie"
        ];
      };

    client =
      { pkgs, ... }:
      {
        virtualisation.vlans = [
          1
          2
        ];
        environment.systemPackages = [ pkgs.curl ];
      };
  };

  testScript =
    { nodes, ... }:
    ''
      import re
      import shlex

      start_all()

      nas.wait_for_unit("multi-user.target")
      nas_disabled.wait_for_unit("multi-user.target")

      # Verify the generated Podman service configuration.
      exec_start = nas.succeed("systemctl show -p ExecStart --value podman-jellyfin.service")
      exec_path = exec_start.split("path=")[1].split()[0].rstrip(";")
      jellyfin_unit = nas.succeed(f"cat {exec_path}")
      assert "127.0.0.1:8096:8096" in jellyfin_unit, "Expected loopback port binding 127.0.0.1:8096:8096"
      image = "${nodes.nas.homelab.jellyfin.image}"
      assert re.fullmatch(r"[a-z0-9.-]+/[a-z0-9._/-]+:[^:@]+@sha256:[0-9a-f]{64}", image), "Expected digest-pinned Jellyfin image"

      assert "--user=2001:2002" in jellyfin_unit, "Expected configured process UID and primary GID"
      assert "--cap-drop=ALL" in jellyfin_unit, "Expected --cap-drop=ALL on Jellyfin container"
      assert "--security-opt=no-new-privileges" in jellyfin_unit, "Expected --security-opt=no-new-privileges on Jellyfin container"
      assert "--read-only" in jellyfin_unit, "Expected --read-only on Jellyfin container"
      assert "--mount=type=tmpfs,destination=/tmp,tmpfs-mode=1777" in jellyfin_unit, "Expected tmpfs /tmp mount on Jellyfin container"
      assert "--memory=2g" in jellyfin_unit, "Expected --memory=2g on Jellyfin container"
      assert "PUID=" not in jellyfin_unit and "PGID=" not in jellyfin_unit, "Unexpected legacy UID/GID variables"
      assert "--device=/dev/dri/renderD128:/dev/dri/renderD128" in jellyfin_unit, "Expected render node mapping"
      assert set(re.findall(r"--group-add=[0-9]+", jellyfin_unit)) == {
          "--group-add=611",
          "--group-add=612",
          "--group-add=2100",
      }, "Expected host render, video, and shared media supplementary GIDs"
      nas.succeed("stat -c '%u:%g' /var/lib/jellyfin/config | grep -qx '2001:2002'")
      nas.succeed("stat -c '%u:%g' '/var/lib/jellyfin/transcode %n cache' | grep -qx '2001:2002'")

      # BR-01: the host firewall must not open Jellyfin's port before Podman starts it.
      nas.fail("nft list ruleset | grep -q '8096'")

      # Use a synthetic character device for the VA-API bind in the fixture.
      nas.succeed("mkdir -p /dev/dri; test -c /dev/dri/renderD128 || mknod /dev/dri/renderD128 c 1 3")
      nas.succeed("systemctl start podman-jellyfin")
      published_port = nas.succeed("podman port jellyfin 8096/tcp").strip()
      assert published_port == "127.0.0.1:8096", f"Expected loopback-only publication, got {published_port!r}"

      for library in ("movies", "tv", "home-videos"):
          nas.succeed(f"podman exec jellyfin test -r /data/{library}/sample")
          nas.fail(f"podman exec jellyfin rm /data/{library}/sample")
      nas.fail("podman exec jellyfin test -e /data/downloads/sample")
      nas.fail("podman exec jellyfin test -e /data/private/sample")
      nas.succeed("podman exec jellyfin touch /config/fixture-state /cache/fixture-state")
      nas.succeed("test -f /var/lib/jellyfin/config/fixture-state")
      nas.succeed("test -f '/var/lib/jellyfin/transcode %n cache/fixture-state'")

      # Verify Tailscale sidecar units are active and enabled.
      nas.wait_for_unit("tailscale-sidecar-jellyfin.service")
      nas.wait_for_unit("tailscale-sidecar-jellyfin-serve.service")
      nas.wait_for_unit("tailscale-sidecar-jellyfin-key-expiry-check.timer")
      nas.succeed("systemctl is-enabled tailscale-sidecar-jellyfin.service")
      nas.succeed("systemctl is-enabled tailscale-sidecar-jellyfin-key-expiry-check.timer")

      path_aliases = (
          (
              "A playback library points to staging",
              "/var/lib/media/movies",
              "/var/lib/media/downloads",
          ),
          (
              "Writable cache points into a playback library",
              "/var/lib/jellyfin/transcode %n cache",
              "/var/lib/media/tv",
          ),
      )
      for description, path, target in path_aliases:
          with subtest(description):
              nas.succeed("systemctl stop podman-jellyfin")
              mount_path = shlex.quote(path)
              saved_path = shlex.quote(f"{path}.original")
              nas.succeed(f"mv -f {mount_path} {saved_path}")
              try:
                  nas.succeed(f"ln -s {shlex.quote(target)} {mount_path}")
                  nas.fail("systemctl start podman-jellyfin")
                  running = nas.succeed("podman ps --filter 'name=^jellyfin$' --format '{{.Names}}'")
                  assert running.strip() == "", f"Jellyfin is running with {path} linked to {target}"
              finally:
                  nas.succeed("systemctl stop podman-jellyfin")
                  nas.succeed(f"rm -f {mount_path} && mv -f {saved_path} {mount_path}")

              nas.succeed("systemctl reset-failed")
              nas.succeed("systemctl start podman-jellyfin")
              nas.succeed("podman exec jellyfin test -r /data/movies/sample")
              nas.succeed("podman exec jellyfin test -f /cache/fixture-state")

      # ADR 0005: only the LAN interface and range can reach Jellyfin on the LAN address.
      nas_lan.wait_for_unit("multi-user.target")
      client.wait_for_unit("multi-user.target")
      lan_ip = "${nodes.nas_lan.networking.primaryIPAddress}"
      other_ip = nas_lan.succeed("ip -4 -o addr show dev eth2").split()[3].split("/")[0]
      client_ip = client.succeed("ip -4 -o addr show dev eth1").split()[3].split("/")[0]
      nas_lan.succeed("systemctl start podman-jellyfin")
      nas_lan.wait_until_succeeds("curl -sf --max-time 5 http://127.0.0.1:8096/sample | grep -q movie", timeout=60)
      nas_lan.succeed("nft list ruleset | grep -q 'dport 8096 accept'")

      # Count packets before the filters, so a rejected case proves that its packets arrived.
      nas_lan.succeed(
          "nft add table inet probe; "
          "nft add chain inet probe pre '{ type filter hook prerouting priority -350; }'; "
          "nft add rule inet probe pre iifname eth1 tcp dport 9999 counter comment port; "
          "nft add rule inet probe pre iifname eth2 tcp dport 8096 counter comment interface; "
          "nft add rule inet probe pre ip saddr 198.51.100.5 tcp dport 8096 counter comment range"
      )

      def assert_arrived(name):
          rule = nas_lan.succeed(f"nft list table inet probe | grep 'comment \"{name}\"'")
          assert "packets 0 " not in rule, f"The {name} probe did not reach the NAS: {rule}"

      with subtest("A LAN client reaches Jellyfin and the container stays on loopback"):
          client.succeed(f"curl -sf --max-time 5 http://{lan_ip}:8096/sample | grep -q movie")
          published = nas_lan.succeed("podman port jellyfin 8096/tcp").strip()
          assert published == "127.0.0.1:8096", f"Expected loopback-only publication, got {published!r}"

      with subtest("LAN access returns after the interface disappears and returns"):
          nas_lan.succeed("ip link set eth1 down && ip link set eth1 name lost0")
          client.fail(f"curl -sf --max-time 5 http://{lan_ip}:8096/sample")
          nas_lan.succeed("ip link set lost0 name eth1 && ip link set eth1 up")
          client.wait_until_succeeds(f"curl -sf --max-time 5 http://{lan_ip}:8096/sample | grep -q movie", timeout=60)

      with subtest("A different port on the LAN is closed"):
          nas_lan.succeed("systemd-run --unit=other-service ${pkgs.busybox}/bin/httpd -f -p 9999 -h /var/lib/media/movies")
          nas_lan.wait_until_succeeds("curl -sf --max-time 5 http://127.0.0.1:9999/sample", timeout=60)
          client.fail(f"curl -sf --max-time 5 http://{lan_ip}:9999/sample")
          assert_arrived("port")

      with subtest("A source address out of the LAN range is rejected"):
          nas_lan.succeed("ip route add 198.51.100.5/32 dev eth1")
          client.succeed("ip addr add 198.51.100.5/32 dev eth1")
          client.fail(f"curl -sf --max-time 5 --interface 198.51.100.5 http://{lan_ip}:8096/sample")
          assert_arrived("range")

      with subtest("A non-LAN interface is rejected"):
          client.fail(f"curl -sf --max-time 5 http://{other_ip}:8096/sample")
          # Use the LAN address and a LAN source address, so that only the interface is different.
          client.succeed(f"ip route add {lan_ip}/32 via {other_ip} dev eth2 src {client_ip}")
          client.fail(f"curl -sf --max-time 5 http://{lan_ip}:8096/sample")
          assert_arrived("interface")

      # ADR 0006: disabled module must not register container or sidecar units.
      nas_disabled.fail("systemctl list-unit-files | grep -q podman-jellyfin")
      nas_disabled.fail("systemctl list-unit-files | grep -q tailscale-sidecar-jellyfin")
    '';
}
