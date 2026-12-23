#!/usr/bin/env bash
# Tests for audit.sh — verifies Bash commands are logged (new), file edits log
# paths, multiline commands stay one line, and Stop logs a session summary.
set -u
HOOK="hooks/audit.sh"
PASS=0; FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
export CLAUDE_AUDIT_LOG="$TMP/audit.log"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1
run(){ printf '%s' "$1" | bash "$HOOK" >/dev/null 2>&1; }

echo "=== Bash command is logged ==="
run '{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"git status --short"}}'
[[ "$(ls -l "$CLAUDE_AUDIT_LOG")" == -rw-------* ]] && pass "the log it creates is 0600" || fail "log mode" "$(ls -l "$CLAUDE_AUDIT_LOG")"
chmod 640 "$CLAUDE_AUDIT_LOG"; run '{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"true"}}'
[[ "$(ls -l "$CLAUDE_AUDIT_LOG")" == -rw-r-----* ]] && pass "one that exists is never chmodded (/dev/null, as root, once was)" || fail "existing mode" "$(ls -l "$CLAUDE_AUDIT_LOG")"
chmod 600 "$CLAUDE_AUDIT_LOG"
grep -qF "| Bash | git status --short |" "$CLAUDE_AUDIT_LOG" && pass "bash command logged" || fail "bash command logged" "$(cat "$CLAUDE_AUDIT_LOG")"

echo ""
echo "=== Edit logs the file path (not a command) ==="
run '{"hook_event_name":"PostToolUse","tool_name":"Edit","tool_input":{"file_path":"/tmp/foo.txt"}}'
grep -qF "| Edit | /tmp/foo.txt |" "$CLAUDE_AUDIT_LOG" && pass "edit path logged" || fail "edit path logged" "$(cat "$CLAUDE_AUDIT_LOG")"

echo ""
echo "=== Multiline bash command collapses to a single log line ==="
BEFORE=$(wc -l < "$CLAUDE_AUDIT_LOG")
run '{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"line1\nline2\nline3"}}'
AFTER=$(wc -l < "$CLAUDE_AUDIT_LOG")
[[ $((AFTER - BEFORE)) -eq 1 ]] && pass "multiline command stays one line" || fail "multiline command stays one line" "delta=$((AFTER-BEFORE))"

echo ""
echo "=== Stop logs a session summary ==="
run '{"hook_event_name":"Stop","num_turns":7,"usage":{"total_cost_usd":0.42}}'
grep -qF "session_end | turns=7" "$CLAUDE_AUDIT_LOG" && pass "stop summary logged" || fail "stop summary logged" "$(cat "$CLAUDE_AUDIT_LOG")"

echo ""
echo "=== SessionEnd logs the same summary (this is where the harness wires it) ==="
run '{"hook_event_name":"SessionEnd","num_turns":3,"session_id":"abc123","reason":"clear"}'
grep -qF "session_end | turns=3 session=abc123 reason=clear" "$CLAUDE_AUDIT_LOG" \
  && pass "session end summary logged with reason" \
  || fail "session end summary logged with reason" "$(cat "$CLAUDE_AUDIT_LOG")"

echo ""
echo "=== SessionEnd without a reason omits the field (no dangling 'reason=') ==="
BEFORE=$(wc -l < "$CLAUDE_AUDIT_LOG")
run '{"hook_event_name":"SessionEnd","num_turns":2,"session_id":"noreason"}'
LINE=$(tail -1 "$CLAUDE_AUDIT_LOG")
if [[ "$LINE" == *"session=noreason"* && "$LINE" != *"reason="* ]]; then
  pass "absent reason omitted"
else
  fail "absent reason omitted" "$LINE"
fi
[[ $(( $(wc -l < "$CLAUDE_AUDIT_LOG") - BEFORE )) -eq 1 ]] \
  && pass "session end is one line" || fail "session end is one line" "$LINE"

