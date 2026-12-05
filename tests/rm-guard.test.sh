#!/usr/bin/env bash
# Tests for rm-guard.sh
set -u
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
export CLAUDE_AUDIT_LOG="$TMP/audit.log"
export CLAUDE_SHADOW_LOG="$TMP/shadow.log"  # shadow mode lines (hooks/lib/shadow.sh), out of the real log too
# shellcheck source-path=SCRIPTDIR source=lib.sh
source tests/lib.sh || exit 1
HOOK="$PWD/hooks/rm-guard.sh"
export HOME="$TMP/home" TMPDIR="$TMP/t"
SID="abcd1234-0000-4000-8000-000000000000"
S="$HOME/.claude/jobs/abcd1234/tmp"
mkdir -p "$S" "$TMPDIR"
PASS=0; FAIL=0

check() {
  local label="$1" expect="$2" cmd="$3" cwd="${4:-$TMP}" sid="${5:-$SID}" got out rc
  out=$(jq -nc --arg c "$cmd" --arg d "$cwd" --arg s "$sid" '{tool_name:"Bash",tool_input:{command:$c},cwd:$d,session_id:$s}' \
    | shadow_run bash "$HOOK" 2>/dev/null); rc=$?
  got=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // "allow"' 2>/dev/null)
  [[ -z "$got" ]] && got=allow
  [[ $rc -ne 0 ]] && got="exit $rc"
  # The scratch rule is in shadow mode (hooks/lib/shadow.sh); a catastrophic target denies live.
  [[ "$out" == *'"permissionDecisionReason":"Blocked: rm -rf '* && "$out" != *'"shadow":'* ]] && got="live scratch deny"
  [[ "$out" == *'"shadow":'* && "$out" != *'"shadow":"rf-outside-scratch"'* ]] && got="shadowed $got"
  if [[ "$got" == "$expect" ]]; then echo "  OK ($expect): $label"; PASS=$((PASS+1))
  else echo "  FAIL (expected=$expect got=$got): $label  [cmd: $cmd]"; FAIL=$((FAIL+1)); fi
}

echo "=== catastrophic targets deny, -f or not ==="
check "rm -rf /"                  deny 'rm -rf /'
check "rm -rf ~"                  deny 'rm -rf ~'
check "rm -rf \$HOME"             deny 'rm -rf "$HOME"'
check "rm -rf ."                  deny 'rm -rf .'
check "rm -rf .."                 deny 'rm -rf ..'
check "rm -rf *"                  deny 'rm -rf *'
check "rm -r /usr, no -f"         deny 'rm -r /usr'
check "sudo rm -rf /etc"          deny 'sudo rm -rf /etc'
check "/bin/rm -rf ~/"            deny '/bin/rm -rf ~/'

echo ""
echo "=== rm -rf outside this session's scratch folder denies, every spelling ==="
check "rm -fr build/"             deny 'rm -fr build/'
check "rm -r -f build"            deny 'rm -r -f build'
check "rm -Rf ~/projects"         deny 'rm -Rf ~/projects'
check "--recursive --force"       deny 'rm --recursive --force out'
check "after xargs: no target"    deny 'find . -name "*.o" | xargs rm -rf'
check "cd elsewhere first"        deny 'cd /tmp && rm -rf x'
check "the job folder itself"     deny 'rm -rf "$CLAUDE_JOB_DIR"'
check "job state, not scratch"    deny 'rm -rf "$CLAUDE_JOB_DIR/state.json"'
check "climbs out with .."        deny 'rm -rf "$CLAUDE_JOB_DIR/tmp/../.."'
check "redefines CLAUDE_JOB_DIR"  deny 'CLAUDE_JOB_DIR=/ rm -rf "$CLAUDE_JOB_DIR/tmp/x"'
check "unknown variable"          deny 'rm -rf "$X/y"'
check "second segment"            deny 'echo ok; rm -rf build'
check "TMPDIR itself"             deny 'rm -rf "$TMPDIR"'
check "another session's scratch" deny 'rm -rf ~/.claude/jobs/ffffffff/tmp/x'
check "no scratch: interactive"   deny 'rm -rf "$CLAUDE_JOB_DIR/tmp/x"' "$TMP" "not-a-session-id"

