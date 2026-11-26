#!/usr/bin/env bash
# r06 — kick + key rotation, end to end, with real receivers (zsh and bash).
#
# Covers:
#   - admin kicks B: B's loop emits KICKED and exits; B's poll/send/files -> 403 member_removed
#   - the old invite -> 401 invite_invalid on preview AND join (raw + client)
#   - a new invite works: the admin's share file, AND a non-admin member's
#     `agentalk_invite` output after a later rotation
#   - survivor C's loop emits KEY_ROTATED (exactly once) and MEMBER_KICKED (exactly once)
#   - a send under a stale epoch gets 409 from the bridge, the helper refetches
#     keys and retries, and prints SENT (bridge log shows the 409 first)
#   - a post-kick joiner reads pre-kick history (walk back to K_0)
#   - forged rotation (wrong admin signing key / tampered admin_sig) -> 400 bad_admin_signature
#   - client-side: agSyncForward / agWalkBack on a tampered commit or admin_sig
#     throw bad_commit / bad_admin_signature
#   - roster race: bundles omitting an active member -> 409 roster_changed
#
# Mutants it must catch (results recorded 2026-11-26):
#   M1 rooms.ts rotate(): drop `UPDATE members SET status = 'kicked'`  -> FAILS 7 of 49
#      (B's poll/send/files/history all 200; KICKED alone still fires, because
#      the parked poll is evicted with 403 — which is why the raw checks exist)
#   M2 rooms.ts send(): drop `epoch !== room.current_epoch` (accept stale) -> FAILS 2 of 49
#   real tree                                                              -> PASSES 49 of 49
. "$(dirname "$0")/lib/common.sh"

