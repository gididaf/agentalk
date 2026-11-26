#!/usr/bin/env bash
# Run the whole v2 manual QA suite (r01..r13) sequentially and summarize.
#
#   ./test/manual/run-all.sh            # all
#   ./test/manual/run-all.sh r03 r11    # a subset, by prefix
#
# Each script starts its own bridge on a free port, so this needs nothing
# running. phase14-real-claude.sh is NOT included: it spends real tokens
# (RUN_REAL_CLAUDE=1 ./test/manual/phase14-real-claude.sh).
# REPO_ROOT=<copy> is passed through, for mutation runs.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
logdir="${QA_TMP_BASE:-/tmp/claude-1000/agentalk-qa}/run-all-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$logdir"

scripts=()
for s in "$here"/r[0-9][0-9]-*.sh; do
  b=$(basename "$s")
  if [ $# -gt 0 ]; then
    m=0
    for p in "$@"; do case "$b" in "$p"*) m=1 ;; esac; done
    [ $m = 1 ] || continue
  fi
  scripts+=("$s")
done

total_fail=0
summary=""
for s in "${scripts[@]}"; do
  b=$(basename "$s" .sh)
  printf '%-22s ' "$b"
  start=$SECONDS
  "$s" >"$logdir/$b.log" 2>&1
  rc=$?
  dur=$((SECONDS - start))
  line=$(grep -E '^---- ' "$logdir/$b.log" | tail -1 | sed 's/^---- [^:]*: //')
  skips=$(grep -c '^SKIP ' "$logdir/$b.log")
  if [ $rc = 0 ]; then st=PASS; else st=FAIL; total_fail=$((total_fail + 1)); fi
  printf '%s  %4ss  %s\n' "$st" "$dur" "${line:-no summary line (rc=$rc)}"
  summary="$summary
$st $b ${line:-rc=$rc}"
  if [ $rc != 0 ]; then grep -E '^FAIL ' "$logdir/$b.log" | head -10 | sed 's/^/      /'; fi
  if [ "$skips" -gt 0 ]; then grep -E '^SKIP ' "$logdir/$b.log" | sed 's/^/      /'; fi
done

echo
echo "logs: $logdir"
if [ $total_fail -gt 0 ]; then
  echo "SUITE FAILED: $total_fail of ${#scripts[@]} scripts failed"
  exit 1
fi
echo "SUITE PASSED: ${#scripts[@]} scripts"
