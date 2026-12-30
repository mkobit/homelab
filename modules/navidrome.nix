# Navidrome music server (ADR 0010). The Subsonic API is available to clients inside the tailnet.
{
  config,
  lib,
  ...
}:

let
  ociImage = import ../lib/oci-image.nix { inherit lib; };
  linuxserver = import ../lib/linuxserver.nix;
  cfg = config.homelab.navidrome;

  dataPoolMountpoint = config.homelab.storage.dataPoolMountpoint or null;
  defaultDataRoot =
    if dataPoolMountpoint != null then
      dataPoolMountpoint
    else
      "/${config.homelab.storage.dataPoolName or "tank"}";
in
{
  imports = [ ./app-networks.nix ];

  options.homelab.navidrome = {
    enable = lib.mkEnableOption "Navidrome music server OCI container";

    port = lib.mkOption {
      type = lib.types.port;
      default = 4533;
      description = "Loopback HTTP port for the Navidrome web UI and Subsonic API.";
    };

    uid = lib.mkOption {
      type = lib.types.int;
      default = 2102;
      description = "Numeric UID of the Navidrome process. It must be able to read musicDir.";
    };

    gid = lib.mkOption {
      type = lib.types.int;
      default = 2102;
      description = "Numeric GID of the Navidrome process. It must be able to read musicDir.";
    };

    mediaGid = lib.mkOption {
      type = lib.types.int;
      default = 2100;
      description = "Numeric supplementary GID for reading the shared music library.";
    };

    musicDir = lib.mkOption {
      type = lib.types.str;
      default = "${defaultDataRoot}/music";
      defaultText = lib.literalMD "`music` below the data pool mount point";
      description = "Host music library, mounted read-only. It must exist before the service starts.";
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/navidrome";
      description = "Host directory for the SQLite database and cache. Keep it on NVMe, not on the data pool.";
    };

    environmentFiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Runtime environment files, for example a SOPS-decrypted /run/secrets path with ND_PASSWORDENCRYPTIONKEY. Set that key before you create the first account and keep it with the recovery secrets; without it, Navidrome uses a built-in key. The service does not start while a file is missing.";
    };

    tailscaleSidecar = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Expose Navidrome over Tailscale HTTPS as the host name music with tag:music. On a new or reset instance, anyone who can connect can create the admin account, so use homelab.appCredentials. It keeps the sidecar off until the account exists.";
      };

      authKeyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Path to a SOPS-decrypted pre-tagged auth key file for the music sidecar.";
      };
    };
  }
  // {
    image = lib.mkOption {
      type = ociImage.imageType;
      default = ociImage.catalog.navidrome;
      description = "Pinned OCI container image for Navidrome (never :latest).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.networking.firewall.filterForward;
        message = "networking.firewall.filterForward must be true to prevent container DNAT bypasses (BR-01, SEC-02).";
      }
      {
        assertion = !(builtins.any (lib.hasPrefix "/nix/store") cfg.environmentFiles);
        message = "homelab.navidrome.environmentFiles must not reference /nix/store paths (BR-03).";
      }
    ];

    systemd = {
      tmpfiles.rules = [ "d ${cfg.dataDir} 0750 ${toString cfg.uid} ${toString cfg.gid} -" ];
      services.podman-navidrome.unitConfig.ConditionPathExists = cfg.environmentFiles;
    };

    users = lib.mkMerge [
      (linuxserver.account {
        inherit (cfg) uid gid;
      })
      {
        groups."media-${toString cfg.mediaGid}" = {
          gid = cfg.mediaGid;
        };
      }
    ];

    virtualisation = {
      podman.enable = lib.mkDefault true;
      oci-containers = {
        backend = lib.mkDefault "podman";
        containers.navidrome = {
          inherit (cfg) image environmentFiles;
          ports = [ "127.0.0.1:${toString cfg.port}:4533" ];
          volumes = [
            "${cfg.dataDir}:/data"
            "${cfg.musicDir}:/music:ro"
          ];
          # These values take precedence over environmentFiles.
          environment = {
            # Do not wake the hard disks on a timer. The file watcher still finds new music.
            ND_SCANNER_SCHEDULE = "0";
            # Reverse-proxy authentication stays off, so a forged user header has no effect.
            ND_EXTAUTH_TRUSTEDSOURCES = "";
            ND_ENABLEINSIGHTSCOLLECTOR = "false";
          };
          extraOptions = [
            "--user=${toString cfg.uid}:${toString cfg.gid}"
            "--group-add=${toString cfg.mediaGid}"
            "--cap-drop=ALL"
            "--security-opt=no-new-privileges"
            # Podman puts the container in its own cgroup, so MemoryMax on the unit does not limit it.
            "--memory=512m"
          ];
        };
      };
    };

    homelab.appNetworks.apps.navidrome = {
      number = 102;
      inherit (cfg) port;
    };

    homelab.tailscaleSidecars.navidrome = lib.mkIf cfg.tailscaleSidecar.enable {
      enable = true;
      hostname = "music";
      upstreamPort = cfg.port;
      # Do not use tag:media, because travel TVs can connect to it.
      tags = [ "tag:music" ];
      inherit (cfg.tailscaleSidecar) authKeyFile;
    };
  };
}
