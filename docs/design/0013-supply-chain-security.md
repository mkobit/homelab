# ADR 0013: Supply-chain security, pinning, and update policy

Status: **Accepted** (`homelab-67x.2`)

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
- Set `virtualisation.containers.registries.settings.unqualified-search-registries = []` and `virtualisation.containers.shortnames.enable = false` to block Podman short-name registry confusion.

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

Refer to each action by its version tag in `uses:`, with no version comment.
[`actions.lock`](../../.github/workflows/actions.lock) pins each tag to a commit SHA. Update it with `gh actions-lock`.
The `actions-lock` job in `static-ci.yml` runs `gh actions-lock --verify`.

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

Keep [flake.lock](../../flake.lock) committed and pinned to `nixos-26.11` ([ADR 0001](0001-os-and-iac-stack.md), [ADR 0006](0006-agentic-workflow-ci-and-module-architecture.md)).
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

Amended 2026-12-24 (`homelab-y7l`).
The owner decisions of 2026-12-22 replace the hosted Mend app, the 7-day cooldown, and the rule that all merges are manual.

Use Renovate for automated dependency updates because Dependabot does not natively update `config/images.json` OCI digests.
Renovate updates container images and Nix inputs.
Dependabot updates GitHub Actions and `actions.lock` only ([.github/dependabot.yml](../../.github/dependabot.yml)), so Renovate needs no workflow write access.
Each dependency has one owner.

### Trust boundary

Run Renovate from [.github/workflows/renovate.yml](../../.github/workflows/renovate.yml) with the existing dedicated Renovate GitHub App.
Do not create a new App and do not use a personal access token.
The job uses a token for `mkobit/homelab` only, from the `renovate` environment, which must permit `main` only.
The token has write access to contents and pull requests.
It cannot change workflow files. The image is pinned by digest in [.github/renovate.Dockerfile](../../.github/renovate.Dockerfile) and its updates are manual.
Do not add `CODEOWNERS`: the repository has one owner, so it adds no review gate.
Per `BR-03`, Renovate and GitHub Actions must never hold NAS SSH keys, Tailscale keys, or private `age` keys.

[renovate.json](../../renovate.json) holds the update policy.
[.github/renovate-global.json](../../.github/renovate-global.json) limits what the runner can do with its token.

### Cooldown and merge policy

Renovate and Dependabot run weekly.

| Dependency | Cooldown | Merge |
| :--- | :--- | :--- |
| GitHub Actions (Dependabot) | 21 days | Manual. |
| Container images | 21 days for a tag, 14 days for a digest | Manual. CI does not pull or run the images. |
| Flake inputs and `flake.lock` | None | Manual. |
| Renovate image | 21 days (see the limit below) | Manual. |

`ghcr.io` and `lscr.io` give no release timestamps.
For these registries Renovate uses `minimumReleaseAgeBehaviour: "timestamp-optional"`, so the cooldown has no effect.
This includes the Renovate image.
`flake.lock` maintenance has no cooldown.

Renovate makes at most two PRs per hour by default and processes `flake.lock` maintenance last.
With one run per week, other PRs can block it every time.
Thus `prHourlyLimit` is `0`, and the limit of four open PRs does not apply to flake inputs or `flake.lock`.

Renovate does not use GitHub Dependabot alerts.
The owner does not want a second update system, so automated updates always follow the normal cooldown.

A security fix can skip the cooldown (owner decision 2026-12-25, `homelab-5ax`) when all these conditions are true:

- The problem is critical or high, and it affects how this repository uses the software.
- No version that is older than the cooldown fixes it.
- A person or an agent opens a separate manual PR. It gives the advisory, the release date, and the reason, and it pins the digest.
- The owner approves the merge. A stateful database version also needs the independent review.

### Manual merge

A person merges every dependency pull request. Do not enable auto-merge.
An automatic update of an action or of CI could change what auto-merge is able to do.
The `force` block in the global Renovate configuration keeps auto-merge off.

## Downstream implementation mapping

| Bead | Scope | Verification |
| :--- | :--- | :--- |
| `homelab-67x.2` | Human approval of ADR 0013 and Renovate hosting choice | `bd show homelab-67x.2` |
| `homelab-67x.3` | `config/images.json`, `modules/oci-policy.nix`, module updates, `TAG-PIN`, VM tests | `bash scripts/ci/test-policy-invariants.sh`, `bash scripts/ci/check-policy-invariants.sh`, `nix flake check` |
| `homelab-67x.4` | Workflow action pinning, `devShell` tools, `zizmor`, `flake-registry ""`, `--impure`/`.mise` checks | `zizmor --offline --persona pedantic .github/workflows/`, `actionlint`, `static-ci.yml` |
| `homelab-y7l` | Renovate configuration and workflow | `renovate-config-validator --strict` on both configuration files |
| `homelab-67x.5` | Non-blocking Trivy advisory workflow | Green scheduled/PR Trivy run |
