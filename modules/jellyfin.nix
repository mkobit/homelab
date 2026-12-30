{
  config,
  lib,
  pkgs,
  ...
}:

let
  ociImage = import ../lib/oci-image.nix { inherit lib; };
  linuxserver = import ../lib/linuxserver.nix;
  cfg = config.homelab.jellyfin;
  inherit (config.users.groups) render video;

  # LAN access (ADR 0005): a host socket on one private address and interface.
  lanCfg = cfg.lanAccess;
  lanConfigured = lanCfg.enable && lanCfg.address != null && lanCfg.interface != null;
  octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";
  isPrivateIpv4 =
    value:
    builtins.match "(10\\.${octet}|172\\.(1[6-9]|2[0-9]|3[01])|192\\.168)\\.${octet}\\.${octet}" value
    != null;
  # Each range must stay inside one RFC 1918 block, so the prefix cannot be shorter than the block prefix.
  isPrivateIpv4Range =
    value:
    let
      parts = lib.splitString "/" value;
      address = builtins.head parts;
      prefix = lib.last parts;
      minimumPrefix =
        if lib.hasPrefix "10." address then
          8
        else if lib.hasPrefix "172." address then
          12
        else
          16;
    in
    builtins.length parts == 2
    && isPrivateIpv4 address
    && builtins.match "[1-9]|[12][0-9]|3[0-2]" prefix != null
    && lib.toInt prefix >= minimumPrefix;

  stateDirectoryRule =
    path:
    let
      escapedPath = lib.strings.escapeC [
        " "
        "\t"
        "\n"
        "\r"
        "\\"
        "\""
        "'"
      ] (lib.replaceStrings [ "%" ] [ "%%" ] path);
    in
    "d ${escapedPath} :0750 :${toString cfg.puid} :${toString cfg.pgid} -";

  stateDirectories = lib.unique [
    cfg.configDir
    cfg.cacheDir
  ];
  librarySubdirs = lib.unique cfg.librarySubdirs;

  checkMountPaths = pkgs.writeShellScript "jellyfin-check-mount-paths" (
    ''
      set -euo pipefail

      realpath=${pkgs.coreutils}/bin/realpath

      # A host without playback libraries may not have created the media root yet.
      IFS= read -r -d "" media_root < <("$realpath" -mz -- ${lib.escapeShellArg cfg.dataRoot})

      for name in ${lib.escapeShellArgs librarySubdirs}; do
        library_path="''${media_root%/}/$name"
        if ! IFS= read -r -d "" resolved < <("$realpath" -ez -- "$library_path") ||
           [[ "$resolved" != "$library_path" || ! -d "$resolved" ]]; then
          printf 'Jellyfin library must resolve to its configured directory: %s\n' "$library_path" >&2
          exit 1
        fi
      done
    ''
    + lib.optionalString (cfg.keepersDir != null) (
      let
        keepersExpected = if cfg.keepersDir == "/" then "/" else lib.removeSuffix "/" cfg.keepersDir;
      in
      ''

        if ! IFS= read -r -d "" keepers_resolved < <("$realpath" -ez -- ${lib.escapeShellArg cfg.keepersDir}) ||
           [[ "$keepers_resolved" != ${lib.escapeShellArg keepersExpected} || ! -d "$keepers_resolved" ]]; then
          printf 'Jellyfin keepers directory must resolve to its configured directory: %s\n' ${lib.escapeShellArg cfg.keepersDir} >&2
          exit 1
        fi

        if [[ "$keepers_resolved" == "$media_root" ||
              "$keepers_resolved" == "''${media_root%/}/"* ||
              "$media_root" == "''${keepers_resolved%/}/"* ]]; then
          printf 'Jellyfin keepers directory overlaps the media root: %s\n' ${lib.escapeShellArg cfg.keepersDir} >&2
          exit 1
        fi
      ''
    )
    + ''

      for state_path in ${lib.escapeShellArgs stateDirectories}; do
        if ! IFS= read -r -d "" resolved < <("$realpath" -ez -- "$state_path") ||
           [[ ! -d "$resolved" ]]; then
          printf 'Jellyfin state directory is unavailable: %s\n' "$state_path" >&2
          exit 1
        fi

        if [[ "$resolved" == "$media_root" ||
              "$resolved" == "''${media_root%/}/"* ||
              "$media_root" == "''${resolved%/}/"* ]]; then
          printf 'Jellyfin state directory overlaps the media root: %s\n' "$state_path" >&2
          exit 1
        fi
    ''
    + lib.optionalString (cfg.keepersDir != null) ''

      if [[ "$resolved" == "$keepers_resolved" ||
            "$resolved" == "''${keepers_resolved%/}/"* ||
            "$keepers_resolved" == "''${resolved%/}/"* ]]; then
        printf 'Jellyfin state directory overlaps the keepers directory: %s\n' "$state_path" >&2
        exit 1
      fi
    ''
    + ''
      done
    ''
  );

  normalizePath =
    path:
    lib.foldl' (
      components: component:
      if component == ".." then
        if components == [ ] then [ ] else lib.init components
      else if component == "" || component == "." then
        components
      else
        components ++ [ component ]
    ) [ ] (lib.splitString "/" path);

  pathsOverlap =
    left: right:
    let
      leftParts = normalizePath left;
      rightParts = normalizePath right;
    in
    lib.take (builtins.length leftParts) rightParts == leftParts
    || lib.take (builtins.length rightParts) leftParts == rightParts;

  defaultDataRoot =
    if (config.homelab.storage.dataPoolMountpoint or null) != null then
      "${config.homelab.storage.dataPoolMountpoint}/media"
    else
      "/var/lib/media";
