#!/bin/bash
# macOS setup for this Neovim config. Safe to re-run.
#
#   git clone <this repo> ~/.config/nvim && ~/.config/nvim/setup.sh [--main | --local | --both] [--no-models]
#
#   --main   (default) `nvim`: the IDE layout with the Claude Code chat pane
#   --local  `nvim-local`: the same layout with a local model (llama.cpp, Apple Silicon) -> setup-local.sh
#   --both   both of the above
#   --no-models  with --local/--both: skip the ~9 GB model download
#
# Cloning somewhere else also works: the script symlinks ~/.config/nvim to the clone.
# It never overwrites or deletes an existing config.
# Testing only: SETUP_SKIP_PACKAGES=1 skips the Homebrew and npm installs.
set -eu -o pipefail

MODE=main
LOCAL_OPTS=""
for arg in "$@"; do
	case "$arg" in
	--main) MODE=main ;;
	--local) MODE=local ;;
	--both) MODE=both ;;
	--no-models) LOCAL_OPTS="--no-models" ;;
	-h | --help)
		awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
		exit 0
		;;
	*)
		printf 'Unknown option: %s (see --help)\n' "$arg" >&2
		exit 2
		;;
	esac
done
if [ -n "$LOCAL_OPTS" ] && [ "$MODE" = main ]; then
	printf -- '--no-models only applies with --local or --both\n' >&2
	exit 2
fi

ACP_PKG="@agentclientprotocol/claude-agent-acp"
ACP_VERSION="0.98.0"

say() { printf '\n==> %s\n' "$*"; }
die() {
	printf '\nERROR: %s\n' "$*" >&2
	exit 1
}

unset NVIM_APPNAME # nvim would otherwise look for its config under a different name
REPO_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)"
case "${XDG_CONFIG_HOME:-/}" in
/*) ;;
*) die "XDG_CONFIG_HOME must be an absolute path (got '$XDG_CONFIG_HOME')." ;;
esac
TARGET="${XDG_CONFIG_HOME:-$HOME/.config}/nvim"

if [ "$MODE" != main ] && [ "$(uname -m)" != arm64 ]; then
	die "nvim-local (--$MODE) needs an Apple Silicon Mac (the model runs on its GPU through Metal). Use --main here."
fi
if [ "$MODE" = local ]; then
	# shellcheck disable=SC2086 # LOCAL_OPTS is empty or a single flag
	exec "$REPO_DIR/setup-local.sh" $LOCAL_OPTS
fi

# --- 1. Preflight -----------------------------------------------------------------------------
[ "$(uname -s)" = "Darwin" ] || die "This setup is for macOS only."

if ! xcode-select -p >/dev/null 2>&1; then
	xcode-select --install >/dev/null 2>&1 || true
	die "Xcode Command Line Tools are required. Finish the installer window that just opened, then re-run this script."
fi

if ! command -v brew >/dev/null 2>&1; then
	for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
		if [ -x "$b" ]; then
			eval "$("$b" shellenv)"
			break
		fi
	done
fi
command -v brew >/dev/null 2>&1 || die "Homebrew is required: see https://brew.sh (installing Homebrew needs an admin account)."

# --- 2. Put the config where Neovim looks for it ----------------------------------------------
if [ -L "$TARGET" ] || [ -e "$TARGET" ]; then
	current="$(cd "$TARGET" 2>/dev/null && pwd -P || true)"
	if [ "$current" != "$REPO_DIR" ]; then
		die "$TARGET already exists and is not this repo. Move it aside first, e.g.:
  mv \"$TARGET\" \"$TARGET.bak\"
then re-run this script."
	fi
	say "Config location OK: $TARGET"
else
	mkdir -p "$(dirname "$TARGET")"
	ln -s "$REPO_DIR" "$TARGET"
	say "Linked $TARGET -> $REPO_DIR"
fi

# --- 3. Tools ---------------------------------------------------------------------------------
if [ "${SETUP_SKIP_PACKAGES:-0}" = "1" ]; then
	say "Skipping Homebrew and npm packages (SETUP_SKIP_PACKAGES=1)"
else
	say "Installing Homebrew packages from Brewfile (already-installed ones are left as they are)"
	brew bundle --no-upgrade --file="$REPO_DIR/Brewfile"

	# Installing a formula can upgrade a shared library and break another Node you already had
	# (e.g. node@24 losing libsimdjson). The Claude chat adapter runs on whichever `node` is first
	# on PATH, so check it actually runs before going further.
	if ! node -e 'process.exit(0)' >/dev/null 2>&1 || ! npm --version >/dev/null 2>&1; then
		node_path="$(command -v node || true)"
		node_real="$(readlink -f "$node_path" 2>/dev/null || printf '%s' "$node_path")"
		formula="$(printf '%s' "$node_real" | sed -n 's#.*/Cellar/\([^/]*\)/.*#\1#p')"
		die "The 'node' first on your PATH ($node_path) doesn't run, usually because Homebrew upgraded
  a library it depends on. Fix it, then re-run this script:
    brew upgrade ${formula:-<the formula that provides it>}    (or: brew reinstall ${formula:-...})"
	fi

	say "Installing the Claude chat adapter ($ACP_PKG@$ACP_VERSION)"
	acp_json="$(npm ls -g --depth=0 --json "$ACP_PKG" 2>/dev/null || true)"
	if printf '%s' "$acp_json" | grep -qF "\"version\": \"$ACP_VERSION\""; then
		echo "Already installed."
	else
		npm install -g "$ACP_PKG@$ACP_VERSION"
	fi
	command -v claude-agent-acp >/dev/null 2>&1 ||
		die "claude-agent-acp isn't on PATH after installing it (npm global bin: $(npm prefix -g)/bin)."
