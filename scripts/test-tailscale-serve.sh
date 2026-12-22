#!/usr/bin/env bash
# Hand-run tests for scripts/tailscale-serve. Stubs docker, so no daemon
# and no network are needed. Serve is bare-port (host-networked Tailscale
# container), runs per enabled software, and always exits 0 (graceful):
# failures are WARN lines, never a broken stack.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

# Fake docker: records every call, answers inspect with $FAKE_RUNNING.
cat > "$T/bin/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DOCKER_LOG"
case "$1" in
  inspect)
    [ "${FAKE_RUNNING:-true}" = "true" ] && echo true || echo false
    exit 0
    ;;
  exec)
    shift
    printf 'exec %s\n' "$*" >> "$FAKE_DOCKER_LOG"
    exit 0
    ;;
esac
exit 0
EOF
chmod 755 "$T/bin/docker"

fail() { echo "FAIL: $1" >&2; exit 1; }

export PATH="$T/bin:$PATH"
export FAKE_DOCKER_LOG="$T/log"
: > "$FAKE_DOCKER_LOG"

# 1. default (opencode only) -> exactly the opencode serve command, exit 0
WAIT_TRIES=1 WAIT_SLEEP=0 "$HERE/tailscale-serve" >/dev/null \
  || fail "default run must exit 0"
grep -q "exec tailscale tailscale serve --bg --https=8760 8760" "$FAKE_DOCKER_LOG" \
  || fail "opencode serve command not issued: $(cat "$FAKE_DOCKER_LOG")"
grep -q "serve --bg --https=8700" "$FAKE_DOCKER_LOG" && fail "dsh served while disabled"
grep -q "serve --bg --https=8765" "$FAKE_DOCKER_LOG" && fail "code-server served while disabled"
grep -q "tailscale serve status" "$FAKE_DOCKER_LOG" || fail "serve status not printed"

# 2. all enabled (mixed-case flags normalize inside the helper) -> 3 commands
: > "$FAKE_DOCKER_LOG"
ENABLE_OPENCODE=True ENABLE_DSH=1 ENABLE_CODE_SERVER=yes WAIT_TRIES=1 WAIT_SLEEP=0 \
  "$HERE/tailscale-serve" >/dev/null || fail "all-enabled run must exit 0"
grep -q "exec tailscale tailscale serve --bg --https=8700 8700" "$FAKE_DOCKER_LOG" \
  || fail "dsh serve command missing: $(cat "$FAKE_DOCKER_LOG")"
grep -q "exec tailscale tailscale serve --bg --https=8760 8760" "$FAKE_DOCKER_LOG" \
  || fail "opencode serve command missing"
grep -q "exec tailscale tailscale serve --bg --https=8765 8765" "$FAKE_DOCKER_LOG" \
  || fail "code-server serve command missing"

# 3. ports and container name are configurable
: > "$FAKE_DOCKER_LOG"
ENABLE_DSH=true OPENCODE_PORT=9443 DSH_PORT=9444 TAILSCALE_CONTAINER_NAME=ts-box \
  WAIT_TRIES=1 WAIT_SLEEP=0 "$HERE/tailscale-serve" >/dev/null
grep -q "exec ts-box tailscale serve --bg --https=9443 9443" "$FAKE_DOCKER_LOG" \
  || fail "custom opencode port/container not used: $(cat "$FAKE_DOCKER_LOG")"
grep -q "exec ts-box tailscale serve --bg --https=9444 9444" "$FAKE_DOCKER_LOG" \
  || fail "custom dsh port not used"

# 4. tailscale container down -> graceful WARN, exit 0, no serve command
: > "$FAKE_DOCKER_LOG"
FAKE_RUNNING=false WAIT_TRIES=2 WAIT_SLEEP=0 "$HERE/tailscale-serve" >/dev/null 2>"$T/err" \
  || fail "missing tailscale container must exit 0 (graceful), not fail"
grep -q "WARN" "$T/err" || fail "missing WARN message when container is down"
grep -q "serve --bg" "$FAKE_DOCKER_LOG" && fail "serve ran while container was down"

# 5. no network attach, ever (host-networked tailscale; bare-port form only)
: > "$FAKE_DOCKER_LOG"
WAIT_TRIES=1 WAIT_SLEEP=0 "$HERE/tailscale-serve" >/dev/null
grep -q "network connect" "$FAKE_DOCKER_LOG" && fail "network attach must not happen"
grep -q "http://" "$FAKE_DOCKER_LOG" && fail "URL serve target must not be used"

# 6. port defaults are the dev-agent-dock ones in every file that names them,
#    and no predecessor host-port defaults survive in config/code files
for f in "$REPO/.env.example" "$REPO/compose.yml" "$REPO/scripts/tailscale-serve"; do
  grep -q "8760" "$f" || fail "$f lost the 8760 default"
  grep -q "8700" "$f" || fail "$f lost the 8700 default"
  grep -q "8765" "$f" || fail "$f lost the 8765 default"
done
grep -q "8700" "$REPO/entrypoint.sh" || fail "entrypoint lost the 8700 DSH_PORT fallback"
for f in "$REPO/.env.example" "$REPO/compose.yml" "$REPO/scripts/tailscale-serve" "$REPO/entrypoint.sh" "$REPO/config/supervisord.conf" "$REPO/Dockerfile"; do
  # Internal container ports (4096 gateway, 8443 code-server) are fine;
  # only predecessor host-port defaults must be gone.
  grep -Eq 'DSH_PORT:-8200|OPENCODE_PORT:-8220|(^|[^A-Z_])CODE_PORT([^A-Z_]|$)|:-8221|:-8222|PORT=8200|PORT=8220|PORT=8221|PORT=8222' "$f" \
    && fail "$f still carries a predecessor host-port default"
done

echo "tailscale-serve tests passed"
