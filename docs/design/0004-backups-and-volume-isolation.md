# ADR 0004: Volume isolation and 3-2-1 backup architecture

Status: **Proposed** (`homelab-xf8.5`, hardened by `egm-design` audit)

## Context

`BR-04`–`BR-07` require power-loss-resilient local storage, data-only offsite backups (photos, documents, music, database dumps, IaC; no OS or replaceable movies/TV), storage-tier-safe operations, and periodic partial restore drills (~100 MB sample + DB dump).
Note: `tank` is simply the conventional ZFS pool name for the 2-drive CMR HDD mirror.

## Dataset layout and promotional tiering

Each domain maps to an explicit ZFS dataset or NVMe state path so containers cannot read sibling app data and backup scope requires zero brittle glob rules:

| Dataset / path | Tier | App access | Local `sanoid` | Offsite `restic` | Filter / notes |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `tank/photos` | HDD mirror | Immich (`RW`) | Yes | Yes (RO snapshot) | **Exclusion**: `--exclude-if-present .nobackup` |
| `tank/photos/thumbs` | HDD mirror | Immich (`RW`) | Optional | No | Child dataset; regenerable thumbnails |
| `tank/photos/encoded-video` | HDD mirror | Immich (`RW`) | Optional | No | Child dataset; regenerable previews |
| `tank/music` | HDD mirror | Music server (`RO`/`RW`) | Yes | Yes (RO snapshot) | **Exclusion**: `--exclude-if-present .nobackup` |
| `tank/docs` | HDD mirror | Docs (`RW`) | Yes | Yes (RO snapshot) | Irreplaceable personal documents |
| `tank/books` | HDD mirror | Ebooks/Audiobooks (`RW`) | Yes | Yes (RO snapshot) | Ebooks and audiobooks |
| `tank/media/ephemeral` | HDD mirror | Torrent + `*arr` + Jellyfin | No | No | Holds `downloads/` + `video-replaceable/` together for atomic `*arr` hardlinks |
| `tank/media/video-review` | HDD mirror | Jellyfin (`RO`) | Yes | No | Temporary review tier ("recheck in 60 days") |
| `tank/media/video-keep` | HDD mirror | Jellyfin (`RO`) | Yes | Yes (RO snapshot) | **Inclusion**: rare/irreplaceable keepers promoted here |
| `nvme/appdata/<app>` | NVMe SSD | Single app (`RW`) | N/A | Quiesced DB dump | Immich PostgreSQL (`pg_dump -Fc`); Navidrome/Jellyfin SQLite (`sqlite3 .backup`) |

## Atomic DB-to-filesystem consistency (`pg_dump`)

Immich stores metadata, albums, faces, and user accounts in PostgreSQL on the NVMe SSD while photo files live on `tank/photos`.
To prevent split-brain between the DB dump and photo files:

1. Disable Immich's built-in `02:00` dump (or exclude it) and run one ordered `backupPrepareCommand`:
   - Stop `immich-server` (keeps `immich-postgres` running; halts uploads, deletes, and moves).
   - Run `pg_dump -Fc` with `set -euo pipefail` to a `.part` file, verify with `pg_restore --list`, and atomically `mv` on exit `0`.
   - Immediately take the `zfs snapshot` on `tank/photos` and bind-mount snapshots to a fixed path (`/run/restic-view/...`) so `restic` `--parent` matching works across snapshot names.
   - Restart `immich-server` in an `EXIT` trap (`~5–30s` pause, independent of WAN upload duration).
2. Run `sqlite3 .backup` for durable NVMe SQLite databases (e.g. Navidrome) before `restic` reads them.

## Offsite backup format, blast radius, and partial restores

- **Format**: `restic` splits files into encrypted, deduplicated pack chunks (~16 MB) with incremental snapshot manifests—neither a single monolithic `.zip` nor unencrypted 1:1 files.
- **Ransomware / host-compromise protection**:
  - Enable **Backblaze B2 Object Lock** (Governance mode, e.g. 30-day default retention) on the backup bucket.
  - Issue the NAS (`sops-nix`) a bucket-scoped key with **no** `deleteFiles` or `bypassGovernance` permissions, and omit `pruneOpts` from NAS `restic` jobs.
  - Store the privileged admin key off-host in KeePassXC / YubiKey ([0002-secrets-and-custody.md](0002-secrets-and-custody.md)) and run `restic forget --prune` manually from a trusted workstation.
- **Silent-failure guards**: Run `restic unlock` in `ExecStartPre`, verify non-empty `.immich` / dump-size sentinels, wire systemd `OnFailure=` + dead-man's-switch ping, and run periodic `restic check --read-data-subset=5%`.
- **Partial restore (`BR-07`)**: `restic restore <snapshot> --include <path> --target <scratch>` downloads only the chunks needed for a ~100 MB photo sample and DB dump. Verify DB restore in an ephemeral `immich-postgres` container and match sampled `assets` paths against restored files from an off-NAS host/VM using only Git and break-glass keys.
