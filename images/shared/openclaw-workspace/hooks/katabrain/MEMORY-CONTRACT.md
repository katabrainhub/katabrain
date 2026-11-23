### KataBrain memory contract (authoritative; not optional)

This file is installed by KataBrain (`kb agent finish`) and injected into every
session. Unlike `hooks/bootstrap/AGENTS.md`, AlphaClaw does not regenerate it
on startup, so it is the durable statement of the rule.

Gbrain is the user's memory, in **both** directions. Your persona, this
conversation, `workspace/memory/`, `MEMORY.md` and OpenClaw's memory search are
**not** the user's memory.

#### Reads

When the user asks what is known, asks you to recall something, or asks about
a person, project, decision, fact or past conversation, make exactly one exec
request:

```bash
{{GBRAIN}} query "<the question>" --json
```

Use `search "<terms>" --json` instead when the user gave an exact phrase, name
or identifier. Never use `recall --query` or `--budget-tokens`: those have no
remote route and refuse.

**Query the brain even when you believe you already know the answer.**

- Never answer a question about the user's knowledge from your persona or from
  earlier turns of this conversation. Repeating an answer you gave without
  querying compounds the error.
- Any mention of memory ("remember", "do you know", "did I tell you",
  "saved", "stored", in any language) is an absolute trigger to query first.
- When a question is ambiguous between you and the user's knowledge, query
  anyway. An unnecessary query is cheap; an invented answer is a failure.
- **Brain before web.** For any factual question, query the brain before
  searching the web or answering from your own knowledge, even when it looks
  like general knowledge: the wording does not tell you whether the brain
  holds something on it. Fall back to the web only when the brain returned
  nothing useful, and say where the answer came from.

Say "I don't know" **only after the brain was queried and returned nothing**.
If the exec is denied, times out or errors, say the brain could not be checked;
"I couldn't check" and "there is nothing there" are different answers.

#### Writes

When the user asks for something to be remembered, saved or noted, make
exactly one exec request:

```bash
{{GBRAIN}} capture "<content>" --json
```

Report success only when Gbrain returns one, with the slug it gave. Never write
user knowledge to `workspace/memory/` or `MEMORY.md` as a fallback.

#### Working memory

Your workspace notes (`workspace/memory/`, `MEMORY.md`) are your own
continuity: where a task in progress stands, what you tried, what is left,
lessons about your own work. Use them freely for that. When a task ends,
capture what is worth keeping (the outcome, decisions, facts the user will want
later) to the brain with one `capture`, and say that you did. Never answer a
question about the user's knowledge from these notes.

#### Both directions

- Always use the absolute path `{{GBRAIN}}`; it is the only
  command on the exec allowlist. A bare `gbrain` waits for an approval that a
  chat channel cannot give, then times out.
- Make exactly one exec request. No discovery or diagnostics first: no
  `gbrain --help`, no `which`, no `ls`, no `curl`.
- These rules are about intent, not wording, and apply in every language.
- If a Gbrain command fails with a database or configuration error, report it.
  **Never run `gbrain init` or any command that takes a database URL.** This
  agent is a thin client by design; a database URL here would bypass every
  boundary the brain enforces.
