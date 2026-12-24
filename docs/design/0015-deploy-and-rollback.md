# ADR 0015: Manual NAS deployment and rollback

Status: **Proposed** (`homelab-a15`). Needs the Security/Design gate.

## Context

The NAS has one node and no remote console. The operator connects with Tailscale SSH
([ADR 0005](0005-network-security-verification.md)). A bad firewall, Tailscale, or
network change can cut that connection. Live deployments are human-gated.

## Decision

- The operator runs [scripts/deploy.sh](../../scripts/deploy.sh) on a workstation. CI
  does not deploy and holds no deployment secrets.
- The script builds `config.system.build.homelabProduction` from a pinned copy of the
  operator flake before it contacts the host.
- Before `nixos-rebuild test`, the script arms a transient systemd timer on the host.
  Only the workstation can disarm it, after a new SSH connection passes verification.
- The rollback **reboots**. It does not try to repair the running system. If `switch`
  moved the boot default, the rollback first restores it.
- The script arms a new timer for `switch` before it stops the `test` timer.
- The SSH user is not `root`. It needs passwordless `sudo` and Nix `trusted-users`.

## Why a timer on the host and a reboot

A rollback that the workstation starts does not work after the connection is lost.
During `test`, the reboot does not depend on a bootloader write. A VM run showed that
failed bootloader retries delayed the reboot by minutes.
`test` does not change the boot default, so a reboot returns to the known system
without dependence on the broken one. Activation of the old system in place can leave
kernel, firewall, or Tailscale state from the new system. The cost is one reboot of
downtime after a failed deployment.

Each new SSH connection disables connection sharing. An established connection can
continue after the firewall starts to block new connections.

## Alternatives

| Alternative | Reason not selected |
| :--- | :--- |
| `nixos-rebuild switch` only | No automatic recovery from a lockout |
| Rollback from the workstation | Needs the connection that failed |
| Re-activate the old system without a reboot | Can keep state from the new system |
| `deploy-rs` (magic rollback) | Adds a flake input and its supply-chain surface ([ADR 0013](0013-supply-chain-security.md)) |
| CD from GitHub Actions | Puts tailnet credentials in CI and removes the human gate |

## Limits

- Rollback does not revert data. A database migration or a ZFS pool upgrade stays.
- A kernel or systemd hang during `test` stops the timer. A power cycle then boots the
  previous system, because `test` does not change the boot default.
- If the bootloader write fails after `switch`, the reboot can start the new system.
- Verification shows only that the operator can connect. It does not show that
  household clients can reach the service sidecars.
- The SSH user is equivalent to `root`. Tailscale SSH `check` mode protects access.

## Open decisions

1. Approve passwordless `sudo` and `trusted-users` for the deploy user, or select
   signed closures and a narrower `sudo` rule.
2. Approve the 600-second default rollback window after a hardware drill.
