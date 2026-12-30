# NAS host

## Overview

This directory composes the service modules into the base NAS host. It keeps hardware-specific values as options. See [the parent page](../README.md) and [the modules](../../modules/README.md).

## Interface

- `default.nix` imports the hardware, storage, and service modules. The app network module imports the firewall module. [hosts/nas/default.nix:imports] [modules/app-networks.nix:imports]
- `homelab.storage.bootDevice`, `dataPoolName` (default `tank`), `dataPoolDevices`, and `dataPoolMountpoint` describe storage. [hosts/nas/storage.nix:options.homelab.storage]
- `homelab.ups.enable` turns on NUT protection for one CyberPower UPS model. [hosts/nas/hardware.nix:ups.enable]
- `homelab.openrgb.enable` turns off the RGB LEDs at startup. [hosts/nas/hardware.nix:openrgb.enable]
- The flake output `nixosModules.nas-production` adds production assertions and `system.build.homelabProduction`. The base host does not import it. [flake.nix:nas-production] [hosts/nas/production.nix:system.build.homelabProduction]

## Invariants

- `bootDevice` stays `null` and `dataPoolDevices` stays empty in the base fixtures. The `vm-smoke` check asserts this. [flake.nix:vm-smoke]
- The production module rejects the placeholder host ID `deadbeef` and a missing boot device. It does not check the data pool devices. [hosts/nas/production.nix:assertions]
- The production module rejects an enabled app without `homelab.appCredentials.enable`. [hosts/nas/production.nix:appCredentials]
- `system.stateVersion` must not change after the first bare-metal install. [hosts/nas/default.nix:system.stateVersion]
- Before you enable the UPS, supply a SOPS file that contains the `nut-monitor` key. [hosts/nas/hardware.nix:sops.secrets.nut-monitor]
- `upsd` listens on `127.0.0.1` only. [hosts/nas/hardware.nix:upsd]

## Side effects

- The host enables ZFS support with scrubs, SMART monitoring, Podman with automatic prune, and graphics support. [hosts/nas/default.nix:services.zfs.autoScrub] [hosts/nas/default.nix:services.smartd] [hosts/nas/default.nix:virtualisation.podman] [hosts/nas/default.nix:hardware.graphics]
- Storage defaults set `systemd-boot`, periodic TRIM through `fstrim`, and a root file system from the label `nixos`. [hosts/nas/storage.nix:boot.loader.systemd-boot] [hosts/nas/storage.nix:services.fstrim] [hosts/nas/storage.nix:by-label/nixos]
- With the UPS enabled, a udev rule and the NUT services manage the USB device. [hosts/nas/hardware.nix:services.udev.extraRules]
- With OpenRGB enabled, a one-shot service writes to the LED hardware. [hosts/nas/hardware.nix:openrgb-off]
- The host imports the backup module, which is enabled by default. The repository declares no `restic` secrets, so the operator must supply the files under `/run/secrets`. [modules/backups.nix:passwordFile]
- The host imports Navidrome, which is off by default. [modules/navidrome.nix:options.homelab.navidrome]

## Verification

- Run: `nix build .#checks.x86_64-linux.nas-production .#checks.x86_64-linux.vm-smoke`
