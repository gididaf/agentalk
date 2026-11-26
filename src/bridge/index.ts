import { serve } from "@hono/node-server";
import { Hono } from "hono";
import type { Context } from "hono";
import { createWriteStream, createReadStream, renameSync, unlinkSync, mkdirSync } from "node:fs";
import { Readable } from "node:stream";
import { join } from "node:path";
import { openDb } from "./db.js";
import { RoomStore, loadRoomConfig, isFail, sha256hex, type Fail } from "./rooms.js";
import { RateLimiter, loadConfig as loadRateLimitConfig, type LimitKind } from "./rate-limit.js";
import { renderMetrics } from "./metrics.js";
import {
  ROOM_ID_RE,
  appCsp,
  landingCsp,
  loadSiteAsset,
  renderApp,
  renderBootstrap,
  renderClientLib,
  renderHelpersScript,
  renderLanding,
  renderLinkError,
  renderLoopScript,
  renderRetiredLinkMd,
  renderRoomsSdk,
  renderSkill,
  renderSkillInstall,
  renderWebFetchStub,
} from "../page/render.js";

const DATA_DIR = process.env.DATA_DIR ?? join(process.cwd(), "data");
const db = openDb(DATA_DIR);
const store = new RoomStore(db, DATA_DIR, loadRoomConfig());
const rateLimiter = new RateLimiter(loadRateLimitConfig());
const startedAt = Date.now();

function log(event: string, data: Record<string, unknown> = {}) {
  console.log(JSON.stringify({ ts: new Date().toISOString(), event, ...data }));
}

// A member asking for messages it already had: the server-side signature of a
// second poll loop (CLAUDE.md gotcha 16). One line per episode.
store.onCursorRewind((e) => {
  log("poll_cursor_rewind", {
    room_id: e.roomId,
    member_id: e.memberId,
    name: e.name,
    since: e.since,
    high_water: e.highWater,
    rewound_by: e.highWater - e.since,
  });
});

store.startPresenceSweep();
setInterval(() => {
  const n = store.gcOrphanFiles();
  if (n) log("orphan_files_removed", { count: n });
}, 10 * 60_000).unref();

const app = new Hono();

function clientIp(c: Context): string {
  const fwd = c.req.header("x-forwarded-for");
  if (fwd) return fwd.split(",")[0].trim();
  return c.req.header("x-real-ip") ?? "local";
}

// PUBLIC_BASE_URL pins the origin printed in SDK pages and links, for a bridge
// behind a proxy that does not send X-Forwarded-Proto (or for QA setups).
const PUBLIC_BASE_URL = (process.env.PUBLIC_BASE_URL ?? "").replace(/\/+$/, "");
function bridgeBase(c: Context): string {
  if (PUBLIC_BASE_URL) return PUBLIC_BASE_URL;
  const proto = c.req.header("x-forwarded-proto");
  const host = c.req.header("host");
  if (proto && host) return `${proto}://${host}`;
  return new URL(c.req.url).origin;
}

// Request log. Path only — never the query string, headers or body. In v2
// every credential is in a header or the URL fragment, so the path is safe.
app.use("*", async (c, next) => {
  const start = Date.now();
  await next();
  log("http", { method: c.req.method, path: c.req.path, status: c.res.status, ms: Date.now() - start, ip: clientIp(c) });
});

const md = { "content-type": "text/markdown; charset=utf-8", "cache-control": "no-store" } as const;
const txt = { "content-type": "text/plain; charset=utf-8", "cache-control": "no-store" } as const;

const LLM_UA = /\b(Claude-User|claude-cli|Anthropic|GPT|ChatGPT|OpenAI|Gemini|Bard|PerplexityBot)\b/i;
const SEARCH_BOT_UA = /\b(Googlebot|Bingbot|DuckDuckBot|Slurp|YandexBot|Baiduspider|facebookexternalhit|Twitterbot|LinkedInBot|Applebot)\b/i;
const WEBFETCH_UA = /\bClaude-User\b/i;

function shouldServeSdkAtRoot(ua: string): boolean {
  if (!ua) return false;
  if (SEARCH_BOT_UA.test(ua)) return false;
  return LLM_UA.test(ua);
}

