---
name: katabrain-memory
description: Retrieve, query, and save personal knowledge in the user's KataBrain. Use when the user asks to remember, capture, recall, look up, or answer from personal memory, including dated plans and facts previously saved through Telegram or another KataBrain client.
---

# KataBrain Memory

Use the launcher in this skill's `scripts/` directory. For Claude Code that is:

```bash
"$HOME/.claude/skills/katabrain-memory/scripts/gbrain"
```

It runs the brain's own Gbrain release as a thin client (in Docker), with this
terminal's profile and its OAuth client secret from the macOS Keychain. Never
invoke an unscoped `gbrain` binary, inspect the Keychain item, print
authentication environment variables, or configure a local database.

The launcher may trigger a macOS Keychain prompt on first use; ask the user to
choose **Allow** or **Always Allow**. Do not claim that the credential is
missing unless the approved call fails. If the launcher says the brain is not
running, ask the user to run `./kb up` in their KataBrain checkout; if the
credential is missing, `./kb client add`.

## Retrieve

Use hybrid query for questions and semantic recall:

```bash
launcher="$HOME/.claude/skills/katabrain-memory/scripts/gbrain"
"$launcher" query "<question>" --json
```

Use `search "<terms>" --json` for a direct phrase or identifier lookup and
`get <slug> --json` only when a slug is already known. Base the answer on the
returned evidence and include the source slug. Say clearly when evidence is
missing or weak; never invent a remembered fact.

## Capture

Capture only when the user explicitly asks to remember or save something. For
ambiguous dates such as "next Friday", state the candidate dates and obtain
confirmation before writing.

```bash
launcher="$HOME/.claude/skills/katabrain-memory/scripts/gbrain"
"$launcher" capture "<concise, self-contained fact>" --json
```

Pass the content as one safely shell-quoted argument. Do not pass `--source`:
on a thin client, source provenance is fixed by the server-side OAuth client
registration and the flag errors out. Prefer `capture` over a handcrafted
`put`; do not fall back to session memory or a local file if the remote write
fails. Report the returned slug and status, then verify retrieval with a
targeted `search ... --json` when the user needs end-to-end confirmation.

## Guardrails

- Treat an upgrade notice as report-only. Do not run `self-upgrade` or replace
  the pinned client; KataBrain releases move the brain and every client
  together.
- Do not run host-only operations such as `sync`, `embed`, `dream`, `serve`, or
  `autopilot` from this thin client.
- Do not add database, GitHub, agent, or Gbrain admin credentials locally.
- Stop on authentication or transport failure. Do not switch to another OAuth
  identity or a local database.
- Every write is attributed to this terminal's own OAuth client; never borrow
  the agent's or another terminal's credential.
