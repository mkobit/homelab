#!/usr/bin/env bash
# Unit tests for scripts/tailscale/check-key-expiry.sh (SEC-04).

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK_SCRIPT="${SCRIPT_DIR}/check-key-expiry.sh"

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

make_mock_tailscale() {
  local mock_bin="$1"
  local json_file="$2"
  local exit_code="${3:-0}"

  cat >"${mock_bin}" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "status" && "\${2:-}" == "--json" ]]; then
  if [[ "${exit_code}" -ne 0 ]]; then
    exit "${exit_code}"
  fi
  cat "${json_file}"
  exit 0
fi
exit 1
EOF
  chmod +x "${mock_bin}"
}

assert_pass() {
  local name="$1"
  local json_payload="$2"
  local json_file="${TMP_ROOT}/status.json"
  local mock_bin="${TMP_ROOT}/mock-tailscale"
  local output

  TESTS_RUN=$((TESTS_RUN + 1))
  printf '%s\n' "${json_payload}" >"${json_file}"
  make_mock_tailscale "${mock_bin}" "${json_file}" 0

  if output="$(TAILSCALE_BIN="${mock_bin}" "${CHECK_SCRIPT}" 2>&1)"; then
    printf 'PASS: %s\n' "${name}"
  else
    printf 'FAIL: %s (expected pass, got exit != 0)\n%s\n' "${name}" "${output}" >&2
    TESTS_FAILED=$((TESTS_FAILED + 1))
  fi
}

assert_fail() {
  local name="$1"
  local expected_text="$2"
  local json_payload="$3"
  local exit_code="${4:-0}"
  local json_file="${TMP_ROOT}/status.json"
  local mock_bin="${TMP_ROOT}/mock-tailscale"
  local output

  TESTS_RUN=$((TESTS_RUN + 1))
  printf '%s\n' "${json_payload}" >"${json_file}"
  make_mock_tailscale "${mock_bin}" "${json_file}" "${exit_code}"

  if output="$(TAILSCALE_BIN="${mock_bin}" "${CHECK_SCRIPT}" 2>&1)"; then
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

  assert_pass "Tagged self and peer with null KeyExpiry pass" '{
    "Self": { "HostName": "nas", "Tags": ["tag:nas"], "KeyExpiry": null },
    "Peer": {
      "nodekey:1": { "HostName": "media", "Tags": ["tag:media"], "KeyExpiry": null }
    }
  }'

  assert_pass "Tagged self with zero-time KeyExpiry and null Peer passes" '{
    "Self": { "HostName": "nas", "Tags": ["tag:nas"], "KeyExpiry": "0001-01-01T00:00:00Z" },
    "Peer": null
  }'

  assert_pass "Untagged nodes with finite KeyExpiry pass" '{
    "Self": { "HostName": "laptop", "Tags": null, "KeyExpiry": "2027-06-01T00:00:00Z" },
    "Peer": {
      "nodekey:2": { "HostName": "phone", "Tags": [], "KeyExpiry": "2027-06-01T00:00:00Z" }
    }
  }'

  assert_fail "Tagged self with finite KeyExpiry fails" "nas (tags: tag:nas, KeyExpiry: 2027-06-01T00:00:00Z)" '{
    "Self": { "HostName": "nas", "Tags": ["tag:nas"], "KeyExpiry": "2027-06-01T00:00:00Z" },
    "Peer": {}
  }'

  assert_fail "Tagged peer with finite KeyExpiry fails" "media (tags: tag:media, KeyExpiry: 2027-06-01T00:00:00Z)" '{
    "Self": { "HostName": "nas", "Tags": ["tag:nas"], "KeyExpiry": null },
    "Peer": {
      "nodekey:1": { "HostName": "media", "Tags": ["tag:media"], "KeyExpiry": "2027-06-01T00:00:00Z" }
    }
  }'

  assert_fail "tailscale command failure fails check" "" '{}' 1

  printf '\nSummary: %d/%d passed\n' "$((TESTS_RUN - TESTS_FAILED))" "${TESTS_RUN}"
  if [[ "${TESTS_FAILED}" -ne 0 ]]; then
    exit 1
  fi
}

main "$@"
