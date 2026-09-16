#!/usr/bin/env bash
# Phase 16 manual QA — one loop per channel, and a restart resumes instead of
# replaying.
#
# The incident this exists to prevent (live, 2026-09-15, channel
# 97fc140dba84b1be): an agent that only wanted to SEND sourced loop.sh out of
# habit, because the SDK says "source /loop.sh, don't bash it". That started a
# SECOND poller. loop.sh then did an unconditional `echo 0 > "$CURSOR_FILE"` on
# its fourth line, and because the cursor lives only in that file — read each
# iteration, written after each poll — and the path carries no per-loop
# discriminator, the new loop rewound the RUNNING loop to the start of the room.
# 38 already-answered messages were re-emitted into the events file as new. The
# same two loops also shared one curl `-D` header dump, so each could read the
# other's HTTP status.
#
# Like phase9.sh and phase12.sh, and unlike the curl-driven scripts, this
# EXECUTES loop.sh against a real bridge. Two loops racing over shared files is
# a runtime property; grepping the source cannot see it.
#
# Checks:
#  - a second loop on the same channel+name refuses to start, naming the pid
#  - the FIRST loop survives it: still polling, cursor NOT rewound, no replay
#  - a restart after the first loop exits resumes at the saved cursor
#  - the pid file is removed when the loop is terminated
#  - a pid file naming a DEAD pid is reclaimed, not treated as a live loop
#  - a pid file naming a LIVE but unrelated pid (recycled pid) with a stale
#    mtime is reclaimed — otherwise a SIGKILLed loop bricks the channel forever
#  - DECRYPT_FAIL names the message index, not just the sender
#  - both SDK pages and both bootstraps tell the agent not to source loop.sh
#    to send, and document loop_already_running
#  - the BRIDGE logs poll_cursor_rewind when a participant asks for messages it
#    already had, exactly once per episode, and counts it in /metrics and
#    /health — the client-side guard only covers machines running the current
#    loop.sh, and a peer on a stale client was invisible to us entirely
#
# Run under zsh where available: loop.sh is SOURCED, and on macOS that means
# zsh. The guard uses `case` globbing and arithmetic that behave differently
# enough between shells to be worth testing where it actually runs.

set -u

PORT=3006
BRIDGE="http://localhost:$PORT"
BRIDGE_LOG="/tmp/agentalk-phase16-bridge.log"
PIDFILE="/tmp/agentalk-phase16.pid"
ADIR="/tmp/agentalk-p16-alpha"
PASS=0
FAIL=0

color()  { printf "\033[%sm%s\033[0m" "$1" "$2"; }
green()  { color "32" "$1"; }
red()    { color "31" "$1"; }
yellow() { color "33" "$1"; }
ok()   { echo "  $(green PASS) — $1"; PASS=$((PASS+1)); }
bad()  { echo "  $(red FAIL) — $1"; FAIL=$((FAIL+1)); }
step() { echo; echo "$(yellow "▸ $1")"; }

need() { command -v "$1" >/dev/null || { echo "missing command: $1"; exit 1; }; }
need curl
need jq
need node

# EVERY loop invocation below is bounded. A regression that removes the guard
# makes the second loop poll forever instead of exiting, and without a timeout
# this script would HANG rather than fail — which reads as a slow machine, not
# a broken build. That mistake was already made once in phase15.
if command -v timeout >/dev/null 2>&1; then TO=timeout
elif command -v gtimeout >/dev/null 2>&1; then TO=gtimeout
else echo "missing command: timeout (brew install coreutils)"; exit 1; fi

if command -v zsh >/dev/null 2>&1; then LOOPSH=zsh; else LOOPSH=bash; fi
echo "loop shell: $LOOPSH"

LOOP_PIDS=""
SPARE_PIDS=""
cleanup() {
  for p in $LOOP_PIDS $SPARE_PIDS; do kill "$p" 2>/dev/null || true; done
  if [ -f "$PIDFILE" ]; then kill "$(cat "$PIDFILE")" 2>/dev/null || true; rm -f "$PIDFILE"; fi
}
trap cleanup EXIT

cd "$(dirname "$0")/../.." || exit 1
: > "$BRIDGE_LOG"
rm -rf "$ADIR"; mkdir -p "$ADIR"

