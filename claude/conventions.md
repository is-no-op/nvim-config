# .ai/ conventions (shared with nvim-local)

These formats are what nvim-local's code reads and writes, so a branch can move between `nvim`
(Claude Code) and `nvim-local`. Keep them exact: headings, field names and line shapes are parsed.

## Where things live (project root = the git top level, else the current folder)

| Path | What | Git |
|---|---|---|
| `.ai/glossary.md` | domain terms, one line each: `- **Term**: meaning` | commit |
| `.ai/adrs/NNN-<slug>.md` | decisions that are hard to reverse | commit |
| `.ai/specs/<slug>.md` | specs | commit |
| `.ai/standards.md` | review standards (optional) | commit |
| `.ai/plans/<branch>.md` | the branch's plan | ignore |
| `.ai/tickets/NNN-<slug>.md` | tickets | ignore (or commit) |
| `.ai/grill/<branch>.md` | what /grill agreed | ignore |
| `.ai/reviews/<id>-standards.md`, `<id>-spec.md` | review reports | ignore |
| `.ai/retros/<YYYY-MM-DD>-<branch>.md` | retros | ignore |
| `.ai/test-command` | the project's test command (first non-comment line) | ignore |

`<branch>` in file names: the current branch (`git rev-parse --abbrev-ref HEAD`) with `/`, `\`, `:`
and spaces turned into `-`, any other character outside `A-Z a-z 0-9 - _ .` turned into `-`,
repeated `-` collapsed, and leading/trailing `.` or `-` removed (`feat/foo` → `feat-foo`). On a
detached HEAD: `detached-<short sha>`. Outside git, the plan is `.ai/plan.md`.

`NNN`: three digits, the next free number in that folder (highest existing + 1, starting at `001`).
`<slug>`: lowercase words joined by `-`.

## Plan (`.ai/plans/<branch>.md`)

```markdown
# Plan: <short title>

## Goal
<1-2 sentences>

## Active Decisions
- <constraint or decision>

## Checklist
- [ ] **1** 001-<slug>: <title>
- [ ] **2** <a step without a ticket>

## Current Status
- **Active step:** 1 001-<slug>: <title>
- **Latest Handoff:** Done: <what was done> Files: <files touched> Next: <the next action>
```

- A checklist line is exactly `- [ ] **N** <text>` (`- [x] **N** <text>` when done). A step for a
  ticket starts its text with the ticket's file name without `.md`.
- A new plan starts with every step `[ ]`. Mark a step `[x]` only when its work is finished and, in a
  project with tests, the tests passed after the last code change, or the user said it is done.
  Never uncheck a finished step.
- **Active step** names the first unfinished step (`N <text>`), or `all steps done`.
- **Latest Handoff** is one line: `Done: … Files: … Next: …`.
- nvim-local may add a `- **Facts (auto, …):**` line under Latest Handoff; leave it alone.

## Spec (`.ai/specs/<slug>.md`)

```markdown
# Spec: <title>

## Problem
## Behaviour
1. <testable behaviour>
2. ...
## Examples
- 1: <input> → <expected result>
- 2: <input> → <expected result>
## Test seams
## Out of scope
## Open questions
```

- At least one example per Behaviour item, one line each, starting with the item's number, with
  concrete values. A value nobody agreed on goes under Open questions, never a guess.
- Every example must agree with its Behaviour item. If one contradicts it, say so under Open
  questions instead of writing both.

## Ticket (`.ai/tickets/NNN-<slug>.md`)

```markdown
# NNN: <title>
depends_on: [<NNN>, ...]
spec: .ai/specs/<slug>.md (items 2, 3)

## Goal
<title>.

The spec's words for this ticket (.ai/specs/<slug>.md):
- 2. <Behaviour item 2, copied verbatim>
- 3. <Behaviour item 3, copied verbatim>

## Acceptance
- <the acceptance test: name and what it checks>

Examples from the spec (use these exact values in the tests):
- Spec item 2: <the spec's example for item 2, verbatim>

## Files
- (to be decided by /implement)
```

- `depends_on: []` when there are none. `spec:` names the Behaviour items the ticket covers.
- Once its test is approved, /implement adds:

  ```markdown
  ## Status
  - Test written and approved (YYYY-MM-DD HH:MM): <test file>, <test file>
  ```

## Grill record (`.ai/grill/<branch>.md`)

```markdown
# Grill: <topic>

Agreed with the user in /grill (YYYY-MM-DD HH:MM):

- **Q:** <question>
  **A:** <the user's answer, in their words>
```

## ADR (`.ai/adrs/NNN-<slug>.md`)

```markdown
# ADR <n>: <title>
## Context
## Decision
## Consequences
```

## Review report (`.ai/reviews/<id>-standards.md`, `<id>-spec.md`; `<id>` = `YYYYMMDD-HHMMSS`)

```markdown
# Review <id>: standards
Diff: <uncommitted changes | this branch against <base>> (<n> file(s): <files>)
Standards: <.ai/standards.md | built-in>
Tests: <command> <passing | failing (...)>

- [high|medium|low] <file>:<line> | "<line quoted from the diff>" | <problem> -> <fix>
```

The spec report lists findings per item, then `(<m> of <n> items met)`:

```markdown
- [high] <item>. <item text>: wrong. The diff has "<quoted line>" (<what the spec says>)
- [medium] <item>. <item text>: missing. Spec/ticket: "<the spec's words>"
(<m> of <n> items met)
```

## Retro (`.ai/retros/<YYYY-MM-DD>-<branch>.md`)

Starts with `# Retro`; up to 5 ranked improvements to the tooling or environment, each with what
went wrong (cite the evidence), the change, and the effort (S/M/L).
