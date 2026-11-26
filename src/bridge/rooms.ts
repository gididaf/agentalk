// Persistent rooms. SQLite holds the durable state; this class adds the
// in-memory parts that must not be durable: long-poll waiters, presence, and
// the per-member cursor high-water mark used for rewind detection.
//
// The server never sees a room key, a DM key, a title or a message body in
// plaintext. What it does see, by design: member names, who DMs whom, timing,
// sizes. Every credential it is handed is stored as a SHA-256 digest.
import { createHash, timingSafeEqual, createPublicKey, verify as cryptoVerify } from "node:crypto";
import { rmSync, mkdirSync, existsSync, unlinkSync } from "node:fs";
import { join } from "node:path";
import { type DB, tx } from "./db.js";

export const ROOM_RE = /^[0-9a-f]{16}$/;
export const MEMBER_RE = /^[0-9a-f]{16}$/;
export const SECRET_RE = /^[0-9a-f]{64}$/;
export const FILE_RE = /^[0-9a-f]{16}$/;
const FP_RE = /^[0-9a-f]{16}$/;
const HEX64_RE = /^[0-9a-f]{64}$/;
const B64_RE = /^[A-Za-z0-9+/]+={0,2}$/;
export const NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$/;
const AGENT_NAME_RE = /^[a-z0-9][a-z0-9._-]{2,31}$/;

// Mirrors AG_JUNK_NAMES in src/page/crypto-core.js. The client rejects these
// first, with a better explanation; the server enforces it so a hand-rolled
// client cannot bring `_tmp` back.
const JUNK_NAMES = new Set([
  "tmp", "_tmp", "temp", "api", "machine", "claude", "claude-code", "claudecode", "agent", "bot",
  "assistant", "ai", "llm", "localhost", "home", "root", "user", "users", "test", "tests", "src",
  "app", "server", "client", "workspace", "workspaces", "project", "projects", "code", "dev",
  "ubuntu", "admin", "mac", "macbook", "desktop", "laptop", "documents", "downloads", "untitled",
  "default", "main", "repo", "work", "scratch", "sandbox", "me", "myself", "peer", "member", "unknown",
  "anonymous", "guest", "node", "shell", "terminal", "bash", "zsh", "host", "vm", "box", "pc",
]);

export function nameProblem(name: unknown, kind: string): string | null {
  if (typeof name !== "string") return "missing";
  if (kind === "agent") {
    if (!AGENT_NAME_RE.test(name)) return "format";
    const bare = name.replace(/^[._-]+|[._-]+$/g, "").replace(/[-_.]?\d+$/, "");
    if (JUNK_NAMES.has(name) || JUNK_NAMES.has(bare)) return "generic";
    return null;
  }
  return NAME_RE.test(name) ? null : "format";
}

export interface RoomConfig {
  maxMembers: number;
  maxMessageBytes: number;
  maxFileBytes: number;
  maxRoomBytes: number;
  maxTotalBytes: number;
  pollTimeoutMs: number;
  onlineWindowMs: number;
  presenceTickMs: number;
  pageLimit: number;
}

export function loadRoomConfig(): RoomConfig {
  const n = (k: string, d: number) => Number(process.env[k] ?? d);
  return {
    maxMembers: n("RM_MAX_MEMBERS", 50),
    maxMessageBytes: n("RM_MAX_MESSAGE_BYTES", 64 * 1024),
    maxFileBytes: n("RM_MAX_FILE_BYTES", 10 * 1024 * 1024),
    maxRoomBytes: n("RM_MAX_ROOM_BYTES", 100 * 1024 * 1024),
    maxTotalBytes: n("DATA_MAX_BYTES", 5 * 1024 * 1024 * 1024),
    pollTimeoutMs: n("RM_POLL_TIMEOUT_MS", 50_000),
    // A receiver or browser tab re-polls immediately after every response, so
    // a member with no poll for this long has gone (session closed, tab shut,
    // machine asleep). A closed connection is noticed sooner, via its abort.
    onlineWindowMs: n("RM_ONLINE_WINDOW_MS", 15_000),
    presenceTickMs: n("RM_PRESENCE_TICK_MS", 5_000),
    pageLimit: 200,
  };
}

export interface Fail {
  fail: true;
  status: 400 | 401 | 403 | 404 | 409 | 413 | 507;
  error: string;
  extra?: Record<string, unknown>;
}
function fail(status: Fail["status"], error: string, extra?: Record<string, unknown>): Fail {
  return { fail: true, status, error, extra };
}
export function isFail(x: unknown): x is Fail {
  return typeof x === "object" && x !== null && (x as Fail).fail === true;
}

export function sha256hex(s: string): string {
  return createHash("sha256").update(s, "utf8").digest("hex");
}
function eqHash(a: string, b: string): boolean {
  const x = Buffer.from(a, "hex");
  const y = Buffer.from(b, "hex");
  return x.length === y.length && x.length > 0 && timingSafeEqual(x, y);
}
function isB64(s: unknown, maxLen: number): s is string {
  return typeof s === "string" && s.length > 0 && s.length <= maxLen && B64_RE.test(s);
}
function validPub(s: unknown): s is string {
  if (!isB64(s, 120)) return false;
  const raw = Buffer.from(s, "base64");
  return raw.length === 65 && raw[0] === 4;
}

// P-256 raw point -> KeyObject, for verifying the admin's rotation signature.
function ecPubKey(b64: string) {
  const raw = Buffer.from(b64, "base64");
  return createPublicKey({
    key: {
      kty: "EC",
      crv: "P-256",
      x: raw.subarray(1, 33).toString("base64url"),
      y: raw.subarray(33, 65).toString("base64url"),
    },
    format: "jwk",
  });
}

