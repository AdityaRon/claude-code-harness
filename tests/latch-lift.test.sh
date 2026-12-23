#!/usr/bin/env bash
# Tests for hooks/latch-lift.sh (UserPromptSubmit): a latch the model was told of
# (an `armed` line) goes at the next prompt; an unarmed one is armed and kept for
# the turn, so a reboot latch outlives the prompt that resumes its session; arming
# a kill latch tells the model on stdout. With no latch the hook starts no program
# and no subshell, and leaves the payload unread.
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
OUT=$(prompt p2)
kept "a monitor latch no hook has told the model of: kept for this turn" "$KL/p2"
[[ "$(sed -n 4p "$KL/p2")" == armed ]] && pass "and armed" || fail "armed by the prompt" "$(cat "$KL/p2")"
# The arming step is the telling: stdout is the model's context.
[[ "$OUT" == "memory-stop: mem-monitor found a process in this session's work"*"(2026-12-19T00:47:00-0800)"* ]] \
  && pass "and the prompt that arms it tells the model, on stdout" || fail "armed untold" "[$OUT]"
[[ "$OUT" == *"holding at least half of RAM, under memory pressure"*"its output is incomplete. Discard it."* ]] \
  && pass "and names today's rule, and that a partial output is not a result" || fail "latch text" "$OUT"
[[ "$OUT" == *"do not commit, push or merge this turn: git-guard denies"*"$KL/p2 exists"* && "$OUT" == *"mem-monitor's alert: Memory: pid 45288"* \
   && "$OUT" == *"lifts at the user's next prompt"* && "$OUT" == *$'\nrc=0' ]] \
  && pass "with what not to do, the latch, the monitor's alert, and exit 0" || fail "notice text" "[$OUT]"
OUT=$(prompt p2)
gone "the next prompt lifts it" "$KL/p2"
[[ "$OUT" == "rc=0" ]] && pass "and says nothing then" || fail "lift is silent" "[$OUT]"
# A subagent's 137: tcc-check told the subagent and left the latch unarmed.
printf '%s\ntcc-check 2026-12-19T08:47:30Z\nExit code 137 from: python3 -m pytest\n' "$FUTURE" > "$KL/p7"
OUT=$(prompt p7)
[[ "$OUT" == "memory-stop: a command in this session was ended by SIGKILL (Exit code 137 from: python3 -m pytest; tcc-check 2026-12-19T08:47:30Z)"* \
   && "$(sed -n 4p "$KL/p7")" == armed ]] \
  && pass "a 137 only a subagent was told of: armed, and the main model told" || fail "subagent 137" "[$OUT] $(cat "$KL/p7")"
[[ "$OUT" != *"mem-monitor's alert"* ]] && pass "with no monitor alert quoted" || fail "137 quotes an alert" "[$OUT]"
rm -f "$KL/p7"
printf '%s\nmem-monitor 2026-12-19T00:47:00-0800\nMemory: pid 1\n' "$(( $(date +%s) - 5 ))" > "$KL/p8"
OUT=$(prompt p8)
[[ "$OUT" == "rc=0" && ! -e "$KL/p8" ]] && pass "an unarmed latch past its 6 h: removed, not told" || fail "expired untold" "[$OUT] $(cat "$KL/p8" 2>&1)"
printf 'garbage\nmem-monitor x\ny\n' > "$KL/p8"
OUT=$(prompt p8)
[[ "$OUT" == "rc=0" && "$(cat "$KL/p8")" == $'garbage\nmem-monitor x\ny' ]] \
  && pass "a latch it cannot read: not told, not armed (git-guard ignores it too)" || fail "garbage latch" "[$OUT] $(cat "$KL/p8")"
rm -f "$KL/p8"

echo ""
echo "=== the reboot latch outlives the prompt that resumes its session ==="
# As session-start.sh writes it (tests/session-start.test.sh checks the shape).
printf '%s\nthis Mac restarted at Sat Dec 19 01:00:50 2026 while this session was busy\n' "$FUTURE" > "$RL/p3"
OUT=$(prompt p3 "continue")
kept "the resuming prompt keeps it: this turn's Bash is held" "$RL/p3"
[[ "$OUT" == "rc=0" && "$(sed -n 3p "$RL/p3")" == armed ]] \
  && pass "armed silently: session-start told the model" || fail "reboot latch arming" "[$OUT] $(cat "$RL/p3")"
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
# Built by printf, a builtin: a 300 KB argument to jq is over Linux's 128 KB limit for
# one argument (MAX_ARG_STRLEN), so jq never ran there. Digits need no JSON escaping.
printf '{"prompt":"%0300000d","hook_event_name":"UserPromptSubmit","session_id":"p5"}' 0 | bash "$HOOK"
gone "a 300 KB prompt before the session id: read whole, the latch lifted" "$KL/p5"

