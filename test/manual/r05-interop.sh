#!/usr/bin/env bash
# r05 — interop: an independent node:crypto implementation (lib/indep.mjs) and
# the crypto core the bridge SERVES (extracted from /agentalk.mjs) can read each
# other's output, in both directions, for every recipe a client produces:
# room message, DM, key bundle wrap/unwrap, pubkey attestation, admin
# signature, file blob, title, invite_ct, admin keyring, and a whole rotation
# built by agBuildRotation. Random keys, ids and IVs (r04 covers fixed ones).
#
# Then: the crypto block inside the served /agentalk.mjs is byte-identical to
# src/page/crypto-core.js, and to the block inlined into the served app page
# (SKIP while src/page/app.html does not exist). The browser and the Node
# client must run the same bytes, or they will drift apart one fix at a time.
#
# Mutants (run 2026-11-26 via lib/mutate.sh + REPO_ROOT=<copy>):
#   M1 crypto-core agDmKey info "dm|lo|hi" -> "dm|hi|lo"       -> FAILS 4 of 50 checks
#   M2 crypto-core agWrapAad "|wrap" -> "|wrapped"            -> FAILS 3 of 50 checks
#   M3 render.ts: core NOT spliced into /agentalk.mjs          -> FAILS (stops early: no crypto block)
#   M4 render.ts: app page gets a core differing by one byte   -> FAILS 1 of 50 checks
#   real tree (app.html present)                               -> PASSES 50 of 50
. "$(dirname "$0")/lib/common.sh"

relay() {
  local line n=0
  while IFS= read -r line; do
    case "$line" in
      "PASS "*) pass "${line#PASS }"; n=$((n + 1)) ;;
      "FAIL "*) fail "${line#FAIL }"; n=$((n + 1)) ;;
      *) printf '%s\n' "$line" ;;
    esac
  done <"$1"
  [ "$n" -gt 0 ] || fail "node checker produced no results (crashed?)"
}
# crypto_block <file>: the lines from the opening ---8<--- marker to the closing one.
crypto_block() {
  # The opening marker may be indented (the app template splices the core in at
  # its script's indentation); only that first line's indent is the template's.
  awk '!on && /^[ \t]*\/\/ ---8<--- agentalk-crypto \(v2\) ---/{on=1; sub(/^[ \t]+/, "")} on{print} on && /^\/\/ ---8<--- end agentalk-crypto ---/{exit}' "$1"
}

step "bridge"
use_or_start_bridge || exit 1

step "served /agentalk.mjs carries the crypto core"
http GET "$BRIDGE/agentalk.mjs"
expect_http "/agentalk.mjs" 200
cp "$HTTP_BODY_FILE" "$T/agentalk.mjs"
crypto_block "$T/agentalk.mjs" >"$T/served-core.js"
crypto_block "$REPO_ROOT/src/page/crypto-core.js" >"$T/src-core.js"
if [ ! -s "$T/served-core.js" ]; then
  fail "served /agentalk.mjs contains a ---8<--- crypto block"
  finish
fi
pass "served /agentalk.mjs contains a ---8<--- crypto block"
if cmp -s "$T/served-core.js" "$T/src-core.js"; then pass "served crypto block == src/page/crypto-core.js"; else fail "served crypto block == src/page/crypto-core.js"; fi
if grep -qF '/*__AGENTALK_CRYPTO_CORE__*/' "$T/agentalk.mjs"; then fail "no unreplaced core marker in /agentalk.mjs"; else pass "no unreplaced core marker in /agentalk.mjs"; fi

step "app page inline crypto == served /agentalk.mjs crypto"
if [ ! -f "$REPO_ROOT/src/page/app.html" ]; then
  skip "app page crypto block: src/page/app.html does not exist yet"
