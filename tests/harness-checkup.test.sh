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
assert len(x) == 7 and x == sorted(x, reverse=True) and not d["errors"]' "$JSON" 2>/dev/null \
    && pass "$1: --json has all seven costs, ranked" || fail "$1: --json" "$JSON"
  python3 -c 'import json,sys; c={x["key"]: x for x in json.loads(sys.argv[1])["costs"]}
a, s = c["advisor"], c["subagents"]
assert (a["line"], a["unit"], s["line"]) == (20.0, "% of spend", 50.0), (a, s)
assert a["n"].endswith(" advisor calls in " + a["n"].split(" in ")[1]) and "fresh tokens a call" in a["detail"] or a["detail"] == "no advisor call", a
assert "includes its advisor" in s["detail"] and s["n"].endswith(" subagents"), s' "$JSON" 2>&1 \
    && pass "$1: the advisor and subagents shares, each against its set line" || fail "$1: advisor and subagents" "$JSON"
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
has 'Week over week: no earlier week (0 snapshots in ~/.claude/state/spend-weeks; harness-update.sh writes the last two closed weeks on its scheduled runs).' \
  "no weekly snapshot: no earlier week, not a change of 0"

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
full 0 $(($(date +%s) - 720)); check "$H/.claude/harness-checkup.py"
[[ "$(jobs_from)" == *'"the disk stamp, measured 12 min ago"'* ]] && pass "a stamp under an hour old gives its age in minutes" || fail "minutes" "$(jobs_from)"
stamp "$(date +%s)"

