#!/usr/bin/env bats
# Behaviour tests for scripts/deploy.sh and scripts/deploy-rollback.sh.
# Everything is synthetic: nix, nixos-rebuild and ssh are stubs, and the fake host is
# a set of files. No test opens a network connection.

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    export MOCK_BIN="${TEST_TMPDIR}/bin"
    export HOST_BIN="${TEST_TMPDIR}/hostbin"
    export STATE="${TEST_TMPDIR}/state"
    export CALLS="${TEST_TMPDIR}/calls.log"
    mkdir -p "$MOCK_BIN" "$HOST_BIN" "$STATE/units"
    touch "$CALLS" "$STATE/failed"

    DEPLOY="${BATS_TEST_DIRNAME}/../scripts/deploy.sh"
    ROLLBACK="${BATS_TEST_DIRNAME}/../scripts/deploy-rollback.sh"

    hash32="0123456789abcdfghijklmnpqrsvwxyz"
    export OLD="/nix/store/${hash32}-nixos-system-nas-old"
    export NEW="/nix/store/${hash32}-nixos-system-nas-new"
    export SOURCE="/nix/store/${hash32}-source"
    echo "$OLD" >"$STATE/current"
    echo "$OLD" >"$STATE/profile"
    echo nas >"$STATE/hostname"

    export HOMELAB_DEPLOY_RETRY_DELAY=0
    unset CI GITHUB_ACTIONS

    stub "$MOCK_BIN/nix" <<'STUB'
echo "nix $*" >>"$CALLS"
case "$1 $2" in
"flake metadata") printf '{"path":"%s","locked":{}}\n' "$SOURCE" ;;
"eval --raw")
    [[ -e "$STATE/eval-fails" ]] && exit 1
    case "$*" in *hostName) printf nas ;; *) printf '/nix/store/x.drv' ;; esac ;;
"build --no-link") [[ -e "$STATE/build-fails" ]] && exit 1; echo "$NEW" ;;
"copy --to") [[ ! -e "$STATE/copy-fails" ]] ;;
*) exit 64 ;;
esac
STUB
    stub "$MOCK_BIN/nixos-rebuild" <<'STUB'
echo "nixos-rebuild $*" >>"$CALLS"
[[ -e "$STATE/$1-fails" ]] && exit 4
echo "$NEW" >"$STATE/current"
[[ "$1" == switch ]] && echo "$NEW" >"$STATE/profile"
[[ -e "$STATE/$1-breaks-network" ]] && touch "$STATE/unreachable"
[[ -e "$STATE/$1-breaks-unit" ]] && echo "immich.service loaded failed failed" >"$STATE/failed"
[[ -e "$STATE/$1-stops-tailscaled" ]] && touch "$STATE/tailscaled-down"
exit 0
STUB
    # The fake ssh runs the remote command against the fake host tools.
    stub "$MOCK_BIN/ssh" <<'STUB'
command="${*: -1}"
echo "ssh $command" >>"$CALLS"
echo "$*" >>"$STATE/ssh-args"
[[ -e "$STATE/unreachable" ]] && exit 255
PATH="$HOST_BIN:$PATH" bash -c "$command"
STUB
    stub "$HOST_BIN/readlink" <<'STUB'
case "$2" in
/run/current-system) cat "$STATE/current" ;;
*) cat "$STATE/profile" ;;
esac
STUB
    stub "$HOST_BIN/hostname" <<'STUB'
cat "$STATE/hostname"
STUB
    stub "$HOST_BIN/sudo" <<'STUB'
[[ -e "$STATE/no-sudo" ]] && exit 1
shift
exec "$@"
STUB
    stub "$HOST_BIN/install" <<'STUB'
cat >"$STATE/installed-rollback"
STUB
    stub "$HOST_BIN/systemd-run" <<'STUB'
[[ -e "$STATE/arm-fails" ]] && exit 1
for arg in "$@"; do
    [[ "$arg" == --unit=* ]] && touch "$STATE/units/${arg#--unit=}.timer"
done
exit 0
STUB
    stub "$HOST_BIN/systemctl" <<'STUB'
case "$1" in
list-units) cat "$STATE/failed" ;;
is-active)
    unit="$3"
    [[ "$unit" == tailscaled.service ]] && { [[ ! -e "$STATE/tailscaled-down" ]]; exit; }
    [[ -e "$STATE/units/$unit" ]] ;;
stop) [[ -e "$STATE/stop-fails" ]] && exit 1; rm -f "$STATE/units/$2" ;;
*) exit 64 ;;
esac
STUB
    export PATH="$MOCK_BIN:$PATH"
}

teardown() {
    rm -rf "$TEST_TMPDIR"
}

stub() {
    { echo '#!/usr/bin/env bash'; cat; } >"$1"
    chmod +x "$1"
}

# Confirm both prompts unless the test passes other input.
deploy() {
    local input="${1-$'nas\nswitch\n'}"
    run bash "$DEPLOY" --flake /srv/operator#nas --host deploy@nas.example.ts.net <<<"$input"
}

