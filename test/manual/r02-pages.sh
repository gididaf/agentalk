#!/usr/bin/env bash
# r02 — every page the bridge serves, to every kind of client.
#
#   /            browser -> landing HTML + hash CSP;  claude-cli -> markdown SDK
#   /llms.txt    markdown SDK
#   /r/<id>      curl (default UA) -> markdown with the room lead + bootstrap
#                Accept: text/html -> the app, with a hash CSP
#                Claude-User (WebFetch) -> the "switch to curl" stub
#                bad id + html -> 400 link-error page
#   /new         markdown for curl, app for browsers
#   retired v1:  /c/<id> -> 404 (markdown for curl, HTML for browsers);
#                /channels, /channels/x/poll -> 404 JSON evicted_reason=bridge_upgraded,
#                and the REAL v1 loop.sh (git show 6f5e66f:src/page/loop.sh — the last v1 commit) EXITS on it
#   vary headers on every UA/Accept-conditional response
#   /agentalk.mjs carries crypto-core.js byte-identical between the ---8<--- markers
#   CSP hashes computed the way a BROWSER tokenizes the SERVED page (gotcha 9),
#   and render.ts's inlineHashes() agrees with that tokenizer on a document whose
#   comments discuss <script> in prose
#   `npm run build` copies every template render.ts loads (gotcha 3), and the
#   BUILT server answers those routes without a 500
#
# Mutants it must catch (run via lib/mutate.sh + REPO_ROOT=<copy>):
#   M1 render.ts inlineHashes: hash the raw file without stripping comments
#      (`const clean = html.replace(/<!--[\s\S]*?-->/g, "")` -> `const clean = html`)
#   M2 index.ts: retired /channels/* answers 410 instead of 404 (v1 loop then spins)
#   M3 package.json build: drop link-error.html from the cp list
#
# RESULTS (2026-11-26, app.html present):
#   real tree: 114 passed, 0 failed, 1 skipped (site has no 404.html)
#   M1: fails 1 check  (inlineHashes vs browser tokenizer on the comment fixture;
#       the served pages themselves carry no <script> prose in comments today,
#       so the fixture is what keeps this gate from going green on a regression)
#   M2: fails 7 checks (/channels/* status; both v1 loops spin until timeout;
#       32 requests to /channels/* instead of <= 10)
#   M3: fails 2 checks (dist/page/link-error.html missing; built server 500s on
#       /r/<bad id> for browsers)
. "$(dirname "$0")/lib/common.sh"

BROWSER_UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36'
WEBFETCH_UA='Mozilla/5.0 AppleWebKit/537.36 (KHTML, like Gecko; compatible; Claude-User/1.0; +Claude-User@anthropic.com)'
HTML_ACCEPT='text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
RID=0123456789abcdef
HAVE_APP=0
[ -f "$REPO_ROOT/src/page/app.html" ] && HAVE_APP=1

if [ ! -f "$REPO_ROOT/site/dist/index.html" ]; then
  step "building the site (site/dist missing)"
  (cd "$REPO_ROOT" && npm --prefix site run build) >"$T/out/site-build.log" 2>&1 || { fail "site build"; finish; }
fi

use_or_start_bridge || exit 1

