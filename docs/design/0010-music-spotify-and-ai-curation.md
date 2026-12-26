# ADR 0010: Music server, Spotify wishlist importer, and AI curation

Status: **Accepted** (`homelab-m80.1`). Build the music server first. The Spotify importer and AI curation wait until playback works on a phone.

## Context

This document synthesizes the Elephant-Goldfish Model (EGM) review across `egm-design`, `egm-zoom-out`, and `egm-implementation-readiness` for `homelab-rw8.2`.
It defines the self-hosted music server, Spotify likes and playlists wishlist importer, and isolated AI curation architecture for `BR-01`–`BR-07`, [ADR 0004](0004-backups-and-volume-isolation.md), [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md), [ADR 0007](0007-alerting-and-notifications.md), and [ADR 0008](0008-observability-and-logging.md).

The music architecture must satisfy five constraints:
- Enforce `BR-01` with zero public ingress, `127.0.0.1`-only bindings, and strict Tailscale ACL isolation without exposing the music library to untrusted `tag:travel-tv` clients.
- Enforce `BR-02` and `BR-03` by keeping zero plaintext Spotify or LLM credentials in Git or `/nix/store` and keeping any future media downloads inside `vpn-netns`.
- Enforce `BR-04`–`BR-06` by mounting `tank/music` read-only (`:ro`), keeping SQLite and caches on NVMe, avoiding periodic HDD wakeups, and backing up Navidrome's SQLite database via atomic `sqlite3 .backup`.
- Preserve the `20W–30W` idle power target, `<25 dBA` acoustics, and 32 GB RAM headroom by forbidding always-on local LLM daemons on the NAS.
- Follow [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md)–[ADR 0008](0008-observability-and-logging.md) by exposing a per-service `enable` toggle and avoiding duplicate alerting or observability stacks.

## Rollout order

1. **Get music playback working at home.** Approve the music app and its access and storage settings in `homelab-m80.1`. Deploy a sample library and play it from an enrolled phone and another authorized device in `homelab-m80.6`.
2. **Verify recovery before importing irreplaceable audio.** Complete the household-data sign-off in `homelab-fk3.10` and demonstrate recovery of sample audio and music app state in `homelab-m80.13`.
3. **Design the integrations after playback works.** Decide how selected Spotify playlists sync in `homelab-m80.7` and which sources and requests qualify for automatic acquisition in `homelab-m80.9`. Keep playlist metadata ingest separate from audio acquisition.

## Music server comparison and v1 selection

| Option | Status in v1 | Idle footprint | Audio & mobile UX | Rationale |
| :--- | :--- | :--- | :--- | :--- |
| Navidrome (`deluan/navidrome`) | **Selected** | ~30–100 MB RSS | OpenSubsonic API, Symfonium, Amperfy, multi-user | Single Go + SQLite container, low idle power, mature Subsonic ecosystem, and clean `:ro` music mount. |
| Jellyfin Music | Rejected | Shared with video | Weak dedicated audio UX | Mixes `tank/music` into the video server and lacks strong gapless OpenSubsonic mobile clients. |
| Lyrion Music Server (LMS) | Rejected | ~150–300 MB RSS | Squeezebox-centric | Heavier Perl/legacy stack oriented around local player hardware rather than mobile streaming. |
| Funkwhale / Airsonic | Rejected | ~400–900 MB RSS | Web + Subsonic | Requires PostgreSQL/Redis/Celery (Funkwhale) or JVM heap (Airsonic), inflating idle RAM and maintenance. |

Run Navidrome as a pinned rootful Podman OCI container (`deluan/navidrome:<pinned-tag>@sha256:<digest>` via `lib.setAttrByPath [ "image" ]`), bound strictly to `127.0.0.1:4533:4533` with `--cap-drop=ALL` and `MemoryMax = "512M"`.
Mount `${musicDir}` (`tank/music`) strictly read-only (`:/music:ro`) so the streaming server cannot mutate or delete irreplaceable audio files.
Disable automatic periodic background scans (`ND_SCANNER_SCHEDULE = "0"`) so Navidrome does not wake spun-down ZFS HDDs on a timer; trigger scans manually or after library imports.