refute() { if "$@"; then return 1; fi; }
called() { grep -qF -- "$1" "$CALLS"; }
timer_armed() { compgen -G "$STATE/units/*.timer" >/dev/null; }
line_of() { grep -nF -- "$1" "$CALLS" | head -n1 | cut -d: -f1; }

# The host was never changed: no copy, no timer, no activation.
assert_untouched() {
    [ "$status" -ne 0 ]
    refute called "nix copy"
    refute called "systemd-run"
    refute called "nixos-rebuild"
}

assert_left_for_rollback() {
    [ "$status" -ne 0 ]
    [[ "$output" == *"rollback timer stays armed"* ]]
    refute called "systemctl stop homelab-deploy-rollback-switch.timer"
}

@test "success runs test before switch and leaves no timer" {
    deploy
    [ "$status" -eq 0 ]
    [ "$(cat "$STATE/profile")" = "$NEW" ]
    refute timer_armed
    [ "$(line_of 'nix copy')" -lt "$(line_of 'systemd-run')" ]
    [ "$(line_of 'systemd-run')" -lt "$(line_of 'nixos-rebuild test')" ]
    [ "$(line_of 'nixos-rebuild test')" -lt "$(line_of 'nixos-rebuild switch')" ]
    cmp "$STATE/installed-rollback" "$ROLLBACK"
}

@test "activation uses the pinned source, the tailnet host and sudo" {
    deploy
    called "nixos-rebuild test --flake path:${SOURCE}#nas --target-host deploy@nas.example.ts.net --sudo"
    called "nixos-rebuild switch --flake path:${SOURCE}#nas --target-host deploy@nas.example.ts.net --sudo"
}

@test "a Tailscale IPv4 address is accepted" {
    run bash "$DEPLOY" --flake /srv/operator#nas --host deploy@100.101.102.103 <<<$'nas\nswitch\n'
    [ "$status" -eq 0 ]
}

@test "every SSH connection to the host is new" {
    deploy
    [ "$status" -eq 0 ]
    total="$(wc -l <"$STATE/ssh-args")"
    [ "$total" -gt 0 ]
    [ "$(grep -c 'ControlMaster=no -o ControlPath=none' "$STATE/ssh-args")" -eq "$total" ]
}

@test "preflight only builds and never contacts the host, even in CI" {
    CI=true run bash "$DEPLOY" --flake /srv/operator#nas --preflight-only
    [ "$status" -eq 0 ]
    called "system.build.homelabProduction"
    refute called "ssh "
}

@test "unsafe targets and arguments are rejected before anything runs" {
    for host in root@nas.example.ts.net deploy@192.168.1.10 deploy@nas deploy@nas.local \
        deploy@100.200.0.1 deploy@nas.ts.net.example.com '-oProxyCommand=x@a.ts.net'; do
        run bash "$DEPLOY" --flake /srv/operator#nas --host "$host" </dev/null
        [ "$status" -ne 0 ]
    done
    for args in "--flake /srv/operator" "--flake -x#nas" "--flake a#nas --rollback-after 10" "--bogus"; do
        # shellcheck disable=SC2086
        run bash "$DEPLOY" $args --host deploy@nas.example.ts.net </dev/null
        [ "$status" -ne 0 ]
    done
    [ ! -s "$CALLS" ]
}

@test "live deployment is rejected in CI" {
    CI=true deploy
    [ "$status" -ne 0 ]
    [ ! -s "$CALLS" ]
}

@test "a failed production assertion stops before host contact" {
    touch "$STATE/eval-fails"
    deploy
    assert_untouched
    refute called "ssh "
}

@test "a failed build stops before host contact" {
    touch "$STATE/build-fails"
    deploy
    assert_untouched
    refute called "ssh "
}

@test "an unreachable host is rejected" {
    touch "$STATE/unreachable"
    deploy
    assert_untouched
}

@test "the wrong host is rejected" {
    echo laptop >"$STATE/hostname"
    deploy
    assert_untouched
}

@test "a host without passwordless sudo is rejected" {
    touch "$STATE/no-sudo"
    deploy
    assert_untouched
}

@test "a host left in an unconfirmed test state is rejected" {
    echo "$NEW" >"$STATE/current"
    deploy
    assert_untouched
}

@test "a pending rollback from an earlier run is rejected" {
    touch "$STATE/units/homelab-deploy-rollback-switch.timer"
    deploy
    assert_untouched
}

@test "a wrong or missing confirmation changes nothing" {
    deploy $'yes\n'
    assert_untouched
    deploy ""
    assert_untouched
}

@test "a failed closure copy arms no timer" {
    touch "$STATE/copy-fails"
    deploy
    [ "$status" -ne 0 ]
    refute called "systemd-run"
    refute called "nixos-rebuild"
}

@test "no activation without an armed rollback" {
    touch "$STATE/arm-fails"
    deploy
    [ "$status" -ne 0 ]
    refute called "nixos-rebuild"
}

