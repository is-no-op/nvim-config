#!/bin/bash
# Memory gate for nvim-local's model: does it fit this Mac, with your normal apps, through a long session?
# Run from Terminal with the apps you'd normally have open while using nvim-local (and Claude closed).
#
#   ~/.config/nvim/local-ai/tests/memory-gate.sh             full run, ~15-25 min
#   ~/.config/nvim/local-ai/tests/memory-gate.sh --quick     tiny sizes, ~2 min: checks the script works
#   extra options are passed on (see memory_gate.py: --chat-tokens, --review-tokens, --max-swap-growth,
#   --max-swap-outs, --borderline, --port). A BORDERLINE pass: run it again and count the worse run. Run it
#   after a quiet start: apps paged out by an earlier gate stay out and flatter the next one.
#   --depth-ref (once per model and settings, with no model loaded and not right before a gate) measures the
#   model's unloaded reply speed at the long chat's depth with llama-bench (~3-7 min); G3 needs it and fails
#   without it. Add --quick to measure the quick run's depth instead.
#   --lsp FILE (repeatable) also opens FILE in a headless nvim-local first and keeps its language servers
#   running through the gate (e.g. a .go, .tf, .rs and .py file from projects you work in); --lsp-warmup S
#   waits up to S seconds (default 120) for them to attach. A server that never attaches fails G1.
#
# Uses nvim-local's running server if there is one on NVIM_LOCAL_PORT (default 8484), which is the most
# realistic (nvim + language servers + model); otherwise starts its own from local-ai/server/presets.ini
# and stops it afterwards. Don't chat in nvim-local while it runs. Keeps the Mac awake (caffeinate).
# Results: ~/.local/state/nvim-local/memory-gate/<time>/report.md (plus results.json, samples.csv).
# Exit status 0 = every gate passed. bash 3.2 compatible.
set -u
HERE="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)"
OUT="${XDG_STATE_HOME:-$HOME/.local/state}/nvim-local/memory-gate/$(date +%Y%m%d-%H%M%S)"
args=()
for a in "$@"; do
  case "$a" in
  --quick) args+=(--chat-tokens 3000 --review-tokens 1000 --handoff-tokens 500) ;;
  -h | --help) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) args+=("$a") ;;
  esac
done

command -v llama-server >/dev/null 2>&1 || { echo "llama-server not found (brew install llama.cpp)." >&2; exit 2; }
case " ${args[*]+${args[*]}} " in *" --depth-ref "*)
  exec caffeinate -i python3 -I "$HERE/memory_gate.py" ${args[@]+"${args[@]}"} ;;
esac
# -a: BSD pgrep leaves out its own ancestors, and the app is one when this is started from a Claude shell.
if pgrep -a -x Claude >/dev/null 2>&1; then
  echo "NOTE: the Claude app is running; the result won't reflect your setup without it." >&2
fi
mkdir -p "$OUT" || exit 2
echo "Results go to: $OUT"
caffeinate -i python3 -I "$HERE/memory_gate.py" --out "$OUT" ${args[@]+"${args[@]}"} 2>&1 | tee "$OUT/console.log"
status=${PIPESTATUS[0]}
echo
echo "Report: $OUT/report.md"
exit "$status"
