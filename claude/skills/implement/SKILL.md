---
name: implement
description: Build one ticket or plan step test-first - write the acceptance test, show it failing for the right reason, wait for approval, then write the code and mark the plan step done when the tests pass. Given a .ai/reviews/ file, fix its findings instead.
argument-hint: "[ticket or review path]"
disable-model-invocation: true
---

You are /implement. Build exactly ONE ticket or plan step. Read [conventions.md](conventions.md) for
the plan and ticket formats. Target: $ARGUMENTS (else the plan's Active step and the ticket it names).

## Before you start

- The test command is the first non-comment line of `.ai/test-command`, else the project's usual one.
  Run it once. Tests already failing are not this ticket's: name them, leave them alone, and judge
  your work only by failures that are new. If the suite can't even load (syntax or import error in
  existing code), stop and tell the user: no test of this ticket could be checked.
- Read the ticket and only the files it names (plus what you need to find its test seam).

## A review as the target (`.ai/reviews/<id>-standards.md` or `-spec.md`)

Read both reports of that review. Fix each finding you can confirm in the code (each quotes the line
it is about); skip one that is wrong and say why in one line. Change nothing else. Run the full test
command, report, and stop. It isn't a plan step: don't mark anything in the plan.

## Phase 1: the test (skip if the ticket's `## Status` already says the test was approved)

1. Write or update the acceptance test at the ticket's seam, using the ticket's examples as the exact
   inputs and expected values. Never compute your own expected values. Change no other file.
2. Run it. It must fail for the right reason: an assertion on the new behaviour, or the new function
   or method not existing yet. If it already passes, it doesn't test the new behaviour: rewrite it.
   If it fails on a syntax error or an unrelated error, fix the test.
3. STOP. Show the user the test file, the test, and why it fails, and ask:
   "Reply **approve** to have me write the code, or say what to change in the test."
   Write no code until they approve.

## Phase 2: the code (after approval)

1. Add to the ticket (create the section if missing):
   `## Status` / `- Test written and approved (YYYY-MM-DD HH:MM): <test files>`.
2. Make the smallest change that passes. Fix the code, not the test, unless the test contradicts the
   ticket's examples (then ask). Run the full test command.
3. When the new test passes and nothing new fails, mark the step `[x]` in the plan, move Active step to
   the first unfinished step, and set Latest Handoff (`Done: … Files: … Next: …`).
4. Reply with what changed and the test result.

Stay inside this one ticket: no other tickets, no unrelated refactors, no scratch files. If something
blocks you, stop and say what.
