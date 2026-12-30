#!/usr/bin/env bats

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    MOCK_BIN="${TEST_TMPDIR}/bin"
    DUMP_DIR="${TEST_TMPDIR}/dumps"
    RESTORE_DIR="${TEST_TMPDIR}/restore"
    CALLS_LOG="${TEST_TMPDIR}/calls.log"

    mkdir -p "$MOCK_BIN" "$DUMP_DIR" "$RESTORE_DIR"
    touch "$CALLS_LOG"

    export PREPARE_SCRIPT="${BATS_TEST_DIRNAME}/../scripts/backup/restic-prepare.sh"
    export DRILL_SCRIPT="${BATS_TEST_DIRNAME}/../scripts/backup/restic-restore-drill.sh"
    export CALLS_LOG
    export DUMP_DIR
    export DUMP_FILE="${DUMP_DIR}/immich.dump"
    export RESTORE_TARGET_DIR="$RESTORE_DIR"

    cat > "${MOCK_BIN}/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$CALLS_LOG"
EOF
    chmod +x "${MOCK_BIN}/systemctl"

    cat > "${MOCK_BIN}/pg_dump" << 'EOF'
#!/usr/bin/env bash
printf 'pg_dump %s\n' "$*" >> "$CALLS_LOG"
part_file=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -f)
            part_file="$2"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done
if [[ -n "$part_file" ]]; then
    printf 'partial-dump-data\n' > "$part_file"
fi
if [[ "${MOCK_PG_DUMP_SLEEP:-0}" -gt 0 ]]; then
    sleep "$MOCK_PG_DUMP_SLEEP"
fi
if [[ "${MOCK_PG_DUMP_FAIL:-0}" -eq 1 ]]; then
    exit 1
fi
EOF
    chmod +x "${MOCK_BIN}/pg_dump"

    cat > "${MOCK_BIN}/pg_restore" << 'EOF'
#!/usr/bin/env bash
printf 'pg_restore %s\n' "$*" >> "$CALLS_LOG"
if [[ "${MOCK_PG_RESTORE_FAIL:-0}" -eq 1 ]]; then
    exit 1
fi
printf '1; 0 0 TABLE public test\n'
EOF
    chmod +x "${MOCK_BIN}/pg_restore"

    cat > "${MOCK_BIN}/restic" << 'EOF'
#!/usr/bin/env bash
printf 'restic %s\n' "$*" >> "$CALLS_LOG"
target=""
sample_include=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --target)
            target="$2"
            shift 2
            ;;
        --include)
            if [[ -z "$sample_include" ]]; then
                sample_include="$2"
            fi
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done
if [[ "${MOCK_RESTIC_FAIL:-0}" -eq 1 ]]; then
    exit 1
fi
if [[ -n "$target" ]]; then
    sample_dir="${target}/${sample_include#/}"
    mkdir -p "$sample_dir"
    printf 'sample-image-bytes\n' > "${sample_dir}/sample.jpg"
    if [[ "${MOCK_RESTIC_OMIT_DUMP:-0}" -ne 1 ]]; then
        mkdir -p "${target}/var/backups/db"
        printf 'pg-custom-dump-bytes\n' > "${target}/var/backups/db/immich.dump"
    fi
fi
EOF
    chmod +x "${MOCK_BIN}/restic"

    export PG_DUMP_BIN="${MOCK_BIN}/pg_dump"
    export PG_RESTORE_BIN="${MOCK_BIN}/pg_restore"
    export SYSTEMCTL_BIN="${MOCK_BIN}/systemctl"
    export RESTIC_BIN="${MOCK_BIN}/restic"
}

teardown() {
    rm -rf "$TEST_TMPDIR"
}

@test "restic-prepare.sh succeeds, verifies dump, moves atomically, and restarts service" {
    run "$PREPARE_SCRIPT"
    [ "$status" -eq 0 ]
    [ -f "$DUMP_FILE" ]
    [ ! -e "${DUMP_FILE}.part" ]

    grep -Fxq "systemctl stop immich-server" "$CALLS_LOG"
    grep -Fxq "systemctl start immich-server" "$CALLS_LOG"
    grep -q "^pg_dump -Fc --lock-wait-timeout=30000 -f ${DUMP_FILE}\.part " "$CALLS_LOG"
    grep -Fxq "pg_restore --list ${DUMP_FILE}.part" "$CALLS_LOG"
}

