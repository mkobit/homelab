{ config, lib, ... }:

let
  cfg = config.homelab.firewall;

  # Render single values directly and multi-value lists as nftables anonymous sets.
  formatNftStringSet =
    items:
    if builtins.length items == 1 then
      ''"${builtins.head items}"''
    else
      "{ ${lib.concatMapStringsSep ", " (item: ''"${item}"'') items} }";

  formatNftRawSet =
    items:
    if builtins.length items == 1 then
      builtins.head items
    else
      "{ ${lib.concatStringsSep ", " items} }";

  joinRuleBlocks =
    blocks:
    lib.concatStringsSep "\n\n" (map (lib.removeSuffix "\n") (lib.filter (block: block != "") blocks));

  # Private and special-purpose ranges. The entries must not overlap.
  privateIpv4Cidrs = "0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/3";
  privateIpv6Cidrs = "fc00::/7, fe80::/10, ::1/128";

  lanMatch = formatNftStringSet cfg.lanInterfaces;
  wanMatch = formatNftStringSet cfg.wanInterfaces;
  mediaMatch = formatNftStringSet cfg.mediaBridgeInterfaces;
  vpnBridgeMatch = formatNftStringSet cfg.vpnBridgeInterfaces;
  vpnEgressInterfaces = if cfg.wanInterfaces != [ ] then cfg.wanInterfaces else cfg.lanInterfaces;
  vpnEgressMatch = formatNftStringSet vpnEgressInterfaces;
  vpnEndpointIpMatch = formatNftRawSet cfg.vpnEndpointIps;
  dnatAllowedInIfs = formatNftStringSet (
    lib.unique [
      "lo"
      cfg.tailscaleInterface
    ]
  );

  # Keep nixos-fw (priority 0) and homelab-fw (priority 10) aligned on allowed forward egress
  # while rejecting PREROUTING DNAT bypasses and RFC1918/CGNAT/link-local lateral movement.
  mkGuardedForwardAccept = srcMatch: dstMatch: ''
    iifname ${srcMatch} oifname ${dstMatch} ct status dnat drop
    iifname ${srcMatch} oifname ${dstMatch} ip daddr { ${privateIpv4Cidrs} } drop
    iifname ${srcMatch} oifname ${dstMatch} ip6 daddr { ${privateIpv6Cidrs} } drop
    iifname ${srcMatch} oifname ${dstMatch} accept
  '';

  # Containers on these bridges can use the bridge DNS server and TCP 443 on the internet only.
  httpsBridgeInputRules = lib.concatMapStrings (bridge: ''
    iifname "${bridge.interface}" ip saddr ${bridge.subnet} ip daddr ${bridge.gateway} meta l4proto { tcp, udp } th dport 53 accept
  '') cfg.httpsBridges;

  httpsBridgeForwardRules = lib.concatMapStrings (
    bridge:
    let
      oifMatch = lib.optionalString (vpnEgressInterfaces != [ ]) "oifname ${vpnEgressMatch} ";
    in
    ''
      iifname "${bridge.interface}" ip daddr { ${privateIpv4Cidrs} } drop
      iifname "${bridge.interface}" ${oifMatch}meta nfproto ipv4 tcp dport 443 accept
      iifname "${bridge.interface}" drop
    ''
  ) cfg.httpsBridges;

  # Containers on these bridges can also use the listed host ports. This does not change their egress.
  hostPortBridgeInputRules = lib.concatMapStrings (bridge: ''
    iifname "${bridge.interface}" ip saddr ${bridge.subnet} ip daddr ${bridge.gateway} tcp dport ${formatNftRawSet (map toString (lib.unique bridge.tcpPorts))} accept
  '') cfg.hostPortBridges;

  # Traffic from the host to a published port is not forwarded, so the web UI continues to work.
  isolatedBridgeForwardRules = lib.concatMapStrings (interface: ''
    iifname "${interface}" drop
    oifname "${interface}" drop
  '') cfg.isolatedBridges;

  # Containers on these bridges can use the listed host ports only. Nothing is routed.
  controlBridgeInputRules = lib.concatMapStrings (bridge: ''
    iifname "${bridge.interface}" ip saddr ${bridge.subnet} ip daddr ${bridge.gateway} tcp dport ${formatNftRawSet (map toString bridge.tcpPorts)} accept
  '') cfg.controlBridges;

  controlBridgeForwardRules = lib.concatMapStrings (bridge: ''
    iifname "${bridge.interface}" drop
    oifname "${bridge.interface}" drop
  '') cfg.controlBridges;

  mediaForwardRules = lib.optionalString (
    cfg.mediaBridgeInterfaces != [ ] && cfg.lanInterfaces != [ ]
  ) (mkGuardedForwardAccept mediaMatch lanMatch);

  exitNodeForwardRules = lib.optionalString (cfg.enableExitNodeForward && cfg.lanInterfaces != [ ]) (
    mkGuardedForwardAccept ''"${cfg.tailscaleInterface}"'' lanMatch
  );

  vpnEndpointForwardRules =
    lib.optionalString
      (cfg.vpnBridgeInterfaces != [ ] && cfg.vpnEndpointIps != [ ] && vpnEgressInterfaces != [ ])
      ''
        iifname ${vpnBridgeMatch} oifname ${vpnEgressMatch} ct status dnat drop
        iifname ${vpnBridgeMatch} oifname ${vpnEgressMatch} ip daddr ${vpnEndpointIpMatch} udp dport ${toString cfg.vpnEndpointPort} accept
      '';

  tailscaleInputRules = lib.optionalString cfg.allowTailscaleIngress ''
    iifname "${cfg.tailscaleInterface}" tcp dport { 22, 443 } accept
    iifname "${cfg.tailscaleInterface}" meta l4proto { icmp, ipv6-icmp } accept
  '';

  # BR-01: the only TCP service open on the LAN. modules/jellyfin.nix validates these values.
  jellyfin = config.homelab.jellyfin or { };
  jellyfinLan = jellyfin.lanAccess or { };
  jellyfinLanInputRule =
    lib.optionalString
      (
        (jellyfin.enable or false)
        && (jellyfinLan.enable or false)
        && jellyfinLan.address != null
        && jellyfinLan.interface != null
        && jellyfinLan.sourceRanges != [ ]
      )
      ''
        iifname "${jellyfinLan.interface}" ip saddr ${formatNftRawSet jellyfinLan.sourceRanges} ip daddr ${jellyfinLan.address} tcp dport ${toString jellyfin.port} accept
      '';

  lanUdp41641Rule =
    if cfg.lanInterfaces != [ ] then
      "iifname ${lanMatch} udp dport 41641 accept"
    else if cfg.wanInterfaces != [ ] then
      "iifname != ${wanMatch} udp dport 41641 accept"
    else
      "udp dport 41641 accept";

  inputRuleBlocks = [
    ''
      ct state invalid drop

      # Accept container replies to connections that this host opened to a 127.0.0.1 Podman port.
      # conntrack restores the loopback address before this hook, so the next rule would drop them.
      ct state established ct direction reply ct status dnat accept

      iifname != "lo" ip daddr 127.0.0.0/8 drop
      iifname != "lo" ip6 daddr ::1 drop

      iifname "lo" accept
      ct state { established, related } accept

      # BR-01: allow only Tailscale direct WireGuard UDP on LAN interfaces
      ${lanUdp41641Rule}
    ''
    (lib.optionalString cfg.allowTailscaleIngress (
      "# BR-01: allow only explicit host ports on Tailscale overlay, never full trust\n"
      + lib.removeSuffix "\n" tailscaleInputRules
    ))
    (lib.optionalString (jellyfinLanInputRule != "") (
      "# BR-01: allow Jellyfin only from the set LAN ranges, on the set LAN interface and address\n"
      + lib.removeSuffix "\n" jellyfinLanInputRule
    ))
    (lib.optionalString (httpsBridgeInputRules != "") (
      "# Container DNS on the HTTPS-only bridges\n" + lib.removeSuffix "\n" httpsBridgeInputRules
    ))
    (lib.optionalString (hostPortBridgeInputRules != "") (
      "# ADR 0016: paths between apps, only from the bridge of the source app\n"
      + lib.removeSuffix "\n" hostPortBridgeInputRules
    ))
    (lib.optionalString (controlBridgeInputRules != "") (
      "# BR-02: control listeners, only from their own bridge\n"
      + lib.removeSuffix "\n" controlBridgeInputRules
    ))
    (lib.optionalString (cfg.lanInterfaces != [ ]) ''
      # Allow IPv6 neighbor discovery and DHCPv6 link-local replies on LAN interfaces
      iifname ${lanMatch} ip6 saddr fe80::/10 icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert, nd-router-advert } accept
      iifname ${lanMatch} ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept
    '')
  ];

  forwardRuleBlocks = [
    # Keep these two blocks first: the next block accepts established traffic.
    (lib.optionalString (isolatedBridgeForwardRules != "") (
      "# ADR 0016: never route traffic into or out of an app bridge without internet access\n"
      + lib.removeSuffix "\n" isolatedBridgeForwardRules
    ))
    (lib.optionalString (controlBridgeForwardRules != "") (
      "# BR-02: never route traffic into or out of a control bridge\n"
      + lib.removeSuffix "\n" controlBridgeForwardRules
    ))
    ''
      ct state invalid drop
      iifname != "lo" ip daddr 127.0.0.0/8 drop
      iifname != "lo" ip6 daddr ::1 drop

      ct state { established, related } accept

      # BR-01: block Podman/Docker PREROUTING DNAT bypasses arriving from LAN/WAN
      iifname != ${dnatAllowedInIfs} ct status dnat drop
    ''
    (lib.optionalString (exitNodeForwardRules != "") (
      "# BR-01: allow Tailscale exit node egress while blocking RFC1918/CGNAT/link-local\n"
      + lib.removeSuffix "\n" exitNodeForwardRules
    ))
    # Keep this block before the media rules, which accept all ports.
    (lib.optionalString (httpsBridgeForwardRules != "") (
      "# HTTPS-only bridges: allow only TCP 443 to public IPv4 addresses\n"
      + lib.removeSuffix "\n" httpsBridgeForwardRules
    ))
    (lib.optionalString (mediaForwardRules != "") (
      "# Non-VPN media bridge: allow internet metadata/updates while blocking LAN lateral scans\n"
      + lib.removeSuffix "\n" mediaForwardRules
    ))
    (lib.optionalString (cfg.vpnBridgeInterfaces != [ ]) (
      lib.concatStringsSep "\n" (
        lib.filter (line: line != "") [
          "# BR-02: drop all IPv6 and unencapsulated egress from any VPN container bridge"
          "iifname ${vpnBridgeMatch} meta nfproto ipv6 drop"
          (lib.removeSuffix "\n" vpnEndpointForwardRules)
          "iifname ${vpnBridgeMatch} drop"
        ]
      )
    ))
  ];

  bridgeOptions =
    lib.mapAttrs
      (
        _: description:
        lib.mkOption {
          type = lib.types.nonEmptyStr;
          inherit description;
        }
      )
      {
        interface = "Linux bridge interface name.";
        subnet = "IPv4 CIDR range of the bridge.";
        gateway = "IPv4 address of the host on the bridge.";
      };