interface RoomRow {
  id: string;
  created_at: number;
  current_epoch: number;
  invite_hash: string;
  admin_hash: string;
  admin_pub: string;
  title_ct: string | null;
  title_epoch: number;
  admin_keyring_ct: string;
  last_seq: number;
  bytes_used: number;
  member_rev: number;
}
export interface MemberRow {
  id: string;
  room_id: string;
  name: string;
  secret_hash: string;
  kind: string;
  pubkey: string;
  pubkey_att: string;
  att_epoch: number;
  joined_at: number;
  last_seen_at: number;
  status: string;
  removed_at: number | null;
}
interface MsgRow {
  seq: number;
  type: string;
  from_member: string | null;
  to_member: string | null;
  epoch: number | null;
  body: string | null;
  created_at: number;
  from_name: string | null;
}
export interface WireMessage {
  seq: number;
  type: string;
  from: string | null;
  from_name: string | null;
  to: string | null;
  epoch: number | null;
  body?: string;
  meta?: Record<string, unknown>;
  ts: number;
}

interface Waiter {
  memberId: string;
  since: number;
  resolve: (r: PollResult | Fail) => void;
  timer: NodeJS.Timeout;
}
interface Live {
  lastPollAt: number;
  parked: number;
  gone: boolean; // its last poll's connection closed before resolving
  away: boolean;
  highWater: number;
  rewound: boolean;
  lastSeenWrite: number;
}
export interface PollResult {
  messages: WireMessage[];
  cursor: number;
  epoch: number;
  member_rev: number;
  presence: { member_id: string; name: string; state: string }[];
}
export interface CursorRewindEvent {
  roomId: string;
  memberId: string;
  name: string;
  since: number;
  highWater: number;
}

export class RoomStore {
  private waiters = new Map<string, Set<Waiter>>();
  private live = new Map<string, Live>(); // key: room|member
  private totalBytes = 0;
  private rewindListeners: ((e: CursorRewindEvent) => void)[] = [];
  private counters = {
    rooms_created: 0,
    messages_sent: 0,
    joins: 0,
    kicks: 0,
    rotations: 0,
    rooms_deleted: 0,
    files_uploaded: 0,
    cursor_rewinds: 0,
  };

  constructor(
    private readonly db: DB,
    private readonly dataDir: string,
    readonly cfg: RoomConfig,
  ) {
    const r = db.prepare("SELECT COALESCE(SUM(bytes_used),0) AS b FROM rooms").get() as { b: number };
    this.totalBytes = Number(r.b);
  }

  onCursorRewind(l: (e: CursorRewindEvent) => void) {
    this.rewindListeners.push(l);
  }

  // ---------------------------------------------------------------- lookups

  private room(id: string): RoomRow | Fail {
    if (!ROOM_RE.test(id)) return fail(404, "room_not_found");
    const r = this.db.prepare("SELECT * FROM rooms WHERE id = ?").get(id) as RoomRow | undefined;
    if (r) return r;
    const t = this.db.prepare("SELECT deleted_at FROM deleted_rooms WHERE id = ?").get(id) as
      | { deleted_at: number }
      | undefined;
    if (t) {
      return fail(404, "room_deleted", {
        deleted_s_ago: Math.max(0, Math.round((Date.now() - t.deleted_at) / 1000)),
      });
    }
    return fail(404, "room_not_found");
  }

  /** Authorization: Bearer <member_id>.<member_secret> */
  authMember(roomId: string, header: string | undefined): { room: RoomRow; member: MemberRow } | Fail {
    const room = this.room(roomId);
    if (isFail(room)) return room;
    const m = /^Bearer ([0-9a-f]{16})\.([0-9a-f]{64})$/.exec((header ?? "").trim());
    if (!m) return fail(401, "unauthorized");
    const member = this.db
      .prepare("SELECT * FROM members WHERE room_id = ? AND id = ?")
      .get(roomId, m[1]) as MemberRow | undefined;
    if (!member || !eqHash(member.secret_hash, sha256hex(m[2]))) return fail(401, "unauthorized");
    if (member.status !== "active") return fail(403, "member_removed", { reason: member.status });
    return { room, member };
  }

  private authInvite(roomId: string, token: string | undefined): RoomRow | Fail {
    const room = this.room(roomId);
    if (isFail(room)) return room;
    if (!token || !HEX64_RE.test(token) || !eqHash(room.invite_hash, sha256hex(token))) {
      return fail(401, "invite_invalid");
    }
    return room;
  }

  authAdmin(roomId: string, header: string | undefined): RoomRow | Fail {
    const room = this.room(roomId);
    if (isFail(room)) return room;
    if (!header || !HEX64_RE.test(header) || !eqHash(room.admin_hash, sha256hex(header))) {
      return fail(403, "not_admin");
    }
    return room;
  }

  // -------------------------------------------------------------- internals

  private liveOf(roomId: string, memberId: string): Live {
    const k = roomId + "|" + memberId;
    let l = this.live.get(k);
    if (!l) {
      l = { lastPollAt: 0, parked: 0, gone: false, away: false, highWater: -1, rewound: false, lastSeenWrite: 0 };
      this.live.set(k, l);
    }
    return l;
  }

  private touch(roomId: string, memberId: string) {
    const l = this.liveOf(roomId, memberId);
    const now = Date.now();
    if (now - l.lastSeenWrite > 30_000) {
      l.lastSeenWrite = now;
      this.db.prepare("UPDATE members SET last_seen_at = ? WHERE room_id = ? AND id = ?").run(now, roomId, memberId);
    }
  }

  presenceOf(roomId: string, m: { id: string; last_seen_at: number }): string {
    const l = this.live.get(roomId + "|" + m.id);
    const now = Date.now();
    // online/away = connected now (away = a person whose tab is hidden);
    // offline = no live connection. There is no "recently seen" middle state:
    // it made a closed session look present for ten minutes.
    if (!l) return "offline";
    if (l.parked > 0 || (!l.gone && now - l.lastPollAt < this.cfg.onlineWindowMs)) return l.away ? "away" : "online";
    return "offline";
  }

  private presenceList(roomId: string) {
    const rows = this.db
      .prepare("SELECT id, name, last_seen_at FROM members WHERE room_id = ? AND status = 'active' ORDER BY joined_at")
      .all(roomId) as { id: string; name: string; last_seen_at: number }[];
    const now = Date.now();
    return rows.map((r) => {
      const seen = Math.max(r.last_seen_at, this.live.get(roomId + "|" + r.id)?.lastPollAt ?? 0);
      return {
        member_id: r.id,
        name: r.name,
        state: this.presenceOf(roomId, r),
        last_seen_s: seen > 0 ? Math.max(0, Math.round((now - seen) / 1000)) : null,
      };
    });
  }

