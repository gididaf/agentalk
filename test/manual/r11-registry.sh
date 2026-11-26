#!/usr/bin/env bash
# r11 — the local room registry and the receiver's lifecycle on one machine.
#
# Covers: create / join / open (by exact title, by room-id prefix), ROOM_AMBIGUOUS,
# ROOM_NOT_FOUND with the room list — bootstraps run under zsh AND bash;
# file modes (~/.agentalk 0700, rooms/ 0700, rooms/*.json 0600, session env
# 0600) and the session env file holding NO secret; CATCHUP emitted always,
# including unread=0 (absolute); offline messages -> CATCHUP unread=N with the
# right N, listed below `---- unread below ----`; no replay on loop restart
# (cursor persisted); a second loop on one identity -> FATAL
# loop_already_running, the first keeps working, and no receiver_stopped line
# from the refused duplicate; a stale pid file (dead pid, or mtime > 120 s)
# does not block; two names in one room on one machine are two members that do
# not cross-talk; agentalk_leave removes the registry entry and stops the loop;
# re-joining a link with an identity this machine already has -> mode=open,
# no duplicate member.
#
# Loops alternate zsh / bash. Every loop is bounded by `timeout`.
#
# MUTANTS (run via REPO_ROOT=<copy from lib/mutate.sh>):
#   (a) client.mjs cmdLoop ignores the saved cursor
#       (`if (!Number.isInteger(cursor) || cursor < 0) cursor = entry.joined_seq || 0;`
#        -> `cursor = entry.joined_seq || 0;`)
#       -> caught by the no-replay checks. Result (2026-11-26): FAILS 4 of 94 checks
#       (restart CATCHUP unread=0, msg-one below the marker, offline unread=3, context).
#   (b) client.mjs cmdLoop drops the pid guard
#       (`if (running && running !== process.pid) {` -> `if (false) {`)
#       -> caught by loop_already_running / receiver_stopped checks.
#       Result (2026-11-26): FAILS 8 of 94 checks (duplicate not refused, control
#       FATAL missing, the duplicate clobbers the pid file and the cursor).
#   Real tree: 94 passed, 0 failed (3 consecutive runs, ~11 s each).
. "$(dirname "$0")/lib/common.sh"

# alias_label <new> <old>: a second handle on the same session (env + home)
alias_label() {
  printf -v "ENV_$1" '%s' "$(eval "printf '%s' \"\${ENV_$2}\"")"
  printf -v "HOME_$1" '%s' "$(eval "printf '%s' \"\${HOME_$2}\"")"
}
loopout() { eval "printf '%s' \"\${LOOPOUT_$1}\""; }
# wait until a loop's process group is gone
wait_gone() {
  local i
  for i in $(seq 1 $((${2:-10} * 5))); do loop_alive "$1" || return 0; sleep 0.2; done
  return 1
}
mode_of() { grep -o '^READY room=[0-9a-f]* name=[^ ]* mode=[a-z]*' "$1" | head -1; }
members_json() { http GET "$BRIDGE/rooms/$1/members" -H "authorization: $2"; printf '%s' "$HTTP_BODY"; }
fmode() { stat -c %a "$1"; }
# boot_in <label> <existing home> <shell> VAR=val...: a NEW session in an
# EXISTING AGENTALK_HOME (same machine). Not a symlinked $T/h/<label>: the
# client silently does nothing when its lib path is a symlink (see report).
boot_in() {
  local label="$1" h="$2" sh="$3"
  shift 3
  local out="$T/out/boot-$label-$RANDOM.out"
  env -u AGENTALK_LINK -u AGENTALK_ROOM -u AGENTALK_TITLE -u AGENTALK_NAME \
    AGENTALK_HOME="$h" AGENTALK_TMP="$h/tmp" "$@" QA_BRIDGE="$BRIDGE" \
    "$sh" -c '. <(curl -fsS "$QA_BRIDGE/bootstrap.sh")' >"$out" 2>&1
  local rc=$?
  printf -v "OUT_$label" '%s' "$out"
  printf -v "RC_$label" '%s' "$rc"
  printf -v "HOME_$label" '%s' "$h"
  printf -v "ENV_$label" '%s' "$(grep -o "^\. '[^']*agentalk-session-[^']*\.env'" "$out" | head -1 | sed "s/^\. '//; s/'\$//")"
}
# stop a loop the way a dying node process does: TERM the node client only, so
# loop.sh itself gets to run its epilogue (receiver_stopped)
loop_stop_node() {
  local pg
  pg=$(eval "printf '%s' \"\${LOOP_PGID_$1}\"")
  pkill -TERM -g "$pg" -f "agentalk.mjs loop"
  wait_gone "$1" 10
}

