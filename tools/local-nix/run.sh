#!/bin/sh
set -eu

case "${1:-}" in
  check)
    nix flake show --no-update-lock-file path:/source
    nix flake check --no-build --no-update-lock-file path:/source
    nix eval --no-update-lock-file path:/source#nixosConfigurations.nas.config.system.build.toplevel.drvPath
    exec nix build --no-link --no-update-lock-file --print-build-logs \
      path:/source#checks.x86_64-linux.nixfmt \
      path:/source#checks.x86_64-linux.statix \
      path:/source#checks.x86_64-linux.deadnix
    ;;
  vm)
    if [ ! -c /dev/kvm ] || ! ( : <> /dev/kvm ); then
      printf '%s\n' 'The VM check requires a usable /dev/kvm on the Docker host.' >&2
      exit 1
    fi
    exec nix build --no-link --no-update-lock-file --print-build-logs \
      path:/source#checks.x86_64-linux.vm-harness
    ;;
  update)
    shift
    lock_file="$(mktemp)"
    cp -f /source/flake.lock "$lock_file"
    nix flake update --flake path:/source --output-lock-file "$lock_file" "$@" >&2
    cat "$lock_file"
    ;;
  *)
    exec "$@"
    ;;
esac