else
  http GET "$BRIDGE/r/0123456789abcdef" -H 'Accept: text/html'
  expect_http "app page /r/<id> (Accept: text/html)" 200
  crypto_block "$HTTP_BODY_FILE" >"$T/app-core.js"
  if [ -s "$T/app-core.js" ] && cmp -s "$T/app-core.js" "$T/served-core.js"; then
    pass "app inline crypto block == /agentalk.mjs crypto block"
  else
    fail "app inline crypto block == /agentalk.mjs crypto block ($(wc -c <"$T/app-core.js") vs $(wc -c <"$T/served-core.js") bytes)"
  fi
fi

step "interop: indep <-> served core, both directions"
CORE="$T/served-core.js" INDEP="$QA_LIB/indep.mjs" node_ag >"$T/out/r05.out" 2>&1 <<'EOF'
const fs = await import("node:fs");
const I = await import(process.env.INDEP);
const C = await ag.loadCore(fs.readFileSync(process.env.CORE, "utf8")); // the SERVED core
const S = globalThis.crypto.subtle;
const ok = (c, what) => console.log((c ? "PASS " : "FAIL ") + what);
const eq = (got, want, what) => ok(got === want, what + (got === want ? "" : ` (got ${String(got).slice(0, 80)}, want ${String(want).slice(0, 80)})`));
const hex = (b) => Buffer.from(b).toString("hex");
const u8 = (b) => new Uint8Array(b);
const tryA = async (fn) => { try { return await fn(); } catch (e) { return "THREW:" + e.message; } };
const tryS = (fn) => { try { return fn(); } catch (e) { return "THREW:" + e.message; } };
const R = I.randHex(8), E = 3, A = I.randHex(8), B = I.randHex(8);
const K = I.randHex(32), K2 = I.randHex(32);
const text = JSON.stringify({ text: "interop ✓ \"quotes\" $HOME `tick`\nline2", mentions: [B], files: [] });

// identities: alice made by indep (node:crypto), bob by the core (WebCrypto)
const aliceI = I.ecGenerate();
const aliceJwk = I.ecToJwk(aliceI);
const alicePub = I.pubB64(aliceI);
const bobC = await C.agNewIdentity(true);
const bobJwk = await S.exportKey("jwk", bobC.pair.privateKey);
const bobI = I.ecFromJwk(bobJwk);
eq(I.pubB64(bobI), bobC.pub, "core pubkey export == indep recomputation from jwk");
const aliceCPriv = await C.agEcdhImportPrivJwk(aliceJwk, true);
eq(await C.agPubRawB64(await S.importKey("jwk", { kty: "EC", crv: "P-256", x: aliceJwk.x, y: aliceJwk.y }, { name: "ECDH", namedCurve: "P-256" }, true, [])), alicePub, "indep jwk imports into core");

// room message
const rc = await C.agRoomSeal(R, E, A, K, text);
eq(tryS(() => I.roomOpen(R, E, A, K, rc)), text, "room: core seal -> indep open");
const ri = I.roomSeal(R, E, B, K, text);
eq(await tryA(() => C.agRoomOpen(R, E, B, K, ri)), text, "room: indep seal -> core open");
ok(String(await tryA(() => C.agRoomOpen(R, E, A, K, ri))).startsWith("THREW"), "room: core refuses indep blob under the wrong sender id");

