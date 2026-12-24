# Local Nix harness

## Overview

Run Nix checks in a container on a workstation that has Docker but no Nix. For the full procedure, see [the local Nix workflow](../../docs/local-nix-workflow.md).

## Interface

- `compose.yaml` has the service `nix` and the service `vm` (profile `kvm`). [tools/local-nix/compose.yaml:services] [tools/local-nix/compose.yaml:kvm]
- `HOMELAB_NIX_SOURCE` must be the absolute path of a source snapshot. [tools/local-nix/compose.yaml:HOMELAB_NIX_SOURCE]
- `run.sh` accepts `check` (default), `vm`, and `update`. Other arguments run as a command. [tools/local-nix/run.sh:check] [tools/local-nix/run.sh:update] [tools/local-nix/Containerfile:CMD]

## Invariants

- The base image is pinned by version and digest. [tools/local-nix/Containerfile:FROM]
- The source mount is read-only, all capabilities are dropped, and no ports are published. [tools/local-nix/compose.yaml:read_only] [tools/local-nix/compose.yaml:cap_drop]
- The inner Nix sandbox is off, so the container is the isolation boundary. Use trusted source only. [tools/local-nix/compose.yaml:sandbox = false]
- The `check` command does not run the VM tests. [tools/local-nix/run.sh:deadnix]

## Side effects

- Docker builds an image and downloads flake inputs and binary caches. [tools/local-nix/Containerfile:FROM] [tools/local-nix/run.sh:nix build]
- The `vm` service gets `/dev/kvm`. [tools/local-nix/compose.yaml:/dev/kvm]
- `update` writes a new lock file to standard output and does not change the source. [tools/local-nix/run.sh:--output-lock-file]

## Verification

- Run: `docker compose -f tools/local-nix/compose.yaml run --rm --build nix`
