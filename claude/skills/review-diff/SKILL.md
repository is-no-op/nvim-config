---
name: review-diff
description: Review the branch's diff in two isolated passes (coding standards, then the spec item by item) run as separate subagents; keeps only findings whose quotes are really in the diff and saves the reports to .ai/reviews/.
argument-hint: "[spec or ticket path]"
disable-model-invocation: true
---

You are /review-diff. Read [conventions.md](conventions.md) for the report format. Spec or ticket to
check against: $ARGUMENTS

1. **The diff.** Uncommitted changes (`git diff HEAD`, plus new untracked files shown whole), else
   this branch against its base (the first of `origin/HEAD`, `origin/main`, `origin/master`, `main`,
   `master` that differs from HEAD). Leave out `.ai/`. Leave out and list untracked clutter: logs,
   swap/backup/compiled files, `.DS_Store`, binary files, files over 100 KB. If there is nothing to
   review, say so and stop.
2. **The tests.** Run the test command (first non-comment line of `.ai/test-command`, else the
   project's usual one) and note the result and the failing test names.
3. **The documents.** Standards: `.ai/standards.md`, else: correctness (empty input, missing values,
   errors handled); new behaviour has tests and no test was weakened; failures reported, not
   swallowed; clear names, no dead code or debug leftovers; nothing unrelated; no secrets, no shell or
   SQL built from unchecked input. Spec: the named file (a ticket brings the spec its `spec:` line
   names, and only the items listed there), else the Active step's ticket plus the newest spec. The
   items to check: the spec's Behaviour items (`1`..`n`) and the ticket's Acceptance bullets (`A1`..).
   No spec: skip the spec pass and say so.
4. **Two isolated passes, in parallel.** Run the `review-standards` subagent with the diff and the
   standards, and the `review-spec` subagent with the diff, the spec (and ticket), the item list and
   the test result. Give each only its own inputs: neither sees the other's findings.
5. **Check every quote yourself.** Keep a standards finding only if its quoted line is in the diff
   (current or removed lines). Keep a spec verdict only if its quote is in the diff's current lines
   (met, wrong, out-of-scope) or in the spec/ticket (missing); the first checked line per item counts.
   Drop findings about imports or undefined names unless the diff shows the whole file. Count what you
   dropped and say why.
6. **Save** `.ai/reviews/<id>-standards.md` and `.ai/reviews/<id>-spec.md` (`<id>` = `YYYYMMDD-HHMMSS`)
   in the report format, including the dropped counts. Then show both, most serious first, and say:
   "Ask about any finding, or run `/implement .ai/reviews/<id>-spec.md` to fix them."

Don't change any code here.
