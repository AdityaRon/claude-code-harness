#!/usr/bin/env bash
# Tests for session-start.sh — resume-drift branch. Stages snapshots at
# $CLAUDE_STATE_DIR, feeds SessionStart payloads on stdin, and asserts the
# drift classifications surfaced in stdout.
set -u
HOOK="hooks/session-start.sh"
PASS=0; FAIL=0

TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
export CLAUDE_STATE_DIR="$TMP/state"
mkdir -p "$CLAUDE_STATE_DIR"
# The hook reorders the memory index for the store matching its launch
# directory. Without this the suite would resolve the REAL store for whatever
# directory it runs from and rewrite a live MEMORY.md — a test that edits the
# user's memory is worse than no test.
export CLAUDE_MEMORY_PROJECTS_DIR="$TMP/projects"
mkdir -p "$CLAUDE_MEMORY_PROJECTS_DIR"
# Keep the real release record, which harness-update.sh writes on this machine.
export CLAUDE_HARNESS_LATEST="$TMP/no-latest"
export CLAUDE_HARNESS_VERSION="$TMP/no-version"
# And the disk stamp, which harness-update.sh writes once a day.
export CLAUDE_DISK_STAMP="$TMP/no-disk-stamp"
# And the Bash guards' timing log, which the hook rotates.
export CLAUDE_GUARD_TIMING_LOG="$TMP/guard-timing.log"
# And the boot stamps, status copies and reboot latches: a stamp left in the real
# state from a run before a restart would latch a session here after it.
export CLAUDE_HARNESS_STATE="$TMP/hstate"
# And the memory monitor's agent file, checked once a heartbeat is in that state.
export CLAUDE_MEM_MONITOR_PLIST="$TMP/mm.plist"
# Room for every run: a loaded machine can spend the hook's 3 s budget on its
# first sections, and a case about a later one would then fail for the budget's
# sake. The cases about the budget set their own, from this machine's speed.
export CLAUDE_SESSION_START_BUDGET=60
# A background session (or this suite run from one) sets it to 0 and takes no
# machine-wide notice; unset is the case these sections are about.
unset CLAUDE_CODE_SESSION_ATTENDED

# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1

check_contains() {
  local label="$1" needle="$2" haystack="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then pass "$label"
  else fail "$label" "missing needle: $needle"; fi
}
check_not_contains() {
  local label="$1" needle="$2" haystack="$3"
  if ! printf '%s' "$haystack" | grep -qF -- "$needle"; then pass "$label"
  else fail "$label" "unexpected needle: $needle"; fi
}
check_eq() { if [ "$3" = "$2" ]; then pass "$1"; else fail "$1" "expect=$2 got=$3"; fi; }

write_snap() {
  local sid="$1" path="$2" hash="$3" exists="$4"
  jq -n --arg p "$path" --arg h "$hash" --argjson e "$exists" \
    '{session_id:"'"$sid"'", ended_at:"2026-04-17T00:00:00Z", cwd:"/tmp",
      git_head:"", git_dirty:[],
      edited_files:[{path:$p, sha256:$h, exists:$e}]}' \
    > "$CLAUDE_STATE_DIR/${sid}.json"
}

run_resume() {
  local sid="$1"
  local payload
  payload=$(jq -nc --arg sid "$sid" '{source:"resume", session_id:$sid, hook_event_name:"SessionStart"}')
  printf '%s' "$payload" | bash "$HOOK" 2>/dev/null
}

TARGET="$TMP/target.txt"
printf 'original content\n' > "$TARGET"
CURRENT_HASH=$(shasum -a 256 "$TARGET" | awk '{print $1}')
STALE_HASH="0000000000000000000000000000000000000000000000000000000000000000"

echo "=== Drifted content → 'Resume drift detected' + 'drifted:' line ==="
write_snap "sess-drift" "$TARGET" "$STALE_HASH" "true"
OUT=$(run_resume "sess-drift")
check_contains "drift heading"      "Resume drift detected" "$OUT"
check_contains "drifted file named" "drifted: $TARGET"      "$OUT"

echo ""
echo "=== Matching hash → silent ==="
write_snap "sess-clean" "$TARGET" "$CURRENT_HASH" "true"
OUT=$(run_resume "sess-clean")
check_not_contains "no drift line" "Resume drift" "$OUT"

echo ""
echo "=== File deleted since last session → 'missing:' line ==="
rm "$TARGET"
write_snap "sess-missing" "$TARGET" "$CURRENT_HASH" "true"
OUT=$(run_resume "sess-missing")
check_contains "missing heading"      "Resume drift detected" "$OUT"
check_contains "missing file named"   "missing: $TARGET"      "$OUT"
printf 'original content\n' > "$TARGET"  # restore for later cases

echo ""
echo "=== A file recorded with no hash: absent at the snapshot, or unreadable then ==="
# session-snapshot writes sha256:"" for both. An empty field once vanished from
# the tab-split read and the fields shifted, so exists:true lost its "missing:".
rm "$TARGET"
write_snap "sess-nohash-gone" "$TARGET" "" "true"
OUT=$(run_resume "sess-nohash-gone")
check_contains "unreadable then, gone now: missing" "missing: $TARGET" "$OUT"
printf 'original content\n' > "$TARGET"
write_snap "sess-nohash-here" "$TARGET" "" "true"
OUT=$(run_resume "sess-nohash-here")
check_contains "unreadable then, present now: drifted" "drifted: $TARGET" "$OUT"
write_snap "sess-created" "$TARGET" "" "false"
OUT=$(run_resume "sess-created")
check_contains "absent then, present now: drifted" "drifted: $TARGET" "$OUT"
rm "$TARGET"
write_snap "sess-still-gone" "$TARGET" "" "false"
OUT=$(run_resume "sess-still-gone")
check_not_contains "absent then and now: silent" "Resume drift" "$OUT"
printf 'original content\n' > "$TARGET"

echo ""
echo "=== No snapshot on disk → silent fallback ==="
OUT=$(run_resume "sess-nonexistent-id")
check_not_contains "no drift output" "Resume drift" "$OUT"
check_contains    "git context still printed" "## Git context" "$OUT"

echo ""
echo "=== Non-resume sources skip drift check ==="
write_snap "sess-clean2" "$TARGET" "$CURRENT_HASH" "true"
payload=$(jq -nc '{source:"startup", session_id:"sess-clean2", hook_event_name:"SessionStart"}')
OUT=$(printf '%s' "$payload" | bash "$HOOK" 2>/dev/null)
check_not_contains "startup skips drift"  "Resume drift" "$OUT"
payload=$(jq -nc '{source:"clear", session_id:"sess-clean2", hook_event_name:"SessionStart"}')
OUT=$(printf '%s' "$payload" | bash "$HOOK" 2>/dev/null)
check_not_contains "clear skips drift"    "Resume drift" "$OUT"

echo ""
echo "=== HEAD change surfaced ==="
# Use the real repo HEAD as CUR_HEAD; stage a snapshot with a different head.
REAL_HEAD=$(git rev-parse HEAD 2>/dev/null || echo "")
if [[ -n "$REAL_HEAD" ]]; then
  SNAP="$CLAUDE_STATE_DIR/sess-head.json"
  FAKE_HEAD="deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
  jq -n --arg p "$TARGET" --arg h "$CURRENT_HASH" --arg head "$FAKE_HEAD" \
    '{session_id:"sess-head", ended_at:"2026-04-17T00:00:00Z", cwd:"/tmp",
      git_head:$head, git_dirty:[],
      edited_files:[{path:$p, sha256:$h, exists:true}]}' > "$SNAP"
  OUT=$(run_resume "sess-head")
  check_contains "HEAD change heading" "Resume drift detected" "$OUT"
  check_contains "HEAD change line"    "HEAD changed: deadbeefdead" "$OUT"
  check_not_contains "HEAD only: no file intro" "files below" "$OUT"
else
  echo "  SKIP: HEAD-change test (not in a git repo)"
fi

echo ""
echo "=== memory index: far from the cap → left alone, even out of order ==="
# The reorder only matters near the 200-line cut, and it was most of session
# start on a small store. The store slug is the launch directory with every
# non-alphanumeric a dash.
SLUG=$(printf '%s' "$PWD" | sed 's/[^A-Za-z0-9]/-/g')
STORE="$CLAUDE_MEMORY_PROJECTS_DIR/$SLUG/memory"
mkdir -p "$STORE"
mkmem() {  # mkmem <stem> <type>
  { echo "---"; echo "name: $1"; echo "description: d"
    echo "metadata:"; echo "  type: $2"; echo "  modified: 2026-01-01"; echo "---"
    echo ""; echo "body"; } > "$STORE/$1.md"
}
inverted_index() {  # tier order is feedback → reference → project; this is backwards
  { echo "- [P](project_old.md) — hook"
    echo "- [F](feedback_one.md) — hook"; } > "$STORE/MEMORY.md"
}
first_entry() { grep -o 'feedback_one\|project_old' "$STORE/MEMORY.md" | head -1; }
mkmem project_old  project
mkmem feedback_one feedback
inverted_index
BEFORE=$(shasum "$STORE/MEMORY.md")
run_resume "sess-clean" >/dev/null
check_eq "a small index is not rewritten" "$BEFORE" "$(shasum "$STORE/MEMORY.md")"
check_eq "and no stamp is written" "0" "$(ls -1 "$CLAUDE_STATE_DIR/memory-index" 2>/dev/null | wc -l | tr -d ' ')"

echo ""
echo "=== memory index: under pressure and out of order → reordered, silently ==="
# Pressure starts where memory-lint says it does; the same variable moves both.
export MEMORY_INDEX_PRESSURE_LINES=1
OUT=$(run_resume "sess-clean")
check_not_contains "nothing in context" "eordered" "$OUT"
# The tool also writes tier markers, so assert the ORDER of the entries rather
# than which line is first.
check_eq "feedback sorts above project" "feedback_one" "$(first_entry)"
check_eq "entry count unchanged" "2" "$(grep -c '^- \[' "$STORE/MEMORY.md")"
check_eq "stamped with the index's mtime and size" \
  "$(date -r "$STORE/MEMORY.md" +%s) $(wc -c < "$STORE/MEMORY.md" | tr -d ' ')" \
  "$(cat "$CLAUDE_STATE_DIR/memory-index/$SLUG")"

