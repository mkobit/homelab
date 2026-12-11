# NixOS VM verification test for modules/jellyfin.nix (BR-01, BR-03, ADR 0005, ADR 0006).
{
  pkgs,
  firewallModule ? ../modules/firewall.nix,
  tailscaleModule ? ../modules/tailscale.nix,
  tailscaleSidecarModule ? ../modules/tailscale-sidecar.nix,
  jellyfinModule ? ../modules/jellyfin.nix,
}:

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
          vaapi.enable = false;
        };

        # Avoid pulling OCI images inside the offline test VM.
        systemd.services.podman-jellyfin.wantedBy = lib.mkForce [ ];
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

      start_all()

      nas.wait_for_unit("multi-user.target")
      nas_disabled.wait_for_unit("multi-user.target")

      # Verify podman-jellyfin.service ExecStart script without pulling the OCI image.
      exec_start = nas.succeed("systemctl show -p ExecStart --value podman-jellyfin.service")
      exec_path = exec_start.split("path=")[1].split()[0].rstrip(";")
      jellyfin_unit = nas.succeed(f"cat {exec_path}")
      assert "127.0.0.1:8096:8096" in jellyfin_unit, "Expected loopback port binding 127.0.0.1:8096:8096"
      assert ":/data" in jellyfin_unit, "Expected unified media hardlink mount :/data"
      image = "${nodes.nas.homelab.jellyfin.image}"
      assert re.fullmatch(r"[a-z0-9.-]+/[a-z0-9._/-]+:[^:@]+@sha256:[0-9a-f]{64}", image), "Expected digest-pinned Jellyfin image"
      assert image in jellyfin_unit, "Expected evaluated Jellyfin image reference in unit"

      # Verify Tailscale sidecar units are active and enabled.
      nas.wait_for_unit("tailscale-sidecar-jellyfin.service")
      nas.wait_for_unit("tailscale-sidecar-jellyfin-serve.service")
      nas.wait_for_unit("tailscale-sidecar-jellyfin-key-expiry-check.timer")
      nas.succeed("systemctl is-enabled tailscale-sidecar-jellyfin.service")
      nas.succeed("systemctl is-enabled tailscale-sidecar-jellyfin-key-expiry-check.timer")

      # BR-01: port 8096 must never be opened in host nftables.
      nas.fail("nft list ruleset | grep -q '8096'")

      # ADR 0006: disabled module must not register container or sidecar units.
      nas_disabled.fail("systemctl list-unit-files | grep -q podman-jellyfin")
      nas_disabled.fail("systemctl list-unit-files | grep -q tailscale-sidecar-jellyfin")
    '';
}
