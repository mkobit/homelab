#!/usr/bin/env python3
"""Set the administrator and the API key of each app from secret files (ADR 0017).

prepare   Write the sign-in settings into the config file of an app that is stopped.
setup     Create the administrator through the API of an app that runs.
generate  Print new random secrets as YAML, for sops to encrypt.

The secrets come from the files `password` and `api-key` in CREDENTIALS_DIRECTORY. They must not be
in arguments, environment variables, or messages (BR-03). An error always gives a nonzero status,
and the systemd units then keep the app closed.
"""

import argparse
import base64
import hashlib
import http.client
import json
import os
import re
import secrets
import stat
import sys
import time
import urllib.parse
from pathlib import Path

ARR_API = {"radarr": "v3", "sonarr": "v3", "lidarr": "v1", "prowlarr": "v1"}
HEX_KEY = r"[0-9a-f]{32}"
API_KEY_PATTERN = {
    **dict.fromkeys(ARR_API, HEX_KEY),
    "bazarr": HEX_KEY,
    "qbittorrent": r"qbt_[A-Za-z0-9]{28}",
}
APPS = [*API_KEY_PATTERN, "jellyfin", "navidrome"]


# An app can make a very large file. The real files have some kilobytes.
MAX_CONFIG = 1_000_000


class SetupError(Exception):
    """A message that is safe for the journal."""


# --- Secrets ---


def read_secret(name, pattern):
    path = Path(os.environ["CREDENTIALS_DIRECTORY"], name)
    value = path.read_text(encoding="utf-8")
    # The strict pattern also keeps the value safe in INI, YAML, and form data.
    if not re.fullmatch(pattern, value):
        raise SetupError(f"The secret {name} does not have the correct format. Check for a newline at the end.")
    return value


def read_secrets(app):
    password = read_secret("password", r"[A-Za-z0-9_-]{24,128}")
    return password, read_secret("api-key", API_KEY_PATTERN[app]) if app in API_KEY_PATTERN else None


def generate():
    if sys.stdout.isatty():
        raise SetupError("The output contains secrets. Send it to sops, not to the terminal.")
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
    print("apps:")
    for app in APPS:
        print(f"  {app}:")
        print(f'    password: "{"".join(secrets.choice(alphabet) for _ in range(32))}"')
        if app == "qbittorrent":
            print(f'    api_key: "qbt_{"".join(secrets.choice(alphabet) for _ in range(28))}"')
        elif app in API_KEY_PATTERN:
            print(f'    api_key: "{secrets.token_hex(16)}"')


# --- Config files ---


def become(owner):
    """Change from root to the app user, because the app controls its own folder."""
    uid, gid = (int(number) for number in owner.split(":"))
    if uid == 0 or gid == 0:
        raise SetupError("The owner must not be root.")
    os.setgroups([])
    os.setresgid(gid, gid, gid)
    os.setresuid(uid, uid, uid)


class AppFile:
    """A config file in a folder that the app controls.

    The app can put links or special files there. Never follow a link, because it can point to the
    files of a different app that has the same user.
    """

    def __init__(self, directory, relative):
        *parents, self.name = Path(relative).parts
        if not parents or ".." in parents or Path(relative).is_absolute():
            raise SetupError("The file must be in a subfolder of the app folder.")
        self.folder = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
        for parent in parents:
            try:
                os.mkdir(parent, 0o750, dir_fd=self.folder)
            except FileExistsError:
                pass
            self.folder = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=self.folder)

    def read(self):
        """Return the text, or None if there is no file."""
        try:
            # O_NONBLOCK: a pipe must not stop the unit.
            descriptor = os.open(self.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=self.folder)
        except FileNotFoundError:
            return None
        with os.fdopen(descriptor, encoding="utf-8") as file:
            if not stat.S_ISREG(os.fstat(descriptor).st_mode):
                raise SetupError("The config file is not a regular file.")
            text = file.read(MAX_CONFIG + 1)
            if len(text) > MAX_CONFIG:
                raise SetupError("The config file is too large.")
            return text

    def write(self, text):
        """Replace the file in one step, readable only by the app user."""
        temporary = f".app-credentials-{secrets.token_hex(8)}"
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        descriptor = os.open(temporary, flags, 0o600, dir_fd=self.folder)
        try:
            with os.fdopen(descriptor, "w", encoding="utf-8") as file:
                file.write(text)
                file.flush()
                os.fsync(file.fileno())
            os.replace(temporary, self.name, src_dir_fd=self.folder, dst_dir_fd=self.folder)
        except BaseException:
            os.unlink(temporary, dir_fd=self.folder)
            raise


def pbkdf2(algorithm, password, salt, iterations):
    return hashlib.pbkdf2_hmac(algorithm, password.encode(), salt, iterations)


# The first configuration. Later starts keep the other settings of the app.
QBITTORRENT_FIRST = r"""[AutoRun]
enabled=false
program=

[LegalNotice]
Accepted=true

[Preferences]
Connection\UPnP=false
Downloads\SavePath=/data/downloads/
Downloads\TempPath=/data/downloads/incomplete/
WebUI\Address=*
WebUI\ServerDomains=*
"""


