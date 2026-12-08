# ADR 0002: The agent is OpenClaw, without AlphaClaw

- Status: accepted (v0.3.0)

## Context

Until v0.3.0 the agent was [AlphaClaw](https://www.npmjs.com/package/@chrysb/alphaclaw),
a wrapper that runs OpenClaw's gateway and adds a setup wizard, a password
dashboard, a watchdog, an hourly Git sync of the workspace, Google Workspace
sign-in and Gmail push. Gbrain's installation guide pointed to it, and in
2026 OpenClaw had no container story of its own.

Three things changed:

- **AlphaClaw pins OpenClaw, and lags it.** Its newest stable release ran
  OpenClaw 2026.10.2 when OpenClaw was at 2026.12.4; fixes KataBrain needed,
  such as realtime Talk breaking the phone's conversation
  ([#171227](https://github.com/openclaw/openclaw/issues/171227)), waited on
  AlphaClaw's next release.
- **kb carried workarounds for it:** a credential store prepared before its
  onboarding, a provider plugin it left out of `plugins.allow`, its log of the
  onboarding command line with the model key, its update button, root-only
  shims, its sync's environment under cron, and a gog keyring whose password
  defaulted to a fixed string.
- **OpenClaw now does the rest itself:** non-interactive onboarding with
  credentials kept as references to the environment, an official image and
  Compose guide, a Control UI that signs a local browser in with a one-time
  link, a bundled `gog` skill.

What KataBrain used of AlphaClaw beyond running the gateway was its onboarding,
its sync and its Google sign-in. Its dashboard extras (file explorer, usage
charts, settings editors) were not part of KataBrain's design.

## Decision

The agent image installs `openclaw` from npm at the pinned version, and the
container runs `openclaw gateway run` as its command, under tini, as the
`agent` user ([ADR 0001](0001-agent-privileges.md)). kb replaces what it used
of AlphaClaw:

- **Onboarding** happens in the container on its first boot
  (`katabrain-agent-onboard`): `openclaw onboard --non-interactive` with the
  model key and gateway token as environment references, the model, and the
  Telegram channel reading its bot token from a Compose secret file. A marker
  makes it resumable until it completes.
- **Every credential is a Compose secret**, from the keychain: the model key,
  the gateway token, the bot and workspace tokens, gog's keyring password
  (generated), and the agent's own keys (`./kb agent keys`, one secret of
  `NAME=value` lines). None is written to the agent's volume.
- **The exec policy** is applied by the entrypoint before the gateway starts,
  on every boot: OpenClaw changes it only while no gateway runs.
- **The workspace sync** is kb's (`katabrain-agent-sync`, hourly from cron):
  it commits `/data/.openclaw` (workspace, skills, `openclaw.json`) and pushes
  it with the workspace token through a private askpass helper. A fresh agent
  builds on the history already in its repository.
- **Google sign-in** is `./kb agent google`: gog's own headless flow, the
  browser's redirect pasted into kb, never into a chat.
- **The dashboard** is OpenClaw's Control UI on the gateway's published port;
  `kb open agent` opens OpenClaw's one-time sign-in link.
- **Supervision** is Docker's: the container restarts when the gateway exits;
  its health check is the gateway's `/healthz`, and `kb doctor` reports
  `/readyz`.

The update to v0.3.0 backs everything up, carries the provider keys from
AlphaClaw's `/data/.env` into the keychain, and starts a fresh agent in place
of the AlphaClaw one. Only the brain carries over; the agent's conversations,
automations, pairings and Google sign-in stay in the backup.

## Consequences

- OpenClaw moves with KataBrain's releases, without waiting on another
  project. An OpenClaw upgrade is a pin and a test pass.
- Gone with AlphaClaw: its watchdog's automatic `openclaw doctor --fix` on a
  crash loop, its file explorer, usage charts and settings editors, its
  Gmail push setup, its Discord and Slack wizards, and its Codex sign-in.
  kb's alerts, `kb doctor`, the Control UI and `./kb openclaw` cover what
  KataBrain needs.
- The gateway listens on the container's network so Docker can publish it on
  the host's loopback, where the phone route also reaches it; it asks for its
  token, and only this machine reaches the port.
- KataBrain owns more of the agent's container: onboarding, the sync and the
  Google sign-in are kb's code, with tests (`tests/agent/sync.sh`,
  `tests/agent/entrypoint.sh`, `tests/kb/agent.sh`).
