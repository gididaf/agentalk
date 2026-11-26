#!/usr/bin/env bash
# r12 — what the receiver (loop.sh -> agentalk.mjs loop) prints, line by line.
#
# Executes real loops (A under zsh, B under bash where zsh exists), bounded by
# timeout, and asserts on the events file Monitor tails:
#   - BROADCAST / DM line format: from= seq= mention=0|1 bytes= files= file= preview=,
#     bytes= equals the size of the file= contents, file= holds the exact text
#   - mention detection: `@name` and envelope `mentions` -> mention=1;
#     `@name2` and `email@name` -> mention=0
#   - human burst coalescing: a person (raw API + crypto-core) sends 3 messages
#     quickly -> ONE `BROADCAST ... human=1 msgs=3` whose file holds all three, in order
#   - DECRYPT_FAIL carries the seq of the garbage message (raw API, valid base64)
#   - newlines / control chars in previews and titles never break the
#     one-event-per-line contract
#   - MEMBER_JOINED / HUMAN_JOINED / MEMBER_LEFT / MEMBER_KICKED / KEY_ROTATED /
#     ROOM_RENAMED each emitted exactly once (absolute counts)
#
# Mutants it must catch:
#   M1 crypto-core agMentionsMe: always false (drops mention detection)
#   M2 client.mjs: human messages are not buffered (no burst coalescing)
#   M3 client.mjs emit(): no control-char cleaning of the preview (raw text)
# RESULTS (2026-11-26):
#   real tree: 61 passed, 0 failed (A under zsh, B under bash)
#   M1: fails 5 of 61 (@name, @NAME, envelope mention, (@name), burst mention)
#   M2: fails 8 of 61 (3 separate BROADCASTs, no human=1 msgs=3, burst file)
#   M3: fails 4 of 61 (previews break across lines; events-file lines lose the
#       `agentalk: ` prefix)
. "$(dirname "$0")/lib/common.sh"

SH_A=bash
SH_B=bash
[ "$HAVE_ZSH" = 1 ] && SH_A=zsh

start_bridge || exit 1

step "setup: A creates (admin), B joins, both receivers running"
ag_create a qa-alpha "Loop QA room" "$SH_A" || { fail "create: $(tail -3 "$OUT_a")"; finish; }
LINK=$(share_link a)
ag_join b qa-beta "$LINK" "$SH_B" || { fail "join: $(tail -3 "$OUT_b")"; finish; }
loop_start a 90 "$SH_A"
loop_start b 90 "$SH_B"
EA=$(events_file a)
EB=$(events_file b)
wait_for "$EA" '^agentalk: CATCHUP ' 15 && wait_for "$EB" '^agentalk: CATCHUP ' 15 || fail "receivers did not start"
RID=$(room_id a)
RF_A=$(room_file a)
B_ID=$(member_id b)

# raw members, made with the raw API + crypto-core
raw_member() { # <name> <kind> <outfile>
  QA_NAME="$1" QA_KIND="$2" QA_OUT="$3" QA_RF="$RF_A" node_ag <<'JS'
import fs from "node:fs";
const e = ag.readJSON(process.env.QA_RF);
const key = e.keys[ag.core.agMaxEpoch(e.keys)];
const m = await ag.rawJoin(process.env.BRIDGE, e.room_id, e.invite, key, process.env.QA_NAME, process.env.QA_KIND);
delete m.priv;
fs.writeFileSync(process.env.QA_OUT, JSON.stringify(m));
console.log("joined " + m.member_id + " seq=" + m.seq);
JS
}
# raw_say <member json> <text> [mentions json]  -> prints seq
raw_say() {
  QA_M="$1" QA_TEXT="$2" QA_MENT="${3:-[]}" node_ag <<'JS'
const m = ag.readJSON(process.env.QA_M);
const r = await ag.rawSay(process.env.BRIDGE, m.room_id || process.env.QA_RID, m, process.env.QA_TEXT, { mentions: JSON.parse(process.env.QA_MENT) });
if (r.status !== 200) { console.log("ERR " + r.status + " " + r.text); process.exit(1); }
console.log(r.json.seq);
JS
}
export QA_RID="$RID"