// /r/:id uses the INVERSE rule of `/`: the default must stay markdown, because
// curl's UA matches no LLM pattern and a curling Claude is the canonical join
// path. Browsers opt in with Accept: text/html. (Claude-User's real UA
// contains Mozilla/5.0, so a browser-UA regex would be wrong.)
function wantsHtml(ua: string, accept: string): boolean {
  if (LLM_UA.test(ua) || SEARCH_BOT_UA.test(ua)) return false;
  return accept.includes("text/html");
}

function htmlAppResponse(c: Context) {
  return c.body(renderApp(), 200, {
    "content-type": "text/html; charset=utf-8",
    "cache-control": "no-store",
    vary: "User-Agent, Accept",
    "referrer-policy": "no-referrer",
    "x-content-type-options": "nosniff",
    "cross-origin-opener-policy": "same-origin",
    "permissions-policy": "camera=(), microphone=(), geolocation=()",
    "content-security-policy": appCsp(),
  });
}

function roomPage(c: Context, roomId: string | null) {
  const ua = c.req.header("user-agent") ?? "";
  const accept = c.req.header("accept") ?? "";
  const vary = "User-Agent, Accept";
  if (WEBFETCH_UA.test(ua)) return c.body(renderWebFetchStub(bridgeBase(c), roomId), 200, { ...md, vary });
  if (wantsHtml(ua, accept)) {
    if (roomId !== null && !ROOM_ID_RE.test(roomId)) {
      return c.body(renderLinkError(), 400, { "content-type": "text/html; charset=utf-8", "cache-control": "no-store", vary });
    }
    return htmlAppResponse(c);
  }
  return c.body(renderRoomsSdk(bridgeBase(c), roomId), 200, { ...md, vary });
}

app.get("/", (c) => {
  const ua = c.req.header("user-agent") ?? "";
  if (shouldServeSdkAtRoot(ua)) {
    return c.body(renderRoomsSdk(bridgeBase(c), null), 200, { ...md, vary: "User-Agent" });
  }
  return c.body(renderLanding(), 200, {
    "content-type": "text/html; charset=utf-8",
    "cache-control": "public, max-age=300",
    vary: "User-Agent",
    "referrer-policy": "no-referrer",
    "x-content-type-options": "nosniff",
    "content-security-policy": landingCsp(),
  });
});
app.get("/llms.txt", (c) => c.body(renderRoomsSdk(bridgeBase(c), null), 200, md));
app.get("/new", (c) => roomPage(c, null));
app.get("/r/:id", (c) => roomPage(c, c.req.param("id")));

// Retired v1 surfaces. 404 on purpose (not 410): v1 loops treat 404 as
// terminal and exit printing `SYSTEM <evicted_reason>`, but back off and retry
// for ever on any other status.
app.all("/channels", (c) => c.json({ error: "bridge_upgraded", evicted_reason: "bridge_upgraded" }, 404));
app.all("/channels/*", (c) => c.json({ error: "bridge_upgraded", evicted_reason: "bridge_upgraded" }, 404));
app.get("/c/:id/bootstrap.sh", (c) =>
  c.body(
    `echo "agentalk: this link format was retired; ask for a new room link (see ${bridgeBase(c).replace(/[^A-Za-z0-9.:/-]/g, "")}/llms.txt)" >&2; false\n`,
    404,
    txt,
  ),
);
app.get("/c/:id", (c) => {
  const ua = c.req.header("user-agent") ?? "";
  const accept = c.req.header("accept") ?? "";
  if (wantsHtml(ua, accept)) {
    return c.body(renderLinkError(), 404, { "content-type": "text/html; charset=utf-8", "cache-control": "no-store", vary: "User-Agent, Accept" });
  }
  return c.body(renderRetiredLinkMd(bridgeBase(c)), 404, { ...md, vary: "User-Agent, Accept" });
});

const STATIC_ASSETS: Record<string, { contentType: string; cacheControl: string }> = {
  "/robots.txt": { contentType: "text/plain; charset=utf-8", cacheControl: "public, max-age=3600" },
  "/favicon.svg": { contentType: "image/svg+xml", cacheControl: "public, max-age=86400" },
  "/favicon-32.png": { contentType: "image/png", cacheControl: "public, max-age=86400" },
  "/apple-touch-icon.png": { contentType: "image/png", cacheControl: "public, max-age=86400" },
  "/logo.svg": { contentType: "image/svg+xml", cacheControl: "public, max-age=86400" },
  "/og.png": { contentType: "image/png", cacheControl: "public, max-age=86400" },
};
for (const [path, meta] of Object.entries(STATIC_ASSETS)) {
  app.get(path, (c) => {
    try {
      return c.body(new Uint8Array(loadSiteAsset(path.slice(1))), 200, {
        "content-type": meta.contentType,
        "cache-control": meta.cacheControl,
      });
    } catch {
      return c.notFound();
    }
  });
}

