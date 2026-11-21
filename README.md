# KataBrain

A personal knowledge brain you run on your own machine: [Gbrain](https://github.com/garrytan/gbrain)
on local Postgres, an [AlphaClaw](https://www.npmjs.com/package/@chrysb/alphaclaw)
/ OpenClaw agent you talk to over Telegram, and terminal clients (Claude Code,
Codex, Copilot CLI) that capture to and recall from the same brain.

> **Status: work in progress.** This repository is being extracted from a
> deployment that runs in production on one Mac mini. The images are here; the
> one-command setup is not yet. See [ROADMAP.md](ROADMAP.md).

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
  behind a skill, one OAuth client per terminal.

## Repository

| Path | What |
|---|---|
| `versions.env` | Every upstream version and digest |
| `images/gbrain/` | The brain image |
| `images/agent/` | The agent image |
| `clients/katabrain-memory/` | The terminal skill and its thin-client probes |
| `ROADMAP.md` | Plan, milestones and open questions |

## License

[MIT](LICENSE). KataBrain builds Gbrain, AlphaClaw and OpenClaw from their
upstream sources at pinned versions; it does not include their code.
