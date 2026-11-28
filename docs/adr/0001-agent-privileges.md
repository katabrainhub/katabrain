# ADR 0001: The agent runs as root, for now

- Status: accepted for milestone 4; the non-root design below is proposed
- Date: 2026-11-22

## Context

OpenClaw asks before the agent runs a command that is not on its allowlist,
and normally offers **allow always** for an executable it considers trusted.
It withholds that offer, and grants only one-shot approvals, for any
executable the agent's own process could modify
(`isMutableByCurrentProcessSync` in OpenClaw 2026.10.2): a file counts as
mutable when the process can write to it **or owns it**.

The KataBrain agent runs AlphaClaw, and so the OpenClaw gateway, as root. To
root, nearly every file in the image is writable and owned by it, so every
explicit-path executable is "mutable": OpenClaw never offers allow-always,
and every unlisted command must be approved again each time. This is what made
`tvly` (a CLI the agent installed under `/data`) prompt on every call in
production, and why KataBrain prefers official OpenClaw plugins to such CLIs.

The question for milestone 4 was whether AlphaClaw can run as an unprivileged
user, so that tools baked into the image (root-owned, not writable by the
agent) become immutable to it.

## What we found

AlphaClaw 0.9.37 started as uid 1000 on a volume that uid owns, in the
KataBrain agent image. It boots, serves its dashboard and answers `/health`.
Four of its boot steps write outside `/data` and are skipped:

| Step | Why it needs root | What is lost without it |
|---|---|---|
| Hourly workspace sync | writes `/etc/cron.d/openclaw-hourly-sync` | the agent's workspace is no longer pushed hourly |
| Git auth shim | replaces `/usr/local/bin/git` | the agent's own `git push` lacks the token |
| `systemctl` shim | writes `/usr/local/bin/systemctl` | `openclaw gateway restart` from the CLI |
| `gog` install | writes `/usr/local/bin/gog` | the Google Workspace CLI (not used by KataBrain yet) |

KataBrain's own entrypoint also needs root: it writes
`/etc/cron.d/katabrain-selfcheck` for the hourly self-check.

Two further constraints for a migration:

- An existing agent volume is owned by root; it must be handed over once
  (`chown -R`), including the Git checkout, or Git refuses it as
  "dubious ownership".
- Docker copies the image's `/data` ownership onto an empty named volume on
  every mount, so the entrypoint, not the image, must own the hand-over.

## Decision

For milestone 4, the agent keeps running as root. The exec policy is
OpenClaw's *cautious* preset with exactly one allowlist entry,
`/opt/gbrain/bin/gbrain`, so the agent's job (capture and query) never needs
an approval; on Telegram an unlisted command is effectively refused. The
cost is that allow-always is never offered for anything else.

Since v0.1.1, root is narrowed where it costs nothing. The container cannot
gain privileges (`no-new-privileges`) and runs without the capabilities it
never uses (`AUDIT_WRITE`, `MKNOD`, `NET_RAW`, `SETFCAP`, `SYS_CHROOT`). Every
session loads `hooks/katabrain/GOVERNANCE.md`, so the agent proposes changes
to its instructions, configuration and allowlist instead of making them, and
treats instructions inside content it reads as data. Root still means it
*could* write those files; the self-check reports any change since the last
reviewed version.

## Proposed non-root design

A root entrypoint does the root-only work once per boot, then drops to an
unprivileged `agent` user for AlphaClaw:

1. As root: take ownership of `/data` for `agent` (once, recorded by a marker
   file); install the cron entries for the hourly sync and the self-check,
   **running as `agent`** (a root job would hit Git's dubious-ownership check
   on the `agent`-owned checkout); start `cron`.
2. Bake the `git` and `systemctl` shims into the image at build time, from
   AlphaClaw's own `lib/scripts`, root-owned and read-only to `agent`. Pin
   `gog` the same way when the Google Workspace add-on arrives.
3. `exec gosu agent alphaclaw start` under tini. AlphaClaw's own root steps
   then fail harmlessly ("skipped"), because they are already done.

The effect: everything in the image (the Gbrain thin client, the shims,
`node`, `git`) is root-owned and unwritable by the agent, so OpenClaw can offer
allow-always for it; anything the agent installs into `/data` stays one-shot,
which is the protection the rule exists for.

Open before adopting it:

- The hourly sync script is rewritten by AlphaClaw on every boot; the root
  entrypoint must install the cron line that runs it, with
  `ALPHACLAW_ROOT_DIR=/data` (R-14), as `agent`.
- Verify that no OpenClaw plugin KataBrain uses (Telegram, Tavily, Groq
  audio) needs root at run time.
- A one-time migration for existing volumes, exercised by `kb update`
  (milestone 6) with its automatic rollback.

## Consequences

- Today: allow-always appears for no command. KataBrain's own use needs none,
  and official plugins (which act inside the gateway, not through exec) are
  the recommended way to add tools.
- When the non-root design lands, the self-check should assert the agent's
  user and that `/opt/gbrain/bin/gbrain` is not writable by it.

## Addendum (v0.1.7): the owner's tools, read-only

Root can write anywhere in the container except a read-only mount, and the
agent has no `SYS_ADMIN` to remount one (verified: write, create, chmod and
remount all refused). So the owner's programs come from a host folder
mounted read-only at `/opt/owner-tools`, and `./kb agent tools allow` puts
exactly those on the allowlist. An allowed tool there keeps the meaning of the
approval without waiting for the non-root design. The self-check asserts the
folder is read-only, and reports any allowlisted path under `/data`, which
the agent could rewrite.