  // ---- presence push ----
  // Everyone's view of who is online must change when it changes, not when
  // their own long-poll happens to time out (up to 50 s later). So whenever a
  // room's presence picture differs from the last one sent, every parked poll
  // in that room is answered at once with the new picture.
  private lastPresence = new Map<string, string>();
  presenceTick(roomId: string) {
    const rows = this.db
      .prepare("SELECT id, last_seen_at FROM members WHERE room_id = ? AND status = 'active'")
      .all(roomId) as { id: string; last_seen_at: number }[];
    const key = rows.map((r) => r.id + ":" + this.presenceOf(roomId, r)).sort().join(",");
    const prev = this.lastPresence.get(roomId);
    this.lastPresence.set(roomId, key);
    if (prev === undefined || prev === key) return;
    const set = this.waiters.get(roomId);
    if (!set) return;
    for (const w of [...set]) {
      set.delete(w);
      clearTimeout(w.timer);
      const l = this.liveOf(roomId, w.memberId);
      l.parked--;
      l.lastPollAt = Date.now();
      w.resolve(this.pollResult(roomId, w.memberId, []));
    }
    this.waiters.delete(roomId);
  }
  startPresenceSweep() {
    const t = setInterval(() => {
      const now = Date.now();
      const rooms = new Set<string>();
      for (const [k, l] of this.live) {
        if (l.parked > 0 || now - l.lastPollAt < this.cfg.onlineWindowMs * 4) rooms.add(k.slice(0, 16));
      }
      for (const r of rooms) {
        try {
          this.presenceTick(r);
        } catch {
          /* room deleted mid-sweep */
        }
      }
    }, this.cfg.presenceTickMs);
    t.unref();
  }

  /** Append one row. Must run inside tx(). Returns the new seq, or null if over quota. */
  private appendTx(
    roomId: string,
    type: string,
    from: string | null,
    to: string | null,
    epoch: number | null,
    body: string | null,
    bytes: number,
  ): number | null {
    if (bytes > 0 && this.totalBytes + bytes > this.cfg.maxTotalBytes) return null;
    const r = this.db
      .prepare(
        "UPDATE rooms SET last_seq = last_seq + 1, bytes_used = bytes_used + ? WHERE id = ? AND bytes_used + ? <= ? RETURNING last_seq",
      )
      .get(bytes, roomId, bytes, bytes > 0 ? this.cfg.maxRoomBytes : Number.MAX_SAFE_INTEGER) as
      | { last_seq: number }
      | undefined;
    if (!r) return null;
    this.db
      .prepare(
        "INSERT INTO messages (room_id, seq, type, from_member, to_member, epoch, body, bytes, created_at) VALUES (?,?,?,?,?,?,?,?,?)",
      )
      .run(roomId, r.last_seq, type, from, to, epoch, body, bytes, Date.now());
    this.totalBytes += bytes;
    return r.last_seq;
  }

  private sys(roomId: string, type: string, from: string | null, meta: Record<string, unknown>) {
    this.appendTx(roomId, type, from, null, null, JSON.stringify(meta), 0);
  }

  private toWire(r: MsgRow): WireMessage {
    const w: WireMessage = {
      seq: r.seq,
      type: r.type,
      from: r.from_member,
      from_name: r.from_name,
      to: r.to_member,
      epoch: r.epoch,
      ts: r.created_at,
    };
    if (r.type === "message") w.body = r.body ?? "";
    else if (r.body) {
      try {
        w.meta = JSON.parse(r.body);
      } catch {
        w.meta = {};
      }
    }
    return w;
  }

  private visibleAfter(roomId: string, memberId: string, since: number, limit: number): WireMessage[] {
    const rows = this.db
      .prepare(
        `SELECT m.seq, m.type, m.from_member, m.to_member, m.epoch, m.body, m.created_at, mb.name AS from_name
         FROM messages m LEFT JOIN members mb ON mb.room_id = m.room_id AND mb.id = m.from_member
         WHERE m.room_id = ? AND m.seq > ? AND (m.to_member IS NULL OR m.to_member = ? OR m.from_member = ?)
         ORDER BY m.seq LIMIT ?`,
      )
      .all(roomId, since, memberId, memberId, limit) as unknown as MsgRow[];
    return rows.map((r) => this.toWire(r));
  }

  private wake(roomId: string) {
    const set = this.waiters.get(roomId);
    if (!set) return;
    for (const w of [...set]) {
      const msgs = this.visibleAfter(roomId, w.memberId, w.since, this.cfg.pageLimit);
      if (msgs.length === 0) continue; // e.g. another pair's DM: stay parked
      set.delete(w);
      clearTimeout(w.timer);
      const lw = this.liveOf(roomId, w.memberId);
      lw.parked--;
      lw.lastPollAt = Date.now();
      w.resolve(this.pollResult(roomId, w.memberId, msgs));
    }
    if (set.size === 0) this.waiters.delete(roomId);
  }

  /** Resolve parked polls of specific members (or all) with an error. */
  private evictWaiters(roomId: string, memberIds: Set<string> | null, err: Fail) {
    const set = this.waiters.get(roomId);
    if (!set) return;
    for (const w of [...set]) {
      if (memberIds && !memberIds.has(w.memberId)) continue;
      set.delete(w);
      clearTimeout(w.timer);
      this.liveOf(roomId, w.memberId).parked--;
      w.resolve(err);
    }
    if (set.size === 0) this.waiters.delete(roomId);
  }

  private pollResult(roomId: string, memberId: string, msgs: WireMessage[]): PollResult {
    const room = this.db.prepare("SELECT last_seq, current_epoch, member_rev FROM rooms WHERE id = ?").get(roomId) as
      | { last_seq: number; current_epoch: number; member_rev: number }
      | undefined;
    const full = msgs.length >= this.cfg.pageLimit;
    return {
      messages: msgs,
      cursor: full ? msgs[msgs.length - 1].seq : (room?.last_seq ?? 0),
      epoch: room?.current_epoch ?? 0,
      member_rev: room?.member_rev ?? 0,
      presence: this.presenceList(roomId),
    };
  }

