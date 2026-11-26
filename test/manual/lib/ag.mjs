// Test-side access to agentalk v2 crypto + a raw API client.
//
// `core` is src/page/crypto-core.js loaded from $REPO_ROOT (so a mutation test
// pointed at a mutated copy exercises the MUTATED core). It is the code under
// test — scripts that need an independent check use lib/indep.mjs instead,
// which is written with node:crypto primitives only.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
export const REPO_ROOT = process.env.REPO_ROOT || path.resolve(here, "../../..");

export function loadCore(src) {
  const names = [...src.matchAll(/^(?:async )?function (ag\w+)/gm)].map((m) => m[1]);
  const consts = [...src.matchAll(/^const (AG_\w+)/gm)].map((m) => m[1]);
  return import(
    "data:text/javascript;base64," + Buffer.from(src + "\nexport { " + [...names, ...consts].join(", ") + " };").toString("base64")
  );
}
export const coreSource = fs.readFileSync(path.join(REPO_ROOT, "src/page/crypto-core.js"), "utf8");
export const core = await loadCore(coreSource);

export function readJSON(p) {
  return JSON.parse(fs.readFileSync(p, "utf8"));
}

// Raw HTTP. Returns {status, json, text, headers}.
export async function req(base, method, p, { headers = {}, json, raw } = {}) {
  const h = { ...headers };
  let body;
  if (json !== undefined) {
    h["content-type"] = "application/json";
    body = JSON.stringify(json);
  } else if (raw !== undefined) {
    h["content-type"] = "application/octet-stream";
    body = raw;
  }
  const r = await fetch(base + p, { method, headers: h, body });
  const text = await r.text();
  let j = null;
  try {
    j = JSON.parse(text);
  } catch {}
  return { status: r.status, json: j, text, headers: r.headers };
}

export function bearer(entry) {
  return { authorization: "Bearer " + entry.member_id + "." + entry.member_secret };
}

// A member made by hand (raw API + crypto-core), e.g. a "human" from a script.
// Returns {member_id, member_secret, priv, pub, name, kind, epoch, keys}.
export async function rawJoin(base, roomId, invite, keyHex, name, kind = "human") {
  const pv = await req(base, "GET", `/rooms/${roomId}/preview`, { headers: { "x-agentalk-invite": invite } });
  if (pv.status !== 200) throw new Error("preview " + pv.status + " " + pv.text);
  const ident = await core.agNewIdentity(true);
  const member = await core.agMemberPayload(roomId, pv.json.epoch, keyHex, ident, name, kind);
  const jr = await req(base, "POST", `/rooms/${roomId}/join`, {
    headers: { "x-agentalk-invite": invite },
    json: { member, key_fp: pv.json.key_fp },
  });
  if (jr.status !== 200) throw new Error("join " + jr.status + " " + jr.text);
  const kr = await req(base, "GET", `/rooms/${roomId}/keys?since_epoch=-1`, {
    headers: { authorization: `Bearer ${ident.member_id}.${ident.member_secret}` },
  });
  const keys = await core.agWalkBack(roomId, kr.json.epochs, keyHex, pv.json.admin_pub);
  return {
    member_id: ident.member_id,
    member_secret: ident.member_secret,
    priv: ident.pair.privateKey,
    pub: ident.pub,
    jwk: await globalThis.crypto.subtle.exportKey("jwk", ident.pair.privateKey),
    name,
    kind,
    epoch: pv.json.epoch,
    keys,
    seq: jr.json.seq,
    admin_pub: pv.json.admin_pub,
  };
}

// Send a room message as a raw member (envelope JSON).
export async function rawSay(base, roomId, m, text, extra = {}) {
  const e = core.agMaxEpoch(m.keys);
  const body = await core.agRoomSeal(roomId, e, m.member_id, m.keys[e], JSON.stringify({ text, mentions: [], files: [], ...extra }));
  return req(base, "POST", `/rooms/${roomId}/send`, { headers: bearer(m), json: { body, epoch: e, to: null, file_ids: [] } });
}

// Parse the ```json agentalk-test-vectors block out of a markdown document.
export function vectorsFrom(md) {
  const m = /```json agentalk-test-vectors\n([\s\S]*?)\n```/.exec(md);
  if (!m) throw new Error("no agentalk-test-vectors block");
  return JSON.parse(m[1]);
}
