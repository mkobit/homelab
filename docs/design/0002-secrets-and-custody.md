# ADR 0002: Secrets and break-glass `age` custody

Status: **Accepted** (`homelab-xf8.2`)

## Interface separation

Keep secret consumption decoupled from the custody mechanism:
- Services read secrets only from `/run/secrets/<name>` (`tmpfs` mounted by `sops-nix`).
- `.sops.yaml` separates the host runtime key, operator key (YubiKey or KeePass), and offline break-glass key so any single recipient can be rotated or swapped without changing application configs.

## Context

`BR-03` forbids plaintext secrets or private decryption keys in Git, while requiring unattended service restarts and rapid total-failure rebuilds if the boot NVMe dies.
The operator currently uses KeePass (`KeePassXC` `.kdbx`) and is open to adding a hardware key (YubiKey).

## Options evaluated

| Option | Decryption recipients | Survives NVMe + 1 token loss | Trade-offs |
| :--- | :--- | :--- | :--- |
| (a) KeePass-only | Host key + software `age` key in `.kdbx` | Yes (if `.kdbx` replicated off-NAS) | Software key resides in RAM when unlocked; no hardware touch proof |
| (b) KeePass + 1 YubiKey | Host key + YubiKey PIV (`age-plugin-yubikey`) + break-glass `age` key in `.kdbx` | Yes | ~$55–$75; requires `pcscd` + `age-plugin-yubikey`; must avoid circular `.kdbx` lock |
| (c) Two YubiKeys | Host key + YubiKey 1 + YubiKey 2 | Only with software backup | ~$110–$150; physical theft/fire risk without offline software key |

## Recommendation

Adopt **Option (b) (KeePass + 1 YubiKey)** as the target design, with **Option (a)** as the Day-1 baseline before hardware key purchase:

1. **Machine identity**: Dedicated host key on the NAS NVMe (e.g. `ssh-to-age` from `/etc/ssh/ssh_host_ed25519_key`) for unattended boot into `tmpfs` (`/run/secrets`). Never backed up off-host; rotate via `sops updatekeys` on rebuild.
2. **Operator identity**: YubiKey PIV slot via `age-plugin-yubikey` (`--touch-policy=always`).
3. **Break-glass identity**: Dedicated software `AGE-SECRET-KEY-1...` stored in KeePassXC `.kdbx` (replicated on >=2 off-NAS devices) plus an offline paper backup.

## Mandatory custody invariants

- Never require the sole YubiKey to unlock the `.kdbx` copy holding the break-glass `age` key (breaks circular dependency).
- Verify secret decryption inside a fresh VM using only `.kdbx` and Git before closing `BR-03` setup.
