#!/usr/bin/env bash
# Tests for hooks/pr-guard.sh: gh pr ready, and a gh pr create that is not a
# draft, deny while pr-review's ready-check.sh knows --mark; text naming them
# runs; with no such script, or an older one, the guard is inert. Each case runs
# the guard alone and through bash-guards.sh with every other guard skipped.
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
echo "=== --undo runs only in its own segment, and only set true ==="
check "--undo"                             allow 'gh pr ready 12 --undo'
check "--undo first"                       allow 'gh pr ready --undo 12'
check "--undo=true"                        allow 'gh pr ready 12 --undo=true'
check "--undo, line continued"             allow $'gh pr ready 12 \\\n  --undo'
check "--undo in bash -c"                  allow "bash -c 'gh pr ready 12 --undo'"
check "--undo=false"                       deny 'gh pr ready 12 --undo=false'
check "--undo after a ;"                   deny 'gh pr ready 12; echo --undo'
check "--undo after a ; at the subcommand" deny 'gh pr ready;echo --undo'
check "--undo after a | at the subcommand" deny 'gh pr ready|tee x --undo'
check "quotes that join nothing"           deny "gh pr ready''"
check "one with --undo, one without"       deny 'gh pr ready 1 --undo && gh pr ready 2'
check "--undo after the backtick closes"   deny 'echo `gh pr ready 12` --undo'

echo ""
echo "=== gh pr create denies without a draft flag ==="
check "no --draft"                         deny 'gh pr create --title t --body b'
check "gh pr new, its alias"               deny 'gh pr new --title t --body b'
check "--draft only in the body"           deny 'gh pr create --title t --body "use --draft"'
# A draft flag anywhere in the call, messages stripped, counts (a multi-line
# --body ends the segment's line); the rest are known limitations.
check "--draft after a ; (a known limitation)" allow 'gh pr create -t x; echo --draft'
check "-d after a ; (a known limitation)"   allow 'gh pr create -t x; mkdir -d y'
check "echo --draft before the create (echo's words are text)" deny 'echo --draft; gh pr create -t x'
check "a draft create, then one without (a known limitation)" allow 'gh pr create --draft --title a --body b && gh pr create --title c --body d'
check "gh pr new --draft, then a create (a known limitation)" allow 'gh pr new --draft -t a; gh pr create -t b'
check "-d after a PR body heredoc"          allow $'gh pr create --title t --body "$(cat <<\'EOF\'\n- x\nEOF\n)" -d'
check "--base main -d after a body heredoc" allow $'gh pr create --title t --body "$(cat <<\'EOF\'\n- x\nEOF\n)" --base main -d'
check "--draft after a body, then a grep naming gh pr create" allow $'gh pr create --title t --body "$(cat <<\'EOF\'\n- x\nEOF\n)" --draft && grep -rn "gh pr create" docs/ | head'
check "--draft after a body, then an echo naming gh pr new" allow $'gh pr create --title t --body "$(cat <<\'EOF\'\n- x\nEOF\n)" --draft && echo "next: gh pr new in repo b"'
check "a quoted ; in a label, then --draft"  allow 'gh pr create --label "x;y" --title t --draft && echo "then gh pr new"'
check "--draft=false alone"                 deny 'gh pr create --draft=false --title t --body b'
check "a title naming --draft"              deny 'gh pr create --title "add --draft" --body b'
check "gh pr ready after a draft create"    deny 'gh pr create --draft -t a && gh pr ready 12'
check "a draft create, then gh pr list --draft=false" allow 'gh pr create --draft --fill && gh pr list --draft=false'
check "gh pr ready -h"                      allow 'gh pr ready -h'
check "-td: a title of d"                  deny 'gh pr create -td'
check "--draft=false"                      deny 'gh pr create --draft=false --title t'
check "-d=0"                               deny 'gh pr create -d=0 --title t'
check "--draft, then --draft=false (a known limitation)" allow $'gh pr create --draft --title t --body "$(cat <<\'EOF\'\n- x\nEOF\n)" --draft=false'
check "no draft, line continued"           deny $'gh pr create \\\n  --title t \\\n  --body b'
check "after git push &&"                  deny 'git push -u origin x && gh pr create --base main --title t --body b'
check "--draft"                            allow 'gh pr create --draft --title t'
check "-d"                                 allow 'gh pr create -d --title t'
check "-fd"                                allow 'gh pr create -fd'
check "-dt TITLE"                          allow 'gh pr create -dt Title'
check "-dtTitle"                           allow 'gh pr create -dtTitle'
check "--draft=true"                       allow 'gh pr create --draft=true --title t'
check "\"--draft\""                        allow 'gh pr create "--draft" --title t'
check "gh pr new --draft"                  allow 'gh pr new --draft --title t'
check "--draft, line continued"            allow $'gh pr create \\\n  --base main \\\n  --draft \\\n  --title "a title" \\\n  --body "a body"'
check "--draft after a PR body heredoc"    allow $'gh pr create --title "t" --body "$(cat <<\'EOF\'\n## Summary\n- x\nEOF\n)" --draft'
check "--draft on a continued line after it" allow $'gh pr create --title t --body "$(cat <<\'EOF\'\n- x\nEOF\n)" \\\n  --draft'
check "a title with & beside a heredoc"     allow $'gh pr create --title "Fix A & B" --draft --body "$(cat <<\'EOF\'\n- x\nEOF\n)"'
check "a title with ; and --body-file -"    allow $'gh pr create --title "a; b" --draft --body-file - <<\'EOF\'\n- x\nEOF'
check "a title with \$ and ;"               allow 'gh pr create --title "costs $HOME; ok" --draft'
check "gh pr create --help"                 allow 'gh pr create --help'
check "gh pr ready --help"                  allow 'gh pr ready --help'
check "gh pr create --dry-run"              allow 'gh pr create --dry-run --title t --body b'
check "--draft, a PR body heredoc"         allow $'gh pr create --draft --title t --body "$(cat <<\'EOF\'\n## Summary\n- x\nEOF\n)"'