### Tailscale sidecar and ACL isolation

Reuse [modules/tailscale-sidecar.nix](../../modules/tailscale-sidecar.nix) (`homelab.tailscaleSidecars.navidrome`, `upstreamHost = "127.0.0.1"`, `upstreamPort = cfg.port`, `hostname = "music"`).
Do not reuse `tag:media` because [config/tailscale/policy.hujson](../../config/tailscale/policy.hujson) grants `tag:media:443` to `tag:travel-tv` (untrusted hotel TVs).
Add a dedicated `tag:music` (`tagOwners: [ "autogroup:admin" ]`) to [config/tailscale/policy.hujson](../../config/tailscale/policy.hujson), grant `tcp:443` only to `autogroup:admin` and `group:family`, and add explicit `deny` tests for `tag:travel-tv` and `autogroup:shared` (or use `tag:admin-apps` if v1 is admin-only).
Disable `ND_REVERSEPROXYWHITELIST` so Navidrome enforces native Subsonic/UI authentication and rejects spoofed loopback proxy headers.

## Storage, `BR-03` secrets, and `BR-04`–`BR-06` backup contract

- **NVMe tier (`/var/lib/navidrome`)**: Store `navidrome.db` (SQLite) and `cache/` on NVMe so browsing metadata and album art never spins up `tank/music` HDDs.
- **ZFS HDD pool (`tank/music`)**: [modules/storage-zfs.nix](../../modules/storage-zfs.nix) snapshots `tank/music` with the `irreplaceable` `sanoid` template, and [modules/backups.nix](../../modules/backups.nix) backs up `${defaultDataRoot}/music` by default (`--exclude-if-present .nobackup`).
- **Atomic `sqlite3 .backup` (`ADR 0004`, `BR-06`)**: Extend `homelab.backups.prepare` in [modules/backups.nix](../../modules/backups.nix) without breaking Immich `pg_dump` or [tests/vm-backup-restore.nix](../../tests/vm-backup-restore.nix):
  - Add `homelab.backups.prepare.sqliteBackups` (`listOf (submodule { name; dbFile; dumpFile; service ? null; })`, default `[ ]`).
  - When `config.homelab.navidrome.enable or false`, append `{ name = "navidrome"; dbFile = "${config.homelab.navidrome.dataDir}/navidrome.db"; dumpFile = "${cfg.prepare.dumpDir}/navidrome.db"; }` inside [modules/backups.nix](../../modules/backups.nix).
  - Run `sqlite3 "$dbFile" ".timeout 10000" ".backup '$partFile'"`, verify `sqlite3 "$partFile" "PRAGMA integrity_check;"` equals `ok`, and atomically `mv -f "$partFile" "$dumpFile"` (skipping with a logged warning if `dbFile` does not exist yet on first boot).
  - Exclude live SQLite files (`${cfg.dataDir}/navidrome.db*`) and `${cfg.dataDir}/cache` in [modules/backups.nix](../../modules/backups.nix), place a `.nobackup` sentinel in `${cfg.dataDir}/cache` via `systemd.tmpfiles.rules`, and verify `navidrome.db` `PRAGMA integrity_check` in `BR-07` restore drills.
- **Secrets (`BR-03`)**: Consume `environmentFiles` (optional SOPS-decrypted `/run/secrets/navidrome-env`) and `tailscaleSidecar.authKeyFile` as NixOS options rather than declaring `sops.secrets.*` inside `modules/navidrome.nix`.
  Assert zero `/nix/store` prefixes and guard `podman-navidrome.service` with `unitConfig.ConditionPathExists` when `environmentFiles != [ ]` so `vm-smoke` stays green when `defaultSopsFile = null`.

## Spotify likes and playlists importer and vault download wishlist (`homelab-m80.2`)

Implement a stateless, offline-first CLI (`scripts/music/music-wishlist` packaged with `pkgs.python3`) that diffs Spotify exports against the local library and emits a deterministic wishlist without triggering automatic downloads (`BR-02`, `BR-05`):
- **Primary zero-secret input**: Parse Spotify GDPR Privacy Data Export JSON (`YourLibrary.json`, `Playlist1.json`, `Streaming_History_Audio_*.json`) and Exportify CSV (`Track URI`, `Track Name`, `Artist Name(s)`, `Album Name`, `ISRC`).
  Optional Spotify Web API support must read credentials strictly from `/run/secrets/*` environment files (`SPOTIFY_CLIENT_ID_FILE`, `SPOTIFY_CLIENT_SECRET_FILE`), never CLI arguments or Git (`BR-03`).
