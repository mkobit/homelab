#!/usr/bin/env bash
# Set up one app from its pinned image, and prove that it is never open without a sign-in.
# The limits are the same as in lib/linuxserver.nix. The values are synthetic. The container publishes one port on 127.0.0.1 only.

set -Eeuo pipefail

app="${1:?Usage: test-images.sh APP}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$root/scripts/app-credentials/app_credentials.py"
image="$(jq -er --arg app "$app" '.[$app]' "$root/config/images.json")"
container="app-credentials-test-$app-$$"
work="$(mktemp -d)"
config="$work/config"
username=testadmin
mkdir -p "$config" "$work/one" "$work/two"

cleanup() {
  docker rm -f "$container" >/dev/null 2>&1 || true
  # The files can belong to another user.
  docker run --rm --network none -v "$work:/work" --entrypoint sh "$image" -c 'rm -rf /work/config' || true
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  printf 'FAILED %s: %s\n' "$app" "$*" >&2
  docker logs --tail 40 "$container" >&2 || true
  exit 1
}

for set in one two; do
  python3 "$script" generate > "$work/$set.yaml"
  for name in password api_key; do
    awk -v app="  $app:" -v name="$name:" -F'"' '
      /^  [a-z]+:$/ { found = ($0 == app) }
      found && index($1, name) { printf "%s", $2 }' "$work/$set.yaml" > "$work/$set/${name/_/-}"
  done
  [[ -s "$work/$set/password" ]] || fail "no generated password"
done

user="$(id -u):$(id -g)"
options=(
  --user "$user"
  --cap-drop=ALL
  --security-opt=no-new-privileges
  --read-only
  --tmpfs "/run:exec,mode=0755,uid=${user%:*},gid=${user#*:}"
  --tmpfs /tmp
  --memory=1g
)
file=""
publish=""
case "$app" in
  radarr) port=7878 api=/api/v3/config/host ;;
  sonarr) port=8989 api=/api/v3/config/host ;;
  lidarr) port=8686 api=/api/v1/config/host ;;
  prowlarr) port=9696 api=/api/v1/config/host ;;
  bazarr) port=6767 api=/api/system/status file=config/config.yaml ;;
  qbittorrent)
    # The app refuses a request for a different port, so publish the port that it listens on.
    port=18080 publish=18080 api=/api/v2/app/version file=qBittorrent/qBittorrent.conf
    options+=(-e "WEBUI_PORT=$port")
    ;;
  jellyfin) port=8096 api=/Users options=(--user "$user" -e JELLYFIN_CACHE_DIR=/config/cache) ;;
  navidrome) port=4533 api=/api/user options=(--user "$user" -e ND_DATAFOLDER=/config) ;;
  *) fail "unknown app" ;;
esac
case "$app" in
  radarr | sonarr | lidarr | prowlarr)
    options+=(
      -e "${app^^}__AUTH__METHOD=Forms"
      -e "${app^^}__AUTH__REQUIRED=Enabled"
      -e "FILE__${app^^}__AUTH__APIKEY=/run/api-key"
    )
    ;;
esac

start() {
  local mounts=(-v "$config:/config")
  if [[ "${options[*]}" == *FILE__* ]]; then
    mounts+=(-v "$work/$1/api-key:/run/api-key:ro")
  fi
  if [[ -n "$file" ]]; then
    CREDENTIALS_DIRECTORY="$work/$1" python3 "$script" prepare "$app" --directory "$config" --file "$file" --username "$username"
  fi
  docker run -d --name "$container" -p "127.0.0.1:$publish:$port" "${options[@]}" "${mounts[@]}" "$image" >/dev/null
  url="http://$(docker port "$container" "$port/tcp" | head -n1)"
}

# Jellyfin gives status 503 for some seconds after its start.
status() {
  local code
  for _ in $(seq 30); do
    code="$(curl -s -o /dev/null --max-time 10 -w '%{http_code}' "$@" || true)"
    [[ "$code" == 503 ]] || break
    sleep 1
  done
  printf '%s' "$code"
}

wait_ready() {
  local path=/ code
  [[ "$app" == jellyfin ]] && path=/Startup/Configuration
  for _ in $(seq 120); do
    code="$(status "$url$path")"
    [[ "$code" =~ ^(200|302|401)$ ]] && return
    sleep 1
  done
  fail "did not start"
}

run_setup() {
  if [[ -z "$file" ]]; then
    CREDENTIALS_DIRECTORY="$work/$1" python3 "$script" setup "$app" --url "$url" --username "$username"
  fi
}

