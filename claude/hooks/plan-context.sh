#!/bin/sh
# Claude Code SessionStart hook: print the branch's plan (.ai/plans/<branch>.md) so a new session
# starts with it. Read-only and quick. Prints nothing and exits 0 when there is no plan, outside a
# project, or if anything fails: it never blocks a session.
#
# The plan's file name follows nvim-local's rule (local-ai/config/lua/local_ai/lib/plan_store.lua,
# sanitize_branch and current_branch): the branch with "/", "\", ":" and blanks turned into "-", any
# other byte outside A-Z a-z 0-9 - _ . turned into "-", repeated "-" collapsed, leading and trailing
# "." or "-" removed, "plan" if nothing is left; "detached-<short sha>" on a detached HEAD. Outside git,
# or in a repository with no commits yet, the plan is .ai/plan.md. local-ai/tests/plan_store_spec.lua checks this against the Lua code.

MAX_BYTES=9000 # a plan is ~2-4 KB; Claude Code caps hook output at 10,000 characters (this leaves room for the header)

dir="${CLAUDE_PROJECT_DIR:-$PWD}"
cd "$dir" 2>/dev/null || exit 0

root="$(git rev-parse --show-toplevel 2>/dev/null)"
# No branch name (a repository with no commits yet): nvim-local uses .ai/plan.md then too.
branch="$( [ -n "$root" ] && git rev-parse --abbrev-ref HEAD 2>/dev/null)" || branch=""
if [ -n "$root" ] && [ -n "$branch" ]; then
	if [ "$branch" = HEAD ]; then
		sha="$(git rev-parse --short HEAD 2>/dev/null)" || exit 0
		branch="detached-$sha"
	fi
	name="$(printf '%s' "$branch" | LC_ALL=C sed \
		-e 's#[/\\:[:space:]][/\\:[:space:]]*#-#g' \
		-e 's#[^A-Za-z0-9_.-]#-#g' \
		-e 's#--*#-#g' \
		-e 's#^[.-]*##' \
		-e 's#[.-]*$##')"
	[ -n "$name" ] || name=plan
	rel=".ai/plans/$name.md"
else
	root="${root:-$dir}"
	rel=".ai/plan.md"
fi

plan="$root/$rel"
# Only a real file inside the project: a cloned repo could commit the plan (or .ai/, .ai/plans/) as a
# symlink to any file you can read, and this hook runs in every repo you open.
for p in "$root/.ai" "$root/.ai/plans" "$plan"; do
	[ -L "$p" ] && exit 0
done
[ -f "$plan" ] && [ -r "$plan" ] || exit 0
real_root="$(cd "$root" 2>/dev/null && pwd -P)" || exit 0
real_dir="$(cd "$(dirname "$plan")" 2>/dev/null && pwd -P)" || exit 0
case "$real_dir/" in
"$real_root"/*) ;;
*) exit 0 ;;
esac

size="$(wc -c <"$plan" 2>/dev/null | tr -d ' ')"
printf 'This branch has a plan (%s). It is the shared state of the .ai/ workflow (/implement, /review-diff, ...); read it before working here and keep its Checklist, Active step and Latest Handoff current.\n\n' "$rel"
head -c "$MAX_BYTES" "$plan" 2>/dev/null
if [ "${size:-0}" -gt "$MAX_BYTES" ] 2>/dev/null; then
	printf '\n[... cut at %s of %s bytes; read the file for the rest]\n' "$MAX_BYTES" "$size"
fi
exit 0
