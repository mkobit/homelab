# Beads taxonomy and workflow

This project uses `bd` (Beads) with Dolt sync (`bd dolt push` / `bd dolt pull`).

## Issue types

Use built-in `bd` types only:

- `epic`: Milestone or subsystem initiative containing child issues.
- `task`: Scoped, verifiable unit of work.
- `bug`: Defect or regression.
- `chore`: Maintenance, hygiene, or recurring operational check.
- `decision`: Architectural or product choice backed by a `docs/design/` ADR.
- `spike`: Timeboxed investigation (`needs-egm`) to resolve uncertainty before implementation.
- `gate`: Explicit stop point (`human` or `blocked-external`) that blocks downstream work.

## Labels

### Work class and routing

- `agent-ready`: Scoped, unblocked, and verifiable without human input.
- `human`: Requires human judgment, credentials, spending, or physical hardware action.
- `needs-decision`: Blocked on an open architectural or product choice.
- `needs-design`: Requires multi-perspective design (using Elephant-Goldfish Model) before implementation.
- `discovery`: Filed via `discovered-from` during another bead.
- `blocked-external`: Waiting on procurement, shipping, or an external gate (`gh:pr`, `gh:run`).

### Subsystem and domain

- `hw:compute`: AM4 APU, motherboard, RAM, cooler, case.
- `hw:storage`: NVMe boot/app tier, CMR HDDs, drive burn-in.
- `hw:power`: UPS, `nut`, ASPM/C-states, wattage, acoustics.
- `iac:os`: Host OS baseline, declarative disk layout, rebuild tooling.
- `iac:ci`: GitHub Actions, `gitleaks`, invariant guards, VM tests.
- `net:tailscale`: Tailscale ACLs, MagicDNS, Eero LAN, travel access.
- `net:vpn`: Torrent VPN isolation, `gluetun`/netns, killswitch tests.
- `sec:secrets`: `SOPS`, `age`, KeePassXC, YubiKey custody.
- `storage:zfs`: ZFS mirror, datasets, `sanoid`, scrubs, `smartd`.
- `backups:offsite`: Volume-transparent offsite backup and `BR-07` restore drills.
- `media:photos`: Immich, multi-user household sharing, Google Photos migration.
- `media:music`: Music server (Navidrome/alternatives) and Spotify playlist/likes mirror.
- `media:video`: Jellyfin, AMD VA-API transcoding, `*arr` stack.
- `media:books`: Ebooks and audiobooks.
- `client:travel`: Travel Google TV box, hotel Wi-Fi, offline playback.
- `client:mobile`: Phones, laptops, household member onboarding.
- `ai:curation`: Isolated agentic media recommendations and playlist grouping.

## Formulas

Reusable workflows live in `.beads/formulas/*.formula.toml`:

- `egm-decision`: Run Elephant-Goldfish critique, write `docs/design/` ADR, open `human` gate.
- `add-service`: Storage-tier placement -> IaC/container definition -> backup inclusion -> `human` gate.
- `restore-drill`: Periodic `BR-07` restore sanity check and evidence log.
- `hardware-price-check`: Periodic price and stock check against [docs/hardware-worksheet.md](hardware-worksheet.md).