echo ""
echo "=== memory index: unchanged since the stamp → the tool does not run ==="
# Same mtime and size as the stamp, but two entries swapped: a run would reorder
# it, so a still-swapped index proves the run was skipped.
cp -p "$STORE/MEMORY.md" "$TMP/stamped-index"
awk '/^- \[/ { held[++n] = $0; next } { print } END { for (i = n; i >= 1; i--) print held[i] }' \
  "$TMP/stamped-index" > "$STORE/MEMORY.md"
touch -r "$TMP/stamped-index" "$STORE/MEMORY.md"
check_eq "fixture is out of order" "project_old" "$(first_entry)"
run_resume "sess-clean" >/dev/null
check_eq "skipped: still out of order" "project_old" "$(first_entry)"
# A new write to the index changes its mtime, so the next start runs again.
# (An explicit time: the stamp has one-second resolution and a bare touch can
# land in the same second it was written.)
touch -t 202601020000 "$STORE/MEMORY.md"
run_resume "sess-clean" >/dev/null
check_eq "a changed index is reordered" "feedback_one" "$(first_entry)"

echo ""
echo "=== memory index: auto-dream's lock is fresh → not touched ==="
# The CLI holds .consolidate-lock for up to an hour while it consolidates a
# store; a harness rewrite under it would race the CLI's own.
inverted_index
touch "$STORE/.consolidate-lock"
run_resume "sess-clean" >/dev/null
check_eq "fresh lock: left out of order" "project_old" "$(first_entry)"
# The lock stays on disk after a run as the last-consolidated stamp; once past
# its TTL it no longer means held.
touch -t 202601010000 "$STORE/.consolidate-lock"
run_resume "sess-clean" >/dev/null
check_eq "stale lock: reordered" "feedback_one" "$(first_entry)"

echo ""
echo "=== a worktree path: every non-alphanumeric becomes a dash (issue #2, G) ==="
# The CLI builds the store name with replace(/[^a-zA-Z0-9]/g,"-") (2.1.282), so
# `.claude/worktrees/v0_build` lands in `--claude-worktrees-v0-build`.
WT="/tmp/prep-lanes/.claude/worktrees/v0_build"
STORE="$CLAUDE_MEMORY_PROJECTS_DIR/-tmp-prep-lanes--claude-worktrees-v0-build/memory"
mkdir -p "$STORE"
mkmem project_old  project
mkmem feedback_one feedback
inverted_index
OUT=$(jq -nc --arg d "$WT" '{source:"resume", session_id:"sess-wt", hook_event_name:"SessionStart", cwd:$d}' \
  | bash "$HOOK" 2>/dev/null)
check_eq "worktree store reordered" "feedback_one" "$(first_entry)"
unset MEMORY_INDEX_PRESSURE_LINES

echo ""
echo "=== no store for this launch directory → silent, and nothing created ==="
rm -rf "$CLAUDE_MEMORY_PROJECTS_DIR"
mkdir -p "$CLAUDE_MEMORY_PROJECTS_DIR"
run_resume "sess-clean" >/dev/null
check_eq "created nothing" "0" "$(ls -1 "$CLAUDE_MEMORY_PROJECTS_DIR" | wc -l | tr -d ' ')"

echo ""
echo "=== git context: skipped on startup and clear (the CLI's own gitStatus has it), kept on resume and compact ==="
if git rev-parse --git-dir &>/dev/null 2>&1; then
  payload=$(jq -nc '{source:"startup", session_id:"sess-git", hook_event_name:"SessionStart"}')
  OUT=$(printf '%s' "$payload" | bash "$HOOK" 2>/dev/null)
  check_not_contains "startup prints no git block" "## Git context" "$OUT"
  # After /clear the conversation carried this block and the CLI's fresh
  # gitStatus, listing the same 5 commits.
  payload=$(jq -nc '{source:"clear", session_id:"sess-git", hook_event_name:"SessionStart"}')
  OUT=$(printf '%s' "$payload" | bash "$HOOK" 2>/dev/null)
  check_not_contains "clear prints no git block"   "## Git context" "$OUT"
  OUT=$(run_resume "sess-git")
  check_contains     "resume still prints it"     "## Git context" "$OUT"
  payload=$(jq -nc '{source:"compact", session_id:"sess-git", hook_event_name:"SessionStart"}')
  OUT=$(printf '%s' "$payload" | bash "$HOOK" 2>/dev/null)
  check_contains     "compact still prints it"    "## Git context" "$OUT"
else
  echo "  SKIP: git-context test (not in a git repo)"
fi

echo ""
echo "=== a newer harness release was fetched → one nudge a day; otherwise silent ==="
LATEST="$TMP/harness-latest"; VERSION="$TMP/harness.version"
nudge() { CLAUDE_HARNESS_LATEST="$LATEST" CLAUDE_HARNESS_VERSION="$VERSION" run_resume "sess-clean"; }
printf 'v1.0.2 2026-10-20\n' > "$LATEST"
printf 'version=v1.0.1\nrepo=/x\n' > "$VERSION"
OUT=$(nudge)
check_contains "names both versions" "Harness v1.0.2 is available; v1.0.1 is installed" "$OUT"
OUT=$(nudge)
check_not_contains "second session the same day is silent" "is available" "$OUT"
check_eq "stamped in the state dir" "v1.0.2 $(date +%Y-%m-%d)" "$(head -1 "$CLAUDE_STATE_DIR/release-nudge")"
rm -f "$CLAUDE_STATE_DIR/release-nudge"
printf 'version=v1.0.2\n' > "$VERSION"
check_not_contains "silent at the newest release" "is available" "$(nudge)"
printf 'version=v1.0.3\n' > "$VERSION"
check_not_contains "silent when the install is ahead of the fetched tag" "is available" "$(nudge)"
printf 'version=v1.0.1-3-gabc1234\n' > "$VERSION"
check_not_contains "a clone past a tag is being worked on: silent" "is available" "$(nudge)"
printf 'v1.0.10 2026-10-20\n' > "$LATEST"; printf 'version=v1.0.9\n' > "$VERSION"
check_contains "versions compare numerically" "Harness v1.0.10 is available" "$(nudge)"
rm -f "$CLAUDE_STATE_DIR/release-nudge" "$LATEST"
check_not_contains "no fetch record: silent" "is available" "$(nudge)"

echo ""
echo "=== Resume names the mods this session wrote ==="
export CLAUDE_DEV_MODS_DIR="$TMP/dev-mods"
mkdir -p "$CLAUDE_DEV_MODS_DIR/sess-mods/branch/.claude-plugin" "$CLAUDE_DEV_MODS_DIR/sess-mods/notamod"
printf '{"name":"branch"}' > "$CLAUDE_DEV_MODS_DIR/sess-mods/branch/.claude-plugin/plugin.json"
OUT=$(run_resume "sess-mods")
case "$OUT" in *"Mod loading from this session: $CLAUDE_DEV_MODS_DIR/sess-mods/branch "*) echo "  OK: names a mod the session wrote"; PASS=$((PASS+1)) ;; *) echo "  FAIL: names a mod the session wrote  [$OUT]"; FAIL=$((FAIL+1)) ;; esac
case "$OUT" in *notamod*) echo "  FAIL: skips a folder with no manifest  [$OUT]"; FAIL=$((FAIL+1)) ;; *) echo "  OK: skips a folder with no manifest"; PASS=$((PASS+1)) ;; esac
OUT=$(run_resume "sess-clean")
case "$OUT" in *"Mod loading"*) echo "  FAIL: silent for a session with no mods  [$OUT]"; FAIL=$((FAIL+1)) ;; *) echo "  OK: silent for a session with no mods"; PASS=$((PASS+1)) ;; esac

echo ""
echo "=== Start prunes worktree records whose folder is gone ==="
L="$TMP/launch"; mkdir -p "$L"
git init -q "$L/repo" && git -C "$L/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$L/repo" worktree add -q "$TMP/wt-live" -b live && git -C "$L/repo" worktree add -q "$TMP/wt-gone" -b gone
rm -rf "$TMP/wt-gone"
jq -nc --arg d "$L" '{source:"startup",session_id:"sess-prune",cwd:$d}' | bash "$HOOK" >/dev/null 2>&1
# The prune is detached; give it up to 10 s.
for _ in $(seq 50); do git -C "$L/repo" worktree list | grep -q wt-gone || break; sleep 0.2; done
WT=$(git -C "$L/repo" worktree list)
check_not_contains "stale record pruned" "wt-gone" "$WT"
check_contains "live worktree kept" "wt-live" "$WT"

echo ""
echo "=== Start rotates the Bash guards' timing log past 10 MB ==="
printf 'small\n' > "$CLAUDE_GUARD_TIMING_LOG"
jq -nc '{source:"startup",session_id:"sess-rot"}' | bash "$HOOK" >/dev/null 2>&1
sleep 1
[[ -f "$CLAUDE_GUARD_TIMING_LOG" && ! -e "$CLAUDE_GUARD_TIMING_LOG.1" ]] && pass "a small log stays" || fail "a small log stays" "$(ls "$TMP")"
head -c 10500000 /dev/zero | tr '\0' x > "$CLAUDE_GUARD_TIMING_LOG"
jq -nc '{source:"startup",session_id:"sess-rot"}' | bash "$HOOK" >/dev/null 2>&1
# Detached, like the prune; give it up to 10 s.
for _ in $(seq 50); do [[ -e "$CLAUDE_GUARD_TIMING_LOG.1" ]] && break; sleep 0.2; done
[[ ! -e "$CLAUDE_GUARD_TIMING_LOG" && "$(wc -c < "$CLAUDE_GUARD_TIMING_LOG.1" | tr -d ' ')" == 10500000 ]] \
  && pass "a log past 10 MB moves to .1" || fail "a log past 10 MB moves to .1" "$(ls -l "$CLAUDE_GUARD_TIMING_LOG"* 2>&1)"

