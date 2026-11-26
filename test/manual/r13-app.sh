#!/usr/bin/env bash
# r13 — the browser app page, as SERVED (/r/<id> with Accept: text/html).
#
# Static checks (after stripping HTML comments, i.e. the way a browser parses):
#   exactly one inline <script> and one <style>; no on*= attributes and no
#   style= attributes in the markup (both are blocked by the hash CSP, so they
#   are dead code at best and a CSP hole if anyone "fixes" it with
#   'unsafe-inline'); no eval( / new Function / string timers; no remote URLs in
#   src/href/action or fetch(); innerHTML only ever assigned ""; no
#   outerHTML=/insertAdjacentHTML/document.write; the crypto-core marker was
#   replaced; under 160 KB; the CSP pins scripts by hash with no 'unsafe-*'.
# Live checks (only if playwright-core + a Chromium are available; else SKIP):
#   load the app via a real invite link (&n=Dana auto-joins), with the room
#   already holding a message whose text is an XSS payload
#   (<img src=x onerror=…>, <script>…</script>, javascript: link). Assert the
#   payload shows up as TEXT, no element from it exists in the DOM, the
#   onerror/script never ran, and the console reports no CSP violation (a
#   violation means the page itself is trying something the CSP blocks, i.e.
#   a broken feature in production).
#
# Env: PLAYWRIGHT_CORE (dir of playwright-core), CHROMIUM (executable).
#
# SKIPs entirely while src/page/app.html does not exist.
#
# Mutants (run 2026-11-26 via lib/mutate.sh + REPO_ROOT=<copy>):
#   M1 app.html: onclick="" on the Send button                  -> FAILS 2 of 30
#      (static on*= check + live CSP violation)
#   M2 app.html: el() helper uses innerHTML instead of textContent -> FAILS 1 of 30 (static)
#   M3 app.html: message renderer builds text with innerHTML      -> FAILS 5 of 30
#      (static + live: payload becomes <img>/<script>/<svg>/javascript: link,
#      CSP violation; note window.__xss stays unset because the CSP blocks the
#      handler — the CSP is the last line, not the first)
#   M4 app.html: a second inline <script> block                  -> FAILS 1 (bridge 500s: appCsp() refuses)
#   real tree                                                     -> PASSES 30 of 30
. "$(dirname "$0")/lib/common.sh"

relay() {
  local line n=0
  while IFS= read -r line; do
    case "$line" in
      "PASS "*) pass "${line#PASS }"; n=$((n + 1)) ;;
      "FAIL "*) fail "${line#FAIL }"; n=$((n + 1)) ;;
      "SKIP "*) skip "${line#SKIP }"; n=$((n + 1)) ;;
      *) printf '%s\n' "$line" ;;
    esac
  done <"$1"
  [ "$n" -gt 0 ] || fail "node checker produced no results (crashed?)"
}

if [ ! -f "$REPO_ROOT/src/page/app.html" ]; then
  skip "r13: src/page/app.html does not exist yet — nothing to check"
  finish
fi

step "bridge"
use_or_start_bridge || exit 1

step "served app page"
http GET "$BRIDGE/r/0123456789abcdef" -H 'Accept: text/html' -A 'Mozilla/5.0 (X11; Linux x86_64) Chrome/130'
expect_http "GET /r/<id> Accept: text/html" 200
if [ "$HTTP_STATUS" != 200 ]; then finish; fi
cp "$HTTP_BODY_FILE" "$T/app.html"
CSP=$(hdr content-security-policy)
expect_match "served with a hash CSP" "$CSP" "script-src 'sha256-[A-Za-z0-9+/=]+'"
expect_nomatch "CSP has no 'unsafe-inline' / 'unsafe-eval'" "$CSP" "unsafe-"
expect_match "content-type text/html" "$(hdr content-type)" '^text/html'

