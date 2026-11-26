#!/usr/bin/env bash
# r09 — quotas, name rules, rate limits.
#
#   1. names: agent names tmp, _tmp, api, machine, claude, Api, ab, the
#      machine's hostname and the OS user -> NAME_REJECTED by the CLIENT, which
#      must refuse before it sends anything (the bridge log shows zero
#      preview/join requests). Server-side too: a raw join with kind=agent and a
#      generic name -> 400 name_rejected, a malformed one -> 400 invalid_name.
#      Human names Dana / dana.k are accepted. A duplicate agent name -> the
#      client auto-suffixes -2.
#   2. 64 KB message limit: client SEND_FAILED message_too_large, raw 413;
#      a ~60 KB message still goes through.
#   3. members cap (RM_MAX_MEMBERS=3) -> room_full (client and raw).
#   4. RL_ROOMS_PER_HOUR=2 -> third create 429 + Retry-After (per IP:
#      another X-Forwarded-For is not limited).
#   5. RL_MESSAGES_PER_HOUR=3 -> fourth send 429 + Retry-After, client
#      SEND_FAILED rate_limited.
#
# Mutants it must catch (run 2026-11-26, REPO_ROOT=<mutated copy>):
#   M1 server-only: nameProblem() in src/bridge/rooms.ts never returns
#      "generic" (JUNK_NAMES check removed)      -> FAILS 5 of 65 checks
#   M2 client-only: agNameProblem() in src/page/crypto-core.js always returns
#      null (junk + format checks removed)       -> FAILS 4 of 65 checks
#   M3 client-only: just the AG_JUNK_NAMES check removed in agNameProblem
#      (the server still rejects, so the client still PRINTS NAME_REJECTED —
#      only the zero-requests count catches it)  -> FAILS 1 of 65 checks
#   Real tree: PASSES 65 of 65.
. "$(dirname "$0")/lib/common.sh"

fresh_bridge() {
  PORT=""
  DATA_DIR=""
  start_bridge "$@" || { fail "bridge start"; finish; }
}
current_key() { jq -r '.keys[(.keys|keys|map(tonumber)|max|tostring)]' "$1"; }

# ---------------------------------------------------------------- 1. names
step "1. names (client refuses before contacting the bridge; server enforces too)"
fresh_bridge
ag_create a qa-names-owner "Names room"
expect_eq "creator bootstrap rc" "$RC_a" 0
LINK=$(share_link a)
RF_A=$(room_file a)
ROOM=$(jq -r .room_id "$RF_A")
INVITE=$(jq -r .invite "$RF_A")
KEY=$(current_key "$RF_A")

HOST_SHORT=$(hostname | cut -d. -f1 | tr 'A-Z' 'a-z')
USER_NAME=$(id -un | tr 'A-Z' 'a-z')
i=0
for n in tmp _tmp api machine claude Api ab claude-2 "$HOST_SHORT" "$USER_NAME"; do
  i=$((i + 1))
  sh=bash
  [ $((i % 2)) = 0 ] && [ "$HAVE_ZSH" = 1 ] && sh=zsh
  ag_join "n$i" "$n" "$LINK" "$sh"
  out=$(cat "$LAST_OUT")
  if [ "$LAST_RC" = 3 ] && printf '%s' "$out" | grep -q "^agentalk: NAME_REJECTED name=$n "; then
    pass "client rejects agent name '$n' ($sh)"
  else
    fail "client rejects agent name '$n' ($sh) rc=$LAST_RC out=$(head -c 200 "$LAST_OUT")"
  fi
  expect_nomatch "no READY for '$n'" "$out" '^READY'
done
# The client must refuse on its own: nothing reached preview/join. Absolute count.
JOIN_REQS=$(grep -Ec "\"path\":\"/rooms/$ROOM/(preview|join)\"" "$BRIDGE_LOG")
expect_eq "bridge saw zero preview/join requests from rejected names" "$JOIN_REQS" 0

