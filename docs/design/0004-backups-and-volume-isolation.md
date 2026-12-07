# ADR 0004: Volume isolation and 3-2-1 backup architecture

Status: **Proposed** (`homelab-xf8.5`)

## Context

`BR-04`–`BR-07` require power-loss-resilient local storage, data-only offsite backups (photos, documents, music, database dumps, IaC; no OS or replaceable movies/TV), storage-tier-safe operations, and periodic partial restore drills (~100MB sample + DB dump).

## Volume and dataset isolation

Each service and data domain maps to a dedicated ZFS dataset or NVMe state path:

- **App containers**: Mount only their own dataset (e.g. Immich mounts `tank/photos` RW; Jellyfin mounts `tank/media/video`; torrent client mounts `tank/media/downloads`). Containers cannot read or mutate sibling app volumes.
- **Local snapshots (`sanoid`)**: Takes atomic, read-only ZFS snapshots (`@hourly`, `@daily`, `@weekly`) at the filesystem layer with zero duplicate space until blocks change.
- **Backup reader (`restic`)**: Reads only from **read-only** ZFS snapshots (`.zfs/snapshot/...` or `:ro` mounts) and nightly `pg_dump` exports. The backup process has zero write access to live app volumes.

## Offsite backup format and partial restores

- **Format**: `restic` splits files into encrypted, deduplicated, content-addressed pack chunks (~16MB) with incremental snapshot manifests—neither a single monolithic `.zip` nor unencrypted 1:1 files.
- **Excluded**: OS images, Nix store/build artifacts, container images, and replaceable movies/TV libraries (rebuilt from Git).
- **Partial restore (`BR-07`)**: `restic restore <snapshot> --include <path> --target <scratch>` downloads only the specific chunks needed for a ~100MB sample and DB dump.
- **Storage tier**: **Backblaze B2** (or S3 Instant Retrieval) supports immediate partial restores and `restic forget --prune` without Glacier Deep Archive's 180-day early-deletion fees or 12–48h thaw delays. (An offline external USB HDD rotated offsite is an optional physical 3-2-1 alternative.)
