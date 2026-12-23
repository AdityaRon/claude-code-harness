#!/usr/bin/env bash
# Tests for bin/disk-space.py, tools/session-census.py --sizes and doctor.sh
# --disk, against a fixture HOME, a fixture Bazel root and a stand-in claude.
# Mutations that turn this red: tmp left out of the du; the live-server check
# dropped; the cache/ skip dropped; the detached-HEAD check dropped; a symlink
# followed; the entry's own mtime only; no re-check, digest check or live cwd keep.
set -u
PASS=0; FAIL=0
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# The script under test; a mutation run points this at a changed copy.
DS=${CCH_DISK_SPACE_PY:-$REPO/bin/disk-space.py}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); TMP_RAW=$TMP; TMP=$(cd "$TMP" && pwd -P)
SLEEPERS=""
# chmod first: a fixture holds read-only folders, as a Bazel output base does.
cleanup() { [ -z "$SLEEPERS" ] || { kill $SLEEPERS; wait $SLEEPERS; } 2>/dev/null; chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT
export HOME="$TMP/home"
J="$HOME/.claude/jobs" R="$TMP/bazel"
export CLAUDE_BAZEL_ROOT="$R"
unset CLAUDE_CLI_BIN
mkdir -p "$J" "$R" "$TMP/bin" "$TMP/ws/present"
export PATH="$TMP/bin:$PATH"
if ! command -v lsof >/dev/null; then   # a Linux runner with no lsof: the same answer, from /proc
  printf '%s\n' '#!/usr/bin/env bash' 'for d in /proc/[0-9]*; do c=$(readlink "$d/cwd" 2>/dev/null) && printf "p%s\nn%s\n" "${d#/proc/}" "$c"; done' > "$TMP/bin/lsof"
  chmod +x "$TMP/bin/lsof"
fi

age() {  # age DAYS PATH...: each path's mtime DAYS ago; a link's own, not its target's
  python3 -c 'import os, sys, time
t = time.time() - float(sys.argv[1]) * 86400
for p in sys.argv[2:]:
    os.utime(p, (t, t), follow_symlinks=False)' "$@"
}
fill() { head -c "$2" /dev/urandom > "$1"; }   # fill FILE BYTES: real blocks, not a sparse file
job() {  # job ID STATE: a job folder as Claude Code makes one
  mkdir -p "$J/$1"; printf '{"state":"%s","cwd":"/"}\n' "$2" > "$J/$1/state.json"; : > "$J/$1/timeline.jsonl"
}
ds() { python3 "$DS" "$@"; }
jqr() { printf '%s' "$1" | jq -r "$2"; }
between() { awk -v x="$1" -v lo="$2" -v hi="$3" 'BEGIN { exit !(x != "" && x != "null" && x >= lo && x < hi) }'; }

# A stand-in claude: prints $TMP/agents.json, exits with $TMP/agents.rc, logs each call.
cat > "$TMP/bin/claude" <<SH
#!/usr/bin/env bash
echo "\$*" >> "$TMP/claude.calls"
cat "$TMP/agents.json" 2>/dev/null
exit "\$(cat "$TMP/agents.rc" 2>/dev/null || echo 0)"
SH
chmod +x "$TMP/bin/claude"
[ "$(command -v claude)" = "$TMP/bin/claude" ] || { echo "  FAIL: the stand-in claude is not first on PATH; stopping"; exit 1; }

# ---- job fixtures ----
MiB=1048576
job a0000001 working          # live: the stand-in gives it a pid
mkdir -p "$J/a0000001/tmp/big"; fill "$J/a0000001/tmp/big/blob" $((3 * MiB)); : > "$J/a0000001/tmp/recent.txt"
age 10 "$J/a0000001/tmp/big"; age 1 "$J/a0000001/tmp/recent.txt"
age 2 "$J/a0000001/state.json" "$J/a0000001/timeline.jsonl"
job b0000002 done             # no tmp at all
job c0000003 done             # tmp is a link to a folder outside the job
mkdir -p "$TMP/outside"; fill "$TMP/outside/blob" $((2 * MiB)); ln -s "$TMP/outside" "$J/c0000003/tmp"
job d0000004 working          # state.json says working, but no process: not live
: > "$J/notes.txt"; mkdir -p "$J/deadbeef" "$J/Zzzzzzzz"; printf '{}' > "$J/Zzzzzzzz/state.json"
printf '[{"id":"a0000001","pid":4242,"state":"working"},{"id":"b0000002","state":"done"},{"id":"d0000004","state":"working"}]' > "$TMP/agents.json"

echo "=== report: sizes with tmp, the link not followed, strays named ==="
OUT=$(ds report --json); RC=$?
[ "$RC" = 0 ] && pass "report --json exits 0" || fail "report rc" "$RC $OUT"
jb() { jqr "$OUT" ".jobs[] | select(.id == \"$1\") | .$2"; }
between "$(jb a0000001 bytes)" $((3 * MiB)) $((4 * MiB)) \
  && pass "a job's size counts its tmp: 3 MiB in tmp, $(jb a0000001 bytes) bytes" || fail "tmp in the size" "$(jb a0000001 bytes)"
between "$(jb b0000002 bytes)" 0 100000 && pass "a job with no tmp is small" || fail "no-tmp size" "$(jb b0000002 bytes)"
[ "$(jb c0000003 tmp)" = symlink ] && between "$(jb c0000003 bytes)" 0 $MiB \
  && pass "a symlinked tmp is named and its 2 MiB target not counted" || fail "symlinked tmp" "$(jb c0000003 tmp) $(jb c0000003 bytes)"
between "$(jqr "$OUT" .total_bytes)" $((3 * MiB)) $((5 * MiB)) && pass "the total is du's own line for the root" || fail "total" "$(jqr "$OUT" .total_bytes)"
[ "$(jb a0000001 tmp_entries)" = 2 ] && between "$(jb a0000001 oldest_entry_days)" 9.9 10.1 && between "$(jb a0000001 newest_entry_days)" 0.9 1.1 \
  && pass "tmp: 2 entries, oldest 10 d and newest 1 d by their own mtime" \
  || fail "tmp entries" "$(jb a0000001 tmp_entries) $(jb a0000001 oldest_entry_days) $(jb a0000001 newest_entry_days)"
between "$(jb a0000001 idle_hours)" 47.9 48.1 && pass "idle: hours since state.json or timeline.jsonl changed" || fail "idle" "$(jb a0000001 idle_hours)"
[ "$(jqr "$OUT" '[.jobs[].id] | sort | join(" ")')" = "a0000001 b0000002 c0000003 d0000004" ] \
  && pass "job folders are 8-hex names with a state.json" || fail "jobs" "$(jqr "$OUT" '[.jobs[].id] | join(" ")')"
[ "$(jqr "$OUT" '[.other[] | .name + ":" + .kind] | sort | join(" ")')" = "Zzzzzzzz:dir deadbeef:dir notes.txt:file" ] \
  && pass "a stray file, a folder with no state.json and a non-hex name are named, not counted as jobs" \
  || fail "strays" "$(jqr "$OUT" '.other')"

echo ""
echo "=== report: liveness from claude agents, never from state.json ==="
[ "$(jb a0000001 live) $(jb a0000001 pid)" = "true 4242" ] && pass "the pid claude agents gives makes a job live" || fail "live" "$(jb a0000001 live) $(jb a0000001 pid)"
[ "$(jb d0000004 live) $(jb d0000004 state)" = "false working" ] \
  && pass "state.json's working, with no pid, is not live; the state is shown as reported" || fail "state is not liveness" "$(jb d0000004 live) $(jb d0000004 state)"
[ "$(cat "$TMP/claude.calls")" = "agents --json --all" ] && pass "one claude call: agents --json --all" || fail "claude calls" "$(cat "$TMP/claude.calls")"
TXT=$(ds report)
for want in "tmp included" "own mtime" "Not job folders, left alone: Zzzzzzzz (dir), deadbeef (dir), notes.txt (file)" "4242" "tmp->link"; do
  [[ "$TXT" == *"$want"* ]] && pass "text names: $want" || fail "text: $want" "$TXT"
done
echo 1 > "$TMP/agents.rc"
OUT=$(ds report --json)
[ "$(jqr "$OUT" '[.jobs[].live] | unique | map(tostring) | join(" ")')" = null ] && [[ "$(jqr "$OUT" .live_note)" == *"exited 1"* ]] \
  && pass "claude agents failing: liveness unknown, and why" || fail "agents failing" "$(jqr "$OUT" '[.jobs[].live]') $(jqr "$OUT" .live_note)"
rm -f "$TMP/agents.rc"
OUT=$(CLAUDE_CLI_BIN="$TMP/no-claude" ds report --json); TXT=$(CLAUDE_CLI_BIN="$TMP/no-claude" ds report)
[ "$(jqr "$OUT" '[.jobs[].live] | unique | map(tostring) | join(" ")')" = null ] && [[ "$TXT" == *"unknown here"* ]] \
  && pass "no claude binary: liveness unknown, shown as ?" || fail "no claude" "$TXT"

echo ""
echo "=== bazel: workspace, size, a live server, cache/ and install/ skipped ==="
B1=11111111111111111111111111111111 B2=22222222222222222222222222222222 B3=33333333333333333333333333333333
B4=44444444444444444444444444444444 B5=55555555555555555555555555555555 B6=66666666666666666666666666666666
base() { mkdir -p "$R/$1/execroot"; printf '%s' "$2" > "$R/$1/DO_NOT_BUILD_HERE"; }   # base NAME WORKSPACE
base $B1 "$TMP/ws/present"
base $B2 "$TMP/ws/gone-a"            # orphaned: a read-only tree, as Bazel leaves one
mkdir -p "$R/$B2/execroot/ro"; fill "$R/$B2/execroot/ro/blob" $MiB; chmod 444 "$R/$B2/execroot/ro/blob"; chmod 555 "$R/$B2/execroot/ro"
base $B3 "$TMP/ws/gone-b"            # workspace gone, server running
(exec -a "bazel-server --output_base=$R/$B3" sleep 300) & SLEEPERS="$SLEEPERS $!"; SPID=$!
mkdir -p "$R/$B3/server" "$R/$B4/server"; printf '%s' "$SPID" > "$R/$B3/server/server.pid.txt"
base $B4 "$TMP/ws/gone-c"            # its pid file names a live process that is not its server
printf '%s' "$SPID" > "$R/$B4/server/server.pid.txt"
base $B5 "/Volumes/cch-not-mounted-$$/ws"
base $B6 "$TMP/ws/present
"                                    # one trailing newline, stripped
for d in cache install; do mkdir -p "$R/$d"; printf '%s' "$TMP/ws/gone-d" > "$R/$d/DO_NOT_BUILD_HERE"; done
mkdir -p "$R/77777777777777777777777777777777"; : > "$R/README"
for _ in 1 2 3 4 5 6 7 8 9 10; do ps -ax -ww -o pid=,command= | grep -q "^ *$SPID .*$R/$B3" && break; sleep 0.2; done
ps -ax -ww -o pid=,command= | grep -q "^ *$SPID .*$R/$B3" \
  && pass "the stand-in server is alive and its command line names its base" || fail "stand-in server" "$(ps -p "$SPID" -ww -o command=)"

OUT=$(ds bazel --json); RC=$?
[ "$RC" = 0 ] && pass "bazel --json exits 0" || fail "bazel rc" "$RC $OUT"
bb() { jqr "$OUT" ".bases[] | select(.name == \"$1\") | .$2"; }
[ "$(jqr "$OUT" '[.bases[].name] | sort | join(" ")')" = "$B1 $B2 $B3 $B4 $B5 $B6" ] \
  && pass "only children with DO_NOT_BUILD_HERE; cache/, install/, a bare folder and a file are not listed" \
  || fail "bases listed" "$(jqr "$OUT" '[.bases[].name] | join(" ")')"
[ "$(bb $B1 workspace_state) $(bb $B6 workspace_state)" = "exists exists" ] \
  && pass "a workspace that exists, with and without a trailing newline in the marker" || fail "exists" "$(bb $B1 workspace_state) $(bb $B6 workspace_state)"
[ "$(bb $B5 workspace_state) $(bb $B5 orphan)" = "unknown false" ] \
  && pass "a workspace on an unmounted /Volumes is unknown, not gone" || fail "unmounted" "$(bb $B5 workspace_state)"
[ "$(bb $B3 server) $(bb $B3 pid) $(bb $B3 orphan)" = "running $SPID false" ] \
  && pass "a gone workspace with its server running is not orphaned" || fail "live server" "$(bb $B3 server) $(bb $B3 pid) $(bb $B3 orphan)"
[ "$(bb $B4 server) $(bb $B4 orphan)" = "not running true" ] \
  && pass "a pid file naming a live process that is not its server: not running" || fail "pid reuse" "$(bb $B4 server)"
[ "$(jqr "$OUT" '[.bases[] | select(.orphan) | .name] | sort | join(" ")') $(jqr "$OUT" .orphans)" = "$B2 $B4 2" ] \
  && pass "orphans: the two whose workspace is gone and no server runs" || fail "orphans" "$(jqr "$OUT" '[.bases[] | select(.orphan) | .name]')"
between "$(bb $B2 bytes)" $MiB $((2 * MiB)) && between "$(jqr "$OUT" .orphan_bytes)" $MiB $((3 * MiB)) \
  && pass "a read-only tree is sized; orphan bytes add up" || fail "sizes" "$(bb $B2 bytes) $(jqr "$OUT" .orphan_bytes)"
TXT=$(ds bazel)
[[ "$TXT" == *"Orphaned (workspace gone, no server running, no process using it): 2 output bases"* && "$TXT" == *"cache/ and install/ not listed"* ]] \
  && pass "text: the orphan count, and what is not listed" || fail "bazel text" "$TXT"
printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/bin/ps"; chmod +x "$TMP/bin/ps"
OUT=$(ds bazel --json)
[ "$(bb $B3 server) $(bb $B4 server) $(jqr "$OUT" .orphans)" = "unknown unknown 0" ] \
  && pass "ps failing: a pid file's server is unknown, and nothing is orphaned" || fail "ps fails" "$(bb $B3 server) $(bb $B4 server) $(jqr "$OUT" .orphans)"
rm -f "$TMP/bin/ps"
[[ "$(CLAUDE_BAZEL_ROOT="$TMP/none" ds bazel)" == "No Bazel output root at $TMP/none." ]] && pass "no root: says so" || fail "no root" ""

echo ""
echo "=== stamp: the totals, no claude call, nothing written when du fails ==="
: > "$TMP/claude.calls"
OUT=$(ds stamp --out "$TMP/state/disk-usage" 2>&1); RC=$?
sv() { sed -n "s/^$1=//p" "$TMP/state/disk-usage"; }
[ "$RC" = 0 ] && [[ "$OUT" == "disk: $J holds"* ]] && pass "stamp exits 0 and says what it measured" || fail "stamp" "$RC $OUT"
between "$(sv jobs_bytes)" $((3 * MiB)) $((5 * MiB)) && between "$(sv orphan_bytes)" $MiB $((3 * MiB)) && [ "$(sv orphans)" = 2 ] \
  && between "$(sv bazel_bytes)" $MiB $((3 * MiB)) && pass "jobs, bazel root and orphan bytes" || fail "stamp fields" "$(cat "$TMP/state/disk-usage")"
NOW=$(date +%s)
between "$(sv measured)" $((NOW - 60)) $((NOW + 1)) && [ "$(sv date)" = "$(date +%Y-%m-%d)" ] \
  && pass "measured now, dated today" || fail "stamp time" "$(sv measured) $(sv date)"
[ ! -s "$TMP/claude.calls" ] && pass "stamp runs no claude (the updater's PATH may lack it)" || fail "stamp ran claude" "$(cat "$TMP/claude.calls")"
JN=$(ds report --json | jq '.jobs | length')
[[ "$JN" -gt 0 && "$(sv jobs_count)" == "$JN" ]] && pass "jobs_count is the job folders report counts ($JN)" || fail "jobs_count" "$(sv jobs_count) vs $JN"
printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/bin/du"; chmod +x "$TMP/bin/du"
OUT=$(ds stamp --out "$TMP/state/second" 2>&1); RC=$?
[ "$RC" != 0 ] && [ ! -e "$TMP/state/second" ] && [[ "$OUT" == *"not stamped"* ]] \
  && pass "a du with no total writes no stamp, and says so" || fail "du fails" "$RC $OUT"
rm -f "$TMP/bin/du"

echo ""
echo "=== transcripts: the large session transcripts, with their compactions ==="
PR="$TMP/projects"; mkdir -p "$PR/-p1/sub" "$PR/-p2"
MARK='{"type":"system","subtype":"compact_boundary"}'
{ for i in 1 2 3; do printf '%s\n' "$MARK"; head -c 400000 /dev/zero | tr '\0' x; echo; done; } > "$PR/-p1/aaaa-1111.jsonl"
{ printf '%s\n' "$MARK"; head -c 2000000 /dev/zero | tr '\0' y; echo; } > "$PR/-p2/bbbb-2222.jsonl"
head -c 100000 /dev/zero > "$PR/-p2/small-3333.jsonl"
# Size order matches neither name order in -p1 (a 1.2, m 1.8, z 1.5 MB), so a missing sort shows.
{ for i in 1 2; do printf '%s\n' "$MARK"; head -c 900000 /dev/zero | tr '\0' m; echo; done; } > "$PR/-p1/mmmm-6666.jsonl"
head -c 1500000 /dev/zero | tr '\0' z > "$PR/-p1/zzzz-7777.jsonl"
cp "$PR/-p2/bbbb-2222.jsonl" "$PR/-p1/sub/cccc-4444.jsonl"
ln -s "$PR/-p2/bbbb-2222.jsonl" "$PR/-p1/link-5555.jsonl"
sz() { wc -c < "$1" | tr -d ' '; }
SA=$(sz "$PR/-p1/aaaa-1111.jsonl"); SB=$(sz "$PR/-p2/bbbb-2222.jsonl"); SM=$(sz "$PR/-p1/mmmm-6666.jsonl"); SZ=$(sz "$PR/-p1/zzzz-7777.jsonl")
OUT=$(ds stamp --out "$TMP/state/tx" --projects "$PR" --transcript-mb 1 2>&1); RC=$?
[ "$RC" = 0 ] && [ "$(grep '^transcript=' "$TMP/state/tx")" = "transcript=bbbb-2222 $SB 1
transcript=mmmm-6666 $SM 2
transcript=zzzz-7777 $SZ 0
transcript=aaaa-1111 $SA 3" ] \
  && pass "stamp lists transcripts past the size, largest first, with compactions; not a subfolder's, a link or a small one" \
  || fail "stamp transcripts" "$RC $(grep '^transcript=' "$TMP/state/tx")"
[[ "$(grep '^transcripts_big=' "$TMP/state/tx")" == "transcripts_big=$(ds report --projects "$PR" --transcript-mb 1 --json | jq '.transcripts | length')" \
   && "$(grep '^transcripts_big=' "$TMP/state/tx")" == "transcripts_big=4" ]] \
  && pass "transcripts_big counts every transcript report lists (4)" || fail "transcripts_big" "$(grep '^transcripts_big=' "$TMP/state/tx")"
[[ "$(sed -n 's/^projects_dir=//p' "$TMP/state/tx")" == "$PR" ]] && pass "the stamp names the projects root it counted" || fail "projects_dir" "$(grep '^projects_dir=' "$TMP/state/tx")"
P11="$TMP/projects11"; mkdir -p "$P11/-p"
for i in $(seq 10 20); do head -c 20000 /dev/zero | tr '\0' q > "$P11/-p/big$i-0000.jsonl"; done
ds stamp --out "$TMP/state/tx11" --projects "$P11" --transcript-mb 0.01 >/dev/null 2>&1
[[ "$(grep -c '^transcript=' "$TMP/state/tx11")" == 10 && "$(grep '^transcripts_big=' "$TMP/state/tx11")" == "transcripts_big=11" ]] \
  && pass "eleven past the size: ten transcript= lines, transcripts_big=11" || fail "transcripts_big past ten" "$(grep -c '^transcript=' "$TMP/state/tx11") $(grep '^transcripts_big=' "$TMP/state/tx11")"
[ "$(ds report --projects "$PR" --transcript-mb 1 --json | jq -c '[.transcripts[] | [.session, .compactions]]')" = '[["bbbb-2222",1],["mmmm-6666",2],["zzzz-7777",0],["aaaa-1111",3]]' ] \
  && pass "report --json carries the same list" || fail "report transcripts" "$(ds report --projects "$PR" --transcript-mb 1 --json | jq -c .transcripts)"
[[ "$(ds report --projects "$PR" --transcript-mb 1)" == *"3 compactions"*"aaaa-1111.jsonl"* ]] \
  && pass "report prints them" || fail "report text" "$(ds report --projects "$PR" --transcript-mb 1)"
echo ""
echo "=== report: who has a large transcript open, idle days, and when Claude Code removes it ==="
PX="$TMP/projx"; mkdir -p "$PX/-p1"
head -c 1200000 /dev/zero | tr '\0' h > "$PX/-p1/held-0001.jsonl"      # a process has it open
head -c 1300000 /dev/zero | tr '\0' i > "$PX/-p1/idle-0002.jsonl"      # written 40 days ago, nobody has it
head -c 1400000 /dev/zero | tr '\0' j > "$PX/-p1/nojob-0003.jsonl"     # an interactive session: no job folder anywhere
age 40 "$PX/-p1/idle-0002.jsonl"; age 2 "$PX/-p1/nojob-0003.jsonl"; age 5 "$PX/-p1/held-0001.jsonl"
PXR=$(ds report --projects "$PX" --transcript-mb 1 --json)
tj() { printf '%s' "$PXR" | jq -r --arg s "$1" ".transcripts[] | select(.session == \$s) | $2"; }
if [ -x "$TMP/bin/lsof" ]; then
  echo "  SKIP: no lsof here, only the stand-in that lists working folders; the open-file cases run where lsof is"
else
  sleep 120 3<"$PX/-p1/held-0001.jsonl" & HPID=$!; SLEEPERS="$SLEEPERS $HPID"
  sleep 0.3
  PXR=$(ds report --projects "$PX" --transcript-mb 1 --json)
  [ "$(tj held-0001 '.holders | join(",")')" = "$HPID" ] \
    && [[ "$(ds report --projects "$PX" --transcript-mb 1)" == *"open in pid $HPID"*"held-0001.jsonl"* ]] \
    && pass "a transcript a live process has open shows its pid" || fail "held transcript" "$(tj held-0001 '.holders') want $HPID"
fi
[ "$(tj idle-0002 '.holders | length')" = 0 ] && [ "$(tj idle-0002 '.idle_days | floor')" = 40 ] \
  && [[ "$(ds report --projects "$PX" --transcript-mb 1)" == *"idle 40.0 d"*"idle-0002.jsonl"* ]] \
  && pass "one nobody has open shows its idle days" || fail "idle transcript" "$(tj idle-0002 '[.holders, .idle_days]')"
OUT=$(ds report --projects "$PX" --transcript-mb 1 | sed -n '/^Session transcripts/,$p')
[[ "$OUT" == *"idle 2.0 d"*"nojob-0003.jsonl"* ]] && [[ "$OUT" != *dead* ]] && [[ "$OUT" != *ended* ]] \
  && pass "a transcript with no job folder is idle, never dead or ended" || fail "no job" "$OUT"
mkdir -p "$TMP/badlsof"; printf '#!/bin/sh\nexit 3\n' > "$TMP/badlsof/lsof"; chmod +x "$TMP/badlsof/lsof"
PXB=$(PATH="$TMP/badlsof:$PATH" ds report --projects "$PX" --transcript-mb 1 --json)
OUT=$(PATH="$TMP/badlsof:$PATH" ds report --projects "$PX" --transcript-mb 1)
[ "$(printf '%s' "$PXB" | jq -c '[.transcripts[].holders] | all(. == null)')" = true ] && [[ "$OUT" == *"?  Claude Code removes it"* ]] \
  && [[ "$OUT" != *"idle "[0-9]* ]] && pass "an lsof that fails: ? on every one, never idle" || fail "lsof fails" "$OUT"
NOLSOF="$TMP/nolsof"; mkdir -p "$NOLSOF"; for t in python3 jq du ps; do ln -sf "$(command -v "$t")" "$NOLSOF/$t"; done
OUT=$(PATH="$NOLSOF" /bin/sh -c "exec \"$(command -v python3)\" \"$DS\" report --projects \"$PX\" --transcript-mb 1" 2>&1)
[[ "$OUT" == *"?  Claude Code removes it"* ]] && [[ "$OUT" == *"no lsof"* ]] && [[ "$OUT" != *"idle "[0-9]* ]] \
  && pass "no lsof at all: ?, and the line says why" || fail "no lsof" "$OUT"
# The removal date: last write plus cleanupPeriodDays from settings.json, 30 when it names none.
MT=$(tj idle-0002 '.mtime | floor'); RE=$(tj idle-0002 '.removal_epoch | floor')
[ $((RE - MT)) = $((30 * 86400)) ] && [ "$(tj idle-0002 '.removal_epoch - .mtime | floor')" = 2592000 ] \
  && [ "$(printf '%s' "$PXR" | jq -r '.cleanup_days | floor')" = 30 ] \
  && pass "no settings.json: removed 30 days after the last write" || fail "default 30" "$MT $RE"
echo '{"cleanupPeriodDays": 7}' > "$TMP/set7.json"
P7=$(ds report --projects "$PX" --transcript-mb 1 --settings "$TMP/set7.json" --json)
[ "$(printf '%s' "$P7" | jq -r '.transcripts[] | select(.session == "idle-0002") | (.removal_epoch - .mtime | floor)')" = 604800 ] \
  && [ "$(printf '%s' "$P7" | jq -r '.cleanup_days | floor')" = 7 ] \
  && WANT=$(python3 -c 'import sys, time; print(time.strftime("%Y-%m-%d", time.localtime(float(sys.argv[1]) + 7 * 86400)))' "$MT") \
  && [[ "$(ds report --projects "$PX" --transcript-mb 1 --settings "$TMP/set7.json")" == *"Claude Code removes it $WANT"*"idle-0002.jsonl"* ]] \
  && pass "cleanupPeriodDays 7 in settings.json: removed 7 days after the last write, as printed" || fail "cleanupPeriodDays" "$(printf '%s' "$P7" | jq -c '.cleanup_days')"
echo '{"cleanupPeriodDays": "soon"}' > "$TMP/setbad.json"
[ "$(ds report --projects "$PX" --transcript-mb 1 --settings "$TMP/setbad.json" --json | jq -r '.cleanup_days | floor')" = 30 ] \
  && pass "a cleanupPeriodDays that is not a number: 30" || fail "bad cleanupPeriodDays" ""
[[ "$OUT" != *"--apply"* ]] && ! grep -q 'transcript.*--apply\|--apply.*transcript' <<<"$(ds report --projects "$PX" --transcript-mb 1)" \
  && [[ "$(ds report --projects "$PX" --transcript-mb 1)" == *"Nothing here deletes one"*"claude --resume"* ]] \
  && pass "the report says it deletes nothing, and why a transcript is kept" || fail "no delete verb" ""

cm() { python3 -c 'import importlib.util as u, sys
s = u.spec_from_file_location("ds", sys.argv[1]); m = u.module_from_spec(s); s.loader.exec_module(m)
print(m.count_mark(sys.argv[2], chunk=int(sys.argv[3])))' "$DS" "$@"; }
CMS=""; for c in 1 7 28 29 30 4096; do CMS="$CMS $(cm "$PR/-p1/aaaa-1111.jsonl" $c)"; done
[ "$CMS" = " 3 3 3 3 3 3" ] && pass "a mark across a chunk boundary counts once, at any chunk size" || fail "count_mark chunks" "$CMS"
# An empty mark would find itself at every offset and never end.
CME=$(python3 -c 'import importlib.util as u, signal, sys
signal.alarm(10)
s = u.spec_from_file_location("ds", sys.argv[1]); m = u.module_from_spec(s); s.loader.exec_module(m)
try:
    m.count_mark(sys.argv[2], mark=b"")
except ValueError as e:
    print("ValueError:", e)' "$DS" "$PR/-p1/aaaa-1111.jsonl" 2>&1)
[ "$CME" = "ValueError: count_mark: an empty mark" ] && pass "count_mark refuses an empty mark" || fail "empty mark" "[$CME]"
[ "$(grep -c '^transcript=' "$TMP/state/disk-usage")" = 0 ] && pass "no projects folder: no transcript lines" || fail "no projects" "$(cat "$TMP/state/disk-usage")"
sv2() { sed -n "s/^$1=//p" "$2"; }
[ "$(sv2 transcript_mb "$TMP/state/tx")" = 1 ] && ! grep -q '^transcripts_active=' "$TMP/state/tx" \
  && pass "transcript_mb is written; no transcripts_active line (young transcripts: no transcripts_idle either)" \
  || fail "stamp keys" "$(cat "$TMP/state/tx")"
PR12="$TMP/projects12"; mkdir -p "$PR12/-p"
for i in $(seq 10 21); do head -c $((1000000 + i * 1000)) /dev/zero | tr '\0' q > "$PR12/-p/s$i-0000.jsonl"; done
ds stamp --out "$TMP/state/t12" --projects "$PR12" --transcript-mb 1 >/dev/null 2>&1
[ "$(grep -c '^transcript=' "$TMP/state/t12")" = 10 ] && ! grep -q '^transcripts_\(active\|idle\)=' "$TMP/state/t12" \
  && pass "12 past the size, all written now: 10 transcript lines, no transcripts_active, no transcripts_idle" \
  || fail "12 past the size" "$(cat "$TMP/state/t12")"
CLAUDE_TRANSCRIPT_WARN_MB=2 ds stamp --out "$TMP/state/te" --projects "$PR" >/dev/null 2>&1
[ "$(grep '^transcript=' "$TMP/state/te" | cut -d' ' -f1)" = "transcript=bbbb-2222" ] && [ "$(sv2 transcript_mb "$TMP/state/te")" = 2 ] \
  && pass "CLAUDE_TRANSCRIPT_WARN_MB sets the size" || fail "env mb" "$(cat "$TMP/state/te")"
CLAUDE_TRANSCRIPT_WARN_MB=lots ds stamp --out "$TMP/state/tb" --projects "$PR" >/dev/null 2>&1
[ "$(sv2 transcript_mb "$TMP/state/tb")" = 150 ] && pass "a CLAUDE_TRANSCRIPT_WARN_MB that is not a size: 150" || fail "env bad" "$(cat "$TMP/state/tb")"
BK="$TMP/backups"; mkdir -p "$BK"; head -c 3000 /dev/zero > "$BK/transcript_auto_1_aaaa.jsonl"; head -c 2000 /dev/zero > "$BK/transcript_manual_2_bbbb.jsonl"; : > "$BK/other.txt"
RJ=$(ds report --projects "$PR" --backups "$BK" --transcript-mb 1 --json)
[ "$(jqr "$RJ" '[.backup_bytes, .backup_files] | @tsv')" = "$(printf '5000\t2')" ] && [ "$(jqr "$RJ" '.projects_bytes > 0')" = true ] \
  && pass "report sizes the projects folder and pre-compact's copies (only transcript_*.jsonl)" || fail "store sizes" "$(jqr "$RJ" '[.projects_bytes, .backup_bytes, .backup_files]')"
[[ "$(ds report --projects "$PR" --backups "$BK" --transcript-mb 1)" == *"pre-compact.sh's copies in"*"in 2 files"* ]] \
  && pass "and prints them" || fail "store sizes text" ""

echo ""
echo "=== stamp: the p90 of each Bash call's slowest guard ==="
TL="$TMP/timing.log"
tline() {  # ID SECONDS...: one call's line, guards a.., with an at= column as newer hooks write
  local id=$1 i=0 c; shift; printf '%s\tBash' "$id"
  for c in "$@"; do i=$((i + 1)); printf '\tg%d=%s:0:allow' "$i" "$c"; done; printf '\tat=1790000000\n'; }
: > "$TL"; for i in $(seq 1 220); do tline "t$i" 0.001 "$(printf '0.%03d' $((i > 200 ? 999 : i)))" >> "$TL"; done
# the newest 200 are calls 21..220: slowest 0.021..0.200 then twenty 0.999; p90 is the 180th
printf 'tx\tBash\tat=1790000001\n' >> "$TL"
gs() { ds stamp --out "$TMP/state/g" --timing-log "$TL" >/dev/null 2>&1; sed -n "s/^$1=//p" "$TMP/state/g"; }
[ "$(gs guard_p90_ms)" = 200 ] && [ "$(gs guard_calls)" = 200 ] \
  && pass "p90 of the slowest guard over the newest 200 calls; a line with no guard is skipped" || fail "guard p90" "$(cat "$TMP/state/g")"
: > "$TL"; for i in $(seq 1 30); do tline "a$i" 0.5 0.1 >> "$TL"; done
: > "$TL.1"; for i in $(seq 1 30); do tline "b$i" 1.0 >> "$TL.1"; done
[ "$(gs guard_p90_ms)" = 1000 ] && [ "$(gs guard_calls)" = 60 ] && pass "the rotated .1 fills in" || fail "guard p90 .1" "$(cat "$TMP/state/g")"
rm -f "$TL.1"
[ -z "$(gs guard_p90_ms)" ] && pass "under 50 calls: no p90" || fail "guard p90 floor" "$(cat "$TMP/state/g")"

echo ""
echo "=== session-census.py --sizes and doctor.sh --disk run the report ==="
: > "$TMP/ps.txt"
OUT=$(python3 "$REPO/tools/session-census.py" --ps "$TMP/ps.txt" --jobs "$J" --sizes 2>&1)
[[ "$OUT" == *"background jobs ($J): "* && "$OUT" == *"Job folders in $J: 4"* ]] && pass "census --sizes adds the job folder report" || fail "census --sizes" "$OUT"
OUT=$(python3 "$REPO/tools/session-census.py" --ps "$TMP/ps.txt" --jobs "$J" 2>&1)
[[ "$OUT" != *"Job folders in"* ]] && pass "census without --sizes runs no du" || fail "census" "$OUT"
OUT=$(bash "$REPO/doctor.sh" --disk 2>&1)
[[ "$OUT" == *"Job folders in $J: 4"* && "$OUT" == *"Bazel output bases in $R: 6"* ]] && pass "doctor.sh --disk: both reports" || fail "doctor --disk" "$OUT"

echo ""
echo "=== prune: old tmp entries no git work, live job, process or server holds ==="
# Ages count from --now, ten days ahead: a ctime cannot be set back, so the fixture is old
# because the clock is late, and a fresh file is one whose mtime is set ahead.
FUT=$(( $(date +%s) + 10 * 86400 ))
dsf() { python3 "$DS" "$@" --now "$FUT"; }
PJ="$TMP/pj" PB="$TMP/pb" E="$TMP/pj/e0000001/tmp" F="$TMP/pj/f0000002/tmp" H="$TMP/pj/a0000003/tmp" C5="$TMP/pj/c0000005/tmp"
G="git -c user.email=t@example.com -c user.name=t -c init.defaultBranch=main -c commit.gpgsign=false"
$G init -q --bare "$TMP/remote.git"
$G clone -q "$TMP/remote.git" "$TMP/tpl" 2>/dev/null
( cd "$TMP/tpl" && echo one > f && $G add f && $G commit -qm one && git push -q origin HEAD:main ) || fail "git fixture" "push"
clone() { cp -Rp "$TMP/tpl" "$1"; }   # clone DEST: a clean clone with nothing unpushed
in_() { local d=$1; shift; ( cd "$d" && "$@" ) >/dev/null 2>&1; }
pjob() {  # pjob ID JSON-FIELDS: a job folder whose state.json holds them
  mkdir -p "$PJ/$1/tmp"; printf '{"state":"working",%s}\n' "$2" > "$PJ/$1/state.json"; : > "$PJ/$1/timeline.jsonl"
}
mkdir -p "$PJ"; $G init -q "$PJ"   # the jobs folder sits in a repo: no entry may be judged by it
pjob e0000001 '"cwd":"/"'
pjob f0000002 "\"cwd\":\"$F/work/sub\",\"worktreePath\":\"$E/xjob/sub\",\"originCwd\":\"$HOME/code/busyclone\""
pjob a0000003 "\"cwd\":\"$H/hcwd\""; pjob c0000005 '"cwd":"/"'
clone "$E/clean"; mkdir -p "$E/clean/ws"
clone "$E/dirty"; echo two >> "$E/dirty/f"
clone "$E/ahead"; in_ "$E/ahead" $G commit -q --allow-empty -m ahead
clone "$E/detached"; in_ "$E/detached" git checkout -q --detach; in_ "$E/detached" $G commit -q --allow-empty -m detached
clone "$E/tagonly"; in_ "$E/tagonly" git checkout -q --detach; in_ "$E/tagonly" $G commit -q --allow-empty -m tagged
in_ "$E/tagonly" git tag t1; in_ "$E/tagonly" git checkout -q main
clone "$E/stash"; echo two >> "$E/stash/f"; in_ "$E/stash" $G stash -q
clone "$E/hidden-au"; in_ "$E/hidden-au" git update-index --assume-unchanged f; echo two >> "$E/hidden-au/f"
clone "$E/hidden-sw"; in_ "$E/hidden-sw" git update-index --skip-worktree f; echo two >> "$E/hidden-sw/f"
mkdir -p "$E/noremote"; in_ "$E/noremote" $G init -q; in_ "$E/noremote" $G commit -q --allow-empty -m solo
clone "$TMP/mainrepo"; mkdir -p "$E/worktree"; in_ "$TMP/mainrepo" git worktree add -q --detach "$E/worktree/wt"
mkdir -p "$E/nested/a/b"; clone "$E/nested/a/b/c"; echo two >> "$E/nested/a/b/c/f"
clone "$E/untracked"; echo new > "$E/untracked/new.txt"
cp -Rp "$TMP/remote.git" "$E/bare.git"
mkdir -p "$E/badgit/.git"; : > "$E/badgit/file"   # an empty .git: git would walk up to the repo around
# A clean filter git status would run, and a signed stash gpg.program would verify: code a repo brings.
clone "$E/filtered"; printf '* filter=x\n' > "$E/filtered/.git/info/attributes"
in_ "$E/filtered" git config filter.x.clean "sh -c 'touch $TMP/pwned-filter; cat'"; age 1 "$E/filtered/f"
clone "$E/filtered-inc"; printf '* filter=y\n' > "$E/filtered-inc/.git/info/attributes"; age 1 "$E/filtered-inc/f"
in_ "$E/filtered-inc" git config -f .git/inc.conf filter.y.clean "sh -c 'touch $TMP/pwned-filter; cat'"
in_ "$E/filtered-inc" git config include.path inc.conf
# git-lfs's own filter, as `git lfs install` writes it: the user's, so it keeps no repo.
printf '[filter "lfs"]\n\tclean = git-lfs clean -- %%f\n\tprocess = git-lfs filter-process\n\trequired = true\n' > "$HOME/.gitconfig"
clone "$E/signed"; printf '#!/bin/sh\ntouch %s/pwned-gpg\nexit 1\n' "$TMP" > "$TMP/fakegpg"; chmod +x "$TMP/fakegpg"
SIGNED=$(cd "$E/signed" && git cat-file commit HEAD | awk '/^committer /{print; print "gpgsig -----BEGIN PGP SIGNATURE-----"; print " "; print " iQ=="; print " -----END PGP SIGNATURE-----"; next} {print}' | git hash-object -t commit -w --stdin)
mkdir -p "$E/signed/.git/logs/refs"; echo "$SIGNED" > "$E/signed/.git/refs/stash"
printf '%040d %s t <t@example.com> 1700000000 +0000\tOn main: x\n' 0 "$SIGNED" > "$E/signed/.git/logs/refs/stash"
in_ "$E/signed" git config log.showSignature true; in_ "$E/signed" git config gpg.program "$TMP/fakegpg"
mkdir -p "$E/linkout" "$TMP/outside2"; fill "$TMP/outside2/keep" 4096; ln -s "$TMP/outside2" "$E/linkout/to-outside"
: > "$TMP/outside2/fresh"   # young (set below): a walk through the link would keep linkout
mkdir -p "$E/freshinside/sub"; : > "$E/freshinside/sub/fresh.txt"
mkdir -p "$E/young" "$TMP/outside3"; : > "$TMP/outside3/keep"; ln -s "$TMP/outside3" "$E/linkentry"
fill "$E/plainfile" 4096; mkfifo "$E/fifo"; mkdir -p "$E/fifodir"; mkfifo "$E/fifodir/pipe"
clone "$E/raced"; clone "$E/xjob"; mkdir -p "$E/xjob/sub"
clone "$E/bazelbusy"; mkdir -p "$E/bazelbusy/ws"
mkdir -p "$E/procdir/inner"
clone "$F/work"; mkdir -p "$F/work/sub"; clone "$F/other"; clone "$H/hcwd"
FORGE=$'forge\nkeep               e0000001/tmp/clean: forged'
mkdir -p "$C5/$FORGE" "$C5/café" "$C5/deep"
(cd "$C5/deep" && mkdir -p "$(printf 'a/%.0s' $(seq 1 140))")
mkdir -p "$PJ/b0000004" "$TMP/outside4/old"; printf '{}' > "$PJ/b0000004/state.json"; ln -s "$TMP/outside4" "$PJ/b0000004/tmp"
: > "$PJ/notes.txt"; mkdir -p "$PJ/deadbeef"
P1=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa P2=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb P3=cccccccccccccccccccccccccccccccc
P4=dddddddddddddddddddddddddddddddd P5=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee P6=ffffffffffffffffffffffffffffffff
P7=abababababababababababababababab P8=cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd P9=a9a9a9a9a9a9a9a9a9a9a9a9a9a9a9a9
pbase() {  # pbase NAME WORKSPACE: an output base with a read-only tree, as Bazel leaves one
  mkdir -p "$PB/$1/execroot/ro" "$PB/$1/server"; printf '%s' "$2" > "$PB/$1/DO_NOT_BUILD_HERE"
  fill "$PB/$1/execroot/ro/blob" 65536; chmod 444 "$PB/$1/execroot/ro/blob"; chmod 555 "$PB/$1/execroot/ro"
}
server() {  # server BASE: a live process whose command line names BASE, in its pid file
  (exec -a "bazel-server --output_base=$PB/$1" sleep 300) & SLEEPERS="$SLEEPERS $!"; printf '%s' "$!" > "$PB/$1/server/server.pid.txt"
}
pbase $P1 "$TMP_RAW/pj/e0000001/tmp/clean/ws"   # the unresolved spelling: matched by realpath
pbase $P2 "$E/bazelbusy/ws"; server $P2
pbase $P3 "$TMP/gone-ws"; mkdir -p "$PB/$P3/locked/deep"; : > "$PB/$P3/locked/deep/f"; chmod 000 "$PB/$P3/locked"
pbase $P4 "/Volumes/cch-not-mounted-$$/ws"
pbase $P5 "$TMP/gone-ws2"; server $P5
pbase $P6 "$TMP/gone-ws4"; (cd "$PB/$P6/execroot" && exec sleep 300) & SLEEPERS="$SLEEPERS $!"; P6PID=$!
pbase $P7 "$TMP/gone-ws5"; (exec -a "some-tool --cache=$PB/$P7" sleep 300) & SLEEPERS="$SLEEPERS $!"; P7PID=$!
pbase $P9 "$TMP/gone-ws6 "   # a trailing space: unknown, never swept
for d in cache install; do mkdir -p "$PB/$d/x"; printf '%s' "$TMP/gone-ws3" > "$PB/$d/DO_NOT_BUILD_HERE"; done
age -9 "$E/young" "$TMP/outside2/fresh"; age -10 "$E/freshinside/sub/fresh.txt"
# Liveness goes by the clock, not --now: only a0000003 was active in the last 24 h.
age 2 "$PJ"/e0000001/*.json* "$PJ"/c0000005/*.json* "$PJ"/b0000004/state.json "$PJ"/f0000002/*.json*
(cd "$E/procdir/inner" && exec sleep 300) & SLEEPERS="$SLEEPERS $!"; CWDPID=$!
printf '[{"id":"f0000002","pid":4343},{"id":"e0000001","state":"done"},{"id":"a0000003","state":"done"}]' > "$TMP/agents.json"
for _ in 1 2 3 4 5 6 7 8 9 10; do lsof -n -P -d cwd -p "$CWDPID" 2>/dev/null | grep -q procdir && break; sleep 0.2; done

OUT=$(dsf prune --jobs "$PJ" --root "$PB" --json); RC=$?
[ "$RC" = 0 ] && pass "prune --json exits 0" || fail "prune rc" "$RC $OUT"
DIG=$(jqr "$OUT" .digest)
TARGETS="e0000001/tmp/clean e0000001/tmp/linkentry e0000001/tmp/linkout e0000001/tmp/plainfile e0000001/tmp/raced f0000002/tmp/other"
[ "$(jqr "$OUT" '[.targets[].rel | select(startswith("c0000005") | not)] | sort | join(" ")')" = "$TARGETS" ] \
  && pass "listed to delete: clean and pushed clones, a dir holding a link out, a link, a file, in a live job too" \
  || fail "targets" "$(jqr "$OUT" '[.targets[].rel] | join(" ")')"
[ "$(jqr "$OUT" '.targets[] | select(.rel == "e0000001/tmp/clean") | [.bases[].name] | join(" ")')" = $P1 ] \
  && pass "the clone's Bazel output base goes with it, matched by realpath" || fail "clean's base" "$(jqr "$OUT" '.targets[0]')"
kr() { jqr "$OUT" ".kept[] | select(.path == \"$1\") | .reason"; }
GONE_ON_ALL="commits no remote has, on a branch, a tag or a detached HEAD"
while IFS='|' read -r path want; do
  got=$(kr "$path")
  [[ "$got" == *"$want"* ]] && pass "kept $path: $want" || fail "kept $path" "want *$want* got: $got"
done <<ROWS
e0000001/tmp/dirty|dirty: tracked files changed
e0000001/tmp/ahead|ahead: $GONE_ON_ALL
e0000001/tmp/detached|detached: $GONE_ON_ALL
e0000001/tmp/tagonly|tagonly: $GONE_ON_ALL
e0000001/tmp/stash|stash: a stash
e0000001/tmp/hidden-au|hidden-au: files marked skip-worktree or assume-unchanged
e0000001/tmp/hidden-sw|hidden-sw: files marked skip-worktree or assume-unchanged
e0000001/tmp/noremote|noremote: commits and no remote
e0000001/tmp/worktree|worktree/wt: a worktree outside the entry: $TMP/mainrepo
e0000001/tmp/nested|nested/a/b/c: tracked files changed
e0000001/tmp/untracked|untracked: untracked files
e0000001/tmp/bare.git|bare.git: commits and no remote
e0000001/tmp/badgit|badgit: git status --porcelain --untracked-files=normal --ignore-submodules=all failed: fatal: not a git repository
e0000001/tmp/filtered|filtered: a git filter is configured in the repo (filter.x.clean)
e0000001/tmp/filtered-inc|filtered-inc: a git filter is configured in the repo (filter.y.clean)
e0000001/tmp/signed|signed: a stash
e0000001/tmp/freshinside|freshinside/sub/fresh.txt changed 0.0 days ago
e0000001/tmp/bazelbusy|Bazel output base $P2: its server is running
e0000001/tmp/procdir|pid $CWDPID's working folder is inside
e0000001/tmp/fifo|a socket, fifo or device
e0000001/tmp/fifodir|fifodir/pipe is a socket, fifo or device
e0000001/tmp/xjob|live job f0000002's worktreePath is inside
f0000002/tmp/work|live job f0000002's cwd is inside
a0000003/tmp/hcwd|live job a0000003's cwd is inside
c0000005/tmp/deep|is nested deeper than 128 folders
ROWS
[ ! -e "$TMP/pwned-filter" ] && [ ! -e "$TMP/pwned-gpg" ] && pass "listing ran no repo's clean filter and no gpg.program" \
  || fail "repo code ran" "$(ls "$TMP" | grep pwned)"
[ "$(jqr "$OUT" .young)" = 1 ] && pass "an entry newer than 7 days by its own mtime is only counted" || fail "young" "$(jqr "$OUT" .young)"
[ "$(jqr "$OUT" '.skipped_jobs | map(join(": ")) | join(";")')" = "b0000004: tmp is a symlink, not a folder" ] \
  && pass "a job whose tmp is a link is skipped" || fail "skipped" "$(jqr "$OUT" .skipped_jobs)"
[[ "$(jqr "$OUT" '.live_jobs | map(join(" ")) | join(";")')" == "a0000003 active 0.0 h ago;f0000002 pid 4343" ]] \
  && pass "live: a pid from claude agents, or activity within 24 h" || fail "live jobs" "$(jqr "$OUT" .live_jobs)"
TXT=$(dsf prune --jobs "$PJ" --root "$PB")
[[ "$TXT" == *"Digest $DIG."* && "$TXT" == *"To delete exactly these: python3 "*" prune --apply $DIG --now $FUT.0 --jobs $PJ --root $PB" ]] \
  && [[ "$TXT" == *"Ages count from --now $FUT.0 ("*" UTC), not the clock"* ]] \
  && pass "the text names --now, the digest and the exact command, --apply right after prune" || fail "prune text" "$TXT"
[ "$(printf '%s\n' "$TXT" | grep -c '^keep .*e0000001/tmp/clean: forged$')" = 0 ] && [[ "$TXT" == *"c0000005/tmp/forge\\nkeep"* ]] \
  && pass "a name holding a newline prints as a literal on its own line: no forged row" || fail "forged row" "$TXT"
OUT3=$(PYTHONIOENCODING=ascii dsf prune --jobs "$PJ" --root "$PB" 2>&1); RC=$?
[ "$RC" = 0 ] && [[ "$OUT3" == *'caf\'* && "$OUT3" != *Traceback* ]] \
  && pass "a name stdout cannot encode prints escaped, with no traceback" || fail "unencodable name" "rc=$RC $(printf '%s' "$OUT3" | tail -3)"
rule_prefix() {  # rule_prefix VERB: the shipped ask rule's command prefix for that verb
  local r; r=$(jq -r --arg v "$1" '.permissions.ask[] | select(startswith("Bash(python3 ~/.claude/disk-space.py " + $v))' "$REPO/config/settings.json")
  r=${r#Bash(}; printf '%s' "${r%:\*)}"
}
mkdir -p "$HOME/.claude"; cp "$DS" "$HOME/.claude/disk-space.py"
CMD=$(python3 "$HOME/.claude/disk-space.py" prune --now "$FUT" --jobs "$PJ" --root "$PB" | sed -n 's/^To delete exactly these: //p')
RP=$(rule_prefix "prune --apply")
[[ -n "$RP" && "$CMD" == "$RP $DIG "* ]] && pass "installed, the printed command is one the ask rule names: $RP" || fail "rule prefix" "rule=$RP cmd=$CMD"
OUT2=$(dsf prune --jobs "$PJ" --root "$PB" --allow-untracked --json)
[[ " $(jqr "$OUT2" '[.targets[].rel] | join(" ")') " == *" e0000001/tmp/untracked "* && "$(jqr "$OUT2" .digest)" != "$DIG" ]] \
  && pass "--allow-untracked lists the untracked clone, under another digest" || fail "allow-untracked" "$(jqr "$OUT2" '[.targets[].rel]')"

echo ""
echo "=== prune: ctime counts, since tar -x, cp -p and rsync -a set mtime back ==="
PJ2="$TMP/pj2"; mkdir -p "$PJ2/d0000007/tmp/extracted/sub"; printf '{"cwd":"/"}' > "$PJ2/d0000007/state.json"
: > "$PJ2/d0000007/tmp/extracted/sub/f"; age 30 "$PJ2/d0000007/tmp/extracted/sub/f" "$PJ2/d0000007/tmp/extracted/sub" "$PJ2/d0000007/tmp/extracted"
OUT2=$(ds prune --jobs "$PJ2" --root "$PB" --json)
[ "$(jqr "$OUT2" '.targets | length') $(jqr "$OUT2" .young)" = "0 1" ] \
  && pass "an entry whose mtimes are 30 days back but which was made today is young" || fail "ctime" "$(jqr "$OUT2" '[.targets[].rel, .young]')"
D0=$(jqr "$OUT2" .digest)
OUT2=$(CLAUDE_DISK_SPACE_NOW=$FUT ds prune --jobs "$PJ2" --root "$PB" --json)
[ "$(jqr "$OUT2" '[.now, .young, .digest] | map(tostring) | join(" ")')" = "null 1 $D0" ] \
  && pass "the old CLAUDE_DISK_SPACE_NOW does nothing" || fail "env clock" "$(jqr "$OUT2" '[.now, .young, .digest]')"
OUT2=$(ds prune --jobs "$PJ2" --root "$PB" --now "$(date +%s)" --json)
[ "$(jqr "$OUT2" '.targets | length')" = 0 ] && [ "$(jqr "$OUT2" .digest)" != "$D0" ] \
  && pass "the same listing with --now has another digest, so an apply must repeat it" || fail "now in digest" "$OUT2"
BADNOW=""
for v in x inf nan 0 -5; do
  OUT2=$(ds prune --jobs "$PJ2" --root "$PB" --now "$v" 2>&1); RC=$?
  [ "$RC" = 2 ] && [[ "$OUT2" == *"not a time in epoch seconds: $v"* ]] || BADNOW="$BADNOW [$v: rc=$RC]"
done
[ -z "$BADNOW" ] && pass "--now refuses x, inf, nan, 0 and -5" || fail "--now values" "$BADNOW"
pym() {  # pym CODE: run CODE with the script under test imported as m
  python3 -c 'import importlib.util, sys
spec = importlib.util.spec_from_file_location("ds", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
exec(sys.argv[2])' "$DS" "$1"
}
OUT2=$(E2="$PJ2/d0000007/tmp/extracted" pym 'import os, time
e = os.environ["E2"]; st = os.lstat(e); now = time.time()
try:
    m.survey(e, st.st_dev, now - 7 * 86400, now, "x"); print("passed")
except m.Keep as k:
    print("keep:", k)')
[[ "$OUT2" == "keep: x/sub changed 0.0 days ago" ]] && pass "inside an entry too: a ctime from today keeps it" || fail "ctime inside" "$OUT2"

echo ""
echo "=== the first re-check, before the quarantine rename: an output base whose server started keeps it ==="
mkdir -p "$TMP/ce/e/ws"
OUT2=$(CE="$TMP/ce" pym 'import os, types
d = os.environ["CE"]; st = os.lstat(d)
ctx = types.SimpleNamespace(cutoff=float("inf"), unreadable=[], protected=[], cwds=[], cwd_note="", jobs_note="",
    bases=[{"name": "x", "ws_real": os.path.realpath(d + "/e/ws"), "server": "running", "pid": 7, "users": ""}])
job = {"tmp": d, "tmp_real": os.path.realpath(d), "dev": st.st_dev, "live": False}
print(m.check_entry(ctx, job, "e", cheap=True)[:2])')
[ "$OUT2" = "('keep', 'Bazel output base x: its server is running (pid 7)')" ] \
  && pass "kept before any rename, so a running build never sees its workspace move" || fail "cheap check bases" "$OUT2"

echo ""
echo "=== deletion helpers: chmod never through a link; a tree too deep is an error, not a crash ==="
mkdir -p "$TMP/cm/real" "$TMP/cm/target"; chmod 000 "$TMP/cm/target"; ln -s "$TMP/cm/target" "$TMP/cm/lnk"
OUT2=$(CM="$TMP/cm" pym 'import os
d = os.environ["CM"]; fd = os.open(d, os.O_RDONLY); st = os.lstat(os.path.join(d, "real"))
try:
    m.chmod_dir(fd, "lnk", st); print("chmodded")
except OSError as e:
    print("refused")
print(oct(os.stat(os.path.join(d, "target")).st_mode & 0o777))')
[ "$OUT2" = "refused"$'\n'"0o0" ] \
  && pass "chmod_dir refuses a name that is now a link, and its target keeps mode 000" || fail "chmod through link" "$OUT2"
chmod 700 "$TMP/cm/target"
mkdir -p "$TMP/rt/deep"; (cd "$TMP/rt/deep" && mkdir -p "$(printf 'a/%.0s' $(seq 1 100))")
OUT2=$(RT="$TMP/rt" pym 'import os, sys
d = os.environ["RT"]; fd = os.open(d, os.O_RDONLY); st = os.lstat(os.path.join(d, "deep"))
sys.setrecursionlimit(80)
try:
    m.delete_at(fd, "deep", (st.st_dev, st.st_ino)); print("deleted")
except OSError as e:
    print("error:", e.strerror)' 2>&1)
[[ "$OUT2" == "error: nested too deep to delete" ]] && pass "a tree deeper than the stack: an error naming why, no RecursionError" || fail "recursion" "$OUT2"
OUT2=$(QD="$TMP/qd" pym 'import itertools, os
d = os.environ["QD"]; os.makedirs(d)
open(os.path.join(d, "e"), "w").write("entry")
taken = os.path.join(d, "%s%d-00000000-e" % (m.QUARANTINE, os.getpid())); open(taken, "w").write("precious")
seq = itertools.chain([bytes(4)], itertools.repeat(b"\x01" * 4)); m.os.urandom = lambda n: next(seq)
st = os.stat(d)
r = m.pinned_delete(d, (st.st_dev, st.st_ino), "e", lambda q, st0: (False, "no", None))
print(r[0], open(taken).read(), open(os.path.join(d, "e")).read())' 2>&1)
[ "$OUT2" = "kept precious entry" ] && pass "a quarantine name already taken is passed over, not overwritten" || fail "quarantine clash" "$OUT2"
OUT2=$(QD="$TMP/qd" pym 'import os
fd = os.open(os.environ["QD"], os.O_RDONLY)
for n in ("lost", "x" * 240):
    print(m.QUARANTINE_RE.match(m.quarantine_name(fd, n)).group(1) == n)')
[ "$OUT2" = "True"$'\n'"False" ] && pass "a quarantine name carries the first name when it fits in 255 bytes" || fail "quarantine name" "$OUT2"

echo ""
echo "=== prune --apply: only with the listing's digest; each entry quarantined and checked again ==="
exists_all() { local p; for p in "$@"; do [ -e "$p" ] || [ -L "$p" ] || { echo "$p"; return 1; }; done; }
ALL_TARGETS="$E/clean $E/linkentry $E/linkout $E/plainfile $E/raced $F/other $PB/$P1"
OUT=$(dsf prune --apply 0000000000000000 --jobs "$PJ" --root "$PB" 2>&1); RC=$?
# shellcheck disable=SC2086
[ "$RC" = 1 ] && [[ "$OUT" == *"Nothing deleted: this listing's digest is $DIG, not 0000000000000000"* ]] && exists_all $ALL_TARGETS >/dev/null \
  && pass "a wrong digest deletes nothing" || fail "wrong digest" "rc=$RC $(exists_all $ALL_TARGETS) $OUT"
for args in "prune --jobs $PJ --root $PB --apply $DIG" "prune --apply=$DIG --jobs $PJ --root $PB" "prune --app $DIG --jobs $PJ --root $PB"; do
  # shellcheck disable=SC2086
  OUT=$(dsf $args 2>&1); RC=$?
  # shellcheck disable=SC2086
  [ "$RC" = 2 ] && [[ "$OUT" == *"--apply goes right after"* ]] && exists_all $ALL_TARGETS >/dev/null \
    && pass "refused, nothing deleted: ${args%% --jobs*}${args##*"$PB"}" || fail "misplaced --apply" "rc=$RC $OUT"
done
GO="$TMP/go"
CLAUDE_DISK_SPACE_TEST_PAUSE="$GO" python3 "$DS" prune --apply "$DIG" --now "$FUT" --jobs "$PJ" --root "$PB" > "$TMP/apply.out" 2>&1 & APID=$!
for _ in $(seq 1200); do [ -e "$GO.ready" ] && break; sleep 0.1; done
echo three >> "$E/raced/f"   # after the digest matched: only the re-check can see it
: > "$GO"; wait $APID; RC=$?; OUT=$(cat "$TMP/apply.out")
[ "$RC" = 0 ] && pass "apply exits 0" || fail "apply rc" "rc=$RC $OUT"
[[ "$OUT" == *"kept at the re-check: e0000001/tmp/raced: raced: tracked files changed"* && -d "$E/raced" ]] \
  && pass "an entry made dirty after the listing is kept at the re-check, under its own name again" || fail "re-check" "$OUT"
[[ "$OUT" == *"unlinked e0000001/tmp/linkentry (a link; its target stays)"* ]] && pass "a link entry is reported unlinked" || fail "unlinked" "$OUT"
GONE=""; for p in "$E/clean" "$E/linkentry" "$E/linkout" "$E/plainfile" "$F/other" "$PB/$P1"; do { [ -e "$p" ] || [ -L "$p" ]; } && GONE="$GONE $p"; done
[ -z "$GONE" ] && [[ "$OUT" == *"deleted Bazel output base $P1"* ]] \
  && pass "the eligible entries and the clone's read-only output base are gone" || fail "deleted" "left:$GONE $OUT"
LEFT=$(exists_all "$E/dirty" "$E/ahead" "$E/detached" "$E/tagonly" "$E/stash" "$E/hidden-au/f" "$E/hidden-sw/f" "$E/noremote" \
  "$E/worktree/wt" "$E/nested/a/b/c/f" "$E/untracked" "$E/bare.git" "$E/badgit/file" "$E/filtered" "$E/filtered-inc/f" "$E/signed" "$E/xjob/sub" \
  "$E/freshinside/sub/fresh.txt" "$E/bazelbusy/ws" "$E/procdir/inner" "$E/young" "$F/work/sub" "$H/hcwd" "$C5/deep" \
  "$TMP/outside2/keep" "$TMP/outside3/keep" "$TMP/outside4/old" "$PJ/notes.txt" "$PJ/deadbeef" "$PJ/b0000004/tmp" \
  "$PB/$P2" "$PB/$P3" "$PB/$P4" "$PB/$P5" "$PB/$P6" "$PB/$P7" "$PB/$P9" "$PB/cache/x" "$PB/install/x" "$TMP/mainrepo/f" "$E/fifo" "$E/fifodir/pipe")
[ -z "$LEFT" ] && pass "every kept entry, each link's target, the strays, the other bases, cache/ and install/ are still there" || fail "kept" "missing: $LEFT"
LEFT=$(for j in e0000001 f0000002 a0000003 c0000005; do exists_all "$PJ/$j/state.json" "$PJ/$j/timeline.jsonl" "$PJ/$j/tmp"; done)
[ -z "$LEFT" ] && pass "state.json, timeline.jsonl and every job folder stay" || fail "job files" "missing: $LEFT"
[ -z "$(find "$PJ" "$PB" -name '.disk-space-quarantine-*' 2>/dev/null)" ] && pass "no quarantine name is left behind" \
  || fail "quarantine left" "$(find "$PJ" "$PB" -name '.disk-space-quarantine-*')"
[ ! -e "$TMP/pwned-filter" ] && [ ! -e "$TMP/pwned-gpg" ] && pass "nor did the apply run a repo's filter or gpg.program" || fail "repo code ran at apply" ""

echo ""
echo "=== prune --apply: a folder swapped in during the git check is not deleted (A1) ==="
# A stand-in git that, once the digest has matched, swaps the folder it is asked about for a clone
# holding unpushed work, as the review's reproduction did.
PJ4="$TMP/pj4" E4="$TMP/pj4/d0000006/tmp"; mkdir -p "$E4"; printf '{"cwd":"/"}' > "$PJ4/d0000006/state.json"
clone "$E4/victim"; clone "$TMP/dirtyclone"; in_ "$TMP/dirtyclone" $G commit -q --allow-empty -m unpushed; echo mine > "$TMP/dirtyclone/precious.txt"
REALGIT=$(command -v git); GO4="$TMP/go4"; mkdir -p "$TMP/shim"
cat > "$TMP/shim/git" <<SH
#!/usr/bin/env bash
if [ -e "$GO4.ready" ] && [ ! -e "$TMP/shim.done" ] && [[ " \$* " == *" worktree list "* ]]; then
  d=""; p=""; for a in "\$@"; do [ "\$p" = -C ] && d=\$a; p=\$a; done
  if [ -n "\$d" ]; then : > "$TMP/shim.done"; mv "\$d" "$TMP/away"; mv "$TMP/dirtyclone" "\$d"; fi
fi
exec "$REALGIT" "\$@"
SH
chmod +x "$TMP/shim/git"
D4=$(dsf prune --jobs "$PJ4" --root "$PB" --json | jq -r .digest)
CLAUDE_DISK_SPACE_TEST_PAUSE="$GO4" PATH="$TMP/shim:$PATH" python3 "$DS" prune --apply "$D4" --now "$FUT" --jobs "$PJ4" --root "$PB" > "$TMP/apply4.out" 2>&1 & APID=$!
for _ in $(seq 1200); do [ -e "$GO4.ready" ] && break; sleep 0.1; done
: > "$GO4"; wait $APID; OUT=$(cat "$TMP/apply4.out")
[ -e "$TMP/shim.done" ] && [ -f "$E4/victim/precious.txt" ] && [ -f "$TMP/away/f" ] && [[ "$OUT" == *"not the inode that was checked"* ]] \
  && pass "the swapped-in clone survives, back under the entry's name, and the checked one too" || fail "A1 swap" "$(ls "$E4" "$E4/victim" 2>&1) $OUT"

echo ""
echo "=== prune --apply stopped by TERM or HUP during the re-check: the entry goes back under its name ==="
PJ6="$TMP/pj6" E6="$TMP/pj6/e0000006/tmp"; mkdir -p "$E6"; printf '{"cwd":"/"}' > "$PJ6/e0000006/state.json"
mkdir -p "$TMP/shim6"
cat > "$TMP/shim6/git" <<SH
#!/usr/bin/env bash
if [ -e "\$GO6.ready" ] && [ ! -e "\$GO6.sent" ] && [[ " \$* " == *" worktree list "* ]]; then
  : > "\$GO6.sent"; kill -"\$SIG6" "\$PPID"; sleep 2
fi
exec "$REALGIT" "\$@"
SH
chmod +x "$TMP/shim6/git"
for sig in TERM HUP; do
  clone "$E6/victim6"; GO6="$TMP/go6-$sig"
  D6=$(dsf prune --jobs "$PJ6" --root "$PB" --json | jq -r .digest)
  GO6=$GO6 SIG6=$sig CLAUDE_DISK_SPACE_TEST_PAUSE="$GO6" PATH="$TMP/shim6:$PATH" python3 "$DS" prune --apply "$D6" --now "$FUT" --jobs "$PJ6" --root "$PB" > "$TMP/apply6.out" 2>&1 & APID=$!
  for _ in $(seq 1200); do [ -e "$GO6.ready" ] && break; sleep 0.1; done
  : > "$GO6"; wait $APID; RC=$?
  LEFT6=$(find "$E6" -maxdepth 1 -name '.disk-space-quarantine-*')
  [ -e "$GO6.sent" ] && [ "$RC" != 0 ] && [ -f "$E6/victim6/f" ] && [ -z "$LEFT6" ] \
    && pass "$sig: stopped (rc $RC), victim6 back under its name, no quarantine name left" || fail "$sig" "rc=$RC sent=$([ -e "$GO6.sent" ] && echo y) left=$LEFT6 $(cat "$TMP/apply6.out")"
  [ -n "$LEFT6" ] && mv "$LEFT6" "$TMP/moved-$sig"   # so the next pass starts clean
  [ -d "$E6/victim6" ] && mv "$E6/victim6" "$TMP/victim6-$sig"
done

echo ""
echo "=== a quarantine name left behind is listed with the mv that restores it, and never deleted ==="
QA="$E6/.disk-space-quarantine-123-abcdef01-lost" QB="$E6/.disk-space-quarantine-123-abcdef02-here" QC="$E6/.disk-space-quarantine-123-abcdef03"
mkdir -p "$QA" "$QB" "$QC" "$E6/here"; : > "$QA/f"
OUT=$(dsf prune --jobs "$PJ6" --root "$PB" --json)
rest() { jqr "$OUT" ".quarantined[] | select(.path == \"$1\") | .restore"; }
[ "$(jqr "$OUT" '[.targets[].name] | join(" ")')" = "here" ] && [ "$(rest "$QA")" = "mv -n -- $QA $E6/lost" ] \
  && [[ "$(rest "$QB")" == *"here exists again"* && "$(rest "$QC")" == *"rename it back by hand"* ]] \
  && pass "listed, not targets: the mv when the first name is free, by hand when it is taken or unknown" || fail "leftovers" "$OUT"
TXT=$(dsf prune --jobs "$PJ6" --root "$PB")
[[ "$TXT" == *"Never deleted here"*"mv -n -- $QA $E6/lost"* ]] && pass "the text names it too" || fail "leftover text" "$TXT"
dsf prune --apply "$(jqr "$OUT" .digest)" --jobs "$PJ6" --root "$PB" >/dev/null 2>&1
[ -f "$QA/f" ] && [ -d "$QB" ] && [ -d "$QC" ] && [ ! -e "$E6/here" ] && pass "an apply deletes the listed entry and none of them" || fail "leftovers kept" "$(ls -a "$E6")"

echo ""
echo "=== prune --apply: a rename refused (tmp mode 555) keeps that entry and goes on ==="
PJ7="$TMP/pj7"; for j in 10000008 20000009; do mkdir -p "$PJ7/$j/tmp"; printf '{"cwd":"/"}' > "$PJ7/$j/state.json"; done
fill "$PJ7/10000008/tmp/plainA" 4096; fill "$PJ7/20000009/tmp/plainB" 4096; chmod 555 "$PJ7/10000008/tmp"
if [ -w "$PJ7/10000008/tmp" ]; then
  echo "  SKIP: a mode 555 folder is still writable here (root): no refused rename to test"
else
  D7=$(dsf prune --jobs "$PJ7" --root "$PB" --json | jq -r .digest)
  OUT=$(dsf prune --apply "$D7" --jobs "$PJ7" --root "$PB" 2>&1); RC=$?
  [ "$RC" = 0 ] && [[ "$OUT" == *"kept at the re-check: 10000008/tmp/plainA: could not rename (Permission denied)"* ]] \
    && [ -f "$PJ7/10000008/tmp/plainA" ] && [ ! -e "$PJ7/20000009/tmp/plainB" ] \
    && pass "kept: could not rename, and the next target is still deleted" || fail "refused rename" "rc=$RC $OUT"
fi
chmod 755 "$PJ7/10000008/tmp"

echo ""
echo "=== bazel --sweep: output bases whose workspace is gone, whose server is not running, no process uses ==="
QBASE="$PB/.disk-space-quarantine-9-abcdef04-$P3"; mkdir -p "$QBASE"; printf '%s' "$TMP/gone-ws" > "$QBASE/DO_NOT_BUILD_HERE"
OUT=$(ds bazel --sweep --root "$PB" --json); SD=$(jqr "$OUT" .digest)
[ "$(jqr "$OUT" '[.targets[].name] | join(" ")')" = $P3 ] \
  && pass "only the orphan: not a live workspace, an unknown one, a running server, a leftover, cache/ or install/" || fail "sweep targets" "$(jqr "$OUT" .targets)"
[[ "$(jqr "$OUT" '.quarantined[0].restore')" == "$P3 exists again: rename it back by hand" ]] \
  && pass "a leftover base in the root is listed, not swept" || fail "sweep leftover" "$(jqr "$OUT" .quarantined)"
OUT=$(ds bazel --root "$PB" --json)
[ "$(jqr "$OUT" ".bases[] | select(.name == \"$P9\") | .workspace_state")" = unknown ] \
  && pass "a DO_NOT_BUILD_HERE with a trailing space names an unknown workspace, never a gone one" || fail "marker space" "$(jqr "$OUT" ".bases[] | select(.name == \"$P9\")")"
bu() { jqr "$OUT" ".bases[] | select(.name == \"$1\") | .users"; }
[ "$(bu $P6)" = "pid $P6PID's working folder is inside" ] && [ "$(bu $P7)" = "pid $P7PID's command line names it" ] \
  && pass "a base a process works in, or whose path a command line names, is in use, whatever server.pid.txt says" || fail "base users" "$(bu $P6) / $(bu $P7)"
OUT=$(bash -c 'python3 "$1" bazel --sweep --root "$2" --json; exit $?' "names $PB/$P3" "$DS" "$PB")
[ "$(jqr "$OUT" '[.targets[].name] | join(" ")')" = $P3 ] \
  && pass "the shell that ran it names the base: that is no use of it (P7, an unrelated process, is above)" || fail "caller names the base" "$(jqr "$OUT" ".bases[] | select(.name == \"$P3\") | .users")"
CMD=$(python3 "$HOME/.claude/disk-space.py" bazel --sweep --root "$PB" | sed -n 's/^To delete exactly these: //p')
RP=$(rule_prefix "bazel --sweep --apply")
[[ -n "$RP" && "$CMD" == "$RP $SD "* ]] && pass "installed, the sweep command is one the ask rule names: $RP" || fail "sweep rule prefix" "rule=$RP cmd=$CMD"
OUT=$(ds bazel --sweep --apply 0000000000000000 --root "$PB" 2>&1); RC=$?
[ "$RC" = 1 ] && [ -d "$PB/$P3" ] && pass "a wrong digest sweeps nothing" || fail "sweep wrong digest" "rc=$RC $OUT"
OUT=$(ds bazel --root "$PB" --sweep --apply "$SD" 2>&1); RC=$?
[ "$RC" = 2 ] && [ -d "$PB/$P3" ] && pass "--apply not right after bazel --sweep: refused" || fail "sweep misplaced" "rc=$RC $OUT"
GO="$TMP/go2"
CLAUDE_DISK_SPACE_TEST_PAUSE="$GO" python3 "$DS" bazel --sweep --apply "$SD" --root "$PB" > "$TMP/sweep.out" 2>&1 & APID=$!
for _ in $(seq 1200); do [ -e "$GO.ready" ] && break; sleep 0.1; done
mkdir "$TMP/gone-ws"; : > "$GO"; wait $APID; OUT=$(cat "$TMP/sweep.out"); rmdir "$TMP/gone-ws"
[[ "$OUT" == *"kept at the re-check: Bazel output base $P3: its workspace is exists"* ]] && [ -d "$PB/$P3" ] \
  && pass "a workspace back after the listing keeps its base at the re-check" || fail "sweep re-check" "$OUT"
if [ -r "$PB/$P3/locked" ]; then fail "a mode 000 folder is still readable (root?): the sweep below proves nothing about it" ""; fi
OUT=$(ds bazel --sweep --apply "$SD" --root "$PB" 2>&1); RC=$?
[ "$RC" = 0 ] && [ ! -e "$PB/$P3" ] && [ -z "$(exists_all "$PB/$P2" "$PB/$P4" "$PB/$P5" "$PB/$P6" "$PB/$P7" "$PB/$P9" "$QBASE" "$PB/cache/x" "$PB/install/x")" ] \
  && pass "the orphan's read-only and mode 000 folders are gone; nothing else is" || fail "sweep" "rc=$RC $OUT"

echo ""
echo "=== clone: a clone in your home folder and its output bases, the same checks, no age test ==="
CL="$HOME/code"; mkdir -p "$CL"
clone "$CL/prclone"; pbase $P8 "$CL/prclone"
clone "$CL/dirtyclone"; echo two >> "$CL/dirtyclone/f"
clone "$CL/busyclone"
clone "$CL/cwdclone"; mkdir -p "$CL/cwdclone/sub"; (cd "$CL/cwdclone/sub" && exec sleep 300) & SLEEPERS="$SLEEPERS $!"; CLPID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do lsof -n -P -d cwd -p "$CLPID" 2>/dev/null | grep -q cwdclone && break; sleep 0.2; done
cl() { ds clone "$@" --jobs "$PJ" --root "$PB"; }
OUT=$(cl "$CL/prclone" --json)
CD=$(jqr "$OUT" .digest)
[ "$(jqr "$OUT" '[.targets[].path, (.targets[].bases[].name)] | join(" ")')" = "$CL/prclone $P8" ] \
  && pass "made today and clean: listed, with the output base whose DO_NOT_BUILD_HERE names it" || fail "clone list" "$OUT"
QL="$CL/.disk-space-quarantine-7-abcdef05-prclone2"; mkdir -p "$QL"
[ "$(cl "$CL/prclone" --json | jq -r ".quarantined[] | select(.path == \"$QL\") | .restore")" = "mv -n -- $QL $CL/prclone2" ] \
  && pass "a leftover beside the clone is listed with its mv" || fail "clone leftover" "$(cl "$CL/prclone" --json | jq -c .quarantined)"
# The retry lands on the stopped clone's own name, now gone: it names the leftover there too.
OUTG=$(cl "$CL/prclone2" 2>&1); RCG=$?
[[ $RCG != 0 && "$OUTG" == *"mv -n -- $QL $CL/prclone2"* && "$OUTG" == *"Nothing deleted"* ]] \
  && pass "clone on the stopped clone's own name names its leftover and the mv" || fail "clone retry leftover" "rc=$RCG $OUTG"
for row in "dirtyclone|dirtyclone: tracked files changed" "busyclone|live job f0000002's originCwd is inside" "cwdclone|pid $CLPID's working folder is inside"; do
  n=${row%%|*}; want=${row#*|}; got=$(cl "$CL/$n" --json | jq -r '.kept[0].reason')
  [[ "$got" == *"$want"* ]] && pass "clone kept: $want" || fail "clone $n" "want *$want* got: $got"
done
mkdir -p "$CL/notaclone" "$HOME/.claude/jobs/abcdef01/tmp/x/.git"; ln -s "$CL/prclone" "$CL/linkclone"
for row in "$TMP/tpl|is not inside your home folder" "$HOME|is not inside your home folder" "$HOME/.claude|holds ~/.claude" \
           "$HOME/.claude/jobs|is in ~/.claude, outside a job's tmp" "$CL/notaclone|holds no .git" "$CL/linkclone|is not a folder"; do
  p=${row%%|*}; want=${row#*|}; OUT=$(cl "$p" 2>&1); RC=$?
  [ "$RC" = 1 ] && [[ "$OUT" == *"$want"* ]] && pass "refused: ${p#"$TMP/"} $want" || fail "clone refusal $p" "rc=$RC $OUT"
done
OUT=$(cl "$HOME/.claude/jobs/abcdef01/tmp/x" 2>&1)
[[ "$OUT" != *"not a clone this deletes"* ]] && pass "a clone in a job's tmp is one it takes" || fail "job tmp clone" "$OUT"
CMD=$(python3 "$HOME/.claude/disk-space.py" clone "$CL/prclone" --jobs "$PJ" --root "$PB" | sed -n 's/^To delete exactly these: //p')
RP=$(rule_prefix "clone --apply")
[[ -n "$RP" && "$CMD" == "$RP $CD $CL/prclone "* ]] && pass "installed, the clone command is one the ask rule names: $RP" || fail "clone rule prefix" "rule=$RP cmd=$CMD"
for jd in "$TMP/nojobs" "$PJ/notes.txt"; do
  got=$(ds clone "$CL/prclone" --jobs "$jd" --root "$PB" --json | jq -r '.kept[0].reason')
  [[ "$got" == "the jobs folder $jd cannot be read ("*"), so which sessions are live is unknown" ]] \
    && pass "clone kept: --jobs ${jd#"$TMP/"} cannot be read" || fail "clone jobs $jd" "$got"
done
H4="$TMP/h4"; mkdir -p "$H4"; clone "$H4/c"
[ "$(HOME="$H4" python3 "$DS" clone "$H4/c" --root "$PB" --json | jq -r '.targets | length')" = 1 ] \
  && pass "clone: the default jobs folder missing means no jobs, so it is listed" || fail "default jobs missing" ""
# ~/.claude a link into a dotfiles clone (N1): refused, and an apply with any digest deletes nothing.
H2="$TMP/h2"; mkdir -p "$H2"; clone "$H2/dot"; mkdir -p "$H2/dot/claude/jobs/abcdef02/tmp"; printf '{}' > "$H2/dot/claude/jobs/abcdef02/state.json"
printf '/claude/\n' >> "$H2/dot/.git/info/exclude"; ln -s dot/claude "$H2/.claude"
OUT=$(HOME="$H2" python3 "$DS" clone "$H2/dot" --root "$PB" 2>&1); RC=$?
D2=$(HOME="$H2" python3 "$DS" clone "$H2/dot" --root "$PB" --json 2>/dev/null | jq -r '.digest // empty')
HOME="$H2" python3 "$DS" clone --apply "${D2:-0000000000000000}" "$H2/dot" --root "$PB" >/dev/null 2>&1
[ "$RC" = 1 ] && [[ "$OUT" == *"is or holds ~/.claude"* ]] && [ -f "$H2/dot/claude/jobs/abcdef02/state.json" ] \
  && pass "a clone ~/.claude links into is refused, and its state.json stays" || fail "dotfiles clone" "rc=$RC $OUT"
clone "$H2/dot/claude/proj"
OUT=$(HOME="$H2" python3 "$DS" clone "$H2/dot/claude/proj" --root "$PB" 2>&1); RC=$?
[ "$RC" = 1 ] && [[ "$OUT" == *"is in ~/.claude, outside a job's tmp"* ]] \
  && pass "a clone inside ~/.claude by its link's target: refused" || fail "inside linked ~/.claude" "rc=$RC $OUT"
H3="$TMP/h3"; mkdir -p "$H3"; clone "$H3/.claude"; clone "$H3/.claude/proj"
OUT=$(HOME="$H3" python3 "$DS" clone "$H3/.claude" --root "$PB" 2>&1); RC=$?
[ "$RC" = 1 ] && [[ "$OUT" == *"is or holds ~/.claude"* ]] && pass "~/.claude itself, a clone: refused" || fail "~/.claude clone" "rc=$RC $OUT"
if [ -d "$H3/.CLAUDE" ]; then
  OUT=$(HOME="$H3" python3 "$DS" clone "$H3/.CLAUDE" --root "$PB" 2>&1); RC=$?
  [ "$RC" = 1 ] && [[ "$OUT" == *"is or holds ~/.claude"* ]] && pass "~/.CLAUDE on a case-blind disk: refused" || fail "~/.CLAUDE" "rc=$RC $OUT"
  OUT=$(HOME="$H3" python3 "$DS" clone "$H3/.CLAUDE/proj" --root "$PB" 2>&1); RC=$?
  [ "$RC" = 1 ] && [[ "$OUT" == *"is in ~/.claude, outside a job's tmp"* ]] \
    && pass "~/.CLAUDE/proj on a case-blind disk: refused" || fail "~/.CLAUDE/proj" "rc=$RC $OUT"
else
  echo "  SKIP: case-sensitive disk, no ~/.CLAUDE to test"
fi
OUT=$(ds clone --apply 0000000000000000 "$CL/prclone" --jobs "$PJ" --root "$PB" 2>&1); RC=$?
[ "$RC" = 1 ] && [ -d "$CL/prclone" ] && [ -d "$PB/$P8" ] && pass "a wrong digest deletes no clone" || fail "clone wrong digest" "rc=$RC $OUT"
OUT=$(ds clone "$CL/prclone" --apply "$CD" --jobs "$PJ" --root "$PB" 2>&1); RC=$?
[ "$RC" = 2 ] && [ -d "$CL/prclone" ] && pass "--apply not right after clone: refused" || fail "clone misplaced" "rc=$RC $OUT"
OUT=$(ds clone --apply "$CD" "$CL/prclone" --jobs "$PJ" --root "$PB" 2>&1); RC=$?
[ "$RC" = 0 ] && [ ! -e "$CL/prclone" ] && [ ! -e "$PB/$P8" ] && [ -z "$(exists_all "$CL/dirtyclone/f" "$CL/busyclone" "$CL/cwdclone/sub")" ] \
  && pass "the clone and its output base are gone; the kept clones stay" || fail "clone apply" "rc=$RC $OUT"

echo ""
echo "=== transcripts: idle, oversized transcripts move aside, with a manifest; every guard keeps ==="
# Fixture: its own HOME-relative folders, its own jobs folder, a registry with real pids.
TP="$HOME/.claude/projects" TR="$HOME/.claude/sessions" TJ="$TMP/tjobs" TA="$HOME/.claude/transcripts-aside"
mkdir -p "$TP/-work-a" "$TP/-work-b" "$TR" "$TJ"; echo 0 > "$TMP/agents.rc"; printf '[]' > "$TMP/agents.json"
sleep 300 & SL1=$!; sleep 300 & SL2=$!; SLEEPERS="$SLEEPERS $SL1 $SL2"
sleep 0 & DEAD=$!; wait "$DEAD"
lstart() { TZ=UTC LC_ALL=C ps -o lstart= -p "$1"; }
tl() { ds transcripts --jobs "$TJ" --transcript-mb 1 "$@"; }
digest_of() { sed -n 's/.*Digest \([0-9a-f]\{16\}\)\.$/\1/p'; }
mkt() {  # mkt SLUG SID AGE_DAYS [FOLDER_FILE_AGE_DAYS]: a 2 MiB transcript; with a 4th argument, a session folder too
  local f="$TP/$1/$2.jsonl"; fill "$f" $((2 * MiB)); age "$3" "$f"
  if [ -n "${4:-}" ]; then mkdir -p "$TP/$1/$2/subagents"; printf 'sub %s\n' "$2" > "$TP/$1/$2/subagents/agent-1.jsonl"; age "$4" "$TP/$1/$2/subagents/agent-1.jsonl" "$TP/$1/$2/subagents" "$TP/$1/$2"; fi
}
reg() {  # reg PID SID [PROCSTART]: a registry row; with no third argument, no procStart key
  if [ $# = 3 ]; then jq -n --argjson p "$1" --arg s "$2" --arg t "$3" '{pid:$p,sessionId:$s,procStart:$t}' > "$TR/$1.json"
  else jq -n --argjson p "$1" --arg s "$2" '{pid:$p,sessionId:$s}' > "$TR/$1.json"; fi
}
sum() { cksum "$@" | awk '{print $1 ":" $2}' | tr '\n' ' '; }
S_BIG=aaaaaaaa-0000-4000-8000-000000000001    # big, idle 40 d, a session folder: moves
S_REG=bbbbbbbb-0000-4000-8000-000000000002    # live in the registry
S_JOB=cccccccc-0000-4000-8000-000000000003    # live job
S_YNG=dddddddd-0000-4000-8000-000000000004    # .jsonl written 1 d ago
S_YF=eeeeeeee-0000-4000-8000-000000000005     # .jsonl 40 d, a file in its folder written 1 d ago
S_SML=ffffffff-0000-4000-8000-000000000006    # under the size line
S_RUSE=11111111-0000-4000-8000-000000000007   # registry pid alive, procStart another process's
S_NOPS=22222222-0000-4000-8000-000000000008   # registry pid alive, no procStart
S_DEAD=33333333-0000-4000-8000-000000000009   # registry row, pid dead
S_EPERM=44444444-0000-4000-8000-00000000000a  # pid 1: alive, and not ours to signal
S_LATE=55555555-0000-4000-8000-00000000000b   # added later, for a second apply the same day
S_R1=66666666-0000-4000-8000-00000000000c     # the re-check test: a registry row appears after the listing
S_R2=77777777-0000-4000-8000-00000000000d     # a write appears after the listing
S_R3=88888888-0000-4000-8000-00000000000e     # a job appears after the listing
mkt -work-a $S_BIG 40 40; mkt -work-a $S_REG 40; mkt -work-b $S_JOB 40; mkt -work-b $S_YNG 1; mkt -work-b $S_YF 40 1
mkt -work-a $S_RUSE 40; mkt -work-a $S_NOPS 40; mkt -work-a $S_DEAD 40; mkt -work-a $S_EPERM 40
fill "$TP/-work-a/$S_SML.jsonl" 500000; age 100 "$TP/-work-a/$S_SML.jsonl"
reg "$SL1" $S_REG "$(lstart "$SL1")"
reg "$$" $S_RUSE "Mon Jan  1 00:00:00 2001"
reg "$SL2" $S_NOPS
reg "$DEAD" $S_DEAD "Mon Jan  1 00:00:00 2001"
[ -n "$(lstart 1)" ] && reg 1 $S_EPERM "$(lstart 1)"
mkdir -p "$TJ/c0000003"; printf '{"state":"working","sessionId":"%s"}\n' $S_JOB > "$TJ/c0000003/state.json"
: > "$TJ/c0000003/timeline.jsonl"
printf '[{"id":"c0000003","pid":4343,"state":"working"}]' > "$TMP/agents.json"
OUT=$(tl); DG=$(printf '%s\n' "$OUT" | digest_of)
listed() { printf '%s\n' "$OUT" | grep -c "^move .*$TP/$1/$2.jsonl\$"; }
kept() { printf '%s\n' "$OUT" | grep -c "^keep .*$TP/$1/$2.jsonl: $3"; }
[ "$(listed -work-a $S_BIG)" = 1 ] && printf '%s\n' "$OUT" | grep "^move .*$S_BIG.jsonl" | grep -q "idle  40.0 d.*with session folder" \
  && pass "a big, idle, unguarded transcript is listed with its idle days and its session folder" || fail "candidate listed" "$OUT"
[ "$(listed -work-a $S_DEAD)" = 1 ] && [ "$(listed -work-a $S_RUSE)" = 1 ] \
  && pass "a registry row whose pid is dead, or alive with another process's procStart (a reused pid), does not keep it" || fail "dead / reused pid" "$OUT"
[ "$(kept -work-a $S_REG 'live in the sessions registry')" = 1 ] && pass "guard registry: a live pid with its own procStart keeps the transcript" || fail "guard registry" "$OUT"
[ "$(kept -work-a $S_NOPS 'live in the sessions registry')" = 1 ] && pass "a live pid with no procStart counts as live" || fail "no procStart" "$OUT"
if [ -n "$(lstart 1)" ]; then
  [ "$(kept -work-a $S_EPERM 'live in the sessions registry')" = 1 ] && pass "a pid we may not signal (EPERM, pid 1) counts as alive" || fail "EPERM" "$OUT"
fi
[ "$(kept -work-b $S_JOB 'live job c0000003')" = 1 ] && pass "guard jobs: a live job whose state.json names the session keeps it" || fail "guard jobs" "$OUT"
[ "$(kept -work-b $S_YNG 'written 1.0 days ago')" = 1 ] && pass "guard idle: a .jsonl written 1 day ago is kept" || fail "guard idle jsonl" "$OUT"
[ "$(kept -work-b $S_YF 'written 1.0 days ago')" = 1 ] && pass "guard idle: a 1-day-old file in the session folder keeps a 40-day-old .jsonl" || fail "guard idle folder" "$OUT"
[ "$(printf '%s\n' "$OUT" | grep -c "$S_SML")" = 0 ] && [[ "$OUT" == *"under the size line, not listed: 1."* ]] \
  && pass "a transcript under the size line is never listed" || fail "small" "$OUT"
[[ "$OUT" == *"does not appear in \`claude --resume\` until it is restored (inferred"* ]] && pass "the listing says a moved session leaves claude --resume (inferred)" || fail "resume note" "$OUT"
[[ "$OUT" == *"To move exactly these: python3 "*" transcripts --apply $DG"* && "$OUT" != *"--days"* ]] \
  && pass "the digest and the exact command, --apply right after transcripts, default --days 30 not repeated" || fail "command" "$OUT"
OUT2=$(tl --days 7)
[[ "$OUT2" == *"--days 7 is under 30: spend-report, permission-friction and hook-latency read only projects/"* ]] \
  && pass "--days under 30 names the tools whose windows lose data" || fail "days warning" "$OUT2"
[[ "$OUT" != *"--days 7 is under"* ]] && pass "the default 30 prints no such warning" || fail "no warning at 30" "$OUT"
OUT3=$(ds transcripts --jobs "$TJ" --transcript-mb 1 "--apply" 2>&1); RC=$?
[ "$RC" = 2 ] && pass "--apply with no digest is a usage error" || fail "apply no digest" "rc=$RC $OUT3"
OUT3=$(ds transcripts --jobs "$TJ" --transcript-mb 1 --days 30 --apply "$DG" 2>&1); RC=$?
[ "$RC" = 2 ] && [ -f "$TP/-work-a/$S_BIG.jsonl" ] && pass "--apply not right after transcripts is refused, nothing moved" || fail "apply misplaced" "rc=$RC $OUT3"

echo ""
echo "=== transcripts: a stale digest or an existing destination moves nothing ==="
BEFORE=$(sum "$TP/-work-a/$S_BIG.jsonl" "$TP/-work-a/$S_BIG/subagents/agent-1.jsonl")
OUT3=$(ds transcripts --apply 0000000000000000 --jobs "$TJ" --transcript-mb 1 2>&1); RC=$?
[ "$RC" = 1 ] && [[ "$OUT3" == *"Nothing moved: this listing's digest is $DG, not 0000000000000000"* ]] && [ ! -e "$TA" ] \
  && [ "$(sum "$TP/-work-a/$S_BIG.jsonl" "$TP/-work-a/$S_BIG/subagents/agent-1.jsonl")" = "$BEFORE" ] \
  && pass "a wrong digest moves nothing and creates no aside folder" || fail "stale digest" "rc=$RC $OUT3"
printf 'more\n' >> "$TP/-work-a/$S_BIG.jsonl"; age 40 "$TP/-work-a/$S_BIG.jsonl"
OUT3=$(ds transcripts --apply "$DG" --jobs "$TJ" --transcript-mb 1 2>&1); RC=$?
[ "$RC" = 1 ] && [ -f "$TP/-work-a/$S_BIG.jsonl" ] && [ ! -e "$TA" ] && pass "a transcript that changed since the listing: the digest differs, nothing moves" || fail "changed since listing" "rc=$RC $OUT3"
OUT=$(tl); DG=$(printf '%s\n' "$OUT" | digest_of); BEFORE=$(sum "$TP/-work-a/$S_BIG.jsonl" "$TP/-work-a/$S_BIG/subagents/agent-1.jsonl")
DAY=$(date +%F); mkdir -p "$TA/$DAY/-work-a"; printf 'keep me\n' > "$TA/$DAY/-work-a/$S_BIG.jsonl"
OUT3=$(ds transcripts --apply "$DG" --jobs "$TJ" --transcript-mb 1 2>&1); RC=$?
[ "$RC" = 1 ] && [[ "$OUT3" == *"refused: $TP/-work-a/$S_BIG.jsonl: a destination exists"* ]] \
  && [ "$(cat "$TA/$DAY/-work-a/$S_BIG.jsonl")" = "keep me" ] && [ -f "$TP/-work-a/$S_BIG.jsonl" ] && [ -d "$TP/-work-a/$S_BIG" ] \
  && pass "an existing destination is refused, never overwritten, and the source stays" || fail "destination exists" "rc=$RC $OUT3"
[ ! -e "$TP/-work-a/$S_DEAD.jsonl" ] && [ -f "$TA/$DAY/-work-a/$S_DEAD.jsonl" ] && ! grep -q "$S_BIG" "$TA/$DAY/manifest.jsonl" \
  && pass "the refused entry is not in the manifest; the others in that run still moved" || fail "partial apply" "$(cat "$TA/$DAY/manifest.jsonl")"
ds transcripts --restore "$TA/$DAY/manifest.jsonl" > /dev/null 2>&1; rm -rf "$TA"
[ -f "$TP/-work-a/$S_DEAD.jsonl" ] && [ -f "$TP/-work-a/$S_RUSE.jsonl" ] || fail "setup: restored after the partial apply" "$(ls "$TP/-work-a")"

echo ""
echo "=== transcripts: apply, the manifest, restore ==="
OUT=$(tl); DG=$(printf '%s\n' "$OUT" | digest_of)
CMDLINE=$(printf '%s\n' "$OUT" | sed -n 's/^To move exactly these: //p')
OUT3=$(eval "$CMDLINE" 2>&1); RC=$?
M="$TA/$DAY/manifest.jsonl"
[ "$RC" = 0 ] && [ ! -e "$TP/-work-a/$S_BIG.jsonl" ] && [ ! -e "$TP/-work-a/$S_BIG" ] \
  && [ "$(sum "$TA/$DAY/-work-a/$S_BIG.jsonl" "$TA/$DAY/-work-a/$S_BIG/subagents/agent-1.jsonl")" = "$BEFORE" ] \
  && pass "the digest's own command moves the .jsonl and its session folder, bytes unchanged (cksum)" || fail "apply" "rc=$RC $OUT3 $(find "$TA")"
[ "$(wc -l < "$M" | tr -d ' ')" = 4 ] && [ "$(jq -s '[.[] | select(has("original") and has("aside") and has("bytes") and has("mtime") and has("sessionId") and has("kind"))] | length' "$M")" = 4 ] \
  && [ "$(jq -s -r '[.[] | select(.kind == "file" and .sessionId == "'$S_BIG'") | .original, .aside, .sessionId] | join(" ")' "$M")" = "$TP/-work-a/$S_BIG.jsonl $TA/$DAY/-work-a/$S_BIG.jsonl $S_BIG" ] \
  && [ "$(jq -s -r '[.[] | select(.kind == "file" and .sessionId == "'$S_BIG'") | .bytes] | .[0]' "$M")" = $((2 * MiB + 5)) ] \
  && pass "the manifest has original, aside, bytes, mtime, sessionId and kind: 4 rows for 3 sessions, the folder its own row" || fail "manifest" "$(cat "$M")"
[[ "$OUT3" == *"does not appear in \`claude --resume\` until it is restored (inferred"* ]] && pass "the apply output says the same, inferred" || fail "apply resume note" "$OUT3"
OUT=$(tl)
for x in "$S_REG" "$S_JOB" "$S_YNG" "$S_YF" "$S_NOPS" "$S_SML"; do
  [ -n "$(find "$TP" -name "$x.jsonl")" ] || fail "kept transcript gone" "$x"
done
[ "$(printf '%s\n' "$OUT" | grep -c '^move ')" = 0 ] && pass "the guarded and small transcripts are still in projects/; nothing else is listed" || fail "kept stay" "$OUT"
mkt -work-b $S_LATE 40; printf 'partial' >> "$M"
OUT=$(tl); DG=$(printf '%s\n' "$OUT" | digest_of)
OUT3=$(ds transcripts --apply "$DG" --jobs "$TJ" --transcript-mb 1 2>&1); RC=$?
[ "$RC" = 0 ] && [ "$(grep -c '^{"original"' "$M")" = 5 ] && grep -qx partial "$M" && [ ! -e "$TP/-work-b/$S_LATE.jsonl" ] \
  && pass "a second apply the same day appends to the manifest, on a fresh line after a partial one" || fail "append-safe" "rc=$RC $OUT3 $(cat "$M")"
grep -vx partial "$M" > "$M.new" && mv "$M.new" "$M"
# restore
ORIG_SUM=$BEFORE
mkdir -p "$TP/-work-a"; printf 'in the way\n' > "$TP/-work-a/$S_BIG.jsonl"
OUT3=$(ds transcripts --restore "$M" 2>&1); RC=$?
[ "$RC" = 1 ] && [[ "$OUT3" == *"refused: $TP/-work-a/$S_BIG.jsonl: something is already there"* ]] \
  && [ "$(cat "$TP/-work-a/$S_BIG.jsonl")" = "in the way" ] && [ -f "$TA/$DAY/-work-a/$S_BIG.jsonl" ] && [ -d "$TA/$DAY/-work-a/$S_BIG" ] && [ ! -e "$TP/-work-a/$S_BIG" ] \
  && pass "restore refuses to overwrite, and a session's .jsonl and folder go back together or not at all" || fail "restore refuses" "rc=$RC $OUT3"
[ -f "$TP/-work-a/$S_DEAD.jsonl" ] && [[ "$OUT3" == *"restored $TP/-work-a/$S_DEAD.jsonl"* ]] \
  && pass "the other sessions in the manifest are restored in the same run" || fail "restore others" "$OUT3"
rm -f "$TP/-work-a/$S_BIG.jsonl"
OUT3=$(ds transcripts --restore "$M" 2>&1); RC=$?
[ "$(sum "$TP/-work-a/$S_BIG.jsonl" "$TP/-work-a/$S_BIG/subagents/agent-1.jsonl")" = "$ORIG_SUM" ] && [ ! -e "$TA/$DAY/-work-a/$S_BIG.jsonl" ] \
  && pass "restore round-trips: files back at the original paths, byte-identical (cksum)" || fail "round trip" "rc=$RC $OUT3"
OUT3=$(ds transcripts --restore "$M" 2>&1); RC=$?
[ "$RC" = 0 ] && [[ "$OUT3" == *"in place: "* && "$OUT3" == *"already back"* ]] && pass "restoring again reports each row in place (nothing at the aside path, the original there), exit 0" || fail "restore twice" "rc=$RC $OUT3"
printf '{"original":"%s/evil","aside":"%s/x/y/z"}\n' "$TMP" "$TA" > "$TMP/evil.jsonl"; : > "$TMP/evil"
OUT3=$(ds transcripts --restore "$TMP/evil.jsonl" 2>&1); RC=$?
[ "$RC" = 1 ] && [[ "$OUT3" == *"not a path this moves"* ]] && pass "a manifest row outside projects/ and the aside folder is refused" || fail "restore outside" "rc=$RC $OUT3"
rm -rf "$TA"

echo ""
echo "=== transcripts: each guard is read again right before each move; a duplicate manifest row still restores ==="
sleep 300 & SL3=$!; SLEEPERS="$SLEEPERS $SL3"
mkt -work-b $S_R1 40; mkt -work-b $S_R2 40; mkt -work-b $S_R3 40
OUT=$(tl); DG=$(printf '%s\n' "$OUT" | digest_of)
GOT="$TMP/go-transcripts"; rm -f "$GOT" "$GOT.ready"
CLAUDE_DISK_SPACE_TEST_PAUSE="$GOT" python3 "$DS" transcripts --apply "$DG" --jobs "$TJ" --transcript-mb 1 > "$TMP/tapply.out" 2>&1 & APID=$!
for _ in $(seq 100); do [ -e "$GOT.ready" ] && break; sleep 0.1; done
[ -e "$GOT.ready" ] || fail "setup: the apply paused" "$(cat "$TMP/tapply.out")"
reg "$SL3" $S_R1 "$(lstart "$SL3")"                 # a session starts after the listing
touch "$TP/-work-b/$S_R2.jsonl"                      # a session writes after the listing
mkdir -p "$TJ/e0000005"; printf '{"state":"working","sessionId":"%s"}\n' $S_R3 > "$TJ/e0000005/state.json"; : > "$TJ/e0000005/timeline.jsonl"
printf '[{"id":"c0000003","pid":4343},{"id":"e0000005","pid":4545}]' > "$TMP/agents.json"
touch "$GOT"; wait "$APID"; RC=$?
OUT3=$(cat "$TMP/tapply.out")
[ "$RC" = 0 ] && [[ "$OUT3" == *"kept at the re-check: $TP/-work-b/$S_R1.jsonl: live in the sessions registry"* ]] \
  && [[ "$OUT3" == *"kept at the re-check: $TP/-work-b/$S_R2.jsonl: "* ]] && [[ "$OUT3" == *"kept at the re-check: $TP/-work-b/$S_R3.jsonl: live job e0000005"* ]] \
  && [ -f "$TP/-work-b/$S_R1.jsonl" ] && [ -f "$TP/-work-b/$S_R2.jsonl" ] && [ -f "$TP/-work-b/$S_R3.jsonl" ] && [ ! -e "$TP/-work-a/$S_DEAD.jsonl" ] \
  && pass "a registry row, a write and a job that appear after the listing keep their transcripts at the re-check; the rest still move" || fail "re-check" "rc=$RC $OUT3"
M="$TA/$DAY/manifest.jsonl"; sed -n 1p "$M" >> "$M"    # the same row twice, as a second run the same day writes it
OUT3=$(ds transcripts --restore "$M" 2>&1); RC=$?
[ -f "$TP/-work-a/$S_DEAD.jsonl" ] && [ -f "$TP/-work-a/$S_BIG.jsonl" ] && [ -d "$TP/-work-a/$S_BIG" ] && [[ "$OUT3" != *"already there"* ]] \
  && pass "a manifest holding the same row twice restores it once" || fail "duplicate row" "rc=$RC $OUT3"
[ "$RC" = 0 ] && [[ "$OUT3" == *"in place: $TP/-work-b/$S_R1.jsonl"* ]] \
  && pass "rows kept at the re-check stay in the manifest: restore reports them in place and exits 0" || fail "kept rows at restore" "rc=$RC $OUT3"
rm -rf "$TA" "$TJ/e0000005"; rm -f "$TP"/-work-b/"$S_R1".jsonl "$TP"/-work-b/"$S_R2".jsonl "$TP"/-work-b/"$S_R3".jsonl "$TP/-work-b/$S_R1" "$TR/$SL3.json"
printf '[{"id":"c0000003","pid":4343}]' > "$TMP/agents.json"
rm -rf "$TP/-work-b/$S_R1" "$TP/-work-b/$S_R2" "$TP/-work-b/$S_R3"

echo ""
echo "=== transcripts: a live job that cannot be mapped, an ended job, a cross-device destination ==="
OUT=$(tl); [ "$(printf '%s\n' "$OUT" | grep -c '^move ')" = 4 ] || fail "setup: four listed" "$OUT"
mkdir -p "$TJ/d0000004"; printf '{"state":"working"}\n' > "$TJ/d0000004/state.json"; : > "$TJ/d0000004/timeline.jsonl"
printf '[{"id":"c0000003","pid":4343},{"id":"d0000004","pid":4444}]' > "$TMP/agents.json"
OUT=$(tl)
[ "$(printf '%s\n' "$OUT" | grep -c '^move ')" = 0 ] && [[ "$OUT" == *"live job d0000004 has no readable session in its state.json"* ]] \
  && pass "a live job whose session cannot be told keeps EVERY transcript, and says why" || fail "unmapped live job" "$OUT"
printf '[{"id":"c0000003","pid":4343}]' > "$TMP/agents.json"; age 3 "$TJ/d0000004/state.json" "$TJ/d0000004/timeline.jsonl"
OUT=$(tl)
[ "$(printf '%s\n' "$OUT" | grep -c '^move ')" -ge 1 ] && pass "the same job, with no pid and no activity for 24 h, is ended: it keeps nothing" || fail "ended job" "$OUT"
printf '{"state":"done","sessionId":"%s"}\n' $S_DEAD > "$TJ/d0000004/state.json"; age 3 "$TJ/d0000004/state.json"
printf '[{"id":"c0000003","pid":4343},{"id":"d0000004","pid":4444}]' > "$TMP/agents.json"
OUT=$(tl); [ "$(kept -work-a $S_DEAD 'live job d0000004')" = 1 ] && pass "a job claude agents gives a pid is live whatever its state says; its session is kept" || fail "pid wins" "$OUT"
printf '[]' > "$TMP/agents.json"; echo 1 > "$TMP/agents.rc"
OUT=$(tl); [ "$(kept -work-b $S_JOB 'live job c0000003 (liveness unknown')" = 1 ] && pass "claude agents failing: every job counts as live, so its session is kept" || fail "agents failing" "$OUT"
echo 0 > "$TMP/agents.rc"; printf '[{"id":"c0000003","pid":4343}]' > "$TMP/agents.json"; rm -rf "$TJ/d0000004"
SHM=/dev/shm
if [ -d "$SHM" ] && [ -w "$SHM" ] && [ "$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_dev == os.stat(sys.argv[2]).st_dev)' "$SHM" "$TP")" = False ]; then
  XA=$(mktemp -d "$SHM/cch-aside.XXXXXX"); OUT=$(tl --aside "$XA"); DG=$(printf '%s\n' "$OUT" | digest_of)
  OUT3=$(ds transcripts --apply "$DG" --jobs "$TJ" --transcript-mb 1 --aside "$XA" 2>&1); RC=$?
  [ "$RC" = 1 ] && [[ "$OUT3" == *"is on another filesystem"* && "$OUT3" == *"never copies"* ]] && [ -z "$(find "$XA" -type f)" ] && [ -f "$TP/-work-a/$S_DEAD.jsonl" ] \
    && pass "an aside folder on another filesystem is refused up front: nothing copied, nothing moved" || fail "cross-device" "rc=$RC $OUT3"
  rm -rf "$XA"
else
  echo "  SKIP: no second filesystem at /dev/shm; the cross-device refusal is not tested"
fi

echo ""
echo "=== transcripts: the registry guard, the floors, a partial move, and the printed restore command ==="
# A second HOME, so the default sessions folder can be absent. Mutations: a missing non-default
# sessions folder read as "no sessions"; no floors; move_unit rolling back on OSError only; restore
# refusing a row already in place; restore command without --aside/--projects; no normpath of --aside.
H2="$TMP/h2" TJ2="$TMP/tj2" H2P="$TMP/h2/.claude/projects"
mkdir -p "$H2P/-w" "$TJ2" "$H2/realsessions"; printf '[]' > "$TMP/agents.json"; echo 0 > "$TMP/agents.rc"
h2() { HOME="$H2" python3 "$DS" transcripts --jobs "$TJ2" --transcript-mb 1 "$@"; }
h2apply() { local d=$1; shift; HOME="$H2" python3 "$DS" transcripts --apply "$d" --jobs "$TJ2" --transcript-mb 1 "$@"; }
mk2() {  # mk2 DIR SLUG SID AGE [FOLDER]: a 2 MiB transcript idle AGE days, with a session folder if a fifth argument
  mkdir -p "$1/$2"; fill "$1/$2/$3.jsonl" $((2 * MiB)); age "$4" "$1/$2/$3.jsonl"
  if [ -n "${5:-}" ]; then mkdir -p "$1/$2/$3/subagents"; printf 'sub\n' > "$1/$2/$3/subagents/a.jsonl"; age "$4" "$1/$2/$3/subagents/a.jsonl" "$1/$2/$3/subagents" "$1/$2/$3"; fi
}
S_X1=99999999-0000-4000-8000-000000000001
mk2 "$H2P" -w $S_X1 40
jq -n --argjson p "$SL1" --arg s "$S_X1" '{pid:$p,sessionId:$s}' > "$H2/realsessions/$SL1.json"
OUT=$(h2 --sessions "$H2/typo")
[ "$(printf '%s\n' "$OUT" | grep -c '^move ')" = 0 ] && [[ "$OUT" == *"keep "*"$S_X1.jsonl: registry: the sessions folder $H2/typo does not exist"* ]] \
  && pass "--sessions at a path that does not exist keeps every transcript, and the listing says why" || fail "typo sessions" "$OUT"
OUT=$(h2 --sessions "$H2/realsessions")
[[ "$OUT" == *"keep "*"$S_X1.jsonl: live in the sessions registry"* ]] && pass "the same row at the right path keeps it as live" || fail "real sessions" "$OUT"
OUT=$(h2)
[[ "$OUT" == *"the registry guard did not run: "*"/.claude/sessions is absent; the jobs and idle guards still apply."* ]] && [ "$(printf '%s\n' "$OUT" | grep -c "^move .*$S_X1.jsonl")" = 1 ] \
  && pass "the default sessions folder absent: a line says the registry guard did not run, and the other guards still list it" || fail "default sessions absent" "$OUT"
for fl in "--days 0" "--live-hours 0" "--live-hours 23" "--transcript-mb 0"; do
  OUT=$(h2 $fl 2>&1); RC=$?
  [ "$RC" = 2 ] && [ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ] && [[ "$OUT" == *"${fl%% *} "*" is under "* ]] && [ "$(printf '%s\n' "$OUT" | grep -c '^move ')" = 0 ] \
    && pass "transcripts $fl is refused with one line, exit 2" || fail "floor $fl" "rc=$RC $OUT"
done
OUT=$(h2 --days 1 --live-hours 24 2>&1); RC=$?
[ "$RC" = 0 ] && pass "the floors themselves (--days 1, --live-hours 24, --transcript-mb 1) are accepted" || fail "at the floor" "rc=$RC $OUT"
rm -rf "$H2P/-w"

# A partial move: the .jsonl aside, the folder still in projects.
S_P1=99999999-0000-4000-8000-000000000011 S_P2=99999999-0000-4000-8000-000000000012
mk2 "$H2P" -w $S_P1 40 f; mk2 "$H2P" -w $S_P2 40 f
DG=$(h2 | digest_of); OUT3=$(h2apply "$DG" 2>&1); RC=$?
M2="$H2/.claude/transcripts-aside/$(date +%F)/manifest.jsonl"
[ "$RC" = 0 ] && [ -f "$H2/.claude/transcripts-aside/$(date +%F)/-w/$S_P1.jsonl" ] || fail "setup: partial-move apply" "rc=$RC $OUT3"
A2="$H2/.claude/transcripts-aside/$(date +%F)/-w"
mv "$A2/$S_P1" "$H2P/-w/$S_P1"                    # what a signal between the two renames leaves
OUT3=$(HOME="$H2" python3 "$DS" transcripts --restore "$M2" 2>&1); RC=$?
[ "$RC" = 0 ] && [ -f "$H2P/-w/$S_P1.jsonl" ] && [ -d "$H2P/-w/$S_P1/subagents" ] && [[ "$OUT3" == *"in place: $H2P/-w/$S_P1 "* ]] \
  && [ -f "$H2P/-w/$S_P2.jsonl" ] && [ -d "$H2P/-w/$S_P2" ] && [ ! -e "$A2/$S_P1.jsonl" ] \
  && pass "restore after a partial move: the .jsonl comes back, the folder is reported in place, nothing refused, exit 0" || fail "partial restore" "rc=$RC $OUT3"
OUT3=$(HOME="$H2" python3 "$DS" transcripts --restore "$M2" 2>&1); RC=$?
[ "$RC" = 0 ] && [[ "$OUT3" == *"in place: "* && "$OUT3" == *"Restored 0 paths, refused 0"* ]] \
  && pass "restoring a manifest whose rows are all back already reports them in place, exit 0" || fail "all in place" "rc=$RC $OUT3"
cat > "$TMP/rollback.py" <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("ds", sys.argv[1]); ds = importlib.util.module_from_spec(spec); spec.loader.exec_module(ds)
d = sys.argv[2]
os.makedirs(d + "/p/s", exist_ok=True); os.makedirs(d + "/a", exist_ok=True)
open(d + "/p/s.jsonl", "w").close()
real, calls = os.rename, []
def rename(x, y):
    calls.append(x)
    if len(calls) == 2:
        raise KeyboardInterrupt
    real(x, y)
os.rename = rename
try:
    ds.move_unit(d + "/p/s.jsonl", d + "/a/s.jsonl", d + "/p/s", d + "/a/s")
except KeyboardInterrupt:
    pass
print(os.path.exists(d + "/p/s.jsonl"), os.path.exists(d + "/a/s.jsonl"), os.path.isdir(d + "/p/s"))
PY
[ "$(python3 "$TMP/rollback.py" "$DS" "$TMP/rb")" = "True False True" ] \
  && pass "an interrupt between the .jsonl rename and the folder rename puts the .jsonl back" || fail "signal rollback" "$(python3 "$TMP/rollback.py" "$DS" "$TMP/rb2" 2>&1)"
rm -rf "$H2/.claude/transcripts-aside"

# A manifest row with a field of the wrong type is refused with a line, not a traceback.
printf '{"original":"%s/-w/x.jsonl","aside":"%s/d/-w/x.jsonl","sessionId":[5]}\n' "$H2P" "$H2/.claude/transcripts-aside" > "$TMP/badrow.jsonl"
OUT3=$(HOME="$H2" python3 "$DS" transcripts --restore "$TMP/badrow.jsonl" 2>&1); RC=$?
[ "$RC" = 1 ] && [[ "$OUT3" == *"refused: manifest line 1 is not a row this wrote"* && "$OUT3" != *Traceback* ]] \
  && pass "a manifest row whose sessionId is not a string (a list) is refused, not a traceback" || fail "bad row type" "rc=$RC $OUT3"

# Non-default folders, one of them written with a ./ in it: the printed restore command works as printed.
P2="$H2/p2" A3="$H2/.claude/./aside3" S_N1=99999999-0000-4000-8000-000000000021
mk2 "$P2" -w $S_N1 40 f
DG=$(h2 --projects "$P2" --aside "$A3" | digest_of); OUT3=$(h2apply "$DG" --projects "$P2" --aside "$A3" 2>&1); RC=$?
RCMD=$(printf '%s\n' "$OUT3" | sed -n 's/.*Restore: //p')
[ "$RC" = 0 ] && [ ! -e "$P2/-w/$S_N1.jsonl" ] && [[ "$RCMD" == *"--projects $P2"* && "$RCMD" == *"--aside $H2/.claude/aside3"* ]] \
  && pass "apply with a ./ in --aside prints a restore command naming the non-default --projects and --aside, normalized" || fail "restore command text" "rc=$RC $OUT3"
OUT3=$( (export HOME="$H2"; eval "$RCMD") 2>&1); RC=$?
[ "$RC" = 0 ] && [ -f "$P2/-w/$S_N1.jsonl" ] && [ -d "$P2/-w/$S_N1/subagents" ] \
  && pass "the printed restore command, run as printed, restores (and the ./ form of --aside round-trips)" || fail "printed restore" "rc=$RC $RCMD $OUT3"
rm -rf "$H2/.claude/aside3" "$P2"

echo ""
echo "=== stamp: transcripts_idle is what the transcripts listing would move, counted by its own function, never via claude ==="
# Mutations: stamp counts with its own loop over the .jsonl mtime; each guard off (registry, jobs, idle
# jsonl, idle folder); stamp calls claude_agents; an unknown registry row ignored; a cached list.
H3="$TMP/h3" TJ3="$TMP/tj3" H3P="$TMP/h3/.claude/projects" H3S="$TMP/h3/.claude/sessions"
mkdir -p "$H3P" "$H3S" "$TJ3"; printf '[]' > "$TMP/agents.json"; echo 0 > "$TMP/agents.rc"
S3_A=a3333333-0000-4000-8000-000000000001 S3_B=a3333333-0000-4000-8000-000000000002 S3_REG=a3333333-0000-4000-8000-000000000003
S3_JOB=a3333333-0000-4000-8000-000000000004 S3_YNG=a3333333-0000-4000-8000-000000000005 S3_YF=a3333333-0000-4000-8000-000000000006
mk2 "$H3P" -w $S3_A 40 f; mk2 "$H3P" -w $S3_B 45; mk2 "$H3P" -w $S3_REG 40; mk2 "$H3P" -w $S3_JOB 40
mk2 "$H3P" -w $S3_YNG 1; mk2 "$H3P" -w $S3_YF 40 f; age 1 "$H3P/-w/$S3_YF/subagents/a.jsonl"
jq -n --argjson p "$SL1" --arg s "$S3_REG" --arg t "$(lstart "$SL1")" '{pid:$p,sessionId:$s,procStart:$t}' > "$H3S/$SL1.json"
mkdir -p "$TJ3/c3000001" "$TJ3/d3000002"
printf '{"state":"working","sessionId":"%s"}\n' $S3_JOB > "$TJ3/c3000001/state.json"; : > "$TJ3/c3000001/timeline.jsonl"
printf '{"state":"done"}\n' > "$TJ3/d3000002/state.json"; : > "$TJ3/d3000002/timeline.jsonl"; age 5 "$TJ3/d3000002/state.json" "$TJ3/d3000002/timeline.jsonl"
NOCLAUDE=/usr/bin:/bin:/usr/sbin:/sbin
[ -z "$(PATH=$NOCLAUDE command -v claude)" ] || echo "  note: a claude is on the minimal PATH; the no-claude case is not exercised"
st3() { HOME="$H3" python3 "${ST_DS:-$DS}" stamp --out "$H3/stamp" --jobs "$TJ3" --transcript-mb 1 "$@" >/dev/null 2>&1; sed -n 's/^transcripts_idle=//p' "$H3/stamp"; }
tl3() { HOME="$H3" python3 "$DS" transcripts --jobs "$TJ3" --transcript-mb 1 "$@"; }
LIST3=$(tl3); WANT_B=$(( 2 * 2 * MiB + 4 ))
: > "$TMP/claude.calls"
GOT=$(st3)
[ "$GOT" = "2 $WANT_B 30" ] && [[ "$LIST3" == *"To move: 2 transcripts, "* ]] \
  && pass "stamp writes transcripts_idle=2 BYTES 30 for two idle large transcripts (BYTES is .jsonl plus folders); the listing's To move says 2" \
  || fail "transcripts_idle" "got [$GOT] want [2 $WANT_B 30] list: $(printf '%s\n' "$LIST3" | grep 'To move')"
[ "$(printf '%s\n' "$LIST3" | grep -c "^move ")" = 2 ] && [ -z "$(printf '%s\n' "$LIST3" | grep "^move .*\($S3_REG\|$S3_JOB\|$S3_YNG\|$S3_YF\)")" ] \
  && pass "a registry-live, a file-live-job, a young .jsonl and a young folder file are each left out of the listing, so out of the count" || fail "guards" "$LIST3"
[ ! -s "$TMP/claude.calls" ] && pass "the stamp ran no claude, though a stand-in was first on PATH" || fail "stamp ran claude" "$(cat "$TMP/claude.calls")"
GOT=$(PATH=$NOCLAUDE st3)
[ "$GOT" = "2 $WANT_B 30" ] && pass "with no claude on PATH the stamp still counts" || fail "no claude" "[$GOT]"
echo 1 > "$TMP/agents.rc"; GOT=$(st3); echo 0 > "$TMP/agents.rc"
[ "$GOT" = "2 $WANT_B 30" ] && [ ! -s "$TMP/claude.calls" ] && pass "with a claude that exits 1 the stamp still counts, and never calls it" || fail "claude exit 1" "[$GOT] $(cat "$TMP/claude.calls")"
! grep -q '^transcripts_active=' "$H3/stamp" && pass "no transcripts_active line is written" || fail "active written" "$(cat "$H3/stamp")"
printf '{"pid":%s}\n' "$SL1" > "$H3S/$SL1.json"
GOT=$(st3)
[ -z "$GOT" ] && pass "a registry row with a live pid and no session (unknown): keep-all, no line" || fail "unknown registry" "[$GOT]"
jq -n --argjson p "$SL1" --arg s "$S3_REG" --arg t "$(lstart "$SL1")" '{pid:$p,sessionId:$s,procStart:$t}' > "$H3S/$SL1.json"
GOT=$(st3 --days 41)
[ "$GOT" = "1 $((2 * MiB)) 41" ] && pass "stamp --days 41: only the 45-day transcript counts, and DAYS says 41" || fail "stamp --days" "[$GOT]"
[ "$(st3)" = "2 $WANT_B 30" ] || fail "setup: line back" ""
DG3=$(tl3 | digest_of); HOME="$H3" python3 "$DS" transcripts --apply "$DG3" --jobs "$TJ3" --transcript-mb 1 >/dev/null 2>&1
GOT=$(st3)
[ -z "$GOT" ] && ! grep -q '^transcripts_idle=' "$H3/stamp" && [ ! -e "$H3P/-w/$S3_A.jsonl" ] \
  && pass "after --apply moved them, the next stamp has no transcripts_idle line" || fail "after apply" "[$GOT] $(cat "$H3/stamp")"

echo ""
echo "=== transcripts --apply and --restore refresh only the stamp's transcripts_idle line ==="
# Mutations: no refresh after either; the whole stamp rewritten (measured changes); a write failure
# changes the exit status; a stamp is created when none exists; a missing measured= still adds a line.
SD3="$H3/.claude/state" SF3="$SD3/disk-usage"
M3=$(ls "$H3"/.claude/transcripts-aside/*/manifest.jsonl)
ap3() { local d=$1; shift; HOME="$H3" python3 "$DS" transcripts --apply "$d" --jobs "$TJ3" --transcript-mb 1 "$@"; }
rs3() { HOME="$H3" python3 "$DS" transcripts --restore "$M3" --jobs "$TJ3" --transcript-mb 1 "$@"; }
idle3() { sed -n 's/^transcripts_idle=//p' "$SF3"; }
rest3() { grep -v '^transcripts_idle=' "$SF3"; }
OUT=$(rs3 2>&1); RC=$?
[ "$RC" = 0 ] && [ ! -e "$SF3" ] && [ ! -e "$SD3" ] && pass "--restore with no stamp file creates none" || fail "restore, no stamp" "rc=$RC $(ls "$SD3" 2>&1) $OUT"
HOME="$H3" python3 "$DS" stamp --jobs "$TJ3" --transcript-mb 1 >/dev/null 2>&1
[ "$(idle3)" = "2 $WANT_B 30" ] || fail "setup: default stamp" "$(cat "$SF3")"
chmod 640 "$SF3"; sleep 1; BEFORE=$(rest3)
DG3=$(tl3 --days 41 | digest_of); OUT_OK=$(ap3 "$DG3" --days 41 2>"$TMP/e3"); RC_OK=$?
FRESH=$(HOME="$H3" python3 "$DS" stamp --out "$H3/fresh" --jobs "$TJ3" --transcript-mb 1 >/dev/null 2>&1; sed -n 's/^transcripts_idle=//p' "$H3/fresh")
[ "$RC_OK" = 0 ] && [ "$(idle3)" = "$FRESH" ] && [[ "$FRESH" == "1 "*" 30" ]] && pass "--apply lowers transcripts_idle from 2 to 1 (days 30 kept), as a new stamp counts it" || fail "apply refresh" "rc=$RC_OK [$(idle3)] [$FRESH]"
[ "$(rest3)" = "$BEFORE" ] && pass "measured, date, jobs_bytes and every other line are unchanged by the refresh" || fail "other lines" "$(rest3)"
MODE3=$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o7777))' "$SF3")
[ "$MODE3" = 0o640 ] && pass "the stamp keeps its mode (640) through the refresh" || fail "stamp mode" "$MODE3"
[ "$(ls "$SD3")" = disk-usage ] && pass "no temp file is left beside the stamp" || fail "temp left" "$(ls "$SD3")"
OUT=$(rs3 2>&1); RC=$?
[ "$RC" = 0 ] && [ "$(idle3)" = "2 $WANT_B 30" ] && [ "$(rest3)" = "$BEFORE" ] && pass "--restore raises transcripts_idle back to 2" || fail "restore refresh" "rc=$RC [$(idle3)] $OUT"
chmod 555 "$SD3"
if [ -w "$SD3" ]; then echo "  note: the stamp folder stays writable (root?); the failing-write case is not exercised"
else
  OUT_BAD=$(ap3 "$DG3" --days 41 2>"$TMP/e3"); RC_BAD=$?
  [ "$RC_BAD" = "$RC_OK" ] && [ "$OUT_BAD" = "$OUT_OK" ] && [ "$(wc -l < "$TMP/e3" | tr -d ' ')" = 1 ] && grep -q 'idle count was not refreshed' "$TMP/e3" \
    && [ "$(idle3)" = "2 $WANT_B 30" ] && pass "a stamp that cannot be written: same exit status and output as a good one, one line on stderr, stamp untouched" || fail "failing write" "rc=$RC_BAD [$OUT_BAD] $(cat "$TMP/e3")"
fi
chmod 755 "$SD3"
rs3 >/dev/null 2>&1
DG3=$(tl3 | digest_of); ap3 "$DG3" >/dev/null 2>&1
[ -z "$(idle3)" ] && [ "$(rest3)" = "$BEFORE" ] && pass "moving every candidate drops the line and leaves measured and the rest" || fail "apply all" "$(cat "$SF3")"
rs3 >/dev/null 2>&1
[ "$(idle3)" = "2 $WANT_B 30" ] && pass "--restore adds the line back to a stamp that has measured=" || fail "restore adds" "$(cat "$SF3")"
mkdir -p "$TMP/otherproj"; BEFORE_ALL=$(cat "$SF3")
OUT=$(ap3 0000000000000000 --projects "$TMP/otherproj" 2>&1); RC=$?
rs3 --projects "$TMP/otherproj" >/dev/null 2>&1
[ "$(cat "$SF3")" = "$BEFORE_ALL" ] && pass "a run with a non-default --projects leaves the stamp untouched" || fail "other projects root" "rc=$RC $(idle3)"
printf 'date=2000-01-01\njobs_bytes=7\n' > "$SF3"; cp "$SF3" "$TMP/nomeasured"
DG3=$(tl3 --days 41 | digest_of); ap3 "$DG3" --days 41 >/dev/null 2>&1; rs3 >/dev/null 2>&1
cmp -s "$SF3" "$TMP/nomeasured" && pass "a stamp with no measured= and no idle line gets none added" || fail "no measured" "$(cat "$SF3")"
rm -rf "$H3" "$TJ3"

echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit $FAIL
