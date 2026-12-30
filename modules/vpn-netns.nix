{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.homelab.vpnNetns;
  netnsUnit = "netns@${cfg.namespace}.service";
  netnsPath = "/run/netns/${cfg.namespace}";
  resolvConfPath = "/etc/netns/${cfg.namespace}/resolv.conf";

  resolvConfContent = lib.concatMapStringsSep "\n" (ns: "nameserver ${ns}") cfg.dnsServers;

  netnsUpScript = pkgs.writeShellScript "netns-${cfg.namespace}-up" ''
    set -euo pipefail
    mkdir -p /run/netns "/etc/netns/${cfg.namespace}"

    if [ ! -e "${netnsPath}" ]; then
      ${pkgs.iproute2}/bin/ip netns add "${cfg.namespace}"
    fi

    # BR-02: Disable IPv6 and Router Advertisements inside the VPN namespace before adding interfaces.
    ${pkgs.iproute2}/bin/ip netns exec "${cfg.namespace}" ${pkgs.procps}/bin/sysctl -w \
      net.ipv6.conf.all.disable_ipv6=1 \
      net.ipv6.conf.default.disable_ipv6=1 \
      net.ipv6.conf.all.accept_ra=0 \
      net.ipv6.conf.default.accept_ra=0

    ${pkgs.iproute2}/bin/ip -n "${cfg.namespace}" link set lo up

    # BR-02: Dedicated namespace-only DNS configuration (never host 127.0.0.53 or LAN DNS).
    cat <<'EOF' > "${resolvConfPath}"
    ${resolvConfContent}
    EOF
    chmod 0644 "${resolvConfPath}"

    # BR-02: Load belt-and-suspenders nftables output killswitch before wg0 or torrent services start.
    ${pkgs.iproute2}/bin/ip netns exec "${cfg.namespace}" ${pkgs.nftables}/bin/nft -f - <<'EOF'
    table inet vpn-ns-killswitch {
      chain output {
        type filter hook output priority 0; policy drop;
        oifname "lo" accept
        oifname "${cfg.interfaceName}" meta nfproto ipv4 accept
      }
      ${lib.optionalString (cfg.controlProxy.ports != { }) ''
        # Web UIs listen on all addresses by default. Reject VPN peers.
        chain input {
          type filter hook input priority 0; policy accept;
          iifname != "lo" tcp dport { ${
            lib.concatMapStringsSep ", " toString (lib.attrValues cfg.controlProxy.ports)
          } } drop
        }
      ''}
    }
    EOF
  '';

  wgStartScript = pkgs.writeShellScript "wg-netns-${cfg.namespace}-start" ''
    set -euo pipefail

    # Exit 78 (EX_CONFIG) so systemd does not retry a missing configuration file.
    if [ ! -r "${cfg.configFile}" ]; then
      echo "WireGuard configuration file is not readable: ${cfg.configFile}" >&2
      exit 78
    fi

    ${pkgs.iproute2}/bin/ip -n "${cfg.namespace}" link del "${cfg.interfaceName}" 2>/dev/null || true
    ${pkgs.iproute2}/bin/ip link del "${cfg.interfaceName}" 2>/dev/null || true

    ${pkgs.iproute2}/bin/ip link add "${cfg.interfaceName}" type wireguard
    ${pkgs.iproute2}/bin/ip link set "${cfg.interfaceName}" netns "${cfg.namespace}"
    ${pkgs.iproute2}/bin/ip netns exec "${cfg.namespace}" ${pkgs.wireguard-tools}/bin/wg setconf "${cfg.interfaceName}" "${cfg.configFile}"
    ${lib.concatMapStringsSep "\n" (addr: ''
      ${pkgs.iproute2}/bin/ip -n "${cfg.namespace}" addr add "${addr}" dev "${cfg.interfaceName}"
    '') cfg.addresses}
    ${pkgs.iproute2}/bin/ip -n "${cfg.namespace}" link set "${cfg.interfaceName}" up
    ${pkgs.iproute2}/bin/ip -n "${cfg.namespace}" route replace default dev "${cfg.interfaceName}"

    ${pkgs.iproute2}/bin/ip -n "${cfg.namespace}" link show dev "${cfg.interfaceName}" | grep -q 'UP'
    ${pkgs.iproute2}/bin/ip -n "${cfg.namespace}" route show default dev "${cfg.interfaceName}" | grep -q '^default'

    # Traffic to the VPN resolver triggers a handshake even without PersistentKeepalive.
    # Verify the handshake on the new interface without requiring an ICMP reply.
    for ((attempt = 0; attempt < 15; attempt++)); do
      ${pkgs.iproute2}/bin/ip netns exec "${cfg.namespace}" \
        ${pkgs.iputils}/bin/ping -n -I "${cfg.interfaceName}" -c 1 -W 1 -- \
        ${lib.escapeShellArg (builtins.head (cfg.dnsServers ++ [ "" ]))} >/dev/null 2>&1 || true
      if ${pkgs.iproute2}/bin/ip netns exec "${cfg.namespace}" \
        ${pkgs.wireguard-tools}/bin/wg show "${cfg.interfaceName}" latest-handshakes \
        | ${pkgs.gawk}/bin/awk '$2 > 0 { ready = 1 } END { exit !ready }'; then
        exec ${config.systemd.package}/bin/systemd-notify --ready
      fi
      sleep 1
    done
    echo "No WireGuard handshake before the VPN readiness deadline." >&2
    exit 1
  '';
in
{
  options.homelab.vpnNetns = {
    enable = lib.mkEnableOption "isolated kernel WireGuard VPN network namespace";

    namespace = lib.mkOption {
      type = lib.types.str;
      default = "vpn";
      description = "Name of the isolated network namespace.";
    };

    interfaceName = lib.mkOption {
      type = lib.types.str;
      default = "wg0";
      description = "WireGuard interface name inside the isolated network namespace.";
    };

    autoStart = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Start wg-netns.service automatically at boot (disable when tests inject ephemeral keys after boot).";
    };

    configFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Path to the wg setconf file (for example a SOPS-decrypted secret or ephemeral test config).";
    };

    addresses = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "IPv4 CIDR addresses assigned to the WireGuard interface inside the namespace.";
    };

    dnsServers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "10.64.0.1" ];
      description = "VPN tunnel-internal DNS server IPv4 addresses written to /etc/netns/<namespace>/resolv.conf.";
    };

    boundServices = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Systemd service names coupled to wg-netns.service via BindsTo= inside the VPN namespace.";
    };

    controlProxy = {
      ports = lib.mkOption {
        type = lib.types.attrsOf lib.types.port;
        default = { };
        example = {
          qbt = 8080;
        };
        description = ''
          Web UI ports in the VPN namespace that the host can reach. Each entry
          makes a <name>-control-proxy socket on the same port of 127.0.0.1 (BR-01).
        '';
      };

    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.configFile != null;
        message = "homelab.vpnNetns.configFile must be set when homelab.vpnNetns.enable is true.";
      }
      {
        assertion = cfg.addresses != [ ];
        message = "homelab.vpnNetns.addresses must not be empty when homelab.vpnNetns.enable is true.";
      }
      {
        assertion = cfg.dnsServers != [ ];
        message = "homelab.vpnNetns.dnsServers must not be empty to prevent DNS leaks (BR-02).";
      }
      {
        assertion = !(builtins.elem "127.0.0.53" cfg.dnsServers);
        message = "homelab.vpnNetns.dnsServers must not use host systemd-resolved stub 127.0.0.53 (BR-02).";
      }
    ];

    environment.systemPackages = with pkgs; [
      iproute2
      nftables
      wireguard-tools
    ];

    systemd.services = {
      "netns@${cfg.namespace}" = {
        description = "Isolated torrent VPN network namespace (${cfg.namespace})";
        before = [ "network.target" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = netnsUpScript;
          ExecStop = "-${pkgs.iproute2}/bin/ip netns del ${cfg.namespace}";
        };
      };

      wg-netns = {
        description = "WireGuard interface (${cfg.interfaceName}) inside netns/${cfg.namespace}";
        bindsTo = [ netnsUnit ];
        requires = [
          netnsUnit
          "network.target"
        ];
        after = [
          netnsUnit
          "network.target"
        ];
        wantedBy = lib.mkIf cfg.autoStart [ "multi-user.target" ];
        unitConfig = {
          # Bounded retry: at most 4 attempts in 5 minutes (1 initial + 3 retries).
          StartLimitIntervalSec = "5min";
          StartLimitBurst = 4;
        };
        serviceConfig = {
          Type = "notify";
          RemainAfterExit = true;
          NotifyAccess = "main";
          ExecStart = wgStartScript;
          ExecStopPost = "-${pkgs.iproute2}/bin/ip -n ${cfg.namespace} link del ${cfg.interfaceName}";
          Restart = "on-failure";
          RestartSec = "15s";
          # Do not retry missing or unreadable configuration files (EX_CONFIG).
          RestartPreventExitStatus = [ 78 ];
        };
      };
    }
    // lib.mapAttrs' (
      name: port:
      lib.nameValuePair "${name}-control-proxy" {
        description = "TCP proxy to the ${name} web UI inside netns/${cfg.namespace}";
        # Requisite, not Requires: a connection must not start a stopped VPN.
        requisite = [ "wg-netns.service" ];
        # The proxy also holds the listening socket, so it must stop with the socket unit.
        partOf = [
          "wg-netns.service"
          "${name}-control-proxy.socket"
        ];
        after = [ "wg-netns.service" ];
        serviceConfig = {
          NetworkNamespacePath = netnsPath;
          ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString port}";
          DynamicUser = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
        };
      }
    ) cfg.controlProxy.ports
    // lib.genAttrs cfg.boundServices (_: {
      bindsTo = [ "wg-netns.service" ];
      requires = [ "wg-netns.service" ];
      after = [ "wg-netns.service" ];
      wantedBy = [ "wg-netns.service" ];
      serviceConfig = {
        NetworkNamespacePath = netnsPath;
        BindReadOnlyPaths = [ "${resolvConfPath}:/etc/resolv.conf" ];
      };
    });

    # An app must not connect here directly: a socket on its bridge would open every VPN port to it.
    # modules/app-networks.nix makes the paths to one port.
    # The sockets open after the VPN is ready and close when it stops (BR-02).
    systemd.sockets = lib.mapAttrs' (
      name: port:
      lib.nameValuePair "${name}-control-proxy" {
        description = "Control sockets for the ${name} web UI inside netns/${cfg.namespace}";
        wantedBy = [
          "wg-netns.service"
          "nftables.service"
        ];
        # Starting the firewall must not start a VPN that the operator stopped.
        requisite = [ "wg-netns.service" ];
        partOf = [ "wg-netns.service" ];
        bindsTo = [ "nftables.service" ];
        after = [
          "wg-netns.service"
          "nftables.service"
        ];
        # The default Before=sockets.target makes an ordering cycle with wg-netns.service.
        unitConfig.DefaultDependencies = false;
        before = [ "shutdown.target" ];
        conflicts = [ "shutdown.target" ];
        socketConfig = {
          ListenStream = "127.0.0.1:${toString port}";
        };
      }
    ) cfg.controlProxy.ports;
  };
}