in
{
  options.homelab.firewall = {
    lanInterfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "LAN interface names permitted to receive Tailscale direct UDP 41641.";
    };

    wanInterfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "WAN interface names hardened against route_localnet and unsolicited ingress.";
    };

    mediaBridgeInterfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Non-VPN media container bridge interfaces allowed internet egress without LAN lateral access.";
    };

    httpsBridges = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule { options = bridgeOptions; });
      default = [ ];
      description = "Container bridges with DNS on the gateway and egress only to TCP 443 on public IPv4 addresses.";
    };

    hostPortBridges = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = bridgeOptions // {
            tcpPorts = lib.mkOption {
              type = lib.types.nonEmptyListOf lib.types.port;
              description = "Host TCP ports on the bridge gateway that its containers can use.";
            };
          };
        }
      );
      default = [ ];
      description = "Container bridges that can reach the listed host ports. Internet access is a separate setting.";
    };

    isolatedBridges = lib.mkOption {
      type = lib.types.listOf lib.types.nonEmptyStr;
      default = [ ];
      description = "Container bridge interfaces that are never routed. The host can still open their published ports.";
    };

    controlBridges = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = bridgeOptions // {
            tcpPorts = lib.mkOption {
              type = lib.types.nonEmptyListOf lib.types.port;
              description = "Host TCP ports on the bridge gateway that its containers can use.";
            };
          };
        }
      );
      default = [ ];
      description = "Internal container bridges that can reach only the listed host ports and are never routed.";
    };

    vpnBridgeInterfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "podman-vpn" ];
      description = "VPN container bridge interfaces blocked from IPv6 and unencapsulated egress.";
    };

    tailscaleInterface = lib.mkOption {
      type = lib.types.str;
      default = "tailscale0";
      description = "Tailscale overlay network interface name.";
    };

    allowTailscaleIngress = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Allow explicit SSH, HTTPS, and ICMP ingress on the Tailscale interface.";
    };

    enableExitNodeForward = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Allow Tailscale exit node forwarding toward LAN interfaces while blocking private ranges.";
    };

    vpnEndpointIps = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Explicit VPN endpoint IPv4 addresses permitted from VPN bridge interfaces.";
    };

    vpnEndpointPort = lib.mkOption {
      type = lib.types.port;
      default = 51820;
      description = "UDP destination port permitted for explicit VPN endpoint addresses.";
    };
  };

  config = {
    # Zero public ingress (BR-01): use nftables and drop all unsolicited ingress and forward traffic.
    # Containers must bind to 127.0.0.1 (never 0.0.0.0) so rootful netavark PREROUTING DNAT
    # rules cannot bypass the host INPUT chain.
    networking = {
      firewall = {
        enable = true;
        filterForward = true;
        allowPing = false;
        checkReversePath = "loose";
        trustedInterfaces = [ ];
        allowedTCPPorts = [ ];
        # Allow Tailscale direct UDP connections on 41641; restrict to lanInterfaces once configured.
        allowedUDPPorts = if cfg.lanInterfaces == [ ] then [ 41641 ] else [ ];
        interfaces =
          if cfg.lanInterfaces == [ ] then
            { }
          else
            lib.genAttrs cfg.lanInterfaces (_: {
              allowedUDPPorts = [ 41641 ];
            });
        extraInputRules = joinRuleBlocks [
          tailscaleInputRules
          jellyfinLanInputRule
          httpsBridgeInputRules
          hostPortBridgeInputRules
          controlBridgeInputRules
        ];
        extraForwardRules = joinRuleBlocks [
          isolatedBridgeForwardRules
          controlBridgeForwardRules
          httpsBridgeForwardRules
          mediaForwardRules
          exitNodeForwardRules
          vpnEndpointForwardRules
        ];
      };

      nftables = {
        enable = true;
        tables.homelab-fw = {
          family = "inet";
          content = ''
            chain input {
              type filter hook input priority filter + 10; policy drop;

            ${joinRuleBlocks inputRuleBlocks}
            }

            chain forward {
              # Priority 10 executes after netavark (priority 0); policy drop overrides netavark accepts
              type filter hook forward priority filter + 10; policy drop;

            ${joinRuleBlocks forwardRuleBlocks}
            }
          '';
        };
      };
    };

    boot.kernel.sysctl = {
      "net.ipv4.ip_forward" = 1;
      "net.ipv4.conf.all.route_localnet" = 0;
    }
    // builtins.listToAttrs (
      map (iface: lib.nameValuePair "net.ipv4.conf.${iface}.route_localnet" 0) (
        lib.unique (cfg.lanInterfaces ++ cfg.wanInterfaces)
      )
    );
  };
}
