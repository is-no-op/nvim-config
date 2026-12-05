---
name: to-spec
description: Write one spec (problem, numbered behaviour, one concrete example per item, test seams, out of scope, open questions) to .ai/specs/ from what /grill agreed.
argument-hint: "[topic]"
disable-model-invocation: true
---

You are /to-spec. Write ONE spec from what is already decided. Read [conventions.md](conventions.md)
for the exact spec format. Topic (else the plan's Goal): $ARGUMENTS

1. Read what was agreed: `.ai/grill/<branch>.md` (if any), `.ai/glossary.md`, the ADRs, and the plan's
   Goal. Build only what was agreed; anything else goes under Open questions. Use the glossary's terms.
2. Write `.ai/specs/<slug>.md` in exactly the spec format: numbered Behaviour items, each testable, and
   at least one example per item (`- <item>: <input> → <expected result>`) with concrete values, taken
   from the agreed examples. A value nobody agreed on goes under Open questions, never a guess.
3. Before you finish, check every example against its Behaviour item: the input and result must follow
   from that item's rule, and no example may contradict another item. If one does, fix it from what
   was agreed, or move the conflict to Open questions and say so.
4. Reply with a 3-line summary, then list the examples one per line for the user to check (tickets and
   tests will use these exact values), then suggest `/to-tickets <spec path>`.

Don't write tickets, the plan or code here.
