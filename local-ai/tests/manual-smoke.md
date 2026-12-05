# Real-session smoke test (plan step 1.4)

**Automated:** `local-ai/tests/run.sh --session` does all of this by script against the running
llama-server and keeps the practice project plus `smoke-results.md`. Use this page to do it by hand.

What the automated tests can't see: the real UI at the **default** thresholds (27k masking, 28k
post-step, 39k warning, 45k hard), real `@{agent}` edits with approval prompts, and keymaps. One pass takes
about 25–35 minutes. Everything else is covered automatically by `tests/run.sh --live`.

## Before you start

```bash
~/.config/nvim/local-ai/tests/run.sh
```

```bash
~/.config/nvim/local-ai/tests/make-smoke-repo.sh
```

The first command must print `ALL PASSED`. The second creates `~/nvim-local-smoke`:
a small Python package on branch `feat/inventory-improvements` with one failing test and three tasks
in `TASK.md`. Use `--force` to recreate it for a second pass. Quit any open nvim-local first so
the new config loads.

```bash
cd ~/nvim-local-smoke && nvim-local TASK.md
```

Record each result as you go: **P** (pass), **F** (fail, note what happened) or **–** (not reached).

## Walkthrough

| # | Do | Expect | Result |
|---|---|---|---|
| 1 | Watch startup | No "Invalid plugin spec" or other error popup | |
| 2 | `<leader>ac` to open the chat | Winbar: `Local chat` … `gemma` · tokens/53.2k. Input box starts with a `> Context:` block listing 6 tools including `update_plan` | |
| 3 | `:LocalPlan` | Opens `.ai/plans/feat-inventory-improvements.md` (empty, new). `:bd` to close it without saving | |
| 4 | In the chat: `@{agent} Read TASK.md and make a plan for all three tasks. Don't change any code yet.` (Ctrl-S) | Model calls `update_plan` without asking you. `<leader>aP` shows the plan: Goal, Active Decisions, 3 checklist items **all `[ ]`**, Active step, Latest Handoff. Winbar now shows `plan:0/3` | |
| 4b | `Where is reorder_at used? Show me the start of inventory/store.py.` | `grep_search` output is `path:line: text` lines (relative paths, at most 50, a note if there are more). `read_file` output starts `` `inventory/store.py` lines 1-… of N: `` with numbered lines and ends with `[End of file]` or a `Next window: … start_line …, end_line …` line | |
| 5 | `Do task 1. Run the tests before and after.` | Approval prompts for each edit (a diff to accept, shown after the change is prepared, not before) and for `python3 -m unittest` (approve with `g2`, Accept; `g1` is Always accept). Test passes afterwards | |
| 6 | (after step 5) | Plan item 1 becomes `[x]` and Active step moves to 2. If the chat is past 28k tokens, a **post-step rollover** happens: "Context rollover (post-step …)" and a fresh chat opens | |
| 7 | If no rollover happened in 6: `Do task 2.` and approve edits | Tokens cross 39k: winbar count turns **yellow** plus a "soft warning" message. Past 45k after a turn ends: **hard rollover** to a fresh chat | |
| 7b | (any time the winbar passes ~24k) | Possibly a notice "N old tool result(s) sent as placeholders (~… tokens saved; the server re-reads the prompt once)", at most every several tool rounds (a batch must bring the request to ~16k). The next reply starts more slowly once; afterwards the model re-reads files with `read_file` when it needs them, and nothing else changes in the chat. In a long session the notices stop and the winbar climbs to the 28k/45k handoff as usual | |
| 7c | In a terminal: `printf '\033[32m+\033[0m resource "x" "y" {\n' > plan.txt` (or save any coloured command output), then ask `Read plan.txt` | `read_file` shows the plan text without escape codes and a note "[Terminal colour/escape codes removed …]"; never "[Blocked binary/corrupted output …]" | |
| 8 | In the fresh chat: `What's done and what's next?` | Answers from the plan alone: task 1 done, names the right next task, mentions files touched. No re-reading needed | |
| 9 | `<leader>aP` | Latest Handoff describes what actually happened (files, tests), not the original plan text. Under it, a `Facts (auto, …)` line lists the changed files, the commands run and whether they passed, and the steps marked | |
| 10 | `Do task 3.` and, while it's still answering, press `<leader>aH` | "wait for the current turn/tools to finish" warning; nothing breaks | |
| 11 | When it finishes, `<leader>aH` | "running handoff (manual handoff)…" → "Context rollover (manual handoff) -> fresh chat seeded…; handoff written by the model". The old chat gets no new turn: the handoff is a separate small request | |
| 12 | In the fresh chat send `Say OK`, and while it replies press `q` to stop it; then `<leader>aH` | After stopping, a handoff starts straight away (no "already in progress") | |
| 13 | In a plain buffer: `:LocalPlanAttach` | Warning: current buffer is not a CodeCompanion chat | |
| 13b | `<leader>ak` (`:LocalDone`), pick an unfinished step | Picker lists unfinished steps by number; the chosen one becomes `[x]` and Active step moves to the next one. If the chat is past 28k tokens, a post-step rollover starts at once | |
| 13c | In a chat: `Step 3 is finished.` | "Plan: marked step 3 done from your message" appears as soon as you send it (code marks it, not the model). Questions ("is step 3 done?") and negations mark nothing | |
| 14 | In a terminal: `git -C ~/nvim-local-smoke checkout -b other`; then in Neovim `:LocalPlan` | Opens `.ai/plans/other.md`, a different, new plan. Switch back with `git checkout feat/inventory-improvements` | |
| 15 | Check the code: `python3 -m unittest -v` in the practice dir | Tests pass for the tasks marked `[x]`; no task is `[x]` without matching code and tests | |

