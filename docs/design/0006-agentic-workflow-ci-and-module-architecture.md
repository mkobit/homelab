# ADR 0006: Agentic workflow, CI, and module architecture

Status: **Accepted**

## Context

This document synthesizes the Elephant-Goldfish Model (EGM) review across `egm-design`, `egm-zoom-out`, and `egm-implementation-readiness`.
It sets binding rules for non-functional requirements, drift prevention, Beads backlog hygiene, NixOS modules, CI pipelines, and agent feedback loops.

## Non-functional requirements (NFRs)

Prioritize security (`#1`), durability (`#1.5`), low idle power and acoustics, and reproducible builds across all homelab work.

### Security (`#1`)

- Enforce `BR-01` (zero public ingress), `BR-02` (torrent VPN isolation), and `BR-03` (no plaintext secrets in Git).
- Never apply `lib.mkDefault` to security invariants, firewall rules, or VPN killswitch controls.
- Require `sops` in CI so the `sops-guard` check in [scripts/ci/check-sops.sh](../../scripts/ci/check-sops.sh) fails if `sops` is missing.

### Durability (`#1.5`)

- Enforce `BR-04` through `BR-07` across ZFS datasets, backup preparation, and periodic restore drills.
- Reject placeholder `networking.hostId = "deadbeef"` or `homelab.storage.bootDevice == null` in production host builds using NixOS `assertions`.
- Ensure NVMe database-tier snapshot or backup coverage before offsite `restic` runs.
- Use atomic dumps (`pg_dump -Fc` or `sqlite3 .backup`) to capture database state before upload.
- Keep local service and host logs bounded and rotating (limited durability) and exclude log stores from `BR-05` offsite backups.

### Power and acoustics

- Target `20W–30W` idle power draw and `<25 dB` closet idle acoustics ([hardware worksheet](../hardware-worksheet.md)).
- Measure `PkgWatt` and CPU C-states during Phase 1 bring-up with all active `tailscaled` sidecars running.

### Reproducibility

- Commit and pin `flake.lock` to one stable NixOS release channel as required by [ADR 0001](0001-os-and-iac-stack.md).

## Design review and drift prevention

- Use EGM as the canonical design system for high-risk `BR-01`–`BR-07` decisions.
- Record decisions and invariants in `docs/design/` ADRs.
- Keep executable truth in NixOS modules, `nixosTest` suites, and [scripts/ci/check-policy-invariants.sh](../../scripts/ci/check-policy-invariants.sh).
- Import real `self.nixosModules.*` or `hosts/nas` modules inside every `nixosTest`.
- Never duplicate firewall or namespace rules inline inside tests, and never use impure `<nixpkgs>`.
- Share one base module list between `nixosConfigurations.nas` and VM test nodes so tests validate real host behavior.
- Dispatch parallel agents with worktree isolation (`.worktrees/` or `workspace: "share"`) and disjoint file ownership.

## Pure Beads (`bd`) backlog

Keep `bd` issues scoped and unambiguous so agents do not guess design choices or handle credentials.

- Separate `type` (`epic`, `task`, `bug`, `chore`, `spike`, `decision`, `gate`) from three mutually exclusive routing labels (`agent-ready`, `human`, `blocked-external`).
- Reserve `agent-ready` strictly for scoped implementation tasks that require zero design decisions, zero credentials, and zero hardware.
- Never apply `agent-ready` to `needs-design` or `gate` items.
- Use coarse subsystem labels (`hw`, `iac`, `net`, `sec`, `storage`, `backups`, `media`).
- Keep `.beads/formulas/*.formula.toml` minimal and tool-agnostic without hardcoding agent persona names or harness flags.

## Composable NixOS modules

- Define `options.homelab.*` only at active cross-module seams or unresolved hardware boundaries (such as `homelab.storage` and `homelab.firewall`).
- Place option declarations alongside the module logic that consumes them; omit speculative empty option skeletons.
- Use `lib.mkDefault` only for VM or hardware override seams, never for `BR-01` or `BR-02` security controls.
- Centralize network topology constants (interfaces, bridge CIDRs, and control socket paths) in typed Nix options.
- Expose an explicit per-service `enable` toggle on every homelab service module (media, torrent/`*arr`, Immich, music, ebooks, observability, alerting) so any single service can be disabled quickly without disrupting other services.

## Fast, cached, functional CI

- Commit `flake.lock` and enforce its presence in CI.
- Cache Nix builds with `nix-community/cache-nix-action` (zero external secrets required) and cap `gc-max-store-size-linux`.
- Clean unnecessary runner disk space before executing QEMU/KVM VM builds.
- Split `fast-checks` (`nix flake check --no-build`, `nix eval`, [static-ci.yml](../../.github/workflows/static-ci.yml), [policy-invariants.yml](../../.github/workflows/policy-invariants.yml)) from `vm-tests` (`vm-smoke`, `vm-security`).
- Set `permissions: contents: read` and pull-request `concurrency` (`cancel-in-progress: true`) across workflows.
- When a change contains only `*.md` files, run only the secret scan and the SOPS guard. Do not skip other files below `docs/`, because they can contain code.
- If `main` gets required status checks, do not require a check from a workflow with a path filter. A skipped workflow leaves its check pending and blocks the merge. A job that a condition skips does not.

## Agent, Beads, and `chezmoi` feedback loop

Keep project invariants in this repository and personal workflow configuration in `chezmoi`.

- **Repository (`mkobit/homelab`)**: Store `BR-01`–`BR-07`, hardware pitfalls, authority boundaries, Nix and CI entrypoints, and `.beads/`.
- **Personal `chezmoi` dotfiles**: Store agent personas, `ASD-STE100` writing style rules, shell tool preferences, and reusable skills.
- **Two-way loop**: Move generic workflow improvements upstream to `chezmoi` via `/learn`.
  Encode NAS-specific lessons as ADRs, `AGENTS.md` pitfalls, and VM or CI assertions.
