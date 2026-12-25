# ADR 0008: Observability, metrics, rotating logs, and admin dashboard

Status: **Accepted** (`homelab-noj.2`). Build it after the NAS runs.

## Context

This document synthesizes the Elephant-Goldfish Model (EGM) review across `egm-design`, `egm-zoom-out`, and `egm-implementation-readiness` for `homelab-noj.1`.
It defines the observability, metrics, bounded rotating logs, and admin dashboard architecture for `BR-01`–`BR-07`, [ADR 0004](0004-backups-and-volume-isolation.md), [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md), and [ADR 0007](0007-alerting-and-notifications.md).

The observability design must satisfy five constraints:
- Enforce `BR-01` and `BR-02` with zero public ingress, `127.0.0.1`-only bindings, `tag:admin-apps` (`autogroup:admin`) Tailscale access, and zero `vpn-netns` coupling.
- Enforce `BR-03` with zero plaintext secrets in Git, `/nix/store`, or `journald`, using `/run/secrets/*` options and `LoadCredential=` so `vm-smoke` stays green when `defaultSopsFile = null`.
- Enforce `BR-04`–`BR-06` by keeping all observability state on the NVMe tier (never on ZFS HDD pool `tank`), bounding local retention, excluding state from offsite backups, and avoiding HDD spin-ups.
- Preserve the `20W–30W` idle power target and `<25 dB` acoustics with a `<1.1 GB` cgroup memory cap and `60s` scrape intervals.
- Follow [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md) and [ADR 0007](0007-alerting-and-notifications.md) by exposing a per-service `enable` toggle, provisioning dashboards declaratively, and never duplicating `ADR 0007` failure push alerts.

## Architecture comparison and v1 selection

| Stack option | Status in v1 | Idle footprint | Rationale |
| :--- | :--- | :--- | :--- |
| VictoriaMetrics + `node_exporter` + Grafana + bounded `journald` | **Selected** | ~220–435 MB RSS | Single TSDB binary with low NVMe write amplification, full PromQL and declarative Grafana support, and native NixOS services. |
| Prometheus + Grafana | Fallback option | ~350–700 MB RSS | Mature NixOS module with explicit `--storage.tsdb.retention.size`, but higher RAM usage and WAL compaction writes than VictoriaMetrics. |
| Loki / Promtail / Alloy / VictoriaLogs / Dozzle | Rejected / deferred | +150–500 MB RSS | Duplicates `journald`, increases NVMe writes, and exposes logs outside Tailscale SSH `12h` re-auth; Dozzle also requires `podman.sock`. |
| Netdata / Beszel / Cockpit | Rejected | Varies | Netdata `1s` polling harms CPU C-states; Beszel lacks declarative dashboards and ZFS depth; Cockpit adds an interactive host-mutation HTTP surface. |

Defer `services.victorialogs` to v2 only if browser log search becomes a proven operational need.
Any future web log viewer must use an explicit unit allowlist that excludes `sops-nix`, auth, and kernel logs.

## Metrics store and collectors

### TSDB (`services.victoriametrics`)

Use `services.victoriametrics` as the single v1 time-series store on the NVMe tier (`/var/lib/victoriametrics`):
- Bind strictly to `127.0.0.1:8428` (`listenAddress = "${cfg.metrics.listenAddress}:${toString cfg.metrics.port}"`).
- Set `retentionPeriod = "30d"` and `extraOptions = [ "-storage.minFreeDiskSpaceBytes=2GB" ]`.
- Set `prometheusConfig.global.scrape_interval = "60s"` (configurable down to `"30s"`).
- Apply systemd hardening: `MemoryMax = "512M"`, `IPAddressDeny = "any"`, and `IPAddressAllow = [ "127.0.0.1/32" "::1/128" ]`.

### Host exporter (`services.prometheus.exporters.node`)

Enable `services.prometheus.exporters.node` as an unprivileged service without `CAP_DAC_READ_SEARCH`:
- Explicitly set `listenAddress = "127.0.0.1"` and `port = 9100` because NixOS defaults `listenAddress` to `0.0.0.0`, which violates `BR-01`.
- Enable `enabledCollectors = [ "systemd" "hwmon" "zfs" "textfile" ]`.
- Pass `--collector.textfile.directory=/var/lib/prometheus-node-exporter-textfiles` and create the directory with `systemd.tmpfiles.rules`.

