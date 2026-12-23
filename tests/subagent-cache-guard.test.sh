#!/usr/bin/env bash
# Tests for subagent-cache-guard.sh
set -u
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
export CLAUDE_AUDIT_LOG="$TMP/audit.log" HOME="$TMP/home" CLAUDE_SUBAGENT_CACHE_DIR="$TMP/state"
unset CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL ENABLE_PROMPT_CACHING_1H FORCE_PROMPT_CACHING_5M CLAUDE_SUBAGENT_MAX_COLD_STARTS
mkdir -p "$HOME/.claude"
HOOK="$PWD/hooks/subagent-cache-guard.sh"
PASS=0; FAIL=0

# call LABEL EXPECT [AGENT]: one tool call by AGENT (none: a main-session call).
call() {
  local label="$1" expect="$2" agent="${3:-}" out got
  out=$(jq -nc --arg a "$agent" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:"ls"},session_id:"s1"}
    + (if $a == "" then {} else {agent_id:$a, agent_type:"general-purpose"} end)' | bash "$HOOK" 2>/dev/null)
  got=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // "allow"' 2>/dev/null)
  [[ -z "$got" ]] && got=allow
  if [[ "$got" == "$expect" ]]; then echo "  OK ($expect): $label"; PASS=$((PASS+1))
  else echo "  FAIL (expected=$expect got=$got): $label"; FAIL=$((FAIL+1)); fi
  REASON=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason // ""' 2>/dev/null)
}
# ago AGENT SECONDS [GAPS] [STOPPED]: the agent's last call was SECONDS ago.
ago() { printf '%s %s %s\n' "$(( $(date +%s) - $2 ))" "${3:-0}" "${4:-0}" > "$TMP/state/$1"; }
gaps() { cut -d' ' -f2 "$TMP/state/$1"; }
# stop AGENT: the agent finished its turn (it replied).
stop() { jq -nc --arg a "$1" '{hook_event_name:"SubagentStop",agent_id:$a,agent_type:"general-purpose",session_id:"s1"}' \
  | bash "$HOOK" >/dev/null 2>&1; }

echo "=== a large payload, INPUT preset ==="
mkdir -p "$TMP/state"; ago big 10 5 1
OUT=$(jq -nc '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:("a" * 1100000)},session_id:"s1",agent_id:"big"}' | INPUT=x bash "$HOOK" 2>/dev/null)
[[ "$OUT" == *'"permissionDecision":"deny"'* ]] && { echo "  OK (deny): a stopped subagent"; PASS=$((PASS+1)); } || { echo "  FAIL (expected deny): a stopped subagent"; FAIL=$((FAIL+1)); }
rm -rf "$TMP/state"
echo "=== a main session is never counted ==="
call "no agent_id" allow
[[ ! -d "$TMP/state" ]] && { echo "  OK: no state written"; PASS=$((PASS+1)); } || { echo "  FAIL: state written"; FAIL=$((FAIL+1)); }
# A tool's own arguments can carry an agent_id (the Webflow MCP does). That is
# not a subagent: it once made every such main-session call share one counter
# named after the event, which stayed stopped across sessions.
for i in 1 2 3 4 5 6; do
  jq -nc '{hook_event_name:"PreToolUse",tool_name:"mcp__w",tool_input:{agent_id:"model|harness|abc"},session_id:"s1"}' \
    | bash "$HOOK" >/dev/null 2>&1
  [[ -f "$TMP/state/PreToolUse" ]] && ago PreToolUse 400 "$(gaps PreToolUse)"
done
OUT=$(jq -nc '{hook_event_name:"PreToolUse",tool_name:"mcp__w",tool_input:{agent_id:"model|harness|abc"},session_id:"s1"}' | bash "$HOOK" 2>/dev/null)
[[ -z "$OUT" && ! -e "$TMP/state/PreToolUse" ]] && { echo "  OK: an agent_id inside tool_input is not a subagent"; PASS=$((PASS+1)); } \
  || { echo "  FAIL: main-session call counted as a subagent"; FAIL=$((FAIL+1)); }