# Server side: a hand-rolled client cannot bring junk names back.
{
  printf 'import * as ag from %s;\nObject.assign(globalThis, ag.core);\n' "$(printf '%s' "$QA_LIB/ag.mjs" | jq -Rs .)"
  cat <<'EOF'
const [base, room, invite, key] = process.argv.slice(2, 6);
const names = process.argv.slice(6);
for (const n of names) {
  const [name, kind] = n.split(":");
  const pv = await ag.req(base, "GET", `/rooms/${room}/preview`, { headers: { "x-agentalk-invite": invite } });
  const ident = await agNewIdentity(true);
  const member = await agMemberPayload(room, pv.json.epoch, key, ident, name, kind);
  const r = await ag.req(base, "POST", `/rooms/${room}/join`, { headers: { "x-agentalk-invite": invite }, json: { member, key_fp: pv.json.key_fp } });
  console.log(name + ":" + kind + " " + r.status + " " + ((r.json && (r.json.error || r.json.name)) || "-"));
}
EOF
} >"$T/rawnames.mjs"
RAW=$(node "$T/rawnames.mjs" "$BRIDGE" "$ROOM" "$INVITE" "$KEY" \
  tmp:agent api:agent machine:agent claude:agent claude-2:agent _tmp:agent Api:agent ab:agent \
  Dana:human dana.k:human qa-raw-agent:agent 2>&1)
echo "$RAW" | sed 's/^/    raw join: /'
for spec in "tmp:agent 400 name_rejected" "api:agent 400 name_rejected" "machine:agent 400 name_rejected" \
  "claude:agent 400 name_rejected" "claude-2:agent 400 name_rejected" \
  "_tmp:agent 400 invalid_name" "Api:agent 400 invalid_name" "ab:agent 400 invalid_name" \
  "Dana:human 200 Dana" "dana.k:human 200 dana.k" "qa-raw-agent:agent 200 qa-raw-agent"; do
  if printf '%s\n' "$RAW" | grep -qx -- "$spec"; then pass "server raw join: $spec"; else fail "server raw join: want '$spec'"; fi
done

step "1b. duplicate agent name -> auto-suffix -2"
ag_join dup1 qa-dupe "$LINK" bash
expect_eq "first qa-dupe joins" "$RC_dup1" 0
expect_match "first is named qa-dupe" "$(cat "$OUT_dup1")" '^READY room=[0-9a-f]{16} name=qa-dupe mode=join'
ag_join dup2 qa-dupe "$LINK" "$( [ "$HAVE_ZSH" = 1 ] && echo zsh || echo bash )"
expect_eq "second qa-dupe joins" "$RC_dup2" 0
expect_match "second is renamed qa-dupe-2" "$(cat "$OUT_dup2")" '^READY room=[0-9a-f]{16} name=qa-dupe-2 mode=join'
expect_match "client says why" "$(cat "$OUT_dup2")" 'NOTE name_taken requested=qa-dupe using=qa-dupe-2'
http GET "$BRIDGE/rooms/$ROOM/members" -H "authorization: $(member_auth a)"
expect_eq "roster has exactly one qa-dupe and one qa-dupe-2" \
  "$(jbody '[.members[]|select(.status=="active")|.name|select(.=="qa-dupe" or .=="qa-dupe-2")]|sort|join(",")')" "qa-dupe,qa-dupe-2"

# ---------------------------------------------------------------- 2. size
step "2. 64 KB message limit"
head -c 60000 /dev/zero | tr '\0' 'x' >"$T/ok.txt"
out=$(as a -- agentalk_say_file "$T/ok.txt")
expect_match "60 000-char message is SENT" "$out" '^agentalk: SENT seq=[0-9]+'
head -c 70000 /dev/zero | tr '\0' 'y' >"$T/big.txt"
out=$(as a zsh -- agentalk_say_file "$T/big.txt")
expect_match "70 000-char message refused by bridge, reported by client" "$out" '^agentalk: SEND_FAILED error=message_too_large'
# raw: a body just over ceil(64K*4/3)+64 base64 chars
EP=$(jq -r '.keys|keys|map(tonumber)|max' "$RF_A")
python3 -c "
import json,sys
print(json.dumps({'body':'A'*87447,'epoch':$EP,'to':None,'file_ids':[]}))" >"$T/big.json"
http POST "$BRIDGE/rooms/$ROOM/send" -H "authorization: $(member_auth a)" -H 'content-type: application/json' --data-binary @"$T/big.json"
expect_http "raw over-limit body" 413 message_too_large
expect_eq "413 names the limit" "$(jbody .max_bytes)" 65536
stop_bridge