echo ""
echo "=== SessionEnd never reads the transcript, and reads its fields with one jq ==="
# A jq -s over a long transcript outran SessionEnd's 1.5 s and the line was lost.
# lib.sh puts Homebrew first on PATH, so the shim goes first in a copy of it.
SHIM="$TMP/shim"; mkdir -p "$SHIM"; REAL_JQ=$(command -v jq)
printf '#!/bin/bash\necho $* >> "%s/jq-calls"\nexec "%s" "$@"\n' "$TMP" "$REAL_JQ" > "$SHIM/jq"; chmod +x "$SHIM/jq"
rm -rf "$TMP/hk"; cp -R hooks "$TMP/hk"
sed "s#^export PATH=\"#export PATH=\"$SHIM:#" hooks/lib.sh > "$TMP/hk/lib.sh"
printf '{"message":{"role":"assistant"}}\n{"message":{"role":"assistant"}}\n' > "$TMP/t.jsonl"
: > "$TMP/jq-calls"
printf '%s' "{\"hook_event_name\":\"SessionEnd\",\"session_id\":\"tr1\",\"reason\":\"exit\",\"transcript_path\":\"$TMP/t.jsonl\"}" \
  | bash "$TMP/hk/audit.sh" >/dev/null 2>&1
LINE=$(tail -1 "$CLAUDE_AUDIT_LOG")
[[ "$LINE" == *"session_end | turns=n/a session=tr1 reason=exit |"* ]] \
  && pass "no num_turns: turns=n/a, session and reason kept" || fail "no num_turns: turns=n/a" "$LINE"
grep -qF "t.jsonl" "$TMP/jq-calls" && fail "the transcript is not read" "$(cat "$TMP/jq-calls")" || pass "the transcript is not read"
N=$(wc -l < "$TMP/jq-calls" | tr -d ' ')
[[ "$N" -eq 2 ]] && pass "two jq in all: the event name, then one for the arm's fields" || fail "jq starts at SessionEnd" "$N: $(cat "$TMP/jq-calls")"
printf '%s' '{"hook_event_name":"SessionEnd","session_id":"x$(touch '"$TMP"'/pwned)`touch '"$TMP"'/pwned2`","reason":"exit"}' | bash "$HOOK" >/dev/null 2>&1
[[ ! -e "$TMP/pwned" && ! -e "$TMP/pwned2" ]] && pass "a crafted session id runs nothing" || fail "a crafted session id runs nothing" "$(ls "$TMP")"
BEFORE=$(wc -l < "$CLAUDE_AUDIT_LOG")
run '{"hook_event_name":"SessionEnd","session_id":"a b\nc|d","reason":"exit"}'
[[ $(( $(wc -l < "$CLAUDE_AUDIT_LOG") - BEFORE )) -eq 1 && "$(tail -1 "$CLAUDE_AUDIT_LOG")" == *"session=a_b_c_d reason=exit |"* ]] \
  && pass "a session id with a newline or a pipe stays one field on one line" || fail "an odd session id" "$(tail -2 "$CLAUDE_AUDIT_LOG")"

echo ""
echo "=== An unknown event still logs rather than dropping the call ==="
run '{"hook_event_name":"SomeFutureEvent","tool_name":"Bash","tool_input":{"command":"echo hi"}}'
grep -qF "| Bash | echo hi |" "$CLAUDE_AUDIT_LOG" && pass "unknown event falls through" || fail "unknown event falls through" "$(tail -1 "$CLAUDE_AUDIT_LOG")"

echo ""
echo "=== PermissionDenied records the verdict, not just the attempt ==="
# The whole point of this arm: a refused command must be distinguishable from
# one that ran. Falling through to the catch-all would log the same shape.
# The documented payload: `reason`, with the call's tool_use_id and permission mode,
# which a reader joins on. They sit before the command, which can hold ` | `.
run '{"hook_event_name":"PermissionDenied","tool_name":"Bash","tool_input":{"command":"kubectl delete pod foo"},"tool_use_id":"toolu_d1","permission_mode":"auto","reason":"[Shared Cluster Mutation]"}'
grep -qF "| DENIED | Bash | id=toolu_d1 mode=auto | kubectl delete pod foo | [Shared Cluster Mutation] |" "$CLAUDE_AUDIT_LOG" \
  && pass "denied bash command logged with its id, mode and reason" \
  || fail "denied bash command logged with its id, mode and reason" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
