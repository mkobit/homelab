#!/usr/bin/env bash
# Enforce BR-01 (zero public ingress), BR-02 (torrent VPN isolation), and
# container image digest pinning invariants across IaC, Nix, Compose, and Quadlet files.

set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage: check-policy-invariants.sh [TARGET_DIR]

Check IaC, Nix, Compose, Quadlet, and Containerfile definitions under TARGET_DIR
for BR-01, BR-02, and container image digest pinning violations.

Defaults to the repository root when TARGET_DIR is omitted.
EOF
}

log_error() {
  printf 'ERROR: %s\n' "$*" >&2
}

log_info() {
  printf '%s\n' "$*"
}

resolve_default_root() {
  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  cd "${script_dir}/../.." && pwd
}

discover_target_files() {
  local root_dir="$1"
  find "${root_dir}" \
    \( \
      -path "${root_dir}/.git" -o \
      -path "${root_dir}/.worktrees" -o \
      -path "${root_dir}/.beads" -o \
      -path "${root_dir}/.github" -o \
      -path "${root_dir}/docs" -o \
      -path "${root_dir}/node_modules" -o \
      -path "${root_dir}/tests/fixtures" -o \
      -path "${root_dir}/test-fixtures" -o \
      -path "${root_dir}/fixtures" -o \
      -path "*/tests/fixtures" -o \
      -path "*/test-fixtures" -o \
      -path "*/fixtures" \
    \) -prune -o \
    -type f \( \
      -name '*.nix' -o \
      -name '*.yml' -o \
      -name '*.yaml' -o \
      -name '*.container' -o \
      -name '*.pod' -o \
      -name '*.network' -o \
      -name '*.volume' -o \
      -name '*.kube' -o \
      -name '*.tf' -o \
      -name '*.hcl' -o \
      -name 'Dockerfile' -o \
      -name 'Dockerfile.*' -o \
      -name '*.Dockerfile' -o \
      -name 'Containerfile' -o \
      -name 'Containerfile.*' -o \
      -name '*.Containerfile' \
    \) -print | sort
}

