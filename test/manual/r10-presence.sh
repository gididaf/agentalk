#!/usr/bin/env bash
# r10 — presence: server states and the receiver's PRESENCE events.
#
# Semantics (2026-11-26): online/away = a live connection (away = a person's
# hidden tab); offline = no poll for RM_ONLINE_WINDOW_MS (default 15 s) OR the
# last poll's connection closed. Every change is pushed to all parked polls at
# once, and the receiver reports it on first sight.
#
# Bridge A (short windows): baseline silence, exactly one offline / one online
#   line per transition (absolute counts), away never emits, never-online
#   members never emit.
# Bridge B (LONG poll hold, default 15 s window): killing a member's receiver
#   must reach the observer as PRESENCE offline within a few seconds. Only the
#   closed-connection detection + the push can do that; a timeout-driven path
#   needs 30 s+.
#
# Mutants it must catch:
#   M1 rooms.ts: drop the abort listener in poll()        -> B fails
#   M2 rooms.ts: presenceTick() never resolves waiters    -> B fails
#   M3 client.mjs: restore a two-poll hold in onPresence  -> B fails
. "$(dirname "$0")/lib/common.sh"

ZSH_OR_BASH=bash
[ "$HAVE_ZSH" = 1 ] && ZSH_OR_BASH=zsh

fresh_bridge() {
  PORT=""
  DATA_DIR=""
  start_bridge "$@" || { fail "bridge start"; finish; }
}
current_key() { jq -r '.keys[(.keys|keys|map(tonumber)|max|tostring)]' "$1"; }
# raw_member <out.json> <room file of an existing member> <name>: join a person via raw API
raw_member() {
  node_ag >"$1" <<EOF
const m = await ag.rawJoin("$BRIDGE", "$(jq -r .room_id "$2")", "$(jq -r .invite "$2")", "$(current_key "$2")", "$3", "human");
console.log(JSON.stringify({ member_id: m.member_id, member_secret: m.member_secret }));
EOF
}
raw_auth() { jq -r '"Bearer " + .member_id + "." + .member_secret' "$1"; }
# presence_of <auth> <room> <name>: presence in /members
presence_of() {
  curl -fsS -H "authorization: $1" "$BRIDGE/rooms/$2/members" | jq -r --arg n "$3" '.members[]|select(.name==$n)|.presence'
}
# poll_presence <auth> <room> <name> [away]: presence as carried in a (short) poll
poll_presence() {
  local last
  last=$(curl -fsS -H "authorization: $1" "$BRIDGE/rooms/$2" | jq -r .last_seq)
  curl -fsS -H "authorization: $1" "$BRIDGE/rooms/$2/poll?since=$last&wait=1${4:+&away=1}" |
    jq -r --arg n "$3" '.presence[]|select(.name==$n)|.state'
}
wait_presence() { # <auth> <room> <name> <state> <timeout>
  local deadline=$((SECONDS + $5))
  while [ $SECONDS -le $deadline ]; do
    [ "$(presence_of "$1" "$2" "$3")" = "$4" ] && return 0
    sleep 0.3
  done
  return 1
}

# ================================================================= bridge A
step "A. online -> offline -> online, away, never-online"
fresh_bridge RM_POLL_TIMEOUT_MS=1000 RM_ONLINE_WINDOW_MS=2000
ag_create a qa-pres-alpha "Presence room" || { fail "create"; finish; }
ag_join b qa-pres-beta "$(share_link a)" "$ZSH_OR_BASH" || { fail "join"; finish; }
RF_A=$(room_file a)
ROOM=$(jq -r .room_id "$RF_A")
AUTH_A=$(member_auth a)
AUTH_B=$(member_auth b)
raw_member "$T/carol.json" "$RF_A" Carol
check "never-polling member Carol joined" grep -q member_id "$T/carol.json"
sleep 2.5 # past the online window: nobody has polled yet
expect_eq "Carol (never polled) is offline" "$(presence_of "$AUTH_A" "$ROOM" Carol)" offline
expect_eq "beta (no loop yet) is offline" "$(presence_of "$AUTH_A" "$ROOM" qa-pres-beta)" offline

loop_start b 120 bash
EV_B=$(events_file b)
check "beta's loop catches up" wait_for "$EV_B" '^agentalk: CATCHUP ' 20
check "beta shows online in /members while its loop runs" wait_presence "$AUTH_A" "$ROOM" qa-pres-beta online 10

loop_start a 120 "$ZSH_OR_BASH"
EV_A=$(events_file a)
check "alpha's loop catches up ($ZSH_OR_BASH)" wait_for "$EV_A" '^agentalk: CATCHUP ' 20
sleep 4
expect_eq "baseline: alpha emits no PRESENCE for state it found" "$(count "$EV_A" '^agentalk: PRESENCE ')" 0
expect_eq "beta online in poll presence" "$(poll_presence "$AUTH_A" "$ROOM" qa-pres-beta)" online
expect_eq "alpha online in /members" "$(presence_of "$AUTH_B" "$ROOM" qa-pres-alpha)" online