in
{
  imports = [ ./app-networks.nix ];

  options.homelab.jellyfin = {
    enable = lib.mkEnableOption "Jellyfin media server OCI container";

    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Host IPv4 address bound for Jellyfin (must stay 127.0.0.1 per BR-01). Use lanAccess for the home network.";
    };

    lanAccess = {
      enable = lib.mkEnableOption "Jellyfin HTTP access from the home network on one LAN address and interface";

      address = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Private IPv4 address of this host on the home network. Required when
          lanAccess is enabled. A wildcard, loopback, public, or Tailscale
          address fails evaluation (BR-01). Keep the address stable with a
          static address or a DHCP reservation.
        '';
      };

      interface = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          LAN interface that holds the address. Required when lanAccess is
          enabled, and must be in homelab.firewall.lanInterfaces.
        '';
      };

      sourceRanges = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = ''
          Private IPv4 ranges in CIDR notation that can connect. At least one
          range is required when lanAccess is enabled.
        '';
      };
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8096;
      description = "Loopback HTTP port for Jellyfin WebUI and API.";
    };

    puid = lib.mkOption {
      type = lib.types.int;
      default = 2101;
      description = "Numeric UID used by the Jellyfin container process.";
    };

    pgid = lib.mkOption {
      type = lib.types.int;
      default = 2101;
      description = "Numeric primary GID used by the Jellyfin container process.";
    };

    mediaGid = lib.mkOption {
      type = lib.types.int;
      default = 2100;
      description = "Numeric supplementary GID for reading shared media libraries.";
    };

    timezone = lib.mkOption {
      type = lib.types.str;
      default = "UTC";
      description = "Timezone passed to the Jellyfin container via TZ.";
    };

    configDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/jellyfin/config";
      description = ''
        Host directory holding Jellyfin /config state.
        Before you switch from a root-run container, stop Jellyfin and back up
        this directory. Give the configured UID and GID ownership of this
        directory and its contents before you start the new container.
      '';
    };

    cacheDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/jellyfin/cache";
      description = ''
        Host directory holding Jellyfin /cache state.
        Before you switch from a root-run container, stop Jellyfin and give the
        configured UID and GID ownership of this directory and its contents.
      '';
    };

    dataRoot = lib.mkOption {
      type = lib.types.str;
      default = defaultDataRoot;
      description = ''
        Parent directory of the Jellyfin playback libraries. Create the
        selected library directories before starting the service. Startup
        resolves host symlinks and requires each selected library to resolve
        to its own directory under this root. Config and cache must resolve
        outside this root, in directories that do not contain it. Keep host
        bind mounts disjoint and paths stable while the service starts.
      '';
    };

    keepersDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Optional host directory holding hard-to-replace keeper media
        (tank/keepers, ADR 0004). Mounted read-only at /data/keepers when set.
      '';
    };

    librarySubdirs = lib.mkOption {
      type = lib.types.listOf (
        lib.types.addCheck (lib.types.strMatching "[^/,:[:cntrl:]]+") (
          name:
          !(builtins.elem name [
            "."
            ".."
            "downloads"
            "config"
          ])
        )
      );
      default = [
        "movies"
        "tv"
      ];
      description = ''
        Top-level library directories under dataRoot. Each directory mounts
        read-only at /data/<name>. List existing alternate top-level
        directories here to preserve their container paths. Include only
        directories that Jellyfin needs for playback. The downloads
        and config names are reserved.
      '';
    };

    environmentFiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Runtime environment files (for example SOPS-decrypted /run/secrets/* paths, never /nix/store).";
    };

    vaapi = {
      enable = lib.mkEnableOption "AMD VA-API hardware transcoding for Jellyfin";

      renderDevice = lib.mkOption {
        type = lib.types.str;
        default = "/dev/dri/renderD128";
        description = "DRM render node device passed to Jellyfin when VA-API is enabled.";
      };

      enableAv1Decode = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable AV1 hardware decode (must remain false on AMD Vega iGPUs).";
      };
    };

    tailscaleSidecar = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Expose Jellyfin over Tailscale HTTPS via homelab.tailscaleSidecars.jellyfin.";
      };

      hostname = lib.mkOption {
        type = lib.types.str;
        default = "jellyfin";
        description = "MagicDNS hostname for the Jellyfin Tailscale sidecar.";
      };

      tags = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "tag:media" ];
        description = "Tailscale ACL tags advertised by the Jellyfin sidecar.";
      };

      authKeyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Path to a SOPS-decrypted pre-tagged auth key file for the Jellyfin sidecar.";
      };
    };
  }
  // {
    image = lib.mkOption {
      type = ociImage.imageType;
      default = ociImage.catalog.jellyfin;
      description = "Pinned OCI container image for Jellyfin (never :latest).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.listenAddress == "127.0.0.1";
        message = "homelab.jellyfin.listenAddress must be 127.0.0.1 (BR-01).";
      }
      {
        assertion = !lanCfg.enable || (lanCfg.address != null && lanCfg.interface != null);
        message = "homelab.jellyfin.lanAccess requires both address and interface when it is enabled (BR-01).";
      }
      {
        assertion = !lanCfg.enable || lanCfg.address == null || isPrivateIpv4 lanCfg.address;
        message = "homelab.jellyfin.lanAccess.address must be one private IPv4 address, not a wildcard, loopback, public, or Tailscale address (BR-01).";
      }
      {
        assertion =
          !lanCfg.enable
          || lanCfg.interface == null
          || (
            builtins.match "[A-Za-z0-9_.-]{1,15}" lanCfg.interface != null
            && builtins.elem lanCfg.interface config.homelab.firewall.lanInterfaces
            && !(builtins.elem lanCfg.interface (
              config.homelab.firewall.wanInterfaces ++ [ config.homelab.firewall.tailscaleInterface ]
            ))
          );
        message = "homelab.jellyfin.lanAccess.interface must be in homelab.firewall.lanInterfaces and must not be a WAN or Tailscale interface (BR-01).";
      }
      {
        assertion =
          !lanCfg.enable || (lanCfg.sourceRanges != [ ] && lib.all isPrivateIpv4Range lanCfg.sourceRanges);
        message = "homelab.jellyfin.lanAccess.sourceRanges must list at least one private IPv4 CIDR range (BR-01).";
      }
      {
        assertion = config.networking.firewall.filterForward;
        message = "networking.firewall.filterForward must be true to prevent container DNAT bypasses (BR-01, SEC-02).";
      }
      {
        assertion = !(builtins.any (p: lib.hasPrefix "/nix/store" (toString p)) cfg.environmentFiles);
        message = "homelab.jellyfin.environmentFiles must not reference /nix/store paths (BR-03).";
      }
      {
        assertion = lib.all (directory: !(pathsOverlap directory cfg.dataRoot)) stateDirectories;
        message = "Jellyfin configDir and cacheDir must be separate from dataRoot.";
      }
      {
        assertion =
          cfg.keepersDir == null
          || (
            !(pathsOverlap cfg.keepersDir cfg.dataRoot)
            && lib.all (directory: !(pathsOverlap directory cfg.keepersDir)) stateDirectories
          );
        message = "Jellyfin keepersDir must be separate from dataRoot, configDir, and cacheDir.";
      }
      {
        assertion = !cfg.vaapi.enable || !cfg.vaapi.enableAv1Decode;
        message = "homelab.jellyfin.vaapi.enableAv1Decode must be false when VA-API is enabled on AMD Vega iGPUs.";
      }
      {
        assertion = !cfg.vaapi.enable || lib.hasPrefix "/dev/dri/" cfg.vaapi.renderDevice;
        message = "homelab.jellyfin.vaapi.renderDevice must be a /dev/dri/* device path.";
      }
      {
        assertion = !cfg.vaapi.enable || (render.gid != null && video.gid != null);
        message = "Jellyfin VA-API requires fixed GIDs for the NixOS render and video groups.";
      }
    ];

    systemd = {
      tmpfiles.rules = map stateDirectoryRule stateDirectories;

      # The container stays on loopback. This host socket avoids netavark DNAT, so
      # the INPUT rules in modules/firewall.nix apply to all LAN connections.
      sockets.jellyfin-lan = lib.mkIf lanConfigured {
        description = "Jellyfin HTTP socket on the home network";
        # Only the firewall limits who can connect, so the socket needs it.
        wantedBy = [
          "sockets.target"
          "nftables.service"
        ];
        bindsTo = [ "nftables.service" ];
        after = [ "nftables.service" ];
        socketConfig = {
          ListenStream = "${lanCfg.address}:${toString cfg.port}";
          # Let the socket start before the interface gets its address.
          FreeBind = true;
        };
      };

      services = {
        podman-jellyfin.serviceConfig.ExecStartPre = lib.mkBefore [ "${checkMountPaths}" ];

        jellyfin-lan = lib.mkIf lanConfigured {
          description = "Forward home network connections to the Jellyfin loopback port";
          requires = [ "jellyfin-lan.socket" ];
          after = [ "jellyfin-lan.socket" ];
          serviceConfig = {
            ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString cfg.port}";
            DynamicUser = true;
            PrivateTmp = true;
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
          };
        };
      };
    };

    users = lib.mkMerge [
      (linuxserver.account {
        uid = cfg.puid;
        gid = cfg.pgid;
      })
      {
        groups."media-${toString cfg.mediaGid}" = {
          gid = cfg.mediaGid;
        };
      }
    ];

    virtualisation = {
      podman.enable = lib.mkDefault true;
      oci-containers = {
        backend = lib.mkDefault "podman";
        containers.jellyfin = {
          inherit (cfg) image environmentFiles;
          ports = [ "127.0.0.1:${toString cfg.port}:8096" ];
          volumes = [
            "${cfg.configDir}:/config"
            "${cfg.cacheDir}:/cache"
          ]
          ++ map (name: "${cfg.dataRoot}/${name}:/data/${name}:ro") librarySubdirs
          ++ lib.optional (cfg.keepersDir != null) "${cfg.keepersDir}:/data/keepers:ro";
          environment = {
            TZ = cfg.timezone;
          }
          // lib.optionalAttrs cfg.vaapi.enable {
            LIBVA_DRIVER_NAME = "radeonsi";
          };
          extraOptions = [
            "--user=${toString cfg.puid}:${toString cfg.pgid}"
            "--group-add=${toString cfg.mediaGid}"
            "--cap-drop=ALL"
            "--security-opt=no-new-privileges"
            "--read-only"
            "--mount=type=tmpfs,destination=/tmp,tmpfs-mode=1777"
            # Podman puts the container in its own cgroup, so MemoryMax on the unit does not limit it.
            "--memory=2g"
          ]
          ++ lib.optionals cfg.vaapi.enable [
            "--device=${cfg.vaapi.renderDevice}:${cfg.vaapi.renderDevice}"
            "--group-add=${toString render.gid}"
            "--group-add=${toString video.gid}"
          ];
        };
      };
    };

    homelab.appNetworks.apps.jellyfin = {
      number = 101;
      inherit (cfg) port;
      # Metadata and artwork for the libraries.
      internet = true;
    };

    homelab.tailscaleSidecars = lib.mkIf cfg.tailscaleSidecar.enable {
      jellyfin = {
        enable = true;
        upstreamHost = "127.0.0.1";
        upstreamPort = cfg.port;
        inherit (cfg.tailscaleSidecar) hostname tags authKeyFile;
      };
    };
  };
}
