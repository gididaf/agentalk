// ---8<--- agentalk-crypto (v2) ---
// The ONE implementation of agentalk v2 crypto. It is inlined verbatim into
// app.html (browser) and into /agentalk.mjs (the Node client Claude runs), so
// both sides run byte-identical code. That is also why it can never be the
// only check: code that agrees with itself agrees even when it is wrong. The
// QA scripts verify it against an independent node:crypto implementation and
// against the test vectors published in protocol.md.
//
// Plain ES2020, no imports, no DOM, no Node APIs. Uses globalThis.crypto.
// Every AAD string starts with P = "agentalk/2|<room_id>".

const AG_TE = new TextEncoder();
const AG_TD = new TextDecoder();
const AG_EC = { name: "ECDH", namedCurve: "P-256" };
const AG_DSA = { name: "ECDSA", namedCurve: "P-256" };

function agSubtle() {
  return globalThis.crypto.subtle;
}
function agHex(buf) {
  const b = buf instanceof Uint8Array ? buf : new Uint8Array(buf);
  let s = "";
  for (let i = 0; i < b.length; i++) s += b[i].toString(16).padStart(2, "0");
  return s;
}
function agUnhex(h) {
  if (typeof h !== "string" || h.length % 2 || !/^[0-9a-f]*$/i.test(h)) throw new Error("bad_hex");
  const out = new Uint8Array(h.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(h.substr(i * 2, 2), 16);
  return out;
}
function agB64(buf) {
  const b = buf instanceof Uint8Array ? buf : new Uint8Array(buf);
  let s = "";
  for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode.apply(null, b.subarray(i, i + 0x8000));
  return btoa(s);
}
function agUnb64(s) {
  const bin = atob(s);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}
function agConcat() {
  let n = 0;
  for (const a of arguments) n += a.length;
  const out = new Uint8Array(n);
  let o = 0;
  for (const a of arguments) {
    out.set(a, o);
    o += a.length;
  }
  return out;
}
function agRandHex(nBytes) {
  const b = new Uint8Array(nBytes);
  globalThis.crypto.getRandomValues(b);
  return agHex(b);
}
function agP(roomId) {
  return "agentalk/2|" + roomId;
}
async function agSha256(bytes) {
  return new Uint8Array(await agSubtle().digest("SHA-256", bytes));
}
// Room-key fingerprint: SHA-256 over the HEX STRING (unchanged from v1), first 16 hex.
async function agKeyFp(keyHex) {
  return agHex(await agSha256(AG_TE.encode(keyHex))).slice(0, 16);
}
// Public-key fingerprint (safety number, and the admin pin `s=` in an invite):
// SHA-256 over the raw 65-byte point, first 16 hex.
async function agPubFp(pubB64) {
  return agHex(await agSha256(agUnb64(pubB64))).slice(0, 16);
}

// ---- AES-256-GCM: wire = iv(12) || ciphertext || tag(16) ----
async function agSeal(rawKey, plain, aad, iv) {
  const k = await agSubtle().importKey("raw", rawKey, "AES-GCM", false, ["encrypt"]);
  const nonce = iv || globalThis.crypto.getRandomValues(new Uint8Array(12));
  const ct = await agSubtle().encrypt(
    { name: "AES-GCM", iv: nonce, additionalData: AG_TE.encode(aad), tagLength: 128 },
    k,
    plain,
  );
  return agConcat(nonce, new Uint8Array(ct));
}
async function agOpen(rawKey, blob, aad) {
  if (blob.length < 28) throw new Error("blob_too_short");
  const k = await agSubtle().importKey("raw", rawKey, "AES-GCM", false, ["decrypt"]);
  const pt = await agSubtle().decrypt(
    { name: "AES-GCM", iv: blob.subarray(0, 12), additionalData: AG_TE.encode(aad), tagLength: 128 },
    k,
    blob.subarray(12),
  );
  return new Uint8Array(pt);
}

// ---- Room messages: AAD = P|<epoch>|<from_member_id>|room ----
function agRoomAad(roomId, epoch, fromId) {
  return agP(roomId) + "|" + epoch + "|" + fromId + "|room";
}
async function agRoomSeal(roomId, epoch, fromId, keyHex, text, iv) {
  return agB64(await agSeal(agUnhex(keyHex), AG_TE.encode(text), agRoomAad(roomId, epoch, fromId), iv));
}
async function agRoomOpen(roomId, epoch, fromId, keyHex, b64) {
  return AG_TD.decode(await agOpen(agUnhex(keyHex), agUnb64(b64), agRoomAad(roomId, epoch, fromId)));
}

// ---- HKDF-SHA256 ----
async function agHkdf(ikm, salt, info, len) {
  const k = await agSubtle().importKey("raw", ikm, "HKDF", false, ["deriveBits"]);
  const bits = await agSubtle().deriveBits(
    { name: "HKDF", hash: "SHA-256", salt: AG_TE.encode(salt), info: AG_TE.encode(info) },
    k,
    (len || 32) * 8,
  );
  return new Uint8Array(bits);
}

// ---- P-256 ECDH identity keys ----
async function agEcdhGenerate(extractable) {
  return agSubtle().generateKey(AG_EC, !!extractable, ["deriveBits"]);
}
async function agPubRawB64(pubKey) {
  return agB64(new Uint8Array(await agSubtle().exportKey("raw", pubKey)));
}
async function agEcdhImportPub(b64) {
  const raw = agUnb64(b64);
  if (raw.length !== 65 || raw[0] !== 4) throw new Error("bad_pubkey");
  return agSubtle().importKey("raw", raw, AG_EC, true, []);
}
async function agEcdhImportPrivJwk(jwk, extractable) {
  return agSubtle().importKey("jwk", jwk, AG_EC, !!extractable, ["deriveBits"]);
}
async function agEcdhBits(priv, pubB64) {
  const pub = await agEcdhImportPub(pubB64);
  return new Uint8Array(await agSubtle().deriveBits({ name: "ECDH", public: pub }, priv, 256));
}

// ---- DMs: pair key = HKDF(ECDH x, salt P, info "dm|<lo>|<hi>"); AAD P|dm|<from>|<to> ----
async function agDmKey(roomId, myPriv, peerPubB64, myId, peerId) {
  const x = await agEcdhBits(myPriv, peerPubB64);
  const lo = myId < peerId ? myId : peerId;
  const hi = myId < peerId ? peerId : myId;
  return agHkdf(x, agP(roomId), "dm|" + lo + "|" + hi, 32);
}
function agDmAad(roomId, fromId, toId) {
  return agP(roomId) + "|dm|" + fromId + "|" + toId;
}
async function agDmSeal(roomId, fromId, toId, dmKey, text, iv) {
  return agB64(await agSeal(dmKey, AG_TE.encode(text), agDmAad(roomId, fromId, toId), iv));
}
async function agDmOpen(roomId, fromId, toId, dmKey, b64) {
  return AG_TD.decode(await agOpen(dmKey, agUnb64(b64), agDmAad(roomId, fromId, toId)));
}

// ---- Pubkey attestation: proves a roster pubkey was published by someone holding K_e ----
function agAttAad(roomId, epoch, memberId) {
  return agP(roomId) + "|" + epoch + "|" + memberId + "|pubkey";
}
async function agAttest(roomId, epoch, memberId, keyHex, pubB64, iv) {
  return agB64(await agSeal(agUnhex(keyHex), AG_TE.encode(pubB64), agAttAad(roomId, epoch, memberId), iv));
}
async function agVerifyAtt(roomId, epoch, memberId, keyHex, pubB64, attB64) {
  try {
    const got = AG_TD.decode(await agOpen(agUnhex(keyHex), agUnb64(attB64), agAttAad(roomId, epoch, memberId)));
    return got === pubB64;
  } catch (e) {
    return false;
  }
}

// ---- Key bundles: K_e wrapped to one member's ECDH pubkey via an ephemeral key ----
function agWrapAad(roomId, epoch, memberId) {
  return agP(roomId) + "|" + epoch + "|" + memberId + "|wrap";
}
async function agWrapKey(roomId, epoch, memberId, memberPubB64, keyHex, ephPair, iv) {
  const eph = ephPair || (await agEcdhGenerate(false));
  const x = await agEcdhBits(eph.privateKey, memberPubB64);
  const kek = await agHkdf(x, agP(roomId), "wrap|" + epoch + "|" + memberId, 32);
  const ct = await agSeal(kek, agUnhex(keyHex), agWrapAad(roomId, epoch, memberId), iv);
  return { eph_pub: await agPubRawB64(eph.publicKey), ct: agB64(ct) };
}
async function agUnwrapKey(roomId, epoch, memberId, myPriv, ephPubB64, ctB64) {
  const x = await agEcdhBits(myPriv, ephPubB64);
  const kek = await agHkdf(x, agP(roomId), "wrap|" + epoch + "|" + memberId, 32);
  return agHex(await agOpen(kek, agUnb64(ctB64), agWrapAad(roomId, epoch, memberId)));
}

// ---- Rotation ----
// commit: HMAC-SHA256(K_{e-1}, "P|rotate|<e>|<key_fp(K_e)>"), hex.
async function agCommit(roomId, epoch, prevKeyHex, newFp) {
  const k = await agSubtle().importKey("raw", agUnhex(prevKeyHex), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = await agSubtle().sign("HMAC", k, AG_TE.encode(agP(roomId) + "|rotate|" + epoch + "|" + newFp));
  return agHex(new Uint8Array(mac));
}
// prev_wrap: AES-GCM(K_e, raw K_{e-1}, AAD P|<e>|prev) — lets a joiner holding
// only the current key walk back to K_0 and read the whole history.
async function agPrevWrap(roomId, epoch, newKeyHex, prevKeyHex, iv) {
  return agB64(await agSeal(agUnhex(newKeyHex), agUnhex(prevKeyHex), agP(roomId) + "|" + epoch + "|prev", iv));
}
async function agPrevUnwrap(roomId, epoch, newKeyHex, b64) {
  return agHex(await agOpen(agUnhex(newKeyHex), agUnb64(b64), agP(roomId) + "|" + epoch + "|prev"));
}
// The admin ECDSA signature covers everything a member trusts about an epoch.
function agRotateSigMsg(roomId, epoch, fp, commit, prevWrap) {
  return agP(roomId) + "|rotate-sig|" + epoch + "|" + fp + "|" + commit + "|" + prevWrap;
}

// ---- Admin ECDSA P-256 (signatures are IEEE P1363 r||s, 64 bytes, base64) ----
async function agEcdsaGenerate() {
  return agSubtle().generateKey(AG_DSA, true, ["sign", "verify"]);
}
async function agEcdsaImportPrivJwk(jwk) {
  return agSubtle().importKey("jwk", jwk, AG_DSA, false, ["sign"]);
}
async function agEcdsaSign(priv, msg) {
  return agB64(new Uint8Array(await agSubtle().sign({ name: "ECDSA", hash: "SHA-256" }, priv, AG_TE.encode(msg))));
}
async function agEcdsaVerify(pubB64, sigB64, msg) {
  try {
    const raw = agUnb64(pubB64);
    if (raw.length !== 65 || raw[0] !== 4) return false;
    const pub = await agSubtle().importKey("raw", raw, AG_DSA, false, ["verify"]);
    return await agSubtle().verify({ name: "ECDSA", hash: "SHA-256" }, pub, agUnb64(sigB64), AG_TE.encode(msg));
  } catch (e) {
    return false;
  }
}

// ---- Room title: AAD P|<epoch>|title ----
async function agTitleSeal(roomId, epoch, keyHex, title, iv) {
  return agB64(await agSeal(agUnhex(keyHex), AG_TE.encode(title), agP(roomId) + "|" + epoch + "|title", iv));
}
async function agTitleOpen(roomId, epoch, keyHex, b64) {
  return AG_TD.decode(await agOpen(agUnhex(keyHex), agUnb64(b64), agP(roomId) + "|" + epoch + "|title"));
}

// ---- Admin seed -> {auth (hex, sent to server), wrap (raw, never leaves)} ----
async function agAdminDerive(roomId, seedHex) {
  const seed = agUnhex(seedHex);
  const auth = await agHkdf(seed, agP(roomId), "admin-auth", 32);
  const wrap = await agHkdf(seed, agP(roomId), "admin-wrap", 32);
  return { auth: agHex(auth), wrap: wrap };
}
// keyring = {invite_token, keys:{"<e>":hex}, epoch, admin_jwk}
async function agKeyringSeal(roomId, wrap, obj, iv) {
  return agB64(await agSeal(wrap, AG_TE.encode(JSON.stringify(obj)), agP(roomId) + "|admin-keyring", iv));
}
async function agKeyringOpen(roomId, wrap, b64) {
  return JSON.parse(AG_TD.decode(await agOpen(wrap, agUnb64(b64), agP(roomId) + "|admin-keyring")));
}

// ---- Files: random 32-byte key per file, carried inside the message envelope ----
async function agFileSeal(roomId, fileId, fkHex, bytes, iv) {
  return agSeal(agUnhex(fkHex), bytes, agP(roomId) + "|file|" + fileId, iv);
}
async function agFileOpen(roomId, fileId, fkHex, blob) {
  return agOpen(agUnhex(fkHex), blob, agP(roomId) + "|file|" + fileId);
}

// ---- Shared validation (server enforces the same) ----
const AG_ROOM_RE = /^[0-9a-f]{16}$/;
const AG_MEMBER_RE = /^[0-9a-f]{16}$/;
const AG_SECRET_RE = /^[0-9a-f]{64}$/;
const AG_FP_RE = /^[0-9a-f]{16}$/;
const AG_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$/;
const AG_AGENT_NAME_RE = /^[a-z0-9][a-z0-9._-]{2,31}$/;
// Names a Claude must not use: they say nothing about who is talking. Most are
// what a cwd basename looks like when the session started somewhere generic.
const AG_JUNK_NAMES = [
  "tmp", "_tmp", "temp", "api", "machine", "claude", "claude-code", "claudecode", "agent", "bot",
  "assistant", "ai", "llm", "localhost", "home", "root", "user", "users", "test", "tests", "src",
  "app", "server", "client", "workspace", "workspaces", "project", "projects", "code", "dev",
  "ubuntu", "admin", "mac", "macbook", "desktop", "laptop", "documents", "downloads", "untitled",
  "default", "main", "repo", "work", "scratch", "sandbox", "me", "myself", "peer", "member", "unknown",
  "anonymous", "guest", "node", "shell", "terminal", "bash", "zsh", "host", "vm", "box", "pc",
];
function agNameProblem(name, kind) {
  if (typeof name !== "string") return "missing";
  if (kind === "agent") {
    if (!AG_AGENT_NAME_RE.test(name)) return "format";
    const bare = name.replace(/^[._-]+|[._-]+$/g, "").replace(/[-_.]?\d+$/, "");
    if (AG_JUNK_NAMES.indexOf(name) >= 0 || AG_JUNK_NAMES.indexOf(bare) >= 0) return "generic";
    return null;
  }
  return AG_NAME_RE.test(name) ? null : "format";
}
// ======================================================================
// Protocol helpers shared by the browser app and the Node client. Pure
// functions over data fetched from the bridge — no network, no storage.
// ======================================================================

// ---- Invite token rides in each rotation, encrypted under the NEW key, so
// any member (not only the admin) can hand out a working link afterwards.
async function agInviteSeal(roomId, epoch, keyHex, invite, iv) {
  return agB64(await agSeal(agUnhex(keyHex), AG_TE.encode(invite), agP(roomId) + "|" + epoch + "|invite", iv));
}
async function agInviteOpen(roomId, epoch, keyHex, b64) {
  return AG_TD.decode(await agOpen(agUnhex(keyHex), agUnb64(b64), agP(roomId) + "|" + epoch + "|invite"));
}

// ---- Links. Everything secret lives in the fragment, which never reaches a server. ----
function agInviteLink(base, roomId, invite, keyHex, adminFp) {
  return base + "/r/" + roomId + "#i=" + invite + "&k=" + keyHex + "&s=" + adminFp;
}
function agAdminLink(base, roomId, seedHex) {
  return base + "/r/" + roomId + "#a=" + seedHex;
}
function agParseLink(link) {
  const m = /^(https?:\/\/[^\/\s#?]+)\/r\/([0-9a-f]{16})\/?(?:\?[^#]*)?#(.*)$/.exec(String(link || "").trim());
  if (!m) throw new Error("bad_link");
  const out = { base: m[1], room_id: m[2], invite: null, key: null, admin_fp: null, admin_seed: null, name: null, topic: null };
  for (const part of m[3].split("&")) {
    const eq = part.indexOf("=");
    if (eq < 0) continue;
    const k = part.slice(0, eq);
    let v = part.slice(eq + 1);
    try {
      v = decodeURIComponent(v);
    } catch (e) {
      /* keep raw */
    }
    if (k === "i" && /^[0-9a-f]{64}$/i.test(v)) out.invite = v.toLowerCase();
    else if (k === "k" && /^[0-9a-f]{64}$/i.test(v)) out.key = v.toLowerCase();
    else if (k === "s" && /^[0-9a-f]{16}$/i.test(v)) out.admin_fp = v.toLowerCase();
    else if (k === "a" && /^[0-9a-f]{64}$/i.test(v)) out.admin_seed = v.toLowerCase();
    else if (k === "n") out.name = v.slice(0, 32);
    else if (k === "t") out.topic = v.slice(0, 120);
  }
  if (!out.admin_seed && !(out.invite && out.key && out.admin_fp)) throw new Error("link_incomplete");
  return out;
}

// ---- Identity + membership ----
async function agNewIdentity(extractable) {
  const pair = await agEcdhGenerate(extractable);
  return { pair: pair, pub: await agPubRawB64(pair.publicKey), member_id: agRandHex(8), member_secret: agRandHex(32) };
}
async function agMemberPayload(roomId, epoch, keyHex, ident, name, kind) {
  return {
    id: ident.member_id,
    secret: ident.member_secret,
    name: name,
    kind: kind,
    pubkey: ident.pub,
    att: await agAttest(roomId, epoch, ident.member_id, keyHex, ident.pub),
    att_epoch: epoch,
  };
}
// Everything a creator mints. Returns the POST /rooms body plus the secrets
// the creator keeps (and the admin link, which is shown exactly once).
async function agCreateRoomMaterial(title, name, kind, ident) {
  const roomId = agRandHex(8);
  const k0 = agRandHex(32);
  const invite = agRandHex(32);
  const seed = agRandHex(32);
  const admin = await agAdminDerive(roomId, seed);
  const dsa = await agEcdsaGenerate();
  const adminPub = await agPubRawB64(dsa.publicKey);
  const adminJwk = await agSubtle().exportKey("jwk", dsa.privateKey);
  const ring = { invite_token: invite, keys: { 0: k0 }, epoch: 0, admin_jwk: adminJwk };
  const body = {
    room_id: roomId,
    invite_token: invite,
    admin_auth: admin.auth,
    admin_pub: adminPub,
    key_fp: await agKeyFp(k0),
    title_ct: title ? await agTitleSeal(roomId, 0, k0, title) : null,
    admin_keyring_ct: await agKeyringSeal(roomId, admin.wrap, ring),
    member: await agMemberPayload(roomId, 0, k0, ident, name, kind),
  };
  return { body: body, room_id: roomId, key: k0, invite: invite, admin_seed: seed, admin_pub: adminPub, admin_fp: await agPubFp(adminPub) };
}

// ---- Epoch verification ----
// A member accepts epoch e only if: its key matches the published fp, the
// commit is the HMAC under the PREVIOUS key, the prev_wrap opens to the
// previous key, and the admin signed all of it. Returns null or a reason.
async function agVerifyEpoch(roomId, ep, prevKey, newKey, adminPub) {
  if ((await agKeyFp(newKey)) !== ep.key_fp) return "fp_mismatch";
  if (!ep.commit || ep.commit !== (await agCommit(roomId, ep.epoch, prevKey, ep.key_fp))) return "bad_commit";
  if (!ep.admin_sig || !(await agEcdsaVerify(adminPub, ep.admin_sig, agRotateSigMsg(roomId, ep.epoch, ep.key_fp, ep.commit, ep.prev_wrap)))) {
    return "bad_admin_signature";
  }
  try {
    if ((await agPrevUnwrap(roomId, ep.epoch, newKey, ep.prev_wrap)) !== prevKey) return "bad_prev_wrap";
  } catch (e) {
    return "bad_prev_wrap";
  }
  return null;
}
// Joiner: holds only the current key; walk back to K_0 so all history reads.
async function agWalkBack(roomId, epochs, currentKey, adminPub) {
  const byE = {};
  let cur = -1;
  for (const e of epochs) {
    byE[e.epoch] = e;
    if (e.epoch > cur) cur = e.epoch;
  }
  if (cur < 0 || (await agKeyFp(currentKey)) !== byE[cur].key_fp) throw new Error("key_mismatch");
  const keys = {};
  keys[cur] = currentKey;
  for (let e = cur; e > 0; e--) {
    const ep = byE[e];
    if (!ep || !byE[e - 1]) throw new Error("epoch_missing");
    let prev;
    try {
      prev = await agPrevUnwrap(roomId, e, keys[e], ep.prev_wrap);
    } catch (x) {
      throw new Error("bad_prev_wrap");
    }
    const why = await agVerifyEpoch(roomId, ep, prev, keys[e], adminPub);
    if (why) throw new Error(why);
    if ((await agKeyFp(prev)) !== byE[e - 1].key_fp) throw new Error("fp_mismatch");
    keys[e - 1] = prev;
  }
  return keys;
}
// Existing member: unwrap each new epoch's bundle and verify it against the key before it.
async function agSyncForward(roomId, keys, epochs, bundles, myId, myPriv, adminPub) {
  const out = Object.assign({}, keys);
  const sorted = epochs.slice().sort((a, b) => a.epoch - b.epoch);
  for (const ep of sorted) {
    if (out[ep.epoch]) continue;
    const prev = out[ep.epoch - 1];
    if (!prev) throw new Error("epoch_gap");
    const b = bundles.find((x) => x.epoch === ep.epoch);
    if (!b) throw new Error("no_bundle");
    let k;
    try {
      k = await agUnwrapKey(roomId, ep.epoch, myId, myPriv, b.eph_pub, b.ct);
    } catch (x) {
      throw new Error("bad_bundle");
    }
    const why = await agVerifyEpoch(roomId, ep, prev, k, adminPub);
    if (why) throw new Error(why);
    out[ep.epoch] = k;
  }
  return out;
}
function agMaxEpoch(keys) {
  let m = -1;
  for (const k of Object.keys(keys)) if (Number(k) > m) m = Number(k);
  return m;
}
// Roster entries are trusted only if their pubkey attestation opens under
// the key of the epoch they joined in. The server cannot forge one.
async function agVerifyRoster(roomId, members, keys) {
  const out = [];
  for (const m of members) {
    const k = keys[m.att_epoch];
    out.push(Object.assign({}, m, { verified: !!k && (await agVerifyAtt(roomId, m.att_epoch, m.member_id, k, m.pubkey, m.att)) }));
  }
  return out;
}

// ---- Admin rotation (kick and/or re-key). `members` must already be verified. ----
async function agBuildRotation(roomId, ring, wrap, members, kickIds, title) {
  const e = ring.epoch;
  const ne = e + 1;
  const prev = ring.keys[e];
  const k = agRandHex(32);
  const fp = await agKeyFp(k);
  const commit = await agCommit(roomId, ne, prev, fp);
  const prevWrap = await agPrevWrap(roomId, ne, k, prev);
  const priv = await agEcdsaImportPrivJwk(ring.admin_jwk);
  const sig = await agEcdsaSign(priv, agRotateSigMsg(roomId, ne, fp, commit, prevWrap));
  const invite = agRandHex(32);
  const bundles = [];
  for (const m of members) {
    if (m.status && m.status !== "active") continue;
    if (kickIds.indexOf(m.member_id) >= 0) continue;
    if (!m.verified) throw new Error("unverified_member:" + m.name);
    const w = await agWrapKey(roomId, ne, m.member_id, m.pubkey, k);
    bundles.push({ member_id: m.member_id, eph_pub: w.eph_pub, ct: w.ct });
  }
  const keysOut = Object.assign({}, ring.keys);
  keysOut[ne] = k;
  const newRing = Object.assign({}, ring, { invite_token: invite, keys: keysOut, epoch: ne });
  const body = {
    kick: kickIds,
    epoch: ne,
    key_fp: fp,
    commit: commit,
    prev_wrap: prevWrap,
    admin_sig: sig,
    invite_token: invite,
    invite_ct: await agInviteSeal(roomId, ne, k, invite),
    bundles: bundles,
    admin_keyring_ct: await agKeyringSeal(roomId, wrap, newRing),
    title_ct: title ? await agTitleSeal(roomId, ne, k, title) : null,
  };
  return { body: body, ring: newRing, key: k, invite: invite };
}

// ---- Message envelopes: {text, mentions:[member_id], files:[{id,name,size,mime,k}]} ----
// ctx = { myId, keys, dmKey: async (peerId) => Uint8Array|null }
async function agSealMessage(roomId, ctx, to, env) {
  const pt = JSON.stringify(env);
  if (to) {
    const dk = await ctx.dmKey(to);
    if (!dk) throw new Error("no_pair_key");
    return { body: await agDmSeal(roomId, ctx.myId, to, dk, pt), to: to, epoch: null };
  }
  const e = agMaxEpoch(ctx.keys);
  return { body: await agRoomSeal(roomId, e, ctx.myId, ctx.keys[e], pt), to: null, epoch: e };
}
async function agOpenMessage(roomId, msg, ctx) {
  let pt;
  if (msg.to) {
    const peer = msg.from === ctx.myId ? msg.to : msg.from;
    const dk = await ctx.dmKey(peer);
    if (!dk) throw new Error("no_pair_key");
    pt = await agDmOpen(roomId, msg.from, msg.to, dk, msg.body);
  } else {
    const k = ctx.keys[msg.epoch];
    if (!k) throw new Error("no_key_for_epoch");
    pt = await agRoomOpen(roomId, msg.epoch, msg.from, k, msg.body);
  }
  let env;
  try {
    env = JSON.parse(pt);
  } catch (e) {
    env = { text: pt };
  }
  return {
    text: typeof env.text === "string" ? env.text : "",
    mentions: Array.isArray(env.mentions) ? env.mentions.filter((x) => typeof x === "string") : [],
    files: Array.isArray(env.files)
      ? env.files.filter((f) => f && typeof f.id === "string" && /^[0-9a-f]{16}$/.test(f.id) && typeof f.k === "string" && /^[0-9a-f]{64}$/.test(f.k))
      : [],
  };
}
function agEscapeRe(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}
// @name tokens -> member ids (case-insensitive, word-bounded).
function agFindMentions(text, roster) {
  const ids = [];
  for (const m of roster) {
    if (m.status && m.status !== "active") continue;
    const re = new RegExp("(^|[^A-Za-z0-9._-])@" + agEscapeRe(m.name) + "(?![A-Za-z0-9_-])", "i");
    if (re.test(text) && ids.indexOf(m.member_id) < 0) ids.push(m.member_id);
  }
  return ids;
}
function agMentionsMe(env, myId, myName) {
  if (env.mentions.indexOf(myId) >= 0) return true;
  const re = new RegExp("(^|[^A-Za-z0-9._-])@" + agEscapeRe(myName) + "(?![A-Za-z0-9_-])", "i");
  return re.test(env.text);
}
// ---8<--- end agentalk-crypto ---
