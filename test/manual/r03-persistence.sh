#!/usr/bin/env bash
# r03 — rooms survive a bridge crash.
#
# Create a room, join a 2nd member, send a room message + a DM + a file, rotate
# the key, send under the new epoch; then `kill -9` the bridge and restart it
# on the SAME DATA_DIR and port. Asserts (absolute counts throughout):
#   - room, members, epochs, invite hash all still there (old invite refused,
#     current one accepted)
#   - both members read the full history, decrypted (both epochs, the DM)
#   - seq continues monotonically: the first post-restart send is last_seq+1
#   - the file downloads and matches byte for byte
#   - a parked long-poll from a FRESH loop (poll hold raised to 30 s) wakes on
#     a new message within a few seconds, i.e. it was woken, not timed out
#
# Mutants it must catch (run 2026-11-26):
#   M1 db.ts opens the DB as ':memory:' (`new DatabaseSync(":memory:")`):
#      fails 21 of the 30 checks it reaches (room_not_found after restart).
#   real tree: 32/32 pass.
. "$(dirname "$0")/lib/common.sh"

invite_of() { jq -r .invite "$(room_file "$1")"; }

start_bridge || exit 1
B="$BRIDGE"

step "before the crash"
ag_create a qa-persist-alpha "Persistence room" || { fail "create: $(cat "$OUT_a")"; finish; }
L=$(share_link a)
ag_join b qa-persist-beta "$L" zsh || fail "join: $(tail -3 "$LAST_OUT")"
R=$(room_id a)
AUTH_A=$(member_auth a)
AUTH_B=$(member_auth b)
INV0=$(invite_of a)
head -c 50000 /dev/urandom >"$T/payload.bin"
expect_match "room message (epoch 0)" "$(as a -- agentalk_say "persist-one before rotation")" 'SENT seq='
expect_match "DM beta -> alpha" "$(as b zsh -- agentalk_dm qa-persist-alpha "persist-dm secret")" 'SENT seq=.* to=qa-persist-alpha'
FILE_OUT=$(as a -- agentalk_send_file "$T/payload.bin" "persist-file")
expect_match "file attachment" "$FILE_OUT" 'SENT seq=[0-9]+ files=1'
FILE_SEQ=$(printf '%s' "$FILE_OUT" | grep -o 'seq=[0-9]*' | cut -d= -f2)
expect_match "rotate the room key" "$(as a -- agentalk_rotate)" 'ROTATED epoch=1'
INV1=$(invite_of a)
expect_match "room message (epoch 1)" "$(as a -- agentalk_say "persist-two after rotation")" 'SENT seq='
http GET "$B/rooms/$R" -H "authorization: $AUTH_A"
LAST_BEFORE=$(jbody .last_seq)
EPOCH_BEFORE=$(jbody .epoch)
expect_eq "epoch before crash" "$EPOCH_BEFORE" 1
http GET "$B/rooms/$R/messages?after=0&limit=200" -H "authorization: $AUTH_A"
ROWS_A_BEFORE=$(jbody '.messages | length')

step "kill -9 the bridge, restart on the same DATA_DIR and port (poll hold 30 s)"
OLD_PID=$BRIDGE_PID
disown "$BRIDGE_PID" 2>/dev/null # no "Killed" job notice
kill9_bridge
kill -0 "$OLD_PID" 2>/dev/null && fail "bridge survived kill -9" || pass "bridge pid $OLD_PID is gone"
start_bridge RM_POLL_TIMEOUT_MS=30000 || { fail "restart failed"; finish; }
expect_eq "same port after restart" "$BRIDGE" "$B"

