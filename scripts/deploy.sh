#!/usr/bin/env bash
# Manual, operator-run deployment of the NAS over Tailscale SSH (ADR 0015).
# See docs/deploy-workflow.md. Live runs are human-gated (AGENTS.md).
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rollback_script="${script_dir}/deploy-rollback.sh"

readonly remote_rollback=/run/homelab-deploy/rollback.sh
readonly system_profile=/nix/var/nix/profiles/system
readonly test_unit=homelab-deploy-rollback-test
readonly switch_unit=homelab-deploy-rollback-switch
readonly store_path_re='^/nix/store/[0-9a-z]{32}-[0-9A-Za-z+._?=-]+$'

rollback_after=600
preflight_only=0
flake=""
host=""
armed=0
retry_delay="${HOMELAB_DEPLOY_RETRY_DELAY:-10}"

usage() {
  cat <<'USAGE'
usage: deploy.sh --flake <ref>#<name> --host <user>@<tailnet-host> [--rollback-after <seconds>]
       deploy.sh --flake <ref>#<name> --preflight-only
USAGE
}

log() { printf 'deploy: %s\n' "$*" >&2; }

die() {
  log "error: $*"
  if ((armed)); then
    log "The rollback timer stays armed. The host restores the previous system and reboots"
    log "within ${rollback_after} seconds. Do not retry before it is back."
  fi
  exit 1
}

