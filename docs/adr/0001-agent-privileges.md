# ADR 0001: The agent runs as its own user

- Status: accepted

## Context

The agent runs commands chosen by a model that reads web pages, emails and
forwarded messages. OpenClaw asks before it runs a command that is not on its
allowlist, and offers **allow always** only for a program the agent's own
process cannot change: an approval for a program the agent could rewrite would
cover whatever it was rewritten into.

So two things must hold. The agent must not be able to change the programs it
runs, its scheduled jobs or its image. And an approval, once given, must keep
meaning what was approved.

## Decision

The OpenClaw gateway and everything it starts run as `agent`
(uid and gid 1001, home `/home/agent`), with no capabilities and no way to
gain any (`setpriv --inh-caps=-all`, `no-new-privileges`).

The container starts as root for the entrypoint's first steps only. On every
boot it:

- gives every file in `/data` that is not the agent's to it (after a restore,
  or a `docker exec` as root);
- installs the cron entries for the hourly workspace sync and the self-check,
  both running as `agent`, and starts cron;
- starts the brain relay as `agent`; as `agent`, onboards OpenClaw on an empty
  volume and applies the cautious exec policy; then execs the gateway as
  `agent`.

kb's programs in the agent (finish, pair, onboard, the sync, the self-check,
`katabrain-openclaw`, `katabrain-gog`, the version and spend readers) switch
to `agent` when
started as root, so `docker compose exec` never leaves a root-owned file. The
agent's Compose secrets are readable by uid 1001; the agent holds their values
in its environment anyway.

Programs the owner writes for the agent come from a folder on the host,
mounted read-only at `/opt/owner-tools` (`./kb agent tools`). Even root cannot
write a read-only mount, and the agent has no `SYS_ADMIN` capability to
remount it.

The self-check asserts all of this:

- the gateway does not run as root;
- the Gbrain thin client, gog, the sync and `katabrain-openclaw` are not
  writable by `agent`;
- `/opt/owner-tools` is read-only;
- no allowlisted program lives under `/data`.

## Consequences

- The programs in the image are read-only to the agent, so OpenClaw offers
  "allow always" for them (`ls`, the Gbrain thin client).
- OpenClaw still never offers it for some commands, by its own rules:
  - `find` and `xargs`, which run other commands;
  - scripts started through an interpreter, `openclaw` itself among them (a
    Node script);
  - `eval`, `source`, `alias` and other commands that carry another
    command.
- A program the agent installs into its own volume stays one-shot, since the
  agent could rewrite it.
- Only tini and the cron daemon run as root.
- A volume with root-owned files, from an older release or a restore, is
  handed to `agent` at the next boot. Moving a volume between releases needs
  nothing else.
