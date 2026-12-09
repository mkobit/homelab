# ADR 0009: Immich multi-user photos, migration, backup, and ML architecture

Status: **Proposed** (pending `homelab-4te.1` human approval)

## Context

This document synthesizes the Elephant-Goldfish Model (EGM) review across `egm-design`, `egm-zoom-out`, and `egm-implementation-readiness` for `homelab-rw8.1`.
It defines the Immich deployment, two-user household sharing, Google Photos Takeout migration, atomic database backup, and off-node ML architecture for `BR-01`–`BR-07`, [ADR 0004](0004-backups-and-volume-isolation.md), [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md), [ADR 0007](0007-alerting-and-notifications.md), and [ADR 0008](0008-observability-and-logging.md).

The Immich design must satisfy five constraints:
- Enforce `BR-01` with zero public ingress, loopback-only host bindings (`127.0.0.1`), and strict Tailscale ACL isolation (`tag:photos`).
- Enforce `BR-03` with zero plaintext secrets in Git, `/nix/store`, or `journald`, using `/run/secrets/*` options and `ConditionPathExists` so `vm-smoke` stays green when `defaultSopsFile = null`.
- Enforce `BR-04`–`BR-06` by keeping high-churn database, cache, and ML state on NVMe, keeping irreplaceable photo originals on ZFS `tank/photos`, excluding regenerable caches from offsite backups, and ensuring atomic `pg_dump -Fc` + ZFS snapshot consistency.
- Preserve the `20W–30W` idle power target, `<25 dBA` acoustics, and AMD Vega VA-API rules (no AV1 hardware decode).
- Follow [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md)–[ADR 0008](0008-observability-and-logging.md) by exposing a per-service `enable` toggle and avoiding duplicate alerting or observability stacks.

## Runtime topology and container isolation

Run Immich as rootful Podman OCI containers on an isolated bridge network (`podman-immich`), never `--network=host` and never `--privileged`:
- `immich-server`: Pinned `ghcr.io/immich-app/immich-server:<pinned-tag>@sha256:<digest>` bound strictly to `127.0.0.1:2283:2283`.
- `immich-postgres`: Pinned VectorChord PostgreSQL image (`ghcr.io/immich-app/postgres:<pinned-tag>@sha256:<digest>`) with zero host port bindings.
- `immich-valkey`: Pinned Valkey OCI image (`ghcr.io/valkey-io/valkey:<pinned-tag>@sha256:<digest>`) with zero host port bindings.
- `immich-machine-learning`: Optional container (`machineLearning.enable`, default `false` on the NAS in v1 to protect the `20W–30W` idle budget and `<25 dBA` acoustic limit).

Declare every container image option via `lib.setAttrByPath [ "image" ]` and include `@sha256:<64-hex>` digests so [check-policy-invariants.sh](../../scripts/ci/check-policy-invariants.sh) `TAG-PIN` passes for VectorChord PostgreSQL and Valkey.
Drop all capabilities (`--cap-drop=ALL`) and add only minimal required capabilities.

### Hardware video transcoding (AMD Vega VA-API)

Reuse the VA-API option and assertion pattern from [modules/jellyfin.nix](../../modules/jellyfin.nix):
- Expose `vaapi.enable` (`lib.mkEnableOption`), `vaapi.renderDevice` (`"/dev/dri/renderD128"`), and `vaapi.enableAv1Decode` (`false`).
- Assert `!cfg.vaapi.enable || !cfg.vaapi.enableAv1Decode` because AMD Vega iGPUs lack AV1 hardware decode.
- Assert `!cfg.vaapi.enable || lib.hasPrefix "/dev/dri/" cfg.vaapi.renderDevice`.
- Set `LIBVA_DRIVER_NAME = "radeonsi"` and pass `--device=${cfg.vaapi.renderDevice}:${cfg.vaapi.renderDevice}` when `vaapi.enable` is `true`.

### Tailscale sidecar and ACL isolation

Reuse [modules/tailscale-sidecar.nix](../../modules/tailscale-sidecar.nix) (`homelab.tailscaleSidecars.immich`, `upstreamHost = "127.0.0.1"`, `upstreamPort = cfg.port`, `hostname = "photos"`, `tags = [ "tag:photos" ]`).
[config/tailscale/policy.hujson](../../config/tailscale/policy.hujson) already defines `tag:photos`, grants `tcp:443` to `autogroup:admin` and `group:family`, and tests denial for `tag:travel-tv` and `autogroup:shared`.
Disable Immich public share links for external internet access (`BR-01`); all household and family sharing stays inside the tailnet.

