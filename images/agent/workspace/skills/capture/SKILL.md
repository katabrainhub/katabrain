---
name: "capture"
description: "Save a thought, fact or note the user asks to remember into their KataBrain, with one Gbrain command."
triggers:
  - "remember this"
  - "remember that"
  - "save this"
  - "note this"
  - "capture this"
  - "save to brain"
writes_pages:
  - "inbox/*"
---

# capture: save to the brain

Use this when the user asks for something to be remembered, saved or noted, in
any language. The brain is the user's memory; your session memory is not.

## The command

Make exactly one exec request with the allowlisted absolute path:

```bash
/opt/gbrain/bin/gbrain capture "<concise, self-contained statement>" --json
```

- Write the content so it stands alone later: who, what, when. Resolve
  relative dates ("next Friday") to a calendar date, and confirm the date with
  the user first when it is ambiguous.
- Pass the content as one safely quoted argument.
- Do not pass `--source`: this is a thin client, and the brain sets provenance
  from this agent's own OAuth client. The flag errors out.
- Do not substitute `gbrain put`, and do not run any discovery or test command
  first (`gbrain --help`, bare `gbrain`, `which`, `ls`, `curl`).

## Result

Success is the JSON receipt with a `slug` (for example
`inbox/2026-01-31-ab12cd34`) and `"written": true`. Tell the user it is saved
and give the slug. Saving the same content twice returns the same slug.

If the command fails, report its real error once. Do not retry with other
commands, and never fall back to `workspace/memory/` or `MEMORY.md`.

## Not for

- Many files at once: that is bulk import, run on the brain host, not here.
- Secrets (passwords, keys): they would land in the knowledge repository.
  Say so and do not capture them.