  // ------------------------------------------------------------------ rooms

  createRoom(b: Record<string, any>, ipHash: string): { room_id: string; member_id: string; seq: number } | Fail {
    const m = b?.member ?? {};
    if (!ROOM_RE.test(b?.room_id ?? "")) return fail(400, "invalid_room_id");
    if (!HEX64_RE.test(b.invite_token ?? "")) return fail(400, "invalid_invite_token");
    if (!HEX64_RE.test(b.admin_auth ?? "")) return fail(400, "invalid_admin_auth");
    if (!validPub(b.admin_pub)) return fail(400, "invalid_admin_pub");
    if (!FP_RE.test(b.key_fp ?? "")) return fail(400, "invalid_key_fp");
    if (b.title_ct != null && !isB64(b.title_ct, 400)) return fail(400, "invalid_title");
    if (!isB64(b.admin_keyring_ct, 200_000)) return fail(400, "invalid_admin_keyring");
    const memberErr = this.validateMember(m);
    if (memberErr) return memberErr;
    if (Number(m.att_epoch ?? 0) !== 0) return fail(400, "invalid_att_epoch");
    if (this.totalBytes >= this.cfg.maxTotalBytes) return fail(507, "server_storage_full");
    const exists = this.db.prepare("SELECT 1 FROM rooms WHERE id = ? UNION SELECT 1 FROM deleted_rooms WHERE id = ?").get(b.room_id, b.room_id);
    if (exists) return fail(409, "room_id_taken");
    const now = Date.now();
    const seq = tx(this.db, () => {
      this.db
        .prepare(
          `INSERT INTO rooms (id, created_at, current_epoch, invite_hash, admin_hash, admin_pub, title_ct, title_epoch, admin_keyring_ct, creator_ip_hash)
           VALUES (?,?,0,?,?,?,?,0,?,?)`,
        )
        .run(b.room_id, now, sha256hex(b.invite_token), sha256hex(b.admin_auth), b.admin_pub, b.title_ct ?? null, b.admin_keyring_ct, ipHash);
      this.db
        .prepare("INSERT INTO epochs (room_id, epoch, key_fp, created_at) VALUES (?,0,?,?)")
        .run(b.room_id, b.key_fp, now);
      this.insertMember(b.room_id, m, 0, now);
      this.sys(b.room_id, "join", m.id, { member_id: m.id, name: m.name, kind: m.kind });
      this.sys(b.room_id, "created", m.id, {});
      return (this.db.prepare("SELECT last_seq FROM rooms WHERE id = ?").get(b.room_id) as { last_seq: number }).last_seq;
    });
    mkdirSync(join(this.dataDir, "files", b.room_id), { recursive: true, mode: 0o700 });
    this.counters.rooms_created++;
    return { room_id: b.room_id, member_id: m.id, seq };
  }

  private validateMember(m: Record<string, any>): Fail | null {
    if (!MEMBER_RE.test(m?.id ?? "")) return fail(400, "invalid_member_id");
    if (!SECRET_RE.test(m.secret ?? "")) return fail(400, "invalid_member_secret");
    if (m.kind !== "agent" && m.kind !== "human") return fail(400, "invalid_kind");
    const np = nameProblem(m.name, m.kind);
    if (np) return fail(400, np === "generic" ? "name_rejected" : "invalid_name", { reason: np });
    if (!validPub(m.pubkey)) return fail(400, "invalid_pubkey");
    if (!isB64(m.att, 400)) return fail(400, "invalid_attestation");
    return null;
  }

  private insertMember(roomId: string, m: Record<string, any>, attEpoch: number, now: number) {
    this.db
      .prepare(
        `INSERT INTO members (id, room_id, name, name_norm, secret_hash, kind, pubkey, pubkey_att, att_epoch, joined_at, last_seen_at, status)
         VALUES (?,?,?,?,?,?,?,?,?,?,?,'active')`,
      )
      .run(m.id, roomId, m.name, String(m.name).toLowerCase(), sha256hex(m.secret), m.kind, m.pubkey, m.att, attEpoch, now, 0);
    this.db.prepare("UPDATE rooms SET member_rev = member_rev + 1 WHERE id = ?").run(roomId);
  }

  preview(roomId: string, invite: string | undefined) {
    const room = this.authInvite(roomId, invite);
    if (isFail(room)) return room;
    const ep = this.db.prepare("SELECT key_fp FROM epochs WHERE room_id = ? AND epoch = ?").get(roomId, room.current_epoch) as {
      key_fp: string;
    };
    const members = this.db
      .prepare("SELECT name, kind FROM members WHERE room_id = ? AND status = 'active' ORDER BY joined_at")
      .all(roomId) as { name: string; kind: string }[];
    return {
      room_id: roomId,
      epoch: room.current_epoch,
      key_fp: ep.key_fp,
      admin_pub: room.admin_pub,
      title_ct: room.title_ct,
      title_epoch: room.title_epoch,
      members,
      max_members: this.cfg.maxMembers,
    };
  }