echo ""
echo "=== counted: no latch starts no program and no subshell, and leaves the payload unread; a lift starts one rm ==="
XSH="$TMP/xshim" XLOG="$TMP/xlog"; mkdir -p "$XSH"
for n in jq date mkdir mv rm head cat sed grep tr; do
  r=$(command -v "$n" 2>/dev/null) || continue
  printf '#!/bin/sh\necho %s >> "%s"\nexec "%s" "$@"\n' "$n" "$XLOG" "$r" > "$XSH/$n"; chmod +x "$XSH/$n"
done
xcount() {   # xcount SID: XE programs, XW which, XS subshells, XR the trace's reads of stdin
  local pl tr; pl=$(jq -nc --arg s "$1" '{session_id:$s, hook_event_name:"UserPromptSubmit", prompt:"x"}')
  : > "$XLOG"
  printf '%s' "$pl" | PATH="$XSH:$PATH" bash "$HOOK" >/dev/null 2>&1
  XE=$(wc -l < "$XLOG" | tr -d ' ') XW=$(sort "$XLOG" | uniq -c | tr -s ' \n' ' ')
  tr=$(printf '%s' "$pl" | PS4='+@${BASH_SUBSHELL}@ ' bash -x "$HOOK" 2>&1 >/dev/null)
  # No marker: this bash ignored PS4 from the environment (it does as root), so the
  # trace counts nothing. Unread, so each count check fails rather than reading 0.
  grep -q '^+*@[0-9]*@ ' <<<"$tr" || { XS=unread XR=unread; return; }
  XS=$(printf '%s\n' "$tr" | sed -n 's/^+*@\([0-9]*\)@.*/\1/p' | awk 'BEGIN { p = 0 } { if ($1 > p) n += $1 - p; p = $1 } END { print n + 0 }')
  XR=$(printf '%s\n' "$tr" | grep -c "^+*@[0-9]*@ read -r -d ''")
}
rm -f "$KL"/* "$RL"/*
xcount p6
[[ "$XE" == 0 && "$XS" == 0 ]] && pass "no latch on the machine: no program, no subshell" || fail "no latch: process count" "$XE programs ($XW), $XS subshells"
[[ "$XR" == 0 ]] && pass "and the payload is not read" || fail "no latch: payload read" "$XR reads"
printf '%s\nx\narmed\n' "$FUTURE" > "$RL/other"
xcount p6
[[ "$XE" == 0 && "$XS" == 0 && "$XR" == 1 ]] && pass "another session's latch: the payload read, still no program" \
  || fail "other's latch: count" "$XE programs ($XW), $XS subshells, $XR reads"
rm -f "$RL/other"
printf '%s\nx\n' "$FUTURE" > "$RL/p6"
xcount p6
[[ "$XE" == 0 && "$XS" == 0 ]] && pass "arming a reboot latch: no program, no subshell" || fail "arming: process count" "$XE programs ($XW), $XS subshells"
rm -f "$RL/p6"
printf '%s\nx\n' "$FUTURE" > "$KL/p6"
xcount p6
if [[ -n "$(bash -c 'echo ${EPOCHSECONDS:-}')" ]]; then XT=0; else XT=1; fi   # bash 3.2 has no clock but date
[[ "$XE" == "$XT" && "$XS" =~ ^[0-9]+$ && "$XS" -le "$XT" && ( "$XT" == 0 || "$XW" == " 1 date " ) ]] \
  && pass "arming and telling a kill latch: $XT date (bash 3.2 only), nothing else" || fail "telling: process count" "$XE programs ($XW), $XS subshells"
printf '%s\nx\narmed\n' "$FUTURE" > "$KL/p6"
: > "$XLOG"; jq -nc '{session_id:"p6", prompt:"x"}' | PATH="$XSH:$PATH" bash "$HOOK" >/dev/null 2>&1
[[ "$(cat "$XLOG")" == rm ]] && pass "lifting one: one rm" || fail "lifting: process count" "$(tr '\n' ' ' < "$XLOG")"

echo ""
results
