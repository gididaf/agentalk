#!/usr/bin/env bash
# r14 — regressions for bugs the v2 QA suite found during the build (2026-11-26).
#
#   1. The session env file must carry AGENTALK_TMP, or kick/rotate/invite in a
#      later Bash call write the NEW invite to /tmp while the bootstrap told the
#      agent to read a share file elsewhere (which keeps the dead link).
#   2. agentalk_history must sync keys first: with no receiver running, a
#      message sent after a rotation read "<could not decrypt: no_key_for_epoch>".
#   3. A symlinked ~/.agentalk (or any parent) made every client command a
#      silent no-op exiting 0, because the isMain check compared a resolved
#      path with an unresolved one. A Claude reads silence as success.
#   4. agentalk_history on a deleted room printed "ERROR internal …" instead of
#      a HISTORY_FAILED line.
#   5. A member who joined but never connected showed as "away", not "offline".
#   7. A new session joining a room this machine is already in (with the link
#      and a DIFFERENT name) became a new member every time -> rooms filled
#      with ghosts. It must rejoin as the existing member when that member is
#      idle, and become a separate member only while the existing one is live.
#   6. A receiver whose Claude session was killed (Ctrl+C) lived on as an
#      orphan and kept the member "online" for ever. It must exit within
#      seconds of its owner dying, and the member must show offline.
#
# Mutants (each must fail this script):
#   - drop the AGENTALK_TMP line in writeSession()        -> check 1 fails
#   - remove syncKeys() from cmdHistory()                 -> check 2 fails
#   - revert isMain to path.resolve() on both sides       -> check 3 fails
#   - remove the loadRoster try/catch in cmdHistory()     -> check 4 fails
#   - insertMember last_seen_at = now again               -> check 5 fails
#   - disable the owner check in cmdLoop                  -> check 6 fails
#   - rejoin only on an exact name match again            -> check 7 fails
#
# Mutation results 2026-11-26: m1 fails 1/8, m2 2/8, m3 2/8, m4 2/8, m5 1/8;
# real tree 8/8. Later checks (2026-11-26): owner-check mutant fails 3, exact-name-rejoin mutant fails 5; real tree 17/17.
. "$(dirname "$0")/lib/common.sh"

use_or_start_bridge

step "setup"
ag_create A r14-admin "Regression room" || fail "create"
LINK=$(share_link A)
ag_join B r14-member "$LINK" || fail "join B"

step "1. AGENTALK_TMP in the session env file"
ENVB_TMP=$(envval "$ENV_B" AGENTALK_TMP)
expect_eq "session env exports AGENTALK_TMP" "$ENVB_TMP" "$HOME_B/tmp"

step "2. history after a rotation, no receiver running"
as A -- agentalk_rotate >/dev/null
OUT=$(as A -- agentalk_say "after-rotation-marker")
expect_match "admin sends after rotation" "$OUT" "SENT seq="
H=$(as B -- agentalk_history)
HF=$(printf '%s' "$H" | grep -o 'file=[^ ]*' | cut -d= -f2)
if [ -n "$HF" ] && grep -q "after-rotation-marker" "$HF"; then pass "history decrypts a post-rotation message"; else fail "history decrypts a post-rotation message ($(cat "$HF" 2>/dev/null | tail -2))"; fi
expect_eq "no undecryptable lines in history" "$(count "$HF" 'could not decrypt')" "0"

step "3. symlinked AGENTALK_HOME"
mkdir -p "$T/real-home"
ln -s "$T/real-home" "$T/link-home"
OUT3=$(env -u AGENTALK_ROOM AGENTALK_HOME="$T/link-home" AGENTALK_TMP="$T/link-home" AGENTALK_NAME=r14-symlinked AGENTALK_LINK="$(share_link A)" QA_BRIDGE="$BRIDGE" \
  bash -c '. <(curl -fsS "$QA_BRIDGE/bootstrap.sh")' 2>&1)
expect_match "bootstrap through a symlinked home prints READY" "$OUT3" "^READY room="

step "5. joined-but-never-connected member is offline"
http GET "$BRIDGE/rooms/$(room_id A)/members" -H "authorization: $(member_auth A)"
P=$(jbody '.members[] | select(.name=="r14-symlinked") | .presence')
expect_eq "never-polled member presence" "$P" "offline"

step "7. a new session with a new name rejoins as the existing member"
IDB=$(jq -r .member_id "$(room_file B)")
ag_join B r14-renamed-session "$(share_link A)"
expect_match "rejoin reports mode=open" "$(cat "$OUT_B")" "mode=open"
expect_match "rejoin explains the kept name" "$(cat "$OUT_B")" "NOTE rejoining as existing member name=r14-member"
expect_eq "same member id after rejoin" "$(jq -r .member_id "$(room_file B)")" "$IDB"
http GET "$BRIDGE/rooms/$(room_id A)/members" -H "authorization: $(member_auth A)"
expect_eq "no ghost member was created" "$(jbody '[.members[]|select(.name=="r14-renamed-session")]|length')" "0"
loop_start B 60 bash
wait_for "$(events_file B)" '^agentalk: CATCHUP ' 20
ag_join B r14-parallel-session "$(share_link A)"
expect_match "while the identity is live, a second session joins as a separate member" "$(cat "$OUT_B")" "name=r14-parallel-session mode=join"
loop_stop B

step "6. receiver exits when the Claude session that started it is killed"
# owner (stands in for the Claude process) -> shell -> node receiver
EB=$ENV_B
LIBB="$HOME_B/lib/loop.sh"
setsid bash -c 'bash -c ". \"$1\" && . \"$2\"" _ "$1" "$2" >/dev/null 2>&1 & wait' _ "$EB" "$LIBB" &
OWNER=$!
CLEANUP_PIDS="$CLEANUP_PIDS $OWNER"
check "member B online while its receiver runs" bash -c 'for i in $(seq 1 30); do s=$(curl -fsS -H "authorization: $1" "$2/rooms/$3/members" | jq -r ".members[]|select(.name==\"r14-member\")|.presence"); [ "$s" = online ] && exit 0; sleep 0.3; done; exit 1' _ "$(member_auth A)" "$BRIDGE" "$(room_id A)"
RECV=$(pgrep -f "$HOME_B/lib/agentalk.mjs loop" | head -1)
check "receiver process found" test -n "$RECV"
kill -9 "$OWNER"
gone=0
for i in $(seq 1 40); do kill -0 "$RECV" 2>/dev/null || { gone=1; break; }; sleep 0.25; done
expect_eq "orphaned receiver exits within 10 s of its owner dying" "$gone" 1
sleep 2.5
http GET "$BRIDGE/rooms/$(room_id A)/members" -H "authorization: $(member_auth A)"
expect_eq "member B offline after the session died" "$(jbody '.members[] | select(.name=="r14-member") | .presence')" "offline"

step "4. history on a deleted room"
as A -- env AGENTALK_CONFIRM=delete bash -c '. "$AGENTALK_SESSION_FILE"; agentalk_delete_room' >/dev/null
H4=$(as B -- agentalk_history)
expect_match "HISTORY_FAILED on a deleted room" "$H4" "HISTORY_FAILED error=room_deleted"
expect_nomatch "no internal error" "$H4" "ERROR internal"

finish
