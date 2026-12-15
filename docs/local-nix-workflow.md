# Safe local Nix evaluation workflow

## Run local Nix checks with Docker Compose

Use Docker Engine with the Compose plugin. Run these commands from the repository
root in Bash or Zsh.

```bash
snapshot_dir="$(mktemp -d)"
mkdir -m 755 "$snapshot_dir/source"
git archive HEAD | tar -x -C "$snapshot_dir/source"
export HOMELAB_NIX_SOURCE="$snapshot_dir/source"
nix_compose() { docker compose -f tools/local-nix/compose.yaml "$@"; }

nix_compose run --rm --build nix
```

The `nix` service shows the flake outputs, evaluates the flake and NAS
configuration, and runs the `nixfmt`, `statix`, and `deadnix` checks from
`flake.nix`. The image pins Nix by version and digest. Docker checks the
local Nix store during longer runs. The command's exit status reports the result
of the checks.

To check uncommitted changes, copy the files under test into the snapshot
before you run Compose. Keep private keys, plaintext secrets, and `.git` out of
the snapshot. The harness mounts only this snapshot and makes it read-only.
The Nix store is temporary, so each run can download dependencies again.

Compose uses its default bridge network for access to flake inputs and binary
caches. It publishes zero ports, drops all Linux capabilities, and prevents
processes from gaining new privileges. The harness mounts no Docker socket,
host home directory, or VPN device. The container provides the isolation
boundary because the inner Nix build sandbox is disabled. Run trusted source
and locked inputs on a workstation with a local Docker daemon.

See the [Compose service reference](https://docs.docker.com/reference/compose-file/services/)
and the [Nix settings reference](https://nix.dev/manual/nix/2.34/command-ref/conf-file.html).

## Update the flake lock file

Keep the same read-only snapshot. Run the update in the container and save
its output to a temporary file on the workstation. To update one input, add
its name after `update`.

```bash
new_lock="$(mktemp)"
if nix_compose build nix && nix_compose run --rm -T nix update > "$new_lock"; then
  diff -u flake.lock "$new_lock"
else
  rm -f "$new_lock"
fi
```

After you review the diff, use `cp -f "$new_lock" flake.lock` to apply the update
and `rm -f "$new_lock"` to remove the temporary file. See the
[Nix flake update reference](https://nix.dev/manual/nix/2.34/command-ref/new-cli/nix3-flake-update.html).

## Run the KVM check with Compose

Use an x86-64 Linux Docker host with a readable and writable `/dev/kvm` for
the automated VM check. Compose passes that device only to the `vm` service,
which runs `checks.x86_64-linux.vm-harness` with the mock Tailscale sidecar.

```bash
nix_compose run --rm --build vm
```

On Docker Desktop, the daemon runs inside a VM. The device must be available
to that daemon. Remove the source snapshot when you finish the Compose runs.

```bash
rm -rf "$snapshot_dir"
unset HOMELAB_NIX_SOURCE
```

## OpenShell Nix sandbox image

Use `openshell` with a Nix sandbox image as an alternative to raw `docker run` mounts.
`openshell` isolates the guest filesystem and enforces network policy around the sandbox.

- Create or enter an `openshell` sandbox configured with a Nix image.
- Copy only the needed repository files into the sandbox workspace, or run `nix flake check --no-build` inside the sandbox.
- Export only reviewed `flake.lock` changes back to your working tree.

## Check the production storage settings without hardware

For a production NAS, extend the base NAS configuration with
`nixosModules.nas-production` and the operator's hardware settings. The module
requires a unique ZFS host ID and a boot device. The existing `nas` and `nas-vm`
outputs remain fixtures for pre-hardware checks.

The flake check evaluates the production module with a synthetic host ID and
boot path. It checks that each missing setting fails on its own and that both
synthetic settings pass together. Evaluation does not access any disk.

For an offline preflight, evaluate the build output from the operator's flake
configuration. That configuration must import the base NAS and production
modules, along with the operator's hardware settings, including the real host
ID and boot device. Replace `<operator flake>` and `<name>` with the flake
reference and NixOS configuration name.

```bash
nix eval --raw --no-update-lock-file \
  '<operator flake>#nixosConfigurations.<name>.config.system.build.homelabProduction.drvPath'
```

This evaluates the system toplevel derivation and its production assertions.
It does not build or deploy the system and does not access live infrastructure.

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
