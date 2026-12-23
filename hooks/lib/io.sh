#!/usr/bin/env bash
# hooks/lib.sh sources this: reading the hook payload, decisions, the audit log, redaction.

# Read full stdin once into $INPUT. Safe to call with no stdin. $(</dev/stdin)
# is bash reading the file itself: the same text as $(cat), trailing newlines
# and NULs dropped alike, and one program fewer started on every hook run. Not
# `read -d ''`, which reads a pipe a byte at a time. bash opens /dev/stdin by
# its path, and Linux cannot open a socket that way (ENXIO): a spawner that
# hands the hook one end of a socketpair got an empty INPUT, which every guard
# reads as no call at all, and allows. So when that open fails having read
# nothing, cat reads it, as before.
read_input() {
  [[ -n "${HARNESS_PRESET:-}" ]] && return 0
  if [[ -t 0 ]]; then
    INPUT=""
  else
    { INPUT=$(</dev/stdin); } 2>/dev/null || [[ -n "$INPUT" ]] || INPUT=$(cat)
  fi
  export -n INPUT   # for a hook that does not call own_names
}

# The programs a guard starts get these names from its environment. Any other name
# is the guard's own variable, whatever the user's shell exports. 2 ms, no fork.
own_names() {
  local IFS=$' \t\n' _own
  for _own in ${!A@} ${!B@} ${!C@} ${!D@} ${!E@} ${!F@} ${!G@} ${!H@} ${!I@} ${!J@} ${!K@} ${!L@} ${!M@} \
    ${!N@} ${!O@} ${!P@} ${!Q@} ${!R@} ${!S@} ${!T@} ${!U@} ${!V@} ${!W@} ${!X@} ${!Y@} ${!Z@} \
    ${!a@} ${!b@} ${!c@} ${!d@} ${!e@} ${!f@} ${!g@} ${!h@} ${!i@} ${!j@} ${!k@} ${!l@} ${!m@} \
    ${!n@} ${!o@} ${!p@} ${!q@} ${!r@} ${!s@} ${!t@} ${!u@} ${!v@} ${!w@} ${!x@} ${!y@} ${!z@} \
    ${!_@}; do
    case "$_own" in
      HOME|PATH|PWD|USER|LOGNAME|SHELL|TMPDIR|TERM|LANG|LC_*|TZ|KUBECONFIG|DEVELOPER_DIR|*_PROXY|*_proxy|_) ;;
      CLAUDE*|CCH_*|HARNESS_*|ANTHROPIC_*|GIT_*|XDG_*|NODE_*|PYTHON*|LD_*|DYLD_*|SSL_*|NIX_*|SSH_*|GH_*|GITHUB_*|AWS_*) ;;
      DBUS_*|GNUPGHOME|PASSWORD_STORE_*|VAULT_*|ASDF_*|MISE_*|DISABLE_*) ;;
      *) export -n "${_own?}" ;;
    esac
  done
}

# Fail closed for PreToolUse guards: without jq we cannot reliably parse the
# tool input to make a security decision, so deny rather than silently allow.
# Call this immediately after read_input in every deny-capable Bash/file guard.
# Only denies when there is actually input to evaluate (a real tool call).
require_jq_or_deny() {
  [[ -n "${HARNESS_PRESET:-}" ]] || own_names
  command -v jq &>/dev/null && return 0
  [[ -z "$INPUT" ]] && return 0
  emit_deny "Blocked: the security harness cannot parse this tool call because jq is not installed, and it will not allow commands it cannot inspect. Install jq (brew install jq) and retry."
  exit 0
}

# Fail closed when the payload will not parse. require_jq_or_deny covers jq
# being absent; this covers jq being present and failing on the input. jq_get
# sends that failure to /dev/null and returns "", which every guard reads as
# "no command in this payload" and exits 0 on — so a truncated or corrupted
# payload was a full allow, not a smaller block, and the call went on to the
# permissions list or the auto-mode classifier with no guard opinion at all.
# Call immediately after require_jq_or_deny in every deny-capable guard.
#
# An absent or empty FIELD on parseable input is a different thing and stays
# legitimate: every guard is registered on tools it does not inspect. So this
# tests the document, not the field. No stdin is not a tool call either (hooks
# get run by hand and by the tests), so it is left alone.
require_parsable_or_deny() {
  [[ -z "$INPUT" ]] && return 0
  command -v jq &>/dev/null || return 0
  if [[ -n "${HARNESS_PRESET:-}" ]]; then [[ "${PRESET_OK:-}" == ok ]] && return 0
  else printf '%s' "$INPUT" | jq empty 2>/dev/null && return 0; fi
  emit_deny "Blocked: the security harness could not parse this tool call as JSON, and it will not allow a command it cannot inspect. Retry the call; if it repeats, the hook input is malformed."
  exit 0
}