### Atomic `textfile` collectors

Reject `cAdvisor`, `prometheus-podman-exporter`, `smartctl_exporter`, and `restic_exporter` in v1.
Instead, write lightweight `.prom` files atomically (`mktemp`, `chmod 0644`, `mv -f`) into the `textfile` directory:
- **Podman containers**: Run a `60s` oneshot timer `homelab-metrics-podman` (gated on `config.virtualisation.podman.enable or false`) using `podman ps --all --format json` (and `podman stats --no-stream --format json` only when containers are running) without exposing `/run/podman/podman.sock` over HTTP.
- **Error and anomaly counts**: Run a `5m` timer `homelab-metrics-journald` counting `journalctl -p err..emerg` entries per unit (counts only, zero raw log lines or secrets).
- **ZFS pool health and capacity**: Run a `5m` timer running `zpool list -Hp` (`TimeoutStartSec=30s`, gated on active ZFS pools) to capture pool health and capacity without waking spun-down HDDs, complementing `node_exporter`'s ARC-only `zfs` collector.
- **Backup freshness**: Wire a root helper onto `restic-backups-${backupName}` (`OnSuccess=` and `OnFailure=`, gated on `config.homelab.backups.enable or false`) to emit `homelab_backup_last_run_timestamp_seconds` and `homelab_backup_last_success` with zero B2 credentials or API calls (`BR-06`).

### Deferred post-procurement collectors

Omit empty option skeletons for deferred hardware collectors until procurement ([ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md)):
- **NUT UPS exporter (`nut_exporter`)**: Defer until UPS hardware and `power.ups` exist.
- **Active SMART polling**: Defer until bare-metal drives exist, then use a `30m`–`1h` `smartctl -n standby,q -j` textfile timer with dynamic drive discovery that preserves last-known metrics on standby (`smartd` + [ADR 0007](0007-alerting-and-notifications.md) already alert on disk failures).
- **RAPL `PkgWatt` timer**: Defer post-procurement because `/sys/class/powercap/*` is `0400 root:root` (CVE-2020-8694); emit via a root textfile timer rather than elevating `node_exporter`.

## Bounded rotating logs (`services.journald`)

Use persistent `systemd-journald` on the NVMe tier as the single v1 rotating log store for host, ZFS, `smartd`, `nftables`, and Podman container logs.
Set `services.journald.storage = "persistent"` and configure `services.journald.extraConfig` (without a `[Journal]` header):
- `Compress=yes`
- `SystemMaxUse=1G`
- `SystemMaxFileSize=64M`
- `SystemKeepFree=4G`
- `MaxRetentionSec=30day`
- `MaxFileSec=1day`
- `RuntimeMaxUse=128M`
- `SyncIntervalSec=5m`
- `RateLimitIntervalSec=30s`
- `RateLimitBurst=1000`

Inspect full logs over Tailscale SSH (`journalctl`), which enforces 12-hour interactive re-authentication in [config/tailscale/policy.hujson](../../config/tailscale/policy.hujson).

## Admin dashboard and Tailscale access (`services.grafana`)

Run `services.grafana` bound strictly to `127.0.0.1:3000` with local SQLite state on the NVMe tier (`/var/lib/grafana`, zero PostgreSQL).
Expose only Grafana (never VictoriaMetrics or `node_exporter`) via [modules/tailscale-sidecar.nix](../../modules/tailscale-sidecar.nix) (`homelab.tailscaleSidecars.observability`):
- Set `hostname = "observability"`, `upstreamHost = "127.0.0.1"`, `upstreamPort = 3000`, and `tags = [ "tag:admin-apps" ]`.
- Restrict `tag:admin-apps` strictly to `autogroup:admin` in [config/tailscale/policy.hujson](../../config/tailscale/policy.hujson).

### Authentication and secret custody (`BR-03`)

