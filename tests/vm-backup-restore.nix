# Offline NixOS VM backup and partial restore test (ADR 0004, BR-05, BR-06, BR-07).
{
  pkgs,
  sopsModule,
  secretsModule ? ../modules/secrets.nix,
  backupsModule ? ../modules/backups.nix,
  storageModule ? ../hosts/nas/storage.nix,
}:

let
  testFixtures =
    pkgs.runCommand "ephemeral-backup-sops-fixtures"
      {
        nativeBuildInputs = [
          pkgs.age
          pkgs.sops
        ];
      }
      ''
        mkdir -p "$out"
        age-keygen -o "$out/age.key" 2>/dev/null
        pub_key="$(age-keygen -y "$out/age.key")"

        cat > "$TMPDIR/.sops.yaml" <<EOF
        creation_rules:
          - path_regex: .*\.sops\.yaml$
            key_groups:
              - age:
                  - $pub_key
        EOF

        cat > "$TMPDIR/plain.sops.yaml" <<'EOF'
        test_secret: ephemeral-vm-secret-value
        EOF

        sops --config "$TMPDIR/.sops.yaml" --encrypt "$TMPDIR/plain.sops.yaml" > "$out/secrets.sops.yaml"
      '';
in
pkgs.testers.runNixOSTest {
  name = "homelab-vm-backup-restore";

  nodes.nas =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    {
      imports = [
        sopsModule
        secretsModule
        backupsModule
      ];

      # Copy the ephemeral age key before sops-nix activation; sops.age.keyFile rejects /nix/store paths.
      system.activationScripts.installTestAgeKey = {
        text = ''
          install -d -m 0700 /var/lib/sops-nix
          install -m 0400 ${testFixtures}/age.key /var/lib/sops-nix/key.txt
        '';
        deps = [ ];
      };
      system.activationScripts.setupSecrets.deps = lib.mkAfter [ "installTestAgeKey" ];

      homelab.secrets = {
        ageKeyFile = "/var/lib/sops-nix/key.txt";
        defaultSopsFile = "${testFixtures}/secrets.sops.yaml";
      };

      sops.validateSopsFiles = false;
      sops.secrets."restic-password" = {
        key = "test_secret";
      };

      # The test creates a file-backed "tank" pool, so no disk or device path is necessary.
      boot.supportedFilesystems = [ "zfs" ];
      boot.zfs.forceImportRoot = false;
      networking.hostId = "deadbeef";

      services.postgresql = {
        enable = true;
        ensureDatabases = [ "immich" ];
        ensureUsers = [
          {
            name = "root";
            ensureClauses.superuser = true;
          }
        ];
      };

      systemd.services.immich-server = {
        description = "Dummy immich-server service for backup and restore VM test";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "simple";
          # Write on each start. The first start is before the pool exists, so ignore that failure.
          # The backup restarts the service while the snapshots are staged, so also record that state.
          ExecStartPre = [
            "-${pkgs.coreutils}/bin/touch /tank/photos/written-after-restart"
            "-${pkgs.bash}/bin/sh -c '${pkgs.util-linux}/bin/findmnt -rn -o TARGET,SOURCE,FSTYPE > /run/staged-mounts; ${pkgs.coreutils}/bin/stat -c %%a /run/restic-view > /run/staged-mode'"
          ];
          ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        };
      };

      homelab.backups = {
        repository = "/var/lib/restic-repo";
        repositoryFile = null;
        passwordFile = config.sops.secrets."restic-password".path;
        environmentFile = null;
        initialize = true;
        prepare.pgDumpLockWaitTimeout = 2000;
        prepare.zfsDatasets = [
          "tank/photos"
          "tank/photos/child"
          "tank/music"
          "tank/documents"
        ];
      };

      environment.systemPackages = [
        pkgs.restic
        config.services.postgresql.package
      ];
    };

  # No staging: restic reads the live files of a pool with a different mount point.
  nodes.nas_live =
    { pkgs, ... }:
    {
      boot.supportedFilesystems = [ "zfs" ];
      boot.zfs.forceImportRoot = false;
      networking.hostId = "deadbee0";

      imports = [
        storageModule
        backupsModule
      ];

      homelab = {
        # A parent folder with the name "media" must not exclude the full pool.
        storage.dataPoolMountpoint = "/srv/media/pool";
        backups = {
          repository = "/var/lib/restic-repo";
          repositoryFile = null;
          passwordFile = "/run/restic-password";
          environmentFile = null;
          initialize = true;
          # Include the full pool, to prove that the excludes keep replaceable media out (BR-05).
          paths = [
            "/srv/media/pool"
            "/srv/media/pool/documents/papers"
          ];
          exclude = [
            "/srv/media/pool/media"
            "/srv/media/pool/keepers"
          ];
          prepare.postgresql = false;
        };
      };

      environment.systemPackages = [ pkgs.restic ];
    };

  testScript = ''
    # Personal folders with the name of a replaceable media folder or of an application cache.
    personal_files = [
        "photos/thumbs/scan.jpg",
        "photos/encoded-video/birthday.mp4",
        "photos/trip/movies/birthday.mp4",
        "photos/trip/thumbs/drawing.jpg",
        "photos/trip/encoded-video/birthday.mp4",
        "music/tv/theme.flac",
        "music/navidrome/cache/song.flac",
        "documents/media/letter.pdf",
        "documents/downloads/form.pdf",
        "documents/subtitles/script.txt",
        "documents/thumbs/scan.pdf",
        "documents/encoded-video/notes.txt",
    ]
    replaceable_files = [
        "media/movies/movie.mkv",
        "media/tv/episode.mkv",
        "media/downloads/file.iso",
    ]

    def add_files(machine, root):
        for name in personal_files + replaceable_files:
            machine.succeed(f"install -D /dev/null {root}/{name}")

    start_all()
    nas.wait_for_unit("multi-user.target")
    nas.wait_for_unit("postgresql.service")
    nas.wait_for_unit("immich-server.service")

    with subtest("Create ZFS datasets"):
        nas.succeed("truncate -s 512M /var/lib/tank.img")
        nas.succeed("zpool create tank /var/lib/tank.img")
        for dataset in ("photos", "photos/child", "music", "documents"):
            nas.succeed(f"zfs create tank/{dataset}")
        nas.succeed("mkdir -m 0755 /run/restic-view")
        nas.succeed("printf 'child-photo\n' > /tank/photos/child/child.jpg")

    with subtest("Seed PostgreSQL database and irreplaceable/excluded filesystem fixtures"):
        nas.succeed(
            "psql -U root -d immich -c "
            "\"CREATE TABLE assets (id INT PRIMARY KEY, path TEXT); "
            "INSERT INTO assets VALUES (1, '/tank/photos/vacation.jpg');\""
        )
        nas.succeed("mkdir -p /tank/photos/canary /tank/music/temp-cache /tank/documents /tank/media/movies")
        nas.succeed("printf 'irreplaceable-photo-bytes\n' > /tank/photos/vacation.jpg")
        nas.succeed("printf 'canary-sample-bytes\n' > /tank/photos/canary/sample.jpg")
        nas.succeed("printf 'irreplaceable-music-bytes\n' > /tank/music/track.flac")
        nas.succeed("printf 'irreplaceable-doc-bytes\n' > /tank/documents/tax-2025.pdf")
        nas.succeed("touch /tank/music/temp-cache/.nobackup")
        nas.succeed("printf 'skip-nobackup\n' > /tank/music/temp-cache/skip.mp3")
        nas.succeed("printf 'replaceable-movie\n' > /tank/media/movies/big-movie.mkv")

        add_files(nas, "/tank")

    with subtest("ADR 0004: backup runs atomic pg_dump, restarts app service, and omits pruneOpts"):
        nas.succeed("systemctl start restic-backups-offsite.service")
        nas.succeed("systemctl is-active immich-server.service")
        nas.succeed("test -s /var/backups/db/immich.dump")
        nas.fail("systemctl cat restic-backups-offsite.service | grep -Fq -- '--prune'")
        nas.fail("systemctl cat restic-backups-offsite.service | grep -Fq 'forget'")

    with subtest("BR-05: snapshot contains irreplaceable data and DB dump, and excludes caches/media"):
        snapshot_files = nas.succeed(
            "RESTIC_REPOSITORY=/var/lib/restic-repo "
            "RESTIC_PASSWORD_FILE=/run/secrets/restic-password "
            "restic ls latest"
        )
        for expected in (
            "/run/restic-view/photos/vacation.jpg",
            "/run/restic-view/photos/child/child.jpg",
            "/run/restic-view/music/track.flac",
            "/run/restic-view/documents/tax-2025.pdf",
            "/var/backups/db/immich.dump",
        ):
            assert expected in snapshot_files, f"Missing expected path {expected} in snapshot"

        for excluded in (
            "skip.mp3",
            "big-movie.mkv",
        ):
            assert excluded not in snapshot_files, f"Unexpected excluded file {excluded} in snapshot"

    with subtest("BR-05: excludes apply only to replaceable media and caches, in staged and live backups"):
        nas_live.wait_for_unit("multi-user.target")
        nas_live.succeed("echo test-only > /run/restic-password")
        nas_live.succeed("truncate -s 512M /var/lib/tank.img")
        nas_live.succeed("zpool create -m /srv/media/pool tank /var/lib/tank.img")
        for dataset in ("photos", "music", "documents"):
            nas_live.succeed(f"zfs create tank/{dataset}")
        nas_live.succeed("zfs create tank/media")
        add_files(nas_live, "/srv/media/pool")
        nas_live.fail("systemctl start restic-backups-offsite.service")
        nas_live.succeed("journalctl -u restic-backups-offsite.service | grep '/srv/media/pool/documents/papers does not exist'")
        nas_live.succeed("mkdir /srv/media/pool/documents/papers")
        nas_live.succeed("systemctl start restic-backups-offsite.service")
        live_files = nas_live.succeed(
            "RESTIC_REPOSITORY=/var/lib/restic-repo RESTIC_PASSWORD_FILE=/run/restic-password restic ls latest"
        )
        skipped = []
        unexpected = []
        for root, files in (
            ("/run/restic-view", snapshot_files.splitlines()),
            ("/srv/media/pool", live_files.splitlines()),
        ):
            skipped += [f"{root}/{name}" for name in personal_files if f"{root}/{name}" not in files]
            unexpected += [f"{root}/{name}" for name in replaceable_files if f"{root}/{name}" in files]
        assert not skipped, f"The backup skipped personal files: {skipped}"
        assert not unexpected, f"The backup contains replaceable files: {unexpected}"

    with subtest("ADR 0004: backup reads the ZFS snapshot from before the service restart"):
        nas.succeed("test -e /tank/photos/written-after-restart")
        assert "written-after-restart" not in snapshot_files, "Backup contains a write from after the restart"
        assert "/tank/photos" not in snapshot_files, "Backup contains live files of a staged dataset"
        staged_mounts = nas.succeed("cat /run/staged-mounts")
        for dataset in ("photos", "photos/child", "music", "documents"):
            expected_mount = f"/run/restic-view/{dataset} tank/{dataset}@restic-staging zfs"
            assert expected_mount in staged_mounts.splitlines(), f"Missing direct mount: {expected_mount}"
        assert "/.zfs/" not in staged_mounts, "ZFS mounted a snapshot below the live dataset"
        assert nas.succeed("cat /run/staged-mode").strip() == "700", "stagingRoot must have mode 0700"
        nas.fail("findmnt --list --noheadings --output TARGET | grep -F /run/restic-view")
        nas.fail("zfs list -H -t snapshot -o name | grep -F @restic-staging")

    with subtest("BR-07: partial restore drill restores canary sample and verifies DB dump integrity"):
        nas.succeed(
            "RESTIC_REPOSITORY=/var/lib/restic-repo "
            "RESTIC_PASSWORD_FILE=/run/secrets/restic-password "
            "DB_DUMP_INCLUDE_PATH=/var/backups/db/immich.dump "
            "SAMPLE_INCLUDE_PATH=/run/restic-view/photos/canary "
            "RESTORE_TARGET_DIR=/tmp/restore-drill "
            "${pkgs.bash}/bin/bash ${../scripts/backup/restic-restore-drill.sh}"
        )
        restored_sample = nas.succeed("cat /tmp/restore-drill/run/restic-view/photos/canary/sample.jpg").strip()
        assert restored_sample == "canary-sample-bytes", (
            f"Unexpected restored canary sample content: {restored_sample!r}"
        )
        dump_list = nas.succeed("pg_restore --list /tmp/restore-drill/var/backups/db/immich.dump")
        assert "assets" in dump_list, f"Expected assets table in pg_restore --list output: {dump_list}"
        nas.fail(
            "RESTIC_REPOSITORY=/var/lib/restic-repo "
            "RESTIC_PASSWORD_FILE=/run/secrets/restic-password "
            "MAX_SAMPLE_BYTES=5 "
            "DB_DUMP_INCLUDE_PATH=/var/backups/db/immich.dump "
            "SAMPLE_INCLUDE_PATH=/run/restic-view/photos/canary "
            "RESTORE_TARGET_DIR=/tmp/restore-drill-cap "
            "${pkgs.bash}/bin/bash ${../scripts/backup/restic-restore-drill.sh}"
        )

    with subtest("ADR 0004: service restarts and no backup runs when the ZFS snapshot fails"):
        nas.succeed("zfs snapshot tank/documents@restic-staging")
        nas.succeed("zfs hold test tank/documents@restic-staging")
        nas.succeed("rm /tank/photos/written-after-restart")
        nas.fail("systemctl start restic-backups-offsite.service")
        nas.succeed("systemctl is-active immich-server.service")
        nas.succeed("test -e /tank/photos/written-after-restart")
        count_snapshots = (
            "RESTIC_REPOSITORY=/var/lib/restic-repo "
            "RESTIC_PASSWORD_FILE=/run/secrets/restic-password "
            "restic snapshots --json | grep -o short_id | wc -l"
        )
        assert nas.succeed(count_snapshots).strip() == "1", "A failed prepare step must not make a backup"

    with subtest("ADR 0004: next backup succeeds after a failed run"):
        nas.succeed("zfs release test tank/documents@restic-staging")
        nas.succeed("systemctl start restic-backups-offsite.service")
        assert nas.succeed(count_snapshots).strip() == "2", "The recovery run must make a backup"

    with subtest("homelab-fk3.14: blocked pg_dump aborts on lock-wait-timeout and restarts the service"):
        nas.succeed("rm -f /tank/photos/written-after-restart")
        cursor = nas.succeed("journalctl -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        nas.succeed(
            "psql -U root -d immich -c "
            "\"BEGIN; LOCK TABLE assets IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(15); COMMIT;\" "
            ">/dev/null 2>&1 & echo $! > /run/pg-lock.pid"
        )
        nas.wait_until_succeeds(
            "psql -U root -d immich -tAc "
            "\"SELECT count(*) FROM pg_locks WHERE mode = 'AccessExclusiveLock' AND relation = 'assets'::regclass;\" "
            "| grep -qx 1"
        )
        nas.fail("systemctl start restic-backups-offsite.service")
        nas.succeed("systemctl is-active immich-server.service")
        nas.succeed("test -e /tank/photos/written-after-restart")
        lock_log = nas.succeed(f"journalctl -u restic-backups-offsite.service --after-cursor='{cursor}'")
        assert "canceling statement due to statement timeout" in lock_log, (
            f"Expected statement timeout error in journal: {lock_log}"
        )
        assert "LOCK TABLE public.assets IN ACCESS SHARE MODE" in lock_log, (
            f"Expected lock wait on public.assets in journal: {lock_log}"
        )
        assert nas.succeed(count_snapshots).strip() == "2", "A lock-timed-out prepare step must not make a backup"
        nas.succeed("kill $(cat /run/pg-lock.pid) 2>/dev/null || true; rm -f /run/pg-lock.pid")
        nas.wait_until_succeeds(
            "psql -U root -d immich -tAc "
            "\"SELECT count(*) FROM pg_locks WHERE mode = 'AccessExclusiveLock' AND relation = 'assets'::regclass;\" "
            "| grep -qx 0"
        )
        nas.succeed("systemctl start restic-backups-offsite.service")
        assert nas.succeed(count_snapshots).strip() == "3", "The backup must succeed after the lock is released"

    # Each case leaves an empty folder at the mount point. restic saves such a live folder with exit code 0.
    def assert_no_backup(machine, password_file, reason):
        count = (
            f"RESTIC_REPOSITORY=/var/lib/restic-repo RESTIC_PASSWORD_FILE={password_file} "
            "restic snapshots --json | grep -o short_id | wc -l"
        )
        before = machine.succeed(count)
        cursor = machine.succeed("journalctl -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        machine.fail("systemctl start restic-backups-offsite.service")
        log = machine.succeed(f"journalctl -u restic-backups-offsite.service --after-cursor='{cursor}'")
        assert reason in log, f"Expected {reason!r} in the journal: {log}"
        assert machine.succeed(count) == before, "The backup saved an empty folder"

    staged = (nas, "/run/secrets/restic-password")
    live = (nas_live, "/run/restic-password")

    with subtest("BR-05: the backup fails when one dataset is not mounted, and does not stop the service"):
        nas.succeed("zfs unmount tank/documents && mkdir -p /tank/documents")
        started = nas.succeed("systemctl show -p ActiveEnterTimestampMonotonic immich-server.service")
        assert_no_backup(*staged, "tank/documents is not mounted at /tank/documents")
        assert nas.succeed("systemctl show -p ActiveEnterTimestampMonotonic immich-server.service") == started
        nas.succeed("zfs mount tank/documents")

        nas_live.succeed("zfs unmount tank/photos && mkdir -p /srv/media/pool/photos")
        assert_no_backup(*live, "tank/photos is not mounted at /srv/media/pool/photos")
        nas_live.succeed("zfs mount tank/photos")

        # This dataset is not in the configuration.
        nas_live.succeed("zfs create tank/archive && zfs unmount tank/archive && mkdir -p /srv/media/pool/archive")
        assert_no_backup(*live, "tank/archive is not mounted at /srv/media/pool/archive")
        nas_live.succeed("zfs mount tank/archive")

        # Replaceable media is not in the backup, so it must not stop the backup.
        nas_live.succeed("zfs unmount tank/media && systemctl start restic-backups-offsite.service")
        nas_live.succeed("zfs mount tank/media")

    with subtest("BR-05: the backup fails when the pool is not imported, and works again after the import"):
        for machine, root, target in ((nas, "/tank", staged), (nas_live, "/srv/media/pool", live)):
            machine.succeed("zpool export tank")
            machine.succeed(f"mkdir -p {root}/photos {root}/music {root}/documents")
            assert_no_backup(*target, f"tank/photos is not mounted at {root}/photos")
            machine.succeed("zpool import -d /var/lib tank")
            machine.succeed("systemctl start restic-backups-offsite.service")
  '';
}
