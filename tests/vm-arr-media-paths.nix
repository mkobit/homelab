{
  pkgs,
  firewallModule,
  vpnNetnsModule,
  torrentStackModule,
  tailscaleSidecarModule,
  bazarrModule,
}:

let
  fixtureImage = pkgs.dockerTools.buildImage {
    name = "localhost/arr-media-path-fixture";
    tag = "test";
    copyToRoot = pkgs.busybox;
    config.Cmd = [
      "/bin/sleep"
      "3600"
    ];
  };

  mediaNode =
    readOnlyDownloads:
    { lib, ... }:
    {
      imports = [
        firewallModule
        vpnNetnsModule
        torrentStackModule
        tailscaleSidecarModule
        bazarrModule
      ];

      homelab = {
        vpnNetns = {
          enable = true;
          autoStart = false;
          configFile = "/run/fixture-wg.conf";
          addresses = [ "10.200.0.2/24" ];
        };

        # An extra definition must add to the list, not replace it.
        appNetworks.paths = [
          {
            source = "radarr";
            destination = "absent";
          }
        ];

        bazarr = {
          enable = true;
          tailscaleSidecar.enable = false;
        };

        torrentStack = {
          enable = true;
          leakCheck.enable = false;
        }
        // lib.optionalAttrs readOnlyDownloads {
          radarr.readOnlyDownloads = true;
          sonarr.readOnlyDownloads = true;
          lidarr.readOnlyDownloads = true;
        };
      };

      virtualisation.oci-containers.containers = lib.mkMerge [
        {
          prowlarr.cmd = [
            "httpd"
            "-f"
            "-p"
            "9696"
            "-h"
            "/config"
          ];
        }
        (lib.genAttrs
          [
            "radarr"
            "sonarr"
            "lidarr"
            "qbittorrent"
            "prowlarr"
            "bazarr"
          ]
          (_: {
            autoStart = false;
            image = lib.mkForce "localhost/arr-media-path-fixture:test";
            imageFile = fixtureImage;
            pull = "never";
          })
        )
      ];

      systemd.tmpfiles.rules = [
        "d /var/lib/media 0755 root root -"
        "d /var/lib/media/downloads 2770 root 2100 -"
        "d /var/lib/media/movies 2770 root 2100 -"
        "d /var/lib/media/tv 2770 root 2100 -"
        "d /var/lib/media/music 2770 root 2100 -"
        "d /var/lib/media/config 0755 root root -"
        "f /var/lib/media/downloads/source 0640 2108 2100 - sample"
        "f /var/lib/media/movies/private 0640 2103 2100 - movies"
        "f /var/lib/media/tv/private 0640 2104 2100 - tv"
        "f /var/lib/media/music/private 0640 2105 2100 - music"
        "f /var/lib/media/config/private 0644 root root - config"
        "d /var/lib/media/.private 0755 root root -"
        "f /var/lib/media/.private/sample 0644 root root - unrelated"
        "f /var/lib/torrent-stack/prowlarr/ping 0644 root root - pong"
      ];
    };

