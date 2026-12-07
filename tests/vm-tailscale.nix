# NixOS VM verification test for modules/tailscale.nix and SEC-04 key-expiry check.
{
  pkgs,
  firewallModule ? ../modules/firewall.nix,
  tailscaleModule ? ../modules/tailscale.nix,
}:

pkgs.testers.runNixOSTest {
  name = "homelab-tailscale-sec04";

  nodes.nas =
    { config, pkgs, ... }:
    {
      imports = [
        firewallModule
        tailscaleModule
      ];

      assertions = [
        {
          assertion = config.services.tailscale.useRoutingFeatures == "server";
          message = "useRoutingFeatures must be server";
        }
        {
          assertion = !(builtins.elem "tailscale0" config.networking.firewall.trustedInterfaces);
          message = "tailscale0 must not be in trustedInterfaces";
        }
      ];

      environment.systemPackages = with pkgs; [
        bash
        jq
      ];
    };

  testScript = ''
    start_all()

    nas.wait_for_unit("multi-user.target")
    nas.wait_for_unit("tailscaled.service")
    nas.wait_for_unit("tailscale-key-expiry-check.timer")

    nas.succeed("systemctl is-enabled tailscaled.service")
    nas.succeed("systemctl is-enabled tailscale-key-expiry-check.timer")
    rpfilter_rules = nas.succeed("nft list chain inet nixos-fw rpfilter")
    assert "fib saddr . mark check exists accept" in rpfilter_rules, f"Missing loose rpfilter rule: {rpfilter_rules}"
    assert "fib saddr . mark . iif" not in rpfilter_rules, f"Unexpected strict rpfilter rule: {rpfilter_rules}"

    # Validate SEC-04 key-expiry check logic against mock tailscale status --json payloads.
    nas.succeed("JQ_BIN=${pkgs.jq}/bin/jq ${pkgs.bash}/bin/bash ${../scripts/tailscale}/test-check-key-expiry.sh")
  '';
}
