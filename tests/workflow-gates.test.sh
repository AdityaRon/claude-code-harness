#!/usr/bin/env bash
# Tests for gates that live inside workflow YAML, run from the text itself so
# an edit to the workflow is what gets tested: Upstream drift's checks on a fix
# in "Open the PR", claude.yml's reading of Claude's "Create PR" link, and the
# bench steps of ci.yml and release.yml with .github/bench-gate.sh.
set -u
DRIFT=.github/workflows/upstream-drift.yml CLAUDE_WF=.github/workflows/claude.yml
PASS=0; FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1
ROOT=$PWD

echo "=== Upstream drift: a fix is refused for .github/, a lost deny or ask rule, or a credential ==="
# The block from the fix gate's first comment to the `jq empty` after it.
awk '/^          # A fix may touch the harness, but not the workflows/{on=1} on && /^          jq empty config\/upstream-contract.json$/{exit} on' "$DRIFT" \
  | sed 's/^          //' > "$TMP/gate.sh"
if [ -s "$TMP/gate.sh" ]; then pass "the fix gate is in $DRIFT"; else fail "the fix gate is in $DRIFT" "not found"; fi

case_() {  # name, expected exit, a function that edits the scratch repo
  local d="$TMP/repo.$PASS.$FAIL" rc
  mkdir -p "$d" && cd "$d" || return
  git init -q && git config user.email t@t && git config user.name t
  mkdir -p config .github/workflows tests hooks
  printf '{"permissions":{"deny":["Bash(rm -rf:*)","Read(.env)"],"ask":["Bash(git push:*)"]}}\n' > config/settings.json
  printf 'on: push\n' > .github/workflows/ci.yml
  printf 'FAKE=ghp_%s\n' "$(printf 'a%.0s' $(seq 1 36))" > tests/fixture.test.sh
  printf 'echo hi\n' > hooks/guard.sh
  git add -A && git commit -qm base
  "$3"
  OAUTH=example-oauth-value CHANGED=$(git diff --name-only) bash -e "$TMP/gate.sh" > "$d.out" 2>&1
  rc=$?
  cd "$ROOT" || return
  if [ "$rc" = "$2" ]; then pass "$1"; else fail "$1" "exit $rc, want $2: $(head -c 300 "$d.out")"; fi
}
clean_fix(){ echo 'echo fixed' >> hooks/guard.sh; }
deny_removed(){ printf '{"permissions":{"deny":["Bash(rm -rf:*)"],"ask":["Bash(git push:*)"]}}\n' > config/settings.json; }
deny_to_ask(){ printf '{"permissions":{"deny":["Bash(rm -rf:*)"],"ask":["Bash(git push:*)","Read(.env)"]}}\n' > config/settings.json; }
ask_to_deny(){ printf '{"permissions":{"deny":["Bash(rm -rf:*)","Read(.env)","Bash(git push:*)"],"ask":[]}}\n' > config/settings.json; }
workflow_edit(){ echo '# x' >> .github/workflows/ci.yml; }
oauth_added(){ echo 'echo example-oauth-value' >> hooks/guard.sh; }
app_token_added(){ printf 'T=ghs_%s\n' "$(printf 'b%.0s' $(seq 1 36))" >> hooks/guard.sh; }
fixture_kept(){ echo '# a comment' >> tests/fixture.test.sh; }
case_ "a fix to the harness publishes" 0 clean_fix
case_ "a removed deny rule is refused" 1 deny_removed
case_ "a deny rule moved to ask is refused" 1 deny_to_ask
case_ "an ask rule moved to deny publishes" 0 ask_to_deny
case_ "an edit under .github/ is refused" 1 workflow_edit
case_ "the OAuth token in an added line is refused" 1 oauth_added
case_ "an app token in an added line is refused" 1 app_token_added
case_ "a fixture token the fix left alone publishes" 0 fixture_kept

echo ""
echo "=== claude.yml: the PR takes the title and body from Claude's Create PR link ==="
# The python between `python3 - "$BRANCH" <<'PY'` and `PY`.
awk '/python3 - "\$BRANCH" <<'"'"'PY'"'"'$/{on=1; next} on && /^          PY$/{exit} on' "$CLAUDE_WF" \
  | sed 's/^          //' > "$TMP/link.py"
