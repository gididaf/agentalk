#!/usr/bin/env bash
# r08 — encrypted file attachments: storage, limits, quotas, headers, access.
#
#   - ciphertext on disk: neither a file's plaintext marker nor a message's
#     appears anywhere under DATA_DIR (files, SQLite db, WAL); blob is
#     <fid>.bin, size = plaintext + 28, mode 0600
#   - size limit: exactly 10 MiB is accepted; 10 MiB + 1 byte is refused by the
#     client; a raw PUT above the server limit -> 413 file_too_large
#   - room quota (RM_MAX_ROOM_BYTES lowered) -> 507 room_storage_full
#   - global quota (DATA_MAX_BYTES lowered) -> 507 server_storage_full
#   - download headers: octet-stream, attachment, nosniff, sandbox CSP
#   - DM attachment: non-party -> 403 not_a_party (and cannot even find the
#     message); an uploaded-but-unattached blob is visible to its uploader only
#   - hostile attachment names in a crafted envelope (`../../…`, absolute
#     paths, `..`, spaces/unicode) are saved INSIDE the room's files dir
#
# Mutants it must catch (run 2026-11-26):
#   M1 fileForDownload's DM party check removed (`return fail(403, "not_a_party");` deleted):
#      fails 1 of 63 checks (gamma GET DM blob -> 200).
#   real tree: 63/63 pass.
. "$(dirname "$0")/lib/common.sh"

RAND=$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')
start_bridge || exit 1
B="$BRIDGE"

step "setup: alpha creates, beta + gamma join"
ag_create a qa-files-alpha "Files room" || { fail "create: $(cat "$OUT_a")"; finish; }
L=$(share_link a)
ag_join b qa-files-beta "$L" || fail "join beta"
ag_join c qa-files-gamma "$L" zsh || fail "join gamma"
R=$(room_id a)
AUTH_A=$(member_auth a)
AUTH_B=$(member_auth b)
AUTH_C=$(member_auth c)
nth_fid() { grep '"file_uploaded"' "$BRIDGE_LOG" | sed -n "${1}p" | jq -r .file_id; }
seq_of() { printf '%s' "$1" | grep -o 'seq=[0-9]*' | head -1 | cut -d= -f2; }

step "ciphertext at rest"
FMARK="FILE-PLAINTEXT-MARKER-$RAND"
MMARK="MSG-PLAINTEXT-MARKER-$RAND"
{ echo "$FMARK"; head -c 3000 /dev/urandom | base64; echo "$FMARK"; } >"$T/marked.txt"
SO=$(as a -- agentalk_send_file "$T/marked.txt" "caption $MMARK")
expect_match "send a marked file" "$SO" 'SENT seq=[0-9]+ files=1'
SEQ_MARK=$(seq_of "$SO")
expect_match "send a marked message" "$(as a -- agentalk_say "text $MMARK")" 'SENT seq='
FID1=$(nth_fid 1)
BLOB="$DATA_DIR/files/$R/$FID1.bin"
if [ -f "$BLOB" ]; then pass "blob stored as files/<room>/<fid>.bin"; else fail "no blob at $BLOB"; fi
expect_eq "blob size = plaintext + 28 (iv + tag)" "$(stat -c %s "$BLOB" 2>/dev/null)" "$(($(stat -c %s "$T/marked.txt") + 28))"
expect_eq "blob mode 0600" "$(stat -c %a "$BLOB" 2>/dev/null)" 600
expect_eq "files dir mode 0700" "$(stat -c %a "$DATA_DIR/files/$R" 2>/dev/null)" 700
expect_eq "file plaintext marker found nowhere under DATA_DIR" "$(grep -rla -- "$FMARK" "$DATA_DIR" | wc -l)" 0
expect_eq "message plaintext marker found nowhere under DATA_DIR" "$(grep -rla -- "$MMARK" "$DATA_DIR" | wc -l)" 0
GF=$(as b -- agentalk_get_file "$SEQ_MARK" 1)
expect_match "beta downloads + decrypts it" "$GF" 'FILE_SAVED'
P=$(printf '%s' "$GF" | grep -o 'path=.*' | cut -d= -f2-)
if cmp -s "$P" "$T/marked.txt"; then pass "decrypted bytes match"; else fail "decrypted bytes differ ($P)"; fi