echo ""
echo "=== disk-space.py with --apply asks in every spelling the native rules miss (live) ==="
check "the shipped spelling"      ask 'python3 ~/.claude/disk-space.py prune --apply 0123456789abcdef'
check "an env prefix"             ask 'X=1 python3 ~/.claude/disk-space.py prune --apply 0123456789abcdef'
check "python3 -u"                ask 'python3 -u ~/.claude/disk-space.py prune --apply 0123456789abcdef'
check "python"                    ask 'python ~/.claude/disk-space.py prune --apply 0123456789abcdef'
check "/usr/bin/python3"          ask '/usr/bin/python3 ~/.claude/disk-space.py bazel --sweep --apply 0123456789abcdef'
check "an absolute path"          ask "python3 $HOME/.claude/disk-space.py prune --apply 0123456789abcdef"
check "a quoted --apply"          ask "python3 ~/.claude/disk-space.py prune '--apply' 0123456789abcdef"
check "a split --apply"           ask 'python3 ~/.claude/disk-space.py prune -""-apply 0123456789abcdef'
check "a backslash in --apply"    ask 'python3 ~/.claude/disk-space.py prune --ap\ply 0123456789abcdef'
check "a double space"            ask 'python3 ~/.claude/disk-space.py prune  --apply 0123456789abcdef'
check "bash -c"                   ask "bash -c 'python3 ~/.claude/disk-space.py prune --apply 0123456789abcdef'"
check "cd, then a relative path"  ask 'cd ~/.claude && python3 disk-space.py prune --apply 0123456789abcdef'
check "the clone's bin/"          ask 'python3 bin/disk-space.py clone --apply 0123456789abcdef ~/code/x'
check "run directly"              ask '~/.claude/disk-space.py clone --apply 0123456789abcdef ~/code/x'
check "a listing: no ask"         allow 'python3 ~/.claude/disk-space.py prune --days 3'
check "a report: no ask"          allow 'python3 ~/.claude/disk-space.py report'
check "--apply, no disk-space.py" allow 'some-tool --apply x'
check "and rm -rf ~ after: deny"  deny 'python3 ~/.claude/disk-space.py prune --apply x; rm -rf ~'
check "rm -rf ~, both in a comment" deny 'rm -rf ~ # disk-space.py --apply'
check "rm -rf / first: deny"      deny 'rm -rf / && python3 disk-space.py clone --apply x y'
check "a scratch rm -rf, then it" ask 'rm -rf "$CLAUDE_JOB_DIR/tmp/x" && python3 ~/.claude/disk-space.py prune --apply x'

echo ""
echo "=== rm -rf inside this session's scratch folder runs ==="
check "\$CLAUDE_JOB_DIR/tmp/x"     allow 'rm -rf "$CLAUDE_JOB_DIR/tmp/x"'
check "\${CLAUDE_JOB_DIR}/tmp/x"   allow 'rm -rf ${CLAUDE_JOB_DIR}/tmp/x'
check "~/.claude/jobs/<id>/tmp"    allow 'rm -rf ~/.claude/jobs/abcd1234/tmp/wt-1'
check "literal path"               allow "rm -rf $S/pf-replay"
check "glob inside scratch"        allow 'rm -rf "$CLAUDE_JOB_DIR/tmp/"pf-*'
check "J=…; rm -rf \$J/x"          allow 'J=$CLAUDE_JOB_DIR/tmp; rm -rf $J/net/combo'
check "T=literal; two targets"     allow "T=$S; rm -rf \"\$T/a\" \"\$T/b\""
check "cd scratch && relative"     allow 'cd "$CLAUDE_JOB_DIR/tmp" && rm -rf old'
check "cwd is scratch, relative"   allow 'rm -rf old' "$S"
check "inside TMPDIR"              allow 'rm -rf "$TMPDIR/tmp.abc"'
check "the scratch folder itself"  allow 'rm -rf "$CLAUDE_JOB_DIR/tmp"'
check "scratch rm in a subshell"   allow '(rm -rf "$CLAUDE_JOB_DIR/tmp/x")'

