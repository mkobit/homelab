# ADR 0007: Failure alerting and notifications

Status: **Accepted** (`homelab-fk3.6`). Built in `homelab-fk3.7`. Tests with the real accounts and disks are still necessary.

## Context

This document synthesizes the Elephant-Goldfish Model (EGM) review across `egm-design`, `egm-zoom-out`, and `egm-implementation-readiness` for `homelab-fk3.5`.
It defines the host failure alerting and dead-man's-switch architecture for `BR-01`–`BR-07`, [ADR 0004](0004-backups-and-volume-isolation.md), and [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md).

The alerting design must satisfy five constraints:
- Keep zero public ingress (`BR-01`) and route outbound alerts through the host network namespace outside `vpn-netns` (`BR-02`).
- Keep zero plaintext secrets in Git, `/nix/store`, process arguments, or `journald` (`BR-03`).
- Detect storage, ZFS, `smartd`, power, and backup failures without waking spun-down HDDs (`BR-04`–`BR-07`).
- Preserve the `20W–30W` idle power target with zero container or database dependencies.
- Expose a per-service `enable` toggle as required by [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md).

## Notification transport (v1)

Use hosted `ntfy.sh` over outbound HTTPS `POST` (`curl`) as the sole push channel in v1.
Omit optional SMTP (`msmtp`) in v1 to avoid speculative option skeletons and duplicate secrets.
A scheduled `ntfy` alert acts as the dead man's switch if the host is unreachable or a backup is missing. It does not find a problem with `ntfy.sh` or its token: that is visible only in the journal. Run `homelab-notify --test` after each token change.

Store runtime secrets in `sops-nix` files under `/run/secrets/`:
- `/run/secrets/alerting-ntfy-url`: Target `ntfy.sh` topic URL (required when alerting is active).
- `/run/secrets/alerting-ntfy-token`: Optional bearer token for authenticated topics. Set `homelab.alerting.ntfy.tokenFile` to use it.

Follow [modules/backups.nix](../../modules/backups.nix) for secret handling:
- Consume secret file paths through NixOS options instead of declaring `sops.secrets.*` inside `modules/alerting.nix`.
- This keeps `vm-smoke` green when `homelab.secrets.defaultSopsFile` is `null`.
- Add NixOS `assertions` that reject `/nix/store` prefixes on every secret file option (`BR-03`).

Enforce strict transport and payload hygiene in `curl`:
- Pass the URL and optional `Authorization` header via `stdin` using `curl --config -`, never via CLI arguments (`/proc/<pid>/cmdline`).
- Enforce `--proto =https` by default; allow `=http,https` only when `homelab.alerting.allowInsecureHttp = true` in offline VM tests.
- Pass `--silent --output /dev/null --write-out '%{http_code}' --connect-timeout 5 --max-time 15` and omit `--show-error` and `-v` so secret URLs never leak into `journald`.
- Accept only one line with URL characters from the URL file, and only token characters from the token file, so a file cannot add `curl` directives. Pass all other text as cleaned arguments.
- Retry transient failures up to 3 attempts with short backoff (`2s`, `5s`). With `--persist`, repeat this at each `homelab.alerting.retryIntervalSec` (5 minutes) until the server answers, so an internet outage does not lose an alert. A restart of the host does lose it. All automatic alerts use `--persist`. While an alert waits, a second failure of the same unit does not make another alert. Each disk or pool event waits separately.
- Omit raw `journalctl` tails from external `ntfy.sh` messages because `ntfy.sh` relays through APNs and FCM.
- Send only host name, source, unit or device name, priority (`urgent`, `high`, `default`), exit result, and UTC timestamp under 4 KB.
- Inspect full logs over Tailscale SSH (`BR-01`).

## NixOS module and event sources

Implement alerting in `modules/alerting.nix` and export `nixosModules.alerting = ./modules/alerting.nix` in [flake.nix](../../flake.nix).
Set `homelab.alerting.enable = true` by default on `hosts/nas`.
Guard runtime units with `unitConfig.ConditionPathExists` on their secret files so unprovisioned hosts and `vm-smoke` never fail at boot.
At each boot and deploy, `homelab-alerting-check.service` writes a journal warning for each missing secret file.

Package one core dispatcher `homelab-notify` (`pkgs.writeShellApplication`) accepting `--source`, `--title`, `--priority`, `--tags`, `--message`, and `--test` for post-deploy verification.
It does not read `stdin`, so a pipe cannot send a log to `ntfy.sh` by mistake.

### Systemd `OnFailure=`

Define `systemd.services."homelab-alert@"` with `Type = "oneshot"` and wire `onFailure = [ "homelab-alert@%n.service" ]` onto `homelab.alerting.watchedUnits`.
Normalize unit names by stripping any `.service` suffix so NixOS does not create malformed `.service.service` units.
Assert that `"homelab-alert@"` is not in `watchedUnits` to prevent recursive alert loops.

