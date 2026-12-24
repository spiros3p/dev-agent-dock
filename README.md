# dev-agent-dock

One Docker container with the AI coding agents you enable, plus built-in web
search — project-agnostic, no project baked in. Clone your project on the
host into `./workspace`; the container works on it in place.

| Software | Host port (default) | On by default |
| --- | --- | --- |
| **dsh** (DeepSeek Harness) | `8700` — token URL in `docker logs` | no (`ENABLE_DSH`) |
| **opencode** (native server + gateway) | `8760` | yes (`ENABLE_OPENCODE`) |
| **code-server** (browser VS Code) | `8765` | no (`ENABLE_CODE_SERVER`) |
| **SearXNG + Valkey** (sidecars, internal `searxng:8080`) | — (no host port) | yes (compose profile) |

Runs as unprivileged `agent` (uid 1000) with sudo inside the container.
Opencode is fronted by a gateway (`/api/session/{id}/wait`, `/api/health` —
see `docs/CALLING.md`); dsh mints a fresh token URL at every start.

## Quickstart

```bash
cp .env.example .env
# set BIND_IP (this host's LAN IP), OPENCODE_PASSWORD, and one provider key
# optional: ssh-keygen -t ed25519 -N "" -f secrets/github_deploy_key  # git push
docker compose up -d --build
docker logs devagentdock 2>&1 | grep -o 'token=[A-Za-z0-9_-]*' | tail -1   # dsh login, when enabled
```

The project goes in `./workspace` (bind mount, host-visible): clone on the
host, or from inside the container with `fetch-repo owner/repo`.
`docker exec -u agent devagentdock fetch-repo owner/repo` prints the path.

Rebuild after changing Dockerfile/entrypoint/compose — they are baked into
the image; plain `docker compose up -d` reuses the old image:

```bash
docker compose up -d --build
```

## Choosing what runs

Agents inside the main container — `.env` flags (normalized `true/false`;
all three false = boot fails fast):

```bash
ENABLE_OPENCODE=true    # default
ENABLE_DSH=false
ENABLE_CODE_SERVER=false
```

Sidecars/helper — `COMPOSE_PROFILES` in `.env` (one variable, no second
switch; the entrypoint reads it for SearXNG seeding too):

```bash
COMPOSE_PROFILES=searxng            # default: SearXNG + Valkey sidecars
COMPOSE_PROFILES=searxng,tailscale  # + Tailscale Serve after startup
```

Ports stay published even when the matching agent is off, so a busy host
port blocks the whole stack. `BIND_IP` is required and must be a specific
host address (compose also publishes a loopback mirror of each port for
Tailscale Serve; `127.0.0.1`/`0.0.0.0` would duplicate that binding).

Host ports are `DSH_PORT` (8700), `OPENCODE_PORT` (8760),
`CODE_SERVER_PORT` (8765) in `.env`. Resource caps (`cpus`/`mem_limit`) sit
in `compose.yml` as commented reference lines — **not enforced**.

## Passwords

| Variable | Rule |
| --- | --- |
| `OPENCODE_PASSWORD` | Mandatory while opencode enabled; placeholder values rejected |
| `CODE_SERVER_PASSWORD` | Mandatory while code-server enabled |
| `DEEPSEEK_API_KEY` | Optional; dsh starts without it but cannot serve models |

Both passwords are empty in `.env.example` on purpose — boot fails until
you set them (only for the tools you enable).

## Web search (SearXNG sidecars)

On by default. The agents' configs are seeded once at boot (never
overwrites your edits) when the `searxng` profile is active:

- **dsh** — `~/.dsh/cordis.patch.yml` → `mcp__searxng__searxng_web_search`, `mcp__searxng__web_url_read`
- **opencode** — `~/.config/opencode/opencode.json` → `mcp.servers.searxng`
  (V1 MCP configs migrate automatically, backup `opencode.json.v1.bak`)

Setting `SEARXNG_URL` in `.env` overrides the internal sidecar (the literal
hostname `searxng` resolves to the sidecar while the profile is on — use a
different host for an external stack). Verify:

```bash
docker exec devagentdock curl -fsS 'http://searxng:8080/search?q=test&format=json' | head -c 200
```

Settings live in `config/searxng/settings.yml` (JSON format enabled — the
agents need it; upstream default is HTML-only). The secret key comes from
`SEARXNG_SECRET` in `.env`, never from the repo.