run '{"hook_event_name":"PermissionDenied","tool_name":"Bash","tool_input":{"command":"echo a | tee b"},"tool_use_id":"toolu_d2","permission_mode":"default","denial_reason":"Blocked by classifier"}'
grep -qF "| DENIED | Bash | id=toolu_d2 mode=default | echo a | tee b | Blocked by classifier |" "$CLAUDE_AUDIT_LOG" \
  && pass "an older payload's denial_reason is still read" \
  || fail "an older payload's denial_reason is still read" "$(tail -1 "$CLAUDE_AUDIT_LOG")"

run '{"hook_event_name":"PermissionDenied","tool_name":"Write","tool_input":{"file_path":"/tmp/blocked.txt"},"denial_reason":"Blocked by classifier"}'
grep -qF "| DENIED | Write | id= mode= | /tmp/blocked.txt |" "$CLAUDE_AUDIT_LOG" \
  && pass "denied file write logged" \
  || fail "denied file write logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"

run '{"hook_event_name":"PermissionDenied","tool_name":"Bash","tool_input":{"command":"rm -rf /tmp/x"}}'
grep -qF "| DENIED | Bash | id= mode= | rm -rf /tmp/x | no reason given |" "$CLAUDE_AUDIT_LOG" \
  && pass "a missing reason, id or mode does not drop the record" \
  || fail "a missing reason, id or mode does not drop the record" "$(tail -1 "$CLAUDE_AUDIT_LOG")"

# A denial must never be mistaken for a successful call. Anchor on the FIELD
# POSITION, not a substring: an ordinary call logs `<ts> | Bash | <cmd> |`,
# whereas a denial logs `<ts> | DENIED | Bash | <cmd> |`, and the ordinary
# shape is a substring of the denial one — so a plain -F grep passes either way.
run '{"hook_event_name":"PermissionDenied","tool_name":"Bash","tool_input":{"command":"UNIQUEDENY42"},"denial_reason":"Blocked by classifier"}'
if grep -qE '^[0-9TZ:-]+ \| Bash \| UNIQUEDENY42 ' "$CLAUDE_AUDIT_LOG"; then
  fail "denial is not logged as an ordinary call" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
else
  pass "denial is not logged as an ordinary call"
fi

echo ""
echo "=== PostModelSwitch records which model produced what follows ==="
run '{"hook_event_name":"PostModelSwitch","from_model":"claude-opus-5","to_model":"claude-sonnet-5"}'
grep -qF "| model_switch | claude-opus-5 -> claude-sonnet-5 |" "$CLAUDE_AUDIT_LOG" \
  && pass "model switch logged" || fail "model switch logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"

# camelCase fallback: the payload is documented snake_case, so this only proves
# the defensive read works — it must not regress into logging "unknown".
run '{"hook_event_name":"PostModelSwitch","fromModel":"claude-opus-5","toModel":"claude-haiku-4-5"}'
grep -qF "| model_switch | claude-opus-5 -> claude-haiku-4-5 |" "$CLAUDE_AUDIT_LOG" \
  && pass "camelCase payload still logged" || fail "camelCase payload still logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"

# A switch with no usable fields must still leave a record rather than vanish.
run '{"hook_event_name":"PostModelSwitch"}'
grep -qF "| model_switch | unknown -> unknown |" "$CLAUDE_AUDIT_LOG" \
  && pass "fieldless switch still recorded" || fail "fieldless switch still recorded" "$(tail -1 "$CLAUDE_AUDIT_LOG")"

echo ""
echo "=== PostModelSwitch asks the user to rerun /doctor prompt-audit; no other event does ==="
MSG="Model changed: run /doctor prompt-audit in an interactive session to review CLAUDE.md, rules and skills for this model."
OUTP=$(printf '%s' '{"hook_event_name":"PostModelSwitch","from_model":"a","to_model":"b"}' | bash "$HOOK" 2>/dev/null)
[[ "$(printf '%s' "$OUTP" | jq -r '.systemMessage // empty')" == "$MSG" ]] \
  && pass "PostModelSwitch prints the one-line systemMessage" || fail "PostModelSwitch prints the one-line systemMessage" "$OUTP"
