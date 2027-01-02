# VPN scripts

## Overview

Check that the VPN network namespace does not leak traffic. The namespace comes from [the VPN module](../../modules/README.md).

## Interface

- `check-ip-leak.sh` reads `VPN_NAMESPACE`, `VPN_INTERFACE`, `VPN_RESOLV_CONF`, and `IP_CHECK_URL`. [scripts/vpn/check-ip-leak.sh:VPN_NAMESPACE] [scripts/vpn/check-ip-leak.sh:IP_CHECK_URL]
- `IP_BIN`, `CURL_BIN`, and `SYSCTL_BIN` replace the tools. [scripts/vpn/check-ip-leak.sh:SYSCTL_BIN]
- The torrent stack runs the script from a timer. [modules/torrent-stack.nix:vpn-ip-leak-check]

## Invariants

- IPv6 must be off, with no IPv6 address in the namespace. [scripts/vpn/check-ip-leak.sh:check_ipv6_disabled]
- `resolv.conf` must have an IPv4 name server and none of the rejected host, bridge, or `192.168.` prefixes. This is a deny list, not a proof that DNS uses the tunnel. [scripts/vpn/check-ip-leak.sh:check_resolv_conf]
- The interface must be up and have the default route. [scripts/vpn/check-ip-leak.sh:check_tunnel_route]
- The namespace exit IP must differ from the host exit IP. [scripts/vpn/check-ip-leak.sh:check_external_ip]

## Side effects

- The script sends HTTPS requests to `IP_CHECK_URL` from the host and from the namespace. It prints both IP addresses, so they go to the journal. [scripts/vpn/check-ip-leak.sh:check_external_ip]
- The script does not stop services. It reports a failure by exit status. [scripts/vpn/check-ip-leak.sh:die]
- The test script writes temporary mocks and removes them. [scripts/vpn/test-check-ip-leak.sh:write_mocks]

## Verification

- Run: `bash scripts/vpn/test-check-ip-leak.sh`
- CI runs this test script in the `vpn-leak-check` job. [.github/workflows/static-ci.yml:vpn-leak-check]
- `checks.x86_64-linux.vm-torrent-vpn` runs the leak check itself. [tests/vm-torrent-vpn.nix:check-ip-leak.sh]