if [ -s "$TMP/link.py" ]; then pass "the link reader is in $CLAUDE_WF"; else fail "the link reader is in $CLAUDE_WF" "not found"; fi
B=claude/issue-139-20261027-2104
# This branch's link, then a later run's link for another branch on the same issue.
cat > "$TMP/comments.txt" <<EOF
**Claude finished** [View job](https://github.com/o/r/actions/runs/1) • [Create PR ➔](https://github.com/o/r/compare/main...$B?quick_pull=1&title=fix%3A%20trust%20noise&body=ships%20at%20USER%20scope%20(%60~%2F.claude%60%20via%20install.sh)%2C%20done)
Later: [Create PR ➔](https://github.com/o/r/compare/main...claude/issue-139-later?quick_pull=1&title=other&body=other)
EOF
( cd "$TMP" && python3 link.py "$B" ) 2>"$TMP/py.err"
[ "$(cat "$TMP/title.txt" 2>/dev/null)" = "fix: trust noise" ] && pass "the title is this branch's, decoded" \
  || fail "title" "[$(cat "$TMP/title.txt" 2>/dev/null)] $(cat "$TMP/py.err")"
[ "$(cat "$TMP/body.md" 2>/dev/null)" = 'ships at USER scope (`~/.claude` via install.sh), done' ] \
  && pass "a body with raw parentheses is read to the link's end" || fail "body" "[$(cat "$TMP/body.md" 2>/dev/null)]"
: > "$TMP/comments.txt"
( cd "$TMP" && python3 link.py "$B" ) 2>"$TMP/py.err"
[ ! -s "$TMP/title.txt" ] && [ ! -s "$TMP/body.md" ] && pass "no link leaves both empty, for the fallback" \
  || fail "no link" "$(cat "$TMP/py.err")"

echo ""
echo "=== ci.yml: the PR bench runs every payload with the base's gate script and corpus ==="
# The run block of the "Benchmark this PR's hooks" step, run on a scratch repo
# with .github/bench-gate.sh and a stub tools/hook-bench.py that logs who it is,
# its argv and the payloads it got, and fails when STUB_FAIL_ON is among them.
CI_WF=.github/workflows/ci.yml
awk '/name: Benchmark this PR.s hooks against the base branch/{f=1} f && /^        run: \|$/{on=1; next}
     on && $0 != "" && !/^          /{exit} on' "$CI_WF" | sed 's/^          //' > "$TMP/bench.sh"
if grep -q 'bench-gate.sh' "$TMP/bench.sh"; then pass "the bench step is in $CI_WF"; else fail "the bench step is in $CI_WF" "not found"; fi
cat > "$TMP/stub.py" <<'PY'
import json, os, sys
WHO = "base"
a = sys.argv[1:]
rows = [json.loads(l) for l in open(a[a.index("--corpus") + 1]) if l.strip()]
open(a[a.index("--md") + 1], "w").write("## Hook benchmark: stub\n")
with open(os.environ["STUB_LOG"], "a") as f:
    f.write(json.dumps({"who": WHO, "argv": a, "rows": {r["id"]: r["tool_input"]["command"] for r in rows}}) + "\n")
sys.exit(1 if os.environ.get("STUB_FAIL_ON", "") in [r["id"] for r in rows] else 0)
PY
gate_repo() {  # DIR: hooks, settings, the stub gate and a three-payload corpus, committed
  mkdir -p "$1/hooks" "$1/config" "$1/tools" "$1/tests" "$1/docs" "$1/.github" && cd "$1" || return
  git init -q && git config user.email t@t && git config user.name t
  printf 'echo hi\n' > hooks/guard.sh; printf '{}\n' > config/settings.json; printf 'x\n' > docs/a.md
  cp "$TMP/stub.py" tools/hook-bench.py; cp "$ROOT/.github/bench-gate.sh" .github/
  { echo '{"id":"safe-1","tool_name":"Bash","tool_input":{"command":"echo 1"}}'
    echo '{"id":"safe-2","tool_name":"Bash","tool_input":{"command":"echo 2"}}'
    echo '{"id":"deny-1","tool_name":"Bash","tool_input":{"command":"rm -rf /"}}'; } > tests/bench-corpus.jsonl
  git add -A && git commit -qm base
}
BODY=$'text\nintended-decisions: id-a id-b\nintended-launches: id-c, id-d' FAIL_ON=""
bench_case() {  # a function that edits the PR side; sets BENCH_RC, BENCH_SUMMARY, BENCH_SHA, LOG
  local d="$TMP/bench.$PASS.$FAIL"
  gate_repo "$d" || return
  git update-ref refs/remotes/origin/main HEAD; BENCH_SHA=$(git rev-parse --short HEAD)
  "$1"; git add -A && git commit -qm pr
  LOG="$d.log"; : > "$LOG"
  BASE=main PR_BODY=$BODY STUB_FAIL_ON=$FAIL_ON STUB_LOG="$LOG" GITHUB_STEP_SUMMARY="$d/summary" bash "$TMP/bench.sh" > "$d.out" 2>&1
  BENCH_RC=$? BENCH_SUMMARY=$(cat "$d/summary" 2>/dev/null)
  cd "$ROOT" || return
}
ran() { jq -r .who "$LOG" | tr '\n' ' '; }                      # who ran, in order
argv() { jq -r --arg w "$1" 'select(.who == $w) | .argv | join(" ")' "$LOG"; }
ids() { jq -r --arg w "$1" 'select(.who == $w) | .rows | keys | join(" ")' "$LOG"; }
cmd() { jq -r --arg w "$1" --arg i "$2" 'select(.who == $w) | .rows[$i]' "$LOG"; }
docs_only(){ echo y >> docs/a.md; }
hook_edit(){ echo 'echo bye' >> hooks/guard.sh; }
settings_edit(){ printf '{"a":1}\n' > config/settings.json; }
drop() { grep -v "\"$1\"" tests/bench-corpus.jsonl > c.tmp; mv c.tmp tests/bench-corpus.jsonl; }
deny_dropped(){ hook_edit; drop deny-1; }
# The PR's own copy reports itself as head and never fails, as --limit-pct 1000 would on a slower hook.
loosened(){ hook_edit; sed -i.bak 's/^WHO = "base"$/WHO = "head"/; s/^sys.exit(1 if .*/sys.exit(0)/' tools/hook-bench.py; rm -f tools/hook-bench.py.bak; }
broken(){ hook_edit; printf 'raise SystemExit(3)\n' > tools/hook-bench.py; }
new_payload(){ hook_edit; echo '{"id":"new-1","tool_name":"Bash","tool_input":{"command":"echo new"}}' >> tests/bench-corpus.jsonl; }
safe2_dropped(){ hook_edit; drop safe-2; }
safe2_changed(){ hook_edit; sed -i.bak 's/"echo 2"/"echo two"/' tests/bench-corpus.jsonl; rm -f tests/bench-corpus.jsonl.bak; }
safe2_dropped_alone(){ drop safe-2; }

bench_case docs_only
[ "$BENCH_RC" = 0 ] && [ -z "$(ran)" ] && [[ "$BENCH_SUMMARY" == *"benchmark skipped"* ]] \
  && pass "a PR that leaves hooks/ and settings alone skips the bench" || fail "docs-only PR" "rc=$BENCH_RC ran=[$(ran)] summary=[$BENCH_SUMMARY]"
bench_case hook_edit
[[ "$(argv base)" == *"--base origin/main --head HEAD"*"--gate"* ]] && pass "a hooks/ edit runs the bench against the base" \
  || fail "hooks edit runs the bench" "argv=[$(argv base)]"
[[ " $(argv base) " != *" --quick "* ]] && pass "the PR bench runs every payload (no --quick)" || fail "no --quick" "argv=[$(argv base)]"
[[ "$(argv base)" == *"--intended id-a id-b"* ]] && pass "the PR body's intended-decisions ids reach the gate" \
  || fail "intended ids" "argv=[$(argv base)]"
[[ " $(argv base) " == *" --launches strace "* ]] && pass "the PR bench counts each hook's processes under strace" \
  || fail "--launches strace" "argv=[$(argv base)]"
[[ "$(argv base)" == *"--intended-launches id-c, id-d"* && "$(argv base)" != *"--intended id-a id-b id-c"* ]] \
  && pass "the PR body's intended-launches ids reach the gate, apart from intended-decisions" || fail "intended-launches ids" "argv=[$(argv base)]"
[[ "$BENCH_SUMMARY" == *"Gate script and corpus from \`$BENCH_SHA\` (origin/main)"* ]] \
  && pass "the summary says the gate script and corpus are from the base's commit" || fail "summary names the base" "[$BENCH_SUMMARY]"
[ "$(ran)" = "base " ] && pass "a PR that leaves tools/hook-bench.py alone runs the gate once" || fail "one run" "ran=[$(ran)]"
bench_case settings_edit
[ -n "$(ran)" ] && pass "a config/settings.json edit runs the bench" || fail "settings edit runs the bench" "not run"

echo ""
echo "=== ci.yml: a PR cannot loosen the gate it is judged by ==="
FAIL_ON=deny-1 bench_case deny_dropped
[ "$BENCH_RC" = 1 ] && [[ " $(ids base) " == *" deny-1 "* ]] \
  && pass "a PR that deletes the deny payload its hook change would flip still runs it, and fails" \
  || fail "deleted deny payload" "rc=$BENCH_RC ids=[$(ids base)]"
[[ "$BENCH_SUMMARY" == *"no \`removed-payloads:\` line, so run as on the base: deny-1 (removed)"* ]] \
  && pass "the summary names the payload removed without a removed-payloads: line" || fail "summary names it" "[$BENCH_SUMMARY]"
FAIL_ON=deny-1 bench_case loosened
[ "$BENCH_RC" = 1 ] && [ "$(ran)" = "base head " ] \
  && pass "a PR whose own tools/hook-bench.py never fails still fails the base's gate" || fail "loosened script" "rc=$BENCH_RC ran=[$(ran)]"
[[ "$BENCH_SUMMARY" == *"ran again with its copy (exit 0)"* ]] && pass "and the summary shows its copy's run apart" \
  || fail "head run in summary" "[$BENCH_SUMMARY]"
bench_case broken
[ "$BENCH_RC" = 3 ] && [ "$(ran)" = "base " ] && [[ "$BENCH_SUMMARY" == *"(exit 3)"* ]] \
  && pass "the base's gate passing does not pass a PR whose own copy fails" || fail "either fails" "rc=$BENCH_RC ran=[$(ran)]"
bench_case new_payload
[ "$BENCH_RC" = 0 ] && [ "$(ids base)" = "deny-1 new-1 safe-1 safe-2" ] \
  && pass "a payload new in the PR is added to the base's corpus" || fail "new payload" "rc=$BENCH_RC ids=[$(ids base)]"
BODY=$'text\r\nremoved-payloads: safe-2\r\nmore\r\n' bench_case safe2_dropped
[ "$BENCH_RC" = 0 ] && [ "$(ids base)" = "deny-1 safe-1" ] && [[ "$BENCH_SUMMARY" == *"Dropped by \`removed-payloads:\`: safe-2."* ]] \
  && pass "removed-payloads: lets a deletion through, from a CRLF body too" || fail "removed-payloads" "rc=$BENCH_RC ids=[$(ids base)] [$BENCH_SUMMARY]"
bench_case safe2_dropped
[ "$BENCH_RC" = 1 ] && [ "$(ids base)" = "deny-1 safe-1 safe-2" ] \
  && pass "without it the deletion fails, and the base's payload runs" || fail "no removed-payloads" "rc=$BENCH_RC ids=[$(ids base)]"
BODY='removed-payloads: safe-2' bench_case safe2_changed
[ "$BENCH_RC" = 0 ] && [ "$(cmd base safe-2)" = "echo two" ] \
  && pass "a changed payload named there runs as changed" || fail "changed, named" "rc=$BENCH_RC cmd=[$(cmd base safe-2)]"
bench_case safe2_changed
[ "$BENCH_RC" = 1 ] && [ "$(cmd base safe-2)" = "echo 2" ] && [[ "$BENCH_SUMMARY" == *"safe-2 (changed)"* ]] \
  && pass "a changed payload not named fails, and runs as on the base" || fail "changed, not named" "rc=$BENCH_RC cmd=[$(cmd base safe-2)]"
bench_case safe2_dropped_alone
[ "$BENCH_RC" = 1 ] && [ -z "$(ran)" ] && [[ "$BENCH_SUMMARY" == *"benchmark skipped"* && "$BENCH_SUMMARY" == *"safe-2 (removed)"* ]] \
  && pass "a deletion with hooks/ untouched still needs the line, though the bench is skipped" \
  || fail "deletion alone" "rc=$BENCH_RC ran=[$(ran)] [$BENCH_SUMMARY]"

echo ""
echo "=== release.yml: the release bench runs the last tag's gate script and corpus ==="
REL_WF=.github/workflows/release.yml
awk '/name: Benchmark against the previous tag/{f=1} f && /^        run: \|$/{on=1; next}
     on && $0 != "" && !/^          /{exit} on' "$REL_WF" | sed 's/^          //' > "$TMP/rbench.sh"
if grep -q 'bench-gate.sh' "$TMP/rbench.sh"; then pass "the bench step is in $REL_WF"; else fail "the bench step is in $REL_WF" "not found"; fi
d="$TMP/rbench"; gate_repo "$d" || exit 1
git tag v1.0.0; TAG_SHA=$(git rev-parse --short HEAD); loosened; drop safe-2; git add -A && git commit -qm release
LOG="$d.log"; : > "$LOG"
LAST=v1.0.0 INTENDED='id-a' INTENDED_LAUNCHES='id-c id-d' REMOVED='safe-2' STUB_FAIL_ON=deny-1 STUB_LOG="$LOG" \
  GITHUB_STEP_SUMMARY="$d/summary" bash "$TMP/rbench.sh" > "$d.out" 2>&1
RRC=$? RARGV=$(argv base) RSUM=$(cat "$d/summary" 2>/dev/null); cd "$ROOT" || exit 1
[[ "$RARGV" == *"--base v1.0.0 --head HEAD --gate"* && " $RARGV " == *" --launches strace "* && "$RARGV" == *"--intended-launches id-c id-d"* && "$RARGV" == *"--intended id-a "* ]] \
  && pass "release bench: --gate, --launches strace and both intended lists" || fail "release bench argv" "argv=[$RARGV] $(tail -3 "$d.out")"
[ "$RRC" = 1 ] && [ "$(ran)" = "base head " ] && [ "$(ids base)" = "deny-1 safe-1" ] \
  && pass "release bench: the tag's script fails what the release's own copy passes, on the tag's corpus less removed-payloads" \
  || fail "release bench from the tag" "rc=$RRC ran=[$(ran)] ids=[$(ids base)]"
[[ "$RSUM" == *"Gate script and corpus from \`$TAG_SHA\` (v1.0.0)"* ]] && pass "release bench: the summary names the tag's commit" \
  || fail "release summary" "[$RSUM]"
grep -qE 'install-apt-deps\.sh jq strace' "$REL_WF" && pass "release.yml installs strace" || fail "release strace" ""
grep -q 'intended_launches=$(bash tools/release-notes.sh --since "$LAST" --prs prs.json --intended-launches)' "$REL_WF" \
  && pass "release.yml reads intended-launches from the merged PRs" || fail "release intended-launches" ""
grep -q 'removed_payloads=$(bash tools/release-notes.sh --since "$LAST" --prs prs.json --removed-payloads)' "$REL_WF" \
  && grep -q 'REMOVED: ${{ steps.plan.outputs.removed_payloads }}' "$REL_WF" \
  && pass "release.yml reads removed-payloads from the merged PRs into the bench step" || fail "release removed-payloads" ""

echo ""
echo "=== guard-props-daily.yml: a counterexample opens an issue, or comments on the open one ==="
PROPS_WF=.github/workflows/guard-props-daily.yml
# Its own workflow, so a counterexample never turns a Release run red.
if grep -q 'guard-props' "$REL_WF"; then fail "release.yml runs no guard-props job" "$(grep -n 'guard-props' "$REL_WF" | head -3)"
else pass "release.yml runs no guard-props job: a Release run's color is the release's"; fi
grep -q "^    - cron: '" "$PROPS_WF" && grep -q '^      issues: write$' "$PROPS_WF" \
  && grep -q 'python3 tools/guard-props.py --seed random > props.txt' "$PROPS_WF" \
  && pass "$PROPS_WF runs on a cron, on a random seed, with issues: write" || fail "daily workflow" "$(head -30 "$PROPS_WF")"
# A PR cannot approve its own differences: CI's property step, run in a scratch repo whose
# base and PR lists differ, hands the property script the base's list and nothing else.
awk '/name: Check the guard properties$/{f=1} f && /^        run: \|$/{on=1; next}
     on && $0 != "" && !/^          /{exit} on' "$CI_WF" | sed 's/^          //' > "$TMP/props-step.sh"
grep -q 'tools/guard-props.py' "$TMP/props-step.sh" && pass "the property step is in $CI_WF" || fail "the property step is in $CI_WF" "not found"
props_case() {  # BASE-LIST ('-' for none): sets SEEN to the list the property script read
  local r="$TMP/props.$PASS.$FAIL"
  mkdir -p "$r/tools" "$r/tests" "$r/hooks" "$r/tmp" && ( cd "$r" || exit
    git init -q && git config user.email t@t && git config user.name t
    # The property script, stubbed: it copies the list it would read, by its own default too.
    printf '%s\n' 'import argparse, os, shutil' \
      'ap = argparse.ArgumentParser(); ap.add_argument("--approved", default=os.path.join(os.path.dirname(__file__), "..", "tests", "guard-props-approved.jsonl"))' \
      'shutil.copyfile(ap.parse_known_args()[0].approved, os.environ["SEEN"])' > tools/guard-props.py
    echo base > hooks/x.sh
    [ "$1" = - ] || printf '%s\n' "$1" > tests/guard-props-approved.jsonl
    git add . && git commit -qm base && git update-ref refs/remotes/origin/main HEAD
    printf '%s\n' '{"command": "the PR approving its own"}' >> tests/guard-props-approved.jsonl
    git add . && git commit -qm pr
    BASE=main RUNNER_TEMP="$r/tmp" GITHUB_STEP_SUMMARY="$r/summary" SEEN="$r/seen" bash "$TMP/props-step.sh" ) > "$r.out" 2>&1
  SEEN=$(cat "$r/seen" 2>/dev/null || echo "(no list read)")
}
props_case '{"command": "the base approving"}'
[ "$SEEN" = '{"command": "the base approving"}' ] \
  && pass "ci.yml's property run reads the base's approved list, not the PR's" || fail "approved from base" "[$SEEN] $(cat "$TMP"/props.*.out | tail -5)"
props_case -
[ "$SEEN" = "" ] && pass "with no list on the base, the property run reads an empty one" || fail "no base list" "[$SEEN]"
# AUTO_OFF's rules answer only outside auto mode, so each property step also runs in default
# mode, and a failure in either run fails it (#237 step 9). The property script, stubbed: it logs
# MODE:SEED, prints the seed line the daily step reads, and exits RC_AUTO or RC_DEFAULT.
awk '/name: Check the guard properties on a random seed$/{f=1} f && /^        run: \|$/{on=1; next}
     on && $0 != "" && !/^          /{exit} on' "$PROPS_WF" | sed 's/^          //' > "$TMP/daily-step.sh"
grep -q 'tools/guard-props.py' "$TMP/daily-step.sh" && pass "the random-seed step is in $PROPS_WF" || fail "the random-seed step is in $PROPS_WF" "not found"
mode_case() {  # RC_AUTO RC_DEFAULT STEP: sets MODES (each run's MODE:SEED), MRC (the step's exit), OUT (its outputs)
  local r="$TMP/mode.$PASS.$FAIL"
  mkdir -p "$r/tools" "$r/tmp" "$r/hooks" && ( cd "$r" || exit
    git init -q && git config user.email t@t && git config user.name t
    printf '%s\n' 'import os, sys' 'a = sys.argv[1:]' \
      'm = a[a.index("--mode") + 1] if "--mode" in a else "auto"' \
      's = a[a.index("--seed") + 1] if "--seed" in a else "-"' \
      'open(os.environ["MLOG"], "a").write(m + ":" + s + " ")' \
      'print("guard-props: seed 77 (repeat with --seed 77), n 600")' \
      'sys.exit(int(os.environ["RC_" + m.upper()]))' > tools/guard-props.py
    echo base > hooks/x.sh && git add . && git commit -qm base && git update-ref refs/remotes/origin/main HEAD
    echo pr > hooks/x.sh && git commit -qam pr  # a hook changed, so ci.yml's step does not skip
    BASE=main RUNNER_TEMP="$r/tmp" GITHUB_STEP_SUMMARY="$r/summary" GITHUB_OUTPUT="$r/out" MLOG="$r/modes" \
      RC_AUTO=$1 RC_DEFAULT=$2 bash "$3" ) > "$r.out" 2>&1
  MRC=$?
  MODES=$(cat "$r/modes" 2>/dev/null); OUT=$(cat "$r/out" 2>/dev/null)
}
mode_case 0 0 "$TMP/props-step.sh"
[ "$MODES $MRC" = "auto:- default:-  0" ] && pass "ci.yml's property step runs in auto and default mode" || fail "ci.yml both modes" "[$MODES $MRC]"
mode_case 0 1 "$TMP/props-step.sh"
[ "$MODES $MRC" = "auto:- default:-  1" ] && pass "a failure in default mode alone fails ci.yml's property step" || fail "ci.yml default fails" "[$MODES $MRC]"
mode_case 1 0 "$TMP/props-step.sh"
[ "$MODES $MRC" = "auto:- default:-  1" ] && pass "a failure in auto mode stays failed when default mode passes" || fail "ci.yml auto fails" "[$MODES $MRC]"
mode_case 2 1 "$TMP/props-step.sh"  # 2: the property script could not run
[ "$MODES $MRC" = "auto:- default:-  2" ] && pass "ci.yml's property step keeps the first run's code, 2 over a later 1" || fail "ci.yml keeps 2" "[$MODES $MRC]"
mode_case 0 1 "$TMP/daily-step.sh"
[ "$MODES|$OUT" = "auto:random default:77 |rc=1" ] \
  && pass "the daily run repeats its random seed in default mode, and a failure there is its rc" || fail "daily default mode" "[$MODES|$OUT]"
mode_case 1 0 "$TMP/daily-step.sh"
[ "$MODES|$OUT" = "auto:random default:77 |rc=1" ] && pass "an auto-mode failure is the daily run's rc when default mode passes" || fail "daily auto fails" "[$MODES|$OUT]"
mode_case 0 2 "$TMP/daily-step.sh"
[ "$MODES|$OUT" = "auto:random default:77 |rc=2" ] && pass "a default-mode run that could not run is the daily run's rc" || fail "daily keeps 2" "[$MODES|$OUT]"
mode_case 2 1 "$TMP/daily-step.sh"
[ "$MODES|$OUT" = "auto:random default:77 |rc=2" ] && pass "the daily run keeps its first run's code, 2 over a later 1" || fail "daily keeps first" "[$MODES|$OUT]"
awk '/name: Record a counterexample in an issue/{f=1} f && /^        run: \|$/{on=1; next}
     on && $0 != "" && !/^          /{exit} on' "$PROPS_WF" | sed 's/^          //' > "$TMP/issue.sh"
if grep -q 'gh issue' "$TMP/issue.sh"; then pass "the issue step is in $PROPS_WF"; else fail "the issue step is in $PROPS_WF" "not found"; fi
d="$TMP/issue"; mkdir -p "$d/bin"
# props.txt from a real failing run: the count property on a count_mark whose tail is one byte short.
python3 -c 'import sys; s = open(sys.argv[1]).read(); open(sys.argv[2], "w").write(s.replace("(k - 1)):]", "(k - 2)):]"))' \
  bin/disk-space.py "$d/ds.py"
python3 tools/guard-props.py --only count --n 60 --seed 42 --disk-space "$d/ds.py" > "$d/props.txt" 2>&1
grep -q 'count_mark [0-9]*, data.count' "$d/props.txt" || fail "test setup" "the mutant count_mark did not fail: $(head -3 "$d/props.txt")"
# gh, stubbed: each call's arguments to gh.log; `issue list` prints STUB_OPEN, an open issue's number or nothing.
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> gh.log\n[ "$1 $2" = "issue list" ] && printf "%%s\\n" "${STUB_OPEN:-}"\nexit 0\n' > "$d/bin/gh"
chmod +x "$d/bin/gh"
issue_case() {  # STUB_OPEN: runs the step in $d; sets ILOG to gh's calls
  ( cd "$d" && rm -f gh.log issue.md && STUB_OPEN=$1 GH_TOKEN=x OWNER=o RUN=https://example.invalid/run PATH="$d/bin:$PATH" bash "$TMP/issue.sh" ) > "$d.out" 2>&1
  ILOG=$(cat "$d/gh.log" 2>/dev/null)
}
issue_case ""
[[ "$ILOG" == *"issue create --title guard properties: counterexample (seed 42) --body-file issue.md --assignee o"* ]] \
  && grep -q -- '--seed 42' "$d/issue.md" && grep -q 'count_mark [0-9]*, data.count' "$d/issue.md" \
  && pass "with none open, one issue is opened, titled with the seed, the miscounts in its body" || fail "issue create" "[$ILOG] $(cat "$d.out")"
issue_case 7
[[ "$ILOG" == *"issue comment 7 --body-file issue.md"* && "$ILOG" != *"issue create"* ]] \
  && pass "with one open, the counterexample is a comment on it" || fail "issue comment" "[$ILOG]"

echo ""
echo "=== skill-triggers.yml: a weekly run that could not run opens an issue ==="
TRIG_WF=.github/workflows/skill-triggers.yml
grep -q "^    - cron: '" "$TRIG_WF" && grep -q '^    if: \${{ !cancelled() }}$' "$TRIG_WF" \
  && pass "$TRIG_WF runs on a cron, and its issue job runs unless the run was cancelled" || fail "trigger cron" "$(grep -n 'cron\|^    if:' "$TRIG_WF")"
grep -q "^        if: github.event_name == 'schedule' && needs.triggers.outputs.rc != '0' && needs.triggers.outputs.rc != '1'$" "$TRIG_WF" \
  && pass "only a scheduled run that did not exit 0 or 1 opens the could-not-run issue" || fail "could-not-run if" "$(grep -n 'event_name' "$TRIG_WF")"
grep -q "^        if: (needs.triggers.outputs.rc == '0' || needs.triggers.outputs.rc == '1') && inputs.ref == '' && needs.triggers.outputs.only == ''$" "$TRIG_WF" \
  && pass "only a run of the pinned release and every skill that exited 0 or 1 closes it" || fail "could-not-run close if" "$(grep -n "rc == '0'" "$TRIG_WF")"
step_sh() {  # STEP-NAME OUT: the run script of that step in $TRIG_WF
  awk -v n="name: $1" 'index($0, n){f=1} f && /^        run: \|$/{on=1; next}
       on && $0 != "" && !/^          /{exit} on' "$TRIG_WF" | sed 's/^          //' > "$2"
}
step_sh "Open the could-not-run issue" "$TMP/trig-open.sh"
step_sh "Close the could-not-run issue" "$TMP/trig-close.sh"
# gh, stubbed: `issue list` names the open issue only when asked for the exact title among
# this workflow's own issues, so a step with another title or no --author finds none.
td="$TMP/trig"; mkdir -p "$td/bin"
cat > "$td/bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> gh.log
if [ "$1 $2" = "issue list" ]; then
  case "$*" in *"--author app/github-actions"*'in:title "skill triggers: the weekly run could not run"'*) printf '%s\n' "${STUB_OPEN:-}" ;; esac
fi
exit 0
GH
chmod +x "$td/bin/gh"
trig_case() {  # SCRIPT STUB_OPEN RC: runs the step in $td with the stub gh; sets ILOG
  ( cd "$td" && rm -f gh.log issue.md && STUB_OPEN=$2 RC=$3 GH_TOKEN=x OWNER=o REPO=r RUN=https://example.invalid/run PATH="$td/bin:$PATH" bash "$1" ) > "$td.out" 2>&1
  ILOG=$(cat "$td/gh.log" 2>/dev/null)
}
trig_case "$TMP/trig-open.sh" "" 2
[[ "$ILOG" == *"issue create --repo r --title skill triggers: the weekly run could not run --body-file issue.md --assignee o"* ]] \
  && grep -q '(exit 2: ' "$td/issue.md" && pass "with none open, the could-not-run issue is opened with the exit code" || fail "could-not-run create" "[$ILOG] $(cat "$td.out")"
trig_case "$TMP/trig-open.sh" 9 ""
[[ "$ILOG" == *"issue comment 9 --repo r --body-file issue.md"* && "$ILOG" != *"issue create"* ]] && grep -q '(exit none: ' "$td/issue.md" \
  && pass "with one open, a run that failed before the tool ran is a comment on it" || fail "could-not-run comment" "[$ILOG] $(cat "$td/issue.md" 2>&1)"
trig_case "$TMP/trig-close.sh" 9 0
[[ "$ILOG" == *"issue close 9 --repo r --comment The cases ran as of https://example.invalid/run."* ]] \
  && pass "a run that ran closes the could-not-run issue" || fail "could-not-run close" "[$ILOG] $(cat "$td.out")"

echo ""
echo "=== release-ready-status: .github/post-ready-check.sh posts ready-check only on a CHANGELOG.md-only head ==="
RC_SH="$ROOT/.github/post-ready-check.sh"
rcd="$TMP/rc"; mkdir -p "$rcd/bin"
cat > "$rcd/bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
[ "${STUB_FAIL:-}" = "$1" ] && exit 1  # STUB_FAIL=pr or api: that call fails
case "$1 $2" in
  "pr view") printf '{"headRefOid":"%s","baseRefName":"%s"}\n' "${STUB_HEAD:-$(git rev-parse HEAD)}" "${STUB_BASE:-main}" ;;
esac
exit 0
GH
chmod +x "$rcd/bin/gh"
rc_case() {  # name ("ok" expects a post), warning text, edit function; STUB_HEAD and STUB_BASE pass through
  local d="$rcd/r.$PASS.$FAIL" posted warned
  rm -rf "$d"; mkdir -p "$d/o" && git -C "$d/o" init -q -b main && git -C "$d/o" config user.email t@t && git -C "$d/o" config user.name t
  [ -n "${BASE_NO_CHANGELOG:-}" ] || printf 'a\n' > "$d/o/CHANGELOG.md"; printf 'x\n' > "$d/o/other.txt"
  git -C "$d/o" add -A && git -C "$d/o" commit -qm base
  git clone -q "$d/o" "$d/c" 2>/dev/null && cd "$d/c" || return
  git config user.email t@t && git config user.name t
  git switch -q -c changelog
  "$3"
  : > "$d/log"
  STUB_LOG="$d/log" GITHUB_REPOSITORY=o/r GH_TOKEN=x PATH="$rcd/bin:$PATH" bash "$RC_SH" 7 > "$d.out" 2>&1
  local rc=$?
  posted=$(grep -c '^api -X POST repos/o/r/statuses/' "$d/log"); warned=$(grep -c '^::warning::' "$d.out")
  if [ "${STUB_FAIL:-}" = api ]; then  # the post was tried and failed: the release goes on
    [ "$rc" = 0 ] && grep -q "^::warning::.*$2" "$d.out" && ! grep -q '^Posted' "$d.out" \
      && pass "ready-check: $1, a warning and exit 0" || fail "ready-check $1" "rc=$rc $(cat "$d.out")"
  elif [ "$1" = ok ]; then
    [ "$rc" = 0 ] && [ "$posted" = 1 ] && grep -q "^api -X POST repos/o/r/statuses/$(git rev-parse HEAD) -f state=success -f context=ready-check -f description=generated: CHANGELOG.md only, by Release$" "$d/log" && [ "$warned" = 0 ] \
      && pass "ready-check: a one-commit CHANGELOG.md-only head posts once, to the SHA, with the context" || fail "ready-check posts" "rc=$rc posted=$posted $(cat "$d/log" "$d.out")"
  else
    [ "$rc" = 0 ] && [ "$posted" = 0 ] && grep -q "^::warning::.*$2" "$d.out" \
      && pass "ready-check: $1, nothing posted and a warning naming it" || fail "ready-check $1" "rc=$rc posted=$posted $(cat "$d.out")"
  fi
  cd "$ROOT" || return
}
rc_good(){ echo b >> CHANGELOG.md; git commit -qam "changelog: v1"; }
rc_two_commits(){ echo b >> CHANGELOG.md; git commit -qam one; echo c >> CHANGELOG.md; git commit -qam two; }
rc_main_moved(){ git -C "$PWD/../o" commit -q --allow-empty -m moved; git fetch -q origin main; rc_good; }
rc_two_files(){ echo b >> CHANGELOG.md; echo y >> other.txt; git commit -qam "changelog: v1"; }
rc_rename(){ git mv other.txt CHANGELOG.md; git commit -qm "changelog: v1"; }
rc_case ok "" rc_good
rc_case "HEAD~1 is not origin/main (two commits)" "check 1" rc_two_commits
rc_case "HEAD~1 is not origin/main (main moved)" "check 1" rc_main_moved
rc_case "a second file in the diff" "check 2" rc_two_files
BASE_NO_CHANGELOG=1 rc_case "another file renamed onto a new CHANGELOG.md" "check 2" rc_rename
STUB_HEAD=0000000000000000000000000000000000000000 rc_case "the PR head differs from the local SHA" "check 3" rc_good
STUB_BASE=develop rc_case "the PR base is not main" "check 3" rc_good
STUB_FAIL=pr rc_case "the PR cannot be read" "could not read the PR" rc_good
STUB_FAIL=api rc_case "the status call fails" "the status call failed" rc_good
grep -q 'post-ready-check.sh "\$PR"' "$REL_WF" && grep -q '^  statuses: write$' "$REL_WF" \
  && pass "release.yml runs post-ready-check.sh on the PR and grants statuses: write" || fail "release.yml wiring" ""

echo ""
echo "=== rerun-unstarted.yml: a run is rerun only when every job that did not succeed never started ==="
RR_WF=.github/workflows/rerun-unstarted.yml
# The job's if: pinned by text, so loosening it (no fork check, no attempt bound) goes red.
grep -q "github.event.workflow_run.conclusion == 'failure' || github.event.workflow_run.conclusion == 'cancelled'" "$RR_WF" \
  && grep -q "^      github.event.workflow_run.head_repository.full_name == github.repository &&$" "$RR_WF" \
  && grep -q "^      github.event.workflow_run.run_attempt < 3$" "$RR_WF" \
  && pass "the rerun job runs for a failed or cancelled run of this repository, under attempt 3" || fail "rerun if" "$(grep -n 'workflow_run\.' "$RR_WF")"
grep -q '^  actions: write$' "$RR_WF" && grep -q '^  checks: read$' "$RR_WF" && grep -q '^  contents: read$' "$RR_WF" && ! grep -q 'secrets\.' "$RR_WF" \
  && pass "the rerun workflow uses only its token's three permissions and no secret" || fail "rerun permissions" "$(grep -n 'permissions' -A4 "$RR_WF")"
awk '/name: Rerun the run if every non-success job never started/{f=1} f && /^        run: \|$/{on=1; next}
     on && $0 != "" && !/^          /{exit} on' "$RR_WF" | sed 's/^          //' > "$TMP/rerun-step.sh"
grep -q 'gh run rerun' "$TMP/rerun-step.sh" && pass "the rerun step is in $RR_WF" || fail "the rerun step is in $RR_WF" "not found"
rd="$TMP/rerun"; mkdir -p "$rd/bin"
# gh, stubbed: the jobs fixture for the attempt (a second page, jobs2.json, only for a
# --paginate call), annotations.<id> for a job's check run ("[]" if none), every call logged.
cat > "$rd/bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> gh.log
case "$*" in
  *"/attempts/"*"/jobs"*) cat jobs.json; case "$*" in *--paginate*) cat jobs2.json 2>/dev/null ;; esac ;;
  *"/check-runs/"*"/annotations"*) id=${2#*check-runs/}; id=${id%/annotations}; cat "annotations.$id" 2>/dev/null || echo '[]'
    case "$*" in *--paginate*) cat "annotations2.$id" 2>/dev/null ;; esac ;;
