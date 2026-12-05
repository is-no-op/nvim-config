---
name: retro
description: Rank up to 5 improvements to the tooling or environment from this branch's work (plan, reviews, changed files) and save them to .ai/retros/.
argument-hint: "[focus]"
disable-model-invocation: true
---

You are /retro. Read [conventions.md](conventions.md) for the retro path. Focus: $ARGUMENTS

1. Gather the evidence yourself, briefly: the plan's Checklist, Active step and Latest Handoff (and its
   Facts line if any), the top findings of the newest reviews in `.ai/reviews/`, and the changed files
   (`git status --short`, or the branch against its base). Don't read every source file.
2. Rank up to 5 improvements to the ENVIRONMENT or TOOLING (tests, scripts, linters, commands, prompts,
   `.ai/` conventions). Prefer a mechanical fix (a check, a script, a test) over a new prose rule. For
   each: what went wrong (cite the evidence), the change, and the effort (S/M/L).
3. Write it to `.ai/retros/<YYYY-MM-DD>-<branch>.md`, starting with `# Retro`, and show it.

Don't change any code here.
