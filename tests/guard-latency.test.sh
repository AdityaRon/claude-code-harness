#!/usr/bin/env bash
# Every Bash guard runs on every Bash call, so a slow one is felt everywhere.
# Short test commands cannot show it: bash 3.2's ${var//…} once took git-guard
# 30 s on an 8,000-byte command while every suite passed.
set -u
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
export CLAUDE_AUDIT_LOG="$TMP/audit.log" CLAUDE_GUARD_TIMING_LOG="$TMP/timing.log"
LIMIT=${GUARD_LATENCY_LIMIT:-10}
WALL_CAP=${GUARD_LATENCY_WALL_CAP:-120}
WALL_LIMIT=${GUARD_LATENCY_WALL_LIMIT:-}   # CI sets it: wall time there is not a busy machine's
PASS=0; FAIL=0

# LIMIT is CPU time (user + system, of the hook and all it waited for), not wall time:
# the slowdowns guarded here (#304's 155 s) burn CPU, and a busy machine stretches wall
# time (an install was refused at load 15 to 25 on 2026-12-01). A stall that burns no
# CPU shows only against WALL_LIMIT, which CI sets. WALL_CAP stops a hang, group and all.
timed() {   # timed HOOK PAYLOAD LABEL
  local r cpu wall hung st why=""
  r=$(printf '%s' "$2" | perl -MTime::HiRes=time -e '
    my $cap = shift; my $t0 = time; my $pid = fork; defined $pid or exit 2;
    if (!$pid) { setpgrp(0, 0); open STDOUT, ">", "/dev/null"; open STDERR, ">", "/dev/null"; exec @ARGV or exit 127 }
    my $hung = 0; local $SIG{ALRM} = sub { $hung = 1; kill "TERM", -$pid; sleep 2; kill "KILL", -$pid }; alarm $cap;
    waitpid $pid, 0; my $st = $? >> 8; alarm 0; my @t = times;
    printf "%.2f %.2f %d %d", $t[2] + $t[3], time - $t0, $hung, $st' "$WALL_CAP" bash "hooks/$1.sh")
  read -r cpu wall hung st <<< "$r"
  if [[ "$hung" != 0 ]]; then why="stopped after ${WALL_CAP}s wall"
  elif [[ "$st" != 0 ]]; then why="exit ${st:-?}"
  elif ! perl -e "exit !($cpu < $LIMIT)"; then why="${cpu}s CPU, limit ${LIMIT}s; ${wall}s wall"
  elif [[ -n "$WALL_LIMIT" ]] && ! perl -e "exit !($wall < $WALL_LIMIT)"; then why="${wall}s wall, limit ${WALL_LIMIT}s; ${cpu}s CPU"
  fi
  if [[ -z "$why" ]]; then echo "  OK (${cpu}s CPU, ${wall}s wall): $3"; PASS=$((PASS + 1))
  else echo "  FAIL ($why): $3"; FAIL=$((FAIL + 1)); fi
}
each_guard() {
  local payload g
  payload=$(jq -nc --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c},cwd:"/repo",session_id:"00000000-test"}')
  for g in env-guard git-guard interpreter-guard kubectl-guard network-guard rm-guard config-guard bash-guards tcc-check; do
    timed "$g" "$payload" "$g"
  done
}

# About 12 KB, past the early exits: git words, quotes, parens, $( and a path
# under ~/.claude, inside a commit message heredoc.
BODY=$(for i in $(seq 1 160); do
  printf 'line %d: "quoted (text)" it'\''s $(date) | git add and push to ~/.claude/x\n' "$i"
done)
CMD="cd /repo && git commit -F - <<'EOF'
$BODY
EOF"
echo "=== each Bash guard finishes a ${#CMD}-byte command in under ${LIMIT}s ==="
each_guard "$CMD"

echo ""
echo "=== tcc-check runs on every Bash result: a ${#CMD}-byte result holding its trigger, in under ${LIMIT}s ==="
# The common path is one substring test; this is the other one, jq and all.
RESP=$(jq -nc --arg s "$CMD"$'\n'"ls: /repo/x: Operation not permitted" '{stdout:$s, stderr:"", interrupted:false}')
POST=$(jq -nc --arg c "$CMD" --argjson r "$RESP" \
  '{tool_name:"Bash",hook_event_name:"PostToolUse",tool_input:{command:$c},tool_response:$r,cwd:"/repo",session_id:"00000000-test"}')
