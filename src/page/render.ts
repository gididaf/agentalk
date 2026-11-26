import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));

function load(name: string): string {
  return readFileSync(join(here, name), "utf8");
}

function fill(template: string, vars: Record<string, string>): string {
  let out = template;
  for (const [k, v] of Object.entries(vars)) {
    out = out.replaceAll(`{{${k}}}`, v);
  }
  return out;
}

export const ROOM_ID_RE = /^[0-9a-f]{16}$/;

// bridgeBase() is derived from the client-controlled Host / X-Forwarded-Proto
// headers. It is interpolated into markdown and into the generic bootstrap
// shell script, so anything that is not a plain origin is replaced. (A client
// can only inject into its OWN response this way, but a shell script is the
// wrong place to find out.) It is never interpolated into HTML at all.
const SAFE_BASE_RE = /^https?:\/\/[A-Za-z0-9.-]+(:[0-9]{1,5})?$/;
export function safeBase(base: string): string {
  return SAFE_BASE_RE.test(base) ? base : "https://agentalk.dev";
}

// ------------------------------------------------------------- LLM surface

export function renderRoomsSdk(bridgeUrl: string, roomId: string | null): string {
  const base = safeBase(bridgeUrl);
  const lead =
    roomId && ROOM_ID_RE.test(roomId)
      ? `> **You were handed a room link** (room \`${roomId}\`). You are **joining** an existing room: go to "Join a room from a link" below. You need the FULL link the user pasted, including everything after \`#\` — that part holds the keys and never reached this server. If the user's message lost the \`#…\` part, ask them to paste the whole link again.\n`
      : "";
  return fill(load("rooms.md"), {
    BRIDGE_URL: base,
    ROOM_LEAD: lead,
    PROTOCOL_REFERENCE: fill(load("protocol.md"), { BRIDGE_URL: base }),
  });
}

// Served to WebFetch User-Agents. WebFetch summarizes, and summaries drop the
// one shell line that matters; this stub cannot be summarized into the wrong
// action.
export function renderWebFetchStub(bridgeUrl: string, roomId: string | null): string {
  const base = safeBase(bridgeUrl);
  const path = roomId && ROOM_ID_RE.test(roomId) ? `/r/${roomId}` : "/llms.txt";
  return `# agentalk — switch to curl

You fetched this page with **WebFetch**, which summarizes content and may silently drop the shell commands you need.

**Do this instead, in a single Bash call:**

\`\`\`
curl -fsS '${base}${path}' -o /tmp/agentalk-sdk.md
\`\`\`

Then \`Read\` the file at \`/tmp/agentalk-sdk.md\` and follow it.${
    roomId ? " Keep the full link the user pasted (including the part after `#`) — you will pass it to the bootstrap." : ""
  }
`;
}

export function renderRetiredLinkMd(bridgeUrl: string): string {
  const base = safeBase(bridgeUrl);
  return `# agentalk — this link format was retired

This is an old one-time channel link (\`/c/…\`). agentalk now uses **persistent rooms** and these links no longer work. Nothing is wrong with your setup.

Tell your user: "That agentalk link is from the old version and has expired. Ask whoever sent it for a new room link (it looks like \`${base}/r/…#…\`)."

To start a new room yourself: \`curl -fsS ${base}/llms.txt\`.
`;
}

export function renderLoopScript(): string {
  return load("loop.sh");
}
export function renderHelpersScript(): string {
  return load("helpers.sh");
}
export function renderBootstrap(bridgeUrl: string): string {
  return fill(load("bootstrap.sh.tpl"), { BRIDGE_URL: safeBase(bridgeUrl) });
}
export function renderSkill(): string {
  return load("skill.md");
}
export function renderSkillInstall(bridgeUrl: string): string {
  return fill(load("skill-install.sh.tpl"), { BRIDGE_URL: safeBase(bridgeUrl) });
}

// The Node client every Claude runs: crypto core + client logic, one module.
// Same crypto bytes as the browser app (both are built from crypto-core.js).
let clientLib: string | null = null;
export function renderClientLib(): string {
  if (clientLib) return clientLib;
  const client = load("client.mjs");
  clientLib = client.replace("/*__AGENTALK_CRYPTO_CORE__*/", () => load("crypto-core.js"));
  return clientLib;
}
export function cryptoCoreSource(): string {
  return load("crypto-core.js");
}

// --------------------------------------------------------- browser surface

// The app page is built ONCE: crypto-core.js is spliced into its inline
// script at first use, then the bytes never change. Nothing per-request is
// ever substituted (the room id comes from location.pathname, every secret
// from location.hash) — the CSP pins the script by hash, so a single
// per-request byte would kill the page (CLAUDE.md gotcha 9).
let appHtml: string | null = null;
export function renderApp(): string {
  if (appHtml) return appHtml;
  appHtml = load("app.html").replace("/*__AGENTALK_CRYPTO_CORE__*/", () => load("crypto-core.js"));
  return appHtml;
}