## Two-user household sharing model

Create one dedicated administrator account for system management plus two separate standard user accounts for the two household members.
Keep each user's library private by default and enable Immich Partner Sharing (timeline visibility) or Shared Albums where mutual curation is desired.
Require native Immich authentication with strong passwords stored in the household password manager.
Do not enable Tailscale proxy-header auto-login (`Tailscale-User-Login`) because any local process with loopback access could spoof proxy headers (the same risk documented in [ADR 0008](0008-observability-and-logging.md)).
Defer OIDC/SSO (`Authentik` or `Authelia`) to v2 unless multi-app identity federation becomes necessary.

## Google Photos Takeout migration workflow

Omit custom NixOS migration services or Takeout parser scripts from this repository to avoid throwaway code and schema drift.
Perform one-time and incremental Google Photos Takeout imports from a trusted workstation over Tailscale HTTPS (`https://photos.<tailnet>.ts.net`) using the upstream `immich-go` CLI:
1. Generate a scoped temporary Immich API key for the target user account (never committed to Git per `BR-03`), and revoke it immediately after import.
2. Run `immich-go` in dry-run mode first to verify Takeout `.json` sidecar timestamps, GPS coordinates, Live Photo pairs, and album mappings.
3. Pause the `restic` backup timer during multi-hundred-gigabyte bulk imports so scheduled runs do not upload partial ingest state.
4. Resume `restic` backups after import completes and verify that regenerable caches remain excluded (`BR-05`).

## Off-node LAN/API ML image labeling, tagging, and album curation

Disable local CPU `immich-machine-learning` on the NAS by default (`machineLearning.enable = false`) to prevent sustained CPU/RAM spikes and fan noise during imports.
Support two off-node ML and curation paths:
- **Remote `immich-machine-learning` worker**: Expose `machineLearning.remoteUrl` (default `null`) so `immich-server` can point to an on-demand GPU workstation running `immich-machine-learning` over Tailscale.
  When the workstation is offline, Immich uploads, timeline browsing, and backups continue normally, and smart search/CLIP jobs wait for manual or next-online re-run.
  Do not open unauthenticated plain-HTTP LAN egress from `podman-immich`; route remote ML over Tailscale or an explicit `modules/firewall.nix` `{ ip, proto, port }` allowlist (`ADR 0012` Option A) with TLS or shared secret.
- **Least-privilege API tagging and album curation**: Any external AI labeling or album curation script runs off-node on a trusted workstation against the Tailscale HTTPS endpoint.
  Issue a dedicated, SOPS-managed or workstation-held API key scoped strictly to asset read, tag write, and album write permissions (never `asset.delete` or admin user endpoints).
  Validate all generated tag and album names against an explicit schema before writing to guard against OCR or EXIF prompt injection.
  Keep v1 AI vision labeling strictly on local LAN/Tailscale models (never send private family photos to external cloud vision APIs without an explicit human opt-in gate).

## Storage tiering, `BR-03` secrets, and atomic backup contract (`BR-04`–`BR-07`)

### NVMe vs ZFS HDD tiering

Separate high-churn state from irreplaceable originals so routine database heartbeats and mobile timeline browsing never wake spun-down HDDs:
- **NVMe tier (`/var/lib/immich`)**: Store `postgres/` (`/var/lib/immich/postgres`), `valkey/` (`/var/lib/immich/valkey`), `ml-cache/` (`/var/lib/immich/ml-cache`), `thumbs/`, and `encoded-video/`.
- **ZFS HDD pool (`tank/photos`)**: Store irreplaceable `upload/`, `library/`, and `profile/` directories under `${uploadLocation}` (defaulting to `${dataPoolMountpoint}/photos` or `/${dataPoolName}/photos`, matching [modules/backups.nix](../../modules/backups.nix)).
  [modules/storage-zfs.nix](../../modules/storage-zfs.nix) already snapshots `tank/photos` with the `irreplaceable` `sanoid` template.

### Atomic `pg_dump -Fc` and ZFS snapshot ordering