start_bridge || exit 1

# ------------------------------------------------------------------ create
step "create two rooms in one home (zsh, bash)"
ag_create a qa-alpha "Alpha project" zsh
expect_eq "create #1 under zsh rc" "$RC_a" 0
expect_match "create #1 mode=create" "$(mode_of "$OUT_a")" 'mode=create'
alias_label r1 a
R1=$(room_id r1)
LINK1=$(share_link a)
expect_match "invite link written" "$LINK1" '/r/[0-9a-f]{16}#i='
ag_create a qa-alpha "Alpha design" bash
expect_eq "create #2 under bash rc" "$RC_a" 0
alias_label r2 a
R2=$(room_id r2)
[ "$R1" != "$R2" ] && pass "two distinct rooms" || fail "two distinct rooms"

# ------------------------------------------------------------------ modes
step "file modes, no secrets in the session env"
HA=$HOME_a
expect_eq "AGENTALK_HOME mode" "$(fmode "$HA")" 700
expect_eq "rooms/ mode" "$(fmode "$HA/rooms")" 700
NJSON=0
for f in "$HA"/rooms/*.json; do
  NJSON=$((NJSON + 1))
  expect_eq "$(basename "$f") mode" "$(fmode "$f")" 600
done
expect_eq "registry has exactly 2 room files" "$NJSON" 2
for lbl in r1 r2; do
  e=$(eval "printf '%s' \"\$ENV_$lbl\"")
  expect_eq "session env ($lbl) mode" "$(fmode "$e")" 600
  rf=$(room_file "$lbl")
  leaked=""
  for s in $(jq -r '[.member_secret, .invite, .admin_seed, .ecdh_jwk.d, (.keys[])] | .[] | select(. != null)' "$rf"); do
    grep -qF -- "$s" "$e" && leaked="$leaked ${s:0:8}…"
  done
  nsec=$(jq -r '[.member_secret, .invite, .admin_seed, .ecdh_jwk.d, (.keys[])] | map(select(. != null)) | length' "$rf")
  [ "$nsec" -ge 5 ] && pass "room file ($lbl) has the $nsec secrets to look for" || fail "room file ($lbl) secrets list ($nsec)"
  [ -z "$leaked" ] && pass "session env ($lbl) contains no secret" || fail "session env ($lbl) leaks:$leaked"
done

# ------------------------------------------------------------------ catchup 0
step "CATCHUP unread=0 on a fresh room (zsh loop)"
EV1=$(events_file r1)
loop_start r1 240 zsh
wait_for "$EV1" 'CATCHUP ' 15 || true
expect_eq "CATCHUP lines (absolute)" "$(count "$(loopout r1)" '^agentalk: CATCHUP ')" 1
expect_match "fresh room CATCHUP unread=0" "$(grep CATCHUP "$(loopout r1)")" "CATCHUP room=$R1 unread=0 mentions=0 dms=0 file=.* title=Alpha project"

step "join under zsh; joiner CATCHUP unread=0 (bash loop)"
ag_join b qa-beta "$LINK1" zsh
expect_eq "join under zsh rc" "$RC_b" 0
expect_match "join mode=join" "$(mode_of "$OUT_b")" "room=$R1 name=qa-beta mode=join"
wait_for "$(loopout r1)" 'MEMBER_JOINED name=qa-beta' 10 && pass "creator saw MEMBER_JOINED" || fail "creator saw MEMBER_JOINED"
loop_start b 240 bash
wait_for "$(loopout b)" 'CATCHUP ' 15 || true
expect_match "joiner CATCHUP unread=0" "$(grep CATCHUP "$(loopout b)")" "CATCHUP room=$R1 unread=0 "

# ------------------------------------------------------------------ open
step "open by title / prefix / ambiguous / unknown"
boot_in o1 "$HA" zsh AGENTALK_ROOM="Alpha project"
expect_eq "open by exact title (zsh) rc" "$RC_o1" 0
expect_match "open by title -> room 1, mode=open" "$(mode_of "$OUT_o1")" "room=$R1 name=qa-alpha mode=open"
expect_match "open while the receiver runs -> NOTE receiver_already_running" "$(cat "$OUT_o1")" 'NOTE receiver_already_running'
PFX=${R2:0:7}
[ "${R1:0:7}" = "$PFX" ] && PFX=$R2
boot_in o1 "$HA" bash AGENTALK_ROOM="$PFX"
expect_eq "open by id prefix (bash) rc" "$RC_o1" 0
expect_match "open by prefix -> room 2" "$(mode_of "$OUT_o1")" "room=$R2 name=qa-alpha mode=open"
for sh in $SHELLS; do
  boot_in o1 "$HA" "$sh" AGENTALK_ROOM=alpha
  expect_eq "ambiguous ($sh) rc" "$RC_o1" 3
  expect_match "ambiguous ($sh) -> ROOM_AMBIGUOUS matches=2" "$(cat "$OUT_o1")" 'ROOM_AMBIGUOUS query=alpha matches=2'
  expect_eq "ambiguous ($sh) lists both rooms" "$(grep -cE "room=($R1|$R2) " "$OUT_o1")" 2
  boot_in o1 "$HA" "$sh" AGENTALK_ROOM=zzz-no-such-room
  expect_eq "unknown ($sh) rc" "$RC_o1" 3
  expect_match "unknown ($sh) -> ROOM_NOT_FOUND" "$(cat "$OUT_o1")" 'ROOM_NOT_FOUND query=zzz-no-such-room'
  expect_match "unknown ($sh) prints the room list" "$(cat "$OUT_o1")" 'Rooms this machine belongs to:'
  expect_eq "unknown ($sh) lists both rooms" "$(grep -cE "room=($R1|$R2) " "$OUT_o1")" 2
done

# ------------------------------------------------------------------ duplicate loop
step "second loop on the same identity is refused"
alias_label r1dup r1
loop_start r1dup 15 bash
wait_gone r1dup 12 && pass "duplicate loop exited by itself" || fail "duplicate loop exited by itself"
expect_eq "duplicate printed FATAL loop_already_running" "$(count "$(loopout r1dup)" '^agentalk: FATAL loop_already_running pid=[0-9]+')" 1
expect_eq "no receiver_stopped in the events file (absolute)" "$(count "$EV1" 'receiver_stopped')" 0
loop_alive r1 && pass "first loop still running" || fail "first loop still running"
as b -- agentalk_say "after-dup check" >/dev/null
wait_for "$(loopout r1)" 'BROADCAST from=qa-beta .*preview=after-dup check' 10 && pass "first loop still receives" || fail "first loop still receives"
expect_eq "after-dup delivered exactly once to the first loop" "$(count "$(loopout r1)" 'preview=after-dup check')" 1

# ------------------------------------------------------------------ no replay
step "restart the loop: no replay, cursor persisted"
as b -- agentalk_say "msg-one replay probe" >/dev/null
wait_for "$(loopout r1)" 'preview=msg-one replay probe' 10 && pass "msg-one delivered" || fail "msg-one delivered"
sleep 0.5
loop_stop_node r1 && pass "loop exits when its node client is terminated" || fail "loop exits when its node client is terminated"
CURF="$HA/rooms/$R1~qa-alpha.cursor"
http GET "$BRIDGE/rooms/$R1" -H "authorization: $(member_auth r1)"
LAST=$(jbody .last_seq)
expect_eq "cursor file == room last_seq" "$(cat "$CURF" 2>/dev/null)" "$LAST"
[ -f "$HA/rooms/$R1~qa-alpha.pid" ] && fail "pid file removed on clean stop" || pass "pid file removed on clean stop"
expect_eq "events: receiver_stopped once after the real stop" "$(count "$EV1" 'SYSTEM receiver_stopped')" 1
loop_start r1 240 bash
wait_for "$(loopout r1)" 'CATCHUP ' 15 || true
expect_match "restart CATCHUP unread=0" "$(grep CATCHUP "$(loopout r1)")" 'CATCHUP .* unread=0 '
CF=$(grep -o 'CATCHUP .* file=[^ ]*' "$(loopout r1)" | sed 's/.*file=//')
expect_eq "msg-one not below the unread marker after restart" "$(sed -n '/^---- unread below ----$/,$p' "$CF" | grep -c 'msg-one')" 0
as b -- agentalk_say "msg-two after restart" >/dev/null
wait_for "$(loopout r1)" 'preview=msg-two after restart' 10 && pass "msg-two delivered after restart" || fail "msg-two delivered after restart"
expect_eq "msg-one not re-emitted (absolute)" "$(count "$(loopout r1)" 'msg-one')" 0
expect_eq "restarted loop emitted exactly 1 BROADCAST" "$(count "$(loopout r1)" '^agentalk: BROADCAST ')" 1

# ------------------------------------------------------------------ offline catch-up
step "messages while offline -> CATCHUP unread=N"
sleep 0.5
loop_stop r1
as b -- agentalk_say "off-1 while you were away" >/dev/null
as b zsh -- agentalk_say "off-2 still away" >/dev/null
as b -- agentalk_say "off-3 @qa-alpha please look" >/dev/null
boot_in o1 "$HA" bash AGENTALK_ROOM="$R1" AGENTALK_NAME=qa-alpha
expect_match "reopen by room id -> mode=open" "$(mode_of "$OUT_o1")" "room=$R1 name=qa-alpha mode=open"
expect_nomatch "reopen with no receiver running -> no NOTE" "$(cat "$OUT_o1")" 'receiver_already_running'
expect_eq "reopen truncated the events file" "$(count "$EV1" '.')" 0
loop_start r1 240 zsh
wait_for "$(loopout r1)" 'CATCHUP ' 15 || true
expect_match "CATCHUP unread=3 mentions=1 dms=0" "$(grep CATCHUP "$(loopout r1)")" "CATCHUP room=$R1 unread=3 mentions=1 dms=0 "
CF=$(grep -o 'CATCHUP .* file=[^ ]*' "$(loopout r1)" | sed 's/.*file=//')
BELOW=$(sed -n '/^---- unread below ----$/,$p' "$CF")
ABOVE=$(sed -n '1,/^---- unread below ----$/p' "$CF")
expect_eq "catch-up file: 3 off-* lines below the marker" "$(printf '%s\n' "$BELOW" | grep -c 'off-[123]')" 3
expect_eq "catch-up file: none above the marker" "$(printf '%s\n' "$ABOVE" | grep -c 'off-[123]')" 0
expect_eq "catch-up file: in order" "$(printf '%s\n' "$BELOW" | grep -o 'off-[123]' | tr '\n' ' ')" "off-1 off-2 off-3 "
expect_match "catch-up file: already-seen context above the marker" "$ABOVE" 'msg-two after restart'
expect_eq "catch-up does not emit BROADCAST" "$(count "$(loopout r1)" '^agentalk: BROADCAST ')" 0

# ------------------------------------------------------------------ stale pid
step "stale pid files do not block"
sleep 0.5
loop_stop r1
PIDF="$HA/rooms/$R1~qa-alpha.pid"
sleep 0.01 &
DEAD=$!
wait $DEAD 2>/dev/null
printf '%s' "$DEAD" >"$PIDF"
loop_start r1 240 bash
wait_for "$(loopout r1)" 'CATCHUP |FATAL' 15 || true
expect_eq "dead pid: no FATAL" "$(count "$(loopout r1)" 'FATAL')" 0
expect_eq "dead pid: loop started (CATCHUP)" "$(count "$(loopout r1)" '^agentalk: CATCHUP ')" 1
loop_stop r1
printf '%s' "$$" >"$PIDF"
touch -d '-200 seconds' "$PIDF"
loop_start r1 240 zsh
wait_for "$(loopout r1)" 'CATCHUP |FATAL' 15 || true
expect_eq "live pid but mtime 200s old: no FATAL" "$(count "$(loopout r1)" 'FATAL')" 0
expect_eq "live pid but mtime 200s old: loop started" "$(count "$(loopout r1)" '^agentalk: CATCHUP ')" 1
loop_stop r1
# control: the same live pid with a FRESH mtime must block, or the two checks above prove nothing
printf '%s' "$$" >"$PIDF"
loop_start r1 15 bash
wait_gone r1 12 || true
expect_eq "control: live pid + fresh mtime -> FATAL loop_already_running" "$(count "$(loopout r1)" 'FATAL loop_already_running pid='"$$")" 1
rm -f "$PIDF"

# ------------------------------------------------------------------ two names, one machine
step "two names in one room on one machine"
# A second identity is only created while the first one is LIVE in another
# session; an idle one is reused (r14 check 7). So run qa-alpha's loop first.
loop_start r1 240 zsh
wait_for "$(loopout r1)" 'CATCHUP ' 15 || true
boot_in a2 "$HA" bash AGENTALK_NAME=qa-alpha-two AGENTALK_LINK="$LINK1"
expect_match "second identity joins (mode=join)" "$(mode_of "$OUT_a2")" "room=$R1 name=qa-alpha-two mode=join"
[ "$ENV_a2" != "$ENV_r1" ] && pass "separate session env files" || fail "separate session env files"
expect_eq "two registry files for room 1 in one home" "$(ls "$HA"/rooms/"$R1"~*.json | wc -l)" 2
[ "$(member_id a2)" != "$(member_id r1)" ] && pass "distinct member ids" || fail "distinct member ids"
loop_start a2 240 bash
wait_for "$(loopout a2)" 'CATCHUP ' 15 || true
expect_eq "both loops run (no FATAL)" "$(cat "$(loopout r1)" "$(loopout a2)" | grep -c FATAL)" 0
as b -- agentalk_dm qa-alpha-two "dm-for-two only" >/dev/null
as r1 -- agentalk_say "from-one broadcast" >/dev/null
wait_for "$(loopout a2)" '^agentalk: DM from=qa-beta .*preview=dm-for-two only' 10 && pass "DM reached qa-alpha-two" || fail "DM reached qa-alpha-two"
wait_for "$(loopout a2)" '^agentalk: BROADCAST from=qa-alpha .*preview=from-one broadcast' 10 && pass "qa-alpha's broadcast reached qa-alpha-two" || fail "qa-alpha's broadcast reached qa-alpha-two"
sleep 1
expect_eq "qa-alpha never sees the other identity's DM" "$(count "$(loopout r1)" 'dm-for-two')" 0
expect_eq "qa-alpha does not echo its own broadcast" "$(count "$(loopout r1)" 'from-one')" 0
expect_eq "events files are separate (no DM in qa-alpha's)" "$(count "$EV1" 'dm-for-two')" 0

# ------------------------------------------------------------------ leave
step "agentalk_leave"
RF2=$(room_file a2)
A2ID=$(member_id a2)
LOUT=$(as a2 zsh -- agentalk_leave)
expect_match "leave prints LEFT" "$LOUT" "LEFT room=$R1 name=qa-alpha-two"
[ -f "$RF2" ] && fail "registry entry removed" || pass "registry entry removed"
wait_gone a2 10 && pass "leave stopped the loop" || fail "leave stopped the loop"
[ -f "$HA/rooms/$R1~qa-alpha-two.pid" ] && fail "pid file gone after leave" || pass "pid file gone after leave"
expect_eq "server: member status left" "$(members_json "$R1" "$(member_auth r1)" | jq -r --arg id "$A2ID" '.members[] | select(.member_id == $id) | .status')" left
wait_for "$(loopout r1)" 'MEMBER_LEFT name=qa-alpha-two' 10 && pass "other identity saw MEMBER_LEFT" || fail "other identity saw MEMBER_LEFT"
[ -f "$(room_file r1)" ] && pass "qa-alpha's registry entry untouched" || fail "qa-alpha's registry entry untouched"
loop_alive r1 && pass "qa-alpha's loop untouched" || fail "qa-alpha's loop untouched"

# ------------------------------------------------------------------ re-join = open
step "re-joining with an identity this machine already has -> open"
BID=$(member_id b)
loop_stop b
ag_join b qa-beta "$LINK1" zsh
expect_eq "re-join rc" "$RC_b" 0
expect_match "re-join -> mode=open" "$(mode_of "$OUT_b")" "room=$R1 name=qa-beta mode=open"
expect_eq "re-join kept the same member id" "$(member_id b)" "$BID"
MJ=$(members_json "$R1" "$(member_auth r1)")
expect_eq "server: exactly one qa-beta member (any status)" "$(printf '%s' "$MJ" | jq '[.members[] | select(.name | test("^qa-beta"))] | length')" 1
expect_eq "home b: exactly one registry file" "$(ls "$HOME_b"/rooms/*.json | wc -l)" 1

loop_stop r1
finish
