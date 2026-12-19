#!/usr/bin/env bash
# Tests for bin/mem-monitor.py on fixtures: gauge values (--gauges), a process
# table (--procs), session files and state in a temp folder, notifications in dry
# run. The only processes it signals are python sleep stubs this suite starts;
# nothing here makes memory pressure. Each run is under a time limit.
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
printf '%s\n' \
  $'9200000\t1\t900000000\tclaude\t-\tclaude' \
  $'9200010\t9200000\t5000000\tzsh\tS1\t/bin/zsh -c x' \
  $'9200020\t9200010\t30000000000\tpython3\t-\tpython3 -m pytest tests/mutants' \
  $'9200030\t1\t2000000000\tGoogle Chrome\t-\tGoogle Chrome' > "$P"
gauges 5
lacks "at 5%, pressure normal: silent" "NOTIFY" "$(mon)"
[[ -e "$S/kill-latch/S1" ]] && fail "no latch below the threshold" "written" || pass "no latch below the threshold"
gauges 12
T0=$(date +%s); OUT=$(mon)
has "notified" "NOTIFY Claude Code · w1" "$OUT"
has "names the session from its environment" "session mutants (S1)" "$OUT"
has "names pid, size and command" "pid 9200020, 27.9 GiB, python3 -m pytest tests/mutants" "$OUT"
has "and how to end it" "To end it: kill 9200020" "$OUT"
has "and the compressor" "holds 12% of its limit" "$OUT"
EXP=$(line "$S/kill-latch/S1" 1)
[[ "$EXP" =~ ^[0-9]+$ ]] && (( EXP >= T0 + 21600 - 5 && EXP <= T0 + 21600 + 60 )) \
  && pass "latch for S1, expiring in 6 h" || fail "latch expiry" "[$EXP] now $T0"
[[ "$(line "$S/kill-latch/S1" 2)" == "mem-monitor "* ]] && pass "latch says who wrote it" || fail "latch writer" "$(line "$S/kill-latch/S1" 2)"
has "latch carries the alert" "pid 9200020" "$(line "$S/kill-latch/S1" 3)"
has "last alert kept for tcc-check" "pid 9200020" "$(line "$S/mem-monitor/last-alert" 2)"
rm -f "$S/kill-latch/S1"
gauges 3 2
has "pressure warning at 3%: alerts too" "pressure warning" "$(mon)"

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
stub S9
printf '%s\t9200010\t60000000000\tpython3\t-\tpython3 -m pytest tests/mutants\n' "$STUB" > "$P"
gauges 45
OUT=$(mon)
stopped "$STUB" && pass "the session's largest process is stopped" || fail "SIGSTOP" "$(ps -o stat= -p "$STUB") $OUT"
has "read its session from its real environment" "(S9)" "$OUT"
has "the alert names resume" "Resume it: kill -CONT $STUB" "$OUT"
has "and end" "End it: kill $STUB." "$OUT"
has "and it stays (an alert, not a banner)" "ALERT Claude Code harness: process paused" "$OUT"
has "the latch now says paused" "Paused pid $STUB" "$(line "$S/kill-latch/S9" 3)"
unstub
stub S9
printf '%s\t9200010\t60000000000\tpython3\t-\tpython3 -m pytest\n' "$STUB" > "$P"
OUT=$(CLAUDE_MEM_MONITOR_PAUSE=off mon)
stopped "$STUB" && fail "CLAUDE_MEM_MONITOR_PAUSE=off: not stopped" "stopped" || pass "CLAUDE_MEM_MONITOR_PAUSE=off: not stopped"
has "and it still alerts" "NOTIFY" "$OUT"
printf '{"env":{"CLAUDE_MEM_MONITOR_PAUSE":"off"}}' > "$HOME/.claude/settings.json"
mon >/dev/null
stopped "$STUB" && fail "settings.json env off: not stopped" "stopped" || pass "settings.json env off: not stopped (launchd passes no settings env)"
rm -f "$HOME/.claude/settings.json"
printf '%s\t9200010\t40000000000\tpython3\t-\tpython3 -m pytest\n' "$STUB" > "$P"
mon >/dev/null
stopped "$STUB" && fail "under half of the compressed total: not stopped" "stopped" || pass "under half of the compressed total: not stopped"
printf '%s\t9200010\t60000000000\tpython3\tS9\tpython3 -m pytest\n' "$STUB" > "$P"
gauges 39
mon >/dev/null
stopped "$STUB" && fail "at 39%: not stopped" "stopped" || pass "at 39%: not stopped"
gauges 45
printf '%s\t9200099\t60000000000\tpython3\t-\tpython3 -m pytest\n' "$STUB" > "$P"
unstub; stub ""   # no session id in its environment, no parent: not attributed
printf '%s\t9200099\t60000000000\tpython3\t-\tpython3 -m pytest\n' "$STUB" > "$P"
mon >/dev/null
stopped "$STUB" && fail "no session: not stopped" "stopped" || pass "a process in no session: not stopped"
unstub

echo ""
echo "=== never a claude process: the OS's own name for it decides, whatever the table says ==="
stub S9 claude
if [[ "$(ps -o command= -p "$STUB" 2>/dev/null)" == "claude 120"* ]]; then
  printf '%s\t9200010\t60000000000\tpython3\tS9\tpython3 -m pytest\n' "$STUB" > "$P"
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
  OUT=$(bounded 60 python3 "$MM" --bench 2>&1)
  has "--bench reads the compressor in-process" "one sysctlbyname read:" "$OUT"
  has "and scans processes" "one scan:" "$OUT"
else
  OUT=$(bounded 10 python3 "$MM" --state "$S" 2>&1); RC=$?
  [[ $RC == 2 && "$OUT" == *"macOS only"* ]] && pass "Linux without fixtures: exit 2, macOS only" || fail "Linux run" "rc=$RC $OUT"
fi

echo ""
results
