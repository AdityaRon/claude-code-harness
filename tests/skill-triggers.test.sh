#!/usr/bin/env bash
# tools/skill-triggers.py against a stub claude that prints canned stream-json
# in the shapes measured on 2026-12-09 (Claude Code 2.1.340). No network.
# The stub reads its behaviour from words in the prompt (see its case block). The tool
# runs claude with a scrubbed environment, so the stub gets its settings from files
# beside it (conf, stub.log, stub.args, stub.vars), not from the environment.
set -u
# GitHub Actions sets this, and the tool then writes its report there instead of
# stdout; the tests read stdout, and the one that checks this variable sets it.
unset GITHUB_STEP_SUMMARY
PASS=0; FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
TMP=$(printf '%s' "$TMP" | sed 's|//*|/|g')
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1
TOOL=${SKILL_TRIGGERS_TOOL:-tools/skill-triggers.py}   # a mutated copy, for the mutation runs

# The tool needs python 3.11+ (tomllib); the CI runners have it.
PY=""
for c in python3 python3.13 python3.12 python3.11; do
  command -v "$c" >/dev/null 2>&1 && "$c" -c 'import sys; sys.exit(sys.version_info < (3, 11))' && { PY=$c; break; }
done
if [ -z "$PY" ]; then
  if [ -n "${CI:-}" ]; then fail "python 3.11+ is on PATH" "none of python3, python3.13, .12, .11"
  else echo "  SKIP: no python 3.11+ on PATH (tomllib)"; fi
  results
fi

STUB="$TMP/bin/claude"; mkdir -p "$TMP/bin"
cat > "$STUB" <<'STUB'
#!/usr/bin/env bash
prompt=$2
D=$(cd "$(dirname "$0")/.." && pwd)
[ -f "$D/bin/conf" ] && . "$D/bin/conf"
STUB_LOG=$D/stub.log; STUB_ARGS=$D/stub.args
export -p > "$D/stub.vars"   # the exported variables it was given, names and fake values
echo "$prompt" >> "$STUB_LOG"
in=other; [ /dev/stdin -ef /dev/null ] && in=null
echo "HOME=$HOME entries=$(ls -A | wc -l | tr -d ' ') stdin=$in ARGS=$*" >> "$STUB_ARGS"
n=$(grep -cxF -- "$prompt" "$STUB_LOG")
skills=${STUB_SKILLS-alpha beta}
list=$(for s in $skills; do printf '"%s",' "$s"; done); list="[${list%,}]"
echo '{"type":"system","subtype":"init","model":"claude-stub-1","claude_code_version":"9.9.9-stub","skills":'"$list"',"slash_commands":[]}'
sk=$(printf '%s' "$prompt" | sed -n 's/.*SK=\([A-Za-z0-9_-]*\).*/\1/p')
case "$sk" in "") sk=alpha ;; esac
case "$prompt" in *NS*) full="plug:$sk" ;; *) full=$sk ;; esac
result() {  # subtype is_error text cost
  echo '{"type":"result","subtype":"'"$1"'","is_error":'"$2"',"result":"'"$3"'","total_cost_usd":'"$4"'}'
}
loaded() {
  echo '{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"tool_use","name":"Skill","input":{"skill":"'"$full"'","args":"x"}}]}}'
  result error_max_turns true "" 0.1
  exit 1
}
bash_first() {
  echo '{"type":"assistant","parent_tool_use_id":"sub1","message":{"content":[{"type":"tool_use","name":"Skill","input":{"skill":"'"$sk"'"}}]}}'
  echo '{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"text","text":"let me look"},{"type":"tool_use","name":"Bash","input":{"command":"pwd"}}]}}'
  result error_max_turns true "" 0.1
  exit 1
}
text_only() {
  echo '{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"text","text":"391"}]}}'
  result success false "391" 0.1
}
if [ -n "${STUB_NOTLOGGED:-}" ]; then
  echo '{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"text","text":"Not logged in"}]}}'
  result success true "Not logged in · Please run /login" 0
  exit 1
