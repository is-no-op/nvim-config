#!/bin/bash
# Tests for scripts/tflint-langserver: tflint's plugin processes must not outlive it. bash 3.2.
#
# Unit cases use a fake tflint that, like the real one, starts a "plugin" child and exits on end of input
# without stopping it. A negative control runs the fake without the wrapper and must leak. The last case
# opens a .tf file in a headless nvim-local with the real tflint (skipped when it is not installed),
# SIGKILLs Neovim and checks that no plugin process of that language server is left.
# Output lines start with ok / FAIL / info; exit status is non-zero on any FAIL.
set -u
HERE="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)"
WRAP="$HERE/../../scripts/tflint-langserver"
T="$(mktemp -d "${TMPDIR:-/tmp}/tflint-ls-test.XXXXXX")" || exit 1
failed=0
ok() { echo "ok   $1"; }
fail() { echo "FAIL $1"; failed=1; }

alive() { # $1 = pid; a zombie counts as gone
  local st
  st="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')"
  [ -n "$st" ] && [ "${st#Z}" = "$st" ]
}
wait_gone() { # $1 = pid, $2 = tenths of a second
  local i=0
  while alive "$1"; do
    [ "$i" -ge "$2" ] && return 1
    i=$((i + 1))
    perl -e 'select undef, undef, undef, 0.1'
  done
}
wait_file() { # $1 = file, $2 = tenths of a second
  local i=0
  while [ ! -s "$1" ]; do
    [ "$i" -ge "$2" ] && return 1
    i=$((i + 1))
    perl -e 'select undef, undef, undef, 0.1'
  done
}
cleanup() {
  for f in "$T"/*/plugin.pid "$T"/*/tflint.pid; do
    [ -s "$f" ] && kill -KILL "$(cat "$f")" 2>/dev/null
  done
  [ -n "${NV_PID:-}" ] && kill -KILL "$NV_PID" 2>/dev/null
  rm -rf "$T"
}
trap cleanup EXIT

# The fake tflint. Its "plugin" ignores nothing and sleeps; stdin is echoed to stdout until it ends.
cat >"$T/fake-tflint" <<'EOF'
#!/bin/sh
perl -e 'sleep 600' </dev/null >/dev/null 2>&1 &
echo $! >"$CASE/plugin.pid"
echo $$ >"$CASE/tflint.pid"
cat
EOF
chmod +x "$T/fake-tflint"
setsid() { perl -MPOSIX -e 'POSIX::setsid() or die "setsid: $!"; exec @ARGV' "$@"; }

new_case() { CASE="$T/$1"; mkdir -p "$CASE"; mkfifo "$CASE/in"; export CASE; }

# 1. Input ends (Neovim killed): the plugin stops, the exit status is tflint's, LSP bytes pass through.
new_case eof
TFLINT="$T/fake-tflint" setsid "$WRAP" <"$CASE/in" >"$CASE/out" 2>&1 &
w=$!
exec 4>"$CASE/in"
printf 'Content-Length: 2\r\n\r\n{}' >&4
wait_file "$CASE/plugin.pid" 50 || fail "eof: fake tflint did not start"
exec 4>&-
wait "$w"; st=$?
p="$(cat "$CASE/plugin.pid")"
if wait_gone "$p" 30; then ok "end of input: plugin stopped"; else fail "end of input: plugin $p still running"; fi
[ "$st" -eq 0 ] && ok "end of input: exit status is tflint's (0)" || fail "end of input: exit status $st"
[ "$(cat "$CASE/out")" = "$(printf 'Content-Length: 2\r\n\r\n{}')" ] && ok "LSP input reaches tflint and its output comes back" ||
  fail "pass-through: got '$(cat "$CASE/out")'"

# 2. tflint is SIGKILLed: the plugin stops.
new_case kill
TFLINT="$T/fake-tflint" setsid "$WRAP" <"$CASE/in" >/dev/null 2>&1 &
w=$!
exec 4>"$CASE/in"
wait_file "$CASE/tflint.pid" 50 && wait_file "$CASE/plugin.pid" 50 || fail "kill: fake tflint did not start"
kill -KILL "$(cat "$CASE/tflint.pid")"
wait "$w"
exec 4>&-
p="$(cat "$CASE/plugin.pid")"
wait_gone "$p" 30 && ok "tflint killed: plugin stopped" || fail "tflint killed: plugin $p still running"