echo ""
echo "=== the advisor and subagents shares, from spend-report's JSON ==="
OUT=$(HOME="$H" python3 - "$REPO/bin/harness-checkup.py" <<'PY' 2>&1
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location('hc', sys.argv[1]); m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
one = lambda v: {'input': v, 'output': 0.0, 'read': 0.0, 'write': 0.0}
g = {'written': 1000, 'ttl-gap': {'calls': 1, 'tokens': 100}, 'compaction': {'calls': 0, 'tokens': 0}, 'other': {'calls': 0, 'tokens': 0}}
d = {'total': one(200.0), 'advisor': one(50.0), 'away': one(10.0), 'subagent_total': one(120.0), 'calls': 40,
     'advisor_calls': 4, 'advisor_fresh_tokens': 600_000, 'subagents': {'a': {}, 'b': {}, 'c': {}},
     'advisor_by': {'main': {'calls': 1, 'fresh_tokens': 240_000, 'cost': one(20.0)},
                    'subagents': {'calls': 3, 'fresh_tokens': 360_000, 'cost': one(30.0)}},
     'rewrite_causes': {'main': g, 'subagents': g}}
c = {x['key']: x for x in m.spend_costs(d, 'w', [])}
print(json.dumps([round(c['advisor']['value'], 1), c['advisor']['n'], c['advisor']['detail'], round(c['subagents']['value'], 1), c['subagents']['n']]))
z = dict(d, total=one(0.0), advisor=one(0.0), subagent_total=one(0.0))
e = []; print([x['key'] for x in m.spend_costs(z, 'w', e)], e)
e = []; u = {x['key']: x for x in m.spend_costs(dict(z, unpriced={'claude-x': 5}), 'w', e)}; print(sorted(u), e)
e = []; u = {x['key']: x for x in m.spend_costs(dict(d, unpriced={'claude-x': 3, 'claude-y': 1}), 'w', e)}
print(u['advisor']['detail'], '|', u['subagents']['detail'], '|', e)
r = {'generated': 'x', 'costs': [], 'findings': [], 'errors': e, 'weeks': {'lines': [], 'notes': []}}
print([l for l in m.text(r).splitlines() if 'unpriced' in l])
for k in ('total', 'advisor', 'subagent_total'):
    e = []; print(k, [x['key'] for x in m.spend_costs(dict(d, **{k: None}), 'w', e)], e)
e = []; print('inf', [x['key'] for x in m.spend_costs(dict(d, advisor_calls=float('inf')), 'w', e)], e)
for k in ('total', 'advisor', 'subagent_total'):
    e = []; print(k, 'inf', [x['key'] for x in m.spend_costs(dict(d, **{k: {'claude-x': float('inf')}}), 'w', e)], e)
by = d['advisor_by']
e = []; print([x['key'] for x in m.spend_costs(dict(d, advisor_by=dict(by, main=dict(by['main'], cost=one(float('inf'))))), 'w', e)], e)
none = {'calls': 0, 'fresh_tokens': 0, 'cost': one(0.0)}
print(m.spend_costs(dict(d, advisor_by=dict(by, subagents=none)), 'w', [])[1]['detail'])
r = {'generated': 'x', 'costs': [c['advisor'], c['subagents']], 'findings': [], 'errors': [], 'weeks': {'lines': [], 'notes': []}}
print([l for l in m.text(r).splitlines() if l.startswith('Only')])
PY
)
WANT='[25.0, "4 advisor calls in 40 calls", "150,000 fresh tokens a call (input and cache writes); called from main sessions 10% of spend (1 calls, 240,000 each), subagents 15% of spend (3 calls, 120,000 each)", 60.0, "3 subagents"]
['"'"'ttl-gap'"'"'] ['"'"'spend-report: no priced spend in the window, so the advisor and subagents shares were not measured'"'"']
['"'"'ttl-gap'"'"'] ['"'"'spend-report: no priced spend in the window, so the advisor and subagents shares were not measured (5 unpriced calls, as spend-report counts them, are left out of every total)'"'"']
150,000 fresh tokens a call (input and cache writes); called from main sessions 10% of spend (1 calls, 240,000 each), subagents 15% of spend (3 calls, 120,000 each) | a subagent'"'"'s cost includes its advisor'"'"'s, so the two shares overlap | ['"'"'spend-report: the advisor and subagents shares are of priced spend only (4 unpriced calls, as spend-report counts them, are left out of every total)'"'"']
['"'"'Not measured: spend-report: the advisor and subagents shares are of priced spend only (4 unpriced calls, as spend-report counts them, are left out of every total).'"'"']
total ['"'"'ttl-gap'"'"'] ['"'"'spend-report: the advisor and subagents shares, its JSON is not the shape this reads (AttributeError)'"'"']
advisor ['"'"'ttl-gap'"'"'] ['"'"'spend-report: the advisor and subagents shares, its JSON is not the shape this reads (AttributeError)'"'"']
subagent_total ['"'"'ttl-gap'"'"'] ['"'"'spend-report: the advisor and subagents shares, its JSON is not the shape this reads (AttributeError)'"'"']
inf ['"'"'ttl-gap'"'"'] ['"'"'spend-report: the advisor and subagents shares, its JSON is not the shape this reads (OverflowError)'"'"']
total inf ['"'"'ttl-gap'"'"'] ['"'"'spend-report: the advisor and subagents shares, its JSON is not the shape this reads (OverflowError)'"'"']
advisor inf ['"'"'ttl-gap'"'"'] ['"'"'spend-report: the advisor and subagents shares, its JSON is not the shape this reads (OverflowError)'"'"']
subagent_total inf ['"'"'ttl-gap'"'"'] ['"'"'spend-report: the advisor and subagents shares, its JSON is not the shape this reads (OverflowError)'"'"']
['"'"'ttl-gap'"'"'] ['"'"'spend-report: the advisor and subagents shares, its JSON is not the shape this reads (OverflowError)'"'"']
150,000 fresh tokens a call (input and cache writes); called from main sessions 10% of spend (1 calls, 240,000 each), subagents 0% of spend
['"'"'Only 2 of 7 costs could be measured.'"'"']'
[[ "$OUT" == "$WANT" ]] && pass "advisor 25% and subagents 60% of spend, fresh tokens per call, and both by caller; no priced spend, a null field, an infinite count or sum: only the ttl-gap cost, said; unpriced calls named on a line printed at any rank; only 2 of 7" \
  || fail "spend costs" "$(diff <(echo "$WANT") <(echo "$OUT"))"