fi

# --- 4. Plugins, language servers, syntax parsers ---------------------------------------------
NVIM="$(brew --prefix)/bin/nvim"
if [ ! -x "$NVIM" ]; then
	NVIM="$(command -v nvim || true)"
fi
[ -n "$NVIM" ] && [ -x "$NVIM" ] || die "Neovim not found (it should come from the Brewfile)."
say "Using $("$NVIM" --version | head -1) at $NVIM"

# lazy.nvim rewrites lazy-lock.json while installing (on a fresh machine it first installs some
# plugins at their latest commit). Keep a pristine copy, restore from it, verify against it, and
# always put it back so the repo's pinned versions never change.
LOCK="$REPO_DIR/lazy-lock.json"
SNAPSHOT="$(mktemp -t lazy-lock)"
cp "$LOCK" "$SNAPSHOT"
trap 'cp "$SNAPSHOT" "$LOCK"; rm -f "$SNAPSHOT"' EXIT

say "Installing plugins"
NVIM_IDE=0 "$NVIM" --headless +qa || die "Neovim failed to start while installing plugins (network?)."
cp "$SNAPSHOT" "$LOCK"

say "Switching plugins to the versions pinned in lazy-lock.json"
NVIM_IDE=0 "$NVIM" --headless "+Lazy! restore" +qa || die "Neovim failed while restoring plugin versions."
cp "$SNAPSHOT" "$LOCK"

say "Installing language servers, tools and syntax parsers (the first run takes a few minutes)"
NVIM_IDE=0 BOOTSTRAP="$REPO_DIR/scripts/bootstrap.lua" LOCK_SNAPSHOT="$SNAPSHOT" \
	"$NVIM" --headless "+lua dofile(os.getenv('BOOTSTRAP'))" "+cquit 3" ||
	die "Some components did not install or verify (see above). Re-running this script usually fixes network hiccups."

