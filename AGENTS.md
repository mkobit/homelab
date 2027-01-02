# Agent instructions

This project uses `bd` (Beads) for issue tracking. Run `bd prime` for workflow context, or read [.agents/skills/beads/SKILL.md](.agents/skills/beads/SKILL.md).

- Use `bd` for task tracking; do not create markdown TODO lists.
- Use `bd remember` for persistent knowledge; do not create `MEMORY.md` files.
- Commit small, verified units of work when a task is decided and complete. Use sentence-case commit messages.
- Sync Beads with `bd dolt push` and push/open a PR to `origin` when work is ready for CI and merge.

## Project overview

This project builds a private, low-power local cloud that runs household apps and keeps media and other data under the owner's control.
Priorities: **Security (#1)** and **Durability (#1.5)**.

### Household

- The household includes young kids. TV playback must be simple to use.
- This repository and its Beads data are public. Do not record personal or family details.
- Prefer Chromecast (casting and YouTube). Another TV device is acceptable.
- Jellyfin may be open on the home network. It must also work away from home, through Tailscale. `BR-01` still applies.

### Hard business rules (`BR-01`–`BR-07`)

- `BR-01` (Zero public ingress): No open router ports and no public reverse proxy; all remote access runs inside Tailscale. Never bind container ports to `0.0.0.0`.
- `BR-02` (Strict torrent VPN isolation): Isolate torrent traffic inside a VPN namespace/container with a hard killswitch. Keep non-torrent services outside the tunnel.
- `BR-03` (No plaintext secrets in Git): Never commit plaintext credentials, tokens, WireGuard keys, or private `age` keys. Encrypt secrets with `SOPS` + `age` (`*.sops.*`).
- `BR-04` (Power-loss metadata resilience): Use Copy-on-Write storage (`ZFS`) with scrubs, `SMART` checks, and clean shutdown handling.
- `BR-05` (Data-only offsite backups): Back up irreplaceable data (photos, documents, music, DB dumps, IaC); exclude OS images and replaceable movies/TV.
- `BR-06` (Storage-tier-safe backups): Match backup tooling to target storage semantics.
- `BR-07` (Periodic restore sanity checks): Run scheduled restore drills verifying keys, sample files (~100MB), and DB dump integrity.

### Technical pitfalls to guard against

- Do not set `copies=2` on a 2-drive ZFS mirror (gives no extra drive-failure protection over the mirror).
- Do not configure Intel QuickSync on an AMD APU (use AMD VA-API `/dev/dri/renderD128`; disable AV1 hardware decode on Vega).
- Do not add high-idle enterprise SAS3 HBAs (exceeds the 20W–30W target).
- Do not add an app, a path between apps, a shared folder, or internet access without the threat review in [ADR 0016](docs/design/0016-app-network-isolation.md#threat-review-for-each-app).
- Do not hardcode device paths, disk IDs, or mount points before hardware procurement.
- Always lock GitHub Actions with `actions.lock`: use `uses: owner/action@vX.Y.Z` with no version comment and no SHA pin, then run `gh actions-lock --no-narrow`.

### Key documentation

- Design decisions (ADRs): [docs/design/README.md](docs/design/README.md)
- Hardware procurement worksheet: [docs/hardware-worksheet.md](docs/hardware-worksheet.md)
- Beads taxonomy and formulas: [docs/beads-taxonomy.md](docs/beads-taxonomy.md)

### Agent authority boundaries

- **IaC Builder** (worktree-isolated): Authors IaC, container configs, CI checks, scripts, and tests. Must not access live NAS SSH, Tailscale keys, or private `age` keys.
- **Security / Design Gate**: Required review on changes to firewall/`nftables`/Tailscale (`BR-01`), VPN/`gluetun` (`BR-02`), `SOPS`/secrets (`BR-03`), `ZFS`/backup code (`BR-04`–`BR-07`), or stateful DB versions.
- **Human (`human` gate)**: Owns hardware procurement, `zpool create`, break-glass `age` custody, live deploys, and `BR-07` restore sign-off.

