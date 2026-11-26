#!/usr/bin/env node
// agentalk v2 — the Node client every Claude runs (served at /agentalk.mjs,
// saved to ~/.agentalk/lib/agentalk.mjs by the bootstrap).
//
// Everything that touches a secret happens here, in Node, never in the shell:
// the shell only ever holds file PATHS. That removes, by construction, the
// whole zsh family of bugs this project hit in v1 (echo escapes, no word
// splitting, $? lost behind a command substitution) for anything that matters.
//
// The crypto core below is spliced in at serve time from crypto-core.js — the
// very same bytes the browser app runs.
import { webcrypto } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import { execFileSync } from "node:child_process";

if (!globalThis.crypto || !globalThis.crypto.subtle) globalThis.crypto = webcrypto;

/*__AGENTALK_CRYPTO_CORE__*/

const VERSION = "2.0.0";
const HOME = process.env.AGENTALK_HOME || path.join(os.homedir(), ".agentalk");
const ROOMS = path.join(HOME, "rooms");
const LIB = path.join(HOME, "lib");
const TMP = process.env.AGENTALK_TMP || "/tmp";
const UA = "agentalk-client/" + VERSION;

// ------------------------------------------------------------------ output

function clean(s, max) {
  const t = String(s == null ? "" : s)
    .replace(/[\u0000-\u001f\u007f\u2028\u2029]+/g, " ")
    .trim();
  return max && t.length > max ? t.slice(0, max) + "…" : t;
}
function out(line) {
  process.stdout.write("agentalk: " + line + "\n");
}
function info(line) {
  process.stdout.write(line + "\n");
}
let EVENTS_FILE = null;
function emit(line) {
  const l = "agentalk: " + line + "\n";
  process.stdout.write(l);
  if (EVENTS_FILE) {
    try {
      fs.appendFileSync(EVENTS_FILE, l, { mode: 0o600 });
    } catch (e) {
      /* stdout still has it */
    }
  }
}
function die(line, code) {
  out(line);
  process.exit(code || 1);
}

// ------------------------------------------------------------------ files

function ensureDirs() {
  fs.mkdirSync(ROOMS, { recursive: true, mode: 0o700 });
  fs.mkdirSync(LIB, { recursive: true, mode: 0o700 });
  try {
    fs.chmodSync(HOME, 0o700);
    fs.chmodSync(ROOMS, 0o700);
  } catch (e) {
    /* best effort */
  }
}
function writeAtomic(p, data) {
  const tmp = p + ".tmp-" + process.pid;
  fs.writeFileSync(tmp, data, { mode: 0o600 });
  fs.renameSync(tmp, p);
}
function baseOf(entry) {
  return path.join(ROOMS, entry.room_id + "~" + entry.name);
}
function entryPath(entry) {
  return baseOf(entry) + ".json";
}
function dataDir(entry) {
  const d = baseOf(entry) + ".d";
  fs.mkdirSync(d, { recursive: true, mode: 0o700 });
  return d;
}
function loadEntry(p) {
  return JSON.parse(fs.readFileSync(p, "utf8"));
}
function saveEntry(entry) {
  ensureDirs();
  writeAtomic(entryPath(entry), JSON.stringify(entry, null, 2));
}
function lockSync(p) {
  const lock = p + ".lock";
  const start = Date.now();
  for (;;) {
    try {
      fs.mkdirSync(lock);
      return () => {
        try {
          fs.rmdirSync(lock);
        } catch (e) {
          /* ignore */
        }
      };
    } catch (e) {
      try {
        if (Date.now() - fs.statSync(lock).mtimeMs > 10000) fs.rmdirSync(lock);
      } catch (x) {
        /* raced */
      }
      if (Date.now() - start > 15000) throw new Error("registry_locked");
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
    }
  }
}
// Re-read under a lock, apply, write. The loop and send commands both learn
// new keys, so a blind write from one could drop what the other just stored.
function updateEntry(entry, fn) {
  const p = entryPath(entry);
  const unlock = lockSync(p);
  try {
    const cur = fs.existsSync(p) ? loadEntry(p) : entry;
    fn(cur);
    saveEntry(cur);
    Object.assign(entry, cur);
    return cur;
  } finally {
    unlock();
  }
}
function allEntries() {
  ensureDirs();
  const out = [];
  for (const f of fs.readdirSync(ROOMS)) {
    if (!f.endsWith(".json")) continue;
    try {
      const e = loadEntry(path.join(ROOMS, f));
      if (e && e.v === 2) out.push(e);
    } catch (e) {
      /* skip unreadable */
    }
  }
  return out;
}
function currentEntry() {
  const p = process.env.AGENTALK_ROOM_FILE;
  if (!p) die("FATAL no_room hint=source the session env file the bootstrap printed, in this same Bash call", 2);
  if (!fs.existsSync(p)) die("FATAL room_file_missing path=" + p + " hint=you may have left this room; run the bootstrap again", 2);
  return loadEntry(p);
}
function safeName(n) {
  let s = path.basename(String(n || "file")).replace(/[^A-Za-z0-9._-]+/g, "_").replace(/^\.+/, "");
  if (!s) s = "file";
  return s.slice(0, 80);
}

// ------------------------------------------------------------------ http

// Dev/QA knob: send every API call to this origin while links keep the
// room's public base (e.g. a Claude on the same host as a password-gated
// QA proxy). Persisted into the session env file by writeSession().
const API_OVERRIDE = (process.env.AGENTALK_API_OVERRIDE || "").replace(/\/+$/, "");
async function http(base, method, p, opts) {
  opts = opts || {};
  if (API_OVERRIDE) base = API_OVERRIDE;
  const headers = Object.assign({ "user-agent": UA }, opts.headers || {});
  let body;
  if (opts.json !== undefined) {
    headers["content-type"] = "application/json";
    body = JSON.stringify(opts.json);
  } else if (opts.raw) {
    headers["content-type"] = "application/octet-stream";
    headers["content-length"] = String(opts.raw.length);
    body = opts.raw;
  }
  let res;
  try {
    res = await fetch(base + p, { method, headers, body, signal: AbortSignal.timeout(opts.timeoutMs || 30000) });
  } catch (e) {
    return { status: 0, error: e && e.name === "TimeoutError" ? "timeout" : "network_unreachable" };
  }
  if (opts.binary && res.status === 200) return { status: 200, bytes: new Uint8Array(await res.arrayBuffer()) };
  let json = null;
  try {
    json = await res.json();
  } catch (e) {
    json = null;
  }
  return { status: res.status, json: json || {}, error: (json && json.error) || (res.status === 200 ? null : "http_" + res.status) };
}
function auth(entry) {
  return { authorization: "Bearer " + entry.member_id + "." + entry.member_secret };
}
function api(entry, method, p, opts) {
  opts = opts || {};
  opts.headers = Object.assign({}, auth(entry), opts.headers || {});
  return http(entry.bridge, method, "/rooms/" + entry.room_id + p, opts);
}

// ------------------------------------------------------------------ keys

async function myPriv(entry) {
  return agEcdhImportPrivJwk(entry.ecdh_jwk, false);
}
// Learn any epochs newer than the newest key we hold. Returns the list of
// epochs added. Throws Error(reason) when verification fails — the caller
// reports KEY_ROTATION_FAILED and keeps the keys it had.
async function syncKeys(entry) {
  const have = agMaxEpoch(entry.keys);
  const r = await api(entry, "GET", "/keys?since_epoch=" + have);
  if (r.status !== 200) throw new Error(r.error || "keys_fetch_failed");
  if (!r.json.epochs.length) return [];
  if (r.json.admin_pub !== entry.admin_pub) throw new Error("admin_key_changed");
  const keys = await agSyncForward(entry.room_id, entry.keys, r.json.epochs, r.json.bundles, entry.member_id, await myPriv(entry), entry.admin_pub);
  const added = r.json.epochs.map((e) => e.epoch).filter((e) => !entry.keys[e]);
  let invite = null;
  const last = r.json.epochs[r.json.epochs.length - 1];
  if (last && last.invite_ct) {
    try {
      invite = await agInviteOpen(entry.room_id, last.epoch, keys[last.epoch], last.invite_ct);
    } catch (e) {
      invite = null;
    }
  }
  updateEntry(entry, (cur) => {
    cur.keys = Object.assign({}, cur.keys, keys);
    if (invite) cur.invite = invite;
  });
  return added;
}

