#!/usr/bin/env bash
# Hand-run tests for scripts/migrate-opencode.py (the V1 -> V2 config helper).
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
MIG="$HERE/scripts/migrate-opencode.py"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }
jget() { python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(eval(sys.argv[2],{"d":d}))' "$1" "$2"; }

# entrypoint must call the helper, and only seed when SEARXNG_URL is set
grep -q 'migrate-opencode.py "$OC_CFG" $OC_SEED' "$HERE/entrypoint.sh" || fail "entrypoint does not call helper"
grep -q 'OC_SEED="--seed"' "$HERE/entrypoint.sh" || fail "entrypoint lost the seed gate"

# 1. no file, no seed -> no-op
mkdir -p "$T/a"
python3 "$MIG" "$T/a/opencode.json" >/dev/null
[ ! -e "$T/a/opencode.json" ] || fail "no-seed run created a config"

# 2. no file + --seed -> V2 seed
python3 "$MIG" "$T/a/opencode.json" --seed >/dev/null
jget "$T/a/opencode.json" "'servers' in d['mcp']" | grep -q True || fail "fresh seed missing mcp.servers"
jget "$T/a/opencode.json" "d['mcp']['servers']['searxng']['command']" | grep -q mcp-searxng || fail "fresh seed missing command"

# 3. V1 file -> migrated, backup kept, other keys preserved, enabled:false -> disabled
mkdir -p "$T/b"
cat > "$T/b/opencode.json" <<'EOF'
{
  "$schema": "https://opencode.ai/config.json",
  "model": "acme/model",
  "mcp": {
    "searxng": {
      "type": "local",
      "command": ["mcp-searxng"],
      "enabled": true,
      "environment": {"SEARXNG_URL": "{env:SEARXNG_URL}"}
    },
    "context7": {
      "type": "remote",
      "url": "https://example.test/mcp",
      "enabled": false
    }
  }
}
EOF
python3 "$MIG" "$T/b/opencode.json" >/dev/null
[ -f "$T/b/opencode.json.v1.bak" ] || fail "V1 backup missing"
jget "$T/b/opencode.json" "'enabled' in d['mcp']['servers']['searxng']" | grep -q False || fail "enabled survived"
jget "$T/b/opencode.json" "d['mcp']['servers']['context7']['disabled']" | grep -q True || fail "enabled:false not migrated to disabled:true"
jget "$T/b/opencode.json" "d['mcp']['servers']['searxng']['environment']['SEARXNG_URL']" | grep -q '{env:SEARXNG_URL}' || fail "env substitution lost"
jget "$T/b/opencode.json" "d['model']" | grep -q 'acme/model' || fail "model key lost"

# 4. V1 JSONC with comments + trailing comma -> migrated
mkdir -p "$T/c"
cat > "$T/c/opencode.json" <<'EOF'
{
  // operator comment
  "mcp": { "custom": { "type": "local", "command": ["run-mcp"], }, },
}
EOF
python3 "$MIG" "$T/c/opencode.json" >/dev/null
jget "$T/c/opencode.json" "d['mcp']['servers']['custom']['command']" | grep -q run-mcp || fail "JSONC config not migrated"

# 5. already V2 -> byte-identical, no backup
mkdir -p "$T/d"
cp "$T/a/opencode.json" "$T/d/opencode.json"
BEFORE="$(cat "$T/d/opencode.json")"
python3 "$MIG" "$T/d/opencode.json" >/dev/null
[ "$(cat "$T/d/opencode.json")" = "$BEFORE" ] || fail "V2 config rewritten"
[ ! -e "$T/d/opencode.json.v1.bak" ] || fail "V2 config got a backup"

# 6. malformed JSON -> left in place, no crash
mkdir -p "$T/e"
printf 'not json' > "$T/e/opencode.json"
python3 "$MIG" "$T/e/opencode.json" >/dev/null
[ "$(cat "$T/e/opencode.json")" = 'not json' ] || fail "malformed config changed"

# 7. valid JSON but not an object -> no crash
mkdir -p "$T/f"
printf '[]' > "$T/f/opencode.json"
python3 "$MIG" "$T/f/opencode.json" >/dev/null
[ "$(cat "$T/f/opencode.json")" = '[]' ] || fail "non-object config changed"

# 8. entrypoint order: migrate --seed FIRST, then opencode-config repairs --
#    a fresh home must end with BOTH permissions (opencode-config) and
#    mcp.servers.searxng (migrate seed). Reverse order loses the seed.
mkdir -p "$T/g"
SEARXNG_URL=http://searxng:8080 python3 "$MIG" "$T/g/opencode.json" --seed >/dev/null
HOME="$T/g" OPENCODE_MODEL= python3 "$HERE/scripts/opencode-config" "$T/g/opencode.json" >/dev/null
jget "$T/g/opencode.json" "'searxng' in d['mcp']['servers']" | grep -q True \
  || fail "combined seed lost mcp.servers.searxng"
jget "$T/g/opencode.json" "'permissions' in d" | grep -q True \
  || fail "combined seed missing permissions from opencode-config"
jget "$T/g/opencode.json" "d['mcp']['servers']['searxng']['environment']['SEARXNG_URL']" \
  | grep -q '{env:SEARXNG_URL}' || fail "combined seed lost env substitution"

echo "opencode-migration tests passed"
