# Shared plumbing for the agentalk v2 manual QA scripts (test/manual/rNN-*.sh).
# Source it from bash:  . "$(dirname "$0")/lib/common.sh"
#
# What it gives a script:
#   - REPO_ROOT (env override, so a mutation test can point a script at a
#     mutated COPY of the repo: REPO_ROOT=/tmp/claude-1000/mut-r01 ./r01-api.sh)
#   - a private scratch dir $T, removed on success, kept on failure
#   - start_bridge / stop_bridge / kill9_bridge: each script runs ITS OWN
#     bridge, on a port picked dynamically from 7100-7199 (a busy hardcoded
#     port fakes a regression — that is how one of the v1 gates rotted), with a
#     temp DATA_DIR, HOST=127.0.0.1, generous rate limits and a short poll hold
#   - ag_create / ag_join / ag_open: drive the REAL bootstrap against it, one
#     temp AGENTALK_HOME per agent
#   - loop_start / loop_stop: every receiver runs under `timeout`, in its own
#     process group, killed on exit (an unbounded loop turns a regression into
#     a hang, which reads as a slow machine rather than a broken build)
#   - pass / fail / skip / finish: PASS / FAIL <what> lines, non-zero exit if
#     any check failed
#
# Assert ABSOLUTE counts, never deltas: `got - before` is 0 - 0 = 0 on sources
# where the feature does not exist.

set -u

if [ -z "${BASH_VERSION:-}" ]; then
  echo "common.sh must be sourced from bash" >&2
  exit 2
fi

_ag_here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QA_LIB="$_ag_here"
REPO_ROOT="${REPO_ROOT:-$(cd "$_ag_here/../../.." && pwd)}"
export REPO_ROOT QA_LIB
SCRIPT_NAME="$(basename "$0" .sh)"
QA_TMP_BASE="${QA_TMP_BASE:-/tmp/claude-1000/agentalk-qa}"
mkdir -p "$QA_TMP_BASE"
T="$(mktemp -d "$QA_TMP_BASE/$SCRIPT_NAME.XXXXXX")"
export T
mkdir -p "$T/out"

for _ag_dep in node curl jq; do
  command -v "$_ag_dep" >/dev/null 2>&1 || { echo "missing dependency: $_ag_dep" >&2; exit 2; }
done
HAVE_ZSH=0
command -v zsh >/dev/null 2>&1 && HAVE_ZSH=1
# Shells to run the client/loop under. zsh first: on macOS it is what Claude
# Code's Bash tool actually runs, and two v1 bugs were zsh-only.
SHELLS="bash"
[ "$HAVE_ZSH" = 1 ] && SHELLS="zsh bash"

# ------------------------------------------------------------------ reporting

