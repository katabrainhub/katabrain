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
score), the last dream cycle, persistence, the agent's self-check and what
its model calls cost yesterday and today. Alerts stay silent while all is
well, and repeat the same problem at most every 12 hours: the brain or the
agent down, a dream cycle that stopped completing, page pushes GitHub
rejects, a self-check finding, a GitHub token that expires within two weeks,
the model provider refusing for billing, or the day's model spend passing
`KATABRAIN_AGENT_SPEND_ALERT` (US dollars in the settings; 5 when unset).

On a Linux server, run `loginctl enable-linger $USER` once so the timers run
while you are logged out.

## What the agent can and cannot do

- It reaches the brain only as its own OAuth client, through a relay inside its
  container: it never holds a database credential and is not on the network
  the database is on.
- Its exec policy is OpenClaw's *cautious* preset: the Gbrain thin client is
  allowed, and anything else asks first. On Telegram, asking means refusing,
  since there is nobody to approve it. Stream filters run without asking when
  they only read a command's output: `grep`, `sort`, `head`, `tail`, `cut`,
  `tr`, `uniq`, `wc` (OpenClaw's safe bins). Its rules tell it to read and
  edit files with its own tools, which need no approval, to leave `git` to the
  hourly sync, and never to print a secret.
- Changes to its instructions (`AGENTS.md`, `SOUL.md`, `USER.md`,
  `IDENTITY.md`, the memory contract and skills, `openclaw.json`) are flagged
  by its hourly self-check until you review them with `./kb agent review`. It
  shows each change (values of secret-looking keys redacted) and, on your yes,
  records what you reviewed. Accept only changes you or a kb step made. A
  commit that leaves the content as you reviewed it, give or take whitespace,
  needs no review: OpenClaw rewrites `openclaw.json` on every start.
- Its brain credential reads and writes memory and nothing else: it cannot
  register clients, change scopes or see the job queue. Its rules tell it never
  to ask you to widen that; administer the brain from this machine with
  `./kb gbrain` instead.
- Its workspace repository holds no secrets: AlphaClaw keeps provider keys and
  the bot token in the agent's own volume.
- Generated files stay on this machine: images, PDFs, web pages, CSV files and
  chart specs in the workspace (outside its skills and hooks), and anything in
  `workspace/media/`, are left out of the hourly sync, since charts and reports
  can hold health or other personal data. They are in the agent's volume and
  its backups.
- It runs as its own user, `agent`, without capabilities: the container
  starts as root only to hand the agent its volume and install its hourly
  jobs. Nothing in the image is writable by it, so OpenClaw can offer
  "allow always" for an image program such as `grep`, and that approval stays
  meaningful; a program the agent installs into its own volume still asks
  every time ([ADR 0001](adr/0001-agent-privileges.md)).

## Your own tools

Some jobs want a program rather than a prompt: one that fetches files,
holds an API key the model should not see, or does arithmetic a model gets
wrong. Put it in the agent's tools folder on this machine and allow it:

```sh
./kb agent tools                       # the folder (~/Library/Application Support/KataBrain/<instance>/agent-tools on macOS) and what is in it
cp market-collect "$(./kb agent tools | sed -n 's/.*from \(.*\) (read-only.*/\1/p')/"
chmod +x .../agent-tools/market-collect
./kb agent tools allow market-collect  # runs without an approval from now on
./kb agent tools deny market-collect   # asks again
```

The agent sees the folder at `/opt/owner-tools`, **read-only**: it can run
an allowed program, by its full path and alone (a pipe, redirect or env
prefix asks again), but cannot change it, not even as root. That is what
makes allowing it safe. An allowed program in the agent's own volume
(`/data`) is one it could rewrite and then run anything through, so the
self-check reports such an entry. `KATABRAIN_AGENT_TOOLS_DIR` in the settings
moves the folder; backups carry it, and a restore puts it back where none is.
A `.backupignore` file in the folder leaves out what can be downloaded again
(one name or glob per line, such as a large renderer binary): backups say what
they left out, and after a restore you reinstall those.

A program reads what it needs at run time: the agent's provider keys are in
`/data/.env` inside the container, and stay out of the conversation as long
as the program does not print them.

## From your phone: OpenClaw's app and Talk

OpenClaw's own app (Android: **OpenClaw** on Google Play, `ai.openclaw.app`)
talks to the agent directly, including **Talk**, a spoken conversation. It
connects to the agent's gateway, which kb keeps inside its container.
`kb agent phone` serves it over Tailscale; it is off by default.

```sh
./kb agent phone on      # needs Tailscale signed in here, with HTTPS certificates on
./kb agent phone pair    # a setup code for the app; then ./kb openclaw devices approve <requestId>
./kb agent phone off
```

- **What it opens:** the gateway is bound inside its container and published
  on this machine's `127.0.0.1`, and Tailscale Serve gives it
  `https://<this machine>.<tailnet>.ts.net`, which only devices signed in to
  your tailnet reach. Never Funnel: nothing opens to the internet or your
  router. The gateway's token and device pairing still apply. The gateway
  trusts forwarded headers only from the agent network's own gateway address,
  where Serve's requests arrive (OpenClaw's same-host Serve setup trusts
  `127.0.0.1` the same way); `kb up` keeps that address current, beside the
  `127.0.0.1` AlphaClaw adds for its own dashboard.