echo ""
echo "=== text that names them runs ==="
check "gh pr view"                         allow 'gh pr view 12'
check "gh pr checks"                       allow 'gh pr checks 12 --watch'
check "gh pr view, its createdAt"          allow 'gh pr view 12 --json createdAt,isDraft'
check "a --body naming gh pr ready"        allow 'gh pr create --draft --body "then gh pr ready 12"'
check "a --body with ; gh pr ready"        allow 'gh pr create --draft --body "x; gh pr ready 12"'
check "a commit message"                   allow 'git commit -m "gh pr ready"'
check "a commit message with ;"            allow 'git commit -m "x; gh pr ready 12"'
check "a --body-file heredoc"              allow $'gh pr create --draft --title t --body-file - <<\'EOF\'\ngh pr ready 12\ngh pr create --title t\nEOF'
check "a python program, a line naming it" allow $'python3 - <<\'EOF\'\ns = \'\'\'\ngh pr ready 12\n\'\'\'\nEOF'
check "a python program, x = 1; gh pr create" allow $'python3 -u - <<\'EOF\'\nx = 1; gh pr create --title t\nEOF'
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
echo "=== each deny names the command to run instead ==="
READY_FIX='bash ~/.claude/skills/pr-review/bin/ready-check.sh <PR> --reviewed-sha <sha> --mark'
run hooks/pr-guard.sh "$LIVE" Bash 'gh pr ready 12'
[[ "$D" == deny && "$WHY" == *"$READY_FIX"* && "$WHY" == *"--mark alone marks added tests or the top-level README"* && "$WHY" == *"--skip-kind docs|comments|generated|pin --mark"* && "$WHY" == *"--undo"* ]] \
  && pass "gh pr ready: names ready-check.sh --reviewed-sha --mark, --mark alone, --skip-kind, and --undo" || fail "ready reason" "$D: $WHY"
run hooks/pr-guard.sh "$LIVE" Bash 'gh pr create --title t --body b'
[[ "$D" == deny && "$WHY" == *"gh pr create --draft"* && "$WHY" == *"$READY_FIX"* ]] \
  && pass "gh pr create: names gh pr create --draft, then ready-check.sh --mark" || fail "create reason" "$D: $WHY"
[[ "$WHY" != *$'\n'* ]] && pass "a reason is one line (joined_pass relays a reason's last line)" || fail "one-line reason" "$WHY"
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
  check "$w: gh pr create, no draft"       allow 'gh pr create --title t --body b' "$h"
  check "$w: line continued, no draft"     allow $'gh pr create \\\n  --title t' "$h"
done

echo ""
results
