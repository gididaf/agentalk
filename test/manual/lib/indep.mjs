// An INDEPENDENT implementation of the agentalk v2 crypto recipes, written
// from the table in src/page/protocol.md using node:crypto primitives only.
//
// It must never import, eval or copy src/page/crypto-core.js: the whole point
// is a second implementation that can disagree with the first. Code that is
// checked only against itself agrees even when it is wrong.
import {
  createCipheriv,
  createDecipheriv,
  createECDH,
  createHash,
  createHmac,
  createPublicKey,
  createPrivateKey,
  generateKeyPairSync,
  hkdfSync,
  randomBytes,
  sign as nodeSign,
  verify as nodeVerify,
} from "node:crypto";

const utf8 = (s) => Buffer.from(s, "utf8");
const hexb = (h) => Buffer.from(h, "hex");
const b64 = (b) => Buffer.from(b).toString("base64");
const unb64 = (s) => Buffer.from(s, "base64");

export const P = (roomId) => `agentalk/2|${roomId}`;

// ---- AAD strings, spelled out from the spec table ----
export const aad = {
  room: (r, e, from) => `agentalk/2|${r}|${e}|${from}|room`,
  dm: (r, from, to) => `agentalk/2|${r}|dm|${from}|${to}`,
  att: (r, e, m) => `agentalk/2|${r}|${e}|${m}|pubkey`,
  wrap: (r, e, m) => `agentalk/2|${r}|${e}|${m}|wrap`,
  prev: (r, e) => `agentalk/2|${r}|${e}|prev`,
  invite: (r, e) => `agentalk/2|${r}|${e}|invite`,
  title: (r, e) => `agentalk/2|${r}|${e}|title`,
  keyring: (r) => `agentalk/2|${r}|admin-keyring`,
  file: (r, f) => `agentalk/2|${r}|file|${f}`,
};

// ---- AES-256-GCM, wire = iv(12) || ct || tag(16) ----
export function seal(key, plain, aadStr, iv) {
  const nonce = iv ? Buffer.from(iv) : randomBytes(12);
  const c = createCipheriv("aes-256-gcm", Buffer.from(key), nonce, { authTagLength: 16 });
  c.setAAD(utf8(aadStr));
  const ct = Buffer.concat([c.update(Buffer.from(plain)), c.final()]);
  return Buffer.concat([nonce, ct, c.getAuthTag()]);
}
export function open(key, blob, aadStr) {
  const b = Buffer.from(blob);
  if (b.length < 28) throw new Error("blob_too_short");
  const d = createDecipheriv("aes-256-gcm", Buffer.from(key), b.subarray(0, 12), { authTagLength: 16 });
  d.setAAD(utf8(aadStr));
  d.setAuthTag(b.subarray(b.length - 16));
  return Buffer.concat([d.update(b.subarray(12, b.length - 16)), d.final()]);
}

// ---- fingerprints ----
export const keyFp = (keyHex) => createHash("sha256").update(utf8(keyHex)).digest("hex").slice(0, 16);
export const pubFp = (pubB64) => createHash("sha256").update(unb64(pubB64)).digest("hex").slice(0, 16);

// ---- P-256 ----
// A key is {d: Buffer(32), pub: Buffer(65)}; JWK interop helpers for the core.
export function ecGenerate() {
  const e = createECDH("prime256v1");
  e.generateKeys();
  return { d: e.getPrivateKey(), pub: e.getPublicKey(null, "uncompressed") };
}
export function ecFromJwk(jwk) {
  const e = createECDH("prime256v1");
  e.setPrivateKey(Buffer.from(jwk.d, "base64url"));
  return { d: e.getPrivateKey(), pub: e.getPublicKey(null, "uncompressed") };
}
export function ecToJwk(k) {
  return {
    kty: "EC",
    crv: "P-256",
    d: Buffer.from(k.d).toString("base64url"),
    x: k.pub.subarray(1, 33).toString("base64url"),
    y: k.pub.subarray(33, 65).toString("base64url"),
  };
}
export const pubB64 = (k) => b64(k.pub);
export function jwkPubB64(jwk) {
  return b64(Buffer.concat([Buffer.from([4]), Buffer.from(jwk.x, "base64url"), Buffer.from(jwk.y, "base64url")]));
}
export function ecdh(myD, peerPubB64) {
  const e = createECDH("prime256v1");
  e.setPrivateKey(Buffer.from(myD));
  return e.computeSecret(unb64(peerPubB64));
}
export const hkdf = (ikm, salt, info, len = 32) => Buffer.from(hkdfSync("sha256", Buffer.from(ikm), utf8(salt), utf8(info), len));

// ---- recipes ----
export const roomSeal = (r, e, from, keyHex, text, iv) => b64(seal(hexb(keyHex), utf8(text), aad.room(r, e, from), iv));
export const roomOpen = (r, e, from, keyHex, body) => open(hexb(keyHex), unb64(body), aad.room(r, e, from)).toString("utf8");

