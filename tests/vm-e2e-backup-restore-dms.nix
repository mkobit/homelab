# Offline end-to-end synthetic NixOS VM test:
# ZFS loopback -> sanoid -> pg_dump -> restic -> BR-07 restore -> scheduled ntfy DMS (ADR 0004, ADR 0007, BR-04..BR-07).
{
  pkgs,
  sopsModule,
  diskoModule,
  secretsModule ? ../modules/secrets.nix,
  storageOptionsModule ? ../hosts/nas/storage.nix,
  storageZfsModule ? ../modules/storage-zfs.nix,
  backupsModule ? ../modules/backups.nix,
  alertingModule ? ../modules/alerting.nix,
}:

let
  testFixtures =
    pkgs.runCommand "ephemeral-e2e-backup-sops-fixtures"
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
        ntfy_url: http://127.0.0.1:8099/e2e-dms-topic
        ntfy_token: e2e-test-token
        EOF

        sops --config "$TMPDIR/.sops.yaml" --encrypt "$TMPDIR/plain.sops.yaml" > "$out/secrets.sops.yaml"
      '';

  mockNtfyServer = pkgs.writeText "mock-ntfy-dms-server.py" ''
    import glob, json, pathlib
    from http.server import BaseHTTPRequestHandler, HTTPServer

    root = pathlib.Path("/run/mock")

    class Handler(BaseHTTPRequestHandler):
        def handle_request(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
            arguments = b"".join(pathlib.Path(p).read_bytes() for p in glob.glob("/proc/[0-9]*/cmdline"))
            token = (self.headers.get("Authorization") or "").removeprefix("Bearer ")
            secrets = [value.encode() for value in (self.path.strip("/"), token) if value]
            record = {
                "path": self.path,
                "title": self.headers.get("Title"),
                "delay": self.headers.get("Delay"),
                "sequence_id": self.headers.get("X-Sequence-ID"),
                "authorization": self.headers.get("Authorization"),
                "body": body,
                "secret_in_arguments": any(secret in arguments for secret in secrets),
            }
            with (root / "requests").open("a") as log:
                log.write(json.dumps(record) + "\n")
            self.send_response(200)
            self.send_header("Content-Length", "0")
            self.end_headers()

        do_GET = do_POST = handle_request

        def log_message(self, *args):
            pass

    HTTPServer(("127.0.0.1", 8099), Handler).serve_forever()
  '';
in
pkgs.testers.runNixOSTest {
  name = "homelab-vm-e2e-backup-restore-dms";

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
        diskoModule
        secretsModule
        storageOptionsModule
        storageZfsModule
        backupsModule
        alertingModule
      ];

      system.activationScripts.installTestAgeKey = {
        text = ''
          install -d -m 0700 /var/lib/sops-nix
          install -m 0400 ${testFixtures}/age.key /var/lib/sops-nix/key.txt
        '';
        deps = [ ];
      };
      system.activationScripts.setupSecrets.deps = lib.mkAfter [ "installTestAgeKey" ];

      homelab = {
        secrets = {
          ageKeyFile = "/var/lib/sops-nix/key.txt";
          defaultSopsFile = "${testFixtures}/secrets.sops.yaml";
        };

        backups = {
          repository = "/var/lib/restic-repo";
          repositoryFile = null;
          passwordFile = config.sops.secrets."restic-password".path;
          environmentFile = null;
          initialize = true;
          prepare.zfsDatasets = [
            "tank/photos"
            "tank/music"
            "tank/documents"
          ];
        };

        alerting = {
          enable = true;
          allowInsecureHttp = true;
          ntfy = {
            urlFile = config.sops.secrets."alerting-ntfy-url".path;
            tokenFile = config.sops.secrets."alerting-ntfy-token".path;
          };
          dms = {
            enable = true;
            delayHours = 36;
            sequenceId = "backup-missing";
          };
        };
      };

      sops.validateSopsFiles = false;
      sops.secrets = {
        "restic-password".key = "test_secret";
        "alerting-ntfy-url".key = "ntfy_url";
        "alerting-ntfy-token".key = "ntfy_token";
      };

      boot.supportedFilesystems = [ "zfs" ];
      boot.zfs.forceImportRoot = false;
      networking.hostId = "cafebabe";

      services.sanoid.extraArgs = [
        "--force-update"
        "--verbose"
      ];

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

      systemd = {
        timers =
          lib.genAttrs
            [
              "restic-backups-offsite"
              "sanoid"
              "sanoid-snapshot-check"
            ]
            (_: {
              wantedBy = lib.mkForce [ ];
            });

        services = {
          mock-ntfy = {
            description = "Mock ntfy HTTP server for e2e DMS test";
            wantedBy = [ "multi-user.target" ];
            serviceConfig = {
              RuntimeDirectory = "mock";
              ExecStart = "${pkgs.python3}/bin/python3 ${mockNtfyServer}";
            };
          };

          immich-server = {
            description = "Dummy immich-server service for e2e backup test";
            wantedBy = [ "multi-user.target" ];
            serviceConfig = {
              Type = "simple";
              ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
            };
          };
        };
      };

      environment.systemPackages = [
        pkgs.restic
        config.services.postgresql.package
      ];
    };

  testScript = ''
    import json

    nas.wait_for_unit("multi-user.target")
    nas.wait_for_unit("postgresql.service")
    nas.wait_for_unit("immich-server.service")
    nas.wait_for_unit("mock-ntfy.service")
    nas.wait_for_open_port(8099)

    with subtest("BR-04: create ZFS loopback pool and tiered datasets"):
        nas.succeed("truncate -s 512M /var/lib/tank.img")
        nas.succeed("zpool create tank /var/lib/tank.img")
        for dataset in ("photos", "music", "documents", "media", "keepers"):
            nas.succeed(f"zfs create tank/{dataset}")
        nas.succeed("mkdir -p /tank/photos/canary /tank/media/movies")
        nas.succeed("printf 'canary-sample-bytes\n' > /tank/photos/canary/sample.jpg")
        nas.succeed("printf 'irreplaceable-music\n' > /tank/music/track.flac")
        nas.succeed("printf 'irreplaceable-doc\n' > /tank/documents/tax-2025.pdf")
        nas.succeed("printf 'replaceable-movie\n' > /tank/media/movies/movie.mkv")
        nas.succeed("printf 'keeper-video\n' > /tank/keepers/rare.mkv")

    with subtest("BR-04: sanoid creates snapshots across configured dataset tiers"):
        nas.succeed("rm -f /var/cache/sanoid/* /var/cache/private/sanoid/*")
        nas.succeed("systemctl start sanoid.service")
        snapshots = nas.succeed("zfs list -H -t snapshot -o name")
        if not snapshots.strip():
            sanoid_log = nas.succeed("journalctl -u sanoid.service --no-pager")
            sanoid_debug = nas.succeed(
                "${pkgs.sanoid}/bin/sanoid --take-snapshots --force-update --debug --configdir /etc/sanoid 2>&1 | tail -n 80 || true"
            )
            after_snaps = nas.succeed("zfs list -H -t snapshot -o name")
            raise AssertionError(
                f"sanoid.service created no snapshots.\n--- log ---\n{sanoid_log}\n"
                f"--- debug ---\n{sanoid_debug}\n--- after ---\n{after_snaps}"
            )
        for dataset in ("photos", "music", "documents", "media", "keepers"):
            assert f"tank/{dataset}@autosnap_" in snapshots, (
                f"Expected sanoid snapshot for tank/{dataset}, got:\n{snapshots}"
            )
        nas.succeed("systemctl start sanoid-snapshot-check.service")

    with subtest("BR-05/BR-06: atomic pg_dump and encrypted restic backup"):
        nas.succeed(
            "psql -U root -d immich -c "
            "\"CREATE TABLE assets (id INT PRIMARY KEY, path TEXT); "
            "INSERT INTO assets VALUES (1, '/tank/photos/canary/sample.jpg');\""
        )
        nas.succeed("systemctl start restic-backups-offsite.service")
        nas.succeed("systemctl is-active immich-server.service")
        nas.succeed("test -s /var/backups/db/immich.dump")

        snapshot_files = nas.succeed(
            "RESTIC_REPOSITORY=/var/lib/restic-repo "
            "RESTIC_PASSWORD_FILE=/run/secrets/restic-password "
            "restic ls latest"
        )
        for expected in (
            "/run/restic-view/photos/canary/sample.jpg",
            "/run/restic-view/music/track.flac",
            "/run/restic-view/documents/tax-2025.pdf",
            "/var/backups/db/immich.dump",
        ):
            assert expected in snapshot_files, f"Missing expected path {expected} in snapshot"

        for excluded in ("movie.mkv", "rare.mkv"):
            assert excluded not in snapshot_files, f"Unexpected excluded file {excluded} in snapshot"

    with subtest("ADR 0007: successful backup triggers scheduled ntfy DMS update without leaking secrets"):
        nas.wait_until_succeeds("test -s /run/mock/requests")
        records = [json.loads(line) for line in nas.succeed("cat /run/mock/requests").splitlines()]
        assert len(records) == 1, f"Expected 1 DMS request, got {records}"
        req = records[0]
        assert req["path"] == "/e2e-dms-topic", f"Unexpected path: {req}"
        assert req["delay"] == "36h", f"Unexpected delay: {req}"
        assert req["sequence_id"] == "backup-missing", f"Unexpected sequence_id: {req}"
        assert req["authorization"] == "Bearer e2e-test-token", f"Unexpected auth header: {req}"
        assert req["secret_in_arguments"] is False, f"Secret leaked in argv: {req}"
        assert "Missing backup" in (req["title"] or ""), f"Unexpected title: {req}"

    with subtest("BR-07: restore drill verifies canary bytes and live PostgreSQL restore"):
        nas.succeed(
            "RESTIC_REPOSITORY=/var/lib/restic-repo "
            "RESTIC_PASSWORD_FILE=/run/secrets/restic-password "
            "DB_DUMP_INCLUDE_PATH=/var/backups/db/immich.dump "
            "SAMPLE_INCLUDE_PATH=/run/restic-view/photos/canary "
            "RESTORE_TARGET_DIR=/tmp/e2e-restore "
            "${pkgs.bash}/bin/bash ${../scripts/backup/restic-restore-drill.sh}"
        )
        restored_sample = nas.succeed(
            "cat /tmp/e2e-restore/run/restic-view/photos/canary/sample.jpg"
        ).strip()
        assert restored_sample == "canary-sample-bytes", (
            f"Unexpected restored canary sample: {restored_sample!r}"
        )

        nas.succeed("createdb -U root immich_verify")
        nas.succeed("pg_restore -U root -d immich_verify /tmp/e2e-restore/var/backups/db/immich.dump")
        restored_path = nas.succeed("psql -U root -d immich_verify -tAc 'SELECT path FROM assets;'").strip()
        assert restored_path == "/tank/photos/canary/sample.jpg", (
            f"Unexpected restored DB row: {restored_path!r}"
        )
  '';
}
