#!/usr/bin/env bash
# Check tailscale status --json and fail if any tagged node has a finite KeyExpiry (SEC-04).

set -Eeuo pipefail

TAILSCALE_BIN="${TAILSCALE_BIN:-tailscale}"
JQ_BIN="${JQ_BIN:-jq}"

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: ${cmd}"
}

main() {
  require_cmd "$TAILSCALE_BIN"
  require_cmd "$JQ_BIN"

  local status_json
  status_json="$("$TAILSCALE_BIN" status --json)"

  local expiring_nodes
  expiring_nodes="$(
    printf '%s\n' "$status_json" | "$JQ_BIN" -r '
      ([.Self // empty] + ((.Peer // {}) | to_entries | map(.value)))
      | map(select(
          ((.Tags // []) | length > 0)
          and ((.KeyExpiry // null) != null)
          and ((.KeyExpiry | tostring | length) > 0)
          and (.KeyExpiry != "0001-01-01T00:00:00Z")
        ))
      | map("\(.HostName // .DNSName // "unknown") (tags: \((.Tags // []) | join(",")), KeyExpiry: \(.KeyExpiry))")
      | .[]
    '
  )"

  if [[ -n "$expiring_nodes" ]]; then
    printf 'SEC-04 violation: tagged Tailscale node(s) report finite KeyExpiry:\n%s\n' "$expiring_nodes" >&2
    exit 1
  fi

  printf 'SEC-04 check passed: all tagged Tailscale nodes have key expiry disabled.\n'
}

main "$@"
