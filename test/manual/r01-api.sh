#!/usr/bin/env bash
# r01 — API route x auth matrix, id validation, DM visibility.
#
# Drives setup through the REAL bootstrap/helpers (crypto-heavy parts), then
# asserts every HTTP outcome with raw curl:
#   - member routes x {none, malformed, wrong secret, member of another room,
#     kicked, left} -> 401 unauthorized / 403 member_removed{reason}
#   - invite routes (preview, join) with none / malformed / wrong / OLD invite
#     (replaced by a kick's rotation) -> 401 invite_invalid
#   - admin routes with none / malformed / wrong / other room's admin auth /
#     a member secret -> 403 not_admin
#   - id validation: bad / uppercase / unknown room id -> 404 room_not_found;
#     bad member id in auth, bad `to`, bad file id
#   - DM filtering: a third member never sees another pair's DM — not via
#     poll, not via /messages (before & after), not by a parked long-poll
#     waking on it — and cannot GET a DM attachment (403 not_a_party)
#
# Mutants it must catch (run 2026-11-26):
#   M1 visibleAfter() DM filter dropped (`OR m.from_member = ?)` -> `... OR 1)`):
#      fails 6 of 199 checks (poll, /messages?after, parked poll woken by a DM).
#   M2 history() DM filter dropped (same edit in the `seq < ?` query):
#      fails 4 of 199 checks (/messages default and ?before=).
#   real tree: 199/199 pass.
. "$(dirname "$0")/lib/common.sh"

start_bridge || exit 1
B="$BRIDGE"


step "setup: room 1 (alpha admin; beta, gamma, eps, phi), room 2 (delta)"
ag_create a qa-alpha "API matrix room" || { fail "create room: $(cat "$OUT_a")"; finish; }
L_OLD=$(share_link a)
for x in "b qa-beta" "c qa-gamma" "e qa-eps" "f qa-phi"; do
  set -- $x
  ag_join "$1" "$2" "$L_OLD" || fail "join $2: $(tail -3 "$LAST_OUT")"
