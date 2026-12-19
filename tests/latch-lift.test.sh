#!/usr/bin/env bash
# Tests for hooks/latch-lift.sh (UserPromptSubmit): a latch the model was told of
# (an `armed` line) goes at the next prompt; an unarmed one is armed and kept for
# the turn, so a reboot latch outlives the prompt that resumes its session. With
# no latch the hook starts no program and no subshell.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
# shellcheck source-path=SCRIPTDIR source=lib.sh
source tests/lib.sh || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" CLAUDE_HARNESS_STATE="$TMP/hstate"
HS=$CLAUDE_HARNESS_STATE KL="$TMP/hstate/kill-latch" RL="$TMP/hstate/reboot-latch"
mkdir -p "$HOME/.claude" "$KL" "$RL"
HOOK=hooks/latch-lift.sh
FUTURE=$(( $(date +%s) + 3600 ))
prompt() {   # prompt SID [PROMPT TEXT]: the hook's stdout, then rc=N
  jq -nc --arg s "$1" --arg p "${2:-go on}" \
    '{session_id:$s, transcript_path:"/t.jsonl", cwd:"/w", permission_mode:"auto", hook_event_name:"UserPromptSubmit", prompt:$p}' \
    | bash "$HOOK"; echo "rc=$?"
}
gone() { [[ ! -e "$2" ]] && pass "$1" || fail "$1" "still there: $(cat "$2")"; }
kept() { [[ -e "$2" ]] && pass "$1" || fail "$1" "gone"; }

echo "=== no latch: nothing written, nothing said ==="
OUT=$(prompt p0)
[[ "$OUT" == "rc=0" ]] && pass "exit 0 and no stdout (it would be context)" || fail "no latch" "[$OUT]"
[[ -z "$(find "$KL" "$RL" -type f)" ]] && pass "and no file made" || fail "no latch: files" "$(find "$KL" "$RL" -type f)"

echo ""
echo "=== a latch the model was told of goes at the next prompt; an untold one waits a turn ==="
printf '%s\ntcc-check 2026-12-19T08:47:30Z\nExit code 137 from: pytest\narmed\n' "$FUTURE" > "$KL/p1"
[[ "$(prompt p1)" == "rc=0" ]] && pass "an armed kill latch: exit 0, silent" || fail "armed kill latch" "output"
gone "an armed kill latch (tcc-check told the model): lifted" "$KL/p1"
printf '%s\nmem-monitor 2026-12-19T00:47:00-0800\nMemory: pid 45288\n' "$FUTURE" > "$KL/p2"
prompt p2 >/dev/null
kept "a monitor latch no hook has told the model of: kept for this turn" "$KL/p2"
[[ "$(sed -n 4p "$KL/p2")" == armed ]] && pass "and armed" || fail "armed by the prompt" "$(cat "$KL/p2")"
prompt p2 >/dev/null
gone "the next prompt lifts it" "$KL/p2"

echo ""
echo "=== the reboot latch outlives the prompt that resumes its session ==="
# As session-start.sh writes it (tests/session-start.test.sh checks the shape).
printf '%s\nthis Mac restarted at Sat Dec 19 01:00:50 2026 while this session was busy\n' "$FUTURE" > "$RL/p3"
prompt p3 "continue" >/dev/null
kept "the resuming prompt keeps it: this turn's Bash is held" "$RL/p3"
prompt p3 "yes, restart the tests" >/dev/null
gone "the user's answer lifts it" "$RL/p3"

echo ""
echo "=== only this session's, only a session id that names a file ==="
printf '%s\nx\narmed\n' "$FUTURE" > "$KL/other"; printf '%s\nx\narmed\n' "$FUTURE" > "$RL/other"
prompt p4 >/dev/null
kept "another session's kill latch stays" "$KL/other"
kept "and its reboot latch" "$RL/other"
printf '%s\nx\narmed\n' "$FUTURE" > "$HS/armed-outside"
prompt "../armed-outside" >/dev/null
kept "a session id that is a path removes nothing" "$HS/armed-outside"
printf '%s\nx\narmed\n' "$FUTURE" > "$KL/p5"
jq -nc --arg p "$(printf '%0300000d' 0)" '{prompt:$p, hook_event_name:"UserPromptSubmit", session_id:"p5"}' | bash "$HOOK"
gone "a 300 KB prompt before the session id: read whole, the latch lifted" "$KL/p5"

echo ""
echo "=== counted: no latch starts no program and no subshell; a lift starts one rm ==="
XSH="$TMP/xshim" XLOG="$TMP/xlog"; mkdir -p "$XSH"
for n in jq date mkdir mv rm head cat sed grep tr; do
  r=$(command -v "$n" 2>/dev/null) || continue
  printf '#!/bin/sh\necho %s >> "%s"\nexec "%s" "$@"\n' "$n" "$XLOG" "$r" > "$XSH/$n"; chmod +x "$XSH/$n"
done
xcount() {   # xcount SID: XE programs, XW which, XS subshells
  local pl; pl=$(jq -nc --arg s "$1" '{session_id:$s, hook_event_name:"UserPromptSubmit", prompt:"x"}')
  : > "$XLOG"
  printf '%s' "$pl" | PATH="$XSH:$PATH" bash "$HOOK" >/dev/null 2>&1
  XE=$(wc -l < "$XLOG" | tr -d ' ') XW=$(sort "$XLOG" | uniq -c | tr -s ' \n' ' ')
  XS=$(printf '%s' "$pl" | PS4='+@${BASH_SUBSHELL}@ ' bash -x "$HOOK" 2>&1 >/dev/null \
    | sed -n 's/^+*@\([0-9]*\)@.*/\1/p' | awk 'BEGIN { p = 0 } { if ($1 > p) n += $1 - p; p = $1 } END { print n + 0 }')
}
xcount p6
[[ "$XE" == 0 && "$XS" == 0 ]] && pass "no latch: no program, no subshell" || fail "no latch: process count" "$XE programs ($XW), $XS subshells"
printf '%s\nx\n' "$FUTURE" > "$KL/p6"
xcount p6
[[ "$XE" == 0 && "$XS" == 0 ]] && pass "arming a latch: no program, no subshell" || fail "arming: process count" "$XE programs ($XW), $XS subshells"
printf '%s\nx\narmed\n' "$FUTURE" > "$KL/p6"
: > "$XLOG"; jq -nc '{session_id:"p6", prompt:"x"}' | PATH="$XSH:$PATH" bash "$HOOK" >/dev/null 2>&1
[[ "$(cat "$XLOG")" == rm ]] && pass "lifting one: one rm" || fail "lifting: process count" "$(tr '\n' ' ' < "$XLOG")"

echo ""
results
