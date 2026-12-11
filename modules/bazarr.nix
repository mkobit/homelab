{
  config,
  lib,
  ...
}:

let
  ociImage = import ../lib/oci-image.nix { inherit lib; };
  cfg = config.homelab.bazarr;

  defaultDataRoot =
    if (config.homelab.storage.dataPoolMountpoint or null) != null then
      "${config.homelab.storage.dataPoolMountpoint}/media"
    else
      "/var/lib/media";

  pathMatchesOrInside =
    root: candidate:
    let
      normRoot = lib.removeSuffix "/" (toString root);
      normCandidate = lib.removeSuffix "/" (toString candidate);
    in
    normCandidate == normRoot || lib.hasPrefix "${normRoot}/" normCandidate;
in
{
  options.homelab.bazarr = {
    enable = lib.mkEnableOption "Bazarr automatic English subtitle enrichment OCI container";

    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Host IPv4 address bound for Bazarr (must stay 127.0.0.1 per BR-01).";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 6767;
      description = "Loopback HTTP port for Bazarr WebUI and API.";
    };

    puid = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      description = "Numeric UID passed to the Bazarr container via PUID.";
    };

    pgid = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      description = "Numeric GID passed to the Bazarr container via PGID.";
    };

    timezone = lib.mkOption {
      type = lib.types.str;
      default = "UTC";
      description = "Timezone passed to the Bazarr container via TZ.";
    };

    configDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/bazarr/config";
      description = "Host directory holding Bazarr /config state.";
    };

    dataRoot = lib.mkOption {
      type = lib.types.str;
      default = defaultDataRoot;
      description = "Host media root shared with Jellyfin for subtitle placement alongside movies and TV.";
    };

    moviesSubdir = lib.mkOption {
      type = lib.types.str;
      default = "movies";
      description = "Subdirectory under dataRoot mounted at /data/movies inside Bazarr.";
    };

    tvSubdir = lib.mkOption {
      type = lib.types.str;
      default = "tv";
      description = "Subdirectory under dataRoot mounted at /data/tv inside Bazarr.";
    };

    environmentFiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Runtime environment files (for example SOPS-decrypted /run/secrets/* paths, never /nix/store).";
    };

    tailscaleSidecar = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Expose Bazarr over Tailscale HTTPS via homelab.tailscaleSidecars.bazarr.";
      };

      hostname = lib.mkOption {
        type = lib.types.str;
        default = "bazarr";
        description = "MagicDNS hostname for the Bazarr Tailscale sidecar.";
      };

      tags = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "tag:admin-apps" ];
        description = "Tailscale ACL tags advertised by the Bazarr sidecar (must stay tag:admin-apps).";
      };

      authKeyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Path to a SOPS-decrypted pre-tagged auth key file for the Bazarr sidecar.";
      };
    };
  }
  // {
    image = lib.mkOption {
      type = ociImage.imageType;
      default = ociImage.catalog.bazarr;
      description = "Pinned OCI container image for Bazarr (never :latest).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.listenAddress == "127.0.0.1";
        message = "homelab.bazarr.listenAddress must be 127.0.0.1 (BR-01).";
      }
      {
        assertion = config.networking.firewall.filterForward;
        message = "networking.firewall.filterForward must be true to prevent container DNAT bypasses (BR-01, SEC-02).";
      }
      {
        assertion = !(builtins.elem cfg.port config.networking.firewall.allowedTCPPorts);
        message = "homelab.bazarr.port must not be opened in networking.firewall.allowedTCPPorts (BR-01).";
      }
      {
        assertion = !(builtins.any (p: lib.hasPrefix "/nix/store" (toString p)) cfg.environmentFiles);
        message = "homelab.bazarr.environmentFiles must not reference /nix/store paths (BR-03).";
      }
      {
        assertion =
          cfg.tailscaleSidecar.authKeyFile == null
          || !(lib.hasPrefix "/nix/store" (toString cfg.tailscaleSidecar.authKeyFile));
        message = "homelab.bazarr.tailscaleSidecar.authKeyFile must not reference /nix/store paths (BR-03).";
      }
      {
        assertion = !cfg.tailscaleSidecar.enable || cfg.tailscaleSidecar.tags == [ "tag:admin-apps" ];
        message = "homelab.bazarr.tailscaleSidecar.tags must remain strictly [ \"tag:admin-apps\" ] (homelab-h89.1, ADR 0005).";
      }
      {
        assertion =
          !(
            (config.homelab.torrentStack.enable or false)
            && (config.homelab.torrentStack.bazarr.enable or false)
          );
        message = "Disable homelab.torrentStack.bazarr.enable when homelab.bazarr.enable is true to avoid containers.bazarr collision.";
      }
      {
        assertion =
          !(config.homelab.backups.enable or false)
          || !(builtins.any (
            p:
            pathMatchesOrInside cfg.configDir p
            || pathMatchesOrInside cfg.dataRoot p
            || pathMatchesOrInside "${cfg.dataRoot}/${cfg.moviesSubdir}" p
            || pathMatchesOrInside "${cfg.dataRoot}/${cfg.tvSubdir}" p
          ) (config.homelab.backups.paths or [ ]));
        message = "homelab.backups.paths must not include Bazarr config or replaceable media/subtitle roots (BR-05).";
      }
    ];

    systemd.tmpfiles.rules = [
      "d ${cfg.configDir} 0750 ${toString cfg.puid} ${toString cfg.pgid} -"
      "f ${cfg.configDir}/.nobackup 0644 root root -"
    ];

    virtualisation = {
      podman.enable = lib.mkDefault true;
      oci-containers = {
        backend = lib.mkDefault "podman";
        containers.bazarr = {
          inherit (cfg) image environmentFiles;
          ports = [ "127.0.0.1:${toString cfg.port}:6767" ];
          volumes = [
            "${cfg.configDir}:/config"
            "${cfg.dataRoot}/${cfg.moviesSubdir}:/data/movies"
            "${cfg.dataRoot}/${cfg.tvSubdir}:/data/tv"
          ];
          environment = {
            PUID = toString cfg.puid;
            PGID = toString cfg.pgid;
            TZ = cfg.timezone;
          };
        };
      };
    };

    homelab.tailscaleSidecars = lib.mkIf cfg.tailscaleSidecar.enable {
      bazarr = {
        enable = true;
        upstreamHost = "127.0.0.1";
        upstreamPort = cfg.port;
        inherit (cfg.tailscaleSidecar) hostname tags authKeyFile;
      };
    };
  };
}