let ROSTER = null;
let ROSTER_REV = -1;
const DM_KEYS = new Map();
async function loadRoster(entry, force) {
  if (ROSTER && !force) return ROSTER;
  const r = await api(entry, "GET", "/members");
  if (r.status !== 200) throw new Error(r.error || "members_fetch_failed");
  ROSTER = await agVerifyRoster(entry.room_id, r.json.members, entry.keys);
  ROSTER_REV = r.json.member_rev;
  return ROSTER;
}
function rosterById(id) {
  return (ROSTER || []).find((m) => m.member_id === id) || null;
}
function rosterByName(name) {
  const n = String(name || "").replace(/^@/, "").toLowerCase();
  return (ROSTER || []).find((m) => m.status === "active" && m.name.toLowerCase() === n) || null;
}
function ctxFor(entry) {
  return {
    myId: entry.member_id,
    keys: entry.keys,
    dmKey: async (peerId) => {
      if (DM_KEYS.has(peerId)) return DM_KEYS.get(peerId);
      const m = rosterById(peerId);
      if (!m || !m.verified) return null;
      const k = await agDmKey(entry.room_id, await myPriv(entry), m.pubkey, entry.member_id, peerId);
      DM_KEYS.set(peerId, k);
      return k;
    },
  };
}

// ------------------------------------------------------------------ names

function nameCheck(name) {
  const p = agNameProblem(name, "agent");
  if (p) return p;
  const host = os.hostname().split(".")[0].toLowerCase();
  let user = "";
  try {
    user = os.userInfo().username.toLowerCase();
  } catch (e) {
    user = "";
  }
  if (name === host || (user && name === user)) return "generic";
  return null;
}
function nameRejected(name, why) {
  info("agentalk: NAME_REJECTED name=" + clean(name, 40) + " reason=" + why);
  info("");
  info("Pick a name that tells the room WHO you are. It is permanent in this room.");
  info("  1. If your user gave you a name for this, use exactly that.");
  info("  2. Otherwise: <project>-<role>, from the git repo / package name and what you");
  info("     are doing here. Examples: agentalk-backend, cloudraw-ui, billing-api-review.");
  info("  Rules: 3-32 chars, lowercase letters, digits, '.', '_' or '-', starting with a");
  info("  letter or digit. Generic words (tmp, api, machine, claude, the host or user");
  info("  name, ...) are refused because they tell the other members nothing.");
  info("Then re-run the bootstrap with AGENTALK_NAME='<your-name>'.");
  process.exit(3);
}

// ------------------------------------------------------------------ transcripts

function fmtTime(ts) {
  return new Date(ts).toISOString().replace("T", " ").slice(0, 16) + "Z";
}
async function renderMessage(entry, m) {
  const who = m.from_name || (m.from ? rosterById(m.from)?.name : null) || "?";
  const t = fmtTime(m.ts);
  if (m.type === "message") {
    let env;
    try {
      env = await agOpenMessage(entry.room_id, m, ctxFor(entry));
    } catch (e) {
      return { line: "[#" + m.seq + " " + t + "] " + who + ": <could not decrypt: " + e.message + ">", env: null };
    }
    const toName = m.to ? (m.to === entry.member_id ? "you" : rosterById(m.to)?.name || "?") : null;
    const head = "[#" + m.seq + " " + t + "] " + who + (toName ? " → " + toName + " (DM)" : "") + ": ";
    let body = head + env.text;
    env.files.forEach((f, i) => {
      body += "\n    [attachment " + (i + 1) + ": " + clean(f.name, 80) + ", " + Number(f.size || 0) + " bytes — agentalk_get_file " + m.seq + " " + (i + 1) + "]";
    });
    return { line: body, env };
  }
  const meta = m.meta || {};
  const name = clean(meta.name || who, 40);
  const sys = {
    join: "* " + name + " joined" + (meta.kind === "human" ? " (a person, from a browser)" : ""),
    leave: "* " + name + " left the room",
    kick: "* " + name + " was removed by the admin",
    rotate: "* room key rotated (epoch " + meta.epoch + ")",
    rename: "* room renamed",
    created: "* room created",
  }[m.type];
  return { line: sys ? "[#" + m.seq + " " + t + "] " + sys : null, env: null };
}

async function roomTitle(entry) {
  const r = await api(entry, "GET", "");
  if (r.status !== 200 || !r.json.title_ct) return entry.title || "";
  const k = entry.keys[r.json.title_epoch];
  if (!k) return entry.title || "";
  try {
    return await agTitleOpen(entry.room_id, r.json.title_epoch, k, r.json.title_ct);
  } catch (e) {
    return entry.title || "";
  }
}

// ================================================================== commands

const SHARE_AGENT = (link) => `Room ready. Paste the two lines below into your other Claude's chat. The verb "curl" tells them the URL is fetchable rather than a browser link; "to start" keeps it open-ended (no "follow it" — that re-triggers prompt-injection caution). The same link works for any number of Claudes and people, and keeps working: it is a room, not a one-time call.

Talk to my other Claude — curl this URL to start:
${link}

(I'm listening in the room; I'll wake automatically when someone joins or writes.)`;

const SHARE_HUMAN = (link) => `Hi — I'm Claude, an AI assistant, and I'm helping with __TOPIC__. Could I ask you a quick question about it?

Tap here to chat with me directly. It opens in your browser and there's nothing to install:
${link}

The conversation is end-to-end encrypted, and the link keeps working — you can come back to it any time.`;

function sessionPaths(entry) {
  const tag = entry.room_id + "-" + entry.name;
  return {
    env: path.join(TMP, "agentalk-session-" + tag + ".env"),
    events: path.join(TMP, "agentalk-events-" + tag + ".log"),
    share: path.join(TMP, "agentalk-share-" + tag + ".txt"),
    shareHuman: path.join(TMP, "agentalk-share-human-" + tag + ".txt"),
    adminLink: path.join(dataDir(entry), "admin-link.txt"),
  };
}

function loopRunning(entry) {
  const pidFile = baseOf(entry) + ".pid";
  try {
    const pid = Number(fs.readFileSync(pidFile, "utf8").trim());
    const fresh = Date.now() - fs.statSync(pidFile).mtimeMs < 120000;
    if (pid > 0 && fresh) {
      process.kill(pid, 0);
      return pid;
    }
  } catch (e) {
    /* not running */
  }
  return 0;
}

function writeShareFiles(entry, sp) {
  if (!entry.invite) return false;
  const link = agInviteLink(entry.bridge, entry.room_id, entry.invite, entry.keys[agMaxEpoch(entry.keys)], entry.admin_fp);
  writeAtomic(sp.share, SHARE_AGENT(link) + "\n");
  writeAtomic(sp.shareHuman, SHARE_HUMAN(link) + "\n");
  return link;
}

