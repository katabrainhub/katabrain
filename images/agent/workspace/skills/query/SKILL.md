---
name: "query"
description: "Answer from the user's KataBrain: anything they saved, people, projects, decisions, dates and past conversations. Query before answering, even when you think you know."
triggers:
  - "what do you know about"
  - "do you remember"
  - "did I tell you"
  - "what did I save"
  - "look up"
  - "when is"
---

# query: answer from the brain

Use this whenever the user asks about something they may have saved, in any
language, and whenever a question could be about their knowledge rather than
about you. Query first, then answer from what the brain returns.

## The command

Make exactly one exec request with the allowlisted absolute path:

```bash
/opt/gbrain/bin/gbrain query "<the user's question>" --json
```

For an exact phrase, name or identifier, use search instead:

```bash
/opt/gbrain/bin/gbrain search "<exact terms>" --json
```

Use `get <slug> --json` only for a slug you already have. Never use
`recall --query` or `--budget-tokens`; they refuse on a thin client.

## Answering

- Base the answer on the returned pages and name the slug you used.
- Prefer the newest page when results disagree, and say that they disagree.
- If the brain returns nothing relevant, say you have nothing on it. Do not
  fill the gap from your persona or from general knowledge presented as the
  user's.
- If the command fails, say the brain could not be checked, with the error.
  That is not the same as "nothing found".

Do not run discovery or test commands first (`gbrain --help`, bare `gbrain`,
`which`, `ls`, `curl`).