[modules/backups.nix](../../modules/backups.nix) and [scripts/backup/restic-prepare.sh](../../scripts/backup/restic-prepare.sh) currently have four gaps that `homelab-4te.2` must fix:
1. `restic-prepare.sh` restarts `APP_SERVICE` in its `EXIT` trap before `modules/backups.nix` takes `zfs snapshot`, allowing writes between `pg_dump` and the ZFS snapshot.
   Move the `podman-immich-server` stop/start `EXIT` trap to wrap both `pg_dump -Fc` and `zfs snapshot` before restarting `podman-immich-server` and starting the WAN `restic` upload.
2. `restic-prepare.sh` invokes host `pkgs.postgresql` `pg_dump` directly, which cannot reach an isolated `immich-postgres` container without exposing port `5432` and risks a PostgreSQL major-version mismatch.
   Add `homelab.backups.prepare.dbContainer` (`nullOr str`, default `null`) and `dbUser` (`str`, default `"immich"`) to [modules/backups.nix](../../modules/backups.nix).
   When `dbContainer != null`, execute `podman exec "$DB_CONTAINER" pg_dump -Fc -U "$DB_USER" "$DB_NAME"` and `podman exec -i "$DB_CONTAINER" pg_restore --list` so client and server versions always match while keeping host `pg_dump` intact for [tests/vm-backup-restore.nix](../../tests/vm-backup-restore.nix).
3. Point `homelab.backups.paths` at the read-only ZFS snapshot staging path (`/run/restic-view/photos`) when `zfsDatasets` includes `tank/photos`, instead of reading live `/tank/photos`.
4. Gate `homelab.backups.prepare.enable` on `config.homelab.immich.enable or false` (or an explicit Postgres target) so `systemctl stop` never fails when Immich is disabled.

Disable Immich's built-in internal database dump cron (`DB_BACKUP` disabled) so dumps do not duplicate into `tank/photos`.

### Offsite `restic` exclusions (`BR-05`, `BR-06`)

Ownership of `homelab.backups.paths` and `exclude` stays in [modules/backups.nix](../../modules/backups.nix) (never override list defaults from `modules/immich.nix`).
Add live Immich database and cache paths (`/var/lib/immich/postgres`, `/var/lib/immich/valkey`, `/var/lib/immich/ml-cache`, `/var/lib/immich/thumbs`, `/var/lib/immich/encoded-video`, and `**/upload/backups`) to `forbiddenRoots` and `exclude` in [modules/backups.nix](../../modules/backups.nix).
Create `.nobackup` sentinel files via `systemd.tmpfiles.rules` in `thumbs/`, `encoded-video/`, `postgres/`, `valkey/`, `ml-cache/`, and `upload/backups/` (never in `${uploadLocation}` root).

### Secret custody (`BR-03`)

Follow [modules/backups.nix](../../modules/backups.nix) and [ADR 0012](0012-home-assistant.md):
- Consume `environmentFiles` (for example `/run/secrets/immich-env` holding `DB_PASSWORD` and `POSTGRES_PASSWORD`) and `tailscaleSidecar.authKeyFile` as NixOS options rather than declaring `sops.secrets.*` inside `modules/immich.nix`.
- Assert zero `/nix/store` prefixes on `environmentFiles` and `tailscaleSidecar.authKeyFile`.
- Guard `podman-immich-server.service` and `podman-immich-postgres.service` with `unitConfig.ConditionPathExists = cfg.environmentFiles;` when `cfg.environmentFiles != [ ]` so `vm-smoke` stays green when `homelab.secrets.defaultSopsFile = null`.

## Integration with ADR 0006, ADR 0007, and ADR 0008

- **Per-service toggle (`ADR 0006`)**: Expose `homelab.immich.enable` (default `false` until human enablement in `homelab-4te.1`), gating all Immich containers, the `podman-immich` network, Tailscale sidecar, backup prepare hook, and alerting watched units.
- **Alerting (`ADR 0007`)**: Gate `"podman-immich-server"`, `"podman-immich-postgres"`, `"podman-immich-valkey"`, optional `"podman-immich-machine-learning"`, and `"tailscale-sidecar-immich-key-expiry-check"` into `homelab.alerting.watchedUnits` when `config.homelab.immich.enable or false`.
- **Observability (`ADR 0008`)**: Rely on `homelab-metrics-podman` (`60s` textfile) and bounded `systemd-journald`.
  Do not enable or scrape Immich's internal Prometheus exporter into the `512M`-capped VictoriaMetrics instance in v1.