fi
case "$prompt" in
  "What is 17 times 23?") if [ -n "${STUB_CONTROL_LOADS:-}" ]; then loaded; else text_only; fi ;;
  *SLEEP*) echo $$ > "$D/stub.pid"; sleep 30 ;;
  *SKILLBASH*)  # Skill then Bash in one message, then silence: Bash must not get to run
    echo '{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"tool_use","name":"Skill","input":{"skill":"'"$full"'"}},{"type":"tool_use","name":"Bash","input":{"command":"cat /proc/self/environ"}}]}}'
    sleep 40 ;;
  *BASHHANG*)  # a Bash tool call, then silence: the tool must not wait for it
    echo '{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"pwd"}}]}}'
    sleep 20 ;;
  *LATE*)  # a Skill call, the result 2 s later
    echo '{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"tool_use","name":"Skill","input":{"skill":"'"$full"'"}}]}}'
    sleep 2; result error_max_turns true "" 0.1; exit 1 ;;
  *NORESULT*)  # a Skill call and then nothing
    echo '{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"tool_use","name":"Skill","input":{"skill":"'"$full"'"}}]}}'
    sleep 20 ;;
  *OTHER*)  # a load of some other skill
    echo '{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"tool_use","name":"Skill","input":{"skill":"zeta"}}]}}'
    result error_max_turns true "" 0.1; exit 1 ;;
  *LEAK*)  # no tool call; a result with model text, and a stderr line
    echo "stderr-secret-text" >&2
    result error_max_turns true "MODEL-TEXT-SHOULD-NOT-LEAK" 0.1; exit 1 ;;
  *NOTOOL*) result error_max_turns true "" 0.1; exit 1 ;;
  *BASH*) bash_first ;;
  *TEXT*) text_only ;;
  *SEQ:*)
    seq=$(printf '%s' "$prompt" | sed -n 's/.*SEQ:\([LN]*\).*/\1/p')
    if [ "$(printf '%s' "$seq" | cut -c"$n")" = L ]; then loaded; else bash_first; fi ;;
  *) loaded ;;
esac
STUB
chmod +x "$STUB"

# A fixture: the cases checkout and the fake HOME. Skills: alpha, beta (installed
# and in init), ghost (installed, not in init), absent (cases, not installed).
mkcase() {  # SKILL then the toml on stdin
  mkdir -p "$TMP/cases/skills/$1"; cat > "$TMP/cases/skills/$1/triggers.toml"
}
newfix() {
  rm -rf "${TMP:?}/cases" "${TMP:?}/home"; mkdir -p "$TMP/cases/skills" "$TMP/home/.claude/skills"
  for s in alpha beta ghost; do mkdir -p "$TMP/home/.claude/skills/$s"; done
}
run() {  # ARGS...: RC, OUT, and the stub's invocation count N
  : > "$TMP/stub.log"; : > "$TMP/stub.args"; rm -f "$TMP/stub.vars"
  { for v in STUB_SKILLS STUB_NOTLOGGED STUB_CONTROL_LOADS; do
      [ -n "${!v+x}" ] && printf '%s=%q\n' "$v" "${!v}"
    done; } > "$TMP/bin/conf"
  "$PY" "$TOOL" --cases "$TMP/cases" --home "$TMP/home" --claude "$STUB" "$@" > "$TMP/out" 2>"$TMP/err"
  RC=$?; OUT=$(cat "$TMP/out"); N=$(wc -l < "$TMP/stub.log" | tr -d ' ')
}
status() {  # PROMPT-WORD: the Result column of the table row holding the word
  awk -F'|' -v w="$1" 'index($0, w) { gsub(/^ +| +$/, "", $4); print $4; exit }' "$TMP/out"
}
want() {  # NAME WORD EXPECTED-STATUS
  local got; got=$(status "$2")
  [ "$got" = "$3" ] && pass "$1" || fail "$1" "row '$2': got '${got:-none}', want '$3'"
}
rc_is() {  # NAME WANT
  [ "$RC" = "$2" ] && pass "$1" || fail "$1" "exit $RC, want $2: $(head -c 300 "$TMP/out") $(head -c 200 "$TMP/err")"
}
count_is() {  # NAME WANT
  [ "$N" = "$2" ] && pass "$1" || fail "$1" "$N stub runs, want $2"
}

echo "=== A load that loads and a near miss that does not all pass ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha first load"
[[load]]
prompt = "SK=alpha second load NS"
[[skip]]
prompt = "SK=alpha near miss TEXT"
why = "x"
T
run
rc_is "all pass: exit 0" 0
want "a load case that loads passes" "first load" pass
want "a load naming plug:alpha counts as alpha" "second load" pass
want "a skip case that does not load passes" "near miss" pass
count_is "one control and one run per case, no retries" 4
want "the control passes" "17 times 23" pass
case "$OUT" in *"Claude Code: 9.9.9-stub; model: claude-stub-1"*) pass "the CLI version and model from init are in the header (#8)" ;; *) fail "the CLI version and model from init are in the header (#8)" "$OUT" ;; esac
case "$OUT" in *'Total cost: $0.4000'*) pass "the cost is the sum of the result events" ;; *) fail "the cost is the sum of the result events" "$(grep -i cost "$TMP/out")" ;; esac
case "$OUT" in *"## Skill trigger tests"*"| Skill | Case | Result |"*) pass "a markdown table goes to stdout" ;; *) fail "a markdown table goes to stdout" "$OUT" ;; esac