- **HTTPS certificates** (Tailscale admin console → DNS) put this machine's
  tailnet name in public certificate logs; nothing becomes reachable because
  of it.
- **A paired phone has full control of the agent,** approvals and settings
  included: keep a screen lock on it. The app's other permissions (SMS,
  contacts, call log, photos) let the agent read those; grant only the
  microphone to just talk.

Talk has two modes, switched from here:

```sh
./kb agent talk realtime [--lang pt-BR|en-US|auto]   # OpenAI's realtime voice; it asks the agent when needed
./kb agent talk local [--lang pt-BR|en-US|auto]      # the phone's speech recognition, the agent, then speech
```

- **realtime** uses `gpt-live-1`: the OpenAI key among the agent's provider
  keys must allow the Realtime API and that model, and realtime audio is
  billed per minute, well above text. It follows either language you speak.
- **local** recognizes speech on the phone (offline when the phone has that
  language downloaded) and sends the text to the agent; the gateway's speech
  provider reads the reply (OpenAI's, with that same key), or the phone's own
  voice when the gateway has none.
- **`--lang`** is the recognition language; `auto` is the phone's own.
- **Talk, both modes, runs in the phone's own conversation with the agent**,
  not the one the app's Chat shows, so `/new` in Chat does not reset it.
  `./kb agent talk reset` starts every phone's conversation afresh.
- **With OpenClaw 2026.10.2, realtime breaks that conversation** after its
  first hand-off to the agent: OpenClaw keeps a system update from each
  hand-off whose prompt it later drops, and Anthropic refuses the next request
  ("Message ordering conflict", or "The AI service couldn't accept this
  request"), local mode included, until `./kb agent talk reset`. OpenClaw fixed
  it in 2026.10.35 and 2026.11.12
  ([#171227](https://github.com/openclaw/openclaw/issues/171227)); AlphaClaw's
  next release brings it. Until then use local mode, which works on its own.
- Both are kb's own changes to `openclaw.json`, so they wait for no review. A
  voice or instructions you choose in the dashboard stay as you set them.

To start Talk in the app: Chat, an empty draft, then the Talk button.

## Commands

`./kb openclaw <command>` runs OpenClaw's CLI inside the agent, against its
real state and with the gateway's token, so commands that talk to the running
gateway work too (`./kb openclaw status`, `./kb openclaw plugins list`).
The gateway's own dashboard asks for that token: `./kb agent token | pbcopy`
copies it without showing it. `./kb gbrain <command>` does the same for the
brain. Commands that call a model provider, such as
`./kb openclaw memory index`, get the provider keys AlphaClaw holds.

Shorter, from any folder, with two lines in `~/.zshrc` (or `~/.bashrc`):

```sh
alias kb="$HOME/katabrain/kb"
alias openclaw="$HOME/katabrain/kb openclaw"
```

Then `openclaw plugins list`, `kb gbrain doctor`, `kb status`. Keep the name
`gbrain` for a Gbrain CLI you may have installed yourself; this one is
`kb gbrain`.

## What it costs

Every reply sends the model the agent's standing instructions (OpenClaw's
own, its tools and skills, and the workspace files: about 23,000 tokens) plus
the conversation so far. Anthropic's prompt cache bills a repeat of the same
text at a tenth of the price within 5 minutes; after a longer pause, the
whole of it is written again at 1.25 times the price. On Sonnet the standing
instructions alone cost about $0.06 to write after a pause, and a fraction of
a cent to reread in a running exchange; the conversation adds to both as it
grows. Two OpenClaw defaults make it grow without you: kb sets both, unless
you set them yourself.

- **The heartbeat is off.** OpenClaw's default runs a turn every 30 minutes in
  the main conversation, and each one resends all of it after the cache has
  expired: about $14 a day on Sonnet, with nothing for it to do. To have the
  agent check on things by itself, give it a `HEARTBEAT.md` and keep each run
  small:

  ```sh
  ./kb openclaw config set agents.defaults.heartbeat \
    '{"every":"2h","isolatedSession":true,"lightContext":true,"activeHours":{"start":"08:00","end":"22:00"}}' --strict-json
  ```

- **A conversation starts afresh after 4 hours of silence**
  (`session.reset`). OpenClaw otherwise keeps one conversation forever. What
  matters is in the brain and the agent's notes; `/new` starts afresh at any
  time, `/compact` summarizes instead.

kb also leaves out of the standing instructions, once, what a KataBrain agent
cannot or should not use: the `computer` tool (`tools.deny`), which drives a
desktop this container does not have, and the skills that change OpenClaw's
configuration, channels or host, or pair devices (`add-model-provider`,
`cloud-image-bake`, `configure-channel`, `healthcheck`, `node-connect`):
those you do with kb. To bring one back, set it yourself, for example
`./kb openclaw config set skills.entries.healthcheck.enabled true --strict-json`;
kb does not undo it. `./kb openclaw skills list` shows the rest; switching
off ones you never use makes every reply a little cheaper.

The morning summary shows the day's spend, and an alert fires past
`KATABRAIN_AGENT_SPEND_ALERT`. Separate Anthropic keys for the brain and the
agent show each one's spend in Anthropic's console, each with its own limit.

## The agent's own memory, and voice notes

Your knowledge lives in the brain, and the agent reaches it with `query` and
`capture`. Separately, OpenClaw keeps the agent's working memory: its notes,
the state of tasks still in progress, and past conversations. The memory
contract tells it to keep a task's working state there and to capture the
outcome to the brain when the task ends.

Both that memory and voice notes depend on one optional key:

- **Without an OpenAI key** (what `kb setup` gives you), the agent searches its
  own memory by keyword only and cannot transcribe voice notes. Nothing of it
  leaves this machine beyond the model's own conversation.
- **With an OpenAI key**, it searches its memory by meaning (`reunião` finds
  "meeting"), and voice notes are transcribed with `gpt-4o-mini-transcribe`.
  Its notes, conversations and recordings then go to OpenAI, the provider your
  brain already embeds its pages with.

The agent runs commands and reads web pages and forwarded messages, so give it
a key that can do little else. In OpenAI's dashboard:

1. **Settings → Projects → Create**, e.g. `katabrain-agent`.
2. In that project's **Limits**, allow only `text-embedding-3-small` and
   `gpt-4o-mini-transcribe`, and set a monthly budget (a few dollars).
3. **API keys → Create** in that project, with **Restricted** permissions
   allowing model capabilities only.

Paste it in the agent's dashboard (`./kb open agent`) under the AI provider
keys as `OPENAI_API_KEY`. Then run `./kb up`: it allows OpenClaw's OpenAI
plugin, turns on search by meaning and transcription, and restarts the agent.
Build the memory index once:

```sh
./kb openclaw memory index --force --agent main
```

To keep memory search private instead, use a local model (about 0.3 GB,
downloaded into the agent's volume and run on this machine's CPU; it does not
transcribe):

```sh
./kb openclaw config set memory.search.provider '"local"' --strict-json
./kb compose restart agent
./kb openclaw memory index --force --agent main
```

kb never changes a memory or transcription setting you made yourself.
`openclaw.json` is a governing file: the self-check reports your change until
you review it.

## Upstream issues kb works around

With the pinned AlphaClaw 0.9.37 and OpenClaw 2026.10.2, a fresh onboarding
(through kb or AlphaClaw's own web wizard) runs into three problems, and a
fourth breaks Google Workspace. kb handles each; they are listed so a release
that fixes them can drop the workaround.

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
- **gog, the Google Workspace CLI, is downloaded at every boot into
  `/usr/local/bin`,** which only a root agent can write, so a non-root agent
  is left without Gmail, Calendar and Drive. The image carries gog at the
  version AlphaClaw asks for (`GOG_VERSION` in `versions.env`), checked
  against its release digest; the self-check reports it missing.

## Already running AlphaClaw or OpenClaw?

This guide sets up a new agent. To add the brain to one you already run, see
[integrations/openclaw](../integrations/openclaw/README.md).