parse_args() {
  while (($#)); do
    case "$1" in
    --flake | --host | --rollback-after)
      (($# >= 2)) || die "$1 needs a value"
      case "$1" in
      --flake) flake="$2" ;;
      --host) host="$2" ;;
      --rollback-after) rollback_after="$2" ;;
      esac
      shift 2
      ;;
    --preflight-only)
      preflight_only=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
    esac
  done

  [[ "$flake" =~ ^[^-#][^#]*#[A-Za-z0-9_-]+$ ]] || die "--flake must be <ref>#<configuration-name>"
  if ! [[ "$rollback_after" =~ ^[1-9][0-9]{2,3}$ ]] || ((rollback_after < 300 || rollback_after > 3600)); then
    die "--rollback-after must be from 300 to 3600 seconds"
  fi

  ((preflight_only)) && return 0

  [[ -z "${CI:-}${GITHUB_ACTIONS:-}" ]] || die "live deployment does not run in CI"
  local octet='(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])'
  local cgnat="100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.${octet}\\.${octet}"
  local magicdns='([a-z0-9-]+\.)+ts\.net'
  [[ "$host" =~ ^[a-z_][a-z0-9_-]*@(${magicdns}|${cgnat})$ ]] ||
    die "--host must be <user>@<name>.ts.net or <user>@<Tailscale IPv4 address>"
  [[ "${host%@*}" != root ]] || die "root SSH is not permitted (ADR 0005)"
}

# Evaluate and build from one immutable copy of the flake, so an edit during the
# deployment cannot change what `switch` activates.
preflight() {
  local ref="${flake%#*}" name="${flake##*#}" metadata source dir attr
  log "preflight: pinning the flake source"
  metadata="$(nix flake metadata --json --no-update-lock-file "$ref")" || die "cannot read the flake"
  source="$(jq -r '.path // empty' <<<"$metadata")"
  dir="$(jq -r '.locked.dir // .resolved.dir // empty' <<<"$metadata")"
  [[ "$source" =~ $store_path_re ]] || die "the flake has no store source path"
  pinned="path:${source}${dir:+?dir=${dir}}"
  attr="${pinned}#nixosConfigurations.${name}.config"

  log "preflight: evaluating the production assertions"
  nix eval --raw --no-update-lock-file "${attr}.system.build.homelabProduction.drvPath" >/dev/null ||
    die "preflight failed: homelabProduction does not evaluate"

  log "preflight: building the production system"
  system="$(nix build --no-link --print-out-paths --no-update-lock-file \
    "${attr}.system.build.homelabProduction")" || die "preflight failed: the build failed"
  [[ "$system" =~ $store_path_re ]] || die "preflight failed: unexpected build output"

  hostname="$(nix eval --raw --no-update-lock-file "${attr}.networking.hostName")" ||
    die "preflight failed: cannot read networking.hostName"
  configuration="${pinned}#${name}"
}

# Every call opens a new connection. An established connection can survive a
# firewall change and would hide a lockout.
remote() {
  timeout --foreground -k 5 60 ssh -n -o BatchMode=yes -o ControlMaster=no -o ControlPath=none \
    -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 "$host" "$1"
}

failed_units() {
  local units
  units="$(remote 'systemctl list-units --state=failed --plain --no-legend --no-pager')" || return 1
  awk 'NF { print $1 }' <<<"$units" | sort
}

confirm() {
  local expected="$1" prompt="$2" seconds="$3" answer=""
  printf 'deploy: %s\ndeploy: type "%s" to continue: ' "$prompt" "$expected" >&2
  read -r -t "$seconds" answer || die "no confirmation received"
  [[ "$answer" == "$expected" ]] || die "confirmation did not match"
}

arm() {
  local unit="$1"
  remote "sudo -n systemd-run --collect --unit=${unit} --on-active=${rollback_after}s \
--timer-property=AccuracySec=1s -- ${previous}/sw/bin/bash ${remote_rollback} ${previous}"
}

# Succeeds only if a new connection works and the host runs the expected system.
healthy_once() {
  local current now new
  current="$(remote 'readlink -f /run/current-system')" || return 1
  [[ "$current" == "$system" ]] || return 1
  remote 'systemctl is-active --quiet tailscaled.service' || return 1
  now="$(failed_units)" || return 1
  new="$(comm -13 <(printf '%s\n' "$baseline") <(printf '%s\n' "$now"))"
  [[ -z "${new//[[:space:]]/}" ]] || {
    log "new failed units: ${new//$'\n'/ }"
    return 1
  }
}

healthy() {
  local attempt
  for attempt in 1 2 3 4 5 6; do
    healthy_once && return 0
    log "verification attempt ${attempt} failed"
    sleep "$retry_delay"
  done
  return 1
}

rebuild() {
  NIX_SSHOPTS="-o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=6" \
    timeout --foreground -k 10 "$((rollback_after / 2))" \
    nixos-rebuild "$1" --flake "$configuration" --target-host "$host" --sudo --no-update-lock-file
}

main() {
  parse_args "$@"
  preflight
  log "preflight passed: ${system}"
  if ((preflight_only)); then
    return 0
  fi

  local profile_system remote_name armed_at remaining
  log "checking ${host}; Tailscale SSH can ask you to re-authenticate"
  previous="$(remote 'readlink -f /run/current-system')" || die "cannot connect to the host"
  [[ "$previous" =~ $store_path_re ]] || die "unexpected running system on the host"
  profile_system="$(remote "readlink -f ${system_profile}")" || die "cannot read the system profile"
  [[ "$previous" == "$profile_system" ]] ||
    die "the running system is not the boot default; reboot or finish the earlier deployment first"
  remote_name="$(remote 'hostname')" || die "cannot read the host name"
  [[ "$remote_name" == "$hostname" ]] ||
    die "host name is '${remote_name}', the configuration is for '${hostname}'"
  remote 'sudo -n true' || die "the SSH user needs passwordless sudo"
  if remote "systemctl is-active --quiet ${test_unit}.timer || systemctl is-active --quiet ${switch_unit}.timer"; then
    die "a rollback timer is already pending on the host"
  fi
  baseline="$(failed_units)" || die "cannot list failed units"

  if [[ "$previous" == "$system" ]]; then
    log "the host already runs this system; nothing to do"
    return 0
  fi
  confirm "$hostname" "deploy ${system} to ${host} (now ${previous})" 300

  # Copy before arming, so transfer time does not use the rollback window.
  log "copying the system closure"
  NIX_SSHOPTS="-o ConnectTimeout=10" nix copy --to "ssh://${host}" "$system" ||
    die "cannot copy the closure; is the SSH user in nix.settings.trusted-users?"
  [[ "$(remote 'readlink -f /run/current-system')" == "$previous" ]] ||
    die "the host changed during the copy"

  timeout --foreground -k 5 60 ssh -o BatchMode=yes -o ControlMaster=no -o ControlPath=none \
    -o ConnectTimeout=10 "$host" "sudo -n install -D -m 0700 /dev/stdin ${remote_rollback}" \
    <"$rollback_script" || die "cannot install the rollback script"

  log "arming rollback (${rollback_after}s)"
  # Set first: a lost reply can leave a timer armed on the host.
  armed=1
  armed_at=$SECONDS
  arm "$test_unit" || die "cannot arm the rollback timer; nothing was activated"

  log "activating with nixos-rebuild test"
  rebuild test || die "nixos-rebuild test failed"
  healthy || die "the host failed verification after test"

  remaining=$((rollback_after - (SECONDS - armed_at) - 60))
  ((remaining > 0)) || die "not enough time left to confirm before rollback"
  confirm switch "test passed. Check the services from a client device now" "$remaining"
  healthy || die "the host failed verification before switch"

  # Arm the second timer before the first one stops, so there is no unprotected gap.
  remote "systemctl is-active --quiet ${test_unit}.timer" || die "the rollback timer is gone"
  arm "$switch_unit" || die "cannot arm the rollback timer for switch"
  remote "sudo -n systemctl stop ${test_unit}.timer" || die "cannot stop the test rollback timer"

  log "activating with nixos-rebuild switch"
  rebuild switch || die "nixos-rebuild switch failed"
  healthy || die "the host failed verification after switch"
  [[ "$(remote "readlink -f ${system_profile}")" == "$system" ]] ||
    die "the boot default is not the new system"

  log "disarming rollback"
  remote "sudo -n systemctl stop ${switch_unit}.timer" || die "cannot disarm the rollback timer"
  # The timer can fire between verification and disarm.
  if remote "systemctl is-active --quiet ${switch_unit}.service"; then
    die "the rollback started before it could be disarmed"
  fi
  armed=0
  healthy || die "the host failed verification after disarm; check it now"
  log "deployed ${system} to ${host}"
}

main "$@"
