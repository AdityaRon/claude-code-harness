#!/usr/bin/env bash
# Tests for bin/harness-checkup.py, on tests/lib/transcripts.py's corpus in a temp HOME: three
# ranked costs with n and window, no prompt text, no dollar amount, no network, nothing written,
# and the same from a flat install in ~/.claude.
set -u
PASS=0; FAIL=0
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1
fail() { echo "  FAIL: $1"; [[ -n "${2:-}" ]] && printf '    %s\n' "$2"; FAIL=$((FAIL+1)); }
command -v python3 >/dev/null || { echo "  SKIP: no python3"; echo "--- Results: 0 passed, 0 failed ---"; exit 0; }
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
REPO=$PWD
H="$TMP/home"
CANARY=CANARY-7f3a91c2

# The corpus: 46% of its cache-write tokens are ttl-gap rewrites (75k of 162k), one approved guard ask.
python3 "$REPO/tests/lib/transcripts.py" "$H/.claude/projects" --canary "$CANARY" >/dev/null
# Three more approved guard asks, held 60 s, 60 s and 30 h (left overnight). Summed they are 4.3 h a
# day and would rank second; count x median (4 x 60 s) is near nothing.
python3 - "$H/.claude/projects/proj2/s2.jsonl" "$REPO/tests/lib" <<'PY'
import datetime as dt, sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
now = dt.datetime.now(dt.timezone.utc)
rows = []
for i, held in enumerate([60, 60, 30 * 3600]):
    t = now - dt.timedelta(hours=40) + dt.timedelta(hours=i)
    uid = f'toolu_h{i}'
    rows += [T.asst(t, f'h{i}', content=[T.tool_use(uid, 'Bash', {'command': 'curl -s https://example.invalid/'})]),
             T.hook(t, uid, '~/.claude/hooks/network-guard.sh', 100, decision='ask', reason='network-guard: outside the allowlist.'),
             T.tool_result(t + dt.timedelta(seconds=held), uid)]
T.write(sys.argv[1], [{**r, 'sessionId': 's2', 'sessionKind': 'interactive'} for r in rows])
PY
# bash-guards' timing log: interpreter-guard at 1.5 s on every call, p95 1,500 ms.
mkdir -p "$H/.claude/logs" "$H/.claude/jobs/0a1b2c3d"
AT=$(( $(date +%s) - 3600 ))
for i in 1 2 3 4 5 6 7 8 9 10; do
  printf 'toolu_t%s\tBash\tgit-guard=0.020:0:allow\tinterpreter-guard=1.500:0:allow\tat=%s\n' "$i" "$AT"
done > "$H/.claude/logs/guard-timing.log"
echo '{}' > "$H/.claude/jobs/0a1b2c3d/state.json"
# A memory store: a 150-line index (75% of 200), and a GitHub claim nothing may look up.
M="$H/.claude/projects/-work-proj/memory"; mkdir -p "$M"
{ echo "- [Fix](fix.md) — the fix"; for i in $(seq 2 150); do echo "- line $i"; done; } > "$M/MEMORY.md"
printf -- '---\nname: fix\ndescription: d\nmetadata:\n  type: project\n---\nverify:\n  - gh acme/api#1 merged\n\nLanded.\n' > "$M/fix.md"

# A schedule (a launchd agent file, as HARNESS_SCHEDULER=launchd reads it) and a stamp measured now:
# the baseline, in which neither finding is reported.
export HARNESS_SCHEDULER=launchd
PLIST="$H/Library/LaunchAgents/com.claude-code-harness.update.plist"
mkdir -p "${PLIST%/*}" "$H/.claude/state"; : > "$PLIST"
stamp() { printf 'jobs_bytes=1\nmeasured=%s\n' "$1" > "$H/.claude/state/disk-usage"; }
stamp "$(date +%s)"

# Every network client on PATH logs and fails; git logs its subcommand and runs.
STUB="$TMP/stub"; LOG="$TMP/net.log"; mkdir -p "$STUB"; : > "$LOG"
for c in gh curl wget claude ssh nc; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\nexit 1\n' "$c" "$LOG" > "$STUB/$c"; chmod +x "$STUB/$c"
done
GIT=$(command -v git)
printf '#!/usr/bin/env bash\necho "git $*" >> "%s.git"\nexec "%s" "$@"\n' "$LOG" "$GIT" > "$STUB/git"; chmod +x "$STUB/git"