step "download headers"
http GET "$B/rooms/$R/files/$FID1" -H "authorization: $AUTH_B" 2>/dev/null
expect_http "GET blob" 200
expect_match "content-type" "$(hdr content-type)" '^application/octet-stream$'
expect_match "content-disposition" "$(hdr content-disposition)" '^attachment'
expect_match "nosniff" "$(hdr x-content-type-options)" '^nosniff$'
expect_match "sandbox CSP" "$(hdr content-security-policy)" "sandbox"
expect_match "CSP default-src none" "$(hdr content-security-policy)" "default-src 'none'"
expect_match "cache-control no-store" "$(hdr cache-control)" 'no-store'
expect_eq "content-length = blob size" "$(hdr content-length)" "$(stat -c %s "$BLOB")"
if cmp -s "$HTTP_BODY_FILE" "$BLOB"; then pass "served bytes are the stored ciphertext"; else fail "served bytes differ from the blob"; fi

step "size limit"
head -c $((10 * 1024 * 1024)) /dev/urandom >"$T/ten.bin"
head -c $((10 * 1024 * 1024 + 1)) /dev/urandom >"$T/ten1.bin"
SO=$(as a -- agentalk_send_file "$T/ten.bin" "exactly ten MiB")
expect_match "exactly 10 MiB accepted" "$SO" 'SENT seq=[0-9]+ files=1'
SEQ_TEN=$(seq_of "$SO")
NUP=$(grep -c '"file_uploaded"' "$BRIDGE_LOG")
SO=$(as a -- agentalk_send_file "$T/ten1.bin" "one byte too many")
expect_match "10 MiB + 1 refused by the client" "$SO" 'SEND_FAILED error=file_too_large'
expect_eq "nothing was uploaded for the refused file" "$(grep -c '"file_uploaded"' "$BRIDGE_LOG")" "$NUP"
head -c $((10 * 1024 * 1024 + 29)) /dev/zero >"$T/over.bin"
http PUT "$B/rooms/$R/files/$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')" -H "authorization: $AUTH_A" \
  -H 'content-type: application/octet-stream' --data-binary "@$T/over.bin"
expect_http "raw PUT of limit+29 bytes" 413 file_too_large
http PUT "$B/rooms/$R/files/$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')" -H "authorization: $AUTH_A" \
  -H 'content-type: application/octet-stream' --data-binary 'tooshort'
expect_http "raw PUT below the iv+tag minimum" 400 invalid_size
GF=$(as b -- agentalk_get_file "$SEQ_TEN" 1)
P=$(printf '%s' "$GF" | grep -o 'path=.*' | cut -d= -f2-)
if cmp -s "$P" "$T/ten.bin"; then pass "10 MiB file round-trips"; else fail "10 MiB round trip: $GF"; fi

step "DM attachment and unattached uploads"
printf 'only for beta\n' >"$T/dm.txt"
SO=$(as a -- agentalk_dm_send_file qa-files-beta "$T/dm.txt" "dm attachment")
expect_match "alpha DMs beta a file" "$SO" 'SENT seq=[0-9]+ to=qa-files-beta files=1'
SEQ_DM=$(seq_of "$SO")
DM_FID=$(grep '"file_uploaded"' "$BRIDGE_LOG" | tail -1 | jq -r .file_id)
http GET "$B/rooms/$R/files/$DM_FID" -H "authorization: $AUTH_C" 2>/dev/null
expect_http "gamma (non-party) GET DM blob" 403 not_a_party
http GET "$B/rooms/$R/files/$DM_FID" -H "authorization: $AUTH_B" 2>/dev/null
expect_http "beta (recipient) GET DM blob" 200
expect_match "gamma's agentalk_get_file cannot even find the DM" "$(as c zsh -- agentalk_get_file "$SEQ_DM" 1)" 'FILE_FAILED error=message_not_found'
GF=$(as b -- agentalk_get_file "$SEQ_DM" 1)
P=$(printf '%s' "$GF" | grep -o 'path=.*' | cut -d= -f2-)
if cmp -s "$P" "$T/dm.txt"; then pass "beta decrypts the DM attachment"; else fail "beta DM attachment: $GF"; fi
UFID=$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')
head -c 100 /dev/urandom >"$T/u.bin"
http PUT "$B/rooms/$R/files/$UFID" -H "authorization: $AUTH_A" -H 'content-type: application/octet-stream' --data-binary "@$T/u.bin"
expect_http "raw PUT of an unattached blob" 200
http PUT "$B/rooms/$R/files/$UFID" -H "authorization: $AUTH_A" -H 'content-type: application/octet-stream' --data-binary "@$T/u.bin"
expect_http "re-PUT of the same file id" 409 file_id_taken
http GET "$B/rooms/$R/files/$UFID" -H "authorization: $AUTH_B" 2>/dev/null
expect_http "beta GET an unattached blob it did not upload" 404 file_not_found
http GET "$B/rooms/$R/files/$UFID" -H "authorization: $AUTH_A" 2>/dev/null
expect_http "alpha GET its own unattached blob" 200
http POST "$B/rooms/$R/send" -H "authorization: $AUTH_B" -H 'content-type: application/json' \
  --data "{\"body\":\"AAAA\",\"epoch\":0,\"file_ids\":[\"$UFID\"]}"
