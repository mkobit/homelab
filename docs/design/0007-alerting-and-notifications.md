# ADR 0007: Failure alerting and notifications

Status: **Proposed** (pending `homelab-fk3.6` human approval)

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
Healthchecks.io provides independent out-of-band email alerts if `ntfy.sh` or the host becomes unreachable.

Store runtime secrets in `sops-nix` files under `/run/secrets/`:
- `/run/secrets/alerting-ntfy-url`: Target `ntfy.sh` topic URL (required when alerting is active).
- `/run/secrets/alerting-ntfy-token`: Optional bearer token for authenticated topics.

Follow [modules/backups.nix](../../modules/backups.nix) for secret handling:
- Consume secret file paths through NixOS options instead of declaring `sops.secrets.*` inside `modules/alerting.nix`.
- This keeps `vm-smoke` green when `homelab.secrets.defaultSopsFile` is `null`.
- Add NixOS `assertions` that reject `/nix/store` prefixes on every secret file option (`BR-03`).

Enforce strict transport and payload hygiene in `curl`:
- Pass the URL and optional `Authorization` header via `stdin` using `curl --config -`, never via CLI arguments (`/proc/<pid>/cmdline`).
- Enforce `--proto =https` by default; allow `=http,https` only when `homelab.alerting.allowInsecureHttp = true` in offline VM tests.
- Pass `--silent --output /dev/null --write-out '%{http_code}' --connect-timeout 5 --max-time 15` and omit `--show-error` and `-v` so secret URLs never leak into `journald`.
- Retry transient failures up to 3 attempts with short backoff (`2s`, `5s`).
- Omit raw `journalctl` tails from external `ntfy.sh` messages because `ntfy.sh` relays through APNs and FCM.
- Send only host name, source, unit or device name, priority (`urgent`, `high`, `default`), exit result, and UTC timestamp under 4 KB.
- Inspect full logs over Tailscale SSH (`BR-01`).

## NixOS module and event sources

Implement alerting in `modules/alerting.nix` and export `nixosModules.alerting = ./modules/alerting.nix` in [flake.nix](../../flake.nix).
Set `homelab.alerting.enable = true` by default on `hosts/nas`.
Guard runtime units with `unitConfig.ConditionPathExists` on their secret files so unprovisioned hosts and `vm-smoke` never fail at boot.

Package one core dispatcher `homelab-notify` (`pkgs.writeShellApplication`) accepting `--source`, `--title`, `--priority`, `--tags`, `--message` (or `stdin`), and `--test` for post-deploy verification.

### Systemd `OnFailure=`

Define `systemd.services."homelab-alert@"` with `Type = "oneshot"` and wire `onFailure = [ "homelab-alert@%n.service" ]` onto `homelab.alerting.watchedUnits`.
Normalize unit names by stripping any `.service` suffix so NixOS does not create malformed `.service.service` units.
Assert that `"homelab-alert@"` is not in `watchedUnits` to prevent recursive alert loops.

Gate default `watchedUnits` on active modules so missing services never create phantom stub units:
- `config.homelab.backups.enable or false` adds `"restic-backups-${config.homelab.backups.backupName}"`.
- `config.services.sanoid.enable or false` adds `"sanoid"`.
- `config.services.tailscale.enable or false` adds `"tailscale-key-expiry-check"`.
- `config.services.zfs.autoScrub.enable or false` adds `"zfs-scrub"` (catches scrub command failures; ZED handles pool and scrub health events).

Set a bounded `TimeoutStartSec` (such as `"6h"`) on the `restic` backup service so hung backup jobs fail and trigger alerting.

### ZFS ZED (`services.zfs.zed`)

Provide a thin adapter `homelab-notify-zed` that reads `ZEVENT_*` environment variables and `stdin` and calls `homelab-notify`.
Configure `services.zfs.zed`:
- Set `services.zfs.zed.enableMail = false` so ZED uses the custom mailer without a local MTA.
- Set `ZED_EMAIL_ADDR = "root"`, `ZED_EMAIL_PROG = "${homelabNotifyZed}/bin/homelab-notify-zed"`, and `ZED_EMAIL_OPTS = "@ADDRESS@ @SUBJECT@"`.
- Set `ZED_NOTIFY_VERBOSE = false` (notify on errors and degraded state only) and `ZED_NOTIFY_INTERVAL_SECS = 3600`.

### `smartd` (`services.smartd.notifications.mail`)

Provide a thin adapter `homelab-notify-smartd` that reads `SMARTD_DEVICE`, `SMARTD_FAILTYPE`, and `SMARTD_SUBJECT` and calls `homelab-notify`.
Set `services.smartd.notifications.mail` with `enable = true`, `recipient = "root"`, and `mailer = "${homelabNotifySmartd}/bin/homelab-notify-smartd"`.
Preserve `-n standby,q` in [hosts/nas/default.nix](../../hosts/nas/default.nix) so routine checks do not wake spun-down HDDs.

