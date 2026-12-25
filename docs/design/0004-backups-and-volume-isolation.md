# ADR 0004: Volume isolation, alerting, and 3-2-1 backup architecture

Status: **Accepted** (`homelab-xf8.5`)

## Context

`BR-04`–`BR-07` require power-loss-resilient local storage, data-only offsite backups (photos, documents, music, database dumps, IaC; no OS or replaceable movies/TV), storage-tier-safe operations, and periodic partial restore drills (~100 MB sample + DB dump).
Storage pool topology (2-drive mirror or multi-drive ZFS layout) remains flexible until post-Christmas procurement.

## Volume and backup separation

Keep media organization simple and avoid baking retention tiers into rigid ZFS dataset names.
Each service mounts only its own domain path/dataset so containers cannot read or mutate sibling app data:

| Domain | App access | Local ZFS snapshots (`sanoid`) | Offsite `restic` | Policy |
| :--- | :--- | :--- | :--- | :--- |
| Photos | Immich (`RW`) | Yes | Yes (RO snapshot) | **Exclusion**: back up by default; isolate regenerable `thumbs` / `encoded-video` caches |
| Music | Music server (`RO`/`RW`) | Yes | Yes (RO snapshot) | **Exclusion**: back up by default; `--exclude-if-present .nobackup` |
| Documents & books | Docs / Ebooks (`RW`) | Yes | Yes (RO snapshot) | Irreplaceable personal files |
| Movies, TV & downloads | Torrent + `*arr` + Jellyfin | Optional | **Inclusion only** | Use consistent staging and library paths with per-service access. Allow verified copies and use hardlinks where the scoped mounts support them. Exclude by default except for explicitly marked keepers |
| App databases | NVMe SSD (`RW`) | N/A | Quiesced DB dump | Atomic `pg_dump -Fc` (Immich) and `sqlite3 .backup` (Navidrome/etc.) |

## Atomic DB-to-filesystem consistency (`pg_dump`)

1. Run one ordered `backupPrepareCommand`:
   - Stop `immich-server` briefly (~5–30s) while keeping `immich-postgres` running.
   - Run `pg_dump -Fc` (`set -euo pipefail`) to a `.part` file, verify with `pg_restore --list`, and atomically `mv` on exit `0`.
   - Take the ZFS snapshots and mount them read-only at a fixed staging path (`/run/restic-view/...`) so `restic` `--parent` matching works across runs.
   - Restart `immich-server` in an `EXIT` trap before WAN upload begins.
     The trap also restarts it when the dump, the snapshot, or the mount fails. The backup does not run after such a failure.
2. Back up the staged snapshot, not the live files:
   - `homelab.backups.prepare.zfsDatasets` selects the datasets. The default is empty, and `restic` then reads the live files, which can be newer than the dump.
   - Child datasets are not included; list each one after its parent. Two datasets must not have the same staged path (for example `tank/photos` and `other/photos`). An assertion checks the order and the paths.
   - Mount each snapshot directly with `mount -t zfs`. Do not use a path through `.zfs/snapshot`: ZFS then mounts the snapshot below the live dataset, and a container that starts during a backup can pin it.
   - Keep `stagingRoot` at mode `0700`, so that only `root` can read the staged copy.
   - The default `homelab.backups.paths` replaces the live path of each staged dataset with its staged path. If you override `paths`, include each staged path. An assertion checks this.
   - Set `PrivateTmp = false` on the `restic` unit when datasets are staged. With `PrivateTmp`, each `systemd` command has its own mount namespace, and `restic` cannot see the snapshot mounts.
   - After the backup, unmount the staging paths and destroy the `@restic-staging` snapshots.
3. Restore staged files from their staged path. `tank/photos/a.jpg` is `/run/restic-view/photos/a.jpg` in the `restic` snapshot.
   For the `BR-07` drill, set `SAMPLE_INCLUDE_PATH` to the staged path. Restore to a separate target directory, and then copy the files to the dataset.

## Offsite backup format, blast radius, and alerting

- **Format & partial restores (`BR-07`)**: `restic` writes encrypted, deduplicated pack chunks (~16 MB) with incremental manifests. `restic restore --include` fetches only the chunks needed for a ~100 MB sample and DB dump.
- **Ransomware / host-compromise protection**: Enable **Backblaze B2 Object Lock** (Governance mode), issue the NAS an append-only B2 key (no `deleteFiles`), omit `pruneOpts` on the NAS, and run `restic forget --prune` manually from a trusted workstation using the off-host admin key in KeePassXC / YubiKey.
- **Alerting and failure notifications**: Wire systemd `OnFailure=` hooks, dead-man's-switch checks, `smartd`, ZFS scrub alerts, and `nut` UPS events to email / mobile push notifications (e.g. `ntfy` or SMTP).