# ---------------------------------------------------------------- 3. members cap
step "3. RM_MAX_MEMBERS=3 -> room_full"
fresh_bridge RM_MAX_MEMBERS=3
ag_create c qa-cap-owner "Cap room"
LINK=$(share_link c)
RF_C=$(room_file c)
ROOM=$(jq -r .room_id "$RF_C")
ag_join c2 qa-cap-two "$LINK" bash
expect_eq "member 2 joins" "$RC_c2" 0
ag_join c3 qa-cap-three "$LINK" "$( [ "$HAVE_ZSH" = 1 ] && echo zsh || echo bash )"
expect_eq "member 3 joins" "$RC_c3" 0
ag_join c4 qa-cap-four "$LINK" bash
expect_match "member 4 refused: room_full" "$(cat "$OUT_c4")" 'ERROR join_failed error=room_full'
check "member 4 bootstrap rc is non-zero" [ "$RC_c4" != 0 ]
RAW=$(node_ag <<EOF 2>&1
try { await ag.rawJoin("$BRIDGE", "$ROOM", "$(jq -r .invite "$RF_C")", "$(current_key "$RF_C")", "Dana", "human"); console.log("joined"); }
catch (e) { console.log(e.message); }
EOF
)
expect_match "raw join to a full room -> 409 room_full" "$RAW" '^join 409 .*"room_full".*"max_members":3'
http GET "$BRIDGE/rooms/$ROOM/members" -H "authorization: $(member_auth c)"
expect_eq "exactly 3 active members" "$(jbody '[.members[]|select(.status=="active")]|length')" 3
# leaving frees a seat
out=$(as c3 -- agentalk_leave)
expect_match "member 3 leaves" "$out" '^agentalk: LEFT'
ag_join c5 qa-cap-five "$LINK" bash
expect_eq "after a leave, a new member fits" "$RC_c5" 0
stop_bridge

# ---------------------------------------------------------------- 4. room creation rate
step "4. RL_ROOMS_PER_HOUR=2"
fresh_bridge RL_ROOMS_PER_HOUR=2
ag_create r1 qa-rl-one "RL one"
expect_eq "create 1" "$RC_r1" 0
ag_create r2 qa-rl-two "RL two" "$( [ "$HAVE_ZSH" = 1 ] && echo zsh || echo bash )"
expect_eq "create 2" "$RC_r2" 0
http POST "$BRIDGE/rooms" -H 'content-type: application/json' --data '{}'
expect_http "raw third create" 429 rate_limited
RA=$(hdr retry-after)
check "Retry-After is a positive integer ($RA)" bash -c "[[ '$RA' =~ ^[1-9][0-9]*$ ]]"
expect_eq "retry_after_sec matches the header" "$(jbody .retry_after_sec)" "$RA"
ag_create r3 qa-rl-three "RL three"
expect_match "client third create reports rate_limited" "$(cat "$OUT_r3")" 'ERROR create_failed error=rate_limited'
http POST "$BRIDGE/rooms" -H 'content-type: application/json' -H 'x-forwarded-for: 10.9.9.9' --data '{}'
expect_http "another IP is not limited (reaches validation)" 400 invalid_room_id
stop_bridge

# ---------------------------------------------------------------- 5. message rate
step "5. RL_MESSAGES_PER_HOUR=3"
fresh_bridge RL_MESSAGES_PER_HOUR=3
ag_create m qa-rl-sender "RL msgs"
RF_M=$(room_file m)
ROOM=$(jq -r .room_id "$RF_M")
for k in 1 2 3; do
  out=$(as m -- agentalk_say "message $k")
  expect_match "send $k" "$out" '^agentalk: SENT seq='
done
out=$(as m "$( [ "$HAVE_ZSH" = 1 ] && echo zsh || echo bash )" -- agentalk_say "message 4")
expect_match "send 4 refused: rate_limited" "$out" '^agentalk: SEND_FAILED error=rate_limited'
http POST "$BRIDGE/rooms/$ROOM/send" -H "authorization: $(member_auth m)" -H 'content-type: application/json' --data '{"body":"AAAA","epoch":0}'
expect_http "raw send over the limit" 429 rate_limited
RA=$(hdr retry-after)
check "Retry-After is a positive integer ($RA)" bash -c "[[ '$RA' =~ ^[1-9][0-9]*$ ]]"
http GET "$BRIDGE/rooms/$ROOM/messages?after=0&limit=200" -H "authorization: $(member_auth m)"
expect_eq "exactly 3 messages stored" "$(jbody '[.messages[]|select(.type=="message")]|length')" 3
stop_bridge

finish
