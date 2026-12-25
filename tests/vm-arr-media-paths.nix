{
  pkgs,
  firewallModule,
  vpnNetnsModule,
  torrentStackModule,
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
      ];

      homelab = {
        vpnNetns = {
          enable = true;
          autoStart = false;
          configFile = "/run/fixture-wg.conf";
          addresses = [ "10.200.0.2/24" ];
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

      virtualisation.oci-containers.containers =
        lib.genAttrs
          [
            "radarr"
            "sonarr"
            "lidarr"
            "qbittorrent"
            "prowlarr"
          ]
          (_: {
            autoStart = false;
            image = lib.mkForce "localhost/arr-media-path-fixture:test";
            imageFile = fixtureImage;
            pull = "never";
          });

      systemd.tmpfiles.rules = [
        "d /var/lib/media 0755 root root -"
        "d /var/lib/media/downloads 0750 1000 1000 -"
        "d /var/lib/media/movies 0750 1000 1000 -"
        "d /var/lib/media/tv 0750 1000 1000 -"
        "d /var/lib/media/music 0750 1000 1000 -"
        "d /var/lib/media/config 0755 root root -"
        "f /var/lib/media/downloads/source 0640 1000 1000 - sample"
        "f /var/lib/media/movies/private 0640 1000 1000 - movies"
        "f /var/lib/media/tv/private 0640 1000 1000 - tv"
        "f /var/lib/media/music/private 0640 1000 1000 - music"
        "f /var/lib/media/config/private 0644 root root - config"
        "d /var/lib/media/.private 0755 root root -"
        "f /var/lib/media/.private/sample 0644 root root - unrelated"
        "d /var/lib/torrent-stack/radarr 0750 1000 1000 -"
        "d /var/lib/torrent-stack/sonarr 0750 1000 1000 -"
        "d /var/lib/torrent-stack/lidarr 0750 1000 1000 -"
      ];
    };

in
pkgs.testers.runNixOSTest {
  name = "homelab-arr-media-paths";

  nodes = {
    nas = mediaNode true;
    nas_writable = mediaNode false;
  };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.nas.virtualisation.oci-containers.containers) prowlarr qbittorrent;
    in
    # Default placement: Prowlarr is outside the VPN on loopback, and qBittorrent stays inside.
    assert prowlarr.ports == [ "127.0.0.1:9696:9696" ] && prowlarr.extraOptions == [ ];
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

      libraries = {"radarr": "movies", "sonarr": "tv", "lidarr": "music"}
      for service, library in libraries.items():
          with subtest(f"{service} copies read-only staging into its own library"):
              nas.succeed(f"systemctl start podman-{service}")
              container = f"podman exec --user 1000:1000 {service}"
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
              nas.succeed(f"podman exec {service} mkdir /data/unexpected")
              nas.succeed("test ! -e /var/lib/media/unexpected")
              nas.succeed(f"systemctl stop podman-{service}")

      with subtest("default manager staging stays writable"):
          nas_writable.succeed("systemctl start podman-radarr")
          nas_writable.succeed(
              "podman exec --user 1000:1000 radarr sh -c "
              "'echo writable > /data/downloads/default-mode'"
          )
          nas_writable.succeed("grep -qx writable /var/lib/media/downloads/default-mode")
    '';
}
