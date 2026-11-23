# The Telegram agent

Your brain plus an assistant you talk to in Telegram: tell it what to
remember, ask it what you know. It is [AlphaClaw](https://www.npmjs.com/package/@chrysb/alphaclaw)
running [OpenClaw](https://docs.openclaw.ai), set up by `kb` so that it
captures to and answers from your KataBrain.

Do [getting started](getting-started.md) first, or do both at once: run
`./kb setup` without `--brain-only` and it asks for the agent too.

## What you need

1. **A Telegram bot.** In Telegram, message [@BotFather](https://t.me/BotFather),
   send `/newbot`, pick a name and a username ending in `bot`, and copy the
   token it answers with. Keep it private: whoever has it can act as the bot.
2. **An empty private GitHub repository for the agent's workspace**, for
   example `you/my-agent`. The agent keeps its instructions, skills and
   settings there, and AlphaClaw commits to it every hour. Create it **without**
   a README: AlphaClaw fills it itself, and refuses a repository that already
   has commits.
3. **A fine-grained GitHub token for that repository only**, with
   **Contents: Read and write**. It must not be the knowledge repository's
   token: the agent writes your knowledge only through the brain, never to
   its repository directly.
4. Your **Anthropic API key**, already stored by `kb setup`. The agent uses it
   for its model.

## Set up

```sh
./kb setup      # answers you gave before are kept; the agent's questions come last
./kb up         # starts the agent, onboards it, connects it to the brain
./kb agent pair # lets your Telegram account talk to it
```

`kb setup` checks the bot token with Telegram and the workspace repository with
GitHub as you paste them. The model defaults to Claude Sonnet; press Enter to
keep it.

`kb up` then:

1. registers the agent with the brain as its own client (like a terminal, and
   revocable on its own);
2. starts AlphaClaw and onboards it, the same way its web wizard would: the
   model, your bot, and the workspace repository;
3. connects it to the brain: the Gbrain thin client, the memory contract that
   tells it the brain is your memory, the capture and query skills, the rule
   that it proposes changes to its own instructions and allowlist but never
   makes them, and a cautious exec policy that lets it run the thin client and
   nothing else without asking;
4. runs the agent's self-check.

`kb agent pair` asks you to send your bot any message. The bot does not
answer strangers: it replies with a pairing code and waits. `kb` shows who
wrote and asks you to confirm; once approved, that account talks to the agent.

Then try, in Telegram:

> remember that the dentist moved my appointment to March 3 at 10:00

and later:

> when is my dentist appointment?

## Day to day

| | |
|---|---|
| `./kb status` | the agent's state, pairing and self-check, next to the brain's |
| `./kb open agent` | AlphaClaw's dashboard; its password is put on your clipboard |
| `./kb agent password` | prints that password, where there is no clipboard |
| `./kb agent finish` | reapplies the KataBrain wiring (safe to rerun) |
| `./kb compose logs -f agent` | the agent's log |

The dashboard listens on `http://localhost:3000` (or the next free port), on
this machine only.

## Morning summary and alerts

```sh
./kb notify schedule 07:30   # summary every morning at 07:30, alerts checked every 30 minutes
./kb notify test             # one message now
./kb notify summary --print  # what the summary would say, here instead of Telegram
./kb notify unschedule
```

They come from a job on this machine (launchd on macOS, a systemd user timer
on Linux), not from the agent, so they still arrive when the agent is the
thing that broke. The summary covers the brain (pages, embeddings, health
score), the last dream cycle, persistence, and the agent's self-check. Alerts
stay silent while all is well, and repeat the same problem at most every 12
hours: the brain or the agent down, a dream cycle that stopped completing,
page pushes GitHub rejects, a self-check finding, or a GitHub token that
expires within two weeks.

On a Linux server, run `loginctl enable-linger $USER` once so the timers run
while you are logged out.

## What the agent can and cannot do

- It reaches the brain only as its own OAuth client, through a relay inside its
  container: it never holds a database credential and is not on the network
  the database is on.
- Its exec policy is OpenClaw's *cautious* preset: the Gbrain thin client is
  allowed, and anything else asks first. On Telegram, asking means refusing,
  since there is nobody to approve it.
- Changes to its instructions (`AGENTS.md`, `SOUL.md`, `USER.md`,
  `IDENTITY.md`, `openclaw.json`) are flagged by its hourly self-check until
  you review them; see `./kb status`.
- Its workspace repository holds no secrets: AlphaClaw keeps provider keys and
  the bot token in the agent's own volume.
- It runs as root inside its container, so OpenClaw never offers
  "allow always" for a command; [ADR 0001](adr/0001-agent-privileges.md)
  explains why, and the plan to change it.

## The agent's own memory

Your knowledge lives in the brain, and the agent reaches it with `query` and
`capture`. Separately, OpenClaw keeps the agent's own notes and past
conversations, and searches them by **keyword only** in a KataBrain agent:
the agent holds no embedding key, so nothing of it is sent anywhere, and
AlphaClaw's dashboard reports no embeddings provider.

To give it semantic recall instead, choose a provider. Then restart the agent
and rebuild its index once:

```sh
# Private: a ~0.3 GB model downloaded into the agent's volume, run on this machine's CPU.
./kb compose exec agent katabrain-openclaw config set memory.search.provider '"local"' --strict-json
# Or OpenAI: the agent then needs an OpenAI key (in its dashboard's Envars) and
# sends its notes and conversations to OpenAI for embedding.
./kb compose exec agent katabrain-openclaw config set memory.search.provider '"openai"' --strict-json
./kb compose exec agent katabrain-openclaw config set memory.search.model '"text-embedding-3-large"' --strict-json

./kb compose restart agent
./kb compose exec agent katabrain-openclaw memory index --force --agent main
```

`openclaw.json` is a governing file: the self-check reports the change until
you review it.

## Upstream issues kb works around

With the pinned AlphaClaw 0.9.37 and OpenClaw 2026.10.2, a fresh onboarding
(through kb or AlphaClaw's own web wizard) runs into three problems. kb
handles each; they are listed so a release that fixes them can drop the
workaround.

- **Onboarding fails with `AUTH_PROFILE_MIGRATION_REQUIRED`.** AlphaClaw saves
  the model key into the agent's SQLite credential store if it exists, and
  into the legacy `auth-profiles.json` if not; on a fresh volume it never
  exists yet, and OpenClaw refuses to onboard while the legacy file is there.
  kb first has OpenClaw create the store with its own code
  (`katabrain-agent-prepare`).
- **The model's provider plugin is left out of `plugins.allow`**, so the agent
  cannot call its model ("plugin disabled (not in allowlist)").
  `katabrain-agent-finish` allows the plugin of the configured model.
- **The onboarding command line, with the model key and gateway token, is
  written to the container log.** kb recreates the agent container right after
  onboarding, which discards that log; the agent's volume is kept.

## Already running AlphaClaw or OpenClaw?

This guide sets up a new agent. To add the brain to one you already run, see
[integrations/openclaw](../integrations/openclaw/README.md).
