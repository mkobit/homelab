{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.homelab.tailscaleSidecars;
  enabledSidecars = lib.filterAttrs (_: sidecar: sidecar.enable) cfg;
  enabledHostnames = lib.mapAttrsToList (_: sidecar: sidecar.hostname) enabledSidecars;

  mkSidecarSocketPath = name: "/run/tailscale-sidecar-${name}/tailscaled.sock";
  mkSidecarStateDir = name: "/var/lib/tailscale-sidecar-${name}";

  mkCliWrapper =
    name: sidecar:
    pkgs.writeShellScript "tailscale-sidecar-${name}-cli" ''
      exec ${sidecar.package}/bin/tailscale --socket=${lib.escapeShellArg (mkSidecarSocketPath name)} "$@"
    '';

  mkServeScript =
    name: sidecar:
    let
      socketPath = mkSidecarSocketPath name;
      tailscaleBin = "${sidecar.package}/bin/tailscale";
      upstreamUrl = "${sidecar.upstreamScheme}://${sidecar.upstreamHost}:${toString sidecar.upstreamPort}";
      tagsCsv = lib.concatStringsSep "," sidecar.tags;
      extraFlags = lib.escapeShellArgs sidecar.extraUpFlags;
      servePathArgs = lib.optionalString (
        sidecar.servePath != "/"
      ) "--set-path=${lib.escapeShellArg sidecar.servePath} ";
    in
    pkgs.writeShellScript "tailscale-sidecar-${name}-serve" ''
      set -euo pipefail

      for _ in $(seq 1 30); do
        if [ -S ${lib.escapeShellArg socketPath} ]; then
          break
        fi
        sleep 1
      done

      if [ ! -S ${lib.escapeShellArg socketPath} ]; then
        echo "Tailscale sidecar socket not ready: ${socketPath}" >&2
        exit 1
      fi

      ${lib.optionalString (sidecar.authKeyFile != null) ''
        ${tailscaleBin} --socket=${lib.escapeShellArg socketPath} up \
          --auth-key=${lib.escapeShellArg "file:${sidecar.authKeyFile}"} \
          --hostname=${lib.escapeShellArg sidecar.hostname} \
          --advertise-tags=${lib.escapeShellArg tagsCsv} \
          ${extraFlags}
      ''}

      backend_state="$(
        ${tailscaleBin} --socket=${lib.escapeShellArg socketPath} status --json 2>/dev/null \
          | ${pkgs.jq}/bin/jq -r '.BackendState // ""' || true
      )"

      if [ "$backend_state" != "Running" ]; then
        echo "Tailscale sidecar '${name}' is not authenticated yet (BackendState=$backend_state); skipping tailscale serve."
        exit 0
      fi

      ${tailscaleBin} --socket=${lib.escapeShellArg socketPath} serve --bg ${servePathArgs}${lib.escapeShellArg upstreamUrl}
    '';