echo ""
echo "=== the sandbox's folder for this job (/tmp/claude-<uid>/<job id>) runs ==="
SB="/tmp/claude-$(id -u)/abcd1234"
check "inside it"                  allow "rm -rf $SB/wt-1"
check "the folder itself"          allow "rm -rf $SB"
check "/private/tmp spelling"      allow "rm -rf /private$SB/x"
check "cd there && relative"       allow "cd $SB && rm -rf old"
check "the uid folder itself"      deny  "rm -rf /tmp/claude-$(id -u)"
check "another job's folder"       deny  "rm -rf /tmp/claude-$(id -u)/ffffffff/x"
check "the CLI's task output"      deny  "rm -rf /tmp/claude-$(id -u)/-Users-x-proj/tasks"
check "another uid"                deny  "rm -rf /tmp/claude-0/abcd1234/x"
check "interactive: no job folder" deny  "rm -rf $SB/x" "$TMP" "not-a-session-id"

echo ""
echo "=== groups, and a cd that does not outlast its subshell ==="
check "in a { } group"             deny '{ rm -rf build; }'
check "in a loop body"             deny 'for d in a b; do rm -rf "$d"; done'
check "(cd scratch) then relative" deny '(cd "$CLAUDE_JOB_DIR/tmp" && ls); rm -rf build'
check "\$(cd scratch) then relative" deny 'D=$(cd "$CLAUDE_JOB_DIR/tmp" && pwd); rm -rf build'
# A body's other reading (a quote spanning its lines) is replayed after the
# command, so its cd does not move the rm that runs before any script would.
check "a body's cd, read after"    deny $'cat > n.md <<\'EOF\'\nit\'s\n\';cd "$CLAUDE_JOB_DIR/tmp"\nEOF\nrm -rf build'

echo ""
echo "=== not a recursive force remove: untouched ==="
check "rm -r build, no -f"         allow 'rm -r build'
check "rm -f file"                 allow 'rm -f notes.txt'
check "git rm -rf --cached"        allow 'git rm -rf --cached vendor'
check "grep for the text"          allow 'grep -rn "rm -rf" docs/'
check "echo the text"              allow "echo 'rm -rf /'"
check "quoted ; in a commit msg"   allow "git commit -m 'drop rm -rf; use the guard'"

echo ""
echo "=== a resumed job runs under a new session id; its state.json names it ==="
printf '{"sessionId":"%s","resumeSessionId":"ffff0000-0000-4000-8000-000000000000"}\n' "$SID" > "$HOME/.claude/jobs/abcd1234/state.json"
R2="ffff0000-0000-4000-8000-000000000000"
check "resumed id, the job's scratch"    allow 'rm -rf ~/.claude/jobs/abcd1234/tmp/wt-9' "$TMP" "$R2"
check "resumed id, \$CLAUDE_JOB_DIR/tmp" allow 'rm -rf "$CLAUDE_JOB_DIR/tmp/build"' "$TMP" "$R2"
check "resumed id, the sandbox folder"   allow "rm -rf /tmp/claude-$(id -u)/abcd1234/x" "$TMP" "$R2"
check "resumed id, another job"          deny  'rm -rf ~/.claude/jobs/ffffffff/tmp/x' "$TMP" "$R2"
check "resumed id, relative in its scratch" allow 'rm -rf build' "$S" "$R2"
check "unknown id, the job's scratch"    deny  'rm -rf ~/.claude/jobs/abcd1234/tmp/wt-9' "$TMP" "eeee0000-0000-4000-8000-000000000000"
check "unknown id, a relative path"      deny  'rm -rf build' "$TMP" "eeee0000-0000-4000-8000-000000000000"
rm -f "$HOME/.claude/jobs/abcd1234/state.json"

