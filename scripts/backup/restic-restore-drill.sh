#!/usr/bin/env bash
# Run periodic restic partial restore and DB dump integrity drill (BR-07).

set -Eeuo pipefail

RESTIC_BIN="${RESTIC_BIN:-restic}"
PG_RESTORE_BIN="${PG_RESTORE_BIN:-pg_restore}"

SNAPSHOT_ID="${SNAPSHOT_ID:-latest}"
SAMPLE_INCLUDE_PATH="${SAMPLE_INCLUDE_PATH-/tank/photos/canary}"
DB_DUMP_INCLUDE_PATH="${DB_DUMP_INCLUDE_PATH:-/var/backups/db/immich.dump}"
RESTORE_TARGET_DIR="${RESTORE_TARGET_DIR:-}"
MAX_SAMPLE_BYTES="${MAX_SAMPLE_BYTES:-104857600}"

CREATED_TEMP_DIR=0

log() {
    printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"
}

die() {
    printf '[%s] ERROR: %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*" >&2
    exit 1
}

require_cmd() {
    local cmd="$1"
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: ${cmd}"
}

cleanup() {
    local exit_code=$?
    if [[ "$CREATED_TEMP_DIR" -eq 1 && -n "$RESTORE_TARGET_DIR" && -d "$RESTORE_TARGET_DIR" ]]; then
        rm -rf "$RESTORE_TARGET_DIR"
    fi
    exit "$exit_code"
}

main() {
    require_cmd "$RESTIC_BIN"
    require_cmd "$PG_RESTORE_BIN"

    if [[ -z "$SAMPLE_INCLUDE_PATH" ]]; then
        die "SAMPLE_INCLUDE_PATH must not be empty"
    fi

    if [[ ! "$MAX_SAMPLE_BYTES" =~ ^[0-9]+$ ]] || [[ "$MAX_SAMPLE_BYTES" -le 0 ]]; then
        die "MAX_SAMPLE_BYTES must be a positive integer: ${MAX_SAMPLE_BYTES}"
    fi

    if [[ -z "$RESTORE_TARGET_DIR" ]]; then
        RESTORE_TARGET_DIR="$(mktemp -d)"
        CREATED_TEMP_DIR=1
    else
        mkdir -p "$RESTORE_TARGET_DIR"
    fi

    trap cleanup EXIT

    log "Restoring sample (${SAMPLE_INCLUDE_PATH}) and DB dump (${DB_DUMP_INCLUDE_PATH}) from snapshot ${SNAPSHOT_ID}"
    "$RESTIC_BIN" restore "$SNAPSHOT_ID" \
        --target "$RESTORE_TARGET_DIR" \
        --include "$SAMPLE_INCLUDE_PATH" \
        --include "$DB_DUMP_INCLUDE_PATH"

    local rel_dump_path="${DB_DUMP_INCLUDE_PATH#/}"
    local restored_dump="${RESTORE_TARGET_DIR}/${rel_dump_path}"

    if [[ ! -s "$restored_dump" ]]; then
        die "Restored DB dump is missing or empty: ${restored_dump}"
    fi

    log "Verifying restored DB dump with pg_restore --list: ${restored_dump}"
    "$PG_RESTORE_BIN" --list "$restored_dump" >/dev/null

    local rel_sample_path="${SAMPLE_INCLUDE_PATH#/}"
    local restored_sample_dir="${RESTORE_TARGET_DIR}/${rel_sample_path}"

    if [[ ! -e "$restored_sample_dir" ]]; then
        die "Restored sample path is missing: ${restored_sample_dir}"
    fi

    local sample_du sample_bytes
    sample_du="$(du -sb "$restored_sample_dir")"
    sample_bytes="${sample_du%%[[:space:]]*}"
    if (( sample_bytes > MAX_SAMPLE_BYTES )); then
        die "Restored sample (${restored_sample_dir}) exceeds size cap: ${sample_bytes} bytes > ${MAX_SAMPLE_BYTES} bytes"
    fi

    log "Restore drill succeeded for snapshot ${SNAPSHOT_ID} (${sample_bytes} sample bytes)"
}

main "$@"
