#!/usr/bin/env bash
# Prepare atomic PostgreSQL dump before offsite restic backup (BR-04, BR-05).

set -Eeuo pipefail

PG_DUMP_BIN="${PG_DUMP_BIN:-pg_dump}"
PG_RESTORE_BIN="${PG_RESTORE_BIN:-pg_restore}"
PODMAN_BIN="${PODMAN_BIN:-podman}"
SYSTEMCTL_BIN="${SYSTEMCTL_BIN:-systemctl}"
TIMEOUT_BIN="${TIMEOUT_BIN:-timeout}"

APP_SERVICE="${APP_SERVICE:-immich-server}"
DB_CONTAINER="${DB_CONTAINER:-}"
DB_USER="${DB_USER:-immich}"
DB_NAME="${DB_NAME:-immich}"
DUMP_DIR="${DUMP_DIR:-/var/backups/db}"
DUMP_FILE="${DUMP_FILE:-${DUMP_DIR}/immich.dump}"
PART_FILE="${DUMP_FILE}.part"
PG_DUMP_LOCK_WAIT_TIMEOUT="${PG_DUMP_LOCK_WAIT_TIMEOUT:-30000}"
PG_DUMP_TIMEOUT="${PG_DUMP_TIMEOUT:-300}"

SERVICE_STOPPED=0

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

cleanup_and_restart() {
    local exit_code=$?

    if [[ -e "$PART_FILE" ]]; then
        rm -f "$PART_FILE"
    fi

    if [[ "$SERVICE_STOPPED" -eq 1 ]]; then
        log "Restarting service: ${APP_SERVICE}"
        if ! "$SYSTEMCTL_BIN" start "$APP_SERVICE"; then
            printf '[%s] ERROR: Failed to restart service: %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$APP_SERVICE" >&2
            if [[ "$exit_code" -eq 0 ]]; then
                exit_code=1
            fi
        fi
    fi

    exit "$exit_code"
}

main() {
    # Dumps contain credential hashes; restrict new files even outside the systemd unit.
    umask 077

    if [[ -n "$DB_CONTAINER" ]]; then
        require_cmd "$PODMAN_BIN"
    else
        require_cmd "$PG_DUMP_BIN"
        require_cmd "$PG_RESTORE_BIN"
    fi
    require_cmd "$SYSTEMCTL_BIN"
    require_cmd "$TIMEOUT_BIN"

    if ! [[ "$PG_DUMP_LOCK_WAIT_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
        die "PG_DUMP_LOCK_WAIT_TIMEOUT must be a positive integer in milliseconds: ${PG_DUMP_LOCK_WAIT_TIMEOUT}"
    fi
    if ! [[ "$PG_DUMP_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
        die "PG_DUMP_TIMEOUT must be a positive integer in seconds: ${PG_DUMP_TIMEOUT}"
    fi

    mkdir -p "$DUMP_DIR"
    rm -f "$PART_FILE"

    trap cleanup_and_restart EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT

    log "Stopping service: ${APP_SERVICE}"
    "$SYSTEMCTL_BIN" stop "$APP_SERVICE"
    SERVICE_STOPPED=1

    log "Dumping database ${DB_NAME} to ${PART_FILE} (lock wait timeout: ${PG_DUMP_LOCK_WAIT_TIMEOUT}ms, timeout: ${PG_DUMP_TIMEOUT}s)"
    if [[ -n "$DB_CONTAINER" ]]; then
        "$TIMEOUT_BIN" --kill-after=10 "$PG_DUMP_TIMEOUT" \
            "$PODMAN_BIN" exec "$DB_CONTAINER" pg_dump -Fc -U "$DB_USER" "$DB_NAME" --lock-wait-timeout="$PG_DUMP_LOCK_WAIT_TIMEOUT" >"$PART_FILE"
    else
        "$TIMEOUT_BIN" --kill-after=10 "$PG_DUMP_TIMEOUT" \
            "$PG_DUMP_BIN" -Fc --lock-wait-timeout="$PG_DUMP_LOCK_WAIT_TIMEOUT" -f "$PART_FILE" "$DB_NAME"
    fi

    log "Verifying dump integrity with pg_restore --list"
    if [[ -n "$DB_CONTAINER" ]]; then
        "$PODMAN_BIN" exec -i "$DB_CONTAINER" pg_restore --list <"$PART_FILE" >/dev/null
    else
        "$PG_RESTORE_BIN" --list "$PART_FILE" >/dev/null
    fi

    log "Moving verified dump into place: ${DUMP_FILE}"
    mv -f "$PART_FILE" "$DUMP_FILE"

    # Run the optional command from the arguments while the service is still stopped.
    if [[ $# -gt 0 ]]; then
        log "Running post-dump command: $1"
        "$@"
    fi

    log "Backup preparation complete"
}

main "$@"
