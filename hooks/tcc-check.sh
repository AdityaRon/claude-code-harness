#!/usr/bin/env bash
# Names the cause when a Bash call hits "Operation not permitted" under
# ~/Desktop, ~/Documents, ~/Downloads or iCloud Drive: macOS privacy control
# (TCC), usually a session host whose binary an upgrade deleted (lib.sh
# host_binary_check), never file modes or the harness sandbox. Advisory,
# synchronous: exit 2 with stderr is what reaches the model.
if [[ "$0" == */* ]]; then source "${0%/*}/lib.sh"; else source ./lib.sh; fi   # dirname "$0", with no process

# PostToolUse sees a call that exited 0 (a denial in a pipeline or before ||);
# PostToolUseFailure sees the rest. Claude Code puts the output, stderr merged
# in, in .tool_response.stdout or in .error after "Exit code N". Every Bash call
# passes through; the common path is one glob and two substring tests, no process.
read_input

# --- a SIGKILL, or the kernel's memory kill ------------------------------------
# Two triggers, never the output's text (got=137 printed by a test is text): this
# session's latch from bin/mem-monitor.py, and an .error starting "Exit code 137",
# which writes the latch too. Telling the main model arms it (`armed`), so
# latch-lift.sh lifts it at the next prompt; a subagent's call (agent_id) tells
# only the subagent, so it arms nothing. Past 6 h it is deleted here. Fails open.
KL_STATE=${CLAUDE_HARNESS_STATE:-$HOME/.claude/state}; KL_STATE=${KL_STATE/#\~/$HOME}
KL_ANY="" KL_137=""
for KL_F in "$KL_STATE"/kill-latch/*; do [[ -e "$KL_F" ]] && KL_ANY=1; break; done
case "$INPUT" in *'"error":"Exit code 137'*|*'"error": "Exit code 137'*) KL_137=1 ;; esac
if [[ -n "$KL_ANY$KL_137" ]] && command -v jq &>/dev/null; then
  KT="" KSID="" KX="" KCMD="" KAG=""
  eval "$(printf '%s\n' "$INPUT" | jq -r '@sh "KT=\(.tool_name // "" | strings) KSID=\(.session_id // "" | strings) KAG=\(.agent_id // "" | tostring) KX=\(.error // "" | strings | test("^Exit code 137($|\n)") | tostring) KCMD=\(.tool_input.command // "" | strings | gsub("[[:cntrl:]]+"; " ") | .[0:160])"' 2>/dev/null)" 2>/dev/null
  KL_LATCH="" KL_EXP="" KL_WHO="" KL_TEXT="" KL_ARMED="" KL_NOW=""
  if [[ "$KT" == Bash && "$KSID" =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$ ]] \
     && [[ "$KX" == true || -f "$KL_STATE/kill-latch/$KSID" ]]; then
    KL_LATCH="$KL_STATE/kill-latch/$KSID" KL_NOW=${EPOCHSECONDS:-}
    [[ "$KL_NOW" =~ ^[0-9]+$ ]] || KL_NOW=$(date +%s)
    if [[ -f "$KL_LATCH" ]]; then
      { IFS= read -r KL_EXP; IFS= read -r KL_WHO; IFS= read -r KL_TEXT
        while IFS= read -r KL_L; do [[ "$KL_L" == armed ]] && KL_ARMED=1; done; } 2>/dev/null < "$KL_LATCH"
      [[ "$KL_TEXT" == armed ]] && KL_ARMED=1 KL_TEXT=""
      if [[ "$KL_EXP" =~ ^[0-9]+$ && "$KL_NOW" =~ ^[0-9]+$ ]] && (( KL_EXP <= KL_NOW )); then
        rm -f -- "$KL_LATCH" 2>/dev/null   # expired: no jq on this session's next calls
      fi
      [[ "$KL_EXP" =~ ^[0-9]+$ && "$KL_NOW" =~ ^[0-9]+$ ]] && (( KL_EXP > KL_NOW )) || KL_EXP=""
    fi
    if [[ -n "$KL_EXP" || "$KX" == true ]]; then
      if [[ -z "$KL_EXP" && "$KL_NOW" =~ ^[0-9]+$ ]]; then
        KL_EXP=$((KL_NOW + 21600)) KL_WHO="tcc-check $(date -u +%Y-%m-%dT%H:%M:%SZ)" KL_ARMED=1
        KL_TEXT="Exit code 137 from: $KCMD"
        { mkdir -p "${KL_LATCH%/*}" && printf '%s\n%s\n%s\n' "$KL_EXP" "$KL_WHO" "$KL_TEXT" > "$KL_LATCH.$$" \
            && { [[ -n "$KAG" ]] || printf 'armed\n' >> "$KL_LATCH.$$"; } \
            && mv -f "$KL_LATCH.$$" "$KL_LATCH"; } 2>/dev/null || rm -f "$KL_LATCH.$$" 2>/dev/null
      fi
      [[ -n "$KL_ARMED$KAG" ]] || { printf 'armed\n' >> "$KL_LATCH"; } 2>/dev/null
      # The monitor's last alert to this session (newest first, three lines each), when the latch is not its own: at most an hour
      # old.
      KL_LAST="" KL_LAT="" KL_LSID=""
      if [[ "$KL_WHO" != mem-monitor* && -f "$KL_STATE/mem-monitor/last-alert" ]]; then
        while IFS= read -r KL_LAT && IFS= read -r KL_LSID && IFS= read -r KL_LAST; do
          [[ "$KL_LSID" == "$KSID" ]] && break
        done 2>/dev/null < "$KL_STATE/mem-monitor/last-alert"
        [[ "$KL_LSID" == "$KSID" && "$KL_LAT" =~ ^[0-9]+$ && "$KL_NOW" =~ ^[0-9]+$ ]] && (( KL_NOW - KL_LAT < 3600 )) || KL_LAST=""
      fi
      {
        if [[ "$KX" == true ]]; then
          echo "memory-stop: this command was ended by SIGKILL (Exit code 137), which is how macOS and Linux end a process when memory runs out."
        elif [[ "$KL_WHO" == mem-monitor* ]]; then
          echo "memory-stop: mem-monitor found a process in this session's work holding at least half of RAM, under memory pressure."
        else
          echo "memory-stop: an earlier command in this session was ended by SIGKILL ($KL_TEXT; $KL_WHO)."
        fi
        echo "Do not re-run the command, its tests or mutants, and do not commit, push or merge: git-guard denies git commit, git push and gh pr merge while $KL_LATCH exists. If a process was ended, its output is incomplete. Discard it. End the turn now and report to the user what was running and what was killed or paused."
        [[ "$KL_WHO" == mem-monitor* && -n "$KL_TEXT" ]] && echo "mem-monitor's alert: $KL_TEXT"
        [[ -n "$KL_LAST" ]] && echo "mem-monitor's last alert ($(( (KL_NOW - KL_LAT) / 60 )) min ago): $KL_LAST"
        echo "The latch lifts at the user's next prompt, or expires 6 h after it was written."
      } >&2
      exit 2
    fi
  fi
fi

case "$INPUT" in *[Oo]"peration not permitted"*) ;; *) exit 0 ;; esac
command -v jq &>/dev/null || exit 0
OUT=$(printf '%s\n' "$INPUT" | jq -r '((.tool_name, .cwd, .tool_input.command) | if type == "string" then gsub("\n"; " ") else "" end),
  (.error | strings), (.tool_response | if type == "object" then .stdout, .stderr else . end | strings)' 2>/dev/null)
{ IFS= read -r TOOL; IFS= read -r CWD; IFS= read -r CMDLINE; REST=$(cat); } <<< "$OUT"
[[ "$TOOL" == Bash ]] || exit 0

# Only a line shaped like the error, as each tool prints it: `x: Operation not
# permitted` (BSD tools, bash, git, Go lower-case, Rust's "(os error 1)"),
# zsh's `(eval):1: operation not permitted: x`, python's PermissionError, node's
# EPERM. A line quoting one (in backticks, in a PR body) is not one.
SHAPE='(: |\] )[Oo]peration not permitted( \(os error 1\))?[[:space:]]*$|^(\(eval\)|zsh)(:[A-Za-z_]+)?(:[0-9]+)?: operation not permitted: |^(PermissionError|OSError): \[Errno 1\] Operation not permitted|(^|Error: |\[Error: )EPERM: operation not permitted, '
LINES=$(printf '%s\n' "$REST" | grep -E -- "$SHAPE")
[[ -n "$LINES" ]] || exit 0

HRAW=${HOME%/}; H=$HRAW
FOLDERS=(Desktop Documents Downloads "Library/Mobile Documents")
ALT=$(IFS='|'; printf '%s' "${FOLDERS[*]}")
ABS="(^|[[:space:]'\"(=])(/|~/)"
GREPPED='^[^[:space:]:()]+:[0-9]+:'   # file:line: as grep -n prints it
under() {   # is the path $1 in a protected folder?
  local f
  for f in "${FOLDERS[@]}"; do [[ "$1" == "$H/$f" || "$1" == "$H/$f/"* ]] && return 0; done
  return 1
}
resolve() {   # $1 against the folder $2: ~ and $HOME expanded, . and .. folded
  local p=$1 seg out=() segs
  case $p in \~|\~/*) p=$H${p#\~} ;; '$HOME'|'$HOME/'*) p=$H${p#\$HOME} ;; /*) ;; *) p=$2/$p ;; esac
  IFS=/ read -ra segs <<< "$p"
  for seg in "${segs[@]}"; do
    case $seg in ''|.) ;; ..) ((${#out[@]})) && unset 'out[${#out[@]}-1]' ;; *) out+=("$seg") ;; esac
  done
  printf '/%s' "${out[@]}"
}
H=$(resolve "$HRAW" /)   # folded, as resolve folds every path it compares
# The folders the command's own `cd`s go to: an error naming no absolute path
# (getcwd, a relative name) is judged from there too, not only from the cwd.
BASES=("$(resolve "$CWD" /)")
while IFS= read -r t; do
  [[ -n "$t" ]] && BASES+=("$(resolve "${t//[\"\']/}" "$CWD")")
done < <(printf '%s\n' "$CMDLINE" | grep -oE "(^|[;&|(]|then|do)[[:space:]]*cd[[:space:]]+[^;&|)[:space:]]+" | sed -E 's/.*cd[[:space:]]+//')
names() {   # does the line $1 name a path in a protected folder, absolute or from a base?
  local f t b
  for f in "${FOLDERS[@]}"; do
    [[ "$1" == *"$HRAW/$f" || "$1" == *"$HRAW/$f"[/:\'\"[:space:]]* ]] && return 0
  done
  while IFS= read -r t; do
    for b in "${BASES[@]}"; do under "$(resolve "$t" "$b")" && return 0; done
  done < <(exec 2>/dev/null; printf '%s\n' "$1" | grep -oE "[^[:space:]'\"\`]*($ALT)[^[:space:]'\"\`:]*")
  return 1
}
HIT=""
while IFS= read -r l; do
  [[ "$l" =~ $GREPPED && ! "$l" =~ ^(zsh|bash|sh):[0-9]+: ]] && continue
  if names "$l"; then HIT=$l; break; fi
  [[ "$l" =~ $ABS ]] && continue
  for b in "${BASES[@]}"; do under "$b" && { HIT=$l; break 2; }; done
done <<< "$LINES"
[[ -n "$HIT" ]] || exit 0

{
  echo "tcc-check: 'Operation not permitted' under ~/Desktop, ~/Documents, ~/Downloads or iCloud Drive is macOS privacy control (TCC), not file modes and not the harness sandbox."
  echo "From: $(printf '%s' "$HIT" 2>/dev/null | head_utf8 300)"
  if ! host_binary_check; then :
  else
    echo "This session's host binary exists, so the folder was never granted to it, or the grant was revoked: System Settings > Privacy & Security > Files and Folders, or run the command from a terminal session. A clone outside those folders is unaffected: ~/.claude/relocate-clones.sh moves one."
  fi
} >&2
exit 2
