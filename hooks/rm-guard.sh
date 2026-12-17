#!/usr/bin/env bash
# Recursive remove guard, replacing the Bash(rm -rf:*) deny rules, which matched one
# spelling. A recursive rm of home, root or a top-level folder denies. One of a folder
# near the top of home, or in ~/.claude, asks. Any other, and a target this guard cannot
# read, asks too (rf-elsewhere) except in auto mode, where the classifier sees it (#237 step 9).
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

jq_set HERE .cwd   # where a relative target lands; empty once a cd cannot be followed

# One segment per line, quoted separators kept as text. Split before normalizing:
# normalize_command drops a leading `J=…;`, and the assignment is needed below.
# neutralize first: it classifies the text bash reads, and separate_groups's
# `;;y = 1 << x;;` from `((y = 1 << x))` would read as a heredoc.
unreadable_check rm-guard "$CMD"
NQS=$(neutralize_quoted_separators "$CMD")
CUT=$'\002'   # ends a segment that a substitution cut, so `D=/tmp/$(x)` is no /tmp/
SEGS=$(separate_groups "$NQS" | tr '\n' ';' \
  | sed -E 's/\$\(/'"$CUT"';/g; s/`/'"$CUT"';/g; s/\|\||&&/;/g; s/[|;&]/\n/g'; echo; exec_fn_suffixes "$CMD")
# A cd inside ( ) or $( ) does not outlast it, and the split above cannot see
# where one ends, so with any parenthesis present a cd leaves HERE unknown.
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
    '~/.*'|'$HOME/.*'|'${HOME}/.*') return 0 ;;   # every dotfile: .ssh, .claude, .config
  esac
  [[ "$t" == "$HOME/.*" ]] && return 0          # the same, resolved: `cd ~ && rm -rf .*`
  [[ "$t" =~ ^/[^/]*$ ]] && return 0          # / and every top-level folder
  [[ "$t" == "$HOME" || "$t" == "${HOME%/*}" ]] && return 0
  return 1
}

# abs_path PATH: sets ABS to PATH, as typed, made absolute; fails on one holding a
# variable, a substitution or a `..`, on an empty one, and on a relative one with
# HERE unknown.
abs_path() {
  local p="${1//\"/}"; p="${p//\'/}"; ABS=""
  [[ -n "$p" ]] || return 1
  # shellcheck disable=SC2088  # the tilde as typed; it is expanded here
  case "$p" in
    '~'|'$HOME'|'${HOME}') p=$HOME ;;
    '~/'*) p="$HOME/${p#\~/}" ;;
    '$HOME/'*|'${HOME}/'*) p="$HOME/${p#*/}" ;;
    /*) ;;
    *) [[ -n "$HERE" ]] || return 1; p="${HERE%/}/${p#./}" ;;
  esac
  case "$p" in *'$'*|*'`'*|*..*) return 1 ;; esac
  ABS=${p%/}; ABS=${ABS:-/}
}

# near_home PATH: an absolute path one or two levels under home, or in ~/.claude
# but for what is inside a job's folder or a worktree.
near_home() {
  [[ "$1" == "$HOME"/?* ]] || return 1
  case "${1#"$HOME"/}" in
    .claude/jobs/?*/*|.claude/worktrees/?*) return 1 ;;
    .claude/*) return 0 ;;
    */*/*) return 1 ;;
  esac
}

ELSEWHERE=0   # a recursive rm of a target that neither denies nor asks above
while IFS= read -r seg; do
  seg="${seg#"${seg%%[![:space:]]*}"}"
  cut=0; [[ "$seg" == *"$CUT" ]] && { cut=1; seg="${seg%"$CUT"}"; }
  [[ -z "$seg" ]] && continue
  set -f; set -- $seg; set +f
  [[ "$1" == export && $# -ge 2 ]] && shift
  if [[ $# -eq 1 && "$1" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
    v="${BASH_REMATCH[2]}"; v="${v//\"/}"; v="${v//\'/}"
    [[ $cut == 1 ]] && v='$' || v=$(expand_var "$v")   # `$` is no path this can read
    NAMES+=("${BASH_REMATCH[1]}"); VALUES+=("$v")
    continue
  fi
  seg=$(normalize_command "$seg"); set -f; set -- $seg; set +f
  [[ $# -gt 0 ]] || continue
  if [[ "$1" == cd ]]; then
    # shellcheck disable=SC2088  # a bare cd goes home
    [[ $SUBSHELL == 0 && "${2:-}" != -* ]] && abs_path "$(expand_var "${2:-~}")" && HERE=$ABS || HERE=""
    continue
  fi
  [[ "$1" == rm ]] || continue
  shift
  rec=0; targets=(); opts=1
  for a in "$@"; do
    if [[ $opts -eq 1 && "$a" == -- ]]; then opts=0; continue; fi
    if [[ $opts -eq 1 && "$a" == --* ]]; then
      [[ "$a" == --recursive ]] && rec=1; continue
    fi
    if [[ $opts -eq 1 && "$a" == -?* ]]; then
      [[ "$a" == *[rR]* ]] && rec=1; continue
    fi
    targets+=("$a")
    # A $( ) in double quotes or a heredoc body keeps its ) on the last word, as
    # ) or, once the segment is normalized alone, ; (lib.sh): `*)` is * too.
    c=${a%%[\);]*}; [[ "$c" != "$a" && -n "$c" ]] && targets+=("$c")
  done
  [[ $rec -eq 1 ]] || continue
  [[ ${#targets[@]} -gt 0 ]] || ELSEWHERE=1   # `xargs rm -rf`: no target to read
  for t in ${targets[@]+"${targets[@]}"}; do
    # As typed (`.`, `*`), and as it resolves: `D=~; rm -rf "$D"`, `cd / && rm -rf usr`.
    abs_path "$(expand_var "$t")"
    if catastrophic "$t" || { [[ -n "$ABS" ]] && catastrophic "$ABS"; }; then
      emit_deny "Blocked: recursive rm of $t would remove a home, root, top-level or whole-folder tree. Name what to remove, or ask the user to run it.$HEREDOC_HINT"
      exit 0
    fi
    # Held to the end, so a catastrophic target later in the command still denies.
    if near_home "$ABS"; then
      ask_at_end "This removes $ABS and everything in it. Check that it is the folder you mean and that nothing in it is needed."
    else
      ELSEWHERE=1
    fi
  done
done <<<"$SEGS"
# Claude Code's own prompt for rm sees only an rm it parses: not one in an inline script,
# which Bash(python3:*) allows, and none at all in bypassPermissions. Auto mode drops
# interpreter allow rules, so there the classifier sees each of these (hooks/lib/shadow.sh).
if [[ $ELSEWHERE == 1 ]]; then
  why="A recursive rm this guard cannot place, or of a folder deeper than two levels under home. Check what it removes before approving."
  shadow_hit ask rf-elsewhere "$why" || ask_at_end "$why"
fi
rm_allow