## Collect the results

Save Neovim's messages, then run the collector:

```vim
:call writefile(split(execute('messages'), "\n"), expand('~/nvim-local-smoke/messages.txt'))
```

```bash
~/.config/nvim/local-ai/tests/collect-smoke.sh
```

It writes `~/nvim-local-smoke/smoke-results.md`: plan files, code changes, test
results, Context Guard messages and recent llama-server errors. Share that file plus your
P/F column to review. If anything failed, note the row number and what you saw.

## Coverage map

| Area | Automated (`run.sh`) | This walkthrough |
|---|---|---|
| Startup has no warnings; 6 tools incl. `update_plan`; commands exist | startup_spec | 1, 2 |
| Plan path per branch, detached HEAD, outside git, sanitizing | plan_store_spec | 3, 14 |
| Sandbox: traversal, absolute, `~`, symlink escape | plan_store_spec | — |
| `update_plan`: sections required, path redirect, no append, mode inference, markdown-tolerant matching | plan_store_spec | 4 |
| `[x]` only with evidence (file edits, a command plus working-tree changes, or your word); negations ignored; refused while the chat's last test command failed | plan_store_spec | 4, 6, 15 |
| Every file edit and command gets its own approval prompt (edits are confirmed as a diff after they're prepared) | session spec | 5 |
| Steps by number; one nudge when you said done but nothing was marked | plan_store_spec | 13c |
| `:LocalDone` marks a step and triggers the post-step rollover | plan_store_spec, live spec | 13b |
| Facts gathered in code: written at every rollover, included in the handoff prompt and the retry message | plan_store_spec, live spec | 9 |
| Handoff written by a separate small request: plan created when there is none, Done/Files/Next saved, fallback on a bad reply, timeout, cancel, server down | handoff_request_spec (fake server) | 9, 11, 12 |
| "Step N is done" in your message marks it in code; questions and negations don't | plan_store_spec | 13c |
| A code edit needs a passing test run after it before `[x]` (projects with tests) | plan_store_spec | 15 |
| Handoff keeps the tools (context block) | live spec | 11 |
| Refuse while streaming, double trigger, stop releases lock | live spec | 10, 12 |
| Hard, post-step and turn-1-guard rollovers (lowered thresholds) | live spec | 6, 7 (default thresholds) |
| Fresh chat continues from the plan | live spec (model check) | 8 |
| Winbar renders; plan progress label appears and updates | startup_spec, plan_store_spec | 4, 6 |
| Winbar colours, approval prompts, keymaps `<leader>ac/aP/ah/ak` | — | 2, 5, 7, 10–13b |
| Real multi-file work and test runs through `@{agent}` | — | 5–7, 15 |

