# ADR 0012: Home Assistant deployment, LAN/IoT isolation, and backup architecture

Status: **Proposed** (pending `homelab-vub` human approval)

## Context

This document synthesizes the Elephant-Goldfish Model (EGM) review across `egm-design`, `egm-zoom-out`, and `egm-implementation-readiness` for `homelab-sf8`.
It defines the Home Assistant deployment, LAN/IoT isolation, radio hardware, secrets, and backup architecture for `BR-01`–`BR-07`, [ADR 0003](0003-networking-and-access.md)–[ADR 0008](0008-observability-and-logging.md), and the [hardware worksheet](../hardware-worksheet.md).

The Home Assistant design must satisfy five constraints:
- Enforce `BR-01` with zero public ingress, zero unsolicited LAN ingress, `127.0.0.1` WebUI exposure, and strict Tailscale ACL isolation.
- Maintain host isolation, reproducible builds (`flake.lock` pinned to a stable NixOS channel), and low-friction monthly Home Assistant updates.
- Preserve the `20W–30W` idle power target, `<25 dBA` acoustics, and AMD Cezanne `PC6` package C-states.
- Enforce `BR-03`–`BR-06` with zero plaintext secrets in Git or `/nix/store`, NVMe-tier state (no HDD spin-ups), and `restic` backup of config + `.storage/` without high-churn SQLite recorder DB bloat.
- Follow [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md)–[ADR 0008](0008-observability-and-logging.md) by exposing a per-service `enable` toggle and avoiding duplicate alerting or observability stacks.

## Runtime model comparison and v1 selection

| Runtime option | Status in v1 | Host isolation | Update cadence & Python drift | Idle power & `PC6` | `BR-01` & `BR-05` alignment |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Podman OCI container (`ghcr.io/home-assistant/home-assistant`) | **Selected** | Strong (mount/PID/net namespaces on dedicated bridge; never `--privileged`). | Fast, pinned OCI tag/digest bumps; zero Nix Python drift; HACS works. | Minimal (`~0.2–0.5W` idle). | Clean `127.0.0.1:8123` bind + `tailscale-sidecar.nix`; data-only `restic` backup. |
| Native NixOS `services.home-assistant` | Rejected | Weak (runs in host netns; can reach host `127.0.0.1` services unless heavily sandboxed). | Broken on NixOS stable (6-month channel freeze breaks integrations; read-only `/nix/store` breaks pip/HACS). | Minimal. | Conflicts with `ADR 0006` stable-channel pinning. |
| HAOS KVM VM | Rejected (fallback only) | Strongest (hypervisor boundary). | Fast HAOS + Supervisor add-ons. | High penalty (`~1.5–4W` idle + KVM/USB wakes hurting `PC6`). | Poor: bridged NIC exposes HAOS on Eero LAN; VM disk image violates `BR-05` (no OS images in backups). |

Use a rootful Podman OCI container (`ghcr.io/home-assistant/home-assistant`, pinned by explicit version tag or `@sha256` digest via `lib.setAttrByPath [ "image" ]`, never `:latest`).
Drop all capabilities (`--cap-drop=ALL`, adding only minimal required capabilities) and forbid `--privileged`.
Replace HAOS Supervisor add-ons in v2 with sibling Podman containers (such as `zigbee2mqtt` and `mosquitto`) on the same isolated bridge.

## `BR-01` network boundary, local IoT protocols, and Tailscale access

### Container networking options

[modules/firewall.nix](../../modules/firewall.nix) drops all unsolicited LAN traffic on `input` (allowing only Tailscale UDP `41641` and IPv6 ND/DHCPv6) and drops all RFC1918/CGNAT/link-local egress from container bridges on `forward`.
Two container networking modes resolve the tension between `BR-01` and local Eero LAN IoT reachability; **Option A is recommended**:

- **Option A (Recommended — strictest `BR-01` isolation)**:
  - Attach Home Assistant to a dedicated `podman-iot` bridge (`-p 127.0.0.1:8123:8123`, zero `--network=host`).
  - Add `homelab.firewall.iotBridgeInterfaces` and `homelab.firewall.iotAllowedLanTargets` (list of `{ ip, proto, port }`) in [modules/firewall.nix](../../modules/firewall.nix), mirrored in both `networking.firewall.extraForwardRules` (`nixos-fw` priority `0`) and `homelab-fw` `forward` (priority `10`), permitting `podman-iot -> lanIf` strictly to Eero DHCP-reserved IoT IPs and ports while dropping all other RFC1918/CGNAT/link-local and inter-bridge traffic.
  - Pin `http.trusted_proxies` to the exact `podman-iot` bridge gateway IP (because rootful `netavark` delivers proxied traffic from the bridge gateway, not `127.0.0.1`).