@test "failures after test leave the rollback armed and never switch" {
    for fault in test-fails test-breaks-network test-breaks-unit test-stops-tailscaled; do
        rm -rf "$STATE"/units/* "$STATE"/test-* "$STATE/unreachable" "$STATE/tailscaled-down"
        : >"$STATE/failed"
        : >"$CALLS"
        echo "$OLD" >"$STATE/current"
        touch "$STATE/$fault"
        deploy
        assert_left_for_rollback
        timer_armed
        refute called "nixos-rebuild switch"
        # The operator must not be asked to approve a host that failed verification.
        refute grep -qF 'type "switch"' <<<"$output"
    done
}

@test "a unit that had already failed does not block the deployment" {
    echo "smartd.service loaded failed failed" >"$STATE/failed"
    deploy
    [ "$status" -eq 0 ]
}

@test "declining the switch leaves the rollback armed" {
    deploy $'nas\nno\n'
    assert_left_for_rollback
    timer_armed
    refute called "nixos-rebuild switch"
}

@test "failures during switch leave the rollback armed" {
    for fault in switch-fails switch-breaks-network switch-breaks-unit; do
        rm -rf "$STATE"/units/* "$STATE"/switch-* "$STATE/unreachable"
        : >"$STATE/failed"
        : >"$CALLS"
        echo "$OLD" >"$STATE/current"
        echo "$OLD" >"$STATE/profile"
        touch "$STATE/$fault"
        deploy
        assert_left_for_rollback
        [ -e "$STATE/units/homelab-deploy-rollback-switch.timer" ]
    done
}

@test "a failed disarm is reported as a pending rollback" {
    touch "$STATE/stop-fails"
    deploy
    [ "$status" -ne 0 ]
    [[ "$output" == *"rollback timer stays armed"* ]]
    timer_armed
}

# --- host-side rollback script ---

setup_rollback() {
    export PREVIOUS="${TEST_TMPDIR}/previous"
    export HOMELAB_SYSTEM_PROFILE="${TEST_TMPDIR}/profile"
    export HOMELAB_ROLLBACK_ATTEMPTS=3
    mkdir -p "$PREVIOUS/bin" "$PREVIOUS/sw/bin"
    stub "$PREVIOUS/bin/switch-to-configuration" <<'STUB'
echo "switch-to-configuration $*" >>"$CALLS"
[[ -e "$STATE/boot-always-fails" ]] && exit 1
if [[ -e "$STATE/boot-locked-once" ]]; then rm "$STATE/boot-locked-once"; exit 1; fi
STUB
    stub "$PREVIOUS/sw/bin/nix-env" <<'STUB'
echo "nix-env $*" >>"$CALLS"
ln -sfn "$4" "$2"
STUB
    stub "$PREVIOUS/sw/bin/systemctl" <<'STUB'
echo "systemctl $*" >>"$CALLS"
STUB
    stub "$PREVIOUS/sw/bin/sleep" <<'STUB'
exit 0
STUB
}

@test "rollback after test reboots without a bootloader write" {
    setup_rollback
    ln -s "$PREVIOUS" "$HOMELAB_SYSTEM_PROFILE"
    run bash "$ROLLBACK" "$PREVIOUS"
    [ "$status" -eq 0 ]
    refute called "nix-env"
    refute called "switch-to-configuration"
    called "systemctl reboot"
}

@test "rollback after switch restores the boot default before the reboot" {
    setup_rollback
    mkdir "$TEST_TMPDIR/new"
    ln -s "$TEST_TMPDIR/new" "$HOMELAB_SYSTEM_PROFILE"
    run bash "$ROLLBACK" "$PREVIOUS"
    [ "$status" -eq 0 ]
    [ "$(command readlink -f "$HOMELAB_SYSTEM_PROFILE")" = "$(command readlink -f "$PREVIOUS")" ]
    [ "$(line_of 'switch-to-configuration boot')" -lt "$(line_of 'systemctl reboot')" ]
}

@test "rollback retries while an activation holds the lock" {
    setup_rollback
    mkdir "$TEST_TMPDIR/new"
    ln -s "$TEST_TMPDIR/new" "$HOMELAB_SYSTEM_PROFILE"
    touch "$STATE/boot-locked-once"
    run bash "$ROLLBACK" "$PREVIOUS"
    [ "$(grep -c 'switch-to-configuration boot' "$CALLS")" -eq 2 ]
    called "systemctl reboot"
}

@test "rollback still reboots if the boot default cannot be written" {
    setup_rollback
    mkdir "$TEST_TMPDIR/new"
    ln -s "$TEST_TMPDIR/new" "$HOMELAB_SYSTEM_PROFILE"
    touch "$STATE/boot-always-fails"
    run bash "$ROLLBACK" "$PREVIOUS"
    [[ "$output" == *"rebooting anyway"* ]]
    called "systemctl reboot"
}
