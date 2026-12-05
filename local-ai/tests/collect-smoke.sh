#!/bin/bash
# Gather the evidence from a real-session smoke test into one file you can review or paste back.
# bash 3.2 compatible. Reads only; writes <practice-dir>/smoke-results.md.
#
#   local-ai/tests/collect-smoke.sh [practice-dir]     default: ~/nvim-local-smoke
set -u
DIR="${1:-$HOME/nvim-local-smoke}"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/nvim-local"
if [ ! -f "$DIR/.nvim-local-smoke" ]; then
  echo "collect-smoke: $DIR is not a practice project (run make-smoke-repo.sh first)" >&2
  exit 1
fi
OUT="$DIR/smoke-results.md"
started="$(cd "$DIR" && git log --reverse --format=%cI | head -1)"
{
  echo "# nvim-local smoke results"
  echo
  echo "Collected $(date '+%Y-%m-%d %H:%M %Z'); practice project created $started."
  echo
  echo "## Plan files (.ai/)"
  if [ -d "$DIR/.ai" ]; then
    find "$DIR/.ai" -type f | sed "s#^$DIR/##" | sort | sed 's/^/- /'
    for f in "$DIR"/.ai/plans/*.md "$DIR/.ai/plan.md"; do
      [ -f "$f" ] || continue
      echo
      echo "### ${f#$DIR/}"
      echo '```markdown'
      cat "$f"
      echo '```'
    done
  else
    echo "(none: no plan was ever written)"
  fi
  echo
  echo "## Code changes"
  echo '```'
  (cd "$DIR" && git status --short && git diff --stat)
  echo '```'
  echo
  echo "## Tests"
  echo '```'
  (cd "$DIR" && python3 -m unittest -v 2>&1 | tail -25)
  echo '```'
  echo
  echo "## Neovim messages (saved with the command in manual-smoke.md)"
  if [ -f "$DIR/messages.txt" ]; then
    echo '```'
    grep -E "Context guard|Context rollover|LocalPlan|LocalHandoff|update_plan|rror|Invalid" "$DIR/messages.txt" || echo "(no matching lines)"
    echo '```'
  else
    echo "(messages.txt not found: save it from Neovim before collecting)"
  fi
  echo
  echo "## Recent llama-server errors (last 20 lines matching error/failed/out of memory)"
  echo '```'
  if [ -f "$STATE/server.log" ]; then
    grep -iE "error|failed|out of memory|abort" "$STATE/server.log" | tail -20 || true
  fi
  echo '```'
} >"$OUT"
echo "Wrote $OUT"