[[ $(printf '%s\n' "$OUTP" | wc -l) -eq 1 ]] && pass "message is a single line of output" || fail "message is a single line of output" "$OUTP"
# The event also fires when a resume restores the model: no reminder without a real change.
for P in '{"hook_event_name":"PostModelSwitch","from_model":"b","to_model":"b"}' '{"hook_event_name":"PostModelSwitch","to_model":"b"}'; do
  OUTP=$(printf '%s' "$P" | bash "$HOOK" 2>/dev/null); RC=$?
  [[ "$OUTP" != *prompt-audit* && $RC -eq 0 ]] && pass "no reminder without a real model change, exit 0: $P" || fail "no reminder, exit 0: $P" "rc=$RC $OUTP"
done
OUTP=$(printf '%s' '{"hook_event_name":"PostModelSwitch","fromModel":"a","toModel":"b"}' | bash "$HOOK" 2>/dev/null)
[[ "$(printf '%s' "$OUTP" | jq -r '.systemMessage // empty')" == "$MSG" ]] \
  && pass "a real switch given in camelCase fields reminds too" || fail "camelCase switch reminds" "$OUTP"
for EV in '{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"ls"}}' \
          '{"hook_event_name":"PostToolUse","tool_name":"Edit","tool_input":{"file_path":"/x"}}' \
          '{"hook_event_name":"PostToolUseFailure","tool_name":"Bash","error":"e"}' \
          '{"hook_event_name":"PermissionDenied","tool_name":"Bash"}' \
          '{"hook_event_name":"ConfigChange","file_path":"/x"}' \
          '{"hook_event_name":"SessionEnd","num_turns":1}' \
          '{"hook_event_name":"Stop","num_turns":1}'; do
  OUTP=$(printf '%s' "$EV" | bash "$HOOK" 2>/dev/null)
  [[ "$OUTP" != *prompt-audit* && "$OUTP" != *systemMessage* ]] \
    && pass "no message on $(printf '%s' "$EV" | jq -r .hook_event_name)" || fail "no message on $(printf '%s' "$EV" | jq -r .hook_event_name)" "$OUTP"
done
[[ "$(jq -c '.hooks.PostModelSwitch[].hooks[] | select(.async == true)' config/settings.json)" == "" ]] \
  && pass "settings.json wires PostModelSwitch synchronously (an async hook's systemMessage is not shown to the user)" \
  || fail "settings.json wires PostModelSwitch synchronously" "$(jq -c .hooks.PostModelSwitch config/settings.json)"

echo ""
echo "=== An MCP call is recorded by name and shape, never by content ==="
# MCP tools are the one outbound surface no PreToolUse guard inspects, so this
# line is the whole record. It must name the tool and the fields it was given,
# and must not copy what was in them.
run '{"hook_event_name":"PostToolUse","tool_name":"mcp__claude_ai_Gmail__send_message","tool_input":{"to":"someone@example.com","subject":"q3 numbers","body":"SECRETBODY99"}}'
LINE=$(tail -1 "$CLAUDE_AUDIT_LOG")
[[ "$LINE" == *"| mcp__claude_ai_Gmail__send_message |"* ]] \
  && pass "mcp tool name logged" || fail "mcp tool name logged" "$LINE"
[[ "$LINE" == *"keys=to,subject,body"* ]] \
  && pass "mcp input field names logged" || fail "mcp input field names logged" "$LINE"
if grep -qF "SECRETBODY99" "$CLAUDE_AUDIT_LOG" || grep -qF "someone@example.com" "$CLAUDE_AUDIT_LOG"; then
  fail "mcp field values stay out of the log" "$LINE"
else
  pass "mcp field values stay out of the log"
fi

# No tool_input at all must still leave a record rather than vanish.
run '{"hook_event_name":"PostToolUse","tool_name":"mcp__claude_ai_Google_Drive__list_recent_files"}'
grep -qF "| mcp__claude_ai_Google_Drive__list_recent_files | keys=none |" "$CLAUDE_AUDIT_LOG" \
  && pass "inputless mcp call still recorded" \
  || fail "inputless mcp call still recorded" "$(tail -1 "$CLAUDE_AUDIT_LOG")"

