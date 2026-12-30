{
  pkgs,
  fixture,
  productionModule,
}:

let
  inherit (pkgs) lib;
  bootDevice = "/dev/disk/by-id/synthetic-nas-boot";

  productionFor =
    hardwareSettings:
    fixture.extendModules {
      modules = [
        productionModule
        hardwareSettings
      ];
    };

  hasProductionOutput =
    configuration: builtins.hasAttr "homelabProduction" configuration.config.system.build;

  productionOutputEvaluates =
    hardwareSettings:
    let
      production = productionFor hardwareSettings;
    in
    (builtins.tryEval production.config.system.build.homelabProduction.drvPath).success;

  validProduction = productionFor {
    networking.hostId = "1234abcd";
    homelab.storage.bootDevice = bootDevice;
  };

  fullStack = productionFor {
    networking.hostId = "1234abcd";
    homelab = {
      storage = {
        bootDevice = bootDevice;
        dataPoolMountpoint = "/tank";
      };
      firewall.lanInterfaces = [ "eth1" ];
      secrets.enable = true;
      appCredentials = {
        enable = true;
        sopsFile = ./nas-production.nix;
      };
      vpnNetns = {
        enable = true;
        configFile = "/run/secrets/wg.conf";
        addresses = [ "10.200.0.2/24" ];
      };
      torrentStack.enable = true;
      jellyfin = {
        enable = true;
        lanAccess = {
          enable = true;
          address = "192.168.1.10";
          interface = "eth1";
          sourceRanges = [ "192.168.1.0/24" ];
        };
      };
      navidrome.enable = true;
      bazarr.enable = true;
      backups = {
        enable = true;
        prepare.postgresql = false;
      };
      alerting = {
        enable = true;
        ntfy.tokenFile = "/run/secrets/alerting-ntfy-token";
        dms.enable = true;
      };
    };
  };

  fullCfg = fullStack.config;
  fullApps = fullCfg.homelab.appNetworks.apps;
  networkedApps = lib.filterAttrs (_: app: app.number != null) fullApps;
  enabledSidecars = lib.filterAttrs (_: sidecar: sidecar.enable) fullCfg.homelab.tailscaleSidecars;
  expectedWatched = [
    "restic-backups-offsite"
    "sanoid"
    "sanoid-snapshot-check"
    "smartd"
    "zfs-zed"
    "zfs-import-tank"
    "zfs-mount"
    "zfs-scrub"
    "tailscale-key-expiry-check"
    "netns@vpn"
    "wg-netns"
    "vpn-ip-leak-check"
    "podman-jellyfin"
    "podman-navidrome"
    "podman-bazarr"
    "podman-qbittorrent"
    "podman-prowlarr"
    "podman-radarr"
    "podman-sonarr"
    "podman-lidarr"
    "app-setup-jellyfin"
    "app-setup-navidrome"
    "app-setup-prowlarr"
    "app-setup-radarr"
    "app-setup-sonarr"
    "app-setup-lidarr"
    "app-prepare-bazarr"
    "app-prepare-qbittorrent"
    "tailscale-sidecar-jellyfin"
    "tailscale-sidecar-jellyfin-serve"
    "tailscale-sidecar-jellyfin-key-expiry-check"
    "tailscale-sidecar-navidrome"
    "tailscale-sidecar-navidrome-serve"
    "tailscale-sidecar-navidrome-key-expiry-check"
    "tailscale-sidecar-bazarr"
    "tailscale-sidecar-bazarr-serve"
    "tailscale-sidecar-bazarr-key-expiry-check"
  ];
in
assert builtins.isString fixture.config.system.build.toplevel.drvPath;
assert !(hasProductionOutput fixture);
assert !(productionOutputEvaluates { networking.hostId = "1234abcd"; });
assert
  !(productionOutputEvaluates {
    networking.hostId = "DEADBEEF";
    homelab.storage.bootDevice = bootDevice;
  });
assert !(productionOutputEvaluates { homelab.storage.bootDevice = bootDevice; });
# An app without credentials from sops can be open to the first visitor (ADR 0017).
assert
  !(productionOutputEvaluates {
    networking.hostId = "1234abcd";
    homelab.storage.bootDevice = bootDevice;
    homelab.navidrome.enable = true;
  });
assert productionOutputEvaluates {
  networking.hostId = "1234abcd";
  homelab = {
    storage.bootDevice = bootDevice;
    navidrome.enable = true;
    appCredentials = {
      enable = true;
      sopsFile = ./nas-production.nix;
    };
  };
};
assert (hasProductionOutput validProduction);
assert
  validProduction.config.system.build.homelabProduction.drvPath
  == validProduction.config.system.build.toplevel.drvPath;
# Full enabled stack must evaluate cleanly with no port, bridge, sidecar, or policy conflicts.
assert (hasProductionOutput fullStack);
assert fullCfg.system.build.homelabProduction.drvPath == fullCfg.system.build.toplevel.drvPath;
assert builtins.length (lib.attrNames fullApps) == 8;
assert lib.allUnique (lib.mapAttrsToList (_: app: app.port) fullApps);
assert lib.allUnique (lib.mapAttrsToList (_: app: app.number) networkedApps);
assert fullApps.qbittorrent.number == null;
assert lib.allUnique (lib.mapAttrsToList (_: sidecar: sidecar.hostname) enabledSidecars);
assert lib.all (sidecar: sidecar.upstreamHost == "127.0.0.1") (lib.attrValues enabledSidecars);
assert fullCfg.networking.firewall.trustedInterfaces == [ "lo" ];
assert fullCfg.networking.firewall.allowedTCPPorts == [ ];
assert lib.all (iface: lib.elem iface fullCfg.networking.dhcpcd.denyInterfaces) (
  [
    "veth*"
    "podman*"
    "br-*"
  ]
  ++ map (name: "br-${name}") (lib.attrNames networkedApps)
);
assert lib.all (name: lib.hasAttr name fullCfg.homelab.appCredentials.sopsSecrets) [
  "apps/jellyfin/password"
  "apps/navidrome/password"
  "apps/bazarr/password"
  "apps/bazarr/api_key"
  "apps/qbittorrent/password"
  "apps/qbittorrent/api_key"
  "apps/prowlarr/password"
  "apps/prowlarr/api_key"
  "apps/radarr/password"
  "apps/radarr/api_key"
  "apps/sonarr/password"
  "apps/sonarr/api_key"
  "apps/lidarr/password"
  "apps/lidarr/api_key"
];
assert lib.all (unit: lib.elem unit fullCfg.homelab.alerting.watchedUnits) expectedWatched;
pkgs.runCommand "nas-production-check" { } "touch $out"
