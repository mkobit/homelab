#!/usr/bin/env bash
# Self-test suite for scripts/ci/check-policy-invariants.sh using temporary
# positive and negative fixtures.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK_SCRIPT="${SCRIPT_DIR}/check-policy-invariants.sh"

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

assert_pass() {
  local name="$1"
  local dir="$2"
  local output
  TESTS_RUN=$((TESTS_RUN + 1))

  if output="$("${CHECK_SCRIPT}" "${dir}" 2>&1)"; then
    printf 'PASS: %s\n' "${name}"
  else
    printf 'FAIL: %s (expected pass, got exit != 0)\n%s\n' "${name}" "${output}" >&2
    TESTS_FAILED=$((TESTS_FAILED + 1))
  fi
}

assert_fail_with() {
  local name="$1"
  local expected_rule="$2"
  local dir="$3"
  local output
  TESTS_RUN=$((TESTS_RUN + 1))

  if output="$("${CHECK_SCRIPT}" "${dir}" 2>&1)"; then
    printf 'FAIL: %s (expected failure with %s, got pass)\n%s\n' "${name}" "${expected_rule}" "${output}" >&2
    TESTS_FAILED=$((TESTS_FAILED + 1))
    return
  fi

  if [[ "${output}" == *"[${expected_rule}]"* ]]; then
    printf 'PASS: %s\n' "${name}"
  else
    printf 'FAIL: %s (expected rule [%s] in output)\n%s\n' "${name}" "${expected_rule}" "${output}" >&2
    TESTS_FAILED=$((TESTS_FAILED + 1))
  fi
}

