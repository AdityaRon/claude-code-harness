#!/usr/bin/env bash
# Git operations that the deny rules miss or that lose work:
#   deny: force pushes (--force, an f in any short cluster, a + refspec,
#         --mirror), broad staging (., -A, :/, $(pwd)), staging credential
#         files, core.hooksPath by -c or git config, a ! alias, any mention of
#         .git/hooks, history rewrites, reset --hard, clean -f, and checkout or
#         restore of the whole tree
#   ask:  glob staging, stash drop/clear, remote branch deletion whose tip no
#         other ref holds, remote set-url/add, any other alias, and a
#         subcommand held in a variable or a function's arguments
#   runs: local branch deletion, worktree remove --force, and identity and
#         signing config, whose asks were approved every time (#237)
# Most patterns start at a command boundary, but matching is textual: the same
# words in a heredoc, or in a message this cannot prove is text, can still match.
if [[ "$0" == */* ]]; then source "${0%/*}/lib.sh"; else source ./lib.sh; fi   # dirname "$0", with no process

# The command without message heredoc bodies or quoted messages (lib.sh).
strip_messages() { strip_message_args "$(strip_inert_heredocs "$1")"; }

read_input
require_jq_or_deny
require_parsable_or_deny
jq_set CMD .tool_input.command
[[ -z "$CMD" ]] && exit 0
joined_pass "$CMD"   # the command as bash joins its lines too (lib/io.sh)
# Every check below names git. Normalizing drops quotes and backslashes, lowers
# case, and removes paths and prefixes; what it puts in (below) makes no git, so
# a command with no git once quotes and backslashes are gone is done, before
# ~35 ms of it.
# tr, not ${CMD//…}: bash 3.2's substitution took 30 s on an 8,000-byte command.
# Under the dispatcher its jq already made that text (cmd_bare, lib/io.sh).
cmd_bare "$CMD" && R=$BARE || R=$(printf '%s' "$CMD" | tr -d '"'\''\\')
# A memory kill latched for this session (tcc-check.sh, bin/mem-monitor.py): a git
# command naming commit or push, and a gh command naming merge, are denied until
# latch-lift.sh lifts the latch at the user's next prompt. A deny tells the model,
# so it arms the latch, but not a subagent's (agent_id): its parent was not told.
# With no latch on the machine this is one glob; the session id is the dispatcher's.
case "$R" in *[Gg][Ii][Tt]*|*[Gg][Hh]*)
  GG_KL=${CLAUDE_HARNESS_STATE:-$HOME/.claude/state}/kill-latch; GG_KL=${GG_KL/#\~/$HOME}
  for GG_F in "$GG_KL"/*; do
    [[ -e "$GG_F" ]] || break
    jq_set GG_SID .session_id
    GG_F="$GG_KL/$GG_SID" GG_EXP="" GG_WHO="" GG_ARMED="" GG_NOW=${BG_AT:-}
    [[ "$GG_SID" =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$ && -f "$GG_F" ]] || break
    { IFS= read -r GG_EXP; IFS= read -r GG_WHO
      while IFS= read -r GG_L; do [[ "$GG_L" == armed ]] && GG_ARMED=1; done; } 2>/dev/null < "$GG_F"
    [[ "$GG_NOW" =~ ^[0-9]+$ ]] || GG_NOW=$(date +%s)
    [[ "$GG_EXP" =~ ^[0-9]+$ && "$GG_NOW" =~ ^[0-9]+$ ]] && (( GG_EXP > GG_NOW )) || break
    shopt -s nocasematch
    if [[ "$R" == *git* && "$R" =~ (^|[^A-Za-z0-9_.-])(commit|push)([^A-Za-z0-9_.-]|$) ]] \
       || [[ "$R" =~ (^|[^A-Za-z0-9_.-])gh([^A-Za-z0-9_.-]|$) && "$R" =~ (^|[^A-Za-z0-9_.-])merge([^A-Za-z0-9_.-]|$) ]]; then
      GG_AG=""; [[ -z "$GG_ARMED" && "$INPUT" == *'"agent_id"'* ]] && jq_set GG_AG .agent_id
      [[ -n "$GG_ARMED$GG_AG" ]] || { printf 'armed\n' >> "$GG_F"; } 2>/dev/null
      emit_deny "Blocked: a memory kill was recorded for this session ($GG_F, written by ${GG_WHO:-?}), so git commit, git push and gh pr merge are denied. Do not commit, push or merge work that ran while memory ran out: report to the user what was killed and end the turn. The latch lifts at the user's next prompt and expires $(( (GG_EXP - GG_NOW + 59) / 60 )) min from now; the user can delete that file to lift it sooner."
      exit 0
    fi
    shopt -u nocasematch
    break
  done ;;
esac
[[ "$R" == *[Gg][Ii][Tt]* ]] || exit 0
# The same for the words of the gate further down ("Each check below contains
# one of these"), where git status, log, diff, show, commit and fetch end after
# ~7 more processes. A command naming none of them is done here, with a builtin
# match, unless it holds what lets it mean more than its text: $ or a backtick
# (an expansion; the subcommand-in-a-variable ask), << or (( (unreadable_check),
# or an interpreter (check_inline_shellouts, which asks on a shell-out it cannot
# read). The lines bash joins were checked above, by joined_pass. Sound only if
# no step below makes one of these words where R has none: they drop text, lower
# case, or put in `;`, `msg` (strip_message_args), %3B, %26 or %7C
# (neutralize_quoted_separators) or .envTEMPLATE, and none of those completes one.
GG_GATE='hooks|push|reset|clean|branch|checkout|restore|stash|worktree|add|config|remote|filter-|update-ref|reflog|[$`]|<<|\(\(|python|node|ruby|perl|php|bun|deno'
shopt -s nocasematch
[[ "$R" =~ $GG_GATE ]] || exit 0
shopt -u nocasematch
CMD=$(strip_inert_heredocs "$CMD")
unreadable_check git-guard "$CMD"
# A script's shell-outs are checked as commands (lib.sh). The .git/hooks check
# still reads the script's text: open('.git/hooks/x', 'w') writes there too.
INLINE_TEXT=$CMD
check_inline_shellouts git flat
# The .git/hooks check still reads a quoted message, as it always has.
MSG_FREE=$(strip_message_args "$CMD")
HOOKS_TEXT=""
[[ "$MSG_FREE" != "$CMD" ]] && two_lines HOOKS_TEXT "$CMD" "$(normalize_command "$CMD")"
CMD=$MSG_FREE
# A quoted or escaped ; | or & is text, but every [^|;&] span below stopped at
# it: `git push origin "a;b" --force` was allowed. The reading with those hidden
# (lib.sh) is matched beside the one as typed, never instead of it, since an
# inner shell does split there (`bash -c "true; git push -f"`).
NQS=""
[[ "$CMD" == *[\"\'\\]* && "$CMD" == *[\;\&\|]* ]] && NQS=$(neutralize_quoted_separators "$CMD")
[[ "$NQS" == "$CMD" ]] && NQS=""

# Strip assignment/wrapper prefixes before anything below matches. The anchor A
# admits only real command boundaries, so `VAR=1 git push -f`, `env FOO=bar git
# push -f`, `nohup git push -f` and `timeout 60 git push -f` each defeated every
# check in this file while the bare form was denied. `/usr/bin/git` and `GIT`
# did the same. The second line is the fully normalized form; see lib.sh.
# Both lines start from separate_groups' reading, made once for both.
GG_GROUPS=$(separate_groups "$CMD")
two_lines CMD "$(normalize_wrappers "$GG_GROUPS")" "$(normalize_command "$CMD" "$GG_GROUPS")"
TYPED=$CMD   # for a match that lifts a check rather than raising one
NQREAD=""
[[ -n "$NQS" ]] && { GG_GROUPS=$(separate_groups "$NQS")
  two_lines NQREAD "$(normalize_wrappers "$GG_GROUPS")" "$(normalize_command "$NQS" "$GG_GROUPS")"
  two_lines CMD "$CMD" "$NQREAD"; }

A='(^|[|&;]|&&|\|\||\$\(|`)\s*'

# Global options that git accepts BETWEEN `git` and the subcommand. Left
# unhandled, any of these (e.g. `git -c k=v push --force`, `git -C dir add .`)
# breaks the `git\s+<subcmd>` adjacency and slips past every check below —
# and `-c core.hooksPath=…` is itself a code-exec vector. GOPT matches one
# such option (with its argument); GIT allows zero or more before the subcommand.
GOPT='(-c[= ][^ ]+|-C[= ][^ ]+|--git-dir[= ][^ ]+|--work-tree[= ][^ ]+|--namespace[= ][^ ]+|--exec-path([= ][^ ]+)?|--no-pager|--bare|--literal-pathspecs|-p|-P)'
# xargs runs git with stdin appended, so `echo main | xargs git push --force`
# reaches git from behind a word that is not a command boundary.
XARGS='(xargs(\s+-[A-Za-z0-9]+(\s+\{\})?)*\s+)?'
GIT="${XARGS}git(\s+${GOPT})*\s+"
# The checks that lift a decision keep A0 and GIT0, the terms above. The ones
# that raise one take two more shapes, as bash reads them. An option's value may
# be quoted, blanks and all (`git -c "user.name=A B" push --force`, `git -C 'a b'
# reset --hard`): [^ ]+ ended inside it. And the quote that opens a shell's -c
# string or eval's words starts a command (`bash -c "git push --force"`).
A0=$A; GIT0=$GIT
QV='([^ ]+|("[^"]*"|'\''[^'\'']*'\''|[^[:space:]"'\''])+)'   # a value as above, or one with quoted blanks
GOPT="(-c[= ]${QV}|-C[= ]${QV}|--git-dir[= ]${QV}|--work-tree[= ]${QV}|--namespace[= ]${QV}|--exec-path([= ]${QV})?|--no-pager|--bare|--literal-pathspecs|-p|-P)"
GIT="${XARGS}git(\s+${GOPT})*\s+"
A='(^|[|&;]|&&|\|\||\$\(|`)\s*(((ba|z|da|k|fi)?sh\s+(-[-A-Za-z]+\s+)*-[A-Za-z]*c[A-Za-z]*|eval)\s+["'\'']?)?'

# --- What the checks below match -----------------------------------------
# Each check's pattern, named once. Most are ${A}${GIT} and a suffix; GG_SFX
# lists the suffixes and GG_RULES the rest, for the union after them.
TREE='(checkout|restore)\s+([^|;&]*[[:space:]])?(--\s+)?(\.{1,2}/?|:/)([[:space:]]|;|&|\||\)|$)'
TREEQ='(checkout|restore)\s+([^|;&]*[[:space:]])?(--\s+)?["'\'']?(\.{1,2}/?|:/)["'\'']?([[:space:]]|\)|$)'
# git accepts --del and -qd, so the push --delete check does.
PUSH_DEL='(--de(l|le|let|lete)?\b|-[A-Za-z0-9]*d[A-Za-z0-9]*\b|\+?:[^[:space:]|;&])'
BROAD="['\"]?(-[A-Za-z]*A[A-Za-z]*|--a(l|ll)?|\.{1,2}/?|:/|\\$\(\s*pwd\s*\)|\\$\{?PWD\}?)['\"]?"   # -vA bundles; git takes --al
SENSITIVE=(
  '\.env(\s|$)'
  '\.env\.'
  '\.envrc(\s|$)'
  '\.pem(\s|$)'
  '\.key(\s|$)'
  'id_rsa'
  'id_ed25519'
  '\.aws/credentials'
  '\.netrc(\s|$)'
  '\.git-credentials(\s|$)'
  '\.pgpass(\s|$)'
  # Config-shaped secret files only — not secrets.py / secrets.ts (source code).
  'secrets\.(ya?ml|json|txt|env|cfg|conf|ini|properties|toml|enc)'
)
# One grep for the whole list, since every name gets the same deny. A grep each
# was 12 process starts on a git add that stages none of them.
SENSITIVE_RE=""
for P in "${SENSITIVE[@]}"; do SENSITIVE_RE="${SENSITIVE_RE:+$SENSITIVE_RE|}($P)"; done
SFX_SUB_VAR="[\"']?\\\$"
SFX_FORCE_PUSH="push\b[^|;&]*([[:space:]]-[A-Za-z]*f[A-Za-z]*([[:space:];&|)\"']|$)|--force\b|--force-with-lease\b)"
SFX_FORCE_REF="push\b[^|;&]*([[:space:]]['\"]?\+[A-Za-z0-9_./*-]|--mirror\b|[[:space:]]['\"]?--m(i|ir|irr|irro)?\b)"
SFX_RESET_HARD="reset\s+[^|;&]*--hard\b"
SFX_CLEAN_F="clean\s+[^|;&]*-[a-zA-Z]*f"
SFX_TREE_SEG="(checkout|restore)\s+[^|;&]*"
SFX_STASH_DROP="stash\s+(drop|clear)\b"
SFX_PUSH_DELETE="push\s([^|;&]*\s)?${PUSH_DEL}"
SFX_BROAD_ADD="add\s+([^|;&]*[[:space:]])?(--\s+)?${BROAD}([[:space:]]|;|&|\||\)|$)"
SFX_GLOB_ADD="add\s+[^|;&]*['\"]?\*"
SFX_SENSITIVE_ADD="add\s.*(${SENSITIVE_RE})"
SFX_CONFIG_HOOKSPATH="config\s+.*core\.hooksPath"
SFX_ALIAS_BANG="config\s+[^|;&]*alias\.[A-Za-z0-9_.-]+\s+['\"]?[[:space:]]*!"
SFX_ALIAS="config\s+[^|;&]*alias\."
SFX_REMOTE_SET="remote\s+(set-url|add)\b"
SFX_HISTORY="(filter-branch|filter-repo|update-ref|reflog\s+expire)\b"
GG_SFX=("$SFX_SUB_VAR" "$SFX_FORCE_PUSH" "$SFX_FORCE_REF" "$SFX_RESET_HARD" "$SFX_CLEAN_F" "$SFX_TREE_SEG"
  "$SFX_STASH_DROP" "$SFX_PUSH_DELETE" "$SFX_BROAD_ADD" "$SFX_GLOB_ADD" "$SFX_SENSITIVE_ADD" "$SFX_CONFIG_HOOKSPATH"
  "$SFX_ALIAS_BANG" "$SFX_ALIAS" "$SFX_REMOTE_SET" "$SFX_HISTORY")
RE_SUB_VAR="${A}${GIT}${SFX_SUB_VAR}"
RE_FORCE_PUSH="${A}${GIT}${SFX_FORCE_PUSH}"
RE_FORCE_REF="${A}${GIT}${SFX_FORCE_REF}"
RE_RESET_HARD="${A}${GIT}${SFX_RESET_HARD}"
RE_CLEAN_F="${A}${GIT}${SFX_CLEAN_F}"
RE_TREE_SEG="${A}${GIT}${SFX_TREE_SEG}"
RE_STASH_DROP="${A}${GIT}${SFX_STASH_DROP}"
RE_PUSH_DELETE="${A}${GIT}${SFX_PUSH_DELETE}"
RE_BROAD_ADD="${A}${GIT}${SFX_BROAD_ADD}"
RE_GLOB_ADD="${A}${GIT}${SFX_GLOB_ADD}"
RE_SENSITIVE_ADD="${A}${GIT}${SFX_SENSITIVE_ADD}"
RE_CONFIG_HOOKSPATH="${A}${GIT}${SFX_CONFIG_HOOKSPATH}"
RE_ALIAS_BANG="${A}${GIT}${SFX_ALIAS_BANG}"
RE_ALIAS="${A}${GIT}${SFX_ALIAS}"
RE_REMOTE_SET="${A}${GIT}${SFX_REMOTE_SET}"
RE_HISTORY="${A}${GIT}${SFX_HISTORY}"
RE_SUB_TICK="(^|[|&;]|&&|\|\||\\\$\()\s*${GIT}\`"
RE_HOOKSPATH_OPT="${A}git\b[^|;&]*-c[= ]core\.hookspath"   # read with -i
RE_TREE_TYPED="${A0}${GIT0}${TREE}"
RE_HOOKS_DIR="\.git/hooks(/|\b)"
GG_RULES=("$RE_SUB_TICK" "$RE_HOOKSPATH_OPT" "$RE_TREE_TYPED" "$RE_HOOKS_DIR")
# The prefix once: BSD grep took 4.9 s on 1.5 MB with it in each of 16, 0.8 s this way.
GG_UNION=""
for P in "${GG_SFX[@]}"; do GG_UNION="${GG_UNION:+$GG_UNION|}($P)"; done
GG_UNION="(${A}${GIT}(${GG_UNION}))"
for P in "${GG_RULES[@]}"; do GG_UNION="$GG_UNION|($P)"; done

# One grep for every check below, before ~15 one at a time: each pattern above,
# with -i for the one check that folds case, over every line a check reads. SCAN
# (below) only hides a template from the sensitive-file check, so CMD stands in
# for it. sed adds each line without " ' and \ where it holds push (push --delete
# reads that), and without " and ' where it holds add (sensitive files). The
# other texts feed checks that need a backtick or .git/hooks, so they join only
# holding one. Only a clean no-match ends the call: a here-string bash could not
# write (lib/command.sh, herestr) is a sed that never ran, status 1.
GG_TEXT=$CMD
[[ "$MSG_FREE" == *'`'* ]] && GG_TEXT=$GG_TEXT$'\n'$MSG_FREE
[[ "$HOOKS_TEXT" == *.git/hooks* ]] && GG_TEXT=$GG_TEXT$'\n'$HOOKS_TEXT
[[ "$INLINE_TEXT" == *.git/hooks* ]] && GG_TEXT=$GG_TEXT$'\n'$INLINE_TEXT
sed -nE "p; h; s/[\"'\\\\]//g; /push/p; g; s/[\"']//g; /add/p" <<< "$GG_TEXT" 2>/dev/null | grep -qiE "$GG_UNION"; [[ "${PIPESTATUS[*]}" != "0 1" ]] || exit 0

# Committed template files (.env.example / .sample / .template / .dist / .tpl)
# are safe to stage; neutralize them so `git add .env.example` isn't blocked.
SCAN=$(printf '%s' "$CMD" | sed -E 's/\.env\.(example|sample|template|dist|tpl)/.envTEMPLATE/g')

# --- A subcommand this cannot read --------------------------------------
# Every check below names its subcommand, so `X=push; git $X --force origin
# main` and `g() { git "$@"; }; g push --force` passed all of them while the
# typed form was denied. A backtick is read in the command as typed: the
# normalized one spaces backticks out, so a Markdown code span naming git in a
# heredoc read as git running one. Most git commands hold neither character,
# and the globs skip both greps for them.
if { [[ "$CMD" == *'$'* ]] && herestr "$CMD" grep -qE "$RE_SUB_VAR"; } \
   || { [[ "$MSG_FREE" == *'`'* ]] && herestr "$MSG_FREE" grep -qE "$RE_SUB_TICK"; }; then
  emit_ask "git's subcommand here comes from a variable or a function's arguments, so this guard cannot tell which git command runs. Confirm what it expands to."
  exit 0
fi

# Each check below contains one of these, so one grep stands in for all of them
# when none is present: git status, log, diff, show and commit skip the rest.
herestr "$CMD"$'\n'"$SCAN" grep -qiE "core\.hookspath|\.git/hooks|${GIT}(push|reset|clean|branch|checkout|restore|stash|worktree|add|config|remote|filter-branch|filter-repo|update-ref|reflog)" \
  || herestr "$HOOKS_TEXT"$'\n'"$INLINE_TEXT" grep -qE '\.git/hooks' || exit 0

# --- core.hooksPath via -c on ANY subcommand ----------------------------
# `git -c core.hooksPath=/tmp/evil <anything>` points hooks at an attacker
# dir for that invocation, running arbitrary code on the next hook trigger.
# Config keys are case-insensitive, so match case-insensitively.
if herestr "$CMD" grep -qiE "$RE_HOOKSPATH_OPT"; then
  emit_deny "Blocked: -c core.hooksPath redirects git hooks to an arbitrary directory (code-execution vector). Not permitted."
  exit 0
fi

# --- Force-push guard ---------------------------------------------------
# The short flag must be a whole option (hyphen, then letters, then a
# boundary) so a branch name ending in "-f" (e.g. `git push origin wip-f`)
# doesn't trip it. Short options bundle, so the f can sit anywhere in the
# cluster: `-fu` and `-qf` force-push exactly as `-f` does and matched nothing
# while the bare form was denied. A separator, the ) closing a $( ) or the quote
# closing a shell's -c string bounds it too: `git push origin main -f; ls`,
# "$(git push origin main -f)" and `bash -c "git push origin main -f"` ran.
if herestr "$CMD" grep -qE "$RE_FORCE_PUSH"; then
  emit_deny "Blocked: force-push is not allowed. Use regular git push, or ask the user to run this manually."
  exit 0
fi

# A leading + on a refspec IS the force flag — `git push origin +main` rewrites
# the remote branch with no --force anywhere in the command. --mirror is worse:
# it force-updates every ref and deletes the remote refs that are missing
# locally. Neither spelling appears in permissions.deny, so both were a full
# allow. Quoted forms count; a branch name containing + (feature-c++) does not,
# because the + has to open the token.
# git takes any prefix of --mirror down to --m.
if herestr "$CMD" grep -qE "$RE_FORCE_REF"; then
  emit_deny "Blocked: this push rewrites remote history without saying --force. A + on a refspec forces that ref, and --mirror force-updates every ref and deletes the ones missing locally. Push the refs you mean by name, or ask the user to run this manually."
  exit 0
fi

# --- Destructive worktree operations -----------------------------------
# These are already named in permissions.deny, but a deny RULE is prefix-shaped
# and never saw `git -C <path> reset --hard`: -C is not one of the wrappers
# Claude Code strips, so the rule text `git reset --hard` does not match. GOPT
# above DOES see it, which makes this hook the layer that closes the gap.
# Kept deliberately in lockstep with permissions.deny — relaxing one without
# the other leaves a rule that reads as protection but is not.
if herestr "$CMD" grep -qE "$RE_RESET_HARD"; then
  emit_deny "Blocked: git reset --hard discards committed and uncommitted work with no recovery path. Use git checkout <file> or git revert, or ask the user to run this manually."
  exit 0
fi
# -[a-zA-Z]*f catches -f, -fd, -df, -xdf and --force; --dry-run has no f after
# a hyphen and so does not trip it.
if herestr "$CMD" grep -qE "$RE_CLEAN_F"; then
  emit_deny "Blocked: git clean -f permanently deletes untracked files. Remove the files you mean by name instead."
  exit 0
fi

# The gates read the normalized line, where `/usr/bin/git`, `"git"`, `GIT`, `\git`
# and a function's "$@" all become git; the parsers read the command as typed. A
# segment only the gate saw went unchecked while the one beside it passed the
# call. Prints how many segments of subcommand $1 match $2 in the gate's view.
# Each proof parses PROOF_TEXT, one reading of the command, and leaves in
# PROOF_N how many segments it proved. It runs on the command as typed, as it
# always has, then on the command with quoted separators hidden (lib.sh), which
# must prove every segment it shows too: `git branch "a;b" -D x; echo y\;git
# branch -D z` shows one delete in each reading, a different one in each.
gate_segments() {
  normalize_command "$PROOF_TEXT" | tr -d '"'\''\\' | grep -oE "${A}${GIT}$1\s+[^|;&]*" | grep -cE "$2"
}
PROOF_TEXT=""; PROOF_N=0
proved_in_each_reading() {   # FN
  local c q
  jq_set c .tool_input.command; c=$(strip_messages "$c")
  PROOF_TEXT=$c; "$1" && [[ $PROOF_N -gt 0 ]] || return 1
  [[ "$c" == *[\"\'\\]* && "$c" == *[\;\&\|]* ]] || return 0
  q=$(neutralize_quoted_separators "$c")
  [[ "$q" == "$c" ]] && return 0
  PROOF_TEXT=$q; "$1"
}

# --- Branch deletion ----------------------------------------------------
# A local branch delete runs: its ask was approved every time in 30 days (#237).
# BRANCH_DEL stays for push --delete, which still asks when the same call
# deletes a local branch too.
BRANCH_DEL='(-[A-Za-z]*[dD][A-Za-z]*|--de(l|le|let|lete)?)\b'   # -qD bundles; git takes --del

# Discarding the whole working tree is reset --hard for uncommitted work, and
# `Bash(git checkout:*)` is on the allow list, so nothing else stops it.
# `git restore --staged .` only unstages and stays allowed; `git checkout -`
# (switch back) is not a pathspec. The command as typed is read as it always
# was, on main's terms (A0, GIT0). Each segment of every reading is also read
# on its own, on the wider terms: a --staged in another segment lifts nothing
# there (`git restore . && git restore "x;y" --staged f`), and one in the same
# segment does (`git restore "a;b" --staged .`, `git -C "a b" restore --staged
# .`). A quote may close round the pathspec there (`bash -c "git checkout ."`).
tree_segment() {
  local t
  t=$(printf '%s\n' "$CMD" | grep -oE "$RE_TREE_SEG" | grep -E "$TREEQ")
  [[ -n "$t" ]] || return 1
  herestr "$t" grep -vqE "restore\s[^|;&]*(--staged|-S)\b" || herestr "$t" grep -qE "restore\s[^|;&]*(--worktree|-W)\b"
}
if { herestr "$TYPED" grep -qE "$RE_TREE_TYPED" \
     && ! { herestr "$TYPED" grep -qE "${A0}${GIT0}restore\s[^|;&]*(--staged|-S)\b" \
            && ! herestr "$TYPED" grep -qE "${A0}${GIT0}restore\s[^|;&]*(--worktree|-W)\b"; }; } \
   || tree_segment; then
  emit_deny "Blocked: this discards every uncommitted change in the tree with no recovery path. Restore the files you mean by name, or ask the user to run this manually."
  exit 0
fi
if herestr "$CMD" grep -qE "$RE_STASH_DROP"; then
  emit_ask "This deletes a stash with its uncommitted changes. Confirm nothing in it is needed."
  exit 0
fi
# worktree remove --force runs: its ask was approved every time in 30 days (#237).

# CD_DIR: where the checked segments ($3) run, for a call that opens `cd PATH &&`.
# No bare name (CDPATH) or .. (logical cd vs git -C's physical), and only && up to
# the last segment: past ; || & or |, it runs in .cwd when the cd fails.
cd_dir() {   # RAW CWD SEGS: RAW as separate_groups then normalize_wrappers read it
  local raw=$1 w rest last pre
  CD_DIR=$2
  herestr "$raw" grep -qE "${A}(cd|pushd|popd|chdir)\b" || return 0
  [[ "$raw" != *$'\n'* ]] || return 1
  [[ "$raw" =~ ^[[:space:]]*cd[[:space:]]+([^[:space:]]+)[[:space:]]*'&&'(.*)$ ]] || return 1
  w=${BASH_REMATCH[1]} rest=${BASH_REMATCH[2]}
  herestr "$rest" grep -qE "${A}(cd|pushd|popd|chdir)\b" && return 1
  [[ "$w" =~ ^[A-Za-z0-9._/~+@%:=,-]+$ && "/$w/" != */../* ]] || return 1
  # shellcheck disable=SC2088  # '~/' is the tilde as typed; it is expanded here
  case "$w" in
    '~') w=$HOME ;;
    '~/'*) w="$HOME/${w#\~/}" ;;
    /*) ;;
    .|./*) [[ -n "$2" ]] || return 1; w="$2/$w" ;;
    *) return 1 ;;
  esac
  [[ -n "$w" && "$w" == /* ]] || return 1
  last=${3##*$'\n'}
  [[ -n "$last" && "$rest" == *"$last"* ]] || return 1
  pre=${rest%"$last"*}; pre=${pre//&&/}
  [[ "$pre" != *[\;\|\&]* ]] || return 1
  CD_DIR=$w
}

# --- Remote branch deletion (push --delete, -d, <remote> :branch) -------
# Runs when a ref this push leaves in place holds the tip the remote reports.
# ls-remote, not the tracking ref: that is stale once someone else pushes.
remote_tips_held() {   # $1 repo  $2 remote  $3 refs to leave out, one per line  $4.. names
  local repo="$1" remote="$2" out def sha held b x
  local -a pats=() skip=()
  while IFS= read -r x; do skip+=(-e "$x"); done <<<"$3"
  shift 3
  for b in "$@"; do pats+=("refs/heads/$b"); done
  # Capped: past Claude Code's hook timeout, onFailure: block would deny.
  out=$(run_bounded 10 env GIT_TERMINAL_PROMPT=0 git -C "$repo" ls-remote --symref "$remote" HEAD "${pats[@]}" 2>/dev/null </dev/null) || return 1
  def=$(printf '%s\n' "$out" | awk '$1=="ref:" && $3=="HEAD" {print $2}')
  [[ -n "$def" ]] || return 1
  for b in "$@"; do
    [[ "refs/heads/$b" != "$def" ]] || return 1
    sha=$(printf '%s\n' "$out" | awk -v r="refs/heads/$b" '$1!="ref:" && $2==r {print $1}')
    [[ "$sha" =~ ^[0-9a-f]{40,64}$ ]] || return 1
    held=$(git -C "$repo" for-each-ref --contains "$sha" --format='%(refname)' refs/heads refs/tags refs/remotes 2>/dev/null) || return 1
    herestr "$held" grep -vxF "${skip[@]}" 2>/dev/null | grep -q . || return 1
  done
}
push_delete_safe() {
  local raw segs seg t i k r repo cwd n=0 del b fu pu gone=""
  local -a refs names s_repo=() s_remote=() s_names=()
  jq_set cwd .cwd
  raw=$(separate_groups "$PROOF_TEXT")
  herestr "$raw" grep -qiE '(^|[^A-Za-z0-9_])xargs([^A-Za-z0-9_]|$)' && return 1
  raw=$(normalize_wrappers "$raw")
  # A local delete in the same call: each check would count the ref the other removes.
  [[ $(gate_segments branch "\s${BRANCH_DEL}") -eq 0 ]] || return 1
  segs=$(printf '%s\n' "$raw" | grep -oE "${A}${GIT}push\s+[^|;&]*" | sed -E 's/^[|&;`$( ]*//')
  cd_dir "$raw" "$cwd" "$segs" || return 1
  cwd=$CD_DIR
  while IFS= read -r seg; do
    herestr "$seg" grep -qE "\s${PUSH_DEL}" || continue
    read -ra t <<<"$seg"
    [[ "${t[0]}" == git ]] || return 1
    repo="$cwd"; i=1
    while [[ "${t[i]:-}" != push ]]; do
      case "${t[i]:-}" in
        -C) repo="${t[i+1]:-}"; i=$((i + 2)) ;;
        -C?*) repo="${t[i]#-C}"; i=$((i + 1)) ;;
        --no-pager) i=$((i + 1)) ;;
        *) return 1 ;;
      esac
    done
    # shellcheck disable=SC2088  # '~/' is the tilde as typed; it is expanded here
    case "$repo" in
      ''|*'$'*|*'`'*) return 1 ;;
      '~/'*) repo="$HOME/${repo#\~/}" ;;
      /*) ;;
      *) [[ -n "$cwd" ]] || return 1; repo="$cwd/$repo" ;;
    esac
    del=0; refs=()
    for ((i = i + 1; i < ${#t[@]}; i++)); do
      case "${t[i]}" in
        [0-9]\>*|\>*|[0-9]\<*|\<*) break ;;
        -d|--delete) del=1 ;;
        -q|--quiet|-v|--verbose|-n|--dry-run|--no-verify|--porcelain) ;;
        -*) return 1 ;;
        *) refs+=("${t[i]}") ;;
      esac
    done
    r="${refs[0]:-}"
    [[ "$r" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    # The delete goes to the push URL; ls-remote reads the fetch URL.
    fu=$(git -C "$repo" remote get-url --all "$r" 2>/dev/null) || return 1
    pu=$(git -C "$repo" remote get-url --push --all "$r" 2>/dev/null) || return 1
    [[ -n "$fu" && "$fu" == "$pu" && "$fu" != *$'\n'* ]] || return 1
    names=()
    for b in "${refs[@]:1}"; do
      if [[ $del -eq 0 ]]; then [[ "$b" == :?* ]] || continue; b="${b#:}"; fi
      b="${b#refs/heads/}"
      [[ "$b" =~ ^[A-Za-z0-9._/@+-]+$ && "$b" != -* && "$b" != refs/* ]] || return 1
      names+=("$b"); gone+="refs/remotes/$r/$b"$'\n'
    done
    [[ ${#names[@]} -gt 0 ]] || return 1
    gone+="refs/remotes/$r/HEAD"$'\n'
    s_repo+=("$repo"); s_remote+=("$r"); s_names+=("${names[*]}")
    n=$((n + 1))
  done <<<"$segs"
  PROOF_N=$n
  [[ $n -eq $(gate_segments push "\s${PUSH_DEL}") ]] || return 1
  # Every name in the call is left out of every check, or two branches at one
  # commit would each count the other's tracking ref.
  for ((k = 0; k < n; k++)); do
    read -ra names <<<"${s_names[k]}"
    remote_tips_held "${s_repo[k]}" "${s_remote[k]}" "${gone%$'\n'}" "${names[@]}" || return 1
  done
}
if { herestr "$CMD" tr -d '"'\''\\' 2>/dev/null | grep -qE "$RE_PUSH_DELETE" \
     || herestr "$CMD" grep -qE "$RE_PUSH_DELETE"; } && ! proved_in_each_reading push_delete_safe; then
  emit_ask "This deletes a remote branch whose tip no other ref holds (a local branch, a tag, or another remote-tracking ref), or one this guard could not check. Confirm the work is merged or no longer needed."
  exit 0
fi

# --- Indiscriminate staging --------------------------------------------
# Catches: git add . | ./ | :/ | -A | --all | -- . (and with -C/-c prefixes).
# The broad token no longer has to sit immediately after `add`: any flag in
# front of it (`git add -v .`, `git add -n -A`) hid it completely. `:/` is
# pathspec magic for the repository root and stages the whole tree like `.`.
# The trailing boundary still keeps a named path out of it, so `git add
# ./src/index.ts` and `git add -v src/main.py` stay silent.
# Quoting does not narrow a pathspec, and `..` or `$(pwd)` name a tree at least
# as wide as `.`; each of those was a silent allow. normalize_wrappers pads
# `$(` to ` $( `, hence the spaces inside the $(pwd) form.
# What a broad add would stage, git status lists (porcelain paths are always
# repo-relative, so a subdirectory's `.` is covered by a superset). Deny only
# when one of those paths is a credential file; a clean broad add runs. -f adds
# ignored files status does not list, and a cd cd_dir cannot follow, xargs, or a
# path in a variable hides the repo: each keeps the deny. Named paths are not
# checked here. Plain pathspecs narrow the status, read without case, which
# lists all that any pathspec mode could stage from them.
SENSITIVE_PATH="$(IFS='|'; printf '%s' "${CREDENTIAL_FILES[*]}")|\.env[.-]|id_rsa|id_ed25519|\.aws/credentials"
FOUND=""
broad_add_safe() {
  local raw segs seg t i j a spec plain repo cwd n=0 p out
  jq_set cwd .cwd
  raw=$(separate_groups "$PROOF_TEXT")
  # xargs appends stdin, which can hold -f; normalize_wrappers would hide it.
  herestr "$raw" grep -qiE '(^|[^A-Za-z0-9_])xargs([^A-Za-z0-9_]|$)' && return 1
  raw=$(normalize_wrappers "$raw")
  segs=$(printf '%s\n' "$raw" | grep -oE "${A}${GIT}add\s+[^|;&]*" | sed -E 's/^[|&;`$( ]*//')
  cd_dir "$raw" "$cwd" "$segs" || return 1
  cwd=$CD_DIR
  while IFS= read -r seg; do
    herestr "$seg" grep -qE "\s(--\s+)?${BROAD}([[:space:]]|$)" || continue
    read -ra t <<<"$seg"
    [[ "${t[0]}" == git ]] || return 1
    repo="$cwd"; i=1
    while [[ "${t[i]:-}" != add ]]; do
      case "${t[i]:-}" in
        -C) repo="${t[i+1]:-}"; i=$((i + 2)) ;;
        -C?*) repo="${t[i]#-C}"; i=$((i + 1)) ;;
        --no-pager) i=$((i + 1)) ;;
        *) return 1 ;;
      esac
    done
    # shellcheck disable=SC2088  # '~/' is the tilde as typed; it is expanded here
    case "$repo" in
      ''|*'$'*|*'`'*) return 1 ;;
      '~/'*) repo="$HOME/${repo#\~/}" ;;
      /*) ;;
      *) [[ -n "$cwd" ]] || return 1; repo="$cwd/$repo" ;;
    esac
    a=$i spec=() plain=1
    for ((i = i + 1; i < ${#t[@]}; i++)); do
      case "${t[i]}" in
        # -f, -fA, -vf and --f through --force, all of which git takes as force.
        --f|--fo|--for|--forc|--force) return 1 ;;
        --*) ;;
        -*f*) return 1 ;;
        [0-9]\>*|\>*|\<*) break ;;
      esac
    done
    # Status reads only this add's pathspecs when each is a plain path no shell or
    # git rewrites, no other option is given, and the call names no GIT_ variable
    # (GIT_ICASE_PATHSPECS widens what the add takes); else the whole repo.
    [[ "$PROOF_TEXT" == *GIT_* ]] && plain=0
    for ((j = a + 1; j < i; j++)); do
      case "${t[j]}" in
        -A|--all|--) ;;
        -*) plain=0 ;;
        *) [[ "${t[j]}" =~ ^[A-Za-z0-9._/@%+,=][A-Za-z0-9._/@%+,=-]*$ ]] && spec+=(":(icase)${t[j]}") || plain=0 ;;
      esac
    done
    (( plain )) || spec=()
    out=$(unset GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS
      git -C "$repo" status --porcelain --untracked-files=all ${spec[@]+-- "${spec[@]}"} 2>/dev/null) || return 1
    while IFS= read -r p; do
      [[ -n "$p" ]] || continue
      p=${p:3}; p=${p#* -> }; p=${p%\"}; p=${p#\"}
      if herestr "$p" grep -qiE "$SENSITIVE_PATH" && ! herestr "$p" grep -qE '\.(example|sample|template|dist|tpl)$'; then
        FOUND=$p; return 1
      fi
    done <<<"$out"
    n=$((n + 1))
  done <<<"$segs"
  PROOF_N=$n
  [[ $n -eq $(gate_segments add "\s(--\s+)?${BROAD}([[:space:]]|$)") ]]
}
if herestr "$CMD" grep -qE "$RE_BROAD_ADD" && ! proved_in_each_reading broad_add_safe; then
  if [[ -n "$FOUND" ]]; then
    emit_deny "Blocked: this broad git add would stage $FOUND, a credential file. Stage files by name instead."
  else
    emit_deny "Blocked: broad git add (., ./, -A, --all) may stage sensitive files, and this guard could not list what it would stage (a cd it cannot follow, -f, or a repo it cannot find). Stage files by name, or name the repo: \`git -C <path> add ...\`. For a repo this call creates, run git init on its own first, then that \`git -C\` in a second call. If this is text in a file the call writes, write the file with the Write tool."
  fi
  exit 0
fi

# --- Glob staging ('*', '*.env', etc.) ---------------------------------
if herestr "$CMD" grep -qE "$RE_GLOB_ADD"; then
  emit_ask "git add uses a glob pattern. This may unintentionally stage secrets — confirm the expanded file list first."
  exit 0
fi

# --- Sensitive file staging --------------------------------------------
# SENSITIVE_RE, above, with its quotes taken out too: `git add "<name>"` and a shell's -c string ended the
# name at a quote, where each pattern wants a blank or the line's end.
if herestr "$SCAN"$'\n'"$(herestr "$SCAN" tr -d '"'\')" grep -qE "$RE_SENSITIVE_ADD"; then
  emit_deny "Blocked: git add targets a sensitive file. Do not stage credentials or secret files."
  exit 0
fi

# --- Git config tampering ----------------------------------------------
# core.hooksPath redirection and ! aliases.
if herestr "$CMD" grep -qE "$RE_CONFIG_HOOKSPATH"; then
  emit_deny "Blocked: changing core.hooksPath disables or redirects git hooks. Not permitted."
  exit 0
fi
# Malicious alias: a `!`-prefixed alias value is arbitrary shell run on the
# next `git <alias>` — a persistence/exec vector as dangerous as .git/hooks.
if herestr "$CMD" grep -qE "$RE_ALIAS_BANG"; then
  emit_deny "Blocked: git alias defined with a shell-command (!) body executes arbitrary code on the next git invocation. Not permitted."
  exit 0
fi
if herestr "$CMD" grep -qE "$RE_ALIAS"; then
  emit_ask "git config is defining an alias. Confirm the alias body is safe (a leading '!' would run a shell command)."
  exit 0
fi
# Identity and signing config runs: its ask was approved every time in 30 days (#237).

# --- Writes into .git/hooks/* ------------------------------------------
# The directory counts, not just a path through it: `cd .git/hooks && cat >
# pre-commit` installs the same payload and carries no trailing slash, so the
# old pattern never saw it. This check is deliberately unanchored (it fires
# wherever the path appears, a commit message included) — dropping the
# required slash widens that, it does not change its shape.
if herestr "$CMD"$'\n'"$HOOKS_TEXT"$'\n'"$INLINE_TEXT" grep -qE "$RE_HOOKS_DIR"; then
  emit_deny "Blocked: writing into .git/hooks can install a persistent payload. Not permitted."
  exit 0
fi

# --- Remote redirection ------------------------------------------------
if herestr "$CMD" grep -qE "$RE_REMOTE_SET"; then
  emit_ask "git remote is being set or added. Confirm the URL points where you expect — redirecting origin is a common exfiltration vector."
  exit 0
fi

# --- History rewrites --------------------------------------------------
if herestr "$CMD" grep -qE "$RE_HISTORY"; then
  emit_deny "Blocked: history-rewriting or ref-deleting commands. Run manually if truly needed."
  exit 0
fi

exit 0
