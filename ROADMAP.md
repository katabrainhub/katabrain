# Roadmap

KataBrain packages a deployment that has run for months on one person's Mac
mini into something others can run: a [Gbrain](https://github.com/garrytan/gbrain)
knowledge brain on local Postgres, an [AlphaClaw](https://www.npmjs.com/package/@chrysb/alphaclaw)
/ OpenClaw agent you talk to over Telegram, and terminal clients (Claude Code,
Codex, Copilot CLI) that read and write the same brain.

## Who it is for

- Moderate technical skills: comfortable with a terminal and Docker, not an
  infrastructure engineer.
- Wants the services running quickly, with little friction.
- Uses AlphaClaw and/or Claude Code, Codex or Copilot with Gbrain.
- Talks to the agent over Telegram.
- Wants data on their own machine, secured without much effort.
- Wants to grant another terminal access in one command.
- May already run AlphaClaw or OpenClaw and only want to add Gbrain.

## Principles

- **One command per task.** Every step the README asks for is a `./kb`
  command, and every command ends by printing the next step.
- **Local by default.** Nothing listens beyond localhost. Remote access is an
  add-on you opt into.
- **One credential per client.** Each terminal and agent gets its own OAuth
  client, revocable on its own.
- **One file of pins.** `versions.env` holds every upstream version and digest.
  The brain and its clients move together.
- **Automate what was learned by hand.** Every manual step in the original
  runbook becomes code with a check.
- **Honest about privacy.** Your data stays on your disk; text still goes to
  OpenAI (embeddings) and Anthropic (models).
- **The agent never holds database access.** It is a thin client of the brain,
  like the terminals.

## Layout (target)

```
kb                      the CLI (bash)
compose.yaml            postgres + gbrain always; profiles: agent, tunnel
versions.env            every upstream pin
images/gbrain/          the brain: Dockerfile, entrypoint, supervisor, selfcheck
images/agent/           AlphaClaw + Gbrain thin client, selfcheck, workspace files
images/client/          the thin client as a layer others COPY --from (milestone 5)
clients/katabrain-memory/   the terminal skill: SKILL.md, launcher, probes
clients/targets/        where each terminal loads skills from
integrations/openclaw/  add Gbrain to an existing AlphaClaw / OpenClaw
lib/tunnel.sh           remote access (Cloudflare Tunnel); later tailscale, google-workspace
lib/                    bash modules used by kb
docs/                   getting-started, how-to, reference, explanation, adr
tests/                  bats and shell tests
```

## User journeys

New install, brain and Telegram agent:

```sh
./kb setup          # checks Docker, stores keys in the OS keychain, asks for the bot
./kb up             # builds, migrates, activates managed persistence, onboards the
                    # agent through AlphaClaw's API, connects it to the brain
./kb agent pair     # approves your Telegram account
./kb client add claude-code
```

Another terminal: `./kb client add codex` registers its own OAuth client,
stores the secret in the OS keychain, installs the skill, and checks that the
terminal can read the brain. `kb client list` and `kb client revoke <name>`
manage them.

Existing AlphaClaw or OpenClaw: `./kb setup --brain-only`, `./kb up`,
`./kb client add openclaw --name my-agent`, then one line in your image,
`COPY --from=ghcr.io/katabrainhub/katabrain-client:<gbrain version> /opt/katabrain /opt/katabrain`,
the brain's network and environment, and inside the container
`katabrain-openclaw-setup` (skills, contract, allowlist entry, AGENTS block)
and `katabrain-verify` (integrations/openclaw/README.md).

## Milestones

Each milestone is done when a fresh macOS user account (and, from milestone 3,
a Linux VM) reaches a first capture by following only the README, in under 20
minutes.

1. **Skeleton.** License, CI (lint, secret scan), `versions.env`, both images
   ported with their probes passing.
2. **Brain-only quickstart and the Claude Code client.** `kb setup --brain-only`,
   `kb up`, `kb client add claude-code`, `kb status`, `kb open brain`. Secrets
   live in the OS keychain and reach containers as Compose secrets; each key is
   validated when entered; `kb secrets list` and `kb secrets rotate`. `kb up`
   automates the first-boot steps that were manual in production: attaching
   the seeded source and activating managed persistence. Terminals run the
   thin client from the brain image, so they need nothing but Docker.
3. **More terminals.** Codex and Copilot targets, a Linux secret store,
   `kb client list` and `kb client revoke`. Each terminal's skill goes to the
   folder its own documentation names (`~/.claude/skills`, `~/.agents/skills`,
   `~/.copilot/skills`); Linux secrets go to the desktop keyring through
   `secret-tool`, or to files only the user can read where no keyring runs.
4. **Agent.** Full `kb setup`, `kb agent finish`, the Telegram guide, and a
   morning summary and alerts in Telegram, sent by a host job through the bot.
   Investigate running AlphaClaw as non-root: as root every executable is
   writable by the agent, so OpenClaw never offers "allow always" for it.
   `kb up` onboards AlphaClaw through the API its wizard calls (no browser
   step), and `kb agent pair` approves the owner's Telegram account from the
   terminal. The agent reaches the brain through a loopback relay; its
   workspace repository has a token of its own. `kb notify` sends the morning
   summary and alerts (dream cycle, self-checks, parked pushes, expiring GitHub
   tokens) from a launchd or systemd job on the host. The non-root
   investigation is [ADR 0001](docs/adr/0001-agent-privileges.md): feasible
   with a root entrypoint that drops to an `agent` user, not adopted yet.
5. **Client layer and integration.** The client image on GHCR and the
   existing-OpenClaw guide. `images/client` builds a `FROM scratch` layer,
   `/opt/katabrain`: the thin client compiled to one binary (no Gbrain tree),
   a wrapper that starts the brain relay on first use, `katabrain-openclaw-setup`,
   `katabrain-verify`, and the OpenClaw workspace files.
   `kb client add openclaw` registers the client and prints what the container
   needs; `integrations/openclaw` is the guide. The release workflow publishes
   the layer on a `v*` tag, each architecture built natively.
6. **Operations.** Backup and restore (with `kb restore --test`), `kb update`
   with automatic rollback, *routine* and *attention* release labels, nightly
   routine updates on request, drift detection, `kb doctor --fix`, the
   Cloudflare Tunnel add-on. Backups ([docs/backups.md](docs/backups.md)): one
   AES-256 file with the database, the paused volumes, the settings and the
   secrets; the passphrase in the keychain (`kb backup key`); `kb restore
   --test` restores into a throwaway brain that cannot push. Updates
   ([docs/updates.md](docs/updates.md)): releases carry a routine or
   attention label in `release.env`; `kb update` backs up, hands over to the
   target release's own `kb`, and rolls back with the backup when it does not
   start; `kb doctor [--fix]` checks drift from `versions.env`, OpenClaw
   plugins included. Remote access ([docs/remote-access.md](docs/remote-access.md)):
   `kb tunnel setup` runs a Cloudflare Tunnel (the `tunnel` profile) and moves
   the brain's issuer to `https://<hostname>` only after `/admin` is seen
   behind Cloudflare Access; doctor and the alerts keep checking it.
7. **Dogfood.** The original Mac mini deployment moves onto this repository.

The agent image takes its thin client from the client layer, as
`integrations/openclaw` tells any AlphaClaw to: one Gbrain build, tested once,
for the agent and every OpenClaw that adds the brain.

After v1: `kb up --demo` with a sample brain; an Obsidian view of a separate,
read-only clone of the knowledge repo; the Google Workspace (gog) add-on.

## Rules carried over from production

- No self-update for Gbrain or AlphaClaw. Gbrain migrations are one-way and its
  clients must match the server; an in-place AlphaClaw update drifts from the
  image. Releases of this repository are the update path.
- Prefer official OpenClaw plugins over CLIs the agent installs itself, and
  install each at the gateway's OpenClaw version (`OPENCLAW_VERSION`): every
  plugin release requires an OpenClaw at least as new as itself.
- Gbrain's `/admin` dashboard is local only. A tunnel forwards a whole hostname,
  so the tunnel add-on must keep `/admin*` behind Cloudflare Access or block it.

## Open questions

- ~~Agent to brain without a tunnel.~~ Decided in milestone 2. Gbrain's OAuth
  issuer must be HTTPS or `localhost` (an MCP SDK rule), so every local client
  must reach the brain as `http://localhost:<port>`, and the brain listens on
  that same port inside its container. Terminals run the thin client in a
  short-lived container that joins the brain's network namespace: the person
  running them already controls Docker, so this grants nothing new. The agent
  runs model-driven commands and must not share a namespace that reaches
  Postgres, so it gets a loopback forwarder (`localhost:<port>` → the brain over
  the Compose network) in milestone 4. Tailscale Serve (`gbrain mcp expose`)
  remains the option for clients on other machines.
- ~~Where Codex and Copilot CLI load skills from.~~ Decided in milestone 3:
  Codex documents `$HOME/.agents/skills`; Copilot CLI reads `~/.copilot/skills`
  and also `~/.claude/skills` and `~/.agents/skills`, keeping the first skill
  of a given name it finds. Neither tool marks the commands it runs, so a
  launcher cannot tell which tool called it: with Claude Code or Codex set up
  too, Copilot may use their copy and credential. Each copy still dies with
  its own client's revocation.
- Whether Gbrain can run with a knowledge repository that never leaves the
  machine (no GitHub).
- Whether CI can exercise a capture without a paid embedding key.