echo ""
echo "=== An inline script: its shell-outs run, its text does not ==="
check "os.system, rm -rf ~/x"                deny  $'python3 -c "import os; os.system(\'rm -rf ~/x\')"'
check "a subprocess list, rm -rf /"          deny  $'python3 - <<\'EOF\'\nimport subprocess\nsubprocess.run([\'rm\',\'-rf\',\'/\'])\nEOF'
check "node execSync, rm -rf src"            deny  $'node -e "require(\'child_process\').execSync(\'rm -rf src\')"'
check "printed into sh"                      deny  $'python3 -c "print(\'rm -rf ~\')" | sh'
check "rm -rf in this session's scratch"     allow "python3 -c \"import os; os.system('rm -rf $S/build')\""
check "a heredoc string names rm -rf ~"      allow $'python3 - <<\'EOF\'\nprint("do not run rm -rf ~ here")\nEOF'
check "rm -f of one file, not recursive"     allow $'python3 -c "import os; os.system(\'rm -f notes.tmp\')"'
check "a script appends a note naming rm -rf" allow $'python3 - <<\'EOF\'\np = \'notes.md\'\ns = open(p).read() + \'- `rm -rf "$(pwd)"` now asks\\n\'\nopen(p, \'w\').write(s)\nEOF'

echo ""
echo "=== a \"\$( )\" or heredoc body's \$( ) keeps its ) on the target ==="
# `*)` and `.)` were no catastrophic target, and in scratch they ran.
check "* in \"\$( )\", from scratch"          deny  'echo "$(rm -rf *)"' "$S"
check ". in a body's \$( ), from scratch"     deny  $'cat <<EOF > /dev/null\n$(rm -rf .)\nEOF' "$S"
check "a scratch folder in \"\$( )\""         allow 'echo "$(rm -rf build)"' "$S"
check "a blank before the )"                  allow 'echo "$(rm -rf build )"' "$S"

echo ""
echo "=== A \\ at a line's end, or a newline in quotes, ends no command ==="
# bash joins a line ending in \ to the next and keeps a quoted newline in its
# word, where the guard read each line alone: each row that asks or denies here
# was allowed.
check "rm, \\ then -rf ~/"                  deny  $'rm \\\n-rf ~/'
# The filter in front of the full read: any case (macOS's disk runs RM as rm) and the text bash reads.
check "RM -rf ~/"                  deny 'RM -rf ~/'
check "/bin/Rm -rf ~/"             deny '/bin/Rm -rf ~/'
check "r''m -rf ~/"                deny "r''m -rf ~/"
# The full read misses r\m too (docs/known-limitations.md, #237 freeze); pinned so a fix shows.
check 'r\m -rf ~/: a known miss'  allow 'r\m -rf ~/'
check '"R"M -rf ~/'                deny '"R"M -rf ~/'
check "rm in a python list, quoted" deny "python3 -c \"import subprocess; subprocess.run(['rm','-rf','/'])\""
check "RM in a python list: a known miss" allow "python3 -c \"import subprocess; subprocess.run(['RM','-rf','/'])\""
check "rmdir is not rm"            allow 'rmdir ~/empty'
check "a word ending in rm"        allow 'npm run perm-check ~/'

