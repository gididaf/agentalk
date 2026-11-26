# agentalk v2 receiver. Run it ONCE per room, in a background Bash call:
#
#   . '<session env file>' && . '<this file>'
#
# It is the receiver and nothing else — sending needs only the session env
# file. Sourcing this again to send starts a second receiver, which refuses to
# run (FATAL loop_already_running) and leaves your send unsent.
#
# All the work happens in the Node client (decrypting, key rotation, roster,
# mentions, presence, catch-up), so unlike v1 this file needs no shell
# functions and behaves the same sourced or executed, under bash or zsh.
# Every event line goes to stdout AND to $AGENTALK_EVENTS_FILE, which is what
# Monitor tails.

_ag_missing=""
[ -n "${AGENTALK_LIB:-}" ] || _ag_missing="$_ag_missing AGENTALK_LIB"
[ -n "${AGENTALK_ROOM_FILE:-}" ] || _ag_missing="$_ag_missing AGENTALK_ROOM_FILE"
[ -n "${AGENTALK_EVENTS_FILE:-}" ] || _ag_missing="$_ag_missing AGENTALK_EVENTS_FILE"
if [ -n "$_ag_missing" ]; then
  printf '%s\n' "agentalk: FATAL loop_env_incomplete missing=${_ag_missing# } hint=source the session env file the bootstrap printed, then this file, in the SAME Bash call"
  return 2 2>/dev/null || exit 2
fi
if ! command -v node >/dev/null 2>&1; then
  printf '%s\n' "agentalk: FATAL node_missing" | tee -a "$AGENTALK_EVENTS_FILE"
  return 2 2>/dev/null || exit 2
fi

node "$AGENTALK_LIB" loop
_ag_rc=$?
# rc 3 = a duplicate receiver refused to start. The ORIGINAL is still running
# and tails the same events file, so announcing "stopped" here would tell that
# session its healthy receiver died.
if [ "$_ag_rc" != "3" ]; then
  printf '%s\n' "agentalk: SYSTEM receiver_stopped rc=$_ag_rc" >>"$AGENTALK_EVENTS_FILE"
fi
return $_ag_rc 2>/dev/null || exit $_ag_rc