esac
exit 0
GH
chmod +x "$rd/bin/gh"
NOT_ACQ='[{"message":"The job was not acquired by Runner of type hosted even after multiple attempts","annotation_level":"failure"}]'
OK='{"id":1,"conclusion":"success","runner_name":"GitHub Actions 1","steps":[{"name":"x"}]}'
# GitHub gives an unstarted job runner_name "" and no steps.
UNSTARTED='{"id":2,"conclusion":"cancelled","runner_name":"","steps":[]}'
STARTED_FAIL='{"id":3,"conclusion":"failure","runner_name":"GitHub Actions 2","steps":[{"name":"x"}]}'
# Each carries the annotation too, so only its runner or its steps say it started.
NAMED='{"id":4,"conclusion":"cancelled","runner_name":"GitHub Actions 3","steps":[]}'
STEPPED='{"id":5,"conclusion":"cancelled","runner_name":"","steps":[{"name":"x"}]}'
SKIPPED='{"id":6,"conclusion":"skipped","runner_name":"","steps":[]}'
rerun_case() {  # JOBS-JSON-LIST ANNOTATIONS [PAGE-2-JOBS] [PAGE-2-ANNOTATIONS-FOR-JOB-2]: sets RLOG and RSUM
  rm -f "$rd/gh.log" "$rd"/annotations.* "$rd"/annotations2.* "$rd/summary" "$rd/jobs2.json"
  printf '{"jobs":[%s]}\n' "$1" > "$rd/jobs.json"
  [ -z "${3:-}" ] || printf '{"jobs":[%s]}\n' "$3" > "$rd/jobs2.json"
  [ -z "${4:-}" ] || printf '%s\n' "$4" > "$rd/annotations2.2"
  for i in 2 4 5; do printf '%s\n' "$2" > "$rd/annotations.$i"; done
  ( cd "$rd" && GH_TOKEN=x REPO=o/r RUN_ID=9 ATTEMPT=1 GITHUB_STEP_SUMMARY="$rd/summary" PATH="$rd/bin:$PATH" bash "$TMP/rerun-step.sh" ) > "$rd.out" 2>&1
  RLOG=$(cat "$rd/gh.log" 2>/dev/null); RSUM=$(cat "$rd/summary" 2>/dev/null)
}
rerun_case "$OK,$UNSTARTED,$SKIPPED" "$NOT_ACQ"
[ "$(grep -c '^run rerun 9 --failed -R o/r$' <<< "$RLOG")" = 1 ] && [[ "$RSUM" == "Reran run 9"* ]] \
  && pass "one unstarted job with the annotation, the rest success or skipped: the run is rerun once" || fail "rerun unstarted" "[$RLOG] [$RSUM] $(cat "$rd.out")"