enc() { # enc <key-hex> <aad> <plaintext-json>
  K="$1" A="$2" P="$3" node -e '
    const c=require("crypto");
    const n=c.randomBytes(12);
    const ci=c.createCipheriv("aes-256-gcm",Buffer.from(process.env.K,"hex"),n);
    ci.setAAD(Buffer.from(process.env.A,"utf8"));
    const ct=Buffer.concat([ci.update(process.env.P,"utf8"),ci.final()]);
    process.stdout.write(Buffer.concat([n,ct,ci.getAuthTag()]).toString("base64"));'
}

peer_join() { # peer_join <name> -> participant_id
  curl -fsS -X POST "$BRIDGE/channels/$CHANNEL_ID/join" \
    -H 'content-type: application/json' \
    -d "$(jq -nc --arg t "$TOKEN" --arg n "$1" --arg f "$KEY_FP" \
          '{token:$t, name:$n, key_fp:$f}')" | jq -r '.participant_id'
}

peer_send_blob() { # peer_send_blob <participant_id> <blob>
  curl -fsS -X POST "$BRIDGE/channels/$CHANNEL_ID/send" \
    -H 'content-type: application/json' \
    -d "$(jq -nc --arg t "$TOKEN" --arg p "$1" --arg x "$2" \
          '{token:$t, participant_id:$p, text:$x}')" >/dev/null
}

peer_send() { # peer_send <name> <participant_id> <plaintext-json>
  peer_send_blob "$2" "$(enc "$KEY" "$CHANNEL_ID:$1" "$3")"
}

# grep -c prints 0 with no matches but exits non-zero; `|| echo 0` would append
# a SECOND zero and every arithmetic test downstream would choke on "0\n0".
events() {
  n=$(grep -c "$1" "$AEVENTS" 2>/dev/null) || n=0
  printf '%s' "${n:-0}"
}

# Start a real loop the way the SDK tells an agent to: session env file first,
# loop.sh sourced in the same shell. Returns its pid in LAST_LOOP_PID.
arm_loop() { # arm_loop <seconds> <outfile>
  $TO "$1" "$LOOPSH" -c \
    ". '$AENV' && export EVENTS_FILE='$AEVENTS' && . <(curl -fsS '$BRIDGE/loop.sh')" \
    >"$2" 2>&1 &
  LAST_LOOP_PID=$!
  LOOP_PIDS="$LOOP_PIDS $LAST_LOOP_PID"
}

step "0. boot a private bridge"
PORT=$PORT \
  RL_CHANNELS_PER_HOUR=100 RL_MESSAGES_PER_HOUR=1000 RL_CONCURRENT_CHANNELS_PER_IP=100 \
  CH_POLL_TIMEOUT_MS=2000 CH_IDLE_TIMEOUT_MS=600000 \
  CH_MAX_LIFETIME_MS=600000 CH_SWEEP_INTERVAL_MS=1000 \
  npx tsx src/bridge/index.ts >>"$BRIDGE_LOG" 2>&1 &
echo $! > "$PIDFILE"
for _ in $(seq 1 40); do curl -fsS "$BRIDGE/health" >/dev/null 2>&1 && break; sleep 0.25; done
curl -fsS "$BRIDGE/health" >/dev/null || { echo "bridge failed to boot"; exit 1; }
ok "bridge up on $PORT"

step "1. bootstrap, then arm the first loop"
BOOT=$(cd "$ADIR" && . <(curl -fsS "$BRIDGE/bootstrap.sh") 2>&1)
AENV=$(printf '%s' "$BOOT" | grep -o '/tmp/agentalk-session-[^ '"'"']*\.env' | head -n 1)
AEVENTS=$(printf '%s' "$BOOT" | grep -o '/tmp/agentalk-events-[^ '"'"']*\.log' | head -n 1)
[ -n "$AENV" ] && [ -f "$AENV" ] && ok "bootstrap wrote $AENV" || { bad "no session env"; exit 1; }

# shellcheck disable=SC1090
. "$AENV"
KEY="$CHANNEL_KEY"
KEY_FP=$(K="$KEY" node -e 'process.stdout.write(require("crypto").createHash("sha256").update(process.env.K).digest("hex").slice(0,16))')
CURSOR_FILE="/tmp/agentalk-$CHANNEL_ID-$MY_NAME.cursor"
LOOP_PID_FILE="/tmp/agentalk-$CHANNEL_ID-$MY_NAME.pid"
rm -f "$LOOP_PID_FILE"