  join(roomId: string, invite: string | undefined, b: Record<string, any>) {
    const room = this.authInvite(roomId, invite);
    if (isFail(room)) return room;
    const m = b?.member ?? {};
    const memberErr = this.validateMember(m);
    if (memberErr) return memberErr;
    const ep = this.db.prepare("SELECT key_fp FROM epochs WHERE room_id = ? AND epoch = ?").get(roomId, room.current_epoch) as {
      key_fp: string;
    };
    // Deterministic, server-side: the key in the link either is the room's
    // current key or it is not. No roster heuristics (v1 gotcha 13).
    if (b.key_fp !== ep.key_fp) return fail(409, "key_mismatch", { epoch: room.current_epoch });
    if (Number(m.att_epoch) !== room.current_epoch) return fail(409, "stale_epoch", { current_epoch: room.current_epoch });
    const active = this.db.prepare("SELECT COUNT(*) AS n FROM members WHERE room_id = ? AND status = 'active'").get(roomId) as {
      n: number;
    };
    if (active.n >= this.cfg.maxMembers) return fail(409, "room_full", { max_members: this.cfg.maxMembers });
    const taken = this.db
      .prepare("SELECT 1 FROM members WHERE room_id = ? AND name_norm = ? AND status = 'active'")
      .get(roomId, String(m.name).toLowerCase());
    if (taken) return fail(409, "name_taken");
    const idTaken = this.db.prepare("SELECT 1 FROM members WHERE room_id = ? AND id = ?").get(roomId, m.id);
    if (idTaken) return fail(409, "member_id_taken");
    const now = Date.now();
    const seq = tx(this.db, () => {
      this.insertMember(roomId, m, room.current_epoch, now);
      this.sys(roomId, "join", m.id, { member_id: m.id, name: m.name, kind: m.kind });
      return (this.db.prepare("SELECT last_seq FROM rooms WHERE id = ?").get(roomId) as { last_seq: number }).last_seq;
    });
    this.counters.joins++;
    this.wake(roomId);
    return { member_id: m.id, name: m.name, epoch: room.current_epoch, seq };
  }

  members(roomId: string) {
    const rows = this.db
      .prepare(
        "SELECT id, name, kind, pubkey, pubkey_att, att_epoch, joined_at, last_seen_at, status FROM members WHERE room_id = ? ORDER BY joined_at",
      )
      .all(roomId) as unknown as MemberRow[];
    const room = this.db.prepare("SELECT member_rev, current_epoch, admin_pub FROM rooms WHERE id = ?").get(roomId) as {
      member_rev: number;
      current_epoch: number;
      admin_pub: string;
    };
    return {
      member_rev: room.member_rev,
      epoch: room.current_epoch,
      admin_pub: room.admin_pub,
      members: rows.map((r) => ({
        member_id: r.id,
        name: r.name,
        kind: r.kind,
        pubkey: r.pubkey,
        att: r.pubkey_att,
        att_epoch: r.att_epoch,
        status: r.status,
        presence: r.status === "active" ? this.presenceOf(roomId, r) : "offline",
        last_seen_s: (() => {
          const seen = Math.max(r.last_seen_at, this.live.get(roomId + "|" + r.id)?.lastPollAt ?? 0);
          return seen > 0 ? Math.max(0, Math.round((Date.now() - seen) / 1000)) : null;
        })(),
      })),
    };
  }

  info(roomId: string) {
    const room = this.room(roomId) as RoomRow;
    return {
      room_id: roomId,
      epoch: room.current_epoch,
      title_ct: room.title_ct,
      title_epoch: room.title_epoch,
      admin_pub: room.admin_pub,
      last_seq: room.last_seq,
      bytes_used: room.bytes_used,
      max_room_bytes: this.cfg.maxRoomBytes,
      member_rev: room.member_rev,
    };
  }

  // -------------------------------------------------------------- messaging

  async poll(
    roomId: string,
    member: MemberRow,
    since: number,
    away: boolean,
    waitMs?: number,
    signal?: AbortSignal,
  ): Promise<PollResult | Fail> {
    const l = this.liveOf(roomId, member.id);
    l.lastPollAt = Date.now();
    l.away = away;
    l.gone = false;
    this.touch(roomId, member.id);

    // Cursor-rewind detection, carried over from v1 (CLAUDE.md gotcha 16):
    // high-water mark plus a latch, so two loops sharing one identity collapse
    // to ONE event per episode instead of one per alternating request.
    if (since > l.highWater) {
      l.highWater = since;
      l.rewound = false;
    } else if (since < l.highWater && !l.rewound) {
      l.rewound = true;
      this.counters.cursor_rewinds++;
      for (const fn of this.rewindListeners) {
        fn({ roomId, memberId: member.id, name: member.name, since, highWater: l.highWater });
      }
    }

    const msgs = this.visibleAfter(roomId, member.id, since, this.cfg.pageLimit);
    if (msgs.length > 0) return this.pollResult(roomId, member.id, msgs);
    return new Promise((resolve) => {
      let set = this.waiters.get(roomId);
      if (!set) {
        set = new Set();
        this.waiters.set(roomId, set);
      }
      const w: Waiter = {
        memberId: member.id,
        since,
        resolve,
        timer: setTimeout(() => {
          set!.delete(w);
          l.parked--;
          l.lastPollAt = Date.now();
          if (set!.size === 0) this.waiters.delete(roomId);
          resolve(this.pollResult(roomId, member.id, []));
        }, Math.min(this.cfg.pollTimeoutMs, waitMs ?? this.cfg.pollTimeoutMs)),
      };
      l.parked++;
      set.add(w);
      // The client went away mid-poll (session ended, tab closed, process
      // killed): drop the waiter now and tell the room, instead of waiting
      // out the hold and the online window.
      signal?.addEventListener(
        "abort",
        () => {
          if (!set!.has(w)) return;
          set!.delete(w);
          clearTimeout(w.timer);
          l.parked--;
          if (set!.size === 0) this.waiters.delete(roomId);
          w.resolve(this.pollResult(roomId, member.id, []));
          // Short grace: a client that re-polls right away (a browser tab
          // swapping its poll to change the away flag, a reconnect) must not
          // flicker offline for everyone.
          const abortedAt = Date.now();
          setTimeout(() => {
            if (l.parked > 0 || l.lastPollAt > abortedAt) return;
            l.gone = true;
            this.presenceTick(roomId);
          }, 1500).unref();
        },
        { once: true },
      );
      this.presenceTick(roomId);
    });
  }

  /** Messages strictly after `after`, ascending. Catch-up reads these: it is
   * NOT a poll, so it never feeds the rewind detector. */
  historyAfter(roomId: string, member: MemberRow, after: number, limit: number) {
    const lim = Math.max(1, Math.min(200, limit || 100));
    const last = this.db.prepare("SELECT last_seq FROM rooms WHERE id = ?").get(roomId) as { last_seq: number };
    return { messages: this.visibleAfter(roomId, member.id, after, lim), last_seq: last.last_seq };
  }

