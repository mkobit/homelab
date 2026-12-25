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

  dataPoolName = config.homelab.storage.dataPoolName or "tank";

  stagedDatasets = lib.optionals cfg.prepare.enable cfg.prepare.zfsDatasets;

  # Mount target of a dataset snapshot: <stagingRoot>/<dataset name without the pool>.
  stagedPath =
    dataset:
    let
      poolPrefix = "${lib.head (lib.splitString "/" dataset)}/";
    in
    "${cfg.prepare.stagingRoot}/${lib.removePrefix poolPrefix dataset}";

  forbiddenRoots = [
    "/media"
    "/movies"
    "/tv"
    "/downloads"
    "/subtitles"
    "/bazarr"
  ];

  # A later mount must not cover an earlier one: no duplicate paths, and no child before its parent.
  stagedPathsAreVisible =
    paths:
    paths == [ ]
    || (
      lib.all (later: !(lib.hasPrefix "${later}/" "${lib.head paths}/")) (lib.tail paths)
      && stagedPathsAreVisible (lib.tail paths)
    );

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

  # Remove in reverse order, because a child snapshot is mounted below its parent.
  cleanupScript = pkgs.writeShellApplication {
    name = "homelab-restic-cleanup";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
      pkgs.zfs
    ];
    text = lib.concatMapStringsSep "\n" (dataset: ''
      umount ${lib.escapeShellArg (stagedPath dataset)} 2>/dev/null || true
      zfs destroy ${lib.escapeShellArg "${dataset}@restic-staging"} 2>/dev/null || true
    '') (lib.reverseList stagedDatasets);
  };

  # Mount each snapshot directly. A path through <dataset>/.zfs/snapshot would automount the
  # snapshot below the live dataset, where a container that starts can copy and pin the mount.
  stageScript = pkgs.writeShellApplication {
    name = "homelab-restic-stage";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
      pkgs.zfs
    ];
    text = ''
      # Remove the mounts and snapshots of an interrupted run.
      ${lib.getExe cleanupScript}
      # Set the mode also when the directory exists, so only root can read the staged data.
      install -d -m 0700 ${lib.escapeShellArg cfg.prepare.stagingRoot}
    ''
    + lib.concatMapStringsSep "\n" (dataset: ''
      snap_name=${lib.escapeShellArg "${dataset}@restic-staging"}
      mount_target=${lib.escapeShellArg (stagedPath dataset)}
      zfs snapshot "$snap_name"
      mkdir -p "$mount_target"
      mount -t zfs -o ro "$snap_name" "$mount_target"
    '') stagedDatasets;
  };

  prepareScript = pkgs.writeShellApplication {
    name = "homelab-restic-prepare";
    runtimeInputs = [
      pkgs.coreutils
      postgresPkg
      pkgs.systemd
    ];
    # restic-prepare.sh runs its arguments after the dump and before it restarts the service.
    text = ''
      export APP_SERVICE=${lib.escapeShellArg cfg.prepare.appService}
      export DB_NAME=${lib.escapeShellArg cfg.prepare.dbName}
      export DUMP_DIR=${lib.escapeShellArg cfg.prepare.dumpDir}
      export DUMP_FILE=${lib.escapeShellArg cfg.prepare.dumpFile}

      ${pkgs.bash}/bin/bash ${../scripts/backup/restic-prepare.sh} ${
        lib.optionalString (stagedDatasets != [ ]) (lib.getExe stageScript)
      }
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
      default =
        map (name: "${defaultDataRoot}/${name}") (
          lib.filter (name: !(lib.elem "${dataPoolName}/${name}" stagedDatasets)) [
            "photos"
            "music"
            "documents"
          ]
        )
        ++ map stagedPath stagedDatasets
        ++ [ cfg.prepare.dumpDir ];
      defaultText = lib.literalMD "photos, music, and documents, then `prepare.dumpDir`; a dataset in `prepare.zfsDatasets` uses its path below `prepare.stagingRoot`";
      description = "Irreplaceable data paths to back up offsite (BR-05). An override must include the staged path of each dataset in prepare.zfsDatasets.";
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
        description = "Optional ZFS datasets to snapshot while appService is stopped and to mount read-only under stagingRoot, without the pool name. Child datasets are not included; list each one after its parent.";
      };

      stagingRoot = lib.mkOption {
        type = lib.types.str;
        default = "/run/restic-view";
        description = "Dedicated base directory for read-only ZFS snapshot mounts. The prepare command sets its mode to 0700.";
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
        stagedDatasets != [ ]
      ) "${cleanupScript}/bin/homelab-restic-cleanup";
    };

    # The upstream unit sets PrivateTmp, which gives each Exec command its own mount namespace.
    # restic would then see empty directories instead of the snapshot mounts.
    systemd.services."restic-backups-${cfg.backupName}".serviceConfig.PrivateTmp = lib.mkIf (
      stagedDatasets != [ ]
    ) (lib.mkForce false);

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
        assertion = lib.all (
          dataset:
          builtins.any (
            path: lib.hasPrefix "${lib.removeSuffix "/" path}/" "${stagedPath dataset}/"
          ) cfg.paths
        ) stagedDatasets;
        message = "homelab.backups.paths must include the staged path (stagingRoot and the dataset name without the pool) of each dataset in prepare.zfsDatasets (ADR 0004)";
      }
      {
        assertion = stagedPathsAreVisible (map stagedPath stagedDatasets);
        message = "homelab.backups.prepare.zfsDatasets must not give two datasets the same staged path, and must list each parent dataset before its children (ADR 0004)";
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