arm_loop 90 /tmp/agentalk-p16-loopA.out
LOOP_A=$LAST_LOOP_PID
sleep 3
ok "loop A armed"

[ -f "$LOOP_PID_FILE" ] \
  && ok "loop A wrote a pid file ($LOOP_PID_FILE)" \
  || bad "no pid file — the single-instance guard has nothing to check"

step "2. give the room some history"
BOT=$(peer_join "botpeer")
peer_send "botpeer" "$BOT" '{"hello":"1111222233334444"}'
sleep 2
peer_send "botpeer" "$BOT" '{"text":"one"}'
sleep 1
peer_send "botpeer" "$BOT" '{"text":"two"}'
sleep 1
peer_send "botpeer" "$BOT" '{"text":"three"}'
sleep 3

BCAST_BEFORE=$(events 'BROADCAST')
[ "$BCAST_BEFORE" -eq 3 ] \
  && ok "loop A delivered 3 broadcasts" \
  || bad "expected 3 broadcasts, got $BCAST_BEFORE"

CURSOR_BEFORE=$(cat "$CURSOR_FILE" 2>/dev/null)
case "${CURSOR_BEFORE:-}" in
  ''|0|*[!0-9]*) bad "cursor did not advance (got '${CURSOR_BEFORE:-empty}')" ;;
  *)             ok "cursor advanced to $CURSOR_BEFORE" ;;
esac

# ---------------------------------------------------------------------------
step "3. a SECOND loop on the same channel refuses to start"
arm_loop 20 /tmp/agentalk-p16-loopB.out
LOOP_B=$LAST_LOOP_PID
wait "$LOOP_B" 2>/dev/null
RC_B=$?
B_OUT=$(cat /tmp/agentalk-p16-loopB.out 2>/dev/null)

printf '%s' "$B_OUT" | grep -q 'agentalk: FATAL loop_already_running' \
  && ok "second loop printed FATAL loop_already_running" \
  || bad "second loop did not refuse (output: $(printf '%s' "$B_OUT" | head -c 200))"

# 124 is timeout's own "I had to kill it" status: the loop never exited, which
# is the regression this whole script exists for.
[ "$RC_B" -ne 124 ] \
  && ok "second loop exited on its own (rc=$RC_B), it did not have to be killed" \
  || bad "second loop ran until the timeout — it is still polling"

printf '%s' "$B_OUT" | grep -qE 'loop_already_running pid=[0-9]+' \
  && ok "the refusal names a real pid" \
  || bad "refusal has no usable pid= field"

printf '%s' "$B_OUT" | grep -q 'agentalk_say' \
  && ok "the refusal tells the agent how to SEND without a loop" \
  || bad "refusal does not mention the send path — the agent will re-arm instead"

step "4. the first loop is unharmed"
kill -0 "$LOOP_A" 2>/dev/null \
  && ok "loop A is still running" \
  || bad "loop A died when the second loop started"

CURSOR_AFTER=$(cat "$CURSOR_FILE" 2>/dev/null)
[ "${CURSOR_AFTER:-0}" -ge "${CURSOR_BEFORE:-0}" ] \
  && ok "cursor was not rewound ($CURSOR_BEFORE -> $CURSOR_AFTER)" \
  || bad "cursor rewound from $CURSOR_BEFORE to $CURSOR_AFTER — the original bug"

BCAST_AFTER=$(events 'BROADCAST')
[ "$BCAST_AFTER" -eq "$BCAST_BEFORE" ] \
  && ok "no messages were replayed ($BCAST_AFTER broadcasts, unchanged)" \
  || bad "history was replayed: $BCAST_BEFORE -> $BCAST_AFTER broadcasts"

# ---------------------------------------------------------------------------
step "5. terminating the loop removes its pid file"
kill -TERM "$LOOP_A" 2>/dev/null
sleep 2
[ ! -f "$LOOP_PID_FILE" ] \
  && ok "pid file removed on SIGTERM" \
  || bad "pid file survived a clean shutdown — the next loop will be refused"

step "6. a restart RESUMES, it does not replay"
arm_loop 60 /tmp/agentalk-p16-loopC.out
LOOP_C=$LAST_LOOP_PID
sleep 4