- **Local library inventory**: Read a deterministic catalog JSON exported from Navidrome's read-only Subsonic API (`127.0.0.1:4533`) or a read-only audio-tag scan of `musicDir`.
- **Normalization and idempotency**: Deduplicate by `spotify_uri`, then `isrc`, then normalized `(artist, track)` (Unicode NFKC, lowercase, stripping `(Remastered ...)`, `feat.`, and punctuation).
- **Wishlist schema and CLI contract**: Persist `/var/lib/music-curation/wishlist.json` (backed up via `modules/backups.nix`) with deterministic entries `{ id, artist, album, track, isrc, spotify_uri, source_playlist, status, added_at, updated_at }` (`status` in `wanted | acquired | ignored`).
  Expose `import-spotify <path> [--format gdpr|csv]`, `diff --library <path|url>`, `add --from-json <path|->`, `list [--status wanted|acquired|ignored] [--json]`, and `mark <id> --status acquired|ignored` (exit `0` success, `1` runtime error, `2` invalid input).
- **Download boundary (`BR-02`, `BR-05`)**: Keep the wishlist tool strictly metadata-only.
  Route any user-approved acquisition separately through `vpn-netns` (`BR-02`) into `tank/media/downloads/music` (excluded from `restic`) and promote only verified files into `tank/music`.

## Isolated agentic AI music curation and recommendation workflow (`homelab-m80.4`)

Forbid always-on local LLM servers (`Ollama`, `llama.cpp`, `vLLM`) and vector databases (`Qdrant`, `ChromaDB`) on the NAS to protect the `20W–30W` idle budget, `<25 dBA` acoustics, 32 GB RAM headroom, and Jellyfin VA-API iGPU bandwidth.
Run AI curation off-node on a workstation or as a strictly isolated on-demand oneshot worker:
- **Zero mutation blast radius**: Give the curation tool zero access to `/music`, `navidrome.db`, `/run/secrets/*`, `restic`, `podman.sock`, or `*arr`/torrent clients.
  If run on the NAS as a oneshot unit, enforce `DynamicUser=yes`, `ProtectSystem=strict`, `NoNewPrivileges=yes`, and `LoadCredential=` for any `/run/secrets/llm-api-key`.
- **Input contract**: Read-only exported library catalog JSON (`tracks: [{ artist, album, title, genre, year, play_count, rel_path }]` with zero host paths or secrets) plus user parameters (`--seed-artists`, `--mood`, `--count`, `--mode discover|playlist`).
- **Provider contract**: Support an OpenAI-compatible or workstation `LLM_BASE_URL` endpoint (`LLM_MODEL`, `LLM_API_KEY_FILE`) plus `--mock-response <file>` and `--dry-run` for deterministic offline testing.
- **Output validation**:
  - `discover` mode outputs a strict JSON array `[{ artist, album, track, reason, confidence }]` accepted by `music-wishlist add --from-json -`.
  - `playlist` mode outputs `.m3u8` playlists using relative paths under `/music`, filtering out any hallucinated track not present in the input catalog and logging dropped counts to `stderr`.
  - Exit non-zero on invalid JSON schema or 100% hallucinated output to contain prompt injection from untrusted audio tags.

## Integration with ADR 0006, ADR 0007, and ADR 0008

- **Per-service toggle (`ADR 0006`)**: Expose `homelab.navidrome.enable` (default `false` until human approval in `homelab-m80.1`), gating the container, Tailscale sidecar, SQLite backup hook, and alerting units.
- **Alerting (`ADR 0007`)**: Gate `"podman-navidrome"` and `"tailscale-sidecar-navidrome-key-expiry-check"` into `homelab.alerting.watchedUnits` when `config.homelab.navidrome.enable or false`.
- **Observability (`ADR 0008`)**: Rely on `homelab-metrics-podman` (`60s` textfile) and bounded `systemd-journald` (`ND_LOGLEVEL = "info"`).
  Do not enable Navidrome's Prometheus endpoint or add a separate scrape job in v1.

