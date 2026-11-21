# Contributing

## Ground rules

- Pull requests only; `main` is what users run.
- Every upstream version lives in `versions.env`. Do not hard-code a version or
  digest anywhere else; CI derives them from that file.
- No personal data: no real e-mail addresses, chat or user IDs, domains or
  hostnames of a real deployment. Use `example.com`, `example.test` and
  obviously fake IDs in fixtures.
- Shell is bash with `set -Eeuo pipefail` (or a documented reason not to) and
  must pass `shellcheck`.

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

A pull request that changes `ALPHACLAW_VERSION` also updates
`OPENCLAW_VERSION` to the version AlphaClaw pins, and notes what the first
boot's `openclaw doctor --fix` migrates: those migrations are one-way too.