step "after the restart: state"
http GET "$B/rooms/$R" -H "authorization: $AUTH_A"
expect_http "alpha's credentials still valid" 200
expect_eq "last_seq unchanged" "$(jbody .last_seq)" "$LAST_BEFORE"
expect_eq "epoch unchanged" "$(jbody .epoch)" 1
http GET "$B/rooms/$R" -H "authorization: $AUTH_B"
expect_http "beta's credentials still valid" 200
http GET "$B/rooms/$R/members" -H "authorization: $AUTH_B"
expect_eq "2 active members" "$(jbody '[.members[] | select(.status == "active")] | length')" 2
http GET "$B/rooms/$R/keys?since_epoch=-1" -H "authorization: $AUTH_B"
expect_eq "2 epochs on record" "$(jbody '.epochs | length')" 2
expect_eq "beta's epoch-1 bundle survived" "$(jbody '[.bundles[] | select(.epoch == 1)] | length')" 1
http GET "$B/rooms/$R/preview" -H "x-agentalk-invite: $INV0"
expect_http "pre-rotation invite still refused" 401 invite_invalid
http GET "$B/rooms/$R/preview" -H "x-agentalk-invite: $INV1"
expect_http "current invite still accepted" 200
http GET "$B/rooms/$R/messages?after=0&limit=200" -H "authorization: $AUTH_A"
expect_eq "alpha sees the same number of rows" "$(jbody '.messages | length')" "$ROWS_A_BEFORE"
expect_eq "alpha: 4 message rows (2 room, 1 DM, 1 file)" "$(jbody '[.messages[] | select(.type == "message")] | length')" 4
http GET "$B/rooms/$R/messages?after=0&limit=200" -H "authorization: $AUTH_B"
expect_eq "beta: 4 message rows" "$(jbody '[.messages[] | select(.type == "message")] | length')" 4

step "after the restart: a fresh receiver for beta (catches up, learns epoch 1)"
loop_start b 60 zsh
EB=$(events_file b)
if wait_for "$EB" '^agentalk: CATCHUP' 20; then pass "fresh loop printed CATCHUP"; else fail "fresh loop printed no CATCHUP"; fi
expect_eq "no KEY_ROTATION_FAILED" "$(count "$EB" 'KEY_ROTATION_FAILED')" 0

step "after the restart: both members read the history, decrypted"
for who in a b; do
  HO=$(as "$who" -- agentalk_history)
  HF=$(printf '%s' "$HO" | grep -o 'file=[^ ]*' | cut -d= -f2)
  if [ -f "$HF" ]; then
    expect_eq "$who: decrypted lines for the 2 room messages + DM + file" \
      "$(grep -Ec 'persist-one before rotation|persist-two after rotation|persist-dm secret|persist-file' "$HF")" 4
    expect_eq "$who: no undecryptable rows" "$(grep -c 'could not decrypt' "$HF")" 0
  else
    fail "$who: agentalk_history gave no file: $HO"
  fi
done

step "after the restart: the file"
GF=$(as b zsh -- agentalk_get_file "$FILE_SEQ" 1)
expect_match "beta downloads the attachment" "$GF" 'FILE_SAVED'
P=$(printf '%s' "$GF" | grep -o 'path=.*' | cut -d= -f2-)
if [ -f "$P" ] && cmp -s "$P" "$T/payload.bin"; then pass "downloaded bytes match the original"; else fail "downloaded file differs or missing ($P)"; fi

step "after the restart: seq continues, and a parked long-poll wakes"
# wait until the bridge holds beta's poll
parked=0
for _ in $(seq 1 50); do
  parked=$(curl -fsS "$B/health" | jq -r .parked_polls)
  [ "$parked" -ge 1 ] && break
  sleep 0.2
done
expect_eq "beta's fresh loop has a poll parked" "$([ "$parked" -ge 1 ] && echo yes || echo no)" yes
T0=$SECONDS
SO=$(as a -- agentalk_say "persist-three after restart")
expect_eq "first post-restart send gets seq last_seq+1" "$(printf '%s' "$SO" | grep -o 'seq=[0-9]*' | cut -d= -f2)" "$((LAST_BEFORE + 1))"
if wait_for "$EB" "^agentalk: BROADCAST from=qa-persist-alpha seq=$((LAST_BEFORE + 1)) " 8; then
  pass "parked poll woke on the new message after $((SECONDS - T0))s (hold is 30 s)"
else
  fail "beta's loop did not receive the post-restart message within 8 s"
fi
expect_eq "exactly one BROADCAST in beta's events (no replay of history)" "$(count "$EB" '^agentalk: BROADCAST')" 1
loop_stop b

finish
