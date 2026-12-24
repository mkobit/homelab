#!/usr/bin/env bash
# Host-side rollback for scripts/deploy.sh (ADR 0015).
# A transient systemd timer runs this script as root unless the operator's workstation
# disarms the timer. It must not depend on the network.
# Usage: deploy-rollback.sh <previous-system-store-path>
set -uo pipefail

previous="${1:?usage: deploy-rollback.sh <previous-system-store-path>}"
profile="${HOMELAB_SYSTEM_PROFILE:-/nix/var/nix/profiles/system}"
attempts="${HOMELAB_ROLLBACK_ATTEMPTS:-24}"

# Use the tools of the previous system. The system under test can be broken.
PATH="${previous}/sw/bin:${PATH}"

echo "homelab-deploy: rolling back to ${previous}"

# The profile moves only when `switch` starts. During `test` there is nothing to
# restore, so reboot immediately and do not depend on a bootloader write.
if [[ "$(readlink -f "$profile")" != "$previous" ]]; then
  restored=0
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    # An interrupted switch can hold the activation lock or move the profile again.
    if nix-env --profile "$profile" --set "$previous" &&
      "${previous}/bin/switch-to-configuration" boot; then
      restored=1
      break
    fi
    sleep 5
  done
  if ((!restored)); then
    echo "homelab-deploy: could not restore the boot default; rebooting anyway" >&2
  fi
fi

# `test` does not change the boot default, so a reboot restores the previous system.
systemctl reboot