# 3. The wrapper gets SIGTERM (Neovim's force-stop): tflint and the plugin stop.
new_case term
TFLINT="$T/fake-tflint" setsid "$WRAP" <"$CASE/in" >/dev/null 2>&1 &
w=$!
exec 4>"$CASE/in"
wait_file "$CASE/tflint.pid" 50 && wait_file "$CASE/plugin.pid" 50 || fail "term: fake tflint did not start"
kill -TERM "$w"
wait "$w" 2>/dev/null; st=$?
exec 4>&-
p="$(cat "$CASE/plugin.pid")"; t="$(cat "$CASE/tflint.pid")"
wait_gone "$p" 30 && wait_gone "$t" 30 && ok "wrapper terminated: tflint and plugin stopped" ||
  fail "wrapper terminated: tflint $t or plugin $p still running"
[ "$st" -eq 143 ] && ok "wrapper terminated: exit status 143" || fail "wrapper terminated: exit status $st"

# 4. Negative control: the same fake without the wrapper leaks its plugin (the defect is reproducible).
new_case control
setsid "$T/fake-tflint" <"$CASE/in" >/dev/null 2>&1 &
w=$!
exec 4>"$CASE/in"
wait_file "$CASE/plugin.pid" 50 || fail "control: fake tflint did not start"
exec 4>&-
wait "$w"
p="$(cat "$CASE/plugin.pid")"
if wait_gone "$p" 10; then fail "negative control: plugin stopped without the wrapper (test cannot detect the leak)"; else
  ok "negative control: without the wrapper the plugin leaks"
  kill -KILL "$p" 2>/dev/null
fi

# 5. Not a process-group leader (started by a shell, not Neovim): runs tflint itself, signals no group.
new_case nolead
(TFLINT="$T/fake-tflint" exec "$WRAP" <"$CASE/in" >/dev/null 2>&1) &
w=$!
exec 4>"$CASE/in"
wait_file "$CASE/tflint.pid" 50 || fail "nolead: fake tflint did not start"
[ "$(cat "$CASE/tflint.pid")" = "$w" ] && ok "outside its own group: the wrapper execs tflint (no group signal)" ||
  fail "outside its own group: tflint pid $(cat "$CASE/tflint.pid") != wrapper $w"
exec 4>&-
wait "$w"
kill -KILL "$(cat "$CASE/plugin.pid")" 2>/dev/null
ok "outside its own group: the test shell survived"

# 6. Real tflint in nvim-local: SIGKILL Neovim, no plugin of that language server is left.
if ! [ -x "${XDG_DATA_HOME:-$HOME/.local/share}/nvim-local/mason/bin/tflint" ]; then
  echo "info tflint not installed for nvim-local: real-server case skipped"
else
  new_case real
  printf 'resource "aws_s3_bucket" "b" {\n  bucket = "x"\n}\n' >"$CASE/main.tf"
  (cd "$CASE" && exec env NVIM_APPNAME=nvim-local nvim --headless --listen "$CASE/nv.sock" main.tf >/dev/null 2>&1) &
  NV_PID=$!
  names=""
  for _ in $(seq 1 60); do
    names="$(nvim --server "$CASE/nv.sock" --remote-expr \
      'luaeval("table.concat(vim.tbl_map(function(c) return c.name .. \"=\" .. c.config.cmd[1] end, vim.lsp.get_clients({ name = \"tflint\" })), \",\")")' 2>/dev/null)"
    [ -n "$names" ] && break
    sleep 1
  done
  case "$names" in
  tflint=*/scripts/tflint-langserver) ok "nvim-local starts tflint through the wrapper" ;;
  *) fail "nvim-local tflint client: '$names'" ;;
  esac
  wrapper="$(pgrep -P "$NV_PID" -f tflint-langserver | head -1)"
  plugins=""
  for _ in $(seq 1 30); do
    [ -n "$wrapper" ] && plugins="$(pgrep -g "$wrapper" -f act-as-bundled-plugin | tr "\n" " " | sed "s/ $//")"
    [ -n "$plugins" ] && break
    sleep 1
  done
  if [ -z "$plugins" ]; then
    fail "real tflint: no plugin process seen under wrapper '${wrapper:-none}'"
  else
    kill -KILL "$NV_PID"; wait "$NV_PID" 2>/dev/null; NV_PID=""
    left=""
    for p in $plugins; do wait_gone "$p" 100 || left="$left $p"; done
    [ -z "$left" ] && ok "Neovim SIGKILLed: tflint's plugins stopped ($plugins)" ||
      fail "Neovim SIGKILLed: plugins left running:$left"
  fi
fi

[ "$failed" -eq 0 ] && echo "RESULT tflint_langserver_spec: passed" || echo "RESULT tflint_langserver_spec: FAILED"
exit "$failed"
