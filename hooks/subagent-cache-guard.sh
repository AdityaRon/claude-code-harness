#!/usr/bin/env bash
# Stops a subagent whose prompt cache keeps expiring under it. A gap longer
# than the subagent TTL (5 minutes by default) between two of its tool calls
# means its next call wrote its whole context to the cache again. After
# CLAUDE_SUBAGENT_MAX_COLD_STARTS of them in one run (5; 0 is off) it denies
# tool calls until the agent replies with where it got to. SubagentStop ends a
# run, so a resume starts a fresh count. A main session's calls are not counted.
# The one thing a main session gets is a notice, never a block: a SendMessage
# to a stopped subagent that sat idle past its cache TTL with a large context
# (CLAUDE_SUBAGENT_RESUME_WARN_TOKENS, 100000; 0 is off) says what the resume
# rewrites. SubagentStop saves the context size from the agent's transcript
# to <agent_id>.ctx beside the state file.
if [[ "$0" == */* ]]; then source "${0%/*}/lib.sh"; else source ./lib.sh; fi   # dirname "$0", with no process

ID_RE='^[A-Za-z0-9_.-]{1,80}$'

# resolve_ttl: sets TTL (seconds). CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL, else
# the subagentPromptCacheTtl setting, else ENABLE_PROMPT_CACHING_1H;
# FORCE_PROMPT_CACHING_5M wins.
resolve_ttl() {
  TTL=${CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL:-}
  [[ -n "$TTL" ]] || TTL=$(jq -r '.subagentPromptCacheTtl // empty' "$HOME/.claude/settings.json" 2>/dev/null)
  [[ -n "$TTL" || "${ENABLE_PROMPT_CACHING_1H:-}" != 1 ]] || TTL=1h
  [[ "${FORCE_PROMPT_CACHING_5M:-}" == 1 ]] && TTL=5m
  [[ "$TTL" == 1h ]] && TTL=3600 || TTL=300
}

# resume_notice: a main-session SendMessage to a stopped subagent that has been
# idle past its cache TTL and held a large context. Prints a note; never denies.
# Every miss returns silently, in the order of cost: the jq comes after the
# threshold, the TTL jq after the state files.
resume_notice() {
  local warn=${CLAUDE_SUBAGENT_RESUME_WARN_TOKENS:-100000} tool to d last gaps st ctx now idle msg
  [[ "$warn" =~ ^[0-9]+$ ]] && (( warn > 0 )) || return 0
  IFS=$'\t' read -r tool to < <(jq_get '[.tool_name // "", .tool_input.to // ""] | @tsv')
  [[ "$tool" == SendMessage && "$to" =~ $ID_RE && "$to" != .* ]] || return 0
  d=$(expand_tilde "${CLAUDE_SUBAGENT_CACHE_DIR:-$HOME/.claude/state/subagent-cache}")
  [[ -f "$d/$to" && -f "$d/$to.ctx" ]] || return 0
  read -r last gaps st < "$d/$to"
  [[ "$last" =~ ^[0-9]+$ && "$gaps" =~ ^[0-9]+$ && "$st" == 2 ]] || return 0
  read -r ctx < "$d/$to.ctx"
  [[ "$ctx" =~ ^[0-9]+$ ]] && (( ctx >= warn )) || return 0
  resolve_ttl
  now=$(date +%s); idle=$((now - last))
  (( last > 0 && idle > TTL )) || return 0
  log_audit "$(date -u +%Y-%m-%dT%H:%M:%SZ) | SUBAGENT-RESUME | $to idle=$idle tokens=$ctx"
  msg="Harness note (subagent-cache-guard): the subagent you just messaged had been idle $(((idle + 59) / 60)) min, past its $((TTL / 60))-minute prompt cache, with about $(((ctx + 500) / 1000))k tokens of context. This resume writes all of them to the cache again at the write price. Before the next resume of an agent idle this long with a context this large, compare a fresh agent with a written brief (state in files), and keep long waits in the main session, whose cache lasts an hour. Nothing was blocked. CLAUDE_SUBAGENT_RESUME_WARN_TOKENS sets the threshold; 0 turns this off."
  jq -nc --arg c "$msg" '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$c}}'
}

read_input
if [[ "$INPUT" != *'"agent_id"'* ]]; then   # a main session
  [[ "$INPUT" == *SendMessage* ]] && resume_notice
  exit 0
fi
# No id reads as "/", which the check below rejects: a tab-split read drops an empty
# field and shifts the rest left, so a main-session call to a tool with its own
# "agent_id" argument once counted as agent "PreToolUse". @tsv escapes a tab or
# newline in an id, and the check rejects that too.
IFS=$'\t' read -r AGENT EVENT TPATH < <(jq_get '[(.agent_id // "" | if . == "" then "/" else . end), .hook_event_name // "", .agent_transcript_path // ""] | @tsv')
[[ "$AGENT" =~ $ID_RE && "$AGENT" != .* ]] || exit 0

MAX=${CLAUDE_SUBAGENT_MAX_COLD_STARTS:-5}
[[ "$MAX" =~ ^[0-9]+$ ]] && (( MAX > 0 )) || exit 0

resolve_ttl
DIR=$(expand_tilde "${CLAUDE_SUBAGENT_CACHE_DIR:-$HOME/.claude/state/subagent-cache}")
F="$DIR/$AGENT"
if [[ ! -f "$F" ]]; then
  mkdir -p "$DIR" 2>/dev/null || exit 0
  find "$DIR" -type f -mtime +2 -delete 2>/dev/null   # agents from days ago, their .ctx files too
fi
NOW=$(date +%s); LAST=0; GAPS=0; STOPPED=0
[[ -f "$F" ]] && read -r LAST GAPS STOPPED < "$F"
[[ "$LAST" =~ ^[0-9]+$ && "$GAPS" =~ ^[0-9]+$ && "$STOPPED" =~ ^[012]$ ]] || { LAST=0; GAPS=0; STOPPED=0; }

# STOPPED: 0 running, 1 denied until it replies, 2 replied and idle.
if [[ "$EVENT" == SubagentStop ]]; then
  printf '%s %s 2\n' "$NOW" "$GAPS" > "$F" 2>/dev/null
  # The context the agent ends with, for resume_notice: its last usage in the
  # transcript's tail, all four token counts. A size from an earlier run never
  # outlives this stop.
  rm -f "$F.ctx" 2>/dev/null
  if [[ -n "$TPATH" && -f "$TPATH" ]]; then
    CTX=$(tail -c 400000 "$TPATH" 2>/dev/null | jq -nR '[inputs | fromjson? | .message.usage? | select(type == "object")
      | [.input_tokens, .cache_read_input_tokens, .cache_creation_input_tokens, .output_tokens | numbers] | add] | last // empty' 2>/dev/null)
    [[ "$CTX" =~ ^[0-9]+$ ]] && printf '%s\n' "$CTX" > "$F.ctx" 2>/dev/null
  fi
  exit 0
fi
(( STOPPED == 2 )) && { GAPS=0; STOPPED=0; LAST=0; }   # resumed: a new run

COLD=0; (( LAST > 0 && NOW - LAST > TTL )) && COLD=1
if (( STOPPED )); then
  if (( COLD )); then GAPS=0; STOPPED=0; COLD=0; fi   # resumed later, on purpose
else
  GAPS=$((GAPS + COLD))
  (( GAPS >= MAX )) && STOPPED=1
fi
printf '%s %s %s\n' "$NOW" "$GAPS" "$STOPPED" > "$F" 2>/dev/null

if (( STOPPED )); then
  emit_deny "This subagent's prompt cache has expired $GAPS times between its calls (it lives $((TTL / 60)) minutes, and the machine slept or a call stalled past that), and each time its whole context was written to the cache again at the write price. Stop now: reply with what you found and what is left to do, so the work can resume when someone is around. Set CLAUDE_SUBAGENT_MAX_COLD_STARTS to change the limit."
fi
exit 0
