# App credentials scripts

## Overview

Set the administrator and the API key of each app from sops, with no manual account setup ([ADR 0017](../../docs/design/0017-single-sign-in.md)). To make the secrets, see [App credentials](../../docs/app-credentials.md).

## Interface

- `app_credentials.py prepare APP --directory DIR --file PATH --username NAME` writes the sign-in settings of qBittorrent or Bazarr. [scripts/app-credentials/app_credentials.py:prepare_qbittorrent] [scripts/app-credentials/app_credentials.py:prepare_bazarr]
- `app_credentials.py setup APP --url URL --username NAME` creates the administrator through the API of the other apps. [scripts/app-credentials/app_credentials.py:setup_arr] [scripts/app-credentials/app_credentials.py:setup_jellyfin] [scripts/app-credentials/app_credentials.py:setup_navidrome]
- `app_credentials.py generate` prints random secrets for all apps as YAML. It refuses to print to a terminal. [scripts/app-credentials/app_credentials.py:generate]
- `prepare` and `setup` read the files `password` and `api-key` in `CREDENTIALS_DIRECTORY`. [scripts/app-credentials/app_credentials.py:read_secret]
- `test-images.sh APP` tests one app with its pinned image in Docker, with the same limits as on the NAS. [scripts/app-credentials/test-images.sh:start]

## Invariants

- A secret is never in an argument, an environment variable, or a message. [scripts/app-credentials/app_credentials.py:SetupError]
- `setup` connects only to `127.0.0.1`. [scripts/app-credentials/app_credentials.py:Client]
- Each error gives a nonzero status, so the systemd units keep the app closed. [modules/app-credentials.nix:bindsTo]
- Jellyfin and Navidrome keep their first password. The other apps get a changed password at the next start. [scripts/app-credentials/app_credentials.py:KEPT]

## Side effects

- `prepare` replaces the config file and keeps the settings that it does not know. It follows no link in the app folder. [scripts/app-credentials/app_credentials.py:AppFile]
- `test-images.sh` starts one container with a port on `127.0.0.1`, and then removes it. [scripts/app-credentials/test-images.sh:cleanup]

## Verification

- Run: `nix develop -c bash scripts/app-credentials/test-images.sh radarr`
- CI runs this test for each app. [.github/workflows/app-credentials-tests.yml:matrix]
- `checks.x86_64-linux.vm-app-credentials` tests the systemd units. [tests/vm-app-credentials.nix:testScript]
