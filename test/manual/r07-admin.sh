#!/usr/bin/env bash
# r07 — admin powers: admin-link restore, rename, kick, delete.
#
# Covers:
#   - the admin link (#a=<seed>) opened in a FRESH AGENTALK_HOME joins as a NEW
#     member that holds admin powers
#   - that restored admin can rename (every member's loop emits ROOM_RENAMED
#     title=<new>, exactly once) and kick
#   - a non-admin's agentalk_kick / agentalk_rename / delete -> NOT_ADMIN (rc 3)
#   - DELETE without a valid admin header -> 403 not_admin, room intact
#   - agentalk_delete_room without AGENTALK_CONFIRM=delete -> DELETE_REFUSED, room intact
#   - after delete: files dir gone from DATA_DIR, room row gone (deleted_rooms
#     tombstone present), members' loops emit ROOM_DELETED exactly once each,
#     preview -> 404 room_deleted with deleted_s_ago
#
# Mutants it must catch (results recorded 2026-11-26):
#   M1 index.ts DELETE /rooms/:id: look the room up without the admin check
#      (`admin(c)` -> `(store as any).room(id)`)               -> FAILS 6 of 41
#   real tree                                                  -> PASSES 41 of 41
. "$(dirname "$0")/lib/common.sh"

start_bridge || exit 1
# The session env file does not carry AGENTALK_TMP; pin each label's TMP so
# share files land in the label's own scratch dir, not /tmp.
ast() { local l="$1"; ( export AGENTALK_TMP="$(eval "printf '%s' \"\$HOME_$l\"")/tmp"; as "$@" ); }
SH1=bash; SH2=bash
[ "$HAVE_ZSH" = 1 ] && SH2=zsh

step "setup: A creates, B joins"
ag_create a qa-admin-alpha "Admin QA room" "$SH1" || { fail "create rc=$RC_a"; finish; }
RID=$(room_id a)
LINK1=$(share_link a)
INVITE1=$(printf '%s' "$LINK1" | sed 's/.*#i=\([0-9a-f]*\).*/\1/')
ag_join b qa-beta "$LINK1" "$SH2" || fail "B join rc=$RC_b"
ADMIN_LINK=$(cat "$HOME_a"/rooms/*.d/admin-link.txt)
expect_match "creator has an admin link" "$ADMIN_LINK" "/r/$RID#a=[0-9a-f]{64}\$"
A_ID=$(member_id a)
B_AUTH=$(member_auth b)

step "admin link restore in a fresh home"
ag_join r qa-restored "$ADMIN_LINK" "$SH2"
expect_eq "admin-link join rc" "$RC_r" 0
expect_match "admin-link join READY mode=join" "$(cat "$OUT_r")" "READY room=$RID name=qa-restored mode=join"
R_ID=$(member_id r)
check "restored identity is a NEW member" test -n "$R_ID" -a "$R_ID" != "$A_ID"
SEED=$(printf '%s' "$ADMIN_LINK" | sed 's/.*#a=//')
expect_eq "restored registry entry holds the admin seed" "$(jq -r .admin_seed "$(room_file r)")" "$SEED"
expect_eq "non-admin B holds no admin seed" "$(jq -r .admin_seed "$(room_file b)")" null
http GET "$BRIDGE/rooms/$RID/members" -H "authorization: $(member_auth a)"
expect_eq "roster: 3 active members" "$(jbody '[.members[]|select(.status=="active")]|length')" 3

loop_start a 60 "$SH1"
loop_start b 60 "$SH2"
EV_A=$(events_file a)
EV_B=$(events_file b)
wait_for "$EV_A" CATCHUP 15 || fail "A loop never caught up"
wait_for "$EV_B" CATCHUP 15 || fail "B loop never caught up"
sleep 1

step "restored admin renames"
OUT=$(ast r "$SH2" -- agentalk_rename 'Renamed by restore')
expect_match "rename prints RENAMED" "$OUT" '^agentalk: RENAMED title=Renamed by restore$'
check "A's loop ($SH1) emits ROOM_RENAMED" wait_for "$EV_A" '^agentalk: ROOM_RENAMED title=Renamed by restore$' 10
check "B's loop ($SH2) emits ROOM_RENAMED" wait_for "$EV_B" '^agentalk: ROOM_RENAMED title=Renamed by restore$' 10
sleep 1
expect_eq "A: ROOM_RENAMED exactly once" "$(count "$EV_A" '^agentalk: ROOM_RENAMED')" 1
expect_eq "B: ROOM_RENAMED exactly once" "$(count "$EV_B" '^agentalk: ROOM_RENAMED')" 1
expect_eq "B's registry title updated" "$(jq -r .title "$(room_file b)")" "Renamed by restore"

step "non-admin is refused"
OUT=$(ast b "$SH2" -- agentalk_kick qa-restored); RC=$?
expect_match "non-admin agentalk_kick -> NOT_ADMIN" "$OUT" 'NOT_ADMIN'
expect_eq "non-admin kick rc" "$RC" 3
OUT=$(ast b "$SH2" -- agentalk_rename 'hijacked'); RC=$?
expect_match "non-admin agentalk_rename -> NOT_ADMIN" "$OUT" 'NOT_ADMIN'
OUT=$(export AGENTALK_CONFIRM=delete; ast b "$SH2" -- agentalk_delete_room)
expect_match "non-admin delete (even confirmed) -> NOT_ADMIN" "$OUT" 'NOT_ADMIN'
http GET "$BRIDGE/rooms/$RID/members" -H "authorization: $(member_auth a)"
expect_eq "qa-restored still active" "$(jbody '.members[]|select(.name=="qa-restored")|.status')" active

step "restored admin kicks"
ag_join c qa-gamma "$LINK1" "$SH1" || fail "C join rc=$RC_c"
OUT=$(ast r "$SH2" -- agentalk_kick qa-gamma)
expect_match "restored admin kick -> ROTATED kicked=qa-gamma" "$OUT" 'ROTATED epoch=1 kicked=qa-gamma'
http GET "$BRIDGE/rooms/$RID/members" -H "authorization: $(member_auth a)"
expect_eq "qa-gamma status kicked" "$(jbody '.members[]|select(.name=="qa-gamma")|.status')" kicked
check "A's loop learns the new key" wait_for "$EV_A" '^agentalk: KEY_ROTATED epoch=1$' 10
check "B's loop learns the new key" wait_for "$EV_B" '^agentalk: KEY_ROTATED epoch=1$' 10

step "put a file in the room, then try deleting without authority"
printf 'admin-test file payload\n' >"$T/f.txt"
expect_match "A attaches a file" "$(ast a -- agentalk_send_file "$T/f.txt" caption)" 'SENT seq=.* files=1'
FILES_DIR="$DATA_DIR/files/$RID"
check "room files dir is non-empty before delete" test -n "$(ls -A "$FILES_DIR" 2>/dev/null)"
http DELETE "$BRIDGE/rooms/$RID"
expect_http "DELETE with no admin header" 403 not_admin
http DELETE "$BRIDGE/rooms/$RID" -H "x-agentalk-admin: $(printf '%064d' 0)"
expect_http "DELETE with a wrong admin auth" 403 not_admin
http DELETE "$BRIDGE/rooms/$RID" -H "x-agentalk-admin: $SEED"
expect_http "DELETE with the raw seed (not the derived auth)" 403 not_admin
http DELETE "$BRIDGE/rooms/$RID" -H "authorization: $(member_auth b)"
expect_http "DELETE with a member credential" 403 not_admin
OUT=$(unset AGENTALK_CONFIRM; ast r "$SH2" -- agentalk_delete_room); RC=$?
expect_match "admin delete without confirm -> DELETE_REFUSED" "$OUT" 'DELETE_REFUSED'
expect_eq "refused delete rc" "$RC" 3
http GET "$BRIDGE/rooms/$RID" -H "authorization: $(member_auth a)"
expect_http "room still exists after the refusals" 200

step "confirmed delete"
OUT=$(export AGENTALK_CONFIRM=delete; ast r "$SH2" -- agentalk_delete_room)
expect_match "confirmed delete -> ROOM_DELETED" "$OUT" "ROOM_DELETED room=$RID"
check "A's loop emits ROOM_DELETED" wait_for "$EV_A" "^agentalk: ROOM_DELETED room=$RID\$" 10
check "B's loop emits ROOM_DELETED" wait_for "$EV_B" "^agentalk: ROOM_DELETED room=$RID\$" 10
sleep 1
expect_eq "A: ROOM_DELETED exactly once" "$(count "$EV_A" '^agentalk: ROOM_DELETED')" 1
expect_eq "B: ROOM_DELETED exactly once" "$(count "$EV_B" '^agentalk: ROOM_DELETED')" 1
check "files dir gone from DATA_DIR" test ! -e "$FILES_DIR"
DBQ=$(DB="$DATA_DIR/agentalk.db" RID="$RID" node -e '
const { DatabaseSync } = require("node:sqlite");
const db = new DatabaseSync(process.env.DB, { readOnly: true });
const n = (sql) => db.prepare(sql).get(process.env.RID).n;
console.log(JSON.stringify({
  rooms: n("SELECT COUNT(*) AS n FROM rooms WHERE id = ?"),
  messages: n("SELECT COUNT(*) AS n FROM messages WHERE room_id = ?"),
  members: n("SELECT COUNT(*) AS n FROM members WHERE room_id = ?"),
  files: n("SELECT COUNT(*) AS n FROM files WHERE room_id = ?"),
  tomb: n("SELECT COUNT(*) AS n FROM deleted_rooms WHERE id = ?"),
}));' 2>&1)
expect_eq "DB after delete (rooms/messages/members/files/tombstone)" "$DBQ" '{"rooms":0,"messages":0,"members":0,"files":0,"tomb":1}'
http GET "$BRIDGE/rooms/$RID/preview" -H "x-agentalk-invite: $INVITE1"
expect_http "preview after delete" 404 room_deleted
expect_match "preview carries deleted_s_ago" "$(jbody .deleted_s_ago)" '^[0-9]+$'
http GET "$BRIDGE/rooms/$RID" -H "authorization: $B_AUTH"
expect_http "member GET after delete" 404 room_deleted

finish
