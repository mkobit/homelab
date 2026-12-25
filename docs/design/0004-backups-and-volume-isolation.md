# ADR 0004: Volume isolation, alerting, and offsite backup architecture

Status: **Accepted** (`homelab-xf8.5`). The tiers, cold storage, and multi-region sections are **Proposed**.

## Context

`BR-04`–`BR-07` require power-loss-resilient local storage, data-only offsite backups (photos, documents, music, database dumps, IaC; no OS or replaceable movies/TV), storage-tier-safe operations, and periodic partial restore drills (~100 MB sample + DB dump).
Storage pool topology (2-drive mirror or multi-drive ZFS layout) remains flexible until post-Christmas procurement.

## Backup copies

There are two copies of the irreplaceable data:

1. The primary ZFS pool on the NAS.
2. One offsite `restic` repository.

This is not a 3-2-1 design, because there is no third independent copy. The owner accepted this (`homelab-fk3.11`).
ZFS snapshots and mirror disks are in the primary pool. They are not independent copies, because loss of the pool or the NAS also removes them.

[Tiers and cold storage](#tiers-local-redundancy-and-cold-storage) proposes a third copy. Until the owner approves it, this section is the design.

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

## Tiers, local redundancy, and cold storage

Status: **Proposed** (`homelab-fk3.16`). The owner must approve this section. If approved, it changes the two-copy design in "Backup copies" and the keeper rule in "Volume and backup separation".

**Recommendation**:

- Use three tiers. Put data in a tier by how difficult it is to replace, not by app.
- Use a 2-drive ZFS mirror now. Add a detached external drive later.
- Keep Backblaze B2 as the hot offsite copy. Add S3 Glacier Deep Archive as a cold copy at a second provider. Start the cold copy after the B2 backup is live and the first `BR-07` drill passes.

### Tiers

| | 1. Irreplaceable | 2. Keeper | 3. Replaceable |
| :--- | :--- | :--- | :--- |
| Examples | Photos, documents, books, music, database dumps, IaC | Video that is rare or slow to find again | Downloaded movies and TV, subtitles, thumbnails, transcodes |
| Dataset | `tank/photos`, `tank/documents`, `tank/music`, dump directory | New `tank/keepers` | `tank/media`, app caches |
| Local | Mirror and `irreplaceable` snapshots | Mirror and `media` snapshots | Mirror. Snapshots are optional |
| Hot offsite (B2) | Daily | No | No |
| Cold (Deep Archive) | Monthly | One time each year | **Never** |
| Cold retention | Keep. Review the size each year | Expires after 400 days | None |
| How data enters | Default for these datasets | A person moves the title to `tank/keepers` | Default for all downloads |
| How data leaves | A person deletes it. Old copies stay in B2 and cold storage until cleanup | A person moves it back, or does not renew it | A person deletes it at any time |

- **Mark a keeper**: Move the title from `tank/media` to `tank/keepers`. The location is the mark. There are no tags or marker files. The move is a copy and a delete, because these are two datasets.
  `tank/keepers` is not below `tank/media`, so the `BR-05` exclusion of `media` stays complete.
- **Expiry**: Each year has its own `restic` repository, for example `keepers-2027/`. An S3 Lifecycle rule deletes each object 400 days after upload.
  Each January, a person reviews `tank/keepers`, moves unwanted titles back, and uploads the rest to the new repository. If nobody does the review, the cold copy expires. The local copy stays.

### Local redundancy

| Failure | 2-drive mirror | Wider pool (RAIDZ or 3-way mirror) | Detached external drive |
| :--- | :--- | :--- | :--- |
| One drive | Yes | Yes | Yes |
| Two drives | No | RAIDZ2 or 3-way mirror only | Yes |
| Pool corruption or operator error | No | No | Yes |
| Loss of the NAS | No | No | Yes, if the drive survives |
| Deletion | Snapshots only | Snapshots only | Yes, back to the last copy |
| Ransomware with `root` on the NAS | No | No | Yes, while detached |
| Fire or theft | No | No | Only if kept in another building |
| Idle power | Worksheet budget | About 3–5 W more for each drive | 0 W while detached |

A mirror is redundancy. It is not an independent copy. The same is true for a wider pool.

- **Now**: The 2-drive mirror. It agrees with the primary case in the [hardware worksheet](../hardware-worksheet.md). A wider pool needs the 8-bay case and adds no independent copy.
- **Later**: One external drive with a `restic` repository for tier 1. Connect it each month, run the backup, and disconnect it.
  `restic` encrypts the drive and uses the same restore drill. `zfs send` to a second pool also works, but it needs separate encryption and a second procedure.

### Cold storage comparison

US list prices without tax, read on 2026-12-24. **The 1 TB example is not the size of the household data.**
The example has 1 TB (1,000 GB) in 16 MiB `restic` packs (59,605 objects), 12 months of storage, one upload, and one full restore to the home. It uses the lowest-cost retrieval tier and keeps the thawed copy for 7 days.

| Topic | Backblaze B2 (baseline) | Glacier Flexible Retrieval | Glacier Deep Archive | OVHcloud Cold Archive |
| :--- | :--- | :--- | :--- | :--- |
| Price for each TB-month | $6.95 [1] | $3.60 [2] | $0.99 [3] | $1.84 [4] |
| Minimum storage time | None [1] | 90 days [5] | 180 days [5] | 180 days [4] |
| Overhead for each object | None found | 40 KB [5] | 40 KB [5] | Not found |
| Retrieval time | Immediate | 5–12 h bulk, 3–5 h standard [6] | 48 h bulk, 12 h standard [6] | Up to 48 h [7] |
| Retrieval price for each TB | $0 | $0 bulk, $10 standard [2] | $2.50 bulk, $20 standard [3] | $9.89 [4] |
| Download price for each TB | $0 up to 3x the stored data, then $10 [1] | $90 after 100 GB each month [8] | $90 after 100 GB each month [8] | $0 [4] |
| Object Lock | Yes [19] | Yes [9] | Yes [9] | Yes [7] |
| Example: storage and upload | $83.40 | $45.21 | $15.02 | $22.03 |
| Example: one full restore | $0 | $86.37 | $90.36 | $13.30 |
| **Example: total** | **$83.40** | **$131.57** | **$105.38** | **$35.33** |

Not in the table:

- **OVHcloud** has the lowest total, but the new version is only in Paris [7], and the US price page does not list Cold Archive [10]. Look at it again if it becomes available to US customers.
- **Azure Archive** has the same storage price as Deep Archive ($0.99) [11]. The example total is about $141. `restic` cannot select the Archive tier [12].
- **Google Cloud Archive** has a 365-day minimum, a $0.05/GiB retrieval price, and a $0.12/GiB download price [13]. The example total is about $178.
- **Scaleway Glacier** costs about €2.46 for each TB-month, plus €9 for each TB restored [14]. It stores the data in Paris.

Deep Archive is the best cold option for a copy that we do not expect to read. Its restore is slow and costs about $90 for each TB, but it is necessary only if the NAS and B2 are both lost.

### `restic` with cold storage

The flake has `restic` 0.20.0. Its documents say that `restic` does not natively support cold storage [15].

- **Backup works**: With `-o s3.storage-class=DEEP_ARCHIVE`, only data packs go to Deep Archive. The index, snapshots, locks, and tree data stay in S3 Standard [15][16]. A usual backup does not read the cold packs.
- **Restore is experimental**: `RESTIC_FEATURES=s3-restore` with `-o s3.enable-restore=1` thaws the packs. The documents call it early alpha [15].
  Do not depend on it. The fallback is a bulk S3 restore request for the packs, and then a usual `restic restore`.
- **Prune is a poor fit**: It reads and writes packs again, and a pack deleted before 180 days is still billed for 180 days. Do not run `prune` on a cold repository.
  When the tier 1 cold repository is much larger than the live data, start a new one and let the old one expire.
- **Check**: Run the usual `restic check`, which reads only the metadata. Do not use `--read-data` on all data.
- **Drill (`BR-07`)**: Keep the regular drill on B2. Do one cold drill each year with a ~100 MB sample. If the sample is in 100 packs, the retrieval costs about $0.04 and takes about 12 hours.
- **Alternatives**: Do not store `zfs send` streams as files. One damaged byte can make the full stream unusable [17], and a partial restore is not possible.
  `age`-encrypted archive bundles are simple, but each change needs a new bundle, and a sample restore must read a full bundle. Keep them as the fallback if `restic` fails the cold drill.

### Cold copy design

- Run a second `restic` job on the NAS from the same ZFS snapshot. Do not copy the B2 repository, because a copy can also carry its damage.
- Use one S3 bucket in a separate AWS account, with a separate `restic` password. Turn on Object Lock (Governance mode) for 180 days. This is the same as the minimum billed time, so the lock adds no storage cost.
- Give the NAS a key that can read, list, and write, and can delete only below `locks/`. Keep the admin key off the NAS.
- This copy also covers the loss of the B2 account or provider.

### Cost and size

For *A* TB in tier 1 and *K* TB in tier 2:

- Monthly cost = `$6.95 × A + $1.23 × (A + K)`. The $1.23 includes object overhead and an assumed 1% of metadata in S3 Standard.
- One full cold restore costs about $90 for each TB.

| Tier 1 size (example) | B2 each month | Added cold copy each month | If cold replaces B2: saving each month |
| :--- | :--- | :--- | :--- |
| 0.1 TB | $0.70 | $0.12 | $0.57 |
| 1 TB | $6.95 | $1.23 | $5.72 |
| 5 TB | $34.75 | $6.17 | $28.58 |

- **As a replacement for B2**, cold storage is not worth it at small sizes. It saves $5 each month only above about 0.9 TB, and one full restore uses about 16 months of savings. It also makes the regular `BR-07` drill slow. Do not replace B2 for tier 1.
- **As an added copy**, it is worth it at any size for the second provider. The money is small. The real cost is one more account, key, and drill.
- **For keepers**, use cold storage only. B2 costs about six times as much, and the data is not irreplaceable.

### Decisions for the owner

1. Approve the three tiers? **Recommended: yes.** Music stays in tier 1, as `BR-05` says.
2. Add Deep Archive as a cold copy of tier 1, after the first B2 drill? **Recommended: yes.** This replaces the two-copy decision in `homelab-fk3.11`.
3. Put keepers in cold storage with a yearly renewal and a 400-day expiry? **Recommended: yes, but only when a real keeper exists.**
4. Add a detached external drive later? **Recommended: yes, after the mirror is in service.**
5. Accept a restore of up to 48 hours and about $90 for each TB if the NAS and B2 are both lost? **Recommended: yes.**

### Module changes after approval

- `modules/storage-zfs.nix` and `config/sanoid/sanoid.conf`: Add `keepers` with the `media` snapshot template.
- `modules/jellyfin.nix`: Add a read-only path for keepers.
- `modules/backups.nix`: Add an optional monthly cold job with its own repository, secrets, and storage class. It must use the same staging as the B2 job, and the two jobs must not run at the same time. Keep `pruneOpts` empty.
- `modules/backups.nix`: Add an assertion that no backup job includes `tank/media`, and that only the keeper job includes `tank/keepers`.
- Outside Nix: the S3 bucket, key policy, Object Lock, and Lifecycle rules. The owner creates the account.

### Not verified

- `restic` with Deep Archive, Object Lock, and the limited key together. Test this before the owner depends on it.
- The Lifecycle rule in a bucket with Object Lock. Such a bucket has versioning, so the rule must also delete noncurrent versions. A locked version does not expire before its lock ends [18].
- The 1% metadata assumption. Measure it on the B2 repository.
- If OVHcloud accepts US customers for Cold Archive.
- If Scaleway has a minimum storage time. Its price page does not state one.
- Prices use 1 TB = 1,000 GB. A provider that bills in GiB can cost up to 7% less.

## Multi-region offsite storage

Status: **Proposed** (`homelab-fk3.12`, updated by `homelab-fk3.16`).

**Recommendation**: Do not use multi-region. Use one B2 region.
A second region at one provider covers a region failure. It does not cover account loss, account compromise, billing failure, or provider failure. Replication can also copy bad data.
On B2, a second region costs $6.95 more for each TB-month [1]. The cold copy above costs less and covers the loss of the provider.
If the owner does not approve the cold copy, the design stays at one B2 region and two copies.

## Sources for the proposed sections

All sources were read on 2026-12-24.

- [1] [Backblaze: B2 pricing](https://www.backblaze.com/cloud-storage/pricing)
- [2] [AWS price list: S3, `us-east-1`](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonS3/current/us-east-1/index.csv)
- [3] [AWS price list: S3 Glacier Deep Archive, `us-east-1`](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonS3GlacierDeepArchive/current/us-east-1/index.csv)
- [4] [OVHcloud: Public Cloud prices, international site](https://www.ovhcloud.com/en/public-cloud/prices/)
- [5] [AWS: S3 Glacier storage classes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/glacier-storage-classes.html)
- [6] [AWS: Archive retrieval options](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html)
- [7] [OVHcloud: Cold Archive FAQ](https://docs.ovhcloud.com/en/guides/storage-and-backup/object-storage/cold-archive-faq)
- [8] [AWS price list: data transfer, `us-east-1`](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AWSDataTransfer/current/us-east-1/index.csv)
- [9] [AWS: S3 Object Lock](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html)
- [10] [OVHcloud US: Public Cloud prices](https://us.ovhcloud.com/public-cloud/prices/)
- [11] [Azure Retail Prices API](https://prices.azure.com/api/retail/prices), Blob Storage Archive LRS and bandwidth, `eastus`
- [12] [`restic` 0.20.0: Preparing a new repository](https://github.com/restic/restic/blob/v0.20.0/doc/030_preparing_a_new_repo.rst)
- [13] [Google Cloud Storage pricing](https://cloud.google.com/storage/pricing)
- [14] Scaleway: [Storage pricing](https://www.scaleway.com/en/pricing/storage/) and [Object Storage FAQ](https://github.com/scaleway/docs-content/blob/main/pages/object-storage/faq.mdx)
- [15] [`restic` 0.20.0: FAQ, cold storage](https://github.com/restic/restic/blob/v0.20.0/doc/faq.rst)
- [16] [`restic` 0.20.0: S3 backend source](https://github.com/restic/restic/blob/v0.20.0/internal/backend/s3/s3.go)
- [17] [OpenZFS: Send and receive](https://openzfs.github.io/openzfs-docs/Basic%20Concepts/Operations/Send%20and%20Receive.html)
- [18] [AWS: Object Lock and S3 Lifecycle](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock-managing.html)
- [19] [Backblaze: Object Lock](https://www.backblaze.com/docs/cloud-storage-object-lock)