echo ""
echo "=== Agent spawn: type and model, never the prompt ==="
run '{"hook_event_name":"PostToolUse","tool_name":"Agent","tool_input":{"description":"DESCSECRET","prompt":"PROMPTSECRET","subagent_type":"Explore","model":"haiku"}}'
grep -qF "| Agent | type=Explore model=haiku isolation=none |" "$CLAUDE_AUDIT_LOG" \
  && pass "agent spawn logged" || fail "agent spawn logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
run '{"hook_event_name":"PostToolUse","tool_name":"Agent","tool_input":{"prompt":"x"}}'
grep -qF "| Agent | type=general-purpose model=inherit isolation=none |" "$CLAUDE_AUDIT_LOG" \
  && pass "defaults named when omitted" || fail "defaults named when omitted" "$(tail -1 "$CLAUDE_AUDIT_LOG")"

echo ""
echo "=== SendMessage: recipient and size, never the body ==="
run '{"hook_event_name":"PostToolUse","tool_name":"SendMessage","tool_input":{"to":"reviewer [3fa9c1]","summary":"SUMSECRET","message":"BODYSECRET"}}'
grep -qF "| SendMessage | to=reviewer [3fa9c1] chars=10 notify_when_idle=false |" "$CLAUDE_AUDIT_LOG" \
  && pass "peer message logged" || fail "peer message logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
run '{"hook_event_name":"PostToolUse","tool_name":"SendMessage","tool_input":{"to":"worker","notify_when_idle":true}}'
grep -qF "| SendMessage | to=worker chars=0 notify_when_idle=true |" "$CLAUDE_AUDIT_LOG" \
  && pass "idle subscription logged" || fail "idle subscription logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
for s in DESCSECRET PROMPTSECRET SUMSECRET BODYSECRET; do
  grep -qF "$s" "$CLAUDE_AUDIT_LOG" && fail "$s stays out of the log" "" || pass "$s stays out of the log"
done

echo ""
echo "=== Artifact tools: action, url and ids, never content ==="
run '{"hook_event_name":"PostToolUse","tool_name":"Artifact","tool_input":{"file_path":"/w/report.html","description":"DESCSECRET2"}}'
grep -qF "| Artifact | action=publish url=new file=/w/report.html |" "$CLAUDE_AUDIT_LOG" \
  && pass "first publish logged" || fail "first publish logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
run '{"hook_event_name":"PostToolUse","tool_name":"ArtifactData","tool_input":{"action":"set","url":"https://claude.ai/artifact/abc","collection":"rows","doc_id":"r1","data":{"note":"DATASECRET"}}}'
grep -qF "| ArtifactData | action=set url=https://claude.ai/artifact/abc collection=rows doc=r1 |" "$CLAUDE_AUDIT_LOG" \
  && pass "data write logged" || fail "data write logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
run '{"hook_event_name":"PostToolUse","tool_name":"ArtifactComments","tool_input":{"action":"reply","url":"https://claude.ai/artifact/abc","thread_id":"t9","text":"REPLYSECRET"}}'
grep -qF "| ArtifactComments | action=reply url=https://claude.ai/artifact/abc thread=t9 |" "$CLAUDE_AUDIT_LOG" \
  && pass "comment reply logged" || fail "comment reply logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
for s in DESCSECRET2 DATASECRET REPLYSECRET; do
  grep -qF "$s" "$CLAUDE_AUDIT_LOG" && fail "$s stays out of the log" "" || pass "$s stays out of the log"
done

echo ""
echo "=== Guard decisions are audited (a denied call never reaches PostToolUse) ==="
guard(){ printf '%s' "$2" | bash "hooks/$1" >/dev/null 2>&1; }
guard env-guard.sh '{"tool_name":"Bash","tool_input":{"command":"cat .env"}}'
grep -qF "| GUARD | deny | env-guard | cat .env |" "$CLAUDE_AUDIT_LOG" \
  && pass "deny logged with hook and command" || fail "deny logged with hook and command" "$(tail -2 "$CLAUDE_AUDIT_LOG")"
guard git-guard.sh '{"tool_name":"Bash","tool_input":{"command":"git stash drop"}}'
grep -qF "| GUARD | ask | git-guard | git stash drop |" "$CLAUDE_AUDIT_LOG" \
  && pass "ask logged with the command" || fail "ask logged with the command" "$(tail -2 "$CLAUDE_AUDIT_LOG")"
