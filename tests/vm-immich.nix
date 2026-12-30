# NixOS VM test for modules/immich.nix and containerized pg_dump in modules/backups.nix (ADR 0009, ADR 0016).
{
  pkgs,
  firewallModule ? ../modules/firewall.nix,
  tailscaleSidecarModule ? ../modules/tailscale-sidecar.nix,
  backupsModule ? ../modules/backups.nix,
  immichModule ? ../modules/immich.nix,
}:

let
  baseModules = [
    firewallModule
    tailscaleSidecarModule
    backupsModule
    immichModule
  ];

  secretMarker = "IMMICH_TEST_SECRET_VALUE_DO_NOT_LEAK";
in
pkgs.testers.runNixOSTest {
  name = "homelab-immich";

  nodes = {
    nas =
      { config, lib, pkgs, ... }:
      let
        evalWith =
          extra:
          (lib.evalModules {
            modules = baseModules ++ [
              {
                options.users.groups = lib.mkOption {
                  type = lib.types.attrsOf (
                    lib.types.submodule {
                      options.gid = lib.mkOption {
                        type = lib.types.nullOr lib.types.int;
                        default = null;
                      };
                    }
                  );
                  default = {
                    render.gid = 303;
                    video.gid = 26;
                  };
                };
                options.virtualisation = lib.mkOption {
                  type = lib.types.attrsOf lib.types.anything;
                  default = { };
                };
                options.environment.etc = lib.mkOption {
                  type = lib.types.attrsOf lib.types.anything;
                  default = { };
                };
                options.systemd = lib.mkOption {
                  type = lib.types.attrsOf lib.types.anything;
                  default = { };
                };
                options.services.restic.backups = lib.mkOption {
                  type = lib.types.attrsOf lib.types.anything;
                  default = { };
                };
                options.assertions = lib.mkOption {
                  type = lib.types.listOf lib.types.anything;
                  default = [ ];
                };
                config = {
                  networking.firewall.filterForward = true;
                  homelab = {
                    immich = {
                      enable = true;
                    }
                    // extra;
                    backups.enable = false;
                  };
                };
              }
            ];
          }).config;
        av1Eval = evalWith {
          vaapi = {
            enable = true;
            enableAv1Decode = true;
          };
        };
        av1Rejected = lib.any (a: !a.assertion) av1Eval.assertions;
      in
      {
        imports = baseModules;

        # Negative evaluation checks (ADR 0009, BR-01).
        assertions = [
          {
            assertion = av1Rejected;
            message = "vaapi.enableAv1Decode = true must be rejected when VA-API is enabled on AMD Vega";
          }
          {
            assertion = config.homelab.backups.prepare.appService == "podman-immich-server";
            message = "homelab.backups.prepare.appService must target podman-immich-server";
          }
          {
            assertion = config.homelab.backups.prepare.dbContainer == "immich-postgres";
            message = "homelab.backups.prepare.dbContainer must target immich-postgres";
          }
          {
            assertion = config.homelab.tailscaleSidecars.immich.upstreamHost == "127.0.0.1";
            message = "immich sidecar must use 127.0.0.1 loopback upstream";
          }
          {
            assertion = config.homelab.tailscaleSidecars.immich.tags == [ "tag:photos" ];
            message = "immich sidecar must advertise tag:photos";
          }
        ];

        homelab = {
          immich = {
            enable = true;
            environmentFiles = [ "/run/secrets/immich-env" ];
            vaapi.enable = true;
          };
          backups = {
            repository = "/var/lib/restic-repo";
            repositoryFile = null;
            passwordFile = "/run/restic-password";
            environmentFile = null;
            initialize = true;
          };
        };

        # Avoid pulling OCI images inside the offline test VM.
        systemd.services = {
          podman-immich-server.wantedBy = lib.mkForce [ ];
          podman-immich-postgres.wantedBy = lib.mkForce [ ];
          podman-immich-valkey.wantedBy = lib.mkForce [ ];
        };

        environment.systemPackages = [
          pkgs.jq
          pkgs.postgresql
          pkgs.restic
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

    def unit_script(unit):
        exec_start = nas.succeed(f"systemctl show -p ExecStart --value {unit}")
        path = exec_start.split("path=")[1].split()[0]
        return nas.succeed(f"cat {path}")

    with subtest("BR-01, ADR 0009, ADR 0013, ADR 0016: pinned images, networks, loopback port, hardening"):
        server_script = unit_script("podman-immich-server.service")
        postgres_script = unit_script("podman-immich-postgres.service")
        valkey_script = unit_script("podman-immich-valkey.service")

        for name, script in (
            ("immich-server", server_script),
            ("immich-postgres", postgres_script),
            ("immich-valkey", valkey_script),
        ):
            assert "@sha256:" in script, f"{name} must use a digest-pinned image"
            assert "--cap-drop=ALL" in script, f"{name} must drop all capabilities"
            assert "--security-opt=no-new-privileges" in script, f"{name} must set no-new-privileges"
            assert "--privileged" not in script, f"{name} must never be privileged"
            assert "--network=host" not in script, f"{name} must never use host networking"

        assert "127.0.0.1:2283:2283" in server_script, "immich-server must bind 127.0.0.1:2283:2283"
        assert "-p " not in postgres_script and "--publish" not in postgres_script, "immich-postgres must not publish ports"
        assert "-p " not in valkey_script and "--publish" not in valkey_script, "immich-valkey must not publish ports"

        assert "immich-ui" in server_script and "immich-internal" in server_script
        assert "immich-internal" in postgres_script and "immich-ui" not in postgres_script
        assert "immich-internal" in valkey_script and "immich-ui" not in valkey_script

        assert "/tank/photos:/usr/src/app/upload" in server_script
        assert "/var/lib/immich/thumbs:/usr/src/app/upload/thumbs" in server_script
        assert "/var/lib/immich/encoded-video:/usr/src/app/upload/encoded-video" in server_script
        assert "/var/lib/immich/postgres:/var/lib/postgresql/data" in postgres_script
        assert "/var/lib/immich/valkey:/data" in valkey_script

        assert "LIBVA_DRIVER_NAME=radeonsi" in server_script
        assert "--device=/dev/dri/renderD128:/dev/dri/renderD128" in server_script
        assert "IMMICH_CONFIG_BACKUP_DATABASE_ENABLED=false" in server_script

    with subtest("BR-01: nftables does not open Immich internal or loopback ports"):
        rules = nas.succeed("nft list ruleset")
        for port in ("2283", "5432", "6379", "3003"):
            assert f"dport {port}" not in rules, f"Unexpected open port {port} in nftables"

    with subtest("ADR 0005: Tailscale sidecar is enabled with tag:photos"):
        nas.wait_for_unit("tailscale-sidecar-immich.service")
        nas.succeed("systemctl is-enabled tailscale-sidecar-immich.service")
        nas.succeed("systemctl is-enabled tailscale-sidecar-immich-serve.service")
        nas.succeed("systemctl is-enabled tailscale-sidecar-immich-key-expiry-check.timer")
        serve_exec = unit_script("tailscale-sidecar-immich-serve.service")
        assert "tag:photos" in serve_exec
        assert "127.0.0.1:2283" in serve_exec

    with subtest("BR-03: ConditionPathExists guards secret-consuming units and no secret leaks"):
        for unit in ("podman-immich-server.service", "podman-immich-postgres.service"):
            cond = nas.succeed(f"systemctl show -p ConditionPathExists --value {unit}")
            assert "/run/secrets/immich-env" in cond, f"{unit} must guard on /run/secrets/immich-env"
        nas.fail(f"grep -rq '{secretMarker}' /etc/systemd/system/")
        nas.fail(f"journalctl | grep -q '{secretMarker}'")

    with subtest("BR-05: .nobackup sentinels exist only in cache/DB/internal backup dirs"):
        for path in (
            "/var/lib/immich/postgres/.nobackup",
            "/var/lib/immich/valkey/.nobackup",
            "/var/lib/immich/ml-cache/.nobackup",
            "/var/lib/immich/thumbs/.nobackup",
            "/var/lib/immich/encoded-video/.nobackup",
            "/tank/photos/upload/backups/.nobackup",
        ):
            nas.succeed(f"test -f {path}")
        nas.fail("test -e /tank/photos/.nobackup")

    with subtest("BR-04, BR-05: containerized pg_dump -Fc hook runs via podman exec and verifies restore"):
        nas.succeed("mkdir -p /var/backups/db /tmp/mock-bin")
        nas.succeed(
            "\n".join([
                "cat <<'EOF' > /tmp/mock-bin/podman",
                "#!/usr/bin/env bash",
                "set -euo pipefail",
                'echo "podman $*" >> /tmp/mock-calls.log',
                'if [[ "$1" == "exec" && "$2" == "immich-postgres" ]]; then',
                '  echo "pg-custom-dump-bytes"',
                'elif [[ "$1" == "exec" && "$2" == "-i" && "$3" == "immich-postgres" ]]; then',
                "  cat >/dev/null",
                '  echo "TOC"',
                "else",
                "  exit 1",
                "fi",
                "EOF",
                "chmod +x /tmp/mock-bin/podman",
                "cat <<'EOF' > /tmp/mock-bin/systemctl",
                "#!/usr/bin/env bash",
                'echo "systemctl $*" >> /tmp/mock-calls.log',
                "EOF",
                "chmod +x /tmp/mock-bin/systemctl",
            ])
        )
        nas.succeed(
            "PODMAN_BIN=/tmp/mock-bin/podman "
            "SYSTEMCTL_BIN=/tmp/mock-bin/systemctl "
            "DB_CONTAINER=immich-postgres "
            "DB_USER=immich "
            "DB_NAME=immich "
            "APP_SERVICE=podman-immich-server "
            "DUMP_DIR=/var/backups/db "
            "DUMP_FILE=/var/backups/db/immich.dump "
            "bash ${../scripts/backup/restic-prepare.sh}"
        )
        calls = nas.succeed("cat /tmp/mock-calls.log")
        assert "systemctl stop podman-immich-server" in calls
        assert "podman exec immich-postgres pg_dump -Fc -U immich immich" in calls
        assert "podman exec -i immich-postgres pg_restore --list" in calls
        assert "systemctl start podman-immich-server" in calls
        nas.succeed("test -s /var/backups/db/immich.dump")

    with subtest("ADR 0006: disabled Immich registers zero podman-immich or sidecar units"):
        nas_disabled.fail("systemctl list-unit-files | grep -iE 'podman-immich|tailscale-sidecar-immich'")
  '';
}