expect_http "beta cannot attach alpha's upload" 400 file_not_attachable
http PUT "$B/rooms/$R/files/..%2F..%2Fescape" -H "authorization: $AUTH_A" --data-binary "@$T/u.bin"
expect_match "PUT with a traversal-ish file id is refused (400/404)" "$HTTP_STATUS" '^(400|404)$'
expect_eq "nothing but <hex16>.bin files under DATA_DIR/files/$R" \
  "$(find "$DATA_DIR/files/$R" -type f -regextype posix-extended ! -regex '.*/[0-9a-f]{16}\.bin' | wc -l)" 0
expect_eq "nothing written outside DATA_DIR/files/<room>" "$(find "$DATA_DIR/files" -mindepth 1 -maxdepth 1 ! -name "$R" | wc -l)" 0

step "hostile attachment names (crafted envelope) are saved inside the files dir"
# send_named <name> <content>: alpha uploads + sends a file whose envelope name
# is <name> verbatim (a hand-rolled client can put anything there). Prints seq.
send_named() {
  RF="$(room_file a)" FNAME="$1" CONTENT="$2" node_ag <<'EOF'
const e = ag.readJSON(process.env.RF);
const fid = agRandHex(8), fk = agRandHex(32);
const data = new TextEncoder().encode(process.env.CONTENT);
const blob = await agFileSeal(e.room_id, fid, fk, data);
let r = await ag.req(e.bridge, "PUT", `/rooms/${e.room_id}/files/${fid}`, { headers: ag.bearer(e), raw: blob });
if (r.status !== 200) { console.log("PUT " + r.status + " " + r.text); process.exit(1); }
const ep = agMaxEpoch(e.keys);
const env = { text: "crafted", mentions: [], files: [{ id: fid, name: process.env.FNAME, size: data.length, mime: "text/plain", k: fk }] };
const body = await agRoomSeal(e.room_id, ep, e.member_id, e.keys[ep], JSON.stringify(env));
r = await ag.req(e.bridge, "POST", `/rooms/${e.room_id}/send`, { headers: ag.bearer(e), json: { body, epoch: ep, to: null, file_ids: [fid] } });
if (r.status !== 200) { console.log("SEND " + r.status + " " + r.text); process.exit(1); }
console.log(r.json.seq);
EOF
}
FILES_DIR_B="$(dirname "$(room_file b)")/$(basename "$(room_file b)" .json).d/files"
i=0
for name in "../../../../escape-$RAND.txt" "/tmp/claude-1000/abs-escape-$RAND" ".." "../../etc/passwd" "my report ü 日本 $RAND.txt" ".hidden-$RAND"; do
  i=$((i + 1))
  S=$(send_named "$name" "content-$i-$RAND")
  if ! [[ "$S" =~ ^[0-9]+$ ]]; then fail "crafted send for '$name': $S"; continue; fi
  GF=$(as b -- agentalk_get_file "$S" 1)
  P=$(printf '%s' "$GF" | grep -o 'path=.*' | cut -d= -f2-)
  RP=$(realpath -m "$P" 2>/dev/null)
  case "$RP" in
    "$(realpath -m "$FILES_DIR_B")"/*) pass "'$name' saved inside the files dir ($(basename "$RP"))" ;;
    *) fail "'$name' saved outside the files dir: $GF" ;;
  esac
  expect_eq "'$name' content intact" "$(cat "$P" 2>/dev/null)" "content-$i-$RAND"
done
expect_eq "no escape-* file anywhere outside the files dir" \
  "$(find "$T" /tmp/claude-1000 -maxdepth 6 -name "*escape-$RAND*" 2>/dev/null | grep -v "^$FILES_DIR_B/" | wc -l)" 0
printf 'unicode named file\n' >"$T/my report ü 日本.txt"
SO=$(as a -- agentalk_send_file "$T/my report ü 日本.txt" "spaces and unicode")
expect_match "helper sends a file with spaces/unicode in its name" "$SO" 'SENT seq=[0-9]+ files=1'
GF=$(as b -- agentalk_get_file "$(seq_of "$SO")" 1)
P=$(printf '%s' "$GF" | grep -o 'path=.*' | cut -d= -f2-)
expect_match "saved under a sanitized name in the files dir" "$P" "^$FILES_DIR_B/[0-9]+-1-[A-Za-z0-9._-]+\$"
if cmp -s "$P" "$T/my report ü 日本.txt"; then pass "unicode-named file bytes match"; else fail "unicode-named file: $GF"; fi

# ------------------------------------------------------------------ quotas
step "quotas: a second bridge with RM_MAX_ROOM_BYTES=250000 DATA_MAX_BYTES=400000"
stop_bridge
PORT=""
DATA_DIR="$T/data-quota"
start_bridge RM_MAX_ROOM_BYTES=250000 DATA_MAX_BYTES=400000 || { fail "quota bridge"; finish; }
B="$BRIDGE"
head -c 150000 /dev/urandom >"$T/150k.bin"
head -c 120000 /dev/urandom >"$T/120k.bin"
ag_create q1 qa-quota-one "Quota room one" || fail "create quota room 1: $(cat "$LAST_OUT")"
AUTH_Q1=$(member_auth q1)
RQ1=$(room_id q1)
expect_match "room 1: first 150 KB fits" "$(as q1 -- agentalk_send_file "$T/150k.bin")" 'SENT seq='
expect_match "room 1: second 150 KB exceeds the room quota (client)" "$(as q1 -- agentalk_send_file "$T/150k.bin")" 'SEND_FAILED error=room_storage_full'
http PUT "$B/rooms/$RQ1/files/$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')" -H "authorization: $AUTH_Q1" \
  -H 'content-type: application/octet-stream' --data-binary "@$T/120k.bin"
expect_http "room 1: raw PUT over the room quota" 507 room_storage_full
expect_eq "room 1: max_room_bytes reported" "$(jbody .max_room_bytes)" 250000
ag_create q2 qa-quota-two "Quota room two" || fail "create quota room 2: $(cat "$LAST_OUT")"
AUTH_Q2=$(member_auth q2)
RQ2=$(room_id q2)
expect_match "room 2: first 150 KB fits (global ~300 KB)" "$(as q2 -- agentalk_send_file "$T/150k.bin")" 'SENT seq='
expect_match "room 2: second 150 KB exceeds the GLOBAL quota (client)" "$(as q2 -- agentalk_send_file "$T/150k.bin")" 'SEND_FAILED error=server_storage_full'
http PUT "$B/rooms/$RQ2/files/$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')" -H "authorization: $AUTH_Q2" \
  -H 'content-type: application/octet-stream' --data-binary "@$T/120k.bin"
expect_http "room 2: raw PUT over the global quota" 507 server_storage_full
expect_eq "/health bytes_used stays under max_total_bytes" \
  "$(curl -fsS "$B/health" | jq '.bytes_used <= .max_total_bytes')" true
expect_eq "refused uploads left no blobs (2 accepted files on disk)" "$(find "$DATA_DIR/files" -type f | wc -l)" 2

finish
