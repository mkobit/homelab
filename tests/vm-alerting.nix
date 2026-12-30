# Offline VM test for failure alerts and the backup heartbeat (ADR 0007).
# The node is the real NAS host configuration with a local HTTP server in place of ntfy.sh.
{ pkgs, nasModules }:

let
  inherit (pkgs) lib;

  # Records each request. While /run/mock/failures is more than zero, it answers with HTTP 500.
  mockServer = pkgs.writeText "mock-server.py" ''
    import glob, json, pathlib
    from http.server import BaseHTTPRequestHandler, HTTPServer

    root = pathlib.Path("/run/mock")
    failures = root / "failures"

    class Handler(BaseHTTPRequestHandler):
        def handle_request(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
            # The client waits for the answer, so its arguments are still visible here.
            arguments = b"".join(pathlib.Path(p).read_bytes() for p in glob.glob("/proc/[0-9]*/cmdline"))
            token = (self.headers.get("Authorization") or "").removeprefix("Bearer ")
            secrets = [value.encode() for value in (self.path.strip("/"), token) if value]
            remaining = int(failures.read_text()) if failures.exists() else 0
            failures.write_text(str(max(0, remaining - 1)))
            record = {
                "path": self.path,
                "title": self.headers.get("Title"),
                "delay": self.headers.get("Delay"),
                "sequence_id": self.headers.get("X-Sequence-ID"),
                "authorization": self.headers.get("Authorization"),
                "injected": self.headers.get("X-Injected"),
                "body": body,
                "secret_in_arguments": any(secret in arguments for secret in secrets),
            }
            with (root / "requests").open("a") as log:
                log.write(json.dumps(record) + "\n")
            self.send_response(500 if remaining else 200)
            self.send_header("Content-Length", "0")
            self.end_headers()

        do_GET = do_POST = handle_request

        def log_message(self, *args):
            pass

    HTTPServer(("127.0.0.1", 8099), Handler).serve_forever()
  '';

  evalNas =
    module:
    (import "${pkgs.path}/nixos/lib/eval-config.nix" {
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = nasModules ++ [ module ];
    }).config;

  disabled = evalNas { homelab.alerting.enable = false; };
  dmsDefault = evalNas { homelab.backups.enable = true; };
  storePath = evalNas {
    homelab.alerting.ntfy.urlFile = "${pkgs.writeText "example" "https://ntfy.example/topic"}";
  };
  recursive = evalNas { homelab.alerting.watchedUnits = [ "homelab-alert@example.service" ]; };
  withPool = evalNas {
    # An operator creates the pool by hand, so there are no dataPoolDevices.
    homelab.storage.dataPoolMountpoint = "/tank";
  };
  withNavidrome = evalNas { homelab.navidrome.enable = true; };
  withNavidromeNoSidecar = evalNas {
    homelab.navidrome = {
      enable = true;
      tailscaleSidecar.enable = false;
    };
  };
  withSidecarNoKeyExpiry = evalNas {
    homelab.tailscaleSidecars.custom = {
      enable = true;
      upstreamPort = 8080;
      tags = [ "tag:custom" ];
      requireKeyExpiryDisabled = false;
    };
  };
  dmsOf = m: (evalNas m).homelab.alerting.dms;
  evalFails = m: !(builtins.tryEval (builtins.deepSeq (dmsOf m) true)).success;
  rejects = text: config: lib.any (a: !a.assertion && lib.hasInfix text a.message) config.assertions;
  hasAppOrSidecar = lib.any (
    name: lib.hasPrefix "podman-" name || lib.hasPrefix "tailscale-sidecar-" name
  );
  watchedBy = config: config.homelab.alerting.watchedUnits;
  watches = config: name: config.systemd.services.${name}.onFailure == [ "homelab-alert@%n.service" ];
in
# Disabled alerting leaves no trace in the units, ZED, or smartd.
assert
  !(lib.any (name: lib.hasPrefix "homelab-alert" name || lib.hasPrefix "homelab-dms" name) (
    lib.attrNames disabled.systemd.services
  ));
assert !(disabled.systemd.services ? sanoid-snapshot-check);
assert lib.all (s: s.onFailure == [ ] && s.onSuccess == [ ]) (
  lib.attrValues disabled.systemd.services
);
assert !(disabled.systemd.services.restic-backups-offsite.serviceConfig ? TimeoutStartSec);
assert !(disabled.services.zfs.zed.settings ? ZED_EMAIL_PROG);
assert !disabled.services.smartd.notifications.mail.enable;
assert !(rejects "homelab.alerting" disabled);
# The scheduled missing-backup check stays off by default until verified on live ntfy.sh.
assert !dmsDefault.homelab.alerting.dms.enable;
assert !(dmsDefault.systemd.services ? homelab-dms-backup);
assert dmsDefault.systemd.services.restic-backups-offsite.onSuccess == [ ];
assert evalFails { homelab.alerting.dms.delayHours = 0; };
assert evalFails { homelab.alerting.dms.delayHours = 73; };
assert evalFails { homelab.alerting.dms.sequenceId = "bad id/with\nnewline"; };
assert rejects "/nix/store" storePath;
assert rejects "homelab-alert@" recursive;
# NixOS imports and mounts the data pool at boot, and a failure sends an alert.
assert lib.all (name: withPool.systemd.services.${name}.onFailure == [ "homelab-alert@%n.service" ])
  [
    "sanoid-snapshot-check"
    "zfs-import-tank"
    "zfs-mount"
  ];
assert withPool.systemd.services.zfs-import-tank.script != "";
# Disabled apps and sidecars add no watched units.
assert !(hasAppOrSidecar (watchedBy withPool));
assert !(lib.any (lib.hasPrefix "tailscale-sidecar-") (lib.attrNames withPool.systemd.services));
assert
  !(lib.any (name: withPool.systemd.services ? "podman-${name}") [
    "navidrome"
    "jellyfin"
    "bazarr"
    "qbittorrent"
    "prowlarr"
    "radarr"
    "sonarr"
    "lidarr"
  ]);
# Enabled apps and their Tailscale sidecars are watched for failures.
assert lib.all (watches withNavidrome) [
  "podman-navidrome"
  "tailscale-sidecar-navidrome"
  "tailscale-sidecar-navidrome-serve"
  "tailscale-sidecar-navidrome-key-expiry-check"
];
assert watches withNavidromeNoSidecar "podman-navidrome";
assert !(lib.any (lib.hasPrefix "tailscale-sidecar-navidrome") (watchedBy withNavidromeNoSidecar));
assert
  !(lib.any (lib.hasPrefix "tailscale-sidecar-navidrome") (
    lib.attrNames withNavidromeNoSidecar.systemd.services
  ));
assert lib.all (watches withSidecarNoKeyExpiry) [
  "tailscale-sidecar-custom"
  "tailscale-sidecar-custom-serve"
];
assert !(lib.elem "tailscale-sidecar-custom-key-expiry-check" (watchedBy withSidecarNoKeyExpiry));
assert !(withSidecarNoKeyExpiry.systemd.services ? tailscale-sidecar-custom-key-expiry-check);

pkgs.testers.runNixOSTest {
  name = "homelab-alerting";

  nodes.nas =
    { pkgs, ... }:
    {
      imports = nasModules;

      homelab = {
        alerting = {
          allowInsecureHttp = true;
          retryIntervalSec = 3;
          ntfy.tokenFile = "/run/secrets/alerting-ntfy-token";
          dms.enable = true;
          # The suffix is optional.
          watchedUnits = [
            "noisy.service"
            "flapping"
            "offline"
          ];
        };

        backups = {
          repository = "/var/lib/restic-repo";
          repositoryFile = null;
          passwordFile = "/etc/restic-test-password";
          environmentFile = null;
          initialize = true;
          paths = [ "/var/backups/db" ];
          prepare = {
            postgresql = false;
            sqliteBackups.app = "/var/lib/app/app.db";
          };
        };

        # There is no configuration file, so wg-netns.service fails at each start.
        vpnNetns = {
          enable = true;
          configFile = "/run/no-such-wg.conf";
          addresses = [ "10.200.0.2/24" ];
        };
      };

      environment.etc."restic-test-password".text = "test-only";
      environment.systemPackages = [ pkgs.sqlite ];

      # The test starts these units itself.
      systemd.timers =
        lib.genAttrs
          [
            "restic-backups-offsite"
            "sanoid"
            "sanoid-snapshot-check"
            "tailscale-key-expiry-check"
            "zfs-scrub"
          ]
          (_: {
            wantedBy = lib.mkForce [ ];
          });

      systemd.services = {
        mock-server = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            ExecStart = "${pkgs.python3}/bin/python3 ${mockServer}";
            RuntimeDirectory = "mock";
            RuntimeDirectoryPreserve = true;
          };
        };
        # With oneshot, "systemctl start" waits for the result.
        noisy = {
          serviceConfig.Type = "oneshot";
          script = ''
            echo "journal-only-detail"
            exit 1
          '';
        };
        flapping = {
          serviceConfig.Type = "oneshot";
          script = "exit 1";
        };
        offline = {
          serviceConfig.Type = "oneshot";
          script = "exit 1";
        };
      };
    };

  testScript = ''
    import json
    import re
    import time

    start_all()
    nas.wait_for_unit("multi-user.target")
    nas.wait_for_unit("mock-server.service")
    nas.wait_for_open_port(8099)

    def requests(text=""):
        lines = nas.succeed("cat /run/mock/requests 2>/dev/null || true").splitlines()
        return [r for r in map(json.loads, lines) if text in r["path"] + r["body"]]

    # Search here and not in the VM, where the search text would be in the arguments of a process.
    def wait_for_request(text, count=1):
        for _ in range(60):
            found = requests(text)
            if len(found) >= count:
                break
            time.sleep(1)
        assert len(found) == count, f"Expected {count} requests with {text!r}, got: {found}"
        return found[-1]

    with subtest("Missing secrets do not fail the boot, and the journal has a warning"):
        nas.wait_until_succeeds("systemctl is-failed wg-netns.service", timeout=60)
        for name in ["ntfy-url", "ntfy-token"]:
            nas.wait_until_succeeds(
                f"journalctl -p warning -u homelab-alerting-check | grep -F /run/secrets/alerting-{name}", timeout=30
            )
        nas.fail("systemctl list-units --failed --plain | grep -E 'homelab-(alert|dms)'")
        assert requests() == []

    # Make the secrets at runtime, so no store path can contain them.
    topic, token = nas.succeed("for i in 1 2; do od -An -N12 -tx1 /dev/urandom | tr -d ' '; done").split()
    nas.succeed(
        "mkdir -p /run/secrets && cd /run/secrets && umask 077 && "
        f"echo http://127.0.0.1:8099/{topic} >alerting-ntfy-url && echo {token} >alerting-ntfy-token"
    )

    with subtest("A failed unit sends an alert without its log"):
        nas.fail("systemctl start noisy.service")
        alert = wait_for_request("noisy.service")
        assert alert["path"] == f"/{topic}", alert
        assert alert["authorization"] == f"Bearer {token}", alert
        assert "journal-only-detail" not in json.dumps(alert), alert
        fields = r"Host: nas\nSource: systemd\nUnit: noisy\.service, result: exit-code\nPriority: high\nTime: [0-9TZ:-]+"
        assert re.fullmatch(fields, alert["body"]), alert

    with subtest("A failed VPN start sends an alert"):
        nas.fail("systemctl start wg-netns.service")
        wait_for_request("wg-netns.service")
        assert "homelab-alert@" in nas.succeed("systemctl show -p OnFailure --value netns@vpn.service")

    with subtest("Good backups schedule and replace the missing-backup alert, and a bad database sends only an alert"):
        nas.succeed("mkdir -p /var/lib/app && sqlite3 /var/lib/app/app.db 'CREATE TABLE t (x); INSERT INTO t VALUES (1);'")
        nas.succeed("systemctl start restic-backups-offsite.service")
        first = wait_for_request("Source: backup-dms", 1)
        assert first["path"] == f"/{topic}", first
        assert first["authorization"] == f"Bearer {token}", first
        assert first["delay"] == "36h", first
        assert first["sequence_id"] == "backup-missing", first
        assert requests("restic-backups-offsite") == []
        assert nas.succeed("systemctl show -p TimeoutStartUSec --value restic-backups-offsite").strip() == "6h"

        nas.succeed("systemctl start restic-backups-offsite.service")
        second = wait_for_request("Source: backup-dms", 2)
        assert second["path"] == f"/{topic}", second
        assert second["delay"] == "36h", second
        assert second["sequence_id"] == "backup-missing", second

        nas.succeed("echo 'this is not a database, and it is long enough to read' >/var/lib/app/app.db")
        nas.fail("systemctl start restic-backups-offsite.service")
        wait_for_request("restic-backups-offsite.service")
        assert len(requests("Source: backup-dms")) == 2, requests("Source: backup-dms")

    with subtest("A backup that is stopped before it completes sends no scheduled alert"):
        nas.succeed("mkdir -p /run/systemd/system/restic-backups-offsite.service.d")
        nas.succeed(
            "printf '[Service]\\nExecStart=\\nExecStart=/run/current-system/sw/bin/sleep 600\\nExecStartPre=\\n' "
            ">/run/systemd/system/restic-backups-offsite.service.d/hang.conf && systemctl daemon-reload"
        )
        nas.succeed("systemctl start --no-block restic-backups-offsite.service")
        nas.wait_until_succeeds("systemctl show -p SubState --value restic-backups-offsite | grep -x start", timeout=30)
        nas.succeed("systemctl stop restic-backups-offsite.service")
        wait_for_request("restic-backups-offsite.service", 2)
        assert len(requests("Source: backup-dms")) == 2, requests("Source: backup-dms")

    with subtest("A real ZFS device fault sends an alert"):
        zed_rc = nas.succeed("cat /etc/zfs/zed.d/zed.rc")
        assert re.search(r'^ZED_EMAIL_PROG="?/nix/store/.*homelab-notify-zed"?$', zed_rc, re.M), zed_rc
        assert re.search(r"^ZED_NOTIFY_VERBOSE=0$", zed_rc, re.M), zed_rc
        nas.wait_for_unit("zfs-zed.service")
        nas.succeed("truncate -s 128M /var/lib/disk-a /var/lib/disk-b")
        nas.succeed("zpool create testpool mirror /var/lib/disk-a /var/lib/disk-b")
        nas.succeed("zpool offline -f testpool /var/lib/disk-a")
        alert = wait_for_request("testpool")
        assert "Pool: testpool, event: statechange, device state: FAULTED" in alert["body"], alert
        assert "disk-a" not in alert["body"], alert

    with subtest("The smartd mail command sends an alert, and checks do not wake the disks"):
        unit = nas.succeed("systemctl cat smartd.service")
        conf_path = unit.split("--configfile=")[1].split()[0]
        conf = nas.succeed(f"cat {conf_path}")
        scan = next(line for line in conf.splitlines() if line.startswith("DEVICESCAN"))
        assert "-n standby,q" in scan and "-M diminishing" in scan, scan
        # The VM has no SMART disk, so only check that smartd accepts the configuration.
        output = nas.execute(f"${pkgs.smartmontools}/sbin/smartd -q onecheck -c {conf_path} 2>&1")[1]
        assert "syntax error" not in output.lower() and "DEVICESCAN" in output, output
        command = scan.split("-M exec ")[1].split()[0]
        nas.succeed(
            "SMARTD_DEVICE=/dev/sdx SMARTD_DEVICETYPE=sat SMARTD_FAILTYPE=Health "
            f"SMARTD_SUBJECT=subject SMARTD_FULLMESSAGE='serial WX-123' {command}"
        )
        alert = wait_for_request("/dev/sdx")
        assert "failure: Health" in alert["body"] and "WX-123" not in alert["body"], alert

    with subtest("A missing ZFS snapshot fails sanoid-snapshot-check and sends an alert"):
        exec_start = nas.succeed("systemctl show -p ExecStart --value sanoid-snapshot-check.service")
        assert "--monitor-snapshots" in exec_start, exec_start
        nas.fail("systemctl start sanoid-snapshot-check.service")
        wait_for_request("sanoid-snapshot-check.service")

    with subtest("sanoid.service runs as DynamicUser oneshot and creates all snapshots before returning"):
        assert nas.succeed("systemctl show -p Type --value sanoid.service").strip() == "oneshot"
        assert nas.succeed("systemctl show -p DynamicUser --value sanoid.service").strip() == "yes"
        nas.succeed("truncate -s 256M /var/lib/sanoid-tank.img")
        nas.succeed("zpool create tank /var/lib/sanoid-tank.img")
        for dataset in ("photos", "music", "documents", "media", "keepers"):
            nas.succeed(f"zfs create tank/{dataset}")
        # Clear cache left by the earlier missing-snapshot check when tank did not exist yet.
        nas.succeed("rm -rf /var/cache/sanoid /var/cache/private/sanoid")
        # No --wait flag: Type=oneshot must block until sanoid has created all snapshots.
        nas.succeed("systemctl start sanoid.service")
        snapshots = nas.succeed("zfs list -H -t snapshot -o name")
        for dataset in ("photos", "music", "documents", "media", "keepers"):
            assert f"tank/{dataset}@autosnap_" in snapshots, (
                f"Expected sanoid snapshot for tank/{dataset}, got:\n{snapshots}"
            )
            assert nas.succeed(f"zfs allow tank/{dataset}").strip() == "", (
                f"Expected zfs allow delegation to be cleaned up on tank/{dataset}"
            )
        nas.succeed("systemctl start sanoid-snapshot-check.service")

    with subtest("A failed disk monitor sends an alert"):
        # The VM has no SMART disk, so smartd fails.
        nas.fail("systemctl start smartd.service")
        wait_for_request("smartd.service")
        assert "homelab-alert@" in nas.succeed("systemctl show -p OnFailure --value zfs-zed.service")

    with subtest("Alerts wait until the server is available again"):
        nas.succeed("systemctl stop mock-server.service")
        nas.fail("systemctl start offline.service")
        nas.succeed(
            "ZEVENT_POOL=offlinepool ZEVENT_SUBCLASS=statechange "
            "$(sed -n 's/^ZED_EMAIL_PROG=\"\\?\\([^\"]*\\).*/\\1/p' /etc/zfs/zed.d/zed.rc) </dev/null"
        )
        # Each delivery fails two times, so the first set of attempts is complete.
        for text in ["homelab-alert@offline.service.service", "run-*.service"]:
            nas.wait_until_succeeds(
                f"test $(journalctl -u '{text}' | grep -c 'The delivery failed') -ge 2", timeout=90
            )
        nas.succeed("systemctl start mock-server.service")
        wait_for_request("offline.service")
        wait_for_request("offlinepool")
        nas.wait_until_fails("systemctl list-jobs | grep -E 'homelab-alert|run-'", timeout=30)

    with subtest("Repeated failures of one unit are throttled"):
        for _ in range(4):
            nas.fail("systemctl start flapping.service")
            # Let the alert finish, so the count shows the rate limit and not merged jobs.
            nas.wait_until_fails("systemctl list-jobs | grep homelab-alert@flapping", timeout=30)
            nas.succeed("sleep 1")
        assert len(requests("flapping.service")) == 2, requests("flapping.service")
        assert "start-limit-hit" in nas.succeed("systemctl show -p Result 'homelab-alert@flapping.service.service'")

    with subtest("A temporary server error causes a new attempt"):
        nas.succeed("echo 2 >/run/mock/failures")
        nas.succeed("homelab-notify --test")
        assert len(requests("Source: test")) == 3, requests("Source: test")

    with subtest("A delivery that always fails reports an error"):
        nas.succeed("echo 3 >/run/mock/failures")
        status, output = nas.execute("homelab-notify --test 2>&1")
        assert status != 0 and "HTTP status 500" in output and topic not in output, output

    with subtest("Text and secret files cannot add curl directives or HTTP headers"):
        text = "injection\\r\\nX-Injected: yes\\nurl = \"http://127.0.0.1:8099/other\"\\n@/etc/passwd"
        nas.succeed(f"text=$(printf '{text}') && homelab-notify --source \"$text\" --title \"$text\" --tags \"$text\" --message \"$text\"")
        alert = wait_for_request("injection")
        assert alert["injected"] is None and "root:" not in alert["body"], alert
        assert requests("/other")[0]["path"] == f"/{topic}", requests("/other")

        nas.succeed(f"printf 'http://127.0.0.1:8099/{topic}\\noutput = /run/injected\\n' >/run/secrets/alerting-ntfy-url")
        before = len(requests())
        status, output = nas.execute("homelab-notify --test 2>&1")
        assert status != 0 and topic not in output, output
        assert len(requests()) == before
        nas.fail("test -e /run/injected")

    with subtest("The secrets are not in arguments, the journal, units, or their scripts"):
        assert not any(r["secret_in_arguments"] for r in requests())
        nas.succeed(f"printf '%s\\n' {topic} {token} >/run/patterns")
        nas.fail("journalctl --no-pager | grep -qFf /run/patterns")
        nas.fail("grep -rqFf /run/patterns /etc/systemd /run/systemd/system $(systemctl show -p ExecStart 'homelab-*' | grep -o '/nix/store/[^ ;]*' | sort -u)")
  '';
}
