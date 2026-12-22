#!/bin/bash
# dev-agent-dock entrypoint: validate toggles/secrets, fix home volume, seed
# configs, start supervisord. Which agents run is decided here (.env ENABLE_*
# flags normalized to true/false for supervisord autostart).
# Pure helpers and configure_env() are unit-testable: sourcing this file
# defines functions only; main() runs only when executed directly
# (scripts/test-entrypoint.sh).
set -euo pipefail
H=/home/agent
log() { printf '[entrypoint] %s\n' "$*"; }

# Normalize a flag to true/false. Mixed case, 1/yes/on and trailing
# whitespace in .env must mean on; anything else means off.
normalize_bool() {
  local v
  v="$(printf '%s' "${1:-}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
  case "$v" in
    true|1|yes|on) printf 'true' ;;
    *) printf 'false' ;;
  esac
}

# Exact-token membership in a comma/space separated profile list.
# `searxng` must not match `searxng2`; `tailscale` must not match a hostname.
profile_has() {
  local needle="$1" list="${2:-}" tok
  local IFS=','
  for tok in $list; do
    tok="$(printf '%s' "$tok" | tr -d '[:space:]')"
    [ "$tok" = "$needle" ] && return 0
  done
  return 1
}

any_enabled() { [ "$1" = true ] || [ "$2" = true ] || [ "$3" = true ]; }

# gh token precedence: FETCH_GITHUB_TOKEN > GH_TOKEN > GITHUB_TOKEN.
# Compose already resolves GH_TOKEN in the container config (docker exec
# inherits Config.Env); this keeps entrypoint-run processes consistent.
resolve_gh_token() {
  if [ -n "${FETCH_GITHUB_TOKEN:-}" ]; then printf '%s' "$FETCH_GITHUB_TOKEN"
  elif [ -n "${GH_TOKEN:-}" ]; then printf '%s' "$GH_TOKEN"
  else printf '%s' "${GITHUB_TOKEN:-}"
  fi
}

# Required-password check for an enabled tool. Placeholder values rejected so
# a copied .env.example cannot silently boot with a known password.
check_password() {
  local name="$1" value="${2:-}"
  [ -n "$value" ] || { echo "ERROR: $name is empty. Set it in .env (required while its software is enabled)." >&2; return 1; }
  case "$value" in
    change-me*|changeme*|REPLACE*)
      echo "ERROR: $name is still a placeholder. Set a long random value." >&2
      return 1 ;;
  esac
  return 0
}

