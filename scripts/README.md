# Scripts

## Overview

Bash and Python scripts for app credentials, backups, repository policy, Tailscale, and the VPN.

- [app-credentials](app-credentials/README.md): administrators and API keys from sops.
- [backup](backup/README.md): database dump and restore drill.
- [ci](ci/README.md): repository policy checks and their tests.
- [tailscale](tailscale/README.md): key-expiry check.
- [vpn](vpn/README.md): VPN leak check.

## Interface

- NixOS modules run the app credentials, backup prepare, key-expiry, and IP leak scripts. [modules/app-credentials.nix:app_credentials.py] [modules/backups.nix:restic-prepare.sh] [modules/tailscale.nix:check-key-expiry.sh] [modules/torrent-stack.nix:check-ip-leak.sh]

## Invariants

- ShellCheck runs on all tracked shell scripts in CI. [.github/workflows/static-ci.yml:shellcheck]
- Workflows and scripts must not use the Nix impure flag. [.github/workflows/static-ci.yml:Forbid]

## Side effects

- None at this level. Each child page lists its effects. [scripts/backup/restic-prepare.sh:main]

## Verification

- Run: `git ls-files -z -- '*.sh' | xargs -0 shellcheck`