run_tests() {
  setup_tmp

  # 1. Empty directory passes.
  local empty_dir="${TMP_ROOT}/empty"
  mkdir -p "${empty_dir}"
  assert_pass "Empty directory passes" "${empty_dir}"

  # 2. Valid positive fixtures pass.
  local pos_dir="${TMP_ROOT}/positive"
  mkdir -p "${pos_dir}/compose" "${pos_dir}/quadlet" "${pos_dir}/nix" "${pos_dir}/tests/fixtures"

  cat > "${pos_dir}/compose/docker-compose.yml" <<'EOF'
services:
  gluetun:
    image: ghcr.io/qdm12/gluetun:v3.39.0@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    ports:
      - "127.0.0.1:8080:8080"
      - "100.64.1.10:8081:8081"
  qbittorrent:
    image: lscr.io/linuxserver/qbittorrent:4.6.7@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    network_mode: "service:gluetun"
  postgres:
    image: docker.io/library/postgres:16.4-alpine@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    ports:
      - "127.0.0.1:5432:5432"
  redis:
    image: docker.io/library/redis:7@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
EOF

  cat > "${pos_dir}/quadlet/transmission.container" <<'EOF'
[Container]
Image=lscr.io/linuxserver/transmission:4.0.6@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
Network=container:gluetun
EOF

  cat > "${pos_dir}/quadlet/app.container" <<'EOF'
[Container]
Image=ghcr.io/example/app:1.2.3@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
PublishPort=127.0.0.1:9000:9000
EOF

  cat > "${pos_dir}/nix/services.nix" <<'EOF'
{
  virtualisation.oci-containers.containers.db = {
    image = "docker.io/library/mariadb:11.4.2@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    ports = [ "127.0.0.1:3306:3306" ];
  };
  virtualisation.oci-containers.containers.deluge = {
    image = "lscr.io/linuxserver/deluge:2.1.1@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    extraOptions = [ "--network=container:gluetun" ];
  };
}
EOF

  # Excluded test fixture path should not trigger failures.
  cat > "${pos_dir}/tests/fixtures/bad.yml" <<'EOF'
services:
  bad:
    image: nginx:latest
    ports:
      - "0.0.0.0:80:80"
EOF

  assert_pass "Valid Compose, Quadlet, Nix, and excluded fixtures pass" "${pos_dir}"

  # 3. Negative BR-01: explicit 0.0.0.0 in Compose.
  local neg_br01_zero="${TMP_ROOT}/neg-br01-zero"
  mkdir -p "${neg_br01_zero}"
  cat > "${neg_br01_zero}/compose.yml" <<'EOF'
services:
  web:
    image: nginx:1.27.1
    ports:
      - "0.0.0.0:8080:8080"
EOF
  assert_fail_with "BR-01 rejects 0.0.0.0 port binding" "BR-01" "${neg_br01_zero}"

  # 4. Negative BR-01: unbound Compose inline ports.
  local neg_br01_unbound="${TMP_ROOT}/neg-br01-unbound"
  mkdir -p "${neg_br01_unbound}"
  cat > "${neg_br01_unbound}/compose.yml" <<'EOF'
services:
  web:
    image: nginx:1.27.1
    ports: ["8080:8080"]
EOF
  assert_fail_with "BR-01 rejects unbound Compose ports" "BR-01" "${neg_br01_unbound}"

  # 5. Negative BR-01: hostIP = "0.0.0.0" in Nix.
  local neg_br01_nix="${TMP_ROOT}/neg-br01-nix"
  mkdir -p "${neg_br01_nix}"
  cat > "${neg_br01_nix}/host.nix" <<'EOF'
{
  services.caddy.hostIP = "0.0.0.0";
}
EOF
  assert_fail_with "BR-01 rejects hostIP 0.0.0.0 in Nix" "BR-01" "${neg_br01_nix}"

  # 6. Negative BR-01: unbound Quadlet PublishPort.
  local neg_br01_quadlet="${TMP_ROOT}/neg-br01-quadlet"
  mkdir -p "${neg_br01_quadlet}"
  cat > "${neg_br01_quadlet}/web.container" <<'EOF'
[Container]
Image=nginx:1.27.1
PublishPort=8080:8080
EOF
  assert_fail_with "BR-01 rejects unbound Quadlet PublishPort" "BR-01" "${neg_br01_quadlet}"

  # 7. Negative BR-02: torrent service without VPN isolation in Compose.
  local neg_br02_novpn="${TMP_ROOT}/neg-br02-novpn"
  mkdir -p "${neg_br02_novpn}"
  cat > "${neg_br02_novpn}/compose.yml" <<'EOF'
services:
  qbittorrent:
    image: lscr.io/linuxserver/qbittorrent:4.6.7
EOF
  assert_fail_with "BR-02 rejects torrent service without VPN isolation" "BR-02" "${neg_br02_novpn}"

  # 8. Negative BR-02: torrent service exposing ports outside tunnel.
  local neg_br02_ports="${TMP_ROOT}/neg-br02-ports"
  mkdir -p "${neg_br02_ports}"
  cat > "${neg_br02_ports}/compose.yml" <<'EOF'
services:
  transmission:
    image: lscr.io/linuxserver/transmission:4.0.6
    network_mode: "service:gluetun"
    ports:
      - "127.0.0.1:9091:9091"
EOF
  assert_fail_with "BR-02 rejects torrent service with exposed ports" "BR-02" "${neg_br02_ports}"

  # 9. Negative BR-02: Quadlet torrent service without VPN isolation.
  local neg_br02_quadlet="${TMP_ROOT}/neg-br02-quadlet"
  mkdir -p "${neg_br02_quadlet}"
  cat > "${neg_br02_quadlet}/deluge.container" <<'EOF'
[Container]
Image=lscr.io/linuxserver/deluge:2.1.1
EOF
  assert_fail_with "BR-02 rejects Quadlet torrent unit without VPN isolation" "BR-02" "${neg_br02_quadlet}"

  # 10. Negative BR-02: Nix torrent config without VPN isolation.
  local neg_br02_nix="${TMP_ROOT}/neg-br02-nix"
  mkdir -p "${neg_br02_nix}"
  cat > "${neg_br02_nix}/torrent.nix" <<'EOF'
{
  services.qbittorrent.enable = true;
}
EOF
  assert_fail_with "BR-02 rejects Nix torrent config without VPN isolation" "BR-02" "${neg_br02_nix}"

  # 11. Negative TAG-PIN: :latest in Compose.
  local neg_tag_latest="${TMP_ROOT}/neg-tag-latest"
  mkdir -p "${neg_tag_latest}"
  cat > "${neg_tag_latest}/compose.yml" <<'EOF'
services:
  web:
    image: nginx:latest
EOF
  assert_fail_with "TAG-PIN rejects :latest image tag" "TAG-PIN" "${neg_tag_latest}"

  # 12. Negative TAG-PIN: floating DB tag in Compose.
  local neg_tag_db="${TMP_ROOT}/neg-tag-db"
  mkdir -p "${neg_tag_db}"
  cat > "${neg_tag_db}/compose.yml" <<'EOF'
services:
  db:
    image: postgres:16
EOF
  assert_fail_with "TAG-PIN rejects floating DB tag postgres:16" "TAG-PIN" "${neg_tag_db}"

  # 13. Negative TAG-PIN: floating DB tag in Nix.
  local neg_tag_nix="${TMP_ROOT}/neg-tag-nix"
  mkdir -p "${neg_tag_nix}"
  cat > "${neg_tag_nix}/db.nix" <<'EOF'
{
  virtualisation.oci-containers.containers.db.image = "mariadb:11-jammy";
}
EOF
  assert_fail_with "TAG-PIN rejects floating DB tag in Nix" "TAG-PIN" "${neg_tag_nix}"

  # 14. Negative TAG-PIN: :latest in Quadlet.
  local neg_tag_quadlet="${TMP_ROOT}/neg-tag-quadlet"
  mkdir -p "${neg_tag_quadlet}"
  cat > "${neg_tag_quadlet}/cache.container" <<'EOF'
[Container]
Image=docker.io/library/redis:latest
EOF
  assert_fail_with "TAG-PIN rejects :latest in Quadlet" "TAG-PIN" "${neg_tag_quadlet}"

  # 15. Negative TAG-PIN: :latest in Containerfile.
  local neg_tag_containerfile="${TMP_ROOT}/neg-tag-containerfile"
  mkdir -p "${neg_tag_containerfile}"
  cat > "${neg_tag_containerfile}/Containerfile" <<'EOF'
FROM alpine:latest
EOF
  assert_fail_with "TAG-PIN rejects :latest in Containerfile" "TAG-PIN" "${neg_tag_containerfile}"

  # 16. TAG-PIN rejects tag-only image without digest
  local neg_pin_nodigest="${TMP_ROOT}/neg-pin-nodigest"
  mkdir -p "${neg_pin_nodigest}"
  cat > "${neg_pin_nodigest}/compose.yml" <<'EOF'
services:
  web:
    image: ghcr.io/example/app:1.2.3
EOF
  assert_fail_with "TAG-PIN rejects tag-only image without digest" "TAG-PIN" "${neg_pin_nodigest}"

  # 17. TAG-PIN rejects :latest even with digest
  local neg_pin_latest_digest="${TMP_ROOT}/neg-pin-latest-digest"
  mkdir -p "${neg_pin_latest_digest}"
  cat > "${neg_pin_latest_digest}/compose.yml" <<'EOF'
services:
  web:
    image: ghcr.io/example/app:latest@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
EOF
  assert_fail_with "TAG-PIN rejects :latest even with digest" "TAG-PIN" "${neg_pin_latest_digest}"

  # 18. TAG-PIN rejects digest without tag
  local neg_pin_notag="${TMP_ROOT}/neg-pin-notag"
  mkdir -p "${neg_pin_notag}"
  cat > "${neg_pin_notag}/compose.yml" <<'EOF'
services:
  web:
    image: ghcr.io/example/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
EOF
  assert_fail_with "TAG-PIN rejects digest without tag" "TAG-PIN" "${neg_pin_notag}"

  # 19. TAG-PIN rejects uppercase hex digest
  local neg_pin_upper="${TMP_ROOT}/neg-pin-upper"
  mkdir -p "${neg_pin_upper}"
  cat > "${neg_pin_upper}/compose.yml" <<'EOF'
services:
  web:
    image: ghcr.io/example/app:1.2.3@sha256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
EOF
  assert_fail_with "TAG-PIN rejects uppercase hex digest" "TAG-PIN" "${neg_pin_upper}"

  # 20. TAG-PIN rejects tag-only Nix image literal
  local neg_pin_nix_literal="${TMP_ROOT}/neg-pin-nix-literal"
  mkdir -p "${neg_pin_nix_literal}"
  cat > "${neg_pin_nix_literal}/svc.nix" <<'EOF'
{
  virtualisation.oci-containers.containers.app.image = "ghcr.io/example/app:1.2.3";
}
EOF
  assert_fail_with "TAG-PIN rejects tag-only Nix image literal" "TAG-PIN" "${neg_pin_nix_literal}"

  # 21. TAG-PIN ignores non-literal Nix image expressions
  local pos_pin_nix_option="${TMP_ROOT}/pos-pin-nix-option"
  mkdir -p "${pos_pin_nix_option}"
  cat > "${pos_pin_nix_option}/opt.nix" <<'EOF'
{ lib, ... }:
{
  options.image = lib.mkOption { type = lib.types.str; };
  config.image = lib.mkDefault catalog.app;
}
EOF
  assert_pass "TAG-PIN ignores non-literal Nix image expressions" "${pos_pin_nix_option}"

  # 22. Valid image catalog passes
  local pos_catalog="${TMP_ROOT}/pos-catalog"
  mkdir -p "${pos_catalog}/config"
  cat > "${pos_catalog}/config/images.json" <<'EOF'
{
  "app": "ghcr.io/example/app:1.2.3@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
}
EOF
  assert_pass "Valid image catalog passes" "${pos_catalog}"

  # 23. TAG-PIN rejects unpinned catalog entry
  local neg_catalog="${TMP_ROOT}/neg-catalog"
  mkdir -p "${neg_catalog}/config"
  cat > "${neg_catalog}/config/images.json" <<'EOF'
{
  "app": "ghcr.io/example/app:1.2.3"
}
EOF
  assert_fail_with "TAG-PIN rejects unpinned catalog entry" "TAG-PIN" "${neg_catalog}"

  # 24. TAG-PIN rejects :latest catalog entry
  local neg_catalog_latest="${TMP_ROOT}/neg-catalog-latest"
  mkdir -p "${neg_catalog_latest}/config"
  cat > "${neg_catalog_latest}/config/images.json" <<'EOF'
{
  "app": "ghcr.io/example/app:latest@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
}
EOF
  assert_fail_with "TAG-PIN rejects :latest catalog entry" "TAG-PIN" "${neg_catalog_latest}"

  printf '\nSummary: %d tests run, %d failed.\n' "${TESTS_RUN}" "${TESTS_FAILED}"
  if [[ ${TESTS_FAILED} -ne 0 ]]; then
    exit 1
  fi
}

run_tests
