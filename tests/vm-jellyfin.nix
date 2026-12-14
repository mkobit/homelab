# NixOS VM verification test for modules/jellyfin.nix (BR-01, BR-03, ADR 0005, ADR 0006).
{
  pkgs,
  firewallModule ? ../modules/firewall.nix,
  tailscaleModule ? ../modules/tailscale.nix,
  tailscaleSidecarModule ? ../modules/tailscale-sidecar.nix,
  jellyfinModule ? ../modules/jellyfin.nix,
}:

let
  fixtureImage = pkgs.dockerTools.buildImage {
    name = "localhost/jellyfin-scope-fixture";
    tag = "test";
    copyToRoot = pkgs.busybox;
    config.Cmd = [
      "/bin/sleep"
      "3600"
    ];
  };
in
pkgs.testers.runNixOSTest {
  name = "homelab-jellyfin";

  nodes = {
    nas =
      { lib, ... }:
      {
        imports = [
          firewallModule
          tailscaleModule
          tailscaleSidecarModule
          jellyfinModule
        ];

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

        virtualisation.oci-containers.containers.jellyfin = {
          autoStart = false;
          image = lib.mkForce "localhost/jellyfin-scope-fixture:test";
          imageFile = fixtureImage;
          pull = "never";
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
        imports = [
          firewallModule
          tailscaleModule
          tailscaleSidecarModule
          jellyfinModule
        ];

        homelab.jellyfin.enable = false;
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
      assert "PUID=" not in jellyfin_unit and "PGID=" not in jellyfin_unit, "Unexpected legacy UID/GID variables"
      assert "--device=/dev/dri/renderD128:/dev/dri/renderD128" in jellyfin_unit, "Expected render node mapping"
      assert set(re.findall(r"--group-add=[0-9]+", jellyfin_unit)) == {
          "--group-add=611",
          "--group-add=612",
      }, "Expected host render and video supplementary GIDs"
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

      # ADR 0006: disabled module must not register container or sidecar units.
      nas_disabled.fail("systemctl list-unit-files | grep -q podman-jellyfin")
      nas_disabled.fail("systemctl list-unit-files | grep -q tailscale-sidecar-jellyfin")
    '';
}