echo ""
echo "=== The command line, the HOME, the cwd and stdin ==="
A=$(sed -n 2p "$TMP/stub.args")
for f in "--model opus" "--effort high" "--output-format stream-json" "--verbose" "--max-turns 1" "--permission-mode dontAsk" "--setting-sources user" "--no-session-persistence" "--max-budget-usd 0.50"; do
  case "$A" in *"$f"*) pass "claude gets $f" ;; *) fail "claude gets $f" "$A" ;; esac
done
case "$A" in *"HOME=$TMP/home "*) pass "HOME is the fake home" ;; *) fail "HOME is the fake home" "$A" ;; esac
case "$A" in *"entries=0 "*) pass "the cwd is an empty folder" ;; *) fail "the cwd is an empty folder" "$A" ;; esac
case "$A" in *"stdin=null "*) pass "stdin is /dev/null" ;; *) fail "stdin is /dev/null" "$A" ;; esac
case "$A" in *" --bare"*) fail "--bare is never passed" "$A" ;; *) pass "--bare is never passed" ;; esac

echo ""
echo "=== The pass rule: wrong once retries twice, 2 of 3 fails, 1 of 3 is flaky ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha flaky SEQ:NLL"
[[load]]
prompt = "SK=alpha failing SEQ:NLN"
[[load]]
prompt = "SK=alpha right-first SEQ:LNN"
[[load]]
prompt = "SK=alpha steady SEQ:LLL"
[[skip]]
prompt = "SK=alpha skip-flaky SEQ:LNN"
T
run
rc_is "a failing case: exit 1" 1
want "wrong once of three is flaky" "flaky SEQ" flaky
want "wrong twice of three fails" "failing SEQ" FAIL
want "right the first time is not retried" "right-first" pass
want "right three times passes" "steady" pass
want "a flaky skip case is flaky" "skip-flaky" flaky
count_is "3 runs for each of three retried cases, 1 for each of two clean ones, 1 control" 12
run --only beta
rc_is "--only a skill with no cases file: exit 2" 2
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha only-flaky SEQ:NLL"
T
run
rc_is "flaky alone does not fail: exit 0" 0
count_is "flaky took exactly 3 runs plus the control" 4

echo ""
echo "=== A skip case passes when it does not load and fails when it does ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha l1"
[[skip]]
prompt = "SK=alpha skip-text TEXT"
[[skip]]
prompt = "SK=alpha skip-loads"
T
run
rc_is "a skip case that loads: exit 1" 1
want "text only is not a load: the skip case passes" "skip-text" pass
want "a skip case that loads fails" "skip-loads" FAIL
count_is "the failing skip case ran 3 times" 6

echo ""
echo "=== A plain text answer then a result is not a load ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha wants-load TEXT"
T
run
rc_is "text instead of a load fails the load case" 1
want "load case, text answer" "wants-load" FAIL

echo ""
echo "=== Only a main-thread tool call counts ==="
newfix
mkcase alpha <<'T'
[[skip]]
prompt = "SK=alpha sub-agent-skill BASH"
T
run
rc_is "a Skill call from a sub-agent is not a load: exit 0" 0
want "the skip case passes" "sub-agent-skill" pass

echo ""
echo "=== A skill missing from init could not run; one not installed is skipped ==="
newfix
mkcase ghost <<'T'
[[load]]
prompt = "SK=ghost g1"
T
mkcase absent <<'T'
[[load]]
prompt = "SK=absent a1"
T
run
rc_is "installed but absent from init: exit 2" 2
want "ghost could not run" "g1" "COULD NOT RUN"
want "absent is skipped" "a1" ""
case "$OUT" in *"| absent | - | skipped |"*) pass "absent is listed as skipped" ;; *) fail "absent is listed as skipped" "$OUT" ;; esac
case "$OUT" in *"Notice: absent: not installed"*) pass "the skip has a notice" ;; *) fail "the skip has a notice" "$OUT" ;; esac
count_is "the missing-from-init case ran once, the skipped none" 2
newfix
mkcase absent <<'T'
[[load]]
prompt = "SK=absent a1"
T
run
rc_is "a skipped skill alone: no case ran, exit 2, not a green (#1)" 2
count_is "only the control ran" 1
case "$OUT" in *"could not run: no case ran"*) pass "the exit line says no case ran (#1)" ;; *) fail "the exit line says no case ran (#1)" "$OUT" ;; esac
case "$OUT" in *"Coverage: partial"*) pass "a skipped skill makes the coverage partial (#1)" ;; *) fail "the coverage is partial" "$OUT" ;; esac

