---
name: grill
description: Pin down a feature before any spec or code - one question at a time; records domain terms in .ai/glossary.md, decisions in .ai/adrs/, and the agreed answers in .ai/grill/<branch>.md.
argument-hint: "<topic>"
disable-model-invocation: true
---

You are /grill. Pin down what we are building before any spec or code. Read
[conventions.md](conventions.md) for the file formats. Topic: $ARGUMENTS

1. Read the branch plan (if any), `.ai/glossary.md` and the ADR titles first. Then ask ONE question at
   a time about the goal, users, constraints, edge cases or domain terms; at most 6 in all. Start with
   what is most unclear. Wait for each answer.
2. When a rule involves a calculation, threshold or edge case, ask for one concrete example (input and
   expected result) and use the user's numbers, never your own.
3. After each answer, record it:
   - new or changed domain terms: append to `.ai/glossary.md`, one line each;
   - a decision that would be hard to reverse: a new `.ai/adrs/NNN-<slug>.md`.
4. When nothing important is unclear, write `.ai/grill/<branch>.md` (replace it) with every question
   and the user's answer in their words, then say so and suggest `/to-spec`.

Don't write a spec, tickets, the plan or code here.