# Usage: sign_in SET. Prints yes or no.
sign_in() {
  local password reply
  password="$(<"$work/$1/password")"
  case "$app" in
    bazarr)
      reply="$(status --data-urlencode "username=$username" --data-urlencode "password=$password" "$url/api/system/account?action=login")"
      [[ "$reply" == 204 ]] && echo yes || echo no
      ;;
    qbittorrent)
      reply="$(curl -s --max-time 10 -c "$work/jar" -o /dev/null -w '%{http_code}' --data-urlencode "username=$username" --data-urlencode "password=$password" "$url/api/v2/auth/login")"
      reply="$(status -b "$work/jar" "$url$api")"
      rm -f "$work/jar"
      [[ "$reply" == 200 ]] && echo yes || echo no
      ;;
    jellyfin)
      reply="$(status -H 'Authorization: MediaBrowser Client="t", Device="t", DeviceId="t", Version="1"' --json "{\"Username\":\"$username\",\"Pw\":\"$password\"}" "$url/Users/AuthenticateByName")"
      [[ "$reply" == 200 ]] && echo yes || echo no
      ;;
    navidrome)
      reply="$(status --json "{\"username\":\"$username\",\"password\":\"$password\"}" "$url/auth/login")"
      [[ "$reply" == 200 ]] && echo yes || echo no
      ;;
    *)
      reply="$(curl -s -o /dev/null --max-time 10 -w '%{http_code} %{redirect_url}' --data-urlencode "username=$username" --data-urlencode "password=$password" "$url/login")"
      [[ "$reply" == 302* && "$reply" != *loginFailed* ]] && echo yes || echo no
      ;;
  esac
}

expect() {
  local wanted="$1" text="$2" actual
  shift 2
  actual="$("$@")"
  [[ "$actual" == "$wanted" ]] || fail "$text: expected $wanted, got $actual"
  printf 'ok   %s: %s\n' "$app" "$text"
}

key_status() {
  local header=X-Api-Key value
  value="$(<"$work/$1/api-key")"
  [[ "$app" == qbittorrent ]] && header=Authorization value="Bearer $value"
  printf 'header = "%s: %s"\n' "$header" "$value" | curl -s -o /dev/null --max-time 10 -w '%{http_code}' --config - "$url$api"
}

denied=401
[[ "$app" == qbittorrent ]] && denied=403

if [[ -z "$file" ]]; then
  # No app listens on this port.
  if timeout 60 env CREDENTIALS_DIRECTORY="$work/one" python3 "$script" setup "$app" \
    --url http://127.0.0.1:1 --username "$username" --timeout 3 2>/dev/null; then
    fail "the setup is successful without an app"
  fi
  printf 'ok   %s: the setup fails when its time is over\n' "$app"
fi

start one
wait_ready
# Jellyfin and Navidrome are open until the setup is complete. Their gates are in the NixOS module.
if [[ "$app" != jellyfin && "$app" != navidrome ]]; then
  expect "$denied" "the API is closed before the setup" status "$url$api"
fi
run_setup one
expect "$denied" "the API is closed after the setup" status "$url$api"
expect yes "the administrator can sign in" sign_in one
expect no "a wrong password is refused" sign_in two
if [[ -s "$work/one/api-key" ]]; then
  expect 200 "the API key works" key_status one
fi
case "$app" in
  jellyfin) expect 401 "the first-run wizard is closed" status "$url/Startup/User" ;;
  navidrome) expect 403 "a second first administrator is refused" status --json '{"username":"x","password":"y"}' "$url/auth/createAdmin" ;;
esac

docker logs "$container" > "$work/log" 2>&1
docker inspect "$container" >> "$work/log"
docker rm -f "$container" >/dev/null

# Change the secrets, as sops does before it restarts the app.
start two
wait_ready
run_setup two
docker logs "$container" >> "$work/log" 2>&1
docker inspect "$container" >> "$work/log"
case "$app" in
  jellyfin | navidrome)
    expect yes "the app keeps its password when the secret changes" sign_in one
    ;;
  *)
    expect yes "a changed password works" sign_in two
    expect no "the old password is refused" sign_in one
    expect 200 "a changed API key works" key_status two
    expect "$denied" "the old API key is refused" key_status one
    ;;
esac

# Prove that the search finds a secret that is there.
cat "$work/log" "$work/one/password" > "$work/control"
grep -qFf "$work/one/password" "$work/control" || fail "the secret search does not work"
for set in one two; do
  for name in password api-key; do
    if [[ -s "$work/$set/$name" ]] && grep -qFf "$work/$set/$name" "$work/log"; then
      fail "a secret ($name) is in the container log or settings"
    fi
  done
done
printf 'ok   %s: no secret is in the container log or settings\n' "$app"
