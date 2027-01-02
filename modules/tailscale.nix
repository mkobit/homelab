{
  config,
  lib,
  pkgs,
  ...
}:

{
  # Baseline Tailscale overlay (BR-01, ADR 0005):
  # - useRoutingFeatures = "server" switches checkReversePath to "loose" for tunnel traffic.
  # - openFirewall = false keeps UDP 41641 scoped to lanInterfaces in modules/firewall.nix.
  # - Never add tailscale0 to networking.firewall.trustedInterfaces or embed plaintext auth keys.
  services.tailscale = {
    enable = true;
    useRoutingFeatures = "server";
    openFirewall = false;
  };

  assertions = [
    {
      assertion = config.services.tailscale.useRoutingFeatures == "server";
      message = "services.tailscale.useRoutingFeatures must be \"server\" (ADR 0005)";
    }
    {
      assertion = !(builtins.elem "tailscale0" config.networking.firewall.trustedInterfaces);
      message = "tailscale0 must never be added to networking.firewall.trustedInterfaces (BR-01, SEC-03)";
    }
    {
      assertion =
        config.services.tailscale.authKeyFile == null
        || !(lib.hasPrefix "/nix/store" (toString config.services.tailscale.authKeyFile));
      message = "services.tailscale.authKeyFile must not reference a /nix/store path (BR-03)";
    }
  ];

  # SEC-04: fail if any tagged node reports a finite KeyExpiry in tailscale status --json.
  systemd.services.tailscale-key-expiry-check = {
    description = "Verify tagged Tailscale nodes have key expiry disabled (SEC-04)";
    after = [ "tailscaled.service" ];
    requires = [ "tailscaled.service" ];
    environment = {
      TAILSCALE_BIN = "${config.services.tailscale.package}/bin/tailscale";
      JQ_BIN = "${pkgs.jq}/bin/jq";
    };
    serviceConfig = {
      Type = "oneshot";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ExecStart = "${pkgs.bash}/bin/bash ${../scripts/tailscale/check-key-expiry.sh}";
    };
  };

  systemd.timers.tailscale-key-expiry-check = {
    description = "Periodic SEC-04 Tailscale tagged-node key expiry check";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5m";
      OnUnitActiveSec = "1h";
      Persistent = true;
    };
  };
}