echo ""
echo "=== input: one jq reads all three fields, and a value is data, never code ==="
# The hook evals jq's @sh output, so a field built to break out of the quoting
# must arrive whole and run nothing.
EV="$TMP/ev"; mkdir -p "$EV"
SID="x'; touch pwned1; '\$(touch pwned2)\`touch pwned3\` \"q"
jq -n --arg p "$TARGET" --arg h "$STALE_HASH" '{git_head:"", edited_files:[{path:$p, sha256:$h, exists:true}]}' \
  > "$CLAUDE_STATE_DIR/$SID.json"
OUT=$(cd "$EV" && jq -nc --arg sid "$SID" --arg cwd "$EV/it's \$(touch pwned4)" '{source:"resume", session_id:$sid, cwd:$cwd}' \
  | bash "$OLDPWD/$HOOK" 2>/dev/null)
check_contains "the exact session id finds its snapshot" "drifted: $TARGET" "$OUT"
check_eq "no field ran as code" "" "$(ls "$EV")"

echo ""
echo "=== store_slug: the same slug sed gives, in this locale and in C ==="
lib() { bash -c "source hooks/lib.sh; $*"; }
for s in '/Users/someone/Desktop' '/tmp/a b/c.d_e-f' '/x/é/ü/日本/🙂' '/A-Z/[x]/*?/\q'; do
  check_eq "store_slug: $s" "$(printf '%s' "$s" | sed 's/[^A-Za-z0-9]/-/g')" "$(lib "store_slug '$s'")"
  check_eq "store_slug, C locale: $s" "$(printf '%s' "$s" | LC_ALL=C sed 's/[^A-Za-z0-9]/-/g')" "$(LC_ALL=C lib "store_slug '$s'")"
done

# A copy of the hook beside a stub memory-index.sh that records each run and takes
# STUB_SLEEP seconds (lib.sh puts the system folders first on PATH, so a stub has
# to be one the hook finds beside itself).
TREE="$TMP/tree"; mkdir -p "$TREE/hooks" "$TREE/bin"
cp hooks/session-start.sh hooks/lib.sh "$TREE/hooks/"; cp -R hooks/lib "$TREE/hooks/lib"
export RUNS="$TMP/index-runs"
printf '#!/usr/bin/env bash\necho run >> "$RUNS"\nsleep "${STUB_SLEEP:-1}"\n' > "$TREE/bin/memory-index.sh"
IDX="$CLAUDE_MEMORY_PROJECTS_DIR/$SLUG/memory/MEMORY.md"
run_tree() {  # sid [VAR=value...]: the copied hook on a resume payload
  local sid="$1"; shift
  jq -nc --arg sid "$sid" '{source:"resume", session_id:$sid, hook_event_name:"SessionStart"}' \
    | env "$@" bash "$TREE/hooks/session-start.sh" 2>/dev/null
}
due() {  # every optional section has work: the index changed, the release nudge is due
  mkdir -p "${IDX%/*}"; [ -f "$IDX" ] || printf -- '- [P](p.md) - h\n' > "$IDX"
  touch -t "20260103$(printf '%02d' $((RANDOM % 60)))00" "$IDX"
  rm -f "$CLAUDE_STATE_DIR/release-nudge" "$CLAUDE_STATE_DIR"/*.claim.* \
    "$CLAUDE_STATE_DIR/memory-index/$SLUG" "$CLAUDE_STATE_DIR"/memory-index/*.claim.* "$RUNS"
  printf 'v1.0.3\n' > "$LATEST"; printf 'version=v1.0.2\n' > "$VERSION"
}
NUDGES=(CLAUDE_HARNESS_LATEST="$LATEST"
        CLAUDE_HARNESS_VERSION="$VERSION" MEMORY_INDEX_PRESSURE_LINES=1)

echo ""
echo "=== a slow section: the ones after it are not started, and are named ==="
# Bounds from this machine, not fixed seconds. B is one ordinary run here, so the
# sections before the slow one start inside B+1 (whole seconds) and a budget of
# B+3 leaves them room under a load that grows between the two runs. The slow
# section sleeps as long as the budget, so each one after it starts past it.
due
S0=$SECONDS; run_tree sess-clean "${NUDGES[@]}" STUB_SLEEP=0 >/dev/null; B=$((SECONDS - S0))
due
BUD=$((B + 3)); SLOW=$BUD
S0=$SECONDS
OUT=$(run_tree sess-clean "${NUDGES[@]}" STUB_SLEEP=$SLOW CLAUDE_SESSION_START_BUDGET=$BUD)
EL=$((SECONDS - S0))
check_contains "one line names each section it skipped" \
  "session-start: past its $BUD s budget, skipped: worktree-prune release-nudge resume-drift" "$OUT"
check_not_contains "no nudge from a skipped section" "Harness v1.0.3 is available" "$OUT"
check_eq "the slow section ran once, started in budget" "1" "$(cat "$RUNS" 2>/dev/null | wc -l | tr -d ' ')"
[ "$EL" -le $((B + SLOW + 2)) ] && pass "back in ${EL}s, not hung (an ordinary run here: ${B}s, the slow section ${SLOW}s)" \
  || fail "elapsed" "${EL}s; an ordinary run here ${B}s, the slow section ${SLOW}s"
due
mkdir -p "$TMP/mods/sess-clean/m1/.claude-plugin"; : > "$TMP/mods/sess-clean/m1/.claude-plugin/plugin.json"
OUT=$(run_tree sess-clean "${NUDGES[@]}" CLAUDE_SESSION_START_BUDGET=0 CLAUDE_DEV_MODS_DIR="$TMP/mods")
check_contains "a budget already spent names every section" \
  "skipped: git-context memory-index worktree-prune release-nudge resume-drift" "$OUT"
check_contains "and still names a mod loading from this session: no process, a safety notice" \
  "Mod loading from this session: $TMP/mods/sess-clean/m1" "$OUT"
due
OUT=$(run_tree sess-clean "${NUDGES[@]}" SECONDS=100)
# The file's budget is 60, so a SECONDS of 100 kept from the environment would
# skip every section; an ordinary run on a loaded machine does not.
check_not_contains "a SECONDS in the environment does not spend the budget" "past its" "$OUT"
check_contains "and the sections run" "Harness v1.0.3 is available" "$OUT"
due
OUT=$(run_tree sess-clean "${NUDGES[@]}")
check_not_contains "under budget nothing is named" "past its" "$OUT"
check_contains "and the sections run" "Harness v1.0.3 is available" "$OUT"
# The hook's own default, end to end: a 4 s section passes 3 s on a machine of any
# speed, so the line names the default whether or not the index started in time.
due
OUT=$(run_tree sess-clean -u CLAUDE_SESSION_START_BUDGET "${NUDGES[@]}" STUB_SLEEP=4)
check_contains "with none set, the budget is the hook's own 3 s" "session-start: past its 3 s budget, skipped:" "$OUT"
check_eq "settings.json stops it at 30 s, not Claude Code's default 10 minutes" "30" \
  "$(jq '.hooks.SessionStart[0].hooks[0].timeout' config/settings.json)"

echo ""
echo "=== 14 sessions resuming together: the per-machine work runs once ==="
due
for i in $(seq 1 14); do run_tree "storm-$i" "${NUDGES[@]}" > "$TMP/storm-$i.out" & done
wait
check_eq "the index tool ran once" "1" "$(cat "$RUNS" 2>/dev/null | wc -l | tr -d ' ')"
check_eq "one session showed the release nudge" "1" "$(cat "$TMP"/storm-*.out | grep -c 'Harness v1.0.3 is available')"
check_eq "one claim is left" "1" "$(ls "$CLAUDE_STATE_DIR"/release-nudge.claim.* | wc -l | tr -d ' ')"

echo ""
echo "=== claims from an earlier day: a storm still does the work once, and clears them ==="
# After a reboot, a session killed mid-claim leaves its claim; the next storm must
# not run the work twice (the timed lock this replaced did, 6 of 8 trials).
due
: > "$CLAUDE_STATE_DIR/release-nudge.claim.v1.0.3_2000-01-01"
for i in $(seq 1 14); do run_tree "storm2-$i" "${NUDGES[@]}" > "$TMP/storm2-$i.out" & done
wait
check_eq "the release nudge once" "1" "$(cat "$TMP"/storm2-*.out | grep -c 'Harness v1.0.3 is available')"
check_eq "the old claims are gone" "" "$(ls "$CLAUDE_STATE_DIR"/*.claim.*2000-01-01 2>/dev/null)"
due
: > "$CLAUDE_STATE_DIR/release-nudge.claim.v1.0.3_$(date +%Y-%m-%d)"
OUT=$(run_tree sess-clean "${NUDGES[@]}")
check_not_contains "today's claim left by a killed run costs that day's nudge, no more" "Harness v1.0.3 is available" "$OUT"

echo ""
echo "=== a storm past its budget: no session shows the nudge, and the next start does ==="
# The budget wins over the nudge. A section skipped for time claims nothing, so an
# old claim stays (a few bytes) and the nudge waits for the next start in budget.
due
: > "$CLAUDE_STATE_DIR/release-nudge.claim.v1.0.3_2000-01-01"
for i in $(seq 1 14); do run_tree "storm3-$i" "${NUDGES[@]}" CLAUDE_SESSION_START_BUDGET=0 > "$TMP/storm3-$i.out" & done
wait
check_eq "no session showed the nudge" "0" "$(cat "$TMP"/storm3-*.out | grep -c 'Harness v1.0.3 is available')"
# By name: a claim taken for today would also clear the old ones, keeping the count.
check_eq "none claimed one; the old claim waits" "1 0" \
  "$(ls "$CLAUDE_STATE_DIR"/*-nudge.claim.*_2000-01-01 2>/dev/null | wc -l | tr -d ' ') $(ls "$CLAUDE_STATE_DIR"/*-nudge.claim.*_"$(date +%Y-%m-%d)" 2>/dev/null | wc -l | tr -d ' ')"
OUT=$(run_tree sess-clean "${NUDGES[@]}")
check_contains "the next start in budget shows the release nudge" "Harness v1.0.3 is available" "$OUT"
check_eq "and clears the old claims" "" "$(ls "$CLAUDE_STATE_DIR"/*.claim.*2000-01-01 2>/dev/null)"

echo ""
echo "=== an unwritable state folder: every session shows the nudge, as before ==="
due
chmod 555 "$CLAUDE_STATE_DIR"
A=$(run_tree sess-clean "${NUDGES[@]}"); B=$(run_tree sess-clean "${NUDGES[@]}")
chmod 755 "$CLAUDE_STATE_DIR"
check_eq "both sessions" "2" "$(printf '%s\n%s\n' "$A" "$B" | grep -c 'Harness v1.0.3 is available')"

echo ""
echo "=== nothing new on stderr from a fresh state folder ==="
due
rm -rf "$TMP/fresh-state"
ERR=$(jq -nc '{source:"resume", session_id:"sess-clean", hook_event_name:"SessionStart"}' \
  | env "${NUDGES[@]}" CLAUDE_STATE_DIR="$TMP/fresh-state" bash "$TREE/hooks/session-start.sh" 2>&1 >/dev/null)
check_eq "no 'No such file' from reading a stamp not yet written" "" "$ERR"
rm -f "$LATEST" "$VERSION"

echo ""
echo "=== disk: harness-update.sh's stamp warns once a measurement, and starts no du, find or python ==="
DSTAMP="$TMP/disk-usage"
export DRUNS="$TMP/disk-runs"
# Where an installed hook would find disk-space.py: a call to it lands in DRUNS.
for d in "$TREE" "$TREE/bin"; do printf 'import os\nopen(os.environ["DRUNS"], "a").write("run\\n")\n' > "$d/disk-space.py"; done
dstamp() {  # JOBS_BYTES BAZEL_BYTES SECONDS_AGO: a stamp measured that long ago, not yet warned about
  printf 'jobs_bytes=%s\nbazel_bytes=%s\norphan_bytes=120000000000\norphans=13\npartial=0\nmeasured=%s\ndate=2026-11-17\n' \
    "$1" "$2" "$(( $(date +%s) - $3 ))" > "$DSTAMP"
  rm -f "$CLAUDE_STATE_DIR/disk-warning" "$CLAUDE_STATE_DIR"/disk-warning.claim.*
}
dstart() { run_tree sess-clean CLAUDE_DISK_STAMP="$DSTAMP" "$@"; }
dstamp 145500000000 0 3600
OUT=$(dstart)
check_contains "jobs over 50 GB: the size and the command" \
  "Job folders in ~/.claude/jobs hold 145.5 GB (warns past 50 GB). Each job folder's size and tmp entries: python3 ~/.claude/disk-space.py report" "$OUT"
check_not_contains "the Bazel root under its threshold is not named" "Bazel output root" "$OUT"
check_not_contains "a second start: no second warning for the same measurement" "## Disk" "$(dstart)"
sed -i.bak "s/^measured=.*/measured=$(( $(date +%s) - 60 ))/" "$DSTAMP" && rm -f "$DSTAMP.bak"
check_contains "the next day's measurement warns again" "## Disk, as harness-update.sh measured it on 2026-11-17" "$(dstart)"
dstamp 0 131000000000 3600
OUT=$(dstart)
check_contains "the Bazel root over 100 GB: its orphans and the command" \
  "The Bazel output root holds 131.0 GB (warns past 100 GB), 120.0 GB of it in 13 output bases whose workspace is gone. Each base: python3 ~/.claude/disk-space.py bazel" "$OUT"
check_not_contains "jobs under their threshold are not named" "Job folders in" "$OUT"
dstamp 40000000000 90000000000 3600
check_not_contains "both under their thresholds: silent" "## Disk" "$(dstart)"
dstamp 20000000000 0 3600
check_contains "CLAUDE_DISK_WARN_JOBS_GB lowers the threshold" "warns past 10 GB" "$(dstart CLAUDE_DISK_WARN_JOBS_GB=10)"
dstamp 145500000000 0 $((3 * 86400))
check_not_contains "a stamp three days old: silent" "## Disk" "$(dstart)"
rm -f "$DSTAMP"
check_not_contains "no stamp: silent" "## Disk" "$(dstart)"
printf 'jobs_bytes=a[$(touch %s/pwned1)]\nmeasured=$(touch %s/pwned2)\n' "$TMP" "$TMP" > "$DSTAMP"
OUT=$(dstart CLAUDE_DISK_WARN_JOBS_GB="a[\$(touch $TMP/pwned3)]")
check_eq "no stamp field or threshold runs as code" "" "$(ls "$TMP"/pwned* 2>/dev/null)"
dstamp 145500000000 0 3600
rm -f "$DRUNS"
TRACE=$(jq -nc '{source:"startup", session_id:"sess-clean", hook_event_name:"SessionStart"}' \
  | env CLAUDE_DISK_STAMP="$DSTAMP" CLAUDE_GUARD_TIMING_LOG="$TMP/no-timing-log" bash -x "$TREE/hooks/session-start.sh" 2>&1)
check_contains "traced start: the warning shows" "Job folders in ~/.claude/jobs hold 145.5 GB" "$TRACE"
check_eq "and no du, find or python ran" "" \
  "$(printf '%s\n' "$TRACE" | grep -E '^\++ *([^ ]*/)?(du|find|python3?|disk-space\.py)( |$)')"
check_eq "and nothing called disk-space.py" "" "$(cat "$DRUNS" 2>/dev/null)"
dstamp 145500000000 0 3600
rm -rf "$TMP/fresh-disk-state"
ERR=$(jq -nc '{source:"startup", session_id:"sess-clean", hook_event_name:"SessionStart"}' \
  | env CLAUDE_DISK_STAMP="$DSTAMP" CLAUDE_STATE_DIR="$TMP/fresh-disk-state" bash "$TREE/hooks/session-start.sh" 2>&1 >/dev/null)
check_eq "a fresh state folder: nothing on stderr" "" "$ERR"
check_eq "and the measurement is recorded as warned" "$(sed -n 's/^measured=//p' "$DSTAMP")" "$(cat "$TMP/fresh-disk-state/disk-warning" 2>/dev/null)"
# memory-lint's pending lists: one a turn that ended by interrupt left two days ago, one from today.
mkdir -p "$CLAUDE_STATE_DIR/lint-pending"
printf '1 /x/memory/a.md\n' > "$CLAUDE_STATE_DIR/lint-pending/old-session"; touch -t "$(date -v-2d +%Y%m%d%H%M 2>/dev/null || date -d '2 days ago' +%Y%m%d%H%M)" "$CLAUDE_STATE_DIR/lint-pending/old-session"
printf '1 /x/memory/b.md\n' > "$CLAUDE_STATE_DIR/lint-pending/new-session"
dstamp 20000000000 0 3600
dstart >/dev/null
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -e "$CLAUDE_STATE_DIR/lint-pending/old-session" ] || break; sleep 0.3; done
check_eq "a pending list over a day old is deleted at the daily measurement" "gone" "$([ -e "$CLAUDE_STATE_DIR/lint-pending/old-session" ] && echo kept || echo gone)"
check_eq "and one from today stays" "kept" "$([ -e "$CLAUDE_STATE_DIR/lint-pending/new-session" ] && echo kept || echo gone)"
rm -rf "$CLAUDE_STATE_DIR/lint-pending" "$CLAUDE_STATE_DIR/lint-pending-prune.claim."*
rm -f "$DSTAMP"

