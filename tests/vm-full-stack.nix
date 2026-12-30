# Combined offline NixOS VM test enabling all currently implemented homelab modules together
# (homelab-jt3, BR-01..BR-06, ADR 0005, ADR 0006, ADR 0007, ADR 0010, ADR 0016, ADR 0017).
{
  pkgs,
  sopsModule,
  secretsModule ? ../modules/secrets.nix,
  firewallModule ? ../modules/firewall.nix,
  tailscaleModule ? ../modules/tailscale.nix,
  tailscaleSidecarModule ? ../modules/tailscale-sidecar.nix,
  appNetworksModule ? ../modules/app-networks.nix,
  appCredentialsModule ? ../modules/app-credentials.nix,
  vpnNetnsModule ? ../modules/vpn-netns.nix,
  torrentStackModule ? ../modules/torrent-stack.nix,
  jellyfinModule ? ../modules/jellyfin.nix,
  navidromeModule ? ../modules/navidrome.nix,
  bazarrModule ? ../modules/bazarr.nix,
  backupsModule ? ../modules/backups.nix,
  alertingModule ? ../modules/alerting.nix,
}:

let
  # Generate random test credentials encrypted with an ephemeral age key (BR-03).
  sopsFixture =
    pkgs.runCommand "full-stack-sops-fixture"
      {
        nativeBuildInputs = [
          pkgs.age
          pkgs.python3
          pkgs.sops
        ];
      }
      ''
        mkdir -p "$out"
        age-keygen -o "$out/age.key" 2>/dev/null
        python3 ${../scripts/app-credentials/app_credentials.py} generate \
          | sops encrypt --age "$(age-keygen -y "$out/age.key")" \
            --filename-override apps.sops.yaml /dev/stdin > "$out/apps.sops.yaml"
      '';

  # Lightweight HTTP API fixture implementing the endpoints called by app_credentials.py.
  fixtureServer = pkgs.writeText "full-stack-app-fixture.py" ''
    import http.server
    import json
    import os
    import pathlib
    import sys
    import urllib.parse

    app, port = sys.argv[1], int(sys.argv[2])
    state = pathlib.Path("/data/user.json" if app == "navidrome" else "/config/user.json")
    arr_api = {"radarr": "v3", "sonarr": "v3", "lidarr": "v1", "prowlarr": "v1"}


    def user():
        return json.loads(state.read_text()) if state.exists() else None


    class Handler(http.server.BaseHTTPRequestHandler):
        def reply(self, status, data=None, location=None):
            body = json.dumps(data).encode()
            self.send_response(status)
            if location:
                self.send_header("Location", location)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def handle_request(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
            route = f"{self.command} {self.path}"
            if app in arr_api:
                self.arr(app, arr_api[app], route, body)
            else:
                getattr(self, app)(route, body)

        do_GET = do_POST = do_PUT = handle_request

        def log_message(self, *args):
            pass

        def arr(self, name, version, route, body):
            key = pathlib.Path(os.environ[f"FILE__{name.upper()}__AUTH__APIKEY"]).read_text()
            if route == "GET /ping":
                self.reply(200)
            elif route == "POST /login":
                form = dict(urllib.parse.parse_qsl(body))
                good = user() and form == {field: user()[field] for field in ("username", "password")}
                self.reply(302, location="/" if good else "/login?loginFailed=true")
            elif self.headers.get("X-Api-Key") != key:
                self.reply(401)
            elif route == f"GET /api/{version}/config/host":
                self.reply(200, {"id": 1, "username": ""})
            elif route == f"PUT /api/{version}/config/host/1":
                state.write_text(body)
                self.reply(202)
            else:
                self.reply(200)

        def jellyfin(self, route, body):
            if route == "GET /System/Info/Public":
                self.reply(200, {"StartupWizardCompleted": bool(user())})
            elif "/Startup/" in route and user():
                self.reply(401)
            elif route == "POST /Startup/User":
                pathlib.Path("/config/new.json").write_text(body)
                self.reply(204)
            elif route == "POST /Startup/Complete":
                pathlib.Path("/config/new.json").rename(state)
                self.reply(204)
            elif route == "POST /Users/AuthenticateByName":
                login = json.loads(body)
                good = user() == {"Name": login["Username"], "Password": login["Pw"]}
                self.reply(200 if good else 401, {"AccessToken": "token"})
            else:
                self.reply(200 if self.command == "GET" else 204)

        def navidrome(self, route, body):
            if route == "GET /ping":
                self.reply(200)
            elif route == "POST /auth/createAdmin":
                if user():
                    self.reply(403)
                else:
                    state.write_text(body)
                    self.reply(200, {"token": "tok"})
            elif route == "POST /auth/login":
                login = json.loads(body)
                self.reply(200 if user() == login else 401, {"token": "tok"})
            else:
                self.reply(200)

        def bazarr(self, route, body):
            self.reply(200)


    http.server.ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
  '';

  fixtureImage = pkgs.dockerTools.buildLayeredImage {
    name = "localhost/full-stack-fixture";
    tag = "test";
    config = {
      Entrypoint = [
        "${pkgs.python3}/bin/python3"
        "${fixtureServer}"
      ];
      StopSignal = "SIGKILL";
    };
  };

  fixture =
    app: port:
    { lib, ... }:
    {
      virtualisation.oci-containers.containers.${app} = {
        image = lib.mkForce "localhost/full-stack-fixture:test";
        imageFile = fixtureImage;
        pull = "never";
        cmd = [
          app
          (toString port)
        ];
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "homelab-full-stack";

  nodes.nas =
    { config, lib, ... }:
    {
      imports = [
        sopsModule
        secretsModule
        firewallModule
        tailscaleModule
        tailscaleSidecarModule
        appNetworksModule
        appCredentialsModule
        vpnNetnsModule
        torrentStackModule
        jellyfinModule
        navidromeModule
        bazarrModule
        backupsModule
        alertingModule
        (fixture "jellyfin" 8096)
        (fixture "navidrome" 4533)
        (fixture "bazarr" 6767)
        (fixture "prowlarr" 9696)
        (fixture "radarr" 7878)
        (fixture "sonarr" 8989)
        (fixture "lidarr" 8686)
        (fixture "qbittorrent" 8080)
      ];

      virtualisation = {
        memorySize = 3072;
        diskSize = 6144;
        cores = 2;
        podman.enable = true;
        oci-containers = {
          backend = "podman";
          # wg-netns is disabled at boot in this offline VM, so qBittorrent is verified via unit config.
          containers.qbittorrent.autoStart = false;
        };
      };

      system.activationScripts.installTestAgeKey.text = ''
        install -D -m 0400 ${sopsFixture}/age.key /var/lib/sops-nix/key.txt
      '';
      system.activationScripts.setupSecrets.deps = lib.mkAfter [ "installTestAgeKey" ];
      sops.validateSopsFiles = false;

      homelab = {
        firewall.lanInterfaces = [ "eth1" ];
        secrets.enable = true;
        appCredentials = {
          enable = true;
          sopsFile = "${sopsFixture}/apps.sops.yaml";
        };
        vpnNetns = {
          enable = true;
          autoStart = false;
          configFile = "/run/fixture-wg.conf";
          addresses = [ "10.200.0.2/24" ];
        };
        torrentStack = {
          enable = true;
          leakCheck.enable = false;
        };
        jellyfin = {
          enable = true;
          vaapi.enable = false;
          lanAccess = {
            enable = true;
            address = config.networking.primaryIPAddress;
            interface = "eth1";
            sourceRanges = [ "192.168.1.0/24" ];
          };
        };
        navidrome = {
          enable = true;
          musicDir = "/var/lib/media/music";
        };
        bazarr.enable = true;
        backups = {
          enable = true;
          repository = "/var/lib/restic-repo";
          repositoryFile = null;
          passwordFile = "/run/restic-password";
          environmentFile = null;
          initialize = true;
          paths = [ "/var/backups/db" ];
          prepare.postgresql = false;
        };
        alerting = {
          enable = true;
          ntfy.tokenFile = "/run/secrets/alerting-ntfy-token";
          dms.enable = true;
        };
      };

      systemd.tmpfiles.rules = [
        "d /var/lib/media/downloads 2770 root 2100 -"
        "d /var/lib/media/movies 2770 root 2100 -"
        "d /var/lib/media/tv 2770 root 2100 -"
        "d /var/lib/media/music 2770 root 2100 -"
      ];
    };

  testScript =
    { nodes, ... }:
    ''
      import json
      import shlex

      lan_ip = "${nodes.nas.networking.primaryIPAddress}"
      networked_apps = {
          "jellyfin": (101, 8096),
          "navidrome": (102, 4533),
          "radarr": (103, 7878),
          "sonarr": (104, 8989),
          "lidarr": (105, 8686),
          "prowlarr": (106, 9696),
          "bazarr": (107, 6767),
      }
      # Container cgroup memory limits from lib/linuxserver.nix and modules/navidrome.nix.
      # Podman runs each container in its own cgroup, so --memory= is used instead of unit MemoryMax.
      # Jellyfin does not currently configure a --memory= limit.
      expected_memory_bytes = {
          "navidrome": 512 * 1024 * 1024,
          "bazarr": 1024 * 1024 * 1024,
          "prowlarr": 1024 * 1024 * 1024,
          "radarr": 1024 * 1024 * 1024,
          "sonarr": 1024 * 1024 * 1024,
          "lidarr": 1024 * 1024 * 1024,
      }
      boot_watched_units = [
          "netns@vpn.service",
          "podman-jellyfin.service",
          "podman-navidrome.service",
          "podman-bazarr.service",
          "podman-prowlarr.service",
          "podman-radarr.service",
          "podman-sonarr.service",
          "podman-lidarr.service",
          "app-setup-jellyfin.service",
          "app-setup-navidrome.service",
          "app-setup-prowlarr.service",
          "app-setup-radarr.service",
          "app-setup-sonarr.service",
          "app-setup-lidarr.service",
          "tailscale-sidecar-jellyfin.service",
          "tailscale-sidecar-jellyfin-serve.service",
          "tailscale-sidecar-navidrome.service",
          "tailscale-sidecar-navidrome-serve.service",
          "tailscale-sidecar-bazarr.service",
          "tailscale-sidecar-bazarr-serve.service",
      ]

      start_all()
      nas.wait_for_unit("multi-user.target")

      with subtest("Full stack boots with no failed units or systemd ordering cycles"):
          for unit in boot_watched_units:
              nas.wait_for_unit(unit, timeout=180)
          assert (
              nas.succeed("systemctl show -p Result --value homelab-alerting-check.service").strip()
              == "success"
          )
          nas.wait_for_unit("tailscaled.service")
          nas.wait_for_unit("jellyfin-lan.socket")
          failed = nas.succeed("systemctl list-units --failed --plain --no-legend").strip()
          assert failed == "", f"Unexpected failed units at boot:\n{failed}"
          nas.fail("journalctl -b --no-pager | grep -qi 'ordering cycle'")

      with subtest("All watchedUnits have OnFailure alert wiring"):
          for unit in boot_watched_units + ["podman-qbittorrent.service", "wg-netns.service", "restic-backups-offsite.service"]:
              on_failure = nas.succeed(f"systemctl show -p OnFailure --value {unit}").strip()
              assert "homelab-alert@" in on_failure, f"Missing OnFailure alert on {unit}: {on_failure!r}"

      with subtest("BR-01: zero 0.0.0.0 or wildcard TCP listeners and loopback-only container ports"):
          tcp_listeners = nas.succeed("ss -H -ltn").strip().splitlines()
          for line in tcp_listeners:
              local_addr = line.split()[3]
              assert not local_addr.startswith("0.0.0.0:"), f"BR-01 violation: wildcard IPv4 TCP listener {line}"
              assert not local_addr.startswith("[::]:"), f"BR-01 violation: wildcard IPv6 TCP listener {line}"
              assert not local_addr.startswith("*:"), f"BR-01 violation: wildcard TCP listener {line}"
          for app, (_, port) in networked_apps.items():
              published = nas.succeed(f"podman port {app} {port}/tcp").strip()
              assert published == f"127.0.0.1:{port}", f"Expected loopback binding for {app}, got {published!r}"
          # Rootful Podman publishes loopback ports via netavark DNAT (checked above via `podman port`),
          # so the only host TCP listener on 8096 is jellyfin-lan.socket on the configured LAN IP.
          lan_socket = nas.succeed("ss -H -ltn 'sport = :8096'").strip()
          assert f"{lan_ip}:8096" in lan_socket, f"Expected Jellyfin LAN socket on {lan_ip}:8096, got {lan_socket!r}"

      with subtest("No UID/GID, bridge, or VPN namespace isolation conflicts"):
          for uid in range(2101, 2109):
              nas.succeed(f"getent passwd {uid} | grep -q '^media-{uid}:'")
              nas.succeed(f"getent group {uid} | grep -q '^media-{uid}:'")
          nas.succeed("getent group 2100 | grep -q '^media-2100:'")
          qbt_exec = nas.succeed("systemctl show -p ExecStart --value podman-qbittorrent.service")
          qbt_unit = nas.succeed(f"cat {qbt_exec.split('path=')[1].split()[0].rstrip(';')}")
          assert "--network=ns:/run/netns/vpn" in qbt_unit, "qBittorrent must run in netns/vpn (BR-02)"
          assert "--memory=2g" in qbt_unit, "qBittorrent must declare --memory=2g"
          assert "vpn-ns-killswitch" in nas.succeed("ip netns exec vpn nft list ruleset")
          assert nas.succeed("ip netns exec vpn sysctl -n net.ipv6.conf.all.disable_ipv6").strip() == "1"
          nas.succeed("systemctl start app-prepare-qbittorrent.service")
          nas.succeed("test -s /var/lib/torrent-stack/qbittorrent/qBittorrent/qBittorrent.conf")

      with subtest("Container cgroup memory limits are applied"):
          for app, expected in expected_memory_bytes.items():
              inspect = json.loads(nas.succeed(f"podman inspect {app}"))[0]
              actual = inspect["HostConfig"]["Memory"]
              assert actual == expected, f"Expected {app} memory limit {expected}, got {actual}"

      with subtest("ADR 0016: cross-app isolation and allowed host socket paths remain intact"):
          def can_connect(src, host, port):
              code = (
                  f"import socket; s = socket.create_connection(({host!r}, {port}), timeout=2); s.close()"
              )
              return (
                  nas.execute(f"podman exec {src} ${pkgs.python3}/bin/python3 -c {shlex.quote(code)}")[0]
                  == 0
              )

          # Allowed paths wired through app-path-<src>-<dst>.socket.
          for src, dst in [
              ("radarr", "prowlarr"),
              ("prowlarr", "radarr"),
              ("sonarr", "prowlarr"),
              ("lidarr", "prowlarr"),
              ("bazarr", "radarr"),
              ("bazarr", "sonarr"),
          ]:
              dst_port = networked_apps[dst][1]
              assert can_connect(src, dst, dst_port), f"Expected allowed path {src} -> {dst}:{dst_port}"

          # Denied cross-app paths and direct container-to-container attempts.
          for src, host, port in [
              ("navidrome", "10.89.101.2", 8096),
              ("navidrome", "10.89.103.2", 7878),
              ("navidrome", "10.89.102.1", 8096),
              ("jellyfin", "10.89.103.2", 7878),
              ("jellyfin", "10.89.107.2", 6767),
              ("bazarr", "10.89.105.1", 8686),
              ("bazarr", "10.89.107.1", 9696),
              ("bazarr", "10.89.107.1", 8686),
          ]:
              assert not can_connect(src, host, port), f"Unexpected cross-app connection {src} -> {host}:{port}"
    '';
}
