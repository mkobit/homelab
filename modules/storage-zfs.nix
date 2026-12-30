{ config, lib, ... }:

let
  cfg = config.homelab.storage;
  poolName = cfg.dataPoolName;
  deviceCount = builtins.length cfg.dataPoolDevices;
  poolMode =
    if deviceCount == 2 then
      "mirror"
    else if deviceCount >= 3 then
      "raidz1"
    else
      "";
in
{
  # ZFS snapshot automation (BR-04) matching config/sanoid/sanoid.conf tiers.
  services.sanoid = {
    enable = true;

    templates = {
      irreplaceable = {
        frequently = 0;
        hourly = 24;
        daily = 30;
        monthly = 12;
        yearly = 0;
        autosnap = true;
        autoprune = true;
      };

      media = {
        frequently = 0;
        hourly = 0;
        daily = 7;
        monthly = 0;
        yearly = 0;
        autosnap = true;
        autoprune = true;
      };
    };

    datasets = {
      "${poolName}/photos".useTemplate = [ "irreplaceable" ];
      "${poolName}/music".useTemplate = [ "irreplaceable" ];
      "${poolName}/documents".useTemplate = [ "irreplaceable" ];
      # Optional local snapshots for replaceable media; excluded from offsite restic backups (BR-05).
      "${poolName}/media".useTemplate = [ "media" ];
      # Hard-to-replace media moved from media; only a keeper backup job includes it (ADR 0004).
      "${poolName}/keepers".useTemplate = [ "media" ];
    };
  };

  # NixOS defines sanoid.service as Type=simple, so systemctl start returns before snapshots exist.
  # Use oneshot while keeping DynamicUser=true and zfs allow delegation intact (BR-04).
  systemd.services.sanoid.serviceConfig.Type = "oneshot";

  # The datasets have no fileSystems entries, so NixOS imports the pool only if it is in this list.
  # An operator creates the pool and then sets the mount point (docs/hardware-worksheet.md).
  boot.zfs.extraPools = lib.mkIf (cfg.dataPoolMountpoint != null) [ poolName ];

  assertions = [
    {
      assertion = cfg.dataPoolDevices == [ ] || cfg.dataPoolMountpoint != null;
      message = "homelab.storage.dataPoolMountpoint must be set when dataPoolDevices is set, because the pool is not mounted or imported without it.";
    }
  ];

  # Conditional disko definitions gated on abstract homelab.storage options so no
  # device paths or disk IDs are hardcoded before hardware procurement.
  disko.devices = lib.mkMerge [
    (lib.mkIf (cfg.bootDevice != null) {
      disk.boot = {
        type = "disk";
        device = cfg.bootDevice;
        content = {
          type = "gpt";
          partitions = {
            ESP = {
              size = "512M";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                mountOptions = [ "umask=0077" ];
              };
            };
            root = {
              size = "100%";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/";
              };
            };
          };
        };
      };
    })

    (lib.mkIf (cfg.dataPoolDevices != [ ]) {
      disk = builtins.listToAttrs (
        lib.imap0 (idx: dev: {
          name = "data-${toString idx}";
          value = {
            type = "disk";
            device = dev;
            content = {
              type = "gpt";
              partitions.zfs = {
                size = "100%";
                content = {
                  type = "zfs";
                  pool = poolName;
                };
              };
            };
          };
        }) cfg.dataPoolDevices
      );

      zpool.${poolName} = {
        type = "zpool";
        mode = poolMode;
        options.ashift = "12";
        rootFsOptions = {
          compression = "zstd";
          # Child datasets inherit this setting. The mirror provides redundancy.
          copies = "1";
          acltype = "posixacl";
          xattr = "sa";
          atime = "off";
          mountpoint = if cfg.dataPoolMountpoint != null then cfg.dataPoolMountpoint else "none";
        };
        datasets = {
          photos = {
            type = "zfs_fs";
            options."com.sun:auto-snapshot" = "false";
          };
          music = {
            type = "zfs_fs";
            options."com.sun:auto-snapshot" = "false";
          };
          documents = {
            type = "zfs_fs";
            options."com.sun:auto-snapshot" = "false";
          };
          media = {
            type = "zfs_fs";
            options."com.sun:auto-snapshot" = "false";
          };
          keepers = {
            type = "zfs_fs";
            options."com.sun:auto-snapshot" = "false";
          };
        };
      };
    })
  ];
}