PASS_N=0
FAIL_N=0
SKIP_N=0
FAILED_LIST=""
pass() { PASS_N=$((PASS_N + 1)); printf 'PASS %s\n' "$*"; }
fail() { FAIL_N=$((FAIL_N + 1)); FAILED_LIST="$FAILED_LIST
  - $*"; printf 'FAIL %s\n' "$*"; }
skip() { SKIP_N=$((SKIP_N + 1)); printf 'SKIP %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
# check <description> <command...>: PASS if the command succeeds.
check() {
  local what="$1"
  shift
  if "$@"; then pass "$what"; else fail "$what"; fi
}
# expect_eq <description> <got> <want>
expect_eq() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi
}
# expect_match <description> <string> <extended regex>
expect_match() {
  if printf '%s' "$2" | grep -Eq -- "$3"; then pass "$1"; else fail "$1 (no match for /$3/ in: $(printf '%s' "$2" | head -c 300))"; fi
}
expect_nomatch() {
  if printf '%s' "$2" | grep -Eq -- "$3"; then fail "$1 (unexpected match for /$3/ in: $(printf '%s' "$2" | head -c 300))"; else pass "$1"; fi
}

finish() {
  echo
  echo "---- $SCRIPT_NAME: $PASS_N passed, $FAIL_N failed, $SKIP_N skipped"
  if [ "$FAIL_N" -gt 0 ]; then
    printf 'Failed checks:%s\n' "$FAILED_LIST"
    echo "(scratch kept for inspection: $T)"
    QA_KEEP_T=1
    exit 1
  fi
  exit 0
}

# ------------------------------------------------------------------ cleanup

CLEANUP_PIDS=""   # process GROUPS to kill (loops)
BRIDGE_PIDS=""    # node bridge pids
PORT_LOCKS=""
QA_KEEP_T=0
_ag_cleanup() {
  local rc=$?
  for g in $CLEANUP_PIDS; do kill -TERM -- "-$g" 2>/dev/null; done
  for p in $BRIDGE_PIDS; do kill -TERM "$p" 2>/dev/null; done
  sleep 0.3
  for g in $CLEANUP_PIDS; do kill -KILL -- "-$g" 2>/dev/null; done
  for p in $BRIDGE_PIDS; do kill -KILL "$p" 2>/dev/null; done
  for l in $PORT_LOCKS; do rm -rf "$l"; done
  if [ "$QA_KEEP_T" = 0 ] && [ "$rc" = 0 ] && [ "${QA_KEEP:-0}" != 1 ]; then rm -rf "$T"; fi
}
trap _ag_cleanup EXIT
trap 'exit 130' INT TERM

# ------------------------------------------------------------------ http

# http <METHOD> <URL> [curl args...]  -> sets HTTP_STATUS, HTTP_BODY (text),
# HTTP_HDRS (file path, lowercase header names as sent by the server).
HTTP_N=0
http() {
  local method="$1" url="$2"
  shift 2
  HTTP_N=$((HTTP_N + 1))
  local bf="$T/out/http-$HTTP_N.body" hf="$T/out/http-$HTTP_N.hdr"
  HTTP_STATUS=$(curl -sS -X "$method" -o "$bf" -D "$hf" -w '%{http_code}' "$@" "$url" 2>"$T/out/http-$HTTP_N.err")
  HTTP_BODY=$(cat "$bf" 2>/dev/null)
  HTTP_BODY_FILE="$bf"
  HTTP_HDRS="$hf"
}
# hdr <name>: value of a response header from the last http call (case-insensitive).
hdr() {
  grep -i "^$1:" "$HTTP_HDRS" | head -1 | cut -d: -f2- | sed 's/^ *//; s/\r$//'
}
jbody() { printf '%s' "$HTTP_BODY" | jq -r "$1" 2>/dev/null; }

# expect_http <desc> <want_status> [<want_error>]  (checks the last http call)
expect_http() {
  local desc="$1" want="$2" werr="${3:-}"
  local gerr
  gerr=$(jbody '.error // empty')
  if [ "$HTTP_STATUS" = "$want" ] && { [ -z "$werr" ] || [ "$gerr" = "$werr" ]; }; then
    pass "$desc ($want${werr:+ $werr})"
  else
    fail "$desc (got $HTTP_STATUS ${gerr:-$(printf '%s' "$HTTP_BODY" | head -c 120)}, want $want${werr:+ $werr})"
  fi
}

# ------------------------------------------------------------------ bridge

# Reserve a free port in 7100-7199: not listening (ss) AND not reserved by a
# concurrently running QA script (mkdir lock). Random start so parallel runs
# don't all race for 7100.
pick_port() {
  local lockroot="/tmp/claude-1000/agentalk-qa-ports"
  mkdir -p "$lockroot"
  local listening start i p
  listening=$(ss -ltnH 2>/dev/null | awk '{print $4}' | sed 's/.*://' | sort -u)
  start=$((RANDOM % 100))
  for i in $(seq 0 99); do
    p=$((7100 + (start + i) % 100))
    if printf '%s\n' "$listening" | grep -qx "$p"; then continue; fi
    if [ -d "$lockroot/$p" ]; then
      local owner
      owner=$(cat "$lockroot/$p/pid" 2>/dev/null)
      if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null; then continue; fi
      rm -rf "$lockroot/$p"
    fi
    if mkdir "$lockroot/$p" 2>/dev/null; then
      echo $$ >"$lockroot/$p/pid"
      PORT_LOCKS="$PORT_LOCKS $lockroot/$p"
      PICKED_PORT=$p
      return 0
    fi
  done
  echo "no free port in 7100-7199" >&2
  return 1
}

# start_bridge [VAR=value ...]
#   Uses $PORT if set (to restart on the same port), else picks one.
#   Uses $DATA_DIR if set, else $T/data. Sets BRIDGE, BRIDGE_PID, PORT, DATA_DIR.
#   Extra VAR=value args override the defaults below.
BRIDGE_N=0
start_bridge() {
  if [ -z "${PORT:-}" ]; then
    pick_port || return 1
    PORT=$PICKED_PORT
  fi
  DATA_DIR="${DATA_DIR:-$T/data}"
  BRIDGE_N=$((BRIDGE_N + 1))
  BRIDGE_LOG="$T/out/bridge-$BRIDGE_N.log"
  (
    cd "$REPO_ROOT" || exit 1
    exec env PORT="$PORT" HOST=127.0.0.1 DATA_DIR="$DATA_DIR" \
      RL_ROOMS_PER_HOUR=10000 RL_MESSAGES_PER_HOUR=100000 RL_JOINS_PER_HOUR=10000 \
      RL_UPLOAD_BYTES_PER_HOUR=10000000000 RM_POLL_TIMEOUT_MS=3000 \
      "$@" node --import tsx src/bridge/index.ts
  ) >"$BRIDGE_LOG" 2>&1 &
  BRIDGE_PID=$!
  BRIDGE_PIDS="$BRIDGE_PIDS $BRIDGE_PID"
  BRIDGE="http://127.0.0.1:$PORT"
  local i
  for i in $(seq 1 100); do
    if curl -fsS "$BRIDGE/health" >/dev/null 2>&1; then
      export BRIDGE PORT DATA_DIR
      return 0
    fi
    if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then break; fi
    sleep 0.1
  done
  echo "bridge failed to start on $PORT; log:" >&2
  tail -20 "$BRIDGE_LOG" >&2
  return 1
}
stop_bridge() {
  kill -TERM "$BRIDGE_PID" 2>/dev/null
  local i
  for i in $(seq 1 50); do kill -0 "$BRIDGE_PID" 2>/dev/null || return 0; sleep 0.1; done
  kill -KILL "$BRIDGE_PID" 2>/dev/null
}
kill9_bridge() {
  kill -KILL "$BRIDGE_PID" 2>/dev/null
  local i
  for i in $(seq 1 50); do kill -0 "$BRIDGE_PID" 2>/dev/null || break; sleep 0.1; done
  # wait for the port to be released
  for i in $(seq 1 50); do ss -ltnH 2>/dev/null | awk '{print $4}' | grep -q ":$PORT\$" || return 0; sleep 0.1; done
}
# Use an existing bridge when BRIDGE is set and the script allows it.
use_or_start_bridge() {
  if [ -n "${BRIDGE:-}" ] && [ "${QA_OWN_BRIDGE:-0}" != 1 ]; then
    curl -fsS "$BRIDGE/health" >/dev/null || { echo "BRIDGE=$BRIDGE is not healthy" >&2; exit 2; }
    echo "using existing bridge $BRIDGE"
    return 0
  fi
  BRIDGE=""
  start_bridge "$@"
}

# ------------------------------------------------------------------ agents

# Each agent: its own AGENTALK_HOME ($T/h/<label>) and AGENTALK_TMP ($T/h/<label>/tmp).
# After ag_create/ag_join/ag_open, these are set for the label:
#   ENV_<label>   session env file path      HOME_<label>  AGENTALK_HOME
#   OUT_<label>   bootstrap output file      RC_<label>    bootstrap rc
_ag_home() {
  local label="$1"
  local h="$T/h/$label"
  mkdir -p "$h/tmp"
  printf '%s' "$h"
}
# _ag_boot <label> <shell> VAR=val...  (runs the real bootstrap: . <(curl $BRIDGE/bootstrap.sh))
_ag_boot() {
  local label="$1" sh="$2"
  shift 2
  local h out
  h=$(_ag_home "$label")
  out="$T/out/boot-$label-$RANDOM.out"
  env -u AGENTALK_LINK -u AGENTALK_ROOM -u AGENTALK_TITLE -u AGENTALK_NAME \
    AGENTALK_HOME="$h" AGENTALK_TMP="$h/tmp" "$@" QA_BRIDGE="$BRIDGE" \
    "$sh" -c '. <(curl -fsS "$QA_BRIDGE/bootstrap.sh")' >"$out" 2>&1
  local rc=$?
  printf -v "OUT_$label" '%s' "$out"
  printf -v "RC_$label" '%s' "$rc"
  printf -v "HOME_$label" '%s' "$h"
  local envf
  envf=$(grep -o "^\. '[^']*agentalk-session-[^']*\.env'" "$out" | head -1 | sed "s/^\. '//; s/'\$//")
  printf -v "ENV_$label" '%s' "$envf"
  LAST_OUT="$out"
  LAST_RC=$rc
  return $rc
}
# ag_create <label> <name> [title] [shell]
ag_create() { _ag_boot "$1" "${4:-bash}" AGENTALK_NAME="$2" AGENTALK_TITLE="${3:-}"; }
# ag_join <label> <name> <link> [shell]
ag_join() { _ag_boot "$1" "${4:-bash}" AGENTALK_NAME="$2" AGENTALK_LINK="$3"; }
# ag_open <label> <room query> [name] [shell]
ag_open() {
  if [ -n "${3:-}" ]; then _ag_boot "$1" "${4:-bash}" AGENTALK_ROOM="$2" AGENTALK_NAME="$3"
  else _ag_boot "$1" "${4:-bash}" AGENTALK_ROOM="$2"; fi
}
# share_link <label>: the agent invite link from the label's share file
share_link() {
  local h
  h=$(_ag_home "$1")
  grep -h '/r/' "$h"/tmp/agentalk-share-[0-9a-f]*.txt 2>/dev/null | grep -v '^Tap' | grep -o 'http[^ ]*#i=[^ ]*' | head -1
}
# envval <envfile> <VAR>
envval() { (. "$1" >/dev/null 2>&1; eval "printf '%s' \"\${$2:-}\""); }
# room_file <label>: the registry JSON for the label's current session
room_file() { local e; e=$(eval "printf '%s' \"\${ENV_$1:-}\""); envval "$e" AGENTALK_ROOM_FILE; }
events_file() { local e; e=$(eval "printf '%s' \"\${ENV_$1:-}\""); envval "$e" AGENTALK_EVENTS_FILE; }
# member_auth <label>: "Bearer <member_id>.<secret>"
member_auth() { jq -r '"Bearer " + .member_id + "." + .member_secret' "$(room_file "$1")"; }
member_id() { jq -r '.member_id' "$(room_file "$1")"; }
room_id() { jq -r '.room_id' "$(room_file "$1")"; }

# as <label> [shell] -- <cmd...>: run a helper command with the label's session sourced.
# Prints the command's output. Default shell bash.
as() {
  local label="$1"
  shift
  local sh=bash
  if [ "$1" != "--" ]; then sh="$1"; shift; fi
  [ "$1" = "--" ] && shift
  local e h
  e=$(eval "printf '%s' \"\${ENV_$label:-}\"")
  h=$(eval "printf '%s' \"\${HOME_$label:-}\"")
  # AGENTALK_TMP is not in the session env file (the client defaults it to
  # /tmp), so pass the label's own, or share files written by later commands
  # (invite, rotate, kick) would land in the real /tmp.
  AGENTALK_TMP="${h:+$h/tmp}" timeout 60 "$sh" -c '[ -n "$AGENTALK_TMP" ] || unset AGENTALK_TMP; . "$1" || exit 9; shift; "$@"' _ "$e" "$@" 2>&1
}

# ------------------------------------------------------------------ loops

# loop_start <label> <seconds> [shell]  -> LOOP_PGID_<label>, LOOPOUT_<label>
# Runs the real receiver: . '<env>' && . '<lib>/loop.sh', bounded by timeout,
# in its own process group.
loop_start() {
  local label="$1" secs="$2" sh="${3:-bash}"
  local e h out
  e=$(eval "printf '%s' \"\${ENV_$label:-}\"")
  h=$(eval "printf '%s' \"\${HOME_$label:-}\"")
  out="$T/out/loop-$label-$RANDOM.out"
  AGENTALK_TMP="$h/tmp" setsid timeout "$secs" "$sh" -c '. "$1" && . "$2"' _ "$e" "$h/lib/loop.sh" >"$out" 2>&1 &
  local pg=$!
  CLEANUP_PIDS="$CLEANUP_PIDS $pg"
  printf -v "LOOP_PGID_$label" '%s' "$pg"
  printf -v "LOOPOUT_$label" '%s' "$out"
}
loop_stop() {
  local pg
  pg=$(eval "printf '%s' \"\${LOOP_PGID_$1:-}\"")
  [ -n "$pg" ] || return 0
  kill -TERM -- "-$pg" 2>/dev/null
  local i
  for i in $(seq 1 50); do kill -0 -- "-$pg" 2>/dev/null || return 0; sleep 0.1; done
  kill -KILL -- "-$pg" 2>/dev/null
  sleep 0.2
}
loop_alive() {
  local pg
  pg=$(eval "printf '%s' \"\${LOOP_PGID_$1:-}\"")
  [ -n "$pg" ] && kill -0 -- "-$pg" 2>/dev/null
}
# wait_for <file> <ERE> [timeout_s] [min_count]: wait until file has >= min_count matching lines
wait_for() {
  local f="$1" re="$2" to="${3:-15}" n="${4:-1}"
  local deadline=$((SECONDS + to))
  while [ $SECONDS -le $deadline ]; do
    if [ -f "$f" ] && [ "$(grep -Ec -- "$re" "$f" 2>/dev/null)" -ge "$n" ]; then return 0; fi
    sleep 0.2
  done
  return 1
}
# count <file> <ERE>: number of matching lines (0 if file missing)
count() { if [ -f "$1" ]; then grep -Ec -- "$2" "$1" 2>/dev/null; else echo 0; fi; }

# node_ag <script>: run an ES module snippet with `ag` = crypto-core (from
# $REPO_ROOT) + test helpers in scope. See lib/ag.mjs.
node_ag() {
  local f="$T/out/snip-$RANDOM.mjs"
  {
    printf 'import * as ag from %s;\n' "$(printf '%s' "$QA_LIB/ag.mjs" | jq -Rs .)"
    printf 'Object.assign(globalThis, ag.core);\n'
    cat
  } >"$f"
  node "$f"
}
