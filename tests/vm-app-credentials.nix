# Administrators and API keys from sops (ADR 0017, BR-03). The apps are fixtures with the same API.
# scripts/app-credentials/test-images.sh tests the real images.
{
  pkgs,
  sopsModule,
  secretsModule,
  vpnNetnsModule,
  torrentStackModule,
  tailscaleModule,
  tailscaleSidecarModule,
  jellyfinModule,
  bazarrModule,
  alertingModule,
  appCredentialsModule,
}:

let
  # The values are random, so they are only in the encrypted file.
  sopsFixture =
    pkgs.runCommand "app-credentials-sops-fixture"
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

  fixtureServer = pkgs.writeText "app-fixture.py" ''
    import http.server
    import json
    import os
    import pathlib
    import sys
    import urllib.parse

    app, port = sys.argv[1], int(sys.argv[2])
    state = pathlib.Path("/config/user.json")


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
            getattr(self, app)(f"{self.command} {self.path}", body)

        do_GET = do_POST = do_PUT = handle_request

        def radarr(self, route, body):
            key = pathlib.Path(os.environ["FILE__RADARR__AUTH__APIKEY"]).read_text()
            if route == "GET /ping":
                self.reply(200)
            elif route == "POST /login":
                form = dict(urllib.parse.parse_qsl(body))
                good = user() and form == {name: user()[name] for name in ("username", "password")}
                self.reply(302, location="/" if good else "/login?loginFailed=true")
            elif self.headers.get("X-Api-Key") != key:
                self.reply(401)
            elif route == "GET /api/v3/config/host":
                self.reply(200, {"id": 1, "username": ""})
            elif route == "PUT /api/v3/config/host/1":
                state.write_text(body)
                self.reply(202)

        def jellyfin(self, route, body):
            if route == "GET /name":
                self.reply(200, "jellyfin")
            elif route == "GET /System/Info/Public":
                self.reply(200, {"StartupWizardCompleted": bool(user())})
            elif "/Startup/" in route and user():
                self.reply(401)
            elif route == "POST /Startup/User":
                if pathlib.Path("/config/broken").exists():
                    self.reply(500)
                else:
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

        def bazarr(self, route, body):
            self.reply(200)


    http.server.ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
  '';

  fixtureImage = pkgs.dockerTools.buildLayeredImage {
    name = "localhost/app-credentials-fixture";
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
        image = lib.mkForce "localhost/app-credentials-fixture:test";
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
  name = "homelab-app-credentials";

  nodes = {
    nas =
      { config, lib, ... }:
      {
        imports = [
          sopsModule
          secretsModule
          vpnNetnsModule
          torrentStackModule
          tailscaleModule
          tailscaleSidecarModule
          jellyfinModule
          bazarrModule
          alertingModule
          appCredentialsModule
          (fixture "radarr" 7878)
          (fixture "jellyfin" 8096)
          (fixture "bazarr" 6767)
        ];

        virtualisation = {
          memorySize = 2048;
          # Podman makes temporary copies of the fixture image.
          diskSize = 6144;
          # The VPN is off in this test, so only the prepare unit of qBittorrent runs.
          oci-containers.containers.qbittorrent.autoStart = false;
        };

        system.activationScripts.installTestAgeKey.text = ''
          install -D -m 0400 ${sopsFixture}/age.key /var/lib/sops-nix/key.txt
        '';
        system.activationScripts.setupSecrets.deps = lib.mkAfter [ "installTestAgeKey" ];
        sops.validateSopsFiles = false;

        homelab = {
          # There are no secret files, so the alert units do nothing.
          alerting.enable = true;
          appCredentials = {
            enable = true;
            sopsFile = "${sopsFixture}/apps.sops.yaml";
          };
          firewall.lanInterfaces = [ "eth1" ];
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
          bazarr.enable = true;
          tailscaleSidecars.radarr = {
            enable = true;
            upstreamPort = 7878;
            tags = [ "tag:admin-apps" ];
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
            prowlarr.enable = false;
            sonarr.enable = false;
            lidarr.enable = false;
          };
        };
        systemd.tmpfiles.rules = [
          "d /var/lib/media/downloads 0750 1000 1000 -"
          "d /var/lib/media/movies 0750 1000 1000 -"
          "d /var/lib/media/tv 0750 1000 1000 -"
          "d /var/lib/torrent-stack/radarr 0750 1000 1000 -"
          # The first setup of Jellyfin fails.
          "f /var/lib/jellyfin/config/broken 0644 root root -"
        ];
      };

    client = { };
  };

  testScript =
    { nodes, ... }:
    ''
      import base64
      import hashlib
      import json
      import shlex

      username = "homelab-admin"
      lan_url = "http://${nodes.nas.networking.primaryIPAddress}:8096/name"
      jellyfin_sidecar = "tailscale-sidecar-jellyfin.service"

      start_all()
      client.wait_for_unit("multi-user.target")


      def secret(name):
          return nas.succeed(f"cat /run/secrets/apps/{name}")


      def is_active(unit):
          return nas.execute(f"systemctl is-active --quiet {unit}")[0] == 0


      def wait_until_open():
          client.wait_until_succeeds(f"curl -sf --max-time 5 {lan_url} | grep -q jellyfin", timeout=120)
          nas.wait_for_unit(jellyfin_sidecar)
          nas.wait_for_unit("tailscale-sidecar-jellyfin-serve.service")


      def assert_jellyfin_admin():
          stored = json.loads(nas.succeed("cat /var/lib/jellyfin/config/user.json"))
          assert stored == {"Name": username, "Password": secret("jellyfin/password")}


      with subtest("An app stays closed when its setup fails"):
          nas.wait_until_succeeds("curl -sf --max-time 5 http://127.0.0.1:8096/name", timeout=180)
          nas.wait_until_succeeds("journalctl -u app-setup-jellyfin | grep -F 'POST /Startup/User gave status 500'", timeout=60)
          assert not is_active(jellyfin_sidecar), "The sidecar runs before the setup is complete"
          client.fail(f"curl -sf --max-time 5 {lan_url}")

      with subtest("An app stays closed after the last attempt, and a new start opens it"):
          nas.succeed("systemctl kill -s KILL app-setup-jellyfin")
          nas.wait_until_succeeds("systemctl is-failed --quiet app-setup-jellyfin", timeout=30)
          assert not is_active(jellyfin_sidecar), "The sidecar runs after a failed setup"
          alert = "homelab-alert@app-setup-jellyfin.service.service"
          nas.wait_until_succeeds(f"journalctl -u {alert} | grep -q .", timeout=30)
          # A client that connects again and again must not start the setup.
          client.fail(f"for i in $(seq 30); do curl -sf --max-time 5 {lan_url} && exit 0; done; exit 1")
          nas.succeed("systemctl is-failed --quiet app-setup-jellyfin")
          nas.succeed("rm /var/lib/jellyfin/config/broken && systemctl restart podman-jellyfin")
          wait_until_open()
          assert_jellyfin_admin()

      with subtest("A deleted app state gets a new administrator before the app opens"):
          nas.succeed("systemctl stop podman-jellyfin")
          nas.succeed("systemctl start tailscale-sidecar-jellyfin-key-expiry-check")
          assert not is_active(jellyfin_sidecar), "The sidecar runs while the app is stopped"
          assert not is_active("podman-jellyfin"), "The key check started the app"
          nas.succeed("rm /var/lib/jellyfin/config/user.json; touch /var/lib/jellyfin/config/broken")
          nas.succeed("systemctl start podman-jellyfin")
          nas.wait_until_succeeds("curl -sf --max-time 5 http://127.0.0.1:8096/name", timeout=60)
          client.fail(f"curl -sf --max-time 5 {lan_url}")
          assert not is_active(jellyfin_sidecar), "The sidecar runs before the setup is complete"
          nas.succeed("rm /var/lib/jellyfin/config/broken")
          wait_until_open()
          assert_jellyfin_admin()

      with subtest("The access returns after the app crashes"):
          nas.succeed("podman kill jellyfin")
          nas.wait_until_fails(f"systemctl is-active --quiet {jellyfin_sidecar}", timeout=30)
          wait_until_open()

      with subtest("The access returns after the firewall restarts"):
          nas.succeed("systemctl restart nftables")
          wait_until_open()

      with subtest("Radarr gets the key from a file and the administrator through the API"):
          nas.wait_for_unit("app-setup-radarr.service")
          nas.wait_for_unit("tailscale-sidecar-radarr.service")
          stored = json.loads(nas.succeed("cat /var/lib/torrent-stack/radarr/user.json"))
          assert stored["username"] == username
          assert stored["password"] == secret("radarr/password")
          environment = nas.succeed("podman exec radarr ${pkgs.python3}/bin/python3 -c 'import os; print(dict(os.environ))'")
          assert "'RADARR__AUTH__METHOD': 'Forms'" in environment
          assert "'RADARR__AUTH__REQUIRED': 'Enabled'" in environment

      with subtest("Bazarr has the sign-in settings before it starts"):
          nas.wait_for_unit("podman-bazarr.service")
          path = "/var/lib/bazarr/config/config/config.yaml"
          assert nas.succeed(f"stat -c '%u:%g %a' {path}").strip() == "1000:1000 600"
          lines = [line.strip() for line in nas.succeed(f"cat {path}").splitlines()]
          assert "type: form" in lines and f"username: {username}" in lines
          assert any(line.replace("'", "") == f"apikey: {secret('bazarr/api_key')}" for line in lines)
          method, salt, digest = next(line for line in lines if line.startswith("password:")).split()[1].split("$")
          assert method == "pbkdf2:sha256:600000"
          assert digest == hashlib.pbkdf2_hmac("sha256", secret("bazarr/password").encode(), salt.encode(), 600000).hex()

      with subtest("Bazarr does not start when the settings are not safe, and the log shows no content"):
          nas.succeed(f"mv {path} /root/bazarr.yaml")
          other = "/var/lib/torrent-stack/radarr/other.yaml"
          nas.succeed(f"install -m 0600 -o 1000 -g 1000 /dev/stdin {other} <<< 'marker: OTHER-APP-VALUE'")
          for unsafe in (
              f"echo '[]' > {path}",
              f"echo 'apikey: \"BROKEN-LINE-VALUE' > {path}",
              f"ln -s {other} {path}",
              f"mkfifo {path}",
              f"truncate -s 2M {path}",
              f"rmdir /var/lib/bazarr/config/config && ln -s {other.rsplit('/', 1)[0]} /var/lib/bazarr/config/config",
          ):
              nas.succeed(f"{unsafe}; chown -h 1000:1000 {path} || true")
              nas.fail("timeout 60 systemctl restart podman-bazarr")
              # A unit that waits forever must not pass.
              nas.succeed("systemctl is-failed --quiet app-prepare-bazarr")
              nas.fail("curl -s --max-time 5 http://127.0.0.1:6767/")
              nas.succeed("systemctl reset-failed; rm -f /var/lib/bazarr/config/config || rm " + path)
          nas.succeed(f"grep -qx 'marker: OTHER-APP-VALUE' {other}")
          nas.fail("journalctl --no-pager | grep -E 'OTHER-APP-VALUE|BROKEN-LINE-VALUE'")
          nas.succeed(f"install -d -o 1000 -g 1000 /var/lib/bazarr/config/config && mv /root/bazarr.yaml {path}")
          nas.succeed("systemctl start podman-bazarr")

      with subtest("qBittorrent settings keep other values and get new secrets"):
          path = "/var/lib/torrent-stack/qbittorrent/qBittorrent/qBittorrent.conf"
          nas.succeed("systemctl start app-prepare-qbittorrent")
          nas.succeed(f"echo 'WebUI\\LocalHostAuth=false' >> {path}")
          nas.succeed(f"echo 'Downloads\\Example=kept' >> {path}")
          nas.succeed("systemctl start app-prepare-qbittorrent")
          assert nas.succeed(f"stat -c '%u:%g %a' {path}").strip() == "1000:1000 600"
          lines = nas.succeed(f"cat {path}").splitlines()
          assert "Downloads\\Example=kept" in lines
          for wanted in (
              f"WebUI\\Username={username}",
              f"WebUI\\APIKey={secret('qbittorrent/api_key')}",
              "WebUI\\LocalHostAuth=true",
              "WebUI\\AuthSubnetWhitelistEnabled=false",
          ):
              assert lines.count(wanted) == 1, f"Expected one line for {wanted.split('=')[0]}"
          assert "WebUI\\LocalHostAuth=false" not in lines
          stored = next(line for line in lines if line.startswith("WebUI\\Password_PBKDF2=")).split("(")[1].split(")")[0]
          salt, digest = (base64.b64decode(part) for part in stored.split(":"))
          assert digest == hashlib.pbkdf2_hmac("sha512", secret("qbittorrent/password").encode(), salt, 100000)

      with subtest("BR-03: no secret is in the journal, the units, or the container settings"):
          nas.succeed("cat $(find /run/secrets/apps/ -type f) /dev/null | wc -c | grep -vx 0")
          nas.succeed("for file in $(find /run/secrets/apps/ -type f); do cat $file; echo; done > /root/patterns")
          count = int(nas.succeed("grep -c . /root/patterns"))
          assert count == 7, f"Expected 7 secrets, got {count}"
          # The search must find a value that is there.
          nas.succeed("grep -qFf /root/patterns /var/lib/torrent-stack/radarr/user.json")
          for source in (
              "journalctl --no-pager",
              "podman inspect jellyfin radarr bazarr",
              "find -L /etc/systemd/system -type f -exec cat {} +",
              "systemctl show 'app-*' 'podman-*'",
              "cat /proc/[0-9]*/cmdline",
          ):
              nas.succeed(f"({source}) > /root/output 2>/dev/null || true; test -s /root/output")
              nas.fail(f"grep -aqFf /root/patterns /root/output # {shlex.quote(source.split()[0])}")
          scripts = "systemctl show -p ExecStart --value 'app-*' 'podman-*' | grep -o '/nix/store/[^ ;]*' | sort -u"
          nas.succeed(f"test $({scripts} | wc -l) -gt 3")
          nas.fail(f"grep -aqFf /root/patterns $({scripts})")
    '';
}
