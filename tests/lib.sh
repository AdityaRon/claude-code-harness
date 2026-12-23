#!/usr/bin/env bash
# Sourced by the suites in tests/: the counts each one reports on its
# "--- Results: N passed, M failed ---" line, which doctor.sh reads.
pass() { echo "  OK: $1"; PASS=$((PASS+1)); }
fail() { echo "  FAIL: $1  $2"; FAIL=$((FAIL+1)); }
# A case that ran out of time measures the machine's load, not the code: it is
# counted apart, and doctor.sh reads a suite with timeouts and no failures as TIMEOUT.
TIMED=0
timed_out() { echo "  TIMEOUT: $1  ${2:-}"; TIMED=$((TIMED+1)); }
results() {  # the Results line, with ", T timed out" when any did; exits with the misses, at most 100
  local n=$((FAIL + TIMED))
  echo "--- Results: $PASS passed, $FAIL failed$( [ "$TIMED" -gt 0 ] && echo ", $TIMED timed out") ---"
  [ "$n" -gt 100 ] && n=100
  exit "$n"
}

# A hook's answer from its output, with no process: this runs once a row, and a program
# start is most of a row's cost on a slow machine. Anything but emit_deny's or
# emit_ask's one line (or nothing: allow) reads as malformed.
decision() {   # decision OUTPUT: sets DECISION
  DECISION=allow
  [[ -n "$1" ]] || return 0
  DECISION=malformed
  [[ "$1" =~ ^\{\"hookSpecificOutput\":\{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"([a-z]+)\",.*\}\}$ ]] && DECISION=${BASH_REMATCH[1]}
  return 0
}

# No suite reaches GitHub: install.sh fetches claude-code-skills, so a suite
# that wants the skills points HARNESS_SKILLS_URL at a local clone itself.
export HARNESS_SKILLS_URL=/nonexistent/claude-code-skills
# Nor shows a desktop notification: install.sh sends one through hooks/notify.sh when
# it cannot install the memory monitor. A suite that tests it points this at a stub.
export CCH_NOTIFY=/dev/null
# A Claude session gets push.default=nothing through these (config/settings.json
# env); a suite's git runs as it does on CI, without them. A suite that wants
# its own sets them after sourcing this file.
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
# A claude-code-skills clone holding the commit config/skills.pin names, from
# $CCH_SKILLS_CLONE or ~/.claude/skills-src: call it before moving HOME.
skills_src() {   # REPO
  local sha tag c
  sha=$(sed -n 's/^commit=//p' "$1/config/skills.pin" 2>/dev/null); tag=$(sed -n 's/^tag=//p' "$1/config/skills.pin" 2>/dev/null)
  for c in "${CCH_SKILLS_CLONE:-}" "$HOME/.claude/skills-src"; do
    [[ -n "$c" && -n "$sha" && "$(git -C "$c" rev-parse -q --verify "refs/tags/$tag^{commit}" 2>/dev/null)" == "$sha" ]] \
      && { echo "$c"; return 0; }
  done
  return 1
}
skills_tree() {   # SRC REPO DEST PATH...: the pinned commit's PATHs, extracted into DEST
  local src=$1 sha; sha=$(sed -n 's/^commit=//p' "$2/config/skills.pin"); mkdir -p "$3"
  git -C "$src" archive "$sha" "${@:4}" | tar -xf - -C "$3"
}
# Without a clone a suite skips what needs one, except in CI, which clones it.
no_skills() {   # WHAT
  if [[ -n "${CI:-}" ]]; then fail "$1" "no claude-code-skills clone at the pinned commit: set CCH_SKILLS_CLONE"
  else echo "  SKIP: $1: no claude-code-skills clone at the pinned commit (set CCH_SKILLS_CLONE)"; fi
}
