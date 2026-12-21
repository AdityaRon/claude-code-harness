#!/usr/bin/env bash
# Tests for bin/mem-monitor.py on fixtures: gauge values (--gauges), a process
# table (--procs; a row's start time is read from the OS unless its 7th column
# gives one), session files and state in a temp folder, notifications in dry run.
# The only processes it signals are python sleep stubs this suite starts; nothing
# here makes memory pressure. Each run is under a time limit.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
# shellcheck source-path=SCRIPTDIR source=lib.sh
source tests/lib.sh || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX")
STUBS=()
cleanup() { local p; for p in ${STUBS[@]+"${STUBS[@]}"}; do kill -KILL "$p" 2>/dev/null; done; rm -rf "$TMP"; }
trap cleanup EXIT
export HOME="$TMP/home"; mkdir -p "$HOME/.claude"
unset CLAUDE_MEM_MONITOR_PAUSE CLAUDE_CODE_SESSION_ID CLAUDE_NOTIFY_DRY_RUN
has() { if [[ "$3" == *"$2"* ]]; then pass "$1"; else fail "$1" "missing [$2] in [$3]"; fi; }
lacks() { if [[ "$3" != *"$2"* ]]; then pass "$1"; else fail "$1" "unexpected [$2] in [$3]"; fi; }
eq() { if [[ "$3" == "$2" ]]; then pass "$1"; else fail "$1" "want [$2] got [$3]"; fi; }
bounded() { perl -e 'alarm shift; exec @ARGV or exit 127' "$@"; }

MM=bin/mem-monitor.py S="$TMP/state" SS="$TMP/sessions" G="$TMP/gauges" P="$TMP/procs"
mkdir -p "$S" "$SS"
LIMIT=13421760
mon() {   # one poll on the fixtures, notifications printed; the log on stdout
  bounded "${MON_SECS:-30}" python3 "$MM" --state "$S" --sessions "$SS" --hooks hooks --gauges "$G" --procs "$P" \
    --boot-id BOOT2 --dry-run --once "$@" 2>&1
}
gauges() { printf 'compressed=%s\nlimit=%s\npressure=%s\npagesize=16384\n' "$(( LIMIT * $1 / 100 ))" "$LIMIT" "${2:-1}" > "$G"; }
sess() {  # sess PID SID STATUS NAME CWD: a session file as Claude Code writes one, more fields than are read
  jq -nc --argjson p "$1" --arg s "$2" --arg st "$3" --arg n "$4" --arg c "$5" \
    '{pid:$p, sessionId:$s, cwd:$c, startedAt:1, version:"2.1.353", kind:"bg", name:$n, status:$st, statusUpdatedAt:2}' > "$SS/$1.json"
}
line() { sed -n "${2}p" "$1" 2>/dev/null; }
stopped() { [[ "$(ps -o stat= -p "$1" 2>/dev/null)" == T* ]]; }
# A python that sleeps, with this session id in its environment: macOS shows no
# environment for /bin/sleep, so the stub is python, as the runaway was.
stub() {   # stub SID [claude]: sets STUB. With claude, a sleep whose argv[0] is claude
  if [[ -n "${2:-}" ]]; then
    (exec -a claude sleep 120) >/dev/null 2>&1 &
  else
    env CLAUDE_CODE_SESSION_ID="$1" python3 -c 'import time; time.sleep(120)' >/dev/null 2>&1 &
  fi
  STUB=$!; STUBS+=("$STUB")
  sleep 1
}
unstub() { kill -KILL "$STUB" 2>/dev/null; wait "$STUB" 2>/dev/null; }

python3 -m py_compile "$MM" && pass "compiles" || fail "compiles" ""