# All environment decisions, in order, with no filesystem side effects:
# unset empties, normalize toggles, all-off/password gates, gh token
# resolution, SearXNG URL export. Exits non-zero (in main's shell) when a
# gate fails; logs progress lines via log().
configure_env() {
  # Empty env vars must look unset to the apps (env_file passes KEY= through).
  local v
  for v in OPENCODE_PASSWORD OPENCODE_SERVER_PASSWORD DEEPSEEK_API_KEY GEMINI_API_KEY \
           OPENAI_API_KEY ANTHROPIC_API_KEY GITHUB_TOKEN GH_TOKEN FETCH_GITHUB_TOKEN \
           SEARXNG_URL CODE_SERVER_PASSWORD OPENCODE_MODEL; do
    [ -n "${!v:-}" ] || unset "$v" 2>/dev/null || true
  done
  # V2 documents OPENCODE_PASSWORD; keep OPENCODE_SERVER_PASSWORD working as
  # an alias for older .env files, then map back to the native name.
  if [ -z "${OPENCODE_PASSWORD:-}" ] && [ -n "${OPENCODE_SERVER_PASSWORD:-}" ]; then
    export OPENCODE_PASSWORD="$OPENCODE_SERVER_PASSWORD"
  fi

  # Toggles. Defaults: opencode on, dsh off, code-server off.
  export ENABLE_OPENCODE="$(normalize_bool "${ENABLE_OPENCODE:-true}")"
  export ENABLE_DSH="$(normalize_bool "${ENABLE_DSH:-false}")"
  export ENABLE_CODE_SERVER="$(normalize_bool "${ENABLE_CODE_SERVER:-false}")"
  if ! any_enabled "$ENABLE_OPENCODE" "$ENABLE_DSH" "$ENABLE_CODE_SERVER"; then
    echo "ERROR: all agents disabled (ENABLE_OPENCODE, ENABLE_DSH, ENABLE_CODE_SERVER all false)." >&2
    echo "Enable at least one in .env." >&2
    exit 1
  fi

  # Passwords are mandatory for their enabled tool only.
  if [ "$ENABLE_OPENCODE" = true ]; then
    check_password OPENCODE_PASSWORD "${OPENCODE_PASSWORD:-}" || exit 1
    export OPENCODE_SERVER_PASSWORD="${OPENCODE_SERVER_PASSWORD:-$OPENCODE_PASSWORD}"
    export OPENCODE_SERVER_USERNAME="${OPENCODE_SERVER_USERNAME:-opencode}"
    log "opencode auth: user $OPENCODE_SERVER_USERNAME, password set"
  fi
  if [ "$ENABLE_CODE_SERVER" = true ]; then
    check_password CODE_SERVER_PASSWORD "${CODE_SERVER_PASSWORD:-}" || exit 1
    log "code-server password: (pinned in .env)"
  fi

  # GitHub token: resolve for gh, then drop GITHUB_TOKEN before supervisord.
  # models.dev maps GITHUB_TOKEN to github-copilot and the Copilot API rejects
  # PATs, so the name must never reach the agent processes; GH_TOKEN is safe.
  local resolved_token
  resolved_token="$(resolve_gh_token)"
  [ -z "$resolved_token" ] || export GH_TOKEN="$resolved_token"
  unset GITHUB_TOKEN
  log "gh token: $([ -n "${GH_TOKEN:-}" ] && echo set || echo unset)"

  # SearXNG: internal sidecar when the searxng profile is active, unless the
  # operator set an external SEARXNG_URL (that URL wins). Export before
  # seeding AND before supervisord: both agent configs reference
  # {env:SEARXNG_URL} / process.env.SEARXNG_URL at runtime.
  if [ -z "${SEARXNG_URL:-}" ] && profile_has searxng "${COMPOSE_PROFILES:-}"; then
    export SEARXNG_URL="http://searxng:8080"
    log "web search: internal SearXNG sidecar at $SEARXNG_URL"
  elif [ -n "${SEARXNG_URL:-}" ]; then
    log "web search: SearXNG at $SEARXNG_URL"
  else
    log "web search: SearXNG disabled (no SEARXNG_URL, no searxng profile)"
  fi
  if profile_has searxng "${COMPOSE_PROFILES:-}" && [ -z "${SEARXNG_SECRET:-}" ]; then
    log "WARN: SEARXNG_SECRET is empty; sidecar falls back to the upstream default key. Set a long random value in .env."
  fi

  # dsh trusts ${BIND_IP}:${DSH_PORT}; keep the fallback in sync with compose.
  export DSH_PORT="${DSH_PORT:-8700}"
}

