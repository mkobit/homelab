{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.homelab.backups;

  defaultDataRoot =
    if (config.homelab.storage.dataPoolMountpoint or null) != null then
      config.homelab.storage.dataPoolMountpoint
    else
      "/${config.homelab.storage.dataPoolName or "tank"}";

  forbiddenRoots = [
    "/media"
    "/movies"
    "/tv"
    "/downloads"
    "/subtitles"
    "/bazarr"
  ];

  isForbiddenPath =
    path:
    let
      normalized = lib.removeSuffix "/" path;
    in
    builtins.any (suffix: normalized == suffix || lib.hasSuffix suffix normalized) forbiddenRoots;

  postgresPkg =
    if (config.services.postgresql.enable or false) then
      config.services.postgresql.package
    else
      pkgs.postgresql;

  prepareScript = pkgs.writeShellApplication {
    name = "homelab-restic-prepare";
    runtimeInputs = [
      pkgs.coreutils
      postgresPkg
      pkgs.systemd
      pkgs.util-linux
    ]
    ++ lib.optional (cfg.prepare.zfsDatasets != [ ]) pkgs.zfs;
    text = ''
      export APP_SERVICE=${lib.escapeShellArg cfg.prepare.appService}
      export DB_NAME=${lib.escapeShellArg cfg.prepare.dbName}
      export DUMP_DIR=${lib.escapeShellArg cfg.prepare.dumpDir}
      export DUMP_FILE=${lib.escapeShellArg cfg.prepare.dumpFile}

      ${pkgs.bash}/bin/bash ${../scripts/backup/restic-prepare.sh}
    ''
    + lib.optionalString (cfg.prepare.zfsDatasets != [ ]) ''
      staging_root=${lib.escapeShellArg cfg.prepare.stagingRoot}
      mkdir -p "$staging_root"
      ${lib.concatMapStringsSep "\n" (dataset: ''
        dataset=${lib.escapeShellArg dataset}
        snap_name="''${dataset}@restic-staging"
        rel_path="''${dataset#*/}"
        mount_target="''${staging_root}/''${rel_path}"
        mountpoint_dir="$(zfs get -H -o value mountpoint "$dataset")"
        zfs destroy "$snap_name" 2>/dev/null || true
        zfs snapshot "$snap_name"
        mkdir -p "$mount_target"
        umount "$mount_target" 2>/dev/null || true
        mount --bind -o ro "''${mountpoint_dir}/.zfs/snapshot/restic-staging" "$mount_target"
      '') cfg.prepare.zfsDatasets}
    '';
  };

  cleanupScript = pkgs.writeShellApplication {
    name = "homelab-restic-cleanup";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
      pkgs.zfs
    ];
    text = ''
      staging_root=${lib.escapeShellArg cfg.prepare.stagingRoot}
      ${lib.concatMapStringsSep "\n" (dataset: ''
        dataset=${lib.escapeShellArg dataset}
        snap_name="''${dataset}@restic-staging"
        rel_path="''${dataset#*/}"
        mount_target="''${staging_root}/''${rel_path}"
        umount "$mount_target" 2>/dev/null || true
        zfs destroy "$snap_name" 2>/dev/null || true
      '') cfg.prepare.zfsDatasets}
    '';
  };