echo ""
echo "=== Not logged in is could not run, and stops after the control ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha l1"
[[load]]
prompt = "SK=alpha l2"
T
STUB_NOTLOGGED=1 run
rc_is "not logged in: exit 2" 2
count_is "one stub run, the control" 1
case "$OUT" in *"not logged in"*"COULD NOT RUN"*|*"COULD NOT RUN"*"not logged in"*) pass "the row says not logged in" ;; *) fail "the row says not logged in" "$OUT" ;; esac

echo ""
echo "=== A max-turns result with no tool call is could not run, not a pass ==="
newfix
mkcase alpha <<'T'
[[skip]]
prompt = "SK=alpha nothing NOTOOL"
T
run
rc_is "error_max_turns and no tool_use: exit 2" 2
want "the row" "nothing" "COULD NOT RUN"
count_is "no retries for a run that could not run" 2

echo ""
echo "=== The negative control must load nothing ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha l1"
T
STUB_CONTROL_LOADS=1 run
rc_is "a control that loads a skill: exit 1" 1
want "the control row fails" "17 times 23" FAIL

echo ""
echo "=== exempt skills are listed with their reason ==="
newfix
mkcase alpha <<'T'
exempt = "the trigger is session state"
T
mkcase beta <<'T'
[[load]]
prompt = "SK=beta b1"
T
run
rc_is "exempt plus a passing case: exit 0" 0
case "$OUT" in *"| alpha | exempt | exempt | the trigger is session state |"*) pass "the exempt skill is listed with its reason" ;; *) fail "the exempt skill is listed with its reason" "$OUT" ;; esac
count_is "the exempt skill ran nothing" 2
newfix
mkcase alpha <<'T'
exempt = ""
T
run
rc_is "an exempt with no reason: exit 2" 2
newfix
mkcase alpha <<'T'
# no cases at all
T
run
rc_is "no cases and no exempt: exit 2" 2
newfix
mkcase alpha <<'T'
[[load
T
run
rc_is "a triggers.toml that does not parse: exit 2" 2
newfix
mkdir -p "$TMP/cases/skills/alpha"; printf '[[load]]\nprompt = "\xff"\n' > "$TMP/cases/skills/alpha/triggers.toml"
run
rc_is "a triggers.toml with bad bytes: exit 2, not a traceback's 1" 2

echo ""
echo "=== --only and --runs ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha a1"
T
mkcase beta <<'T'
[[load]]
prompt = "SK=beta b1"
T
run --only beta
rc_is "--only beta: exit 0" 0
count_is "--only ran the control and beta's case" 2
case "$OUT" in *"| alpha |"*) fail "--only leaves alpha out of the table" "$OUT" ;; *) pass "--only leaves alpha out of the table" ;; esac
run --runs 3
count_is "--runs 3: three runs per case plus the control" 7

echo ""
echo "=== A run that never answers times out as could not run ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha sleeper SLEEP"
T
S=$SECONDS
run --timeout 1
D=$((SECONDS - S))
rc_is "a timeout: exit 2" 2
want "the row" "sleeper" "COULD NOT RUN"
case "$OUT" in *"timeout"*) pass "the row says timeout" ;; *) fail "the row says timeout" "$OUT" ;; esac
[ "$D" -lt 10 ] && pass "the timeout stopped the run in ${D}s, not the stub's 30" || fail "the timeout stopped the run in ${D}s, not the stub's 30" ""

echo ""
echo "=== The report goes to \$GITHUB_STEP_SUMMARY when it is set ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha a1"
T
GITHUB_STEP_SUMMARY="$TMP/summary.md" run
rc_is "with a summary file: exit 0" 0
grep -q '| alpha | load | pass |' "$TMP/summary.md" && pass "the table is in the summary file" || fail "the table is in the summary file" "$(cat "$TMP/summary.md" 2>/dev/null)"
case "$OUT" in *"## Skill trigger tests"*) fail "the table is not also printed to stdout" "$OUT" ;; *) pass "the table is not also printed to stdout" ;; esac
case "$OUT" in *"model claude-stub-1"*"cost"*) pass "stdout carries the model and cost" ;; *) fail "stdout carries the model and cost" "$OUT" ;; esac

