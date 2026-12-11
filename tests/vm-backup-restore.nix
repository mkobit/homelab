# Offline NixOS VM backup and partial restore test (ADR 0004, BR-05, BR-06, BR-07).
{
  pkgs,
  sopsModule,
  secretsModule ? ../modules/secrets.nix,
  backupsModule ? ../modules/backups.nix,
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
          ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        };
      };

      homelab.backups = {
        repository = "/var/lib/restic-repo";
        repositoryFile = null;
        passwordFile = config.sops.secrets."restic-password".path;
        environmentFile = null;
        initialize = true;
        paths = [
          "/tank/photos"
          "/tank/music"
          "/tank/documents"
          "/var/backups/db"
        ];
      };

      environment.systemPackages = [
        pkgs.restic
        config.services.postgresql.package
      ];
    };

  testScript = ''
    start_all()
    nas.wait_for_unit("multi-user.target")
    nas.wait_for_unit("postgresql.service")
    nas.wait_for_unit("immich-server.service")

    with subtest("Seed PostgreSQL database and irreplaceable/excluded filesystem fixtures"):
        nas.succeed(
            "psql -U root -d immich -c "
            "\"CREATE TABLE assets (id INT PRIMARY KEY, path TEXT); "
            "INSERT INTO assets VALUES (1, '/tank/photos/vacation.jpg');\""
        )
        nas.succeed("mkdir -p /tank/photos/canary /tank/photos/thumbs /tank/photos/encoded-video /tank/music/temp-cache /tank/documents /tank/media/movies")
        nas.succeed("printf 'irreplaceable-photo-bytes\n' > /tank/photos/vacation.jpg")
        nas.succeed("printf 'canary-sample-bytes\n' > /tank/photos/canary/sample.jpg")
        nas.succeed("printf 'irreplaceable-music-bytes\n' > /tank/music/track.flac")
        nas.succeed("printf 'irreplaceable-doc-bytes\n' > /tank/documents/tax-2025.pdf")
        nas.succeed("printf 'regenerable-thumb\n' > /tank/photos/thumbs/thumb1.webp")
        nas.succeed("printf 'regenerable-video\n' > /tank/photos/encoded-video/clip.mp4")
        nas.succeed("touch /tank/music/temp-cache/.nobackup")
        nas.succeed("printf 'skip-nobackup\n' > /tank/music/temp-cache/skip.mp3")
        nas.succeed("printf 'replaceable-movie\n' > /tank/media/movies/big-movie.mkv")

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
            "/tank/photos/vacation.jpg",
            "/tank/music/track.flac",
            "/tank/documents/tax-2025.pdf",
            "/var/backups/db/immich.dump",
        ):
            assert expected in snapshot_files, f"Missing expected path {expected} in snapshot"

        for excluded in (
            "thumb1.webp",
            "clip.mp4",
            "skip.mp3",
            "big-movie.mkv",
        ):
            assert excluded not in snapshot_files, f"Unexpected excluded file {excluded} in snapshot"

    with subtest("BR-07: partial restore drill restores canary sample and verifies DB dump integrity"):
        nas.succeed(
            "RESTIC_REPOSITORY=/var/lib/restic-repo "
            "RESTIC_PASSWORD_FILE=/run/secrets/restic-password "
            "DB_DUMP_INCLUDE_PATH=/var/backups/db/immich.dump "
            "RESTORE_TARGET_DIR=/tmp/restore-drill "
            "${pkgs.bash}/bin/bash ${../scripts/backup/restic-restore-drill.sh}"
        )
        restored_sample = nas.succeed("cat /tmp/restore-drill/tank/photos/canary/sample.jpg").strip()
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
            "RESTORE_TARGET_DIR=/tmp/restore-drill-cap "
            "${pkgs.bash}/bin/bash ${../scripts/backup/restic-restore-drill.sh}"
        )
  '';
}
