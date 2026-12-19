#!/usr/bin/env bash
# UserPromptSubmit: lifts this session's kill and reboot latches once the model
# was told (not at Stop, which another Stop hook can continue). The hook that told
# it appended `armed`; an armed latch goes, an unarmed one is armed and kept for
# this turn, so a reboot latch outlives the prompt that resumes the session.
# Builtins only: no latch starts nothing; removing one starts rm. Prints nothing:
# a UserPromptSubmit hook's stdout is context.
IN=""
[ -t 0 ] || IFS= read -r -d '' IN || true
SID_RE='"session_id"[[:space:]]*:[[:space:]]*"([A-Za-z0-9_-][A-Za-z0-9._-]{0,127})"'
[[ $IN =~ $SID_RE ]] || exit 0
SID=${BASH_REMATCH[1]}
ST=${CLAUDE_HARNESS_STATE:-$HOME/.claude/state}; ST=${ST/#\~/$HOME}
for F in "$ST/kill-latch/$SID" "$ST/reboot-latch/$SID"; do
  [[ -f "$F" ]] || continue
  ARMED=""
  { while IFS= read -r L; do [[ "$L" == armed ]] && ARMED=1; done; } 2>/dev/null < "$F"
  if [[ -n "$ARMED" ]]; then
    rm -f -- "$F" 2>/dev/null
  else
    { printf 'armed\n' >> "$F"; } 2>/dev/null
  fi
done
exit 0
