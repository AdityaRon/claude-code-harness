#!/usr/bin/env bash
# Tests for hooks/pr-guard.sh: gh pr ready denies while pr-review's
# ready-check.sh knows --mark; gh pr create and new are not read; text naming
# gh pr ready runs; with no such script, or an older one, the guard is inert.
# Each case runs the guard alone and through bash-guards.sh with every other
# guard skipped.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
export CLAUDE_AUDIT_LOG="$TMP/audit.log" CLAUDE_SHADOW_LOG="$TMP/shadow.log" CLAUDE_GUARD_TIMING_LOG="$TMP/timing.log"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source tests/lib.sh || exit 1

# A HOME whose ready-check.sh knows --mark, one with an older script, one with none.
LIVE="$TMP/live" OLD="$TMP/old" NONE="$TMP/none"
RC=.claude/skills/pr-review/bin/ready-check.sh
mkdir -p "$LIVE/${RC%/*}" "$OLD/${RC%/*}" "$NONE/.claude" "$TMP/run"
printf '#!/usr/bin/env bash\n# ready-check.sh PR [--reviewed-sha SHA] [--mark]\n' > "$LIVE/$RC"
printf '#!/usr/bin/env bash\n# ready-check.sh PR [--reviewed-sha SHA] [--repo OWNER/REPO]\n' > "$OLD/$RC"
cp -R hooks "$TMP/hk"
sed -n 's/^BG_GUARDS=(\(.*\))$/\1/p' hooks/bash-guards.sh | tr ' ' '\n' | grep -vx pr-guard > "$TMP/hk/bash-guards.skip"
grep -q . "$TMP/hk/bash-guards.skip" && grep -qx 'BG_GUARDS=(.* pr-guard.*)' hooks/bash-guards.sh \
  || fail "test setup" "pr-guard is not in BG_GUARDS, or no other guard is to skip"

run() {   # run SCRIPT HOME TOOL COMMAND: sets D (decision, or "exit N") and WHY
  local out rc
  out=$(jq -nc --arg c "$4" --arg t "$3" --arg d "$TMP/run" \
      --arg m "${MODE:-default}" '{tool_name:$t,tool_input:{command:$c},cwd:$d,session_id:"t",tool_use_id:"toolu_T",permission_mode:$m}' \
    | HOME="$2" bash "$1" 2>/dev/null); rc=$?
  D=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // "allow"' 2>/dev/null)
  WHY=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason // ""' 2>/dev/null)
  [[ -n "$D" ]] || D=allow
  [[ $rc -eq 0 ]] || D="exit $rc"
}
check() {   # check LABEL EXPECT COMMAND [HOME] [TOOL]
  local h=${4:-$LIVE} t=${5:-Bash} alone
  run hooks/pr-guard.sh "$h" "$t" "$3"; alone=$D
  run "$TMP/hk/bash-guards.sh" "$h" "$t" "$3"
  if [[ "$alone" == "$2" && "$D" == "$2" ]]; then echo "  OK ($2): $1"; PASS=$((PASS+1))
  else echo "  FAIL (expected=$2 alone=$alone dispatcher=$D): $1  [cmd: $3]"; FAIL=$((FAIL+1)); fi
}

echo "=== gh pr ready denies, wherever it runs ==="
check "gh pr ready 12"                     deny 'gh pr ready 12'
check "gh pr ready, no number"             deny 'gh pr ready'
check "after cd x &&"                      deny 'cd x && gh pr ready 12'
check "on the second line"                 deny $'echo start\ngh pr ready 12'
check "after a CI wait loop"               deny 'until gh pr checks 12 --required; do sleep 30; done; gh pr ready 12'
check "the loop in the background"         deny '(until gh pr checks 12; do sleep 30; done; gh pr ready 12) >/dev/null 2>&1 &'
check "nohup bash -c, the loop"            deny "nohup bash -c 'until gh pr checks 12; do sleep 30; done; gh pr ready 12' >/dev/null 2>&1 &"
check "inside a while loop body"           deny $'while ! gh pr checks 12; do\n  sleep 30\ndone\ngh pr ready 12'
check "in a do body"                       deny 'for p in 12 13; do gh pr ready "$p"; done'
check "bash -c"                            deny "bash -c 'gh pr ready 12'"
check "env X=1"                            deny 'env X=1 gh pr ready 12'
check "X=1 nohup timeout 60"               deny 'X=1 nohup timeout 60 gh pr ready 12'
check "a full path"                        deny '/opt/homebrew/bin/gh pr ready 12'
check "a quoted name"                      deny '"gh" pr ready 12'
check "\$( )"                              deny 'x=$(gh pr ready 12)'
check "backticks"                          deny 'echo `gh pr ready 12`'
check "-R before pr"                       deny 'gh -R o/r pr ready 12'
check "--repo= before the subcommand"      deny 'gh pr --repo=o/r ready 12'
check "a quoted ; in -R's value"           deny 'gh -R "a;b" pr ready 12'
check "after a ; in bash -c's string"      deny 'bash -c "cd x; gh pr ready 12"'
check "split by a \\ line end"             deny $'gh pr \\\nready 12'
check "the name split by a \\ line end"    deny $'g\\\nh pr ready 12'
check "a Monitor command"                  deny 'until gh pr checks 12; do sleep 30; done; gh pr ready 12' "$LIVE" Monitor
MODE=auto check "auto mode runs it (not in BG_AUTO_SKIP)" deny 'gh pr ready 12'