### Storm protection

Rely on native rate-limiting controls instead of a custom `/run/homelab-alerting/` cooldown state machine:
- Set `StartLimitIntervalSec = "15m"` and `StartLimitBurst = 2` on `homelab-alert@.service` so systemd throttles repeat alerts per unit instance.
- Set `ZED_NOTIFY_INTERVAL_SECS = 3600` on ZFS ZED.
- Configure `-M diminishing` on `smartd`.

### NUT UPS contract (deferred post-procurement)

Omit NUT options and `upsmon` wiring from v1 `modules/alerting.nix` until UPS hardware and a `power.ups` module exist ([ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md)).
When NUT is added post-procurement, follow this privilege and timing contract:
- Because `upsmon` runs as unprivileged `nutmon`, it cannot read `0400 root:root` files under `/run/secrets/`.
- Wire `NOTIFYCMD` (`+EXEC` for `ONBATT`, `LOWBATT`, `ONLINE`, `COMMBAD`, and `SHUTDOWN`) to trigger a root-owned helper unit or read secrets via a dedicated `homelab-alert` group (`0440`) with `LoadCredential=`.
- On `SHUTDOWN`, run `homelab-notify` with one fast non-blocking attempt (`--max-time 5`, zero retries).
- Connect the home router and ONT to the UPS so power-loss notifications can leave the LAN.

## Dead-man's-switch (DMS)

Use Healthchecks.io free tier with one secret file (`/run/secrets/alerting-dms-backup-url`) for daily backup heartbeat monitoring (`24h` period plus `12h` grace = `36h` alert).
Defer a separate hourly host liveness DMS timer until operational data shows 36-hour outage detection is too slow.
The daily backup DMS already detects host death, power loss, internet outages, and silent backup hangs without extra secrets, wakeups, or ISP-blip noise.

Wire `homelab-dms-backup.service` using `systemd.services."restic-backups-${backupName}".unitConfig.OnSuccess = [ "homelab-dms-backup.service" ]`.
Do not place the ping in `backupCleanupCommand` (`ExecStopPost`), which runs on failed backups, or in `ExecStartPost`, which fails a completed backup if Healthchecks.io is unreachable.
Gate `homelab-dms-backup.service` with `ConditionPathExists = cfg.dms.backupUrlFile`.
When disabling `homelab.backups.enable`, pause the external Healthchecks.io check to avoid false alarms.

## Boundary with ADR 0008 (observability)

`ADR 0007` owns strictly event-driven host failure push alerts and backup DMS with zero container or database dependencies.
`ADR 0008` owns metrics, dashboards, and bounded rotating log inspection and must not duplicate `OnFailure`, ZFS, SMART, UPS, or backup DMS alerts.
Any future metric-threshold alerts (such as ZFS pool capacity above 80%) belong in `ADR 0008` and may reuse `homelab-notify` or the same `ntfy.sh` channel.

## Verification contract (`tests/vm-alerting.nix`)

Export `checks.${system}.vm-alerting` in [flake.nix](../../flake.nix) using ephemeral `sops` fixtures matching [tests/vm-backup-restore.nix](../../tests/vm-backup-restore.nix), `homelab.alerting.allowInsecureHttp = true`, and a local Python HTTP mock server on `127.0.0.1`.
Verify six behaviors in the offline VM suite:
1. A failing watched unit triggers `OnFailure=` and delivers an `ntfy` `POST` containing the unit name without raw journal secrets.
2. Backup unit success triggers `OnSuccess=` and delivers a DMS ping, while backup unit failure triggers `OnFailure=` and sends zero DMS pings.
3. `/etc/zfs/zed.d/zed.rc` sets `ZED_EMAIL_PROG` and `ZED_NOTIFY_VERBOSE=0`, and invoking `homelab-notify-zed` delivers an `ntfy` `POST`.
4. `smartd` configuration includes `-M exec` while keeping `-n standby,q`, and invoking `homelab-notify-smartd` delivers an `ntfy` `POST`.
5. `StartLimitBurst` throttles repeated rapid failures on the same watched unit.
6. Zero secret URLs or tokens appear in `/nix/store`, generated systemd units, or `journald`.

## Human approval gate (`homelab-fk3.6`)

Resolve these three decisions in `homelab-fk3.6` before implementing `homelab-fk3.7`:
1. Approve hosted `ntfy.sh` (outbound HTTPS `POST`, no SMTP in v1) as the failure push channel.
2. Approve Healthchecks.io daily backup DMS (`24h` period + `12h` grace) and deferring a separate host liveness DMS.
3. Confirm `ZED_NOTIFY_VERBOSE = false` and `homelab.alerting.enable = true` as defaults on `hosts/nas`.