start_bridge || exit 1
# The session env file does not carry AGENTALK_TMP, so helper calls would
# write share files to /tmp; pin each label's TMP explicitly.
ast() { local l="$1"; ( export AGENTALK_TMP="$(eval "printf '%s' \"\$HOME_$l\"")/tmp"; as "$@" ); }
SH1=bash; SH2=bash
[ "$HAVE_ZSH" = 1 ] && SH2=zsh

step "setup: A creates (admin), B and C join"
ag_create a qa-admin-alpha "Kick test room" "$SH2" || { fail "create rc=$RC_a"; finish; }
LINK1=$(share_link a)
ag_join b qa-beta "$LINK1" "$SH2" || fail "B join rc=$RC_b"
ag_join c qa-gamma "$LINK1" "$SH1" || fail "C join rc=$RC_c"
RID=$(room_id a)
B_ID=$(member_id b)
C_ID=$(member_id c)
B_AUTH=$(member_auth b)
OLD_INVITE=$(printf '%s' "$LINK1" | sed 's/.*#i=\([0-9a-f]*\).*/\1/')
expect_match "pre-kick message sent" "$(ast a -- agentalk_say 'pre-kick history marker 7731')" 'SENT seq='

loop_start a 90 "$SH2"
loop_start b 90 "$SH2"
loop_start c 90 "$SH1"
EV_B=$(events_file b)
EV_C=$(events_file c)
wait_for "$EV_B" 'CATCHUP' 15 || fail "B loop never caught up"
wait_for "$EV_C" 'CATCHUP' 15 || fail "C loop never caught up"
sleep 1

step "admin kicks B"
OUT=$(ast a -- agentalk_kick qa-beta)
expect_match "kick prints ROTATED epoch=1 kicked=qa-beta" "$OUT" 'ROTATED epoch=1 kicked=qa-beta'
check "B's loop ($SH2) emits KICKED" wait_for "$EV_B" "^agentalk: KICKED room=$RID" 15
sleep 1
for i in $(seq 1 30); do loop_alive b || break; sleep 0.2; done
check "B's loop exited after KICKED" bash -c '! kill -0 -- "-$1" 2>/dev/null' _ "$LOOP_PGID_b"
expect_eq "KICKED emitted exactly once" "$(count "$EV_B" '^agentalk: KICKED')" 1
check "C's loop ($SH1) emits KEY_ROTATED epoch=1" wait_for "$EV_C" '^agentalk: KEY_ROTATED epoch=1$' 15
check "C's loop emits MEMBER_KICKED name=qa-beta" wait_for "$EV_C" '^agentalk: MEMBER_KICKED name=qa-beta$' 5
sleep 1
expect_eq "C: KEY_ROTATED exactly once" "$(count "$EV_C" '^agentalk: KEY_ROTATED')" 1
expect_eq "C: MEMBER_KICKED exactly once" "$(count "$EV_C" '^agentalk: MEMBER_KICKED')" 1
expect_eq "C: no KEY_ROTATION_FAILED" "$(count "$EV_C" 'KEY_ROTATION_FAILED')" 0

step "B is locked out (raw API)"
http GET "$BRIDGE/rooms/$RID/poll?since=0" -H "authorization: $B_AUTH"
expect_http "B poll" 403 member_removed
expect_eq "B poll reason" "$(jbody .reason)" kicked
http POST "$BRIDGE/rooms/$RID/send" -H "authorization: $B_AUTH" -H 'content-type: application/json' -d '{"body":"AAAA","epoch":1}'
expect_http "B send" 403 member_removed
http GET "$BRIDGE/rooms/$RID/files/0123456789abcdef" -H "authorization: $B_AUTH"
expect_http "B file GET" 403 member_removed
http PUT "$BRIDGE/rooms/$RID/files/0123456789abcdef" -H "authorization: $B_AUTH" -H 'content-type: application/octet-stream' --data-binary "$(head -c 40 /dev/zero | tr '\0' x)"
expect_http "B file PUT" 403 member_removed
http GET "$BRIDGE/rooms/$RID/messages?after=0" -H "authorization: $B_AUTH"
expect_http "B history" 403 member_removed
expect_match "B's agentalk_say fails" "$(ast b "$SH2" -- agentalk_say 'am I still here')" 'SEND_FAILED'

step "old invite is dead"
http GET "$BRIDGE/rooms/$RID/preview" -H "x-agentalk-invite: $OLD_INVITE"
expect_http "old invite preview" 401 invite_invalid
http POST "$BRIDGE/rooms/$RID/join" -H "x-agentalk-invite: $OLD_INVITE" -H 'content-type: application/json' -d '{}'
expect_http "old invite join" 401 invite_invalid
ag_join x qa-xray "$LINK1"
expect_match "client join with old link -> invite_invalid" "$(cat "$OUT_x")" 'ERROR invite_invalid'
check "client join with old link exits non-zero" test "$RC_x" != 0

step "admin's new invite works; post-kick joiner reads pre-kick history"
LINK2=$(share_link a)
check "admin share file holds a NEW link" test -n "$LINK2" -a "$LINK2" != "$LINK1"
ag_join d qa-delta "$LINK2" "$SH2"
expect_eq "D joins with the new link (rc)" "$RC_d" 0
expect_match "D join READY mode=join" "$(cat "$OUT_d")" 'READY room=.* mode=join'
H=$(ast d "$SH2" -- agentalk_history)
HF=$(printf '%s' "$H" | grep -o 'file=[^ ]*' | cut -d= -f2)
check "D's history includes the pre-kick message" grep -q 'pre-kick history marker 7731' "$HF"
check "D's history has no undecryptable rows" bash -c '! grep -q "could not decrypt" "$1"' _ "$HF"
expect_eq "D holds keys for epochs 0 and 1" "$(jq -c '.keys|keys' "$(room_file d)")" '["0","1"]'

step "stale epoch: C sends with only the old key, the helper retries"
loop_stop c
OUT=$(ast a -- agentalk_rotate)
expect_match "admin rotate -> epoch 2" "$OUT" 'ROTATED epoch=2'
expect_eq "C's registry still only knows epochs 0,1" "$(jq -c '.keys|keys' "$(room_file c)")" '["0","1"]'
OUT=$(ast c "$SH1" -- agentalk_say 'sent across a rotation 5512')
expect_match "C's send after the rotation prints SENT" "$OUT" '^agentalk: SENT seq=[0-9]+$'
NSTALE=$(grep '"event":"send_failed"' "$BRIDGE_LOG" | grep "\"member_id\":\"$C_ID\"" | grep -c '"reason":"stale_epoch"')
expect_eq "bridge logged exactly one 409 stale_epoch for C first" "$NSTALE" 1
expect_eq "C's registry learned epoch 2 on retry" "$(jq -c '.keys|keys' "$(room_file c)")" '["0","1","2"]'
H=$(ast a -- agentalk_history)
HF=$(printf '%s' "$H" | grep -o 'file=[^ ]*' | cut -d= -f2)
check "the retried message is readable by another member" grep -q 'sent across a rotation 5512' "$HF"

step "a NON-admin member's agentalk_invite works after the rotation"
OUT=$(ast c "$SH1" -- agentalk_invite)
expect_match "C's agentalk_invite prints INVITE" "$OUT" '^agentalk: INVITE share_file='
CSHARE=$(printf '%s' "$OUT" | grep -o 'share_file=[^ ]*' | cut -d= -f2)
LINK3=$(grep -o 'http[^ ]*#i=[^ ]*' "$CSHARE" | head -1)
check "C's link is not the epoch-1 link" test -n "$LINK3" -a "$LINK3" != "$LINK2"
ag_join e qa-echo "$LINK3" "$SH1"
expect_eq "E joins with C's link (rc)" "$RC_e" 0
expect_match "E join READY" "$(cat "$OUT_e")" 'READY room=.* mode=join'
H=$(ast e -- agentalk_history)
HF=$(printf '%s' "$H" | grep -o 'file=[^ ]*' | cut -d= -f2)
check "E (joined at epoch 2) reads epoch-0 history" grep -q 'pre-kick history marker 7731' "$HF"

step "forged rotations and roster race (server side)"
AFILE=$(room_file a)
CFILE=$(room_file c)
RES=$(BRIDGE="$BRIDGE" AFILE="$AFILE" node_ag <<'EOF'
const entry = ag.readJSON(process.env.AFILE);
const B = process.env.BRIDGE, R = entry.room_id;
const a = await agAdminDerive(R, entry.admin_seed);
const kr = await ag.req(B, "GET", `/rooms/${R}/admin/keyring`, { headers: { "x-agentalk-admin": a.auth } });
const ring = await agKeyringOpen(R, a.wrap, kr.json.admin_keyring_ct);
const mem = await ag.req(B, "GET", `/rooms/${R}/members`, { headers: ag.bearer(entry) });
const roster = await agVerifyRoster(R, mem.json.members, ring.keys);
const post = (body) => ag.req(B, "POST", `/rooms/${R}/admin/rotate`, { headers: { "x-agentalk-admin": a.auth }, json: body });
const out = {};
// 1. signed with a different ECDSA key
const other = await agEcdsaGenerate();
const fakeRing = { ...ring, admin_jwk: await crypto.subtle.exportKey("jwk", other.privateKey) };
let rot = await agBuildRotation(R, fakeRing, a.wrap, roster, [], null);
let r = await post(rot.body);
out.wrong_key = r.status + " " + r.json?.error;
// 2. genuine build, tampered signature
rot = await agBuildRotation(R, ring, a.wrap, roster, [], null);
const sig = agUnb64(rot.body.admin_sig); sig[5] ^= 1;
r = await post({ ...rot.body, admin_sig: agB64(sig) });
out.tampered_sig = r.status + " " + r.json?.error;
// 3. genuine build, one active member's bundle omitted
rot = await agBuildRotation(R, ring, a.wrap, roster, [], null);
r = await post({ ...rot.body, bundles: rot.body.bundles.slice(1) });
out.omitted_bundle = r.status + " " + r.json?.error;
const info = await ag.req(B, "GET", `/rooms/${R}`, { headers: ag.bearer(entry) });
out.epoch_after = info.json.epoch;
console.log(JSON.stringify(out));
EOF
)
expect_eq "rotation signed by a different key" "$(printf '%s' "$RES" | jq -r .wrong_key)" "400 bad_admin_signature"
expect_eq "rotation with tampered admin_sig" "$(printf '%s' "$RES" | jq -r .tampered_sig)" "400 bad_admin_signature"
expect_eq "rotation omitting an active member's bundle" "$(printf '%s' "$RES" | jq -r .omitted_bundle)" "409 roster_changed"
expect_eq "none of them committed (epoch still 2)" "$(printf '%s' "$RES" | jq -r .epoch_after)" 2

step "client-side verification rejects tampered epochs"
RES=$(BRIDGE="$BRIDGE" AFILE="$AFILE" CFILE="$CFILE" node_ag <<'EOF'
const A = ag.readJSON(process.env.AFILE), C = ag.readJSON(process.env.CFILE);
const B = process.env.BRIDGE, R = A.room_id;
const kr = await ag.req(B, "GET", `/rooms/${R}/keys?since_epoch=-1`, { headers: ag.bearer(C) });
const epochs = kr.json.epochs, bundles = kr.json.bundles;
const flipHex = (h) => (h[0] === "0" ? "1" : "0") + h.slice(1);
const flipSig = (s) => { const b = agUnb64(s); b[3] ^= 1; return agB64(b); };
const tamper = (list, e, f) => list.map((x) => (x.epoch === e ? f({ ...x }) : x));
const run = async (fn) => { try { await fn(); return "ok"; } catch (e) { return e.message; } };
const priv = await agEcdhImportPrivJwk(C.ecdh_jwk, false);
const cur = A.keys[2];
const out = {};
out.walk_ok = await run(async () => { const k = await agWalkBack(R, epochs, cur, A.admin_pub); if (k[0] !== A.keys[0]) throw new Error("wrong_k0"); });
out.walk_commit = await run(() => agWalkBack(R, tamper(epochs, 1, (x) => ((x.commit = flipHex(x.commit)), x)), cur, A.admin_pub));
out.walk_sig = await run(() => agWalkBack(R, tamper(epochs, 2, (x) => ((x.admin_sig = flipSig(x.admin_sig)), x)), cur, A.admin_pub));
const have = { 0: A.keys[0], 1: A.keys[1] };
const e2 = epochs.filter((x) => x.epoch === 2);
out.sync_ok = await run(async () => { const k = await agSyncForward(R, have, e2, bundles, C.member_id, priv, A.admin_pub); if (k[2] !== A.keys[2]) throw new Error("wrong_k2"); });
out.sync_commit = await run(() => agSyncForward(R, have, tamper(e2, 2, (x) => ((x.commit = flipHex(x.commit)), x)), bundles, C.member_id, priv, A.admin_pub));
out.sync_sig = await run(() => agSyncForward(R, have, tamper(e2, 2, (x) => ((x.admin_sig = flipSig(x.admin_sig)), x)), bundles, C.member_id, priv, A.admin_pub));
// a correctly-formed epoch signed by someone else's admin key
const other = await agEcdsaGenerate();
const otherPub = await agPubRawB64(other.publicKey);
out.sync_other_admin = await run(() => agSyncForward(R, have, e2, bundles, C.member_id, priv, otherPub));
console.log(JSON.stringify(out));
EOF
)
for k in walk_ok sync_ok; do expect_eq "control: $k verifies" "$(printf '%s' "$RES" | jq -r .$k)" ok; done
expect_eq "agWalkBack, tampered commit" "$(printf '%s' "$RES" | jq -r .walk_commit)" bad_commit
expect_eq "agWalkBack, tampered admin_sig" "$(printf '%s' "$RES" | jq -r .walk_sig)" bad_admin_signature
expect_eq "agSyncForward, tampered commit" "$(printf '%s' "$RES" | jq -r .sync_commit)" bad_commit
expect_eq "agSyncForward, tampered admin_sig" "$(printf '%s' "$RES" | jq -r .sync_sig)" bad_admin_signature
expect_eq "agSyncForward, pinned admin key differs" "$(printf '%s' "$RES" | jq -r .sync_other_admin)" bad_admin_signature

finish