# --- 4b. Claude Code skills -------------------------------------------------------------------
# /ask-matt, /grill, /to-spec, /to-tickets, /implement, /review-diff, /retro and the two review
# subagents, linked into Claude Code's user folders so every session has them (they only run when
# you type them). Same rules as nvim-local's links: a link of ours is re-pointed; anything else in
# the way stops the script.
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
claude_link() {
	local dest="$1" src="$2" target rel
	[ -e "$src" ] || return 0 # an empty glob
	rel="${src#"$REPO_DIR"/}"
	if [ -L "$dest" ]; then
		target="$(readlink "$dest")"
		[ "$target" = "$src" ] && return 0
		case "$target" in
		"$REPO_DIR"/* | */"$rel") ln -sfn "$src" "$dest" || die "Couldn't relink $dest." ; echo "  relinked $dest" ;;
		*) die "$dest is a symlink to $target, which isn't part of this repo. Move it aside and re-run this script." ;;
		esac
	elif [ -e "$dest" ]; then
		die "$dest already exists and isn't a link to this repo. Move it aside (e.g. mv \"$dest\" \"$dest.bak\") and re-run this script."
	else
		ln -s "$src" "$dest" || die "Couldn't link $dest."
		echo "  linked $dest"
	fi
}
say "Linking the Claude Code skills into $CLAUDE_DIR"
mkdir -p "$CLAUDE_DIR/skills" "$CLAUDE_DIR/agents"
for skill in "$REPO_DIR"/claude/skills/*/; do
	skill="${skill%/}"
	claude_link "$CLAUDE_DIR/skills/$(basename "$skill")" "$skill"
done
for agent in "$REPO_DIR"/claude/agents/*.md; do
	claude_link "$CLAUDE_DIR/agents/$(basename "$agent")" "$agent"
done

# The SessionStart hook that shows a new session the branch's plan (.ai/plans/<branch>.md), added to
# Claude Code's settings.json. Only that one entry is added or re-pointed (an entry from an older clone
# of this repo); everything else in the file is kept. A file that isn't valid JSON is left alone.
say "Adding the plan hook to $CLAUDE_DIR/settings.json"
python3 -I - "$CLAUDE_DIR/settings.json" "$REPO_DIR/claude/hooks/plan-context.sh" <<'PY' || die "Couldn't update $CLAUDE_DIR/settings.json (see above); it was left as it was."
import json, os, shlex, shutil, sys, tempfile, time
path, script = sys.argv[1], sys.argv[2]
if os.path.islink(path) and not os.path.exists(path):
    sys.exit("  %s is a link to a file that doesn't exist; fix it, then re-run this script." % path)
real = os.path.realpath(path)
settings = {}
if os.path.exists(real):
    try:
        with open(real, encoding="utf-8") as f:
            settings = json.load(f)
    except ValueError as e:
        sys.exit("  %s isn't valid JSON (%s); fix it, then re-run this script." % (path, e))
    if not isinstance(settings, dict):
        sys.exit("  %s doesn't hold a JSON object; fix it, then re-run this script." % path)
# /bin/sh: the hook then doesn't depend on the script's execute bit.
command = "/bin/sh " + shlex.quote(script)
hooks = settings.setdefault("hooks", {})
if not isinstance(hooks, dict) or not isinstance(hooks.setdefault("SessionStart", []), list):
    sys.exit("  %s has an unexpected \"hooks\" shape; add the hook by hand: %s" % (path, command))
ours = []
for group in hooks["SessionStart"]:
    inner = group.get("hooks") if isinstance(group, dict) else None
    for h in inner if isinstance(inner, list) else []:
        if isinstance(h, dict) and str(h.get("command", "")).strip("'\"").endswith("/claude/hooks/plan-context.sh"):
            ours.append(h)
if ours and all(h.get("command") == command for h in ours):
    print("  already there")
    sys.exit(0)
if ours:
    for h in ours:
        h["command"] = command
    print("  re-pointed the hook to " + script)
else:
    hooks["SessionStart"].append({"hooks": [{"type": "command", "command": command, "timeout": 10}]})
    print("  added " + script)
os.makedirs(os.path.dirname(real), exist_ok=True)
if os.path.exists(real):
    backup = real + ".bak-" + time.strftime("%Y%m%d-%H%M%S")
    shutil.copy2(real, backup)  # keeps the file's permissions: settings may hold keys
    print("  backup: " + backup)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(real), prefix=".settings.")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(settings, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.chmod(tmp, (os.stat(real).st_mode & 0o777) if os.path.exists(real) else 0o600)
os.replace(tmp, real)
PY

# --- 5. nvim-local (--both) -------------------------------------------------------------------
if [ "$MODE" = both ]; then
	cp "$SNAPSHOT" "$LOCK" # setup-local.sh derives nvim-local's pins from this file
	say "Main setup finished; now setting up nvim-local"
	# shellcheck disable=SC2086
	"$REPO_DIR/setup-local.sh" $LOCAL_OPTS
fi

# --- 6. Manual steps --------------------------------------------------------------------------
if command -v claude >/dev/null 2>&1; then
	claude_step="Run 'claude /login' if this machine isn't signed in to Claude Code yet."
else
	claude_step="Install Claude Code, then run 'claude /login'."
fi

run_cmd="nvim"
if [ "$MODE" = both ]; then
	run_cmd="nvim (or nvim-local)"
fi

cat <<EOF

==> Done. Remaining manual steps:
  1. $claude_step
  2. Terminal: use Ghostty (in ~/Applications), or in Terminal.app set the font to
     "JetBrainsMono Nerd Font" and enable Settings > Profiles > Keyboard > "Use Option as Meta key".
  3. Open a new terminal window and run: $run_cmd
  4. If you use the workflow commands (/grill, /to-spec, ...) in other repos, keep their working
     files out of git by adding these lines to your global gitignore (~/.config/git/ignore):
       .ai/plans/
       .ai/grill/
       .ai/reviews/
       .ai/retros/
       .ai/tickets/
       .ai/test-command
EOF