The module adds these `watchedUnits` when their modules are active, so missing services never create phantom stub units. Units that a host adds do not replace them:
- `config.homelab.backups.enable or false` adds `"restic-backups-${config.homelab.backups.backupName}"`.
- `config.services.sanoid.enable or false` adds `"sanoid"` and `"sanoid-snapshot-check"`. `sanoid` ends with status 0 when a snapshot fails, so `sanoid-snapshot-check.service` runs `sanoid --monitor-snapshots --configdir /etc/sanoid` on an hourly timer (`Persistent = true`) and exits non-zero when a snapshot is missing or stale (`BR-04`).
- `config.services.smartd.enable` adds `"smartd"`, and `config.boot.zfs.enabled` adds `"zfs-zed"`, because they send the disk and pool alerts.
- `config.services.tailscale.enable or false` adds `"tailscale-key-expiry-check"`.
- Each enabled OCI container in `config.virtualisation.oci-containers.containers` adds `"<backend>-<name>"` (for example `"podman-navidrome"`).
- Each enabled Tailscale sidecar in `config.homelab.tailscaleSidecars` adds `"tailscale-sidecar-<name>"`, `"tailscale-sidecar-<name>-serve"`, and (when `requireKeyExpiryDisabled` is `true`) `"tailscale-sidecar-<name>-key-expiry-check"`.
- Each pool in `config.boot.zfs.extraPools` adds `"zfs-import-<pool>"`, and `"zfs-mount"`, because without them the data pool is not available after a start.
- `config.services.zfs.autoScrub.enable or false` adds `"zfs-scrub"` (catches scrub command failures; ZED handles pool and scrub health events).
- `config.homelab.vpnNetns.enable or false` adds `"netns@<namespace>"` and `"wg-netns"`.
- An active leak check adds `"vpn-ip-leak-check"`.

The VPN has three different end states:

| Event | Unit state | Alert |
| :--- | :--- | :--- |
| The VPN cannot start: no configuration file, or no handshake in the time limit | `wg-netns` is `failed` | Yes |
| The tunnel is up, but its connection stops | `wg-netns` stays `active`, and the next leak check is `failed` | Yes, in approximately 15 minutes |
| `systemctl stop`, or a stop of the namespace unit | `wg-netns` is `inactive` | No, because `OnFailure=` ignores a normal stop. The leak check does not run. The kill switch still blocks torrent traffic. |

The leak check has `PartOf=wg-netns.service` and `SuccessExitStatus=SIGTERM`, so a VPN stop during a check does not give a false alert.

Set a bounded `TimeoutStartSec` (such as `"6h"`) on the `restic` backup service so hung backup jobs fail and trigger alerting. A large first upload can need a higher value on the host.

### ZFS ZED (`services.zfs.zed`)

Provide a thin adapter `homelab-notify-zed` that reads `ZEVENT_*` environment variables, discards `stdin`, and calls `homelab-notify` in a temporary unit, because ZED does not wait for a slow program. The mail text contains device paths with serial numbers.
Configure `services.zfs.zed`:
- Set `services.zfs.zed.enableMail = false` so ZED uses the custom mailer without a local MTA.
- Set `ZED_EMAIL_ADDR = "root"`, `ZED_EMAIL_PROG = "${homelabNotifyZed}/bin/homelab-notify-zed"`, and `ZED_EMAIL_OPTS = "@ADDRESS@"`. ZED runs these options with `eval`, so do not add `@SUBJECT@`, which contains the pool name.
- Set `ZED_NOTIFY_VERBOSE = false` (notify on errors and degraded state only) and `ZED_NOTIFY_INTERVAL_SECS = 3600`.

### `smartd` (`services.smartd.notifications.mail`)

Provide a thin adapter `homelab-notify-smartd` that reads `SMARTD_DEVICE` and `SMARTD_FAILTYPE`, discards `stdin`, and calls `homelab-notify` in a temporary unit.
Set `services.smartd.notifications.mail` with `enable = true`, `recipient = "root"`, and `mailer = "${homelabNotifySmartd}/bin/homelab-notify-smartd"`.
Preserve `-n standby,q` in [hosts/nas/default.nix](../../hosts/nas/default.nix) so routine checks do not wake spun-down HDDs.

### Storm protection

Rely on native rate-limiting controls instead of a custom `/run/homelab-alerting/` cooldown state machine:
- Set `startLimitIntervalSec = 900` (NixOS accepts only seconds) and `startLimitBurst = 2` on `homelab-alert@.service` so systemd throttles repeat alerts per unit instance.
- Set `ZED_NOTIFY_INTERVAL_SECS = 3600` on ZFS ZED.
- Configure `-M diminishing` on `smartd` in [hosts/nas/default.nix](../../hosts/nas/default.nix). A value from the alerting module would replace the default `-a` on other hosts.

A check that fails at each run still sends an alert at each run. For the leak check, this is each 15 minutes.

### NUT UPS contract (deferred post-procurement)