echo ""
echo "=== --undo (set true), --help and -h run, each only in its own segment ==="
check "--undo"                             allow 'gh pr ready 12 --undo'
check "--undo first"                       allow 'gh pr ready --undo 12'
check "--undo=true"                        allow 'gh pr ready 12 --undo=true'
check "--undo, line continued"             allow $'gh pr ready 12 \\\n  --undo'
check "--undo in bash -c"                  allow "bash -c 'gh pr ready 12 --undo'"
check "--undo=false"                       deny 'gh pr ready 12 --undo=false'
check "--undo after a ; (a recorded way past)" allow 'gh pr ready 12; echo --undo'
check "--undo after a ; at the subcommand (a recorded way past)" allow 'gh pr ready;echo --undo'
check "--undo after a | (a recorded way past)" allow 'gh pr ready|tee x --undo'
check "quotes that join nothing"           deny "gh pr ready''"
check "one with --undo, one without (a recorded way past)" allow 'gh pr ready 1 --undo && gh pr ready 2'
check "--undo after the backtick closes (a recorded way past)" allow 'echo `gh pr ready 12` --undo'
check "gh pr ready -h"                     allow 'gh pr ready -h'
check "gh pr ready --help"                 allow 'gh pr ready --help'
check "-h elsewhere in the call (a recorded way past)" allow 'gh pr ready 12; ls -h'
check "--dry-run, a flag gh pr ready lacks" deny 'gh pr ready 12 --dry-run'
# Review 5's false denies: a flag before ) < >, after a redirect's &, or after
# a $( ) or backtick, is read anywhere in the call.
check "--undo before a quoted \$( )'s )"    allow 'x="$(gh pr ready 12 --undo)"'
check "echo \"\$(gh pr ready 12 --undo)\""  allow 'echo "$(gh pr ready 12 --undo)"'
check "--undo>/dev/null"                   allow 'gh pr ready 12 --undo>/dev/null'
check "--undo>&2"                          allow 'gh pr ready 12 --undo>&2'
check "--undo</dev/null"                   allow 'gh pr ready 12 --undo</dev/null'
check "-h before a quoted \$( )'s )"        allow 'x="$(gh pr ready -h)"'
check "-h>/dev/null"                       allow 'gh pr ready -h>/dev/null'
check "2>&1, then --undo"                  allow 'gh pr ready 12 2>&1 --undo'
check "&>/dev/null, then --undo"           allow 'gh pr ready 12 &>/dev/null --undo'
check ">&2, then --undo"                   allow 'gh pr ready 12 >&2 --undo'
check "a \$( ) number, then --undo"        allow 'gh pr ready $(cat n) --undo'
check "a backtick number, then --undo"     allow 'gh pr ready `cat n` --undo'
check "a gh pr list number, then --undo"   allow $'gh pr ready $(gh pr list --json number -q \'.[0].number\') --undo'
check "--undo=false, then --undo"          allow 'gh pr ready 12 --undo=false --undo'
check "a quoted ; in -R, then --undo"      allow 'gh pr ready -R "a;b" 12 --undo'
check "--undo, then --undo=false (a recorded way past)" allow 'gh pr ready 12 --undo --undo=false'
check "a # --undo comment (a recorded way past)" allow 'gh pr ready 12 # --undo'
check "--undo=false alone, before a )"     deny 'x="$(gh pr ready 12 --undo=false)"'
check "--undo-x is not --undo"             deny 'gh pr ready 12 --undo-x'
check "x--undo is not --undo"              deny 'gh pr ready 12 x--undo'
check "--UNDO is not --undo"               deny 'gh pr ready 12 --UNDO'
check "a body naming --undo is text"       deny 'gh pr ready 12 && gh pr comment 12 --body "run --undo later"'