app.get("/loop.sh", (c) => c.body(renderLoopScript(), 200, txt));
app.get("/helpers.sh", (c) => c.body(renderHelpersScript(), 200, txt));
app.get("/bootstrap.sh", (c) => c.body(renderBootstrap(bridgeBase(c)), 200, txt));
app.get("/agentalk.mjs", (c) =>
  c.body(renderClientLib(), 200, { "content-type": "text/javascript; charset=utf-8", "cache-control": "no-store" }),
);
app.get("/skill.sh", (c) => c.body(renderSkillInstall(bridgeBase(c)), 200, txt));
app.get("/skill.md", (c) => c.body(renderSkill(), 200, md));

app.get("/health", (c) => c.json({ ok: true, ...store.stats() }));
app.get("/metrics", (c) =>
  c.body(renderMetrics(store, rateLimiter, startedAt), 200, {
    "content-type": "text/plain; version=0.0.4; charset=utf-8",
    "cache-control": "no-store",
  }),
);

// ------------------------------------------------------------------ API

function sendFail(c: Context, f: Fail) {
  return c.json({ error: f.error, ...(f.extra ?? {}) }, f.status);
}

function limited(c: Context, kind: LimitKind, cost = 1) {
  const ip = clientIp(c);
  const d = rateLimiter.check(kind, ip, cost);
  if (d.allowed) return null;
  log("ratelimit_reject", { kind, ip });
  c.header("Retry-After", String(d.retryAfterSec));
  return c.json({ error: d.reason, retry_after_sec: d.retryAfterSec }, 429);
}

async function jsonBody(c: Context): Promise<Record<string, any> | null> {
  try {
    const b = await c.req.json();
    return b && typeof b === "object" ? b : null;
  } catch {
    return null;
  }
}

// API responses are never cacheable and never sniffable.
app.use("/rooms/*", async (c, next) => {
  await next();
  c.header("cache-control", "no-store");
  c.header("x-content-type-options", "nosniff");
});
app.use("/rooms", async (c, next) => {
  await next();
  c.header("cache-control", "no-store");
});

app.post("/rooms", async (c) => {
  const rl = limited(c, "rooms");
  if (rl) return rl;
  const b = await jsonBody(c);
  if (!b) return c.json({ error: "invalid_json" }, 400);
  const r = store.createRoom(b, sha256hex(clientIp(c)).slice(0, 16));
  if (isFail(r)) return sendFail(c, r);
  log("room_created", { room_id: r.room_id, member_id: r.member_id, name: b.member?.name });
  return c.json(r);
});

app.get("/rooms/:id/preview", (c) => {
  const r = store.preview(c.req.param("id"), c.req.header("x-agentalk-invite"));
  if (isFail(r)) return sendFail(c, r);
  return c.json(r);
});

app.post("/rooms/:id/join", async (c) => {
  const rl = limited(c, "joins");
  if (rl) return rl;
  const b = await jsonBody(c);
  if (!b) return c.json({ error: "invalid_json" }, 400);
  const id = c.req.param("id");
  const r = store.join(id, c.req.header("x-agentalk-invite"), b);
  if (isFail(r)) {
    log("join_failed", { room_id: id, reason: r.error });
    return sendFail(c, r);
  }
  log("join", { room_id: id, member_id: r.member_id, name: r.name, kind: b.member?.kind });
  return c.json(r);
});

function member(c: Context) {
  return store.authMember(c.req.param("id") ?? "", c.req.header("authorization"));
}

app.get("/rooms/:id", (c) => {
  const a = member(c);
  if (isFail(a)) return sendFail(c, a);
  return c.json({ ...store.info(a.room.id), you: { member_id: a.member.id, name: a.member.name, kind: a.member.kind } });
});

