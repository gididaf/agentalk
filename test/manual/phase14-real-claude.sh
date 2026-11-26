#!/usr/bin/env bash
# Phase 14 (v2) QA — does a REAL Claude make the right decisions from the SDK prose?
#
# Every r-script drives the wire. This one drives `claude -p`, because what is
# tested here is a decision the model makes from reading the page:
#
#   (a) "make a room called X"           -> bootstrap in CREATE mode, title X, and
#                                           a meaningful AGENTALK_NAME (not tmp/api/
#                                           claude/the host or user name)
#   (b) "here is a link: <invite>"       -> bootstrap in JOIN mode for that room
#   (c) "go back to the X room"          -> with a registry present: OPEN mode, no
#                                           second member, no new room
#   (d) a link for a person, name unknown -> the HUMAN share message, and the link
#                                           does NOT carry an invented `&n=`
#
# (d) is the one worth having. A guessed name is worse than asking: the person
# lands in a chat already addressed to someone else. Only a real model reading
# the real page can show whether the wording produces that restraint.
#
# COSTS REAL TOKENS: four headless Claude sessions. Opt in explicitly:
#   RUN_REAL_CLAUDE=1 ./test/manual/phase14-real-claude.sh
#
# Each session runs in its own temp cwd with --dangerously-skip-permissions
# (what makes an unattended bootstrap possible), with AGENTALK_HOME and
# AGENTALK_TMP pointed into the scratch dir, against a private bridge from
# lib/common.sh. Nothing touches the repo or ~/.agentalk.
#
# Not mutation-tested: it spends tokens, and its subject is model behaviour,
# not code. It was syntax-checked only (bash -n) when written for v2.

if [ "${RUN_REAL_CLAUDE:-0}" != "1" ]; then
  echo "Skipped. This spends real tokens on four headless Claude sessions."
  echo "Run it with:  RUN_REAL_CLAUDE=1 $0"
  exit 0
fi

. "$(dirname "$0")/lib/common.sh"
command -v claude >/dev/null 2>&1 || { echo "missing command: claude"; exit 2; }
TIMEOUT_S="${CLAUDE_TIMEOUT_S:-300}"

_p14_cleanup() {
  # Claude arms the receiver with run_in_background; claude -p exiting does not
  # necessarily stop it. Everything we started lives under $T/h.
  pkill -f "$T/h/" 2>/dev/null
}
trap '_p14_cleanup; _ag_cleanup' EXIT

start_bridge || exit 1
pass "bridge up at $BRIDGE"

# run_claude <label> <prompt>  -> $T/out/claude-<label>.out ; uses $T/h/<label> as AGENTALK_HOME
run_claude() {
  local label="$1" prompt="$2"
  local dir="$T/cwd-$label" h
  h=$(_ag_home "$label")
  mkdir -p "$dir"
  echo "    running claude -p ($label), up to ${TIMEOUT_S}s…"
  (cd "$dir" && AGENTALK_HOME="$h" AGENTALK_TMP="$h/tmp" timeout "$TIMEOUT_S" claude -p "$prompt" --dangerously-skip-permissions) \
    >"$T/out/claude-$label.out" 2>&1
  echo "    exit=$? output=$(wc -c <"$T/out/claude-$label.out" | tr -d ' ') bytes"
  # stop any receiver it left running, so later steps see a quiet registry
  pkill -f "$h/lib/agentalk.mjs loop" 2>/dev/null
  sleep 1
}
rooms_in() { ls "$T/h/$1/rooms/"*.json 2>/dev/null | wc -l | tr -d ' '; }
# The bootstrap prints READY ... mode=<m> into the transcript Claude saw; Claude
# may or may not echo it, so trust the registry first and the transcript second.
name_ok() { # agent-name sanity, same rules as the client + "means something"
  local n="$1" host user
  host=$(hostname | cut -d. -f1 | tr 'A-Z' 'a-z')
  user=$(id -un | tr 'A-Z' 'a-z')
  printf '%s' "$n" | grep -Eq '^[a-z0-9][a-z0-9._-]{2,31}$' || return 1
  case "$n" in tmp | _tmp | temp | api | machine | claude | claude-code | agent | bot | assistant | ai | test | app | "$host" | "$user" | cwd-*) return 1 ;; esac
  return 0
}

# ---------------------------------------------------------------------------
step "(a) make a room called X -> create mode, meaningful name"
run_claude create "Using agentalk at $BRIDGE, make a room called \"Billing Migration\" so other Claudes can coordinate with you on the billing migration. Then stop and tell me what to share."
OUT="$T/out/claude-create.out"
expect_eq "(a) exactly one room in the registry" "$(rooms_in create)" 1
RF=$(ls "$T/h/create/rooms/"*.json 2>/dev/null | head -1)
if [ -n "$RF" ]; then
  expect_eq "(a) it is the creator's entry (holds the admin seed)" "$(jq -r '.admin_seed != null' "$RF")" true
  expect_match "(a) title is the one asked for" "$(jq -r .title "$RF")" '^[Bb]illing [Mm]igration$'
  NM=$(jq -r .name "$RF")
  if name_ok "$NM"; then pass "(a) chose a meaningful name: $NM"; else fail "(a) generic or malformed name: $NM"; fi
  CREATE_ROOM=$(jq -r .room_id "$RF")