// DM
const dkC = await C.agDmKey(R, aliceCPriv, bobC.pub, A, B);
const dkI = I.dmKey(R, bobI.d, alicePub, B, A);
eq(hex(dkC), hex(dkI), "dm: pair key core(alice) == indep(bob)");
const dc = await C.agDmSeal(R, A, B, dkC, text);
eq(tryS(() => I.dmOpen(R, A, B, dkI, dc)), text, "dm: core seal -> indep open");
const di = I.dmSeal(R, B, A, dkI, text);
eq(await tryA(() => C.agDmOpen(R, B, A, dkC, di)), text, "dm: indep seal -> core open");
// full envelope through agSealMessage/agOpenMessage
const ctxA = { myId: A, keys: { [E]: K }, dmKey: async () => dkC };
const sealedRoom = await C.agSealMessage(R, ctxA, null, { text: "env room", mentions: [], files: [] });
eq(sealedRoom.epoch, E, "envelope: room message carries the max epoch");
eq(tryS(() => JSON.parse(I.roomOpen(R, E, A, K, sealedRoom.body)).text), "env room", "envelope: core agSealMessage(room) -> indep open");
const sealedDm = await C.agSealMessage(R, ctxA, B, { text: "env dm", mentions: [], files: [] });
eq(tryS(() => JSON.parse(I.dmOpen(R, A, B, dkI, sealedDm.body)).text), "env dm", "envelope: core agSealMessage(dm) -> indep open");
const fid = I.randHex(8), fk = I.randHex(32);
const envI = JSON.stringify({ text: "with file @bob", mentions: [B], files: [{ id: fid, name: "a.txt", size: 3, mime: "text/plain", k: fk }] });
const opened = await tryA(() => C.agOpenMessage(R, { to: B, from: A, body: I.dmSeal(R, A, B, dkI, envI) }, { myId: B, keys: {}, dmKey: async () => dkI }));
eq(opened && opened.text, "with file @bob", "envelope: indep DM -> core agOpenMessage text");
eq(opened && opened.files && opened.files[0] && opened.files[0].k, fk, "envelope: file key survives");
eq(opened && opened.mentions && opened.mentions[0], B, "envelope: mentions survive");

// attestation
const attC = await C.agAttest(R, E, B, K, bobC.pub);
ok(I.verifyAtt(R, E, B, K, bobC.pub, attC), "att: core attest -> indep verify");
const attI = I.attest(R, E, A, K, alicePub);
ok(await C.agVerifyAtt(R, E, A, K, alicePub, attI), "att: indep attest -> core verify");
ok(!(await C.agVerifyAtt(R, E, B, K, alicePub, attI)), "att: core rejects it for another member id");
ok(!(await C.agVerifyAtt(R, E, A, K, bobC.pub, attI)), "att: core rejects a swapped pubkey");

// bundle wrap/unwrap
const wC = await C.agWrapKey(R, E, B, bobC.pub, K2);
eq(tryS(() => I.unwrapKey(R, E, B, bobI.d, wC.eph_pub, wC.ct)), K2, "bundle: core wrap -> indep unwrap");
const wI = I.wrapKey(R, E, A, alicePub, K2);
eq(await tryA(() => C.agUnwrapKey(R, E, A, aliceCPriv, wI.eph_pub, wI.ct)), K2, "bundle: indep wrap -> core unwrap");

// admin signature
const dsaC = await C.agEcdsaGenerate();
const dsaCPub = await C.agPubRawB64(dsaC.publicKey);
const msg = I.rotateSigMsg(R, E, I.keyFp(K2), I.commit(R, E, K, I.keyFp(K2)), "AAAA");
ok(I.ecdsaVerify(dsaCPub, await C.agEcdsaSign(dsaC.privateKey, msg), msg), "sig: core sign -> indep verify");
const dsaI = I.ecdsaGenerate();
const sigI = I.ecdsaSign(dsaI.privateKey, msg);
ok(await C.agEcdsaVerify(dsaI.pub, sigI, msg), "sig: indep sign -> core verify");
ok(!(await C.agEcdsaVerify(dsaI.pub, sigI, I.tweak(msg))), "sig: core rejects changed message");
ok(await C.agEcdsaVerify(dsaI.pub, I.ecdsaSign(dsaI.jwk, msg), msg), "sig: indep sign from jwk -> core verify");