in
{
  options.homelab.backups = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable offsite restic backups for irreplaceable data (BR-05, BR-06).";
    };

    backupName = lib.mkOption {
      type = lib.types.str;
      default = "offsite";
      description = "Name of the restic backup job under services.restic.backups.";
    };

    repository = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Restic repository URI; null when using repositoryFile.";
    };

    repositoryFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "/run/secrets/restic-repository";
      description = "Path to file containing the restic repository URI from sops-nix.";
    };

    passwordFile = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/restic-password";
      description = "Path to file containing the restic repository password from sops-nix.";
    };

    environmentFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "/run/secrets/restic-env";
      description = "Path to environment file with B2 credentials from sops-nix.";
    };

    initialize = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to initialize the restic repository if it does not exist.";
    };

    paths = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "${defaultDataRoot}/photos"
        "${defaultDataRoot}/music"
        "${defaultDataRoot}/documents"
        cfg.prepare.dumpDir
      ];
      description = "Irreplaceable data paths to back up offsite (BR-05).";
    };

    exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "**/movies"
        "**/movies/**"
        "**/tv"
        "**/tv/**"
        "**/media"
        "**/media/**"
        "**/downloads"
        "**/downloads/**"
        "**/subtitles"
        "**/subtitles/**"
        "/var/lib/bazarr"
        "/var/lib/bazarr/**"
        "**/thumbs"
        "**/thumbs/**"
        "**/encoded-video"
        "**/encoded-video/**"
      ];
      description = "Paths excluded from offsite backup (BR-05, ADR 0004).";
    };

    extraBackupArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "--exclude-if-present"
        ".nobackup"
      ];
      description = "Additional flags passed to restic backup (ADR 0004).";
    };

    timerConfig = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = {
        OnCalendar = "daily";
        Persistent = true;
      };
      description = "Systemd timer configuration for scheduled backups.";
    };

    prepare = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Run atomic pg_dump and optional ZFS snapshot staging before backup.";
      };

      appService = lib.mkOption {
        type = lib.types.str;
        default = "immich-server";
        description = "Systemd service unit to quiesce during atomic pg_dump.";
      };

      dbName = lib.mkOption {
        type = lib.types.str;
        default = "immich";
        description = "PostgreSQL database name to dump.";
      };

      dumpDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/backups/db";
        description = "Directory where verified database dumps are stored.";
      };

      dumpFile = lib.mkOption {
        type = lib.types.str;
        default = "/var/backups/db/immich.dump";
        description = "Target file path for the verified PostgreSQL custom-format dump.";
      };

      zfsDatasets = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Optional ZFS datasets to snapshot and bind-mount read-only under stagingRoot.";
      };

      stagingRoot = lib.mkOption {
        type = lib.types.str;
        default = "/run/restic-view";
        description = "Base directory for read-only ZFS snapshot bind mounts.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    # Omit pruneOpts for append-only B2 Object Lock safety (ADR 0004, BR-06).
    services.restic.backups.${cfg.backupName} = {
      inherit (cfg)
        initialize
        paths
        exclude
        extraBackupArgs
        timerConfig
        passwordFile
        ;
      repository = lib.mkIf (cfg.repository != null) cfg.repository;
      repositoryFile = lib.mkIf (cfg.repositoryFile != null) cfg.repositoryFile;
      environmentFile = lib.mkIf (cfg.environmentFile != null) cfg.environmentFile;
      backupPrepareCommand = lib.mkIf cfg.prepare.enable "${prepareScript}/bin/homelab-restic-prepare";
      backupCleanupCommand = lib.mkIf (
        cfg.prepare.enable && cfg.prepare.zfsDatasets != [ ]
      ) "${cleanupScript}/bin/homelab-restic-cleanup";
    };

    assertions = [
      {
        assertion = (config.services.restic.backups.${cfg.backupName}.pruneOpts or [ ]) == [ ];
        message = "services.restic.backups.${cfg.backupName}.pruneOpts must remain empty for append-only B2 Object Lock safety (ADR 0004, BR-06)";
      }
      {
        assertion = !(builtins.any isForbiddenPath cfg.paths);
        message = "homelab.backups.paths must not include replaceable media or download roots (/media, /movies, /tv, /downloads, /subtitles, /bazarr) (BR-05)";
      }
      {
        assertion = (cfg.repository != null) != (cfg.repositoryFile != null);
        message = "homelab.backups must set exactly one of repository or repositoryFile";
      }
      {
        assertion = !(lib.hasPrefix "/nix/store" (toString cfg.passwordFile));
        message = "homelab.backups.passwordFile must not reference a /nix/store path (BR-03)";
      }
    ];
  };
}