## NixOS module contract (`modules/navidrome.nix`) and offline verification (`tests/vm-navidrome.nix`)

Implement Navidrome in `modules/navidrome.nix` and export `nixosModules.navidrome = ./modules/navidrome.nix;` in [flake.nix](../../flake.nix).
Import [modules/tailscale-sidecar.nix](../../modules/tailscale-sidecar.nix) in [hosts/nas/default.nix](../../hosts/nas/default.nix) and deduplicate it from `nas-vm` in [flake.nix](../../flake.nix).

- **Option schema (`options.homelab.navidrome.*`)**: `enable` (`lib.mkEnableOption`), `image` (via `lib.setAttrByPath [ "image" ]`), `listenAddress` (`"127.0.0.1"`), `port` (`4533`), `uid` (`1000`), `gid` (`1000`), `timezone` (`"UTC"`), `musicDir` (defaulting to `${dataPoolMountpoint}/music` or `/${dataPoolName}/music`, matching [modules/backups.nix](../../modules/backups.nix)), `dataDir` (`"/var/lib/navidrome"`), `environmentFiles` (`[ ]`), and `tailscaleSidecar` (`enable`, `hostname = "music"`, `tags = [ "tag:music" ]`, `authKeyFile`).
- **CI invariants**: Keep literal `"127.0.0.1:${toString cfg.port}:4533"` and omit any `0.0.0.0:<port>` literal in `.nix` files (including `testScript`) to satisfy [check-policy-invariants.sh](../../scripts/ci/check-policy-invariants.sh).
- **Offline VM test (`tests/vm-navidrome.nix`)**: Export `checks.${system}.vm-navidrome` with `nas` (enabled + ephemeral `/run/secrets/navidrome-env`, `wantedBy = lib.mkForce [ ]` to skip offline pulls) and `nas_disabled` (`enable = false`), verifying:
  1. `podman-navidrome.service` `ExecStart` contains `127.0.0.1:4533:4533`, `:/music:ro`, `:/data`, `ND_SCANNER_SCHEDULE=0`, and the pinned `deluan/navidrome` image.
  2. `ConditionPathExists` guards `podman-navidrome.service`, and zero secret values appear in `/nix/store`, unit definitions, or `journald` (`BR-03`).
  3. `tailscale-sidecar-navidrome.service`, `tailscale-sidecar-navidrome-serve.service`, and `tailscale-sidecar-navidrome-key-expiry-check.timer` are active and enabled with `tag:music`.
  4. `nft list ruleset` does not open port `4533` (`BR-01`).
  5. `.nobackup` exists in `${dataDir}/cache`, and `homelab-restic-prepare` dumps a WAL-mode SQLite DB via `sqlite3 .backup` passing `PRAGMA integrity_check` (`BR-04`, `BR-06`).
  6. `nas_disabled` registers zero `podman-navidrome` or `tailscale-sidecar-navidrome*` units (`ADR 0006`).

## Human approval gate (`homelab-m80.1`)

Resolve these four decisions in `homelab-m80.1` before implementing `homelab-m80.2`–`homelab-m80.4`:
1. Approve **Navidrome** (`deluan/navidrome` pinned `@sha256` image) with `:/music:ro`, `ND_SCANNER_SCHEDULE="0"`, and NVMe state `/var/lib/navidrome`.
2. Approve Tailscale ACL isolation: add **`tag:music`** (`autogroup:admin` + `group:family` `tcp:443`, denying `tag:travel-tv` and `autogroup:shared`) vs reusing `tag:admin-apps` (admin-only).
3. Approve extending [modules/backups.nix](../../modules/backups.nix) with `sqliteBackups` (`sqlite3 .backup`) and keeping `homelab.navidrome.enable = false` by default until hardware deployment.
4. Approve GDPR JSON / Exportify CSV as the zero-secret primary input for `homelab-m80.2` and metadata-only human-in-the-loop AI curation (zero NAS LLM daemons) for `homelab-m80.4`.