Default to local admin authentication using SOPS-managed `/run/secrets/grafana-admin-password` and `/run/secrets/grafana-secret-key`.
Do not grant `Admin` via `auth.proxy` (`Tailscale-User-Login`) because any local process with loopback access could spoof proxy headers and pivot to SSRF against `127.0.0.1` services.
If passwordless Tailscale SSO is ever enabled later, lock proxy users strictly to the `Viewer` role.

Follow [modules/backups.nix](../../modules/backups.nix) for secret handling:
- Consume `adminPasswordFile` and `secretKeyFile` as NixOS options instead of declaring `sops.secrets.*` inside `modules/observability.nix`.
- Pass both files into `grafana.service` using systemd `LoadCredential=` (`"secret_key:${cfg.grafana.secretKeyFile}"` and `"admin_password:${cfg.grafana.adminPasswordFile}"`) and reference `$__file{/run/credentials/grafana.service/...}` so `/run/secrets/*` remains `0400 root:root`.
- Guard `grafana.service` with `unitConfig.ConditionPathExists = [ cfg.grafana.secretKeyFile cfg.grafana.adminPasswordFile ]` so `vm-smoke` and unprovisioned hosts boot cleanly when `homelab.secrets.defaultSopsFile = null`.
- Note that `security.admin_password` only seeds the initial SQLite database; rotating the password later uses `grafana-cli admin reset-admin-password` or recreating the declarative SQLite database.

### Hardening and declarative provisioning

Configure Grafana for offline operation, browser safety, and declarative provisioning:
- Set `server.root_url` via a non-secret `homelab.observability.grafana.rootUrl` option.
- Disable anonymous access, user sign-up, org creation, Grafana Live (`live.max_connections = 0`), unified alerting (`unified_alerting.enabled = false`), analytics, update checks, news feed, and Gravatar.
- Set `security.cookie_secure = true`, `security.cookie_samesite = "strict"`, `security.allow_embedding = false`, and `security.content_security_policy = true`.
- Apply systemd hardening to `grafana.service`: `MemoryMax = "512M"`, `IPAddressDeny = "any"`, and `IPAddressAllow = [ "127.0.0.1/32" "::1/128" ]`.
- Enable `services.grafana.provision.enable = true` with one read-only Prometheus-compatible datasource pointing to `http://127.0.0.1:8428` (`editable = false`, `isDefault = true`).
- Load declarative JSON dashboards from `dashboards/` (`disableDeletion = true`), starting with `dashboards/homelab-overview.json`.

## NixOS module wiring, option schema, and assertions

Implement observability in `modules/observability.nix` and export `nixosModules.observability = ./modules/observability.nix` in [flake.nix](../../flake.nix).
Import both [modules/tailscale-sidecar.nix](../../modules/tailscale-sidecar.nix) and `modules/observability.nix` in [hosts/nas/default.nix](../../hosts/nas/default.nix), and remove the duplicate sidecar import from `nas-vm` in [flake.nix](../../flake.nix).
Set `homelab.observability.enable = lib.mkDefault true;` in [hosts/nas/default.nix](../../hosts/nas/default.nix).

Expose `options.homelab.observability.*`:
- `enable`: `lib.mkEnableOption` per [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md).
- `journald`: `systemMaxUse`, `systemMaxFileSize`, `systemKeepFree`, `maxRetentionSec`, `runtimeMaxUse`.
- `metrics`: `listenAddress`, `port`, `retentionPeriod`, `minFreeDiskSpaceBytes`, `scrapeInterval`, `nodeExporter` (`enable`, `listenAddress`, `port`, `textfileDirectory`), `podmanCollector` (`enable`, `interval`), `journaldCollector` (`enable`, `interval`), `zfsCollector` (`enable`, `interval`), `backupCollector` (`enable`).
- `grafana`: `enable`, `listenAddress`, `port`, `domain`, `rootUrl`, `adminUser`, `adminPasswordFile`, `secretKeyFile`, `dashboardsDir`.
- `tailscaleSidecar`: `enable`, `hostname`, `tags`, `authKeyFile`.

