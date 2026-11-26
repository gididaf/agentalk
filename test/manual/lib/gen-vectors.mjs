// Generates the crypto test vectors published in src/page/protocol.md.
// Run: node test/manual/lib/gen-vectors.mjs > /tmp/vectors.json
// Fixed keys and nonces so the output is reproducible; ECDSA signatures are
// randomized, so the signature vector is verify-only.
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const core = fs.readFileSync(path.join(here, "../../../src/page/crypto-core.js"), "utf8");
const mod = await import("data:text/javascript;base64," + Buffer.from(core + "\nexport { " + [...core.matchAll(/^(?:async )?function (ag\w+)/gm)].map((m) => m[1]).join(", ") + " };").toString("base64"));
const S = globalThis.crypto.subtle;

const ROOM = "0123456789abcdef";
const K0 = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";
const K1 = "f0e0d0c0b0a090807060504030201000ffeeddccbbaa99887766554433221100";
const IV = new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
const ivHex = mod.agHex(IV);
const A_ID = "a1a1a1a1a1a1a1a1";
const B_ID = "b2b2b2b2b2b2b2b2";

async function fixedPair(seedByte) {
  // Deterministic P-256 key: d = sha256(seed) (valid with overwhelming probability).
  const d = new Uint8Array(await S.digest("SHA-256", new Uint8Array([seedByte])));
  const { createECDH } = await import("node:crypto");
  const ec = createECDH("prime256v1");
  ec.setPrivateKey(Buffer.from(d));
  const pub = ec.getPublicKey();
  const jwk = {
    kty: "EC",
    crv: "P-256",
    d: Buffer.from(d).toString("base64url"),
    x: pub.subarray(1, 33).toString("base64url"),
    y: pub.subarray(33, 65).toString("base64url"),
  };
  const priv = await S.importKey("jwk", jwk, { name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
  const { d: _, ...pubJwk } = jwk;
  const pubKey = await S.importKey("jwk", pubJwk, { name: "ECDH", namedCurve: "P-256" }, true, []);
  return { jwk, privateKey: priv, publicKey: pubKey, pub_b64: Buffer.from(pub).toString("base64") };
}

const A = await fixedPair(1);
const Bk = await fixedPair(2);
const E = await fixedPair(3);

const text = JSON.stringify({ text: "hello room", mentions: [], files: [] });
const v = {};
v.key_fp = { key_hex: K0, key_fp: await mod.agKeyFp(K0) };
v.pub_fp = { pub_b64: A.pub_b64, pub_fp: await mod.agPubFp(A.pub_b64) };
v.room_message = {
  room_id: ROOM,
  epoch: 0,
  from: A_ID,
  key_hex: K0,
  iv_hex: ivHex,
  aad: mod.agRoomAad(ROOM, 0, A_ID),
  plaintext: text,
  body_b64: await mod.agRoomSeal(ROOM, 0, A_ID, K0, text, IV),
};
const x = await mod.agEcdhBits(A.privateKey, Bk.pub_b64);
const dmKey = await mod.agDmKey(ROOM, A.privateKey, Bk.pub_b64, A_ID, B_ID);
const dmText = JSON.stringify({ text: "just for you", mentions: [], files: [] });
v.dm = {
  room_id: ROOM,
  alice: { member_id: A_ID, jwk: A.jwk, pub_b64: A.pub_b64 },
  bob: { member_id: B_ID, jwk: Bk.jwk, pub_b64: Bk.pub_b64 },
  ecdh_x_hex: mod.agHex(x),
  hkdf: { salt: mod.agP(ROOM), info: "dm|" + A_ID + "|" + B_ID },
  dm_key_hex: mod.agHex(dmKey),
  from: A_ID,
  to: B_ID,
  iv_hex: ivHex,
  aad: mod.agDmAad(ROOM, A_ID, B_ID),
  plaintext: dmText,
  body_b64: await mod.agDmSeal(ROOM, A_ID, B_ID, dmKey, dmText, IV),
};
v.attestation = {
  room_id: ROOM,
  epoch: 0,
  member_id: B_ID,
  key_hex: K0,
  pub_b64: Bk.pub_b64,
  iv_hex: ivHex,
  aad: mod.agAttAad(ROOM, 0, B_ID),
  att_b64: await mod.agAttest(ROOM, 0, B_ID, K0, Bk.pub_b64, IV),
};
const wrap = await mod.agWrapKey(ROOM, 1, B_ID, Bk.pub_b64, K1, { privateKey: E.privateKey, publicKey: E.publicKey }, IV);
const kekX = await mod.agEcdhBits(E.privateKey, Bk.pub_b64);
v.bundle = {
  room_id: ROOM,
  epoch: 1,
  member_id: B_ID,
  member_jwk: Bk.jwk,
  eph_jwk: E.jwk,
  eph_pub_b64: wrap.eph_pub,
  kek_hex: mod.agHex(await mod.agHkdf(kekX, mod.agP(ROOM), "wrap|1|" + B_ID, 32)),
  hkdf: { salt: mod.agP(ROOM), info: "wrap|1|" + B_ID },
  iv_hex: ivHex,
  aad: mod.agWrapAad(ROOM, 1, B_ID),
  key_hex: K1,
  ct_b64: wrap.ct,
};
const fp1 = await mod.agKeyFp(K1);
v.rotation = {
  room_id: ROOM,
  epoch: 1,
  prev_key_hex: K0,
  new_key_hex: K1,
  new_key_fp: fp1,
  commit_message: mod.agP(ROOM) + "|rotate|1|" + fp1,
  commit_hex: await mod.agCommit(ROOM, 1, K0, fp1),
  prev_wrap_aad: mod.agP(ROOM) + "|1|prev",
  iv_hex: ivHex,
  prev_wrap_b64: await mod.agPrevWrap(ROOM, 1, K1, K0, IV),
};
const dsa = await mod.agEcdsaGenerate();
const dsaPub = await mod.agPubRawB64(dsa.publicKey);
const sigMsg = mod.agRotateSigMsg(ROOM, 1, fp1, v.rotation.commit_hex, v.rotation.prev_wrap_b64);
v.admin_signature = {
  note: "ECDSA P-256 / SHA-256, signature is IEEE P1363 (r||s, 64 bytes). Randomized: verify only.",
  admin_pub_b64: dsaPub,
  message: sigMsg,
  sig_b64: await mod.agEcdsaSign(dsa.privateKey, sigMsg),
};
const seed = "5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed";
const adm = await mod.agAdminDerive(ROOM, seed);
v.admin_derive = { room_id: ROOM, admin_seed_hex: seed, admin_auth_hex: adm.auth, admin_wrap_hex: mod.agHex(adm.wrap) };
const fileBytes = new TextEncoder().encode("file contents\n");
const fk = "1111111111111111111111111111111111111111111111111111111111111111";
v.file = {
  room_id: ROOM,
  file_id: "f00df00df00df00d",
  file_key_hex: fk,
  iv_hex: ivHex,
  aad: mod.agP(ROOM) + "|file|f00df00df00df00d",
  plaintext_utf8: "file contents\n",
  blob_b64: mod.agB64(await mod.agFileSeal(ROOM, "f00df00df00df00d", fk, fileBytes, IV)),
};
process.stdout.write(JSON.stringify(v, null, 2) + "\n");
