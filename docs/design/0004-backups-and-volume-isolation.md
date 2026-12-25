# ADR 0004: Volume isolation, alerting, and offsite backup architecture

Status: **Accepted** (`homelab-xf8.5`)

## Context

`BR-04`–`BR-07` require power-loss-resilient local storage, data-only offsite backups (photos, documents, music, database dumps, IaC; no OS or replaceable movies/TV), storage-tier-safe operations, and periodic partial restore drills (~100 MB sample + DB dump).
Storage pool topology (2-drive mirror or multi-drive ZFS layout) remains flexible until post-Christmas procurement.

## Backup copies

There are two copies of the irreplaceable data:

1. The primary ZFS pool on the NAS.
2. One offsite `restic` repository.

This is not a 3-2-1 design, because there is no third independent copy. The owner accepted this (`homelab-fk3.11`).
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

## Multi-region offsite storage

Status: **Proposed**. The owner must approve this recommendation (`homelab-fk3.12`).

**Recommendation**: Defer. Use one Backblaze B2 region now.
Look at this again after the offsite backup is live and the first `BR-07` restore drill passes. Then add a copy only if the owner wants cover for the loss of the NAS and the offsite repository at the same time.
In that case, compare a second provider first. It costs about the same as a second region and also covers provider and account failures.

### Limits of multi-region

- Multi-region covers the loss of one provider region.
- Multi-region at one provider does **not** cover account loss, account compromise, billing failure, or provider failure. B2 needs a second account for a second region, but the provider and the owner are the same.
- Replication copies each new object. If `restic` writes bad data, the replica also gets the bad data. Replication does not replace `restic check` or the `BR-07` drill.

### Comparison

Prices are US list prices, read on 2026-12-24. The example is a 1 TB repository. It is not the size of the household data.
The example does not include tax, request, retrieval, or download charges.

| Topic | Backblaze B2 | Wasabi | AWS S3 Standard-IA |
| :--- | :--- | :--- | :--- |
| Replication | To a bucket in a second account in the other region [1] | To a region on the same continent [4] | To a bucket in another region [6] |
| Price for each TB-month | $6.95 [2] | From $7.99, with a 1 TB minimum and a 90-day minimum [5] | $12.50 [8] |
| Example: one region, then two | $6.95, then $13.90 each month. No replication or egress fee [1] | $7.99, then $15.98 each month | $12.50, then $25.00 each month, plus $10 one time for transfer between `us-east-1` and `us-east-2` [8] |
| Object Lock on the replica | Works. Enable it on both buckets [1] | Works. The destination bucket sets the mode [4] | Works. The retention data is replicated [6][7] |
| Deletes and hides | Not replicated [1] | Not replicated, unless "Sync deleted objects" is on [4][9] | Version deletes are not replicated. Delete markers are optional [6] |

### Effects on this design with B2

- **Append-only NAS key**: No change. B2 replicates the files with its own keys [1][3]. Do not put a key for the replica on the NAS.
- **Object Lock order**: Enable Object Lock before replication. B2 cannot enable it on a bucket that is already a replication source [10].
  Default retention on the replica starts at the source upload time, not at the replication time [1].
- **Prune**: `restic forget --prune` on the source does not remove data from the replica, so the replica grows.
  The trusted workstation must also remove the old objects from the replica, with a separate admin key and after the lock ends.
  Do not run an independent `prune` on an active replica. Later replicated index files can refer to packs that this `prune` removed. This is our conclusion from the `restic` design. It is not tested.
- **Restore**: The replica has the same object names and the same `restic` password, so `restic` can open the replica bucket directly. This is not tested.
  B2 does not guarantee the replication order for existing files [1]. Run `restic check` on the replica before you use it.

### Not verified

- If B2 copies the retention date of each file to the replica. B2 requires retention permissions on the replication keys [3], but the documents do not state the result.
- If a synchronized delete in Wasabi waits for, or fails on, a locked object.
- If the Wasabi and AWS alternatives work with an append-only `restic` key. We did not test them.

### Sources

All sources were read on 2026-12-24.

- [1] [Backblaze: Cloud Replication](https://www.backblaze.com/docs/cloud-storage-cloud-replication)
- [2] [Backblaze: B2 pricing](https://www.backblaze.com/cloud-storage/pricing)
- [3] [Backblaze: Replication rules and key permissions](https://www.backblaze.com/docs/cloud-storage-create-a-cloud-replication-rule-with-the-native-api)
- [4] Wasabi: [Object replication](https://docs.wasabi.com/docs/bucket-replication) and [replication FAQ](https://docs.wasabi.com/docs/faqs-for-object-replication)
- [5] [Wasabi: Pricing](https://wasabi.com/pricing)
- [6] [AWS: What S3 replicates](https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication-what-is-isnot-replicated.html)
- [7] [AWS: Object Lock with replication](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock-managing.html)
- [8] AWS price lists for `us-east-1`: [S3](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonS3/current/us-east-1/index.csv) and [data transfer](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AWSDataTransfer/current/us-east-1/index.csv)
- [9] [Wasabi: Replication in the same account](https://docs.wasabi.com/docs/object-replication-in-the-same-account)
- [10] [Backblaze: Object Lock](https://www.backblaze.com/docs/cloud-storage-object-lock)
