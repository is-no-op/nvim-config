#!/bin/bash
# Tests for nvim-local's plan store and Context Guard. bash 3.2 compatible.
#
#   local-ai/tests/run.sh          startup, plan_store, handoff-request, thinking, skills, review, test-gate,
#                                  tool-output, terraform, check-loop, write-guard, tflint-langserver and
#                                  memory-gate verdict tests
#                                  (no model; a fake server stands in for llama-server; ~3 min)
#   local-ai/tests/run.sh --live   also the live handoff tests and the skills' token budgets against the
#                                  running llama-server
#                                  (start nvim-local first; ~10-15 min; uses NVIM_LOCAL_PORT, default 8484)
#   local-ai/tests/run.sh --workflow  Phase 3.1: one small feature through every workflow command
#                                  (/ask-matt ... /retro) on a fresh practice project; ~30-60 min
#   local-ai/tests/run.sh --session  the full real-session smoke test (manual-smoke.md, automated):
#                                  a fresh practice project worked through by the model at the default
#                                  thresholds; ~60-120 min; the project and smoke-results.md are kept
#
# Each spec runs in its own throwaway git repo (branch feat/foo), deleted afterwards.
# Exit status is non-zero if any spec fails. Live MODEL checks are reported but never fail the run.
set -u
HERE="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)"
LIVE=0
SESSION=0
WORKFLOW=0
case "${1:-}" in
--live) LIVE=1 ;;
--session) SESSION=1 ;;
--workflow) WORKFLOW=1 ;;
"") ;;
*) echo "usage: $0 [--live|--session|--workflow]" >&2; exit 2 ;;
esac

