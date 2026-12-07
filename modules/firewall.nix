{ ... }:

{
  # Zero public ingress (BR-01): use nftables and drop all unsolicited ingress by default.
  # Containers must bind to 127.0.0.1 (never 0.0.0.0) so rootful netavark PREROUTING DNAT
  # rules cannot bypass the host INPUT chain.
  networking.nftables.enable = true;

  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ ];
    # Allow Tailscale direct UDP connections on 41641 to avoid WAN hairpinning on the LAN.
    allowedUDPPorts = [ 41641 ];
  };
}
