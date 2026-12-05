#!/bin/bash
# The in-nvim checks of the workflow skills (claude/nvim-check.md), automated: `nvim` (Claude) with
# the real agentic.nvim pane and real Claude Code, in a fresh practice project with a plan.
# Uses real Claude Code (a few prompts, ~$1-2). bash 3.2 compatible.
#
#   ~/.config/nvim/claude/tests/run-nvim-check.sh
set -u
HERE="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)"
REPO="$(cd "$HERE/../.." && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/nvim-check.XXXXXX")" || exit 1
proj="$tmp/nvim-check"
"$REPO/local-ai/tests/make-smoke-repo.sh" "$proj" >/dev/null || { echo "could not create the practice project"; exit 1; }
mkdir -p "$proj/.ai/plans"
printf '%s\n' '# Plan: Check' '' '## Goal' 'Check the skills.' '' '## Active Decisions' '- none' '' '## Checklist' \
	'- [x] **1** first step' '- [ ] **2** second step' '' '## Current Status' '- **Active step:** 2 second step' \
	'- **Latest Handoff:** Done: step 1 Files: none Next: step 2' >"$proj/.ai/plans/feat-inventory-improvements.md"
(cd "$proj" && perl -e 'alarm shift; exec @ARGV' 1800 env -u NVIM_APPNAME NVIM_IDE=0 \
	nvim --headless "+luafile $HERE/nvim_check_spec.lua" 2>&1) | grep --line-buffered -E '^(ok|FAIL|info|RESULT)'
status=${PIPESTATUS[0]}
echo "Practice project kept for review: $proj"
exit "$status"