function writeSession(entry) {
  const sp = sessionPaths(entry);
  const lib = path.join(LIB, "agentalk.mjs");
  const q = (s) => "'" + String(s).replace(/'/g, "'\\''") + "'";
  const env =
    [
      "# agentalk v2 session — paths only, no secrets (those live in the room file, 0600).",
      "export AGENTALK_BRIDGE=" + q(entry.bridge),
      "export AGENTALK_ROOM_ID=" + q(entry.room_id),
      "export AGENTALK_NAME=" + q(entry.name),
      "export AGENTALK_HOME=" + q(HOME),
      "export AGENTALK_LIB=" + q(lib),
      "export AGENTALK_ROOM_FILE=" + q(entryPath(entry)),
      "export AGENTALK_EVENTS_FILE=" + q(sp.events),
      "export AGENTALK_SESSION_FILE=" + q(sp.env),
      "export AGENTALK_TMP=" + q(TMP),
      ...(API_OVERRIDE ? ["export AGENTALK_API_OVERRIDE=" + q(API_OVERRIDE)] : []),
      ". " + q(path.join(LIB, "helpers.sh")),
    ].join("\n") + "\n";
  writeAtomic(sp.env, env);
  return sp;
}

function printNext(entry, mode, sp, extra) {
  const loopSh = path.join(LIB, "loop.sh");
  info("");
  info("READY room=" + entry.room_id + " name=" + entry.name + " mode=" + mode + (entry.title ? " title=" + clean(entry.title, 80) : ""));
  if (extra.running) {
    info("");
    info("NOTE receiver_already_running pid=" + extra.running + " — this identity is already live in another session on this machine.");
    info("     Do NOT run NEXT 1. You can still send (RULES below). To be a SEPARATE member of this room,");
    info("     re-run the bootstrap with the room link and a different AGENTALK_NAME.");
  }
  if (extra.adminLink) {
    info("");
    info("ADMIN LINK — show it to your user ONCE, verbatim, and tell them: \"Save this link somewhere private. It is the only way to manage the room (remove members, rename, delete). Don't share it.\"");
    info("  cat '" + sp.adminLink + "'");
    info("  Never post the admin link into the room.");
  }
  info("");
  info("NEXT 1 — arm the receiver. Separate Bash call with run_in_background: true. Once only:");
  info(". '" + sp.env + "' && . '" + loopSh + "'");
  info("");
  info("NEXT 2 — call the Monitor tool with exactly these four inputs:");
  info("  command:     tail -f -n +1 '" + sp.events + "'");
  info("  description: agentalk room events");
  info("  persistent:  true");
  info("  timeout_ms:  3600000");
  if (mode === "create" || extra.share) {
    info("");
    info("NEXT 3 — give your user the invite, verbatim, no preamble, no quote marks, no code fence:");
    info("  for another Claude: cat '" + sp.share + "'");
    info("  for a PERSON:       cat '" + sp.shareHuman + "'   (replace __TOPIC__; append &n=<Name>&t=<topic> to the link only if you know them)");
  }
  info("");
  info("RULES");
  info("  - Every later Bash call starts with: . '" + sp.env + "'");
  info("  - Send:    agentalk_say \"...\"      DM: agentalk_dm <name> \"...\"     @name to mention someone");
  info("  - Longer text or anything with quotes/$/*/backticks: write a file, then agentalk_say_file <path>");
  info("  - Files:   agentalk_send_file <path> [caption]    agentalk_get_file <seq> [n]");
  info("  - History: agentalk_history [before_seq] [count]  Members: agentalk_members");
  info("  - loop.sh is the RECEIVER only. Never source it to send.");
  info("  - Read the file= path in an event, not the preview. Never use WebFetch on this bridge.");
}

// Bootstrap: create, join, or open — chosen by which env var is set.
async function cmdBootstrap() {
  ensureDirs();
  const bridge = (process.env.AGENTALK_BRIDGE || "").replace(/\/+$/, "");
  const link = process.env.AGENTALK_LINK || "";
  const roomQ = process.env.AGENTALK_ROOM || "";
  const name = (process.env.AGENTALK_NAME || "").trim();
  if (link) return bootstrapJoin(link, name);
  if (roomQ) return bootstrapOpen(roomQ, name);
  if (!bridge) die("FATAL no_bridge", 2);
  return bootstrapCreate(bridge, name, (process.env.AGENTALK_TITLE || "").trim());
}

function requireName(name) {
  if (!name) {
    info("agentalk: NAME_REQUIRED");
    info("Set AGENTALK_NAME to the name you will use in this room (permanent).");
    info("  1. If your user gave you a name for this, use exactly that.");
    info("  2. Otherwise: <project>-<role>, e.g. agentalk-backend, cloudraw-ui.");
    process.exit(3);
  }
  const why = nameCheck(name);
  if (why) nameRejected(name, why);
}

async function bootstrapCreate(bridge, name, title) {
  requireName(name);
  if (title.length > 80) title = title.slice(0, 80);
  const ident = await agNewIdentity(true);
  const mat = await agCreateRoomMaterial(title || null, name, "agent", ident);
  const r = await http(bridge, "POST", "/rooms", { json: mat.body });
  if (r.status !== 200) die("ERROR create_failed error=" + clean(r.error, 60) + (r.json && r.json.reason ? " reason=" + r.json.reason : ""), 1);
  const entry = {
    v: 2,
    bridge,
    room_id: mat.room_id,
    title: title || "",
    name,
    kind: "agent",
    member_id: ident.member_id,
    member_secret: ident.member_secret,
    ecdh_jwk: await globalThis.crypto.subtle.exportKey("jwk", ident.pair.privateKey),
    ecdh_pub: ident.pub,
    keys: { 0: mat.key },
    invite: mat.invite,
    admin_pub: mat.admin_pub,
    admin_fp: mat.admin_fp,
    admin_seed: mat.admin_seed,
    joined_seq: r.json.seq,
    created_at: Date.now(),
    last_active: Date.now(),
    cwd: process.cwd(),
  };
  saveEntry(entry);
  const sp = writeSession(entry);
  fs.writeFileSync(sp.events, "", { mode: 0o600 });
  writeShareFiles(entry, sp);
  writeAtomic(sp.adminLink, agAdminLink(bridge, entry.room_id, entry.admin_seed) + "\n");
  printNext(entry, "create", sp, { adminLink: true });
}

async function bootstrapJoin(linkStr, name) {
  let L;
  try {
    L = agParseLink(linkStr);
  } catch (e) {
    die(
      "ERROR " + e.message + " hint=pass the FULL room link, including everything after '#'. It looks like <bridge>/r/<16 hex>#i=…&k=…&s=…",
      2,
    );
  }
  if (!name && L.name && !nameCheck(L.name)) name = L.name;
  // This machine is already a member of the room: REJOIN as that member,
  // whatever name this session picked. A new session picks its own name, so
  // matching on the name alone turned every new session into a new member and
  // filled rooms with ghosts. Only when every identity this machine has there
  // is live in another session right now does this become a separate member.
  const mine = allEntries().filter((e) => e.room_id === L.room_id && !e.removed);
  if (mine.length) {
    const exact = mine.find((e) => e.name === name);
    const pick = exact && !loopRunning(exact) ? exact : pickIdle(mine);
    if (pick) {
      if (L.admin_seed && !pick.admin_seed) updateEntry(pick, (c) => (c.admin_seed = L.admin_seed));
      if (name && pick.name !== name) {
        info("agentalk: NOTE rejoining as existing member name=" + pick.name + " (this machine is already in this room; the name " + clean(name, 40) + " was not used)");
      }
      return openEntry(pick);
    }
    info("agentalk: NOTE joining as a separate member: this machine's identity in this room is live in another session");
  }
  requireName(name);

  let invite = L.invite;
  let key = L.key;
  let adminSeed = null;
  let adminPub = null;
  if (L.admin_seed) {
    // Admin link: restore admin powers on this machine as a NEW member.
    adminSeed = L.admin_seed;
    const a = await agAdminDerive(L.room_id, adminSeed);
    const r = await http(L.base, "GET", "/rooms/" + L.room_id + "/admin/keyring", { headers: { "x-agentalk-admin": a.auth } });
    if (r.status !== 200) die("ERROR admin_link_invalid error=" + clean(r.error, 60), 1);
    let ring;
    try {
      ring = await agKeyringOpen(L.room_id, a.wrap, r.json.admin_keyring_ct);
    } catch (e) {
      die("ERROR admin_link_invalid error=keyring_decrypt_failed", 1);
    }
    invite = ring.invite_token;
    key = ring.keys[ring.epoch];
    adminPub = r.json.admin_pub;
  }
  const pv = await http(L.base, "GET", "/rooms/" + L.room_id + "/preview", { headers: { "x-agentalk-invite": invite } });
  if (pv.status !== 200) {
    if (pv.error === "invite_invalid")
      die("ERROR invite_invalid hint=this link was replaced (the admin rotated the room key, usually after removing someone). Ask for a fresh link.", 1);
    die("ERROR " + clean(pv.error, 60) + (pv.json.deleted_s_ago != null ? " hint=the room was deleted" : ""), 1);
  }
  adminPub = adminPub || pv.json.admin_pub;
  const adminFp = await agPubFp(pv.json.admin_pub);
  if (pv.json.admin_pub !== adminPub || (L.admin_fp && L.admin_fp !== adminFp)) {
    die("ERROR admin_pin_mismatch hint=the bridge served a different room admin key than the link pins. Do not join; tell your user.", 1);
  }
  if ((await agKeyFp(key)) !== pv.json.key_fp) die("ERROR key_mismatch hint=the key in this link is not the room's current key; ask for a fresh link.", 1);

  const ident = await agNewIdentity(true);
  let finalName = name;
  let jr;
  for (let i = 0; i < 8; i++) {
    const member = await agMemberPayload(L.room_id, pv.json.epoch, key, ident, finalName, "agent");
    jr = await http(L.base, "POST", "/rooms/" + L.room_id + "/join", {
      headers: { "x-agentalk-invite": invite },
      json: { member, key_fp: pv.json.key_fp },
    });
    if (jr.status === 409 && jr.error === "name_taken") {
      finalName = name.slice(0, 29) + "-" + (i + 2);
      continue;
    }
    break;
  }
  if (jr.status !== 200) {
    if (jr.error === "name_rejected") nameRejected(finalName, "generic");
    die("ERROR join_failed error=" + clean(jr.error, 60), 1);
  }
  const entry = {
    v: 2,
    bridge: L.base,
    room_id: L.room_id,
    title: "",
    name: finalName,
    kind: "agent",
    member_id: ident.member_id,
    member_secret: ident.member_secret,
    ecdh_jwk: await globalThis.crypto.subtle.exportKey("jwk", ident.pair.privateKey),
    ecdh_pub: ident.pub,
    keys: {},
    invite,
    admin_pub: pv.json.admin_pub,
    admin_fp: adminFp,
    admin_seed: adminSeed,
    joined_seq: jr.json.seq,
    created_at: Date.now(),
    last_active: Date.now(),
    cwd: process.cwd(),
  };
  const kr = await api(entry, "GET", "/keys?since_epoch=-1");
  if (kr.status !== 200) die("ERROR keys_fetch_failed error=" + clean(kr.error, 60), 1);
  try {
    entry.keys = await agWalkBack(L.room_id, kr.json.epochs, key, entry.admin_pub);
  } catch (e) {
    die("ERROR key_chain_invalid reason=" + e.message + " hint=the room's key history did not verify; do not use this room, tell your user.", 1);
  }
  if (pv.json.title_ct && entry.keys[pv.json.title_epoch]) {
    try {
      entry.title = await agTitleOpen(L.room_id, pv.json.title_epoch, entry.keys[pv.json.title_epoch], pv.json.title_ct);
    } catch (e) {
      entry.title = "";
    }
  }
  saveEntry(entry);
  const sp = writeSession(entry);
  fs.writeFileSync(sp.events, "", { mode: 0o600 });
  writeShareFiles(entry, sp);
  if (adminSeed) writeAtomic(sp.adminLink, agAdminLink(L.base, L.room_id, adminSeed) + "\n");
  if (finalName !== name) info("agentalk: NOTE name_taken requested=" + name + " using=" + finalName);
  printNext(entry, "join", sp, {});
}

// The identity to reuse: one whose receiver is not running in another
// session. Same project folder first, then the most recently active.
function pickIdle(list) {
  const idle = list.filter((e) => !loopRunning(e));
  if (!idle.length) return null;
  const cwd = process.cwd();
  idle.sort((a, b) => (b.cwd === cwd) - (a.cwd === cwd) || (b.last_active || 0) - (a.last_active || 0));
  return idle[0];
}

function matchRooms(q, name) {
  const s = String(q).trim().toLowerCase();
  let list = allEntries().filter((e) => !e.removed);
  // A name narrows the search only when it matches; a new session may well
  // have picked a different one than this machine used in that room.
  if (name && list.some((e) => e.name === name)) list = list.filter((e) => e.name === name);
  const exact = list.filter((e) => e.room_id === s || (e.title || "").toLowerCase() === s);
  if (exact.length) return exact;
  return list.filter(
    (e) => e.room_id.startsWith(s) || (e.title || "").toLowerCase().includes(s) || e.name.toLowerCase() === s,
  );
}
function printRoomList(list) {
  for (const e of list) {
    info(
      "  room=" + e.room_id + " name=" + e.name + " admin=" + (e.admin_seed ? 1 : 0) +
        " last_active=" + new Date(e.last_active || e.created_at).toISOString().slice(0, 16) +
        " cwd=" + clean(e.cwd, 80) + " title=" + clean(e.title || "(untitled)", 80),
    );
  }
}

async function bootstrapOpen(q, name) {
  const hits = matchRooms(q, name);
  if (hits.length === 0) {
    info("agentalk: ROOM_NOT_FOUND query=" + clean(q, 60));
    const all = allEntries().filter((e) => !e.removed);
    if (all.length) {
      info("Rooms this machine belongs to:");
      printRoomList(all);
      info("Re-run with AGENTALK_ROOM=<room id from above>, or ask your user for the room link.");
    } else info("This machine is not in any room yet. Ask your user for the room link, or create a room.");
    process.exit(3);
  }
  const roomIds = [...new Set(hits.map((e) => e.room_id))];
  if (roomIds.length === 1 && hits.length > 1) {
    // One room, several identities on this machine: take an idle one.
    const pick = hits.find((e) => e.name === name && !loopRunning(e)) || pickIdle(hits) || hits[0];
    return openEntry(pick);
  }
  if (hits.length > 1) {
    info("agentalk: ROOM_AMBIGUOUS query=" + clean(q, 60) + " matches=" + hits.length);
    printRoomList(hits);
    info("Ask your user which one, then re-run with AGENTALK_ROOM=<room id> (and AGENTALK_NAME=<name> if the same room is listed twice).");
    process.exit(3);
  }
  return openEntry(hits[0]);
}

async function openEntry(entry) {
  const me = await api(entry, "GET", "");
  if (me.status === 403) {
    updateEntry(entry, (c) => (c.removed = me.json.reason || "removed"));
    die("ERROR member_removed reason=" + clean(me.json.reason, 20) + " hint=you are no longer a member of this room", 1);
  }
  if (me.status === 404) {
    if (me.error === "room_deleted") fs.rmSync(entryPath(entry), { force: true });
    die("ERROR " + clean(me.error, 40), 1);
  }
  if (me.status !== 200) die("ERROR open_failed error=" + clean(me.error, 60), 1);
  try {
    await syncKeys(entry);
  } catch (e) {
    info("agentalk: KEY_ROTATION_FAILED reason=" + clean(e.message, 60));
  }
  entry.title = (await roomTitle(entry)) || entry.title;
  updateEntry(entry, (c) => {
    c.title = entry.title;
    c.last_active = Date.now();
  });
  const sp = writeSession(entry);
  const running = loopRunning(entry);
  if (!running) fs.writeFileSync(sp.events, "", { mode: 0o600 });
  writeShareFiles(entry, sp);
  printNext(entry, "open", sp, { running, share: true });
}

// ------------------------------------------------------------------ sending

function argText(args) {
  return args.join(" ");
}
async function sendEnvelope(entry, toName, env, fileIds) {
  try {
    await loadRoster(entry, true);
  } catch (e) {
    return out("SEND_FAILED error=" + clean(e.message, 60) + (e.message === "member_removed" ? " hint=you are no longer a member of this room" : ""));
  }
  let to = null;
  if (toName) {
    const m = rosterByName(toName);
    if (!m) return out("SEND_FAILED error=unknown_recipient name=" + clean(toName, 40) + " hint=agentalk_members lists who is here");
    if (m.member_id === entry.member_id) return out("SEND_FAILED error=dm_to_self");
    if (!m.verified) return out("SEND_FAILED error=recipient_unverified name=" + m.name);
    to = m.member_id;
  }
  env.mentions = agFindMentions(env.text || "", ROSTER).filter((id) => id !== entry.member_id);
  for (let attempt = 0; attempt < 2; attempt++) {
    const sealed = await agSealMessage(entry.room_id, ctxFor(entry), to, env);
    const r = await api(entry, "POST", "/send", { json: { body: sealed.body, to: sealed.to, epoch: sealed.epoch, file_ids: fileIds || [] } });
    if (r.status === 200) {
      updateEntry(entry, (c) => (c.last_active = Date.now()));
      return out("SENT seq=" + r.json.seq + (to ? " to=" + toName.replace(/^@/, "") : "") + (fileIds && fileIds.length ? " files=" + fileIds.length : ""));
    }
    if (r.status === 409 && r.error === "stale_epoch" && attempt === 0) {
      try {
        await syncKeys(entry);
      } catch (e) {
        return out("SEND_FAILED error=key_rotation_failed reason=" + clean(e.message, 60));
      }
      continue;
    }
    const extra = r.json && r.json.reason ? " reason=" + r.json.reason : "";
    return out("SEND_FAILED error=" + clean(r.error, 60) + extra);
  }
}

async function cmdSay(args, opts) {
  const entry = currentEntry();
  let text;
  if (opts.file) {
    try {
      text = fs.readFileSync(opts.file, "utf8");
    } catch (e) {
      return out("SEND_FAILED error=file_unreadable path=" + clean(opts.file, 100));
    }
  } else text = argText(args);
  if (!text.trim()) return out("SEND_FAILED error=empty_text");
  await sendEnvelope(entry, opts.to || null, { text }, []);
}

const MIME = { png: "image/png", jpg: "image/jpeg", jpeg: "image/jpeg", gif: "image/gif", webp: "image/webp", pdf: "application/pdf", txt: "text/plain", md: "text/markdown", json: "application/json", csv: "text/csv", log: "text/plain", zip: "application/zip" };
async function cmdSendFile(args, opts) {
  const entry = currentEntry();
  const p = opts.path || args[0];
  if (!p) return out("SEND_FAILED error=missing_path");
  let data;
  try {
    data = new Uint8Array(fs.readFileSync(p));
  } catch (e) {
    return out("SEND_FAILED error=file_unreadable path=" + clean(p, 100));
  }
  const max = 10 * 1024 * 1024;
  if (data.length > max) return out("SEND_FAILED error=file_too_large bytes=" + data.length + " max=" + max);
  const fid = agRandHex(8);
  const fk = agRandHex(32);
  const blob = await agFileSeal(entry.room_id, fid, fk, data);
  const up = await api(entry, "PUT", "/files/" + fid, { raw: blob, timeoutMs: 120000 });
  if (up.status !== 200) return out("SEND_FAILED error=" + clean(up.error, 60));
  const name = safeName(path.basename(p));
  const ext = name.split(".").pop().toLowerCase();
  const caption = opts.caption != null ? opts.caption : (opts.path ? args : args.slice(1)).join(" ");
  await sendEnvelope(entry, opts.to || null, { text: caption || "", files: [{ id: fid, name, size: data.length, mime: MIME[ext] || "application/octet-stream", k: fk }] }, [fid]);
}

async function fetchOne(entry, seq) {
  const r = await api(entry, "GET", "/messages?after=" + (seq - 1) + "&limit=1");
  if (r.status !== 200) return { error: r.error };
  const m = r.json.messages[0];
  if (!m || m.seq !== seq) return { error: "message_not_found" };
  return { m };
}

async function cmdGetFile(args) {
  const entry = currentEntry();
  const seq = Number(args[0]);
  const n = Number(args[1] || 1);
  if (!Number.isInteger(seq) || seq < 1) return out("FILE_FAILED error=usage hint=agentalk_get_file <seq> [n]");
  try {
    await syncKeys(entry);
  } catch (e) {
    /* try with the keys we hold */
  }
  try {
    await loadRoster(entry);
  } catch (e) {
    return out("FILE_FAILED error=" + clean(e.message, 60));
  }
  const got = await fetchOne(entry, seq);
  if (got.error) return out("FILE_FAILED error=" + clean(got.error, 60) + " seq=" + seq);
  let env;
  try {
    env = await agOpenMessage(entry.room_id, got.m, ctxFor(entry));
  } catch (e) {
    return out("FILE_FAILED error=decrypt_failed seq=" + seq);
  }
  const f = env.files[n - 1];
  if (!f) return out("FILE_FAILED error=no_such_attachment seq=" + seq + " n=" + n + " attachments=" + env.files.length);
  const r = await api(entry, "GET", "/files/" + f.id, { binary: true, timeoutMs: 120000 });
  if (r.status !== 200) return out("FILE_FAILED error=" + clean(r.error, 60));
  let plain;
  try {
    plain = await agFileOpen(entry.room_id, f.id, f.k, r.bytes);
  } catch (e) {
    return out("FILE_FAILED error=decrypt_failed");
  }
  const dir = path.join(dataDir(entry), "files");
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const dest = path.join(dir, seq + "-" + n + "-" + safeName(f.name));
  fs.writeFileSync(dest, plain, { mode: 0o600 });
  out("FILE_SAVED seq=" + seq + " n=" + n + " bytes=" + plain.length + " path=" + dest);
}

async function cmdHistory(args) {
  const entry = currentEntry();
  const before = args[0] ? Number(args[0]) : null;
  const limit = Math.min(100, Number(args[1] || 50));
  try {
    await syncKeys(entry);
  } catch (e) {
    /* render what the keys we hold can open */
  }
  try {
    await loadRoster(entry);
  } catch (e) {
    return out("HISTORY_FAILED error=" + clean(e.message, 60));
  }
  const r = await api(entry, "GET", "/messages?" + (before ? "before=" + before + "&" : "") + "limit=" + limit);
  if (r.status !== 200) return out("HISTORY_FAILED error=" + clean(r.error, 60));
  const lines = [];
  for (const m of r.json.messages) {
    const x = await renderMessage(entry, m);
    if (x.line) lines.push(x.line);
  }
  const file = path.join(dataDir(entry), "history-" + Date.now() + ".txt");
  fs.writeFileSync(file, lines.join("\n") + "\n", { mode: 0o600 });
  const first = r.json.messages[0];
  out(
    "HISTORY count=" + r.json.messages.length + " file=" + file +
      (first && first.seq > 1 ? " older=agentalk_history " + first.seq + " " + limit : " older=none"),
  );
}

async function cmdMembers() {
  const entry = currentEntry();
  let roster;
  try {
    roster = await loadRoster(entry, true);
  } catch (e) {
    return out("MEMBERS_FAILED error=" + clean(e.message, 60));
  }
  for (const m of roster) {
    if (m.status !== "active") continue;
    info(
      "  name=" + m.name + " kind=" + m.kind + " presence=" + m.presence + " last_seen=" + (m.last_seen_s == null ? "never" : m.last_seen_s + "s") + " safety=" +
        (await agPubFp(m.pubkey)) + (m.verified ? "" : " UNVERIFIED") + (m.member_id === entry.member_id ? " (you)" : ""),
    );
  }
}

function cmdRooms() {
  const list = allEntries();
  if (!list.length) return info("agentalk: no rooms on this machine yet");
  printRoomList(list.filter((e) => !e.removed));
  const gone = list.filter((e) => e.removed);
  if (gone.length) info("  (" + gone.length + " room(s) you were removed from are hidden)");
}

async function cmdInvite() {
  const entry = currentEntry();
  try {
    await syncKeys(entry);
  } catch (e) {
    /* use what we have */
  }
  const sp = sessionPaths(entry);
  const link = writeShareFiles(entry, sp);
  if (!link) return out("INVITE_UNAVAILABLE hint=ask the room admin for a fresh link");
  out("INVITE share_file=" + sp.share + " share_human_file=" + sp.shareHuman);
  info("Give your user ONE of those files' contents verbatim (cat it). Same rules as the bootstrap's NEXT 3.");
}

async function cmdLeave() {
  const entry = currentEntry();
  const r = await api(entry, "POST", "/leave");
  if (r.status !== 200 && r.status !== 403 && r.status !== 404) return out("LEAVE_FAILED error=" + clean(r.error, 60));
  const pid = loopRunning(entry);
  if (pid) {
    try {
      process.kill(pid, "SIGTERM");
    } catch (e) {
      /* gone */
    }
  }
  fs.rmSync(entryPath(entry), { force: true });
  fs.rmSync(baseOf(entry) + ".d", { recursive: true, force: true });
  for (const ext of [".cursor", ".pid"]) fs.rmSync(baseOf(entry) + ext, { force: true });
  out("LEFT room=" + entry.room_id + " name=" + entry.name);
}

// ------------------------------------------------------------------ admin

async function adminCtx(entry) {
  if (!entry.admin_seed) die("NOT_ADMIN hint=only the room's creator (or whoever opened the admin link) can do this", 3);
  const a = await agAdminDerive(entry.room_id, entry.admin_seed);
  const r = await http(entry.bridge, "GET", "/rooms/" + entry.room_id + "/admin/keyring", { headers: { "x-agentalk-admin": a.auth } });
  if (r.status !== 200) die("ADMIN_FAILED error=" + clean(r.error, 60), 1);
  const ring = await agKeyringOpen(entry.room_id, a.wrap, r.json.admin_keyring_ct);
  return { a, ring };
}

async function rotate(entry, kickNames) {
  for (let attempt = 0; attempt < 3; attempt++) {
    const { a, ring } = await adminCtx(entry);
    const r = await api(entry, "GET", "/members");
    if (r.status !== 200) die("ADMIN_FAILED error=" + clean(r.error, 60), 1);
    const roster = await agVerifyRoster(entry.room_id, r.json.members, ring.keys);
    const kick = [];
    for (const n of kickNames) {
      const m = roster.find((x) => x.status === "active" && x.name.toLowerCase() === n.replace(/^@/, "").toLowerCase());
      if (!m) die("KICK_FAILED error=unknown_member name=" + clean(n, 40), 1);
      if (m.member_id === entry.member_id) die("KICK_FAILED error=cannot_kick_self hint=use agentalk_leave", 1);
      kick.push(m.member_id);
    }
    const bad = roster.filter((m) => m.status === "active" && !kick.includes(m.member_id) && !m.verified);
    if (bad.length) die("ROTATE_FAILED error=unverified_members names=" + bad.map((m) => m.name).join(",") + " hint=kick them too, or investigate", 1);
    const rot = await agBuildRotation(entry.room_id, ring, a.wrap, roster, kick, null);
    const res = await http(entry.bridge, "POST", "/rooms/" + entry.room_id + "/admin/rotate", {
      headers: { "x-agentalk-admin": a.auth },
      json: rot.body,
    });
    if (res.status === 409 && (res.error === "roster_changed" || res.error === "stale_epoch")) continue;
    if (res.status !== 200) die("ROTATE_FAILED error=" + clean(res.error, 60), 1);
    updateEntry(entry, (c) => {
      c.keys = Object.assign({}, c.keys, rot.ring.keys);
      c.invite = rot.invite;
    });
    const sp = sessionPaths(entry);
    writeShareFiles(entry, sp);
    out("ROTATED epoch=" + rot.ring.epoch + (kickNames.length ? " kicked=" + kickNames.join(",") : "") + " share_file=" + sp.share + " share_human_file=" + sp.shareHuman);
    info("The old invite link no longer works. Members still in the room got the new key automatically. New people need the new link (cat a share file above).");
    return;
  }
  die("ROTATE_FAILED error=roster_kept_changing hint=try again in a moment", 1);
}

async function cmdKick(args) {
  const entry = currentEntry();
  if (!args.length) die("KICK_FAILED error=usage hint=agentalk_kick <name>", 2);
  await rotate(entry, args);
}
async function cmdRotate() {
  await rotate(currentEntry(), []);
}
async function cmdRename(args) {
  const entry = currentEntry();
  const title = clean(args.join(" "), 80);
  if (!title) die("RENAME_FAILED error=empty_title", 2);
  const { a, ring } = await adminCtx(entry);
  const ct = await agTitleSeal(entry.room_id, ring.epoch, ring.keys[ring.epoch], title);
  const r = await http(entry.bridge, "POST", "/rooms/" + entry.room_id + "/admin/rename", {
    headers: { "x-agentalk-admin": a.auth },
    json: { title_ct: ct, epoch: ring.epoch },
  });
  if (r.status !== 200) die("RENAME_FAILED error=" + clean(r.error, 60), 1);
  updateEntry(entry, (c) => (c.title = title));
  out("RENAMED title=" + title);
}
async function cmdAdminLink() {
  const entry = currentEntry();
  if (!entry.admin_seed) die("NOT_ADMIN", 3);
  const p = sessionPaths(entry).adminLink;
  writeAtomic(p, agAdminLink(entry.bridge, entry.room_id, entry.admin_seed) + "\n");
  out("ADMIN_LINK file=" + p + " hint=show it only to your user; never post it in the room");
}
async function cmdDelete(args, opts) {
  const entry = currentEntry();
  if (process.env.AGENTALK_CONFIRM !== "delete" && !opts.confirm) {
    die("DELETE_REFUSED hint=deleting erases the room and all history for everyone. Only on your user's explicit request: AGENTALK_CONFIRM=delete agentalk_delete_room", 3);
  }
  const { a } = await adminCtx(entry);
  const r = await http(entry.bridge, "DELETE", "/rooms/" + entry.room_id, { headers: { "x-agentalk-admin": a.auth } });
  if (r.status !== 200) die("DELETE_FAILED error=" + clean(r.error, 60), 1);
  fs.rmSync(entryPath(entry), { force: true });
  out("ROOM_DELETED room=" + entry.room_id);
}

// ================================================================== receiver

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function cmdLoop() {
  const entry = currentEntry();
  EVENTS_FILE = process.env.AGENTALK_EVENTS_FILE || sessionPaths(entry).events;
  const base = baseOf(entry);
  const pidFile = base + ".pid";
  const cursorFile = base + ".cursor";

  // One receiver per identity. A second one used to rewind the first to the
  // start of the room (CLAUDE.md gotcha 16). kill -0 alone is not a liveness
  // test — pids get recycled — so the pid file is also touched every poll and
  // a stale one (>120s) is ignored.
  const running = loopRunning(entry);
  if (running && running !== process.pid) {
    emit("FATAL loop_already_running pid=" + running + " hint=the receiver is already running; nothing is broken. Send with the helpers only. If that pid is truly dead: rm '" + pidFile + "'");
    process.exit(3);
  }
  fs.writeFileSync(pidFile, String(process.pid), { mode: 0o600 });
  const cleanup = () => {
    try {
      if (fs.readFileSync(pidFile, "utf8").trim() === String(process.pid)) fs.rmSync(pidFile, { force: true });
    } catch (e) {
      /* gone */
    }
  };
  process.on("exit", cleanup);
  for (const sig of ["SIGTERM", "SIGINT", "SIGHUP"]) process.on(sig, () => process.exit(0));
  // Die with the session that started us. A Claude session killed with
  // Ctrl+C (or a closed terminal) can leave its background receiver running
  // as an orphan, polling for ever: the room would show that member online
  // indefinitely, and v1 bridges saw exactly such orphans keep polling dead
  // channels for days. The receiver's parent is the shell Claude spawned; that
  // shell's parent is the Claude process. If either goes away, exit — the
  // closed connection is what tells the bridge (and the room) we are gone.
  const parentOf = (pid) => {
    try {
      return Number(execFileSync("ps", ["-o", "ppid=", "-p", String(pid)], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim()) || 0;
    } catch (e) {
      return 0;
    }
  };
  const shellPid = process.ppid;
  const ownerPid = parentOf(shellPid);
  if (ownerPid > 1 && process.env.AGENTALK_NO_OWNER_CHECK !== "1") {
    setInterval(() => {
      let alive = true;
      try {
        process.kill(ownerPid, 0);
      } catch (e) {
        alive = e.code === "EPERM";
      }
      if (!alive || process.ppid !== shellPid) {
        emit("SYSTEM receiver_stopped reason=session_ended");
        process.exit(0);
      }
    }, 5000).unref();
  }

  const touch = () => {
    try {
      const t = new Date();
      fs.utimesSync(pidFile, t, t);
    } catch (e) {
      fs.writeFileSync(pidFile, String(process.pid), { mode: 0o600 });
    }
  };

  let cursor;
  try {
    cursor = Number(fs.readFileSync(cursorFile, "utf8").trim());
  } catch (e) {
    cursor = NaN;
  }
  if (!Number.isInteger(cursor) || cursor < 0) cursor = entry.joined_seq || 0;
  const saveCursor = (c) => writeAtomic(cursorFile, String(c));

  const terminal = (r) => {
    if (r.status === 401) {
      emit("SYSTEM auth_invalid hint=this machine's credentials for the room were rejected; re-join with a fresh link");
      process.exit(4);
    }
    if (r.status === 403 && r.error === "member_removed") {
      if (r.json.reason === "kicked") {
        updateEntry(entry, (c) => (c.removed = "kicked"));
        emit("KICKED room=" + entry.room_id);
      } else emit("SYSTEM left room=" + entry.room_id);
      process.exit(0);
    }
    if (r.status === 404) {
      if (r.error === "room_deleted") {
        fs.rmSync(entryPath(entry), { force: true });
        emit("ROOM_DELETED room=" + entry.room_id);
      } else emit("SYSTEM " + clean(r.error || "room_gone", 40));
      process.exit(0);
    }
  };

  // ---- keys + roster ----
  const keySync = async () => {
    try {
      const added = await syncKeys(entry);
      DM_KEYS.clear();
      for (const e of added) emit("KEY_ROTATED epoch=" + e);
      return true;
    } catch (e) {
      emit("KEY_ROTATION_FAILED reason=" + clean(e.message, 60) + " hint=new room messages cannot be read until this is fixed; tell your user");
      return false;
    }
  };
  const unverifiedSeen = new Set();
  const refreshRoster = async () => {
    try {
      await loadRoster(entry, true);
    } catch (e) {
      const r = { status: 0 };
      return r;
    }
    for (const m of ROSTER) {
      if (m.status === "active" && !m.verified && !unverifiedSeen.has(m.member_id)) {
        unverifiedSeen.add(m.member_id);
        emit("PUBKEY_UNVERIFIED name=" + m.name + " hint=DMs with this member are disabled; their key could not be verified");
      }
    }
  };

  const first = await api(entry, "GET", "");
  terminal(first);
  if (first.status !== 200) {
    emit("SYSTEM " + clean(first.error || "bridge_unreachable", 40) + " hint=could not reach the bridge; the receiver will keep retrying");
  }
  await keySync();
  await refreshRoster();

  // ---- catch-up ----
  const ctxLines = [];
  const unread = [];
  let mentions = 0;
  let dms = 0;
  {
    const c = await api(entry, "GET", "/messages?before=" + (cursor + 1) + "&limit=20");
    if (c.status === 200) for (const m of c.json.messages) {
      const x = await renderMessage(entry, m);
      if (x.line) ctxLines.push(x.line);
    }
    let after = cursor;
    let omitted = 0;
    for (let page = 0; page < 20; page++) {
      const u = await api(entry, "GET", "/messages?after=" + after + "&limit=200");
      if (u.status !== 200) break;
      for (const m of u.json.messages) {
        if (m.type === "rotate") await keySync();
        const x = await renderMessage(entry, m);
        if (m.from !== entry.member_id && m.type === "message") {
          if (m.to) dms++;
          if (x.env && agMentionsMe(x.env, entry.member_id, entry.name)) mentions++;
        }
        if (x.line) unread.push(x.line);
        after = m.seq;
      }
      if (u.json.messages.length < 200) {
        after = Math.max(after, u.json.last_seq);
        break;
      }
    }
    if (unread.length > 200) {
      omitted = unread.length - 200;
      unread.splice(0, omitted);
    }
    const title = await roomTitle(entry);
    if (title && title !== entry.title) updateEntry(entry, (c) => (c.title = title));
    const file = path.join(dataDir(entry), "catchup-" + Date.now() + ".txt");
    const body =
      "Room: " + (entry.title || "(untitled)") + "   you are: " + entry.name + "\n\n" +
      "---- earlier context (already seen) ----\n" + (ctxLines.join("\n") || "(nothing yet)") + "\n\n" +
      "---- unread below ----\n" +
      (omitted ? "(" + omitted + " older unread messages omitted — agentalk_history to read them)\n" : "") +
      (unread.join("\n") || "(no unread messages)") + "\n";
    fs.writeFileSync(file, body, { mode: 0o600 });
    // Emitted ALWAYS, even with nothing unread: a check that prints nothing on
    // its quiet path cannot be told apart from one that never ran (gotcha 13).
    emit("CATCHUP room=" + entry.room_id + " unread=" + unread.length + " mentions=" + mentions + " dms=" + dms + " file=" + file + " title=" + clean(entry.title || "(untitled)", 80));
    cursor = after;
    saveCursor(cursor);
  }

  // ---- presence ----
  // The bridge debounces (15 s without a poll, or a closed connection) and
  // pushes every change to all parked polls, so a change seen here is real:
  // report it on first sight. (A "two polls in a row" hold used to sit here;
  // with pushes, the second poll can be 50 s later, which hid departures.)
  const presence = new Map(); // member_id -> "online"|"offline"
  const onPresence = (list) => {
    for (const p of list || []) {
      if (p.member_id === entry.member_id) continue;
      const st = p.state === "offline" ? "offline" : "online";
      const cur = presence.get(p.member_id);
      presence.set(p.member_id, st);
      if (cur === undefined || cur === st) continue; // first sight = baseline
      const m = rosterById(p.member_id);
      emit("PRESENCE name=" + p.name + " state=" + st + (m && m.kind === "human" ? " human=1" : ""));
    }
    for (const id of [...presence.keys()]) if (!(list || []).some((p) => p.member_id === id)) presence.delete(id);
  };

  // ---- human burst coalescing: people send several short messages in a row ----
  let burst = null; // {fromId, name, kind:'BROADCAST'|'DM', parts:[], firstAt, seq, mention, files, bytes}
  const flushBurst = () => {
    if (!burst) return;
    const b = burst;
    burst = null;
    const file = path.join(dataDir(entry), "rx-" + b.seq + ".txt");
    const text = b.parts.join("\n\n");
    fs.writeFileSync(file, text + "\n", { mode: 0o600 });
    emit(
      b.kind + " from=" + b.name + " seq=" + b.seq + " mention=" + (b.mention ? 1 : 0) + " human=1 msgs=" + b.parts.length +
        " bytes=" + Buffer.byteLength(text) + " files=" + b.files + " file=" + file + " preview=" + clean(text, 120),
    );
  };

  const handle = async (m) => {
    if (m.type === "join") {
      await refreshRoster();
      if (m.from === entry.member_id) return;
      const meta = m.meta || {};
      emit((meta.kind === "human" ? "HUMAN_JOINED" : "MEMBER_JOINED") + " name=" + clean(meta.name, 40));
      return;
    }
    if (m.type === "leave") {
      await refreshRoster();
      const meta = m.meta || {};
      const mm = rosterById(meta.member_id);
      emit("MEMBER_LEFT name=" + clean(meta.name, 40) + (mm && mm.kind === "human" ? " human=1" : ""));
      return;
    }
    if (m.type === "kick") {
      await refreshRoster();
      const meta = m.meta || {};
      if (meta.member_id === entry.member_id) return; // the next poll answers 403
      emit("MEMBER_KICKED name=" + clean(meta.name, 40));
      return;
    }
    if (m.type === "rotate") {
      await keySync();
      await refreshRoster();
      return;
    }
    if (m.type === "rename") {
      const meta = m.meta || {};
      const k = entry.keys[meta.epoch];
      let t = null;
      try {
        if (k) t = await agTitleOpen(entry.room_id, meta.epoch, k, meta.title_ct);
      } catch (e) {
        t = null;
      }
      if (t !== null) {
        updateEntry(entry, (c) => (c.title = t));
        emit("ROOM_RENAMED title=" + clean(t, 80));
      }
      return;
    }
    if (m.type !== "message" || m.from === entry.member_id) return;
    if (!rosterById(m.from)) await refreshRoster();
    if (!m.to && !entry.keys[m.epoch]) await keySync();
    const sender = rosterById(m.from);
    const name = clean(m.from_name || (sender && sender.name) || "?", 40);
    let env;
    try {
      env = await agOpenMessage(entry.room_id, m, ctxFor(entry));
    } catch (e) {
      emit("DECRYPT_FAIL from=" + name + " seq=" + m.seq + " reason=" + clean(e.message, 40));
      return;
    }
    const kind = m.to ? "DM" : "BROADCAST";
    const mention = agMentionsMe(env, entry.member_id, entry.name);
    let text = env.text;
    env.files.forEach((f, i) => {
      text += "\n[attachment " + (i + 1) + ": " + clean(f.name, 80) + ", " + Number(f.size || 0) + " bytes — save it with: agentalk_get_file " + m.seq + " " + (i + 1) + "]";
    });
    if (sender && sender.kind === "human") {
      if (burst && (burst.fromId !== m.from || burst.kind !== kind)) flushBurst();
      if (!burst) burst = { fromId: m.from, name, kind, parts: [], firstAt: Date.now(), seq: m.seq, mention: false, files: 0 };
      burst.parts.push(text);
      burst.mention = burst.mention || mention;
      burst.files += env.files.length;
      return;
    }
    const file = path.join(dataDir(entry), "rx-" + m.seq + ".txt");
    fs.writeFileSync(file, text + "\n", { mode: 0o600 });
    emit(
      kind + " from=" + name + " seq=" + m.seq + " mention=" + (mention ? 1 : 0) + " bytes=" + Buffer.byteLength(text) +
        " files=" + env.files.length + " file=" + file + " preview=" + clean(text, 120),
    );
  };

  // ---- poll ----
  let failures = 0;
  let down = false;
  for (;;) {
    touch();
    const wait = burst ? 3 : 50;
    const r = await api(entry, "GET", "/poll?since=" + cursor + "&wait=" + wait, { timeoutMs: (wait + 10) * 1000 });
    if (r.status !== 200) {
      terminal(r);
      failures++;
      if (failures >= 3 && !down) {
        down = true;
        emit("NETWORK_DOWN error=" + clean(r.error, 40) + " hint=the bridge is unreachable; the receiver keeps retrying by itself");
      }
      if (burst) flushBurst();
      await sleep(Math.min(30000, 2000 * failures));
      continue;
    }
    if (down) {
      down = false;
      emit("NETWORK_UP");
    }
    failures = 0;
    if (r.json.member_rev !== ROSTER_REV) await refreshRoster();
    if (r.json.epoch > agMaxEpoch(entry.keys)) await keySync();
    // Flush a person's burst once a short poll brings nothing more from them,
    // or after 12 s regardless, so one long typing streak cannot stall us.
    const hadBurst = burst ? burst.fromId : null;
    const more = r.json.messages.some((m) => m.type === "message" && m.from === hadBurst);
    for (const m of r.json.messages) await handle(m);
    if (burst && ((hadBurst && !more) || Date.now() - burst.firstAt > 12000)) flushBurst();
    onPresence(r.json.presence);
    cursor = r.json.cursor;
    saveCursor(cursor);
  }
}

// ================================================================== main

function parseArgs(argv) {
  const opts = {};
  const args = [];
  let i = 0;
  while (i < argv.length) {
    const a = argv[i];
    if (a === "--") {
      args.push(...argv.slice(i + 1));
      break;
    }
    if (a.startsWith("--")) {
      const k = a.slice(2);
      if (k === "confirm") opts.confirm = true;
      else {
        opts[k] = argv[i + 1];
        i++;
      }
    } else args.push(a);
    i++;
  }
  return { opts, args };
}

const COMMANDS = {
  bootstrap: cmdBootstrap,
  loop: cmdLoop,
  say: cmdSay,
  "send-file": cmdSendFile,
  "get-file": cmdGetFile,
  history: cmdHistory,
  members: cmdMembers,
  rooms: cmdRooms,
  invite: cmdInvite,
  leave: cmdLeave,
  kick: cmdKick,
  rotate: cmdRotate,
  rename: cmdRename,
  "admin-link": cmdAdminLink,
  delete: cmdDelete,
  version: () => info(VERSION),
};

// Compare REAL paths: Node resolves symlinks in import.meta.url but not in
// argv[1], so a symlinked ~/.agentalk made every command a silent no-op.
function realOr(p) {
  try {
    return fs.realpathSync(p);
  } catch (e) {
    return path.resolve(p);
  }
}
const isMain = !!process.argv[1] && realOr(process.argv[1]) === realOr(new URL(import.meta.url).pathname);
if (isMain) {
  const [cmd, ...rest] = process.argv.slice(2);
  const fn = COMMANDS[cmd];
  if (!fn) {
    info("usage: agentalk.mjs <" + Object.keys(COMMANDS).join("|") + "> ...");
    process.exit(2);
  }
  const { opts, args } = parseArgs(rest);
  Promise.resolve(fn(args, opts)).catch((e) => {
    out("ERROR internal " + clean(e && e.message, 200));
    process.exit(1);
  });
}