# Check BR-01: zero public ingress (no 0.0.0.0 or unbound port mappings).
check_br01_file() {
  local file="$1"
  awk -v filepath="${file}" '
    function is_allowed_host_prefix(val) {
      # Allow loopback and Tailscale CGNAT (100.64.0.0/10) bindings.
      if (val ~ /^127\.0\.0\.1:/) return 1
      if (val ~ /^localhost:/) return 1
      if (val ~ /^\[::1\]:/) return 1
      if (val ~ /^100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.[0-9]+\.[0-9]+:/) return 1
      return 0
    }
    function trim_quotes(s) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
      gsub(/^["'\'']|["'\'']$/, "", s)
      return s
    }
    function report(lineno, msg) {
      printf "VIOLATION [BR-01] %s:%d: %s\n", filepath, lineno, msg
      violations++
    }
    BEGIN {
      violations = 0
      in_yaml_ports = 0
      yaml_ports_indent = -1
      in_nix_ports = 0
    }
    {
      line = $0
      # Strip full-line comments.
      if (line ~ /^[[:space:]]*(#|\/\/)/) next

      # 1. Explicit 0.0.0.0 port binding or hostIP/listen/bind assignment.
      if (line ~ /0\.0\.0\.0:[0-9]+/) {
        report(NR, "Explicit 0.0.0.0 port binding is forbidden")
      } else if (line ~ /(hostIP|host_ip|listen_address|bind_address|listen|bind)[[:space:]]*[:=][[:space:]]*["'\'']?0\.0\.0\.0(["'\'']|[[:space:]]|;|,|$)/) {
        report(NR, "Explicit 0.0.0.0 host/listen address is forbidden")
      }

      # 2. Quadlet PublishPort= checks.
      if (filepath ~ /\.(container|pod|kube)$/ && line ~ /^[[:space:]]*PublishPort[[:space:]]*=/) {
        val = line
        sub(/^[[:space:]]*PublishPort[[:space:]]*=[[:space:]]*/, "", val)
        val = trim_quotes(val)
        if (val != "" && !is_allowed_host_prefix(val)) {
          report(NR, "Quadlet PublishPort must bind to 127.0.0.1 or a Tailscale IP (" val ")")
        }
      }

      # 3. YAML ports: blocks (inline and multi-line).
      if (filepath ~ /\.(yml|yaml)$/) {
        match(line, /^[[:space:]]*/)
        indent = RLENGTH

        if (in_yaml_ports) {
          if (line ~ /^[[:space:]]*$/ ) {
            # Blank line does not necessarily end block, skip.
          } else if (indent <= yaml_ports_indent && line !~ /^[[:space:]]*-/) {
            in_yaml_ports = 0
          } else if (line ~ /^[[:space:]]*-[[:space:]]*/) {
            item = line
            sub(/^[[:space:]]*-[[:space:]]*/, "", item)
            sub(/[[:space:]]+#.*$/, "", item)
            item = trim_quotes(item)
            # Handle short-syntax port strings (skip long-syntax "target: 8080" lines).
            if (item !~ /^(target|published|protocol|mode|app_protocol)[[:space:]]*:/) {
              if (item ~ /^[0-9]+(:[0-9]+)?(\/(tcp|udp))?$/ || (item ~ /:/ && !is_allowed_host_prefix(item))) {
                report(NR, "Port binding must specify 127.0.0.1 or a Tailscale IP (" item ")")
              }
            }
          } else if (line ~ /^[[:space:]]*host_ip[[:space:]]*:/) {
            hip = line
            sub(/^[[:space:]]*host_ip[[:space:]]*:[[:space:]]*/, "", hip)
            sub(/[[:space:]]+#.*$/, "", hip)
            hip = trim_quotes(hip)
            if (hip != "127.0.0.1" && hip != "::1" && hip !~ /^100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.[0-9]+\.[0-9]+$/) {
              report(NR, "Compose ports host_ip must be 127.0.0.1 or a Tailscale IP (" hip ")")
            }
          }
        }

        if (line ~ /^[[:space:]]*ports[[:space:]]*:[[:space:]]*$/) {
          in_yaml_ports = 1
          yaml_ports_indent = indent
        } else if (line ~ /^[[:space:]]*ports[[:space:]]*:[[:space:]]*\[.*\]/) {
          bracket = line
          sub(/^.*\[/, "", bracket)
          sub(/\].*$/, "", bracket)
          n = split(bracket, items, ",")
          for (i = 1; i <= n; i++) {
            item = trim_quotes(items[i])
            if (item != "" && !is_allowed_host_prefix(item)) {
              report(NR, "Port binding must specify 127.0.0.1 or a Tailscale IP (" item ")")
            }
          }
        }
      }

      # 4. Nix ports = [ ... ]; blocks.
      if (filepath ~ /\.nix$/) {
        if (in_nix_ports) {
          if (line ~ /\]/) {
            in_nix_ports = 0
          }
          tmp = line
          while (match(tmp, /"[^"]+"/)) {
            item = substr(tmp, RSTART + 1, RLENGTH - 2)
            if (item ~ /:/ && !is_allowed_host_prefix(item)) {
              report(NR, "Nix port binding must specify 127.0.0.1 or a Tailscale IP (" item ")")
            }
            tmp = substr(tmp, RSTART + RLENGTH)
          }
        } else if (line ~ /^[[:space:]]*ports[[:space:]]*=/) {
          if (line ~ /\[/ && line ~ /\]/) {
            tmp = line
            while (match(tmp, /"[^"]+"/)) {
              item = substr(tmp, RSTART + 1, RLENGTH - 2)
              if (item ~ /:/ && !is_allowed_host_prefix(item)) {
                report(NR, "Nix port binding must specify 127.0.0.1 or a Tailscale IP (" item ")")
              }
              tmp = substr(tmp, RSTART + RLENGTH)
            }
          } else if (line ~ /\[/) {
            in_nix_ports = 1
          }
        }
      }
    }
    END {
      exit (violations > 0 ? 1 : 0)
    }
  ' "${file}"
}

# Check BR-02: strict torrent VPN isolation.
check_br02_file() {
  local file="$1"
  awk -v filepath="${file}" '
    function is_torrent_name(s) {
      return (tolower(s) ~ /(^|[^a-z0-9])(qbittorrent|transmission|deluge|rtorrent|flood)([^a-z0-9]|$)/)
    }
    function has_vpn_ref(s) {
      return (tolower(s) ~ /(gluetun|networknamespacepath=|netns|service:vpn|container:vpn|vpn_netns|network=.*vpn)/)
    }
    function report(lineno, msg) {
      printf "VIOLATION [BR-02] %s:%d: %s\n", filepath, lineno, msg
      violations++
    }
    function flush_yaml_service() {
      if (svc_name != "" && svc_is_torrent) {
        if (!svc_has_vpn) {
          report(svc_line, "Torrent service \"" svc_name "\" must reference VPN isolation (gluetun, NetworkNamespacePath=, or vpn netns)")
        }
        if (svc_has_ports) {
          report(svc_ports_line, "Torrent service \"" svc_name "\" must not expose ports outside the VPN tunnel")
        }
        if (svc_has_networks) {
          report(svc_networks_line, "Torrent service \"" svc_name "\" must not attach to non-VPN networks")
        }
      }
    }
    BEGIN {
      violations = 0
      in_services = 0
      services_indent = -1
      svc_indent = -1
      svc_name = ""
      svc_line = 0
      svc_is_torrent = 0
      svc_has_vpn = 0
      svc_has_ports = 0
      svc_ports_line = 0
      svc_has_networks = 0
      svc_networks_line = 0

      quadlet_is_torrent = 0
      quadlet_has_vpn = 0
      quadlet_has_publish = 0
      quadlet_publish_line = 0

      nix_is_torrent = 0
      nix_has_vpn = 0
      nix_has_ports = 0
      nix_ports_line = 0
      nix_has_firewall = 0
      nix_firewall_line = 0
      nix_brace_depth = 0
      nix_torrent_depth = -1
    }
    {
      line = $0
      if (line ~ /^[[:space:]]*(#|\/\/)/) next

      # 1. Compose YAML files.
      if (filepath ~ /\.(yml|yaml)$/) {
        if (line ~ /^[[:space:]]*$/) next
        match(line, /^[[:space:]]*/)
        indent = RLENGTH

        if (line ~ /^[[:space:]]*services[[:space:]]*:/) {
          in_services = 1
          services_indent = indent
          svc_indent = -1
          next
        }

        if (in_services) {
          if (indent <= services_indent) {
            flush_yaml_service()
            in_services = 0
            svc_name = ""
            next
          }
          if (svc_indent == -1 || indent == svc_indent) {
            if (line ~ /^[[:space:]]*[a-zA-Z0-9._-]+[[:space:]]*:/) {
              flush_yaml_service()
              svc_indent = indent
              svc_name = line
              sub(/^[[:space:]]*/, "", svc_name)
              sub(/[[:space:]]*:.*$/, "", svc_name)
              svc_line = NR
              svc_is_torrent = is_torrent_name(svc_name)
              svc_has_vpn = 0
              svc_has_ports = 0
              svc_ports_line = 0
              svc_has_networks = 0
              svc_networks_line = 0
              next
            }
          }
          if (svc_name != "") {
            if (line ~ /^[[:space:]]*(image|container_name)[[:space:]]*:/ && is_torrent_name(line)) {
              svc_is_torrent = 1
            }
            if (line ~ /^[[:space:]]*network_mode[[:space:]]*:/ && has_vpn_ref(line)) {
              svc_has_vpn = 1
            }
            if (line ~ /^[[:space:]]*ports[[:space:]]*:/) {
              svc_has_ports = 1
              svc_ports_line = NR
            }
            if (line ~ /^[[:space:]]*networks[[:space:]]*:/) {
              svc_has_networks = 1
              svc_networks_line = NR
            }
          }
        }
      }

      # 2. Quadlet files.
      if (filepath ~ /\.(container|pod|kube|service)$/) {
        if (is_torrent_name(filepath)) {
          quadlet_is_torrent = 1
        }
        if (line ~ /^[[:space:]]*(Image|ContainerName|ExecStart)[[:space:]]*=/ && is_torrent_name(line)) {
          quadlet_is_torrent = 1
        }
        if (line ~ /^[[:space:]]*(Network|NetworkNamespacePath)[[:space:]]*=/ && has_vpn_ref(line)) {
          quadlet_has_vpn = 1
        }
        if (line ~ /^[[:space:]]*PublishPort[[:space:]]*=/) {
          quadlet_has_publish = 1
          quadlet_publish_line = NR
        }
      }

      # 3. Nix files (track torrent attribute blocks by brace depth).
      if (filepath ~ /\.nix$/) {
        open_braces = gsub(/\{/, "{", line)
        close_braces = gsub(/\}/, "}", line)

        if (is_torrent_name(line)) {
          nix_is_torrent = 1
          if (nix_line == 0) nix_line = NR
          if (open_braces > close_braces && nix_torrent_depth == -1) {
            nix_torrent_depth = nix_brace_depth + 1
          }
          if (line ~ /openFirewall[[:space:]]*=[[:space:]]*true/) {
            nix_has_firewall = 1
            nix_firewall_line = NR
          }
          if (line ~ /(^|[[:space:].])ports[[:space:]]*=/) {
            nix_has_ports = 1
            nix_ports_line = NR
          }
        }

        nix_brace_depth += open_braces - close_braces

        if (nix_torrent_depth != -1) {
          if (has_vpn_ref(line)) {
            nix_has_vpn = 1
          }
          if (line ~ /^[[:space:]]*ports[[:space:]]*=/) {
            nix_has_ports = 1
            nix_ports_line = NR
          }
          if (line ~ /^[[:space:]]*openFirewall[[:space:]]*=[[:space:]]*true/) {
            nix_has_firewall = 1
            nix_firewall_line = NR
          }
          if (nix_brace_depth < nix_torrent_depth) {
            nix_torrent_depth = -1
          }
        } else if (has_vpn_ref(line)) {
          nix_has_vpn = 1
        }
      }
    }
    END {
      if (filepath ~ /\.(yml|yaml)$/) {
        flush_yaml_service()
      }
      if (filepath ~ /\.(container|pod|kube|service)$/ && quadlet_is_torrent) {
        if (!quadlet_has_vpn) {
          report(1, "Torrent unit must reference VPN isolation (Network=container:gluetun, NetworkNamespacePath=, or vpn netns)")
        }
        if (quadlet_has_publish) {
          report(quadlet_publish_line, "Torrent unit must not publish ports outside the VPN tunnel")
        }
      }
      if (filepath ~ /\.nix$/ && nix_is_torrent) {
        if (!nix_has_vpn) {
          report(nix_line, "Torrent Nix configuration must reference VPN isolation (gluetun, NetworkNamespacePath=, or vpn netns)")
        }
        if (nix_has_ports) {
          report(nix_ports_line, "Torrent Nix configuration must not expose ports outside the VPN tunnel")
        }
        if (nix_has_firewall) {
          report(nix_firewall_line, "Torrent Nix configuration must not open firewall ports outside the VPN tunnel")
        }
      }
      exit (violations > 0 ? 1 : 0)
    }
  ' "${file}"
}

# Check container image pinning: require <registry>/<repo>:<tag>@sha256:<digest> and reject :latest.
check_tag_pinning_file() {
  local file="$1"
  awk -v filepath="${file}" '
    function trim_ref(s) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
      gsub(/^["'\'']|["'\'']$/, "", s)
      sub(/;$/, "", s)
      gsub(/^["'\'']|["'\'']$/, "", s)
      return s
    }
    function report(lineno, msg) {
      printf "VIOLATION [TAG-PIN] %s:%d: %s\n", filepath, lineno, msg
      violations++
    }
    function check_image_ref(lineno, ref) {
      ref = trim_ref(ref)
      if (ref == "" || ref ~ /\$\{/) return

      # Mandatory grammar (ADR 0013): <registry>/<repo>:<tag>@sha256:<64 lowercase hex>.
      if (ref ~ /^[a-z0-9.-]+\/[a-z0-9._\/-]+:[^:@]+@sha256:[0-9a-f]{64}$/) {
        tag = ref
        sub(/@sha256:.*$/, "", tag)
        sub(/^.*:/, "", tag)
        if (tolower(tag) == "latest") {
          report(lineno, "Container image \"" ref "\" must not use floating :latest tag")
        }
        return
      }

      if (ref ~ /:[Ll][Aa][Tt][Ee][Ss][Tt]($|@)/) {
        report(lineno, "Container image \"" ref "\" must not use floating :latest tag")
      } else if (ref !~ /@sha256:[0-9a-f]{64}$/) {
        report(lineno, "Container image \"" ref "\" must be pinned as <registry>/<repo>:<tag>@sha256:<64-hex> digest")
      } else {
        report(lineno, "Container image \"" ref "\" must match <registry>/<repo>:<tag>@sha256:<64-hex> (explicit registry and tag required)")
      }
    }
    BEGIN {
      violations = 0
    }
    {
      line = $0
      if (line ~ /^[[:space:]]*(#|\/\/)/) next

      # Compose YAML: image: <ref>
      if (filepath ~ /\.(yml|yaml)$/ && line ~ /^[[:space:]]*image[[:space:]]*:/) {
        val = line
        sub(/^[[:space:]]*image[[:space:]]*:[[:space:]]*/, "", val)
        sub(/[[:space:]]+#.*$/, "", val)
        check_image_ref(NR, val)
      }

      # Quadlet: Image=<ref>
      if (filepath ~ /\.(container|pod|kube)$/ && line ~ /^[[:space:]]*Image[[:space:]]*=/) {
        val = line
        sub(/^[[:space:]]*Image[[:space:]]*=[[:space:]]*/, "", val)
        check_image_ref(NR, val)
      }

      # Nix: image = "<ref>"; or attr.path.image = "<ref>";
      # Only literal strings are checked; option declarations are validated by modules/oci-policy.nix.
      if (filepath ~ /\.nix$/ && line ~ /(^|[[:space:].])image[[:space:]]*=[[:space:]]*"/) {
        val = line
        sub(/^.*image[[:space:]]*=[[:space:]]*/, "", val)
        sub(/[[:space:]]+#.*$/, "", val)
        check_image_ref(NR, val)
      }

      # Dockerfile / Containerfile: FROM <ref> [AS <stage>]
      if (filepath ~ /(Dockerfile|Containerfile)/ && line ~ /^[[:space:]]*FROM[[:space:]]+/) {
        val = line
        sub(/^[[:space:]]*FROM[[:space:]]+(--platform=[^[:space:]]+[[:space:]]+)?/, "", val)
        sub(/[[:space:]]+[Aa][Ss][[:space:]].*$/, "", val)
        sub(/[[:space:]]+#.*$/, "", val)
        if (tolower(val) != "scratch") {
          check_image_ref(NR, val)
        }
      }
    }
    END {
      exit (violations > 0 ? 1 : 0)
    }
  ' "${file}"
}

# Validate config/images.json (flat "name": "<ref>" catalog) against the digest grammar.
check_images_catalog() {
  local catalog="$1/config/images.json"
  [[ -f "${catalog}" ]] || return 0
  local grammar='^[a-z0-9.-]+/[a-z0-9._/-]+:[^:@]+@sha256:[0-9a-f]{64}$'
  local entry='^[[:space:]]*"([A-Za-z0-9_-]+)"[[:space:]]*:[[:space:]]*"([^"]*)",?[[:space:]]*$'
  local line lineno=0 rc=0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    lineno=$((lineno + 1))
    [[ "${line}" =~ ^[[:space:]]*[\{\}]?[[:space:]]*$ ]] && continue
    if [[ ! "${line}" =~ ${entry} ]]; then
      printf 'VIOLATION [TAG-PIN] %s:%d: unparseable catalog line (expected flat "name": "ref" entries)\n' "${catalog}" "${lineno}"
      rc=1
      continue
    fi
    local ref="${BASH_REMATCH[2]}"
    if [[ ! "${ref}" =~ ${grammar} || "${ref}" == *:latest@* ]]; then
      printf 'VIOLATION [TAG-PIN] %s:%d: catalog image "%s" must match <registry>/<repo>:<tag>@sha256:<64-hex> and not use :latest\n' "${catalog}" "${lineno}" "${ref}"
      rc=1
    fi
  done < "${catalog}"
  return "${rc}"
}

main() {
  if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
  fi

  local target_dir
  if [[ $# -ge 1 ]]; then
    target_dir="$1"
  else
    target_dir="$(resolve_default_root)"
  fi

  if [[ ! -d "${target_dir}" ]]; then
    log_error "Target directory does not exist: ${target_dir}"
    exit 2
  fi

  local files=()
  local file
  while IFS= read -r file; do
    files+=("${file}")
  done < <(discover_target_files "${target_dir}")

  local failed=0
  check_images_catalog "${target_dir}" || failed=1

  if [[ ${#files[@]} -eq 0 && ${failed} -eq 0 ]]; then
    log_info "No IaC, Nix, Compose, or Quadlet files found under ${target_dir}; policy checks passed."
    exit 0
  fi

  for file in "${files[@]}"; do
    check_br01_file "${file}" || failed=1
    check_br02_file "${file}" || failed=1
    check_tag_pinning_file "${file}" || failed=1
  done

  if [[ ${failed} -ne 0 ]]; then
    log_error "Policy invariant checks failed."
    exit 1
  fi

  log_info "Policy invariant checks passed (${#files[@]} files scanned)."
}

main "$@"