echo "=== week over week, from spend-report's weekly snapshots ==="
W="$H/.claude/state/spend-weeks"
put_weeks() {  # put_weeks NAME=FIXTURE ...: replace the snapshots with these
  rm -rf "$W"; python3 - "$W" "$@" <<'PY'
import json, os, sys
d = sys.argv[1]; os.makedirs(d)
def snap(total, adv, away, sub, gap, cold, bursts, priced='2026-11-03', unpriced=None, written=1000):
    one = lambda v: {'input': v, 'output': 0.0, 'read': 0.0, 'write': 0.0}
    group = lambda t: {'written': written, 'ttl-gap': {'calls': 1, 'tokens': t},
                       'compaction': {'calls': 0, 'tokens': 0}, 'other': {'calls': 0, 'tokens': 0}}
    return {'total': dict(zip(('input', 'output', 'read', 'write'), total)), 'advisor': one(adv), 'away': one(away),
            'subagent_total': one(sub), 'rewrite_causes': {'main': group(gap[0]), 'subagents': group(gap[1])},
            'turns_ttl_gap_first': cold, 'restarts': {'bursts': {'count': bursts}}, 'priced': priced,
            'unpriced': unpriced or {}}
F = {
    # 50 spent; a wrong-week read shows here.
    'w48': snap((10.0, 10.0, 10.0, 20.0), 5.0, 5.0, 5.0, (100, 100), 1, 0),
    # 100 spent: writes 40%, advisor 10%, away 20%, subagents 30%, ttl-gap 500 of 2,000 tokens (25%).
    'w49': snap((10.0, 20.0, 30.0, 40.0), 10.0, 20.0, 30.0, (200, 300), 5, 2),
    # 110 spent (+10%): writes 50 (45.5%), advisor 20%, away 30%, subagents 40%, ttl-gap 50%.
    'w50': snap((10.0, 20.0, 30.0, 50.0), 22.0, 33.0, 44.0, (500, 500), 8, 1),
    'zero': snap((0.0, 0.0, 0.0, 0.0), 0.0, 0.0, 0.0, (0, 0), 0, 0, written=0),
    'oldprices': snap((10.0, 20.0, 30.0, 40.0), 10.0, 20.0, 30.0, (200, 300), 5, 2, priced='2026-10-01', unpriced={'claude-x': 3}),
}
F['unpriced'] = {**F['w50'], 'unpriced': {'claude-x': 407}}
F['othertable'] = {**F['w49'], 'priced': '2026-10-01'}
F['old-shape'] = {k: v for k, v in F['w49'].items() if k != 'subagent_total'}
F['no-total'] = {k: v for k, v in F['w49'].items() if k != 'total'}
F['v2'] = {**F['w49'], 'version': 2}
F['nowrites'] = snap((10.0, 20.0, 30.0, 50.0), 22.0, 33.0, 44.0, (0, 0), 8, 1, written=0)
F['nullcount'] = {**F['w50'], 'turns_ttl_gap_first': None}
F['badunpriced'] = {**F['w49'], 'unpriced': ['claude-x']}
F['strunpriced'] = {**F['w49'], 'unpriced': {'claude-x': 'three'}}
for arg in sys.argv[2:]:
    name, fx = arg.split('=')
    json.dump({'week': name, **F[fx]}, open(os.path.join(d, name + '.json'), 'w'))
PY
}
wow() {  # the checkup's week-over-week text, from the module, with the schedule state $1 (0 or 1)
  OUT=$(HOME="$H" python3 - "$REPO/bin/harness-checkup.py" "${1:-0}" <<'PY' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location('hc', sys.argv[1]); m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
r = {'generated': 'x', 'costs': [], 'findings': [], 'errors': [], 'weeks': m.weeks(m.WEEKS, int(sys.argv[2]))}
print('\n'.join(l for l in m.text(r).splitlines() if l.startswith(('Week', '   '))))
PY
)
}
WANT='Week over week, from spend-report'"'"'s weekly snapshots: 2026-W50 against 2026-W49.
   spend: +10.0% on the week before
   cache writes: 45% of spend (+5.5 points)
   ttl-gap rewrites: 50% of cache-write tokens (+25.0 points)
   spent away: 30% of spend (+10.0 points)
   advisor: 20% of spend (+10.0 points)
   subagents: 40% of spend (+10.0 points)
   turns whose first call was a ttl-gap rewrite: 8 (+3)
   restart bursts: 1 (-1)'