echo ""
echo "=== kill and reboot latches past their 6 h: every start, with no disk stamp or pending list ==="
# Nothing else removes them on a machine without mem-monitor.
HL="$CLAUDE_HARNESS_STATE"; mkdir -p "$HL/kill-latch" "$HL/reboot-latch"
for d in kill-latch reboot-latch; do
  printf '1\nx\n' > "$HL/$d/old"; touch -t "$(date -v-7H +%Y%m%d%H%M 2>/dev/null || date -d '7 hours ago' +%Y%m%d%H%M)" "$HL/$d/old"
  printf '9999999999\nx\n' > "$HL/$d/new"
done
[[ ! -e "$CLAUDE_STATE_DIR/lint-pending" ]] && pass "(no pending list, so the daily prune does not run)" || fail "setup" "lint-pending exists"
run_tree sess-clean CLAUDE_DISK_STAMP="$TMP/none" >/dev/null
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -e "$HL/reboot-latch/old" ] || break; sleep 0.3; done
check_eq "kill and reboot latches written over 6 h ago are deleted" "gone gone" \
  "$(for d in kill-latch reboot-latch; do [ -e "$HL/$d/old" ] && printf 'kept ' || printf 'gone '; done | sed 's/ $//')"
check_eq "and newer ones stay" "kept kept" \
  "$(for d in kill-latch reboot-latch; do [ -e "$HL/$d/new" ] && printf 'kept ' || printf 'gone '; done | sed 's/ $//')"
rm -rf "$HL/kill-latch" "$HL/reboot-latch"

