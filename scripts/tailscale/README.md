# Tailscale scripts

## Overview

Check that tagged Tailscale nodes have key expiry disabled.

## Interface

- `check-key-expiry.sh` takes no arguments. `TAILSCALE_BIN` and `JQ_BIN` replace the tools. [scripts/tailscale/check-key-expiry.sh:TAILSCALE_BIN] [scripts/tailscale/check-key-expiry.sh:JQ_BIN]
- Exit status 0 means no tagged node has an expiry date. [scripts/tailscale/check-key-expiry.sh:expiring_nodes]
- The host module and each sidecar run the script from a timer. A sidecar can turn it off with `requireKeyExpiryDisabled`, and skips the check while it is stopped. [modules/tailscale.nix:tailscale-key-expiry-check] [modules/tailscale-sidecar.nix:requireKeyExpiryDisabled]

## Invariants

- The check covers this node and its peers. It ignores untagged nodes. [scripts/tailscale/check-key-expiry.sh:Peer]
- The zero time `0001-01-01T00:00:00Z` counts as no expiry. [scripts/tailscale/check-key-expiry.sh:0001-01-01T00:00:00Z]

## Side effects

- The script reads `tailscale status --json` and changes nothing. A failure prints the node names and tags. [scripts/tailscale/check-key-expiry.sh:status_json]
- The test script writes temporary mock files and removes them. [scripts/tailscale/test-check-key-expiry.sh:make_mock_tailscale]

## Verification

- Run: `bash scripts/tailscale/test-check-key-expiry.sh`
- CI runs this test inside `checks.x86_64-linux.vm-tailscale`. [tests/vm-tailscale.nix:test-check-key-expiry.sh]