# Test THIS checkout. ~/.config/nvim-local links into one checkout of this repo (local_ai ->
# <checkout>/local-ai/config/lua/local_ai); when that is another one (the main checkout, while this is
# a worktree), the specs run against a temporary copy of that config whose links point here instead.
# Nothing outside the temporary directory is changed; plugins and data stay where they are.
REPO="$(CDPATH='' cd -- "$HERE/../.." && pwd -P)"
CFG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
OVERLAY=""
live_link="$(readlink "$CFG_HOME/nvim-local/lua/local_ai" 2>/dev/null || true)"
live_repo="${live_link%/local-ai/config/lua/local_ai}"
if [ -n "$live_link" ] && [ "$live_repo" != "$live_link" ] && [ "$live_repo" != "$REPO" ]; then
  OVERLAY="$(mktemp -d "${TMPDIR:-/tmp}/nvim-local-cfg.XXXXXX")" || exit 1
  for e in "$CFG_HOME"/*; do
    [ "$(basename "$e")" = nvim-local ] || ln -s "$e" "$OVERLAY/$(basename "$e")"
  done
  (cd "$CFG_HOME/nvim-local" && find . -mindepth 1 \( -type d -o -type l -o -type f \) -print) | while IFS= read -r rel; do
    src="$CFG_HOME/nvim-local/${rel#./}"
    dst="$OVERLAY/nvim-local/${rel#./}"
    if [ -L "$src" ]; then
      tgt="$(readlink "$src")"
      case "$tgt" in "$live_repo"/*) tgt="$REPO/${tgt#"$live_repo"/}" ;; esac
      mkdir -p "$(dirname "$dst")" && ln -s "$tgt" "$dst"
    elif [ -d "$src" ]; then
      mkdir -p "$dst"
    else
      mkdir -p "$(dirname "$dst")" && cp "$src" "$dst"
    fi
  done
  export XDG_CONFIG_HOME="$OVERLAY"
  echo "info run.sh: testing $REPO (nvim-local's config links to $live_repo)"
fi
trap '[ -n "$OVERLAY" ] && rm -rf "$OVERLAY"' EXIT

run_spec() { # $1 = spec file, $2 = time limit in seconds
  local repo status
  # SPECS="a_spec.lua b_spec.lua" local-ai/tests/run.sh runs only those.
  if [ -n "${SPECS:-}" ]; then
    case " $SPECS " in *" $1 "*) ;; *) return 0 ;; esac
  fi
  repo="$(mktemp -d "${TMPDIR:-/tmp}/nvim-local-test.XXXXXX")" || return 1
  (
    cd "$repo" &&
      git init -q &&
      git -c user.email=test@example.invalid -c user.name=test commit --allow-empty -qm init &&
      git checkout -q -b feat/foo
  ) || { rm -rf "$repo"; return 1; }
  # perl alarm = portable timeout on macOS (no coreutils `timeout`). Specs never write the user's token
  # calibration log (lib/tokens.lua); tool_output_spec points it at a temp file of its own.
  (cd "$repo" && perl -e 'alarm shift; exec @ARGV' "$2" \
    env NVIM_APPNAME=nvim-local NVIM_LOCAL_TOKEN_LOG=off nvim --headless "+luafile $HERE/$1" 2>&1) |
    grep -E '^(ok|FAIL|RESULT|info)'
  status=${PIPESTATUS[0]}
  rm -rf "$repo"
  [ "$status" -eq 0 ] || echo "  -> $1 exited with status $status"
  return "$status"
}

failed=0
run_spec startup_spec.lua 60 || failed=1
run_spec plan_store_spec.lua 60 || failed=1
run_spec handoff_request_spec.lua 90 || failed=1
run_spec thinking_spec.lua 60 || failed=1
run_spec skills_spec.lua 90 || failed=1
run_spec review_spec.lua 120 || failed=1
run_spec test_gate_spec.lua 120 || failed=1
run_spec tool_output_spec.lua 120 || failed=1
run_spec terraform_spec.lua 120 || failed=1
run_spec check_loop_spec.lua 300 || failed=1
run_spec write_guard_spec.lua 60 || failed=1
run_spec reply_cap_spec.lua 120 || failed=1
run_spec iam_catalog_spec.lua 120 || failed=1
run_spec ident_check_spec.lua 120 || failed=1
# Not a Lua spec: a shell test of scripts/tflint-langserver (starts nvim-local itself for its last case).
if [ -z "${SPECS:-}" ] || case " $SPECS " in *" tflint_langserver_spec.sh "*) true ;; *) false ;; esac; then
  perl -e 'alarm shift; exec @ARGV' 180 "$HERE/tflint_langserver_spec.sh" 2>&1 | grep -E '^(ok|FAIL|RESULT|info)'
  [ "${PIPESTATUS[0]}" -eq 0 ] || { echo "  -> tflint_langserver_spec.sh failed"; failed=1; }
fi
# Not a Lua spec: the memory gate's G2 verdict (python3, no server).
if [ -z "${SPECS:-}" ] || case " $SPECS " in *" memory_gate_verdict_spec.py "*) true ;; *) false ;; esac; then
  perl -e 'alarm shift; exec @ARGV' 60 python3 -I "$HERE/memory_gate_verdict_spec.py" 2>&1 | grep -E '^(ok|FAIL|RESULT)'
  [ "${PIPESTATUS[0]}" -eq 0 ] || { echo "  -> memory_gate_verdict_spec.py failed"; failed=1; }
fi
if [ "$LIVE" -eq 1 ]; then
  port="${NVIM_LOCAL_PORT:-8484}"
  if ! curl -fsS "http://127.0.0.1:$port/health" >/dev/null 2>&1; then
    echo "SKIP handoff_live_spec: no llama-server on port $port (start nvim-local first)"
    failed=1
  else
    run_spec handoff_live_spec.lua 1800 || failed=1
    run_spec budget_live_spec.lua 1500 || failed=1
  fi
fi
if [ "$SESSION" -eq 1 ]; then
  port="${NVIM_LOCAL_PORT:-8484}"
  if ! curl -fsS "http://127.0.0.1:$port/health" >/dev/null 2>&1; then
    echo "SKIP smoke_session_spec: no llama-server on port $port (start nvim-local first)"
    failed=1
  else
    proj="$(mktemp -d "${TMPDIR:-/tmp}/nvim-local-session.XXXXXX")/nvim-local-smoke"
    "$HERE/make-smoke-repo.sh" "$proj" >/dev/null || { echo "could not create the practice project"; exit 1; }
    (cd "$proj" && perl -e 'alarm shift; exec @ARGV' 7200 \
      env NVIM_APPNAME=nvim-local nvim --headless "+luafile $HERE/smoke_session_spec.lua" 2>&1) |
      grep --line-buffered -E '^(ok|FAIL|SKIP|info|RESULT)'
    status=${PIPESTATUS[0]}
    [ "$status" -eq 0 ] || { echo "  -> smoke_session_spec.lua exited with status $status"; failed=1; }
    "$HERE/collect-smoke.sh" "$proj"
    echo "Practice project kept for review: $proj"
  fi
fi
if [ "$WORKFLOW" -eq 1 ]; then
  port="${NVIM_LOCAL_PORT:-8484}"
  if ! curl -fsS "http://127.0.0.1:$port/health" >/dev/null 2>&1; then
    echo "SKIP workflow_live_spec: no llama-server on port $port (start nvim-local first)"
    failed=1
  else
    proj="$(mktemp -d "${TMPDIR:-/tmp}/nvim-local-workflow.XXXXXX")/nvim-local-smoke"
    "$HERE/make-smoke-repo.sh" "$proj" >/dev/null || { echo "could not create the practice project"; exit 1; }
    (cd "$proj" && perl -e 'alarm shift; exec @ARGV' 7200 \
      env NVIM_APPNAME=nvim-local nvim --headless "+luafile $HERE/workflow_live_spec.lua" 2>&1) |
      grep --line-buffered -E '^(ok|FAIL|SKIP|info|RESULT)'
    status=${PIPESTATUS[0]}
    [ "$status" -eq 0 ] || { echo "  -> workflow_live_spec.lua exited with status $status"; failed=1; }
    echo "Practice project kept for review: $proj"
  fi
fi
[ "$failed" -eq 0 ] && echo "ALL PASSED" || echo "SOME TESTS FAILED"
exit "$failed"