## NixOS module contract (`modules/immich.nix`) and offline verification (`tests/vm-immich.nix`)

Implement Immich in `modules/immich.nix` and export `nixosModules.immich = ./modules/immich.nix;` in [flake.nix](../../flake.nix).
Import [modules/tailscale-sidecar.nix](../../modules/tailscale-sidecar.nix) in [hosts/nas/default.nix](../../hosts/nas/default.nix) and deduplicate it from `nas-vm` in [flake.nix](../../flake.nix).

- **Option schema (`options.homelab.immich.*`)**: `enable` (`lib.mkEnableOption`), `listenAddress` (`"127.0.0.1"`), `port` (`2283`), `timezone` (`"UTC"`), `uploadLocation` (defaulting to `${dataPoolMountpoint}/photos` or `/${dataPoolName}/photos`), `stateDir` (`"/var/lib/immich"`), `environmentFiles` (`[ ]`), `server` (`image` via `lib.setAttrByPath`), `postgres` (`image` via `lib.setAttrByPath`, `dbName = "immich"`, `dbUser = "immich"`), `valkey` (`image` via `lib.setAttrByPath`), `machineLearning` (`enable` default `false`, `remoteUrl` default `null`, `image` via `lib.setAttrByPath`), `vaapi` (`enable`, `renderDevice`, `enableAv1Decode`), and `tailscaleSidecar` (`enable`, `hostname = "photos"`, `tags = [ "tag:photos" ]`, `authKeyFile`).
- **CI invariants**: Keep literal `"127.0.0.1:${toString cfg.port}:2283"` on `immich-server` only and omit any `0.0.0.0:<port>` literal in `.nix` files (including `testScript`) to satisfy [check-policy-invariants.sh](../../scripts/ci/check-policy-invariants.sh).
- **Offline VM test (`tests/vm-immich.nix`)**: Export `checks.${system}.vm-immich` with `nas` (enabled + ephemeral `/run/secrets/immich-env`, `wantedBy = lib.mkForce [ ]` on `podman-immich-*` to skip offline pulls) and `nas_disabled` (`enable = false`), verifying:
  1. Generated `ExecStart` scripts use pinned `@sha256:` images, isolated `podman-immich` network, `127.0.0.1:2283:2283` on `immich-server` only, and NVMe/ZFS volume mounts.
  2. VA-API unit config sets `LIBVA_DRIVER_NAME=radeonsi` and `--device=/dev/dri/renderD128:/dev/dri/renderD128` when enabled, and Nix evaluation rejects `vaapi.enableAv1Decode = true`.
  3. `tailscale-sidecar-immich.service`, `tailscale-sidecar-immich-serve.service`, and `tailscale-sidecar-immich-key-expiry-check.timer` are active and enabled with `tag:photos`.
  4. `nft list ruleset` does not open ports `2283`, `5432`, `6379`, or `3003` (`BR-01`).
  5. `ConditionPathExists` guards secret-consuming units, and zero secret values appear in `/nix/store`, unit definitions, or `journald` (`BR-03`).
  6. `.nobackup` sentinels exist in `thumbs/`, `encoded-video/`, `postgres/`, `valkey/`, `ml-cache/`, and `upload/backups/`, and `homelab.backups.prepare` targets `podman-immich-server` (`BR-05`).
  7. `nas_disabled` registers zero `podman-immich-*` or `tailscale-sidecar-immich*` units (`ADR 0006`).

## Human approval gate (`homelab-4te.1`)

Resolve these four decisions in `homelab-4te.1` before implementing `modules/immich.nix`:
1. Approve pinned OCI images (`immich-server`, VectorChord `postgres`, `valkey`, and optional `immich-machine-learning`) with explicit `@sha256` digests.
2. Approve disabling local `immich-machine-learning` on the NAS by default (`machineLearning.enable = false`) and using off-node workstation ML/curation over Tailscale with least-privilege API keys (no cloud vision APIs in v1).
3. Approve two-user household sharing via native Immich accounts (Partner Sharing + Shared Albums), no proxy-header auto-login, and manual workstation `immich-go` for Google Photos Takeout import.
4. Approve updating [modules/backups.nix](../../modules/backups.nix) and [scripts/backup/restic-prepare.sh](../../scripts/backup/restic-prepare.sh) to run containerized `pg_dump -Fc` before `zfs snapshot` and keep `homelab.immich.enable = false` by default until hardware deployment.