check() {  # check SCRIPT: run it as this HOME would, with the stubs first on PATH
  OUT=$(HOME="$H" PATH="$STUB:$PATH" CLAUDE_GUARD_TIMING_LOG="" python3 "$1" 2>"$TMP/err"); RC=$?
  ERR=$(cat "$TMP/err")
  JSON=$(HOME="$H" PATH="$STUB:$PATH" CLAUDE_GUARD_TIMING_LOG="" python3 "$1" --json 2>/dev/null)
}
has() { [[ "$OUT" == *"$1"* ]] && pass "$2" || fail "$2" "wanted: $1"$'\n'"$OUT"; }
# Python's own bytecode cache for a fresh HOME (macOS's python3 keeps it there) is not the checkup's.
snapshot() { (cd "$H" && find . -type f ! -path './Library/Caches/*' | LC_ALL=C sort); }

suite() {  # suite WHERE SCRIPT
  local before; before=$(snapshot)
  check "$2"
  [[ $RC -eq 0 ]] && pass "$1: exit 0" || fail "$1: exit $RC" "$OUT"
  local lines; lines=$(printf '%s\n' "$OUT" | grep -E '^[123]\. ')
  [[ "$(printf '%s\n' "$lines" | grep -cE '^[123]\. [^:]+: [0-9][0-9,.]*[ %].*, [0-9]+\.[0-9]x the line of [0-9]')" == 3 ]] \
    && pass "$1: three costs, each a number and a multiple of its line" || fail "$1: three costs with numbers" "$OUT"
  [[ "$(printf '%s\n' "$OUT" | grep -cE '^   n = [0-9][0-9,]* .*; (last 7 days, [0-9-]+ to [0-9-]+|now);')" == 3 ]] \
    && pass "$1: each with its n and its window" || fail "$1: n and window" "$OUT"
  has '1. cache rewrites after a lapsed TTL: 46% of cache-write tokens, 4.6x the line of 10%' "$1: ranked first, the ttl-gap share"
  has '2. slowest Bash guard, p95 per call: 1,500 ms, 1.5x' "$1: then the guard p95 from the timing log"
  has '3. the largest memory index: 75% of its load limit, 0.8x' "$1: then the memory index"
  local below; below=$(printf '%s\n' "$OUT" | grep '^Below these: ')
  [[ "$below" == *'calls held by prompts that were then approved, count x median hold 0.01x'* && "$below" == *'job folders on disk 0.00x'* ]] \
    && pass "$1: the other two are named below the three" || fail "$1: below the three" "$OUT"
  [[ "$OUT$JSON" != *"$CANARY"* ]] && pass "$1: no prompt text, text or --json" || fail "$1: prompt text printed" "$OUT"
  [[ "$OUT$JSON" != *'$'* && "$OUT$JSON" != *USD* ]] && pass "$1: no dollar amount" || fail "$1: a dollar amount" "$OUT"
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); x=[c["x"] for c in d["costs"]]
assert len(x) == 5 and x == sorted(x, reverse=True) and not d["errors"]' "$JSON" 2>/dev/null \
    && pass "$1: --json has all five costs, ranked" || fail "$1: --json" "$JSON"
  [[ "$(printf '%s\n' "$ERR" | grep -cE '^(spend-report|permission-friction|hook-latency|disk-space) [0-9]+ s$')" == 4 \
    && "$(printf '%s\n' "$ERR" | wc -l | tr -d ' ')" == 4 ]] \
    && pass "$1: stderr has one progress line per step, name and seconds" || fail "$1: progress lines" "$ERR"
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); s=d["steps"]
assert [x["name"] for x in s]==["spend-report","permission-friction","hook-latency","disk-space"]
assert all(isinstance(x["seconds"],(int,float)) and x["seconds"]>=0 for x in s)' "$JSON" 2>/dev/null \
    && pass "$1: stdout --json parses, with seconds per step" || fail "$1: --json steps" "$JSON"
  ! grep -qE '^[a-z-]+ [0-9]+ s$' <<<"$OUT$JSON" && pass "$1: no progress line on stdout" || fail "$1: progress on stdout" "$OUT"
  [[ ! -s "$LOG" ]] && pass "$1: no gh, curl, wget, claude, ssh or nc ran" || fail "$1: a network client ran" "$(cat "$LOG")"
  ! grep -qE '^git (fetch|clone|pull|push|ls-remote|remote)' "$LOG.git" 2>/dev/null \
    && pass "$1: git never reached a remote" || fail "$1: git reached a remote" "$(cat "$LOG.git")"
  [[ "$(snapshot)" == "$before" ]] && pass "$1: wrote nothing under HOME" || fail "$1: wrote under HOME" "$(diff <(echo "$before") <(snapshot))"
}