put_weeks 2026-W49=w49 2026-W50=w50; wow
[[ "$OUT" == "$WANT" ]] && pass "two weeks: each line's share and its change, in points; spend as a percent change" \
  || fail "two weeks" "$(diff <(echo "$WANT") <(echo "$OUT"))"
put_weeks 2026-W48=w48 2026-W49=w49 2026-W50=w50; wow
[[ "$OUT" == "$WANT" ]] && pass "three weeks: the newest against the week before it, not the oldest" \
  || fail "three weeks" "$(diff <(echo "$WANT") <(echo "$OUT"))"
put_weeks 2026-W48=w48 2026-W50=w50; wow
[[ "$OUT" == 'Week over week: no earlier week (2 snapshots in ~/.claude/state/spend-weeks, none for 2026-W49; harness-update.sh writes the last two closed weeks on its scheduled runs).' ]] \
  && pass "the week before missing: no earlier week, never the next-newest file" || fail "missing week" "$OUT"
put_weeks 2026-W53=w49 2027-W01=w50; wow
[[ "$OUT" == *'2027-W01 against 2026-W53.'*'spend: +10.0% on the week before'* ]] && pass "across an ISO year: 2027-W01 against 2026-W53" \
  || fail "ISO year" "$OUT"
put_weeks 2026-W50=w50; wow 1
[[ "$OUT" == 'Week over week: no earlier week (1 snapshot in ~/.claude/state/spend-weeks, none for 2026-W49; no daily update is scheduled, so none are written).' ]] \
  && pass "one snapshot and no schedule: no earlier week, and why none are written" || fail "one week, no schedule" "$OUT"
put_weeks 2026-W49=zero 2026-W50=w50; wow
[[ "$OUT" == *'   spend: n/a: no spend the week before'* && "$OUT" == *'   cache writes: 45% of spend (n/a: no spend the week before)'* \
   && "$OUT" == *'   restart bursts: 1 (+1)'* && "$OUT" != *inf* && "$OUT" != *nan* ]] \
  && pass "a week with no spend before: n/a, not 0 and not inf" || fail "zero week" "$OUT"
put_weeks 2026-W49=othertable 2026-W50=w50; wow
[[ "$OUT" == *'   spend: +10.0% on the week before'*'Week over week: the two weeks were priced at different tables (2026-10-01 and 2026-11-03), so the spend change mixes them.'* ]] \
  && pass "a price-table change is named, and what it does to the spend change" || fail "price table" "$OUT"
put_weeks 2026-W49=oldprices 2026-W50=w50; wow
[[ "$OUT" == *'Week over week: the two weeks were priced at different tables (2026-10-01 and 2026-11-03).'* \
   && "$OUT" == *'Week over week: 2026-W49 has 3 unpriced calls, left out of its totals.'* ]] \
  && pass "a price-table change and unpriced calls are named" || fail "priced notes" "$OUT"
