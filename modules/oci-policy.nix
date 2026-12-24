# Authoritative OCI image policy (ADR 0013): digest-pinned images only, no short-name registry search.
{ config, lib, ... }:

let
  ociImage = import ../lib/oci-image.nix { inherit lib; };
  containers = config.virtualisation.oci-containers.containers;
in
{
  config = {
    assertions = lib.mapAttrsToList (name: c: {
      assertion = ociImage.isPinned c.image;
      message = "virtualisation.oci-containers.containers.${name}.image must match <registry>/<repo>:<tag>@sha256:<64-hex> and must not use :latest (ADR 0013), got \"${c.image}\".";
    }) containers;

    virtualisation.containers.registries.settings.unqualified-search-registries = [ ];
    # Short-name aliases resolve names without the search list, so turn them off too.
    virtualisation.containers.shortnames.enable = false;
  };
}
