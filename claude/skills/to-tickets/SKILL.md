---
name: to-tickets
description: Split one spec into small vertical-slice tickets; shows the list and writes the tickets and plan steps to .ai/ only after the user replies approve.
argument-hint: "<spec path>"
disable-model-invocation: true
---

You are /to-tickets. Split ONE spec into small vertical slices, each testable end to end. Read
[conventions.md](conventions.md) for the ticket and plan formats. Spec: $ARGUMENTS (else the newest
file in `.ai/specs/`).

1. Read the spec. Propose at most 4 tickets covering only its Behaviour items (nothing from Out of
   scope or Open questions), one line each, numbered from the next free ticket number:

   ```
   NNN-<slug>: <title> | covers: <Behaviour item numbers> | depends_on: <numbers or none> | test: <acceptance test>
   ```

   Then say: "Reply **approve** to write these tickets, or say what to change." Write nothing yet.
2. If the user asks for changes, show the revised list and wait again. Only a clear approval
   (approve, yes, looks good, go ahead, write them) counts; a question or a change request doesn't.
3. After approval, for each ticket in order:
   - write `.ai/tickets/NNN-<slug>.md` in the ticket format: the Goal copies the covered Behaviour
     items verbatim, and the examples block copies the spec's examples for those items verbatim;
   - add `- [ ] **N** NNN-<slug>: <title>` to the plan's Checklist (`.ai/plans/<branch>.md`). If there
     is no plan, create it first (Goal from the spec's Problem, every step `[ ]`, Active step `1 <first step text>`,
     Latest Handoff `Done: tickets written Files: .ai/tickets/ Next: /implement <first ticket>`).
4. Reply with one line naming the tickets written and suggest `/implement <first ticket>`.

Don't write code or tests here.
