# NAS deployment workflow

Use [scripts/deploy.sh](../scripts/deploy.sh) to deploy the NAS over Tailscale SSH.
Only the human operator runs a live deployment.
[ADR 0015](design/0015-deploy-and-rollback.md) records the design.

This procedure is not yet verified on NAS hardware.

## Prerequisites

On the workstation:

- Linux `x86_64` with `nix` (flakes enabled), `jq`, `ssh`, and `timeout`.
- `nixos-rebuild` from NixOS 26.11. The script uses its `--sudo` option.
- A private operator flake. Its NixOS configuration imports the base NAS modules,
  `nixosModules.nas-production`, and the real hardware settings. See
  [the offline preflight](local-nix-workflow.md#check-the-production-storage-settings-without-hardware).

On the NAS:

- Tailscale SSH is enabled for `tag:nas`.
- The deploy user is not `root`, has passwordless `sudo`, and is in
  `nix.settings.trusted-users`. These settings give the user `root` access.
- The host name agrees with `networking.hostName` in the configuration.

The base modules do not set these NAS items. Set them in the operator flake.

For the first deployment, keep a keyboard and display connected to the NAS.

## Check the build without the host

```bash
scripts/deploy.sh --flake '<operator flake>#<name>' --preflight-only
```

This command builds the production system. It does not connect to the host.

## Deploy

```bash
scripts/deploy.sh --flake '<operator flake>#<name>' --host '<user>@<name>.<tailnet>.ts.net'
```

The script does these steps:

1. Builds the production system from a pinned copy of the flake.
2. Checks the host. The running system must be the boot default.
3. Asks you to type the host name.
4. Copies the closure.
5. Arms the rollback timer, then runs `nixos-rebuild test`.
6. Opens a new SSH connection. It checks the running system, `tailscaled`, and new
   failed units.
7. Asks you to type `switch`. First, check the services from a client device.
8. Arms a new timer, runs `nixos-rebuild switch`, and checks the host again.
9. Disarms the rollback.

The default rollback window is 600 seconds. Use `--rollback-after` to set 300 to 3600
seconds. `nixos-rebuild` gets half of the window.

Tailscale SSH `check` mode can print a sign-in URL. Sign in within 60 seconds, or run
the command again.

## When a deployment fails

Do nothing on the workstation. If the script reports that the timer stays armed, wait
for the window to end. The NAS restores the previous system and reboots. `Ctrl+C` or a
lost workstation has the same result.

To roll back immediately while SSH works, run the service for the pending phase
(`test` or `switch`):

```bash
ssh '<user>@<host>' sudo systemctl start homelab-deploy-rollback-test.service
```

After the reboot, read the reason in the log of the previous boot:

```bash
ssh '<user>@<host>' sudo journalctl --boot=-1 --unit='homelab-deploy-rollback-*'
```

If the NAS does not come back, use the local console. Select an earlier generation in
the boot menu.

A change to the Tailscale package can restart `tailscaled` during activation and end the
SSH session. The script then reports a failure, and the NAS rolls back.

## Hardware drill

Do this drill before you trust the rollback:

1. Deploy a change that does no harm. Confirm that no rollback timer remains.
2. Deploy a change that blocks Tailscale SSH. Confirm that the NAS reboots to the
   previous system without action.
3. Decline the `switch` prompt. Confirm the same result.
4. Record the reboot time and set the rollback window.

## Tests

[tests/deploy.bats](../tests/deploy.bats) uses a fake host.
[tests/vm-deploy-rollback.nix](../tests/vm-deploy-rollback.nix) checks the timer and
reboot in a VM.

```bash
nix develop -c bats tests/deploy.bats
nix build .#checks.x86_64-linux.vm-deploy-rollback
```
