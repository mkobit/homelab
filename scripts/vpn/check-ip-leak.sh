#!/usr/bin/env bash
# Verify BR-02 VPN namespace isolation: IPv6 disabled, VPN-only DNS, wg0 route, and non-ISP exit IP.

set -Eeuo pipefail

VPN_NAMESPACE="${VPN_NAMESPACE:-vpn}"
VPN_INTERFACE="${VPN_INTERFACE:-wg0}"
VPN_RESOLV_CONF="${VPN_RESOLV_CONF:-/etc/netns/${VPN_NAMESPACE}/resolv.conf}"
IP_CHECK_URL="${IP_CHECK_URL:-https://api.ipify.org}"

IP_BIN="${IP_BIN:-ip}"
CURL_BIN="${CURL_BIN:-curl}"
SYSCTL_BIN="${SYSCTL_BIN:-sysctl}"

die() {
  printf 'BR-02 leak check FAILED: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: ${cmd}"
}

check_ipv6_disabled() {
  local all_disabled default_disabled all_ra ipv6_addrs

  all_disabled="$("$IP_BIN" netns exec "$VPN_NAMESPACE" "$SYSCTL_BIN" -n net.ipv6.conf.all.disable_ipv6)"
  [[ "$all_disabled" == "1" ]] || die "net.ipv6.conf.all.disable_ipv6 must be 1 inside netns/${VPN_NAMESPACE} (got: ${all_disabled})"

  default_disabled="$("$IP_BIN" netns exec "$VPN_NAMESPACE" "$SYSCTL_BIN" -n net.ipv6.conf.default.disable_ipv6)"
  [[ "$default_disabled" == "1" ]] || die "net.ipv6.conf.default.disable_ipv6 must be 1 inside netns/${VPN_NAMESPACE} (got: ${default_disabled})"

  all_ra="$("$IP_BIN" netns exec "$VPN_NAMESPACE" "$SYSCTL_BIN" -n net.ipv6.conf.all.accept_ra)"
  [[ "$all_ra" == "0" ]] || die "net.ipv6.conf.all.accept_ra must be 0 inside netns/${VPN_NAMESPACE} (got: ${all_ra})"

  ipv6_addrs="$("$IP_BIN" -n "$VPN_NAMESPACE" -6 addr show)"
  if printf '%s\n' "$ipv6_addrs" | grep -q 'inet6 '; then
    die "IPv6 address detected inside netns/${VPN_NAMESPACE}"
  fi
}

check_resolv_conf() {
  [[ -r "$VPN_RESOLV_CONF" ]] || die "VPN resolv.conf is missing or unreadable: ${VPN_RESOLV_CONF}"

  if ! grep -Eq '^[[:space:]]*nameserver[[:space:]]+[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "$VPN_RESOLV_CONF"; then
    die "No IPv4 nameserver found in ${VPN_RESOLV_CONF}"
  fi

  if grep -Eq '^[[:space:]]*nameserver[[:space:]]+(127\.0\.0\.53|10\.88\.|10\.89\.|192\.168\.)' "$VPN_RESOLV_CONF"; then
    die "Forbidden host/bridge/LAN nameserver found in ${VPN_RESOLV_CONF}"
  fi
}

check_tunnel_route() {
  local link_out route_out

  link_out="$("$IP_BIN" -n "$VPN_NAMESPACE" link show dev "$VPN_INTERFACE")"
  printf '%s\n' "$link_out" | grep -q 'UP' || die "Interface ${VPN_INTERFACE} is not UP inside netns/${VPN_NAMESPACE}"

  route_out="$("$IP_BIN" -n "$VPN_NAMESPACE" route show default dev "$VPN_INTERFACE")"
  printf '%s\n' "$route_out" | grep -q '^default' || die "Default route does not use ${VPN_INTERFACE} inside netns/${VPN_NAMESPACE}"
}

is_ipv4() {
  local ip="$1"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
}

check_external_ip() {
  local host_ip vpn_ip

  host_ip="$("$CURL_BIN" -4 -fsS --max-time 10 "$IP_CHECK_URL" | tr -d '[:space:]')" || die "Failed to query host external IP from ${IP_CHECK_URL}"
  is_ipv4 "$host_ip" || die "Host external IP is not a valid IPv4 address: ${host_ip}"

  vpn_ip="$("$IP_BIN" netns exec "$VPN_NAMESPACE" "$CURL_BIN" -4 -fsS --max-time 10 "$IP_CHECK_URL" | tr -d '[:space:]')" || die "Failed to query VPN external IP inside netns/${VPN_NAMESPACE}"
  is_ipv4 "$vpn_ip" || die "VPN external IP is not a valid IPv4 address: ${vpn_ip}"

  if [[ "$vpn_ip" == "$host_ip" ]]; then
    die "IP leak detected: netns/${VPN_NAMESPACE} exit IP (${vpn_ip}) matches host ISP IP (${host_ip})"
  fi

  printf 'BR-02 leak check passed: netns/%s exit IP (%s) differs from host IP (%s).\n' "$VPN_NAMESPACE" "$vpn_ip" "$host_ip"
}

main() {
  require_cmd "$IP_BIN"
  require_cmd "$CURL_BIN"
  require_cmd "$SYSCTL_BIN"

  check_ipv6_disabled
  check_resolv_conf
  check_tunnel_route
  check_external_ip
}

main "$@"