timed tcc-check "$POST" "tcc-check on a result that holds the trigger"

echo ""
# An inline script whose strings hold backticks, parens and quotes, in a
# command that names kubectl: kubectl-guard once looped forever on one.
PY=$(for i in $(seq 1 40); do
  printf 'old%d = """  e=(-e '\''s/\\\\$\\\\(/ $( /g; s/`/ ` /g'\'')"""\nprint(f"step {%d}: `make` (done)")\n' "$i" "$i"
done)
CMD="python3 - lib.sh <<'EOF'
$PY
EOF
kubectl get pods; git status; rm -f notes.tmp"
echo "=== and a ${#CMD}-byte inline python script ==="
each_guard "$CMD"

echo ""
# A rule off in auto mode (hooks/lib/auto-off.sh) beside a long heredoc. Until
# #237 step 9 shadow mode logged such a hit, in a UTF-8 locale as on
# a Mac. With shadow_note's old ${c//…}, interpreter-guard took 155 s on this one
# under en_US.UTF-8 and 32 s under C; 0.2 s without it (bash 3.2, Apple M2, load 4
# to 7). bash 5 may not be quadratic there, so the macOS runner is the one that sees it.
U8=$(locale -a 2>/dev/null | grep -ixE 'en_US\.utf-?8|c\.utf-?8' | head -n 1)
PY=$(printf 'import os\nhome = os.environ.get("HOME", "")\n'; for i in $(seq 1 258); do
  printf 'row_%d = {"name": "item %d", "tags": ["a", "b"]}\n' "$i" "$i"
done)
CMD="cd /repo && python3 - <<'PY'
$PY
PY"
if [[ -z "$U8" ]]; then
  echo "  SKIP: no UTF-8 locale in locale -a, for the ${#CMD}-byte heredoc"
else
  # network-guard's remote-copy is off in auto mode, so the guard reads on past it
  # through the long command; in default mode it asks there.
  SCMD="scp a.txt u@h.example:/x; $CMD"
  for m in auto default; do
    want=allow; [[ $m == default ]] && want=ask
    echo "=== remote-copy, $m mode, on a ${#SCMD}-byte command with that heredoc under $U8, in under ${LIMIT}s ==="
    payload=$(jq -nc --arg c "$SCMD" --arg m "$m" '{tool_name:"Bash",tool_input:{command:$c},cwd:"/repo",session_id:"00000000-test",permission_mode:$m}')
    for g in network-guard bash-guards; do
      LC_ALL=$U8 timed "$g" "$payload" "$g"
      d=$(printf '%s' "$payload" | LC_ALL=$U8 bash "hooks/$g.sh" 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null)
      [[ "${d:-allow}" == "$want" ]] && { echo "  OK: $g answers $want"; PASS=$((PASS + 1)); } \
        || { echo "  FAIL: $g answered ${d:-nothing}, not $want"; FAIL=$((FAIL + 1)); }
    done
  done
  # Outside auto mode interpreter-guard runs and asks on it, and in time.
  echo "=== interpreter-guard's ask on the ${#CMD}-byte heredoc in default mode under $U8, in under ${LIMIT}s ==="
  payload=$(jq -nc --arg c "$CMD" '{tool_name:"Bash",tool_input:{command:$c},cwd:"/repo",session_id:"00000000-test",permission_mode:"default"}')
  for g in interpreter-guard bash-guards; do
    LC_ALL=$U8 timed "$g" "$payload" "$g"
    d=$(printf '%s' "$payload" | LC_ALL=$U8 bash "hooks/$g.sh" 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null)
    [[ "$d" == ask ]] && { echo "  OK: $g asks"; PASS=$((PASS + 1)); } \
      || { echo "  FAIL: $g answered ${d:-nothing}, not ask"; FAIL=$((FAIL + 1)); }
  done
fi

echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
[[ $FAIL -eq 0 ]]