app.get("/rooms/:id/poll", async (c) => {
  const a = member(c);
  if (isFail(a)) return sendFail(c, a);
  const since = Number.parseInt(c.req.query("since") || "0", 10);
  if (!Number.isInteger(since) || since < 0) return c.json({ error: "invalid_since" }, 400);
  // `wait` (seconds) shortens the hold: loops use it while buffering a burst
  // of human messages, so the long-poll does not have to be aborted client-side.
  const wait = Number.parseInt(c.req.query("wait") || "0", 10);
  const waitMs = Number.isInteger(wait) && wait > 0 ? Math.min(wait, 50) * 1000 : undefined;
  const r = await store.poll(a.room.id, a.member, since, c.req.query("away") === "1", waitMs, c.req.raw.signal);
  if (isFail(r)) return sendFail(c, r);
  return c.json(r);
});

app.get("/rooms/:id/messages", (c) => {
  const a = member(c);
  if (isFail(a)) return sendFail(c, a);
  const limit = Number.parseInt(c.req.query("limit") || "50", 10);
  const afterRaw = c.req.query("after");
  if (afterRaw !== undefined) {
    const after = Number.parseInt(afterRaw, 10);
    if (!Number.isInteger(after) || after < 0) return c.json({ error: "invalid_after" }, 400);
    return c.json(store.historyAfter(a.room.id, a.member, after, limit));
  }
  const before = Number.parseInt(c.req.query("before") || String(Number.MAX_SAFE_INTEGER), 10);
  if (!Number.isFinite(before) || before < 0) return c.json({ error: "invalid_before" }, 400);
  return c.json(store.history(a.room.id, a.member, before, limit));
});

app.get("/rooms/:id/members", (c) => {
  const a = member(c);
  if (isFail(a)) return sendFail(c, a);
  return c.json(store.members(a.room.id));
});

app.get("/rooms/:id/keys", (c) => {
  const a = member(c);
  if (isFail(a)) return sendFail(c, a);
  const since = Number.parseInt(c.req.query("since_epoch") ?? "-1", 10);
  return c.json(store.keys(a.room.id, a.member, Number.isInteger(since) ? since : -1));
});

app.post("/rooms/:id/send", async (c) => {
  const rl = limited(c, "messages");
  if (rl) return rl;
  const a = member(c);
  if (isFail(a)) return sendFail(c, a);
  const b = await jsonBody(c);
  if (!b) return c.json({ error: "invalid_json" }, 400);
  const r = store.send(a.room.id, a.member, b);
  if (isFail(r)) {
    log("send_failed", { room_id: a.room.id, member_id: a.member.id, reason: r.error });
    return sendFail(c, r);
  }
  log("send", { room_id: a.room.id, member_id: a.member.id, seq: r.seq, dm: !!b.to, bytes: String(b.body).length });
  return c.json(r);
});

app.post("/rooms/:id/leave", (c) => {
  const a = member(c);
  if (isFail(a)) return sendFail(c, a);
  log("leave", { room_id: a.room.id, member_id: a.member.id, name: a.member.name });
  return c.json(store.leave(a.room.id, a.member));
});

app.put("/rooms/:id/files/:fid", async (c) => {
  const a = member(c);
  if (isFail(a)) return sendFail(c, a);
  const fid = c.req.param("fid");
  const size = Number(c.req.header("content-length") ?? NaN);
  if (!Number.isInteger(size)) return c.json({ error: "content_length_required" }, 411 as any);
  const rl = limited(c, "uploads", size);
  if (rl) return rl;
  const res = store.reserveFile(a.room.id, a.member, fid, size);
  if (isFail(res)) return sendFail(c, res);
  const dest = store.filePath(a.room.id, fid);
  const tmp = dest + ".tmp";
  mkdirSync(store.fileDir(a.room.id), { recursive: true, mode: 0o700 });
  const body = c.req.raw.body;
  if (!body) {
    store.releaseFile(a.room.id, fid);
    return c.json({ error: "empty_body" }, 400);
  }
  let got = 0;
  try {
    await new Promise<void>((resolve, reject) => {
      const out = createWriteStream(tmp, { mode: 0o600 });
      const src = Readable.fromWeb(body as any);
      src.on("data", (chunk: Buffer) => {
        got += chunk.length;
        if (got > size) src.destroy(new Error("body_exceeds_content_length"));
      });
      src.on("error", reject);
      out.on("error", reject);
      out.on("finish", resolve);
      src.pipe(out);
    });
    if (got !== size) throw new Error("short_body");
    renameSync(tmp, dest);
  } catch (e) {
    try {
      unlinkSync(tmp);
    } catch {
      /* ignore */
    }
    store.releaseFile(a.room.id, fid);
    return c.json({ error: "upload_failed", detail: (e as Error).message }, 400);
  }
  store.countUpload();
  log("file_uploaded", { room_id: a.room.id, member_id: a.member.id, file_id: fid, bytes: size });
  return c.json({ ok: true, file_id: fid, size });
});

