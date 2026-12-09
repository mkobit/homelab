# ADR 0013: Supply-chain security, pinning, and update policy

Status: **Proposed** (pending `homelab-67x.2` human approval)

## Context

This document synthesizes the Elephant-Goldfish Model (EGM) review across `egm-design`, `egm-zoom-out`, and `egm-implementation-readiness` for `homelab-67x.1`.
It defines the supply-chain pinning, verification, and update policy for `BR-01`–`BR-07`, [ADR 0001](0001-os-and-iac-stack.md), and [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md).

Repository inspection found five supply-chain gaps:
- [modules/bazarr.nix](../../modules/bazarr.nix), [modules/jellyfin.nix](../../modules/jellyfin.nix), and [modules/torrent-stack.nix](../../modules/torrent-stack.nix) use mutable OCI tags without `@sha256:` digests.
- Those modules declare `image` options via `lib.setAttrByPath [ "image" ]`, which bypasses `TAG-PIN` in [scripts/ci/check-policy-invariants.sh](../../scripts/ci/check-policy-invariants.sh), and `bazarr` is defined twice.
- All five workflows under `.github/workflows/` pin `uses:` references to mutable major tags, and [backup-tests.yml](../../.github/workflows/backup-tests.yml) lacks a `permissions:` block.
- [sops-check.yml](../../.github/workflows/sops-check.yml) downloads `sops` and `age` via `curl` without checksum verification, [backup-tests.yml](../../.github/workflows/backup-tests.yml) installs `bats` via unpinned `apt-get`, and [static-ci.yml](../../.github/workflows/static-ci.yml) runs `nix shell nixpkgs#sops` against the global flake registry.
- No workflow linting (`zizmor`), OCI vulnerability visibility, or automated update policy exists.

## OCI container image pinning and centralized catalog

Centralize all OCI image references in one flat JSON catalog at `config/images.json`.
Each NixOS service module loads the catalog with `builtins.fromJSON (builtins.readFile ../config/images.json)`.
This removes duplicate image definitions (such as `bazarr`) and avoids brittle regex parsing across Nix files.
Remove the `lib.setAttrByPath [ "image" ]` workaround from [modules/bazarr.nix](../../modules/bazarr.nix), [modules/jellyfin.nix](../../modules/jellyfin.nix), and [modules/torrent-stack.nix](../../modules/torrent-stack.nix), and declare standard `image = lib.mkOption { ... }` attributes.

### Mandatory image reference grammar and digest type

Require every OCI image reference to match `<registry>/<repo>:<tag>@sha256:<64-lowercase-hex>`:
- Enforce the pattern `^[a-z0-9.-]+/[a-z0-9._/-]+:[^:@]+@sha256:[0-9a-f]{64}$`.
- Forbid `:latest` tags even when paired with `@sha256:`.
- Pin the multi-arch OCI Image Index (manifest list) digest whenever upstream publishes one, matching Renovate's `docker` datasource.
- Fall back to the `linux/amd64` manifest digest only when upstream publishes a single-arch image.
- Look up digests manually with `skopeo inspect --raw docker://<ref> | sha256sum` or `crane digest <ref>`; do not add a custom helper script in v1.

### Authoritative NixOS enforcement and Podman trust policy

Add `modules/oci-policy.nix` and import it in [hosts/nas/default.nix](../../hosts/nas/default.nix).
Configure `modules/oci-policy.nix` to:
- Assert that every configured `config.virtualisation.oci-containers.containers.<name>.image` matches the mandatory digest grammar and rejects `:latest`.
- Set `virtualisation.containers.registries.search = []` to block Podman short-name registry confusion.

Also validate `image` options in each module via a shared `lib.types.strMatching` type or per-module `assertions`.
This ensures standalone VM tests ([tests/vm-jellyfin.nix](../../tests/vm-jellyfin.nix), [tests/vm-bazarr.nix](../../tests/vm-bazarr.nix), [tests/vm-torrent-vpn.nix](../../tests/vm-torrent-vpn.nix)) enforce digest pinning without importing [hosts/nas/default.nix](../../hosts/nas/default.nix).

### Fast static enforcement (`TAG-PIN`) and VM test updates

