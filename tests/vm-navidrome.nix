# NixOS VM test for modules/navidrome.nix and the SQLite dump in modules/backups.nix (ADR 0010).
{
  pkgs,
  firewallModule ? ../modules/firewall.nix,
  tailscaleSidecarModule ? ../modules/tailscale-sidecar.nix,
  backupsModule ? ../modules/backups.nix,
  navidromeModule ? ../modules/navidrome.nix,
}:

let
  baseModules = [
    firewallModule
    tailscaleSidecarModule
    backupsModule
    navidromeModule
  ];
in
pkgs.testers.runNixOSTest {
  name = "homelab-navidrome";

  nodes = {
    nas =
      { lib, pkgs, ... }:
      {
        imports = baseModules;

        homelab = {
          navidrome.enable = true;
          # A NAS with music only: no Immich service and no PostgreSQL.
          backups = {
            repository = "/var/lib/restic-repo";
            repositoryFile = null;
            passwordFile = "/run/restic-password";
            environmentFile = null;
            initialize = true;
            # Include the live state, to prove that the excludes do not also match the dump.
            paths = [
              "/var/lib/navidrome"
              "/var/backups/db"
            ];
            prepare.postgresql = false;
          };
        };

        # Avoid pulling the OCI image inside the offline test VM.
        systemd.services.podman-navidrome.wantedBy = lib.mkForce [ ];
        environment.systemPackages = [
          pkgs.restic
          pkgs.sqlite
        ];
      };

    nas_disabled = {
      imports = baseModules;
      homelab.backups.enable = false;
    };
  };

  testScript = ''
    start_all()
    nas.wait_for_unit("multi-user.target")
    nas_disabled.wait_for_unit("multi-user.target")

    with subtest("BR-01, BR-04: loopback port, read-only music, and no capabilities"):
        exec_start = nas.succeed("systemctl show -p ExecStart --value podman-navidrome.service")
        unit = nas.succeed(f"cat {exec_start.split('path=')[1].split()[0]}")
        for expected in ("127.0.0.1:4533:4533", "/tank/music:/music:ro", "--cap-drop=ALL"):
            assert expected in unit, f"Expected {expected} in the container command"
        nas.wait_for_unit("tailscale-sidecar-navidrome.service")
        nas.fail("nft list ruleset | grep -w 4533")

    nas.succeed("echo test-only > /run/restic-password")
    backup = "systemctl start restic-backups-offsite.service"
    dump = "/var/backups/db/navidrome.db"

    with subtest("A missing database does not stop the backup"):
        nas.succeed(backup)
        nas.fail(f"test -e {dump}")

    with subtest("BR-06: the backup has a consistent dump of an open WAL database, not the live files"):
        nas.succeed("mkdir -p /var/lib/navidrome/cache && touch /var/lib/navidrome/cache/art")
        nas.succeed("sqlite3 /var/lib/navidrome/navidrome.db 'PRAGMA journal_mode=WAL; CREATE TABLE t (id INT);'")
        # Keep a connection open, so that the new row stays in the WAL file.
        nas.succeed(
            "systemd-run --unit=writer sh -c "
            "'(echo \"INSERT INTO t VALUES (42);\"; ${pkgs.coreutils}/bin/sleep infinity) "
            "| ${pkgs.sqlite}/bin/sqlite3 /var/lib/navidrome/navidrome.db'"
        )
        nas.wait_until_succeeds("test -s /var/lib/navidrome/navidrome.db-wal", timeout=30)
        nas.succeed(backup)
        restic = "RESTIC_REPOSITORY=/var/lib/restic-repo RESTIC_PASSWORD_FILE=/run/restic-password restic"
        nas.succeed(f"{restic} restore latest --target /tmp/restore")
        restored = nas.succeed("cd /tmp/restore && find . -type f").split()
        assert restored == [f".{dump}"], f"Unexpected files in the backup: {restored}"
        check = nas.succeed(f"sqlite3 /tmp/restore{dump} 'PRAGMA integrity_check; SELECT id FROM t;'")
        assert check.split() == ["ok", "42"], f"Unexpected dump content: {check}"

    with subtest("BR-06: an empty live database stops the backup and keeps the good dump"):
        good_dump = nas.succeed(f"sha256sum {dump}")
        nas.succeed("truncate -s 0 /var/lib/navidrome/navidrome.db")
        nas.fail(backup)
        assert nas.succeed(f"sha256sum {dump}") == good_dump, "The failed backup changed the good dump"

    with subtest("ADR 0006: the disabled module registers no units"):
        nas_disabled.fail("systemctl list-unit-files | grep -i navidrome")
  '';
}