Omit NUT options and `upsmon` wiring from v1 `modules/alerting.nix` until UPS hardware and a `power.ups` module exist ([ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md)).
When NUT is added post-procurement, follow this privilege and timing contract:
- Because `upsmon` runs as unprivileged `nutmon`, it cannot read `0400 root:root` files under `/run/secrets/`.
- Wire `NOTIFYCMD` (`+EXEC` for `ONBATT`, `LOWBATT`, `ONLINE`, `COMMBAD`, and `SHUTDOWN`) to trigger a root-owned helper unit or read secrets via a dedicated `homelab-alert` group (`0440`) with `LoadCredential=`.
- On `SHUTDOWN`, run `homelab-notify` with one fast non-blocking attempt (`--max-time 5`, zero retries).
- Connect the home router and ONT to the UPS so power-loss notifications can leave the LAN.

## Dead-man's-switch (DMS)

Replace Healthchecks.io with `ntfy` [scheduled delivery](https://docs.ntfy.sh/publish/#scheduled-delivery) (`ntfy >= 2.16.0`, maximum 3-day delay) using the same `ntfy` secret files (`/run/secrets/alerting-ntfy-url` and optional `/run/secrets/alerting-ntfy-token`).
This decision (`homelab-yvc`) removes the need for a second device, an extra third-party account, and a new Tailscale ACL rule.

After each good backup, `homelab-dms-backup.service` runs `homelab-dms-schedule` to schedule a "no good backup" alert with:
- `Delay: <delayHours>h` (default `36h`, bounded to `1`–`72` hours).
- `X-Sequence-ID: <sequenceId>` (default `backup-missing`), which replaces the previous scheduled message on the server so only the latest scheduled alert can fire.

The daily backup DMS detects host death, power loss, internet outages, and silent backup hangs without extra secrets, wakeups, or ISP-blip noise.
Defer a separate hourly host liveness DMS timer until operational data shows 36-hour outage detection is too slow.

Wire `homelab-dms-backup.service` using `systemd.services."restic-backups-${backupName}".onSuccess = [ "homelab-dms-backup.service" ]`.
Do not place the call in `backupCleanupCommand` (`ExecStopPost`), which runs on failed backups, or in `ExecStartPost`, which fails a completed backup if `ntfy.sh` is unreachable.
Gate `homelab-dms-backup.service` with `ConditionPathExists = cfg.ntfy.urlFile`.

Keep `homelab.alerting.dms.enable = false` by default until scheduled delivery replacement is verified on live `ntfy.sh` during setup.
When disabled or unconfigured, the check stays off cleanly and does not affect failure alerts from the NAS.
When disabling `homelab.backups.enable`, `homelab-dms-backup.service` is omitted.

## Boundary with ADR 0008 (observability)

`ADR 0007` owns strictly event-driven host failure push alerts and backup DMS with zero container or database dependencies.
`ADR 0008` owns metrics, dashboards, and bounded rotating log inspection and must not duplicate `OnFailure`, ZFS, SMART, UPS, or backup DMS alerts.
Any future metric-threshold alerts (such as ZFS pool capacity above 80%) belong in `ADR 0008` and may reuse `homelab-notify` or the same `ntfy.sh` channel.

## Verification contract (`tests/vm-alerting.nix`)

Export `checks.${system}.vm-alerting` in [flake.nix](../../flake.nix) using the real NAS host configuration, secret files made at runtime, `homelab.alerting.allowInsecureHttp = true`, and a local Python HTTP mock server on `127.0.0.1`.
Verify six behaviors in the offline VM suite:
1. A failing watched unit triggers `OnFailure=` and delivers an `ntfy` `POST` containing the unit name without raw journal secrets.
2. Backup unit success triggers `OnSuccess=` and schedules a delayed `ntfy` alert with `Delay` and `X-Sequence-ID`, replacing the previous scheduled message on the next good backup; backup unit failure triggers `OnFailure=` and schedules zero DMS messages.
3. `/etc/zfs/zed.d/zed.rc` sets `ZED_EMAIL_PROG` and `ZED_NOTIFY_VERBOSE=0`, and invoking `homelab-notify-zed` delivers an `ntfy` `POST`.
4. `smartd` configuration includes `-M exec` while keeping `-n standby,q`, and invoking `homelab-notify-smartd` delivers an `ntfy` `POST`.
5. `StartLimitBurst` throttles repeated rapid failures on the same watched unit.
6. Zero secret URLs or tokens appear in process arguments, generated systemd units and their scripts, or `journald`. Evaluation rejects `/nix/store` secret paths.

The suite also checks a real backup with a damaged database, a backup that is stopped, a real ZFS device fault, missing secrets at boot, disabled alerting, retries, and injected text.
[vm-torrent-vpn.nix](../../tests/vm-torrent-vpn.nix) checks the VPN alerts and a VPN stop during a leak check.

## Human approval gate (`homelab-fk3.6`)

Resolve these three decisions in `homelab-fk3.6` before implementing `homelab-fk3.7`:
1. Approve hosted `ntfy.sh` (outbound HTTPS `POST`, no SMTP in v1) as the failure push channel.
2. Approve `ntfy` scheduled-delivery daily backup DMS (`36h` default delay, bounded `<= 72h`, default off until verified on `ntfy.sh`; updated in `homelab-yvc` from Healthchecks.io) and deferring a separate host liveness DMS.
3. Confirm `ZED_NOTIFY_VERBOSE = false` and `homelab.alerting.enable = true` as defaults on `hosts/nas`.
