#!/usr/bin/env bash
# UserPromptSubmit (not Stop, which another Stop hook can continue): an `armed`
# latch, one the model was told of, goes; an unarmed one is armed and kept a turn.
# Arming a kill latch prints the notice, as stdout here is the model's context;
# session-start.sh told it of a reboot latch. No latch: exit with the payload
# unread (the docs' echo hooks read none). Builtins, but date on bash 3.2 to tell.
ST=${CLAUDE_HARNESS_STATE:-$HOME/.claude/state}; ST=${ST/#\~/$HOME}
for F in "$ST"/kill-latch/* "$ST"/reboot-latch/* ""; do [[ -e "$F" ]] && break; done
[[ -n "$F" ]] || exit 0
IN=""
[ -t 0 ] || IFS= read -r -d '' IN || true
SID_RE='"session_id"[[:space:]]*:[[:space:]]*"([A-Za-z0-9_-][A-Za-z0-9._-]{0,127})"'
[[ $IN =~ $SID_RE ]] || exit 0
SID=${BASH_REMATCH[1]}
for K in kill reboot; do
  F="$ST/$K-latch/$SID"
  [[ -f "$F" ]] || continue
  N=0 ARMED="" EXP="" WHO="" TEXT=""
  { while IFS= read -r L; do
      N=$((N + 1))
      if [[ "$L" == armed ]]; then ARMED=1; elif (( N == 1 )); then EXP=$L; elif (( N == 2 )); then WHO=$L; elif (( N == 3 )); then TEXT=$L; fi
    done; } 2>/dev/null < "$F"
  if [[ -n "$ARMED" ]]; then
    rm -f -- "$F" 2>/dev/null
    continue
  fi
  if [[ "$K" == reboot ]]; then
    { printf 'armed\n' >> "$F"; } 2>/dev/null
    continue
  fi
  # A kill latch past its 6 h goes untold, and one it cannot read stays untold:
  # git-guard ignores both.
  NOW=${EPOCHSECONDS:-}; [[ "$NOW" =~ ^[0-9]+$ ]] || NOW=$(date +%s)
  [[ "$EXP" =~ ^[0-9]+$ && "$NOW" =~ ^[0-9]+$ ]] || continue
  if (( EXP <= NOW )); then rm -f -- "$F" 2>/dev/null; continue; fi
  { printf 'armed\n' >> "$F"; } 2>/dev/null
  if [[ "$WHO" == mem-monitor* ]]; then
    printf '%s\n' "memory-stop: mem-monitor found a process in this session's work holding at least half of RAM, under memory pressure (${WHO#mem-monitor }), and no hook has told you of it yet."
  else
    printf '%s\n' "memory-stop: a command in this session was ended by SIGKILL (${TEXT:0:300}; ${WHO:0:80}), which is how macOS and Linux end a process when memory runs out."
  fi
  printf '%s\n' "Before acting on this prompt, tell the user what was running and what was killed or paused. If a process was ended, its output is incomplete. Discard it. Do not re-run that command, its tests or mutants, and do not commit, push or merge this turn: git-guard denies git commit, git push and gh pr merge while $F exists. It lifts at the user's next prompt, or expires $(( (EXP - NOW + 59) / 60 )) min from now."
  [[ "$WHO" == mem-monitor* && -n "$TEXT" ]] && printf '%s\n' "mem-monitor's alert: ${TEXT:0:1200}"
done
exit 0
