#!/usr/bin/env bash
# Runs every test in tests/ and reports totals.
# Exit code = number of suites that failed, were killed or timed out (at most 100).
#   bash doctor.sh --skill comms-hub   that skill's prerequisites, from ~/.claude/skills-src
#   bash doctor.sh --hosts             running claude processes whose binary is gone
#   bash doctor.sh --latency [ARGS]    hook wall times from the transcripts (bin/hook-latency.py)
#   bash doctor.sh --census [ARGS]     claude processes, their memory, idle background jobs
#   bash doctor.sh --disk              what job folders and Bazel output bases hold (bin/disk-space.py)
#   bash doctor.sh --smoke             only the suites tests/smoke.list names
#   bash doctor.sh --changed [BASE]    the checklist rows and suites this branch's changes call for
#                                      (tools/verify-changed.sh; --run, --stamp)
set -u
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1

case "${1:-}" in
  --latency) shift; exec python3 bin/hook-latency.py "$@" ;;
  --census) shift; exec python3 tools/session-census.py "$@" ;;
  --disk) python3 bin/disk-space.py report; echo ""; exec python3 bin/disk-space.py bazel ;;
  --changed) shift; exec bash tools/verify-changed.sh "$@" ;;
esac

# The skills' checks live in their own repo's clone, which install.sh fetches;
# comms-hub's SKILL.md still sends its reader here.
if [[ "${1:-}" == "--skill" ]]; then
  S=${HARNESS_SKILLS_CLONE:-$HOME/.claude/skills-src}
  [[ -f "$S/doctor.sh" ]] || { echo "no claude-code-skills clone at $S: bash install.sh fetches it" >&2; exit 2; }
  exec bash "$S/doctor.sh" --skill "${2:-}"
fi

# A background session host whose binary an upgrade deleted loses ~/Desktop,
# ~/Documents and ~/Downloads (docs/known-limitations.md). Exit 1 when one
# exists; the owner's one command after "Operation not permitted".
stale_hosts() { bash -c 'source hooks/lib.sh; stale_claude_hosts' 2>/dev/null; }
if [[ "${1:-}" == "--hosts" ]]; then
  STALE=$(stale_hosts)
  [[ -n "$STALE" ]] || { echo "every running claude process still has its binary"; exit 0; }
  echo "claude processes whose binary an upgrade deleted; a background host among them has lost ~/Desktop, ~/Documents and ~/Downloads, or will when tccd next restarts. Save work, then restart each:"
  printf '%s\n' "$STALE" | awk -F'\t' '{ print "  pid " $1 "  " $2 }'
  exit 1
fi

if ! command -v jq &>/dev/null; then
  echo "FATAL: jq is required. Install via: brew install jq (macOS), apt-get install jq or dnf install jq (Linux)" >&2
  exit 1
fi

# Guards write every deny and ask to the audit log, and bash-guards.sh its timing
# lines. A suite that forgets to point them elsewhere would fill the real logs.
AUDIT_TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$AUDIT_TMP"' EXIT
export CLAUDE_AUDIT_LOG="$AUDIT_TMP/audit.log" CLAUDE_GUARD_TIMING_LOG="$AUDIT_TMP/guard-timing.log" CLAUDE_GUARD_SLOW_LOG="$AUDIT_TMP/guard-slow.log"
# A suite that CI runs in a job of its own skips here (tests/guard-props.test.sh).
export CCH_DOCTOR=1

TOTAL_SUITES=0
FAILED_SUITES=0
TOTAL_PASS=0
TOTAL_FAIL=0
TOTAL_TIMED=0
UNCOUNTED=""
NOTES="" NK=0 NT=0 TIMES=""