echo "=== session status: the four fields copied every cycle, the boot recorded ==="
sess 9100001 S1 busy "mutants" "$TMP/w1"
sess 9100002 S2 idle "docs" "$TMP/w2"
printf '{}' > "$SS/notes.json"
mkfifo "$SS/9100003.json"   # a FIFO named like a session file: never opened for a blocking read
gauges 2; : > "$P"
OUT=$(MON_SECS=10 mon); RC=$?
eq "a cycle ends (no read blocked on the FIFO)" 0 "$RC"
eq "busy copied" "busy" "$(line "$S/session-status/S1" 1)"
eq "with the boot it was copied in" "BOOT2" "$(line "$S/session-status/S1" 2)"
eq "and the name" "mutants" "$(line "$S/session-status/S1" 3)"
eq "idle copied" "idle" "$(line "$S/session-status/S2" 1)"
eq "the fields were all there" "ok 2" "$(line "$S/mem-monitor/contract" 1)"
[[ -s "$S/mem-monitor/heartbeat" ]] && pass "heartbeat written" || fail "heartbeat" "missing"
lacks "below every threshold: no notification" "NOTIFY" "$OUT"

echo ""
echo "=== a session gone during this boot is ended; a copy from before the boot waits for session-start ==="
rm "$SS/9100002.json"
mon >/dev/null
eq "its file went: ended" "ended" "$(line "$S/session-status/S2" 1)"
eq "a live one stays" "busy" "$(line "$S/session-status/S1" 1)"
mkdir -p "$S/boot"
printf 'idle\nBOOT1\nold\n/x\n' > "$S/session-status/S4"; printf 'BOOT1\n' > "$S/boot/S4"; sess 9100004 S4 busy old /x
printf 'busy\nBOOT1\ngone\n/x\n' > "$S/session-status/S5"
mon >/dev/null
eq "session-start has not read the old copy (stamp is BOOT1): kept" "idle" "$(line "$S/session-status/S4" 1)"
eq "a copy from an earlier boot whose session is gone: kept" "busy" "$(line "$S/session-status/S5" 1)"
printf 'BOOT2\n' > "$S/boot/S4"
mon >/dev/null
eq "once the stamp names this boot: overwritten" "busy" "$(line "$S/session-status/S4" 1)"
jq 'del(.status)' "$SS/9100004.json" > "$SS/x" && mv "$SS/x" "$SS/9100004.json"
mon >/dev/null
eq "a file without status: the contract says so" "drift: status missing in 1 of 2 session files" "$(line "$S/mem-monitor/contract" 1)"
eq "and its status reads unknown" "unknown" "$(line "$S/session-status/S4" 1)"
rm -f "$SS/9100004.json" "$SS/9100003.json"

echo ""
echo "=== at 10% of the limit: the largest process, its session, a notification and the latch ==="
sess 9200000 S7 busy "chain" "$TMP/w7"
# S1's claude is pid 9100001 (its session file is above); the work runs under it.
work() {   # work FOOTPRINT: python3 under a zsh carrying S1, under S1's claude
  printf '%s\n' \
    $'9100001\t1\t900000000\tclaude\t-\tclaude' \
    $'9200010\t9100001\t5000000\tzsh\tS1\t/bin/zsh -c x' \
    $'9200020\t9200010\t'"$1"$'\tpython3\t-\tpython3 -m pytest tests/mutants' \
    $'9200030\t1\t2000000000\tGoogle Chrome\t-\tGoogle Chrome' > "$P"
}
nolatch() { [[ -z "$(ls "$S/kill-latch" 2>/dev/null)" ]] && pass "$1" || fail "$1" "latched: $(ls "$S/kill-latch")"; }
work 30000000000
gauges 5
lacks "at 5%, pressure normal: silent" "NOTIFY" "$(mon)"
[[ -e "$S/kill-latch/S1" ]] && fail "no latch below the threshold" "written" || pass "no latch below the threshold"
gauges 12
T0=$(date +%s); OUT=$(mon)
has "notified" "NOTIFY Claude Code · w1" "$OUT"
has "names the session its claude parent's session file confirms" "session mutants (S1). To end it" "$OUT"
has "names pid, size and command" "pid 9200020, 27.9 GiB, python3 -m pytest tests/mutants" "$OUT"
has "and how to end it" "To end it: kill 9200020" "$OUT"
has "and the compressor" "holds 12% of its limit" "$OUT"
EXP=$(line "$S/kill-latch/S1" 1)
[[ "$EXP" =~ ^[0-9]+$ ]] && (( EXP >= T0 + 21600 - 5 && EXP <= T0 + 21600 + 60 )) \
  && pass "latch for S1, expiring in 6 h" || fail "latch expiry" "[$EXP] now $T0"
