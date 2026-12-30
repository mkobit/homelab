# NixOS VM verification test for modules/tailscale-sidecar.nix (BR-01, BR-03, SEC-04, ADR 0006).
{
  pkgs,
  firewallModule ? ../modules/firewall.nix,
  tailscaleModule ? ../modules/tailscale.nix,
  tailscaleSidecarModule ? ../modules/tailscale-sidecar.nix,
}:

let
  inherit (pkgs) lib;

  modules = [
    firewallModule
    tailscaleModule
    tailscaleSidecarModule
  ];

  extraUpFlagsFailures =
    extraUpFlags:
    let
      evaluated = import (pkgs.path + "/nixos/lib/eval-config.nix") {
        inherit (pkgs.stdenv.hostPlatform) system;
        modules = modules ++ [
          {
            homelab.tailscaleSidecars.app = {
              enable = true;
              upstreamPort = 8080;
              tags = [ "tag:admin-apps" ];
              inherit extraUpFlags;
            };
          }
        ];
      };
    in
    map (failed: failed.message) (
      lib.filter (
        item: !item.assertion && lib.hasInfix "extraUpFlags" item.message
      ) evaluated.config.assertions
    );
in
assert extraUpFlagsFailures [ ] == [ ];
assert extraUpFlagsFailures [ "--accept-dns=false" ] == [ ];
assert extraUpFlagsFailures [ "--advertise-exit-node" ] != [ ];
assert extraUpFlagsFailures [ "--advertise-exit-node=true" ] != [ ];
assert extraUpFlagsFailures [ "--advertise-routes=192.168.1.0/24" ] != [ ];
assert extraUpFlagsFailures [ "--advertise-routes" "10.0.0.0/8" ] != [ ];
pkgs.testers.runNixOSTest {
  name = "homelab-tailscale-sidecar";

  nodes.nas =
    { config, pkgs, ... }:
    {
      imports = [
        firewallModule
        tailscaleModule
        tailscaleSidecarModule
      ];

      homelab.tailscaleSidecars = {
        immich = {
          enable = true;
          hostname = "immich";
          upstreamPort = 2283;
          tags = [ "tag:photos" ];
        };

        jellyfin = {
          enable = true;
          hostname = "jellyfin";
          upstreamPort = 8096;
          tags = [ "tag:media" ];
        };

        disabled-app = {
          enable = false;
          hostname = "disabled-app";
          upstreamPort = 9999;
          tags = [ "tag:admin-apps" ];
        };
      };

      assertions = [
        {
          assertion = !(builtins.elem "tailscale0" config.networking.firewall.trustedInterfaces);
          message = "tailscale0 must not be in trustedInterfaces";
        }
        {
          assertion = config.homelab.tailscaleSidecars.immich.upstreamHost == "127.0.0.1";
          message = "immich sidecar must use 127.0.0.1 loopback upstream";
        }
        {
          assertion = config.homelab.tailscaleSidecars.jellyfin.upstreamHost == "127.0.0.1";
          message = "jellyfin sidecar must use 127.0.0.1 loopback upstream";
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

    for svc in ("immich", "jellyfin"):
        nas.wait_for_unit(f"tailscale-sidecar-{svc}.service")
        nas.wait_for_unit(f"tailscale-sidecar-{svc}-serve.service")
        nas.wait_for_unit(f"tailscale-sidecar-{svc}-key-expiry-check.timer")
        nas.succeed(f"systemctl is-enabled tailscale-sidecar-{svc}.service")
        nas.succeed(f"systemctl is-enabled tailscale-sidecar-{svc}-key-expiry-check.timer")
        nas.succeed(f"test -S /run/tailscale-sidecar-{svc}/tailscaled.sock")
        nas.succeed(f"stat -c '%a' /var/lib/tailscale-sidecar-{svc} | grep -qx '700'")
        nas.succeed(f"stat -c '%a' /run/tailscale-sidecar-{svc} | grep -qx '700'")
        nas.succeed(f"systemctl show -p NoNewPrivileges --value tailscale-sidecar-{svc}-serve.service | grep -qx 'yes'")
        nas.succeed(f"systemctl show -p PrivateTmp --value tailscale-sidecar-{svc}-serve.service | grep -qx 'yes'")
        nas.succeed(f"systemctl show -p ProtectHome --value tailscale-sidecar-{svc}-serve.service | grep -qx 'yes'")
        nas.succeed(f"systemctl show -p ProtectSystem --value tailscale-sidecar-{svc}-serve.service | grep -qx 'strict'")

    # Per-service enable toggle: disabled sidecars must not register units.
    nas.fail("systemctl list-unit-files | grep -q tailscale-sidecar-disabled-app")

    # BR-01: upstream ports must remain loopback-only and never opened in host nftables.
    nas.fail("nft list ruleset | grep -qE '2283|8096'")

    immich_serve_script = nas.succeed(
        "systemctl show -p ExecStart --value tailscale-sidecar-immich-serve.service"
    )
    assert "http://127.0.0.1:2283" in nas.succeed(
        f"cat {immich_serve_script.split(';')[0].strip().split('path=')[1].split()[0]}"
    ), "Expected loopback upstream 127.0.0.1:2283 in immich serve script"
  '';
}