echo "=== from the clone ==="
suite clone "$REPO/bin/harness-checkup.py"
has 'each MEMORY.md, read here; its findings: bash ~/.claude/memory-verify.sh --offline' \
  "the memory line is read in place and points at memory-verify for findings"

echo ""
echo "=== installed flat in ~/.claude, as install.sh does ==="
for f in "$REPO"/bin/*; do [[ -f "$f" ]] && cp "$f" "$H/.claude/"; done
mkdir -p "$H/.claude/hooks/lib"; cp "$REPO/hooks/lib/memory-limits.sh" "$H/.claude/hooks/lib/"
# memory-verify took 214 of a 240 s checkup on the work machine (2026-11-23): the checkup must not run it.
printf '#!/usr/bin/env bash\n: > "%s"\n' "$TMP/memory-verify-ran" > "$H/.claude/memory-verify.sh"
suite installed "$H/.claude/harness-checkup.py"
[[ ! -e "$TMP/memory-verify-ran" ]] && pass "installed: memory-verify.sh did not run" || fail "installed: memory-verify.sh ran"

echo ""
echo "=== a tool that fails, or finds nothing, is named, and the rest still rank ==="
mv "$H/.claude/spend-report.py" "$H/.claude/spend-report.off"
mv "$H/.claude/logs/guard-timing.log" "$H/.claude/logs/guard-timing.off"
check "$H/.claude/harness-checkup.py"
has 'Not measured: spend-report exited 2.' "the failed tool is named with its exit status"
has 'Not measured: hook-latency: nothing to measure in the window.' "no timing log: the guard cost is named as not measured"
has '1. the largest memory index' "the others still rank"
[[ $RC -eq 0 && "$OUT$ERR" != *Traceback* ]] && pass "and the checkup still exits 0" || fail "failed tool" "$OUT"
# A step past its timeout says so, with how much it had printed, so a stall reads apart from slowness.
OUT=$(python3 - "$REPO/bin/harness-checkup.py" <<'PY' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location('hc', sys.argv[1]); m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m); m.TIMEOUT = 1
print(m.run('slow-tool', ['bash', '-c', 'printf "%s" "{\\"partial\\":"; exec sleep 5'])[1])
PY
)
[[ "$OUT" == 'slow-tool timed out after 1 s, 11 bytes of output' ]] && pass "a step past its timeout is named with its partial byte count" \
  || fail "timeout wording" "$OUT"
# The memory line is read in place, not by a tool: a bad limit is named the same way.
OUT=$(HOME="$H" PATH="$STUB:$PATH" CLAUDE_GUARD_TIMING_LOG="" MEMORY_INDEX_MAX_LINES=abc python3 "$H/.claude/harness-checkup.py" 2>&1); RC=$?
has 'Not measured: memory: the indexes could not be measured (ValueError).' "a bad memory limit is named as not measured"
[[ $RC -eq 0 && "$OUT" != *Traceback* ]] && pass "and the checkup still exits 0" || fail "bad memory limit" "$OUT"

echo ""
echo "=== the schedule and the disk stamp ==="
cp "$REPO/bin/harness-update.sh" "$H/.claude/"
check "$H/.claude/harness-checkup.py"
[[ "$OUT" != *'Finding:'* && "$OUT" != *'Not measured: schedule'* ]] \
  && pass "a schedule and a fresh stamp: neither is reported" || fail "baseline findings" "$OUT"
rm "$PLIST"
check "$H/.claude/harness-checkup.py"
has 'Finding: no daily update is scheduled' "no schedule is reported"
has '~/.claude/harness-update.sh --schedule schedules it' "and names the command"
python3 -c 'import json,sys; assert len(json.loads(sys.argv[1])["findings"]) == 1' "$JSON" 2>/dev/null \
  && pass "--json carries it as one finding" || fail "--json findings" "$JSON"
: > "$PLIST"; stamp $(( $(date +%s) - 3 * 86400 ))
check "$H/.claude/harness-checkup.py"
has 'Finding: the disk stamp is 3.0 days old' "a stamp 3 days old is reported with its age"
has 'notices are silent until a fresh stamp' "and says the notices are silent"
stamp $(( $(date +%s) - 86400 )); check "$H/.claude/harness-checkup.py"
[[ "$OUT" != *'Finding:'* ]] && pass "a stamp 1 day old is not reported" || fail "a 1-day stamp" "$OUT"

echo "=== a fresh disk stamp, measured whole, stands in for disk-space ==="
full() {  # full PARTIAL MEASURED [omit KEY] [JOBS_DIR] [PROJECTS_DIR]
  printf 'jobs_bytes=2500000000\njobs_count=3\ntranscripts_big=2\ntranscript_mb=25\npartial=%s\nmeasured=%s\njobs_dir=%s\nprojects_dir=%s\n' \
    "$1" "$2" "${4:-$H/.claude/jobs}" "${5:-$H/.claude/projects}" | grep -v "^${3:-none}=" > "$H/.claude/state/disk-usage"
}
jobs_from() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); c=[x for x in d["costs"] if x["key"]=="jobs"][0]; s=[x for x in d["steps"] if x["name"]=="disk-space"][0]
print(json.dumps([round(c["value"], 2), c["n"], c["window"], c["source"], c["detail"], s["seconds"], s.get("from")]))' "$JSON" 2>&1; }
full 0 $(( $(date +%s) - 7200 )); check "$H/.claude/harness-checkup.py"
[[ "$(jobs_from)" == '[2.5, "3 folders", "the disk stamp, measured 2 h ago", "disk stamp (disk-space.py stamp)", "2 transcripts at or over 25 MB", 0.0, "the disk stamp"]' \
   && "$(printf '%s\n' "$ERR" | grep -c '^disk-space 0 s$')" == 1 ]] \
  && pass "a stamp 2 h old: the job folders' cost from it, its age as the window; disk-space not run" || fail "fresh stamp" "$(jobs_from) $ERR"
T0=$(date +%s)
for c in "partial=1:1 $((T0 - 7200))" "3 days old:0 $((T0 - 3 * 86400))" "an hour ahead:0 $((T0 + 3600))" \
         "no partial line:0 $((T0 - 7200)) partial" "another jobs folder:0 $((T0 - 7200)) none $TMP/other-jobs" \
         "no projects_dir:0 $((T0 - 7200)) projects_dir" "another projects folder:0 $((T0 - 7200)) none $H/.claude/jobs $TMP/other-projects"; do
  # shellcheck disable=SC2086
  full ${c#*:}; check "$H/.claude/harness-checkup.py"
  [[ "$(jobs_from)" == *'"disk-space.py report"'* && "$(jobs_from)" != *'the disk stamp'* ]] \
    && pass "a stamp with ${c%%:*}: disk-space runs" || fail "stamp not reused: ${c%%:*}" "$(jobs_from)"
done
for k in measured jobs_bytes jobs_count transcripts_big transcript_mb jobs_dir; do
  full 0 $((T0 - 7200)) "$k"; check "$H/.claude/harness-checkup.py"
  [[ "$(jobs_from)" == *'"disk-space.py report"'* ]] && pass "a stamp with no $k: disk-space runs" || fail "no $k" "$(jobs_from)"
done
full 0 $((T0 - 720)); check "$H/.claude/harness-checkup.py"
[[ "$(jobs_from)" == *'"the disk stamp, measured 12 min ago"'* ]] && pass "a stamp under an hour old gives its age in minutes" || fail "minutes" "$(jobs_from)"
stamp "$(date +%s)"

echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit "$FAIL"