def set_ini_values(text, section, values):
    """Set keys in one section. Python's configparser changes the case and the escapes of Qt files."""
    kept, current, position = [], None, None
    for line in text.splitlines():
        header = re.fullmatch(r"\s*\[(.*)\]\s*", line)
        if header:
            current = header[1]
        elif current == section and line.split("=", 1)[0].strip() in values:
            continue
        kept.append(line)
        if header and current == section and position is None:
            position = len(kept)
    if position is None:
        kept += ["", f"[{section}]"]
        position = len(kept)
    kept[position:position] = [f"{key}={value}" for key, value in values.items()]
    return "\n".join(kept) + "\n"


def prepare_qbittorrent(file, username, password, api_key):
    salt = secrets.token_bytes(16)
    digest = pbkdf2("sha512", password, salt, 100_000)
    encoded = ":".join(base64.b64encode(part).decode() for part in (salt, digest))
    values = {
        r"WebUI\Username": username,
        r"WebUI\Password_PBKDF2": f'"@ByteArray({encoded})"',
        r"WebUI\APIKey": api_key,
        # No client can skip the sign-in, also not from loopback or through a forged header.
        r"WebUI\LocalHostAuth": "true",
        r"WebUI\AuthSubnetWhitelistEnabled": "false",
        r"WebUI\ReverseProxySupportEnabled": "false",
    }
    file.write(set_ini_values(file.read() or QBITTORRENT_FIRST, "Preferences", values))


def prepare_bazarr(file, username, password, api_key):
    import yaml

    try:
        config = yaml.safe_load(file.read() or "{}")
    except yaml.YAMLError:
        # The error text contains lines of the file, and the file contains keys.
        raise SetupError("The Bazarr configuration is not correct YAML.") from None
    if not isinstance(config, dict) or not isinstance(config.setdefault("auth", {}), dict):
        raise SetupError("The file is not a Bazarr configuration.")
    salt = secrets.token_hex(8)
    digest = pbkdf2("sha256", password, salt.encode(), 600_000).hex()
    config["auth"].update(
        type="form",
        username=username,
        password=f"pbkdf2:sha256:600000${salt}${digest}",
        apikey=api_key,
    )
    file.write(yaml.safe_dump(config, allow_unicode=True))


# --- API ---


class Client:
    """HTTP without redirects and without proxy settings."""

    def __init__(self, url, deadline):
        parts = urllib.parse.urlsplit(url)
        if parts.scheme != "http" or parts.hostname != "127.0.0.1" or not parts.port:
            raise SetupError("The URL must be http://127.0.0.1:<port>.")
        self.port = parts.port
        self.deadline = deadline
        # True after this run creates an administrator. Then a sign-in must work.
        self.created = False

    def request(self, method, path, *, data=None, form=None, headers=None):
        headers = dict(headers or {})
        body = None
        if data is not None:
            body, headers["Content-Type"] = json.dumps(data), "application/json"
        elif form is not None:
            body, headers["Content-Type"] = urllib.parse.urlencode(form), "application/x-www-form-urlencoded"
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        try:
            connection.request(method, path, body=body, headers=headers)
            response = connection.getresponse()
            return response.status, response.headers, response.read()
        finally:
            connection.close()

    def expect(self, wanted, method, path, **options):
        # Jellyfin can give status 503 again after its first good answers. It did not do the request then.
        for _ in range(60):
            status, _, body = self.request(method, path, **options)
            if status != 503:
                break
            time.sleep(1)
        if status != wanted:
            # Do not show the body, because it can contain a secret.
            raise SetupError(f"{method} {path} gave status {status}, not {wanted}.")
        return body

    def wait(self, path, wanted=(200,)):
        while True:
            try:
                status = self.request("GET", path)[0]
                if status in wanted:
                    return status
            except (OSError, http.client.HTTPException):
                pass
            if time.monotonic() > self.deadline:
                raise SetupError(f"{path} was not ready in time.")
            time.sleep(1)


def setup_arr(app, client, username, password, api_key):
    host_config = f"/api/{ARR_API[app]}/config/host"
    key_header = {"X-Api-Key": api_key}

    def can_sign_in():
        status, headers, _ = client.request("POST", "/login", form={"username": username, "password": password})
        return status == 302 and "loginFailed" not in headers.get("Location", "loginFailed")

    client.wait("/ping")
    client.expect(401, "GET", host_config)
    if can_sign_in():
        return "The administrator is already correct."
    config = json.loads(client.expect(200, "GET", host_config, headers=key_header))
    config.update(username=username, password=password, passwordConfirmation=password)
    client.expect(202, "PUT", f"{host_config}/{config['id']}", data=config, headers=key_header)
    if not can_sign_in():
        raise SetupError("The new administrator cannot sign in.")
    return "Set the administrator."


