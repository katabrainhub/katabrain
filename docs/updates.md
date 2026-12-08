# Updates and health

KataBrain moves in releases of this repository. A release pins every
upstream version together in `versions.env` (Gbrain, OpenClaw, gog,
Postgres), so the brain, the agent and your terminals always run versions that
were tested together. Nothing updates itself behind your back: Gbrain and
OpenClaw only change when the checkout does.

## Update

```sh
./kb update --check   # what is available, with its note; changes nothing
./kb update           # the newest release
```

`kb update` shows the release's note and asks first. Then it:

1. takes a backup ([backups](backups.md)), so the update can be undone;
2. switches this checkout to the release;
3. hands over to the release's own `kb`, which builds and starts everything,
   checks the brain (and the agent) are healthy, and refreshes your
   terminals' skills.

If the release does not start, `kb` puts the previous release back and
restores the backup from step 1, and the morning summary raises it. Gbrain's
database migrations only go forward, so restoring that backup is what makes a
rollback real.

A few rules keep it safe:

- **Forward only.** A checkout newer than the newest release (a development
  checkout of `main`) stays where it is. `./kb update --to vX.Y.Z` picks a
  release by name, including one behind you that pins the same versions.
- **No older pins.** No update, even with `--to`, moves Gbrain or OpenClaw
  back to an older version: their migrations are one-way. Going
  back means `./kb restore` of a backup taken on that release.
- **No local changes.** An update refuses to run over edits to tracked files
  in the checkout; commit or stash them first.

## Routine and attention releases

Every release carries a label in its `release.env`:

- **routine**: nothing for you to do: fixes, patch upgrades, docs.
- **attention**: read the note first: a new setting, a migration worth
  watching, a behaviour change.

To apply routine releases every night (the backup still comes first):

```sh
./kb update schedule 04:30   # launchd on macOS, a systemd timer on Linux
./kb update unschedule
```

Attention releases are never applied unattended: the nightly run records them,
`./kb status` and the morning summary say one is waiting, and you run
`./kb update` when you have read the note.

## Doctor

```sh
./kb doctor         # everything kb can check, in one pass
./kb doctor --fix   # and repair what kb can repair on its own
```

Doctor checks Docker, the settings and secrets, the checkout, every service,
the brain's and agent's self-checks, backups, and your terminals. It also
checks for **drift**, where what runs no longer matches `versions.env`:

- an image other than the one this release builds;
- a Gbrain or OpenClaw version other than the pinned one;
- a gateway that is alive but not ready: a channel, such as Telegram with a
  refused bot token, that cannot connect;
- an official OpenClaw plugin (`@openclaw/*`) at a version other than the
  gateway's. A plugin installed from the agent's UI goes to the newest
  version, which can need a newer gateway than the one pinned; doctor gives
  the command that pins it back.

Each finding comes with its fix. `--fix` applies the ones kb owns: start or
rebuild the services, refresh the terminals' skills, take a backup, prove the
newest backup restores. Then it checks again. Fixes that need you (a token
to rotate, a plugin to pin back) are printed as commands.
