{
  config,
  lib,
  pkgs,
  ...
}:

let
  ociImage = import ../lib/oci-image.nix { inherit lib; };
  cfg = config.homelab.torrentStack;
  vpnCfg = config.homelab.vpnNetns;
  vpnNs = vpnCfg.namespace;
  netnsPath = "/run/netns/${vpnNs}";
  resolvConfPath = "/etc/netns/${vpnNs}/resolv.conf";

  vpnNeeded = cfg.qbittorrent.enable || (cfg.prowlarr.enable && cfg.prowlarr.useVpnNamespace);

  defaultDataRoot =
    if (config.homelab.storage.dataPoolMountpoint or null) != null then
      "${config.homelab.storage.dataPoolMountpoint}/media"
    else
      "/var/lib/media";

  mkServiceOptions =
    {
      description,
      defaultImage,
      defaultPort,
      defaultEnable ? true,
      extra ? { },
    }:
    {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = defaultEnable;
        description = "Enable ${description}.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = defaultPort;
        description = "WebUI/API port for ${description}.";
      };

      environmentFiles = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Runtime environment files (for example SOPS-decrypted /run/secrets/* paths, never /nix/store).";
      };
    }
    // {
      image = lib.mkOption {
        type = ociImage.imageType;
        default = defaultImage;
        description = "Pinned OCI container image for ${description} (never :latest).";
      };
    }
    // extra;

  mkImportManagerOptions =
    args:
    mkServiceOptions (
      args
      // {
        extra.readOnlyDownloads = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Mount /data/downloads read-only for copy imports. The downloader
            keeps write access to staging. Disable this option if the manager
            needs to move or delete staged files.
          '';
        };
      }
    );

  commonEnv = {
    PUID = toString cfg.puid;
    PGID = toString cfg.pgid;
    TZ = cfg.timezone;
  };

  allEnvFiles =
    lib.optionals cfg.qbittorrent.enable cfg.qbittorrent.environmentFiles
    ++ lib.optionals cfg.prowlarr.enable cfg.prowlarr.environmentFiles
    ++ lib.optionals cfg.radarr.enable cfg.radarr.environmentFiles
    ++ lib.optionals cfg.sonarr.enable cfg.sonarr.environmentFiles
    ++ lib.optionals cfg.lidarr.enable cfg.lidarr.environmentFiles
    ++ lib.optionals cfg.bazarr.enable cfg.bazarr.environmentFiles;

  mkArrContainer =
    name: svcCfg: mediaSubdir:
    lib.optionalAttrs svcCfg.enable {
      ${name} = {
        inherit (svcCfg) image environmentFiles;
        ports = [ "127.0.0.1:${toString svcCfg.port}:${toString svcCfg.port}" ];
        environment =
          commonEnv
          # Overrides the saved setting: private and loopback clients must also sign in.
          // lib.optionalAttrs (managers ? ${name}) { "${lib.toUpper name}__AUTH__REQUIRED" = "Enabled"; };
        networks = lib.optionals (managers ? ${name}) managerNetworks;
        volumes = [
          "${cfg.configRoot}/${name}:/config"
          "${cfg.dataRoot}/${mediaSubdir}:/data/${mediaSubdir}"
          (
            "${cfg.dataRoot}/downloads:/data/downloads"
            + lib.optionalString (svcCfg.readOnlyDownloads or false) ":ro"
          )
        ];
      };
    };

  prowlarrInVpn = cfg.prowlarr.enable && cfg.prowlarr.useVpnNamespace;
  managers = lib.filterAttrs (_: manager: manager.enable) {
    inherit (cfg) radarr sonarr lidarr;
  };

  # Web UIs inside the VPN namespace.
  controlPorts =
    lib.optionalAttrs cfg.qbittorrent.enable { qbt = cfg.qbittorrent.port; }
    // lib.optionalAttrs prowlarrInVpn { prowlarr = cfg.prowlarr.port; };

  # Internet access for the managers and Prowlarr: TCP 443 and DNS only.
  egressEnabled = managers != { } || (cfg.prowlarr.enable && !prowlarrInVpn);
  egressBridge = {
    interface = "podman-arr";
    subnet = "10.89.97.0/24";
    gateway = "10.89.97.1";
  };

  # Only the managers use this bridge, to reach the control sockets on its gateway.
  controlEnabled = managers != { } && controlPorts != { };
  controlBridge = {
    interface = "br-arr-ctrl";
    subnet = "10.89.98.0/29";
    gateway = "10.89.98.1";
  };

  managerNetworks = [ "podman-arr" ] ++ lib.optional controlEnabled "podman-arr-ctrl";

  # A Podman prune deletes unused networks, so restore the files before each start.
  restoreNetworks = "${pkgs.coreutils}/bin/ln -sf -t /etc/containers/networks ${
    lib.concatMapStringsSep " " (name: "/etc/static/containers/networks/${name}.json") managerNetworks
  }";

  mkNetwork =
    {
      name,
      bridge,
      internal,
    }:
    {
      "containers/networks/${name}.json".source = (pkgs.formats.json { }).generate "${name}.json" {
        inherit name internal;
        id = builtins.hashString "sha256" name;
        driver = "bridge";
        network_interface = bridge.interface;
        created = "2026-01-01T00:00:00Z";
        subnets = [ { inherit (bridge) subnet gateway; } ];
        ipv6_enabled = false;
        dns_enabled = !internal;
        ipam_options.driver = "host-local";
      };
    };
in
{
  options.homelab.torrentStack = {
    enable = lib.mkEnableOption "torrent and *arr OCI container stack wired to vpn-netns";

    puid = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      description = "Numeric UID passed to OCI containers via PUID.";
    };

    pgid = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      description = "Numeric GID passed to OCI containers via PGID.";
    };

    timezone = lib.mkOption {
      type = lib.types.str;
      default = "UTC";
      description = "Timezone passed to OCI containers via TZ.";
    };

    configRoot = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/torrent-stack";
      description = "Host directory holding per-service /config state.";
    };

    dataRoot = lib.mkOption {
      type = lib.types.str;
      default = defaultDataRoot;
      description = "Host root for scoped media library and download mounts.";
    };

    tailscaleAdmin = {
      tag = lib.mkOption {
        type = lib.types.str;
        default = "tag:admin-apps";
        description = "Tailscale node tag used to expose admin UIs strictly to autogroup:admin (ADR 0005).";
      };

      allowedGroups = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "autogroup:admin" ];
        description = "Tailscale groups permitted to access torrent and *arr UIs (must stay autogroup:admin only).";
      };
    };

    leakCheck = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Run periodic BR-02 IP leak checks against the VPN namespace.";
      };

      ipCheckUrl = lib.mkOption {
        type = lib.types.str;
        default = "https://api.ipify.org";
        description = "HTTPS endpoint returning the caller's public IPv4 address.";
      };

      interval = lib.mkOption {
        type = lib.types.str;
        default = "15m";
        description = "Systemd timer interval for periodic VPN IP leak checks.";
      };
    };

    qbittorrent = mkServiceOptions {
      description = "qBittorrent (isolated in netns/vpn)";
      defaultImage = ociImage.catalog.qbittorrent;
      defaultPort = 8080;
    };

    prowlarr = mkServiceOptions {
      description = "Prowlarr indexer manager";
      defaultImage = ociImage.catalog.prowlarr;
      defaultPort = 9696;
      extra = {
        useVpnNamespace = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Run Prowlarr inside the BR-02 VPN namespace. By default, Prowlarr
            runs outside the VPN and publishes on 127.0.0.1, so the internet
            provider can see which indexer sites it contacts. Torrent traffic
            always stays in the VPN namespace.
          '';
        };
      };
    };

    radarr = mkImportManagerOptions {
      description = "Radarr movie manager";
      defaultImage = ociImage.catalog.radarr;
      defaultPort = 7878;
    };

    sonarr = mkImportManagerOptions {
      description = "Sonarr TV manager";
      defaultImage = ociImage.catalog.sonarr;
      defaultPort = 8989;
    };

    lidarr = mkImportManagerOptions {
      description = "Lidarr music manager";
      defaultImage = ociImage.catalog.lidarr;
      defaultPort = 8686;
    };

    bazarr = mkServiceOptions {
      description = "the legacy torrent stack Bazarr subtitle manager (prefer homelab.bazarr)";
      defaultImage = ociImage.catalog.bazarr;
      defaultPort = 6767;
      defaultEnable = false;
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !vpnNeeded || vpnCfg.enable;
        message = "homelab.vpnNetns.enable must be true when qBittorrent or VPN-isolated Prowlarr is enabled (BR-02).";
      }
      {
        assertion =
          !vpnNeeded
          || vpnCfg.configFile == null
          || !(lib.hasPrefix "/nix/store" (toString vpnCfg.configFile));
        message = "homelab.vpnNetns.configFile must not reference a /nix/store path (BR-03).";
      }
      {
        assertion = config.networking.firewall.filterForward;
        message = "networking.firewall.filterForward must be true to prevent container DNAT bypasses (BR-01, SEC-02).";
      }
      {
        assertion = cfg.tailscaleAdmin.allowedGroups == [ "autogroup:admin" ];
        message = "homelab.torrentStack.tailscaleAdmin.allowedGroups must remain strictly [ \"autogroup:admin\" ] (ADR 0005).";
      }
      {
        assertion = !(builtins.any (p: lib.hasPrefix "/nix/store" (toString p)) allEnvFiles);
        message = "torrentStack environmentFiles must not reference /nix/store paths (BR-03).";
      }
    ];

    homelab = {
      firewall = {
        httpsBridges = lib.optional egressEnabled egressBridge;
        controlBridges = lib.optional controlEnabled (
          controlBridge // { tcpPorts = lib.attrValues controlPorts; }
        );
      };
      vpnNetns.controlProxy = {
        ports = controlPorts;
        listenAddresses = [ "127.0.0.1" ] ++ lib.optional controlEnabled controlBridge.gateway;
      };
    };

    environment.etc =
      lib.optionalAttrs egressEnabled (mkNetwork {
        name = "podman-arr";
        bridge = egressBridge;
        internal = false;
      })
      // lib.optionalAttrs controlEnabled (mkNetwork {
        name = "podman-arr-ctrl";
        bridge = controlBridge;
        internal = true;
      });

    virtualisation = {
      podman.enable = lib.mkDefault true;
      oci-containers = {
        backend = lib.mkDefault "podman";
        containers =
          lib.optionalAttrs cfg.qbittorrent.enable {
            qbittorrent = {
              inherit (cfg.qbittorrent) image environmentFiles;
              environment = commonEnv // {
                WEBUI_PORT = toString cfg.qbittorrent.port;
              };
              volumes = [
                "${cfg.configRoot}/qbittorrent:/config"
                "${cfg.dataRoot}/downloads:/data/downloads"
                "${resolvConfPath}:/etc/resolv.conf:ro"
              ];
              extraOptions = [
                "--network=ns:${netnsPath}"
                "--sysctl=net.ipv6.conf.all.disable_ipv6=1"
              ];
            };
          }
          // lib.optionalAttrs cfg.prowlarr.enable {
            prowlarr = {
              inherit (cfg.prowlarr) image environmentFiles;
              environment = commonEnv // {
                # Overrides the saved setting: private and loopback clients must also sign in.
                PROWLARR__AUTH__REQUIRED = "Enabled";
              };
              volumes = [
                "${cfg.configRoot}/prowlarr:/config"
              ]
              ++ lib.optional prowlarrInVpn "${resolvConfPath}:/etc/resolv.conf:ro";
              ports = lib.optional (
                !prowlarrInVpn
              ) "127.0.0.1:${toString cfg.prowlarr.port}:${toString cfg.prowlarr.port}";
              networks = lib.optional (!prowlarrInVpn) "podman-arr";
              extraOptions = lib.optionals prowlarrInVpn [
                "--network=ns:${netnsPath}"
                "--sysctl=net.ipv6.conf.all.disable_ipv6=1"
              ];
            };
          }
          // mkArrContainer "radarr" cfg.radarr "movies"
          // mkArrContainer "sonarr" cfg.sonarr "tv"
          // mkArrContainer "lidarr" cfg.lidarr "music"
          // mkArrContainer "bazarr" cfg.bazarr "subtitles";
      };
    };

    systemd = {
      services =
        lib.mapAttrs'
          (
            name: _:
            lib.nameValuePair "podman-${name}" {
              serviceConfig.ExecStartPre = lib.mkBefore [ restoreNetworks ];
            }
          )
          (managers // lib.optionalAttrs (cfg.prowlarr.enable && !prowlarrInVpn) { inherit (cfg) prowlarr; })
        // lib.optionalAttrs cfg.qbittorrent.enable {
          podman-qbittorrent = {
            bindsTo = [ "wg-netns.service" ];
            requires = [ "wg-netns.service" ];
            after = [ "wg-netns.service" ];
          };
        }
        // lib.optionalAttrs prowlarrInVpn {
          podman-prowlarr = {
            bindsTo = [ "wg-netns.service" ];
            requires = [ "wg-netns.service" ];
            after = [ "wg-netns.service" ];
          };
        }
        // lib.optionalAttrs (vpnNeeded && cfg.leakCheck.enable) {
          vpn-ip-leak-check = {
            description = "Verify BR-02 VPN namespace isolation and external exit IP";
            # Order only. Requires= starts a stopped VPN, and Requisite= can cancel a VPN stop.
            after = [ "wg-netns.service" ];
            # A VPN stop also stops a check that runs. That is not a leak, so do not report a failure.
            partOf = [ "wg-netns.service" ];
            environment = {
              VPN_NAMESPACE = vpnNs;
              VPN_INTERFACE = vpnCfg.interfaceName;
              VPN_RESOLV_CONF = resolvConfPath;
              IP_CHECK_URL = cfg.leakCheck.ipCheckUrl;
              IP_BIN = "${pkgs.iproute2}/bin/ip";
              CURL_BIN = "${pkgs.curl}/bin/curl";
              SYSCTL_BIN = "${pkgs.procps}/bin/sysctl";
            };
            serviceConfig = {
              Type = "oneshot";
              SuccessExitStatus = [ "SIGTERM" ];
              # Skip the check while the VPN is stopped.
              ExecCondition = "${config.systemd.package}/bin/systemctl is-active --quiet wg-netns.service";
              ExecStart = "${pkgs.bash}/bin/bash ${../scripts/vpn/check-ip-leak.sh}";
            };
          };
        };

      timers = lib.optionalAttrs (vpnNeeded && cfg.leakCheck.enable) {
        vpn-ip-leak-check = {
          description = "Periodic BR-02 VPN namespace IP leak check";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "2m";
            OnUnitActiveSec = cfg.leakCheck.interval;
            Persistent = true;
          };
        };
      };
    };
  };
}
