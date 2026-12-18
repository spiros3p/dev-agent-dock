#!/usr/bin/env bash
# Hand-run tests for entrypoint.sh pure helpers. Sourcing the entrypoint
# defines functions only (main runs only when executed directly), so no
# root, container, or network is needed.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"

fail() { echo "FAIL: $1" >&2; exit 1; }

# Fresh subshell per case so env/function state never leaks between checks.
run_case() {
  local envs="$1" expr="$2"
  env -i PATH="$PATH" HOME="${HOME:-/tmp}" bash -c "
    set -uo pipefail
    source '$HERE/entrypoint.sh'
    $envs
    $expr
  "
}

# --- normalize_bool ---
[ "$(run_case '' 'normalize_bool True')" = "true" ] || fail "True must normalize true"
[ "$(run_case '' 'normalize_bool " 1 "')" = "true" ] || fail "' 1 ' must normalize true"
[ "$(run_case '' 'normalize_bool YES')" = "true" ] || fail "YES must normalize true"
[ "$(run_case '' 'normalize_bool on')" = "true" ] || fail "on must normalize true"
[ "$(run_case '' 'normalize_bool Off')" = "false" ] || fail "Off must normalize false"
[ "$(run_case '' 'normalize_bool garbage')" = "false" ] || fail "garbage must normalize false"
[ "$(run_case '' 'normalize_bool ""')" = "false" ] || fail "empty must normalize false"

# --- defaults + all-off gate ---
defs="$(run_case '' '
  oc=$(normalize_bool "${ENABLE_OPENCODE:-true}")
  dsh=$(normalize_bool "${ENABLE_DSH:-false}")
  cs=$(normalize_bool "${ENABLE_CODE_SERVER:-false}")
  printf "%s %s %s" "$oc" "$dsh" "$cs"')"
[ "$defs" = "true false false" ] || fail "defaults must be opencode-only, got: $defs"
run_case '' 'oc=$(normalize_bool "${ENABLE_OPENCODE:-true}"); dsh=$(normalize_bool "${ENABLE_DSH:-false}"); cs=$(normalize_bool "${ENABLE_CODE_SERVER:-false}"); any_enabled "$oc" "$dsh" "$cs"' \
  || fail "default combo must pass the any-enabled gate"
run_case '' 'oc=false; dsh=false; cs=false; any_enabled "$oc" "$dsh" "$cs"' \
  && fail "all-off must fail the any-enabled gate"
run_case '' 'oc=false; dsh=true; cs=false; any_enabled "$oc" "$dsh" "$cs"' \
  || fail "dsh-only must pass the any-enabled gate"

# --- check_password ---
run_case '' 'check_password TEST_PW secretvalue' >/dev/null 2>&1 \
  || fail "real password must pass"
run_case '' 'check_password TEST_PW ""' >/dev/null 2>&1 \
  && fail "empty password must fail"
run_case '' 'check_password TEST_PW change-me-now' >/dev/null 2>&1 \
  && fail "placeholder password must fail"
run_case '' 'check_password TEST_PW REPLACE_ME' >/dev/null 2>&1 \
  && fail "REPLACE placeholder must fail"

# --- resolve_gh_token precedence: FETCH > GH > GITHUB ---
[ "$(run_case 'FETCH_GITHUB_TOKEN=f GH_TOKEN=g GITHUB_TOKEN=t' 'resolve_gh_token')" = "f" ] \
  || fail "FETCH_GITHUB_TOKEN must win"
[ "$(run_case 'GH_TOKEN=g GITHUB_TOKEN=t' 'resolve_gh_token')" = "g" ] \
  || fail "GH_TOKEN must beat GITHUB_TOKEN"
[ "$(run_case 'GITHUB_TOKEN=t' 'resolve_gh_token')" = "t" ] \
  || fail "GITHUB_TOKEN alone must resolve"
[ "$(run_case '' 'resolve_gh_token')" = "" ] \
  || fail "no tokens must resolve empty"

# --- profile_has exact-token matching ---
run_case '' 'profile_has searxng "searxng"' || fail "exact profile must match"
run_case '' 'profile_has searxng "searxng,tailscale"' || fail "first token must match"
run_case '' 'profile_has searxng "tailscale, searxng"' || fail "second token (space after comma) must match"
run_case '' 'profile_has searxng "searxng2"' && fail "searxng2 must not match searxng"
run_case '' 'profile_has searxng ""' && fail "empty profile list must not match"
run_case '' 'profile_has tailscale "searxng"' && fail "absent token must not match"

echo "entrypoint tests passed"