[[ "$(line "$S/kill-latch/S1" 2)" == "mem-monitor "* ]] && pass "latch says who wrote it" || fail "latch writer" "$(line "$S/kill-latch/S1" 2)"
has "latch carries the alert" "pid 9200020" "$(line "$S/kill-latch/S1" 3)"
eq "last alert kept for tcc-check, with the session it names" "S1" "$(line "$S/mem-monitor/last-alert" 2)"
has "and its text" "pid 9200020" "$(line "$S/mem-monitor/last-alert" 3)"
rm -f "$S/kill-latch/S1"

echo ""
echo "=== pressure alone is silent; notified, not latched: a process under half, an id with no live claude above it ==="
gauges 3 2
OUT=$(mon)
lacks "pressure warning at 3%: silent (routine on an 8 GiB Mac)" "NOTIFY" "$OUT"
gauges 3 4
OUT=$(mon)
lacks "pressure critical at 3%: silent too" "NOTIFY" "$OUT"
nolatch "and pressure alone latches nothing"
work 10000000000; gauges 12
OUT=$(mon)
has "at 12%, the largest holds under half of the compressed total: alerts" "pid 9200020, 9.3 GiB" "$OUT"
nolatch "but does not latch"
printf '%s\n' $'9200020\t1\t30000000000\tpython3\tS1\tpython3 -m pytest tests/mutants' > "$P"
OUT=$(mon)
has "an inherited id, no claude above it (tmux, Bazel): alerted, named by its environment" \
  "session mutants (S1) by its environment only, with no live Claude Code process above it" "$OUT"
nolatch "but not latched"
printf '%s\n' $'9200040\t1\t900000000\tclaude\t-\tclaude' $'9200020\t9200040\t30000000000\tpython3\tS1\tpython3 -m pytest' > "$P"
OUT=$(mon)
has "under a claude with no session file: named by its environment, and says which case" \
  "(S1) by its environment only, under Claude Code pid 9200040, which has no session file" "$OUT"
lacks "not that no claude is above it" "no live Claude Code process above it" "$OUT"
nolatch "and not latched"
printf '%s\n' $'9200000\t1\t900000000\tclaude\t-\tclaude' $'9200020\t9200000\t30000000000\tpython3\tS1\tpython3 -m pytest' > "$P"
OUT=$(mon)
has "an id other than its claude's session (S7, as after /clear): named by its environment, and the live one named" \
  "(S1) by its environment only, under Claude Code pid 9200000, which runs session chain (S7)" "$OUT"
lacks "not that no claude is above it" "no live Claude Code process above it" "$OUT"
nolatch "and neither session latched"
printf '%s\n' $'9200040\t1\t900000000\tclaude\t-\tclaude' $'9200020\t9200040\t30000000000\tpython3\t-\tpython3 -m pytest' > "$P"
has "no id, under a claude with no session file: says so" \
  "no Claude Code session (under Claude Code pid 9200040, which has no session file)" "$(mon)"

echo ""
echo "=== a state write that fails every time stops neither the poll nor the alert ==="
work 30000000000; gauges 12
rm -rf "$S/session-status"; : > "$S/session-status"
OUT=$(mon)
has "session-status is a file (every status copy fails): still notified at 12%" "NOTIFY" "$OUT"
has "and the failed copy is logged" "status error" "$OUT"
rm -f "$S/session-status" "$S/kill-latch/S1"
mv "$S/mem-monitor" "$S/mm.aside"; : > "$S/mem-monitor"
OUT=$(mon)
has "mem-monitor/ is a file (last-alert cannot be written): still notified" "NOTIFY" "$OUT"
has "and the failed write is logged" "not written:" "$OUT"
rm -f "$S/mem-monitor" "$S/kill-latch/S1"; mv "$S/mm.aside" "$S/mem-monitor"
mon >/dev/null
eq "the heartbeat says the gauges were read" "gauges read" "$(line "$S/mem-monitor/heartbeat" 2)"
printf 'compressed=x\n' > "$G"
mon >/dev/null
eq "a gauge it cannot read: the heartbeat says so, for doctor.sh" "gauges not read" "$(line "$S/mem-monitor/heartbeat" 2)"
rm -f "$S/kill-latch/S1"

