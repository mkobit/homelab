#!/usr/bin/env bash
# Unit tests for scripts/vpn/check-ip-leak.sh (BR-02).

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK_SCRIPT="${SCRIPT_DIR}/check-ip-leak.sh"

TMP_ROOT=""
TESTS_RUN=0
TESTS_FAILED=0

cleanup() {
  if [[ -n "${TMP_ROOT}" && -d "${TMP_ROOT}" ]]; then
    rm -rf "${TMP_ROOT}"
  fi
}
trap cleanup EXIT

setup_tmp() {
  TMP_ROOT="$(mktemp -d)"
}

write_mocks() {
  local case_dir="$1"
  local ipv6_disable_all="$2"
  local ipv6_disable_def="$3"
  local ipv6_accept_ra="$4"
  local ipv6_addrs="$5"
  local wg_link_state="$6"
  local wg_default_route="$7"
  local host_ip="$8"
  local vpn_ip="$9"
  local vpn_curl_exit="${10:-0}"

  mkdir -p "${case_dir}/bin"

  cat >"${case_dir}/bin/sysctl" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "-n" ]]; then
  case "\${2:-}" in
    net.ipv6.conf.all.disable_ipv6) printf '%s\n' "${ipv6_disable_all}" ;;
    net.ipv6.conf.default.disable_ipv6) printf '%s\n' "${ipv6_disable_def}" ;;
    net.ipv6.conf.all.accept_ra) printf '%s\n' "${ipv6_accept_ra}" ;;
    *) exit 1 ;;
  esac
  exit 0
fi
exit 1
EOF
  chmod +x "${case_dir}/bin/sysctl"

  cat >"${case_dir}/bin/curl" <<EOF
#!/usr/bin/env bash
if [[ "\${MOCK_IN_NETNS:-0}" == "1" ]]; then
  if [[ "${vpn_curl_exit}" -ne 0 ]]; then
    exit "${vpn_curl_exit}"
  fi
  printf '%s\n' "${vpn_ip}"
else
  printf '%s\n' "${host_ip}"
fi
EOF
  chmod +x "${case_dir}/bin/curl"

  cat >"${case_dir}/bin/ip" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "netns" && "\${2:-}" == "exec" ]]; then
  shift 3
  export MOCK_IN_NETNS=1
  exec "\$@"
fi
if [[ "\${1:-}" == "-n" ]]; then
  shift 2
  case "\${1:-} \${2:-}" in
    "-6 addr")
      printf '%s\n' "${ipv6_addrs}"
      exit 0
      ;;
    "link show")
      printf '%s\n' "${wg_link_state}"
      exit 0
      ;;
    "route show")
      printf '%s\n' "${wg_default_route}"
      exit 0
      ;;
  esac
fi
exit 1
EOF
  chmod +x "${case_dir}/bin/ip"
}

run_case() {
  local name="$1"
  local expected_status="$2"
  local expected_text="$3"
  local resolv_content="$4"
  shift 4

  local case_dir
  case_dir="$(mktemp -d "${TMP_ROOT}/case.XXXXXX")"
  write_mocks "${case_dir}" "$@"
  printf '%s\n' "${resolv_content}" >"${case_dir}/resolv.conf"

  TESTS_RUN=$((TESTS_RUN + 1))

  local output status=0
  output="$(
    IP_BIN="${case_dir}/bin/ip" \
    CURL_BIN="${case_dir}/bin/curl" \
    SYSCTL_BIN="${case_dir}/bin/sysctl" \
    VPN_RESOLV_CONF="${case_dir}/resolv.conf" \
    "${CHECK_SCRIPT}" 2>&1
  )" || status=$?

  if [[ "${expected_status}" == "pass" ]]; then
    if [[ "${status}" -eq 0 ]]; then
      printf 'PASS: %s\n' "${name}"
    else
      printf 'FAIL: %s (expected pass, got exit %d)\n%s\n' "${name}" "${status}" "${output}" >&2
      TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
    return
  fi

  if [[ "${status}" -eq 0 ]]; then
    printf 'FAIL: %s (expected failure, got pass)\n%s\n' "${name}" "${output}" >&2
    TESTS_FAILED=$((TESTS_FAILED + 1))
    return
  fi

  if [[ -z "${expected_text}" || "${output}" == *"${expected_text}"* ]]; then
    printf 'PASS: %s\n' "${name}"
  else
    printf 'FAIL: %s (expected "%s" in output)\n%s\n' "${name}" "${expected_text}" "${output}" >&2
    TESTS_FAILED=$((TESTS_FAILED + 1))
  fi
}