rm -rf "$TMP/state"
for e in PreToolUse SubagentStop; do
  jq -nc --arg e "$e" '{hook_event_name:$e,agent_id:"",agent_transcript_path:"t.jsonl",tool_name:"mcp__w",session_id:"s1"}' | bash "$HOOK" >/dev/null 2>&1
done
[[ ! -d "$TMP/state" ]] && { echo "  OK: an empty id beside a transcript path is not a subagent"; PASS=$((PASS+1)); } \
  || { echo "  FAIL: an empty id was counted: $(ls "$TMP/state")"; FAIL=$((FAIL+1)); rm -rf "$TMP/state"; }
# An id no agent has: ignored whole, never counted under the part before the separator.
for id in 'abc|def' $'abc\ndef' $'abc\tdef'; do
  jq -nc --arg a "$id" '{hook_event_name:"PreToolUse",agent_id:$a,tool_name:"Bash",tool_input:{command:"ls"},session_id:"s1"}' \
    | bash "$HOOK" >/dev/null 2>&1
done
[[ ! -d "$TMP/state" ]] && { echo "  OK: an id holding a separator is not counted as its prefix"; PASS=$((PASS+1)); } \
  || { echo "  FAIL: an id holding a separator was counted: $(ls "$TMP/state")"; FAIL=$((FAIL+1)); }

echo "=== gaps past the 5-minute TTL count, shorter ones do not ==="
call "first call" allow a1
ago a1 200; call "200 s later: warm" allow a1
[[ "$(gaps a1)" == 0 ]] && { echo "  OK: a warm gap is not counted"; PASS=$((PASS+1)); } || { echo "  FAIL: counted $(gaps a1)"; FAIL=$((FAIL+1)); }
ago a1 400; call "400 s later: cold" allow a1
[[ "$(gaps a1)" == 1 ]] && { echo "  OK: a cold gap is counted"; PASS=$((PASS+1)); } || { echo "  FAIL: gaps $(gaps a1)"; FAIL=$((FAIL+1)); }
ago a1 400 3; call "the fourth cold gap" allow a1
ago a1 400 4; call "the fifth cold gap stops it" deny a1
[[ "$REASON" == *"expired 5 times"*"reply with what you found and what is left"* ]] \
  && { echo "  OK: the reason says why and what to do"; PASS=$((PASS+1)); } || { echo "  FAIL: reason: $REASON"; FAIL=$((FAIL+1)); }
call "its next call, right away, stays denied" deny a1
call "another agent is not affected" allow a2

echo "=== a later resume gets through and counting restarts ==="
ago a1 4000 5 1; call "resumed an hour later" allow a1
[[ "$(gaps a1)" == 0 ]] && { echo "  OK: the count restarts"; PASS=$((PASS+1)); } || { echo "  FAIL: gaps $(gaps a1)"; FAIL=$((FAIL+1)); }

echo "=== a reply ends the run, so a resume is not a cold gap ==="
ago b1 4000 4; stop b1
[[ "$(cut -d' ' -f3 "$TMP/state/b1")" == 2 ]] && { echo "  OK: SubagentStop marks the agent idle"; PASS=$((PASS+1)); } \
  || { echo "  FAIL: state $(cat "$TMP/state/b1")"; FAIL=$((FAIL+1)); }
ago b1 4000 4 2; call "resumed an hour after its reply, with 4 gaps before: a fresh run" allow b1
[[ "$(gaps b1)" == 0 ]] && { echo "  OK: the resume's gap is not counted"; PASS=$((PASS+1)); } || { echo "  FAIL: gaps $(gaps b1)"; FAIL=$((FAIL+1)); }
for i in 1 2 3 4 5 6; do ago b2 4000 0 2; call "resume $i of a SendMessage'd agent" allow b2 >/dev/null; done
[[ "$(gaps b2)" == 0 ]] && { echo "  OK: six resumes never stop it"; PASS=$((PASS+1)); } || { echo "  FAIL: gaps $(gaps b2)"; FAIL=$((FAIL+1)); }
ago b3 400 4; call "stopped" deny b3; stop b3; call "its reply lets the next resume through at once" allow b3

