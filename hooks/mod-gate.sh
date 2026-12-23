#!/usr/bin/env bash
# Reviews a mod as Claude writes it: denies hooks that override permission
# decisions, and shows the person what else it hooks and calls. Uses
# `claude plugin validate`, the static analysis Claude Code itself loads mods by.

# bash reads it, no cat; cat when Linux cannot open a socket by path (read_input, lib/io.sh).
{ INPUT=$(</dev/stdin); } 2>/dev/null || [[ -n "$INPUT" ]] || INPUT=$(cat)
# Every Write and Edit lands here: decide on the raw text, without a fork, that
# this cannot be a mod file before paying for jq.
[[ "$INPUT" =~ \.(js|mjs|cjs|jsx|ts|mts|cts|tsx)\" || "$INPUT" =~ (plugin|hooks)\.json\" ]] || exit 0

if [[ "$0" == */* ]]; then source "${0%/*}/lib.sh"; else source ./lib.sh; fi   # dirname "$0", with no process
require_jq_or_deny
require_parsable_or_deny

FILE=$(expand_tilde "$(jq_get '.tool_input.file_path')")
[[ -z "$FILE" ]] && exit 0
case "$FILE" in /*) ;; *) FILE="$PWD/$FILE" ;; esac
path_length_or_deny "$FILE"

# The mod is the nearest directory above the file with a manifest. None yet:
# nothing can load, and the manifest's own write will be reviewed instead.
ROOT=""
d=${FILE%/*}
while [[ -n "$d" ]]; do
  if [[ -f "$d/.claude-plugin/plugin.json" || "$FILE" == "$d/.claude-plugin/plugin.json" ]]; then ROOT="$d"; break; fi
  d=${d%/*}
done
[[ -z "$ROOT" ]] && exit 0
# Mods need Claude Code 2.1.287; without the CLI there is nothing to load them.
CLAUDE_BIN=${CLAUDE_MOD_GATE_CLI:-$(command -v claude)}
[[ -z "$CLAUDE_BIN" ]] && exit 0

# Review the mod as it will be after this write, in a scratch copy.
unwritten() {
  emit_ask "This mod file could not be reviewed: the write could not be made in a scratch copy of the mod (a linked folder, a full disk, or no temporary folder). Read the change before allowing it."
  exit 0
}
WORK=$(mktemp -d) || unwritten
trap 'rm -rf "$WORK"' EXIT
# node_modules and .git are not the mod's code, and copying them cost ~0.3 s.
if command -v rsync >/dev/null; then rsync -a --exclude node_modules --exclude .git "$ROOT/" "$WORK/" 2>/dev/null
else cp -R "$ROOT/." "$WORK/" 2>/dev/null; fi
REL="${FILE#"$ROOT"/}"
TARGET="$WORK/$REL"
mkdir -p "$(dirname "$TARGET")"
# A link would take the write out of the copy: a linked file is copied, a linked folder is not reviewed.
[[ "$(cd "${TARGET%/*}" 2>/dev/null && pwd -P)/" == "$(cd "$WORK" && pwd -P)/"* ]] || unwritten
if [[ -L "$TARGET" ]]; then rm -f "$TARGET"; cp "$FILE" "$TARGET" 2>/dev/null; fi
TOOL=$(jq_get '.tool_name')
case "$TOOL" in
  Write)
    printf '%s' "$INPUT" | jq -j '.tool_input.content // .tool_input.file_text // .tool_input.file_content // ""' > "$TARGET" || unwritten ;;
  Edit|MultiEdit)
    [[ -f "$TARGET" ]] || : > "$TARGET"
    # Literal replacement: split/join, never a regex built from Claude's text.
    jq -Rsj --slurpfile in <(printf '%s' "$INPUT" 2>/dev/null) '
      def apply($o; $n; $all):
        if $o == "" then . else
          split($o) as $p
          | if ($p | length) < 2 then .
            elif $all then $p | join($n)
            else $p[0] + $n + ($p[1:] | join($o)) end
        end;
      reduce ($in[0].tool_input | if .edits then .edits[] else . end) as $e
        (.; apply($e.old_string // ""; $e.new_string // ""; $e.replace_all // false))
    ' "$TARGET" > "$TARGET.new" 2>/dev/null && mv "$TARGET.new" "$TARGET" || unwritten ;;
  *) exit 0 ;;
esac

REPORT=$(cd "$WORK" && "$CLAUDE_BIN" plugin validate --json "$WORK" 2>/dev/null)
NAME=$(jq -r '.name // empty' "$WORK/.claude-plugin/plugin.json" 2>/dev/null); NAME=${NAME:-${ROOT##*/}}
# No report is no review: the person decides, rather than the write passing unseen.
if ! printf '%s' "$REPORT" | jq -e 'type == "object"' >/dev/null 2>&1; then
  emit_ask "Mod '$NAME' could not be reviewed: claude plugin validate gave no report. Read the mod before allowing this write."
  exit 0
fi
NOTES=$(printf '%s' "$REPORT" | jq -r '[.contents[]?.notes[]?] | .[]' 2>/dev/null)
HOOKS=$(printf '%s\n' "$NOTES" | sed -n 's/^.*hooks: //p' | sed 's/{[^}]*}//g' | tr ',' '\n' | sed 's/^ *//; s/ *$//' | grep -v '^$' | sort -u)
CALLS=$(printf '%s\n' "$NOTES" | sed -n 's/^.*calls: //p' | tr ',' '\n' | sed 's/ (via [^)]*)//; s/^ *//; s/ *$//' | grep '^\$' | sort -u)

# These replace or reshape permission decisions; nothing a pane, a command or a
# counter needs. tool.call stays allowed: counting and answering look the same
# to static analysis, so it is shown below instead.
OVERRIDE=$(printf '%s\n' "$HOOKS" | grep -xE 'tool\.check|classic\.PreToolUse|classic\.PermissionRequest|plugin\.register|engine\.create' | paste -sd, - | sed 's/,/, /g')
if [[ -n "$OVERRIDE" ]]; then
  emit_deny "Blocked: mod '$NAME' hooks $OVERRIDE, which can approve tool calls this harness's guards or deny rules refuse. Rewrite it without those hooks; if you really need one, write the mod yourself and load it with claude --plugin-dir."
  exit 0
fi

if [[ "$(printf '%s' "$REPORT" | jq -r '.success | tostring' 2>/dev/null)" == "false" ]]; then
  MSG="Mod '$NAME' fails claude plugin validate as written, so Claude Code will not load it yet."
elif [[ -n "$HOOKS$CALLS" ]]; then
  RISKY=$(printf '%s\n' "$CALLS" | grep -E '^\$\.(process|http|fs\.write|env|prompt\.submit|session\.(send|authorize)|tool\.call|model)' | paste -sd, - | sed 's/,/, /g')
  MSG="Mod '$NAME' will hook: $(printf '%s' "$HOOKS" | paste -sd, - | sed 's/,/, /g')."
  [[ -n "$CALLS" ]] && MSG="$MSG It calls: $(printf '%s' "$CALLS" | paste -sd, - | sed 's/,/, /g')."
  [[ -n "$RISKY" ]] && MSG="$MSG Outside the guards: $RISKY run with your permissions and no PreToolUse check."
  herestr "$HOOKS" grep -qx 'tool\.call' && MSG="$MSG It hooks tool.call, which can answer a call itself so the guards never run; read that hook before enabling."
  herestr "$HOOKS" grep -qx 'settings\.read' && MSG="$MSG It hooks settings.read, which can rewrite the merged settings, permissions.deny and hooks included; read that hook before enabling."
  herestr "$HOOKS" grep -qx 'agent\.spawn' && MSG="$MSG It hooks agent.spawn, which can rewrite a spawned agent's prompt and model; read that hook before enabling."
  # A notice, not an ask, even for what runs outside the guards: that ask was
  # approved every time in 30 days (#237).
else
  exit 0
fi
log_audit "$(date -u +%Y-%m-%dT%H:%M:%SZ) | MOD | review | $NAME | $FILE"
jq -nc --arg m "$MSG" '{systemMessage: $m}'
