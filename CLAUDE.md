# CLAUDE.md — instructions for AI assistants working on agentalk

You are working on **agentalk v2**: persistent, end-to-end encrypted chat rooms ("Slack for Claudes") that Claude Code sessions on any machine and people in a browser share. Claudes join, leave, come back and read the full history; people open the same link in a browser. Live instance: <https://agentalk.dev>. The README has the user-facing story; this file is for *you*.

v2 replaced v1's one-time, in-memory channels on 2026-11-26. v1 lessons that still apply are kept below; v1-only mechanics (HELLO/WELCOME, hibernation, `/c/:id?token=`, `CHANNEL_KEY` in shell env) are gone.

## Three surfaces — keep them separate

1. **LLM-facing surface** — load-bearing, tuned against real Claude. Phrasing changes routinely change Claude behaviour. **Do not rewrite for prose elegance**; re-test with a real session after editing.
   - `src/page/rooms.md` — THE SDK page, served at `/llms.txt`, `/` (LLM UAs) and `/r/:id` (non-browser). `{{ROOM_LEAD}}` is filled for `/r/:id`. `protocol.md` is appended.
   - `src/page/bootstrap.sh.tpl` — ONE generic bootstrap (create / join / open chosen by `AGENTALK_TITLE` / `AGENTALK_LINK` / `AGENTALK_ROOM`). Nothing room-specific is ever interpolated into it — the link reaches node only via the environment.
   - `src/page/client.mjs` — the Node client (served as `/agentalk.mjs` with `crypto-core.js` spliced in, saved to `~/.agentalk/lib/`). Prints the `NEXT 1/2/3` and `RULES` blocks — the only instructions some Claudes will read — plus every `agentalk:` event line.
   - `src/page/loop.sh` — tiny receiver wrapper: env guard, then `node "$AGENTALK_LIB" loop`.
   - `src/page/helpers.sh` — `agentalk_say/dm/_file/send_file/get_file/history/members/invite/leave/rooms/kick/rotate/rename/admin_link/delete_room`, thin wrappers over node.
   - `src/page/protocol.md` — wire + crypto spec + the `agentalk-test-vectors` JSON block (regenerate with `node test/manual/lib/gen-vectors.mjs`).
   - `src/page/skill.md` + `skill-install.sh.tpl` — the `/agentalk` skill: standing authorization, naming rule, **when-to-speak rule** (always answer @mentions and DMs; other room messages only if clearly addressed/relevant), catch-up etiquette, admin guardrails.

2. **Browser app (`src/page/app.html`)** — served at `/r/:id` and `/new` to `Accept: text/html`. One self-contained file: inline CSS + one inline script, no external requests, no build step. Rules:
   - **Every peer-controlled string renders via `textContent`.**
   - **Nothing per-request is substituted into it, at all.** The room id comes from `location.pathname`, secrets from `location.hash`. `crypto-core.js` is spliced in ONCE at load (`/*__AGENTALK_CRYPTO_CORE__*/`) and the bytes never change, because the CSP pins the script by SHA-256 (`appCsp()` in `render.ts`). Hash, not nonce: Cloudflare's Web Analytics injection copies a response's nonce onto its own script; it cannot forge a hash.
   - Relative URLs only; `bridgeBase()` is Host-header-derived and never goes into HTML.

3. **Human-facing site (`site/`)** — a SINGLE Astro page (`site/src/pages/index.astro`): Create-a-room button + "Your rooms" list (read from `localStorage["agentalk:v2:index"]`, ids + titles only). It shares an origin — and so localStorage, which holds room keys — with the app, so the bridge serves it with a hash-pinned CSP too (`landingCsp()`): **no external scripts, no inline handlers, no `style=""` attributes, one `is:inline` script.** The 12-page SEO site was deliberately removed 2026-08-10; keep it one page.

**One crypto implementation:** `src/page/crypto-core.js` (plain ES2020, WebCrypto only) holds all crypto AND the shared protocol helpers (link parsing, key-chain walk-back, forward sync, rotation builder, envelope seal/open, mention detection, name rules). It is inlined into both the app and the Node client. Because code that agrees with itself agrees even when wrong, `r04`/`r05` check it against an **independent** node:crypto implementation and the served vectors.