@test "restic-prepare.sh forwards custom PG_DUMP_LOCK_WAIT_TIMEOUT to pg_dump" {
    PG_DUMP_LOCK_WAIT_TIMEOUT=5000 run "$PREPARE_SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "^pg_dump -Fc --lock-wait-timeout=5000 -f ${DUMP_FILE}\.part " "$CALLS_LOG"
}

@test "restic-prepare.sh rejects invalid timeout values before stopping the service" {
    PG_DUMP_LOCK_WAIT_TIMEOUT=0 run "$PREPARE_SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"PG_DUMP_LOCK_WAIT_TIMEOUT"* ]]
    ! grep -q "systemctl stop" "$CALLS_LOG"

    PG_DUMP_TIMEOUT=0 run "$PREPARE_SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"PG_DUMP_TIMEOUT"* ]]
    ! grep -q "systemctl stop" "$CALLS_LOG"
}

@test "restic-prepare.sh terminates hung pg_dump, cleans .part, and restarts service" {
    PG_DUMP_TIMEOUT=1 MOCK_PG_DUMP_SLEEP=5 run "$PREPARE_SCRIPT"
    [ "$status" -eq 124 ]
    [ ! -e "${DUMP_FILE}.part" ]
    [ ! -e "$DUMP_FILE" ]

    grep -Fxq "systemctl stop immich-server" "$CALLS_LOG"
    grep -Fxq "systemctl start immich-server" "$CALLS_LOG"
}

@test "restic-prepare.sh cleans .part and restarts service when pg_dump fails" {
    MOCK_PG_DUMP_FAIL=1 run "$PREPARE_SCRIPT"
    [ "$status" -ne 0 ]
    [ ! -e "${DUMP_FILE}.part" ]
    [ ! -e "$DUMP_FILE" ]

    grep -Fxq "systemctl stop immich-server" "$CALLS_LOG"
    grep -Fxq "systemctl start immich-server" "$CALLS_LOG"
}

@test "restic-prepare.sh aborts before mv, cleans .part, and restarts service when pg_restore fails" {
    MOCK_PG_RESTORE_FAIL=1 run "$PREPARE_SCRIPT"
    [ "$status" -ne 0 ]
    [ ! -e "${DUMP_FILE}.part" ]
    [ ! -e "$DUMP_FILE" ]

    grep -Fxq "systemctl stop immich-server" "$CALLS_LOG"
    grep -Fxq "systemctl start immich-server" "$CALLS_LOG"
}

@test "restic-restore-drill.sh succeeds when sample files and valid DB dump are restored" {
    run "$DRILL_SCRIPT"
    [ "$status" -eq 0 ]
    [ -f "${RESTORE_DIR}/tank/photos/canary/sample.jpg" ]
    [ -f "${RESTORE_DIR}/var/backups/db/immich.dump" ]
    grep -Fq -- "--include /tank/photos/canary" "$CALLS_LOG"
    grep -Fxq "pg_restore --list ${RESTORE_DIR}/var/backups/db/immich.dump" "$CALLS_LOG"
}

@test "restic-restore-drill.sh fails when SAMPLE_INCLUDE_PATH is empty" {
    SAMPLE_INCLUDE_PATH="" run "$DRILL_SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"must not be empty"* ]]
}

@test "restic-restore-drill.sh fails when restored sample exceeds MAX_SAMPLE_BYTES" {
    MAX_SAMPLE_BYTES=5 run "$DRILL_SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"exceeds size cap"* ]]
}

@test "restic-restore-drill.sh fails when restored DB dump is missing" {
    MOCK_RESTIC_OMIT_DUMP=1 run "$DRILL_SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"missing or empty"* ]]
}

@test "restic-restore-drill.sh fails when restored DB dump is corrupt" {
    MOCK_PG_RESTORE_FAIL=1 run "$DRILL_SCRIPT"
    [ "$status" -ne 0 ]
}
