#!/usr/bin/env bash
# Validate Tailscale ACL policy-as-code (HuJSON syntax and BR-01 least-privilege invariants).

set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage: check-tailscale-acl.sh [POLICY_FILE]

Validate Tailscale HuJSON syntax and BR-01 least-privilege invariants.
Defaults to config/tailscale/policy.hujson relative to the repository root.
EOF
}

resolve_default_policy() {
  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  cd "${script_dir}/../.." && printf '%s/config/tailscale/policy.hujson\n' "$(pwd)"
}

main() {
  if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
  fi

  local policy_file
  if [[ $# -ge 1 ]]; then
    policy_file="$1"
  else
    policy_file="$(resolve_default_policy)"
  fi

  if [[ ! -f "${policy_file}" ]]; then
    printf 'ERROR: Policy file not found: %s\n' "${policy_file}" >&2
    exit 2
  fi

  python3 - "${policy_file}" <<'PY'
import json
import sys
from pathlib import Path


def strip_hujson(text: str) -> str:
    """Strip // line comments, /* */ block comments, and trailing commas outside strings."""
    out: list[str] = []
    i = 0
    n = len(text)
    in_string = False
    escape = False

    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == '"':
                in_string = False
            i += 1
            continue

        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
        elif ch == "/" and i + 1 < n and text[i + 1] == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
        elif ch == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            closed = False
            while i + 1 < n:
                if text[i] == "*" and text[i + 1] == "/":
                    i += 2
                    closed = True
                    break
                if text[i] == "\n":
                    out.append("\n")
                i += 1
            if not closed:
                raise ValueError("Unterminated /* */ comment in HuJSON")
        else:
            out.append(ch)
            i += 1

    # Remove trailing commas before } or ] outside string literals.
    cleaned: list[str] = []
    text_no_comments = "".join(out)
    i = 0
    n = len(text_no_comments)
    in_string = False
    escape = False
    while i < n:
        ch = text_no_comments[i]
        if in_string:
            cleaned.append(ch)
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            cleaned.append(ch)
            i += 1
            continue
        if ch == ",":
            j = i + 1
            while j < n and text_no_comments[j] in " \t\r\n":
                j += 1
            if j < n and text_no_comments[j] in "}]":
                i += 1
                continue
        cleaned.append(ch)
        i += 1

    return "".join(cleaned)


def validate_policy(path: Path) -> list[str]:
    errors: list[str] = []
    raw = path.read_text(encoding="utf-8")
    try:
        stripped = strip_hujson(raw)
        data = json.loads(stripped)
    except (ValueError, json.JSONDecodeError) as exc:
        return [f"HuJSON parse error: {exc}"]

    if not isinstance(data, dict):
        return ["Policy root must be a JSON object"]

    if "acls" in data:
        errors.append("Legacy 'acls' key is forbidden; use modern 'grants' per ADR 0005")

    groups = data.get("groups")
    if not isinstance(groups, dict) or not isinstance(groups.get("group:family"), list) or not groups["group:family"]:
        errors.append("'groups.group:family' must be a non-empty list")

    required_tags = {
        "tag:nas",
        "tag:photos",
        "tag:media",
        "tag:media-share",
        "tag:admin-apps",
        "tag:travel-tv",
    }
    tag_owners = data.get("tagOwners")
    if not isinstance(tag_owners, dict):
        errors.append("'tagOwners' must be an object")
    else:
        missing_tags = sorted(required_tags - set(tag_owners.keys()))
        if missing_tags:
            errors.append(f"Missing required tagOwners entries: {', '.join(missing_tags)}")
        for tag, owners in tag_owners.items():
            if owners != ["autogroup:admin"]:
                errors.append(f"tagOwners['{tag}'] must be strictly ['autogroup:admin'], got {owners!r}")

    grants = data.get("grants")
    if not isinstance(grants, list) or not grants:
        errors.append("'grants' must be a non-empty list")
        grants = []

    sidecar_tags = {
        "tag:photos",
        "tag:media",
        "tag:media-share",
        "tag:music",
        "tag:admin-apps",
    }

    broad_sources = {"*", "autogroup:member", "autogroup:all"}
    for idx, grant in enumerate(grants):
        if not isinstance(grant, dict):
            errors.append(f"grants[{idx}] must be an object")
            continue
        src = grant.get("src", [])
        dst = grant.get("dst", [])
        ip = grant.get("ip", [])
        via = grant.get("via", [])

        if not (isinstance(src, list) and src and all(isinstance(x, str) for x in src)):
            errors.append(f"grants[{idx}].src must be a non-empty list of strings")
            continue
        if not (isinstance(dst, list) and dst and all(isinstance(x, str) for x in dst)):
            errors.append(f"grants[{idx}].dst must be a non-empty list of strings")
            continue
        if not (isinstance(ip, list) and ip and all(isinstance(x, str) for x in ip)):
            errors.append(f"grants[{idx}].ip must be a non-empty list of strings")
            continue

        if any(s in broad_sources for s in src):
            errors.append(f"grants[{idx}] uses forbidden broad src: {src!r}")
        if "*" in dst:
            errors.append(f"grants[{idx}] uses forbidden wildcard dst '*'")

        if "autogroup:internet" in dst:
            if not (isinstance(via, list) and via):
                errors.append(f"grants[{idx}] targeting autogroup:internet must constrain 'via'")
            if "group:family" in src or "autogroup:shared" in src:
                errors.append(f"grants[{idx}] must not grant autogroup:internet to group:family or autogroup:shared")

        if "group:family" in src:
            allowed_family_dst = {"tag:photos", "tag:media", "tag:music"}
            if not set(dst).issubset(allowed_family_dst):
                errors.append(f"grants[{idx}] for group:family must only target {sorted(allowed_family_dst)}, got {dst!r}")
            if ip != ["tcp:443"]:
                errors.append(f"grants[{idx}] for group:family must only allow ['tcp:443'], got {ip!r}")

        if "tag:travel-tv" in src:
            if dst == ["autogroup:internet"]:
                if via != ["tag:nas"]:
                    errors.append(f"grants[{idx}] for tag:travel-tv exit node must use via=['tag:nas'], got {via!r}")
            else:
                if dst != ["tag:media"]:
                    errors.append(f"grants[{idx}] for tag:travel-tv must only target ['tag:media'] or ['autogroup:internet'], got {dst!r}")
                if ip != ["tcp:443"]:
                    errors.append(f"grants[{idx}] for tag:travel-tv media access must only allow ['tcp:443'], got {ip!r}")

        if "autogroup:shared" in src:
            if dst != ["tag:media-share"]:
                errors.append(f"grants[{idx}] for autogroup:shared must only target ['tag:media-share'], got {dst!r}")
            if ip != ["tcp:443"]:
                errors.append(f"grants[{idx}] for autogroup:shared must only allow ['tcp:443'], got {ip!r}")

        if set(dst) & sidecar_tags and ip != ["tcp:443"]:
            errors.append(
                f"grants[{idx}] targeting sidecar tags {sorted(set(dst) & sidecar_tags)} must only allow ['tcp:443'], got {ip!r}"
            )

        if src != ["autogroup:admin"] and dst != ["autogroup:internet"]:
            for proto_port in ip:
                if proto_port in {"*", "*:*"} or ":22" in proto_port or proto_port == "22":
                    errors.append(f"grants[{idx}] grants forbidden wildcard/SSH ip {proto_port!r} to non-admin src {src!r}")

    ssh_rules = data.get("ssh")
    if not isinstance(ssh_rules, list) or not ssh_rules:
        errors.append("'ssh' must be a non-empty list")
    else:
        for idx, rule in enumerate(ssh_rules):
            if not isinstance(rule, dict):
                errors.append(f"ssh[{idx}] must be an object")
                continue
            if rule.get("action") != "check":
                errors.append(f"ssh[{idx}].action must be 'check'")
            if rule.get("src") != ["autogroup:admin"]:
                errors.append(f"ssh[{idx}].src must be strictly ['autogroup:admin']")
            if rule.get("dst") != ["tag:nas"]:
                errors.append(f"ssh[{idx}].dst must be strictly ['tag:nas']")
            users = rule.get("users", [])
            if not isinstance(users, list) or not users or "root" in users or "*" in users:
                errors.append(f"ssh[{idx}].users must be non-empty and exclude 'root' and '*'")

    tests = data.get("tests")
    if not isinstance(tests, list) or not tests:
        errors.append("'tests' must be a non-empty list")
    else:
        family_members = set(groups.get("group:family", [])) if isinstance(groups, dict) else set()
        has_admin_sidecar_deny = any(
            isinstance(t, dict)
            and t.get("src") != "tag:travel-tv"
            and t.get("src") not in family_members
            and {f"{tag}:8080" for tag in sidecar_tags}.issubset(set(t.get("deny", [])))
            for t in tests
        )
        if not has_admin_sidecar_deny:
            errors.append("'tests' must assert admin is denied port 8080 on all sidecar tags")

        has_family_deny = any(
            isinstance(t, dict)
            and t.get("src") in family_members
            and {"tag:nas:22", "tag:admin-apps:443"}.issubset(set(t.get("deny", [])))
            for t in tests
        )
        if not has_family_deny:
            errors.append("'tests' must assert group:family member is denied tag:nas:22 and tag:admin-apps:443")

        has_tv_deny = any(
            isinstance(t, dict)
            and t.get("src") == "tag:travel-tv"
            and {"tag:nas:22", "tag:photos:443", "tag:admin-apps:443"}.issubset(set(t.get("deny", [])))
            for t in tests
        )
        if not has_tv_deny:
            errors.append("'tests' must assert tag:travel-tv is denied tag:nas:22, tag:photos:443, and tag:admin-apps:443")

    ssh_tests = data.get("sshTests")
    if not isinstance(ssh_tests, list) or not ssh_tests:
        errors.append("'sshTests' must be a non-empty list")
    else:
        family_members = set(groups.get("group:family", [])) if isinstance(groups, dict) else set()
        has_family_ssh_deny = any(
            isinstance(t, dict)
            and t.get("src") in family_members
            and {"autogroup:nonroot", "root"}.issubset(set(t.get("deny", [])))
            for t in ssh_tests
        )
        if not has_family_ssh_deny:
            errors.append("'sshTests' must assert group:family member is denied SSH")

    return errors


policy_path = Path(sys.argv[1])
failures = validate_policy(policy_path)
if failures:
    for err in failures:
        print(f"VIOLATION [BR-01/ACL] {policy_path}: {err}", file=sys.stderr)
    sys.exit(1)

print(f"Tailscale ACL policy checks passed ({policy_path}).")
PY
}

main "$@"