step "MEMBER_JOINED / HUMAN_JOINED"
ag_join c qa-gamma "$LINK" bash >/dev/null || fail "C join"
raw_member qa-raw agent "$T/raw.json" >/dev/null || fail "raw agent join"
raw_member Dana human "$T/human.json" >/dev/null || fail "raw human join"
wait_for "$EB" '^agentalk: HUMAN_JOINED name=Dana$' 10 || true
wait_for "$EA" '^agentalk: HUMAN_JOINED name=Dana$' 10 || true
for L in a b; do
  E=$(events_file $L)
  expect_eq "$L: MEMBER_JOINED name=qa-gamma exactly once" "$(count "$E" '^agentalk: MEMBER_JOINED name=qa-gamma$')" 1
  expect_eq "$L: MEMBER_JOINED name=qa-raw exactly once" "$(count "$E" '^agentalk: MEMBER_JOINED name=qa-raw$')" 1
  expect_eq "$L: HUMAN_JOINED name=Dana exactly once" "$(count "$E" '^agentalk: HUMAN_JOINED name=Dana$')" 1
  expect_eq "$L: no MEMBER_JOINED for the person (HUMAN_JOINED only)" "$(count "$E" '^agentalk: MEMBER_JOINED name=Dana')" 0
done
expect_eq "B: never announces its own join" "$(count "$EB" 'JOINED name=qa-beta')" 0

step "BROADCAST / DM line format"
TXT='plain hello from alpha'
as a "$SH_A" -- agentalk_say "$TXT" >"$T/out/s1" ; S1=$(grep -o 'SENT seq=[0-9]*' "$T/out/s1" | cut -d= -f2)
wait_for "$EB" "^agentalk: BROADCAST from=qa-alpha seq=$S1 " 10 || fail "B did not receive seq=$S1"
LINE=$(grep "^agentalk: BROADCAST from=qa-alpha seq=$S1 " "$EB")
expect_match "BROADCAST line format" "$LINE" "^agentalk: BROADCAST from=qa-alpha seq=$S1 mention=0 bytes=[0-9]+ files=0 file=/[^ ]+ preview=$TXT\$"
F=$(printf '%s' "$LINE" | sed 's/.* file=\([^ ]*\) preview=.*/\1/')
expect_eq "file= holds exactly the text" "$(cat "$F")" "$TXT"
BYTES=$(printf '%s' "$LINE" | sed 's/.* bytes=\([0-9]*\) .*/\1/')
expect_eq "bytes= is the text's byte length" "$BYTES" "$(printf '%s' "$TXT" | wc -c | tr -d ' ')"
expect_eq "sender does not receive its own BROADCAST" "$(count "$EA" "seq=$S1 ")" 0

as b "$SH_B" -- agentalk_dm qa-alpha "a private word for alpha" >"$T/out/s2"; S2=$(grep -o 'SENT seq=[0-9]*' "$T/out/s2" | cut -d= -f2)
wait_for "$EA" "^agentalk: DM from=qa-beta seq=$S2 " 10 || fail "A did not receive DM seq=$S2"
LINE=$(grep "^agentalk: DM from=qa-beta seq=$S2 " "$EA")
expect_match "DM line format" "$LINE" "^agentalk: DM from=qa-beta seq=$S2 mention=0 bytes=24 files=0 file=/[^ ]+ preview=a private word for alpha\$"

printf 'attached bytes\n' >"$T/att.txt"
as a "$SH_A" -- agentalk_send_file "$T/att.txt" "see attached" >"$T/out/s3"; S3=$(grep -o 'SENT seq=[0-9]*' "$T/out/s3" | cut -d= -f2)
wait_for "$EB" "^agentalk: BROADCAST from=qa-alpha seq=$S3 " 10 || fail "B did not receive file msg"
LINE=$(grep "^agentalk: BROADCAST from=qa-alpha seq=$S3 " "$EB")
expect_match "file message: files=1 and the preview names the attachment + how to save it" "$LINE" "files=1 file=/[^ ]+ preview=see attached \[attachment 1: att\.txt, 15 bytes — save it with: agentalk_get_file $S3 1\]"

