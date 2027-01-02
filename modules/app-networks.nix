# One bridge for each app, and host sockets for the listed paths between apps (ADR 0016).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.homelab.appNetworks;

  networkName = name: "app-${name}";
  bridge = name: app: {
    interface = "br-${name}";
    subnet = "10.89.${toString app.number}.0/29";
    gateway = "10.89.${toString app.number}.1";
  };

  # An app without a number runs in a network namespace, so it can only be a destination.
  networked = lib.filterAttrs (_: app: app.number != null) cfg.apps;

  # A path exists only when both apps are enabled.
  activePaths = lib.filter (path: networked ? ${path.source} && cfg.apps ? ${path.destination}) (
    lib.unique cfg.paths
  );
  pathsFrom = source: lib.filter (path: path.source == source) activePaths;
  pathUnit = path: "app-path-${path.source}-${path.destination}";

  networkFile =
    name: app:
    (pkgs.formats.json { }).generate "${networkName name}.json" {
      name = networkName name;
      id = builtins.hashString "sha256" (networkName name);
      driver = "bridge";
      network_interface = (bridge name app).interface;
      created = "2026-01-01T00:00:00Z";
      subnets = [ { inherit (bridge name app) subnet gateway; } ];
      ipv6_enabled = false;
      # A Podman internal network cannot publish the web UI port, so the firewall blocks the internet.
      internal = false;
      dns_enabled = app.internet;
      ipam_options.driver = "host-local";
    };

  # Podman joins a container to each network, and a shared network opens all ports.
  hasOwnNetwork =
    name: container:
    let
      flags = lib.filter (
        option: lib.hasPrefix "--net" option || lib.hasPrefix "--pod" option
      ) container.extraOptions;
      isNamespace = flag: builtins.match "--network=ns:/run/netns/[a-z0-9-]+" flag != null;
      isOtherNetwork =
        network:
        builtins.match "[a-z0-9-]+" network != null
        && !(lib.hasPrefix (networkName "") network)
        && !(lib.elem network [
          "bridge"
          "default"
          "host"
          "podman"
          "private"
        ]);
    in
    if networked ? ${name} then
      container.networks == [ (networkName name) ] && flags == [ ]
    # An app without a number must stay in its network namespace.
    else if cfg.apps ? ${name} || container.networks == [ ] then
      container.networks == [ ] && lib.length flags == 1 && lib.all isNamespace flags
    else
      lib.all isOtherNetwork container.networks && flags == [ ];