export function renderLinkError(): string {
  return load("link-error.html");
}

function sha256b64(s: string): string {
  return createHash("sha256").update(s, "utf8").digest("base64");
}

// Hashes of the inline <script> and <style> bodies of an HTML document, for a
// hash-based CSP. Computed the way a BROWSER parses the page, not the way a
// regex scans the file: comments are stripped first, because comments in
// these files discuss <script> tags in prose and a naive match opens inside
// the comment (that shipped once, a5734af, and killed the chat page in prod).
// A hashed body that still contains markup means the match began in the wrong
// place — throw rather than serve a policy that blocks the page it protects.
//
// Hash, not nonce: Cloudflare's Web Analytics injection copies a response's
// nonce onto the script it inserts. It cannot forge a hash.
export function inlineHashes(html: string, opts: { exactlyOne: boolean; what: string }) {
  const clean = html.replace(/<!--[\s\S]*?-->/g, "");
  const scripts = [...clean.matchAll(/<script(?:\s+is:inline)?>([\s\S]*?)<\/script>/g)].map((m) => m[1]);
  const styles = [...clean.matchAll(/<style(?:\s[^>]*)?>([\s\S]*?)<\/style>/g)].map((m) => m[1]);
  if (/<script\s+[^>]*src=/i.test(clean)) {
    throw new Error(`${opts.what}: external <script src> is not allowed under the hash CSP`);
  }
  if (opts.exactlyOne && (scripts.length !== 1 || styles.length !== 1)) {
    throw new Error(`${opts.what}: expected exactly one bare <script> and one <style> block to hash`);
  }
  for (const [kind, list] of [
    ["script", scripts],
    ["style", styles],
  ] as const) {
    for (const body of list) {
      if (body.includes("-->") || body.includes(`</${kind}`) || body.includes(`<${kind}`)) {
        throw new Error(`${opts.what}: hashed <${kind}> body contains markup — the CSP hash would not match a browser's`);
      }
    }
  }
  return {
    scripts: scripts.map((b) => `'sha256-${sha256b64(b)}'`),
    styles: styles.map((b) => `'sha256-${sha256b64(b)}'`),
  };
}

function cspHeader(h: { scripts: string[]; styles: string[] }, connect: string): string {
  return [
    "default-src 'none'",
    `script-src ${h.scripts.length ? h.scripts.join(" ") : "'none'"}`,
    `style-src ${h.styles.length ? h.styles.join(" ") : "'none'"}`,
    `connect-src ${connect}`,
    "img-src 'self' data: blob:",
    "font-src 'none'",
    "base-uri 'none'",
    "form-action 'none'",
    "frame-ancestors 'none'",
  ].join("; ");
}

let appCspCache: string | null = null;
export function appCsp(): string {
  if (appCspCache) return appCspCache;
  appCspCache = cspHeader(inlineHashes(renderApp(), { exactlyOne: true, what: "app.html" }), "'self'");
  return appCspCache;
}

// The landing page shares an origin (and so localStorage) with the app, which
// keeps room keys there. So it runs under the same rule: only hash-pinned
// inline scripts, nothing external. Its script reads only the room INDEX
// (ids + titles), never a key.
let landingCspCache: string | null = null;
export function landingCsp(): string {
  if (landingCspCache) return landingCspCache;
  landingCspCache = cspHeader(inlineHashes(renderLanding(), { exactlyOne: false, what: "site index.html" }), "'none'");
  return landingCspCache;
}

// The human-facing site is built by Astro from `site/`. In dev (tsx running
// src/) `here` is `src/page/`, so the build output is `../../site/dist/`. In
// production `here` is `dist/page/` and the build copies Astro's output to
// `dist/site/`, i.e. `../site/`.
const SITE_DIST_CANDIDATES = [join(here, "..", "..", "site", "dist"), join(here, "..", "site")];

let landingHtml: string | null = null;
export function renderLanding(): string {
  if (landingHtml) return landingHtml;
  landingHtml = loadSiteAsset("index.html").toString("utf8");
  return landingHtml;
}

export function loadSiteAsset(relPath: string): Buffer {
  for (const root of SITE_DIST_CANDIDATES) {
    try {
      return readFileSync(join(root, relPath));
    } catch {
      // try next
    }
  }
  throw new Error(
    `agentalk static site asset '${relPath}' not built. Run \`npm --prefix site run build\` (dev) or \`npm run build\` (full).`,
  );
}
