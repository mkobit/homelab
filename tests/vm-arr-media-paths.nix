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
in
pkgs.testers.runNixOSTest {
  name = "homelab-arr-media-paths";

  nodes.nas =
    { lib, ... }:
    {
      imports = [
        firewallModule
        vpnNetnsModule
        torrentStackModule
      ];

      homelab.torrentStack = {
        enable = true;
        qbittorrent.enable = false;
        prowlarr.enable = false;
      };

      virtualisation.oci-containers.containers =
        lib.genAttrs
          [
            "radarr"
            "sonarr"
            "lidarr"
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

  testScript = ''
    nas.wait_for_unit("multi-user.target")

    libraries = {"radarr": "movies", "sonarr": "tv", "lidarr": "music"}
    for service, library in libraries.items():
        with subtest(f"{service} imports through its own library path"):
            nas.succeed(f"systemctl start podman-{service}")
            nas.succeed(
                f"podman exec --user 1000:1000 {service} "
                f"cp /data/downloads/source /data/{library}/imported"
            )
            nas.succeed(
                f"cmp /var/lib/media/downloads/source /var/lib/media/{library}/imported"
            )
            for sibling in sorted({"movies", "tv", "music", "config"} - {library}):
                nas.fail(f"podman exec {service} cat /data/{sibling}/private")
            nas.fail(f"podman exec {service} cat /data/.private/sample")
            nas.succeed(f"podman exec {service} mkdir /data/unexpected")
            nas.succeed("test ! -e /var/lib/media/unexpected")
            nas.succeed(f"systemctl stop podman-{service}")
  '';
}