export function dmKey(r, myD, peerPub, myId, peerId) {
  const [lo, hi] = myId < peerId ? [myId, peerId] : [peerId, myId];
  return hkdf(ecdh(myD, peerPub), P(r), `dm|${lo}|${hi}`);
}
export const dmSeal = (r, from, to, key, text, iv) => b64(seal(key, utf8(text), aad.dm(r, from, to), iv));
export const dmOpen = (r, from, to, key, body) => open(key, unb64(body), aad.dm(r, from, to)).toString("utf8");

export const attest = (r, e, m, keyHex, pub, iv) => b64(seal(hexb(keyHex), utf8(pub), aad.att(r, e, m), iv));
export function verifyAtt(r, e, m, keyHex, pub, att) {
  try {
    return open(hexb(keyHex), unb64(att), aad.att(r, e, m)).toString("utf8") === pub;
  } catch {
    return false;
  }
}

export function wrapKey(r, e, m, memberPub, keyHex, eph, iv) {
  const ep = eph || ecGenerate();
  const kek = hkdf(ecdh(ep.d, memberPub), P(r), `wrap|${e}|${m}`);
  return { eph_pub: b64(ep.pub), ct: b64(seal(kek, hexb(keyHex), aad.wrap(r, e, m), iv)) };
}
export function unwrapKey(r, e, m, myD, ephPub, ct) {
  const kek = hkdf(ecdh(myD, ephPub), P(r), `wrap|${e}|${m}`);
  return open(kek, unb64(ct), aad.wrap(r, e, m)).toString("hex");
}

export const commitMsg = (r, e, fp) => `${P(r)}|rotate|${e}|${fp}`;
export const commit = (r, e, prevHex, fp) => createHmac("sha256", hexb(prevHex)).update(utf8(commitMsg(r, e, fp))).digest("hex");
export const prevWrap = (r, e, newHex, prevHex, iv) => b64(seal(hexb(newHex), hexb(prevHex), aad.prev(r, e), iv));
export const prevUnwrap = (r, e, newHex, w) => open(hexb(newHex), unb64(w), aad.prev(r, e)).toString("hex");
export const rotateSigMsg = (r, e, fp, c, pw) => `${P(r)}|rotate-sig|${e}|${fp}|${c}|${pw}`;

// ---- ECDSA P-256, IEEE P1363 signatures ----
function pubKeyObj(pubB64v) {
  const raw = unb64(pubB64v);
  return createPublicKey({
    key: { kty: "EC", crv: "P-256", x: raw.subarray(1, 33).toString("base64url"), y: raw.subarray(33, 65).toString("base64url") },
    format: "jwk",
  });
}
export function ecdsaGenerate() {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = privateKey.export({ format: "jwk" });
  return { privateKey, jwk, pub: jwkPubB64(jwk) };
}
export const ecdsaSign = (privKeyOrJwk, msg) =>
  b64(
    nodeSign(
      "sha256",
      utf8(msg),
      { key: privKeyOrJwk.kty ? createPrivateKey({ key: privKeyOrJwk, format: "jwk" }) : privKeyOrJwk, dsaEncoding: "ieee-p1363" },
    ),
  );
export function ecdsaVerify(pub, sig, msg) {
  try {
    return nodeVerify("sha256", utf8(msg), { key: pubKeyObj(pub), dsaEncoding: "ieee-p1363" }, unb64(sig));
  } catch {
    return false;
  }
}

export const inviteSeal = (r, e, keyHex, inv, iv) => b64(seal(hexb(keyHex), utf8(inv), aad.invite(r, e), iv));
export const inviteOpen = (r, e, keyHex, ct) => open(hexb(keyHex), unb64(ct), aad.invite(r, e)).toString("utf8");
export const titleSeal = (r, e, keyHex, t, iv) => b64(seal(hexb(keyHex), utf8(t), aad.title(r, e), iv));
export const titleOpen = (r, e, keyHex, ct) => open(hexb(keyHex), unb64(ct), aad.title(r, e)).toString("utf8");

export function adminDerive(r, seedHex) {
  return {
    auth: hkdf(hexb(seedHex), P(r), "admin-auth").toString("hex"),
    wrap: hkdf(hexb(seedHex), P(r), "admin-wrap"),
  };
}
export const keyringSeal = (r, wrap, obj, iv) => b64(seal(wrap, utf8(JSON.stringify(obj)), aad.keyring(r), iv));
export const keyringOpen = (r, wrap, ct) => JSON.parse(open(wrap, unb64(ct), aad.keyring(r)).toString("utf8"));

export const fileSeal = (r, fid, fkHex, bytes, iv) => seal(hexb(fkHex), Buffer.from(bytes), aad.file(r, fid), iv);
export const fileOpen = (r, fid, fkHex, blob) => open(hexb(fkHex), Buffer.from(blob), aad.file(r, fid));

// One character changed (the last), for "wrong AAD must fail" checks.
export const tweak = (s) => s.slice(0, -1) + (s.slice(-1) === "x" ? "y" : "x");
export const randHex = (n) => randomBytes(n).toString("hex");