echo ""
echo "=== a disk that cannot take a byte: the log, latch and status writes fail, the notification goes out ==="
# ulimit -f 0 stands in for a full disk: every write to a regular file fails
# (EFBIG; python ignores SIGXFSZ). The stub notify.sh lifts its own soft limit to
# record the call. Three polls: the monitor lives through its own failed writes.
NH="$TMP/nhooks"; mkdir -p "$NH"
printf '#!/bin/bash\nulimit -S -f unlimited 2>/dev/null\ncat > "%s"\n' "$TMP/notified" > "$NH/notify.sh"
work 30000000000; gauges 12; rm -f "$TMP/notified" "$S/kill-latch/S1"
( ulimit -S -f 0
  bounded 30 python3 "$MM" --state "$S" --sessions "$SS" --hooks "$NH" --gauges "$G" --procs "$P" \
    --boot-id BOOT2 --dry-run --polls 3 --sleep 0.05 > "$TMP/full.log" 2>&1 )
RC=$?
has "the monitor's log cannot grow: notify.sh still called at 12%" "pid 9200020" "$(cat "$TMP/notified" 2>/dev/null)"
eq "and it ran its three polls to the end, exit 0 (the unswallowed error was 120)" 0 "$RC"
[[ ! -s "$TMP/full.log" ]] && pass "nothing reached the log" || fail "full disk: the limit did not hold" "$(head -c 300 "$TMP/full.log")"
eq "no half-written latch left beside the latch" "" "$(ls "$S/kill-latch" 2>/dev/null | grep -v '^S1$')"
rm -f "$S/kill-latch/"* "$TMP/notified" "$TMP/full.log"

echo ""
echo "=== attribution: the parent chain up to a claude process, its session file; and none ==="
printf '%s\n' \
  $'9200000\t1\t900000000\tclaude\t-\tclaude' \
  $'9200010\t9200000\t5000000\tzsh\t-\t/bin/zsh -c x' \
  $'9200020\t9200010\t30000000000\tpython3\t-\tpython3 -m pytest' > "$P"
gauges 12
has "no id in any environment: the claude parent's sessions/<pid>.json" "session chain (S7)" "$(mon)"
[[ -e "$S/kill-latch/S7" ]] && pass "latch for that session" || fail "latch S7" "missing"
rm -f "$S/kill-latch/"*
printf '%s\n' $'9200030\t1\t30000000000\tGoogle Chrome\t-\tGoogle Chrome' $'9200000\t1\t900000000\tclaude\t-\tclaude' > "$P"
OUT=$(mon)
has "no claude above it: said so" "no Claude Code session" "$OUT"
printf '%s\n' $'9200000\t1\t30000000000\tclaude\t-\tclaude --resume' > "$P"
OUT2=$(mon)
has "the largest is claude itself: said so" "a Claude Code process itself" "$OUT2"
[[ -z "$(ls "$S/kill-latch" 2>/dev/null)" ]] && pass "neither writes a latch" || fail "no latch" "$(ls "$S/kill-latch")"

