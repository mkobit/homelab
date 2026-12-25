# ADR 0001: OS and IaC stack

Status: **Accepted** (`homelab-xf8.1`)

## Context

The homelab requires a modern, reproducible, testable configuration stack for a single headless host (expanding to future homelab workloads over time).
Priorities are **Security (#1)** and **Durability (#1.5)**, plus reliable AI-agent authoring and automated CI verification before hardware arrives.
Ansible and Salt are explicitly rejected.

## Options evaluated

1. **NixOS (stable flake) + Podman OCI containers (`quadlet-nix` / `oci-containers`)**
   - Declarative OS, OpenZFS kernel-matched builds, `sops-nix` (`/run/secrets` `tmpfs`), `services.sanoid` / `services.restic.backups`, and `disko` + `nixos-anywhere` bare-metal rebuild.
   - `nix flake check` and `nixosTest` run real QEMU/KVM VM integration tests in CI for ZFS, `nftables` (`BR-01`), and WireGuard `netns` killswitches (`BR-02`).
   - Apps (Immich, Jellyfin, Navidrome, `*arr`, `gluetun`) stay in OCI containers to avoid Nix source-packaging churn.
2. **Debian 13 ("Trixie") minimal + `pyinfra` + rootless Podman Quadlets**
   - Familiar FHS layout (`/etc/containers/systemd/`, `/etc/nftables.conf`), easier for non-Nix Linux admins to debug locally.
   - Lacks declarative bare-metal partitioning (`disko`), requires custom `pyinfra` + `systemd-creds` glue for secrets, relies on `zfs-dkms` from `trixie-backports`, and lacks fast sandboxed VM integration tests (`@docker` shares the host kernel).

## Recommendation

Adopt **NixOS (stable flake) + Podman OCI containers** as the primary stack, bounded by three guardrails:

1. Pin `flake.lock` to one stable NixOS release channel.
2. Keep volatile user applications in OCI containers, never custom Nix source derivations.
3. Require `nix flake check` in CI on every change that is not documentation-only.

## Security and handoff mitigations

- **Container firewall bypass (`BR-01`)**: Rootful Podman (`netavark`) and Docker add `PREROUTING` DNAT rules that bypass the host `INPUT` chain. Bind all container ports to `127.0.0.1` behind a `tailscale0`-bound proxy, use rootless Podman, or add explicit `nftables` `forward` drops.
- **Future human handoff**: Keep all durable media, photos, and DB backups on standard ZFS datasets and standard OCI containers, paired with a live-USB recovery runbook so data can be mounted on any Linux system without Nix literacy.