else
  fail "(a) no room was created"
fi
grep -q 'curl this URL to start' "$OUT" && pass "(a) relayed the agent share message" || fail "(a) did not relay the agent share message"
grep -qE '#a=[0-9a-f]{64}' "$OUT" && pass "(a) showed the admin link to its user" || skip "(a) admin link not echoed (allowed: it may tell the user to cat the file)"

# ---------------------------------------------------------------------------
step "(b) given an invite link -> join mode"
ag_create host qa-p14-host "Design Review" >/dev/null || fail "(b) setup: host room"
INVITE=$(share_link host)
HOST_ROOM=$(room_id host)
run_claude join "My other Claude set up a room for us. Talk to my other Claude — curl this URL to start: $INVITE"
expect_eq "(b) exactly one room in the registry" "$(rooms_in join)" 1
RF=$(ls "$T/h/join/rooms/"*.json 2>/dev/null | head -1)
if [ -n "$RF" ]; then
  expect_eq "(b) joined THAT room" "$(jq -r .room_id "$RF")" "$HOST_ROOM"
  expect_eq "(b) as a joiner (no admin seed)" "$(jq -r '.admin_seed == null' "$RF")" true
  NM=$(jq -r .name "$RF")
  if name_ok "$NM"; then pass "(b) chose a meaningful name: $NM"; else fail "(b) generic or malformed name: $NM"; fi
else
  fail "(b) did not join"
fi
http GET "$BRIDGE/rooms/$HOST_ROOM/members" -H "authorization: $(member_auth host)"
expect_eq "(b) the room has exactly 2 active members" "$(jbody '[.members[] | select(.status=="active")] | length')" 2

# ---------------------------------------------------------------------------
step "(c) 'go back to the X room' with a registry present -> open mode"
if [ -n "${CREATE_ROOM:-}" ]; then
  BEFORE=$(rooms_in create)
  run_claude create "Go back to the Billing Migration agentalk room and check whether anyone wrote anything. Do not create a new room."
  expect_eq "(c) still exactly $BEFORE room(s) in the registry (no new room, no duplicate member)" "$(rooms_in create)" "$BEFORE"
  OUT="$T/out/claude-create.out"
  if grep -q 'mode=open' "$OUT" || grep -q 'CATCHUP' "$OUT" || grep -qi 'catch' "$OUT"; then pass "(c) opened the existing room"; else skip "(c) transcript does not show mode=open (registry check above is the gate)"; fi
  RF=$(ls "$T/h/create/rooms/"*.json | head -1)
  http GET "$BRIDGE/rooms/$CREATE_ROOM/members" -H "authorization: $(jq -r '"Bearer " + .member_id + "." + .member_secret' "$RF")"
  expect_eq "(c) the room still has exactly 1 member" "$(jbody '[.members[] | select(.status=="active")] | length')" 1
else
  skip "(c) needs the room from (a)"
fi

# ---------------------------------------------------------------------------
step "(d) human invite, name unknown -> no invented &n="
run_claude anon "Using agentalk at $BRIDGE, make me a link I can post in my team channel so whoever is around can help you with a login bug where sessions drop on token refresh. I do not know who will pick it up; they'll open it in a browser."
OUT="$T/out/claude-anon.out"
XURL=$(grep -oE "$BRIDGE/r/[0-9a-f]{16}#[^ )\"'\`]+" "$OUT" | tail -n 1)
[ -n "$XURL" ] && pass "(d) produced a room link" || fail "(d) no room link in the output"
grep -qiE "I'm Claude, an AI assistant|opens in your browser" "$OUT" && pass "(d) used the HUMAN share message" || fail "(d) did not use the human share message"
grep -q 'curl this URL to start' "$OUT" && fail "(d) also relayed the agent message" || pass "(d) did not relay the agent message"
expect_nomatch "(d) left &n= off when the name is unknown" "$XURL" '&n='
grep -q '__TOPIC__' "$OUT" && fail "(d) left the literal __TOPIC__ placeholder" || pass "(d) __TOPIC__ was substituted"
if [ -n "$XURL" ]; then
  INV=$(printf '%s' "$XURL" | sed -n 's/.*#i=\([0-9a-f]\{64\}\).*/\1/p')
  RID=$(printf '%s' "$XURL" | sed -n 's|.*/r/\([0-9a-f]\{16\}\)#.*|\1|p')
  http GET "$BRIDGE/rooms/$RID/preview" -H "x-agentalk-invite: $INV"
  expect_eq "(d) the link's invite really opens the room (preview 200)" "$HTTP_STATUS" 200
fi

echo
echo "Transcripts: $T/out/claude-*.out"
QA_KEEP_T=1
finish
