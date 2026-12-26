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

  # A path exists only when both apps are enabled.
  activePaths = lib.filter (path: cfg.apps ? ${path.source} && cfg.apps ? ${path.destination}) (
    lib.unique cfg.paths
  );
  pathsFrom = source: lib.filter (path: path.source == source) activePaths;
  destinations = lib.groupBy (path: path.destination) activePaths;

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

  networkOptions =
    container:
    container.networks
    ++ map (lib.removePrefix "--network=") (
      lib.filter (lib.hasPrefix "--network=") container.extraOptions
    );
  hasOwnNetwork =
    container:
    let
      networks = networkOptions container;
    in
    networks != [ ]
    && !(lib.any (
      network:
      lib.elem (lib.head (lib.splitString ":" network)) [
        ""
        "bridge"
        "host"
        "podman"
      ]
    ) networks);

  # Remove this exception when Bazarr has its own network (homelab-5if).
  defaultNetworkAllowed = [ "bazarr" ];
in
{
  options.homelab.appNetworks = {
    apps = lib.mkOption {
      default = { };
      description = "Enabled apps. The name is also the name of the OCI container. Each app module adds its own entry.";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            number = lib.mkOption {
              type = lib.types.ints.between 100 199;
              description = "Third number of the bridge range 10.89.<number>.0/29. Each app needs a different one.";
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
    assertions = [
      {
        assertion = lib.allUnique (lib.mapAttrsToList (_: app: app.number) cfg.apps);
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
      assertion = lib.elem name defaultNetworkAllowed || hasOwnNetwork container;
      message = "The container ${name} needs its own network. Add it to homelab.appNetworks.apps (ADR 0016).";
    }) config.virtualisation.oci-containers.containers;

    homelab.firewall = {
      httpsBridges = lib.mapAttrsToList bridge (lib.filterAttrs (_: app: app.internet) cfg.apps);
      isolatedBridges = lib.mapAttrsToList (name: app: (bridge name app).interface) (
        lib.filterAttrs (_: app: !app.internet) cfg.apps
      );
      hostPortBridges = lib.filter (entry: entry.tcpPorts != [ ]) (
        lib.mapAttrsToList (
          name: app:
          bridge name app
          // {
            tcpPorts = map (path: cfg.apps.${path.destination}.port) (pathsFrom name);
          }
        ) cfg.apps
      );
    };

    environment.etc = lib.mapAttrs' (
      name: app:
      lib.nameValuePair "containers/networks/${networkName name}.json" { source = networkFile name app; }
    ) cfg.apps;

    virtualisation.oci-containers.containers = lib.mapAttrs (name: app: {
      networks = [ (networkName name) ];
      # The destination name points to the socket on the gateway of the source app.
      extraOptions = map (path: "--add-host=${path.destination}:${(bridge name app).gateway}") (
        pathsFrom name
      );
    }) cfg.apps;

    systemd = {
      services =
        lib.mapAttrs' (
          name: _:
          lib.nameValuePair "podman-${name}" {
            # A Podman prune deletes unused networks, so restore the file before each start.
            serviceConfig.ExecStartPre = lib.mkBefore [
              "${pkgs.coreutils}/bin/ln -sf -t /etc/containers/networks /etc/static/containers/networks/${networkName name}.json"
            ];
          }
        ) cfg.apps
        // lib.mapAttrs' (
          name: _:
          lib.nameValuePair "app-path-${name}" {
            description = "TCP proxy from the permitted apps to ${name}";
            requires = [ "app-path-${name}.socket" ];
            after = [ "app-path-${name}.socket" ];
            serviceConfig = {
              ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString cfg.apps.${name}.port}";
              DynamicUser = true;
              PrivateTmp = true;
              NoNewPrivileges = true;
              ProtectSystem = "strict";
              ProtectHome = true;
            };
          }
        ) destinations;

      sockets = lib.mapAttrs' (
        name: paths:
        lib.nameValuePair "app-path-${name}" {
          description = "Sockets for the permitted apps to connect to ${name}";
          # Only the firewall limits who can connect, so the sockets need it.
          wantedBy = [ "nftables.service" ];
          bindsTo = [ "nftables.service" ];
          after = [ "nftables.service" ];
          socketConfig = {
            ListenStream = map (
              path: "${(bridge path.source cfg.apps.${path.source}).gateway}:${toString cfg.apps.${name}.port}"
            ) paths;
            # Podman creates the bridge address only when a container uses the bridge.
            FreeBind = true;
          };
        }
      ) destinations;
    };
  };
}