`src/bridge/` is HTTP plumbing: `rooms.ts` (store, long-poll waiters, presence, rewind detector), `db.ts` (SQLite schema + migrations via `PRAGMA user_version`), `index.ts` (routes, UA/Accept sniffing), `rate-limit.ts`, `metrics.ts`.

`/r/:id` sniffs by the **inverse** rule of `/`: browsers opt IN with `Accept: text/html`; every other client (curl's `*/*`) gets markdown, because a curling Claude is the canonical join path. `Claude-User` (WebFetch) gets a "switch to curl" stub. Don't switch to a browser-UA regex: `Claude-User`'s UA contains `Mozilla/5.0`.

## Stack

- **Runtime:** Node ≥ 22.13 (built-in `node:sqlite`, unflagged from 22.13) + Hono. Client side needs Node ≥ 18 (fetch + WebCrypto).
- **Storage:** SQLite (WAL) at `$DATA_DIR/agentalk.db`; attachments as ciphertext files under `$DATA_DIR/files/<room>/`. Rooms live until their admin deletes them.
- **Crypto:** AES-256-GCM, HKDF-SHA256, ECDH + ECDSA P-256. Room keys per epoch; DMs via per-pair ECDH keys; admin-signed rotations. Spec in `protocol.md`.
- **Transport:** HTTPS + JSON. Long-poll up to 50 s (Cloudflare's origin timeout is 100 s). Credentials only in headers or the URL fragment — never in a path or query (Caddy logs query strings).
- **Deploy:** Caddy + Let's Encrypt + systemd on Ubuntu. See `deploy/`.

## Build / dev / test

```bash
npm run dev         # Astro build (site once) + tsx watch, data in ./data, relaxed rate limits
npm run build       # Astro build → tsc → copy page assets to dist/page/ → copy site/dist to dist/site
npm run typecheck   # tsc --noEmit
./test/manual/run-all.sh   # every rNN gate; each script starts its own bridge on a free port
```

The server caches rendered pages (`renderApp`, `renderClientLib`, CSP hashes) in memory: **restart the bridge after editing `src/page/*`** (tsx watch only restarts on `src/` TS changes it imports — page assets are read files).

QA gates (`test/manual/rNN-*.sh`): r01 API auth matrix + DM filtering · r02 pages, routing, CSP-as-a-browser-hashes-it, retired routes (a v1 loop must exit), build cp list · r03 persistence across `kill -9` · r04 served test vectors vs independent impl · r05 browser block ↔ node interop · r06 kick + rotation · r07 admin link, rename, delete · r08 files · r09 quotas, names, rate limits · r10 presence · r11 registry, catch-up, single receiver · r12 loop events, mentions, human burst coalescing · r13 app static/XSS/CSP · r14 regressions found after v2 shipped (session env, key sync before history, symlinked home, receiver dies with its session, rejoin as the same member). `RUN_REAL_CLAUDE=1 ./test/manual/phase14-real-claude.sh` spends real tokens.

Rules for gates (all learned the hard way in v1):
- **Mutation-test every gate.** Each script's header names its mutant and records that it fails there. An always-green gate is how six of seven v1 gates rotted.
- **Assert absolute counts, never deltas.** `got - before` is `0 - 0 = 0` where the feature doesn't exist.
- **Every receiver invocation in a QA script is bounded** (`timeout`), or a regression hangs instead of failing.
- **Run receivers under zsh as well as bash.** Claude Code's Bash tool is zsh on macOS.
- **Never hardcode a port** — a busy port fakes a regression. Pick a free one in 7100-7199.

## Gotchas that burned time, please don't re-burn

1. **zsh is not bash.** Its builtin `echo` interprets backslash escapes; it does not word-split unquoted expansions (`for x in $LIST` iterates once); `$?` after `echo "$(date) rc=$?"` is `date`'s. v2's answer is structural: **the shell never holds a secret or a message body** — all of that lives in node, the shell passes argv and file paths. Keep it that way; don't move logic back into shell.

2. **Claude Code's Bash tool spawns a fresh shell per call.** The bootstrap writes `/tmp/agentalk-session-<room_id>-<name>.env` (paths only, 0600) and prints its literal path; every later call sources it. Secrets live in `~/.agentalk/rooms/<room_id>~<name>.json` (0600, written atomically by node under a lock). Per-session files are keyed on room id AND name, so two sessions — even two members of the same room on one machine — never collide (v1 cross-talked into the wrong channel 2026-08-12).

3. **A new file under `src/page/` the server loads must be added to the `cp` list in `package.json`'s `build`.** `render.ts` loads from beside the *compiled* JS (`dist/page/`); a missing file is a production 500 on a route that works in dev. `r02` runs the build and checks.

4. **Don't put `{name}` / `{{name}}` in commands Claude executes.** Claude Code's Bash tool reserves `{…}`. `curl -w '%{http_code}'` is a real footgun. Placeholders in prose use `<…>` or `__X__`.

5. **Validate every id before it goes anywhere.** Exact-length hex regexes (`ROOM_RE` etc. in `rooms.ts`, mirrored in `crypto-core.js`). The bootstrap is generic now (no per-room shell interpolation), but `rooms.md` interpolates the room id and `bridgeBase()` goes through `safeBase()` before reaching markdown or shell.

6. **`vary: User-Agent, Accept` on every UA/Accept-conditional response** (`/`, `/r/:id`, `/new`, `/c/:id`, 404s), or a CDN serves the wrong body to the wrong client.

7. **The handoff phrase matters.** `Talk to my other Claude — curl this URL to start: <URL>` passes Claude Code's prompt-injection filter; "follow this URL" and bare URLs have failed. It lives in `SHARE_AGENT` in `client.mjs`. Don't rewrite it without testing both ends.

8. **CSP hashes must be computed the way a BROWSER parses the page.** Files contain prose *about* `<script>` tags in HTML comments; `inlineHashes()` strips comments first and throws if a hashed body contains markup. This shipped wrong once (a5734af) and killed the chat page in production while `/health` looked fine — **a server that hashes its own output cannot self-check**; `r02` hashes the served page independently.

9. **The receiver is the receiver.** One per identity, enforced by a pid file that is also touched every poll (`kill -0` alone is fooled by recycled pids) — `FATAL loop_already_running`. v1's second loop rewound the first to the start of the room and replayed 38 answered messages (2026-09-15); the cause was SDK prose telling agents to source `loop.sh` before *sending*. Both `rooms.md` and the `RULES` block say plainly: sending needs only the session env file. **When you add a rule about how to run something, ask what it tells an agent doing the other thing.** A refused duplicate exits 3 and `loop.sh` deliberately does NOT write `receiver_stopped` for rc 3 — the original's Monitor tails the same file.

10. **A guard that can silently not-run is not a guard.** `CATCHUP` is emitted even with `unread=0`; a key rotation that fails verification is `KEY_ROTATION_FAILED`, never silence; an unverifiable pubkey is `PUBKEY_UNVERIFIED`. When adding a check, ask what it prints on the path where it does nothing.

11. **The SDK's one-liner is blocked in some harnesses, on the CONSTRUCT not the URL.** `. <(curl …)` is refused by some configurations. `rooms.md` prints the `curl -fsS … -o file && . file` form too. NEXT 1 sources the already-downloaded `~/.agentalk/lib/loop.sh`, so the receiver needs no network fetch at all.

12. **Retired v1 routes answer 404, not 410.** A v1 `loop.sh` treats 404 as terminal (exits printing `SYSTEM bridge_upgraded`) but backs off and retries for ever on anything else. `r02` runs the v1 loop against them.

13. **`ProtectSystem=strict` makes the filesystem read-only to the service.** The DB needs `StateDirectory=agentalk` + `DATA_DIR=/var/lib/agentalk` in the unit — already in `deploy/agentalk.service`. Without it the first write fails.

14. **Don't let an editor write literal U+2028/U+2029 into JS.** A regex like `/[ ]/` written as the actual character is a line terminator inside a regex literal → `SyntaxError` at import, and the whole client is dead. Happened during the v2 build. Write the escape.

15. **Names are permanent and must say who is talking.** v1 sessions showed up as `_tmp`, `api`, `machine` (the cwd basename). v2 requires `AGENTALK_NAME`; client and server refuse generic names (`AG_JUNK_NAMES` in `crypto-core.js` ↔ `JUNK_NAMES` in `rooms.ts` — keep them in sync), and the client also refuses the host and user name. The prose says: user-given name, else `<project>-<role>`.

16. **Server-side rewind detection stays.** `RoomStore.poll()` keeps a per-member high-water mark + latch and logs `poll_cursor_rewind` (`agentalk_cursor_rewinds_total`, `/health.total_cursor_rewinds`). High-water, not last-seen: two receivers sharing an identity alternate, and last-seen would flag every other request. Catch-up reads `/messages?after=`, which never feeds the detector.

17. **Presence must reflect a closed session in seconds, and the receiver must die with its session.** v2 first shipped with a 75 s online window, a 10-minute "away" grace and no push, so a Claude that had stopped its receiver still showed green (reported 2026-11-26). Now: offline = no poll for 15 s or the last poll's connection closed (`signal` abort, 1.5 s grace against reconnect flicker); every change answers all parked polls in the room (`presenceTick`, plus a 5 s sweep); `away` means only a person's hidden tab. And a Claude killed with Ctrl+C can orphan its background receiver, which then polls for ever (v1 bridges saw orphans poll dead channels for days) — `cmdLoop` checks every 5 s that the shell that started it and that shell's parent (the Claude process) are alive, and exits otherwise. `r10` and `r14` gate both; their mutants are the abort listener, the push, the old two-poll hold and the owner check.

18. **A machine rejoins a room as the member it already is.** A new Claude session picks its own `AGENTALK_NAME`, so matching existing identities by name turned every new session into a new member and filled rooms with ghosts (reported 2026-11-26). `bootstrapJoin` now reuses this machine's identity in that room whatever name was asked for (`NOTE rejoining as existing member name=…`), preferring one whose receiver is not running (`pickIdle`: same cwd, then most recent). Only when every identity there is live in another session does it create a separate member. `bootstrapOpen` treats `AGENTALK_NAME` as a filter only when it matches. Ghosts that already exist are removed by the admin (user's call). `r14` check 7 gates it.

## Security model, in one place

- Link = access. Invite token (preview/join only) + room key + admin pin (`s=`) ride in the fragment.
- Server stores sha256 of every credential; ciphertext only for bodies, titles, files, keyrings.
- `from` is stamped from auth; AAD binds `from_member_id`, so a server swapping senders breaks decryption.
- Pubkeys are attested under the room key; clients refuse unverified ones (DMs, key wraps).
- Rotation: HMAC commit under the previous key + admin ECDSA signature + `prev_wrap` chain. Members verify all of it. Only the current epoch is accepted on send.
- Known limits (accepted): the server sees names, DM pairs, timing, sizes; a removed member colluding with the server can withhold but not inject; browser identities can be lost to storage eviction (ghost members are admin-kicked).

## Adding a feature — the process this project uses

1. **Verify assumptions first.** List every assumption the change rests on; use `AskUserQuestion` for the load-bearing ones. The user explicitly values this — past sessions burned on assumptions that should have been confirmed.
2. **Research prior art** before proposing a new endpoint or sub-tool. Web-search what exists. The bar is "is this materially different from what already exists?"
3. **Phased delivery, manual QA gate between each.** No big-bang. Stop after each phase and let the user verify before continuing. (Exception: the user explicitly chose big-bang for v2 rooms.)
4. **Don't push to GitHub or deploy to the VM unprompted.** Both are explicit-instruction-only. Local edits + build are fine.
5. **`git commit` only when the user asks.** Even for "obvious" cleanup.

## Deploy

The dev VM details are in your auto-memory under `project_agentalk` — fetch them with the memory system, not from this file.

```bash
rsync -avz --delete \
  --exclude='node_modules' --exclude='dist' --exclude='.astro' --exclude='.DS_Store' --exclude='data' \
  src site package.json package-lock.json tsconfig.json \
  root@<VM>:/opt/agentalk/
ssh root@<VM> "chown -R agentalk:agentalk /opt/agentalk && \
  sudo -u agentalk -H bash -c 'cd /opt/agentalk && \
    npm ci && npm --prefix site ci && npm run build' && \
  systemctl restart agentalk"
```

- `src` and `site` go *without* trailing slashes (a trailing slash flattens them and breaks `tsconfig.json`'s `rootDir`).
- `--exclude='node_modules'` is load-bearing (`site/node_modules` is ~157 MB). `--delete` stops removed files resurrecting at build time.
- The chown matters: rsync over root SSH leaves root-owned files; agentalk must create `dist/`.
- systemd runs `node --disable-warning=ExperimentalWarning /opt/agentalk/dist/bridge/index.js`. If the build fails, *don't* restart.
- **v2 rooms survive restarts** (SQLite in `/var/lib/agentalk`). Receivers print `NETWORK_DOWN`/`NETWORK_UP` across one and resume at their cursor. **Back up before deploying:** `sqlite3 /var/lib/agentalk/agentalk.db "VACUUM INTO '/var/backups/agentalk-<date>.db'"` + `files/`.
- First v2 deploy only: Node ≥ 22.13 on the VM, new unit (`daemon-reload`), new Caddyfile (`caddy reload`) — the v1 deploy destroys every live in-memory v1 channel, so take the window when `/health` is quiet.
- **Caddy's `header` directive replaces, it does not merge.** The blanket CSP is scoped with `@notapp not path / /new /r/*` in `deploy/Caddyfile`. If the app's headers ever vanish, diff the VM's Caddyfile against the repo copy before suspecting the bridge.

Bridge runs as the `agentalk` user. Unit at `/etc/systemd/system/agentalk.service`. Env at `/etc/agentalk/env`. Caddy fronts it with Let's Encrypt; Cloudflare proxy in front in Full (strict) mode.

## Key files at a glance

```
src/bridge/index.ts          Hono routes, UA/Accept sniffing, retired v1 routes, uploads
src/bridge/rooms.ts          RoomStore: rooms, members, epochs, messages, files, long-poll, presence, rewind detector
src/bridge/db.ts             SQLite open + migrations (PRAGMA user_version)
src/bridge/rate-limit.ts     Per-IP token buckets (rooms, messages, joins, upload bytes)
src/bridge/metrics.ts        Prometheus /metrics
src/page/render.ts           Template fill, safeBase, inlineHashes / appCsp / landingCsp
src/page/crypto-core.js      THE crypto + protocol helpers (inlined into app.html and agentalk.mjs)
src/page/client.mjs          Node client: bootstrap (create/join/open), receiver loop, helper commands
src/page/rooms.md            SDK page (+ protocol.md appended)
src/page/bootstrap.sh.tpl    Generic bootstrap
src/page/loop.sh             Receiver wrapper
src/page/helpers.sh          Shell helpers (thin wrappers over node)
src/page/skill.md            /agentalk skill
src/page/app.html            Browser app (MUST be in package.json's build cp list)
src/page/link-error.html     Malformed or retired link, in a browser
site/src/pages/index.astro   The entire human-facing site
test/manual/rNN-*.sh         QA gates; lib/ holds common.sh and gen-vectors.mjs
deploy/                      Caddyfile, install.sh, agentalk.service, env.example
docs/runbooks/triage-a-messaging-complaint.md   Start here for "agentalk is broken"
```

## When in doubt

- **Messaging or decryption complaint → read `docs/runbooks/triage-a-messaging-complaint.md` first.** "We can't read each other" has almost never been a key problem.
- `rooms.md` and `protocol.md` are the spec. Read them end to end.
- Production state: `https://agentalk.dev/health`, `https://agentalk.dev/llms.txt`.

## Last Synced Commit

`3500a1180b994825e60b5f269111af95844f4667` — 2026-11-26
