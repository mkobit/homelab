# Backup scripts

## Overview

`restic-prepare.sh` makes a verified PostgreSQL dump before a backup. `restic-restore-drill.sh` tests a partial restore. The design is in [ADR 0004](../../docs/design/0004-backups-and-volume-isolation.md).

## Interface

- `restic-prepare.sh` reads `APP_SERVICE`, `DB_NAME`, `DUMP_DIR`, `DUMP_FILE`, `PG_DUMP_LOCK_WAIT_TIMEOUT` (default `30000` ms), and `PG_DUMP_TIMEOUT` (default `300` s). [scripts/backup/restic-prepare.sh:APP_SERVICE] [scripts/backup/restic-prepare.sh:DUMP_FILE] [scripts/backup/restic-prepare.sh:PG_DUMP_LOCK_WAIT_TIMEOUT] [scripts/backup/restic-prepare.sh:PG_DUMP_TIMEOUT]
- `restic-prepare.sh` runs its arguments, if any, as a command after the dump and before it starts the service again. [scripts/backup/restic-prepare.sh:post-dump command]
- `restic-restore-drill.sh` reads `SNAPSHOT_ID`, `SAMPLE_INCLUDE_PATH`, `DB_DUMP_INCLUDE_PATH`, `RESTORE_TARGET_DIR`, and `MAX_SAMPLE_BYTES` (default 104857600). [scripts/backup/restic-restore-drill.sh:SNAPSHOT_ID] [scripts/backup/restic-restore-drill.sh:MAX_SAMPLE_BYTES]
- The environment must give `restic` its repository and password. [tests/vm-backup-restore.nix:RESTIC_REPOSITORY]
- Tests can replace the tools with `PG_DUMP_BIN`, `PG_RESTORE_BIN`, `SYSTEMCTL_BIN`, `TIMEOUT_BIN`, and `RESTIC_BIN`. [scripts/backup/restic-prepare.sh:PG_DUMP_BIN] [scripts/backup/restic-prepare.sh:TIMEOUT_BIN] [scripts/backup/restic-restore-drill.sh:RESTIC_BIN]

## Invariants

- The dump goes to a `.part` file. It replaces the final file only after `pg_restore --list` succeeds. [scripts/backup/restic-prepare.sh:PART_FILE]
- A stopped service is started again when the script exits. A failed start makes the exit status nonzero. [scripts/backup/restic-prepare.sh:cleanup_and_restart]
- The drill fails if the dump is missing, empty, or unreadable, or if the sample is missing or too large. [scripts/backup/restic-restore-drill.sh:main]
- The size cap is checked after the restore. It does not limit the download. [scripts/backup/restic-restore-drill.sh:sample_bytes]
- No module or timer in this repository runs the restore drill. The VM test and the Bats tests run it. [tests/vm-backup-restore.nix:restic-restore-drill.sh] [tests/backup.bats:DRILL_SCRIPT]

## Side effects

- The prepare script stops and starts a `systemd` service and writes the dump. [scripts/backup/restic-prepare.sh:SYSTEMCTL_BIN]
- The drill restores files. It deletes the target directory only if it made that directory. [scripts/backup/restic-restore-drill.sh:CREATED_TEMP_DIR]

## Verification

- Run: `nix develop -c bats tests/backup.bats`
- Run: `nix build .#checks.x86_64-linux.vm-backup-restore`