done
ag_create d qa-delta "Other room" || fail "create room 2"
R=$(room_id a)
R2=$(room_id d)
AUTH_A=$(member_auth a)
AUTH_B=$(member_auth b)
AUTH_C=$(member_auth c)
AUTH_D=$(member_auth d)
AUTH_E=$(member_auth e)
AUTH_F=$(member_auth f)
ID_A=$(member_id a)
ID_B=$(member_id b)
ID_C=$(member_id c)
SECRET_A=$(jq -r .member_secret "$(room_file a)")
ADMIN_A=$(jq -r .admin_seed "$(room_file a)" | R="$R" node -e '
  const seed = require("fs").readFileSync(0, "utf8").trim();
  const { hkdfSync } = require("crypto");
  const P = "agentalk/2|" + process.env.R;
  process.stdout.write(Buffer.from(hkdfSync("sha256", Buffer.from(seed, "hex"), P, "admin-auth", 32)).toString("hex"));')
ADMIN_D=$(jq -r .admin_seed "$(room_file d)" | R="$R2" node -e '
  const seed = require("fs").readFileSync(0, "utf8").trim();
  const { hkdfSync } = require("crypto");
  const P = "agentalk/2|" + process.env.R;
  process.stdout.write(Buffer.from(hkdfSync("sha256", Buffer.from(seed, "hex"), P, "admin-auth", 32)).toString("hex"));')

http GET "$B/rooms/$R/admin/keyring" -H "x-agentalk-admin: $ADMIN_A"
expect_http "positive control: alpha's derived admin auth opens the keyring" 200

step "messages: 4 room messages, 3 DMs between alpha and beta (gamma is the third party)"
printf 'dm attachment bytes\n' >"$T/dmfile.txt"
printf 'room attachment bytes\n' >"$T/roomfile.txt"
expect_match "alpha room msg 1" "$(as a -- agentalk_say "room-1 hello")" 'SENT seq='
expect_match "beta room msg 2" "$(as b -- agentalk_say "room-2 from beta")" 'SENT seq='
expect_match "beta DM 1 to alpha" "$(as b -- agentalk_dm qa-alpha "dm-1 private")" 'SENT seq=.* to=qa-alpha'
expect_match "alpha DM attachment to beta" "$(as a -- agentalk_dm_send_file qa-beta "$T/dmfile.txt" "dm-file")" 'SENT seq=.* to=qa-beta files=1'
expect_match "alpha room attachment" "$(as a -- agentalk_send_file "$T/roomfile.txt" "room-file")" 'SENT seq=.* files=1'
DM_FID=$(grep '"file_uploaded"' "$BRIDGE_LOG" | sed -n 1p | jq -r .file_id)
ROOM_FID=$(grep '"file_uploaded"' "$BRIDGE_LOG" | sed -n 2p | jq -r .file_id)

step "phi leaves, eps is kicked (rotation replaces the invite)"
expect_match "phi leaves" "$(as f -- agentalk_leave)" 'LEFT room='
expect_match "alpha kicks eps" "$(as a -- agentalk_kick qa-eps)" 'ROTATED epoch=1 kicked=qa-eps'
L_NEW=$(share_link a)
INV_OLD=$(printf '%s' "$L_OLD" | sed 's/.*#i=\([0-9a-f]*\).*/\1/')
INV_NEW=$(printf '%s' "$L_NEW" | sed 's/.*#i=\([0-9a-f]*\).*/\1/')
[ "$INV_OLD" != "$INV_NEW" ] && pass "rotation replaced the invite token" || fail "invite token unchanged after kick"
expect_match "alpha room msg 3 (after kick)" "$(as a -- agentalk_say "room-3 after kick")" 'SENT seq='
expect_match "beta DM 2 to alpha (after kick)" "$(as b -- agentalk_dm qa-alpha "dm-2 private")" 'SENT seq=.* to=qa-alpha'

# ------------------------------------------------------------------ member matrix
step "member route x auth matrix"
head -c 64 /dev/urandom >"$T/blob.bin"
SEND_BODY='{"body":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","epoch":1,"to":null}'
RAND64=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
# auth_args <case> -> prints the header value ('' = no header)
auth_for() {
  case "$1" in
    none) printf '' ;;
    malformed) printf 'Bearer not-a-credential' ;;
    basic) printf 'Basic %s' "$(printf 'x:y' | base64)" ;;
    wrongsecret) printf 'Bearer %s.%s' "$ID_A" "$RAND64" ;;
    otherroom) printf '%s' "$AUTH_D" ;;
    kicked) printf '%s' "$AUTH_E" ;;
    left) printf '%s' "$AUTH_F" ;;
    alpha) printf '%s' "$AUTH_A" ;;
  esac
}
# hit <case> <METHOD> <path> [curl args]
hit() {
  local c="$1" m="$2" p="$3"
  shift 3
  local a
  a=$(auth_for "$c")
  if [ -n "$a" ]; then http "$m" "$B/rooms/$R$p" -H "authorization: $a" "$@"
  else http "$m" "$B/rooms/$R$p" "$@"; fi
}
ROUTES=(
  "GET|"
  "GET|/poll?since=0"
  "GET|/messages"
  "GET|/messages?after=0"
  "GET|/members"
  "GET|/keys"
  "POST|/send"
  "POST|/leave"
  "PUT|/files/FID"
  "GET|/files/$ROOM_FID"
)
for c in none malformed basic wrongsecret otherroom kicked left; do
  for rt in "${ROUTES[@]}"; do
    m=${rt%%|*}
    p=${rt#*|}
    extra=()
    case "$m $p" in
      "POST /send") extra=(-H 'content-type: application/json' --data "$SEND_BODY") ;;
      "POST /leave") extra=(--data '') ;;
      PUT*) p="/files/$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"; extra=(--data-binary "@$T/blob.bin" -H 'content-type: application/octet-stream') ;;
    esac
    hit "$c" "$m" "$p" "${extra[@]}"
    case "$c" in
      kicked | left)
        reason=$(jbody '.reason // empty')
        if [ "$HTTP_STATUS" = 403 ] && [ "$(jbody .error)" = member_removed ] && [ "$reason" = "$c" ]; then
          pass "$c: $m $p -> 403 member_removed reason=$c"
        else
          fail "$c: $m $p -> $HTTP_STATUS $HTTP_BODY (want 403 member_removed reason=$c)"
        fi
        ;;
      *) expect_http "$c: $m $p" 401 unauthorized ;;
    esac
  done
