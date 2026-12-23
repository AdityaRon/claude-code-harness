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
gauges() {   # gauges [PRESSURE]: 1 normal (the default), 2 warning, 4 critical; 8 GiB of RAM
  printf 'compressed=1000\nlimit=%s\npressure=%s\nmemsize=8589934592\npagesize=16384\n' "$LIMIT" "${1:-1}" > "$G"
}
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
gauges; : > "$P"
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
echo "=== under pressure, a confirmed session's process at half of RAM or more: notified and latched ==="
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
gauges
lacks "pressure normal: silent, however large the process" "NOTIFY" "$(mon)"
[[ -e "$S/kill-latch/S1" ]] && fail "no latch without pressure" "written" || pass "no latch without pressure"
gauges 2
T0=$(date +%s); OUT=$(mon)
has "notified" "NOTIFY Claude Code · w1" "$OUT"
has "names the session its claude parent's session file confirms" "session mutants (S1). To end it" "$OUT"
has "names pid and size" "pid 9200020 holds 27.9 GiB" "$OUT"
has "against RAM and the pressure" "at least half of the 8 GiB of RAM, under memory pressure warning" "$OUT"
has "and the command" "python3 -m pytest tests/mutants, session mutants (S1)" "$OUT"
has "and how to end it" "To end it: kill 9200020" "$OUT"
EXP=$(line "$S/kill-latch/S1" 1)
[[ "$EXP" =~ ^[0-9]+$ ]] && (( EXP >= T0 + 21600 - 5 && EXP <= T0 + 21600 + 60 )) \
  && pass "latch for S1, expiring in 6 h" || fail "latch expiry" "[$EXP] now $T0"
[[ "$(line "$S/kill-latch/S1" 2)" == "mem-monitor "* ]] && pass "latch says who wrote it" || fail "latch writer" "$(line "$S/kill-latch/S1" 2)"
has "latch carries the alert" "pid 9200020" "$(line "$S/kill-latch/S1" 3)"
eq "last alert kept for tcc-check, with the session it names" "S1" "$(line "$S/mem-monitor/last-alert" 2)"
has "and its text" "pid 9200020" "$(line "$S/mem-monitor/last-alert" 3)"
rm -f "$S/kill-latch/S1"

echo ""
echo "=== silent: a session process under half of RAM, an app, a process outside a session's tree ==="
work 3000000000; gauges 2
OUT=$(mon)
lacks "pressure warning, the session's process at 2.8 of 8 GiB: silent" "NOTIFY" "$OUT"
gauges 4
OUT=$(mon)
lacks "pressure critical, the same: silent too" "NOTIFY" "$OUT"
nolatch "and nothing latched"
work 1000000000; gauges 2
OUT=$(mon)
lacks "an app is the largest (Chrome, 1.9 GiB): silent (14 of 15 alerts on 2026-12-20)" "NOTIFY" "$OUT"
printf '%s\n' $'9200020\t1\t30000000000\tpython3\tS1\tpython3 -m pytest tests/mutants' > "$P"
OUT=$(mon)
lacks "an inherited id, no claude above it (tmux, a Bazel server): silent" "NOTIFY" "$OUT"
printf '%s\n' $'9200040\t1\t900000000\tclaude\t-\tclaude' $'9200020\t9200040\t30000000000\tpython3\tS1\tpython3 -m pytest' > "$P"
OUT=$(mon)
lacks "under a claude with no session file: silent" "NOTIFY" "$OUT"
printf '%s\n' $'9200000\t1\t900000000\tclaude\t-\tclaude' $'9200020\t9200000\t30000000000\tpython3\tS1\tpython3 -m pytest' > "$P"
OUT=$(mon)
lacks "an id other than its claude's session (S7, as after /clear): silent" "NOTIFY" "$OUT"
nolatch "and none of them latched"

echo ""
echo "=== a state write that fails every time stops neither the poll nor the alert ==="
work 30000000000; gauges 2
rm -rf "$S/session-status"; : > "$S/session-status"
OUT=$(mon)
has "session-status is a file (every status copy fails): still notified" "NOTIFY" "$OUT"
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
work 30000000000; gauges 2; rm -f "$TMP/notified" "$S/kill-latch/S1"
( ulimit -S -f 0
  bounded 30 python3 "$MM" --state "$S" --sessions "$SS" --hooks "$NH" --gauges "$G" --procs "$P" \
    --boot-id BOOT2 --dry-run --polls 3 --sleep 0.05 > "$TMP/full.log" 2>&1 )
