#!/usr/bin/env bash
# Hand-run tests for compose.yml rendering. Needs the docker CLI for
# `docker compose config` only -- no daemon, no network, no build.
# Runs against a temp copy of compose.yml with a temp .env, so a real
# operator .env in the repo is never touched (full `config` requires the
# service env_file to exist).
# Guards the profile/env wiring: unset or empty COMPOSE_PROFILES must agree
# between compose service selection and the main container's env (the
# entrypoint seeds SearXNG from that same variable).
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
cp "$HERE/compose.yml" "$T/compose.yml"

fail() { echo "FAIL: $1" >&2; exit 1; }

command -v docker >/dev/null 2>&1 || { echo "SKIP: docker CLI not found"; exit 0; }
docker compose version >/dev/null 2>&1 || { echo "SKIP: docker compose plugin not found"; exit 0; }

write_env() { printf '%s\n' "$1" > "$T/.env"; }
render() { docker compose -f "$T/compose.yml" config 2>/dev/null; }

# services <env-content> -> sorted space-separated active service names
services() {
  write_env "$1"
  docker compose -f "$T/compose.yml" config --services 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//'
}

BASE='BIND_IP=192.0.2.1'

# 1. no COMPOSE_PROFILES line -> main service only
got="$(services "$BASE")" || fail "config failed without COMPOSE_PROFILES"
[ "$got" = "devagentdock" ] || fail "no-profile services wrong: $got"

# 2. empty COMPOSE_PROFILES -> main service only, container env empty/absent
got="$(services "$BASE
COMPOSE_PROFILES=")" || fail "config failed with empty COMPOSE_PROFILES"
[ "$got" = "devagentdock" ] || fail "empty-profile services wrong: $got"
write_env "$BASE
COMPOSE_PROFILES="
line="$(render | grep 'COMPOSE_PROFILES:' || true)"
case "$line" in
  ''|*'COMPOSE_PROFILES: ""') ;;
  *) fail "container COMPOSE_PROFILES must render empty/absent when unset, got: $line" ;;
esac

# 3. searxng profile -> sidecars on, tailscale helper off
got="$(services "$BASE
COMPOSE_PROFILES=searxng")" || fail "config failed with searxng profile"
[ "$got" = "devagentdock searxng valkey" ] || fail "searxng-profile services wrong: $got"

# 4. searxng,tailscale -> helper also on
got="$(services "$BASE
COMPOSE_PROFILES=searxng,tailscale")" || fail "config failed with tailscale profile"
[ "$got" = "devagentdock searxng tailscale-serve valkey" ] \
  || fail "tailscale-profile services wrong: $got"

# 5. missing BIND_IP -> config must refuse (required var)
write_env 'COMPOSE_PROFILES=searxng'
if docker compose -f "$T/compose.yml" config -q >/dev/null 2>&1; then
  fail "config must fail when BIND_IP is unset"
fi

# 6. GH token precedence renders into container config; the GITHUB_TOKEN
#    value must not survive as GH_TOKEN when FETCH wins, nor leak under its
#    own name as a non-empty value.
write_env "$BASE
FETCH_GITHUB_TOKEN=fetchtok
GH_TOKEN=ghtok
GITHUB_TOKEN=gittok"
rendered="$(render)"
printf '%s' "$rendered" | grep -q 'GH_TOKEN: fetchtok' \
  || fail "FETCH_GITHUB_TOKEN must win in rendered GH_TOKEN"
printf '%s' "$rendered" | grep -q 'gittok' \
  && fail "GITHUB_TOKEN value must not appear in rendered config when FETCH wins"
write_env "$BASE
GITHUB_TOKEN=gittok"
render | grep -q 'GH_TOKEN: gittok' \
  || fail "GITHUB_TOKEN alone must resolve into GH_TOKEN"

echo "compose tests passed"
