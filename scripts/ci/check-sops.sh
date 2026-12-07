#!/usr/bin/env bash
# Check tracked repository files for leaked age secret keys and valid SOPS metadata.

set -Eeuo pipefail

repo_root=""

check_dependencies() {
  local cmd
  for cmd in git grep; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      printf 'ERROR: Required command not found: %s\n' "$cmd" >&2
      return 1
    fi
  done
}

check_age_secret_keys() {
  local matches=""
  local rc=0

  # Match AGE-SECRET-KEY-1 followed by key characters so documentation placeholders
  # such as AGE-SECRET-KEY-1... do not trigger a false positive.
  matches="$(git -C "$repo_root" grep -nE 'AGE-SECRET-KEY-1[A-Z0-9]+' -- ':(exclude)scripts/ci/check-sops.sh')" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    printf 'ERROR: Found potential age secret key(s) in tracked files:\n%s\n' "$matches" >&2
    return 1
  elif [[ "$rc" -gt 1 ]]; then
    printf 'ERROR: git grep failed with exit code %d\n' "$rc" >&2
    return "$rc"
  fi

  printf 'OK: No age secret keys found in tracked files.\n'
}

validate_sops_file() {
  local file="$1"
  local full_path="${repo_root}/${file}"

  if [[ ! -f "$full_path" || ! -r "$full_path" ]]; then
    printf 'ERROR: Tracked SOPS file is missing or unreadable: %s\n' "$file" >&2
    return 1
  fi

  if ! grep -qE '(^sops:|"sops":|^sops_mac=)' "$full_path"; then
    printf 'ERROR: Missing SOPS metadata key in %s\n' "$file" >&2
    return 1
  fi

  if ! grep -qE '(age:|"age":|^sops_age)' "$full_path"; then
    printf 'ERROR: Missing age recipient metadata in %s\n' "$file" >&2
    return 1
  fi

  if ! grep -qE '(mac:|"mac":|^sops_mac=)' "$full_path"; then
    printf 'ERROR: Missing SOPS MAC metadata in %s\n' "$file" >&2
    return 1
  fi

  if ! grep -qE '(lastmodified:|"lastmodified":|^sops_lastmodified=)' "$full_path"; then
    printf 'ERROR: Missing SOPS lastmodified metadata in %s\n' "$file" >&2
    return 1
  fi

  if command -v sops >/dev/null 2>&1; then
    if ! sops filestatus "$full_path" >/dev/null 2>&1; then
      printf 'ERROR: sops filestatus validation failed for %s\n' "$file" >&2
      return 1
    fi
  fi
}

check_sops_files() {
  local -a sops_files=()
  local file
  local failed=0

  while IFS= read -r -d '' file; do
    if [[ "$(basename "$file")" == ".sops.yaml" || "$(basename "$file")" == ".sops.yml" ]]; then
      continue
    fi
    sops_files+=("$file")
  done < <(git -C "$repo_root" ls-files -z -- '*.sops.*')

  if [[ "${#sops_files[@]}" -eq 0 ]]; then
    printf 'OK: No tracked *.sops.* files found.\n'
    return 0
  fi

  for file in "${sops_files[@]}"; do
    if ! validate_sops_file "$file"; then
      failed=1
    fi
  done

  if [[ "$failed" -ne 0 ]]; then
    return 1
  fi

  printf 'OK: Validated %d tracked *.sops.* file(s).\n' "${#sops_files[@]}"
}

main() {
  check_dependencies
  repo_root="$(git rev-parse --show-toplevel)"
  check_age_secret_keys
  check_sops_files
}

main "$@"