in
{
  options.homelab.tailscaleSidecars = lib.mkOption {
    default = { };
    description = "Per-service Tailscale sidecars for MagicDNS HTTPS URLs (ADR 0005 Option A, ADR 0006).";
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        {
          options = {
            enable = lib.mkEnableOption "Tailscale sidecar for ${name}";

            hostname = lib.mkOption {
              type = lib.types.str;
              default = name;
              description = "MagicDNS hostname for this sidecar (<hostname>.<tailnet>.ts.net).";
            };

            upstreamHost = lib.mkOption {
              type = lib.types.str;
              default = "127.0.0.1";
              description = "Loopback IPv4 address of the local upstream service (must be 127.0.0.1 per BR-01).";
            };

            upstreamPort = lib.mkOption {
              type = lib.types.port;
              description = "Loopback TCP port of the local upstream service.";
            };

            upstreamScheme = lib.mkOption {
              type = lib.types.enum [
                "http"
                "https"
                "https+insecure"
              ];
              default = "http";
              description = "Protocol scheme used when proxying to the loopback upstream.";
            };

            servePath = lib.mkOption {
              type = lib.types.str;
              default = "/";
              description = "HTTPS path prefix exposed via tailscale serve.";
            };

            tags = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              example = [ "tag:photos" ];
              description = "Tailscale ACL tags advertised by this sidecar (required for tagged-node isolation).";
            };

            authKeyFile = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Path to a SOPS-decrypted pre-tagged auth key file (must not be in /nix/store per BR-03).";
            };

            requireKeyExpiryDisabled = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Verify that this tagged sidecar reports disabled key expiry (SEC-04).";
            };

            extraUpFlags = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Additional flags passed to tailscale up for this sidecar.";
            };

            package = lib.mkOption {
              type = lib.types.package;
              default = pkgs.tailscale;
              description = "Tailscale package used by the sidecar daemon and CLI.";
            };
          };
        }
      )
    );
  };

  config = {
    assertions = [
      {
        assertion = !(builtins.elem "tailscale0" config.networking.firewall.trustedInterfaces);
        message = "tailscale0 must never be added to networking.firewall.trustedInterfaces (BR-01, SEC-03)";
      }
      {
        assertion = builtins.length enabledHostnames == builtins.length (lib.unique enabledHostnames);
        message = "homelab.tailscaleSidecars hostnames must be unique across enabled sidecars";
      }
    ]
    ++ lib.flatten (
      lib.mapAttrsToList (name: sidecar: [
        {
          assertion = sidecar.upstreamHost == "127.0.0.1";
          message = "homelab.tailscaleSidecars.${name}.upstreamHost must be 127.0.0.1 (BR-01)";
        }
        {
          assertion = sidecar.tags != [ ] && builtins.all (tag: lib.hasPrefix "tag:" tag) sidecar.tags;
          message = "homelab.tailscaleSidecars.${name}.tags must contain at least one tag: ACL tag (ADR 0005)";
        }
        {
          assertion =
            sidecar.authKeyFile == null || !(lib.hasPrefix "/nix/store" (toString sidecar.authKeyFile));
          message = "homelab.tailscaleSidecars.${name}.authKeyFile must not reference a /nix/store path (BR-03)";
        }
        {
          assertion = sidecar.hostname != "" && !(lib.hasInfix " " sidecar.hostname);
          message = "homelab.tailscaleSidecars.${name}.hostname must be a non-empty MagicDNS label";
        }
        {
          assertion =
            !(builtins.any (
              flag:
              flag == "--advertise-exit-node"
              || lib.hasPrefix "--advertise-exit-node=" flag
              || flag == "--advertise-routes"
              || lib.hasPrefix "--advertise-routes=" flag
            ) sidecar.extraUpFlags);
          message = "homelab.tailscaleSidecars.${name}.extraUpFlags must not contain --advertise-exit-node or --advertise-routes (BR-01)";
        }
      ]) enabledSidecars
    );

    systemd.services = lib.mkMerge (
      lib.mapAttrsToList (
        name: sidecar:
        let
          serviceName = "tailscale-sidecar-${name}";
          serveServiceName = "${serviceName}-serve";
          keyExpiryServiceName = "${serviceName}-key-expiry-check";
          socketPath = mkSidecarSocketPath name;
          stateDir = mkSidecarStateDir name;
          cliWrapper = mkCliWrapper name sidecar;
        in
        {
          ${serviceName} = {
            description = "Tailscale userspace sidecar for ${name} (${sidecar.hostname})";
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];
            wantedBy = [ "multi-user.target" ];
            serviceConfig = {
              Type = "simple";
              StateDirectory = serviceName;
              StateDirectoryMode = "0700";
              RuntimeDirectory = serviceName;
              RuntimeDirectoryMode = "0700";
              ExecStart = "${sidecar.package}/bin/tailscaled --tun=userspace-networking --statedir=${stateDir} --socket=${socketPath} --port=0";
              Restart = "on-failure";
              RestartSec = "5s";
              NoNewPrivileges = true;
              PrivateTmp = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              ReadWritePaths = [ stateDir ];
            };
          };

          ${serveServiceName} = {
            description = "Configure Tailscale serve for ${name} (${sidecar.hostname})";
            after = [ "${serviceName}.service" ];
            requires = [ "${serviceName}.service" ];
            bindsTo = [ "${serviceName}.service" ];
            wantedBy = [ "multi-user.target" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              NoNewPrivileges = true;
              PrivateTmp = true;
              ProtectHome = true;
              ProtectSystem = "strict";
              ExecStart = mkServeScript name sidecar;
            };
          };
        }
        // lib.optionalAttrs sidecar.requireKeyExpiryDisabled {
          ${keyExpiryServiceName} = {
            description = "Verify tagged Tailscale sidecar ${name} has key expiry disabled (SEC-04)";
            # Order only. Requires= starts a stopped sidecar and its app.
            after = [ "${serviceName}.service" ];
            environment = {
              TAILSCALE_BIN = "${cliWrapper}";
              JQ_BIN = "${pkgs.jq}/bin/jq";
            };
            serviceConfig = {
              Type = "oneshot";
              # Skip the check while the sidecar is stopped.
              ExecCondition = "${config.systemd.package}/bin/systemctl is-active --quiet ${serviceName}.service";
              ExecStart = "${pkgs.bash}/bin/bash ${../scripts/tailscale/check-key-expiry.sh}";
            };
          };
        }
      ) enabledSidecars
    );

    systemd.timers = lib.mkMerge (
      lib.mapAttrsToList (
        name: sidecar:
        lib.optionalAttrs sidecar.requireKeyExpiryDisabled {
          "tailscale-sidecar-${name}-key-expiry-check" = {
            description = "Periodic SEC-04 Tailscale sidecar ${name} key expiry check";
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnBootSec = "5m";
              OnUnitActiveSec = "1h";
              Persistent = true;
            };
          };
        }
      ) enabledSidecars
    );
  };
}