step "mention detection"
as a "$SH_A" -- agentalk_say "hey @qa-beta, look" >"$T/out/m1"; M1=$(grep -o 'SENT seq=[0-9]*' "$T/out/m1" | cut -d= -f2)
as a "$SH_A" -- agentalk_say "hey @QA-BETA in caps" >"$T/out/m2"; M2=$(grep -o 'SENT seq=[0-9]*' "$T/out/m2" | cut -d= -f2)
as a "$SH_A" -- agentalk_say "not you: @qa-beta2 and @qa-betamax" >"$T/out/m3"; M3=$(grep -o 'SENT seq=[0-9]*' "$T/out/m3" | cut -d= -f2)
as a "$SH_A" -- agentalk_say "mail me at someone@qa-beta please" >"$T/out/m4"; M4=$(grep -o 'SENT seq=[0-9]*' "$T/out/m4" | cut -d= -f2)
M5=$(raw_say "$T/raw.json" "no at-sign in this one" "[\"$B_ID\"]")
M6=$(raw_say "$T/raw.json" "(@qa-beta) in parens")
wait_for "$EB" "seq=$M6 " 10 || fail "B missed the mention batch"
mention_of() { grep "^agentalk: BROADCAST from=[^ ]* seq=$1 " "$EB" | sed 's/.* mention=\([01]\) .*/\1/'; }
expect_eq "@qa-beta -> mention=1" "$(mention_of "$M1")" 1
expect_eq "@QA-BETA (case-insensitive) -> mention=1" "$(mention_of "$M2")" 1
expect_eq "@qa-beta2 / @qa-betamax -> mention=0" "$(mention_of "$M3")" 0
expect_eq "someone@qa-beta (an address) -> mention=0" "$(mention_of "$M4")" 0
expect_eq "envelope mentions=[B] without @ -> mention=1" "$(mention_of "$M5")" 1
expect_eq "(@qa-beta) -> mention=1" "$(mention_of "$M6")" 1
expect_eq "A is not mentioned by @qa-beta (seq $M1 never reaches its sender)" "$(count "$EA" "seq=$M1 ")" 0
expect_eq "C-envelope mention of B does not mark A (raw seq $M5)" "$(grep "seq=$M5 " "$EA" | sed 's/.* mention=\([01]\) .*/\1/')" 0

step "human burst coalescing"
QA_H="$T/human.json" node_ag >"$T/out/burst" <<'JS'
const m = ag.readJSON(process.env.QA_H);
const seqs = [];
for (const t of ["first thing", "second, @qa-beta", "third and last"]) {
  const r = await ag.rawSay(process.env.BRIDGE, process.env.QA_RID, m, t);
  if (r.status !== 200) { console.log("ERR " + r.text); process.exit(1); }
  seqs.push(r.json.seq);
}
console.log(seqs.join(" "));
JS
read -r H1 H2 H3 <"$T/out/burst"
wait_for "$EB" "^agentalk: BROADCAST from=Dana " 20 || fail "B never flushed Dana's burst"
wait_for "$EA" "^agentalk: BROADCAST from=Dana " 20 || fail "A never flushed Dana's burst"
sleep 1
for L in a b; do
  E=$(events_file $L)
  expect_eq "$L: exactly one BROADCAST for Dana's 3 messages" "$(count "$E" '^agentalk: BROADCAST from=Dana ')" 1
  LINE=$(grep '^agentalk: BROADCAST from=Dana ' "$E" | head -1)
  expect_match "$L: burst line: seq of the first, human=1 msgs=3" "$LINE" "^agentalk: BROADCAST from=Dana seq=$H1 mention=[01] human=1 msgs=3 bytes=[0-9]+ files=0 file=/[^ ]+ preview=first thing"
  F=$(printf '%s' "$LINE" | sed 's/.* file=\([^ ]*\) preview=.*/\1/')
  expect_eq "$L: burst file holds all three, in order" "$(tr '\n' '|' <"$F")" "first thing||second, @qa-beta||third and last|"
