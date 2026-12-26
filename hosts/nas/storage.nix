{ lib, ... }:

{
  # Abstract storage options so no device paths, disk IDs, or mount points are hardcoded
  # before hardware procurement.
  # Note: Never set copies=2 on a 2-drive ZFS mirror.
  options.homelab.storage = {
    bootDevice = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Persistent /dev/disk/by-id path for the boot and OS drive.";
    };

    dataPoolName = lib.mkOption {
      type = lib.types.str;
      default = "tank";
      description = "Name of the primary ZFS data pool.";
    };

    dataPoolDevices = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "List of /dev/disk/by-id paths for the ZFS data pool.";
    };

    dataPoolMountpoint = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Base mountpoint for the ZFS data pool. Set it after you create the pool. NixOS then imports the pool at boot.";
    };
  };

  config = {
    boot.loader.systemd-boot.enable = lib.mkDefault true;

    # Use periodic file system TRIM for the OS NVMe.
    services.fstrim.enable = true;

    fileSystems."/" = {
      device = lib.mkDefault "/dev/disk/by-label/nixos";
      fsType = lib.mkDefault "ext4";
    };
  };
}