## GitHub

Two routes, both kept:

- **PAT (HTTPS):** `fetch-repo` clones private repos with
  `FETCH_GITHUB_TOKEN`; `gh` reads `GH_TOKEN`. Precedence:
  `FETCH_GITHUB_TOKEN` > `GH_TOKEN` > `GITHUB_TOKEN`. `GITHUB_TOKEN` is
  converted to `GH_TOKEN` and unset before agents start — models.dev maps
  the literal name to github-copilot, which rejects PATs.
- **SSH deploy key:** put a key at `./secrets/github_deploy_key` (optional;
  a missing file never breaks boot) and register its `.pub` as a deploy key
  on each target repo. Push then works over SSH with no token in env.

```bash
docker exec -u agent devagentdock gh auth status
```

## Versions

All software versions live in `.env` (`OPENCODE_VERSION`,
`CODE_SERVER_VERSION`, `GH_VERSION`, `DSH_VERSION`, `BASE_IMAGE`,
`SEARXNG_VERSION`, `VALKEY_VERSION`, `MCP_SEARXNG_VERSION`), pinned to
specific versions. Compose carries the same values as build-arg defaults,
so deleting a line still builds the known version. Bump a pin, then
`docker compose up -d --build`. No SHA pinning to maintain. (Deliberately
not `latest`: Docker caches the install layer, so `latest` would silently
stay at the first build's version.)

## Tailscale Serve (optional)

Add `tailscale` to `COMPOSE_PROFILES`. After the stack is up, a one-shot
helper execs into your Tailscale container (`TAILSCALE_CONTAINER_NAME`,
default `tailscale`) and serves each enabled software's port:

```
tailscale serve --bg --https=<port> <port>   # 8700 / 8760 / 8765, per enabled agent
```

Assumes the Tailscale container runs host-networked (its own Docker
instance) so the bare port resolves to host loopback. The helper runs
last and fails soft: problems are `WARN` lines, the main stack is never
blocked. If Tailscale runs on the host itself (no container), run the same
commands on the host manually.

Browse dsh through your tailnet name? Set `TAILSCALE_HOSTNAME` in `.env`,
or every dsh `/api` call 403s behind Serve (dsh only trusts authorities it
was told about; `BIND_IP` is admitted automatically).

## Security model

Single-user box: LAN/tailnet users reach the UIs (passwords where the apps
provide them — set both in `.env`). The `agent` user has sudo inside the
container, so treat container root as available to the agents. Don't
expose it to the public internet; keep Tailscale (or an authenticating
proxy) in front.

## Troubleshooting

- **EACCES / permission errors:** the entrypoint re-chowns the home volume
  every boot. Live fix: `docker exec devagentdock bash -c 'chown -R agent:agent /home/agent && chmod -R u+rwX,go-rwx /home/agent'` (also satisfies dsh's `0600` credential-file check).
- **Repo ownership:** files cloned on the host as a different uid —
  `docker exec devagentdock sudo chown -R 1000:1000 /workspace/<repo>`.
- **Boot refuses to start / container in a restart loop:** with
  `restart: unless-stopped`, an entrypoint refusal (all agents disabled,
  missing/placeholder password for an enabled tool) shows as endless
  restarts. Read the `[entrypoint]` lines in `docker logs devagentdock` —
  the exact gate that failed is named there. Fix `.env`, then
  `docker compose up -d`.
- **No web-search tools in an agent:** check for the
  `[entrypoint] web search:` line; seeds are once-only — delete
  `~/.dsh/cordis.patch.yml` / the seeded `opencode.json` key and restart.

## Files

```
Dockerfile               image build (versions are .env build args)
entrypoint.sh            toggle/password validation, home fix, seeding, supervisord
compose.yml              the one compose file: main + SearXNG/Valkey + Tailscale helper
config/supervisord.conf  agent programs and their autostart gates
config/searxng/settings.yml
scripts/                 fetch-repo, gateway, config helpers, tailscale-serve, tests
docs/CALLING.md          gateway API contract for callers
.env.example             every knob, annotated
```

Tests (no daemon needed; compose test needs the docker CLI only):

```bash
for t in scripts/test-*.sh; do bash "$t"; done
```

## License

MITNC-1.0 (MIT + NO CLAUDE: MIT terms for everyone except Anthropic, PBC and affiliates) — see `LICENSE`.
