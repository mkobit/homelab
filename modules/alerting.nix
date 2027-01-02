{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.homelab.alerting;
  ociContainers = config.virtualisation.oci-containers.containers or { };
  ociBackend = config.virtualisation.oci-containers.backend or "podman";
  enabledSidecars = lib.filterAttrs (_: sidecar: sidecar.enable) (
    config.homelab.tailscaleSidecars or { }
  );
  torrentStack = config.homelab.torrentStack or { };
  backupsEnabled = config.homelab.backups.enable or false;
  backupUnit = "restic-backups-${config.homelab.backups.backupName}";

  watchedUnits = map (lib.removeSuffix ".service") cfg.watchedUnits;

  secretFiles = [
    cfg.ntfy.urlFile
  ]
  ++ lib.optional (cfg.ntfy.tokenFile != null) cfg.ntfy.tokenFile;

  # Usage: send URL_FILE TOKEN_FILE [CURL_ARG...]. TOKEN_FILE can be empty.
  # curl reads the secrets from stdin, and each secret must match a strict pattern, so it cannot
  # add curl directives (BR-03). Put all other text in the arguments, never in the curl config.
  # Errors do not show the URL or the token. The status is 75 when a later attempt can succeed.
  sendFunction = ''
    export LC_ALL=C
    send() {
      local url token="" code="" delay
      local url_pattern='^${
        if cfg.allowInsecureHttp then "https?" else "https"
      }://[A-Za-z0-9._~:/?#@%&=+,-]+$'
      local token_pattern='^[A-Za-z0-9._~+/=-]+$'
      url="$(<"$1")"
      if [[ ! "$url" =~ $url_pattern ]]; then
        echo "ERROR: The file does not contain one valid URL: $1" >&2
        return 1
      fi
      if [[ -n "$2" ]]; then
        token="$(<"$2")"
        if [[ ! "$token" =~ $token_pattern ]]; then
          echo "ERROR: The file does not contain one valid token: $2" >&2
          return 1
        fi
      fi
      shift 2

      for delay in 2 5 0; do
        code="$(
          {
            printf 'url = "%s"\n' "$url"
            if [[ -n "$token" ]]; then
              printf 'header = "Authorization: Bearer %s"\n' "$token"
            fi
          } | curl --disable --config - \
            --proto '=${lib.optionalString cfg.allowInsecureHttp "http,"}https' \
            --silent --output /dev/null --write-out '%{http_code}' \
            --connect-timeout 5 --max-time 15 "$@"
        )" || true
        case "$code" in
          2??) return 0 ;;
          # Try again after a network error, a timeout, a rate limit, or a server error.
          000 | 408 | 429 | 5??) sleep "$delay" ;;
          *) break ;;
        esac
      done
      echo "ERROR: The delivery failed with HTTP status $code." >&2
      case "$code" in
        000 | 408 | 429 | 5??) return 75 ;;
      esac
      return 1
    }
  '';

  notify = pkgs.writeShellApplication {
    name = "homelab-notify";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
    ];
    text = sendFunction + ''
      usage() {
        echo "Usage: homelab-notify --test | --source S --title T --message M [--priority urgent|high|default] [--tags T] [--persist]" >&2
        exit 2
      }

      source="" title="" message="" priority=default tags="" persist=0
      while (($# > 0)); do
        if [[ "$1" == --test ]]; then
          source=test title="Test alert" message="The alert path works."
          shift
          continue
        fi
        if [[ "$1" == --persist ]]; then
          persist=1
          shift
          continue
        fi
        (($# >= 2)) || usage
        case "$1" in
          --source) source="$2" ;;
          --title) title="$2" ;;
          --message) message="$2" ;;
          --priority) priority="$2" ;;
          --tags) tags="$2" ;;
          *) usage ;;
        esac
        shift 2
      done
      [[ -n "$source" && -n "$title" && -n "$message" ]] || usage
      [[ "$priority" =~ ^(urgent|high|default)$ ]] || usage

      # One line of printable text, so a value cannot add an HTTP header.
      clean() { printf '%s' "$1" | tr '\n' ' ' | tr -cd '[:print:]' | cut -c "1-$2"; }

      host="$(uname -n)"
      body="$(printf 'Host: %s\nSource: %s\n%s\nPriority: %s\nTime: %s' "$host" \
        "$(clean "$source" 100)" "$(clean "$message" 2000)" "$priority" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")"

      while true; do
        status=0
        send ${lib.escapeShellArg cfg.ntfy.urlFile} ${
          lib.escapeShellArg (lib.optionalString (cfg.ntfy.tokenFile != null) cfg.ntfy.tokenFile)
        } \
          --header "Title: $host: $(clean "$title" 200)" \
          --header "Priority: $priority" \
          --header "Tags: $(clean "$tags" 100)" \
          --data-raw "$body" || status=$?
        # Keep the alert until the internet connection or the server is available again.
        ((persist && status == 75)) || exit "$status"
        sleep ${toString cfg.retryIntervalSec}
      done
    '';
  };

  scheduleBackupDms = pkgs.writeShellApplication {
    name = "homelab-dms-schedule";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
    ];
    text = sendFunction + ''
      host="$(uname -n)"
      delay="${toString cfg.dms.delayHours}h"
      body="$(printf 'Host: %s\nSource: backup-dms\nNo good backup completed within %s.\nLast good backup: %s\nPriority: high' \
        "$host" "$delay" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")"
      send ${lib.escapeShellArg cfg.ntfy.urlFile} ${
        lib.escapeShellArg (lib.optionalString (cfg.ntfy.tokenFile != null) cfg.ntfy.tokenFile)
      } \
        --header "Title: $host: Missing backup" \
        --header "Priority: high" \
        --header "Delay: $delay" \
        --header "X-Sequence-ID: ${cfg.dms.sequenceId}" \
        --data-raw "$body"
    '';
  };

  # Send in a separate unit, because ZED and smartd must not wait for the delivery.
  notifyInBackground = "${config.systemd.package}/bin/systemd-run --quiet --no-block --collect --expand-environment=no --property=Type=oneshot ${
    lib.concatMapStringsSep " " (p: "--property=${p}") (
      lib.mapAttrsToList (name: value: "${name}=${value}") sandbox
    )
  } -- ${lib.getExe notify} --persist";

  sandbox = {
    NoNewPrivileges = "yes";
    PrivateTmp = "yes";
    ProtectHome = "yes";
    ProtectSystem = "strict";
  };

  # The mail text contains device serial numbers and logs, so the adapters discard it.
  notifyZed = pkgs.writeShellApplication {
    name = "homelab-notify-zed";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      cat >/dev/null
      exec ${notifyInBackground} --source zfs --title "ZFS problem" --priority urgent \
        --message "Pool: ''${ZEVENT_POOL:-unknown}, event: ''${ZEVENT_SUBCLASS:-unknown}, device state: ''${ZEVENT_VDEV_STATE_STR:-none}"
    '';
  };

  notifySmartd = pkgs.writeShellApplication {
    name = "homelab-notify-smartd";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      cat >/dev/null
      exec ${notifyInBackground} --source smartd --title "Disk problem" --priority urgent \
        --message "Device: ''${SMARTD_DEVICE:-unknown}, failure: ''${SMARTD_FAILTYPE:-unknown}"
    '';
  };