Harden `TAG-PIN` in [scripts/ci/check-policy-invariants.sh](../../scripts/ci/check-policy-invariants.sh) and add regression cases in [scripts/ci/test-policy-invariants.sh](../../scripts/ci/test-policy-invariants.sh):
- Validate every entry in `config/images.json` against the mandatory digest grammar and reject `:latest`.
- Validate Compose (`image:`), Quadlet (`Image=`), Containerfile (`FROM`, excluding `scratch` and multi-stage aliases), and literal `image = "..."` strings in `.nix` files against `@sha256:[0-9a-f]{64}`.
- Keep `docs/` excluded from `TAG-PIN` ([docs/local-nix-workflow.md](../../docs/local-nix-workflow.md) is tracked separately in `homelab-03m`).

Update [tests/vm-jellyfin.nix](../../tests/vm-jellyfin.nix) and [tests/vm-bazarr.nix](../../tests/vm-bazarr.nix) to assert the `@sha256:[0-9a-f]{64}` pattern and compare against the evaluated module option instead of hardcoding mutable tags.
Add a negative evaluation check proving unpinned images fail NixOS evaluation.

### Upstream digest garbage collection trade-off (`BR-04`–`BR-07`)

Immutable digests can break host rebuilds if an upstream registry garbage-collects an older manifest digest before disaster recovery.
If a rebuild fails due to a pruned upstream digest, re-pin the tag digest in `config/images.json` via `skopeo inspect --raw` and commit before running `nixos-rebuild`.

## GitHub Actions and CI tool pinning

Pin every `uses:` reference in `.github/workflows/*.yml` to a full 40-character commit SHA with an inline version comment (for example `# v4.2.2`).

Extend [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md) workflow hardening across [static-ci.yml](../../.github/workflows/static-ci.yml), [policy-invariants.yml](../../.github/workflows/policy-invariants.yml), [nix-check.yml](../../.github/workflows/nix-check.yml), [sops-check.yml](../../.github/workflows/sops-check.yml), and [backup-tests.yml](../../.github/workflows/backup-tests.yml):
- Set top-level `permissions: {}` and explicit minimal job-level `permissions: { contents: read }`.
- Set `persist-credentials: false` on every `actions/checkout` step.
- Set `concurrency` with `group: ${{ github.workflow }}-${{ github.ref }}` and `cancel-in-progress: ${{ github.event_name == 'pull_request' }}` so `main` pushes and scheduled scans never cancel mid-run.
- Forbid `pull_request_target` across all workflows.
- Restrict `nix-community/cache-nix-action` writes to `main` pushes (read-only on pull requests) to prevent pull-request cache poisoning.

Consolidate CI CLI tools into `devShells.x86_64-linux.default` in [flake.nix](../../flake.nix):
- Add `actionlint`, `zizmor`, and `gitleaks` alongside `sops`, `age`, `shellcheck`, and `bats`.
- Run CI checks via `nix develop -c ...` to eliminate unverified `curl` binary downloads, unpinned `apt-get` installs, third-party binary action downloads (`gitleaks/gitleaks-action`), and `nix shell nixpkgs#sops`.
- Require `sha256sum -c` verification if any future non-Nix workflow downloads a release binary via `curl`.
- Add `zizmor --offline --persona pedantic .github/workflows/` to [static-ci.yml](../../.github/workflows/static-ci.yml), using `.github/zizmor.yml` only for documented suppressions.

## Nix `flake.lock` and `.mise/mise.lock` integrity

Keep [flake.lock](../../flake.lock) committed and pinned to `nixos-26.05` ([ADR 0001](0001-os-and-iac-stack.md), [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md)).
Pass `--option flake-registry ""` to `nix` commands in CI so unpinned `nixpkgs#` registry lookups fail immediately.
Forbid `--impure` in `.github/workflows/*.yml` and `scripts/**/*.sh` via a static check in [static-ci.yml](../../.github/workflows/static-ci.yml).
Keep `locked = true` in [.mise/config.toml](../../.mise/config.toml) and keep [.mise/mise.lock](../../.mise/mise.lock) committed; verify both in [static-ci.yml](../../.github/workflows/static-ci.yml) whenever `.mise/config.toml` exists.

## OCI vulnerability scanning and Cosign/SLSA provenance feasibility

### Vulnerability scanning (Trivy advisory mode)