in
{
  imports = [ ./firewall.nix ];

  options.homelab.appNetworks = {
    apps = lib.mkOption {
      default = { };
      description = "Enabled apps. The name is also the name of the OCI container. Each app module adds its own entry.";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            number = lib.mkOption {
              type = lib.types.nullOr (lib.types.ints.between 100 199);
              description = "Third number of the bridge range 10.89.<number>.0/29. Each app needs a different one. Use null for an app in the VPN namespace: it gets no bridge, and it can only be a destination.";
            };
            port = lib.mkOption {
              type = lib.types.port;
              description = "Loopback port of the web UI. Paths to this app use the same port.";
            };
            internet = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Permit DNS and TCP 443 to public IPv4 addresses.";
            };
          };
        }
      );
    };

    paths = lib.mkOption {
      default = [ ];
      description = "The only connections between apps, from the source to the web UI port of the destination. A path to or from a disabled app has no effect.";
      type = lib.types.listOf (
        lib.types.submodule {
          options =
            lib.genAttrs
              [
                "source"
                "destination"
              ]
              (
                end:
                lib.mkOption {
                  type = lib.types.str;
                  description = "Name of the ${end} app.";
                }
              );
        }
      );
    };
  };

  config = {
    homelab.appNetworks.paths =
      let
        managers = [
          "radarr"
          "sonarr"
          "lidarr"
        ];
      in
      # Prowlarr writes its settings to the managers, and the managers search through Prowlarr.
      lib.concatMap (manager: [
        {
          source = "prowlarr";
          destination = manager;
        }
        {
          source = manager;
          destination = "prowlarr";
        }
        {
          source = manager;
          destination = "qbittorrent";
        }
      ]) managers
      # Bazarr reads the libraries and opens an event connection.
      ++ [
        {
          source = "bazarr";
          destination = "radarr";
        }
        {
          source = "bazarr";
          destination = "sonarr";
        }
      ];

    assertions = [
      {
        assertion = lib.allUnique (map pathUnit activePaths);
        message = "homelab.appNetworks.paths must give a different unit name for each path. Remove hyphens from the app names.";
      }
      {
        assertion = lib.allUnique (lib.mapAttrsToList (_: app: app.number) networked);
        message = "homelab.appNetworks.apps must use a different number for each app (ADR 0016).";
      }
      {
        # Linux permits 15 characters in an interface name.
        assertion = lib.all (name: builtins.match "[a-z0-9-]{1,12}" name != null) (lib.attrNames cfg.apps);
        message = "homelab.appNetworks.apps names must have 1 to 12 lowercase letters, digits, or hyphens.";
      }
      {
        assertion = lib.all (path: path.source != path.destination) cfg.paths;
        message = "homelab.appNetworks.paths must connect two different apps.";
      }
    ]
    ++ lib.mapAttrsToList (name: container: {
      assertion = hasOwnNetwork name container;
      message = "The container ${name} needs its own network, and no other network option. Add it to homelab.appNetworks.apps (ADR 0016).";
    }) config.virtualisation.oci-containers.containers;

    homelab.firewall = {
      httpsBridges = lib.mapAttrsToList bridge (lib.filterAttrs (_: app: app.internet) networked);
      isolatedBridges = lib.mapAttrsToList (name: app: (bridge name app).interface) (
        lib.filterAttrs (_: app: !app.internet) networked
      );
      hostPortBridges = lib.filter (entry: entry.tcpPorts != [ ]) (
        lib.mapAttrsToList (
          name: app:
          bridge name app
          // {
            tcpPorts = map (path: cfg.apps.${path.destination}.port) (pathsFrom name);
          }
        ) networked
      );
    };

    environment.etc = lib.mapAttrs' (
      name: app:
      lib.nameValuePair "containers/networks/${networkName name}.json" { source = networkFile name app; }
    ) networked;

    virtualisation.oci-containers.containers = lib.mapAttrs (name: app: {
      networks = [ (networkName name) ];
      # The destination name points to the socket on the gateway of the source app.
      extraOptions = map (path: "--add-host=${path.destination}:${(bridge name app).gateway}") (
        pathsFrom name
      );
    }) networked;

    systemd = {
      services =
        lib.mapAttrs' (
          name: app:
          lib.nameValuePair "podman-${name}" {
            # These bridges are routable. Stop each app before its traffic filters go away.
            bindsTo = [ "nftables.service" ];
            after = [ "nftables.service" ];
            wantedBy =
              lib.optional config.virtualisation.oci-containers.containers.${name}.autoStart
                "nftables.service";
            restartTriggers = [ (networkFile name app) ];
            # A Podman prune deletes unused networks, so restore the file before each start.
            serviceConfig.ExecStartPre = lib.mkBefore [
              "${pkgs.coreutils}/bin/ln -sf -t /etc/containers/networks /etc/static/containers/networks/${networkName name}.json"
            ];
          }
        ) networked
        // lib.listToAttrs (
          map (
            path:
            lib.nameValuePair (pathUnit path) {
              description = "TCP proxy from ${path.source} to ${path.destination}";
              # The proxy also holds the listening socket, so it must stop with the socket unit.
              requires = [ "${pathUnit path}.socket" ];
              after = [ "${pathUnit path}.socket" ];
              serviceConfig = {
                ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${
                  toString cfg.apps.${path.destination}.port
                }";
                DynamicUser = true;
                PrivateTmp = true;
                NoNewPrivileges = true;
                ProtectSystem = "strict";
                ProtectHome = true;
              };
            }
          ) activePaths
        );

      sockets = lib.listToAttrs (
        map (
          path:
          lib.nameValuePair (pathUnit path) {
            description = "Socket for ${path.source} to connect to ${path.destination}";
            # Only the firewall limits who can connect, so the socket needs it.
            # sockets.target starts a new socket in a deployment, because nftables only reloads then.
            wantedBy = [
              "sockets.target"
              "nftables.service"
            ];
            bindsTo = [ "nftables.service" ];
            after = [ "nftables.service" ];
            socketConfig = {
              ListenStream = "${(bridge path.source cfg.apps.${path.source}).gateway}:${
                toString cfg.apps.${path.destination}.port
              }";
              # Podman creates the bridge address only when a container uses the bridge.
              FreeBind = true;
            };
          }
        ) activePaths
      );
    };
  };
}
