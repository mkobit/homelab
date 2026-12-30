# App administrators and API keys from sops, with no manual account setup (ADR 0017, BR-03).
{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  cfg = config.homelab.appCredentials;
  apps = config.homelab.appNetworks.apps;

  mkArr = name: {
    setup = true;
    apiKey = true;
    environment = true;
    # The app process has no root user, so it must own the key file.
    keyOwner = {
      uid = config.homelab.torrentStack.${name}.puid;
      gid = config.homelab.torrentStack.${name}.pgid;
    };
  };

  # `prepare` writes a config file before the start. `setup` uses the API after the start.
  methods = {
    radarr = mkArr "radarr";
    sonarr = mkArr "sonarr";
    lidarr = mkArr "lidarr";
    prowlarr = mkArr "prowlarr";
    qbittorrent = {
      apiKey = true;
      prepare = {
        directory = "${config.homelab.torrentStack.configRoot}/qbittorrent";
        file = "qBittorrent/qBittorrent.conf";
        uid = config.homelab.torrentStack.qbittorrent.puid;
        gid = config.homelab.torrentStack.qbittorrent.pgid;
      };
    };
    bazarr = {
      apiKey = true;
      prepare = {
        directory = config.homelab.bazarr.configDir;
        file = "config/config.yaml";
        uid = config.homelab.bazarr.puid;
        gid = config.homelab.bazarr.pgid;
      };
    };
    jellyfin.setup = true;
    navidrome.setup = true;
  };

  active = lib.optionalAttrs cfg.enable (lib.intersectAttrs apps methods);
  withSetup = lib.filterAttrs (_: method: method.setup or false) active;
  withPrepare = lib.filterAttrs (_: method: method ? prepare) active;
  withEnvironment = lib.filterAttrs (_: method: method.environment or false) active;

  passwordSecret = name: "apps/${name}/password";
  apiKeySecret = name: "apps/${name}/api_key";
  setupUnit = name: "app-setup-${name}";
  prepareUnit = name: "app-prepare-${name}";

  # Each sidecar that forwards to the app, with any name.
  sidecarUnits =
    name:
    map (sidecar: "tailscale-sidecar-${sidecar}") (
      lib.attrNames (
        lib.filterAttrs (_: sidecar: sidecar.enable && sidecar.upstreamPort == apps.${name}.port) (
          config.homelab.tailscaleSidecars or { }
        )
      )
    );

  jellyfinLan = active ? jellyfin && config.homelab.jellyfin.lanAccess.enable;

  python = pkgs.python3.withPackages (packages: [ packages.pyyaml ]);
  command =
    arguments:
    lib.escapeShellArgs (
      [
        "${python}/bin/python3"
        "${../scripts/app-credentials/app_credentials.py}"
      ]
      ++ arguments
      ++ [
        "--username"
        cfg.username
      ]
    );

  hardening = {
    Type = "oneshot";
    UMask = "0077";
    NoNewPrivileges = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    ProtectProc = "invisible";
    CapabilityBoundingSet = "";
    LockPersonality = true;
    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    RestrictNamespaces = true;
    RestrictSUIDSGID = true;
    SystemCallFilter = "@system-service";
    SystemCallArchitectures = "native";
  };

  credentials =
    name: method:
    [ "password:/run/secrets/${passwordSecret name}" ]
    ++ lib.optional (method.apiKey or false) "api-key:/run/secrets/${apiKeySecret name}";
in
{
  imports = [ ./app-networks.nix ];

  options.homelab.appCredentials = {
    enable = lib.mkEnableOption "administrators and API keys from sops for all enabled apps";

    username = lib.mkOption {
      type = lib.types.strMatching "[A-Za-z][A-Za-z0-9_-]{0,31}";
      default = "homelab-admin";
      description = "Name of the administrator in each app. It is not a secret.";
    };

    sopsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "SOPS file with the keys apps.<app>.password and apps.<app>.api_key. See docs/app-credentials.md.";
    };

    setupTimeoutSec = lib.mkOption {
      type = lib.types.ints.between 30 3000;
      default = 180;
      description = "Time for all setup attempts after an app starts. A large database update can need more. Then give scripts/deploy.sh a --rollback-after value that is more than two times this value plus one minute.";
    };

    sopsSecrets = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.unspecified);
      internal = true;
      readOnly = true;
      description = "Secret names, each with its sops-nix options. secrets.nix declares them.";
    };
  };

  config = lib.mkMerge [
    {
      homelab.appCredentials.sopsSecrets = lib.concatMapAttrs (
        name: method:
        let
          # Jellyfin and Navidrome keep the first password, so a restart has no effect.
          restartUnits = lib.optional (method.apiKey or false) "podman-${name}.service";
        in
        {
          ${passwordSecret name} = { inherit restartUnits; };
        }
        // lib.optionalAttrs (method.apiKey or false) {
          ${apiKeySecret name} = {
            inherit restartUnits;
          }
          // method.keyOwner or { };
        }
      ) active;
    }

    (lib.mkIf cfg.enable (
      lib.mkMerge [
        {
          assertions = [
            {
              assertion = active == { } || cfg.sopsFile != null;
              message = "homelab.appCredentials.sopsFile must be set when an app is enabled (BR-03).";
            }
            {
              assertion = lib.all (name: methods ? ${name}) (lib.attrNames apps);
              message = "homelab.appCredentials has no setup method for one of the enabled apps (ADR 0017).";
            }
            {
              assertion =
                !(active ? qbittorrent)
                || lib.any (lib.hasPrefix "--network=ns:/run/netns/") config.virtualisation.oci-containers.containers.qbittorrent.extraOptions;
              message = "homelab.appCredentials gives credentials to qBittorrent only in the VPN namespace (BR-02).";
            }
            {
              assertion =
                let
                  appOwner =
                    name:
                    if name == "jellyfin" then
                      {
                        uid = config.homelab.jellyfin.puid;
                        gid = config.homelab.jellyfin.pgid;
                      }
                    else if name == "navidrome" then
                      { inherit (config.homelab.navidrome) uid gid; }
                    else if name == "bazarr" then
                      {
                        uid = config.homelab.bazarr.puid;
                        gid = config.homelab.bazarr.pgid;
                      }
                    else
                      {
                        uid = config.homelab.torrentStack.${name}.puid;
                        gid = config.homelab.torrentStack.${name}.pgid;
                      };
                  owners = map appOwner (lib.attrNames active);
                in
                lib.allUnique (map (owner: owner.uid) owners) && lib.allUnique (map (owner: owner.gid) owners);
              message = "Each enabled app must use a distinct UID and primary GID (homelab-bku).";
            }
          ];

          virtualisation.oci-containers.containers = lib.mapAttrs (name: _: {
            environment = {
              "${lib.toUpper name}__AUTH__METHOD" = "Forms";
              # The image reads the file, so the key is not in the container settings.
              "FILE__${lib.toUpper name}__AUTH__APIKEY" = "/run/app-credentials/api-key";
            };
            volumes = [ "/run/secrets/${apiKeySecret name}:/run/app-credentials/api-key:ro" ];
          }) withEnvironment;

          systemd = {
            services = lib.mkMerge (
              lib.mapAttrsToList (name: method: {
                # This unit does not stay active, so it runs again before each start of the app.
                ${prepareUnit name} = {
                  description = "Write the sign-in settings of ${name}";
                  before = [ "podman-${name}.service" ];
                  requiredBy = [ "podman-${name}.service" ];
                  serviceConfig = hardening // {
                    ExecStart = command [
                      "prepare"
                      name
                      "--directory"
                      method.prepare.directory
                      "--file"
                      method.prepare.file
                      # Read the secrets as root, and then change to the app user.
                      "--owner"
                      "${toString method.prepare.uid}:${toString method.prepare.gid}"
                    ];
                    LoadCredential = credentials name method;
                    CapabilityBoundingSet = [
                      "CAP_SETGID"
                      "CAP_SETUID"
                    ];
                    # Hide the folders of the other apps, because they can have the same user.
                    TemporaryFileSystem = map (path: "${path}:ro") (
                      lib.unique [
                        "/var/lib"
                        (dirOf method.prepare.directory)
                      ]
                    );
                    BindPaths = [ method.prepare.directory ];
                    ReadWritePaths = [ method.prepare.directory ];
                    PrivateNetwork = true;
                    RestrictAddressFamilies = "none";
                    TimeoutStartSec = "2min";
                  };
                };
              }) withPrepare
              ++ lib.mapAttrsToList (
                name: method:
                {
                  ${setupUnit name} = {
                    description = "Create the administrator of ${name}";
                    # The unit stops with the app, and it runs again after each start of the app.
                    bindsTo = [ "podman-${name}.service" ];
                    after = [ "podman-${name}.service" ];
                    wantedBy = [ "podman-${name}.service" ];
                    # The script tries again until setupTimeoutSec. Then the unit fails, and that sends an alert.
                    # Each start of the app gives new attempts, so there is no start limit.
                    startLimitIntervalSec = 0;
                    # A deploy can wait for this unit. scripts/deploy.sh permits 5 minutes, and then the
                    # NAS goes back to the previous system.
                    restartIfChanged = false;
                    serviceConfig = hardening // {
                      ExecStart = command [
                        "setup"
                        name
                        "--url"
                        "http://127.0.0.1:${toString apps.${name}.port}"
                        "--timeout"
                        (toString cfg.setupTimeoutSec)
                      ];
                      LoadCredential = credentials name method;
                      RemainAfterExit = true;
                      TimeoutStartSec = cfg.setupTimeoutSec + 60;
                      DynamicUser = true;
                      RestrictAddressFamilies = "AF_INET";
                      IPAddressDeny = "any";
                      # Podman changes the loopback address to the container address before this filter.
                      IPAddressAllow = [
                        "127.0.0.1"
                      ]
                      ++ lib.optional (apps.${name}.number != null) "10.89.${toString apps.${name}.number}.0/29";
                    };
                  };
                }
                // {
                  # Give the sidecar time to stop after a crash, before the app starts again.
                  "podman-${name}".serviceConfig.RestartSec = "5s";
                }
                # Nobody can reach the app from another device before it has an administrator.
                # Only the setup starts the sidecar, so a boot or a deploy does not wait for it.
                // lib.concatMapAttrs (unit: _: {
                  ${unit} = {
                    bindsTo = [ "${setupUnit name}.service" ];
                    after = [ "${setupUnit name}.service" ];
                    wantedBy = lib.mkForce [ "${setupUnit name}.service" ];
                    serviceConfig.TimeoutStopSec = "4s";
                  };
                  "${unit}-serve".wantedBy = lib.mkForce [ "${unit}.service" ];
                }) (lib.genAttrs (sidecarUnits name) (_: null))
              ) withSetup
            );

            # The socket opens after the setup, so a client cannot start the setup. The default
            # dependencies put a socket before all services, so replace them.
            sockets.jellyfin-lan = lib.mkIf jellyfinLan {
              wantedBy = lib.mkForce [ "${setupUnit "jellyfin"}.service" ];
              bindsTo = [ "${setupUnit "jellyfin"}.service" ];
              after = [
                "${setupUnit "jellyfin"}.service"
                "sysinit.target"
              ];
              before = [ "shutdown.target" ];
              conflicts = [ "shutdown.target" ];
              unitConfig.DefaultDependencies = false;
            };
          };
        }

        (lib.optionalAttrs (options.homelab ? alerting) {
          homelab.alerting.watchedUnits =
            map prepareUnit (lib.attrNames withPrepare) ++ map setupUnit (lib.attrNames withSetup);
        })
      ]
    ))
  ];
}
