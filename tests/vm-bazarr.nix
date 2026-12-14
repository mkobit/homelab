# NixOS VM verification test for modules/bazarr.nix (BR-01, BR-03, BR-05, ADR 0005, ADR 0006).
{
  pkgs,
  firewallModule ? ../modules/firewall.nix,
  tailscaleModule ? ../modules/tailscale.nix,
  tailscaleSidecarModule ? ../modules/tailscale-sidecar.nix,
  backupsModule ? ../modules/backups.nix,
  jellyfinModule ? ../modules/jellyfin.nix,
  bazarrModule ? ../modules/bazarr.nix,
}:

pkgs.testers.runNixOSTest {
  name = "homelab-bazarr";

  nodes = {
    nas =
      { lib, ... }:
      {
        imports = [
          firewallModule
          tailscaleModule
          tailscaleSidecarModule
          backupsModule
          jellyfinModule
          bazarrModule
        ];

        homelab = {
          jellyfin = {
            enable = true;
            vaapi.enable = false;
          };

          bazarr.enable = true;

          backups = {
            enable = true;
            repository = "/var/lib/restic-repo";
            repositoryFile = null;
            passwordFile = "/run/secrets/restic-password";
            environmentFile = null;
          };
        };

        # Avoid pulling OCI images inside the offline test VM.
        systemd.services = {
          podman-jellyfin.wantedBy = lib.mkForce [ ];
          podman-bazarr.wantedBy = lib.mkForce [ ];
        };
      };

    nas_disabled =
      { ... }:
      {
        imports = [
          firewallModule
          tailscaleModule
          tailscaleSidecarModule
          bazarrModule
        ];

        homelab.bazarr.enable = false;
      };
  };

  testScript =
    { nodes, ... }:
    ''
      import re

      start_all()

      nas.wait_for_unit("multi-user.target")
      nas_disabled.wait_for_unit("multi-user.target")

      # Verify podman-bazarr.service ExecStart script without pulling the OCI image.
      bazarr_exec_start = nas.succeed("systemctl show -p ExecStart --value podman-bazarr.service")
      bazarr_exec_path = bazarr_exec_start.split("path=")[1].split()[0].rstrip(";")
      bazarr_unit = nas.succeed(f"cat {bazarr_exec_path}")
      assert "127.0.0.1:6767:6767" in bazarr_unit, "Expected loopback port binding 127.0.0.1:6767:6767"
      assert "/var/lib/bazarr/config:/config" in bazarr_unit, "Expected Bazarr config mount"
      assert "/var/lib/media/movies:/data/movies" in bazarr_unit, "Expected shared movies mount"
      assert "/var/lib/media/tv:/data/tv" in bazarr_unit, "Expected shared tv mount"
      image = "${nodes.nas.homelab.bazarr.image}"
      assert re.fullmatch(r"[a-z0-9.-]+/[a-z0-9._/-]+:[^:@]+@sha256:[0-9a-f]{64}", image), "Expected digest-pinned Bazarr image"
      assert image in bazarr_unit, "Expected evaluated Bazarr image reference in unit"
      assert "/data/downloads" not in bazarr_unit, "Bazarr must not mount /data/downloads"

      # Verify Jellyfin can read the same movie and TV paths as Bazarr.
      jellyfin_exec_start = nas.succeed("systemctl show -p ExecStart --value podman-jellyfin.service")
      jellyfin_exec_path = jellyfin_exec_start.split("path=")[1].split()[0].rstrip(";")
      jellyfin_unit = nas.succeed(f"cat {jellyfin_exec_path}")
      assert "/var/lib/media/movies:/data/movies:ro" in jellyfin_unit, "Expected read-only movie playback"
      assert "/var/lib/media/tv:/data/tv:ro" in jellyfin_unit, "Expected read-only TV playback"
      assert "/var/lib/media:/data" not in jellyfin_unit, "Jellyfin must not mount the whole media root"
      assert "${nodes.nas.homelab.jellyfin.image}" in jellyfin_unit, "Expected pinned Jellyfin image in unit"

      # Verify Tailscale sidecar units are active and enabled.
      nas.wait_for_unit("tailscale-sidecar-bazarr.service")
      nas.wait_for_unit("tailscale-sidecar-bazarr-serve.service")
      nas.wait_for_unit("tailscale-sidecar-bazarr-key-expiry-check.timer")
      nas.succeed("systemctl is-enabled tailscale-sidecar-bazarr.service")
      nas.succeed("systemctl is-enabled tailscale-sidecar-bazarr-key-expiry-check.timer")

      # BR-01: port 6767 must never be opened in host nftables.
      nas.fail("nft list ruleset | grep -q '6767'")

      # BR-05: Bazarr config sentinel exists and restic excludes replaceable metadata.
      nas.succeed("test -f /var/lib/bazarr/config/.nobackup")
      restic_cat = nas.succeed("systemctl cat restic-backups-offsite.service")
      restic_exec_start = nas.succeed("systemctl show -p ExecStart --value restic-backups-offsite.service")
      restic_exec_path = restic_exec_start.split("path=")[1].split()[0].rstrip(";")
      restic_script = nas.succeed(f"cat {restic_exec_path}")
      restic_blob = restic_cat + "\n" + restic_script
      for exclude_file in re.findall(r"--exclude-file[= ](\S+)", restic_blob):
        restic_blob += "\n" + nas.succeed(f"cat {exclude_file}")

      assert "--exclude-if-present" in restic_blob and ".nobackup" in restic_blob, (
        "Expected restic --exclude-if-present .nobackup"
      )
      assert "**/subtitles" in restic_blob, "Expected **/subtitles in restic exclusions"
      assert "/var/lib/bazarr" in restic_blob, "Expected /var/lib/bazarr in restic exclusions"

      for line in restic_script.splitlines():
        if "restic" in line and "backup" in line:
          assert "/var/lib/bazarr" not in line, "Bazarr config must not be in restic backup paths"
          assert "/var/lib/media" not in line, "Media root must not be in restic backup paths"

      # ADR 0006: disabled module must not register container or sidecar units.
      nas_disabled.fail("systemctl list-unit-files | grep -q podman-bazarr")
      nas_disabled.fail("systemctl list-unit-files | grep -q tailscale-sidecar-bazarr")
    '';
}