echo ""
echo "=== a large transcript: its own session is nudged on resume, once per measurement ==="
tstamp() {  # SECONDS_AGO: a stamp under every threshold, listing two sessions' transcripts
  dstamp 0 0 "$1"; printf 'transcript=sess-clean 612000000 13\ntranscript=other-sess 414000000 2\n' >> "$DSTAMP"
  rm -f "$CLAUDE_STATE_DIR"/*.transcript.claim.*
}
tstamp 3600
OUT=$(dstart)
check_contains "resume of a listed session: its size and compactions" "It held 612 MB after 13 compactions" "$OUT"
check_contains "and where to see them all" "python3 ~/.claude/disk-space.py report" "$OUT"
check_contains "it names the tracker's shape and says restart" "(Scope, Open, Owed, Settled, Next on restart; rules/working-agreement.md), then restart in a fresh session" "$OUT"
check_not_contains "and no disk warning under the thresholds" "## Disk" "$OUT"
check_not_contains "a second resume, same measurement: silent" "This session's transcript" "$(dstart)"
check_contains "another listed session gets its own" "It held 414 MB after 2 compactions" \
  "$(run_tree other-sess CLAUDE_DISK_STAMP="$DSTAMP")"
check_not_contains "an unlisted session: silent" "This session's transcript" "$(run_tree sess-unlisted CLAUDE_DISK_STAMP="$DSTAMP")"
tstamp 3600
check_contains "a compaction of a listed session, not only a resume" "It held 612 MB after 13 compactions" \
  "$(jq -nc '{source:"compact", session_id:"sess-clean", hook_event_name:"SessionStart"}' \
     | env CLAUDE_DISK_STAMP="$DSTAMP" bash "$TREE/hooks/session-start.sh" 2>/dev/null)"
tstamp 3600
check_not_contains "a startup, not a resume: silent" "This session's transcript" \
  "$(jq -nc '{source:"startup", session_id:"sess-clean", hook_event_name:"SessionStart"}' \
     | env CLAUDE_DISK_STAMP="$DSTAMP" bash "$TREE/hooks/session-start.sh" 2>/dev/null)"
tstamp $((3 * 86400))
check_not_contains "a stamp over two days old: silent" "This session's transcript" "$(dstart)"
tstamp 3600; printf 'transcript=sess-clean 9$(touch %s/pwned4) 1\n' "$TMP" >> "$DSTAMP"
OUT=$(dstart)
check_eq "a transcript line runs nothing" "" "$(ls "$TMP"/pwned4 2>/dev/null)"
rm -f "$DSTAMP"

echo ""
echo "=== idle session transcripts across the machine: any start, once per measurement ==="
astamp() {  # COUNT BYTES DAYS SECONDS_AGO [MB]
  dstamp 0 0 "$4"; printf 'transcripts_idle=%s %s %s\ntranscript_mb=%s\n' "$1" "$2" "$3" "${5:-150}" >> "$DSTAMP"
  rm -f "$CLAUDE_STATE_DIR"/transcripts-warning*
}
startup() { jq -nc '{source:"startup", session_id:"sess-new", hook_event_name:"SessionStart"}' \
  | env CLAUDE_DISK_STAMP="$DSTAMP" "$@" bash "$TREE/hooks/session-start.sh" 2>/dev/null; }
astamp 7 5240000000 30 3600
OUT=$(startup)
check_contains "a startup: the count, the size line, the days, the GB and the date" "Up to 7 session transcripts past 150 MB, idle 30 days or more, hold 5.2 GB in ~/.claude/projects (harness-update.sh, 2026-11-17)." "$OUT"
check_contains "it says what kind of cost, and the command" "This is disk space; no speed effect was measured. The listing checks each against live sessions and jobs and moves nothing without its digest: python3 ~/.claude/disk-space.py transcripts" "$OUT"
check_contains "under its own heading" "## Idle session transcripts" "$OUT"
check_not_contains "and not the old wording" "write the handoff, then restart. Each one" "$OUT"
check_not_contains "a second start, same measurement: silent" "## Idle session transcripts" "$(startup)"
astamp 3 900000000 45 3600
check_contains "the days are the stamp's (45), not a fixed 30" "idle 45 days or more, hold 0.9 GB" "$(startup)"
astamp 1 200000000 30 3600 200
check_contains "one: singular, and the stamp's size line" "Up to 1 session transcript past 200 MB, idle 30 days or more" "$(startup)"
check_not_contains "singular has no plural s" "Up to 1 session transcripts" "$(startup)"
astamp 4 612000000 30 $((3 * 86400))
check_not_contains "a stamp over two days old: silent" "## Idle session transcripts" "$(startup)"
astamp 0 0 30 3600
check_not_contains "COUNT 0: silent" "## Idle session transcripts" "$(startup)"
dstamp 0 0 3600; printf 'transcript_mb=150\n' >> "$DSTAMP"; rm -f "$CLAUDE_STATE_DIR"/transcripts-warning*
check_not_contains "no transcripts_idle line: silent" "## Idle session transcripts" "$(startup)"
dstamp 0 0 3600; printf 'transcripts_active=4 612000000 65\ntranscript_mb=150\n' >> "$DSTAMP"; rm -f "$CLAUDE_STATE_DIR"/transcripts-warning*
OUT=$(startup)
check_not_contains "an old transcripts_active line alone: silent" "session transcripts" "$OUT"
check_not_contains "and no old heading" "## Large session transcripts" "$OUT"
for bad in 'transcripts_idle=4 a[$(touch${IFS}%s/pwned5)] 30' 'transcripts_idle=$(touch %s/pwned5) 5 30' 'transcripts_idle=`touch %s/pwned5` 5 30' \
           'transcripts_idle=1; touch %s/pwned5' 'transcripts_idle=4 99999999999999999999 30' 'transcripts_idle=4 612000000 30 9' \
           'transcripts_idle=4 612000000 12345' 'transcripts_idle=1234567 612000000 30' 'transcripts_idle=4  612000000 30'; do
  astamp 0 0 30 3600; rm -f "$TMP/pwned5"
  # shellcheck disable=SC2059
  printf "$bad\n" "$TMP" >> "$DSTAMP"
  OUT=$(startup)
  check_eq "a crafted line prints nothing and runs nothing: ${bad:0:40}" "" "$(printf '%s' "$OUT" | grep -F 'Idle session transcripts')$(ls "$TMP"/pwned5 2>/dev/null)"
done
astamp 4 612000000 30 3600
startup CLAUDE_SESSION_START_BUDGET=0 >/dev/null
check_eq "a start past its budget claims nothing" "" "$(ls "$CLAUDE_STATE_DIR"/transcripts-warning* 2>/dev/null)"
rm -f "$DSTAMP"

echo ""
echo "=== slow Bash guards: once per measurement, past 1 s ==="
gstamp() {  # P90_MS SECONDS_AGO
  dstamp 0 0 "$2"; printf 'guard_p90_ms=%s\nguard_calls=200\n' "$1" >> "$DSTAMP"
  rm -f "$CLAUDE_STATE_DIR"/guard-latency*
}
gstamp 1440 3600
OUT=$(dstart)
check_contains "past 1 s: the p90 and the command" "1 in 10 waited 1.4 s or more for its slowest guard (says so past 1.0 s). Which guard: bash ~/.claude/harness-src/doctor.sh --latency" "$OUT"
check_not_contains "a second start, same measurement: silent" "## Bash guards" "$(dstart)"
gstamp 1440 3600
check_contains "any start, not only a resume" "## Bash guards" \
  "$(jq -nc '{source:"startup", session_id:"sess-clean", hook_event_name:"SessionStart"}' \
     | env CLAUDE_DISK_STAMP="$DSTAMP" bash "$TREE/hooks/session-start.sh" 2>/dev/null)"
gstamp 900 3600
check_not_contains "under 1 s: silent" "## Bash guards" "$(dstart)"
gstamp 900 3600
check_contains "CLAUDE_GUARD_P90_WARN_MS lowers the line" "waited 0.9 s or more" "$(dstart CLAUDE_GUARD_P90_WARN_MS=500)"
gstamp 5000 $((3 * 86400))
check_not_contains "a stamp over two days old: silent" "## Bash guards" "$(dstart)"
rm -f "$DSTAMP"

echo ""
echo "=== resume drift hashes every edited file in one process ==="
SAME="$TMP/same.txt" MOVED="$TMP/with space.txt" SHUT="$TMP/shut.txt" LAST="$TMP/last.txt"
printf 'a\n' > "$SAME"; printf 'b\n' > "$MOVED"; printf 'c\n' > "$SHUT"; printf 'd\n' > "$LAST"
H_SAME=$(shasum -a 256 "$SAME" | awk '{print $1}'); H_SHUT=$(shasum -a 256 "$SHUT" | awk '{print $1}')
H_LAST=$(shasum -a 256 "$LAST" | awk '{print $1}')
# The unreadable file sits between two unchanged ones: hashes are matched by path, not by position.
jq -n --arg a "$SAME" --arg ha "$H_SAME" --arg b "$MOVED" --arg c "$SHUT" --arg hc "$H_SHUT" --arg d "$LAST" --arg hd "$H_LAST" \
  '{session_id:"sess-many", git_head:"", edited_files:[{path:$a, sha256:$ha, exists:true},
    {path:$b, sha256:"0000", exists:true}, {path:$c, sha256:$hc, exists:true}, {path:$d, sha256:$hd, exists:true}]}' > "$CLAUDE_STATE_DIR/sess-many.json"
chmod 000 "$SHUT"
OUT=$(run_resume "sess-many")
chmod 644 "$SHUT"
check_contains "a changed file with a space in its name" "drifted: $MOVED" "$OUT"
check_not_contains "an unchanged file is not named" "drifted: $SAME" "$OUT"
check_contains "a file the hasher cannot read has drifted" "drifted: $SHUT" "$OUT"
check_not_contains "an unchanged file after it is not named" "drifted: $LAST" "$OUT"

echo ""
echo "=== zsh options go into Claude's env file, once ==="
ZLINE='if [ -n "${ZSH_VERSION:-}" ]; then setopt no_nomatch no_equals; fi'
ENVF="$TMP/session-env/hook-0.sh"; mkdir -p "${ENVF%/*}"; printf 'export KEEP=1\n' > "$ENVF"
for src in startup resume; do
  jq -nc --arg s "$src" '{source:$s, session_id:"sess-clean", hook_event_name:"SessionStart"}' \
    | env CLAUDE_ENV_FILE="$ENVF" bash "$TREE/hooks/session-start.sh" >/dev/null 2>&1
done
check_eq "two starts write the line once" "1" "$(grep -cxF "$ZLINE" "$ENVF")"
check_eq "and keep what was there" "export KEEP=1" "$(head -1 "$ENVF")"
rm -f "$ENVF"
run_tree sess-clean CLAUDE_ENV_FILE="$ENVF" >/dev/null
check_eq "a missing env file is created with it" "$ZLINE" "$(cat "$ENVF" 2>/dev/null)"
check_eq "under bash the hook's file is status 0 with set -u" "0" "$(bash -uc ". '$ENVF'; echo \$?" 2>&1)"
if command -v zsh >/dev/null 2>&1; then
  check_eq "zsh alone: an unmatched glob fails the command (the trap)" "no matches found" \
    "$(cd "$TMP" && zsh -fc 'echo nothing-here-*' 2>&1 | grep -o 'no matches found')"
  check_eq "zsh with the hook's file: the glob reaches the command" "nothing-here-*" \
    "$(cd "$TMP" && zsh -fc ". '$ENVF'; echo nothing-here-*" 2>&1)"
  check_eq "zsh alone: ==== is read as =cmd (the trap)" "not found" \
    "$(zsh -fc 'setopt equals; echo ====' 2>&1 | grep -o 'not found')"
  check_eq "zsh with the hook's file: ==== prints" "====" "$(zsh -fc "setopt equals; . '$ENVF'; echo ====" 2>&1)"
  # no_nomatch alone keeps a failed =word as typed; =ls names a real command.
  check_eq "zsh with the hook's file: =ls stays as typed" "=ls" "$(zsh -fc "setopt equals; . '$ENVF'; echo =ls" 2>&1)"
fi
rm -f "$ENVF"
run_tree sess-clean CLAUDE_ENV_FILE="$ENVF" CLAUDE_ZSH_OPTS=off >/dev/null
check_eq "CLAUDE_ZSH_OPTS=off writes nothing" "no" "$([ -e "$ENVF" ] && echo yes || echo no)"

echo "=== machine-wide notices: only an attended start claims and prints them ==="
# CLAUDE_CODE_SESSION_ATTENDED is 0 for a background or `claude -p` start. One stamp
# holds all four notices: the release nudge, disk, idle transcripts, slow guards.
HEADS=("Harness v1.0.3 is available" "## Disk, as harness-update.sh measured" "## Idle session transcripts" "## Bash guards")
CLAIMS=(release-nudge disk-warning transcripts-warning guard-latency)
allnotices() {  # arms every notice; the env words for a run go in ENVN
  due
  dstamp 145500000000 0 3600
  printf 'transcripts_idle=7 5240000000 30\ntranscript_mb=150\nguard_p90_ms=1440\nguard_calls=200\n' >> "$DSTAMP"
  rm -f "$CLAUDE_STATE_DIR"/transcripts-warning* "$CLAUDE_STATE_DIR"/guard-latency*
  ENVN=(CLAUDE_HARNESS_LATEST="$LATEST" CLAUDE_HARNESS_VERSION="$VERSION" CLAUDE_DISK_STAMP="$DSTAMP")
}
claims_of() { local c; for c in "${CLAIMS[@]}"; do ls "$CLAUDE_STATE_DIR/$c".claim.* 2>/dev/null; done; }
is_json() { printf '%s' "$1" | jq -e '.systemMessage and .hookSpecificOutput.additionalContext' >/dev/null 2>&1 && echo yes || echo no; }
not_json() { printf '%s' "$1" | jq -e . >/dev/null 2>&1 && echo yes || echo no; }
allnotices
OUT=$(run_tree sess-clean "${ENVN[@]}" CLAUDE_CODE_SESSION_ATTENDED=0)
for i in 0 1 2 3; do
  check_not_contains "unattended prints none: ${HEADS[$i]}" "${HEADS[$i]}" "$OUT"
  check_eq "unattended takes no claim: ${CLAIMS[$i]}" "" "$(ls "$CLAUDE_STATE_DIR/${CLAIMS[$i]}".claim.* 2>/dev/null)"
done
check_eq "unattended output is plain text, not JSON" "no" "$(not_json "$OUT")"
check_contains "unattended still prints the git context" "## Git context" "$OUT"
# The same stamps, not yet claimed: the first attended start gets every notice (the control).
OUT=$(run_tree sess-clean "${ENVN[@]}" CLAUDE_CODE_SESSION_ATTENDED=1)
for i in 0 1 2 3; do
  check_contains "attended prints: ${HEADS[$i]}" "${HEADS[$i]}" "$OUT"
  check_eq "attended claims: ${CLAIMS[$i]}" "1" "$(ls "$CLAUDE_STATE_DIR/${CLAIMS[$i]}".claim.* 2>/dev/null | wc -l | tr -d ' ')"
done
allnotices
OUT=$(run_tree sess-clean "${ENVN[@]}")
for i in 0 1 2 3; do check_contains "unset behaves as attended: ${HEADS[$i]}" "${HEADS[$i]}" "$OUT"; done
check_eq "unset takes all four claims" "4" "$(claims_of | wc -l | tr -d ' ')"

echo ""
echo "=== an attended start with a notice: one JSON object, the notice shown and the whole text in context ==="
allnotices
OUT=$(run_tree sess-clean "${ENVN[@]}" CLAUDE_CODE_SESSION_ATTENDED=1)
check_eq "jq -e: systemMessage and additionalContext" "yes" "$(is_json "$OUT")"
check_eq "exactly one object, nothing around it" "1" "$(printf '%s' "$OUT" | jq -s 'length' 2>/dev/null)"
check_eq "hookEventName" "SessionStart" "$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.hookEventName' 2>/dev/null)"
J_SYS=$(printf '%s' "$OUT" | jq -r '.systemMessage' 2>/dev/null); J_CTX=$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
check_contains "the context holds the git context" "## Git context" "$J_CTX"
for i in 0 1 2 3; do
  check_contains "systemMessage names: ${HEADS[$i]}" "${HEADS[$i]}" "$J_SYS"
  check_contains "context names: ${HEADS[$i]}" "${HEADS[$i]}" "$J_CTX"
done
check_not_contains "the git context is not shown to the person" "## Git context" "$J_SYS"
# Resume with a notice, drift and a dev mod: still one whole object.
write_snap "sess-drift" "$TARGET" "$STALE_HASH" "true"
mkdir -p "$TMP/mods/sess-drift/m2/.claude-plugin"; : > "$TMP/mods/sess-drift/m2/.claude-plugin/plugin.json"
allnotices
OUT=$(run_tree sess-drift "${ENVN[@]}" CLAUDE_CODE_SESSION_ATTENDED=1 CLAUDE_DEV_MODS_DIR="$TMP/mods")
check_eq "resume, notice, drift and a mod: parses whole" "yes" "$(is_json "$OUT")"
J_CTX=$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
check_contains "the context holds the drift" "drifted: $TARGET" "$J_CTX"
check_contains "and the mod notice" "Mod loading from this session: $TMP/mods/sess-drift/m2" "$J_CTX"
check_not_contains "and the drift is not in the shown message" "Resume drift" "$(printf '%s' "$OUT" | jq -r '.systemMessage' 2>/dev/null)"
# The budget line is written by the EXIT trap. Not timed: a busy machine spent a 3 s budget
# before the disk notice. In a copy, in_budget skips only the two sections after the notice,
# so this run has the notice, a mod and the skip. The older budget test times the mechanism.
T2="$TMP/tree2"; mkdir -p "$T2"; cp -R hooks "$T2/hooks"
sed 's/^in_budget() {.*/in_budget() { case "$1" in guard-timing|resume-drift) SKIPPED="$SKIPPED $1"; return 1 ;; esac; return 0; }/' \
  hooks/session-start.sh > "$T2/hooks/session-start.sh"
