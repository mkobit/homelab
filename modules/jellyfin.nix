{
  config,
  lib,
  ...
}:

let
  ociImage = import ../lib/oci-image.nix { inherit lib; };
  cfg = config.homelab.jellyfin;
  inherit (config.users.groups) render video;

  stateDirectoryRule =
    path:
    let
      escapedPath = lib.strings.escapeC [
        " "
        "\t"
        "\n"
        "\r"
        "\\"
        "\""
        "'"
      ] (lib.replaceStrings [ "%" ] [ "%%" ] path);
    in
    "d ${escapedPath} :0750 :${toString cfg.puid} :${toString cfg.pgid} -";

  defaultDataRoot =
    if (config.homelab.storage.dataPoolMountpoint or null) != null then
      "${config.homelab.storage.dataPoolMountpoint}/media"
    else
      "/var/lib/media";
in
{
  options.homelab.jellyfin = {
    enable = lib.mkEnableOption "Jellyfin media server OCI container";

    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Host IPv4 address bound for Jellyfin (must stay 127.0.0.1 per BR-01).";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8096;
      description = "Loopback HTTP port for Jellyfin WebUI and API.";
    };

    puid = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      description = "Numeric UID used by the Jellyfin container process.";
    };

    pgid = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      description = "Numeric primary GID used by the Jellyfin container process.";
    };

    timezone = lib.mkOption {
      type = lib.types.str;
      default = "UTC";
      description = "Timezone passed to the Jellyfin container via TZ.";
    };

    configDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/jellyfin/config";
      description = ''
        Host directory holding Jellyfin /config state.
        Before you switch from a root-run container, stop Jellyfin and back up
        this directory. Give the configured UID and GID ownership of this
        directory and its contents before you start the new container.
      '';
    };

    cacheDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/jellyfin/cache";
      description = ''
        Host directory holding Jellyfin /cache state.
        Before you switch from a root-run container, stop Jellyfin and give the
        configured UID and GID ownership of this directory and its contents.
      '';
    };

    dataRoot = lib.mkOption {
      type = lib.types.str;
      default = defaultDataRoot;
      description = "Host media root mounted at /data for unified ZFS hardlinks.";
    };

    environmentFiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Runtime environment files (for example SOPS-decrypted /run/secrets/* paths, never /nix/store).";
    };

    vaapi = {
      enable = lib.mkEnableOption "AMD VA-API hardware transcoding for Jellyfin";

      renderDevice = lib.mkOption {
        type = lib.types.str;
        default = "/dev/dri/renderD128";
        description = "DRM render node device passed to Jellyfin when VA-API is enabled.";
      };

      enableAv1Decode = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable AV1 hardware decode (must remain false on AMD Vega iGPUs).";
      };
    };

    tailscaleSidecar = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Expose Jellyfin over Tailscale HTTPS via homelab.tailscaleSidecars.jellyfin.";
      };

      hostname = lib.mkOption {
        type = lib.types.str;
        default = "jellyfin";
        description = "MagicDNS hostname for the Jellyfin Tailscale sidecar.";
      };

      tags = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "tag:media" ];
        description = "Tailscale ACL tags advertised by the Jellyfin sidecar.";
      };

      authKeyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Path to a SOPS-decrypted pre-tagged auth key file for the Jellyfin sidecar.";
      };
    };
  }
  // {
    image = lib.mkOption {
      type = ociImage.imageType;
      default = ociImage.catalog.jellyfin;
      description = "Pinned OCI container image for Jellyfin (never :latest).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.listenAddress == "127.0.0.1";
        message = "homelab.jellyfin.listenAddress must be 127.0.0.1 (BR-01).";
      }
      {
        assertion = config.networking.firewall.filterForward;
        message = "networking.firewall.filterForward must be true to prevent container DNAT bypasses (BR-01, SEC-02).";
      }
      {
        assertion = !(builtins.any (p: lib.hasPrefix "/nix/store" (toString p)) cfg.environmentFiles);
        message = "homelab.jellyfin.environmentFiles must not reference /nix/store paths (BR-03).";
      }
      {
        assertion = !cfg.vaapi.enable || !cfg.vaapi.enableAv1Decode;
        message = "homelab.jellyfin.vaapi.enableAv1Decode must be false when VA-API is enabled on AMD Vega iGPUs.";
      }
      {
        assertion = !cfg.vaapi.enable || lib.hasPrefix "/dev/dri/" cfg.vaapi.renderDevice;
        message = "homelab.jellyfin.vaapi.renderDevice must be a /dev/dri/* device path.";
      }
      {
        assertion = !cfg.vaapi.enable || (render.gid != null && video.gid != null);
        message = "Jellyfin VA-API requires fixed GIDs for the NixOS render and video groups.";
      }
    ];

    systemd.tmpfiles.rules = map stateDirectoryRule (
      lib.unique [
        cfg.configDir
        cfg.cacheDir
      ]
    );

    virtualisation = {
      podman.enable = lib.mkDefault true;
      oci-containers = {
        backend = lib.mkDefault "podman";
        containers.jellyfin = {
          inherit (cfg) image environmentFiles;
          ports = [ "127.0.0.1:${toString cfg.port}:8096" ];
          volumes = [
            "${cfg.configDir}:/config"
            "${cfg.cacheDir}:/cache"
            "${cfg.dataRoot}:/data"
          ];
          environment = {
            TZ = cfg.timezone;
          }
          // lib.optionalAttrs cfg.vaapi.enable {
            LIBVA_DRIVER_NAME = "radeonsi";
          };
          extraOptions = [
            "--user=${toString cfg.puid}:${toString cfg.pgid}"
          ]
          ++ lib.optionals cfg.vaapi.enable [
            "--device=${cfg.vaapi.renderDevice}:${cfg.vaapi.renderDevice}"
            "--group-add=${toString render.gid}"
            "--group-add=${toString video.gid}"
          ];
        };
      };
    };

    homelab.tailscaleSidecars = lib.mkIf cfg.tailscaleSidecar.enable {
      jellyfin = {
        enable = true;
        upstreamHost = "127.0.0.1";
        upstreamPort = cfg.port;
        inherit (cfg.tailscaleSidecar) hostname tags authKeyFile;
      };
    };
  };
}
