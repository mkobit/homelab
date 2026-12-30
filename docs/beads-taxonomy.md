# Beads taxonomy and workflow

This project tracks work with `bd` (Beads) and Dolt sync (`bd dolt push` and `bd dolt pull`).

## Issue types

Use only these built-in `bd` issue types:

- `epic`: Milestone or subsystem initiative that groups child issues.
- `task`: Scoped, verifiable implementation unit of work.
- `bug`: Defect or regression.
- `chore`: Maintenance, hygiene, or recurring operational check.
- `decision`: Architectural or product choice backed by an ADR in `docs/design/`.
- `spike`: Timeboxed investigation to resolve uncertainty before implementation.
- `gate`: Explicit stop point (`human` or `blocked-external`) that blocks downstream work.

## Labels

### Routing labels

Assign exactly one mutually exclusive routing label to each issue:

- `agent-ready`: Scoped implementation task requiring zero design decisions, zero credentials, and zero physical hardware.
- `human`: Work that requires human judgment, credentials, spending, or physical hardware actions.
- `blocked-external`: Work waiting on procurement, shipping, or an external gate such as `gh:pr` or `gh:run`.

Reserve `agent-ready` strictly for scoped implementation tasks requiring zero design decisions, zero credentials, and zero hardware.
Do not use `needs-decision`, `needs-design`, `needs-egm`, or `discovery` labels.
Model open choices with `type = decision` and investigations with `type = spike`.
Link follow-up work with `discovered-from` dependencies instead of a `discovery` label.

### Subsystem labels

Tag each issue with one or more coarse domain labels:

- `hw`: Compute, storage hardware, power, UPS, and drive burn-in.
- `iac`: NixOS host configuration, OCI modules, flake checks, and CI workflows.
- `net`: Tailscale mesh, ACLs, host `nftables`, and torrent VPN isolation.
- `sec`: `SOPS`, `age` key custody, `/run/secrets`, and security verification.
- `storage`: ZFS pools, datasets, `sanoid` snapshots, scrubs, and `smartd`.
- `backups`: Offsite `restic` backups, atomic DB dumps, failure alerts, and `BR-07` restore drills.
- `media`: Immich, music server, Jellyfin, `*arr` stack, books, and travel clients.

## Formulas

Reusable workflows live in `.beads/formulas/*.formula.toml`:

- `egm-decision`: Run multi-perspective critique (`spike`) -> write ADR in `docs/design/` (`task`) -> `human` approval (`gate`).
- `add-service`: Review the threats (`agent-ready`) -> implement service with storage and backup wiring (`agent-ready`) -> configure secrets and live deploy (`human` `gate`).
- `restore-drill`: Run periodic `BR-07` restore checks and record evidence.
- `hardware-price-check`: Check current prices and stock against [docs/hardware-worksheet.md](hardware-worksheet.md).
