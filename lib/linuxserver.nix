# Podman options for the LinuxServer images: no root user, no capabilities, and a read-only system.
# scripts/app-credentials/test-images.sh tests these limits with each pinned image.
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
  "--mount=type=tmpfs,destination=/run,tmpfs-mode=0755,U=true"
  # Podman puts the container in its own cgroup, so MemoryMax on the unit does not limit it.
  "--memory=${memory}"
]