NA='n/a: unpriced calls in 2026-W49'
[[ "$(grep '^   ' <<< "$OUT")" == "   spend: $NA
   cache writes: 45% of spend ($NA)
   ttl-gap rewrites: 50% of cache-write tokens (+25.0 points)
   spent away: 30% of spend ($NA)
   advisor: 20% of spend ($NA)
   subagents: 40% of spend ($NA)
   turns whose first call was a ttl-gap rewrite: 8 (+3)
   restart bursts: 1 (-1)" ]] \
  && pass "unpriced calls the week before: no change drawn from its spend; tokens and counts still compare" || fail "unpriced before" "$OUT"
put_weeks 2026-W49=w49 2026-W50=unpriced; wow; NA='n/a: unpriced calls in 2026-W50'
[[ "$(grep '^   ' <<< "$OUT")" == "   spend: $NA
   cache writes: $NA
   ttl-gap rewrites: 50% of cache-write tokens (+25.0 points)
   spent away: $NA
   advisor: $NA
   subagents: $NA
   turns whose first call was a ttl-gap rewrite: 8 (+3)
   restart bursts: 1 (-1)" ]] \
  && pass "unpriced calls in the newest week: no share of its spend either" || fail "unpriced newest" "$OUT"
put_weeks 2026-W49=oldprices 2026-W50=unpriced; wow
NA='n/a: unpriced calls in 2026-W49 and 2026-W50'
[[ "$(grep '^   ' <<< "$OUT" | grep -v 'ttl-gap\|bursts')" == "   spend: $NA
   cache writes: $NA
   spent away: $NA
   advisor: $NA
   subagents: $NA" ]] && pass "both weeks named when both have them" || fail "unpriced both" "$OUT"
put_weeks 2026-W49=oldprices 2026-W50=zero; wow
[[ "$OUT" == *'   spend: n/a: unpriced calls in 2026-W49'* && "$OUT" == *'   advisor: n/a: no spend this week'* ]] \
  && pass "a newest week that spent nothing says so, whatever the week before lacks" || fail "zero after unpriced" "$OUT"
put_weeks 2026-W49=old-shape 2026-W50=w50; wow
[[ "$OUT" == *'   subagents: n/a: the 2026-W49 snapshot holds no value for it'* && "$OUT" == *'   advisor: 20% of spend (+10.0 points)'* ]] \
  && pass "a field an older snapshot lacks: that line alone is n/a, the rest compare" || fail "old shape" "$OUT"
put_weeks 2026-W49=no-total 2026-W50=w50; wow
[[ "$OUT" == 'Week over week: 2026-W50 or 2026-W49 is not the shape this reads (KeyError).' ]] \
  && pass "a snapshot with no totals is named, and the checkup goes on" || fail "no totals" "$OUT"
put_weeks 2026-W49=w49 2026-W50=nowrites; wow
[[ "$OUT" == *'   ttl-gap rewrites: n/a: no cache-write tokens this week'* && "$OUT" == *'   spend: +10.0% on the week before'* ]] \
  && pass "a week with spend and no cache writes: its reason is the cache writes" || fail "no writes" "$OUT"
put_weeks 2026-W49=w49 2026-W50=nullcount; wow
[[ "$OUT" == *'   turns whose first call was a ttl-gap rewrite: n/a: the 2026-W50 snapshot holds no value for it'* ]] \
  && pass "a null count: the snapshot holds no value, not no spend" || fail "null count" "$OUT"
put_weeks 2026-W49=w49 2026-W50=w50; echo '{}' > "$W/2026-W54.json"; wow
[[ "$OUT" == "$WANT" ]] && pass "a file named for no real ISO week (2026-W54) is left out" || fail "W54" "$(diff <(echo "$WANT") <(echo "$OUT"))"
check "$H/.claude/harness-checkup.py"
[[ $RC -eq 0 && "$OUT" == *'   subagents: 40% of spend (+10.0 points)'* ]] && pass "and the checkup runs to its end" || fail "W54 entry (rc=$RC)" "$OUT"
for fx in badunpriced strunpriced; do
  put_weeks 2026-W49=$fx 2026-W50=w50; check "$H/.claude/harness-checkup.py"
  [[ $RC -eq 0 && "$OUT" == *'Week over week: 2026-W49 has an unpriced field this cannot read.'* && "$OUT" == *'   subagents: 40% of spend (+10.0 points)'* ]] \
    && pass "an unpriced field of another shape ($fx) is named, and the lines still print" || fail "unpriced $fx (rc=$RC)" "$OUT"
done
OUT=$(HOME="$H" python3 - "$REPO/bin/harness-checkup.py" <<'PY' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location('hc', sys.argv[1]); m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
def boom(folder, sched): return 1 / 0
m.weeks = boom
r = {'generated': 'x', 'costs': [], 'findings': [], 'errors': [], 'weeks': m.weeks_or_note(m.WEEKS, 0)}
print('\n'.join(l for l in m.text(r).splitlines() if l.startswith('Week')))
PY
)
[[ "$OUT" == 'Week over week: the weekly snapshots could not be read (ZeroDivisionError).' ]] \
  && pass "any other failure reading the weeks is a note, and the checkup goes on" || fail "weeks catch-all" "$OUT"
rm -rf "$W"; mkdir -p "$W"; echo '{}' > "$W/0001-W01.json"; check "$H/.claude/harness-checkup.py"
[[ $RC -eq 0 && "$OUT" == *'Week over week: the weekly snapshots could not be read (OverflowError).'* && "$OUT" != *Traceback* ]] \
  && pass "through the entry point, a week with none before it (0001-W01) is a note; exit 0" || fail "0001-W01 (rc=$RC)" "$OUT"
put_weeks 2026-W49=v2 2026-W50=w50; wow
[[ "$OUT" == *'Week over week: the two weeks were written by different spend-report versions (2 and 1), so a count whose definition changed between them compares two definitions.'* ]] \
  && pass "two versions are named" || fail "versions" "$OUT"
echo 'not json' > "$W/2026-W49.json"; check "$H/.claude/harness-checkup.py"
[[ $RC -eq 0 && "$OUT" == *'Week over week: no earlier week (2 snapshots in ~/.claude/state/spend-weeks, 2026-W50 or 2026-W49 could not be read (JSONDecodeError);'* && "$OUT" != *Traceback* ]] \
  && pass "an unreadable snapshot is named, as no earlier week; exit 0" || fail "unreadable snapshot (rc=$RC)" "$OUT"
# Through the entry point: the lines in text, the numbers in --json, no dollar amount in either.
mv "$H/.claude/spend-report.off" "$H/.claude/spend-report.py"   # taken away above
cp "$H/.claude/spend-report.py" "$TMP/spend-report.real"
printf '%s\n' 'import json' 'g = {"written": 1000, "ttl-gap": {"calls": 1, "tokens": 100}, "compaction": {"calls": 0, "tokens": 0}, "other": {"calls": 0, "tokens": 0}}' \
  'print(json.dumps({"total": None, "advisor": None, "subagent_total": None, "calls": 5, "rewrite_causes": {"main": g, "subagents": g}}))' > "$H/.claude/spend-report.py"
check "$H/.claude/harness-checkup.py"
[[ $RC -eq 0 && "$OUT" != *Traceback* && "$OUT" == *'cache rewrites after a lapsed TTL'* && "$OUT" == *'the advisor and subagents shares, its JSON is not the shape this reads (AttributeError)'* ]] \
  && pass "spend-report JSON with null totals: the ttl-gap cost kept, the shares named as not measured, exit 0" || fail "null totals (rc=$RC)" "$OUT"
printf '%s\n' 'import json' 'print(json.dumps({"total": {"input": 1.0}, "advisor": {"input": 0.0}, "subagent_total": {"input": 0.0}, "calls": 5, "rewrite_causes": None}))' > "$H/.claude/spend-report.py"
check "$H/.claude/harness-checkup.py"
[[ $RC -eq 0 && "$OUT" != *Traceback* && "$OUT" == *'Not measured: spend-report: its JSON is not the shape this reads (AttributeError).'* ]] \
  && pass "spend-report JSON with a null rewrite_causes: named as not measured, exit 0" || fail "null rewrite_causes (rc=$RC)" "$OUT"
cp "$TMP/spend-report.real" "$H/.claude/spend-report.py"
put_weeks 2026-W49=w49 2026-W50=w50; check "$H/.claude/harness-checkup.py"
has '   subagents: 40% of spend (+10.0 points)' "the checkup prints them"
python3 -c 'import json,sys; c={x["key"]: x for x in json.loads(sys.argv[1])["costs"]}
assert c["advisor"]["detail"].endswith("; week over week 20% of spend (+10.0 points), 2026-W50 against 2026-W49"), c["advisor"]
assert c["subagents"]["detail"].endswith("; week over week 40% of spend (+10.0 points), 2026-W50 against 2026-W49"), c["subagents"]
assert "week over week" not in c["ttl-gap"]["detail"]' "$JSON" 2>&1 \
  && pass "the advisor and subagents lines carry their week-over-week change" || fail "week over week on the ranked lines" "$JSON"
[[ "$OUT$JSON" != *'$'* && "$OUT$JSON" != *USD* ]] && pass "and no dollar amount, text or --json" || fail "a dollar amount" "$OUT"
python3 -c 'import json,sys
def nums(x):
    if isinstance(x, dict): return [n for v in x.values() for n in nums(v)]
    if isinstance(x, list): return [n for v in x for n in nums(v)]
    return [x] if isinstance(x, (int, float)) and not isinstance(x, bool) else []
spends = {100.0, 110.0, 10.0 + 20.0 + 30.0 + 40.0}
assert not spends & {round(float(n), 6) for n in nums(json.loads(sys.argv[1])["weeks"])}, nums(json.loads(sys.argv[1])["weeks"])' "$JSON" 2>&1 \
  && pass "--json weeks hold no spend figure as a bare number" || fail "a spend number in --json" "$JSON"
python3 -c 'import json,sys; w=json.loads(sys.argv[1])["weeks"]
assert (w["latest"], w["earlier"]) == ("2026-W50", "2026-W49") and [round(x["change"], 1) for x in w["lines"]][:2] == [10.0, 5.5], w' "$JSON" 2>&1 \
  && pass "--json carries the weeks and each change" || fail "--json weeks" "$JSON"
# --json and the ranked lines: no share of an unpriced week's spend, a field the week before lacks included.
put_weeks 2026-W49=old-shape 2026-W50=unpriced; check "$H/.claude/harness-checkup.py"
python3 -c 'import json,sys; r=json.loads(sys.argv[1]); w={x["key"]: x for x in r["weeks"]["lines"]}; c={x["key"]: x for x in r["costs"]}
for k in ("spend", "write", "away", "advisor", "subagents"):
    assert (w[k]["value"], w[k]["change"], w[k]["unpriced"]) == (None, None, ["2026-W50"]), w[k]
assert w["subagents"]["missing"] == "2026-W49" and "unpriced" not in w["ttl-gap"] and w["ttl-gap"]["value"] == 50.0, w
assert c["advisor"]["detail"].endswith("; week over week n/a: unpriced calls in 2026-W50, 2026-W50 against 2026-W49"), c["advisor"]' "$JSON" 2>&1 \
  && pass "--json and the ranked lines hold no share of an unpriced week's spend" || fail "unpriced in --json" "$JSON"
# What spend-report.py --snapshot writes, the checkup reads: the corpus is hours old, so both closed weeks spent nothing.
rm -rf "$W"; python3 "$REPO/bin/spend-report.py" --root "$H/.claude/projects" --snapshot "$W" >/dev/null; wow
[[ "$OUT" == *'   spend: n/a: no spend the week before'*'   restart bursts: 0 (+0)'* ]] && pass "spend-report's own snapshots read through" \
  || fail "spend-report's snapshots" "$OUT $(ls "$W")"

echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit "$FAIL"