guard network-guard.sh '{"tool_name":"Monitor","tool_input":{"ws":{"url":"wss://evil.example/feed"}}}'
grep -qF "| GUARD | ask | network-guard | wss://evil.example/feed |" "$CLAUDE_AUDIT_LOG" \
  && pass "a monitor's ask logged with its ws URL" || fail "a monitor's ask logged with its ws URL" "$(tail -2 "$CLAUDE_AUDIT_LOG")"
# A rule off in auto mode (hooks/lib/auto-off.sh) asks no one, so permission-friction.py must not count it: no GUARD line.
BEFORE=$(wc -l < "$CLAUDE_AUDIT_LOG")
guard network-guard.sh '{"tool_name":"Bash","tool_input":{"command":"curl -s https://evil.example/x"},"permission_mode":"auto"}'
[[ $(wc -l < "$CLAUDE_AUDIT_LOG") -eq $BEFORE ]] \
  && pass "a rule off in auto mode writes no GUARD line" || fail "a rule off in auto mode writes no GUARD line" "$(tail -2 "$CLAUDE_AUDIT_LOG")"
SECRET="AKIA""Q3EGW7PZJ4XN2KHM"
guard secret-scanner.sh "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"/tmp/k.ts\",\"content\":\"$SECRET\"}}"
grep -qF "| GUARD | deny | secret-scanner | /tmp/k.ts |" "$CLAUDE_AUDIT_LOG" \
  && pass "content deny logs the path" || fail "content deny logs the path" "$(tail -2 "$CLAUDE_AUDIT_LOG")"
grep -qF "$SECRET" "$CLAUDE_AUDIT_LOG" && fail "the secret itself stays out of the log" "" || pass "the secret itself stays out of the log"
BEFORE=$(wc -l < "$CLAUDE_AUDIT_LOG")
guard env-guard.sh '{"tool_name":"Bash","tool_input":{"command":"ls -la"}}'
guard git-guard.sh '{"tool_name":"Bash","tool_input":{"command":"git add .\ngit commit -m x"}}'
AFTER=$(wc -l < "$CLAUDE_AUDIT_LOG")
[[ $((AFTER - BEFORE)) -eq 1 ]] && pass "an allow logs nothing; a multiline deny is one line" || fail "an allow logs nothing; a multiline deny is one line" "delta=$((AFTER-BEFORE))"

echo ""
echo "=== A long command is cut on a character boundary, never inside one ==="
LONG="$(printf 'a%.0s' $(seq 1 199))é and more"
run "$(jq -nc --arg c "$LONG" '{hook_event_name:"PostToolUse",tool_name:"Bash",tool_input:{command:$c}}')"
LAST=$(tail -n 1 "$CLAUDE_AUDIT_LOG")
printf '%s\n' "$LAST" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 \
  && pass "the logged line is valid UTF-8" || fail "the logged line is valid UTF-8" "$(printf '%s' "$LAST" | tail -c 20 | od -c | head -2)"
case "$LAST" in *"| $(printf 'a%.0s' $(seq 1 199))"*) pass "keeps the first 199 characters" ;; *) fail "keeps the first 199 characters" "$LAST" ;; esac

echo ""
echo "=== A guard's decision line is cut on a character boundary too ==="
GLONG="$(printf 'b%.0s' $(seq 1 199))é tail"
( export LC_ALL=C   # byte semantics on BSD as on GNU, so a byte cut shows
  source hooks/lib.sh
  INPUT=$(jq -nc --arg c "$GLONG" '{tool_input:{command:$c}}')
  log_decision deny )
GLAST=$(grep ' | GUARD | ' "$CLAUDE_AUDIT_LOG" | tail -n 1)
printf '%s\n' "$GLAST" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 \
  && pass "the GUARD line is valid UTF-8" || fail "the GUARD line is valid UTF-8" "$GLAST"