done
for p in "" "/poll?since=0" "/messages" "/members" "/keys"; do
  hit alpha GET "$p"
  expect_http "positive control: alpha GET ${p:-/rooms/:id}" 200
done

# ------------------------------------------------------------------ invite routes
step "invite routes"
JOIN_BODY='{"member":{"id":"0000000000000000"},"key_fp":"0000000000000000"}'
for inv in none malformed wrong old admin; do
  case "$inv" in
    none) H=() ;;
    malformed) H=(-H "x-agentalk-invite: not-hex") ;;
    wrong) H=(-H "x-agentalk-invite: $RAND64") ;;
    old) H=(-H "x-agentalk-invite: $INV_OLD") ;;
    admin) H=(-H "x-agentalk-invite: $ADMIN_A") ;;
  esac
  http GET "$B/rooms/$R/preview" "${H[@]}"
  expect_http "preview with $inv invite" 401 invite_invalid
  http POST "$B/rooms/$R/join" "${H[@]}" -H 'content-type: application/json' --data "$JOIN_BODY"
  expect_http "join with $inv invite" 401 invite_invalid
done
http GET "$B/rooms/$R/preview" -H "x-agentalk-invite: $INV_NEW"
expect_http "preview with the NEW invite" 200
expect_eq "preview lists the active members only (alpha beta gamma)" "$(jbody '[.members[].name] | join(",")')" "qa-alpha,qa-beta,qa-gamma"
expect_eq "preview epoch is 1 after the kick" "$(jbody .epoch)" "1"
http GET "$B/rooms/$R2/preview" -H "x-agentalk-invite: $INV_NEW"
expect_http "room 1's invite on room 2's preview" 401 invite_invalid
http POST "$B/rooms/$R/join" -H "x-agentalk-invite: $INV_NEW" -H 'content-type: application/json' --data "$JOIN_BODY"
expect_http "join with the new invite but a junk member" 400 invalid_member_secret
http POST "$B/rooms/$R/join" -H "x-agentalk-invite: $INV_NEW" -H 'content-type: application/json' --data 'not json'
expect_http "join with non-JSON body" 400 invalid_json

# ------------------------------------------------------------------ admin routes
step "admin routes"
for adm in none malformed wrong otherroom membersecret invite; do
  case "$adm" in
    none) H=() ;;
    malformed) H=(-H "x-agentalk-admin: xyz") ;;
    wrong) H=(-H "x-agentalk-admin: $RAND64") ;;
    otherroom) H=(-H "x-agentalk-admin: $ADMIN_D") ;;
    membersecret) H=(-H "x-agentalk-admin: $SECRET_A" -H "authorization: $AUTH_A") ;;
    invite) H=(-H "x-agentalk-admin: $INV_NEW") ;;
  esac
  http GET "$B/rooms/$R/admin/keyring" "${H[@]}"
  expect_http "admin keyring with $adm" 403 not_admin
  http POST "$B/rooms/$R/admin/rotate" "${H[@]}" -H 'content-type: application/json' --data '{}'
  expect_http "admin rotate with $adm" 403 not_admin
  http POST "$B/rooms/$R/admin/rename" "${H[@]}" -H 'content-type: application/json' --data '{}'
  expect_http "admin rename with $adm" 403 not_admin
  http DELETE "$B/rooms/$R" "${H[@]}"
  expect_http "DELETE room with $adm" 403 not_admin
