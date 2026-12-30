# Nix library

## Overview

This directory holds the shared grammar and catalog access for OCI image references, and the limits for the LinuxServer containers. The design of the image references is in [ADR 0013](../docs/design/0013-supply-chain-security.md).

## Interface

- `import ./oci-image.nix { inherit lib; }` returns the set below. [lib/oci-image.nix:rec]
  - `pattern`: regular expression `<registry>/<repo>:<tag>@sha256:<digest>`. [lib/oci-image.nix:pattern]
  - `isPinned ref`: true if `ref` matches and the tag is not `latest`. [lib/oci-image.nix:isPinned]
  - `imageType`: string option type that applies `isPinned`. [lib/oci-image.nix:imageType]
  - `catalog`: the parsed contents of `config/images.json`. [lib/oci-image.nix:catalog]
- `(import ./linuxserver.nix).limits { uid, gid, memory }` returns Podman options: no root user, no capabilities, no new privileges, a read-only system, and a memory limit. [lib/linuxserver.nix:limits]
- `(import ./linuxserver.nix).account { uid, gid }` returns a locked account that reserves the numbers. [lib/linuxserver.nix:account]

## Invariants

- Each catalog entry must be pinned. [flake.nix:oci-image-policy]
- The policy script has its own copy of this grammar. Change both together. [scripts/ci/check-policy-invariants.sh:check_images_catalog]
- Service modules take their default images from `catalog`. [modules/bazarr.nix:ociImage.catalog.bazarr] [modules/jellyfin.nix:ociImage.catalog.jellyfin] [modules/navidrome.nix:ociImage.catalog.navidrome] [modules/torrent-stack.nix:ociImage.catalog.qbittorrent]

## Side effects

- None at run time. Evaluation reads `config/images.json`. [lib/oci-image.nix:readFile]

## Verification

- Run: `nix develop -c bash scripts/app-credentials/test-images.sh radarr` to test the container limits with a real image.
- Run: `nix build .#checks.x86_64-linux.oci-image-policy`