# csp_check <desc> <html file> <csp header value>: hashes of the inline blocks,
# found by a browser-style tokenizer, must be EXACTLY the hashes the CSP lists.
csp_check() {
  local desc="$1" file="$2" csp="$3"
  local r
  r=$(QA_HTML="$file" QA_CSP="$csp" node --input-type=module -e '
    import fs from "node:fs";
    import { createHash } from "node:crypto";
    const { inlineBlocks, parseCsp } = await import(process.env.QA_LIB + "/inline-blocks.mjs");
    const html = fs.readFileSync(process.env.QA_HTML, "utf8");
    const b = inlineBlocks(html);
    const h = (s) => "'"'"'sha256-" + createHash("sha256").update(s, "utf8").digest("base64") + "'"'"'";
    const d = parseCsp(process.env.QA_CSP);
    const want = { "script-src": b.scripts.map(h).sort(), "style-src": b.styles.map(h).sort() };
    const problems = [];
    for (const k of ["script-src", "style-src"]) {
      const got = (d[k] || []).filter((t) => t.startsWith("'"'"'sha256-")).sort();
      if (JSON.stringify(got) !== JSON.stringify(want[k])) problems.push(k + " lists " + JSON.stringify(got) + " but the page has " + JSON.stringify(want[k]));
      const other = (d[k] || []).filter((t) => !t.startsWith("'"'"'sha256-") && t !== "'"'"'none'"'"'");
      if (other.length) problems.push(k + " has non-hash sources " + JSON.stringify(other));
    }
    if (b.externalScripts.length) problems.push("external scripts: " + b.externalScripts.length);
    if (!/default-src '"'"'none'"'"'/.test(process.env.QA_CSP)) problems.push("no default-src none");
    for (const w of b.warnings) problems.push(w);
    console.log(problems.length ? "BAD " + problems.join(" | ") : "OK scripts=" + b.scripts.length + " styles=" + b.styles.length);
  ' 2>&1)
  if [ "${r#OK}" != "$r" ]; then pass "$desc: CSP lists exactly the browser-parsed inline hashes ($r)"; else fail "$desc: $r"; fi
}

# ------------------------------------------------------------------ /
step "/ (landing vs SDK)"
http GET "$BRIDGE/" -H "user-agent: $BROWSER_UA" -H "accept: $HTML_ACCEPT"
expect_eq "/ browser -> 200" "$HTTP_STATUS" 200
expect_match "/ browser -> text/html" "$(hdr content-type)" '^text/html'
expect_match "/ browser -> vary User-Agent" "$(hdr vary)" 'User-Agent'
LAND_CSP=$(hdr content-security-policy)
expect_match "/ browser -> CSP with sha256 hashes" "$LAND_CSP" "script-src[^;]*'sha256-"
cp "$HTTP_BODY_FILE" "$T/out/landing.html"
csp_check "landing" "$T/out/landing.html" "$LAND_CSP"

http GET "$BRIDGE/" -H "user-agent: claude-cli/2.0.0 (external, cli)"
expect_eq "/ claude-cli -> 200" "$HTTP_STATUS" 200
expect_match "/ claude-cli -> markdown" "$(hdr content-type)" '^text/markdown'
expect_match "/ claude-cli -> vary User-Agent" "$(hdr vary)" 'User-Agent'
expect_match "/ claude-cli -> SDK body (protocol reference)" "$HTTP_BODY" 'Protocol reference'
expect_nomatch "/ claude-cli -> no html" "$HTTP_BODY" '<html'

http GET "$BRIDGE/" -H "user-agent: Mozilla/5.0 (compatible; Googlebot/2.1)"
expect_match "/ Googlebot -> HTML, not SDK" "$(hdr content-type)" '^text/html'

http GET "$BRIDGE/llms.txt"
expect_eq "/llms.txt -> 200" "$HTTP_STATUS" 200
expect_match "/llms.txt -> markdown" "$(hdr content-type)" '^text/markdown'
expect_match "/llms.txt -> carries the test vectors" "$HTTP_BODY" 'agentalk-test-vectors'
expect_match "/llms.txt -> names the bridge it was served from" "$HTTP_BODY" "$BRIDGE"
expect_nomatch "/llms.txt -> no unfilled template vars" "$HTTP_BODY" '\{\{[A-Z_]+\}\}'

# ------------------------------------------------------------------ /r/<id>
step "/r/<id>"
http GET "$BRIDGE/r/$RID"
expect_eq "/r/<id> curl -> 200" "$HTTP_STATUS" 200
expect_match "/r/<id> curl -> markdown" "$(hdr content-type)" '^text/markdown'
expect_match "/r/<id> curl -> vary User-Agent, Accept" "$(hdr vary)" 'User-Agent.*Accept|Accept.*User-Agent'
expect_match "/r/<id> curl -> room lead names the room" "$HTTP_BODY" "handed a room link.*$RID"
expect_match "/r/<id> curl -> points at the bootstrap" "$HTTP_BODY" 'bootstrap\.sh'
expect_nomatch "/r/<id> curl -> no unfilled template vars" "$HTTP_BODY" '\{\{[A-Z_]+\}\}'

http GET "$BRIDGE/r/$RID" -H "user-agent: $WEBFETCH_UA" -H "accept: $HTML_ACCEPT"
expect_eq "/r/<id> Claude-User -> 200" "$HTTP_STATUS" 200
expect_match "/r/<id> Claude-User -> markdown stub" "$(hdr content-type)" '^text/markdown'
expect_match "/r/<id> Claude-User -> 'switch to curl' stub" "$HTTP_BODY" 'switch to curl'
expect_match "/r/<id> Claude-User -> stub curls this room" "$HTTP_BODY" "curl -fsS '[^']*/r/$RID'"
expect_nomatch "/r/<id> Claude-User -> not the full SDK" "$HTTP_BODY" 'Protocol reference'
expect_match "/r/<id> Claude-User -> vary" "$(hdr vary)" 'User-Agent'

http GET "$BRIDGE/r/not-a-room" -H "user-agent: $BROWSER_UA" -H "accept: $HTML_ACCEPT"
expect_eq "/r/<bad id> html -> 400" "$HTTP_STATUS" 400
expect_match "/r/<bad id> html -> link error page" "$HTTP_BODY" "link doesn't work|link not valid"
expect_match "/r/<bad id> html -> vary" "$(hdr vary)" 'Accept'
http GET "$BRIDGE/r/%3Cscript%3Ealert(1)%3C%2Fscript%3E"
expect_nomatch "/r/<bad id> curl -> bad id not reflected" "$HTTP_BODY" 'alert\(1\)|<script'
expect_nomatch "/r/<bad id> curl -> no room lead" "$HTTP_BODY" 'handed a room link'

if [ "$HAVE_APP" = 1 ]; then
  http GET "$BRIDGE/r/$RID" -H "user-agent: $BROWSER_UA" -H "accept: $HTML_ACCEPT"
  expect_eq "/r/<id> browser -> 200" "$HTTP_STATUS" 200
  expect_match "/r/<id> browser -> text/html" "$(hdr content-type)" '^text/html'
  expect_match "/r/<id> browser -> vary User-Agent, Accept" "$(hdr vary)" 'Accept'
  expect_match "/r/<id> browser -> nosniff" "$(hdr x-content-type-options)" 'nosniff'
  expect_match "/r/<id> browser -> no-referrer" "$(hdr referrer-policy)" 'no-referrer'
  APP_CSP=$(hdr content-security-policy)
  expect_match "/r/<id> browser -> CSP with sha256 hashes" "$APP_CSP" "script-src[^;]*'sha256-"
  expect_match "/r/<id> browser -> connect-src self" "$APP_CSP" "connect-src 'self'"
  cp "$HTTP_BODY_FILE" "$T/out/app.html"
  csp_check "app" "$T/out/app.html" "$APP_CSP"
  expect_nomatch "/r/<id> browser -> crypto-core marker replaced" "$(cat "$T/out/app.html")" '/\*__AGENTALK_CRYPTO_CORE__\*/'
  http GET "$BRIDGE/r/fedcba9876543210" -H "user-agent: $BROWSER_UA" -H "accept: $HTML_ACCEPT"
  if cmp -s "$HTTP_BODY_FILE" "$T/out/app.html"; then pass "app page is byte-identical across room ids (nothing per-request in the hashed script)"; else fail "app page differs between room ids"; fi
  http GET "$BRIDGE/new" -H "user-agent: $BROWSER_UA" -H "accept: $HTML_ACCEPT"
  expect_eq "/new browser -> 200" "$HTTP_STATUS" 200
  if cmp -s "$HTTP_BODY_FILE" "$T/out/app.html"; then pass "/new browser -> the same app page"; else fail "/new browser -> not the app page"; fi
else
  skip "/r/<id> browser + /new browser: src/page/app.html does not exist yet"
fi
http GET "$BRIDGE/new"
expect_eq "/new curl -> 200" "$HTTP_STATUS" 200
expect_match "/new curl -> markdown SDK" "$(hdr content-type)" '^text/markdown'
expect_nomatch "/new curl -> no room lead" "$HTTP_BODY" 'handed a room link'
expect_match "/new curl -> vary" "$(hdr vary)" 'Accept'

# ------------------------------------------------------------------ retired v1
step "retired v1 surfaces"
http GET "$BRIDGE/c/$RID"
expect_eq "/c/<id> curl -> 404" "$HTTP_STATUS" 404
expect_match "/c/<id> curl -> markdown" "$(hdr content-type)" '^text/markdown'
expect_match "/c/<id> curl -> says the format was retired" "$HTTP_BODY" 'retired'
expect_match "/c/<id> curl -> vary" "$(hdr vary)" 'Accept'
http GET "$BRIDGE/c/$RID" -H "user-agent: $BROWSER_UA" -H "accept: $HTML_ACCEPT"
expect_eq "/c/<id> browser -> 404" "$HTTP_STATUS" 404
expect_match "/c/<id> browser -> HTML" "$(hdr content-type)" '^text/html'
expect_match "/c/<id> browser -> vary" "$(hdr vary)" 'Accept'
http GET "$BRIDGE/c/$RID/bootstrap.sh"
expect_eq "/c/<id>/bootstrap.sh -> 404" "$HTTP_STATUS" 404
OUTP=$(bash -c "$HTTP_BODY" 2>&1)
RC=$?
expect_match "/c/<id>/bootstrap.sh, if executed, fails loudly" "rc=$RC $OUTP" 'rc=[1-9].*retired'
for p in /channels "/channels/$RID/poll?token=x&participant_id=y&since=0" "/channels/$RID/send"; do
  http GET "$BRIDGE$p"
  expect_eq "GET $p -> 404" "$HTTP_STATUS" 404
  expect_eq "GET $p -> evicted_reason=bridge_upgraded" "$(jbody .evicted_reason)" bridge_upgraded
done
http POST "$BRIDGE/channels" -H 'content-type: application/json' -d '{}'
expect_eq "POST /channels -> 404" "$HTTP_STATUS" 404

step "the real v1 loop.sh exits on the retired route instead of spinning"
if git -C "$REPO_ROOT" show 6f5e66f:src/page/loop.sh >"$T/v1loop.sh" 2>/dev/null || git -C "$(dirname "$0")" show 6f5e66f:src/page/loop.sh >"$T/v1loop.sh" 2>/dev/null; then
  V1CH=$(printf 'qa%014x' "$$$RANDOM")
  V1EV="$T/v1-events.log"
  for sh in $SHELLS; do
    : >"$V1EV"
    rm -f /tmp/agentalk-"$V1CH"-qa-v1.*
    START=$SECONDS
    # Minimal v1 session: the exported vars it checks, and stub helper
    # functions (its loop_not_sourced guard needs them to exist).
    timeout 30 env BRIDGE_URL="$BRIDGE" CHANNEL_ID="$V1CH" TOKEN=00 PARTICIPANT_ID=p1 MY_NAME=qa-v1 \
      CHANNEL_KEY=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f EVENTS_FILE="$V1EV" \
      "$sh" -c 'agentalk_send() { return 0; }; agentalk_decrypt() { return 0; }; agentalk_dm() { return 0; }; . "$1"' _ "$T/v1loop.sh" >"$T/out/v1loop-$sh.out" 2>&1
    RC=$?
    sleep 0.5
    if [ "$RC" != 124 ]; then pass "v1 loop ($sh) exited by itself (rc=$RC, $((SECONDS - START))s)"; else fail "v1 loop ($sh) still running after 30s (spinning on the retired route)"; fi
    expect_eq "v1 loop ($sh) printed exactly one 'SYSTEM bridge_upgraded'" "$(count "$V1EV" '^agentalk: SYSTEM bridge_upgraded$')" 1
    rm -f /tmp/agentalk-"$V1CH"-qa-v1.* /tmp/agentalk-debug-"$V1CH"-qa-v1.log
  done
  sleep 1
  rm -f /tmp/agentalk-*"$V1CH"*
  V1POLLS=$(grep -c '"path":"/channels/' "$BRIDGE_LOG" 2>/dev/null)
  if [ -n "$V1POLLS" ] && [ "$V1POLLS" -le 10 ]; then pass "v1 loops made a bounded number of requests ($V1POLLS)"; else fail "v1 loops made $V1POLLS requests to /channels/* (spinning?)"; fi
else
  skip "v1 loop: cannot read 6f5e66f:src/page/loop.sh from git"
fi

# ------------------------------------------------------------------ /agentalk.mjs
step "/agentalk.mjs carries the crypto core verbatim"
http GET "$BRIDGE/agentalk.mjs"
expect_eq "/agentalk.mjs -> 200" "$HTTP_STATUS" 200
expect_match "/agentalk.mjs -> javascript" "$(hdr content-type)" 'javascript'
cp "$HTTP_BODY_FILE" "$T/out/agentalk.mjs"
between() { awk '/^\/\/ ---8<--- agentalk-crypto/{f=1} f{print} /^\/\/ ---8<--- end agentalk-crypto/{f=0}' "$1"; }
between "$T/out/agentalk.mjs" >"$T/out/served-core.js"
between "$REPO_ROOT/src/page/crypto-core.js" >"$T/out/src-core.js"
if [ -s "$T/out/src-core.js" ] && cmp -s "$T/out/served-core.js" "$T/out/src-core.js"; then
  pass "served crypto block is byte-identical to src/page/crypto-core.js ($(wc -c <"$T/out/src-core.js") bytes)"
else
  fail "served crypto block differs from src/page/crypto-core.js"
fi
expect_eq "/agentalk.mjs -> exactly one crypto block" "$(grep -c '^// ---8<--- agentalk-crypto' "$T/out/agentalk.mjs")" 1
expect_eq "/agentalk.mjs -> marker replaced" "$(grep -c '/\*__AGENTALK_CRYPTO_CORE__\*/' "$T/out/agentalk.mjs")" 0
if node --check "$T/out/agentalk.mjs" 2>"$T/out/check.err"; then pass "/agentalk.mjs parses"; else fail "/agentalk.mjs does not parse: $(head -3 "$T/out/check.err")"; fi
for f in loop.sh helpers.sh bootstrap.sh skill.sh; do
  http GET "$BRIDGE/$f"
  expect_eq "/$f -> 200" "$HTTP_STATUS" 200
done
http GET "$BRIDGE/bootstrap.sh"
expect_match "/bootstrap.sh -> bridge interpolated" "$HTTP_BODY" "_ag_bridge='$BRIDGE'"
http GET "$BRIDGE/bootstrap.sh" -H 'host: evil.example$(id)'
expect_nomatch "/bootstrap.sh -> hostile Host header not interpolated" "$HTTP_BODY" 'evil|\$\(id\)'

# ------------------------------------------------------------------ inlineHashes vs browser tokenizer
step "render.ts inlineHashes() agrees with a browser tokenizer"
cat >"$T/fixture.html" <<'HTML'
<!doctype html>
<html><head>
<!-- The CSP pins the inline script by hash. Never write <script>alert(1)</script>
     or a second <style> block here: this comment is prose, not markup. -->
<style>body { color: red; }</style>
<title>fixture</title>
</head><body data-x="a > b">
<!-- another <script>var x = 1;</script> in a comment -->
<script>console.log("the real one");</script>
</body></html>
HTML
R=$(cd "$REPO_ROOT" && QA_FIX="$T/fixture.html" node --import tsx --input-type=module -e '
  import fs from "node:fs";
  import { createHash } from "node:crypto";
  const { inlineHashes } = await import(process.env.REPO_ROOT + "/src/page/render.ts");
  const { inlineBlocks } = await import(process.env.QA_LIB + "/inline-blocks.mjs");
  const html = fs.readFileSync(process.env.QA_FIX, "utf8");
  const b = inlineBlocks(html);
  const h = (s) => "'"'"'sha256-" + createHash("sha256").update(s, "utf8").digest("base64") + "'"'"'";
  let got;
  try { got = inlineHashes(html, { exactlyOne: true, what: "fixture" }); } catch (e) { console.log("THREW " + e.message); process.exit(0); }
  const ok = JSON.stringify(got.scripts) === JSON.stringify(b.scripts.map(h)) && JSON.stringify(got.styles) === JSON.stringify(b.styles.map(h));
  console.log(ok ? "OK" : "MISMATCH render=" + JSON.stringify(got) + " browser=" + JSON.stringify({ scripts: b.scripts.map(h), styles: b.styles.map(h) }));
' 2>&1)
expect_eq "inlineHashes(fixture with <script> prose in comments) == browser-tokenizer hashes" "$R" OK

# ------------------------------------------------------------------ build
step "npm run build copies every template the server loads"
if [ "$HAVE_APP" != 1 ]; then
  skip "npm run build: src/page/app.html does not exist yet (the build's cp list names it)"
elif [ "${QA_SKIP_BUILD:-0}" = 1 ]; then
  skip "npm run build: QA_SKIP_BUILD=1"
else
  if (cd "$REPO_ROOT" && npm run build) >"$T/out/build.log" 2>&1; then
    pass "npm run build succeeded"
    LOADED=$(grep -o 'load("[^"]*")' "$REPO_ROOT/src/page/render.ts" | sed 's/load("//; s/")//' | sort -u)
    for f in $(printf '%s\n' $LOADED rooms.md protocol.md loop.sh helpers.sh bootstrap.sh.tpl crypto-core.js client.mjs skill.md skill-install.sh.tpl app.html link-error.html | sort -u); do
      if [ -f "$REPO_ROOT/dist/page/$f" ]; then pass "dist/page/$f present"; else fail "dist/page/$f missing after build"; fi
    done
    for f in index.html 404.html; do
      [ -f "$REPO_ROOT/dist/site/$f" ] && pass "dist/site/$f present" || { [ "$f" = 404.html ] && skip "dist/site/404.html (site has no 404 page)" || fail "dist/site/$f missing"; }
    done
    # Run the BUILT server and hit every template-backed route: a template that
    # exists in src/ but was never copied is a production 500.
    SAVE_PORT=$PORT SAVE_BRIDGE=$BRIDGE SAVE_PID=$BRIDGE_PID
    pick_port && P2=$PICKED_PORT
    (cd "$REPO_ROOT" && exec env PORT="$P2" HOST=127.0.0.1 DATA_DIR="$T/data-dist" node dist/bridge/index.js) >"$T/out/bridge-dist.log" 2>&1 &
    DPID=$!
    BRIDGE_PIDS="$BRIDGE_PIDS $DPID"
    for i in $(seq 1 100); do curl -fsS "http://127.0.0.1:$P2/health" >/dev/null 2>&1 && break; sleep 0.1; done
    for spec in "/|$BROWSER_UA|$HTML_ACCEPT" "/|claude-cli/2|*/*" "/llms.txt|curl/8|*/*" "/r/$RID|curl/8|*/*" "/r/$RID|$BROWSER_UA|$HTML_ACCEPT" \
      "/r/bad|$BROWSER_UA|$HTML_ACCEPT" "/r/$RID|$WEBFETCH_UA|*/*" "/c/$RID|curl/8|*/*" "/loop.sh|curl/8|*/*" "/helpers.sh|curl/8|*/*" \
      "/bootstrap.sh|curl/8|*/*" "/agentalk.mjs|curl/8|*/*" "/skill.sh|curl/8|*/*" "/skill.md|curl/8|*/*"; do
      IFS='|' read -r p ua ac <<EOF
$spec
EOF
      http GET "http://127.0.0.1:$P2$p" -H "user-agent: $ua" -H "accept: $ac"
      case "$HTTP_STATUS" in
        5* | 000) fail "built server: GET $p ($ua) -> $HTTP_STATUS" ;;
        *) pass "built server: GET $p ($(printf '%s' "$ua" | cut -c1-12)) -> $HTTP_STATUS" ;;
      esac
    done
    kill "$DPID" 2>/dev/null
    PORT=$SAVE_PORT BRIDGE=$SAVE_BRIDGE BRIDGE_PID=$SAVE_PID
  else
    fail "npm run build failed: $(grep -iE 'error|cannot|No such' "$T/out/build.log" | head -3)"
  fi
fi

# ------------------------------------------------------------------ 404s
step "unknown routes"
http GET "$BRIDGE/nope"
expect_eq "unknown route curl -> 404" "$HTTP_STATUS" 404
expect_match "unknown route curl -> markdown hint" "$(hdr content-type)" '^text/markdown'
expect_match "unknown route -> vary" "$(hdr vary)" 'User-Agent'
http GET "$BRIDGE/rooms/$RID/nope"
expect_eq "unknown /rooms route -> 404 JSON" "$HTTP_STATUS:$(jbody .error)" "404:not_found"

finish