step "A2. stop beta -> exactly one offline"
loop_stop b
check "alpha emits PRESENCE beta offline" wait_for "$EV_A" '^agentalk: PRESENCE name=qa-pres-beta state=offline$' 25
expect_eq "beta offline in /members" "$(presence_of "$AUTH_A" "$ROOM" qa-pres-beta)" offline
sleep 4
expect_eq "exactly one offline line for beta" "$(count "$EV_A" '^agentalk: PRESENCE name=qa-pres-beta state=offline$')" 1
expect_eq "no online line for beta yet" "$(count "$EV_A" '^agentalk: PRESENCE name=qa-pres-beta state=online$')" 0

step "A3. beta comes back ($ZSH_OR_BASH) -> exactly one online"
loop_start b 120 "$ZSH_OR_BASH"
check "alpha emits PRESENCE beta online" wait_for "$EV_A" '^agentalk: PRESENCE name=qa-pres-beta state=online$' 20
sleep 4
expect_eq "still exactly one offline line for beta" "$(count "$EV_A" '^agentalk: PRESENCE name=qa-pres-beta state=offline$')" 1
expect_eq "exactly one online line for beta" "$(count "$EV_A" '^agentalk: PRESENCE name=qa-pres-beta state=online$')" 1

step "A4. beta switches to away=1 polls (overlapping, so it never drops) -> away, no PRESENCE"
(
  end=$((SECONDS + 12))
  while [ $SECONDS -lt $end ]; do
    last=$(curl -fsS -H "authorization: $AUTH_B" "$BRIDGE/rooms/$ROOM" 2>/dev/null | jq -r .last_seq)
    curl -sS -o /dev/null -H "authorization: $AUTH_B" "$BRIDGE/rooms/$ROOM/poll?since=$last&wait=1&away=1" 2>/dev/null
  done
) &
AWAY_PID=$!
sleep 1
loop_stop b
sleep 3
expect_eq "beta is away in /members" "$(presence_of "$AUTH_A" "$ROOM" qa-pres-beta)" away
sleep 4
expect_eq "away emitted no PRESENCE: offline lines still 1" "$(count "$EV_A" '^agentalk: PRESENCE name=qa-pres-beta state=offline$')" 1
expect_eq "away emitted no PRESENCE: online lines still 1" "$(count "$EV_A" '^agentalk: PRESENCE name=qa-pres-beta state=online$')" 1
expect_eq "no state=away event exists at all" "$(count "$EV_A" 'state=away')" 0
kill "$AWAY_PID" 2>/dev/null
wait "$AWAY_PID" 2>/dev/null

expect_eq "never-online Carol: zero PRESENCE lines" "$(count "$EV_A" '^agentalk: PRESENCE name=Carol ')" 0
expect_eq "no PRESENCE about alpha itself" "$(count "$EV_A" '^agentalk: PRESENCE name=qa-pres-alpha ')" 0
expect_eq "alpha emitted exactly 2 PRESENCE lines in total" "$(count "$EV_A" '^agentalk: PRESENCE ')" 2
loop_stop a
stop_bridge

# ================================================================= bridge B
step "B. a killed receiver reaches the observer within seconds (abort + push)"
fresh_bridge RM_POLL_TIMEOUT_MS=30000
ag_create a2 qa-fast-alpha "Fast room" || { fail "create fast room"; finish; }
ag_join b2 qa-fast-beta "$(share_link a2)" || { fail "join fast room"; finish; }
RF_A2=$(room_file a2)
ROOM2=$(jq -r .room_id "$RF_A2")
AUTH_A2=$(member_auth a2)
loop_start a2 90 bash
loop_start b2 90 "$ZSH_OR_BASH"
EV_A2=$(events_file a2)
check "observer catches up" wait_for "$EV_A2" '^agentalk: CATCHUP ' 20
check "beta online" wait_presence "$AUTH_A2" "$ROOM2" qa-fast-beta online 10
sleep 2
T0=$SECONDS
loop_stop b2
check "observer emits PRESENCE beta offline within 6 s of the kill" wait_for "$EV_A2" '^agentalk: PRESENCE name=qa-fast-beta state=offline$' 6
expect_eq "beta offline in /members" "$(presence_of "$AUTH_A2" "$ROOM2" qa-fast-beta)" offline
loop_start b2 90 bash
check "observer emits PRESENCE beta online within 6 s of the restart" wait_for "$EV_A2" '^agentalk: PRESENCE name=qa-fast-beta state=online$' 6
expect_eq "exactly one offline line" "$(count "$EV_A2" '^agentalk: PRESENCE name=qa-fast-beta state=offline$')" 1
check "observer loop still alive" loop_alive a2
loop_stop a2
loop_stop b2
stop_bridge

finish
