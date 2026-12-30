#!/usr/bin/env bash
# Unit tests for scripts/ci/check-tailscale-acl.sh using positive and negative HuJSON fixtures.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
CHECK_SCRIPT="${SCRIPT_DIR}/check-tailscale-acl.sh"
PROD_POLICY="${REPO_ROOT}/config/tailscale/policy.hujson"

TMP_ROOT=""
TESTS_RUN=0
TESTS_FAILED=0

cleanup() {
  if [[ -n "${TMP_ROOT}" && -d "${TMP_ROOT}" ]]; then
    rm -rf "${TMP_ROOT}"
  fi
}
trap cleanup EXIT

assert_pass() {
  local name="$1"
  local file="$2"
  local output
  TESTS_RUN=$((TESTS_RUN + 1))

  if output="$("${CHECK_SCRIPT}" "${file}" 2>&1)"; then
    printf 'PASS: %s\n' "${name}"
  else
    printf 'FAIL: %s (expected pass, got exit != 0)\n%s\n' "${name}" "${output}" >&2
    TESTS_FAILED=$((TESTS_FAILED + 1))
  fi
}

assert_fail_with() {
  local name="$1"
  local expected_substr="$2"
  local file="$3"
  local output
  TESTS_RUN=$((TESTS_RUN + 1))

  if output="$("${CHECK_SCRIPT}" "${file}" 2>&1)"; then
    printf 'FAIL: %s (expected failure matching "%s", got pass)\n%s\n' "${name}" "${expected_substr}" "${output}" >&2
    TESTS_FAILED=$((TESTS_FAILED + 1))
    return
  fi

  if [[ "${output}" == *"${expected_substr}"* ]]; then
    printf 'PASS: %s\n' "${name}"
  else
    printf 'FAIL: %s (expected "%s" in output)\n%s\n' "${name}" "${expected_substr}" "${output}" >&2
    TESTS_FAILED=$((TESTS_FAILED + 1))
  fi
}