done
http GET "$B/rooms/$R" -H "authorization: $AUTH_A"
expect_http "room 1 still exists after every refused DELETE" 200
http POST "$B/rooms/$R/admin/rename" -H "x-agentalk-admin: $ADMIN_A" -H 'content-type: application/json' --data '{"title_ct":"!!","epoch":1}'
expect_http "real admin, bad rename body" 400 invalid_title
http POST "$B/rooms/$R/admin/rotate" -H "x-agentalk-admin: $ADMIN_A" -H 'content-type: application/json' --data '{"epoch":1}'
expect_http "real admin, rotate to the CURRENT epoch" 409 stale_epoch

# ------------------------------------------------------------------ id validation
step "id validation"
UPPER=$(printf '%s' "$R" | tr 'a-f' 'A-F')
for bad in ZZZZ 0123456789abcdeg "${R}00" "$UPPER" 00000000deadbeef; do
  http GET "$B/rooms/$bad" -H "authorization: $AUTH_A"
  expect_http "member GET /rooms/$bad" 404 room_not_found
  http GET "$B/rooms/$bad/poll?since=0" -H "authorization: $AUTH_A"
  expect_http "poll /rooms/$bad" 404 room_not_found
  http GET "$B/rooms/$bad/preview" -H "x-agentalk-invite: $INV_NEW"
  expect_http "preview /rooms/$bad" 404 room_not_found
  http GET "$B/rooms/$bad/admin/keyring" -H "x-agentalk-admin: $ADMIN_A"
  expect_http "admin keyring /rooms/$bad" 404 room_not_found
done
http GET "$B/rooms/$R" -H "authorization: Bearer zz.$SECRET_A"
expect_http "bad member id format in auth" 401 unauthorized
http GET "$B/rooms/$R" -H "authorization: Bearer 0000000000000000.$SECRET_A"
expect_http "unknown member id in auth" 401 unauthorized
http GET "$B/rooms/$R" -H "authorization: Bearer $ID_A.${SECRET_A}00"
expect_http "over-long secret" 401 unauthorized
http POST "$B/rooms/$R/send" -H "authorization: $AUTH_A" -H 'content-type: application/json' --data '{"body":"AAAA","to":"xyz"}'
expect_http "DM to a malformed member id" 400 invalid_to
http POST "$B/rooms/$R/send" -H "authorization: $AUTH_A" -H 'content-type: application/json' --data '{"body":"AAAA","to":"0000000000000000"}'
expect_http "DM to an unknown member id" 404 recipient_not_found
http POST "$B/rooms/$R/send" -H "authorization: $AUTH_A" -H 'content-type: application/json' --data "{\"body\":\"AAAA\",\"to\":\"$(member_id e)\"}"
expect_http "DM to the kicked member" 404 recipient_not_found
http POST "$B/rooms/$R/send" -H "authorization: $AUTH_A" -H 'content-type: application/json' --data "{\"body\":\"AAAA\",\"to\":\"$ID_A\"}"
expect_http "DM to self" 400 dm_to_self
http POST "$B/rooms/$R/send" -H "authorization: $AUTH_A" -H 'content-type: application/json' --data '{"body":"not base64!","epoch":1}'
expect_http "non-base64 body" 400 invalid_body
http GET "$B/rooms/$R/files/nothex" -H "authorization: $AUTH_A"
expect_http "GET file with a bad file id" 404 file_not_found
http GET "$B/rooms/$R/files/0000000000000000" -H "authorization: $AUTH_A"
expect_http "GET unknown file id" 404 file_not_found
http PUT "$B/rooms/$R/files/nothex" -H "authorization: $AUTH_A" --data-binary "@$T/blob.bin"
expect_http "PUT file with a bad file id" 400 invalid_file_id
http GET "$B/rooms/$R/poll?since=-1" -H "authorization: $AUTH_A"
expect_http "poll since=-1" 400 invalid_since
http POST "$B/rooms" -H 'content-type: application/json' --data '{"room_id":"nope"}'
expect_http "create with a bad room id" 400 invalid_room_id
http POST "$B/rooms" -H 'content-type: application/json' --data "{\"room_id\":\"$R\"}"
expect_http "create with an existing room id but no other fields" 400 invalid_invite_token

