#!/usr/bin/env bash
# Recursive remove guard, replacing the Bash(rm -rf:*) deny rules: those matched
# one spelling and refused this session's own scratch folder. Catastrophic targets
# deny; rm -rf runs silently only when every target is in a scratch folder.
if [[ "$0" == */* ]]; then source "${0%/*}/lib.sh"; else source ./lib.sh; fi   # dirname "$0", with no process

read_input
require_jq_or_deny
require_parsable_or_deny
jq_set CMD .tool_input.command
[[ -z "$CMD" ]] && exit 0
joined_pass "$CMD"   # the command as bash joins its lines too (lib/io.sh)
# disk-space.py deletes only with --apply. Its native ask rules see four prefixes,
# and Bash(python3:*) allows the rest, so any text naming both asks wherever this
# guard would allow; a deny below still wins.
DS_APPLY=0
word_filter 'disk-space\.py' "$CMD" && word_filter '[-][-]apply' "$CMD" && DS_APPLY=1
rm_allow() {
  [[ $DS_APPLY -eq 1 ]] && decide ask disk-space-apply "disk-space.py with --apply deletes old job tmp entries, a clone or Bazel output bases. Read the listing it printed, then approve."
  exit 0
}
# A quote may follow: subprocess.run(['rm', '-rf', x]) in an inline script. Then the text
# bash reads, in any case (r''m; RM runs rm on macOS's disk), as the full read sees it.
RM_WORD='(^|[^[:alnum:]_.-])rm([[:space:]"'\'']|$)'
RM_BARE='(^|[^[:alnum:]_.-])rm([^[:alnum:]_.-]|$)'
# A notes or commit-message body is text, not a command (lib.sh), as it is to
# the other guards: drop it, then look for the words again in what is left.
HEREDOC_HINT=""
if [[ "$CMD" == *'<<'* ]] && { [[ "$CMD" =~ $RM_WORD ]] || (( DS_APPLY )) || word_filter "$RM_BARE" "$CMD"; }; then
  HEREDOC_HINT=" If the rm is text in a heredoc body (notes), write the notes in a call of their own, or with the Write tool."
  CMD=$(strip_inert_heredocs "$CMD")
  (( DS_APPLY )) && { word_filter 'disk-space\.py' "$CMD" && word_filter '[-][-]apply' "$CMD" || DS_APPLY=0; }
fi
[[ "$CMD" =~ $RM_WORD ]] || word_filter "$RM_BARE" "$CMD" || rm_allow
# A script's shell-outs are checked as commands of their own (lib.sh).
check_inline_shellouts rm flat

jq_set CWD .cwd
SCRATCH=$(session_scratch "$CMD"$'\n'"$CWD")
# A command that sets the variables in_scratch trusts gets no scratch allowance.
if printf '%s\n' "$CMD" | grep -qE '(^|[^A-Za-z0-9_])(CLAUDE_JOB_DIR|HOME|TMPDIR)[[:space:]]*='; then
  SCRATCH=""; TMPDIR=""
fi
BASE=""
[[ -n "$CWD" ]] && BASE=$(in_scratch "$CWD" "$SCRATCH" "") || BASE=""

# One segment per line, quoted separators kept as text. Split before normalizing:
# normalize_command drops a leading `J=…;`, and the assignment is needed below.
# neutralize first: it classifies the text bash reads, and separate_groups's
# `;;y = 1 << x;;` from `((y = 1 << x))` would read as a heredoc.
unreadable_check rm-guard "$CMD"
NQS=$(neutralize_quoted_separators "$CMD")
SEGS=$(separate_groups "$NQS" | tr '\n' ';' \
  | sed -E 's/\$\(/;/g; s/`/;/g; s/\|\||&&/;/g; s/[|;&]/\n/g'; echo; exec_fn_suffixes "$CMD")
# A cd inside ( ) or $( ) does not outlast it, and the split above cannot see
# where one ends, so with any parenthesis present a cd never widens BASE.
SUBSHELL=0; [[ "$CMD" == *'('* ]] && SUBSHELL=1

NAMES=(); VALUES=()
lookup() {   # value of a simple NAME=value set earlier in this command
  local k
  for (( k=${#NAMES[@]}-1; k>=0; k-- )); do [[ "${NAMES[$k]}" == "$1" ]] && { printf '%s' "${VALUES[$k]}"; return 0; }; done
  return 1
}
expand_var() {   # $NAME/rest or ${NAME}/rest → value/rest, for names set above
  local t="${1//\"/}" name rest v
  t="${t//\'/}"
  if [[ "$t" =~ ^\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?(/.*)?$ ]]; then
    name="${BASH_REMATCH[1]}"; rest="${BASH_REMATCH[2]}"
    v=$(lookup "$name") && { printf '%s%s' "$v" "$rest"; return; }
  fi
  printf '%s' "$t"
}

catastrophic() {
  local t="${1//\"/}"; t="${t//\'/}"; t="${t%/}"
  # shellcheck disable=SC2088  # literal targets as typed, not paths to expand
  case "$t" in
    ''|'~'|'$HOME'|'${HOME}'|'.'|'..'|'*'|'./*'|'../*'|'~/*'|'$HOME/*'|'${HOME}/*'|'/*') return 0 ;;
  esac
  [[ "$t" =~ ^/[^/]*$ ]] && return 0          # / and every top-level folder
  [[ "$t" == "$HOME" || "$t" == "${HOME%/*}" ]] && return 0
  return 1
}

while IFS= read -r seg; do
  seg="${seg#"${seg%%[![:space:]]*}"}"
  [[ -z "$seg" ]] && continue
  set -f; set -- $seg; set +f
  [[ "$1" == export && $# -ge 2 ]] && shift
  if [[ $# -eq 1 && "$1" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
    v="${BASH_REMATCH[2]}"; v="${v//\"/}"; v="${v//\'/}"
    NAMES+=("${BASH_REMATCH[1]}"); VALUES+=("$(expand_var "$v")")
    continue
  fi
  seg=$(normalize_command "$seg"); set -f; set -- $seg; set +f
  [[ $# -gt 0 ]] || continue
  if [[ "$1" == cd ]]; then
    [[ $SUBSHELL == 1 ]] && { BASE=""; continue; }
    BASE=$(in_scratch "$(expand_var "${2:-}")" "$SCRATCH" "$BASE") || BASE=""
    continue
  fi
  [[ "$1" == rm ]] || continue
  shift
  rec=0; force=0; targets=(); opts=1
  for a in "$@"; do
    if [[ $opts -eq 1 && "$a" == -- ]]; then opts=0; continue; fi
    if [[ $opts -eq 1 && "$a" == --* ]]; then
      [[ "$a" == --recursive ]] && rec=1; [[ "$a" == --force ]] && force=1; continue
    fi
    if [[ $opts -eq 1 && "$a" == -?* ]]; then
      [[ "$a" == *[rR]* ]] && rec=1; [[ "$a" == *f* ]] && force=1; continue
    fi
    targets+=("$a")
    # A $( ) in double quotes or a heredoc body keeps its ) on the last word, as
    # ) or, once the segment is normalized alone, ; (lib.sh): `*)` is * too.
    c=${a%%[\);]*}; [[ "$c" != "$a" && -n "$c" ]] && targets+=("$c")
  done
  [[ $rec -eq 1 ]] || continue
  for t in ${targets[@]+"${targets[@]}"}; do
    if catastrophic "$t"; then
      emit_deny "Blocked: recursive rm of $t would remove a home, root, top-level or whole-folder tree. Name what to remove, or ask the user to run it.$HEREDOC_HINT"
      exit 0
    fi
  done
  [[ $force -eq 1 ]] || continue
  ok=1
  [[ ${#targets[@]} -eq 0 ]] && ok=0
  for t in ${targets[@]+"${targets[@]}"}; do
    in_scratch "$(expand_var "$t")" "$SCRATCH" "$BASE" >/dev/null || { ok=0; break; }
  done
  # Shadowed (lib/shadow.sh): the loop goes on, so a later catastrophic target still denies.
  if [[ $ok -eq 0 ]]; then
    if [[ -n "$SCRATCH" ]]; then
      decide deny rf-outside-scratch "Blocked: rm -rf outside this session's scratch folders (\$CLAUDE_JOB_DIR/tmp, or \$TMPDIR/<job id> under the sandbox), where it runs freely. Remove files by name, or ask the user to run it."
    else
      decide deny rf-outside-scratch "Blocked: rm -rf with no session scratch folder to confine it. Remove files by name, or ask the user to run it."
    fi
  fi
done <<<"$SEGS"
rm_allow