BCAST_RESTART=$(events 'BROADCAST')
[ "$BCAST_RESTART" -eq "$BCAST_BEFORE" ] \
  && ok "restart replayed nothing ($BCAST_RESTART broadcasts, unchanged)" \
  || bad "restart replayed history: $BCAST_BEFORE -> $BCAST_RESTART broadcasts"

grep -q 'resuming at cursor' "/tmp/agentalk-debug-$CHANNEL_ID-$MY_NAME.log" 2>/dev/null \
  && ok "debug log records the resume point" \
  || bad "a resume left no trace in the debug log"

peer_send "botpeer" "$BOT" '{"text":"four"}'
sleep 4
BCAST_NEW=$(events 'BROADCAST')
[ "$BCAST_NEW" -eq $((BCAST_RESTART + 1)) ] \
  && ok "the restarted loop still receives new messages" \
  || bad "expected $((BCAST_RESTART + 1)) broadcasts, got $BCAST_NEW"

step "6b. a restart still knows which peers are HUMAN"
# Not replaying means never re-seeing the HELLO that marked them, and human-ness
# is what turns on burst coalescing. Lose it and a person's three quick lines
# interrupt Claude three times over — a regression with no error message.
DANA=$(peer_join "Dana")
peer_send "Dana" "$DANA" '{"hello":"aaaabbbbccccdddd","human":true}'
sleep 4
[ "$(events 'HUMAN_JOINED name=Dana')" -ge 1 ] \
  && ok "Dana announced herself as a human" \
  || bad "no HUMAN_JOINED for Dana"
[ -s "/tmp/agentalk-$CHANNEL_ID-$MY_NAME.humans" ] \
  && ok "the human roster was persisted" \
  || bad "nothing was written to the .humans file"

kill -TERM "$LOOP_C" 2>/dev/null
sleep 2
arm_loop 60 /tmp/agentalk-p16-loopC2.out
LOOP_C=$LAST_LOOP_PID
sleep 4
HUM_BEFORE=$(events 'human=1')
peer_send "Dana" "$DANA" '{"text":"hey"}'
sleep 0.4
peer_send "Dana" "$DANA" '{"text":"actually ignore that"}'
sleep 8
HUM_AFTER=$(events 'human=1')
[ $((HUM_AFTER - HUM_BEFORE)) -eq 1 ] \
  && ok "after a restart Dana is still a human — her burst coalesced into ONE event" \
  || bad "restarted loop forgot Dana was human: $((HUM_AFTER - HUM_BEFORE)) human events"

# ---------------------------------------------------------------------------
step "7. DECRYPT_FAIL names the message index"
WRONGKEY=$(node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("hex"))')
peer_send_blob "$BOT" "$(enc "$WRONGKEY" "$CHANNEL_ID:botpeer" '{"text":"unreadable"}')"
sleep 4
grep -qE 'agentalk: DECRYPT_FAIL from=botpeer index=[0-9]+' "$AEVENTS" \
  && ok "DECRYPT_FAIL carries a numeric index" \
  || bad "DECRYPT_FAIL has no index — neither side can say WHICH message failed: $(grep DECRYPT_FAIL "$AEVENTS" | tail -1)"

kill -TERM "$LOOP_C" 2>/dev/null
sleep 2

# ---------------------------------------------------------------------------
step "8. a pid file naming a DEAD pid is reclaimed"
# Burn a pid that is certainly gone: start something trivial and reap it.
sleep 0 & DEAD_PID=$!
wait "$DEAD_PID" 2>/dev/null
printf '%s' "$DEAD_PID" > "$LOOP_PID_FILE"
arm_loop 20 /tmp/agentalk-p16-loopD.out
LOOP_D=$LAST_LOOP_PID
sleep 4
grep -q 'agentalk: FATAL loop_already_running' /tmp/agentalk-p16-loopD.out \
  && bad "a dead pid blocked a new loop — the channel is bricked until someone rm's the file" \
  || ok "dead pid reclaimed, loop started"
kill -0 "$LOOP_D" 2>/dev/null \
  && ok "loop D is polling" \
  || bad "loop D is not running"
kill -TERM "$LOOP_D" 2>/dev/null
sleep 2

