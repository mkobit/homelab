# Shared OCI image reference grammar (ADR 0013).
# Pattern: <registry>/<repo>:<tag>@sha256:<64 lowercase hex>.
{ lib }:

rec {
  pattern = "[a-z0-9.-]+/[a-z0-9._/-]+:[^:@]+@sha256:[0-9a-f]{64}";

  isPinned = ref: builtins.match pattern ref != null && builtins.match ".*:latest@.*" ref == null;

  imageType = lib.types.addCheck lib.types.str isPinned // {
    description = "OCI image reference pinned as <registry>/<repo>:<tag>@sha256:<digest> (never :latest)";
  };

  catalog = builtins.fromJSON (builtins.readFile ../config/images.json);
}