rerun_case "$OK,$UNSTARTED" '[{"message":"The run was canceled by @owner.","annotation_level":"failure"}]'
[[ "$RLOG" != *"run rerun"* && "$RSUM" == "Did not rerun"* ]] \
  && pass "a job a person cancelled while it queued carries a different annotation: no rerun" || fail "hand cancel" "[$RLOG] [$RSUM]"
rerun_case "$OK,$UNSTARTED" '[{"message":"Capacity notice","annotation_level":"notice"}]' "" "$NOT_ACQ"
[ "$(grep -c '^run rerun 9 --failed -R o/r$' <<< "$RLOG")" = 1 ] \
  && pass "the not-acquired annotation on the annotations' second page still counts" || fail "annotations page 2" "[$RLOG] [$RSUM]"
rerun_case "$OK,$NAMED" "$NOT_ACQ"
[[ "$RLOG" != *"run rerun"* ]] && pass "a cancelled job that got a runner is not unstarted, annotation or not" || fail "named job" "[$RLOG] [$RSUM]"
rerun_case "$OK,$STEPPED" "$NOT_ACQ"
[[ "$RLOG" != *"run rerun"* ]] && pass "a cancelled job that ran steps is not unstarted, annotation or not" || fail "stepped job" "[$RLOG] [$RSUM]"
rerun_case "$OK,$UNSTARTED" "$NOT_ACQ" "$STARTED_FAIL"
[[ "$RLOG" != *"run rerun"* && "$RSUM" == *"needs a fix"* ]] \
  && pass "a started failure on the jobs list's second page still stops the rerun" || fail "second page" "[$RLOG] [$RSUM]"
rerun_case "$OK,$UNSTARTED" "[]"
[[ "$RLOG" != *"run rerun"* && "$RSUM" == "Did not rerun"* ]] \
  && pass "a job that looks unstarted but has no annotation was cancelled by hand: no rerun" || fail "no annotation" "[$RLOG] [$RSUM]"
rerun_case "$OK,$UNSTARTED,$STARTED_FAIL" "$NOT_ACQ"
[[ "$RLOG" != *"run rerun"* && "$RSUM" == *"needs a fix"* ]] \
  && pass "an unstarted job beside a job that started and failed: no rerun" || fail "started failure" "[$RLOG] [$RSUM]"
rerun_case "$OK" "[]"
[[ "$RLOG" != *"run rerun"* && "$RSUM" == "Did not rerun"* ]] \
  && pass "nothing unstarted: no rerun" || fail "nothing unstarted" "[$RLOG] [$RSUM]"

echo "--- Results: $PASS passed, $FAIL failed ---"
exit $FAIL