- **Option B (Simpler fallback — only if local discovery or unlisted LAN egress is required in v1)**:
  - Run `--network=host` with a mandatory read-only `/config/http.yaml` enforcing `server_host: 127.0.0.1`, `server_port: 8123`, `use_x_forwarded_for: true`, and `trusted_proxies: [ "127.0.0.1" ]`.
  - Risk: `--network=host` exposes all other host `127.0.0.1` listeners (Grafana `:3000`, VictoriaMetrics `:8428`, Immich PostgreSQL, qBittorrent control proxy) to Home Assistant Python/HACS code.

In both modes:
- Keep zero inbound LAN ports open for Home Assistant (`TCP 8123` is never opened in `nftables`).
- Do not run an Avahi/mDNS reflector on the NAS host in v1; configure local Wi-Fi and PoE IoT devices by Eero DHCP-reserved static IP.
- Defer Matter-over-Thread (which requires IPv6 ULA routing and mDNS across the `BR-01` boundary) to a separate v2 design spike.
- Forbid Nabu Casa remote UI and Cloudflare Tunnel (`BR-01`); require Tailscale on household phones for remote UI and Companion App background location updates (outbound Firebase/APNs push works without public ingress).

### Tailscale sidecar and ACL isolation

Reuse [modules/tailscale-sidecar.nix](../../modules/tailscale-sidecar.nix) (`homelab.tailscaleSidecars.home-assistant`, `upstreamHost = "127.0.0.1"`, `upstreamPort = 8123`).
Never reuse `tag:media` (grants access to untrusted hotel `tag:travel-tv`) or `tag:media-share` (`autogroup:shared` friends).

- **Recommended (`tag:home`)**: Add `tag:home` (`tagOwners: [ "autogroup:admin" ]`) to [config/tailscale/policy.hujson](../../config/tailscale/policy.hujson), grant `tcp:443` to `autogroup:admin` and `group:family`, and add explicit `deny` tests for `tag:travel-tv` and `autogroup:shared`.
- **Zero-ACL alternative (`tag:admin-apps`)**: Use `tag:admin-apps` if v1 is strictly admin-only.

Ban `trusted_networks` authentication bypass in Home Assistant; enforce native Home Assistant login + MFA for all users.

## USB radio passthrough, power/C-states, RF shielding, and hardware worksheet

| Criterion | PoE/Ethernet coordinator (e.g. `SLZB-06` / `SLZB-06M`, recommended for Zigbee) | USB dongle (`ZBDongle-E/P`, `Zooz ZST39` Z-Wave) |
| :--- | :--- | :--- |
| NAS idle power & `PC6` | `0W` NAS USB impact; no xHCI wakeups or autosuspend disables (`~1–1.5W` external PoE/USB-C). | Requires `udev` `ATTR{power/control}="on"` (like NUT UPS); keeps USB port awake (`~0.5–2W` delta; risk to `PC6`). |
| Closet RF shielding & USB 3.0 noise | Placed centrally outside the steel case and closet via Ethernet. | Severe 2.4 GHz attenuation unless placed on a USB 2.0 port + `1.5m–2m` shielded USB 2.0 extension cable. |
| Container security & stability | Zero `--device` passthrough; connects via allowlisted `podman-iot -> <static-ip>:6638`. | Requires `--device=/dev/serial/by-id/...` (never `/dev/ttyUSB0`); must stay parameterized pre-procurement. |

Per [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md) YAGNI rules, omit `usbDevices` and radio device options from v1 `modules/home-assistant.nix` until radio hardware is procured.
Keep onboard Wi-Fi and Bluetooth disabled in UEFI per the [hardware worksheet](../hardware-worksheet.md).
If a USB radio dongle is added post-procurement, mandate:
1. A motherboard USB 2.0 port and a `2m` shielded USB 2.0 extension cable (`~$8`).
2. A parameterized `/dev/serial/by-id/...` NixOS option (never hardcoded pre-procurement).
3. A `udev` rule setting `ATTR{power/control}="on"` so `powertop --auto-tune` never drops the radio.
4. Post-install verification of `PC6` residency (`turbostat`) and wall draw delta (`Kill A Watt`).

