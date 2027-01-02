# Immich photo management stack (ADR 0009, ADR 0013, ADR 0016, BR-01/BR-03/BR-05).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  ociImage = import ../lib/oci-image.nix { inherit lib; };
  cfg = config.homelab.immich;
  inherit (config.users.groups) render video;

  dataPoolMountpoint = config.homelab.storage.dataPoolMountpoint or null;
  defaultDataRoot =
    if dataPoolMountpoint != null then
      dataPoolMountpoint
    else
      "/${config.homelab.storage.dataPoolName or "tank"}";

  uiNetworkNumber = 108;
  internalNetworkNumber = 200;

  uiNetworkName = "immich-ui";
  uiBridge = {
    interface = "br-immich";
    subnet = "10.89.${toString uiNetworkNumber}.0/29";
    gateway = "10.89.${toString uiNetworkNumber}.1";
  };

  internalNetworkName = "immich-internal";
  internalBridge = {
    interface = "br-immich-int";
    subnet = "10.89.${toString internalNetworkNumber}.0/29";
    gateway = "10.89.${toString internalNetworkNumber}.1";
  };
  postgresIp = "10.89.${toString internalNetworkNumber}.2";
  valkeyIp = "10.89.${toString internalNetworkNumber}.3";
  mlIp = "10.89.${toString internalNetworkNumber}.4";

  uiNetworkFile = (pkgs.formats.json { }).generate "${uiNetworkName}.json" {
    name = uiNetworkName;
    id = builtins.hashString "sha256" uiNetworkName;
    driver = "bridge";
    network_interface = uiBridge.interface;
    created = "2026-01-01T00:00:00Z";
    subnets = [ { inherit (uiBridge) subnet gateway; } ];
    ipv6_enabled = false;
    internal = false;
    dns_enabled = cfg.allowInternet;
    ipam_options.driver = "host-local";
  };

  internalNetworkFile = (pkgs.formats.json { }).generate "${internalNetworkName}.json" {
    name = internalNetworkName;
    id = builtins.hashString "sha256" internalNetworkName;
    driver = "bridge";
    network_interface = internalBridge.interface;
    created = "2026-01-01T00:00:00Z";
    subnets = [ { inherit (internalBridge) subnet gateway; } ];
    ipv6_enabled = false;
    # Strictly internal bridge for Postgres, Valkey, and optional ML (ADR 0016).
    internal = true;
    dns_enabled = false;
    ipam_options.driver = "host-local";
  };

  serverEnvFiles =
    if cfg.server.environmentFiles != [ ] then cfg.server.environmentFiles else cfg.environmentFiles;
  postgresEnvFiles =
    if cfg.postgres.environmentFiles != [ ] then
      cfg.postgres.environmentFiles
    else
      cfg.environmentFiles;

  secretFiles =
    cfg.environmentFiles
    ++ cfg.server.environmentFiles
    ++ cfg.postgres.environmentFiles
    ++ lib.optional (cfg.tailscaleSidecar.authKeyFile != null) cfg.tailscaleSidecar.authKeyFile;

  # Only NVMe state directories belong in systemd-tmpfiles (runs before zfs-mount.service).
  nvmeNoBackupDirs = [
    "${cfg.stateDir}/postgres"
    "${cfg.stateDir}/valkey"
    "${cfg.stateDir}/ml-cache"
    "${cfg.stateDir}/thumbs"
    "${cfg.stateDir}/encoded-video"
  ];

  # Created only after the data pool is mounted so rootfs never masks the ZFS mountpoint (BR-04/BR-05).
  backupDirScript = pkgs.writeShellApplication {
    name = "immich-upload-backups-dir";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      if ${lib.boolToString (lib.hasPrefix "${defaultDataRoot}/" "${cfg.uploadLocation}/")}; then
        if ! mountpoint -q -- ${lib.escapeShellArg defaultDataRoot}; then
          echo "ERROR: ${defaultDataRoot} is not mounted. Refusing to create ${cfg.uploadLocation}/upload/backups." >&2
          exit 1
        fi
      fi
      install -d -m 0750 -o root -g root -- ${lib.escapeShellArg "${cfg.uploadLocation}/upload/backups"}
      install -m 0644 -o root -g root /dev/null ${lib.escapeShellArg "${cfg.uploadLocation}/upload/backups/.nobackup"}
    '';
  };

  uiIsolated = lib.optional (!cfg.allowInternet) uiBridge.interface;
  serverConditionFiles = lib.mkIf (serverEnvFiles != [ ]) serverEnvFiles;
  postgresConditionFiles = lib.mkIf (postgresEnvFiles != [ ]) postgresEnvFiles;
  localMlOnly = cfg.machineLearning.remoteUrl == null && cfg.machineLearning.enable;
  serverAutoStart = config.virtualisation.oci-containers.containers.immich-server.autoStart;
