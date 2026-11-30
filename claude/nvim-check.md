# Checking the workflow skills inside `nvim` (plan step 4.12)

**Automated:** `claude/tests/run-nvim-check.sh` does all of this: `nvim` headless with the real
agentic.nvim pane and real Claude Code (over the Agent Client Protocol), in a fresh practice project
with a plan; it approves tool requests the way you would and reads Claude Code's transcript to see
which subagents ran. Uses real Claude Code (a few prompts, ~$1-2). Last run (2026-11-30): 11/11.

Use this page to do it by hand. About 10 minutes.

## Before you start

```bash
~/.config/nvim/local-ai/tests/make-smoke-repo.sh --force ~/nvim-skills-check
```

That creates a practice project on branch `feat/inventory-improvements`. Then give it a plan:

```bash
mkdir -p ~/nvim-skills-check/.ai/plans && printf '# Plan: Check\n\n## Goal\nCheck the skills.\n\n## Active Decisions\n- none\n\n## Checklist\n- [x] **1** first step\n- [ ] **2** second step\n\n## Current Status\n- **Active step:** 2 second step\n- **Latest Handoff:** Done: step 1 Files: none Next: step 2\n' > ~/nvim-skills-check/.ai/plans/feat-inventory-improvements.md
```

```bash
cd ~/nvim-skills-check && nvim TASK.md
```

Record each result: **P** (pass), **F** (fail, with what happened) or **–** (not reached).

| # | Do | Expect | Result |
|---|---|---|---|
| 1 | Look at the chat pane's title bar | it ends with `plan:1/2` | |
| 2 | In the chat, type `/` | the list includes `ask-matt`, `grill`, `to-spec`, `to-tickets`, `implement`, `review-diff`, `retro` | |
| 3 | Send `What is the Active step of this branch's plan? Answer from what you already know, without reading files.` | it answers `2 second step` (the plan hook gave it the plan at session start) | |
| 4 | Send `/ask-matt` | a 2-line `Next: … / Why: …` reply | |
| 5 | `<leader>ak`, pick step 2 | the plan file shows `- [x] **2**`; the title bar shows `plan:2/2` within a few seconds | |
| 6 | `<leader>aP` | the plan file opens | |
| 7 | Change a line in `inventory/store.py`, then send `/review-diff` | two passes run as separate subagents (two tool blocks); it writes `.ai/reviews/<id>-standards.md` and `-spec.md` (the spec pass may be skipped: there is no spec) | |

If 2 fails, the skills still work in the CLI and the app; agentic.nvim doesn't offer them, so type
them in full. If 3 fails, the hook doesn't run under agentic.nvim; `<leader>aP` still opens the plan.

Clean up: `rm -rf ~/nvim-skills-check`.
