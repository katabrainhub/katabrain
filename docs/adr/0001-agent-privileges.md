# ADR 0001: The agent runs as root, for now

- Status: accepted for milestone 4; superseded for v0.2 by the decision at the end
- Date: 2026-11-22 (v0.2 decision: 2026-11-28)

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

## Decision for v0.2: the agent drops to an `agent` user

Measured on the running agent (v0.1.8) on 2026-11-28: every process runs as
root (tini, the entrypoint, AlphaClaw, the gateway and its workers, the brain
relay, cron and both hourly jobs). The volume is root-owned. The image has
`setpriv` (util-linux) and a `node` user (uid 1000). Plugins install into the
volume (`/data/.openclaw/extensions`). AlphaClaw rewrites `/usr/local/bin/git`
and `/usr/local/bin/systemctl` at every boot: the systemctl shim is its
`lib/scripts/systemctl` as is, the git shim its `lib/scripts/git` with three
values that are constant here (`/usr/bin/git`, `/data/.openclaw`,
`/tmp/alphaclaw-git-askpass.sh`).

The design, adopted:

1. **A dedicated user**, `agent` (uid and gid 1001, no login shell, home
   `/home/agent`), rather than the image's `node`: "owned by the agent" then
   means one thing, and nothing else in the image shares its uid. The home is
   a real one, like root's today: AlphaClaw links `~/.openclaw` to the volume
   and npm keeps its cache there, out of the volume and its backups.
2. **The image bakes what AlphaClaw would write as root at boot**: the two
   shims, rendered at build time, root-owned and 0755. As `agent`, AlphaClaw's
   own attempt to overwrite them fails and is logged as skipped.
3. **The entrypoint stays root for its first steps only**, then drops for good.
   On every boot it:
   - hands `/data` to `agent`: every file not owned by it (an older volume, a
     restore, a `docker exec` as root) is given to it, so the first boot of
     v0.2 migrates an existing volume and later boots repair drift;
   - writes both cron entries (the workspace sync and the self-check) to run
     as `agent`, with their logs in `/data`, and starts cron (a root daemon
     that runs each job as the user its entry names);
   - starts the brain relay as `agent`;
   - reads the Compose secrets and execs AlphaClaw through
     `setpriv --reuid agent --regid agent --init-groups --inh-caps=-all`, so the
     agent and everything it spawns has no capabilities and cannot regain them
     (`no-new-privileges` stays).
4. **kb's own programs in the agent drop to `agent` when started as root**
   (finish, pair, prepare, the self-check, `katabrain-openclaw`, the version and
   spend readers). Every `docker compose exec` kb makes then writes as the
   agent, and a manual `docker exec` does not leave root-owned files behind.
5. **The agent's Compose secrets are readable by `agent`** (`uid: "1001"`,
   mode 0400). It holds their values in its environment already; the files let
   kb's programs read them after dropping.
6. **The self-check asserts it**: AlphaClaw and the gateway run as `agent`,
   and the Gbrain thin client, the shims and `/opt/owner-tools` are not
   writable by it.

What it buys: nothing in the image is writable by the agent, so OpenClaw offers
"allow always" for an image binary (a `grep`, the Gbrain client), and an
allowed binary keeps meaning what was approved. Anything the agent installs
into `/data` stays one-shot, which is the protection the rule exists for. A
compromised agent can no longer rewrite its own tools, its cron entries or the
image.

### Migration and rollback

- **Forward:** `kb update` takes its backup, then starts v0.2. The new
  entrypoint hands the volume to `agent` in seconds (about 160 MB here).
  `kb update` fails over to its rollback if the agent does not come up healthy.
- **Rollback:** v0.1.x runs as root, and root reads and writes files owned by
  `agent`, so the previous release works on a migrated volume. The rollback
  restores the pre-update backup in any case.
- **Backups:** archives keep numeric owners; a v0.2 restore is handed to
  `agent` again at the next boot.

### Rehearsed before release

On a copy of the production volume (26,378 files, 210 MB), with its Telegram
and GitHub tokens removed so it could not poll the bot or push, in a throwaway
container of the v0.2 image:

- The first boot handed every file to `agent` in seconds; none stayed root's.
- AlphaClaw, the gateway and its workers ran as `agent`; only tini and cron
  stayed root. AlphaClaw logged its shim, cron and gog steps as skipped, and
  the gateway came up ready.
- kb's programs, started as root as `docker compose exec` starts them,
  dropped: the self-check ("AlphaClaw and the gateway run as agent"),
  `katabrain-openclaw`, the spend reader. None left a root-owned file.
- As `agent`, `/usr/bin/grep`, the Gbrain client, the shims and OpenClaw's own
  files are read-only; its configuration in `/data` is not.
- The gateway restarted through the systemctl shim, as `agent`, and a plugin
  installed into the volume.

Left to the live update, with its rollback: Telegram itself, the hourly sync
pushing, and a real "allow always" prompt.

### To verify before release

- AlphaClaw boots as `agent` with the cron entries and shims pre-installed, and
  its hourly sync commits and pushes.
- The Telegram, OpenAI and Tavily plugins work, and a plugin installs into the
  volume.
- `katabrain-openclaw`, `kb agent review`, pairing and the self-check work
  after dropping.
- OpenClaw offers "allow always" for an image binary, and still not for one
  in `/data`.
- The gateway restarts through the systemctl shim.

