# Hosts

## Overview

This directory contains the NixOS host profiles. [flake.nix](../flake.nix) builds the `nas` and `nas-vm` configurations from them.

- [nas](nas/README.md): base NAS host and the opt-in production checks.
- `nas-vm`: QEMU VM profile for tests without hardware. It has one file, so this page is its contract.

## Interface

- `nasModules` is the base module list for `nas`: the `nas` directory, the firewall module, `sops-nix`, and `disko`. [flake.nix:nasModules]
- `nas-vm` is `nasModules` plus the VM profile. [flake.nix:nas-vm]
- The flake app `nas-vm` starts the VM. [flake.nix:run-nas-vm-vm]
- The VM profile imports the NixOS QEMU VM module and sets the host name to `nas-vm`. [hosts/nas-vm/default.nix:qemu-vm.nix] [hosts/nas-vm/default.nix:networking.hostName]

## Invariants

- The VM profile uses `tmpfs` at `/var/lib/media`, not a hardware device. [hosts/nas-vm/default.nix:systemd.mounts]
- Automatic `root` login is for the VM profile only. [hosts/nas-vm/default.nix:services.getty.autologinUser]
- The mock sidecar `smoke` has no auth key and uses a loopback upstream. [hosts/nas-vm/default.nix:homelab.tailscaleSidecars.smoke]

## Side effects

- The VM creates `movies`, `tv`, `downloads`, and `config` directories below `/var/lib/media`. [hosts/nas-vm/default.nix:systemd.tmpfiles.rules]
- The VM starts the `smoke` Tailscale sidecar units. [hosts/nas-vm/default.nix:homelab.tailscaleSidecars.smoke]

## Verification

- Run: `nix build .#checks.x86_64-linux.vm-harness`
- See [the local Nix workflow](../docs/local-nix-workflow.md).