main() {
  setup_tmp

  run_case "Valid VPN namespace passes" "pass" "" \
    "nameserver 10.64.0.1" \
    "1" "1" "0" "" "wg0: <POINTOPOINT,NOARP,UP,LOWER_UP>" "default dev wg0 scope link" "203.0.113.10" "198.51.100.42" 0

  run_case "Matching host and VPN IP fails" "fail" "IP leak detected" \
    "nameserver 10.64.0.1" \
    "1" "1" "0" "" "wg0: <POINTOPOINT,NOARP,UP,LOWER_UP>" "default dev wg0 scope link" "203.0.113.10" "203.0.113.10" 0

  run_case "IPv6 enabled fails" "fail" "disable_ipv6 must be 1" \
    "nameserver 10.64.0.1" \
    "0" "1" "0" "" "wg0: <POINTOPOINT,NOARP,UP,LOWER_UP>" "default dev wg0 scope link" "203.0.113.10" "198.51.100.42" 0

  run_case "IPv6 address present fails" "fail" "IPv6 address detected" \
    "nameserver 10.64.0.1" \
    "1" "1" "0" "    inet6 fe80::1/64 scope link" "wg0: <POINTOPOINT,NOARP,UP,LOWER_UP>" "default dev wg0 scope link" "203.0.113.10" "198.51.100.42" 0

  run_case "Host systemd-resolved DNS fails" "fail" "Forbidden host/bridge/LAN nameserver" \
    "nameserver 127.0.0.53" \
    "1" "1" "0" "" "wg0: <POINTOPOINT,NOARP,UP,LOWER_UP>" "default dev wg0 scope link" "203.0.113.10" "198.51.100.42" 0

  run_case "LAN DNS fails" "fail" "Forbidden host/bridge/LAN nameserver" \
    "nameserver 192.168.4.1" \
    "1" "1" "0" "" "wg0: <POINTOPOINT,NOARP,UP,LOWER_UP>" "default dev wg0 scope link" "203.0.113.10" "198.51.100.42" 0

  run_case "Down wg0 interface fails" "fail" "not UP" \
    "nameserver 10.64.0.1" \
    "1" "1" "0" "" "wg0: <POINTOPOINT,NOARP>" "default dev wg0 scope link" "203.0.113.10" "198.51.100.42" 0

  run_case "Missing default route fails" "fail" "Default route does not use" \
    "nameserver 10.64.0.1" \
    "1" "1" "0" "" "wg0: <POINTOPOINT,NOARP,UP,LOWER_UP>" "" "203.0.113.10" "198.51.100.42" 0

  run_case "VPN curl failure fails" "fail" "Failed to query VPN external IP" \
    "nameserver 10.64.0.1" \
    "1" "1" "0" "" "wg0: <POINTOPOINT,NOARP,UP,LOWER_UP>" "default dev wg0 scope link" "203.0.113.10" "198.51.100.42" 7

  printf '\nSummary: %d/%d passed\n' "$((TESTS_RUN - TESTS_FAILED))" "${TESTS_RUN}"
  if [[ "${TESTS_FAILED}" -ne 0 ]]; then
    exit 1
  fi
}

main "$@"