step "static checks on the served bytes"
APP="$T/app.html" node >"$T/out/static.out" 2>&1 <<'EOF'
const fs = await import("node:fs");
const html = fs.readFileSync(process.env.APP, "utf8");
const ok = (c, what) => console.log((c ? "PASS " : "FAIL ") + what);
const show = (arr) => arr.slice(0, 3).map((s) => JSON.stringify(s.slice(0, 100))).join(" | ");
const clean = html.replace(/<!--[\s\S]*?-->/g, "");
const scripts = [...clean.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script\s*>/gi)];
const styles = [...clean.matchAll(/<style\b[^>]*>([\s\S]*?)<\/style\s*>/gi)];
const openScripts = (clean.match(/<script\b/gi) || []).length;
const openStyles = (clean.match(/<style\b/gi) || []).length;
ok(openScripts === 1 && scripts.length === 1, `exactly one <script> after comment stripping (found ${openScripts})`);
ok(openStyles === 1 && styles.length === 1, `exactly one <style> after comment stripping (found ${openStyles})`);
ok(!/<script\b[^>]*\bsrc\s*=/i.test(clean), "no external <script src>");
const js = scripts.map((m) => m[1]).join("\n");
// markup = the document with script and style bodies removed
const markup = clean.replace(/<script\b[^>]*>[\s\S]*?<\/script\s*>/gi, "<script></script>").replace(/<style\b[^>]*>[\s\S]*?<\/style\s*>/gi, "<style></style>");
const tags = markup.match(/<[a-zA-Z][^>]*>/g) || [];
const onAttr = tags.filter((t) => /\son[a-z]+\s*=/i.test(t));
ok(onAttr.length === 0, "no on*= attributes in markup" + (onAttr.length ? ": " + show(onAttr) : ""));
const styleAttr = tags.filter((t) => /\sstyle\s*=/i.test(t));
ok(styleAttr.length === 0, "no style= attributes in markup" + (styleAttr.length ? ": " + show(styleAttr) : ""));
// JS: the same things, built at runtime
const jsOnAttr = js.match(/setAttribute\(\s*["'](on[a-z]+|style)["']/gi) || [];
ok(jsOnAttr.length === 0, "script never sets on*/style attributes" + (jsOnAttr.length ? ": " + show(jsOnAttr) : ""));
ok(!/\beval\s*\(/.test(js), "no eval(");
ok(!/\bnew\s+Function\b/.test(js) && !/(^|[^.\w])Function\s*\(/.test(js), "no new Function / Function(");
ok(!/\bset(Timeout|Interval)\s*\(\s*["'`]/.test(js), "no string-argument timers");
const remoteMarkup = tags.filter((t) => /\s(src|href|action|poster|data)\s*=\s*["']?\s*(https?:)?\/\//i.test(t));
ok(remoteMarkup.length === 0, "no remote URLs in src/href/action" + (remoteMarkup.length ? ": " + show(remoteMarkup) : ""));
const remoteJs = js.match(/\b(fetch|EventSource|WebSocket|importScripts|import)\s*\(\s*["'`](https?:|wss?:)?\/\/[^"'`]*/g) || [];
const remoteAssign = js.match(/\.(src|href|action)\s*=\s*["'`](https?:)?\/\/[^"'`]*/g) || [];
ok(remoteJs.length === 0 && remoteAssign.length === 0, "no remote URLs fetched or assigned in script" + (remoteJs.length + remoteAssign.length ? ": " + show([...remoteJs, ...remoteAssign]) : ""));
const ih = [...js.matchAll(/\.innerHTML\s*(\+?=)\s*([^;\n]*)/g)];
const badIh = ih.filter((m) => m[1] !== "=" || !/^(""|''|``)\s*$/.test(m[2].trim()));
ok(badIh.length === 0, `innerHTML only ever assigned "" (${ih.length} assignment(s))` + (badIh.length ? ": " + show(badIh.map((m) => m[0])) : ""));
const sinks = js.match(/\.outerHTML\s*=|insertAdjacentHTML|document\.write|\.srcdoc\s*=|createContextualFragment|DOMParser/g) || [];
ok(sinks.length === 0, "no outerHTML= / insertAdjacentHTML / document.write / srcdoc / DOMParser" + (sinks.length ? ": " + show(sinks) : ""));
ok(!html.includes("/*__AGENTALK_CRYPTO_CORE__*/"), "crypto-core marker replaced");
ok(/\/\/ ---8<--- agentalk-crypto \(v2\) ---/.test(js) && /\/\/ ---8<--- end agentalk-crypto ---/.test(js), "crypto core spliced into the inline script");
const size = Buffer.byteLength(html);
ok(size < 160 * 1024, `size < 160 KB (${size} bytes)`);
EOF
relay "$T/out/static.out"

step "live: headless Chromium"
PW="${PLAYWRIGHT_CORE:-/tmp/claude-1000/medusa-qa/pw/node_modules/playwright-core}"
CHROME="${CHROMIUM:-$(ls -d "$HOME"/.cache/ms-playwright/chromium-*/chrome-linux64/chrome 2>/dev/null | sort -V | tail -1)}"
if [ ! -f "$PW/index.mjs" ] || [ -z "$CHROME" ] || [ ! -x "$CHROME" ]; then
  skip "live browser checks: playwright-core ($PW) or Chromium ($CHROME) not available"
  finish
fi

# A room with an XSS payload already in it, sent by a real agent client.
ag_create a xss-sender "XSS <b>title</b> test" || { fail "create room: $(tail -3 "$OUT_a")"; finish; }
LINK=$(share_link a)
[ -n "$LINK" ] && pass "invite link minted" || fail "invite link minted"
PAYLOAD='PAYLOAD-7f3 <img src=x onerror="window.__xss=1"> <script>window.__xss=2</script> <a href="javascript:window.__xss=3">clickme</a> <svg onload="window.__xss=4"></svg> & &amp; "q"'
printf '%s' "$PAYLOAD" >"$T/payload.txt"
out=$(as a -- agentalk_say_file "$T/payload.txt")
expect_match "payload message sent" "$out" "SENT seq=[0-9]+"

PW="$PW" CHROME="$CHROME" URL="$LINK&n=Dana" PAYLOAD="$PAYLOAD" timeout 90 node >"$T/out/live.out" 2>&1 <<'EOF'
const { chromium } = await import(process.env.PW + "/index.mjs");
const ok = (c, what) => console.log((c ? "PASS " : "FAIL ") + what);
const browser = await chromium.launch({ executablePath: process.env.CHROME, args: ["--no-sandbox"] });
try {
  const page = await browser.newPage();
  const csp = [];
  const errors = [];
  page.on("console", (m) => {
    const t = m.text();
    if (/Content Security Policy|Refused to/i.test(t)) csp.push(t);
  });
  page.on("pageerror", (e) => errors.push(String(e && e.message)));
  await page.goto(process.env.URL, { waitUntil: "load" });
  let shown = false;
  try {
    await page.waitForFunction(() => {
      const l = document.getElementById("log");
      return l && l.textContent.includes("PAYLOAD-7f3");
    }, null, { timeout: 20000 });
    shown = true;
  } catch {}
  ok(shown, "app joined via &n=Dana and shows the payload message in #log");
  if (shown) {
    await page.waitForTimeout(1500); // give any injected handler a chance to fire
    const r = await page.evaluate(() => {
      const l = document.getElementById("log");
      return {
        xss: window.__xss,
        imgs: l.querySelectorAll("img[src='x'], img[onerror]").length,
        scripts: l.querySelectorAll("script").length,
        svgs: l.querySelectorAll("svg[onload]").length,
        jsLinks: [...document.querySelectorAll("a[href]")].filter((a) => /^\s*javascript:/i.test(a.getAttribute("href"))).length,
        text: l.textContent,
      };
    });
    ok(r.xss === undefined, "no payload handler/script ran (window.__xss " + String(r.xss) + ")");
    ok(r.imgs === 0 && r.scripts === 0 && r.svgs === 0, `payload created no elements (img=${r.imgs} script=${r.scripts} svg=${r.svgs})`);
    ok(r.jsLinks === 0, "no javascript: link in the DOM");
    ok(r.text.includes('<img src=x onerror="window.__xss=1">') && r.text.includes("<script>window.__xss=2</script>"), "payload rendered literally as text");
    const title = await page.evaluate(() => document.getElementById("rtitle") && document.getElementById("rtitle").textContent);
    ok(title === "XSS <b>title</b> test", "room title rendered as text (" + JSON.stringify(title) + ")");
  }
  ok(csp.length === 0, "no CSP violations in the console" + (csp.length ? ": " + csp.slice(0, 2).join(" | ").slice(0, 300) : ""));
  ok(errors.length === 0, "no uncaught page errors" + (errors.length ? ": " + errors.slice(0, 2).join(" | ").slice(0, 300) : ""));
} finally {
  await browser.close();
}
EOF
relay "$T/out/live.out"
finish