RC=$?
has "the monitor's log cannot grow: notify.sh still called" "pid 9200020" "$(cat "$TMP/notified" 2>/dev/null)"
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
gauges 2
has "no id in any environment: the claude parent's sessions/<pid>.json" "session chain (S7)" "$(mon)"
[[ -e "$S/kill-latch/S7" ]] && pass "latch for that session" || fail "latch S7" "missing"
rm -f "$S/kill-latch/"*
printf '%s\n' $'9200030\t1\t30000000000\tGoogle Chrome\t-\tGoogle Chrome' $'9200000\t1\t900000000\tclaude\t-\tclaude' > "$P"
OUT=$(mon)
lacks "no claude above it: silent" "NOTIFY" "$OUT"
printf '%s\n' $'9200000\t1\t30000000000\tclaude\t-\tclaude --resume' > "$P"
OUT2=$(mon)
lacks "the largest is claude itself: silent (it is the session, not its work)" "NOTIFY" "$OUT2"
[[ -z "$(ls "$S/kill-latch" 2>/dev/null)" ]] && pass "neither writes a latch" || fail "no latch" "$(ls "$S/kill-latch")"

echo ""
echo "=== half of RAM or more, under pressure: SIGSTOP, an alert that stays, the latch; only under every condition ==="
sess 9200001 S9 busy "pausing" "$TMP/w9"
under9() {   # under9 PID [FOOTPRINT] [START]: PID under a zsh under S9's claude (9200001)
  printf '%s\n' $'9200001\t1\t900000000\tclaude\t-\tclaude' $'9200011\t9200001\t5000000\tzsh\t-\t/bin/zsh -c x' > "$P"
  printf '%s\t9200011\t%s\tpython3\t-\tpython3 -m pytest tests/mutants\t%s\n' "$1" "${2:-60000000000}" "${3:--}" >> "$P"
}
stub S9
under9 "$STUB"
gauges 2
OUT=$(mon)
stopped "$STUB" && pass "the session's largest process is stopped" || fail "SIGSTOP" "$(ps -o stat= -p "$STUB") $OUT"
has "named by its claude parent's session file" "session pausing (S9)" "$OUT"
has "the alert names resume" "Resume it: kill -CONT $STUB" "$OUT"
has "and end" "End it: kill $STUB." "$OUT"
has "and it stays (an alert, not a banner)" "ALERT Claude Code harness: process paused" "$OUT"
has "the latch now says paused" "Paused pid $STUB" "$(line "$S/kill-latch/S9" 3)"
unstub
echo ""
echo "=== two processes of one session: both paused, one alert names both, both stay in the list ==="
rm -f "$S/kill-latch/"* "$S/mem-monitor/last-alert"
stub S9; ONE=$STUB; stub S9; TWO=$STUB
two9() {   # two9 FOOTPRINT-OF-TWO: ONE at 60 GB, TWO beside it
  under9 "$ONE"; printf '%s\t9200011\t%s\tpython3\t-\tpython3 -m pytest tests/second\t-\n' "$TWO" "$1" >> "$P"
}
two9 50000000000; gauges 2
OUT=$(mon)
stopped "$ONE" && stopped "$TWO" && pass "both are stopped in one poll" || fail "both stopped" "$(ps -o pid=,stat= -p "$ONE,$TWO") $OUT"
eq "one alert" 1 "$(grep -c ' ALERT ' <<<"$OUT")"
has "naming both, with one command to end them" "End them: kill $ONE $TWO." "$OUT"
has "and that their output is incomplete" "its output is incomplete: discard it" "$OUT"
has "the latch names both" "kill -CONT $ONE $TWO" "$(line "$S/kill-latch/S9" 3)"
kill -CONT "$ONE" "$TWO" 2>/dev/null
rm -f "$S/mem-monitor/last-alert"
# The second crosses the line two polls after the first, and stays smaller than it.
two9 1000000000
( bounded 30 python3 "$MM" --state "$S" --sessions "$SS" --hooks hooks --gauges "$G" --procs "$P" \
    --boot-id BOOT2 --dry-run --polls 8 --sleep 0.5 > "$TMP/two.log" 2>&1 ) & MPID=$!
for _ in $(seq 40); do stopped "$ONE" && break; sleep 0.1; done
two9 50000000000 ; wait "$MPID"
stopped "$TWO" && pass "a second one, smaller than the first paused: paused too" || fail "second sibling" "$(cat "$TMP/two.log")"
has "and the new alert names both" "End them: kill $ONE $TWO." "$(cat "$TMP/two.log")"
eq "the list keeps both alerts, newest first" "2" "$(grep -c '^S9$' "$S/mem-monitor/last-alert")"
has "the newest names both" "Paused 2 processes" "$(line "$S/mem-monitor/last-alert" 3)"
has "the older is still there" "Paused pid $ONE" "$(line "$S/mem-monitor/last-alert" 6)"
eq "a list of five at most" 15 "$(python3 - "$MM" "$TMP/five" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('mm', sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
mon = m.Monitor({'state': sys.argv[2], 'boot_id': 'B'})
for i in range(8):
    mon.last_alert(i, 'S', 'alert %d' % i)