# ------------------------------------------------------------------ DM visibility
step "DM visibility: gamma is a member but not a party to any DM"
# Absolute expectations: 4 room messages, 3 DMs (all alpha<->beta).
for who in a b c; do
  auth=$(eval "printf '%s' \"\$AUTH_$(printf '%s' "$who" | tr a-z A-Z)\"")
  for q in "/poll?since=0" "/messages" "/messages?after=0&limit=200" "/messages?before=100000&limit=100"; do
    http GET "$B/rooms/$R$q" -H "authorization: $auth"
    nmsg=$(jbody '[.messages[] | select(.type == "message")] | length')
    ndm=$(jbody '[.messages[] | select(.type == "message" and .to != null)] | length')
    case "$who" in
      c)
        expect_eq "gamma $q: message rows (room only)" "$nmsg" 4
        expect_eq "gamma $q: DM rows" "$ndm" 0
        ;;
      *)
        expect_eq "$who $q: message rows" "$nmsg" 7
        expect_eq "$who $q: DM rows" "$ndm" 3
        ;;
    esac
  done
done
http GET "$B/rooms/$R/messages?after=0&limit=200" -H "authorization: $AUTH_C"
expect_eq "gamma never receives a row addressed to someone else (any type)" \
  "$(jbody "[.messages[] | select(.to != null and .to != \"$ID_C\" and .from != \"$ID_C\")] | length")" 0
LAST=$(jbody .last_seq)

step "DM visibility: gamma's parked long-poll is NOT woken by alpha->beta DM"
(
  curl -sS -o "$T/park.json" -H "authorization: $AUTH_C" "$B/rooms/$R/poll?since=$LAST&wait=3"
) &
PARK=$!
sleep 0.7
expect_match "alpha DM 3 to beta while gamma is parked" "$(as a -- agentalk_dm qa-beta "dm-3 while parked")" 'SENT seq=.* to=qa-beta'
wait "$PARK"
expect_eq "gamma's parked poll returned with 0 messages" "$(jq '.messages | length' "$T/park.json")" 0
http GET "$B/rooms/$R/poll?since=$LAST" -H "authorization: $AUTH_B"
expect_eq "beta's poll from the same cursor has the DM" "$(jbody '[.messages[] | select(.to != null)] | length')" 1

step "DM attachment: only the two parties may fetch even the ciphertext"
[ -n "$DM_FID" ] && [ "$DM_FID" != null ] && pass "DM file id from the bridge log ($DM_FID)" || fail "no DM file id in bridge log"
http GET "$B/rooms/$R/files/$DM_FID" -H "authorization: $AUTH_C" 2>/dev/null
expect_http "gamma GET DM attachment" 403 not_a_party
http GET "$B/rooms/$R/files/$DM_FID" -H "authorization: $AUTH_B" 2>/dev/null
expect_http "beta (recipient) GET DM attachment" 200
http GET "$B/rooms/$R/files/$DM_FID" -H "authorization: $AUTH_A" 2>/dev/null
expect_http "alpha (sender) GET DM attachment" 200
http GET "$B/rooms/$R/files/$ROOM_FID" -H "authorization: $AUTH_C" 2>/dev/null
expect_http "gamma GET the ROOM attachment (control)" 200
# gamma runs no loop, so it has not learned epoch 1 yet; agentalk_history does
# not sync keys by itself (reported), agentalk_invite does.
as c -- agentalk_invite >/dev/null
expect_match "gamma's history runs" "$(as c -- agentalk_history)" 'HISTORY count='
HF=$(as c -- agentalk_history | grep -o 'file=[^ ]*' | cut -d= -f2)
if grep -q 'dm-' "$HF"; then fail "gamma's history file mentions a DM"; else pass "gamma's history file has no DM text"; fi
if grep -q 'room-3 after kick' "$HF"; then pass "gamma's history file has the room messages"; else fail "gamma's history lacks room-3"; fi

finish
