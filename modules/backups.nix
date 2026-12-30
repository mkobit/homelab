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

  navidromeDataDir = config.homelab.navidrome.dataDir or "/var/lib/navidrome";

  immichStateDir = config.homelab.immich.stateDir or "/var/lib/immich";

  immichUploadLocation = config.homelab.immich.uploadLocation or "${defaultDataRoot}/photos";

  dbContainer = lib.optionalString (cfg.prepare.dbContainer != null) cfg.prepare.dbContainer;

  stagedDatasets = lib.optionals cfg.prepare.enable cfg.prepare.zfsDatasets;

  # Mount target of a dataset snapshot: <stagingRoot>/<dataset name without the pool>.
  stagedPath =
    dataset:
    let
      poolPrefix = "${lib.head (lib.splitString "/" dataset)}/";
    in
    "${cfg.prepare.stagingRoot}/${lib.removePrefix poolPrefix dataset}";

  # True when one path contains the other, or when they are the same.
  overlaps =
    a: b:
    let
      slash = path: "${lib.removeSuffix "/" path}/";
    in
    lib.hasPrefix (slash a) (slash b) || lib.hasPrefix (slash b) (slash a);

  # Backup paths that contain live data of the pool. The staged copies have a different root.
  livePoolPaths = lib.filter (overlaps defaultDataRoot) cfg.paths;

  # Normal mount point of a dataset: <data pool mount point>/<dataset name without the pool>.
  livePath =
    dataset:
    lib.removeSuffix "/" "${lib.removeSuffix "/" defaultDataRoot}/${lib.concatStringsSep "/" (lib.tail (lib.splitString "/" dataset))}";

  forbiddenRoots = [
    "/media"
    "/movies"
    "/tv"
    "/downloads"
    "/subtitles"
    "/bazarr"
    "${immichStateDir}/postgres"
    "${immichStateDir}/valkey"
    "${immichStateDir}/ml-cache"
    "${immichStateDir}/thumbs"
    "${immichStateDir}/encoded-video"
    "${immichUploadLocation}/upload/backups"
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

  isSameOrChild =
    base: path:
    let
      normBase = lib.removeSuffix "/" base;
      normPath = lib.removeSuffix "/" path;
    in
    normPath == normBase || lib.hasPrefix "${normBase}/" normPath;

  isExcluded = target: excludes: builtins.any (ex: isSameOrChild ex target) excludes;

  includesDataset =
    dataset: job:
    let
      paths = job.paths or [ ];
      excludes = job.exclude or [ ];
      datasetName = lib.removePrefix "${dataPoolName}/" dataset;
      roots = [
        defaultDataRoot
        cfg.prepare.stagingRoot
      ];
    in
    builtins.any (
      root:
      let
        target = "${root}/${datasetName}";
      in
      builtins.any (
        path:
        overlaps target path && !(isSameOrChild path target && path != target && isExcluded target excludes)
      ) paths
    ) roots;

  isKeeperJob = name: name == "keepers" || lib.hasPrefix "keepers-" name;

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

  # An empty mount point folder on the boot disk looks like a good backup with no files.
  mountCheck = ''
    mount_error=0
    fail_mount() {
      echo "ERROR: $1. The backup stopped." >&2
      mount_error=1
    }
  ''
  + lib.concatStrings (
    lib.mapAttrsToList (path: dataset: ''
      if [[ "$(findmnt --noheadings --raw --output SOURCE,FSTYPE --mountpoint ${lib.escapeShellArg path})" != ${lib.escapeShellArg "${dataset} zfs"} ]]; then
        fail_mount ${lib.escapeShellArg "The ZFS dataset ${dataset} is not mounted at ${path}"}
      fi
    '') cfg.requiredMounts
  )
  + lib.optionalString (livePoolPaths != [ ]) ''
    live_paths=(${lib.escapeShellArgs livePoolPaths})
    for path in "''${live_paths[@]}"; do
      # restic skips a missing path and exits with 0. Only the prepare step can make a folder later.
      parent="$path"
      if [[ "$path" == ${lib.escapeShellArg cfg.prepare.dumpDir} ]]; then
        while [[ ! -e "$parent" ]]; do parent="$(dirname "$parent")"; done
      elif [[ ! -e "$path" ]]; then
        fail_mount "The backup path $path does not exist"
        continue
      fi
      # A path above the pool is not on the pool itself. The dataset check below covers it.
      [[ "$path/" == ${lib.escapeShellArg "${lib.removeSuffix "/" defaultDataRoot}/"}* ]] || continue
      source="$(findmnt --noheadings --raw --output SOURCE,FSTYPE --target "$parent")" || true
      if [[ "$source" != *" zfs" || "''${source%%[/ ]*}" != ${lib.escapeShellArg dataPoolName} ]]; then
        fail_mount "The backup path $path is not on the ZFS pool "${lib.escapeShellArg dataPoolName}
      fi
    done
    # Also find datasets that are not in requiredMounts. An excluded dataset can be unmounted.
    excluded=(${lib.escapeShellArgs cfg.exclude})
    datasets="$(zfs list -H -r -t filesystem -o name,canmount,mounted,mountpoint ${lib.escapeShellArg dataPoolName})" ||
      fail_mount "Cannot list the datasets of the ZFS pool "${lib.escapeShellArg dataPoolName}
    while IFS=$'\t' read -r dataset canmount mounted mountpoint; do
      [[ "$canmount" == on && "$mounted" != yes ]] || continue
      for path in "''${excluded[@]}"; do
        [[ "$mountpoint/" != "$path/"* ]] || continue 2
      done
      for path in "''${live_paths[@]}"; do
        if [[ "$mountpoint/" == "''${path%/}/"* || "$path/" == "$mountpoint/"* ]]; then
          fail_mount "The ZFS dataset $dataset is not mounted at $mountpoint"
        fi
      done
    done <<<"$datasets"
  ''
  + ''
    ((mount_error == 0)) || exit 1
  '';

  mountCheckNeeded = cfg.requiredMounts != { } || livePoolPaths != [ ];

  prepareScript = pkgs.writeShellApplication {
    name = "homelab-restic-prepare";
    runtimeInputs = [
      pkgs.coreutils
      postgresPkg
      pkgs.sqlite
      pkgs.systemd
      pkgs.util-linux
      pkgs.zfs
    ]
    ++ lib.optional (cfg.prepare.dbContainer != null) pkgs.podman;
    # Check the mounts first, so a missing pool does not stop the application service.
    text =
      lib.optionalString mountCheckNeeded mountCheck + lib.optionalString cfg.prepare.enable dumpAndStage;
  };

  dumpAndStage = ''
    # Dumps contain password data, so only root can read new files.
    umask 077
    mkdir -p ${lib.escapeShellArg cfg.prepare.dumpDir}
  ''
  + lib.concatStrings (lib.mapAttrsToList sqliteDump cfg.prepare.sqliteBackups)
  + (if cfg.prepare.postgresql then postgresDumpAndStage else stageCommand);

  stageCommand = lib.optionalString (stagedDatasets != [ ]) (lib.getExe stageScript);

  # The .backup command is safe while the application writes to the database.
  sqliteDump =
    name: dbFile:
    let
      dumpFile = "${cfg.prepare.dumpDir}/${name}.db";
    in
    ''
      db_file=${lib.escapeShellArg dbFile}
      dump_file=${lib.escapeShellArg dumpFile}
      if [[ -s "$db_file" ]]; then
        rm -f "$dump_file.part"
        if ! sqlite3 -bail "$db_file" ".timeout 10000" ".backup '$dump_file.part'" ||
          [[ ! -s "$dump_file.part" || "$(sqlite3 "$dump_file.part" "PRAGMA integrity_check;")" != "ok" ]]; then
          echo "ERROR: The SQLite dump failed or is damaged: $db_file" >&2
          rm -f "$dump_file.part"
          exit 1
        fi
        mv -f "$dump_file.part" "$dump_file"
      elif [[ -e "$db_file" || -e "$dump_file" ]]; then
        echo "ERROR: The SQLite database is empty or missing: $db_file. The backup stopped and kept the last dump, if there is one: $dump_file" >&2
        exit 1
      else
        echo "WARNING: There is no SQLite database yet, so there is nothing to dump: $db_file" >&2
      fi
    '';

  # restic-prepare.sh runs its arguments after the dump and before it restarts the service.
  postgresDumpAndStage = ''
    export APP_SERVICE=${lib.escapeShellArg cfg.prepare.appService}
    export DB_NAME=${lib.escapeShellArg cfg.prepare.dbName}
    export DB_USER=${lib.escapeShellArg cfg.prepare.dbUser}
    export DB_CONTAINER=${lib.escapeShellArg dbContainer}
    export DUMP_DIR=${lib.escapeShellArg cfg.prepare.dumpDir}
    export DUMP_FILE=${lib.escapeShellArg cfg.prepare.dumpFile}
    export PG_DUMP_LOCK_WAIT_TIMEOUT=${lib.escapeShellArg (toString cfg.prepare.pgDumpLockWaitTimeout)}
    export PG_DUMP_TIMEOUT=${lib.escapeShellArg (toString cfg.prepare.pgDumpTimeout)}

    ${pkgs.bash}/bin/bash ${../scripts/backup/restic-prepare.sh} ${stageCommand}
  '';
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
      default =
        # Anchor each pattern to the folder of the application that makes the data. A pattern such as
        # **/movies also skips a personal folder with that name. Restic excludes all children too.
        map (root: "${root}/media") [
          defaultDataRoot
          cfg.prepare.stagingRoot
          # The media applications use this root when there is no data pool.
          "/var/lib"
        ]
        ++ [
          "/var/lib/bazarr"
          # The dump in prepare.dumpDir replaces the live database.
          "${navidromeDataDir}/navidrome.db*"
          "${navidromeDataDir}/cache"
          # Immich NVMe database, cache, and internal backup directories (ADR 0009, BR-05).
          "${immichStateDir}/postgres"
          "${immichStateDir}/valkey"
          "${immichStateDir}/ml-cache"
          "${immichStateDir}/thumbs"
          "${immichStateDir}/encoded-video"
          "${immichUploadLocation}/upload/backups"
          "${cfg.prepare.stagingRoot}/photos/upload/backups"
        ];
      defaultText = lib.literalMD "`media` below the data pool mount point, below `prepare.stagingRoot`, and below `/var/lib`, then the Bazarr state and the live Navidrome database and cache";
      description = "Paths excluded from offsite backup (BR-05, ADR 0004). Use absolute paths, because a relative or `**` pattern can skip personal folders without a message.";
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

    requiredMounts = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "ZFS datasets that must be mounted before each backup, as mount point = dataset. The backup fails if one is missing (BR-05). The module adds the datasets in prepare.zfsDatasets, and photos, music, and documents when paths uses them. Your entries add to this list. The backup also finds other unmounted datasets of the live paths, but not those with canmount=noauto or a legacy mount point, so add these here.";
    };

    prepare = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Run the database dumps and optional ZFS snapshot staging before backup.";
      };

      postgresql = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Stop appService and dump dbName. Set to false only on a host without Immich, because the prepare step fails when the service or database does not exist.";
      };

      sqliteBackups = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          navidrome = "/var/lib/navidrome/navidrome.db";
        };
        description = "Live SQLite database files. Each one is dumped to <name>.db in dumpDir and checked before the backup. A database that never existed gives a warning. An empty database, or a missing one that has a dump, stops the backup. After an intentional reset, or when you retire the service, delete the old dump.";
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

      dbUser = lib.mkOption {
        type = lib.types.str;
        default = "immich";
        description = "PostgreSQL user used for pg_dump.";
      };

      dbContainer = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional Podman container running PostgreSQL. When set, restic-prepare runs pg_dump and pg_restore via podman exec so client and server versions match (ADR 0009).";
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

      pgDumpLockWaitTimeout = lib.mkOption {
        type = lib.types.ints.positive;
        default = 30000;
        description = "Maximum time in milliseconds that pg_dump waits for table locks before aborting and restarting appService.";
      };

      pgDumpTimeout = lib.mkOption {
        type = lib.types.ints.positive;
        default = 300;
        description = "Maximum wall-clock time in seconds for pg_dump before it is terminated and appService is restarted.";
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
    homelab.backups.requiredMounts = lib.listToAttrs (
      map (dataset: lib.nameValuePair (livePath dataset) (lib.mkDefault dataset)) (
        lib.unique (
          stagedDatasets
          ++ lib.filter (dataset: lib.any (overlaps (livePath dataset)) cfg.paths) (
            map (name: "${dataPoolName}/${name}") [
              "photos"
              "music"
              "documents"
            ]
          )
        )
      )
    );

    homelab.backups.prepare.sqliteBackups = lib.mkIf (config.homelab.navidrome.enable or false) {
      navidrome = "${config.homelab.navidrome.dataDir}/navidrome.db";
    };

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
      backupPrepareCommand = lib.mkIf (
        cfg.prepare.enable || mountCheckNeeded
      ) "${prepareScript}/bin/homelab-restic-prepare";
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
        assertion = lib.all (
          path:
          !(lib.any (part: lib.hasInfix part "${path}/") [
            "//"
            "/./"
            "/../"
          ])
        ) (map (lib.removeSuffix "/") cfg.paths);
        message = "homelab.backups.paths must not contain //, /./, or /../, because the mount checks compare the paths as text (BR-05)";
      }
      {
        assertion = !(builtins.any isForbiddenPath cfg.paths);
        message = "homelab.backups.paths must not include replaceable media or download roots (/media, /movies, /tv, /downloads, /subtitles, /bazarr) (BR-05)";
      }
      {
        assertion =
          !(lib.elem "${dataPoolName}/media" cfg.prepare.zfsDatasets)
          && !(lib.any (includesDataset "${dataPoolName}/media") (
            lib.attrValues config.services.restic.backups
          ));
        message = "No restic backup job may include ${dataPoolName}/media (BR-05, ADR 0004)";
      }
      {
        assertion =
          !(lib.elem "${dataPoolName}/keepers" cfg.prepare.zfsDatasets)
          && lib.all (
            name:
            isKeeperJob name
            || !(includesDataset "${dataPoolName}/keepers" config.services.restic.backups.${name})
          ) (lib.attrNames config.services.restic.backups);
        message = "Only a keeper backup job may include ${dataPoolName}/keepers (BR-05, ADR 0004)";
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