echo "=== the limit and the TTL follow the settings ==="
ago a3 400 1; CLAUDE_SUBAGENT_MAX_COLD_STARTS=2 call "CLAUDE_SUBAGENT_MAX_COLD_STARTS=2: the second gap stops it" deny a3
ago a4 400 9; CLAUDE_SUBAGENT_MAX_COLD_STARTS=0 call "0 turns it off" allow a4
ago a5 1200 4; CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL=1h call "a 1h TTL: 20 minutes is warm" allow a5
ago a5 1200 4; ENABLE_PROMPT_CACHING_1H=1 call "ENABLE_PROMPT_CACHING_1H: warm too" allow a5
ago a5 1200 4; ENABLE_PROMPT_CACHING_1H=1 FORCE_PROMPT_CACHING_5M=1 call "FORCE_PROMPT_CACHING_5M wins: cold" deny a5
printf '{"subagentPromptCacheTtl":"1h"}\n' > "$HOME/.claude/settings.json"
ago a6 1200 4; call "subagentPromptCacheTtl 1h in settings.json: warm" allow a6
rm "$HOME/.claude/settings.json"

echo "=== an agent id is never a path ==="
call "../escape" allow '../escape'
call "a/b" allow 'a/b'
[[ ! -e "$TMP/escape" && ! -e "$TMP/state/a" ]] && { echo "  OK: nothing written outside the state dir"; PASS=$((PASS+1)); } \
  || { echo "  FAIL: wrote a path from the agent id"; FAIL=$((FAIL+1)); }
printf 'garbage here x\n' > "$TMP/state/a7"; call "an unreadable state file starts over" allow a7
# Bash arithmetic would run a substitution inside an array index. No space in
# it, since read splits the fields on one.
printf '#!/bin/sh\ntouch "%s/ran"\n' "$TMP" > "$TMP/mark"; chmod +x "$TMP/mark"
printf '1 x[$(%s/mark)] 0\n' "$TMP" > "$TMP/state/a8"; call "a state file is data" allow a8
[[ ! -e "$TMP/ran" ]] && { echo "  OK: nothing in the state file ran"; PASS=$((PASS+1)); } \
  || { echo "  FAIL: the state file ran a command"; FAIL=$((FAIL+1)); }

# send TO: a main-session SendMessage to TO. NOTE is the hook's stdout, ERR its exit status.
send() {
  NOTE=$(jq -nc --arg t "$1" '{hook_event_name:"PreToolUse",tool_name:"SendMessage",tool_input:{to:$t,message:"go on"},session_id:"s1"}' | bash "$HOOK" 2>/dev/null); ERR=$?
}
ok() { if [[ "$2" == yes ]]; then echo "  OK: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1"; FAIL=$((FAIL+1)); fi; }
# idle AGENT SECONDS [TOKENS] [STATE]: stopped SECONDS ago with TOKENS of context (none: no .ctx file).
idle() { rm -f "$TMP/state/$1.ctx"; ago "$1" "$2" 0 "${4:-2}"; [[ -n "${3:-}" ]] && echo "$3" > "$TMP/state/$1.ctx"; return 0; }
silent() { send "$2"; [[ -z "$NOTE" && $ERR == 0 ]] && ok "silent: $1" yes || ok "silent: $1 (got: $NOTE)" no; }
: > "$CLAUDE_AUDIT_LOG"