in
pkgs.testers.runNixOSTest {
  name = "homelab-arr-media-paths";

  nodes = {
    nas = mediaNode true;
    nas_writable = mediaNode false;
    nas_pool =
      { lib, ... }:
      {
        imports = [
          firewallModule
          vpnNetnsModule
          torrentStackModule
          tailscaleSidecarModule
        ];

        options.homelab.storage.dataPoolMountpoint = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
        };

        config = {
          homelab = {
            storage.dataPoolMountpoint = "/tank";
            vpnNetns = {
              enable = true;
              autoStart = false;
              configFile = "/run/fixture-wg.conf";
              addresses = [ "10.200.0.2/24" ];
            };
            torrentStack = {
              enable = true;
              leakCheck.enable = false;
            };
          };

          virtualisation.oci-containers.containers =
            let
              services = [
                "radarr"
                "sonarr"
                "lidarr"
                "qbittorrent"
                "prowlarr"
              ];
            in
            lib.genAttrs services (_: {
              autoStart = false;
              image = lib.mkForce "localhost/arr-media-path-fixture:test";
              imageFile = fixtureImage;
              pull = "never";
            });
        };
      };
  };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.nas.virtualisation.oci-containers) containers;
      inherit (containers) prowlarr qbittorrent;
      poolServices = nodes.nas_pool.systemd.services;
      prowlarrRequires = poolServices.podman-prowlarr.requires or [ ];
      pathSockets = pkgs.lib.filter (pkgs.lib.hasPrefix "app-path-") (
        builtins.attrNames nodes.nas.systemd.sockets
      );
    in
    # Only apps that mount media folders depend on torrent-stack-media-dirs.service.
    assert pkgs.lib.all
      (
        name:
        builtins.elem "torrent-stack-media-dirs.service" poolServices."podman-${name}".requires
        && builtins.elem "torrent-stack-media-dirs.service" poolServices."podman-${name}".after
      )
      [
        "qbittorrent"
        "radarr"
        "sonarr"
        "lidarr"
      ];
    assert !(builtins.elem "torrent-stack-media-dirs.service" prowlarrRequires);
    # The full list of paths between apps (ADR 0016).
    assert
      pathSockets == [
        "app-path-bazarr-radarr"
        "app-path-bazarr-sonarr"
        "app-path-lidarr-prowlarr"
        "app-path-lidarr-qbittorrent"
        "app-path-prowlarr-lidarr"
        "app-path-prowlarr-radarr"
        "app-path-prowlarr-sonarr"
        "app-path-radarr-prowlarr"
        "app-path-radarr-qbittorrent"
        "app-path-sonarr-prowlarr"
        "app-path-sonarr-qbittorrent"
      ];
    # Default placement: Prowlarr is outside the VPN on loopback, and qBittorrent stays inside.
    assert prowlarr.ports == [ "127.0.0.1:9696:9696" ];
    # Each app has its own network, and the managers always require a sign-in.
    assert prowlarr.networks == [ "app-prowlarr" ] && qbittorrent.networks == [ ];
    assert pkgs.lib.all
      (
        name:
        containers.${name}.networks == [ "app-${name}" ]
        && containers.${name}.environment."${pkgs.lib.toUpper name}__AUTH__REQUIRED" == "Enabled"
      )
      [
        "radarr"
        "sonarr"
        "lidarr"
      ];
    assert containers.bazarr.networks == [ "app-bazarr" ];
    # qBittorrent does not run in this test, but it gets the same limits.
    assert pkgs.lib.all (option: builtins.elem option qbittorrent.extraOptions) [
      "--user=2108:2108"
      "--group-add=2100"
      "--cap-drop=ALL"
      "--security-opt=no-new-privileges"
      "--read-only"
    ];
    assert builtins.elem "--network=ns:/run/netns/vpn" qbittorrent.extraOptions;
    assert
      qbittorrent.volumes == [
        "/var/lib/torrent-stack/qbittorrent:/config"
        "/var/lib/media/downloads:/data/downloads"
        "/etc/netns/vpn/resolv.conf:/etc/resolv.conf:ro"
      ];
    ''
      start_all()
      nas.wait_for_unit("multi-user.target")
      nas_writable.wait_for_unit("multi-user.target")

      nas.succeed("systemctl start podman-prowlarr")
      nas.wait_until_succeeds("curl -sf --max-time 5 http://127.0.0.1:9696/ping", timeout=60)
      nas.succeed("systemctl start podman-bazarr")

      # Prove that the port is open on the host and that the packets arrive, so only the firewall can block.
      def assert_blocked(source, address, port):
          nas.wait_until_succeeds(f"nc -z -w 2 {address} {port}", timeout=30)
          nas.succeed(
              "nft 'add table inet probe; flush table inet probe; "
              "add chain inet probe pre { type filter hook prerouting priority -350; }; "
              f"add rule inet probe pre iifname br-{source} ip daddr {address} tcp dport {port} counter'"
          )
          # Open a TCP connection only, because an HTTP error also makes wget fail.
          nas.fail(f"podman exec {source} nc -z -w 1 {address} {port}")
          nas.fail("nft list table inet probe | grep -F 'packets 0 '")

      with subtest("Paths that are not in the list are closed"):
          nas.succeed("systemctl start podman-radarr")
          nas.succeed("podman exec radarr nc -z -w 5 qbittorrent 8080")
          gateways = {"radarr": "10.89.103.1", "prowlarr": "10.89.106.1", "bazarr": "10.89.107.1"}
          closed = {
              "radarr": [8989, 8686, 6767],
              "prowlarr": [8080, 6767],
              "bazarr": [8686, 9696, 8080],
          }
          for source, closed_ports in closed.items():
              for port in closed_ports:
                  listener = f"open-{source}-{port}"
                  nas.succeed(
                      f"systemd-run --unit={listener} "
                      f"${pkgs.busybox}/bin/httpd -f -p {gateways[source]}:{port} -h /etc"
                  )
                  assert_blocked(source, gateways[source], port)
                  nas.succeed(f"systemctl stop {listener}")
          # These sockets are open for another source.
          assert_blocked("prowlarr", gateways["radarr"], 8080)
          assert_blocked("radarr", gateways["prowlarr"], 8989)
          assert_blocked("bazarr", gateways["radarr"], 9696)
          nas.succeed("systemctl stop podman-radarr")

      uids = {
          "radarr": "2103",
          "sonarr": "2104",
          "lidarr": "2105",
          "prowlarr": "2106",
          "bazarr": "2107",
          "qbittorrent": "2108",
      }

      # Read the limits of the first process from the kernel, not from the options.
      def assert_limited(name):
          uid = uids[name]
          pid = nas.succeed(f"podman inspect --format '{{{{.State.Pid}}}}' {name}").strip()
          status = dict(line.split(":", 1) for line in nas.succeed(f"cat /proc/{pid}/status").splitlines())
          assert status["Uid"].split() == [uid] * 4, f"{name} runs as {status['Uid']}"
          assert status["Gid"].split() == [uid] * 4, f"{name} runs as {status['Gid']}"
          for capabilities in ("CapPrm", "CapEff", "CapBnd", "CapInh", "CapAmb"):
              assert int(status[capabilities], 16) == 0, f"{name} has {capabilities} {status[capabilities]}"
          assert status["NoNewPrivs"].strip() == "1", f"{name} can get new privileges"
          cgroup = nas.succeed(f"cut -d: -f3 /proc/{pid}/cgroup").strip()
          limits = nas.succeed(f"cd /sys/fs/cgroup{cgroup} && cat memory.max ../memory.max").split()
          assert "1073741824" in limits, f"{name} has the memory limits {limits}"
          mounts = [line.split() for line in nas.succeed(f"cat /proc/{pid}/mounts").splitlines()]
          # The last mount on / is the active one.
          root = [options for _, target, _, options, *_ in mounts if target == "/"][-1]
          assert "ro" in root.split(","), f"{name} can write to its system files: {root}"

      with subtest("The apps have distinct locked accounts and a shared media group"):
          for name, uid in uids.items():
              account = nas.succeed(f"getent passwd {uid}").strip()
              assert account.startswith(f"media-{uid}:x:{uid}:{uid}:") and account.endswith("/nologin"), (name, account)
          group = nas.succeed("getent group 2100").strip()
          assert group.startswith("media-2100:x:2100:"), group

      for name in ("prowlarr", "bazarr"):
          with subtest(f"{name} has no privileges"):
              assert_limited(name)

      ports = {"radarr": 7878, "sonarr": 8989, "lidarr": 8686}
      libraries = {"radarr": "movies", "sonarr": "tv", "lidarr": "music"}
      for service, library in libraries.items():
          with subtest(f"{service} copies read-only staging into its own library"):
              uid = uids[service]
              nas.succeed(f"systemctl start podman-{service}")
              nas.succeed(f"podman exec {service} wget -q -T 5 -O - http://prowlarr:9696/ping | grep -qx pong")
              nas.succeed(f"podman exec {service} httpd -p {ports[service]} -h /data/{library}")
              nas.succeed(f"curl -sf --max-time 5 http://127.0.0.1:{ports[service]}/private")
              nas.succeed(f"podman exec prowlarr wget -q -T 5 -O - http://{service}:{ports[service]}/private")
              from_bazarr = f"podman exec bazarr wget -q -T 5 -O - http://{service}:{ports[service]}/private"
              if service != "lidarr":
                  nas.succeed(from_bazarr)
              container = f"podman exec --user {uid}:{uid} {service}"
              nas.succeed(
                  f"{container} cp /data/downloads/source /data/{library}/imported"
              )
              nas.succeed(
                  f"cmp /var/lib/media/downloads/source /var/lib/media/{library}/imported"
              )
              nas.fail(f"{container} sh -c 'echo changed >> /data/downloads/source'")
              nas.fail(f"{container} rm /data/downloads/source")
              nas.succeed("grep -qx sample /var/lib/media/downloads/source")
              for sibling in sorted({"movies", "tv", "music", "config"} - {library}):
                  nas.fail(f"podman exec {service} cat /data/{sibling}/private")
                  nas.fail(f"podman exec {service} touch /data/{sibling}/unexpected")
              nas.fail(f"podman exec {service} cat /data/.private/sample")
              nas.fail(f"podman exec {service} mkdir /data/unexpected")
              assert_limited(service)
              # These places stay writable, because the apps need them.
              nas.succeed(f"podman exec {service} touch /config/file /run/file /tmp/file")
              nas.succeed(f"stat -c %u:%g /var/lib/torrent-stack/{service}/file | grep -qx {uid}:{uid}")
              nas.succeed(f"systemctl stop podman-{service}")

      with subtest("Managers start after a prune removes the unused networks"):
          nas.succeed("systemctl stop podman-prowlarr")
          nas.succeed("podman system prune -f")
          nas.fail("podman network exists app-radarr")
          nas.succeed("systemctl start podman-radarr")

      with subtest("default manager staging stays writable"):
          nas_writable.succeed("systemctl start podman-radarr")
          nas_writable.succeed(
              "podman exec --user 2103:2103 radarr sh -c "
              "'echo writable > /data/downloads/default-mode'"
          )
          nas_writable.succeed("grep -qx writable /var/lib/media/downloads/default-mode")

      with subtest("media folders are not created when the data pool is unmounted"):
          nas_pool.wait_for_unit("multi-user.target")
          nas_pool.succeed("systemctl is-failed torrent-stack-media-dirs.service")
          nas_pool.fail("systemctl start podman-radarr")
          nas_pool.succeed("test ! -e /tank/media")

          # Mounting only the pool root without the media dataset still blocks creation.
          nas_pool.succeed("mkdir -p /tank && mount -t tmpfs tmpfs /tank")
          nas_pool.fail("systemctl start torrent-stack-media-dirs.service")
          nas_pool.succeed("test ! -e /tank/media")

          # Once both the pool root and media dataset are mounted, create missing folders.
          nas_pool.succeed("mkdir -p /tank/media && mount -t tmpfs tmpfs /tank/media")
          nas_pool.succeed("systemctl start torrent-stack-media-dirs.service")
          for subdir in ("downloads", "movies", "tv", "music"):
              nas_pool.succeed(f"test -d /tank/media/{subdir}")
              nas_pool.succeed(f"stat -c '%a %u:%g' /tank/media/{subdir} | grep -qx '2770 0:2100'")

          # Existing directories keep their ownership and mode.
          nas_pool.succeed("chmod 0770 /tank/media/movies && chmod g-s /tank/media/movies && chown 2001:2002 /tank/media/movies")
          nas_pool.succeed("systemctl restart torrent-stack-media-dirs.service")
          nas_pool.succeed("stat -c '%a %u:%g' /tank/media/movies | grep -qx '770 2001:2002'")
    '';
}
