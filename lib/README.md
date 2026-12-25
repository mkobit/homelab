# Nix library

## Overview

This directory holds the shared grammar and catalog access for OCI image references. The design is in [ADR 0013](../docs/design/0013-supply-chain-security.md).

## Interface

- `import ./oci-image.nix { inherit lib; }` returns the set below. [lib/oci-image.nix:rec]
  - `pattern`: regular expression `<registry>/<repo>:<tag>@sha256:<digest>`. [lib/oci-image.nix:pattern]
  - `isPinned ref`: true if `ref` matches and the tag is not `latest`. [lib/oci-image.nix:isPinned]
  - `imageType`: string option type that applies `isPinned`. [lib/oci-image.nix:imageType]
  - `catalog`: the parsed contents of `config/images.json`. [lib/oci-image.nix:catalog]

## Invariants

- Each catalog entry must be pinned. [flake.nix:oci-image-policy]
- The policy script has its own copy of this grammar. Change both together. [scripts/ci/check-policy-invariants.sh:check_images_catalog]
- Service modules take their default images from `catalog`. [modules/bazarr.nix:ociImage.catalog.bazarr] [modules/jellyfin.nix:ociImage.catalog.jellyfin] [modules/navidrome.nix:ociImage.catalog.navidrome] [modules/torrent-stack.nix:ociImage.catalog.qbittorrent]

## Side effects

- None at run time. Evaluation reads `config/images.json`. [lib/oci-image.nix:readFile]

## Verification

- Run: `nix build .#checks.x86_64-linux.oci-image-policy`