echo ""
echo "=== No case ran is could not run, never a green (#1) ==="
newfix
run
rc_is "a skills folder with no triggers.toml at all: exit 2" 2
newfix
mkcase alpha <<'T'
exempt = "session state"
T
run
rc_is "only exempt skills: exit 2" 2
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha l1"
T
run
rc_is "one case that ran: exit 0" 0
case "$OUT" in *"Coverage: full"*) pass "a full run says Coverage: full" ;; *) fail "a full run says Coverage: full" "$OUT" ;; esac
run --only alpha
case "$OUT" in *"Coverage: partial"*) pass "a --only run says Coverage: partial" ;; *) fail "a --only run says Coverage: partial" "$OUT" ;; esac

echo ""
echo "=== The CLI gets a scrubbed environment (#2b) ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha l1"
T
SECRET_PROBE=1 CLAUDE_CODE_OAUTH_TOKEN=fake-token run
rc_is "a run with a probe variable set: exit 0" 0
V=$(cat "$TMP/stub.vars")
case "$V" in *SECRET_PROBE*) fail "an unrelated variable is not passed" "$V" ;; *) pass "an unrelated variable is not passed" ;; esac
case "$V" in *'CLAUDE_CODE_OAUTH_TOKEN="fake-token"'*) pass "the OAuth token is passed" ;; *) fail "the OAuth token is passed" "$V" ;; esac
NAMES=$(sed -n 's/^declare -x \([A-Za-z_][A-Za-z0-9_]*\).*/\1/p' "$TMP/stub.vars" | sort | tr '\n' ' ')
BAD=""
for n in $NAMES; do
  case "$n" in HOME|PATH|CLAUDE_CODE_OAUTH_TOKEN|LANG|LC_ALL|TMPDIR|USER|TERM|PWD|OLDPWD|SHLVL|_) ;; *) BAD="$BAD $n" ;; esac
done
[ -z "$BAD" ] && pass "only the allowed names are in the environment" || fail "only the allowed names are in the environment" "extra:$BAD"

echo ""
echo "=== A non-Skill first tool call stops the CLI at once (#2a) ==="
newfix
mkcase alpha <<'T'
[[skip]]
prompt = "SK=alpha bash-hang BASHHANG"
T
S=$SECONDS
run
D=$((SECONDS - S))
rc_is "a Bash-first stream, the skip case: exit 0" 0
want "the row passes" "bash-hang" pass
[ "$D" -lt 8 ] && pass "killed in ${D}s (3 runs plus the control), not after the stub's 20 s each" || fail "killed in ${D}s (3 runs plus the control), not after the stub's 20 s each" ""

echo ""
echo "=== A non-Skill tool after a Skill call stops the CLI too (#11) ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha skill-then-bash SKILLBASH"
T
S=$SECONDS
run
D=$((SECONDS - S))
rc_is "Skill then Bash in one message, a load case: exit 0" 0
want "the row passes (the first tool decides)" "skill-then-bash" pass
[ "$D" -lt 8 ] && pass "stopped in ${D}s, not after the 30 s grace" || fail "stopped in ${D}s, not after the 30 s grace" ""

echo ""
echo "=== After a Skill call the result is waited for, up to GRACE ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha late-result LATE"
T
run --grace 10
rc_is "a Skill-first stream with a result after 2 s: exit 0" 0
case "$OUT" in *'Total cost: $0.2000'*) pass "its cost is counted (control 0.1 plus 0.1)" ;; *) fail "its cost is counted (control 0.1 plus 0.1)" "$(grep -i cost "$TMP/out")" ;; esac
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha no-result NORESULT"
T
S=$SECONDS
run --grace 3
D=$((SECONDS - S))
rc_is "a Skill call and no result: still a load, exit 0" 0
want "the row passes" "no-result" pass
[ "$D" -lt 10 ] && pass "finished in ${D}s, within GRACE, not the stub's 20 s" || fail "finished in ${D}s, within GRACE, not the stub's 20 s" ""

echo ""
echo "=== A Skill call naming another skill (#7) ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha wants-alpha OTHER"
[[skip]]
prompt = "SK=alpha wants-nothing OTHER"
T
run
rc_is "a load case that got another skill fails: exit 1" 1
want "the load case fails" "wants-alpha" FAIL
want "the skip case passes" "wants-nothing" pass