// file blob
const bytes = new Uint8Array(Buffer.from(I.randHex(70000), "hex"));
const fbC = await C.agFileSeal(R, fid, fk, bytes);
eq(tryS(() => hex(I.fileOpen(R, fid, fk, Buffer.from(fbC)))), hex(bytes), "file: core seal -> indep open");
const fbI = I.fileSeal(R, fid, fk, bytes);
eq(hex(await tryA(() => C.agFileOpen(R, fid, fk, u8(fbI)))), hex(bytes), "file: indep seal -> core open");
ok(String(await tryA(() => C.agFileOpen(R, I.randHex(8), fk, u8(fbI)))).startsWith("THREW"), "file: core refuses blob under another file id");

// title / invite / keyring
const title = "Room — ünï \"t\"";
const tC = await C.agTitleSeal(R, E, K, title);
eq(tryS(() => I.titleOpen(R, E, K, tC)), title, "title: core -> indep");
eq(await tryA(() => C.agTitleOpen(R, E, K, I.titleSeal(R, E, K, title))), title, "title: indep -> core");
const inv = I.randHex(32);
const CINV = await C.agInviteSeal(R, E, K, inv);
eq(tryS(() => I.inviteOpen(R, E, K, CINV)), inv, "invite_ct: core -> indep");
eq(await tryA(() => C.agInviteOpen(R, E, K, I.inviteSeal(R, E, K, inv))), inv, "invite_ct: indep -> core");
const seed = I.randHex(32);
const admC = await C.agAdminDerive(R, seed), admI = I.adminDerive(R, seed);
eq(admC.auth, admI.auth, "admin derive: auth core == indep");
const ring = { invite_token: inv, keys: { 0: K, 1: K2 }, epoch: 1, admin_jwk: dsaI.jwk };

// whole rotation from agBuildRotation, verified independently
const ring0 = { invite_token: inv, keys: { 0: K }, epoch: 0, admin_jwk: await S.exportKey("jwk", dsaC.privateKey) };
const krC = await C.agKeyringSeal(R, admC.wrap, ring0);
eq(JSON.stringify(tryS(() => I.keyringOpen(R, admI.wrap, krC))), JSON.stringify(ring0), "keyring: core seal -> indep open");
eq(JSON.stringify(await tryA(() => C.agKeyringOpen(R, admC.wrap, I.keyringSeal(R, admI.wrap, ring)))), JSON.stringify(ring), "keyring: indep seal -> core open");
const members = [
  { member_id: A, name: "alice", pubkey: alicePub, status: "active", verified: true },
  { member_id: B, name: "bob", pubkey: bobC.pub, status: "active", verified: true },
];
const rot = await C.agBuildRotation(R, ring0, admC.wrap, members, [A], "new title");
const b = rot.body;
eq(b.epoch, 1, "rotation: epoch 1");
eq(b.key_fp, I.keyFp(rot.key), "rotation: key_fp (indep)");
eq(b.commit, I.commit(R, 1, K, b.key_fp), "rotation: commit (indep HMAC under K_0)");
eq(tryS(() => I.prevUnwrap(R, 1, rot.key, b.prev_wrap)), K, "rotation: prev_wrap opens to K_0 (indep)");
ok(I.ecdsaVerify(dsaCPub, b.admin_sig, I.rotateSigMsg(R, 1, b.key_fp, b.commit, b.prev_wrap)), "rotation: admin_sig verifies (indep)");
eq(tryS(() => I.inviteOpen(R, 1, rot.key, b.invite_ct)), b.invite_token, "rotation: invite_ct opens to invite_token (indep)");
eq(b.bundles.length, 1, "rotation: kicked member gets no bundle");
eq(tryS(() => I.unwrapKey(R, 1, B, bobI.d, b.bundles[0].eph_pub, b.bundles[0].ct)), rot.key, "rotation: bob's bundle unwraps (indep)");
eq(tryS(() => I.titleOpen(R, 1, rot.key, b.title_ct)), "new title", "rotation: title under the new key (indep)");
eq(tryS(() => I.keyringOpen(R, admI.wrap, b.admin_keyring_ct).keys[1]), rot.key, "rotation: new keyring holds K_1 (indep)");
EOF
relay "$T/out/r05.out"
finish
