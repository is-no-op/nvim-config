# Neovim IDE config (macOS)

LazyVim-based setup used as a lightweight VS Code/Cursor replacement:
neo-tree (left) · editor (center) · terminal (bottom) · Claude Code chat (right, via agentic.nvim + ACP).

Two ways to run it, installable separately or together:

- **`nvim`**: the chat pane is Claude Code (needs a Claude account).
- **`nvim-local`**: same layout and keys, but the chat pane talks to a model running on your Mac
  (llama.cpp's `llama-server` with Ministral 3 14B, Apple Silicon only). No account or tokens;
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
   `llama download` (~9 GB, retried on failure) and checks its sha256, unless `--no-models`.

How it runs: the first `nvim-local` window starts `llama-server` on `127.0.0.1:8484` in router mode
(offline: it only loads models already in the cache) with Ministral 3 14B preloaded; the last window
to close stops it. The server's settings (16k context, quantised KV cache, sampling) are in
`local-ai/server/presets.ini`. Server log: `~/.local/state/nvim-local/server.log`.

Overrides, read by the launcher each time it runs (so export them in your shell profile):
`NVIM_LOCAL_PORT` (default 8484) and `NVIM_LOCAL_LLAMA_SERVER` (path to `llama-server`). Windows
using different ports each run their own server, which means memory for two models at once.

Measured on an M3 Pro with 18 GB: Ministral 3 14B (UD-Q4_K_XL, an ~8 GB file) writes ~14 tokens/s.
With a browser and other apps open, expect some swapping while it is loaded. Gemma 4 12B has a
preset in `presets.ini` that is commented out; uncomment it (and re-run `setup-local.sh` to download
it) to make it available to `<leader>am` / `:LocalModel gemma`. Only one model is in memory at a time.

**Tools.** Chats start read-only: the model can read and search files, see the changed files and
diagnostics, and update the plan files in `.ai/` without asking. Type `@{agent}` in a chat (or use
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
| `/review` (`<leader>ar`) | reviews the diff in two separate passes (your standards, the spec) and saves the findings to `.ai/reviews/`; it runs your `.ai/test-command` first, checks the spec item by item, and keeps only findings that quote the diff (or, for something missing, the spec) |
| `/retro` | ranks tooling improvements from this branch's work; saved to `.ai/retros/` |

**Plan and Context Guard.** Each branch has a plan in `.ai/plans/<branch>.md` (goal, decisions,
checklist, current status), attached to new chats automatically and shown in the chat's title bar
(`<leader>aP` opens it, `<leader>ak` marks a step done). A step is only marked `[x]` with evidence (in a project with tests:
the tests passing after the last edit). Because the model has a 16k context, Context Guard watches
each chat's size: when a step is finished past ~8k tokens, or at 12k in any case, it has the model
write a short handoff into the plan and continues in a fresh chat (`<leader>aH` does it by hand); it
warns at 10k. If you
put a test command in `.ai/test-command`, it runs before each handoff so the plan records real
results.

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
| `.ai/plans/`, `.ai/grill/`, `.ai/reviews/`, `.ai/retros/` | per-branch working state, rewritten by code | ignore |
| `.ai/tickets/` | per-branch work items, listed in the plan | ignore (commit if you want ticket history) |
| `.ai/test-command` | the test command nvim-local runs at every handoff | ignore: it runs on your machine without asking, so don't take one from someone else's repo |

```gitignore
# nvim-local working state
.ai/plans/
.ai/grill/
.ai/reviews/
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
| `claude/skills/`, `claude/agents/`, `claude/hooks/`, `claude/conventions.md` | the workflow commands for Claude Code and the shared `.ai/` formats |
| `.github/workflows/fast-suite.yml` | runs the fast suite on every pull request (macOS runner, pinned plugins, no model) |