# Under the dispatcher the fields every Bash guard reads come from its one jq:
# PRESET_VALUE is set to the field, or this returns 1 for one it did not read.
preset_field() {   # EXPR
  [[ -n "${HARNESS_PRESET:-}" ]] || return 1
  case "$1" in
    .tool_input.command) PRESET_VALUE=$PRESET_CMD ;;
    .tool_name) PRESET_VALUE=$PRESET_TOOL ;;
    .cwd) PRESET_VALUE=$PRESET_CWD ;;
    .session_id) PRESET_VALUE=$PRESET_SID ;;
    .tool_input.url) PRESET_VALUE=$PRESET_URL ;;
    .tool_input.ws.url) PRESET_VALUE=$PRESET_WS ;;
    .tool_use_id) PRESET_VALUE=$PRESET_ID ;;
    .permission_mode) PRESET_VALUE=$PRESET_MODE ;;
    *) return 1 ;;
  esac
}

# NAME=$(jq_get EXPR), and under the dispatcher with no fork.
jq_set() {   # NAME EXPR
  local _jv _nl=$'\n'
  if preset_field "$2"; then _jv=$PRESET_VALUE; else _jv=$(jq_get "$2"); fi
  printf -v "$1" '%s' "${_jv%"${_jv##*[!$_nl]}"}"
}

# Extract a field from $INPUT using jq. Empty if jq is missing or field absent.
jq_get() {
  local expr="$1"
  preset_field "$expr" && { printf '%s\n' "$PRESET_VALUE"; return 0; }
  if command -v jq &>/dev/null; then
    printf '%s\n' "$INPUT" | jq -r "$expr // \"\"" 2>/dev/null
  fi
}

# Several fields from one jq, for the hooks the dispatcher does not run. Each NAME is set
# to its EXPR as $(jq_get EXPR) would give it: NULs and trailing newlines dropped, "" when
# absent. Returns 1, with every NAME empty, when jq is missing, $INPUT is not one JSON
# document, an EXPR errors, or a field but the last holds the \001 that separates them.
# So file content goes last. No eval: bash 3.2 took 15 s to read 600 KB of quotes back.
# Past 5,000 characters a field but the last keeps its trailing newlines, for the regex.
jq_fields() {   # NAME EXPR [NAME EXPR]...
  local LC_ALL=C prog="" out f i sep=$'\001'
  local -a names=()
  while (( $# > 1 )); do
    printf -v "$1" '%s' ""
    names+=("$1"); prog="${prog:+$prog, }((($2) // \"\") | field)"
    shift 2
  done
  out=$(printf '%s\n' "$INPUT" | jq -nj '
    def field: tostring | split("\u0000") | join("");
    [inputs] | if length == 1 then .[0] else error("not one document") end
    | ['"$prog"']
    | (.[:-1][] | (if length < 5000 then sub("\n+\\z"; "") else . end)
        | if index("\u0001") then error("separator") else . + "\u0001" end), .[-1]' 2>/dev/null) || return 1
  for (( i = 0; i < ${#names[@]} - 1; i++ )); do
    f=${out%%"$sep"*}
    printf -v "${names[i]}" '%s' "$f"
    out=${out:$(( ${#f} + 1 ))}
  done
  printf -v "${names[i]}" '%s' "$out"
}

# jq_fields for a guard: no payload at all is no tool call, and passes as before;
# one whose fields cannot be read is denied, not taken for a call with none.
jq_fields_or_deny() {   # NAME EXPR [NAME EXPR]...
  jq_fields "$@" && return 0
  require_parsable_or_deny
  [[ -z "$INPUT" ]] && return 0
  emit_deny "Blocked: the security harness could not read this tool call's fields, and it will not allow a call it cannot inspect. Retry the call."
  exit 0
}

# Each Bash guard first asks whether the command names any of its words once " '
# and \ are out, and most commands name none. cmd_bare sets BARE to that text and
# word_filter matches ERE against it, case-folded. Under the dispatcher the text
# came from its one jq (PRESET_BARE) and the match is a builtin, so a guard done
# here has started no process; on the joined lines (joined_pass) the text is its
# PRESET_JBARE. Run alone, or on any text but the payload's command, it is tr and
# grep as before. One ERE
# feeds both, so the two cannot drift, and tests/bash-guards.test.sh holds them
# to the same answer. Not ${1//[\"\'\\]/}: bash 3.2 took 25 s on 8,000 bytes.
cmd_bare() {   # TEXT; returns 1 where BARE is not the dispatcher's
  BARE=""
  if [[ -n "${HARNESS_PRESET:-}" && -z "${JOINED_PASS:-}" && -n "${PRESET_BARE+x}" ]]; then
    # jq_get's $( ) dropped the newlines a command ends in.
    local nl=$'\n' c
    c=${PRESET_CMD%"${PRESET_CMD##*[!$nl]}"}
    [[ "$1" == "$c" || "$1" == "$PRESET_CMD" ]] && { BARE=$PRESET_BARE; return 0; }
  elif [[ -n "${HARNESS_PRESET:-}" && -n "${JOINED_PASS:-}" && -n "${PRESET_JBARE:-}" ]]; then
    local nl=$'\n' c
    c=${PRESET_JOINED%"${PRESET_JOINED##*[!$nl]}"}
    [[ "$1" == "$c" || "$1" == "$PRESET_JOINED" ]] && { BARE=$PRESET_JBARE; return 0; }
  fi
  return 1
}
word_filter() {   # ERE TEXT
  if cmd_bare "$2"; then
    local rc=1
    shopt -s nocasematch
    [[ "$BARE" =~ $1 ]] && rc=0
    shopt -u nocasematch
    return $rc
  fi
  herestr "$2" tr -d '"'\''\\' 2>/dev/null | grep -qiE "$1"
}

# First N bytes of stdin, minus a character the cut split. head -c and GNU
# cut -c both count bytes, so either can leave half a multibyte character and an
# audit line no UTF-8 reader accepts; iconv -c drops the partial one.
head_utf8() {
  head -c "$1" | if command -v iconv >/dev/null; then iconv -f UTF-8 -t UTF-8 -c 2>/dev/null; else cat; fi
}

# head_utf8 200 into NAME, a process only when VALUE is past 200 bytes.
cut_field() {   # NAME VALUE
  local LC_ALL=C
  if (( ${#2} <= 200 )); then printf -v "$1" '%s' "$2"; else printf -v "$1" '%s' "$(printf '%s' "$2" 2>/dev/null | head_utf8 200)"; fi
}

# One audit line per guard decision. The PostToolUse audit only sees calls that
# ran, so without this a deny left no record at all. The target is the command,
# path or URL, never file content: secret-scanner denies on content.
log_decision() {
  local target="" ts="" self=${0##*/}
  [[ -n "${JOINED_PASS:-}" ]] && return 0   # the run that reads the lines joined: the first run logs
  # The time and the target from one jq.
  command -v jq &>/dev/null && target=$(printf '%s' "$INPUT" 2>/dev/null \
    | jq -j '(now | strftime("%Y-%m-%dT%H:%M:%SZ ")), (.tool_input
        | .command // .file_path // .path // .notebook_path // .url // .ws.url // ""
        | if type == "string" then .[0:200] | gsub("[\n\t]"; " ") else tojson end)' 2>/dev/null)
  if [[ "$target" == 2*Z\ * ]]; then ts=${target%% *} target=${target#* }; else ts=$(date -u +%Y-%m-%dT%H:%M:%SZ) target=""; fi
  cut_field target "$target"
  # Under the dispatcher $0 is bash-guards.sh; GUARD_NAME names the guard.
  log_audit "$ts | GUARD | $1 | ${GUARD_NAME:-${self%.sh}} | ${target:-unknown} | $PWD"
}

# Emit a PreToolUse deny decision with a reason. Safe against quotes/backslashes.
emit_deny() {
  local reason="$1"
  HOOK_DECIDED=deny
  log_decision deny
  if command -v jq &>/dev/null; then
    jq -nc --arg r "$reason" \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}' \
      || { printf '%s\n' "$reason" >&2; exit 2; }   # jq failed
  else
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' \
      "$(printf '%s' "$reason" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  fi
}

# Emit a PreToolUse ask decision (prompt the user) with a reason.
emit_ask() {
  local reason="$1"
  HOOK_DECIDED=ask
  log_decision ask
  if command -v jq &>/dev/null; then
    jq -nc --arg r "$reason" \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:$r}}' \
      || { printf '%s\n' "$reason" >&2; exit 2; }   # jq failed
  else
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"%s"}}\n' \
      "$(printf '%s' "$reason" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  fi
}

# A command hd_scan cannot read: the guard goes on with its old reading, so a
# deny or ask stands, and an allow becomes an ask, since which ; & | run there
# is unknown. Each guard calls this in its own shell once the command concerns
# it; only text holding what can make it unreadable pays for the awk: a line
# ending in $\ is one, a $( once bash joins the next line on (hd_joins_sub).
unreadable_check() {  # guard text
  case "$2" in *'<<'*|*'${'*|*'(('*|*'$['*|*'`'*|*'$('*|*'$\'$'\n'*) ;; *) return 0 ;; esac
  printf '%s\n' "$2" | awk "$HEREDOC_AWK"'{ line[NR] = $0 } END { sh_classify(NR); exit SH_BAD ? 3 : 0 }' || unreadable_floor "$1"
}

unreadable_floor() { UNREADABLE_GUARD=$1; trap unreadable_exit EXIT; }

# Run a command under a wall-clock cap. perl's alarm is on every macOS and Linux
# this runs on (tests/guard-latency.test.sh relies on it); without perl the
# command runs uncapped and Claude Code's own hook timeout applies.
run_bounded() {
  local secs="$1"; shift
  if command -v perl >/dev/null 2>&1; then perl -e 'alarm shift; exec @ARGV or exit 127' "$secs" "$@"; else "$@"; fi
}

# ask_at_end REASON: an ask that stands unless the rest of the run denies, or asks for
# itself. The first one held is the one said. joined_pass holds one for the joined lines.
ask_at_end() { JOINED_ASK=${JOINED_ASK:-$1}; trap unreadable_exit EXIT; }

# Also says the ask ask_at_end holds.
unreadable_exit() {
  [[ $? -eq 0 && -z "${HOOK_DECIDED:-}" ]] || return 0
  if [[ -n "${JOINED_ASK:-}" ]]; then emit_ask "$JOINED_ASK"; return 0; fi
  [[ -n "${UNREADABLE_GUARD:-}" ]] || return 0
  local why="$UNREADABLE_GUARD: this command's quoting is more than the guard can read for certain (a \${ } holding quotes, a heredoc opener it cannot parse, or a quote inside backticks), so it cannot tell which ; & | separate commands. Check what it runs."
  auto_off unreadable || emit_ask "$why"
}

# bash joins a line ending in \ to the next, and a newline inside quotes is
# part of its word, but every guard reads line by line: `git push origin main \`
# then `--force` on the next line, or `git -c $'a` then `b' push origin main
# --force`, was allowed. When the command joins (join_continued_lines), the
# guard runs once more on it joined, and the stricter of the two decisions
# stands, so the first run, which reads the command as it always has, still
# counts. Call it as soon as the command is read. Under bash-guards.sh the
# joined command and its payload are made once, for all the guards.
joined_pass() {   # command
  [[ -z "${JOINED_PASS:-}" ]] || return 0
  local j in out st
  if [[ -n "${HARNESS_PRESET:-}" ]]; then
    j=${PRESET_JOINED:-}; in=${PRESET_JINPUT:-}
  else
    [[ "$1" == *$'\n'* && "$1" == *[\"\'\\]* ]] || return 0
    j=$(join_continued_lines "$1") || return 0
    in=$(printf '%s' "$INPUT" | jq -c --arg c "$j" '.tool_input.command = $c' 2>/dev/null) || return 0
  fi
  [[ -n "$j" && -n "$in" ]] || return 0
  # The guard again, in a subshell: JOINED_PASS holds this shell's $$, which
  # lib.sh keeps only there, and keeps that run from logging or recursing.
  # shellcheck disable=SC1090,SC2030  # the file is the guard; the values are the subshell's own
  out=$(JOINED_PASS=$$; INPUT=$in; PRESET_CMD=$j; . "${GUARD_SELF:-$0}" <<<"$in"); st=$?
  if [[ $st -ne 0 ]]; then printf '%s' "$out"; exit "$st"; fi
  case "$out" in
    *'"permissionDecision":"deny"'*)
      emit_deny "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason // empty' 2>/dev/null | tail -n 1)"
      exit 0 ;;
    *'"permissionDecision":"ask"'*)
      st=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason // empty' 2>/dev/null | tail -n 1)
      ask_at_end "${st:-This command reads differently once its lines are joined as bash joins them. Check what it runs.}" ;;
  esac
}

# Secret-shaped values out of an audit line: URL credentials, well-known token
# prefixes, an AWS secret key, a private key's body after its header (to the
# line's next ` | `, which base64 never holds), and the value after a key-like
# word. A quote may be escaped (JSON echoed from a command: \"key\":\"v\").
# The line keeps its shape and its other fields.
redact_secrets() {
  sed -E \
    -e "s#((aws_secret_access_key|AWS_SECRET_ACCESS_KEY|[Ss]ecretAccessKey)\\\\?[\"']?[[:space:]]*[:=][[:space:]]*\\\\?[\"']?)[A-Za-z0-9/+=]{40}#\1***#g" \
    -e 's/(-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----)([^|]*[^| ])?/\1***/g' \
    -e 's#(://[^/@[:space:]:]+):[^/@[:space:]]+@#\1:***@#g' \
    -e 's/((ghp|gho|ghu|ghs|ghr)_|github_pat_|glpat-|xox[abprs]-|xapp-|sk-(ant-|proj-)?|sk_(live|test)_|AKIA|AIza)[A-Za-z0-9_-]{8,}/\1***/g' \
    -e 's/npm_[A-Za-z0-9]{36}/npm_***/g; s/ASIA[0-9A-Z]{16}/ASIA***/g' \
    -e 's/eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/eyJ***/g' \
    -e 's#(hooks\.slack\.com/services/)[A-Za-z0-9/_+-]{20,}#\1***#g' \
    -e "s/([Aa]uthorization|[Bb]earer|[Tt]oken|TOKEN|[Ss]ecret|SECRET|[Pp]assword|PASSWORD|[Pp]asswd|[Aa]pi[_-]?[Kk]ey|API[_-]?KEY)(\\\\?[\"']?[=:[:space:]]+\\\\?[\"']?)([Bb]earer[[:space:]]+)?[^[:space:]\"'&]+/\1\2\3***/g"
}

# Append to the audit log. Creates parent dir, rotates at 10MB, keeps 5 backups,
# and creates it 0600. Never fails the hook on error.
log_audit() {
  local line="$1"
  local log
  log=${CLAUDE_AUDIT_LOG:-$HOME/.claude/logs/audit.log}; log=${log/#\~/$HOME}
  [[ "$log" == */* ]] || log=./$log
  [[ -d "${log%/*}/" ]] || mkdir -p "${log%/*}" 2>/dev/null || return 0

  # Rotate if >10MB
  if [[ -f "$log" ]]; then
    local size
    if [[ "${OSTYPE:-}" == darwin* ]]; then size=$(stat -f%z "$log" 2>/dev/null || stat -c%s "$log" 2>/dev/null || echo 0)
    else size=$(stat -c%s "$log" 2>/dev/null || stat -f%z "$log" 2>/dev/null || echo 0); fi
    if [[ "$size" -gt 10485760 ]]; then
      for i in 4 3 2 1; do
        [[ -f "${log}.${i}" ]] && mv -f "${log}.${i}" "${log}.$((i+1))" 2>/dev/null
      done
      mv -f "$log" "${log}.1" 2>/dev/null
    fi
  fi

  # Created 0600, by the umask of the pipeline's own subshell: no chmod, so none on a
  # device either (CLAUDE_AUDIT_LOG=/dev/null).
  printf '%s\n' "$line" | { umask 077; redact_secrets >> "$log"; } 2>/dev/null || return 0
}