Encode these NixOS `assertions` in `modules/observability.nix` and [modules/backups.nix](../../modules/backups.nix):
- **`BR-01` (Loopback and firewall)**: Assert that `metrics.listenAddress`, `metrics.nodeExporter.listenAddress`, and `grafana.listenAddress` equal `"127.0.0.1"`, none of their ports appear in `networking.firewall.allowedTCPPorts`, and Grafana anonymous auth remains `false`.
- **`BR-03` (Secret paths)**: Assert that neither `grafana.secretKeyFile` nor `grafana.adminPasswordFile` starts with `"/nix/store"`.
- **`BR-05` (Offsite backup exclusion)**: Extend `forbiddenRoots` in [modules/backups.nix](../../modules/backups.nix) (matching both exact path and `${root}/` prefix) and default `exclude` patterns with `/var/log`, `/var/lib/victoriametrics`, `/var/lib/prometheus2`, and `/var/lib/grafana`; cross-assert against `homelab.backups.paths`; create `.nobackup` sentinel files in observability and log state directories via `systemd.tmpfiles.rules`.

## Boundary with ADR 0007 (alerting)

[ADR 0007](0007-alerting-and-notifications.md) owns event-driven host failure push alerts (`OnFailure=`, ZFS ZED, `smartd`, UPS, and backup DMS).
`ADR 0008` disables Grafana unified alerting and omits Alertmanager in v1 so push notifications are never duplicated.
Any future metric-threshold alerts (such as ZFS pool capacity above 80%) must reuse `homelab-notify` or `ntfy.sh` without adding a second notification stack.

## Verification contract (`tests/vm-observability.nix`)

Export `checks.${system}.vm-observability` in [flake.nix](../../flake.nix) using two VM nodes (`nas` enabled with ephemeral `sops` fixtures matching [tests/vm-backup-restore.nix](../../tests/vm-backup-restore.nix) at `0400 root:root`, and `nas_disabled` with `homelab.observability.enable = false`).
Verify seven behaviors in the offline VM suite:
1. `/etc/systemd/journald.conf` enforces all retention and size caps, and `systemd-journald.service` is active.
2. `prometheus-node-exporter.service`, `victoriametrics.service`, and `textfile` timers run cleanly, and `http://127.0.0.1:8428/api/v1/query?query=up` reports `up == 1` for `node` plus `textfile` metrics.
3. Grafana passes `http://127.0.0.1:3000/api/health` under `IPAddressDeny=any`, rejects unauthenticated `/api/datasources` with HTTP `401`, and returns the provisioned datasource and `homelab` dashboard when authenticated with the ephemeral SOPS password.
4. `ss -tlnp` confirms ports `3000`, `8428`, and `9100` bind strictly to `127.0.0.1`, and `nft list ruleset` does not open them (`BR-01`).
5. `tailscale-sidecar-observability.service`, `tailscale-sidecar-observability-serve.service`, and `tailscale-sidecar-observability-key-expiry-check.timer` are active and enabled (matching [tests/vm-jellyfin.nix](../../tests/vm-jellyfin.nix)).
6. `.nobackup` sentinel files exist in observability and log state directories (`BR-05`), and zero ephemeral secret values appear in `/nix/store`, `/etc/grafana.ini`, `systemctl cat grafana.service`, or `journald` (`BR-03`).
7. On `nas_disabled`, zero observability or observability-sidecar units exist, and `checks.x86_64-linux.vm-smoke` stays green when `homelab.secrets.defaultSopsFile = null`.

## Human approval gate (`homelab-noj.2`)

Resolve these three decisions in `homelab-noj.2` before implementing `homelab-noj.3`:
1. Approve VictoriaMetrics (`30d` retention, `60s` scrape interval, `2GB` min free space) over Prometheus, and bounded `systemd-journald` (`1G` max, `30day` retention) with no separate log DB in v1.
2. Approve Grafana admin access via `homelab.tailscaleSidecars.observability` (`tag:admin-apps`, `autogroup:admin` only) with local SOPS credentials via `LoadCredential=` (no `auth.proxy` Admin, no anonymous access).
3. Confirm `homelab.observability.enable = true` as the default on `hosts/nas` (guarded by `ConditionPathExists`) and confirm deferring NUT UPS, active SMART, and RAPL `PkgWatt` polling until post-procurement.
