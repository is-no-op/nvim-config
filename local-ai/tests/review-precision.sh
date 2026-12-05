#!/bin/bash
# /review's false-alarm and miss rates on the seeded set (tests/review_seeds.lua). bash 3.2 compatible.
#
#   local-ai/tests/review-precision.sh [--fake] [--start-server] [--port N] [--runs N] [--only id,id]
#                                      [--out FILE] [--no-tools] [--no-probe]
#
#   (no flag)       against the llama-server already running on --port (default NVIM_LOCAL_PORT, else 8484)
#   --start-server  start llama-server here (router mode, local-ai/server/presets.ini, offline, models-max 1)
#                   on --port, in its own process group, and stop the whole group at the end (also on
#                   Ctrl-C). Refuses if something already listens on that port. Its log goes next to the
#                   report (<report>.server.log). NVIM_LOCAL_LLAMA_SERVER overrides the binary.
#   --port N        the server's port (sets NVIM_LOCAL_PORT for the run)
#   --fake          no model: a fake server sends each case's ideal reply. A self-test of the set, the
#                   checks and the scoring (must give 0% false alarms, 0% misses); ~1 min
#   --runs N        repeat the set N times (the model samples; one run of 59 cases is still a rough number)
#   --only ids      only these cases (comma-separated ids from review_seeds.lua); no budget probe
#   --out FILE      where to write the markdown report (default: the temp directory; the path is printed)
#   --no-tools      skip the tool checks (terraform/tflint/conftest/shellcheck)
#   --no-probe      skip the budget probe (one unscored ~50,000-char diff, cut to fit slot 1)
#
# Each case runs in a throwaway git repo, deleted afterwards. Exit status is non-zero on errors, when a
# prompt's server-side token count is over the budget, and in --fake mode also when the self-test is
# not perfect.
set -u
HERE="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)"
PRESETS="$(CDPATH='' cd -- "$HERE/../server" && pwd -P)/presets.ini"
FAKE=0
RUNS=1
ONLY=""
OUT=""
TOOLS=1
PROBE=1
START=0
PORT="${NVIM_LOCAL_PORT:-8484}"
usage() { sed -n '4,5p' "$0" | sed 's/^# \{0,1\}//' >&2; }
while [ $# -gt 0 ]; do
  case "$1" in
  --fake) FAKE=1 ;;
  --start-server) START=1 ;;
  --port) PORT="${2:?--port needs a number}"; shift ;;
  --runs) RUNS="${2:?--runs needs a number}"; shift ;;
  --only) ONLY="${2:?--only needs case ids}"; shift ;;
  --out) OUT="${2:?--out needs a file}"; shift ;;
  --no-tools) TOOLS=0 ;;
  --no-probe) PROBE=0 ;;
  *) usage; exit 2 ;;
  esac
  shift
done
case "$RUNS" in
'' | *[!0-9]* | 0) echo "--runs needs a positive number" >&2; exit 2 ;;
esac
case "$PORT" in
'' | *[!0-9]*) echo "--port needs a number" >&2; exit 2 ;;
esac
if [ -z "$OUT" ]; then
  OUT="${TMPDIR:-/tmp}"
  OUT="${OUT%/}/review-precision-$(date +%Y%m%d-%H%M%S).md"