print(len(open(sys.argv[2] + '/mem-monitor/last-alert').read().splitlines()))
PY
)"
eq "a later pause closes the alert on screen; the next one stays" "closed open" "$(python3 - "$MM" "$TMP/five" <<'PY'
import importlib.util, os, subprocess, sys
spec = importlib.util.spec_from_file_location('mm', sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
mon = m.Monitor({'state': sys.argv[2], 'boot_id': 'B'})
kids = []
def alert(title, msg):
    kids.append(subprocess.Popen(['sleep', '30']))
    return kids[-1]
mon.alert = alert
mon.os.is_stopped = lambda pid: False   # not stopped yet, as a busy process may read
m.log = lambda msg: None
me = m.Proc(os.getpid(), 1, 5 << 30, ['x'], 'x', mon.os.identity(os.getpid())[2])
s = {'name': 'S', 'cwd': ''}
mon.tell('S', [me], [], s, 'half', 1)
mon.tell('S', [me], [], s, 'half', 2)
kids[0].wait(timeout=10)
sys.stdout.write('%s %s\n' % ('closed', 'open' if kids[1].poll() is None else 'shut'))
kids[1].kill()
PY
)"
# A resumed process is the user's to keep: the next alert neither names it nor offers to end it.
# The sleep before each resume lets a poll (every 0.5 s) see the process stopped.
kill -CONT "$ONE" "$TWO" 2>/dev/null; rm -f "$S/kill-latch/"*
two9 1000000000
( bounded 30 python3 "$MM" --state "$S" --sessions "$SS" --hooks hooks --gauges "$G" --procs "$P" \
    --boot-id BOOT2 --dry-run --polls 8 --sleep 0.5 > "$TMP/two.log" 2>&1 ) & MPID=$!
for _ in $(seq 40); do stopped "$ONE" && break; sleep 0.1; done
sleep 1; kill -CONT "$ONE"; two9 50000000000; wait "$MPID"
has "one resumed before the second pause: the new alert names the second alone" "End it: kill $TWO." "$(grep ' ALERT ' "$TMP/two.log" | tail -1)"
lacks "and does not name the resumed one" "$ONE" "$(grep ' ALERT ' "$TMP/two.log" | tail -1)"
stopped "$ONE" && fail "the resumed one is left running" "stopped" || pass "the resumed one is left running"
kill -CONT "$TWO" 2>/dev/null; rm -f "$S/kill-latch/"*
two9 50000000000
OUT=$(CLAUDE_MEM_MONITOR_PAUSE=off mon)
eq "pause off, two large: one notification" 1 "$(grep -c 'NOTIFY' <<<"$OUT")"
has "and the latch names both" "kill $ONE $TWO" "$(line "$S/kill-latch/S9" 3)"
# One paused, one refused (a start time that is not its own): the latch says both.
rm -f "$S/kill-latch/"*; under9 "$ONE"
printf '%s\t9200011\t50000000000\tpython3\t-\tpython3 -m pytest tests/second\t1\n' "$TWO" >> "$P"
mon >/dev/null
L=$(line "$S/kill-latch/S9" 3)
has "one paused, one not: the latch keeps how to resume the paused one" "kill -CONT $ONE" "$L"
has "and names the other" "Memory: pid $TWO" "$L"
kill -CONT "$ONE" 2>/dev/null; rm -f "$S/kill-latch/"*
# The first resumed, the second refused later: the latch names only what holds now.
rm -f "$S/kill-latch/"*
two9 1000000000
( bounded 30 python3 "$MM" --state "$S" --sessions "$SS" --hooks hooks --gauges "$G" --procs "$P" \
    --boot-id BOOT2 --dry-run --polls 8 --sleep 0.5 > "$TMP/two.log" 2>&1 ) & MPID=$!
for _ in $(seq 40); do stopped "$ONE" && break; sleep 0.1; done
sleep 1; kill -CONT "$ONE"; under9 "$ONE"
printf '%s\t9200011\t50000000000\tpython3\t-\tpython3 -m pytest tests/second\t1\n' "$TWO" >> "$P"; wait "$MPID"
L=$(line "$S/kill-latch/S9" 3)
lacks "the first resumed, then the second refused: the latch no longer offers to end the first" "$ONE" "$L"
has "and names the second" "To end it: kill $TWO" "$L"
rm -f "$S/kill-latch/"*
# Refused on one poll and paused on the next: named once.
under9 "$TWO" 50000000000 1
( bounded 30 python3 "$MM" --state "$S" --sessions "$SS" --hooks hooks --gauges "$G" --procs "$P" \
    --boot-id BOOT2 --dry-run --polls 8 --sleep 0.5 > "$TMP/two.log" 2>&1 ) & MPID=$!
