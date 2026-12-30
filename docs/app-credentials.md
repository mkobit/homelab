# App credentials

Each app gets its administrator and its API key from one sops file. You do not make app accounts by hand. See [ADR 0017](design/0017-single-sign-in.md) for the decision.

## Before you start

Replace the three placeholder recipients in [.sops.yaml](../.sops.yaml) with the real public keys ([ADR 0002](design/0002-secrets-and-custody.md)). This procedure uses only the public keys.

## Make the secrets

Run this command one time in the repository root. It makes random secrets for all apps and encrypts them. The plaintext goes only through the pipe, not to a file.

```bash
mkdir -p secrets
nix develop -c bash -o pipefail -c '
  python3 scripts/app-credentials/app_credentials.py generate |
    sops encrypt --filename-override secrets/apps.sops.yaml \
      --output secrets/apps.sops.yaml /dev/stdin'
```

**Warning:** The command replaces an existing file. To change one value, use `sops edit secrets/apps.sops.yaml`.

Then set these options in the NAS configuration. The path is relative to the file that contains it. This example is for a file in `hosts/nas`:

```nix
homelab.appCredentials = {
  enable = true;
  sopsFile = ../../secrets/apps.sops.yaml;
};
```

## Read a password

The user name is `homelab-admin` in each app. This command needs one of the private age keys. Copy the password to the password manager.

```bash
sops decrypt --extract '["apps"]["radarr"]["password"]' secrets/apps.sops.yaml
```

## Change a password or a key

A password must have 24 to 128 letters, digits, hyphens, or underscores. A key must keep its format.

| App | Procedure |
| :--- | :--- |
| Radarr, Sonarr, Lidarr, Prowlarr, qBittorrent, Bazarr | Change the value with `sops edit`, and then deploy. The app restarts and uses the new value. |
| Jellyfin, Navidrome | Change the password in the app. Then change it in sops, so that a new instance gets the same password. |

Do not change the password of the first six apps in the app itself. The next start sets the value from sops again.

## If an app does not open

The app stays closed while its setup fails. After 3 minutes of attempts, the NAS sends an alert. Read the reason, correct it, and then run the setup again:

```bash
journalctl -u app-setup-radarr
systemctl restart app-setup-radarr
```

Do not restart the app itself during a long database update, because that stops the update.

If the log of Jellyfin or Navidrome shows that the new administrator cannot sign in, delete the new app state before you run the setup again. The next setup accepts an administrator that exists, and it does not test the password.

## Before a large app update

A database update can be longer than the 3 minutes for the setup. Then the deploy fails, and the NAS goes back to the previous system during the update. Set a longer time before such an update, for example 25 minutes:

```nix
homelab.appCredentials.setupTimeoutSec = 1500;
```

Then deploy with `scripts/deploy.sh --rollback-after 3600`. The deploy can use half of that time.

For qBittorrent and Bazarr, read `journalctl -u app-prepare-<app>`, and then start the app with `systemctl restart podman-<app>`.

If you restart an app while its setup runs, you can get one false alert.