fi
case "$OUT" in
/*) ;;
*) OUT="$PWD/$OUT" ;;
esac
export NVIM_LOCAL_PORT="$PORT"
URL="http://127.0.0.1:$PORT"

SERVER_PID=""
work=""
stop_server() {
  [ -n "$SERVER_PID" ] || return 0
  # The router and its model child share the process group started below; stop all of it.
  kill -TERM -- "-$SERVER_PID" 2>/dev/null
  local i=0
  while kill -0 -- "-$SERVER_PID" 2>/dev/null && [ "$i" -lt 150 ]; do
    sleep 0.2
    i=$((i + 1))
  done
  if kill -0 -- "-$SERVER_PID" 2>/dev/null; then
    kill -KILL -- "-$SERVER_PID" 2>/dev/null
    echo "info server: process group $SERVER_PID did not stop in 30 s; killed"
  else
    echo "info server: process group $SERVER_PID stopped"
  fi
  SERVER_PID=""
}
stop_run() {
  local pg
  pg="$(cat "$work/run.pgid" 2>/dev/null)"
  case "$pg" in '' | *[!0-9]*) return 0 ;; esac
  if kill -0 -- "-$pg" 2>/dev/null; then
    kill -TERM -- "-$pg" 2>/dev/null
    sleep 1
    kill -KILL -- "-$pg" 2>/dev/null
    echo "info run: stopped"
  fi
}
cleanup() {
  [ -n "$work" ] && stop_run
  stop_server
  [ -n "$work" ] && rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

healthy() { curl -fsS --max-time 5 "$URL/health" >/dev/null 2>&1; }
# The model the router loads at startup: the presets.ini section with load-on-startup = true.
preset_model() {
  awk '/^\[/{s=$0; gsub(/[][]/,"",s)} /^load-on-startup *= *true/{print s; exit}' "$PRESETS"
}

if [ "$FAKE" -eq 0 ] && [ "$START" -eq 1 ]; then
  BIN="${NVIM_LOCAL_LLAMA_SERVER:-$(command -v llama-server 2>/dev/null)}"
  if [ -z "$BIN" ] || [ ! -x "$BIN" ] || [ ! -f "$PRESETS" ]; then
    echo "llama-server or $PRESETS not found" >&2
    exit 2
  fi
  if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "port $PORT is in use; not starting a second model server (free it, or drop --start-server to use it)" >&2
    exit 2
  fi
  MODEL="$(preset_model)"
  SERVER_LOG="${OUT%.md}.server.log"
  echo "info server: starting $BIN on port $PORT (model ${MODEL:-?}); log $SERVER_LOG"
  # setpgrp: a new process group, so stop_server reaches the router's model child too.
  HF_HUB_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1 perl -e 'setpgrp(0, 0); exec @ARGV or die "exec: $!"' \
    "$BIN" --host 127.0.0.1 --port "$PORT" --offline --models-preset "$PRESETS" --models-max 1 \
    >"$SERVER_LOG" 2>&1 </dev/null &
  SERVER_PID=$!
  i=0
  until healthy; do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
      echo "llama-server exited during startup; see $SERVER_LOG" >&2
      SERVER_PID=""
      exit 1
    fi
    i=$((i + 1))
    if [ "$i" -ge 300 ]; then
      echo "llama-server not healthy after 300 s; see $SERVER_LOG" >&2
      exit 1
    fi
    sleep 1
  done
  # Load the model now (1 token, in slot 1 like every review pass), so the first case isn't timed with it.
  t0=$(date +%s)
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 600 -H 'Content-Type: application/json' \
    -d "{\"model\":\"$MODEL\",\"max_tokens\":1,\"id_slot\":1,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}" \
    "$URL/v1/chat/completions")
  if [ "$code" != "200" ]; then
    echo "model warm-up failed (HTTP $code); see $SERVER_LOG" >&2
    exit 1
  fi
  echo "info server: healthy, model loaded in $(($(date +%s) - t0)) s"
elif [ "$FAKE" -eq 0 ]; then
  if ! healthy; then
    echo "no llama-server on port $PORT (start nvim-local first, use --start-server, or --fake)" >&2
    exit 1
  fi
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/nvim-local-precision.XXXXXX")" || exit 1
limit=$((RUNS * 30 * 300 + 900))
# The run gets its own process group (its id in run.pgid), in the background: `wait` returns on Ctrl-C
# or TERM, so cleanup can stop the run and the server right away instead of after the run.
(
  cd "$work" || exit 1
  perl -e 'setpgrp(0, 0); exec @ARGV or die "exec: $!"' sh -c 'echo $$ >"$0"; exec "$@"' "$work/run.pgid" \
    env REVIEW_PRECISION_FAKE="$FAKE" REVIEW_PRECISION_RUNS="$RUNS" REVIEW_PRECISION_ONLY="$ONLY" \
    REVIEW_PRECISION_OUT="$OUT" REVIEW_PRECISION_TOOLS="$TOOLS" REVIEW_PRECISION_PROBE="$PROBE" \
    caffeinate -i perl -e 'alarm shift; exec @ARGV' "$limit" \
    env NVIM_APPNAME=nvim-local nvim --headless "+luafile $HERE/review_precision.lua" 2>&1
  echo $? >"$work/status"
) | grep --line-buffered -E '^(info|FAIL|RESULT)' &
wait $!
status="$(cat "$work/status" 2>/dev/null)"
exit "${status:-1}"
