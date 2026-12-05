# Neovim IDE config (macOS)

LazyVim-based setup used as a lightweight VS Code/Cursor replacement:
neo-tree (left) · editor (center) · terminal (bottom) · Claude Code chat (right, via agentic.nvim + ACP).

Two ways to run it, installable separately or together:

- **`nvim`**: the chat pane is Claude Code (needs a Claude account).
- **`nvim-local`**: same layout and keys, but the chat pane talks to a model running on your Mac
  (llama.cpp's `llama-server` with Gemma 4 12B, Apple Silicon only). No account or tokens;
  works offline. See [nvim-local](#nvim-local).

Keys and commands: [docs/cheatsheet.md](docs/cheatsheet.md) (`docs/cheatsheet-view.sh` renders it in a browser).

## New machine

Prerequisites: Homebrew (installing it needs an admin account) and Claude Code.

```bash
xcode-select --install          # if not already installed
git clone <this repo> ~/.config/nvim
~/.config/nvim/setup.sh         # nvim (Claude). Or: --local for nvim-local, --both for both
claude /login                   # if this machine isn't signed in yet (nvim only)
```

| Command | Sets up |
|---|---|
| `setup.sh` / `setup.sh --main` | `nvim` (Claude chat) |
| `setup.sh --local` | `nvim-local` only (runs `setup-local.sh`) |
| `setup.sh --both` | both |
| add `--no-models` | with `--local`/`--both`: skip the ~9 GB model download (re-run later to fetch) |

`setup.sh` (main) is safe to re-run. It:

1. checks for Xcode Command Line Tools and Homebrew;
2. links `~/.config/nvim` to the clone if you cloned elsewhere (never overwrites an existing config);
3. installs tools from `Brewfile` (Neovim stable, ripgrep, fd, lazygit, node, go, Ghostty, a Nerd Font);
4. installs the Claude chat adapter (`@agentclientprotocol/claude-agent-acp`, pinned);
5. installs plugins at the versions in `lazy-lock.json`, then the language servers, tools and
   syntax parsers this config enables, and verifies all of it (`scripts/bootstrap.lua`).
6. links the workflow commands into Claude Code (`~/.claude/skills/`, `~/.claude/agents/`; see below) and
   adds a SessionStart hook to `~/.claude/settings.json` that shows a new session the branch's plan.

Then: use Ghostty, or set Terminal.app's font to "JetBrainsMono Nerd Font" and enable
"Use Option as Meta key". Run `nvim`.

## Where things live

| File | Purpose |
|---|---|
| `lua/config/ide.lua`, `lua/plugins/ide.lua` | 4-pane layout, bottom terminal, quit handling |
| `lua/plugins/agentic.lua` | Claude chat panel (model, keys) |
| `lua/plugins/colorschemes.lua` | colorschemes (default: kanagawa-wave), extra Treesitter parsers |
| `lua/config/options.lua`, `lua/config/autocmds.lua` | heavy pane borders |
| `lazyvim.json` | enabled LazyVim extras (`:LazyExtras`) |
| `lazy-lock.json` | pinned plugin versions; commit it after `:Lazy update` |

Opt out of the layout for one launch: `NVIM_IDE=0 nvim file`. Restore it: `<leader>al`.

## Workflow commands in Claude Code

The same workflow as nvim-local, as Claude Code skills (`claude/skills/`), so a branch can move between
`nvim` and `nvim-local`: both read and write the same `.ai/` files, in the formats in
`claude/conventions.md`. Type them in any Claude Code chat (the `nvim` pane, the CLI or the app); they
only run when you type them.

| Command | Does |
|---|---|
| `/ask-matt [question]` | recommends the single next command |
| `/grill <topic>` | one question at a time; saves terms, decisions and the agreed answers |
| `/to-spec [topic]` | writes a spec with one concrete example per behaviour item, checked against its item |
| `/to-tickets <spec>` | proposes tickets; writes them and the plan steps after you reply `approve` |
| `/implement [ticket or review]` | test first, waits for your approval, then the code; a review file: fixes its findings |
| `/review-diff [spec or ticket]` | two isolated passes (subagents `review-standards`, `review-spec`); keeps only quoted findings |
| `/retro [focus]` | ranks tooling improvements to `.ai/retros/` |

To check them inside `nvim` (the chat pane runs Claude Code through agentic.nvim), run
`claude/tests/run-nvim-check.sh` (real Claude Code, ~$1-2; the steps by hand: `claude/nvim-check.md`).

A new Claude Code session on a branch with a plan (`.ai/plans/<branch>.md`) starts with that plan in
its context (`claude/hooks/plan-context.sh`, a SessionStart hook: read-only, prints nothing when there
is no plan).

`/review-diff` isn't called `/review` because Claude Code's own `/review` (an alias of `/code-review`)
keeps that name. The commands apply in every repo; if you use them in a repo you don't own, add the
working-state paths to your global gitignore (`setup.sh` prints them) so only specs, ADRs and the
glossary can be committed.

## nvim-local

`setup-local.sh` (also run by `setup.sh --local` / `--both`) is safe to re-run. It:

1. checks for an Apple Silicon Mac, Xcode Command Line Tools and Homebrew;
2. installs the `Brewfile` tools plus `local-ai/Brewfile` (llama.cpp, which provides `llama-server`
   and `llama`);
3. builds `~/.config/nvim-local` (Neovim's config for `NVIM_APPNAME=nvim-local`) out of symlinks into this
   repo, so both commands share plugins, keys and layout and `git pull` updates both. Its own
   `lazy-lock.json` is generated from the main one plus `local-ai/lazy-lock.extra.json`, and its
   `prompts/` folder is yours (personal chat prompts, not tracked here). It stops rather than
   overwrite a file you changed;
4. links the `nvim-local` launcher into `~/.local/bin`;
5. installs and verifies plugins, language servers and parsers (same checks as the main setup);
6. downloads each model listed in `local-ai/server/presets.ini` into the Hugging Face cache with
   `llama download` (~10.7 GB, retried on failure) and checks its sha256, unless `--no-models`.

How it runs: the first `nvim-local` window starts `llama-server` on `127.0.0.1:8484` in router mode
(offline: it only loads models already in the cache) with Gemma 4 12B preloaded; the last window
to close stops it. The server's settings (a 72K KV pool shared by two slots, q8_0 KV cache,
sampling) are in `local-ai/server/presets.ini`. The chat keeps slot 0 and its 53K share of the pool;
`/review` passes, the handoff and warm-up run in slot 1, so the chat is never pushed out and re-read. Server log: `~/.local/state/nvim-local/server.log`.

Overrides, read by the launcher each time it runs (so export them in your shell profile):
`NVIM_LOCAL_PORT` (default 8484) and `NVIM_LOCAL_LLAMA_SERVER` (path to `llama-server`). Windows
using different ports each run their own server, which means memory for two models at once.

Model: Gemma 4 12B (Google, Apache 2.0; Unsloth UD-Q6_K_XL, a ~10.7 GB file), the only model. llama.cpp
projects ~12.0 GB of GPU memory (weights + 1.2 GB KV cache for both slots + compute), inside the M3 Pro
18 GB default GPU limit of ~13.6 GB, with no prompt cache in RAM (`tests/memory-gate.sh` checks it fits), so keep other apps light while it is loaded (e.g. Safari with only the tabs you need).
Thinking is off by default; `:LocalThinking on` turns it on for chat, agent work and `/review`. Granite 4.2 8B,
Ministral 3 14B and a smaller Gemma Q6_K are kept as commented-out references in `presets.ini`.

**Tools.** Chats start read-only: the model can read and search files, see the changed files and
diagnostics, look up a Terraform resource's real arguments (`terraform_schema`), and update the plan
files in `.ai/` without asking. After a turn that edits `.tf` files, code runs `terraform fmt -check` and
`terraform validate` and sends errors back to the model (`docs/local-ai-terraform.md`). Go and Rust edits get the
same: `go build`/`go vet` (with the real `go doc` declarations when a name doesn't exist) and `cargo check`
(`docs/local-ai-go-rust-aws.md`). Type `@{agent}` in a chat (or use
`/implement`) when you want it to edit, create or delete files and run commands; each of those waits
for your approval in the chat (`g2` accept, `g1` always accept in this chat, `g3` reject, `gv` view).

**Workflow commands.** Each one opens a fresh chat (`:CodeCompanion /<name> [text]`, or pick it from
`<leader>ap`):

| Command | Does |
|---|---|
| `/ask-matt` | recommends the single next command from the plan, git state and `.ai/` files |
| `/grill` | asks one question at a time to pin down a feature; the agreed answers are saved to `.ai/grill/` |
| `/to-spec` | writes one spec (behaviour, test seams, out of scope) to `.ai/specs/` |
| `/to-tickets` | proposes small tickets from a spec and writes them to `.ai/tickets/` only after you approve; they are added to the plan |
| `/implement` | builds one ticket or plan step test-first, with the edit and command tools; given a `.ai/reviews/` file, fixes its findings |
| `/review` (`<leader>ar`) | reviews the diff in two separate passes (your standards, the spec) and saves the findings to `.ai/reviews/`; it runs your `.ai/test-command` first, checks the spec item by item, and keeps only findings that quote a changed line of the diff (or, for something missing, the spec) and say when the code fails (`when <input or state> -> <wrong result>`, no fix). Terraform and shell findings are then checked with `terraform fmt -check`/`validate` and tflint, conftest and shellcheck when installed, Go with `go vet` (and staticcheck when installed), Rust with `cargo clippy`, IAM policies (JSON, `aws_iam_policy_document`, `jsonencode`) with an offline check in code (offline, nothing installed or initialised), and tagged confirmed (a tool reports that line, about the same thing), flagged (a tool reports that line, about something else), not reproduced (the tools ran and report nothing there; the finding still stands) or not checkable. Shellcheck also runs on every changed shell file, and its warnings on added lines that no finding covers are listed as findings of their own. Each pass is sized by tokens to fit slot 1's reserve (docs shortened first, then the diff by whole files and hunks, most-changed first); what is left out is listed as "not reviewed" in the report and the chat |
| `/retro` | ranks tooling improvements from this branch's work; saved to `.ai/retros/` |
| `/design <question>` | decides one architecture or AWS infrastructure question: an ADR with options, a Mermaid diagram and build steps, saved to `.ai/adrs/` |
| `/design-review [adr]` | checks a design (default: the newest ADR) against a short AWS checklist (the design's own requirements, region-bound services, limits, single points of failure, egress, secrets, access); each finding must quote the design, checked by code; saved to `.ai/design-reviews/` |

**Plan and Context Guard.** Each branch has a plan in `.ai/plans/<branch>.md` (goal, decisions,
checklist, current status), attached to new chats automatically and shown in the chat's title bar
(`<leader>aP` opens it, `<leader>ak` marks a step done). A step is only marked `[x]` with evidence (in a project with tests:
the tests passing after the last edit). Long chats with lots of tool output lose accuracy, so Context Guard
watches each chat's size: when a step is finished past ~28k tokens, or at 45k in any case, it has the model
write a short handoff into the plan and continues in a fresh chat (`<leader>aH` does it by hand); it
warns at 39k. The thresholds live with the model in `local-ai/config/lua/local_ai/codecompanion.lua`
(`MODELS[...].guard`) and are checked against `ctx-size` at startup. If you
put a test command in `.ai/test-command`, it runs before each handoff so the plan records real
results.

**Tool output is kept small.** `read_file` returns 150-line windows with line numbers (1-based, the same
as `grep_search` and `terraform validate`), and each window ends with the exact `start_line`/`end_line`
of the next one; a line too long for one window (minified JSON, say) is read in parts with `start_col`, and
the window names the next part. Terminal colour codes, e.g. in a saved coloured `terraform plan`, are
removed rather than the file being refused as binary. `grep_search` returns `path:line: text` per match
(the text trimmed, at most 50 matches and 20 per file, with a note when there are more; a match deep in a
long line shows its `[col N]`; a search that times out says its results are incomplete). One tool result
is capped at 8,000 tokens.
Context Guard counts with the server's own token numbers where it has them, and estimates the rest from
what the text is made of (words, digits, punctuation, whitespace, base64 or hash blobs), weighted to match
Gemma's tokenizer: 1.0–1.17× the real count on every sample measured, where flat characters-per-token
ratios were off by 0.6–2.3×. Once a request passes ~27k tokens, older tool
results are sent to the model as one-line placeholders (`[read_file main.tf lines 1-150: elided … Call
read_file again if you need it.]`): results from before the last 2 tool rounds or 2 of your turns, and
reads superseded by a later read of the same lines. This happens in rare batches, because the server
re-reads the whole prompt each time (a notice says so): a batch only runs if it gets the request down to
~12k, and when it can't, nothing is masked and Context Guard hands off at its usual limits. The chat buffer and the plan's checks still see
everything. Each request's estimate and the server's count are logged to
`~/.local/state/nvim-local/local-ai/token-calibration.jsonl` (`NVIM_LOCAL_TOKEN_LOG=off` turns it off).

What to expect: the model handles one-step work reliably (look something up, make a requested edit
and verify it, fix one failing test). In automated runs of the whole workflow on a small practice
project, the code-side steps (saved files, plan updates, approvals, context limits) held every time,
but the model's own code and tests were right in about 7–10 of 13 checks. Review what it writes;
for multi-step debugging and architecture work, use `nvim` with Claude.

**Project files (`.ai/`).** nvim-local keeps its working files in a `.ai/` folder at the project
root. What to commit:

| Path | What it is | Git |
|---|---|---|
| `.ai/glossary.md`, `.ai/adrs/`, `.ai/specs/` | domain terms, decisions, specs: lasting project knowledge | commit |
| `.ai/standards.md` | your review standards for `/review` (optional) | commit |
| `.ai/plans/`, `.ai/grill/`, `.ai/reviews/`, `.ai/design-reviews/`, `.ai/retros/` | per-branch working state, rewritten by code | ignore |
| `.ai/tickets/` | per-branch work items, listed in the plan | ignore (commit if you want ticket history) |
| `.ai/test-command` | the test command nvim-local runs at every handoff | ignore: it runs on your machine without asking, so don't take one from someone else's repo |

```gitignore
# nvim-local working state
.ai/plans/
.ai/grill/
.ai/reviews/
.ai/design-reviews/
.ai/retros/
.ai/test-command
# remove the next line to keep ticket history in git
.ai/tickets/
```

| File | Purpose |
|---|---|
| `local-ai/bin/nvim-local` | launcher: starts/stops `llama-server`, runs `nvim` with `NVIM_APPNAME=nvim-local` |
| `local-ai/server/presets.ini` | the models and server settings (context size, KV cache, sampling) |
| `local-ai/config/lua/local_ai/codecompanion.lua` | chat pane: models, tools, keys, commands; turns off the Claude plugins |
| `local-ai/config/lua/local_ai/lib/` | the plan store, Context Guard, workflow commands and `/review` |
| `local-ai/config/{plugin,lua/config}/codecompanion_guardrails.lua` | safety rules and output caps for the chat's file and shell tools |
| `local-ai/config/lua/config/{lazy,ide}.lua` | load the main config with the local chat pane swapped in |
| `local-ai/tests/run.sh` | tests: fast suite (no model); `--live`, `--session` and `--workflow` use the real model |
| `local-ai/tests/review-precision.sh` | `/review`'s false-alarm and miss rates on a seeded set of correct and buggy diffs (`tests/review_seeds.lua`); real model, or `--fake` for a self-test |
| `claude/skills/`, `claude/agents/`, `claude/hooks/`, `claude/conventions.md` | the workflow commands for Claude Code and the shared `.ai/` formats |
| `.github/workflows/fast-suite.yml` | runs the fast suite on every pull request (macOS runner, pinned plugins, no model) |
