{
  config,
  lib,
  pkgs,
  ...
}:

let
  ociImage = import ../lib/oci-image.nix { inherit lib; };
  linuxserver = import ../lib/linuxserver.nix;
  cfg = config.homelab.torrentStack;
  ownerOf = svcCfg: {
    uid = svcCfg.puid;
    gid = svcCfg.pgid;
  };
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
      name,
      description,
      defaultImage,
      defaultPort,
      defaultUid,
      extra ? { },
    }:
    {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable ${description}.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = defaultPort;
        description = "WebUI/API port for ${description}.";
      };

      puid = lib.mkOption {
        type = lib.types.int;
        default = defaultUid;
        description = "Numeric UID of the ${name} process. It must own its config folder.";
      };

      pgid = lib.mkOption {
        type = lib.types.int;
        default = defaultUid;
        description = "Numeric primary GID of the ${name} process.";
      };

      environmentFiles = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Runtime environment files (for example SOPS-decrypted /run/secrets/* paths, never /nix/store).";
      };

      tailscaleSidecar = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Expose ${description} over Tailscale HTTPS via homelab.tailscaleSidecars.${name}.";
        };

        hostname = lib.mkOption {
          type = lib.types.str;
          default = name;
          description = "MagicDNS hostname for the ${name} Tailscale sidecar.";
        };

        tags = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ cfg.tailscaleAdmin.tag ];
          defaultText = lib.literalExpression "[ config.homelab.torrentStack.tailscaleAdmin.tag ]";
          description = "Tailscale ACL tags advertised by the ${name} sidecar (must stay [ config.homelab.torrentStack.tailscaleAdmin.tag ]).";
        };

        authKeyFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Path to a SOPS-decrypted pre-tagged auth key file for the ${name} sidecar (must not be in /nix/store per BR-03).";
        };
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

  commonEnv.TZ = cfg.timezone;

  allServices = {
    inherit (cfg)
      qbittorrent
      prowlarr
      radarr
      sonarr
      lidarr
      ;
  };
  enabledSidecars = lib.filterAttrs (_: svc: svc.enable && svc.tailscaleSidecar.enable) allServices;

  allEnvFiles = lib.concatLists (
    lib.mapAttrsToList (_: svc: lib.optionals svc.enable svc.environmentFiles) allServices
  );

  mkArrContainer =
    name: svcCfg: mediaSubdir:
    lib.optionalAttrs svcCfg.enable {
      ${name} = {
        inherit (svcCfg) image environmentFiles;
        ports = [ "127.0.0.1:${toString svcCfg.port}:${toString svcCfg.port}" ];
        environment =
          commonEnv
          # Overrides the saved setting: private and loopback clients must also sign in.
          // {
            "${lib.toUpper name}__AUTH__REQUIRED" = "Enabled";
          };
        volumes = [
          "${cfg.configRoot}/${name}:/config"
          "${cfg.dataRoot}/${mediaSubdir}:/data/${mediaSubdir}"
          ("${cfg.dataRoot}/downloads:/data/downloads" + lib.optionalString svcCfg.readOnlyDownloads ":ro")
        ];
        extraOptions = linuxserver.limits (
          ownerOf svcCfg
          // {
            extraGroups = [ cfg.mediaGid ];
          }
        );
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

  dataPoolMountpoint = config.homelab.storage.dataPoolMountpoint or null;
  dataRootNorm = lib.removeSuffix "/" cfg.dataRoot;
  requiredMountpoints =
    if dataPoolMountpoint == null then
      [ ]
    else
      let
        poolRoot = lib.removeSuffix "/" dataPoolMountpoint;
      in
      lib.optionals (dataRootNorm == poolRoot || lib.hasPrefix "${poolRoot}/" dataRootNorm) (
        [ poolRoot ]
        ++ lib.optional (
          dataRootNorm == "${poolRoot}/media" || lib.hasPrefix "${poolRoot}/media/" dataRootNorm
        ) "${poolRoot}/media"
      );

  mediaSubdirs =
    lib.optional (cfg.qbittorrent.enable || managers != { }) "downloads"
    ++ lib.optional cfg.radarr.enable "movies"
    ++ lib.optional cfg.sonarr.enable "tv"
    ++ lib.optional cfg.lidarr.enable "music";
  mediaDirs = map (subdir: "${dataRootNorm}/${subdir}") mediaSubdirs;

  mediaDirsScript = pkgs.writeShellApplication {
    name = "torrent-stack-media-dirs";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text =
      lib.concatMapStrings (mp: ''
        if ! mountpoint -q -- ${lib.escapeShellArg mp}; then
          echo "ERROR: ${mp} is not mounted. Refusing to create torrent stack media folders." >&2
          exit 1
        fi
      '') requiredMountpoints
      + lib.concatMapStrings (dir: ''
        if [ ! -e ${lib.escapeShellArg dir} ]; then
          install -d -m 2770 -o root -g ${lib.escapeShellArg (toString cfg.mediaGid)} -- ${lib.escapeShellArg dir}
        fi
      '') mediaDirs;
  };

  numbers = {
    radarr = 103;
    sonarr = 104;
    lidarr = 105;
    prowlarr = 106;
  };
in
{
  imports = [ ./app-networks.nix ];

  options.homelab.torrentStack = {
    enable = lib.mkEnableOption "torrent and *arr OCI container stack wired to vpn-netns";

    mediaGid = lib.mkOption {
      type = lib.types.int;
      default = 2100;
      description = "Numeric supplementary GID shared with media consumers and writers.";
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
      name = "qbittorrent";
      description = "qBittorrent (isolated in netns/vpn)";
      defaultImage = ociImage.catalog.qbittorrent;
      defaultPort = 8080;
      defaultUid = 2108;
    };

    prowlarr = mkServiceOptions {
      name = "prowlarr";
      description = "Prowlarr indexer manager";
      defaultImage = ociImage.catalog.prowlarr;
      defaultPort = 9696;
      defaultUid = 2106;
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
      name = "radarr";
      description = "Radarr movie manager";
      defaultImage = ociImage.catalog.radarr;
      defaultPort = 7878;
      defaultUid = 2103;
    };

    sonarr = mkImportManagerOptions {
      name = "sonarr";
      description = "Sonarr TV manager";
      defaultImage = ociImage.catalog.sonarr;
      defaultPort = 8989;
      defaultUid = 2104;
    };

    lidarr = mkImportManagerOptions {
      name = "lidarr";
      description = "Lidarr music manager";
      defaultImage = ociImage.catalog.lidarr;
      defaultPort = 8686;
      defaultUid = 2105;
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
      {
        assertion = lib.allUnique (
          lib.mapAttrsToList (_: svc: svc.puid) (lib.filterAttrs (_: svc: svc.enable) allServices)
        );
        message = "Each enabled torrentStack service must use a distinct puid (homelab-bku).";
      }
      {
        assertion = lib.allUnique (
          lib.mapAttrsToList (_: svc: svc.pgid) (lib.filterAttrs (_: svc: svc.enable) allServices)
        );
        message = "Each enabled torrentStack service must use a distinct pgid (homelab-bku).";
      }
    ]
    ++ lib.flatten (
      lib.mapAttrsToList (name: svc: [
        {
          assertion =
            svc.tailscaleSidecar.authKeyFile == null
            || !(lib.hasPrefix "/nix/store" (toString svc.tailscaleSidecar.authKeyFile));
          message = "homelab.torrentStack.${name}.tailscaleSidecar.authKeyFile must not reference /nix/store paths (BR-03).";
        }
        {
          assertion =
            !svc.enable
            || !svc.tailscaleSidecar.enable
            || svc.tailscaleSidecar.tags == [ cfg.tailscaleAdmin.tag ];
          message = "homelab.torrentStack.${name}.tailscaleSidecar.tags must remain strictly [ config.homelab.torrentStack.tailscaleAdmin.tag ] (ADR 0005).";
        }
      ]) allServices
    );

    homelab = {
      # Internet access is TCP 443 and DNS only. The VPN namespace has its own path to the internet.
      appNetworks.apps =
        lib.mapAttrs
          (name: app: {
            number = numbers.${name};
            inherit (app) port;
            internet = true;
          })
          (managers // lib.optionalAttrs (cfg.prowlarr.enable && !prowlarrInVpn) { inherit (cfg) prowlarr; })
        // lib.optionalAttrs prowlarrInVpn {
          prowlarr = {
            number = null;
            inherit (cfg.prowlarr) port;
          };
        }
        // lib.optionalAttrs cfg.qbittorrent.enable {
          qbittorrent = {
            number = null;
            inherit (cfg.qbittorrent) port;
          };
        };
      vpnNetns.controlProxy.ports = controlPorts;
      # VPN-mode services (qBittorrent, Prowlarr) are reached via their ADR 0014 loopback control proxy sockets.
      tailscaleSidecars = lib.mapAttrs (_: svc: {
        enable = true;
        upstreamHost = "127.0.0.1";
        upstreamPort = svc.port;
        inherit (svc.tailscaleSidecar) hostname tags authKeyFile;
      }) enabledSidecars;
    };

    users = lib.mkMerge (
      map (name: linuxserver.account (ownerOf allServices.${name})) (
        lib.attrNames (lib.filterAttrs (_: svc: svc.enable) allServices)
      )
      ++ [
        {
          groups."media-${toString cfg.mediaGid}" = {
            gid = cfg.mediaGid;
          };
        }
      ]
    );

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
              extraOptions =
                linuxserver.limits (
                  ownerOf cfg.qbittorrent
                  // {
                    extraGroups = [ cfg.mediaGid ];
                    # File data in the page cache counts too.
                    memory = "2g";
                  }
                )
                ++ [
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
              extraOptions =
                linuxserver.limits (ownerOf cfg.prowlarr)
                ++ lib.optionals prowlarrInVpn [
                  "--network=ns:${netnsPath}"
                  "--sysctl=net.ipv6.conf.all.disable_ipv6=1"
                ];
            };
          }
          // mkArrContainer "radarr" cfg.radarr "movies"
          // mkArrContainer "sonarr" cfg.sonarr "tv"
          // mkArrContainer "lidarr" cfg.lidarr "music";
      };
    };

    systemd = {
      # The containers have no root user that can change the owner.
      tmpfiles.rules =
        map
          (
            name:
            "d ${cfg.configRoot}/${name} 0750 ${toString allServices.${name}.puid} ${toString allServices.${name}.pgid} -"
          )
          (
            lib.attrNames managers
            ++ lib.optional cfg.prowlarr.enable "prowlarr"
            ++ lib.optional cfg.qbittorrent.enable "qbittorrent"
          );

      services =
        lib.optionalAttrs (mediaDirs != [ ]) {
          torrent-stack-media-dirs = {
            description = "Create torrent stack media folders on the mounted data root";
            wantedBy = [ "multi-user.target" ];
            after = [
              "local-fs.target"
              "zfs-mount.service"
            ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = lib.getExe mediaDirsScript;
            };
          };
        }
        // lib.mapAttrs' (
          name: _:
          lib.nameValuePair "podman-${name}" {
            requires = [ "torrent-stack-media-dirs.service" ];
            after = [ "torrent-stack-media-dirs.service" ];
          }
        ) managers
        // lib.optionalAttrs cfg.qbittorrent.enable {
          podman-qbittorrent = {
            bindsTo = [ "wg-netns.service" ];
            requires = [
              "wg-netns.service"
              "torrent-stack-media-dirs.service"
            ];
            after = [
              "wg-netns.service"
              "torrent-stack-media-dirs.service"
            ];
            wantedBy = [ "wg-netns.service" ];
          };
        }
        // lib.optionalAttrs prowlarrInVpn {
          podman-prowlarr = {
            bindsTo = [ "wg-netns.service" ];
            requires = [ "wg-netns.service" ];
            after = [ "wg-netns.service" ];
            wantedBy = [ "wg-netns.service" ];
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