# --smoke runs the suites tests/smoke.list names, one or more per wired hook
# (repo-layout.test.sh holds it to that); install.sh runs it, the rest run all.
SUITES=(tests/*.test.sh)
# A list that names none (missing, emptied, CRLF line ends unstripped) would run
# nothing and read green, so it stops here instead.
if [[ "${1:-}" == "--smoke" ]]; then
  SUITES=()
  if [[ -f tests/smoke.list ]]; then
    while IFS= read -r s || [[ -n "$s" ]]; do
      s=${s%$'\r'}
      [[ "$s" == tests/*.test.sh ]] && SUITES+=("$s")
    done < tests/smoke.list
  fi
  [[ ${#SUITES[@]} -gt 0 ]] || { echo "doctor.sh --smoke: tests/smoke.list names no tests/*.test.sh suite" >&2; exit 2; }
fi

# A suite gets SUITE_TIMEOUT seconds in its own process group. Then a watchdog
# marks it and sends the group SIGALRM, and it reads TIMEOUT. A suite killed by
# any other signal, with no Results line, is KILLED: a restart or an OOM, not a
# failing test. Its own group means a SIGKILL of doctor, which nothing can trap,
# leaves the suite running until the watchdog stops it at the limit.
SUITE_TIMEOUT=${CCH_SUITE_TIMEOUT:-1800}
set -m
CUR_PID="" CUR_WD="" CUR_SUITE=""
run_bounded() {  # suite out-file alarm-marker: returns the suite's status
  local st
  bash "$1" > "$2" 2>&1 < /dev/null &
  CUR_PID=$!
  ( trap 'kill "$s" 2>/dev/null; exit 0' TERM
    sleep "$SUITE_TIMEOUT" & s=$!; wait "$s" && : > "$3" && kill -ALRM -- -"$CUR_PID" 2>/dev/null ) &
  CUR_WD=$!
  # With set -m, bash reports a job a signal ended ("Alarm clock") on stderr.
  wait "$CUR_PID" 2>/dev/null; st=$?
  kill "$CUR_WD" 2>/dev/null; wait "$CUR_WD" 2>/dev/null
  CUR_PID="" CUR_WD=""
  return "$st"
}

# Stopped itself (a session restart sends TERM to the group): the summary says
# so, and the suite that was running and its watchdog are stopped too.
stopped() {
  local at="after suite $TOTAL_SUITES of ${#SUITES[@]}" so="so far"
  [[ -n "$CUR_WD" ]] && kill "$CUR_WD" 2>/dev/null
  if [[ -n "$CUR_PID" ]]; then
    kill -TERM -- -"$CUR_PID" 2>/dev/null
    at="while running suite $TOTAL_SUITES of ${#SUITES[@]} ($CUR_SUITE)" so="before it"
  fi
  echo ""
  echo "SUMMARY: KILLED by SIG$1 $at; nothing after it ran ($TOTAL_PASS passed, $TOTAL_FAIL failed $so)"
  exit $((128 + $2))
}
trap 'stopped TERM 15' TERM
trap 'stopped INT 2' INT
trap 'stopped HUP 1' HUP

for f in "${SUITES[@]}"; do
  [[ -f "$f" ]] || continue
  TOTAL_SUITES=$((TOTAL_SUITES+1))
  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "▶ $f"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  T0=$SECONDS CUR_SUITE=$f
  run_bounded "$f" "$AUDIT_TMP/suite.out" "$AUDIT_TMP/alarm.$TOTAL_SUITES"
  STATUS=$?
  TIMES="$TIMES$((SECONDS - T0)) $f"$'\n'
  OUTPUT=$(cat "$AUDIT_TMP/suite.out")
  printf '%s\n' "$OUTPUT"
  # Parse the final "Results: N passed, M failed[, T timed out]" line
  line=$(printf '%s\n' "$OUTPUT" | grep -E '^-+ Results:' | tail -1)
  p=$(printf '%s\n' "$line" | sed -nE 's/.* Results: ([0-9]+) passed.*/\1/p')
  ff=$(printf '%s\n' "$line" | sed -nE 's/.*passed, ([0-9]+) failed.*/\1/p')
  tt=$(printf '%s\n' "$line" | sed -nE 's/.*failed, ([0-9]+) timed out.*/\1/p')
  # A suite whose tally does not match this format contributes 0 to both totals,
  # which reads as "it ran and had nothing to report". Name what went uncounted.
  if [[ -z "$p" ]]; then
    UNCOUNTED="$UNCOUNTED $f"
  fi
  TOTAL_PASS=$((TOTAL_PASS + ${p:-0}))
  TOTAL_FAIL=$((TOTAL_FAIL + ${ff:-0}))
  TOTAL_TIMED=$((TOTAL_TIMED + ${tt:-0}))
  if [[ "$STATUS" -eq 0 ]]; then
    :
  elif [[ -e "$AUDIT_TMP/alarm.$TOTAL_SUITES" ]]; then
    NT=$((NT+1)); NOTES="${NOTES}TIMEOUT: $f ran past doctor's ${SUITE_TIMEOUT} s limit"$'\n'
  elif [[ -z "$line" && "$STATUS" -gt 128 ]] && SIG=$(kill -l $((STATUS - 128)) 2>/dev/null); then
    NK=$((NK+1)); NOTES="${NOTES}KILLED: $f by SIG$SIG, no Results line: not a test result"$'\n'
  elif [[ "${ff:-0}" -eq 0 && "${tt:-0}" -gt 0 ]]; then
    NT=$((NT+1)); NOTES="${NOTES}TIMEOUT: $f, ${tt} case(s) past their limit, none failed"$'\n'
  else
    FAILED_SUITES=$((FAILED_SUITES+1))
    # Named with its first failing case, so the line alone says what to rerun.
    first=$(printf '%s\n' "$OUTPUT" | grep -m1 -E '^[[:space:]]*FAIL' | sed -E 's/^[[:space:]]+//' | cut -c1-160)
    if [[ -z "$line" ]]; then NOTES="${NOTES}FAILED: $f, exit $STATUS, no Results line"$'\n'
    else NOTES="${NOTES}FAILED: $f, ${ff:-0} case(s)${first:+; first: $first}"$'\n'; fi
  fi
done
trap - TERM INT HUP

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "SUMMARY: $TOTAL_SUITES suites │ $TOTAL_PASS passed │ $TOTAL_FAIL failed │ $FAILED_SUITES suite(s) failed$( [[ $NK -gt 0 ]] && echo " │ $NK killed")$( [[ $NT -gt 0 ]] && echo " │ $NT timed out")"
printf '%s' "$NOTES"
if [[ -n "$UNCOUNTED" ]]; then
  echo "NOT COUNTED in the totals above (tally line not in '--- Results: N passed, M failed ---' form):"
  for u in $UNCOUNTED; do echo "  - $u"; done
  echo "Their pass/fail still counts toward 'suite(s) failed' via exit status."
fi
echo "Slowest suites (wall seconds): $(printf '%s' "$TIMES" | sort -rn | head -8 | awk '{ sub("tests/", "", $2); sub(".test.sh", "", $2); printf "%s%s %s", (NR > 1 ? ", " : ""), $2, $1 }')"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
# Advisory: the updater installs on a green SUMMARY, and a stale host on the
# machine is no reason to hold a harness release back.
STALE=$(stale_hosts)
[[ -z "$STALE" ]] || echo "HOSTS: $(printf '%s\n' "$STALE" | wc -l | tr -d ' ') running claude process(es) have lost their binary to an upgrade (not counted above): bash doctor.sh --hosts"
# The memory monitor (bin/mem-monitor.py), a launchd agent on macOS: installed unless
# turned off, alive (it stamps its heartbeat every 30 s), reading the compressor's
# gauges, and the session-file fields it reads still there. Advisory, as above.
# CLAUDE_HARNESS_STATE, CCH_OS and CCH_MM_PYTHON are the test seams. Not installed, or
# no heartbeat: it says whether its python can run (the same check as install.sh's).
mm_python_why() {
  if [[ ! -x "$MM_PY" ]]; then echo "there is no $MM_PY"
  elif ! xcode-select -p >/dev/null 2>&1; then echo "xcode-select -p fails, so $MM_PY is the Command Line Tools' stub"
  elif ! "$MM_PY" -c 1 >/dev/null 2>&1; then echo "$MM_PY -c 1 fails"
  fi
}
if [[ "${CCH_OS:-$(uname -s)}" == Darwin && ! -e "$HOME/.claude/state/mem-monitor.off" ]]; then
  MM_STATE=${CLAUDE_HARNESS_STATE:-$HOME/.claude/state} MM_PY=${CCH_MM_PYTHON:-/usr/bin/python3}
  MM_C=$(head -1 "$MM_STATE/mem-monitor/contract" 2>/dev/null)
  MM_G=$(sed -n 2p "$MM_STATE/mem-monitor/heartbeat" 2>/dev/null)
  MM_FIX="xcode-select --install, then bash install.sh"
  if [[ ! -f "$HOME/Library/LaunchAgents/com.claude-code-harness.mem-monitor.plist" ]]; then
    MM_WHY=$(mm_python_why)
    if [[ -n "$MM_WHY" ]]; then
      echo "MEM-MONITOR: not installed, since $MM_WHY (not counted above): $MM_FIX"
    else
      echo "MEM-MONITOR: not installed (not counted above): bash install.sh adds the launchd agent; bash install.sh --uninstall-mem-monitor keeps it off"
    fi
  elif [[ -z "$(find "$MM_STATE/mem-monitor/heartbeat" -mmin -3 2>/dev/null)" ]]; then
    MM_WHY=$(mm_python_why)
    if [[ -n "$MM_WHY" ]]; then
      echo "MEM-MONITOR: installed but no heartbeat in 3 min, since $MM_WHY (not counted above): $MM_FIX"
    else
      echo "MEM-MONITOR: installed but no heartbeat in 3 min (not counted above): launchctl print gui/$(id -u)/com.claude-code-harness.mem-monitor; log: ~/.claude/logs/mem-monitor.log"
    fi
  elif [[ "$MM_G" == "gauges not read" ]]; then
    echo "MEM-MONITOR: running but its last poll could not read its memory gauges, so it cannot pause a runaway (not counted above): python3 ~/.claude/mem-monitor.py --bench"
  elif [[ "$MM_C" == drift:* ]]; then
    echo "MEM-MONITOR: Claude Code's session files changed shape, $MM_C (not counted above): config/upstream-contract.json session_files"
  fi
fi

# An exit status is a byte: 256 suites would read 0.
N=$((FAILED_SUITES + NK + NT)); [[ $N -gt 100 ]] && N=100
exit "$N"
