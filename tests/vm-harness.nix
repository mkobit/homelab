# NixOS VM verification test for the local runnable QEMU VM harness (BR-01, BR-03, ADR 0006).
{
  pkgs,
  nasModules,
  tailscaleSidecarModule ? ../modules/tailscale-sidecar.nix,
  nasVmModule ? ../hosts/nas-vm,
}:

pkgs.testers.runNixOSTest {
  name = "nas-vm-harness";

  nodes.nas =
    { config, ... }:
    {
      imports = nasModules ++ [
        tailscaleSidecarModule
        nasVmModule
      ];

      assertions = [
        {
          assertion = config.homelab.storage.bootDevice == null;
          message = "homelab.storage.bootDevice must remain null before procurement";
        }
        {
          assertion = config.homelab.storage.dataPoolDevices == [ ];
          message = "homelab.storage.dataPoolDevices must remain empty before procurement";
        }
        {
          assertion = !(builtins.elem "tailscale0" config.networking.firewall.trustedInterfaces);
          message = "tailscale0 must not be in trustedInterfaces";
        }
      ];
    };

  testScript = ''
    start_all()

    nas.wait_for_unit("multi-user.target")
    nas.succeed("podman --version")
    nas.succeed("nft list ruleset | grep -q '41641'")
    nas.fail("nft list ruleset | grep -q '8096'")
    nas.succeed("findmnt -n -o FSTYPE /var/lib/media | grep -q '^tmpfs$'")
    nas.wait_for_unit("tailscale-sidecar-smoke.service")
    nas.succeed("test -S /run/tailscale-sidecar-smoke/tailscaled.sock")
  '';
}