for _ in $(seq 40); do [[ -e "$S/kill-latch/S9" ]] && break; sleep 0.1; done
under9 "$TWO" 50000000000; wait "$MPID"
L=$(line "$S/kill-latch/S9" 3)
[[ "$L" == "Paused pid $TWO "* && "$L" != *"Memory:"* ]] && pass "refused, then paused: the latch says paused, once" || fail "refused then paused" "$L"
kill -CONT "$TWO" 2>/dev/null; rm -f "$S/kill-latch/"*
# Two sessions in one poll: an alert and a latch each.
sess 9200005 S10 busy "other" "$TMP/w10"
under9 "$ONE"; printf '%s\n' $'9200005\t1\t900000000\tclaude\t-\tclaude' >> "$P"
printf '%s\t9200005\t50000000000\tpython3\tS10\tpython3 -m pytest tests/second\t-\n' "$TWO" >> "$P"
kill -KILL "$TWO" 2>/dev/null; STUB=""; stub S10; STWO=$STUB; sed -i.bak "s/^$TWO"$'\t'"/$STWO"$'\t'"/" "$P"
OUT=$(mon)
eq "two sessions: an alert each" 2 "$(grep -c ' ALERT ' <<<"$OUT")"
has "S9's latch names its own" "kill -CONT $ONE" "$(line "$S/kill-latch/S9" 3)"
has "S10's names its own" "kill -CONT $STWO" "$(line "$S/kill-latch/S10" 3)"
kill -KILL "$STWO" 2>/dev/null; rm -f "$SS/9200005.json"
eq "one slow to stop is still named; resumed once seen stopped, it is not; the text is kept past 600" "both one long" "$(python3 - "$MM" "$TMP/slow" <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location('mm', sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.log = lambda msg: None
mon = m.Monitor({'state': sys.argv[2], 'boot_id': 'B', 'procs': None})
said, state = [], {}
mon.alert = lambda title, msg: said.append(msg)
mon.notify = lambda msg, cwd: None
mon.os.is_stopped = lambda pid: state.get(pid, False)
mon.os.identity = lambda pid: ([], '', 1)
mon.processes = lambda: {}
s = {'name': 'S', 'cwd': ''}
a, b, c = (m.Proc(n, 1, 5 << 30, ['x' * 200], 'x', 1) for n in (9100101, 9100102, 9100103))
g = {'pressure': 2, 'memsize': 1}
mon.tell('S', [a], [], s, 'half', 1)
mon.act(g, 1); mon.tell('S', [b], [], s, 'half', 2)
first = 'both' if '-CONT 9100101 9100102' in said[-1] else said[-1]
state.update({9100101: True, 9100102: True}); mon.act(g, 3); state[9100101] = False
mon.tell('S', [], [c], dict(s, name='n' * 120), 'half' * 30, 4)
text = open(sys.argv[2] + '/kill-latch/S').read().split('\n')[2]
print(first, 'one' if '9100101' not in text else text, 'long' if len(text) > 600 and 'kill 9100103' in text else len(text))
PY
)"
eq "an episode's end forgets its alerts: a later one closes none of them" "0 0" "$(python3 - "$MM" "$TMP/five" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('mm', sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
mon = m.Monitor({'state': sys.argv[2], 'boot_id': 'B'})
mon.episode = True; mon.paused['S'] = [1]; mon.alerts['S'] = 1
mon.gauges = lambda: {'pressure': 1, 'memsize': 1}
mon.poll(0)
print(len(mon.paused), len(mon.alerts))
PY
)"
kill -KILL "$ONE" "$TWO" 2>/dev/null
rm -f "$S/kill-latch/"*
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
under9 "$STUB" 4000000000
OUT=$(mon)
running "under half of RAM (3.7 of 8 GiB): not stopped"
lacks "and not alerted" "NOTIFY" "$OUT"
under9 "$STUB" 4294967296
mon >/dev/null
stopped "$STUB" && pass "exactly half of RAM (4 GiB): stopped" || fail "half of RAM" "$(ps -o stat= -p "$STUB")"
kill -CONT "$STUB" 2>/dev/null
unstub; stub S9
under9 "$STUB"
gauges
mon >/dev/null
running "pressure normal: not stopped"
gauges 2
printf '%s\t9200099\t60000000000\tpython3\t-\tpython3 -m pytest\n' "$STUB" > "$P"
OUT=$(mon)
running "S9 in its environment, no claude above it: not stopped"
lacks "and not alerted: a process outside a session's tree (a Bazel server) is left alone" "NOTIFY" "$OUT"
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
work 30000000000; gauges 2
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