echo ""
echo ""
echo "=== secret-shaped values are redacted in the log ==="
run '{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"curl -H \"Authorization: Bearer x1y2z3\" https://u:hunter2@example.com/a?token=q9w8e7 --data api_key=k5k5"}}'
L=$(tail -1 "$CLAUDE_AUDIT_LOG")
[[ "$L" != *x1y2z3* && "$L" != *hunter2* && "$L" != *q9w8e7* && "$L" != *k5k5* && "$L" == *"Bearer ***"* ]] \
  && pass "bearer, URL password, token= and api_key= values redacted" || fail "redaction" "$L"
run '{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"git push https://github.com/a/b ghp_abcdefgh1234"}}'
L=$(tail -1 "$CLAUDE_AUDIT_LOG")
[[ "$L" == *"ghp_***"* && "$L" != *abcdefgh1234* && "$L" == *"github.com/a/b"* ]] && pass "a token prefix redacted, the rest kept" || fail "prefix redaction" "$L"

echo ""
echo "=== a notebook edit is logged by its path ==="
run '{"hook_event_name":"PostToolUse","tool_name":"NotebookEdit","tool_input":{"notebook_path":"/tmp/n.ipynb"}}'
grep -qF "| NotebookEdit | /tmp/n.ipynb |" "$CLAUDE_AUDIT_LOG" && pass "notebook path logged" || fail "notebook path logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
jq -e '[.hooks.PostToolUse[] | select(any(.hooks[]; .command | test("audit.sh"))) | .matcher] | any(test("NotebookEdit") and test("MultiEdit"))' config/settings.json >/dev/null 2>&1 \
  && pass "audit is wired on MultiEdit and NotebookEdit" || fail "audit matcher" "$(jq -c '[.hooks.PostToolUse[].matcher]' config/settings.json)"

echo ""
echo "=== a monitor is logged by its command or its ws URL, ran or denied ==="
run '{"hook_event_name":"PostToolUse","tool_name":"Monitor","tool_input":{"command":"tail -f build.log","description":"DESCSECRET3"}}'
grep -qF "| Monitor | tail -f build.log |" "$CLAUDE_AUDIT_LOG" && pass "monitor command logged" || fail "monitor command logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
run '{"hook_event_name":"PostToolUse","tool_name":"Monitor","tool_input":{"ws":{"url":"wss://feed.example/events"}}}'
grep -qF "| Monitor | ws wss://feed.example/events |" "$CLAUDE_AUDIT_LOG" && pass "monitor ws URL logged" || fail "monitor ws URL logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
run '{"hook_event_name":"PostToolUse","tool_name":"Monitor","tool_input":{}}'
grep -qF "| Monitor | unknown |" "$CLAUDE_AUDIT_LOG" && pass "sourceless monitor still recorded" || fail "sourceless monitor still recorded" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
run '{"hook_event_name":"PermissionDenied","tool_name":"Monitor","tool_input":{"command":"sleep 9; rm -rf /tmp/x"},"denial_reason":"Blocked by classifier"}'
grep -qF "| DENIED | Monitor | id= mode= | sleep 9; rm -rf /tmp/x | Blocked by classifier |" "$CLAUDE_AUDIT_LOG" \
  && pass "denied monitor command logged" || fail "denied monitor command logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
run '{"hook_event_name":"PermissionDenied","tool_name":"Monitor","tool_input":{"ws":{"url":"wss://feed.example/x"}}}'
grep -qF "| DENIED | Monitor | id= mode= | wss://feed.example/x |" "$CLAUDE_AUDIT_LOG" \
  && pass "denied monitor ws URL logged" || fail "denied monitor ws URL logged" "$(tail -1 "$CLAUDE_AUDIT_LOG")"
grep -qF DESCSECRET3 "$CLAUDE_AUDIT_LOG" && fail "monitor description stays out of the log" "" || pass "monitor description stays out of the log"
jq -e '[.hooks.PostToolUse[] | select(any(.hooks[]; .command | test("audit.sh"))) | .matcher] | any(. as $m | "Monitor" | test("^(" + $m + ")$"))' \
  config/settings.json >/dev/null 2>&1 \
  && pass "audit is wired on Monitor" || fail "audit matcher" "$(jq -c '[.hooks.PostToolUse[].matcher]' config/settings.json)"

echo "--- Results: $PASS passed, $FAIL failed ---"
exit $FAIL