check_eq "the copy's in_budget skips by name (a renamed line fails here, not silently)" "1 changed" \
  "$(grep -c '^in_budget() { case' "$T2/hooks/session-start.sh") $(cmp -s hooks/session-start.sh "$T2/hooks/session-start.sh" && echo same || echo changed)"
printf 'small\n' > "$CLAUDE_GUARD_TIMING_LOG"
due; dstamp 145500000000 0 3600; printf 'transcripts_idle=7 5240000000 30\ntranscript_mb=150\n' >> "$DSTAMP"
rm -f "$CLAUDE_STATE_DIR"/transcripts-warning*; : > "$CLAUDE_STATE_DIR/transcripts-warning.claim.old"
OUT=$(jq -nc '{source:"resume", session_id:"sess-drift", hook_event_name:"SessionStart"}' \
  | env CLAUDE_DISK_STAMP="$DSTAMP" CLAUDE_CODE_SESSION_ATTENDED=1 CLAUDE_DEV_MODS_DIR="$TMP/mods" \
    bash "$T2/hooks/session-start.sh" 2>/dev/null)
check_eq "a start past its budget with a notice: parses whole" "yes" "$(is_json "$OUT")"
J_CTX=$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
check_contains "the trap's skipped line is in the context" "budget, skipped: guard-timing resume-drift" "$J_CTX"
check_contains "and the notice came first" "## Disk, as harness-update.sh measured" "$J_CTX"
check_not_contains "and the skipped line is not shown as a notice" "past its" "$(printf '%s' "$OUT" | jq -r '.systemMessage' 2>/dev/null)"
check_contains "the mod notice is in the context too" "Mod loading from this session" "$J_CTX"
rm -f "$CLAUDE_GUARD_TIMING_LOG"

echo ""
echo "=== a start with no machine-wide notice: plain text, and no process more than before ==="
rm -f "$DSTAMP" "$CLAUDE_STATE_DIR"/*.claim.*
OUT=$(run_tree sess-clean CLAUDE_CODE_SESSION_ATTENDED=1)
check_eq "plain text, not JSON" "no" "$(not_json "$OUT")"
check_contains "the git context as before" "## Git context" "$OUT"
# Only the per-session transcript notice: not machine-wide, so plain too.
tstamp 3600
OUT=$(run_tree sess-clean CLAUDE_CODE_SESSION_ATTENDED=1 CLAUDE_DISK_STAMP="$DSTAMP")
check_contains "the session's transcript notice prints" "This session's transcript" "$OUT"
check_eq "and is plain text" "no" "$(not_json "$OUT")"
# Counted, not timed. The programs the hook can start go through a logging shim. Subshells are
# the rises in BASH_SUBSHELL between traced lines (BASHPID is bash 4 and later; macOS has 3.2).
# Budgets are the counts before this change, for a startup with no state: one jq reads the
# input, nothing else starts, and 8 subshells are entered.
XSH="$TMP/xshim"; XLOG="$TMP/xlog"; mkdir -p "$XSH" "$TMP/x/hooks"; cp -R hooks/. "$TMP/x/hooks/"
for n in jq git date head wc tr rm find mv sort ps sed awk cat basename dirname readlink sysctl; do
  r=$(command -v "$n" 2>/dev/null) || continue
  printf '#!/bin/sh\necho %s >> "%s"\nexec "%s" "$@"\n' "$n" "$XLOG" "$r" > "$XSH/$n"; chmod +x "$XSH/$n"
done
sed "s#^export PATH=\"#export PATH=\"$XSH:#" hooks/lib.sh > "$TMP/x/hooks/lib.sh"
xcount() {  # sets XE (programs started) and XS (subshells entered)
  local pl; pl=$(jq -nc --arg d "$TMP" '{source:"startup", session_id:"sess-x", cwd:$d}')
  : > "$XLOG"
  printf '%s' "$pl" | env CLAUDE_CODE_SESSION_ATTENDED=1 CLAUDE_HOST_BIN=/bin/sh CLAUDE_DISK_STAMP="$TMP/none" \
    bash "$TMP/x/hooks/session-start.sh" >/dev/null 2>&1
  XE=$(wc -l < "$XLOG" | tr -d ' ')
  local tr; tr=$(printf '%s' "$pl" | env CLAUDE_CODE_SESSION_ATTENDED=1 CLAUDE_HOST_BIN=/bin/sh CLAUDE_DISK_STAMP="$TMP/none" \
    PS4='+@${BASH_SUBSHELL}@ ' bash -x "$TMP/x/hooks/session-start.sh" 2>&1 >/dev/null)
  # No marker: this bash ignored PS4 from the environment (it does as root). Unread,
  # so each subshell check fails rather than comparing two zeros.
  grep -q '^+*@[0-9]*@ ' <<<"$tr" || { XS=unread; return; }
  XS=$(printf '%s\n' "$tr" | sed -n 's/^+*@\([0-9]*\)@.*/\1/p' | awk 'BEGIN { p = 0 } { if ($1 > p) n += $1 - p; p = $1 } END { print n + 0 }')
}
rm -f "$DSTAMP"
xcount
# On macOS the restart check reads the boot id with one sysctl; Linux reads a file.
XB=1; [[ "$OSTYPE" == darwin* ]] && XB=2
[ "$XE" -le "$XB" ] && pass "a plain start runs $XE program(s) (the input's jq, and sysctl on macOS; before this change: 1)" || fail "plain start execs" "$XE programs: $(sort "$XLOG" | uniq -c | tr -s ' \n' ' ')"
[ "$XS" -le 8 ] && pass "and enters $XS subshells in a trace (before this change: 8)" || fail "plain start subshells" "$XS subshells"