main() {
  local DSH_DIR="${DSH_HOME:-$H/.dsh}"

  configure_env

  # Default-model provider check (runner behavior): warn, never block boot.
  local MODEL_CHECK_OUT
  MODEL_CHECK_OUT="$(/usr/local/bin/model-key-check "${OPENCODE_MODEL:-}")" || MODEL_CHECK_OUT=""
  [ -n "$MODEL_CHECK_OUT" ] && log "$MODEL_CHECK_OUT"

  log "agents: opencode=$ENABLE_OPENCODE dsh=$ENABLE_DSH code-server=$ENABLE_CODE_SERVER"

  # Home lives on a named volume that shadows the baked image home.
  mkdir -p /tmp/ssh-agent /run/supervisor /workspace
  chown agent:agent /tmp/ssh-agent /workspace
  install -d -o agent -g agent -m 700 "$H"
  [ -e "$H/.agentstack-init" ] || { cp -a /etc/skel/. "$H/"; touch "$H/.agentstack-init"; }

  # Git push route (optional): deploy key from ./secrets bind mount, if present.
  # Missing key must never fail boot -- the PAT route still works.
  if [ -f /run/secrets/github_deploy_key ]; then
    install -d -o agent -g agent -m 700 "$H/.ssh"
    install -m 600 -o agent -g agent /run/secrets/github_deploy_key "$H/.ssh/deploy_key"
    printf 'Host github.com ssh.github.com\n  IdentityFile ~/.ssh/deploy_key\n  IdentitiesOnly yes\n  StrictHostKeyChecking accept-new\n' > "$H/.ssh/config"
    rm -f "$SSH_AUTH_SOCK"
    if runuser -u agent -- ssh-agent -a "$SSH_AUTH_SOCK" >/dev/null 2>&1; then
      SSH_AUTH_SOCK="$SSH_AUTH_SOCK" runuser -u agent -- ssh-add "$H/.ssh/deploy_key" >/dev/null 2>&1 \
        && log "deploy key loaded into ssh-agent" \
        || log "WARN: ssh-add failed (passphrase-protected key?)"
    fi
  else
    log "deploy key: none in ./secrets (HTTPS/PAT git route only)"
  fi

  # Git identity. HTTPS clones use FETCH_GITHUB_TOKEN via fetch-repo askpass.
  git config --system --add safe.directory '*'
  runuser -u agent -- env HOME="$H" git config --global user.name  "${GIT_IDENTITY_NAME:-Agent}"
  runuser -u agent -- env HOME="$H" git config --global user.email "${GIT_IDENTITY_EMAIL:-agent@localhost}"

  # Owner-only everywhere before config helpers, so a root-owned config from
  # a previous stack on this volume is still readable/writable by agent.
  chown -R agent:agent "$H"
  chmod -R u+rwX,go-rwx "$H"

  # SearXNG into dsh's native config (seeded once, never overwrites edits).
  if [ -n "${SEARXNG_URL:-}" ]; then
    install -d -o agent -g agent -m 700 "$DSH_DIR" "$H/.cache/narb" "$H/.config/opencode"
    if [ ! -f "$DSH_DIR/cordis.patch.yml" ]; then
      cat > "$DSH_DIR/cordis.patch.yml" <<'EOF'
# dsh home layer: SearXNG MCP for every profile (tools mcp__searxng__searxng_web_search
# / mcp__searxng__web_url_read). dsh boots fine even while searxng is down.
- insert:
    - id: mcp-searxng
      name: '@deepseek-ai/dsh-mcp-client'
      config:
        serverName: searxng
        transport: stdio
        command: mcp-searxng
        args: []
        env:
          SEARXNG_URL: !!js process.env.SEARXNG_URL
EOF
      chown agent:agent "$DSH_DIR/cordis.patch.yml"
      chmod 600 "$DSH_DIR/cordis.patch.yml"
      log "seeded $DSH_DIR/cordis.patch.yml (delete it to re-seed)"
    fi
  fi

  # Opencode config ownership order matters: migrate first (it seeds MCP only
  # into a missing file), then opencode-config repairs permissions/model on
  # the result while preserving the seeded mcp key. Reverse order would
  # create a config without mcp first and seeding would never happen.
  install -d -o agent -g agent -m 700 "$H/.config/opencode"
  local OC_CFG="$H/.config/opencode/opencode.json"
  local OC_SEED=""
  [ -z "${SEARXNG_URL:-}" ] || OC_SEED="--seed"
  local OC_OUT
  if ! OC_OUT="$(runuser -u agent -- env HOME="$H" SEARXNG_URL="${SEARXNG_URL:-}" \
    python3 /usr/local/bin/migrate-opencode.py "$OC_CFG" $OC_SEED 2>&1)"; then
    log "WARN: opencode config migration failed: $OC_OUT"
  elif [ -n "$OC_OUT" ]; then
    log "opencode config: $OC_OUT"
  fi
  if ! OC_OUT="$(runuser -u agent -- env HOME="$H" OPENCODE_MODEL="${OPENCODE_MODEL:-}" \
    /usr/bin/python3 /usr/local/bin/opencode-config "$OC_CFG" 2>&1)"; then
    log "WARN: opencode config helper failed: $OC_OUT"
  else
    [ -n "$OC_OUT" ] && log "opencode config: $OC_OUT"
  fi

  # Targeted fixes only (no second recursive pass): helpers above ran as
  # agent via runuser and install -d set owners; the one root-created file
  # (cordis.patch.yml) was chowned at seed time. Config may hold inline
  # provider keys, so keep it owner-only; dsh demands the same for its
  # credentials file.
  [ -f "$OC_CFG" ] && chmod 600 "$OC_CFG"
  if [ -f "$DSH_DIR/.credentials.yaml" ]; then
    chown agent:agent "$DSH_DIR/.credentials.yaml"
    chmod 600 "$DSH_DIR/.credentials.yaml"
    log "dsh credentials file: mode 600 (owner-only)"
  fi

  # Gateway (follows opencode in supervisord; harmless when opencode is off).
  export GATEWAY_UPSTREAM_HOST="${GATEWAY_UPSTREAM_HOST:-127.0.0.1}"
  export GATEWAY_UPSTREAM_PORT="${GATEWAY_UPSTREAM_PORT:-4097}"
  export WAIT_TIMEOUT_SECONDS="${WAIT_TIMEOUT_SECONDS:-540}"
  export WAIT_POLL_SECONDS="${WAIT_POLL_SECONDS:-1.5}"

  log "starting: opencode=$ENABLE_OPENCODE (gateway :4096), dsh=$ENABLE_DSH (:3080), code-server=$ENABLE_CODE_SERVER (:8443)"
  exec supervisord -c /etc/supervisor/supervisord.conf
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main
fi
