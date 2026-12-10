#!/usr/bin/env bash
# Denies gh pr ready (not --undo) and gh pr create or new without a draft flag:
# pr-review's ready-check.sh --mark checks the head against a fresh review, then
# runs gh pr ready itself. Inert while that script is missing or has no --mark.
# Messages and notes heredocs are stripped as in git-guard; past that matching is
# textual. Not read: gh api, aliases, script files (docs/known-limitations.md).
if [[ "$0" == */* ]]; then source "${0%/*}/lib.sh"; else source ./lib.sh; fi   # dirname "$0", with no process

read_input
require_jq_or_deny
require_parsable_or_deny
jq_set CMD .tool_input.command
[[ -z "$CMD" ]] && exit 0
joined_pass "$CMD"   # the command as bash joins its lines too (lib/io.sh)
# Each check below needs gh, then pr, then ready, create or new, each after a
# blank. Normalizing drops quotes, backslashes, paths, case and prefixes, and
# puts in `;` or `msg`, none of which makes one of those words, so a command that
# names them in no such order is done here with a builtin match (gh pr view too).
word_filter '(^|[^[:alnum:]_.-])gh[[:space:]](.*[[:space:]])?pr[[:space:]](.*[[:space:]])?(ready|create|new)([^[:alnum:]_-]|$)' "$CMD" || exit 0

# A flag on a line a \ continues is the same command's (gh pr create \ --draft),
# so the lines bash joins are read joined. A newline inside quotes stays a line:
# bash -c runs each. joined_pass reads it as part of the word, for the rest.
if [[ -z "${JOINED_PASS:-}" && "$CMD" == *$'\\\n'* ]]; then
  if [[ -n "${HARNESS_PRESET:-}" ]]; then PG_J=${PRESET_JOINED:-}; else PG_J=$(join_continued_lines "$CMD") || PG_J=""; fi
  [[ "$PG_J" == *$'\001'* ]] && PG_J=$(herestr "$PG_J" tr '\001' '\n')
  [[ -n "$PG_J" ]] && CMD=$PG_J
fi
# A PR body or commit message, by heredoc or quoted, a notes heredoc, and a quoted
# body python, perl, ruby or node runs alone are text (lib/command.sh). Then the two readings git-guard matches: wrappers and
# assignments out, and that with each command's name normalized (/opt/homebrew/bin/gh, GH).
CMD=$(strip_message_args "$(strip_inert_heredocs "$CMD" interp)")
PG_GROUPS=$(separate_groups "$CMD")
two_lines PG_READ "$(normalize_wrappers "$PG_GROUPS")" "$(normalize_command "$CMD" "$PG_GROUPS")"
# A quoted ; | or & is text, but each span below stops at it (gh -R "a;b" pr ready).
# The reading with those hidden is matched beside this one, never instead: a
# shell's -c string does split there (bash -c "cd x; gh pr ready 12").
if [[ "$CMD" == *[\"\'\\]* && "$CMD" == *[\;\&\|]* ]]; then
  PG_NQS=$(neutralize_quoted_separators "$CMD")
  if [[ "$PG_NQS" != "$CMD" ]]; then
    PG_GROUPS=$(separate_groups "$PG_NQS")
    two_lines PG_READ "$PG_READ" "$(normalize_wrappers "$PG_GROUPS")"
    two_lines PG_READ "$PG_READ" "$(normalize_command "$PG_NQS" "$PG_GROUPS")"
  fi
fi

# A command boundary, or the quote that opens a shell's -c string or eval's words.
A='(^|[|&;]|&&|\|\||\$\(|`)[[:space:]]*(((ba|z|da|k|fi)?sh[[:space:]]+(-[-A-Za-z]+[[:space:]]+)*-[A-Za-z]*c[A-Za-z]*|eval)[[:space:]]+["'\'']?)?'
# -R and --repo, which gh takes before pr and before the subcommand too.
GHO='([[:space:]]+(-R[[:space:]]*|--repo(=|[[:space:]]+))[^[:space:]|;&]+)*'
GHPR="gh${GHO}[[:space:]]+pr${GHO}[[:space:]]+"
# Each segment holding one, to its next separator or backtick: a flag after
# either belongs to another command (gh pr ready 1 && echo --undo).
PG_SEGS=$(printf '%s\n' "$PG_READ" | grep -oiE "${A}${GHPR}(ready|create|new)([^[:alnum:]_-][^|;&\`]*|\$)")
case $? in   # only a clean no-match ends the call
  0) PG_WHY="" ;;
  1) exit 0 ;;
  *) PG_SEGS="" PG_WHY="Blocked: pr-guard's grep failed, so it could not tell whether this command marks a PR ready. Retry; if it repeats, run bash ~/.claude/hooks/pr-guard.sh by hand on the payload." ;;
esac

# A bool flag as pflag reads it: --undo, or --undo= a value strconv.ParseBool
# takes as true. One set false anywhere in the segment counts as not set.
TV='=(true|TRUE|True|t|T|1)'; T="(${TV})?"
F='=(false|FALSE|False|f|F|0)'
E='["'\'']?([[:space:]]|$)'
UNDO="(^|[[:space:]])[\"']?--undo${T}${E}"
UNDO_OFF="(^|[[:space:]])[\"']?--undo${F}"
# gh pr create's bool shorthands are d, e, f and w; any other letter takes a
# value, the rest of the cluster or the next word.
DRAFT="(^|[[:space:]])[\"']?(--draft${T}|-[efw]*d[defw]*([BFHRTablmprt][^[:space:]]*)?|-[efw]*d${TV})${E}"
DRAFT_OFF="(^|[[:space:]])[\"']?(--draft|-[efw]*d)${F}"
DRAFT_LONG="(^|[[:space:]])[\"']?--draft${T}${E}"
HELP="(^|[[:space:]])[\"']?(--help|-h|--dry-run)${E}"
# A --draft after a multi-line --body "$(cat <<EOF ...)" or a quoted ; is past
# the segment's end: a long --draft anywhere after the create counts. So does
# one after a real separator (gh pr create; echo --draft): a known limitation.
PG_AFTER=""
shopt -s nocasematch
[[ "$CMD" =~ ${GHPR}(create|new)([^[:alnum:]_-].*)$ ]] && PG_AFTER=${BASH_REMATCH[${#BASH_REMATCH[@]}-1]}
shopt -u nocasematch
PG_HOW="bash ~/.claude/skills/pr-review/bin/ready-check.sh <PR> --reviewed-sha <sha> --mark after a fresh review (it runs gh pr ready itself); with no review, --mark alone marks added tests or the top-level README/CHANGELOG, and --skip-kind docs|comments|generated|pin --mark claims a kind the skill lets skip one"
# A quote or \ that joins the subcommand to a word makes another one (ready"2" is
# ready2), as the filter reads it; a separator right after it starts another command.
PG_JOIN='^["'\''\]+[[:alnum:]_-]'
while IFS= read -r seg; do
  shopt -s nocasematch
  [[ "$seg" =~ ${GHPR}(ready|create|new)(.*)$ ]] || { shopt -u nocasematch; continue; }
  n=${#BASH_REMATCH[@]}; sub=${BASH_REMATCH[n-2]}; rest=${BASH_REMATCH[n-1]}
  case "$sub" in ready) sub=ready ;; *) sub=create ;; esac
  shopt -u nocasematch
  [[ "$rest" =~ $PG_JOIN ]] && continue
  rest=${rest%%[|;&\`]*}
  [[ "$rest" =~ $HELP ]] && continue
  if [[ $sub == ready ]]; then
    [[ "$rest" =~ $UNDO && ! "$rest" =~ $UNDO_OFF ]] && continue
    PG_WHY="Blocked: gh pr ready marks a PR ready for review without checking its head against a fresh review. Mark it ready with $PG_HOW. gh pr ready <PR> --undo (back to draft) runs."
  else
    if ! [[ "$rest" =~ $DRAFT_OFF || "$PG_AFTER" =~ $DRAFT_OFF ]]; then
      [[ "$rest" =~ $DRAFT || "$PG_AFTER" =~ $DRAFT_LONG ]] && continue
    fi
    PG_WHY="Blocked: gh pr create without --draft opens a PR ready for review before a fresh review. Open it as a draft (gh pr create --draft ...), then mark it ready with $PG_HOW."
  fi
  break
done <<< "$PG_SEGS"
[[ -n "$PG_WHY" ]] || exit 0

# The remedy must be there: an older ready-check.sh has no --mark. Builtins, so
# a match on a machine without the skill starts nothing more.
PG_RC="$HOME/.claude/skills/pr-review/bin/ready-check.sh" PG_T=""
[[ -f "$PG_RC" && -r "$PG_RC" ]] || exit 0
IFS= read -r -d '' PG_T < "$PG_RC"
[[ "$PG_T" =~ --mark([^[:alnum:]_-]|$) ]] || exit 0
emit_deny "$PG_WHY"
exit 0