run_tests() {
  TMP_ROOT="$(mktemp -d)"

  # 1. Tracked production policy passes.
  assert_pass "Tracked config/tailscale/policy.hujson passes" "${PROD_POLICY}"

  # 2. HuJSON with block comments, // inside strings, and trailing commas passes.
  local hujson_ok="${TMP_ROOT}/hujson-ok.hujson"
  python3 - "${PROD_POLICY}" "${hujson_ok}" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
# Add a block comment and trailing comma to verify HuJSON parser fidelity.
src = "/* Header block comment */\n" + src.replace('"12h",', '"12h", /* inline */')
src = src.replace('"family@example.com"\n    ]', '"family@example.com",\n    ]')
Path(sys.argv[2]).write_text(src, encoding="utf-8")
PY
  assert_pass "HuJSON block comments and trailing commas parse cleanly" "${hujson_ok}"

  # 3. Malformed HuJSON syntax fails.
  local bad_syntax="${TMP_ROOT}/bad-syntax.hujson"
  printf '{ "grants": [ }\n' > "${bad_syntax}"
  assert_fail_with "Rejects invalid HuJSON syntax" "HuJSON parse error" "${bad_syntax}"

  # 4. Legacy acls key rejected.
  local bad_acls="${TMP_ROOT}/bad-acls.hujson"
  python3 - "${PROD_POLICY}" "${bad_acls}" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
src = src.replace('"grants": [', '"acls": [],\n  "grants": [', 1)
Path(sys.argv[2]).write_text(src, encoding="utf-8")
PY
  assert_fail_with "Rejects legacy acls key" "Legacy 'acls' key is forbidden" "${bad_acls}"

  # 5. Non-admin tagOwners rejected.
  local bad_tag_owner="${TMP_ROOT}/bad-tag-owner.hujson"
  python3 - "${PROD_POLICY}" "${bad_tag_owner}" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
src = src.replace('"tag:nas": ["autogroup:admin"]', '"tag:nas": ["autogroup:admin", "group:family"]', 1)
Path(sys.argv[2]).write_text(src, encoding="utf-8")
PY
  assert_fail_with "Rejects non-admin tagOwners" "tagOwners['tag:nas']" "${bad_tag_owner}"

  # 6. Wildcard / autogroup:member grant rejected.
  local bad_wildcard="${TMP_ROOT}/bad-wildcard.hujson"
  python3 - "${PROD_POLICY}" "${bad_wildcard}" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
src = src.replace('"src": ["autogroup:shared"]', '"src": ["autogroup:member"]', 1)
Path(sys.argv[2]).write_text(src, encoding="utf-8")
PY
  assert_fail_with "Rejects autogroup:member broad src" "forbidden broad src" "${bad_wildcard}"

  # 7. group:family granted access to tag:admin-apps or port 22 rejected.
  local bad_family_admin="${TMP_ROOT}/bad-family-admin.hujson"
  python3 - "${PROD_POLICY}" "${bad_family_admin}" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
src = src.replace('"dst": ["tag:photos", "tag:media"]', '"dst": ["tag:photos", "tag:admin-apps"]', 1)
Path(sys.argv[2]).write_text(src, encoding="utf-8")
PY
  assert_fail_with "Rejects group:family access to tag:admin-apps" "group:family must only target" "${bad_family_admin}"

  # 8. group:family granted exit node (autogroup:internet) rejected.
  local bad_family_exit="${TMP_ROOT}/bad-family-exit.hujson"
  python3 - "${PROD_POLICY}" "${bad_family_exit}" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
src = src.replace('"src": ["autogroup:admin", "tag:travel-tv"]', '"src": ["autogroup:admin", "tag:travel-tv", "group:family"]', 1)
Path(sys.argv[2]).write_text(src, encoding="utf-8")
PY
  assert_fail_with "Rejects group:family exit-node access" "must not grant autogroup:internet to group:family" "${bad_family_exit}"

  # 9. tag:travel-tv granted access to tag:photos rejected.
  local bad_tv_photos="${TMP_ROOT}/bad-tv-photos.hujson"
  python3 - "${PROD_POLICY}" "${bad_tv_photos}" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
src = src.replace('"dst": ["tag:media"]', '"dst": ["tag:media", "tag:photos"]', 1)
Path(sys.argv[2]).write_text(src, encoding="utf-8")
PY
  assert_fail_with "Rejects tag:travel-tv access to tag:photos" "tag:travel-tv must only target" "${bad_tv_photos}"

  # 10. autogroup:shared granted access to tag:media rejected.
  local bad_shared="${TMP_ROOT}/bad-shared.hujson"
  python3 - "${PROD_POLICY}" "${bad_shared}" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
src = src.replace('"dst": ["tag:media-share"]', '"dst": ["tag:media"]', 1)
Path(sys.argv[2]).write_text(src, encoding="utf-8")
PY
  assert_fail_with "Rejects autogroup:shared access outside tag:media-share" "autogroup:shared must only target" "${bad_shared}"

  # 11. ssh rule allowing root rejected.
  local bad_ssh_root="${TMP_ROOT}/bad-ssh-root.hujson"
  python3 - "${PROD_POLICY}" "${bad_ssh_root}" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
src = src.replace('"users": ["autogroup:nonroot"]', '"users": ["autogroup:nonroot", "root"]', 1)
Path(sys.argv[2]).write_text(src, encoding="utf-8")
PY
  assert_fail_with "Rejects root in ssh users" "exclude 'root' and '*'" "${bad_ssh_root}"

  # 12. Admin granted wildcard ports to sidecar tags rejected.
  local bad_admin_sidecar_ip="${TMP_ROOT}/bad-admin-sidecar-ip.hujson"
  python3 - "${PROD_POLICY}" "${bad_admin_sidecar_ip}" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
src = src.replace(
    '"dst": [\n        "tag:photos",\n        "tag:media",\n        "tag:media-share",\n        "tag:admin-apps"\n      ],\n      "ip": ["tcp:443"]',
    '"dst": [\n        "tag:photos",\n        "tag:media",\n        "tag:media-share",\n        "tag:admin-apps"\n      ],\n      "ip": ["*"]',
    1,
)
Path(sys.argv[2]).write_text(src, encoding="utf-8")
PY
  assert_fail_with "Rejects wildcard ports on admin sidecar grant" "targeting sidecar tags" "${bad_admin_sidecar_ip}"

  # 13. Missing admin deny test for port 8080 on sidecar tags rejected.
  local bad_missing_8080_deny="${TMP_ROOT}/bad-missing-8080-deny.hujson"
  python3 - "${PROD_POLICY}" "${bad_missing_8080_deny}" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
src = src.replace('"tag:admin-apps:8080"', '"tag:admin-apps:9999"', 1)
Path(sys.argv[2]).write_text(src, encoding="utf-8")
PY
  assert_fail_with "Rejects missing admin port 8080 deny test" "admin is denied port 8080" "${bad_missing_8080_deny}"

  printf '\nSummary: %d tests run, %d failed.\n' "${TESTS_RUN}" "${TESTS_FAILED}"
  if [[ ${TESTS_FAILED} -ne 0 ]]; then
    exit 1
  fi
}

run_tests