echo "=== a resume of a stopped agent past its cache with a big context gets a notice ==="
idle n1 4000 412000; send n1
[[ "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$NOTE")" == *"idle 67 min, past its 5-minute prompt cache, with about 412k tokens"*"Nothing was blocked."* ]] \
  && ok "the note has the idle minutes, the TTL and the size" yes || ok "the note: $NOTE" no
[[ "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$NOTE")" == PreToolUse && $ERR == 0 ]] && ok "a PreToolUse output, exit 0" yes || ok "event: $NOTE" no
[[ "$(jq -c '.hookSpecificOutput | has("permissionDecision") or has("permissionDecisionReason")' <<<"$NOTE")" == false ]] \
  && ok "no permissionDecision" yes || ok "a decision in: $NOTE" no
grep -Eq 'SUBAGENT-RESUME \| n1 idle=40[0-9]{2} tokens=412000$' "$CLAUDE_AUDIT_LOG" && ok "one audit line" yes || ok "audit: $(cat "$CLAUDE_AUDIT_LOG")" no
[[ "$(grep -c SUBAGENT-RESUME "$CLAUDE_AUDIT_LOG")" == 1 ]] && ok "just one" yes || ok "audit lines" no
ENABLE_PROMPT_CACHING_1H=1 send n1; [[ "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$NOTE")" == *"60-minute prompt cache"* ]] \
  && ok "a 1h TTL is named in the note" yes || ok "1h note: $NOTE" no

echo "=== and stays silent when it should ==="
idle n2 200 412000; silent "within the TTL" n2
idle n3 4000 99999; silent "under the threshold" n3
idle n4 4000 412000; CLAUDE_SUBAGENT_RESUME_WARN_TOKENS=0 send n4; [[ -z "$NOTE" && $ERR == 0 ]] && ok "silent: threshold 0" yes || ok "threshold 0: $NOTE" no
idle n4 4000 412000; CLAUDE_SUBAGENT_RESUME_WARN_TOKENS=500000 send n4; [[ -z "$NOTE" ]] && ok "silent: a raised threshold" yes || ok "raised: $NOTE" no
idle n4 4000 412000; CLAUDE_SUBAGENT_RESUME_WARN_TOKENS=412000 send n4; [[ -n "$NOTE" ]] && ok "the threshold is inclusive" yes || ok "inclusive" no
idle n5 4000 412000; silent "a name, not an id" "researcher one"
silent "an id with no state" nosuch
idle n6 4000 412000 0; silent "the agent is still running (state 0)" n6
idle n6 4000 412000 1; silent "the agent is denied (state 1)" n6
idle n7 4000 412000; printf 'garbage here x\n' > "$TMP/state/n7"; silent "a malformed state file" n7
idle n8 4000; silent "no .ctx file" n8
idle n9 4000 lots; silent "a .ctx that is not a number" n9
idle n10 4000 412000; send '../n10'; [[ -z "$NOTE" ]] && ok "silent: a path as the id" yes || ok "path: $NOTE" no
CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL=1h idle n11 4000 412000; CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL=1h send n11 \
  && [[ "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$NOTE")" == *"idle 67 min"* ]] && ok "past a 1h TTL: notice" yes || ok "1h: $NOTE" no
idle n11 1200 412000; CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL=1h send n11; [[ -z "$NOTE" ]] && ok "silent: 20 min is warm under a 1h TTL" yes || ok "1h warm: $NOTE" no
echo '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"echo SendMessage"},"session_id":"s1"}' | bash "$HOOK" > "$TMP/o" 2>&1
[[ ! -s "$TMP/o" ]] && ok "silent: a Bash command that only mentions SendMessage" yes || ok "bash: $(cat "$TMP/o")" no
[[ "$(grep -c SUBAGENT-RESUME "$CLAUDE_AUDIT_LOG")" == 4 ]] && ok "silent calls wrote no audit line" yes || ok "audit count $(grep -c SUBAGENT-RESUME "$CLAUDE_AUDIT_LOG")" no
idle n12 4000 412000; jq -nc '{hook_event_name:"PreToolUse",tool_name:"SendMessage",tool_input:{to:"n12"},agent_id:"x1"}' | bash "$HOOK" > "$TMP/o" 2>&1
[[ ! -s "$TMP/o" ]] && ok "silent: a subagent's SendMessage takes the subagent path" yes || ok "subagent send: $(cat "$TMP/o")" no

echo "=== SubagentStop saves the context size from the transcript's last usage ==="
T="$TMP/tr.jsonl"
{ jq -nc '{type:"user",message:{role:"user",content:"hi"}}'
  jq -nc '{type:"assistant",message:{usage:{input_tokens:1,cache_read_input_tokens:9000,cache_creation_input_tokens:100,output_tokens:5}}}'
  jq -nc '{type:"assistant",message:{usage:{input_tokens:3,cache_read_input_tokens:200000,cache_creation_input_tokens:1000,output_tokens:40}}}'
  jq -nc '{type:"user",message:{role:"user",content:"tool result"}}'; } > "$T"
stop_tr() { jq -nc --arg a "$1" --arg p "$2" '{hook_event_name:"SubagentStop",agent_id:$a,agent_transcript_path:$p,session_id:"s1"}' | bash "$HOOK" >/dev/null 2>&1; }
stop_tr c1 "$T"
[[ "$(cat "$TMP/state/c1.ctx" 2>/dev/null)" == 201043 ]] && ok "c1.ctx is the last usage's four counts (201043)" yes || ok "c1.ctx: $(cat "$TMP/state/c1.ctx" 2>&1)" no
[[ "$(cut -d' ' -f3 "$TMP/state/c1")" == 2 && "$(wc -w < "$TMP/state/c1" | tr -d " ")" == 3 ]] && ok "the state file keeps its three fields" yes || ok "state: $(cat "$TMP/state/c1")" no
head -c 300 "$T" > "$TMP/cut.jsonl"; { head -c 3000000 /dev/zero | tr '\0' x; echo; cat "$T"; } > "$TMP/big.jsonl"
stop_tr c2 "$TMP/big.jsonl"; [[ "$(cat "$TMP/state/c2.ctx" 2>/dev/null)" == 201043 ]] && ok "a long file is read from its tail" yes || ok "c2.ctx" no
stop_tr c3 "$TMP/nosuch.jsonl"; [[ -f "$TMP/state/c3" && ! -e "$TMP/state/c3.ctx" ]] && ok "no transcript: state written, no .ctx" yes || ok "c3" no
printf 'not json\n' > "$TMP/junk.jsonl"; stop_tr c4 "$TMP/junk.jsonl"; [[ ! -e "$TMP/state/c4.ctx" ]] && ok "no usage in the file: no .ctx" yes || ok "c4" no
echo 999 > "$TMP/state/c4.ctx"; stop_tr c4 "$TMP/junk.jsonl"; [[ ! -e "$TMP/state/c4.ctx" ]] && ok "a stop with no usable size removes the last run's .ctx" yes || ok "stale c4.ctx: $(cat "$TMP/state/c4.ctx")" no
jq -nc '{type:"assistant",message:{usage:{input_tokens:"3",cache_read_input_tokens:200000,cache_creation_input_tokens:1000,output_tokens:40}}}' > "$TMP/str.jsonl"
stop_tr c5 "$TMP/str.jsonl"; [[ "$(cat "$TMP/state/c5.ctx" 2>/dev/null)" == 201040 ]] && ok "a string count is left out, the numbers summed (201040)" yes || ok "c5.ctx: $(cat "$TMP/state/c5.ctx" 2>&1)" no

echo "=== the note's numbers, and ids that are not plain ==="
note_has() { send "$1"; [[ "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$NOTE" 2>/dev/null)" == *"$2"* ]] && ok "$3" yes || ok "$3: $NOTE" no; }
idle r1 301 412000; note_has r1 "idle 6 min, past its 5-minute" "301 s idle reads as 6 min, past a 5-minute cache"
idle r2 4000 100499; note_has r2 "about 100k tokens" "100499 tokens read as 100k"
idle r3 4000 100500; note_has r3 "about 101k tokens" "100500 tokens read as 101k"
mkdir -p "$TMP/state/sub"; printf '%s 0 2\n' "$(( $(date +%s) - 4000 ))" > "$TMP/state/sub/p1"; echo 412000 > "$TMP/state/sub/p1.ctx"
silent "a path as the id, with state and size planted where it points" 'sub/p1'
printf '%s 0 2\n' "$(( $(date +%s) - 4000 ))" > "$TMP/state/.hid"; echo 412000 > "$TMP/state/.hid.ctx"
silent "an id that starts with a dot, with state and size planted" '.hid'

echo "=== the sweep removes old .ctx files with their agents ==="
rm -f "$TMP/state/old1" "$TMP/state/new1"; echo 5 > "$TMP/state/old1.ctx"; echo 5 > "$TMP/state/new1.ctx"
touch -t 202001010000 "$TMP/state/old1.ctx"
call "a first call by a new agent runs the sweep" allow sw1
[[ ! -e "$TMP/state/old1.ctx" && -e "$TMP/state/new1.ctx" ]] && ok "the old .ctx is gone, a fresh one stays" yes || ok "sweep" no

echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit $FAIL
