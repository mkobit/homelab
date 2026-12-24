# CI scripts

## Overview

Static policy checks for the repository, with tests for some of them.

## Interface

| Script | Use | Citation |
| --- | --- | --- |
| `check-policy-invariants.sh [TARGET_DIR]` | Ingress, torrent isolation, and image pinning checks | [scripts/ci/check-policy-invariants.sh:usage] |
| `check-sops.sh` | Secret key scan and SOPS metadata check | [scripts/ci/check-sops.sh:check_sops_files] |
| `check-tailscale-acl.sh [POLICY_FILE]` | HuJSON and least-privilege checks, default `config/tailscale/policy.hujson` | [scripts/ci/check-tailscale-acl.sh:validate_policy] |
| `test-policy-invariants.sh` | Tests for the policy check | [scripts/ci/test-policy-invariants.sh:run_tests] |
| `test-tailscale-acl.sh` | Tests for the ACL check | [scripts/ci/test-tailscale-acl.sh:run_tests] |
| `test-sops-decryption.sh` | `.sops.yaml` check and temporary-key round trip | [scripts/ci/test-sops-decryption.sh:test_ephemeral_round_trip] |

## Invariants

- The policy check skips `.github`, `docs`, `.beads`, `.worktrees`, and fixture directories. It scans by line patterns, so it is not a full parser. [scripts/ci/check-policy-invariants.sh:discover_target_files]
- `.sops.yaml` must have the expected path rule with three `age` recipients. [scripts/ci/test-sops-decryption.sh:EXPECTED_PATH_REGEX]
- The ACL check requires `grants`, admin-only tag owners, and deny tests. [scripts/ci/check-tailscale-acl.sh:required_tags]
- `check-sops.sh` needs `git`, `grep`, and `sops`. [scripts/ci/check-sops.sh:check_dependencies]
- `check-tailscale-acl.sh` needs `python3`. [scripts/ci/check-tailscale-acl.sh:python3]

## Side effects

- The test scripts write temporary directories and remove them on exit. [scripts/ci/test-policy-invariants.sh:cleanup] [scripts/ci/test-tailscale-acl.sh:cleanup] [scripts/ci/test-sops-decryption.sh:cleanup]
- The check scripts only read repository files. [scripts/ci/check-policy-invariants.sh:main] [scripts/ci/check-sops.sh:main]

## Verification

- Run: `bash scripts/ci/test-policy-invariants.sh && bash scripts/ci/check-policy-invariants.sh`
- Run: `bash scripts/ci/test-tailscale-acl.sh && bash scripts/ci/check-tailscale-acl.sh`
- Run: `nix develop -c bash scripts/ci/check-sops.sh`
- Run: `nix develop -c bash scripts/ci/test-sops-decryption.sh`
