#!/usr/bin/env bash
# Validate .sops.yaml schema and test ephemeral SOPS encrypt/decrypt round-trip.
#
# Dependencies: bash, sops, age-keygen, yq (v4+), diff, grep

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/../.." && pwd)"
readonly REPO_ROOT
readonly EXPECTED_PATH_REGEX='secrets/.*\.sops\.(yaml|json|env|ini)$'

tmp_dir=""

log_info() {
  printf '[INFO] %s\n' "$1"
}

log_error() {
  printf '[ERROR] %s\n' "$1" >&2
}

cleanup() {
  if [[ -n "$tmp_dir" && -d "$tmp_dir" ]]; then
    rm -rf -- "$tmp_dir"
  fi
}

on_error() {
  local line="$1"
  log_error "Command failed at line ${line}."
}

trap cleanup EXIT
trap 'on_error "$LINENO"' ERR

require_commands() {
  local cmd
  for cmd in sops age-keygen yq diff grep; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      log_error "Required command not found: ${cmd}"
      exit 1
    fi
  done
}

validate_repo_sops_config() {
  local config_path="${REPO_ROOT}/.sops.yaml"

  if [[ ! -f "$config_path" ]]; then
    log_error "Missing repository SOPS config: ${config_path}"
    exit 1
  fi

  log_info "Validating YAML syntax and schema in ${config_path}"

  if ! yq -e '.creation_rules | tag == "!!seq" and length > 0' "$config_path" >/dev/null; then
    log_error ".sops.yaml must define a non-empty creation_rules list"
    exit 1
  fi

  local rule_count
  rule_count="$(
    EXPECTED_REGEX="$EXPECTED_PATH_REGEX" yq '
      [.creation_rules[] | select(.path_regex == strenv(EXPECTED_REGEX))] | length
    ' "$config_path"
  )"

  if [[ "$rule_count" -lt 1 ]]; then
    log_error ".sops.yaml must include a rule with path_regex: ${EXPECTED_PATH_REGEX}"
    exit 1
  fi

  local recipient_count
  recipient_count="$(
    EXPECTED_REGEX="$EXPECTED_PATH_REGEX" yq '
      [
        .creation_rules[]
        | select(.path_regex == strenv(EXPECTED_REGEX))
        | .key_groups[0].age[]
      ] | length
    ' "$config_path"
  )"

  if [[ "$recipient_count" -ne 3 ]]; then
    log_error "Expected 3 age recipients (host, operator, break-glass); found ${recipient_count}"
    exit 1
  fi

  local recipient
  while IFS= read -r recipient; do
    if [[ ! "$recipient" =~ ^age1[a-z0-9]+$ ]]; then
      log_error "Invalid age recipient format in .sops.yaml: ${recipient}"
      exit 1
    fi
  done < <(
    EXPECTED_REGEX="$EXPECTED_PATH_REGEX" yq '
      .creation_rules[]
      | select(.path_regex == strenv(EXPECTED_REGEX))
      | .key_groups[0].age[]
    ' "$config_path"
  )

  log_info "Repository .sops.yaml schema validation passed"
}

test_ephemeral_round_trip() {
  tmp_dir="$(mktemp -d)"

  local key_file="${tmp_dir}/ephemeral-age.key"
  local pub_key
  local secret_dir="${tmp_dir}/secrets"
  local plain_rel="secrets/sample.sops.yaml"
  local enc_rel="secrets/sample.enc.sops.yaml"
  local dec_rel="secrets/sample.dec.sops.yaml"

  mkdir -p -- "$secret_dir"

  log_info "Generating ephemeral age keypair in temporary directory"
  age-keygen -o "$key_file" >/dev/null 2>&1
  pub_key="$(age-keygen -y "$key_file")"

  if [[ ! "$pub_key" =~ ^age1[a-z0-9]+$ ]]; then
    log_error "Generated public key has unexpected format"
    exit 1
  fi

  cat >"${tmp_dir}/.sops.yaml" <<EOF
creation_rules:
  - path_regex: ${EXPECTED_PATH_REGEX}
    key_groups:
      - age:
          - ${pub_key}
EOF

  local fixture_value_a="ephemeral-ci-value-alpha"
  local fixture_value_b="ephemeral-ci-value-beta"

  cat >"${tmp_dir}/${plain_rel}" <<EOF
fixture:
  setting_a: ${fixture_value_a}
  setting_b: ${fixture_value_b}
EOF

  log_info "Encrypting sample secret with SOPS"
  (
    cd -- "$tmp_dir"
    sops --config ".sops.yaml" --encrypt "$plain_rel" >"$enc_rel"
  )

  if ! yq -e '.sops' "${tmp_dir}/${enc_rel}" >/dev/null; then
    log_error "Encrypted output is missing sops metadata block"
    exit 1
  fi

  if grep -Fq -- "$fixture_value_a" "${tmp_dir}/${enc_rel}" || \
     grep -Fq -- "$fixture_value_b" "${tmp_dir}/${enc_rel}"; then
    log_error "Encrypted output contains plaintext secret values"
    exit 1
  fi

  if ! grep -Fq -- "ENC[AES256_GCM," "${tmp_dir}/${enc_rel}"; then
    log_error "Encrypted output does not contain expected SOPS ciphertext marker"
    exit 1
  fi

  log_info "Decrypting sample secret with SOPS_AGE_KEY_FILE"
  (
    cd -- "$tmp_dir"
    SOPS_AGE_KEY_FILE="$key_file" sops --decrypt "$enc_rel" >"$dec_rel"
  )

  if ! diff -u <(yq -o=json "${tmp_dir}/${plain_rel}") <(yq -o=json "${tmp_dir}/${dec_rel}") >/dev/null; then
    log_error "Decrypted output does not match original plaintext"
    diff -u <(yq -o=json "${tmp_dir}/${plain_rel}") <(yq -o=json "${tmp_dir}/${dec_rel}") || true
    exit 1
  fi

  log_info "Ephemeral SOPS encrypt/decrypt round-trip passed"
}

main() {
  require_commands
  validate_repo_sops_config
  test_ephemeral_round_trip
}

main "$@"