Record an optional Phase 2/3 Smart Home Coordinator note in the [hardware worksheet](../hardware-worksheet.md) once `homelab-vub` is approved.

## `BR-03` secrets, `BR-04`/`BR-05` backups and recorder churn, and `ADR 0006` toggle

- **Secrets (`BR-03`)**: Follow [modules/backups.nix](../../modules/backups.nix) and [ADR 0007](0007-alerting-and-notifications.md)/[ADR 0008](0008-observability-and-logging.md): expose `secretsFile` (default `null`; bare-metal target `/run/secrets/home-assistant-secrets.yaml`) and `environmentFiles` as NixOS options rather than declaring `sops.secrets.*` inside `modules/home-assistant.nix` (keeps `vm-smoke` green when `defaultSopsFile = null`).
  Assert zero `/nix/store` prefixes on `secretsFile`, `environmentFiles`, and `tailscaleSidecar.authKeyFile`.
  Bind-mount `${cfg.secretsFile}:/config/secrets.yaml:ro` and guard `podman-home-assistant.service` with `unitConfig.ConditionPathExists`.
- **NVMe tier & recorder wear (`BR-04`)**: Store `${cfg.configDir}` (`/var/lib/home-assistant`) on the NVMe tier (never on ZFS HDD pool `tank`, preserving HDD spindown and `20W–30W` idle draw).
  Reduce SQLite write amplification via built-in `recorder:` settings (`commit_interval: 30`, `purge_keep_days: 7`–`14`) instead of adding MariaDB or PostgreSQL.
- **Offsite backups (`BR-05`, `BR-06`)**: Back up `/var/lib/home-assistant` (`configuration.yaml`, `automations.yaml`, `scripts.yaml`, `scenes.yaml`, and `.storage/` tokens/keys) via [modules/backups.nix](../../modules/backups.nix).
  Ownership of `homelab.backups.paths` and `exclude` stays in [modules/backups.nix](../../modules/backups.nix) (never override list defaults from `modules/home-assistant.nix`).
  Exclude high-churn and regenerable state in `modules/backups.nix`: `**/home-assistant_v2.db`, `**/home-assistant_v2.db-shm`, `**/home-assistant_v2.db-wal`, `**/home-assistant.log*`, `**/.cloud`, `**/.cloud/**`, `**/tts`, `**/tts/**`, `**/deps`, `**/deps/**`, `**/__pycache__`, and `**/__pycache__/**`.
  Create `.nobackup` sentinel files in `tts/`, `.cloud/`, and `deps/` via `systemd.tmpfiles.rules`—never in `/var/lib/home-assistant` root because `.storage/` must be backed up.
  Omit `sqlite3 .backup` for `home-assistant_v2.db` in v1 (short-term sensor telemetry is replaceable and would bloat append-only Backblaze B2 Object Lock storage).
- **Per-service toggle (`ADR 0006`)**: Expose `homelab.homeAssistant.enable` (default `false` until human enables), gating the container, Tailscale sidecar, firewall rules, backup path inclusion, and alerting watched unit.

## Integration boundaries with ADR 0007 (alerting) and ADR 0008 (observability)

- **Boundary with [ADR 0007](0007-alerting-and-notifications.md) (alerting)**: Host/NAS failure push alerts (`OnFailure=`, ZFS ZED, `smartd`, UPS, backup DMS) stay strictly in `homelab-notify` -> `ntfy.sh` + Healthchecks.io DMS with zero container dependencies.
  Home Assistant handles home/IoT alerts only (Companion App push or a separate HA-only `ntfy` secret).
  Gate `"podman-home-assistant"` and `"tailscale-sidecar-home-assistant-key-expiry-check"` into `homelab.alerting.watchedUnits` when `config.homelab.homeAssistant.enable or false`.
- **Boundary with [ADR 0008](0008-observability-and-logging.md) (observability)**: Do not scrape `/api/prometheus` into VictoriaMetrics in v1 (avoids high-cardinality IoT metrics in the `512M`-capped TSDB, NVMe writes, and token sharing), and do not run Glances or ZFS/SMART monitoring inside Home Assistant.
  Rely on `ADR 0008`'s `homelab-metrics-podman` (`60s` textfile) and bounded `systemd-journald` with Home Assistant `logger.default: warning`.

## NixOS module contract and offline verification (`tests/vm-home-assistant.nix`)