in
{
  imports = [
    ./app-networks.nix
    ./tailscale-sidecar.nix
  ];

  options.homelab.immich = {
    enable = lib.mkEnableOption "Immich photo management OCI container stack";

    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Host IPv4 address bound for Immich (must stay 127.0.0.1 per BR-01).";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 2283;
      description = "Loopback HTTP port for the Immich web UI and API.";
    };

    timezone = lib.mkOption {
      type = lib.types.str;
      default = "UTC";
      description = "Timezone passed to the Immich containers via TZ.";
    };

    allowInternet = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Allow immich-server outbound DNS and TCP 443 (for Google OIDC or optional version checks, ADR 0016/0017).";
    };

    uploadLocation = lib.mkOption {
      type = lib.types.str;
      default = "${defaultDataRoot}/photos";
      defaultText = lib.literalMD "`photos` below the data pool mount point";
      description = "Host directory for irreplaceable photo originals on ZFS.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/immich";
      description = "Host directory on NVMe for Postgres, Valkey, ML cache, thumbs, and encoded video.";
    };

    environmentFiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Runtime environment files (for example SOPS-decrypted /run/secrets/immich-env holding DB_PASSWORD and POSTGRES_PASSWORD, never /nix/store per BR-03).";
    };

    server = {
      image = lib.mkOption {
        type = ociImage.imageType;
        default = ociImage.catalog."immich-server";
        description = "Pinned OCI container image for Immich server (never :latest).";
      };

      environmentFiles = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Runtime environment files for immich-server only (for example DB_PASSWORD, without POSTGRES_PASSWORD; never /nix/store per BR-03).";
      };
    };

    postgres = {
      image = lib.mkOption {
        type = ociImage.imageType;
        default = ociImage.catalog."immich-postgres";
        description = "Pinned VectorChord PostgreSQL OCI image for Immich (never :latest).";
      };

      environmentFiles = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Runtime environment files for immich-postgres only (for example POSTGRES_PASSWORD; never /nix/store per BR-03).";
      };

      dbName = lib.mkOption {
        type = lib.types.str;
        default = "immich";
        description = "PostgreSQL database name for Immich.";
      };

      dbUser = lib.mkOption {
        type = lib.types.str;
        default = "immich";
        description = "PostgreSQL database user for Immich.";
      };
    };

    valkey = {
      image = lib.mkOption {
        type = ociImage.imageType;
        default = ociImage.catalog."immich-valkey";
        description = "Pinned Valkey OCI image for Immich (never :latest).";
      };
    };

    machineLearning = {
      enable = lib.mkEnableOption "local Immich machine-learning container (off by default per ADR 0009)";

      remoteUrl = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional remote immich-machine-learning URL over Tailscale or allowlisted endpoint.";
      };

      image = lib.mkOption {
        type = ociImage.imageType;
        default = ociImage.catalog."immich-machine-learning";
        description = "Pinned OCI container image for Immich machine learning (never :latest).";
      };
    };

    vaapi = {
      enable = lib.mkEnableOption "AMD VA-API hardware transcoding for Immich";

      renderDevice = lib.mkOption {
        type = lib.types.str;
        default = "/dev/dri/renderD128";
        description = "DRM render node device passed to immich-server when VA-API is enabled.";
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
        default = false;
        description = "Expose Immich over Tailscale HTTPS via homelab.tailscaleSidecars.immich. Keep false until initial admin setup completes so the first-visitor admin wizard is not exposed to group:family.";
      };

      hostname = lib.mkOption {
        type = lib.types.str;
        default = "photos";
        description = "MagicDNS hostname for the Immich Tailscale sidecar.";
      };

      tags = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "tag:photos" ];
        description = "Tailscale ACL tags advertised by the Immich sidecar.";
      };

      authKeyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Path to a SOPS-decrypted pre-tagged auth key file for the photos sidecar.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.listenAddress == "127.0.0.1";
        message = "homelab.immich.listenAddress must be 127.0.0.1 (BR-01).";
      }
      {
        assertion = config.networking.firewall.filterForward;
        message = "networking.firewall.filterForward must be true to prevent container DNAT bypasses (BR-01, SEC-02).";
      }
      {
        assertion = !(builtins.any (p: lib.hasPrefix "/nix/store" (toString p)) secretFiles);
        message = "homelab.immich secret files (environmentFiles and tailscaleSidecar.authKeyFile) must not reference /nix/store paths (BR-03).";
      }
      {
        assertion = !cfg.vaapi.enable || !cfg.vaapi.enableAv1Decode;
        message = "homelab.immich.vaapi.enableAv1Decode must be false when VA-API is enabled on AMD Vega iGPUs.";
      }
      {
        assertion = !cfg.vaapi.enable || lib.hasPrefix "/dev/dri/" cfg.vaapi.renderDevice;
        message = "homelab.immich.vaapi.renderDevice must be a /dev/dri/* device path.";
      }
      {
        assertion = !cfg.vaapi.enable || (render.gid != null && video.gid != null);
        message = "Immich VA-API requires fixed GIDs for the NixOS render and video groups.";
      }
      {
        assertion =
          !(lib.any (app: app.number == uiNetworkNumber || app.number == internalNetworkNumber) (
            lib.attrValues config.homelab.appNetworks.apps
          ));
        message = "Immich bridge subnets must not collide with homelab.appNetworks.apps (ADR 0016).";
      }
    ];

    homelab = {
      firewall = {
        httpsBridges = lib.optional cfg.allowInternet uiBridge;
        isolatedBridges = [ internalBridge.interface ] ++ uiIsolated;
      };

      backups.prepare = {
        postgresql = lib.mkDefault true;
        appService = lib.mkDefault "podman-immich-server";
        dbContainer = lib.mkDefault "immich-postgres";
        dbName = lib.mkDefault cfg.postgres.dbName;
        dbUser = lib.mkDefault cfg.postgres.dbUser;
      };

      tailscaleSidecars = lib.mkIf cfg.tailscaleSidecar.enable {
        immich = {
          enable = true;
          upstreamHost = "127.0.0.1";
          upstreamPort = cfg.port;
          inherit (cfg.tailscaleSidecar) hostname tags authKeyFile;
        };
      };
    };

    environment.etc = {
      "containers/networks/${uiNetworkName}.json".source = uiNetworkFile;
      "containers/networks/${internalNetworkName}.json".source = internalNetworkFile;
    };

    systemd = {
      tmpfiles.rules =
        map (dir: "d ${dir} 0750 root root -") nvmeNoBackupDirs
        ++ map (dir: "f ${dir}/.nobackup 0644 root root -") nvmeNoBackupDirs;

      services = {
        podman-immich-server = {
          bindsTo = [ "nftables.service" ];
          after = [
            "nftables.service"
          ]
          ++ lib.optional (config.boot.zfs.enabled or false) "zfs-mount.service";
          wants = lib.optional (config.boot.zfs.enabled or false) "zfs-mount.service";
          wantedBy = lib.optional serverAutoStart "nftables.service";
          restartTriggers = [
            uiNetworkFile
            internalNetworkFile
          ];
          unitConfig.ConditionPathExists = serverConditionFiles;
          serviceConfig.ExecStartPre = lib.mkBefore [
            "${pkgs.coreutils}/bin/ln -sf -t /etc/containers/networks /etc/static/containers/networks/${uiNetworkName}.json /etc/static/containers/networks/${internalNetworkName}.json"
            (lib.getExe backupDirScript)
          ];
        };

        podman-immich-postgres = {
          restartTriggers = [ internalNetworkFile ];
          unitConfig.ConditionPathExists = postgresConditionFiles;
          serviceConfig.ExecStartPre = lib.mkBefore [
            "${pkgs.coreutils}/bin/ln -sf -t /etc/containers/networks /etc/static/containers/networks/${internalNetworkName}.json"
          ];
        };

        podman-immich-valkey = {
          restartTriggers = [ internalNetworkFile ];
          serviceConfig.ExecStartPre = lib.mkBefore [
            "${pkgs.coreutils}/bin/ln -sf -t /etc/containers/networks /etc/static/containers/networks/${internalNetworkName}.json"
          ];
        };

        podman-immich-machine-learning = lib.mkIf cfg.machineLearning.enable {
          restartTriggers = [ internalNetworkFile ];
          serviceConfig.ExecStartPre = lib.mkBefore [
            "${pkgs.coreutils}/bin/ln -sf -t /etc/containers/networks /etc/static/containers/networks/${internalNetworkName}.json"
          ];
        };
      };
    };

    virtualisation = {
      podman.enable = lib.mkDefault true;
      oci-containers = {
        backend = lib.mkDefault "podman";
        containers = {
          immich-server = {
            inherit (cfg.server) image;
            environmentFiles = serverEnvFiles;
            ports = [ "127.0.0.1:${toString cfg.port}:2283" ];
            networks = [
              uiNetworkName
              internalNetworkName
            ];
            dependsOn = [
              "immich-postgres"
              "immich-valkey"
            ]
            ++ lib.optional cfg.machineLearning.enable "immich-machine-learning";
            volumes = [
              "${cfg.uploadLocation}:/usr/src/app/upload"
              "${cfg.stateDir}/thumbs:/usr/src/app/upload/thumbs"
              "${cfg.stateDir}/encoded-video:/usr/src/app/upload/encoded-video"
              "/etc/localtime:/etc/localtime:ro"
            ];
            environment = {
              TZ = cfg.timezone;
              DB_HOSTNAME = "immich-postgres";
              DB_DATABASE_NAME = cfg.postgres.dbName;
              DB_USERNAME = cfg.postgres.dbUser;
              REDIS_HOSTNAME = "immich-valkey";
              IMMICH_CONFIG_BACKUP_DATABASE_ENABLED = "false";
              IMMICH_MACHINE_LEARNING_ENABLED =
                if cfg.machineLearning.enable || cfg.machineLearning.remoteUrl != null then "true" else "false";
            }
            // lib.optionalAttrs (cfg.machineLearning.remoteUrl != null) {
              IMMICH_MACHINE_LEARNING_URL = cfg.machineLearning.remoteUrl;
            }
            // lib.optionalAttrs localMlOnly {
              IMMICH_MACHINE_LEARNING_URL = "http://immich-machine-learning:3003";
            }
            // lib.optionalAttrs cfg.vaapi.enable {
              LIBVA_DRIVER_NAME = "radeonsi";
            };
            extraOptions = [
              "--cap-drop=ALL"
              "--security-opt=no-new-privileges"
              "--read-only"
              "--tmpfs=/tmp"
              "--memory=2g"
              "--add-host=immich-postgres:${postgresIp}"
              "--add-host=immich-valkey:${valkeyIp}"
            ]
            ++ lib.optional cfg.machineLearning.enable "--add-host=immich-machine-learning:${mlIp}"
            ++ lib.optionals cfg.vaapi.enable [
              "--device=${cfg.vaapi.renderDevice}:${cfg.vaapi.renderDevice}"
              "--group-add=${toString render.gid}"
              "--group-add=${toString video.gid}"
            ];
          };

          immich-postgres = {
            inherit (cfg.postgres) image;
            environmentFiles = postgresEnvFiles;
            networks = [ internalNetworkName ];
            volumes = [ "${cfg.stateDir}/postgres:/var/lib/postgresql/data" ];
            environment = {
              POSTGRES_DB = cfg.postgres.dbName;
              POSTGRES_USER = cfg.postgres.dbUser;
              POSTGRES_INITDB_ARGS = "--data-checksums";
            };
            extraOptions = [
              "--cap-drop=ALL"
              "--cap-add=CHOWN"
              "--cap-add=DAC_OVERRIDE"
              "--cap-add=FOWNER"
              "--cap-add=SETGID"
              "--cap-add=SETUID"
              "--security-opt=no-new-privileges"
              "--memory=1g"
              "--ip=${postgresIp}"
            ];
          };

          immich-valkey = {
            inherit (cfg.valkey) image;
            networks = [ internalNetworkName ];
            volumes = [ "${cfg.stateDir}/valkey:/data" ];
            extraOptions = [
              "--cap-drop=ALL"
              "--security-opt=no-new-privileges"
              "--read-only"
              "--tmpfs=/tmp"
              "--memory=256m"
              "--ip=${valkeyIp}"
            ];
          };
        }
        // lib.optionalAttrs cfg.machineLearning.enable {
          immich-machine-learning = {
            inherit (cfg.machineLearning) image;
            networks = [ internalNetworkName ];
            volumes = [ "${cfg.stateDir}/ml-cache:/cache" ];
            extraOptions = [
              "--cap-drop=ALL"
              "--security-opt=no-new-privileges"
              "--read-only"
              "--tmpfs=/tmp"
              "--memory=2g"
              "--ip=${mlIp}"
            ];
          };
        };
      };
    };
  };
}