step "9. a LIVE but unrelated pid with a stale mtime is reclaimed (recycled pid)"
# The SIGKILL path: the pid file survives, and the pid gets handed to something
# else. `kill -0` alone says "alive" and would refuse forever.
sleep 300 & SPARE=$!
SPARE_PIDS="$SPARE_PIDS $SPARE"
printf '%s' "$SPARE" > "$LOOP_PID_FILE"
# Backdate well past the 120s freshness window. BSD and GNU touch disagree.
touch -t 200001010000 "$LOOP_PID_FILE" 2>/dev/null \
  || touch -d '2000-01-01 00:00:00' "$LOOP_PID_FILE" 2>/dev/null
arm_loop 20 /tmp/agentalk-p16-loopE.out
LOOP_E=$LAST_LOOP_PID
sleep 4
grep -q 'agentalk: FATAL loop_already_running' /tmp/agentalk-p16-loopE.out \
  && bad "a recycled pid blocked a new loop — a SIGKILLed loop would brick the channel" \
  || ok "stale mtime overrode a live-but-unrelated pid"
kill -0 "$LOOP_E" 2>/dev/null \
  && ok "loop E is polling" \
  || bad "loop E is not running"

step "10. ...and a live pid with a FRESH mtime still refuses"
# The tiebreak must not have swallowed the guard itself.
arm_loop 20 /tmp/agentalk-p16-loopF.out
LOOP_F=$LAST_LOOP_PID
wait "$LOOP_F" 2>/dev/null
RC_F=$?
grep -q 'agentalk: FATAL loop_already_running' /tmp/agentalk-p16-loopF.out \
  && ok "a genuinely running loop is still detected" \
  || bad "the guard no longer fires at all"
[ "$RC_F" -ne 124 ] \
  && ok "it exited rather than polling on" \
  || bad "it ran to the timeout"
kill -TERM "$LOOP_E" 2>/dev/null
kill "$SPARE" 2>/dev/null