Implement in `modules/home-assistant.nix` and export `nixosModules.home-assistant = ./modules/home-assistant.nix;` in [flake.nix](../../flake.nix).
When importing into [hosts/nas/default.nix](../../hosts/nas/default.nix), also import [modules/tailscale-sidecar.nix](../../modules/tailscale-sidecar.nix) there and deduplicate it from `nas-vm` in [flake.nix](../../flake.nix) so `homelab.tailscaleSidecars` options always exist.

- **Option schema (`options.homelab.homeAssistant.*`)**: `enable` (`lib.mkEnableOption`, default `false`), `image` (declared via `lib.setAttrByPath [ "image" ]` to satisfy [check-policy-invariants.sh](../../scripts/ci/check-policy-invariants.sh) `TAG-PIN`), `listenAddress` (`"127.0.0.1"`), `port` (`8123`), `timezone` (`"UTC"`), `configDir` (`"/var/lib/home-assistant"`), `secretsFile` (`null`), `environmentFiles` (`[ ]`), and `tailscaleSidecar` (`enable`, `hostname`, `tags`, `authKeyFile`).
- **Declarative `http:` config**: Generate non-secret `/etc/home-assistant/http.yaml` (`server_host`, `server_port`, `use_x_forwarded_for: true`, `trusted_proxies`), bind-mount `:ro` at `/config/http.yaml`, and seed `configuration.yaml` (if absent) with `http: !include http.yaml`.
- **CI invariants**: Keep literal `"127.0.0.1:${toString cfg.port}:8123"` (if bridge mode) and omit any `0.0.0.0:<port>` literal in `.nix` files (including `testScript`) to satisfy [check-policy-invariants.sh](../../scripts/ci/check-policy-invariants.sh).
- **Offline VM test (`tests/vm-home-assistant.nix`)**: Export `checks.${system}.vm-home-assistant` with `nas` (enabled + ephemeral `/run/secrets/home-assistant-secrets.yaml`, `wantedBy = lib.mkForce [ ]` to skip offline image pulls) and `nas_disabled` (`enable = false`), verifying:
  1. `podman-home-assistant.service` `ExecStart` uses the pinned image, `${configDir}:/config`, locked networking/port flags, and `:ro` `secrets.yaml` mount.
  2. `/etc/home-assistant/http.yaml` sets `use_x_forwarded_for: true` and locked `trusted_proxies` (plus `server_host: 127.0.0.1` if host networking).
  3. `tailscale-sidecar-home-assistant.service`, `tailscale-sidecar-home-assistant-serve.service`, and `tailscale-sidecar-home-assistant-key-expiry-check.timer` are active and enabled.
  4. `nft list ruleset` does not open port `8123` (`BR-01`).
  5. `ConditionPathExists` guards `podman-home-assistant.service` and zero secret values appear in `/nix/store`, unit definitions, or `journald` (`BR-03`).
  6. `restic` includes `/var/lib/home-assistant`, excludes `home-assistant_v2.db*`, `home-assistant.log*`, `.cloud`, and `tts`, and `.nobackup` exists in `tts/`, `.cloud/`, and `deps/` (`BR-05`).
  7. `nas_disabled` registers zero Home Assistant or sidecar units and omits `/var/lib/home-assistant` from `restic` paths (`ADR 0006`).

## Human approval gate (`homelab-vub`)

Resolve these four decisions in `homelab-vub` before implementing `modules/home-assistant.nix`:
1. Approve container networking mode: **Option A** (`podman-iot` bridge + `127.0.0.1:8123:8123` + explicit `homelab.firewall.iotAllowedLanTargets` allowlist + bridge gateway in `trusted_proxies`) vs **Option B** (`--network=host` + mandatory `http.server_host: 127.0.0.1` + `trusted_proxies: [ "127.0.0.1" ]`).
2. Approve Tailscale ACL scope: **new `tag:home`** (`autogroup:admin` + `group:family` `tcp:443`, denying `tag:travel-tv` and `autogroup:shared`) vs **`tag:admin-apps`** (admin-only, zero `policy.hujson` changes).
3. Approve `BR-05` backup scope: back up `/var/lib/home-assistant` (YAML + `.storage/`) and exclude `home-assistant_v2.db*`, `home-assistant.log*`, `.cloud`, `tts`, `deps`, and `__pycache__`.
4. Confirm `homelab.homeAssistant.enable = false` by default until human enables, and confirm deferring USB radio `/dev/serial/by-id/*` options until hardware procurement.