echo ""
echo "=== A notes or commit-message body is text, as it is to the other guards (strip_inert_heredocs) ==="
# The work machine's notes case, in the shapes prose takes.
check "notes: rm -rf ~/ at a line start"     allow $'cat >> notes.md <<\'EOF\'\nrm -rf ~/\nEOF'
check "notes: in backticks"                  allow $'cat >> notes.md <<\'EOF\'\nNever run `rm -rf ~/`.\nEOF'
check "notes: in a fenced block"             allow $'cat >> notes.md <<\'EOF\'\n```\nrm -rf ~/\n```\nEOF'
check "notes: after sudo"                    allow $'cat >> notes.md <<\'EOF\'\nsudo rm -rf ~/\nEOF'
check "notes: tee -a"                        allow $'tee -a notes.md <<\'EOF\'\nrm -rf ~/\nEOF'
check "notes: a .txt"                        allow $'cat >> notes.txt <<\'EOF\'\nrm -rf ~/\nEOF'
check "notes: after cd /tmp &&"              allow $'cd /tmp && cat >> notes.md <<\'EOF\'\nrm -rf ~/\nEOF'
check "notes: an unquoted <<EOF, no \$"      allow $'cat >> notes.md <<EOF\nrm -rf ~/\nEOF'
check "a commit message"                     allow $'git commit -F - <<\'EOF\'\nfix: never rm -rf ~/\nEOF'
check "a commit message in \$( )"            allow $'git commit -m "$(cat <<\'EOF\'\nfix: never rm -rf ~/\nEOF\n)"'
check "a PR body"                            allow $'gh pr create --title t --body-file - <<\'EOF\'\nNever run rm -rf ~/.\nEOF'
# A body a shell reads, or one written where a shell may read it, stays read.
check "a script, then bash it"               deny  $'cat > run.sh <<\'EOF\'\nrm -rf ~/\nEOF\nbash run.sh'
check "a body piped to bash"                 deny  $'cat <<\'EOF\' | bash\nrm -rf ~/\nEOF'
check "bash reads the body"                  deny  $'bash <<\'EOF\'\nrm -rf ~/\nEOF'
check "tee to notes and a script"            deny  $'tee -a notes.md run.sh <<\'EOF\'\nrm -rf ~/\nEOF'
check "a prose file, then sourced"           deny  $'cat > n.txt <<\'EOF\'\nrm -rf ~/\nEOF\n. ./n.txt'
check "a prose file, then piped to bash"     deny  $'cat > n.txt <<\'EOF\'\nrm -rf ~/\nEOF\ncat n.txt | bash'
check "an unquoted body holding \$( )"       deny  $'cat >> notes.md <<EOF\n$(rm -rf ~/)\nEOF'
check "two bodies, one to a script"          deny  $'cat >> notes.md <<\'A\'\nx\nA\ncat > x.sh <<\'B\'\nrm -rf ~/\nB'
check "a real rm after the notes"            deny  $'cat >> notes.md <<\'EOF\'\nx\nEOF\nrm -rf ~/'
check "notes then git add keeps the body"    deny  $'cat >> notes.md <<\'EOF\'\nrm -rf ~/\nEOF\ngit add notes.md'
# The deny names the way out when the command holds a heredoc.
r=$(printf '%s\n' "$(jq -nc --arg c $'cat >> notes.md <<\'EOF\'\nrm -rf ~/\nEOF\ngit add notes.md' '{tool_input:{command:$c}}')" | bash "$HOOK" 2>/dev/null)
[[ "$r" == *"write the notes in a call of their own"* ]] && { echo "  OK: the deny names the way out"; PASS=$((PASS+1)); } \
  || { echo "  FAIL: the deny names the way out  [$r]"; FAIL=$((FAIL+1)); }
# Mutations: without the strip, the notes go back to a deny; with env-guard's
# interpreter reading, a python body's shell-out would no longer be read.
mutrm() {   # NAME SED LABEL WANT COMMAND
  rm -rf "$TMP/m"; cp -R hooks "$TMP/m"
  sed -E "$2" hooks/rm-guard.sh > "$TMP/m/rm-guard.sh"
  if cmp -s hooks/rm-guard.sh "$TMP/m/rm-guard.sh"; then echo "  FAIL: mutation $1 changed nothing"; FAIL=$((FAIL+1)); return; fi
  HOOK="$TMP/m/rm-guard.sh" check "mutation $1: $3" "$4" "$5"
}
# disk-space.py --apply asks; named only in a notes body, it is text once the body is dropped.
check "disk-space --apply on the command line"  ask   'python3 ~/.claude/disk-space.py prune --apply'
check "disk-space --apply only in notes"        allow $'cat >> notes.md <<\'EOF\'\nrun python3 ~/.claude/disk-space.py prune --apply\nEOF'
mutrm "no recompute" 's/\|\| DS_APPLY=0; \}$/|| :; }/' "disk-space --apply only in notes asks" ask $'cat >> notes.md <<\'EOF\'\nrun python3 ~/.claude/disk-space.py prune --apply\nEOF'
mutrm "no strip" 's/^  CMD=\$\(strip_inert_heredocs "\$CMD"\)$/  :/' "notes at a line start deny" deny $'cat >> notes.md <<\'EOF\'\nrm -rf ~/\nEOF'
mutrm "interp" 's/^  CMD=\$\(strip_inert_heredocs "\$CMD"\)$/  CMD=$(strip_inert_heredocs "$CMD" interp)/' "a python body's subprocess rm -rf / goes unread" allow $'python3 - <<\'EOF\'\nimport subprocess\nsubprocess.run([\'rm\',\'-rf\',\'/\'])\nEOF'
echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit $FAIL
