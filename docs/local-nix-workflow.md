# Safe local Nix evaluation workflow

Use isolated containers or sandboxes when you evaluate Nix flakes or update `flake.lock` locally.

## Why broad Docker host mounts are unsafe

Broad mounts such as `docker run -v "$PWD":/work` or host-root mounts expose the host and repository to unnecessary risk.

- A writable bind mount lets container processes modify or delete repository files, `.git` history, and untracked files.
- A host-root mount exposes host credentials, SSH keys, `age` keys, and system files to container processes.
- Pure-looking Nix commands can still touch unexpected paths if a flake input or tool is misconfigured.

Keep host-root mounts disabled and never mount the live repository as writable for routine checks.

## Read-only mount for pure evaluation and static checks

Mount the repository as read-only when you run evaluation and lint checks.

```bash
docker run --rm \
  --mount "type=bind,source=$(pwd),target=/work,readonly" \
  -w /work \
  -e NIX_CONFIG="experimental-features = nix-command flakes" \
  nixos/nix:latest \
  sh -c '
    nix flake show &&
    nix flake check --no-build &&
    nix eval .#nixosConfigurations.nas.config.system.build.toplevel.drvPath &&
    nixfmt --check $(find . -name "*.nix") &&
    statix check . &&
    deadnix --fail .
  '
```

Use a clean copy of the repository if you want to test uncommitted changes without exposing `.git` state.

## Isolated temporary directory for `flake.lock` updates

`nix flake update` and `nix flake lock` must write `flake.lock`.
Run those commands against a temporary directory that holds only tracked repository files.

1. Create an isolated temporary directory with `mktemp -d`.
2. Export tracked files into the temporary directory with `git archive HEAD | tar -x -C "$workdir"`.
3. Mount only `"$workdir"` into the container and run `nix flake update` or `nix flake lock`.
4. Inspect the difference between `"$workdir/flake.lock"` and `flake.lock`.
5. Copy only `flake.lock` back to the repository with `cp -f`.
6. Remove the temporary directory with `rm -rf`.

```bash
workdir="$(mktemp -d)"
git archive HEAD | tar -x -C "$workdir"

docker run --rm \
  --mount "type=bind,source=$workdir,target=/work" \
  -w /work \
  -e NIX_CONFIG="experimental-features = nix-command flakes" \
  nixos/nix:latest \
  nix flake update

diff -u flake.lock "$workdir/flake.lock" || true
cp -f "$workdir/flake.lock" flake.lock
rm -rf "$workdir"
```

## OpenShell Nix sandbox image

Use `openshell` with a Nix sandbox image as an alternative to raw `docker run` mounts.
`openshell` isolates the guest filesystem and enforces network policy around the sandbox.

- Create or enter an `openshell` sandbox configured with a Nix image.
- Copy only the needed repository files into the sandbox workspace, or run `nix flake check --no-build` inside the sandbox.
- Export only reviewed `flake.lock` changes back to your working tree.

## Local QEMU VM harness

Use the `nas-vm` profile in [hosts/nas-vm/default.nix](../hosts/nas-vm/default.nix) to test the NAS configuration locally without hardware or secrets.
The VM mounts `/var/lib/media` as `tmpfs`, enables automatic `root` login on the serial console, and starts a loopback-only mock Tailscale sidecar (`smoke`).

Evaluate, build, and start the VM:

```bash
nix eval .#packages.x86_64-linux.nas-vm.drvPath
nix build .#nas-vm
nix run .#nas-vm
```

Run these commands inside the VM console to verify runtime state:

- Check Podman availability: `podman --version`
- Check firewall rules (`41641` open, `8096` closed): `nft list ruleset`
- Check `tmpfs` storage mount: `findmnt -n -o FSTYPE /var/lib/media`
- Check mock sidecar service and socket: `systemctl status tailscale-sidecar-smoke.service` and `test -S /run/tailscale-sidecar-smoke/tailscaled.sock`

Run the automated VM verification test:

```bash
nix build .#checks.x86_64-linux.vm-harness --print-build-logs
```

## Related files

- [flake.nix](../flake.nix) defines NixOS configurations, devShell packages, and flake checks.
- [hosts/nas/default.nix](../hosts/nas/default.nix) defines the base NAS host configuration.
- [hosts/nas-vm/default.nix](../hosts/nas-vm/default.nix) defines the local QEMU VM profile.
- [docs/design/README.md](design/README.md) lists the architecture decision records.