echo ""
echo "=== housekeeping is not a notice: an unattended start still does it ==="
mkdir -p "$CLAUDE_STATE_DIR/lint-pending"; printf '1 /x/memory/a.md\n' > "$CLAUDE_STATE_DIR/lint-pending/old-session"
touch -t "$(date -v-2d +%Y%m%d%H%M 2>/dev/null || date -d '2 days ago' +%Y%m%d%H%M)" "$CLAUDE_STATE_DIR/lint-pending/old-session"
allnotices; rm -f "$CLAUDE_STATE_DIR"/lint-pending-prune.claim.*
run_tree sess-clean "${ENVN[@]}" CLAUDE_CODE_SESSION_ATTENDED=0 >/dev/null
check_eq "the lint-pending prune claim is taken" "1" "$(ls "$CLAUDE_STATE_DIR"/lint-pending-prune.claim.* 2>/dev/null | wc -l | tr -d ' ')"
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -e "$CLAUDE_STATE_DIR/lint-pending/old-session" ] || break; sleep 0.3; done
check_eq "and the old pending list is removed" "gone" "$([ -e "$CLAUDE_STATE_DIR/lint-pending/old-session" ] && echo kept || echo gone)"
rm -rf "$CLAUDE_STATE_DIR/lint-pending"
tstamp 3600
OUT=$(run_tree sess-clean CLAUDE_CODE_SESSION_ATTENDED=0 CLAUDE_DISK_STAMP="$DSTAMP")
check_contains "the session's own transcript notice is not gated" "It held 612 MB after 13 compactions" "$OUT"
check_eq "and its claim is taken" "1" "$(ls "$CLAUDE_STATE_DIR"/sess-clean.transcript.claim.* 2>/dev/null | wc -l | tr -d ' ')"

