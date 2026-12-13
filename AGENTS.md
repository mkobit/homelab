# Agent Instructions

This project uses **bd** (beads) for issue tracking. Run `bd prime` for full workflow context, or read `.agents/skills/beads/SKILL.md`.

- Use `bd` for all task tracking; do not create markdown TODO lists.
- Use `bd remember` for persistent knowledge; do not create `MEMORY.md` files.
- **Git commits and sync**: Commit small, verified units of work when a task is decided and complete (use sentence-case commit messages). Sync Beads with `bd dolt push` and push/open a PR to `origin` when work is ready for CI and merge.

```bash
bd ready                # Find available work
bd show <id>            # View issue details
bd update <id> --claim  # Claim work
bd close <id>           # Complete work
```

## Non-Interactive Shell Commands

**ALWAYS use non-interactive flags** with file operations to avoid hanging on confirmation prompts.

Shell commands like `cp`, `mv`, and `rm` may be aliased to include `-i` (interactive) mode on some systems, causing the agent to hang indefinitely waiting for y/n input.

**Use these forms instead:**
```bash
# Force overwrite without prompting
cp -f source dest           # NOT: cp source dest
mv -f source dest           # NOT: mv source dest
rm -f file                  # NOT: rm file

# For recursive operations
rm -rf directory            # NOT: rm -r directory
cp -rf source dest          # NOT: cp -r source dest
```

**Other commands that may prompt:**
- `scp` - use `-o BatchMode=yes` for non-interactive
- `ssh` - use `-o BatchMode=yes` to fail instead of prompting
- `apt-get` - use `-y` flag
- `brew` - use `HOMEBREW_NO_AUTO_UPDATE=1` env var

## Project overview

This project builds a private, low-power local cloud that runs apps at home and keeps media and other data under the owner's control. The owner uses these apps and accesses their data from a phone and other enrolled devices. Local storage supports these apps and keeps files for long-term storage. The system can host more services over time.
Priorities: **Security (#1)** and **Durability (#1.5)**.

### Hard business rules (`BR-01`–`BR-07`)

- `BR-01` (Zero public ingress): No open router ports and no public reverse proxy; all remote access runs inside Tailscale. Never bind container ports to `0.0.0.0`.
- `BR-02` (Strict torrent VPN isolation): Isolate torrent traffic inside a VPN namespace/container with a hard killswitch. Keep non-torrent services outside the tunnel.
- `BR-03` (No plaintext secrets in Git): Never commit plaintext credentials, tokens, WireGuard keys, or private `age` keys. Encrypt secrets with `SOPS` + `age` (`*.sops.*`).
- `BR-04` (Power-loss metadata resilience): Use Copy-on-Write storage (`ZFS`) with scrubs, `SMART` checks, and clean shutdown handling.
- `BR-05` (Data-only offsite backups): Back up irreplaceable data (photos, documents, music, DB dumps, IaC); exclude OS images and replaceable movies/TV.
- `BR-06` (Storage-tier-safe backups): Match backup tooling to target storage semantics.
- `BR-07` (Periodic restore sanity checks): Run scheduled restore drills verifying keys, sample files (~100MB), and DB dump integrity.

### Technical pitfalls to guard against

- Do not set `copies=2` on a 2-drive ZFS mirror.
- Do not configure Intel QuickSync on an AMD APU (use AMD VA-API `/dev/dri/renderD128`; disable AV1 hardware decode on Vega).
- Do not add high-idle enterprise SAS3 HBAs (blows the 20W–30W target).
- Do not hardcode device paths, disk IDs, or mount points before hardware procurement.

### Key documentation

- Design decisions (ADRs): [docs/design/README.md](docs/design/README.md)
- Hardware procurement worksheet: [docs/hardware-worksheet.md](docs/hardware-worksheet.md)
- Beads taxonomy and formulas: [docs/beads-taxonomy.md](docs/beads-taxonomy.md)

### Agent authority boundaries

- **IaC Builder** (worktree-isolated): Authors IaC, container configs, CI checks, scripts, and tests. Must not access live NAS SSH, Tailscale keys, or private `age` keys.
- **Security / Design Gate**: Required review on changes to firewall/`nftables`/Tailscale (`BR-01`), VPN/`gluetun` (`BR-02`), `SOPS`/secrets (`BR-03`), `ZFS`/backup code (`BR-04`–`BR-07`), or stateful DB versions.
- **Human (`human` gate)**: Owns hardware procurement, `zpool create`, break-glass `age` custody, live deploys, and `BR-07` restore sign-off.