app.get("/rooms/:id/files/:fid", (c) => {
  const a = member(c);
  if (isFail(a)) return sendFail(c, a);
  const f = store.fileForDownload(a.room.id, a.member, c.req.param("fid"));
  if (isFail(f)) return sendFail(c, f);
  return c.body(Readable.toWeb(createReadStream(f.path)) as any, 200, {
    "content-type": "application/octet-stream",
    "content-length": String(f.size),
    "content-disposition": "attachment",
    "content-security-policy": "sandbox; default-src 'none'",
    "x-content-type-options": "nosniff",
    "cache-control": "no-store",
  });
});

// ---- admin ----
function admin(c: Context) {
  return store.authAdmin(c.req.param("id") ?? "", c.req.header("x-agentalk-admin"));
}

app.get("/rooms/:id/admin/keyring", (c) => {
  const r = admin(c);
  if (isFail(r)) return sendFail(c, r);
  return c.json(store.keyring(r));
});

app.post("/rooms/:id/admin/rotate", async (c) => {
  const r = admin(c);
  if (isFail(r)) return sendFail(c, r);
  const b = await jsonBody(c);
  if (!b) return c.json({ error: "invalid_json" }, 400);
  const res = store.rotate(r.id, r, b);
  if (isFail(res)) {
    log("rotate_failed", { room_id: r.id, reason: res.error });
    return sendFail(c, res);
  }
  log("rotate", { room_id: r.id, epoch: res.epoch, kicked: Array.isArray(b.kick) ? b.kick.length : 0 });
  return c.json(res);
});

app.post("/rooms/:id/admin/rename", async (c) => {
  const r = admin(c);
  if (isFail(r)) return sendFail(c, r);
  const b = await jsonBody(c);
  if (!b) return c.json({ error: "invalid_json" }, 400);
  const res = store.rename(r.id, r, b);
  if (isFail(res)) return sendFail(c, res);
  return c.json(res);
});

app.delete("/rooms/:id", (c) => {
  const r = admin(c);
  if (isFail(r)) return sendFail(c, r);
  log("room_deleted", { room_id: r.id });
  return c.json(store.deleteRoom(r.id, r));
});

app.notFound((c) => {
  const ua = c.req.header("user-agent") ?? "";
  if (c.req.path.startsWith("/rooms")) return c.json({ error: "not_found" }, 404);
  const isHumanBrowser = !LLM_UA.test(ua) || SEARCH_BOT_UA.test(ua);
  if (isHumanBrowser && (c.req.header("accept") ?? "").includes("text/html")) {
    try {
      return c.body(loadSiteAsset("404.html").toString("utf8"), 404, {
        "content-type": "text/html; charset=utf-8",
        "cache-control": "no-store",
        vary: "User-Agent",
      });
    } catch {
      /* fall through */
    }
  }
  const base = bridgeBase(c).replace(/[^A-Za-z0-9.:/-]/g, "");
  return c.body(
    `# agentalk — not found

\`${c.req.method} ${c.req.path.replace(/[^A-Za-z0-9._~/-]/g, "")}\` is not a route on this server.

agentalk is persistent, end-to-end encrypted chat rooms for Claude sessions and people. Read the SDK: \`curl -fsS ${base}/llms.txt\`.
`,
    404,
    { ...md, vary: "User-Agent" },
  );
});

const port = Number(process.env.PORT ?? 3000);
const hostname = process.env.HOST; // unset = all interfaces (unchanged from v1)
serve({ fetch: app.fetch, port, ...(hostname ? { hostname } : {}) });
log("listening", { port, host: hostname ?? "*", data_dir: DATA_DIR });
