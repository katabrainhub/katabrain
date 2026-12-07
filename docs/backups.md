# Backups and restore

Your pages already live in your knowledge repository on GitHub, but a brain is
more than its pages: the database holds the embeddings, the links and facts the
dream cycle extracted (paid for in API calls), every client's registration and
the persistence state; the agent's volume holds its configuration, its exec
policy and its pairing. `kb backup` puts all of it in one file.

## Take one

```sh
./kb backup                       # to ~/Library/Application Support/KataBrain/katabrain/backups
./kb backup --to /Volumes/Backup  # or anywhere else, remembered from then on
./kb backup schedule 03:30        # every night (launchd on macOS, a systemd timer on Linux)
./kb backup list
```

Each backup is a single `.kbbackup` file with:

- the database, dumped live with `pg_dump` (transactional, so consistent);
- the brain's volume (its knowledge checkout, including any commit not yet
  pushed) and the agent's volume, each archived while its container is paused
  for a moment, so nothing is caught mid-write;
- the settings and the secrets: API keys, tokens, the database password, the
  agent's credentials;
- the agent's tools folder, except what its `.backupignore` names
  ([your own tools](telegram-agent.md#your-own-tools)).

The file is encrypted (AES-256, the key derived from a passphrase with
PBKDF2, 600,000 rounds), so it can go to a synced folder or another disk. The
14 newest backups are kept (`KATABRAIN_BACKUP_KEEP` in the settings changes
that). `./kb status` and the morning summary say when the last one ran. An
alert fires when a backup fails, and when two days pass without one.

kb reads and writes the backup directory only through a throwaway container
(the pinned Postgres image, as you, without network). On macOS this matters
for a directory on an external drive: macOS keeps a program that launchd
starts away from the drive until it is granted access. With nobody there to
answer at night, it refuses, and it keeps refusing without asking again.
Docker Desktop already has that access, so the nightly backup, the nightly
update and an update's rollback reach the drive without asking you for
anything.

## Keep the passphrase

The first backup creates the recovery passphrase and keeps it with the other
secrets: your keychain, your keyring, or a file only you can read. On this
machine you never type it. **To restore on another
machine you need it**, so put it in your password manager now:

```sh
./kb backup key
```

It is never rotated: every backup already written needs it. It is not inside
the backups either, since it opens them. `./kb uninstall` keeps it while
backups remain, and `./kb backup key` still prints it afterwards; a new
`./kb setup` on this machine uses it, so `./kb restore` opens those backups.

## Prove a backup restores

```sh
./kb restore --test /path/to/katabrain-katabrain-20260131T033000Z.kbbackup
```

This restores the file into a throwaway brain beside yours, with its own
database and port, no autopilot and a GitHub token that cannot push, then
checks that it starts and holds the same number of pages and clients, that
managed persistence survived, and that the restored knowledge checkout can be
re-stamped (below). Then it removes the throwaway brain. Your brain
is not touched. Run it after the first backup, and now and then.

## Restore

```sh
./kb restore /path/to/backup.kbbackup
./kb up
```

This replaces everything the instance holds now with the backup's content. It
asks first, and it takes a backup of the current state before replacing
anything, so a restore can itself be undone.

Gbrain stamps the knowledge checkout with its directory's identity and refuses
one that changed, which every restored checkout has: each maintenance cycle
would fail with `recovery_required`. The `./kb up` after a restore re-stamps it
(Gbrain's relocated-root self-transfer, for the same brain and path); so does
an update's rollback. `./kb doctor` reports a checkout re-created any other
way, and `./kb doctor --fix` re-stamps it.

Secrets: the ones tied to the restored data (the agent's brain credential) are
put back; the others keep their current value when there is one (a key you
rotated after the backup stays rotated) and are restored where missing.

A backup restores onto the same or a newer Gbrain and OpenClaw release (each
migrates it on start), never onto an older one: `kb restore` refuses, and asks
you to update the checkout first. A backup from before v0.3.0 holds an agent
that ran on AlphaClaw, which this release does not run: its brain and the
agent's own keys are restored, and `./kb up` starts a fresh agent.

### On a new machine

1. Install Docker and clone this repository.
2. `./kb restore /path/to/backup.kbbackup`; it asks for the recovery
   passphrase, then restores the settings, the secrets and the data.
3. `./kb up`.
4. Terminals are not part of a backup: run `./kb client add claude-code` (and
   the others) again, and `./kb client revoke` the old machine's.