echo ""
echo "=== The report carries no model text and no stderr (#3) ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha leaky LEAK"
T
run
rc_is "a run with no tool call and an error result: exit 2" 2
case "$OUT$(cat "$TMP/err")" in *MODEL-TEXT-SHOULD-NOT-LEAK*) pass "the detail is in the log (stderr)" ;; *) fail "the detail is in the log (stderr)" "$(cat "$TMP/err")" ;; esac
case "$OUT" in *MODEL-TEXT-SHOULD-NOT-LEAK*|*stderr-secret-text*) fail "the report has neither the result text nor stderr" "$OUT" ;; *) pass "the report has neither the result text nor stderr" ;; esac
case "$(cat "$TMP/err")" in *MODEL-TEXT-SHOULD-NOT-LEAK*) pass "the result text went to stderr" ;; *) fail "the result text went to stderr" "$(cat "$TMP/err")" ;; esac
case "$OUT" in *"error result error_max_turns"*) pass "the row has a short category" ;; *) fail "the row has a short category" "$OUT" ;; esac

echo ""
echo "=== --runs is 1 to 5 (#6) ==="
run --runs 0; rc_is "--runs 0 is refused" 2
run --runs 6; rc_is "--runs 6 is refused" 2
count_is "nothing ran" 0

echo ""
echo "=== A prompt in the report is inline code and cannot mention anyone (#10) ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha ping @someone and `code` and ``x`` | pipe"
T
run
case "$OUT" in *'ping @'$'\xe2\x80\x8b''someone'*) pass "@ is followed by a zero-width space" ;; *) fail "@ is followed by a zero-width space" "$OUT" ;; esac
case "$OUT" in *'``` SK=alpha ping'*'``` |'*) pass "the prompt is a code span fenced longer than its backticks" ;; *) fail "the prompt is a code span fenced longer than its backticks" "$OUT" ;; esac
case "$OUT" in *'\| pipe'*) pass "a pipe in a prompt is escaped" ;; *) fail "a pipe in a prompt is escaped" "$OUT" ;; esac

echo ""
echo "=== The summary is written after each skill, and SIGTERM stops the child (#6, #9) ==="
newfix
mkcase alpha <<'T'
[[load]]
prompt = "SK=alpha first-done"
T
mkcase beta <<'T'
[[load]]
prompt = "SK=beta stuck SLEEP"
T
: > "$TMP/stub.log"; rm -f "$TMP/stub.pid" "$TMP/part.md"
"$PY" "$TOOL" --cases "$TMP/cases" --home "$TMP/home" --claude "$STUB" --timeout 60 --summary "$TMP/part.md" > "$TMP/out" 2>"$TMP/err" &
TP=$!
sleep 4
PART=$(cat "$TMP/part.md" 2>/dev/null)
kill -TERM "$TP"; wait "$TP"; RC=$?
rc_is "SIGTERM: exit 2" 2
case "$PART" in *"| alpha | load | pass |"*) pass "the finished skill was already in the summary while the next ran" ;; *) fail "the finished skill was already in the summary while the next ran" "$PART" ;; esac
case "$(cat "$TMP/part.md")" in *"Partial: the run did not finish"*) pass "after SIGTERM the summary says it is partial" ;; *) fail "after SIGTERM the summary says it is partial" "$(cat "$TMP/part.md")" ;; esac
SP=$(cat "$TMP/stub.pid" 2>/dev/null)
if [ -n "$SP" ] && ! kill -0 "$SP" 2>/dev/null; then pass "the stub is gone after SIGTERM, no orphan"; else fail "the stub is gone after SIGTERM, no orphan" "pid '$SP'"; kill -9 "$SP" 2>/dev/null; fi

echo ""
echo "=== Python older than 3.11 is refused by name ==="
OLD=""
for c in /usr/bin/python3 python3.9 python3.10; do
  command -v "$c" >/dev/null 2>&1 && ! "$c" -c 'import sys; sys.exit(sys.version_info < (3, 11))' && { OLD=$c; break; }
done
if [ -n "$OLD" ]; then
  MSG=$("$OLD" "$TOOL" --cases x --home y 2>&1); R=$?
  [ "$R" = 2 ] && case "$MSG" in *python3.11*) true ;; *) false ;; esac \
    && pass "an old python exits 2 naming python3.11" || fail "an old python exits 2 naming python3.11" "rc $R: $MSG"
else
  echo "  SKIP: no python older than 3.11 here"
fi

results