KEPT = "An administrator exists. The app keeps its password, also if the secret changed."


def setup_jellyfin(_app, client, username, password, _api_key):
    # Other addresses give 200 before the app is ready. This one is open only while there is no
    # administrator, so it also proves that a completed app is closed.
    if client.wait("/Startup/Configuration", wanted=(200, 401)) == 401:
        if json.loads(client.expect(200, "GET", "/System/Info/Public")).get("StartupWizardCompleted") is not True:
            raise SetupError("The first-run wizard is closed, but it is not complete.")
        if not client.created:
            return KEPT
    else:
        run_jellyfin_wizard(client, username, password)
    identity = 'MediaBrowser Client="homelab", Device="nas", DeviceId="homelab-setup", Version="1"'
    login = {"Username": username, "Pw": password}
    session = json.loads(
        client.expect(200, "POST", "/Users/AuthenticateByName", data=login, headers={"Authorization": identity})
    )
    token = f'{identity}, Token="{session["AccessToken"]}"'
    client.expect(204, "POST", "/Sessions/Logout", headers={"Authorization": token})
    return "Created the administrator."


def run_jellyfin_wizard(client, username, password):
    settings = {"UICulture": "en-US", "MetadataCountryCode": "US", "PreferredMetadataLanguage": "en"}
    client.expect(204, "POST", "/Startup/Configuration", data=settings)
    # This request makes the first user, and the next one gives it a name and a password.
    client.expect(200, "GET", "/Startup/User")
    client.expect(204, "POST", "/Startup/User", data={"Name": username, "Password": password})
    remote = {"EnableRemoteAccess": True, "EnableAutomaticPortMapping": False}
    client.expect(204, "POST", "/Startup/RemoteAccess", data=remote)
    client.created = True
    client.expect(204, "POST", "/Startup/Complete")
    client.expect(401, "GET", "/Startup/User")


def setup_navidrome(_app, client, username, password, _api_key):
    login = {"username": username, "password": password}
    client.wait("/ping")
    status, _, _ = client.request("POST", "/auth/createAdmin", data=login)
    if status == 200:
        client.created = True
    elif status != 403:
        raise SetupError(f"POST /auth/createAdmin gave status {status}.")
    if not client.created:
        return KEPT
    client.expect(200, "POST", "/auth/login", data=login)
    return "Created the administrator."


PREPARE = {"qbittorrent": prepare_qbittorrent, "bazarr": prepare_bazarr}
SETUP = {**dict.fromkeys(ARR_API, setup_arr), "jellyfin": setup_jellyfin, "navidrome": setup_navidrome}

ERRORS = (SetupError, OSError, http.client.HTTPException, ValueError, KeyError)


def describe(error):
    # The text of a parser error can contain a part of the file or of the reply.
    if isinstance(error, (ValueError, KeyError)):
        return f"Unexpected data ({type(error).__name__})."
    return str(error)


def setup_until(app, url, username, password, api_key, timeout):
    """Try again until the time is over. Each attempt can continue an incomplete setup."""
    client = Client(url, time.monotonic() + timeout)
    while True:
        try:
            return SETUP[app](app, client, username, password, api_key)
        except ERRORS as error:
            if time.monotonic() + 10 > client.deadline:
                raise
            print(f"{app}: {describe(error)} The next attempt is in 10 seconds.", file=sys.stderr, flush=True)
            time.sleep(10)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("generate")
    prepare = commands.add_parser("prepare")
    prepare.add_argument("app", choices=sorted(PREPARE))
    prepare.add_argument("--directory", type=Path, required=True, help="folder that the app controls")
    prepare.add_argument("--file", required=True, help="path of the config file in that folder")
    prepare.add_argument("--username", required=True)
    prepare.add_argument("--owner", metavar="UID:GID", help="change from root to this user after the secrets are read")
    setup = commands.add_parser("setup")
    setup.add_argument("app", choices=sorted(SETUP))
    setup.add_argument("--url", required=True)
    setup.add_argument("--username", required=True)
    setup.add_argument("--timeout", type=int, default=180, help="seconds for all attempts together")
    options = parser.parse_args()

    if options.command == "generate":
        generate()
        return
    if not re.fullmatch(r"[A-Za-z][A-Za-z0-9_-]{0,31}", options.username):
        raise SetupError("The user name must be letters, digits, hyphens, and underscores.")
    password, api_key = read_secrets(options.app)
    if options.command == "prepare":
        if options.owner:
            become(options.owner)
        PREPARE[options.app](AppFile(options.directory, options.file), options.username, password, api_key)
        print(f"{options.app}: wrote the sign-in settings.")
    else:
        message = setup_until(options.app, options.url, options.username, password, api_key, options.timeout)
        print(f"{options.app}: {message}")


if __name__ == "__main__":
    try:
        main()
    except ERRORS as error:
        sys.exit(f"ERROR: {describe(error)}")
    except Exception as error:  # A traceback can contain a secret.
        sys.exit(f"ERROR: {type(error).__name__}")