echo ""
echo "=== gh pr create and gh pr new are not read (#237's addendum) ==="
check "a create with no draft flag"        allow 'gh pr create --title t --body b'
check "gh pr new, its alias"               allow 'gh pr new --title t --body b'
check "--draft=false"                      allow 'gh pr create --draft=false --title t'
check "no draft, line continued"           allow $'gh pr create \\\n  --title t \\\n  --body b'
check "after git push &&"                  allow 'git push -u origin x && gh pr create --base main --title t --body b'
check "a draft create in \$( ) (review 4)"  allow 'url=$(gh pr create --fill --draft)'
check "a draft create, then ; gh pr view (review 4)" allow 'gh pr create --title t --draft; gh pr view'
check "gh pr ready after a create denies"  deny 'gh pr create -t a && gh pr ready 12'

echo ""
echo "=== text that names gh pr ready runs ==="
check "gh pr view"                         allow 'gh pr view 12'
check "gh pr checks"                       allow 'gh pr checks 12 --watch'
check "gh pr view, its createdAt"          allow 'gh pr view 12 --json createdAt,isDraft'
check "a --body naming gh pr ready"        allow 'gh pr create --body "then gh pr ready 12"'
check "a --body with ; gh pr ready"        allow 'gh pr create --body "x; gh pr ready 12"'
check "a commit message"                   allow 'git commit -m "gh pr ready"'
check "a commit message with ;"            allow 'git commit -m "x; gh pr ready 12"'
check "a --body-file heredoc"              allow $'gh pr create --title t --body-file - <<\'EOF\'\ngh pr ready 12\nEOF'
check "a python program, a line naming it" allow $'python3 - <<\'EOF\'\ns = \'\'\'\ngh pr ready 12\n\'\'\'\nEOF'
check "a python program, x = 1; gh pr ready" allow $'python3 -u - <<\'EOF\'\nx = 1; gh pr ready 12\nEOF'
check "cd on its own line, then python"   allow $'cd x\npython3 - <<\'EOF\'\ns = \'\'\'\ngh pr ready 12\n\'\'\'\nEOF'
check "bash reading a heredoc"             deny $'bash <<\'EOF\'\ngh pr ready 12\nEOF'
check "python, then a real one"            deny $'python3 - <<\'EOF\'\nprint(1)\nEOF\ngh pr ready 12'
check "a notes heredoc"                    allow $'cat >> notes.md <<\'EOF\'\ngh pr ready 12\nEOF'
check "a comment's --body"                 allow 'gh pr comment 12 --body "ready-check, then gh pr ready 12"'
check "a grep for it"                      allow 'grep -rn "gh pr ready" docs/'
check "ready-check.sh --mark"              allow 'bash ~/.claude/skills/pr-review/bin/ready-check.sh 12 --reviewed-sha abcdef1 --mark'
check "ready-check.sh --mark, docs only"   allow 'bash ~/.claude/skills/pr-review/bin/ready-check.sh 12 --mark'
check "ls"                                 allow 'ls -la'
check "the heredoc, then a real one"       deny $'cat >> notes.md <<\'EOF\'\nx\nEOF\ngh pr ready 12'

echo ""
echo "=== the deny names the command to run instead ==="
READY_FIX='bash ~/.claude/skills/pr-review/bin/ready-check.sh <PR> --reviewed-sha <sha> --mark'
run hooks/pr-guard.sh "$LIVE" Bash 'gh pr ready 12'
[[ "$D" == deny && "$WHY" == *"$READY_FIX"* && "$WHY" == *"--mark alone marks added tests or the top-level README"* && "$WHY" == *"--skip-kind docs|comments|generated|pin --mark"* && "$WHY" == *"--undo"* ]] \
  && pass "gh pr ready: names ready-check.sh --reviewed-sha --mark, --mark alone, --skip-kind, and --undo" || fail "ready reason" "$D: $WHY"
[[ "$WHY" != *$'\n'* ]] && pass "the reason is one line (joined_pass relays a reason's last line)" || fail "one-line reason" "$WHY"
: > "$CLAUDE_AUDIT_LOG"
run "$TMP/hk/bash-guards.sh" "$LIVE" Bash 'gh pr ready 12'
[[ "$(grep -c ' | GUARD | deny | pr-guard | gh pr ready 12 | ' "$CLAUDE_AUDIT_LOG")" == 1 ]] \
  && pass "the deny's audit line is under pr-guard" || fail "audit line" "$(cat "$CLAUDE_AUDIT_LOG")"

echo ""
echo "=== no ready-check.sh, or one without --mark: inert ==="
for h in "$NONE" "$OLD"; do
  w=none; [[ $h == "$OLD" ]] && w="an older one"
  check "$w: gh pr ready 12"               allow 'gh pr ready 12' "$h"
  check "$w: the CI wait loop"             allow 'until gh pr checks 12; do sleep 30; done; gh pr ready 12' "$h"
  check "$w: bash -c"                      allow "bash -c 'gh pr ready 12'" "$h"
  check "$w: line continued"               allow $'gh pr \\\nready 12' "$h"
done

echo ""
results