Run `pkgs.trivy` from [flake.lock](../../flake.lock) in CI on a weekly schedule and on pull requests that modify `config/images.json`.
Scan all images in `config/images.json` with `--severity HIGH,CRITICAL --ignore-unfixed` and publish results to the workflow summary or SARIF output.
Keep the Trivy check non-blocking (advisory) and omit `.trivyignore.yaml` exception files.
Six of seven current containers use `lscr.io/linuxserver/*` images that routinely ship upstream base-OS CVEs until upstream rebuilds; blocking pull requests on unpatchable upstream CVEs would block net-positive upgrades in a zero-public-ingress (`BR-01`) homelab.

### Cosign and SLSA provenance feasibility

Defer mandatory Cosign and SLSA provenance verification in v1.
Six of seven current containers (`lscr.io/linuxserver/*`) do not publish keyless Cosign signatures or SLSA provenance attestations.
Running `cosign verify` without strict per-image `--certificate-oidc-issuer` and `--certificate-identity-regexp` pins grants no real trust guarantee.
Revisit verification only when upstream images adopt stable keyless attestations, backed by an explicit per-image trust manifest in Git.
Prefer NixOS native packages from `nixpkgs` over OCI containers when an upstream does not require container packaging.

## Automated update cadence and release cooldown

Use Renovate (`renovate.json`) for automated dependency updates because Dependabot does not natively update `flake.lock` or `config/images.json` OCI digests.

### Trust boundary and human decision (`homelab-67x.2`)

Recommend the hosted Mend Renovate GitHub App scoped strictly to `mkobit/homelab`.
If zero third-party GitHub App installations are preferred, use a self-hosted GitHub Actions workflow backed by a dedicated fine-grained GitHub App token (human selects during `homelab-67x.2`).
Enforce `automerge: false`, required CI checks on `main`, and `CODEOWNERS` review on `.github/workflows/`, `renovate.json`, [flake.lock](../../flake.lock), and `config/images.json`.
Per `BR-03`, Renovate and GitHub Actions must never hold NAS SSH keys, Tailscale keys, or private `age` keys.

### Managers, cooldown, and schedule

Configure Renovate with a weekly schedule (Monday morning UTC), grouped PRs per ecosystem, and `prConcurrentLimit: 4`:
- `github-actions`: pin 40-character commit SHAs with version comments, `minimumReleaseAge: "7 days"`, and `minimumReleaseAgeBehaviour: "timestamp-required"`.
- `customManagers` (`regex` targeting `config/images.json` only): use `datasource: "docker"`, `pinDigests: true`, `minimumReleaseAge: "7 days"`, and `minimumReleaseAgeBehaviour: "timestamp-optional"` (because `lscr.io` and `ghcr.io` frequently omit OCI timestamps).
- `nix` ([flake.lock](../../flake.lock)): `minimumReleaseAge: "7 days"` and `minimumReleaseAgeBehaviour: "timestamp-optional"`.
- `mise` ([.mise/config.toml](../../.mise/config.toml)): `minimumReleaseAge: "7 days"`.

GitHub Dependency Graph does not emit `0 days` security alerts for `flake.lock` or `config/images.json`.
Handle urgent CVEs surfaced by weekly Trivy advisory scans or upstream advisories through a manual PR using `skopeo inspect --raw` to bypass the 7-day cooldown.

## Downstream implementation mapping

| Bead | Scope | Verification |
| :--- | :--- | :--- |
| `homelab-67x.2` | Human approval of ADR 0013 and Renovate hosting choice | `bd show homelab-67x.2` |
| `homelab-67x.3` | `config/images.json`, `modules/oci-policy.nix`, module updates, `TAG-PIN`, VM tests | `bash scripts/ci/test-policy-invariants.sh`, `bash scripts/ci/check-policy-invariants.sh`, `nix flake check` |
| `homelab-67x.4` | Workflow SHA pinning, `devShell` tools, `zizmor`, `flake-registry ""`, `--impure`/`.mise` checks | `zizmor --offline --persona pedantic .github/workflows/`, `actionlint`, `static-ci.yml` |
| `homelab-67x.5` | `renovate.json` and non-blocking Trivy advisory workflow | Validated `renovate.json` config and green scheduled/PR Trivy run |