  history(roomId: string, member: MemberRow, before: number, limit: number) {
    const lim = Math.max(1, Math.min(100, limit || 50));
    const rows = this.db
      .prepare(
        `SELECT m.seq, m.type, m.from_member, m.to_member, m.epoch, m.body, m.created_at, mb.name AS from_name
         FROM messages m LEFT JOIN members mb ON mb.room_id = m.room_id AND mb.id = m.from_member
         WHERE m.room_id = ? AND m.seq < ? AND (m.to_member IS NULL OR m.to_member = ? OR m.from_member = ?)
         ORDER BY m.seq DESC LIMIT ?`,
      )
      .all(roomId, before, member.id, member.id, lim) as unknown as MsgRow[];
    const last = this.db.prepare("SELECT last_seq FROM rooms WHERE id = ?").get(roomId) as { last_seq: number };
    return { messages: rows.reverse().map((r) => this.toWire(r)), last_seq: last.last_seq };
  }

  send(roomId: string, member: MemberRow, b: Record<string, any>) {
    const room = this.room(roomId) as RoomRow;
    const to = b?.to ?? null;
    if (to !== null && !MEMBER_RE.test(to)) return fail(400, "invalid_to");
    if (typeof b?.body !== "string" || !isB64(b.body, Number.MAX_SAFE_INTEGER)) return fail(400, "invalid_body");
    if (b.body.length > Math.ceil((this.cfg.maxMessageBytes * 4) / 3) + 64) {
      return fail(413, "message_too_large", { max_bytes: this.cfg.maxMessageBytes });
    }
    // Room messages carry an epoch, and only the current one is accepted: that
    // single rule resolves every rotation race (a sender holding the old key is
    // told to refetch keys and retry) and is why a kicked member's key is
    // useless the moment rotation commits. DMs use pair keys, so no epoch.
    let epoch: number | null = null;
    if (to === null) {
      epoch = Number(b.epoch);
      if (!Number.isInteger(epoch) || epoch !== room.current_epoch) {
        return fail(409, "stale_epoch", { current_epoch: room.current_epoch });
      }
    } else {
      if (to === member.id) return fail(400, "dm_to_self");
      const peer = this.db.prepare("SELECT status FROM members WHERE room_id = ? AND id = ?").get(roomId, to) as
        | { status: string }
        | undefined;
      if (!peer || peer.status !== "active") return fail(404, "recipient_not_found");
    }
    const fileIds: string[] = Array.isArray(b.file_ids) ? b.file_ids : [];
    if (fileIds.length > 10 || fileIds.some((f) => typeof f !== "string" || !FILE_RE.test(f))) {
      return fail(400, "invalid_file_ids");
    }
    const bytes = b.body.length;
    const res = tx(this.db, () => {
      for (const f of fileIds) {
        const row = this.db
          .prepare("SELECT uploader, message_seq FROM files WHERE room_id = ? AND id = ?")
          .get(roomId, f) as { uploader: string; message_seq: number | null } | undefined;
        if (!row || row.uploader !== member.id || row.message_seq !== null) return fail(400, "file_not_attachable", { file_id: f });
      }
      const seq = this.appendTx(roomId, "message", member.id, to, epoch, b.body, bytes);
      if (seq === null) {
        return this.totalBytes + bytes > this.cfg.maxTotalBytes
          ? fail(507, "server_storage_full")
          : fail(507, "room_storage_full", { max_room_bytes: this.cfg.maxRoomBytes });
      }
      for (const f of fileIds) {
        this.db.prepare("UPDATE files SET message_seq = ? WHERE room_id = ? AND id = ?").run(seq, roomId, f);
      }
      return { seq };
    });
    if (isFail(res)) return res;
    this.touch(roomId, member.id);
    this.counters.messages_sent++;
    this.wake(roomId);
    return res;
  }

  leave(roomId: string, member: MemberRow) {
    tx(this.db, () => {
      this.db
        .prepare("UPDATE members SET status = 'left', removed_at = ? WHERE room_id = ? AND id = ?")
        .run(Date.now(), roomId, member.id);
      this.db.prepare("UPDATE rooms SET member_rev = member_rev + 1 WHERE id = ?").run(roomId);
      this.sys(roomId, "leave", member.id, { member_id: member.id, name: member.name });
    });
    this.evictWaiters(roomId, new Set([member.id]), fail(403, "member_removed", { reason: "left" }));
    this.wake(roomId);
    return { ok: true };
  }

  keys(roomId: string, member: MemberRow, sinceEpoch: number) {
    const epochs = this.db
      .prepare(
        "SELECT epoch, key_fp, commit_mac, prev_wrap, admin_sig, invite_ct FROM epochs WHERE room_id = ? AND epoch > ? ORDER BY epoch",
      )
      .all(roomId, sinceEpoch) as {
      epoch: number;
      key_fp: string;
      commit_mac: string | null;
      prev_wrap: string | null;
      admin_sig: string | null;
      invite_ct: string | null;
    }[];
    const bundles = this.db
      .prepare("SELECT epoch, eph_pub, ct FROM key_bundles WHERE room_id = ? AND member_id = ? AND epoch > ? ORDER BY epoch")
      .all(roomId, member.id, sinceEpoch) as { epoch: number; eph_pub: string; ct: string }[];
    const room = this.db.prepare("SELECT current_epoch, admin_pub FROM rooms WHERE id = ?").get(roomId) as {
      current_epoch: number;
      admin_pub: string;
    };
    return {
      current_epoch: room.current_epoch,
      admin_pub: room.admin_pub,
      epochs: epochs.map((e) => ({
        epoch: e.epoch,
        key_fp: e.key_fp,
        commit: e.commit_mac,
        prev_wrap: e.prev_wrap,
        admin_sig: e.admin_sig,
        invite_ct: e.invite_ct,
      })),
      bundles,
    };
  }

  // ------------------------------------------------------------------ files

