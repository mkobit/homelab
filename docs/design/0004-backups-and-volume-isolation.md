# ADR 0004: Volume isolation, alerting, and offsite backup architecture

Status: **Accepted** (`homelab-xf8.5`).

## Context

`BR-04`–`BR-07` require power-loss-resilient local storage, data-only offsite backups (photos, documents, music, database dumps, IaC; no OS or replaceable movies/TV), storage-tier-safe operations, and periodic partial restore drills (~100 MB sample + DB dump).
Storage pool topology (2-drive mirror or multi-drive ZFS layout) remains flexible until post-Christmas procurement.

## Backup copies

Today's design has two copies of the irreplaceable data: the primary ZFS pool on the NAS, and one offsite `restic` repository on Backblaze B2.
The owner approved a third copy, in cold storage at a second provider (`homelab-fk3.16`). It starts after the first `BR-07` restore drill passes. See [Tiers and cold storage](#tiers-and-cold-storage).
ZFS snapshots and mirror disks are in the primary pool. They are not independent copies, because loss of the pool or the NAS also removes them.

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
   - First check that each dataset in `homelab.backups.requiredMounts` is mounted at its path, that each live path is on the data pool, and that no other dataset of the live paths is unmounted. If not, the backup fails before it stops a service. Without this check, `restic` saves the empty mount point folders and exits `0`.
     The module adds the staged datasets, and photos, music, and documents when `paths` uses them. Your entries add to this list.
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
   - Anchor each `homelab.backups.exclude` pattern to an absolute path. `restic` matches a relative or `**` pattern at any depth, so it can skip a personal folder without a message. Use the staged path for a staged dataset and the live path for other data.
3. Restore staged files from their staged path. `tank/photos/a.jpg` is `/run/restic-view/photos/a.jpg` in the `restic` snapshot.
   For the `BR-07` drill, set `SAMPLE_INCLUDE_PATH` to the staged path. Restore to a separate target directory, and then copy the files to the dataset.

## Offsite backup format, blast radius, and alerting

- **Format & partial restores (`BR-07`)**: `restic` writes encrypted, deduplicated pack chunks (~16 MB) with incremental manifests. `restic restore --include` fetches only the chunks needed for a ~100 MB sample and DB dump.
- **Ransomware / host-compromise protection**: Enable **Backblaze B2 Object Lock** (Governance mode), issue the NAS an append-only B2 key (no `deleteFiles`), omit `pruneOpts` on the NAS, and run `restic forget --prune` manually from a trusted workstation using the off-host admin key in KeePassXC / YubiKey.
- **Alerting and failure notifications**: Wire systemd `OnFailure=` hooks, dead-man's-switch checks, `smartd`, ZFS scrub alerts, and `nut` UPS events to email / mobile push notifications (e.g. `ntfy` or SMTP).

## Tiers and cold storage

The owner approved this direction in `homelab-fk3.16`. The Security/Design gate still applies to the implementation.

| Tier | Examples | On the NAS | B2 | Cold storage |
| :--- | :--- | :--- | :--- | :--- |
| Irreplaceable | Photos, documents, books, music, database dumps, IaC | Mirror and snapshots | Daily | Monthly, kept |
| Keeper | Video that is hard to find again | Mirror and snapshots | No | Yearly, expires after 400 days if not renewed |
| Replaceable | Downloaded movies and TV, caches | Mirror | No | Never |

- **Keepers**: To mark a keeper, move the title from `tank/media` to a separate `tank/keepers` dataset. All downloads are replaceable by default.
- **Local redundancy**: Use a 2-drive mirror. It covers one failed drive, but not deletion, ransomware, or loss of the NAS. Later, add an external drive that is usually disconnected.
- **Cold storage**: Add S3 Glacier Deep Archive to B2. Do not replace B2, because a cold restore is slow and has a high cost.
  On 2026-12-24, the US list price was $6.95 for each TB-month on B2 [1] and $0.99 on Deep Archive [2]. We estimate $1.23 with overhead. A full cold restore takes up to 48 hours [3] and costs about $90 for each TB, mostly for the download [4].
- **`restic` limits**: Backup to Deep Archive is possible, but automatic restore is early alpha [5]. Do not run `prune` on a cold repository.
- **Multi-region**: Do not use it. It does not cover the loss of the account or provider, and the cold copy costs less.

Before the owner depends on the cold copy, test `restic` with Deep Archive, Object Lock, a limited key, and the expiry rule together. This is not tested.

Sources, read on 2026-12-24:

- [1] [Backblaze: B2 pricing](https://www.backblaze.com/cloud-storage/pricing)
- [2] [AWS price list: S3 Glacier Deep Archive, `us-east-1`](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonS3GlacierDeepArchive/current/us-east-1/index.csv)
- [3] [AWS: Archive retrieval options](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html)
- [4] [AWS price list: data transfer, `us-east-1`](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AWSDataTransfer/current/us-east-1/index.csv)
- [5] [`restic` 0.20.0: FAQ, cold storage](https://github.com/restic/restic/blob/v0.20.0/doc/faq.rst)
