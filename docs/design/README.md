# Architecture and design decisions

Core project decisions are recorded here as Architecture Decision Records (ADRs) after Elephant-Goldfish Model (EGM) review and linked to `bd` decision beads.

| ID | Title | Status | Related rules |
| :--- | :--- | :--- | :--- |
| [0001](0001-os-and-iac-stack.md) | OS and IaC stack: NixOS vs Debian 13 + `pyinfra` | Accepted | `BR-01`–`BR-04` |
| [0002](0002-secrets-and-custody.md) | Secrets and break-glass `age` custody | Accepted | `BR-03` |
| [0003](0003-networking-and-access.md) | Tailscale overlay, Eero LAN, and VPN isolation | Accepted | `BR-01`, `BR-02` |
| [0004](0004-backups-and-volume-isolation.md) | Volume isolation, alerting, and offsite backup architecture | Accepted | `BR-04`–`BR-07` |
| [0005](0005-network-security-verification.md) | Network security verification and hardening | Accepted | `BR-01`, `BR-02` |
| [0006](0006-agentic-workflow-ci-and-module-architecture.md) | Agentic workflow, CI, and module architecture | Accepted | `BR-01`–`BR-07` |
| [0007](0007-alerting-and-notifications.md) | Failure alerting and notifications | Accepted | `BR-01`–`BR-07` |
| [0008](0008-observability-and-logging.md) | Observability, metrics, rotating logs, and admin dashboard | Accepted | `BR-01`–`BR-07` |
| [0009](0009-immich-photos.md) | Immich multi-user photos, migration, backup, and ML architecture | Accepted | `BR-01`–`BR-07` |
| [0010](0010-music-spotify-and-ai-curation.md) | Music server, Spotify wishlist importer, and AI curation | Accepted | `BR-01`–`BR-07` |
| [0011](0011-ebooks-and-audiobooks.md) | Ebooks and audiobooks | Accepted | `BR-01`–`BR-07` |
| [0012](0012-home-assistant.md) | Home Assistant deployment, LAN/IoT isolation, and backup architecture | Proposed | `BR-01`–`BR-07` |
| [0013](0013-supply-chain-security.md) | Supply-chain security, pinning, and update policy | Accepted | `BR-01`–`BR-07` |
| [0014](0014-torrent-control-plane-tcp-bridge.md) | Loopback TCP bridge for torrent and `*arr` control plane | Accepted | `BR-01`–`BR-03` |
| [0015](0015-deploy-and-rollback.md) | Manual NAS deployment and rollback | Proposed | `BR-01`, `BR-03`, `BR-04` |
| [0016](0016-app-network-isolation.md) | One network for each app | Accepted | `BR-01`, `BR-02` |
| [0017](0017-single-sign-in.md) | Single sign-in for household and administrator apps | Accepted | `BR-01`–`BR-03` |

## Related guides

- [Safe local Nix evaluation workflow](../local-nix-workflow.md)

- [Travel TV runbook](../travel-tv-runbook.md)

- [NAS deployment workflow](../deploy-workflow.md)

- [App credentials](../app-credentials.md)

- [Local cloud requirements for apps, media, and networking](local-cloud-requirements.md)