  reserveFile(roomId: string, member: MemberRow, fileId: string, size: number): { ok: true } | Fail {
    if (!FILE_RE.test(fileId)) return fail(400, "invalid_file_id");
    if (!Number.isInteger(size) || size < 29) return fail(400, "invalid_size");
    if (size > this.cfg.maxFileBytes + 28) return fail(413, "file_too_large", { max_bytes: this.cfg.maxFileBytes });
    return tx(this.db, () => {
      const exists = this.db.prepare("SELECT 1 FROM files WHERE room_id = ? AND id = ?").get(roomId, fileId);
      if (exists) return fail(409, "file_id_taken");
      if (this.totalBytes + size > this.cfg.maxTotalBytes) return fail(507, "server_storage_full");
      const r = this.db
        .prepare("UPDATE rooms SET bytes_used = bytes_used + ? WHERE id = ? AND bytes_used + ? <= ? RETURNING bytes_used")
        .get(size, roomId, size, this.cfg.maxRoomBytes);
      if (!r) return fail(507, "room_storage_full", { max_room_bytes: this.cfg.maxRoomBytes });
      this.db
        .prepare("INSERT INTO files (room_id, id, uploader, size, created_at) VALUES (?,?,?,?,?)")
        .run(roomId, fileId, member.id, size, Date.now());
      this.totalBytes += size;
      return { ok: true as const };
    });
  }

  releaseFile(roomId: string, fileId: string) {
    tx(this.db, () => {
      const row = this.db.prepare("SELECT size FROM files WHERE room_id = ? AND id = ?").get(roomId, fileId) as
        | { size: number }
        | undefined;
      if (!row) return;
      this.db.prepare("DELETE FROM files WHERE room_id = ? AND id = ?").run(roomId, fileId);
      this.db.prepare("UPDATE rooms SET bytes_used = MAX(0, bytes_used - ?) WHERE id = ?").run(row.size, roomId);
      this.totalBytes = Math.max(0, this.totalBytes - row.size);
    });
    try {
      unlinkSync(this.filePath(roomId, fileId));
    } catch {
      /* already gone */
    }
  }

  filePath(roomId: string, fileId: string) {
    return join(this.dataDir, "files", roomId, fileId + ".bin");
  }

  fileDir(roomId: string) {
    return join(this.dataDir, "files", roomId);
  }

  fileForDownload(roomId: string, member: MemberRow, fileId: string): { path: string; size: number } | Fail {
    if (!FILE_RE.test(fileId)) return fail(404, "file_not_found");
    const row = this.db
      .prepare(
        `SELECT f.size, f.message_seq, f.uploader, m.to_member, m.from_member FROM files f
         LEFT JOIN messages m ON m.room_id = f.room_id AND m.seq = f.message_seq
         WHERE f.room_id = ? AND f.id = ?`,
      )
      .get(roomId, fileId) as
      | { size: number; message_seq: number | null; uploader: string; to_member: string | null; from_member: string | null }
      | undefined;
    if (!row) return fail(404, "file_not_found");
    if (row.message_seq === null) {
      if (row.uploader !== member.id) return fail(404, "file_not_found");
    } else if (row.to_member !== null && row.to_member !== member.id && row.from_member !== member.id) {
      // A DM attachment: only the two parties may fetch even the ciphertext.
      return fail(403, "not_a_party");
    }
    const p = this.filePath(roomId, fileId);
    if (!existsSync(p)) return fail(404, "file_not_found");
    return { path: p, size: row.size };
  }

  gcOrphanFiles(maxAgeMs = 3_600_000) {
    const rows = this.db
      .prepare("SELECT room_id, id FROM files WHERE message_seq IS NULL AND created_at < ?")
      .all(Date.now() - maxAgeMs) as { room_id: string; id: string }[];
    for (const r of rows) this.releaseFile(r.room_id, r.id);
    return rows.length;
  }

  // ------------------------------------------------------------------ admin