in
{
  options.homelab.alerting = {
    enable = lib.mkEnableOption "failure alerts through ntfy and the backup heartbeat (ADR 0007)";

    ntfy = {
      urlFile = lib.mkOption {
        type = lib.types.str;
        default = "/run/secrets/alerting-ntfy-url";
        description = "File that contains the ntfy topic URL. The topic name is a secret.";
      };

      tokenFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/run/secrets/alerting-ntfy-token";
        description = "File that contains the bearer token of a reserved ntfy topic, or null for no token.";
      };
    };

    dms = {
      enable = lib.mkEnableOption "scheduled ntfy missing-backup alert (ADR 0007)";

      delayHours = lib.mkOption {
        type = lib.types.ints.between 1 72;
        default = 36;
        description = "Delay in hours before the scheduled missing-backup alert fires. ntfy limits scheduled delivery to 3 days (72 hours).";
      };

      sequenceId = lib.mkOption {
        type = lib.types.strMatching "^[A-Za-z0-9._-]+$";
        default = "backup-missing";
        description = "Fixed ntfy X-Sequence-ID used so each good backup replaces the previous scheduled alert.";
      };
    };

    watchedUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Services that send an alert when they fail. The module adds the backup, storage, Tailscale, app container, sidecar, and VPN services of the active modules. Each name must be a service that exists on the host.";
    };

    retryIntervalSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Time between attempts to send an alert while the internet connection or the server is not available.";
    };

    allowInsecureHttp = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Also permit http:// URLs. Only for offline tests.";
    };
  };

  config = lib.mkIf cfg.enable {
    homelab.alerting.watchedUnits =
      lib.optional backupsEnabled backupUnit
      ++ lib.optionals config.services.sanoid.enable [
        "sanoid"
        # sanoid 2.3.0 exits 0 when a snapshot fails, so monitor snapshot freshness separately.
        "sanoid-snapshot-check"
      ]
      # These services send the disk and pool alerts, so their own failure must not be silent.
      ++ lib.optional config.services.smartd.enable "smartd"
      ++ lib.optional config.boot.zfs.enabled "zfs-zed"
      # Without these services, the data pool is not available after a start.
      ++ lib.optionals (config.boot.zfs.enabled && config.boot.zfs.extraPools != [ ]) (
        map (pool: "zfs-import-${pool}") config.boot.zfs.extraPools ++ [ "zfs-mount" ]
      )
      ++ lib.optional config.services.tailscale.enable "tailscale-key-expiry-check"
      ++ map (name: "${ociBackend}-${name}") (lib.attrNames ociContainers)
      ++ lib.flatten (
        lib.mapAttrsToList (
          name: sidecar:
          [
            "tailscale-sidecar-${name}"
            "tailscale-sidecar-${name}-serve"
          ]
          ++ lib.optional sidecar.requireKeyExpiryDisabled "tailscale-sidecar-${name}-key-expiry-check"
        ) enabledSidecars
      )
      ++ lib.optional (config.boot.zfs.enabled && config.services.zfs.autoScrub.enable) "zfs-scrub"
      # The VPN units do not fail when they stop normally. The leak check finds a tunnel that is up
      # but has no connection.
      ++ lib.optionals (config.homelab.vpnNetns.enable or false) [
        "netns@${config.homelab.vpnNetns.namespace}"
        "wg-netns"
      ]
      ++ lib.optional (
        (torrentStack.enable or false)
        && torrentStack.leakCheck.enable
        && (
          torrentStack.qbittorrent.enable
          || (torrentStack.prowlarr.enable && torrentStack.prowlarr.useVpnNamespace)
        )
      ) "vpn-ip-leak-check";

    assertions = [
      {
        assertion = !(lib.any (lib.hasPrefix "/nix/store") secretFiles);
        message = "homelab.alerting secret files must not reference a /nix/store path (BR-03)";
      }
      {
        assertion = !(lib.any (lib.hasPrefix "homelab-alert@") watchedUnits);
        message = "homelab.alerting.watchedUnits must not contain homelab-alert@, because a failed alert would start itself again";
      }
    ];

    environment.systemPackages = [ notify ];

    systemd.services = lib.mkMerge [
      (lib.genAttrs watchedUnits (_: {
        onFailure = [ "homelab-alert@%n.service" ];
      }))

      (lib.mkIf config.services.sanoid.enable {
        sanoid-snapshot-check = {
          description = "Check that ZFS snapshots are up to date";
          wants = [ "zfs-mount.service" ];
          after = [ "zfs-mount.service" ];
          path = lib.optional config.boot.zfs.enabled config.boot.zfs.package;
          serviceConfig = {
            Type = "oneshot";
            # sanoid exits 1 (warning) or 2 (critical) when a snapshot is missing or stale.
            ExecStart = "${config.services.sanoid.package}/bin/sanoid --monitor-snapshots --configdir /etc/sanoid";
            NoNewPrivileges = "yes";
            PrivateTmp = "yes";
            ProtectHome = "yes";
          };
        };
      })

      (lib.mkIf backupsEnabled {
        ${backupUnit} = {
          onSuccess = lib.mkIf cfg.dms.enable [ "homelab-dms-backup.service" ];
          # Fail a backup that hangs. A large first upload can need a higher value.
          serviceConfig.TimeoutStartSec = lib.mkDefault "6h";
        };
      })

      (lib.mkIf (backupsEnabled && cfg.dms.enable) {
        homelab-dms-backup = {
          description = "Schedule a missing-backup alert with ntfy";
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          unitConfig.ConditionPathExists = cfg.ntfy.urlFile;
          serviceConfig = {
            Type = "oneshot";
            ExecStart = lib.getExe scheduleBackupDms;
          }
          // sandbox;
        };
      })

      {
        "homelab-alert@" = {
          description = "Send a failure alert for %i";
          # An alert can wait for the server for a long time, and a deployment must not wait for it.
          restartIfChanged = false;
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          unitConfig.ConditionPathExists = cfg.ntfy.urlFile;
          startLimitIntervalSec = 15 * 60;
          startLimitBurst = 2;
          serviceConfig = {
            Type = "oneshot";
            # systemd sets MONITOR_SERVICE_RESULT for a unit that OnFailure= starts.
            ExecStart = "${lib.getExe notify} --persist --source systemd --title \"Service failed\" --priority high --message \"Unit: %i, result: \${MONITOR_SERVICE_RESULT}\"";
          }
          // sandbox;
        };

        # Without the secret files, the units above do nothing. Do not hide that.
        homelab-alerting-check = {
          description = "Warn when the alert secrets are missing";
          wantedBy = [ "multi-user.target" ];
          serviceConfig.Type = "oneshot";
          script = ''
            for file in ${lib.escapeShellArgs secretFiles}; do
              if [[ ! -s "$file" ]]; then
                # The prefix sets the journal priority to warning.
                echo "<4>Failure alerts are not complete: the secret file is missing or empty: $file"
              fi
            done
          '';
        };
      }
    ];

    systemd.timers = lib.mkIf config.services.sanoid.enable {
      sanoid-snapshot-check = {
        description = "Check ZFS snapshot freshness periodically";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "hourly";
          Persistent = true;
        };
      };
    };

    services.zfs.zed = {
      enableMail = false;
      settings = {
        ZED_EMAIL_ADDR = "root";
        ZED_EMAIL_PROG = lib.getExe notifyZed;
        # ZED runs this line with eval, so do not add @SUBJECT@, which contains the pool name.
        ZED_EMAIL_OPTS = "@ADDRESS@";
        ZED_NOTIFY_VERBOSE = false;
        ZED_NOTIFY_INTERVAL_SECS = 3600;
      };
    };

    services.smartd.notifications.mail = {
      enable = true;
      recipient = "root";
      mailer = lib.getExe notifySmartd;
    };
  };
}
