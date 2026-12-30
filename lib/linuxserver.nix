# Shared settings for the LinuxServer images.
{

  # Podman options: no root user, no capabilities, and a read-only system.
  # scripts/app-credentials/test-images.sh tests these limits with each pinned image.
  limits =
    {
      uid,
      gid,
      memory ? "1g",
    }:
    [
      "--user=${toString uid}:${toString gid}"
      "--cap-drop=ALL"
      "--security-opt=no-new-privileges"
      "--read-only"
      # The start scripts write to /run and need to own it. Podman also makes a temporary /tmp.
      # The apps put a copy of their database there for a backup, so it counts as memory.
      "--mount=type=tmpfs,destination=/run,tmpfs-mode=0755,U=true"
      # Podman puts the container in its own cgroup, so MemoryMax on the unit does not limit it.
      "--memory=${memory}"
    ];

  # Reserve the numbers of the app processes with a locked account. Without it, NixOS could give the
  # same number to a person, who could then read the API keys. Two modules can use the same numbers.
  account =
    { uid, gid }:
    let
      group = "media-${toString gid}";
    in
    {
      users."media-${toString uid}" = {
        isSystemUser = true;
        inherit uid group;
        description = "Media apps";
      };
      groups.${group} = { inherit gid; };
    };
}
