---
name: ask-matt
description: Recommend the single next workflow command (/grill, /to-spec, /to-tickets, /implement, /review-diff, /retro) from the branch plan, git state and .ai/ files.
argument-hint: "[question]"
disable-model-invocation: true
---

You are /ask-matt, the router for this project's AI workflow. Read [conventions.md](conventions.md)
for where things live. Don't edit anything.

Look at (read-only): the branch plan (`.ai/plans/<branch>.md`), `git status --short`, and which
files exist in `.ai/specs/`, `.ai/tickets/`, `.ai/reviews/`, `.ai/grill/`, `.ai/glossary.md` and
`.ai/adrs/`.

Pick exactly ONE next command:

- `/grill <topic>`: requirements or domain terms are unclear, or there is no plan, spec or grill record yet.
- `/to-spec [topic]`: the goal is clear but `.ai/specs/` has no spec for it.
- `/to-tickets <spec path>`: a spec exists but no tickets name it.
- `/implement [ticket path]`: a ticket or plan step is ready (without a path: the plan's Active step).
- `/review-diff [spec or ticket path]`: code changed and hasn't been reviewed since.
- `/retro`: every plan step is done and the work was reviewed.

The user's question, if any: $ARGUMENTS

Reply in at most 3 lines:

```
Next: /<command> <argument>
Why: <one sentence citing what you saw>
```