echo ""
echo "=== no jq: today's plain output, notice included ==="
JQ_REAL=$(command -v jq)
NOJQ="$TMP/nojq"; mkdir -p "$NOJQ" "$TMP/t3/hooks"; cp -R hooks/. "$TMP/t3/hooks/"
# One ln per folder, not per program (2,494 on one Mac): a name already linked
# fails and the first folder's stays, as on PATH.
for d in /usr/bin /bin /usr/sbin /sbin /opt/homebrew/bin; do
  [ -d "$d" ] && ln -s "$d"/* "$NOJQ"/ 2>/dev/null
done
rm -f "$NOJQ/jq"
sed "s#^export PATH=.*#export PATH=\"$NOJQ\"#" hooks/lib.sh > "$TMP/t3/hooks/lib.sh"
allnotices
OUT=$(printf '%s' '{"source":"resume"}' | env "${ENVN[@]}" CLAUDE_CODE_SESSION_ATTENDED=1 PATH="$NOJQ" "$(command -v bash)" "$TMP/t3/hooks/session-start.sh" 2>/dev/null)
check_contains "the notice prints as plain text" "## Disk, as harness-update.sh measured" "$OUT"
check_eq "and it is not JSON" "no" "$(printf '%s' "$OUT" | "$JQ_REAL" -e . >/dev/null 2>&1 && echo yes || echo no)"
rm -f "$DSTAMP"

echo ""
echo "=== A handoff is named to the session that wrote it, and to no other ==="
# End to end: memory-lint.sh records the write, session-start.sh names the file.
# A scratch HOME, for Claude Code's record of running sessions, which has the name.
HH="$TMP/hh"; mkdir -p "$HH/.claude/sessions" "$TMP/trackers"
TRK="$TMP/trackers/work.md"
mktrk() { printf '# t\n\nSTATE: 2026-12-16T08:18Z\n\n## Scope\nx\n\n## Open\nx\n\n## Owed\nx\n\n## Settled\nx\n\n## Next on restart\nx\n\nCrons: none\n' > "$1"; }
wrote() {  # wrote <sid> <file> [job dir]: what memory-lint.sh is told after a Write
  jq -nc --arg s "$1" --arg f "$2" '{tool_name:"Write",session_id:$s,tool_input:{file_path:$f}}' \
    | env HOME="$HH" CLAUDE_JOB_DIR="${3:-}" bash hooks/memory-lint.sh >/dev/null 2>&1
}
begin() {  # begin <source> <title> [job dir]
  jq -nc --arg s "$1" --arg t "$2" '{source:$s,session_id:"new-id",session_title:$t,hook_event_name:"SessionStart"}' \
    | env HOME="$HH" CLAUDE_JOB_DIR="${3:-}" bash "$HOOK" 2>/dev/null
}
live() { jq -nc --arg s "$1" --arg n "$2" '{sessionId:$s,name:$n}' > "$HH/.claude/sessions/$3.json"; }
mktrk "$TRK"; live sid-a "my work" 1; live sid-b "other" 2
check_not_contains "nothing recorded: nothing said" "Handoff:" "$(begin startup "my work")"
wrote sid-a "$TRK"
OUT=$(begin startup "my work")
check_contains "a fresh session of the same name is given the path" "Handoff: $TRK" "$OUT"
check_contains "with its STATE stamp" "(STATE: 2026-12-16T08:18Z)" "$OUT"
check_not_contains "not its contents" "## Next on restart" "$OUT"
for s in clear compact; do check_contains "source $s too" "Handoff: $TRK" "$(begin "$s" "my work")"; done
for s in resume fork; do check_not_contains "source $s still has its conversation: not said" "Handoff:" "$(begin "$s" "my work")"; done
check_not_contains "another name" "Handoff:" "$(begin startup "other")"
check_not_contains "a name that differs only where the file name does not" "Handoff:" "$(begin startup "my_work")"
check_not_contains "a name in another case" "Handoff:" "$(begin startup "My work")"
check_not_contains "no name" "Handoff:" "$(begin startup "")"
mktrk "$TMP/trackers/b.md"; wrote sid-b "$TMP/trackers/b.md"
check_contains "each session's own: the second one's" "Handoff: $TMP/trackers/b.md" "$(begin startup "other")"
check_contains "and the first one's is unchanged" "Handoff: $TRK" "$(begin startup "my work")"
LONG=$(printf 'long name %.0s' 1 2 3 4 5 6 7 8 9 10 11 12); live sid-long "$LONG" 3; wrote sid-long "$TRK"
check_contains "a name longer than the record's file name" "Handoff: $TRK" "$(begin clear "$LONG")"
check_not_contains "a longer name with the same first 100 characters" "Handoff:" "$(begin clear "${LONG}x")"
mktrk "$TMP/trackers/bg.md"
wrote sid-none "$TMP/trackers/bg.md" "/x/jobs/ab12cd34"
check_contains "a background session is matched by its job folder after /clear" "Handoff: $TMP/trackers/bg.md" "$(begin clear "renamed since" "/x/jobs/ab12cd34/")"
check_not_contains "another job folder is not" "Handoff:" "$(begin clear "renamed since" "/x/jobs/ffffffff")"
check_contains "the job folder outranks the name" "Handoff: $TMP/trackers/bg.md" "$(begin clear "my work" "/x/jobs/ab12cd34")"
mktrk "$TMP/trackers/second.md"; wrote sid-a "$TMP/trackers/second.md"
check_contains "the last handoff written wins" "Handoff: $TMP/trackers/second.md" "$(begin startup "my work")"
printf '# ledger\n\nrows\n' > "$TMP/trackers/ledger.md"; wrote sid-a "$TMP/trackers/ledger.md"
check_contains "a ledger is not a handoff and records nothing" "Handoff: $TMP/trackers/second.md" "$(begin startup "my work")"
rm -f "$TMP/trackers/second.md"
check_not_contains "a handoff since deleted: nothing said" "Handoff:" "$(begin startup "my work")"

echo ""
echo "=== the machine restarted: busy or unknown holds Bash on macOS until the user answers; idle is one line ==="
HS="$CLAUDE_HARNESS_STATE" BOOTF="$TMP/boot-id"
boot() { printf '%s\n1797670850\nSat Dec 19 01:00:50 2026\n' "$1" > "$BOOTF"; }
restart() {  # restart SID OSTYPE: a resume, the hook's stdout; its stderr (the notification) to $TMP/notify.out
  jq -nc --arg s "$1" '{source:"resume", session_id:$s, session_title:"mutants", cwd:"/w", hook_event_name:"SessionStart"}' \
    | env CLAUDE_BOOT_ID_FILE="$BOOTF" CLAUDE_OSTYPE="$2" CLAUDE_NOTIFY_DRY_RUN=1 bash "$HOOK" 2>"$TMP/notify.out"
}
boot BOOT-A
OUT=$(restart sess-r1 darwin26)
check_eq "a first start writes the stamp" "BOOT-A" "$(head -1 "$HS/boot/sess-r1" 2>/dev/null)"
check_not_contains "and says nothing of a restart" "restarted" "$OUT"
check_not_contains "the same boot again: nothing" "restarted" "$(restart sess-r1 darwin26)"
mkdir -p "$HS/session-status"; printf 'busy\nBOOT-A\nmutants\n/w\n' > "$HS/session-status/sess-r1"
boot BOOT-B
T0=$(date +%s); OUT=$(restart sess-r1 darwin26)
check_contains "a new boot, busy: says so with the time" "## The machine restarted at Sat Dec 19 01:00:50 2026" "$OUT"
check_contains "and what to do" "List what was in flight" "$OUT"
check_contains "and ask before restarting" "ask the user before restarting any of it" "$OUT"
check_contains "and that Bash waits" "Bash and Monitor calls are denied for this turn, until the user answers" "$OUT"
EXP=$(head -1 "$HS/reboot-latch/sess-r1" 2>/dev/null)
[[ "$EXP" =~ ^[0-9]+$ ]] && (( EXP >= T0 + 21600 - 5 && EXP <= T0 + 21600 + 60 )) \
  && pass "macOS: the reboot latch, expiring in 6 h" || fail "reboot latch" "[$EXP]"
check_contains "the latch says why, for the deny" "restarted at Sat Dec 19 01:00:50 2026 while this session was busy" "$(sed -n 2p "$HS/reboot-latch/sess-r1")"
check_eq "the stamp now names the new boot" "BOOT-B" "$(head -1 "$HS/boot/sess-r1")"
check_contains "one desktop notification, through notify.sh" "The machine restarted at Sat Dec 19 01:00:50 2026 while a Claude Code session was working (mutants)" "$(cat "$TMP/notify.out")"
check_not_contains "the same session again: no second notice" "restarted" "$(restart sess-r1 darwin26)"
printf 'BOOT-A\n' > "$HS/boot/sess-r2"
OUT=$(restart sess-r2 darwin26)
check_contains "another session, no status copied: unknown counts as busy" "not recorded as idle (status: none copied)" "$OUT"
[ -f "$HS/reboot-latch/sess-r2" ] && pass "and it is latched too" || fail "unknown latched" "no latch"
check_eq "but the boot's one notification was already sent" "" "$(cat "$TMP/notify.out")"
printf 'BOOT-A\n' > "$HS/boot/sess-r3"; printf 'idle\nBOOT-A\nx\n/w\n' > "$HS/session-status/sess-r3"
OUT=$(restart sess-r3 darwin26)
check_contains "idle: one line" "it was idle then, so none of its work was cut off" "$OUT"
check_not_contains "and no heading" "## The machine restarted" "$OUT"
[ ! -e "$HS/reboot-latch/sess-r3" ] && pass "idle: no latch" || fail "idle latched" "latch written"
printf 'BOOT-A\n' > "$HS/boot/sess-r4"; printf 'ended\nBOOT-A\nx\n/w\n' > "$HS/session-status/sess-r4"
OUT=$(restart sess-r4 darwin26)
check_contains "ended counts as idle" "it was ended then" "$OUT"
[ ! -e "$HS/reboot-latch/sess-r4" ] && pass "ended: no latch" || fail "ended latched" "latch written"
printf 'BOOT-A\n' > "$HS/boot/sess-r5"; printf 'busy\nBOOT-A\nx\n/w\n' > "$HS/session-status/sess-r5"
OUT=$(restart sess-r5 linux-gnu)
check_contains "Linux, busy: the text" "List what was in flight" "$OUT"
check_not_contains "but no deny" "Bash and Monitor calls are denied" "$OUT"
[ ! -e "$HS/reboot-latch/sess-r5" ] && pass "and no latch on Linux" || fail "Linux latched" "latch written"
printf 'BOOT-A\n' > "$HS/boot/../evil"; OUT=$(restart ../evil darwin26)
check_not_contains "a session id that is a path: ignored" "restarted" "$OUT"
rm -f "$BOOTF"

echo ""
echo "=== the memory monitor stopped watching: one line and one notification a day, on macOS ==="
MMD="$HS/mem-monitor" MMP="$CLAUDE_MEM_MONITOR_PLIST" MMN="The memory monitor (bin/mem-monitor.py) is not watching"
mkdir -p "$MMD"
mmhb() { printf '%s\n%s\n' "$(( $(date +%s) - $1 ))" "$2" > "$MMD/heartbeat"; }   # AGE-SECONDS GAUGES-LINE
mmstart() {  # [VAR=value...]: a startup's stdout; its notification (notify.sh's dry run) to $TMP/notify.out
  jq -nc '{source:"startup", session_id:"sess-mm", cwd:"/w", hook_event_name:"SessionStart"}' \
    | env CLAUDE_OSTYPE=darwin26 CLAUDE_NOTIFY_DRY_RUN=1 CLAUDE_CODE_SESSION_ATTENDED=1 "$@" bash "$HOOK" 2>"$TMP/notify.out"
}
mmnew() { rm -f "$MMD"/start-notice.claim.*; }   # a new day, as far as the claim can tell
mmone() {  # LABEL WHY OUT: the one line and the one notification, each naming WHY
  check_eq "$1: one line" "1" "$(printf '%s\n' "$3" | grep -cF "$MMN: $2, so nothing warns")"
  check_contains "$1: it tells the model to tell the user, with doctor" "Tell the user, with the command whose MEM-MONITOR line names the fix: bash $HOME/.claude/harness-src/doctor.sh --smoke" "$3"
  check_eq "$1: one notification, through notify.sh" "1" "$(grep -cF "The memory monitor is not watching: $2. For the fix: bash $HOME/.claude/harness-src/doctor.sh --smoke" "$TMP/notify.out")"
}
: > "$MMP"; mmhb 0 "gauges read"
OUT=$(mmstart)
check_not_contains "a healthy monitor: no line" "memory monitor" "$OUT"
check_eq "and no notification" "" "$(cat "$TMP/notify.out")"
mmhb 500 "gauges not polled yet"
check_not_contains "a heartbeat 8 min old, gauges not polled yet: still healthy" "memory monitor" "$(mmstart)"
rm -f "$MMP"; mmhb 0 "gauges read"
mmone "the agent gone, not turned off" "its launchd agent is not installed" "$(mmstart)"
OUT=$(mmstart)
check_not_contains "a second start the same day: no line" "memory monitor" "$OUT"
check_eq "and no notification" "" "$(cat "$TMP/notify.out")"
: > "$MMP"; mmhb 700 "gauges read"; mmnew
mmone "a heartbeat 11 min old" "its heartbeat is 11 min old" "$(mmstart)"
mmhb 0 "gauges not read"; mmnew
mmone "the last poll without the gauges" "its last poll could not read the compressor's gauges" "$(mmstart)"
printf 'version=v1\nrepo=/x/clone\n' > "$TMP/mm-version"; mmnew
check_contains "the doctor named is the installed clone's" "bash /x/clone/doctor.sh --smoke" "$(mmstart CLAUDE_HARNESS_VERSION="$TMP/mm-version")"
rm -f "$MMP"; : > "$HS/mem-monitor.off"; mmnew
OUT=$(mmstart)
check_not_contains "turned off (mem-monitor.off): no line" "memory monitor" "$OUT"
check_eq "and no notification" "" "$(cat "$TMP/notify.out")"
rm -f "$HS/mem-monitor.off"
check_not_contains "an unattended start: no line" "memory monitor" "$(mmstart CLAUDE_CODE_SESSION_ATTENDED=0)"
check_eq "and no claim taken from the attended ones" "0" "$(ls "$MMD"/start-notice.claim.* 2>/dev/null | wc -l | tr -d ' ')"
check_not_contains "Linux: nothing" "memory monitor" "$(mmstart CLAUDE_OSTYPE=linux-gnu)"
mv "$MMD/heartbeat" "$MMD/heartbeat.kept"
check_not_contains "no monitor has run here (no heartbeat): nothing" "memory monitor" "$(mmstart)"
mv "$MMD/heartbeat.kept" "$MMD/heartbeat"
# The hot path, counted as above (xcount): a healthy monitor, and one already reported
# today, start no program and enter no subshell more than a plain start. The restart
# check's sysctl runs too, since this forces the macOS path.
export CLAUDE_OSTYPE=darwin26
# Latches left by the restart cases above would start session-start's detached prune,
# which the count can catch: cleared so only this start's programs are counted.
rm -rf "${HS:?}/kill-latch" "${HS:?}/reboot-latch"
: > "$MMP"; mmhb 0 "gauges read"; mmnew
# The plain start, counted on this machine: with no heartbeat the monitor's block is
# skipped. Fixed numbers were macOS's; Linux's bash starts one more subshell elsewhere.
mv "$MMD/heartbeat" "$MMD/heartbeat.kept"
xcount; XE0=$XE XS0=$XS
mv "$MMD/heartbeat.kept" "$MMD/heartbeat"
xcount
[ "$XE" -le "$XE0" ] && pass "a healthy monitor: $XE program(s), as a plain start's $XE0" || fail "healthy monitor execs" "$XE programs, plain start $XE0: $(sort "$XLOG" | uniq -c | tr -s ' \n' ' ')"
[ "$XS" -le "$XS0" ] && pass "and $XS subshells, as a plain start's $XS0" || fail "healthy monitor subshells" "$XS subshells, plain start $XS0"
rm -f "$MMP"; mmstart >/dev/null
xcount
[ "$XE" -le "$XE0" ] && pass "reported already today: $XE program(s), as a plain start's $XE0" || fail "reported execs" "$XE programs, plain start $XE0: $(sort "$XLOG" | uniq -c | tr -s ' \n' ' ')"
[ "$XS" -le "$XS0" ] && pass "and $XS subshells, as a plain start's $XS0" || fail "reported subshells" "$XS subshells, plain start $XS0"
unset CLAUDE_OSTYPE

echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit $FAIL
