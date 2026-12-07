# Contributing

## Ground rules

- Pull requests only; `main` becomes the next release. Users run releases,
  and `kb update` moves them from one to the next.
- Every upstream version lives in `versions.env`. Do not hard-code a version or
  digest anywhere else; CI derives them from that file.
- No personal data: no real e-mail addresses, chat or user IDs, domains or
  hostnames of a real deployment. Use `example.com`, `example.test` and
  obviously fake IDs in fixtures. Commit with your GitHub noreply address
  (Settings → Emails → Keep my email addresses private); CI checks commit
  e-mails as well as files and messages.
- Shell is bash with `set -Eeuo pipefail` (or a documented reason not to) and
  must pass `shellcheck`.
- After changing a file in `images/shared/openclaw-workspace`, run
  `scripts/workspace-history.sh > images/shared/openclaw-workspace.history`.
  Releases update a workspace file only where it is a copy kb shipped; the list
  is how they recognise one (CI checks the current versions are on it).

## Upgrading a pin

Gbrain migrations are one-way, and the brain, the agent's thin client and the
terminal clients must run the same release. A pull request that changes
`GBRAIN_VERSION` or `GBRAIN_COMMIT` answers, in its description:

1. **Thin-client dispatch.** Do `capture`, `forget`, `recall <entity>` and
   `recall --query` still route to the remote brain without a local database?
   CI answers this with the KataBrain probes
   (`clients/katabrain-memory/tests/thin-client-probe.test.ts`).
2. **Embedding storage.** Does any migration between the two pins change a
   vector column's type or dimension? Read the migrations, list the ones that
   touch embeddings.
3. **Engine binding.** Does any verb the clients use bind a local engine before
   routing remote?
4. **Boot path.** Did any `gbrain` command or flag the entrypoint uses change
   or disappear? Rehearse against a copy of a real database before release.

A pull request that changes `OPENCLAW_VERSION` regenerates
`images/agent/package-lock.json` (`npm install --package-lock-only` in that
folder), reads OpenClaw's release notes between the two pins for changed
commands, config keys and state, and notes what the gateway migrates on its
first start: those migrations are one-way too. `tests/agent/image.sh` and a
fresh `kb up` on a throwaway instance check the rest.

## Releasing

A release is a tag `vX.Y.Z` on `main`, whose `release.env` says what it is:

```sh
KB_RELEASE=v0.2.0
KB_RELEASE_LABEL=routine      # or attention
KB_RELEASE_NOTE=One line users see before updating.
```

- **routine** only when an unattended nightly update is safe: no new setting,
  no step for the user, no migration worth watching. Anything else is
  **attention**, and `kb update` never applies it unattended.
- A pin never goes back to an older version in a later release.
- Every release keeps `kb update --continue STATE` and `kb update --rollback
  STATE` working with the same meaning: an older release's `kb` hands the
  update over to them.
- Before tagging, rehearse the update from the previous release against a copy
  of a real brain: `kb backup`, `kb update --to vX.Y.Z`, `kb doctor`.
- The release pull request also moves the `--branch` of the clone lines in
  `README.md` and `docs/getting-started.md` to the new tag: new users start on
  a release, and `kb update` takes them forward from there.

Pushing the tag publishes the client layer to GHCR (`release.yml`).

## Testing

Everything CI runs works locally:

```sh
tests/kb/cli.sh                 # kb against stubs of docker, the keychain and the network
tests/kb/agent.sh tests/kb/notify.sh tests/kb/backup.sh
tests/kb/update.sh tests/kb/doctor.sh  # update builds a throwaway git origin with releases
tests/kb/tunnel.sh                     # https://brain.example.test answers from fixture files
tests/kb/libsecret.sh           # Linux only, inside a session with an unlocked GNOME Keyring
tests/kb/compose.sh             # compose.yaml rendered by the real Compose
tests/client/static.sh
tests/gbrain/static.sh
scripts/build-image.sh gbrain katabrain/gbrain:dev && tests/gbrain/image.sh katabrain/gbrain:dev
scripts/build-image.sh client katabrain/client:dev && tests/client/image.sh katabrain/client:dev
```

To try a change end to end without touching the brain you already run, give
the test one its own instance: a separate Compose project, config directory and
set of keychain items, on the next free port.

```sh
export KATABRAIN_INSTANCE=kbtest
./kb setup --brain-only         # use a separate test repository for its knowledge
./kb up
KATABRAIN_CLAUDE_SKILLS_DIR="$(mktemp -d)" ./kb client add claude-code
```

`KATABRAIN_CODEX_SKILLS_DIR` and `KATABRAIN_COPILOT_SKILLS_DIR` do the same for
the other terminals.

`kb client add` refuses to replace a `katabrain-memory` skill it did not
install, so an existing one is safe unless you pass `--force`.