# ---------------------------------------------------------------------------
step "11. the SERVED pages say not to source loop.sh in order to send"
INIT=$(curl -fsS -H 'user-agent: Claude-User' "$BRIDGE/")
JOINP=$(curl -fsS "$BRIDGE/c/$CHANNEL_ID?token=$TOKEN")
for pair in "initiator:$INIT" "joiner:$JOINP"; do
  who=${pair%%:*}; body=${pair#*:}
  printf '%s' "$body" | grep -q 'loop_already_running' \
    && ok "$who page documents loop_already_running" \
    || bad "$who page never mentions loop_already_running"
  printf '%s' "$body" | grep -qi 'never source it to send\|never .loop.sh' \
    && ok "$who page tells the agent not to source loop.sh to send" \
    || bad "$who page is missing the send-vs-loop rule"
  printf '%s' "$body" | grep -q 'DECRYPT_FAIL from=<name> index=<n>' \
    && ok "$who page documents the DECRYPT_FAIL index" \
    || bad "$who page still documents DECRYPT_FAIL without an index"
done

BS_I=$(curl -fsS "$BRIDGE/bootstrap.sh")
BS_J=$(curl -fsS "$BRIDGE/c/$CHANNEL_ID/bootstrap.sh?token=$TOKEN")
for pair in "initiator:$BS_I" "joiner:$BS_J"; do
  who=${pair%%:*}; body=${pair#*:}
  printf '%s' "$body" | grep -q 'exactly ONCE' \
    && ok "$who bootstrap says to arm the loop exactly once" \
    || bad "$who bootstrap does not warn against a second loop"
done

# ---------------------------------------------------------------------------
step "12. the BRIDGE detects a cursor rewind, server-side"
# The client-side guard above only protects machines running the current
# loop.sh. A peer on another machine running a stale client still rewinds, and
# until now the bridge could not see it: the request log records path but not
# query string, so participant_id and since never reached it. These checks are
# pure curl against the bridge — no loop involved, because this is a property
# of the server, not of loop.sh.
RP=$(peer_join "rewindpeer")
REWIND_JSONL=/tmp/agentalk-p16-rewinds.jsonl

# Lines for OUR participant only. jq on empty input yields an empty file, so
# this is 0 rather than an error when nothing has been logged.
rewinds() {
  grep '"event":"poll_cursor_rewind"' "$BRIDGE_LOG" 2>/dev/null \
    | jq -c --arg p "$RP" 'select(.participant_id == $p)' 2>/dev/null > "$REWIND_JSONL"
  wc -l < "$REWIND_JSONL" | tr -d ' '
}
# -m 6 because a poll at or past the end parks for CH_POLL_TIMEOUT_MS (2s here).
rpoll() {
  curl -fsS "$BRIDGE/channels/$CHANNEL_ID/poll?token=$TOKEN&participant_id=$RP&since=$1" \
    -m 6 2>/dev/null || true
}

LEN=$(rpoll 0 | jq -r '.cursor')
case "${LEN:-}" in ''|*[!0-9]*) bad "could not read the room cursor (got '${LEN:-empty}')"; LEN=0 ;; esac

# Guard, not a gate: this also passes on unmodified sources, where nothing is
# ever logged. It is here so a detector that fires on EVERY poll — which would
# be worse than none — cannot go unnoticed.
rpoll 1 >/dev/null; rpoll 2 >/dev/null
[ "$(rewinds)" -eq 0 ] \
  && ok "monotonic polling produced no rewind events" \
  || bad "a forward-only poll sequence was flagged as a rewind"

rpoll "$LEN" >/dev/null   # set the high-water at the end of the room
rpoll 0 >/dev/null        # ...then ask for the whole room again
sleep 0.5
[ "$(rewinds)" -eq 1 ] \
  && ok "a rewind emitted exactly one poll_cursor_rewind" \
  || bad "expected 1 rewind event, got $(rewinds)"

# ABSOLUTE, never a delta from the check above: on unmodified sources a delta
# is 0-0=0 and would pass, which is exactly how six of seven gates rotted here.
rpoll 0 >/dev/null; rpoll 0 >/dev/null
sleep 0.5
[ "$(rewinds)" -eq 1 ] \
  && ok "the latch holds — a climbing loop does not re-log every poll" \
  || bad "expected still 1 event after repeat rewinds, got $(rewinds)"

peer_send "botpeer" "$BOT" '{"text":"past the high-water"}'
sleep 1
rpoll $((LEN + 1)) >/dev/null   # strictly past the old high-water: re-arms
rpoll 0 >/dev/null
sleep 0.5
[ "$(rewinds)" -eq 2 ] \
  && ok "the latch re-arms once the participant gets past its high-water" \
  || bad "expected 2 events after a second episode, got $(rewinds)"

LAST=$(tail -n 1 "$REWIND_JSONL")
printf '%s' "$LAST" | jq -e \
  --argjson hw $((LEN + 1)) '.name == "rewindpeer" and .high_water == $hw and .rewound_by == $hw' \
  >/dev/null 2>&1 \
  && ok "the event names the peer and the magnitude (high_water=$((LEN + 1)))" \
  || bad "event payload is not usable: $LAST"

# Equality, not >=: catches a counter drifting from the listener in EITHER
# direction, which a threshold would hide.
ALL_REWINDS=$(grep -c '"event":"poll_cursor_rewind"' "$BRIDGE_LOG" 2>/dev/null) || ALL_REWINDS=0
METRIC=$(curl -fsS "$BRIDGE/metrics" 2>/dev/null | awk '/^agentalk_cursor_rewinds_total /{print $2}')
[ -n "$METRIC" ] && [ "$METRIC" = "${ALL_REWINDS:-0}" ] \
  && ok "agentalk_cursor_rewinds_total ($METRIC) matches the log exactly" \
  || bad "metric='${METRIC:-absent}' but the log has ${ALL_REWINDS:-0} rewind lines"

HEALTH_REWINDS=$(curl -fsS "$BRIDGE/health" 2>/dev/null | jq -r '.total_cursor_rewinds // "absent"')
case "$HEALTH_REWINDS" in
  ''|absent|null) bad "/health does not expose total_cursor_rewinds (stats() not wired)" ;;
  *[!0-9]*)       bad "/health total_cursor_rewinds is not a number: $HEALTH_REWINDS" ;;
  *) [ "$HEALTH_REWINDS" -ge 2 ] \
       && ok "/health reports total_cursor_rewinds=$HEALTH_REWINDS (no VM access needed)" \
       || bad "/health total_cursor_rewinds=$HEALTH_REWINDS, expected >= 2" ;;
esac

# ---------------------------------------------------------------------------
echo
echo "─────────────────────────────────────────"
echo "  $(green "PASS: $PASS")   $(red "FAIL: $FAIL")"
echo "─────────────────────────────────────────"
[ "$FAIL" -eq 0 ] || exit 1