echo ""
echo "=== at 40%: SIGSTOP, an alert that stays, the latch; only under every condition ==="
sess 9200001 S9 busy "pausing" "$TMP/w9"
under9() {   # under9 PID [FOOTPRINT] [START]: PID under a zsh under S9's claude (9200001)
  printf '%s\n' $'9200001\t1\t900000000\tclaude\t-\tclaude' $'9200011\t9200001\t5000000\tzsh\t-\t/bin/zsh -c x' > "$P"
  printf '%s\t9200011\t%s\tpython3\t-\tpython3 -m pytest tests/mutants\t%s\n' "$1" "${2:-60000000000}" "${3:--}" >> "$P"
}
stub S9
under9 "$STUB"
gauges 45
OUT=$(mon)
stopped "$STUB" && pass "the session's largest process is stopped" || fail "SIGSTOP" "$(ps -o stat= -p "$STUB") $OUT"
has "named by its claude parent's session file" "session pausing (S9)" "$OUT"
has "the alert names resume" "Resume it: kill -CONT $STUB" "$OUT"
has "and end" "End it: kill $STUB." "$OUT"
has "and it stays (an alert, not a banner)" "ALERT Claude Code harness: process paused" "$OUT"
has "the latch now says paused" "Paused pid $STUB" "$(line "$S/kill-latch/S9" 3)"
unstub
# Not stopped; a stub stopped in error is resumed, so the next case starts clean.
running() { if stopped "$STUB"; then fail "$1" "stopped"; kill -CONT "$STUB" 2>/dev/null; else pass "$1"; fi; }
stub S9
under9 "$STUB" 60000000000 1
OUT=$(mon)
running "a start time other than the scanned one (the pid was reused): not stopped"
has "but alerted" "NOTIFY" "$OUT"
under9 "$STUB"
OUT=$(CLAUDE_MEM_MONITOR_PAUSE=off mon)
running "CLAUDE_MEM_MONITOR_PAUSE=off: not stopped"
has "and it still alerts" "NOTIFY" "$OUT"
printf '{"env":{"CLAUDE_MEM_MONITOR_PAUSE":"off"}}' > "$HOME/.claude/settings.json"
mon >/dev/null
running "settings.json env off: not stopped (launchd passes no settings env)"
rm -f "$HOME/.claude/settings.json"
under9 "$STUB" 40000000000
mon >/dev/null
running "under half of the compressed total: not stopped"
under9 "$STUB"
gauges 39
mon >/dev/null
running "at 39%: not stopped"
gauges 45
printf '%s\t9200099\t60000000000\tpython3\t-\tpython3 -m pytest\n' "$STUB" > "$P"
OUT=$(mon)
running "S9 in its environment, no claude above it: not stopped"
has "but alerted, naming S9 by its environment" "(S9) by its environment only" "$OUT"
printf '%s\n' $'9200002\t1\t900000000\tclaude\t-\tclaude' > "$P"
printf '%s\t9200002\t60000000000\tpython3\t-\tpython3 -m pytest\n' "$STUB" >> "$P"
mon >/dev/null
running "under a claude with no session file: not stopped"
unstub; stub ""   # no session id in its environment, no parent: not attributed
printf '%s\t9200099\t60000000000\tpython3\t-\tpython3 -m pytest\n' "$STUB" > "$P"
mon >/dev/null
running "a process in no session: not stopped"
unstub

echo ""
echo "=== never a claude process: the OS's own name for it decides, whatever the table says ==="
stub S9 claude
if [[ "$(ps -o command= -p "$STUB" 2>/dev/null)" == "claude 120"* ]]; then
  under9 "$STUB"
  OUT=$(mon)
  stopped "$STUB" && fail "argv[0] claude: never stopped" "stopped" || pass "argv[0] claude, listed as python3: not stopped"
  has "but still alerted" "NOTIFY" "$OUT"
else
  fail "test setup" "the stub's argv[0] is not claude: $(ps -o command= -p "$STUB")"
fi
unstub

echo ""
echo "=== one notification per process in an episode ==="
printf '%s\n' $'9200020\t1\t30000000000\tpython3\tS1\tpython3 -m pytest' > "$P"
gauges 12
OUT=$(mon --polls 3 --sleep 0.05)
eq "three polls, one notification" "1" "$(grep -c 'NOTIFY' <<<"$OUT")"

echo ""
echo "=== the real reads: macOS only ==="
if [[ "$(uname -s)" == Darwin ]]; then
  OUT=$(bounded 60 python3 "$MM" --bench 2>&1); RC=$?
  eq "--bench exits 0" 0 "$RC"
  has "--bench reads a sysctl in-process" "one sysctlbyname read:" "$OUT"
  has "and scans processes" "one scan:" "$OUT"
  [[ "$OUT" =~ compressor\ now:\ [0-9]+\ of\ [1-9][0-9]*\ pages ]] \
    && pass "and reads the three gauges (compressor now: N of M pages)" || fail "gauges read" "$OUT"
else
  OUT=$(bounded 10 python3 "$MM" --state "$S" 2>&1); RC=$?
  [[ $RC == 2 && "$OUT" == *"macOS only"* ]] && pass "Linux without fixtures: exit 2, macOS only" || fail "Linux run" "rc=$RC $OUT"
fi

echo ""
results
