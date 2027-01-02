{ config, lib, ... }:

{
  imports = [
    ./hardware.nix
    ./storage.nix
    ../../modules/alerting.nix
    ../../modules/app-credentials.nix
    ../../modules/app-networks.nix
    ../../modules/backups.nix
    ../../modules/bazarr.nix
    ../../modules/immich.nix
    ../../modules/jellyfin.nix
    ../../modules/navidrome.nix
    ../../modules/oci-policy.nix
    ../../modules/secrets.nix
    ../../modules/storage-zfs.nix
    ../../modules/tailscale.nix
    ../../modules/tailscale-sidecar.nix
    ../../modules/torrent-stack.nix
    ../../modules/vpn-netns.nix
  ];

  networking.hostName = lib.mkDefault "nas";

  # Reserve the numbers of the media apps also while all apps are off. If not, a person's
  # account could get the same number, and that person could later read the API keys.
  users =
    let
      linuxserver = import ../../lib/linuxserver.nix;
      ts = config.homelab.torrentStack;
    in
    lib.mkMerge [
      (linuxserver.account {
        uid = config.homelab.jellyfin.puid;
        gid = config.homelab.jellyfin.pgid;
      })
      (linuxserver.account {
        inherit (config.homelab.navidrome) uid gid;
      })
      (linuxserver.account {
        uid = ts.radarr.puid;
        gid = ts.radarr.pgid;
      })
      (linuxserver.account {
        uid = ts.sonarr.puid;
        gid = ts.sonarr.pgid;
      })
      (linuxserver.account {
        uid = ts.lidarr.puid;
        gid = ts.lidarr.pgid;
      })
      (linuxserver.account {
        uid = ts.prowlarr.puid;
        gid = ts.prowlarr.pgid;
      })
      (linuxserver.account {
        uid = config.homelab.bazarr.puid;
        gid = config.homelab.bazarr.pgid;
      })
      (linuxserver.account {
        uid = ts.qbittorrent.puid;
        gid = ts.qbittorrent.pgid;
      })
      {
        groups."media-${toString ts.mediaGid}" = {
          gid = ts.mediaGid;
        };
      }
    ];

  # Placeholder 8-character hex host ID required by ZFS; replace with a unique ID on bare metal.
  networking.hostId = lib.mkDefault "deadbeef";

  # Power-loss metadata resilience (BR-04): ZFS and periodic scrubs.
  boot.supportedFilesystems = [ "zfs" ];
  boot.zfs.forceImportRoot = false;

  services = {
    zfs.autoScrub.enable = true;

    # SMART monitoring: -n standby avoids waking spun-down HDDs for routine checks.
    # -M diminishing repeats a disk alert after 1, 2, 4, ... days. It needs a notification method.
    smartd = {
      enable = true;
      defaults.autodetected =
        "-a -o on -S on -n standby,q -s (S/../.././02|L/../../6/03)"
        + lib.optionalString config.homelab.alerting.enable " -M diminishing";
    };

    # Explicit OpenSSH hardening (BR-01). Does not enable sshd on its own.
    openssh.settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };

  # Failure alerts (ADR 0007). Without the secret files, the host only logs a warning.
  homelab.alerting.enable = lib.mkDefault true;

  # OCI container runtime (ADR 0001).
  virtualisation.podman = {
    enable = true;
    dockerCompat = false;
    autoPrune.enable = true;
  };
  virtualisation.oci-containers.backend = "podman";

  # Hardware transcoding: use AMD VA-API (/dev/dri/renderD128) on the AMD APU.
  # Do not configure Intel QuickSync; disable AV1 hardware decode on Vega iGPUs.
  hardware.graphics.enable = true;

  # Safe to set to "26.05" only before the first bare-metal install; never change after installation.
  system.stateVersion = "26.05";
}
