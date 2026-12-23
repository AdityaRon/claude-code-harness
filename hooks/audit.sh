#!/usr/bin/env bash
# Central audit log. Handles:
#   PostToolUse      — file edits/writes (async)
#   PostToolUseFailure — failed tool calls (async)
#   PermissionDenied — a tool call auto mode refused (async)
#   PostModelSwitch  — the session changed model (blocking, to show its reminder)
#   ConfigChange     — settings file modified mid-session (async)
#   SessionEnd       — session summary, once per session (blocking)
#   Stop             — same summary shape; accepted so the hook still works if
#                      wired to Stop, but note Stop fires at every turn end, so
#                      the harness wires the summary to SessionEnd instead.
if [[ "$0" == */* ]]; then source "${0%/*}/lib.sh"; else source ./lib.sh; fi   # dirname "$0", with no process

read_input
# The fields of a Bash, Edit, Write or Read line, and the time, from one jq: this runs
# after every such call. CLEAN is sanitize's first two steps, done there.
CLEAN='? | values | tostring | sub("\n+\\z"; "") | .[0:4000] | gsub("[\n\r\t]"; " ") | gsub("[\u0001-\u001f]"; "")'
jq_fields EVENT .hook_event_name? TS 'now | strftime("%Y-%m-%dT%H:%M:%SZ")' TOOL ".tool_name $CLEAN" \
  CMD ".tool_input.command $CLEAN" \
  FILE "[.tool_input | .file_path?, .path?, .notebook_path? | values | select(. != \"\")][0] $CLEAN"
[[ -z "$EVENT" ]] && EVENT="unknown"
[[ -n "$TS" ]] || TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
DIR=$PWD

# Collapse newlines, tabs, and control chars to single spaces so one log
# line stays on one line even if the source field contains raw stderr.
sanitize() {
  { printf '%s' "$1" | tr '\n\r\t' '   ' | tr -d '\000-\037'; } 2>/dev/null | head_utf8 200
}

case "$EVENT" in
  Stop|SessionEnd)
    # One jq, and never the transcript: jq -s over a 116 MB one took 1.27 s and
    # 430 MB on one Mac, and a hook killed at SessionEnd's 1.5 s writes no line.
    # turns= only when the payload carries num_turns. Cost is not exposed to hooks.
    # SessionEnd carries why the session ended; Stop does not, so reason= is optional.
    TURNS="" SID="" REASON=""
    command -v jq &>/dev/null && eval "$(printf '%s\n' "$INPUT" | jq -r '@sh "TURNS=\((.num_turns | numbers) // "") SID=\((.session_id | strings) // "") REASON=\((.reason | strings) // "")"' 2>/dev/null)"
    REASON=$(sanitize "$REASON") SID=${SID//[^A-Za-z0-9_.-]/_}
    log_audit "$TS | session_end | turns=${TURNS:-n/a} session=${SID:-?}${REASON:+ reason=$REASON} | $DIR"
    ;;
  PostToolUseFailure)
    TOOL=$(sanitize "$(jq_get '.tool_name')")
    ERR=$(sanitize "$(jq_get '.error')")
    log_audit "$TS | FAILED | ${TOOL:-unknown} | ${ERR:-unknown error} | $DIR"
    ;;
  PermissionDenied)
    # Under defaultMode auto the classifier resolves prompts a human used to
    # see, so this log recorded every ATTEMPT but never the verdict. Working
    # out what was actually being refused meant re-deriving the rule matcher
    # over 40k logged commands; with this arm it is a grep.
    #
    # Needs its own case: falling through to the catch-all below would log a
    # refused command in the same shape as one that ran.
    #
    # Log-only. No `retry` field is emitted, so the denial stands exactly as
    # decided — this arm observes, it does not overturn.
    TOOL=$(sanitize "$(jq_get '.tool_name')")
    # The hooks doc names the field `reason`; `denial_reason` was empty on 27 of 27 lines on one Mac.
    WHY=$(sanitize "$(jq_get '.reason // .denial_reason')")
    # Before the command, which can hold ` | `, so a reader can split the id off.
    ID=$(sanitize "$(jq_get '.tool_use_id')"); MODE=$(sanitize "$(jq_get '.permission_mode')")
    if [[ "$TOOL" == "Bash" ]]; then
      TARGET=$(sanitize "$(jq_get '.tool_input.command')")
    elif [[ "$TOOL" == "Monitor" ]]; then
      TARGET=$(sanitize "$(jq_get '.tool_input.command // .tool_input.ws.url')")
    else
      TARGET=$(sanitize "$(jq_get '.tool_input.file_path')")
      [[ -z "$TARGET" ]] && TARGET=$(sanitize "$(jq_get '.tool_input.path')")
      [[ -z "$TARGET" ]] && TARGET=$(sanitize "$(jq_get '.tool_input.notebook_path')")
    fi
    log_audit "$TS | DENIED | ${TOOL:-unknown} | id=${ID// /_} mode=${MODE// /_} | ${TARGET:-unknown} | ${WHY:-no reason given} | $DIR"
    ;;
  PostModelSwitch)
    # Which model produced a given conclusion is otherwise unrecoverable: every
    # other line here is `<ts> | <tool> | <target> | <dir>` with no model field,
    # so a mid-session switch — deliberate or an automatic fallback — leaves no
    # trace at all. For a long background session doing analysis, that is the
    # difference between "this finding came from the model I chose" and a guess.
    #
    # Post, not Pre: PreModelSwitch can block, and gating the model picker is
    # friction with no security gain. This arm only observes.
    #
    # Field names are read defensively. The payload is documented as snake_case
    # (from_model/to_model); the camelCase fallback costs one jq call and avoids
    # logging "unknown -> unknown" if that ever differs in practice.
    FROM=$(jq_get '.from_model'); [[ -z "$FROM" ]] && FROM=$(jq_get '.fromModel')
    TO=$(jq_get '.to_model');     [[ -z "$TO" ]]   && TO=$(jq_get '.toModel')
    log_audit "$TS | model_switch | $(sanitize "${FROM:-unknown}") -> $(sanitize "${TO:-unknown}") | $DIR"
    # One line for the user, to re-review instructions against the new model, on a
    # real switch only: the event also fires when a resume restores the model.
    # A literal printf: no extra process. systemMessage is shown to the user only
    # when the hook is not async, so settings.json wires this entry synchronously.
    if [[ -n "$FROM" && "$FROM" != "$TO" ]]; then
      printf '%s\n' '{"systemMessage":"Model changed: run /doctor prompt-audit in an interactive session to review CLAUDE.md, rules and skills for this model."}'
    fi
    ;;
  ConfigChange)
    FILE=$(sanitize "$(jq_get '.file_path')")
    log_audit "$TS | config_change | ${FILE:-unknown} | $DIR"
    ;;
  *)
    cut_field TOOL "$TOOL"
    if [[ "$TOOL" == mcp__* ]]; then
      # MCP tools reach outside this machine (mail, drive, calendar, browser)
      # and no PreToolUse guard sees them, so this line is the only record a
      # call happened. Field NAMES only: a send_message payload carries the
      # message body, and the audit log is not the place for it.
      KEYS=$(sanitize "$(jq_get '[(.tool_input // {}) | keys_unsorted[]] | join(",")')")
      log_audit "$TS | ${TOOL} | keys=${KEYS:-none} | $DIR"
    elif [[ "$TOOL" == "Agent" ]]; then
      # Evidence for subagent model and fan-out decisions. Never the prompt.
      TYPE=$(sanitize "$(jq_get '.tool_input.subagent_type')")
      MODEL=$(sanitize "$(jq_get '.tool_input.model')")
      ISO=$(sanitize "$(jq_get '.tool_input.isolation')")
      log_audit "$TS | Agent | type=${TYPE:-general-purpose} model=${MODEL:-inherit} isolation=${ISO:-none} | $DIR"
    elif [[ "$TOOL" == "SendMessage" ]]; then
      # Peer messages can ask another session to act; the recipient's own hooks
      # still gate that, but this is the sender-side record. Never the body.
      TO=$(sanitize "$(jq_get '.tool_input.to')")
      LEN=$(jq_get '(.tool_input.message // "") | length')
      NOTIFY=$(jq_get '.tool_input.notify_when_idle')
      log_audit "$TS | SendMessage | to=${TO:-unknown} chars=${LEN:-0} notify_when_idle=${NOTIFY:-false} | $DIR"
    elif [[ "$TOOL" == Artifact* ]]; then
      # Publishes to claude.ai. WebFetch rules stopped covering these in 2.1.268
      # and no guard sees them, so this is the only record. Never data or text.
      ACT=$(sanitize "$(jq_get '.tool_input.action')")
      URL=$(sanitize "$(jq_get '.tool_input.url')")
      case "$TOOL" in
        Artifact)         EXTRA="file=$(sanitize "$(jq_get '.tool_input.file_path')")" ;;
        ArtifactData)     EXTRA="collection=$(sanitize "$(jq_get '.tool_input.collection')") doc=$(sanitize "$(jq_get '.tool_input.doc_id')")" ;;
        ArtifactComments) EXTRA="thread=$(sanitize "$(jq_get '.tool_input.thread_id')")" ;;
        *)                EXTRA="" ;;
      esac
      log_audit "$TS | $TOOL | action=${ACT:-publish} url=${URL:-new} ${EXTRA} | $DIR"
    elif [[ "$TOOL" == "Bash" ]]; then
      cut_field CMD "$CMD"
      log_audit "$TS | Bash | ${CMD:-unknown} | $DIR"
    elif [[ "$TOOL" == "Monitor" ]]; then
      # A monitor runs a shell command or opens a WebSocket for up to 30 min.
      SRC=$(sanitize "$(jq_get '.tool_input.command // (.tool_input.ws.url | values | "ws " + .)')")
      log_audit "$TS | Monitor | ${SRC:-unknown} | $DIR"
    else
      cut_field FILE "$FILE"
      log_audit "$TS | ${TOOL:-unknown} | ${FILE:-unknown} | $DIR"
    fi
    ;;
esac