  rotate(roomId: string, room: RoomRow, b: Record<string, any>) {
    const epoch = Number(b?.epoch);
    if (epoch !== room.current_epoch + 1) return fail(409, "stale_epoch", { current_epoch: room.current_epoch });
    if (!FP_RE.test(b.key_fp ?? "")) return fail(400, "invalid_key_fp");
    if (!/^[0-9a-f]{64}$/.test(b.commit ?? "")) return fail(400, "invalid_commit");
    if (!isB64(b.prev_wrap, 200)) return fail(400, "invalid_prev_wrap");
    if (!isB64(b.admin_sig, 200)) return fail(400, "invalid_admin_sig");
    if (!isB64(b.invite_ct, 200)) return fail(400, "invalid_invite_ct");
    if (!HEX64_RE.test(b.invite_token ?? "")) return fail(400, "invalid_invite_token");
    if (!isB64(b.admin_keyring_ct, 200_000)) return fail(400, "invalid_admin_keyring");
    if (b.title_ct != null && !isB64(b.title_ct, 400)) return fail(400, "invalid_title");
    const kick: string[] = Array.isArray(b.kick) ? b.kick : [];
    if (kick.some((k) => typeof k !== "string" || !MEMBER_RE.test(k))) return fail(400, "invalid_kick");
    const bundles: { member_id: string; eph_pub: string; ct: string }[] = Array.isArray(b.bundles) ? b.bundles : [];
    for (const x of bundles) {
      if (!MEMBER_RE.test(x?.member_id ?? "") || !validPub(x.eph_pub) || !isB64(x.ct, 200)) return fail(400, "invalid_bundle");
    }
    // The server checks the admin signature too. Members verify it themselves
    // (they must not trust the server), but rejecting a bad one here means a
    // broken admin client fails loudly at the admin instead of at every member.
    const sigMsg = `agentalk/2|${roomId}|rotate-sig|${epoch}|${b.key_fp}|${b.commit}|${b.prev_wrap}`;
    let sigOk = false;
    try {
      sigOk = cryptoVerify("sha256", Buffer.from(sigMsg, "utf8"), { key: ecPubKey(room.admin_pub), dsaEncoding: "ieee-p1363" }, Buffer.from(b.admin_sig, "base64"));
    } catch {
      sigOk = false;
    }
    if (!sigOk) return fail(400, "bad_admin_signature");

    const kickSet = new Set(kick);
    const res = tx(this.db, () => {
      const active = this.db
        .prepare("SELECT id, name FROM members WHERE room_id = ? AND status = 'active'")
        .all(roomId) as { id: string; name: string }[];
      for (const k of kickSet) if (!active.some((a) => a.id === k)) return fail(409, "roster_changed", { reason: "kick_target_not_active" });
      const remaining = active.filter((a) => !kickSet.has(a.id)).map((a) => a.id).sort();
      const covered = [...new Set(bundles.map((x) => x.member_id))].sort();
      if (remaining.length !== covered.length || remaining.some((id, i) => id !== covered[i]) || bundles.length !== covered.length) {
        const rev = (this.db.prepare("SELECT member_rev FROM rooms WHERE id = ?").get(roomId) as { member_rev: number }).member_rev;
        return fail(409, "roster_changed", { member_rev: rev });
      }
      const now = Date.now();
      for (const k of kickSet) {
        const name = active.find((a) => a.id === k)!.name;
        this.db.prepare("UPDATE members SET status = 'kicked', removed_at = ? WHERE room_id = ? AND id = ?").run(now, roomId, k);
        this.sys(roomId, "kick", null, { member_id: k, name });
      }
      this.db
        .prepare("INSERT INTO epochs (room_id, epoch, key_fp, commit_mac, prev_wrap, admin_sig, invite_ct, created_at) VALUES (?,?,?,?,?,?,?,?)")
        .run(roomId, epoch, b.key_fp, b.commit, b.prev_wrap, b.admin_sig, b.invite_ct, now);
      for (const x of bundles) {
        this.db
          .prepare("INSERT INTO key_bundles (room_id, epoch, member_id, eph_pub, ct) VALUES (?,?,?,?,?)")
          .run(roomId, epoch, x.member_id, x.eph_pub, x.ct);
      }
      this.db
        .prepare(
          "UPDATE rooms SET current_epoch = ?, invite_hash = ?, admin_keyring_ct = ?, member_rev = member_rev + 1, title_ct = COALESCE(?, title_ct), title_epoch = CASE WHEN ? IS NULL THEN title_epoch ELSE ? END WHERE id = ?",
        )
        .run(epoch, sha256hex(b.invite_token), b.admin_keyring_ct, b.title_ct ?? null, b.title_ct ?? null, epoch, roomId);
      this.sys(roomId, "rotate", null, { epoch, kicked: kick.length });
      return { ok: true as const, epoch };
    });
    if (isFail(res)) return res;
    this.counters.rotations++;
    this.counters.kicks += kick.length;
    if (kickSet.size) this.evictWaiters(roomId, kickSet, fail(403, "member_removed", { reason: "kicked" }));
    this.wake(roomId);
    return res;
  }

  rename(roomId: string, room: RoomRow, b: Record<string, any>) {
    if (!isB64(b?.title_ct, 400)) return fail(400, "invalid_title");
    if (Number(b.epoch) !== room.current_epoch) return fail(409, "stale_epoch", { current_epoch: room.current_epoch });
    tx(this.db, () => {
      this.db.prepare("UPDATE rooms SET title_ct = ?, title_epoch = ? WHERE id = ?").run(b.title_ct, room.current_epoch, roomId);
      this.sys(roomId, "rename", null, { epoch: room.current_epoch, title_ct: b.title_ct });
    });
    this.wake(roomId);
    return { ok: true };
  }

  keyring(room: RoomRow) {
    return { admin_keyring_ct: room.admin_keyring_ct, epoch: room.current_epoch, admin_pub: room.admin_pub };
  }

  deleteRoom(roomId: string, room: RoomRow) {
    tx(this.db, () => {
      for (const t of ["messages", "members", "epochs", "key_bundles", "files"]) {
        this.db.prepare(`DELETE FROM ${t} WHERE room_id = ?`).run(roomId);
      }
      this.db.prepare("DELETE FROM rooms WHERE id = ?").run(roomId);
      this.db.prepare("INSERT OR REPLACE INTO deleted_rooms (id, deleted_at) VALUES (?,?)").run(roomId, Date.now());
    });
    this.totalBytes = Math.max(0, this.totalBytes - room.bytes_used);
    rmSync(this.fileDir(roomId), { recursive: true, force: true });
    for (const k of [...this.live.keys()]) if (k.startsWith(roomId + "|")) this.live.delete(k);
    this.evictWaiters(roomId, null, fail(404, "room_deleted", { deleted_s_ago: 0 }));
    this.counters.rooms_deleted++;
    return { ok: true };
  }

  // ------------------------------------------------------------------ stats

  stats() {
    const q = (sql: string) => Number((this.db.prepare(sql).get() as { n: number }).n);
    let online = 0;
    const now = Date.now();
    for (const l of this.live.values()) if (l.parked > 0 || now - l.lastPollAt < this.cfg.onlineWindowMs) online++;
    return {
      rooms: q("SELECT COUNT(*) AS n FROM rooms"),
      members_active: q("SELECT COUNT(*) AS n FROM members WHERE status = 'active'"),
      online_now: online,
      messages: q("SELECT COUNT(*) AS n FROM messages WHERE type = 'message'"),
      files: q("SELECT COUNT(*) AS n FROM files"),
      bytes_used: this.totalBytes,
      max_total_bytes: this.cfg.maxTotalBytes,
      rooms_deleted: q("SELECT COUNT(*) AS n FROM deleted_rooms"),
      parked_polls: [...this.waiters.values()].reduce((a, s) => a + s.size, 0),
      total_rooms_created: this.counters.rooms_created,
      total_messages_sent: this.counters.messages_sent,
      total_joins: this.counters.joins,
      total_kicks: this.counters.kicks,
      total_rotations: this.counters.rotations,
      total_files_uploaded: this.counters.files_uploaded,
      total_cursor_rewinds: this.counters.cursor_rewinds,
    };
  }

  countUpload() {
    this.counters.files_uploaded++;
  }
}
