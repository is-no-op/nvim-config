# Fresh-install check (plan step 4.6)

Checks that `setup.sh --local` builds a working `nvim-local` from a clone, for someone who has
never used it: no `~/.config/nvim-local`, no plugins, no model in the cache. Run it in a new macOS
user account, so your own setup stays untouched.

About 45–90 minutes, most of it the ~9 GB model download. Not automated: creating the account takes
an admin password, and the install downloads for real.

## What this can and can't show on a machine you already use

- **Shown:** cloning, linking `~/.config/nvim-local`, the launcher, plugins, language servers,
  parsers, the real model download with its checksum, the first chat, the test suites, and a re-run.
- **Not shown:** installing Homebrew, Xcode's command-line tools and `llama.cpp` from scratch. Those
  are shared by every account on the Mac. Homebrew belongs to the account that installed it, so the
  new account reuses what is already there (`brew bundle --no-upgrade` skips installed packages). A
  truly new Mac would also test those steps.

## Before you start

1. Quit every `nvim-local` window in your own account. Its model server uses port 8484 and about
   8 GB of memory, and the test account would start a second one.
2. Check the free space: at least 15 GB.

   ```bash
   df -h ~
   ```

3. Note which version you are testing (the commit the new account will clone):

   ```bash
   git -C ~/.config/nvim log -1 --format='%h %s'
   ```

## 1. Create the test account

System Settings → Users & Groups → Add User. Type: **Standard**. Any name, for example
`nvimtest`. Then log in to it (Fast User Switching from the menu bar, or log out and in).

Record each result as you go: **P** (pass), **F** (fail, with what happened) or **–** (not reached).

## 2. Install

| # | Do | Expect | Result |
|---|---|---|---|
| 1 | Open Terminal. Run: `eval "$(/opt/homebrew/bin/brew shellenv)" && echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile` | no output | |
| 2 | `git clone <this repo's URL> ~/.config/nvim` (check out the branch or commit you noted, if it isn't the default branch) | a clone in `~/.config/nvim` | |
| 3 | `~/.config/nvim/setup.sh --local 2>&1 \| tee ~/setup-local.log` | ends without `ERROR:`; shows `Using llama.cpp …`, `Setting up …/nvim-local`, `Installing the launcher`, `Installing plugins`, `Model …` with a download, then `verified` | |
| 4 | If step 3 printed `NOTE: …/.local/bin isn't on your PATH`: add the line it suggests to `~/.zshrc`, then open a new Terminal window | `command -v nvim-local` prints a path | |
| 5 | `ls -la ~/.config/nvim-local ~/.config/nvim-local/lua/config` | real folders (`lua/`, `lua/config/`, `plugin/`, `prompts/`) and a real `lazy-lock.json`; the rest are links into `~/.config/nvim` | |
| 6 | `~/.config/nvim/local-ai/tests/run.sh` | `ALL PASSED` | |

## 3. First use

| # | Do | Expect | Result |
|---|---|---|---|
| 7 | `mkdir -p ~/try && cd ~/try && git init -q && nvim-local`, then in a second Terminal window, after about 30 s: `curl -fsS http://127.0.0.1:8484/health` | Neovim opens with no `nvim-local:` message in the terminal; the `curl` prints a status, not an error | |
| 8 | `<leader>ac`, type `Say hello in five words.`, press `Ctrl-S` | a reply from **Local (ministral)**; the title bar shows a token count | |
| 9 | `:LocalModel` | lists only the models in `presets.ini` | |
| 10 | Quit nvim (`:qa`), then run `pgrep -fl llama-server` | nothing listed (the last window stops the server) | |
| 11 | Optional, 10–15 min: start `nvim-local` in another window to bring the server up, then run `~/.config/nvim/local-ai/tests/run.sh --live` | `ALL PASSED` | |

## 4. Re-run (idempotent)

| # | Do | Expect | Result |
|---|---|---|---|
| 12 | `~/.config/nvim/setup.sh --local 2>&1 \| tee ~/setup-local-rerun.log` | no download (`already downloaded; verifying`, then `verified`); nothing replaced except links it reports as relinked; ends without `ERROR:` | |
| 13 | `git -C ~/.config/nvim status --short` | empty (setup leaves the repo's `lazy-lock.json` and other files unchanged) | |

## What to send back

- The results table (P/F/–, with notes on any F).
- `~/setup-local.log` and `~/setup-local-rerun.log`.
- The output of step 6 (and step 11, if run).
- How long step 3 took.

Copy the logs to a shared place such as `/Users/Shared` before you delete the account:

```bash
cp ~/setup-local*.log /Users/Shared/
```

## Clean up

Log out of the test account. In your own account: System Settings → Users & Groups → select the
test account → Delete User → **Delete the home folder**. This frees the ~9 GB model download and
everything else the test created. Nothing outside that home folder was changed (Homebrew packages
were only reused).