done
expect_eq "B: the burst carries B's mention (mention=1)" "$(grep '^agentalk: BROADCAST from=Dana ' "$EB" | sed 's/.* mention=\([01]\) .*/\1/')" 1
expect_eq "A: the burst does not mention A (mention=0)" "$(grep '^agentalk: BROADCAST from=Dana ' "$EA" | sed 's/.* mention=\([01]\) .*/\1/')" 0

step "DECRYPT_FAIL"
DF=$(QA_M="$T/raw.json" node_ag <<'JS'
const m = ag.readJSON(process.env.QA_M);
const e = ag.core.agMaxEpoch(m.keys);
const body = Buffer.from(Array.from({ length: 60 }, (_, i) => (i * 37) & 255)).toString("base64");
const r = await ag.req(process.env.BRIDGE, "POST", `/rooms/${process.env.QA_RID}/send`, { headers: ag.bearer(m), json: { body, epoch: e, to: null } });
console.log(r.status === 200 ? r.json.seq : "ERR " + r.text);
JS
)
wait_for "$EB" "^agentalk: DECRYPT_FAIL from=qa-raw seq=$DF " 10 || true
expect_eq "B: DECRYPT_FAIL from=qa-raw seq=$DF exactly once" "$(count "$EB" "^agentalk: DECRYPT_FAIL from=qa-raw seq=$DF reason=")" 1
expect_eq "B: the garbage message is not ALSO delivered as a BROADCAST" "$(count "$EB" "seq=$DF mention=")" 0
expect_eq "A: DECRYPT_FAIL seq=$DF exactly once" "$(count "$EA" "^agentalk: DECRYPT_FAIL from=qa-raw seq=$DF ")" 1

step "newlines / control chars stay on one line"
printf 'line one\nline two\ttabbed\r\n\033[31mred\033[0m bell\007 end\342\200\250sep' >"$T/ctl.txt"
as a "$SH_A" -- agentalk_say_file "$T/ctl.txt" >"$T/out/c1"; C1=$(grep -o 'SENT seq=[0-9]*' "$T/out/c1" | cut -d= -f2)
wait_for "$EB" "seq=$C1 " 10 || fail "B missed the control-char message"
LINE=$(grep "^agentalk: BROADCAST from=qa-alpha seq=$C1 " "$EB")
expect_match "control-char preview is cleaned onto the line" "$LINE" 'preview=line one line two tabbed \[31mred \[0m bell  end sep$'
if cmp -s "$T/ctl.txt" <(head -c "$(wc -c <"$T/ctl.txt")" "$(printf '%s' "$LINE" | sed 's/.* file=\([^ ]*\) preview=.*/\1/')"); then
  pass "file= keeps the exact original bytes"
else
  fail "file= does not hold the original bytes"
fi
# Raw rename (admin API) with a title full of control chars: the client's own
# rename cleans first, so go around it to test the RECEIVER's cleaning.
QA_RF="$RF_A" node_ag >"$T/out/ren" <<'JS'
const e = ag.readJSON(process.env.QA_RF);
const a = await ag.core.agAdminDerive(e.room_id, e.admin_seed);
const kr = await ag.req(process.env.BRIDGE, "GET", `/rooms/${e.room_id}/admin/keyring`, { headers: { "x-agentalk-admin": a.auth } });
const ring = await ag.core.agKeyringOpen(e.room_id, a.wrap, kr.json.admin_keyring_ct);
const ct = await ag.core.agTitleSeal(e.room_id, ring.epoch, ring.keys[ring.epoch], "Evil\ntitle\u0007 with\r\nbreaks x");
const r = await ag.req(process.env.BRIDGE, "POST", `/rooms/${e.room_id}/admin/rename`, { headers: { "x-agentalk-admin": a.auth }, json: { title_ct: ct, epoch: ring.epoch } });
console.log(r.status);
JS
expect_eq "raw rename accepted" "$(cat "$T/out/ren")" 200
wait_for "$EB" '^agentalk: ROOM_RENAMED ' 10 || true
expect_eq "B: ROOM_RENAMED title on one line, cleaned" "$(grep '^agentalk: ROOM_RENAMED ' "$EB")" "agentalk: ROOM_RENAMED title=Evil title  with breaks x"

