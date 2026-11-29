# KataBrain

A personal knowledge brain you run on your own machine: [Gbrain](https://github.com/garrytan/gbrain)
on local Postgres, an [AlphaClaw](https://www.npmjs.com/package/@chrysb/alphaclaw)
/ OpenClaw agent you talk to over Telegram, and terminal clients (Claude Code,
Codex, Copilot CLI) that capture to and recall from the same brain.

> **Status: work in progress.** This repository is being extracted from a
> deployment that runs in production on one Mac mini. The brain, the Telegram
> agent and the Claude Code, Codex and Copilot CLI clients work today on macOS
> and Linux. See [ROADMAP.md](ROADMAP.md).

## Quickstart (macOS or Linux: the brain and your terminals)

You need Docker running, a private GitHub repository for your notes (created
with a README), a fine-grained GitHub token for it with
**Contents: Read and write**, and OpenAI and Anthropic API keys.
[docs/getting-started.md](docs/getting-started.md) walks through each.

```sh
git -c advice.detachedHead=false clone --branch v0.2.1 https://github.com/katabrainhub/katabrain.git && cd katabrain
./kb setup --brain-only        # checks each key with its provider, stores them in your keychain
./kb up                        # builds and starts the brain (a few minutes the first time)
./kb client add claude-code    # or codex, or copilot: each gets its own credential and the memory skill
```

Then ask your terminal to remember something. For the Telegram agent, run
`./kb setup` without `--brain-only`, then `./kb up` and `./kb agent pair`:
[docs/telegram-agent.md](docs/telegram-agent.md). Already running OpenClaw or
AlphaClaw? Add the brain to it with one `COPY --from` line:
[integrations/openclaw](integrations/openclaw/README.md). `./kb status` shows what is
running, `./kb open brain` opens the brain's dashboard, and `./kb help` lists
the rest. Every command ends by printing the next step.

Keeping it running: encrypted [backups](docs/backups.md) you can prove
restore, [updates](docs/updates.md) that roll back when a release does not
start, `./kb doctor --fix`, and opt-in [remote access](docs/remote-access.md)
with the dashboard behind Cloudflare Access.

## How it fits together

```
 Telegram ──► agent (AlphaClaw / OpenClaw) ──┐
                                             │  OAuth client, read/write
 Claude Code / Codex / Copilot ──────────────┼──► gbrain (HTTP MCP) ──► Postgres + pgvector
                                             │         │
                                             │         └──► your knowledge repo (Markdown in Git)
```

- **The brain** (`images/gbrain`) serves Gbrain over HTTP, runs autopilot (the
  overnight "dream cycle" that links, extracts and embeds), and commits every
  page to a Git repository you own. Postgres is reachable only by the brain.
- **The agent** (`images/agent`) is AlphaClaw with a pinned Gbrain thin client.
  It holds an OAuth client credential, never a database credential.
- **Terminal clients** (`clients/katabrain-memory`) are the same thin client
  behind a skill, one OAuth client per terminal. The thin client runs from the
  brain's own image, so it is always the brain's release and nothing else is
  installed on your machine.

## Repository

| Path | What |
|---|---|
| `kb`, `lib/` | The CLI |
| `compose.yaml` | Postgres and the brain; run it through `./kb` |
| `versions.env` | Every upstream version and digest |
| `images/gbrain/` | The brain image |
| `images/agent/` | The agent image |
| `images/client/` | The client layer existing OpenClaw images `COPY --from` |
| `images/shared/` | What the images share: the secrets loader, the brain relay, the OpenClaw workspace files |
| `integrations/openclaw/` | Adding the brain to an existing OpenClaw or AlphaClaw |
| `clients/katabrain-memory/` | The terminal skill, its launcher and thin-client probes |
| `docs/` | Getting started, and how things work |
| `ROADMAP.md` | Plan, milestones and open questions |

## License

[MIT](LICENSE). KataBrain builds Gbrain, AlphaClaw and OpenClaw from their
upstream sources at pinned versions; it does not include their code.