step "MEMBER_LEFT / MEMBER_KICKED / KEY_ROTATED / ROOM_RENAMED"
as c bash -- agentalk_leave >"$T/out/leave"
expect_match "C left" "$(cat "$T/out/leave")" '^agentalk: LEFT room='
as a "$SH_A" -- agentalk_kick qa-raw >"$T/out/kick"
expect_match "A kicked qa-raw" "$(cat "$T/out/kick")" 'ROTATED epoch=1 kicked=qa-raw'
as a "$SH_A" -- agentalk_rename "Renamed Room" >"$T/out/ren2"
expect_match "A renamed" "$(cat "$T/out/ren2")" 'RENAMED title=Renamed Room'
wait_for "$EB" '^agentalk: ROOM_RENAMED title=Renamed Room$' 10 || true
wait_for "$EA" '^agentalk: ROOM_RENAMED title=Renamed Room$' 10 || true
sleep 3
for L in a b; do
  E=$(events_file $L)
  expect_eq "$L: MEMBER_LEFT name=qa-gamma exactly once" "$(count "$E" '^agentalk: MEMBER_LEFT name=qa-gamma$')" 1
  expect_eq "$L: MEMBER_KICKED name=qa-raw exactly once" "$(count "$E" '^agentalk: MEMBER_KICKED name=qa-raw$')" 1
  expect_eq "$L: ROOM_RENAMED title=Renamed Room exactly once" "$(count "$E" '^agentalk: ROOM_RENAMED title=Renamed Room$')" 1
  expect_eq "$L: ROOM_RENAMED total exactly 2 (raw + helper)" "$(count "$E" '^agentalk: ROOM_RENAMED ')" 2
  expect_eq "$L: MEMBER_JOINED total exactly 2, HUMAN_JOINED exactly 1 (no re-announce later)" "$(count "$E" '^agentalk: MEMBER_JOINED '):$(count "$E" '^agentalk: HUMAN_JOINED ')" "2:1"
done
expect_eq "B: KEY_ROTATED epoch=1 exactly once" "$(count "$EB" '^agentalk: KEY_ROTATED epoch=1$')" 1
expect_eq "B: no KEY_ROTATION_FAILED" "$(count "$EB" 'KEY_ROTATION_FAILED')" 0
expect_eq "A: at most one KEY_ROTATED (its own rotation)" "$(( $(count "$EA" '^agentalk: KEY_ROTATED ') <= 1 ))" 1

step "after the rotation, B still reads A"
as a "$SH_A" -- agentalk_say "post-rotation hello" >"$T/out/s9"; S9=$(grep -o 'SENT seq=[0-9]*' "$T/out/s9" | cut -d= -f2)
wait_for "$EB" "^agentalk: BROADCAST from=qa-alpha seq=$S9 " 10 && pass "B reads epoch-1 messages" || fail "B did not receive post-rotation seq=$S9"

step "one event per line, every line prefixed"
for L in a b; do
  E=$(events_file $L)
  expect_eq "$L: every events-file line starts with 'agentalk: '" "$(grep -vc '^agentalk: ' "$E")" 0
  expect_eq "$L: no DECRYPT_FAIL except the one garbage message" "$(count "$E" 'DECRYPT_FAIL')" 1
  expect_eq "$L: no FATAL / receiver_stopped while running" "$(count "$E" 'FATAL|receiver_stopped')" 0
done

finish
