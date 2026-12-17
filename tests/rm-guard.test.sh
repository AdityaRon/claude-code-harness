#!/usr/bin/env bash
# Tests for rm-guard.sh
set -u
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
export CLAUDE_AUDIT_LOG="$TMP/audit.log"
HOOK="$PWD/hooks/rm-guard.sh"
export HOME="$TMP/home" TMPDIR="$TMP/t"
S="$HOME/.claude/jobs/abcd1234/tmp"
mkdir -p "$S" "$TMPDIR"
PASS=0; FAIL=0

check() {
  local label="$1" expect="$2" cmd="$3" cwd="${4:-$TMP}" mode="${MODE:-auto}" got out rc
  out=$(jq -nc --arg c "$cmd" --arg d "$cwd" --arg m "$mode" '{tool_name:"Bash",tool_input:{command:$c},cwd:$d,permission_mode:$m}' \
    | bash "$HOOK" 2>/dev/null); rc=$?
  got=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // "allow"' 2>/dev/null)
  [[ -z "$got" ]] && got=allow
  [[ $rc -ne 0 ]] && got="exit $rc"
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
check "a variable holding home"   deny 'D=~; rm -rf "$D"'
check "cd / && rm -rf usr"        deny 'cd / && rm -rf usr'
check "rm -rf usr, from /"        deny 'rm -rf usr' /

echo ""
echo "=== a folder near the top of home, or in ~/.claude, asks ==="
check "one level down"             ask 'rm -rf ~/Documents'
check "two levels, a trailing /"   ask 'rm -rf ~/code/repo/'
check "\$HOME, quoted"             ask 'rm -rf "$HOME/x"'
check "\${HOME}/x/y"               ask 'rm -rf ${HOME}/x/y'
check "the whole path"             ask "rm -rf $HOME/code/repo"
check "a glob two levels down"     ask 'rm -rf ~/code/*'
check "rm -r, no -f"               ask 'rm -r ~/projects'
check "--recursive --force"        ask 'rm --recursive --force ~/projects'
check "the second target"          ask 'rm -rf /tmp/a ~/projects'
check "cd, then relative"          ask 'cd ~/code && rm -rf repo'
check "cd dir, cd dir, ./x"        ask 'cd ~ && cd code && rm -rf ./repo'
check "a bare cd goes home"        ask 'cd; rm -rf projects'
check "relative, from home"        ask 'rm -rf projects' "$HOME"
check "relative, one folder down"  ask 'rm -rf build' "$HOME/Desktop"
check "a variable the command sets" ask 'D=~/code; rm -rf "$D/repo"'
check "in a { } group"             ask '{ rm -rf ~/x; }'
check "in a subshell"              ask '(rm -rf ~/x)'
check "~/.claude/skills"           ask 'rm -rf ~/.claude/skills'
check "deep in ~/.claude"          ask 'rm -rf ~/.claude/projects/a/b/c'
check "a job's folder itself"      ask 'rm -rf ~/.claude/jobs/ffffffff'
check "the worktrees folder"       ask 'rm -rf ~/.claude/worktrees'
r=$(jq -nc --arg c 'rm -rf ~/code/repo; rm -rf ~/x' '{tool_name:"Bash",tool_input:{command:$c},cwd:"/"}' | bash "$HOOK" 2>/dev/null)
[[ "$r" == *"This removes $HOME/code/repo and everything in it."* ]] && { echo "  OK: the ask names the first folder"; PASS=$((PASS+1)); } \
  || { echo "  FAIL: the ask names the first folder  [$r]"; FAIL=$((FAIL+1)); }

echo ""
echo "=== a deny later in the command, or in a script's later shell-out, beats the ask ==="
check "~/x, then ~"                deny 'rm -rf ~/x; rm -rf ~'
check "~/x beside ~"               deny 'rm -rf ~/x ~'
check "a script's ~/x, then ~"     deny $'python3 -c "import os; os.system(\'rm -rf ~/x\')"; rm -rf ~'
check "a script's ~/x, then its ~" deny $'python3 - <<\'EOF\'\nimport os\nos.system("rm -rf ~/x")\nos.system("rm -rf ~")\nEOF'
check "joined lines ask, then ~"   deny $'rm -rf \\\n~/x; rm -rf ~'
check "the ask, then disk-space"   ask  'rm -rf ~/x; python3 ~/.claude/disk-space.py prune --apply x'

echo ""
echo "=== any other rm -rf is left to Claude Code ==="
check "relative, in a repo"        allow 'rm -rf build' "$HOME/code/repo"
check "three levels down"          allow 'rm -rf ~/code/repo/build'
check "outside home"               allow 'rm -rf /opt/x /tmp/y'
check "a sibling of home"          allow "rm -rf ${HOME}x/y"
check "inside a job's folder"      allow 'rm -rf ~/.claude/jobs/ffffffff/tmp/x'
check "a worktree"                 allow 'rm -rf ~/.claude/worktrees/x'
check "\$CLAUDE_JOB_DIR/tmp/x"     allow 'rm -rf "$CLAUDE_JOB_DIR/tmp/x"'
check "a variable set elsewhere"   allow 'rm -rf "$X/y"' "$HOME"
check "a .. in the path"           allow 'rm -rf ~/.claude/../x'
check "cd .. then relative"        allow 'cd .. && rm -rf x' "$HOME"
check "cd - then relative"         allow 'cd - && rm -rf x' "$HOME"
# A value a substitution cut is unknown: not empty (the cwd), not /tmp, not home.
check "D=\$(newdir)"            allow 'D=$(newdir); rm -rf "$D"' "$HOME/Desktop"
check "D=\"\$(newdir)\""        allow 'D="$(newdir)"; ls; rm -rf "$D"' "$HOME/Desktop"
check "D=\`newdir\`"            allow 'D=`newdir`; rm -rf "$D"' "$HOME/Desktop"
check "a file in a newdir"      allow 'D=$(newdir); rm -rf "$D/x"' "$HOME/Desktop"
check "/tmp/\$(uuidgen)"           allow 'D=/tmp/$(uuidgen); rm -rf "$D"'
check "\$HOME/\$(basename x)"      allow 'D="$HOME/$(basename x)"; rm -rf "$D"'
check "home, then a substitution"  allow 'D=~; D=$(newdir); rm -rf "$D"' "$HOME/Desktop"
check "an empty value"             allow 'D=; rm -rf "$D"' "$HOME/Desktop"
check "HOME set by the command"    allow 'HOME=/srv/h; rm -rf "$HOME/x"'
check "no target: xargs"           allow 'find . -name "*.o" | xargs rm -rf' "$HOME"
check "cd elsewhere, then relative" allow 'cd /tmp && rm -rf x' "$HOME"
check "cd to a variable, relative" allow 'cd "$X" && rm -rf x' "$HOME"
# A cd inside ( ) does not outlast it: with one present, a relative target is unknown.
check "(cd ~) then relative"       allow '(cd ~ && ls); rm -rf x' "/"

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
echo "=== outside auto mode the rest asks: no classifier, and an inline script runs on Bash(python3:*) ==="
for MODE in default acceptEdits bypassPermissions; do
  check "$MODE: relative, in a repo"          ask 'rm -rf build' "$HOME/code/repo"
  check "$MODE: a variable set elsewhere"     ask 'rm -rf "$X/y"' "$HOME"
  check "$MODE: no target: xargs"             ask 'find . -name "*.o" | xargs rm -rf' "$HOME"
  check "$MODE: an inline script, relative"   ask $'python3 -c "import os; os.chdir(os.path.expanduser(\'~\')); os.system(\'rm -rf Documents\')"' /opt/w
  check "$MODE: a glob over worktrees"        ask 'rm -rf ~/.claude/worktrees/*'
  check "$MODE: \$PWD"                         ask 'rm -rf "$PWD"' "$HOME"
  check "$MODE: still denies home"            deny 'rm -rf ~'
  check "$MODE: an ask, then home: deny"      deny 'rm -rf build; rm -rf ~' "$HOME/code/repo"
  check "$MODE: not recursive"                allow 'rm -f ~/notes.txt'
done
unset MODE
r=$(jq -nc '{tool_name:"Bash",tool_input:{command:"rm -rf ~/x; rm -rf /opt/y"},cwd:"/",permission_mode:"default"}' | bash "$HOOK" 2>/dev/null)
[[ "$r" == *"This removes $HOME/x and everything in it."* ]] && { echo "  OK: a near-home ask's reason comes first"; PASS=$((PASS+1)); } \
  || { echo "  FAIL: a near-home ask's reason comes first  [$r]"; FAIL=$((FAIL+1)); }
check "auto: every dotfile in home"         deny 'rm -rf ~/.*'
check "auto: .* from home"                  deny 'rm -rf .*' "$HOME"
check "auto: cd ~, then .*"                 deny 'cd ~ && rm -rf .*'
check "auto: D=~, then \$D/.*"              deny 'D=~; rm -rf "$D"/.*'
check "auto: home's path, then /.*"         deny "rm -rf $HOME/.*"
check "auto: .* one folder down asks"       ask 'rm -rf .*' "$HOME/code"

echo ""
echo "=== not a recursive remove: untouched ==="
check "rm -f file"                 allow 'rm -f ~/notes.txt'
check "git rm -rf --cached"        allow 'git rm -rf --cached vendor'
check "grep for the text"          allow 'grep -rn "rm -rf" docs/'
check "echo the text"              allow "echo 'rm -rf /'"
check "quoted ; in a commit msg"   allow "git commit -m 'drop rm -rf; use the guard'"

echo ""
echo "=== An inline script: its shell-outs run, its text does not ==="
check "os.system, rm -rf ~/x"                ask   $'python3 -c "import os; os.system(\'rm -rf ~/x\')"'
check "a subprocess list, rm -rf /"          deny  $'python3 - <<\'EOF\'\nimport subprocess\nsubprocess.run([\'rm\',\'-rf\',\'/\'])\nEOF'
check "node execSync, rm -rf src"            allow $'node -e "require(\'child_process\').execSync(\'rm -rf src\')"'
check "printed into sh"                      deny  $'python3 -c "print(\'rm -rf ~\')" | sh'
check "a heredoc string names rm -rf ~"      allow $'python3 - <<\'EOF\'\nprint("do not run rm -rf ~ here")\nEOF'
check "rm -f of one file, not recursive"     allow $'python3 -c "import os; os.system(\'rm -f notes.tmp\')"'
check "a script appends a note naming rm -rf" allow $'python3 - <<\'EOF\'\np = \'notes.md\'\ns = open(p).read() + \'- `rm -rf "$(pwd)"` now asks\\n\'\nopen(p, \'w\').write(s)\nEOF'

echo ""
echo "=== a \"\$( )\" or heredoc body's \$( ) keeps its ) on the target ==="
# `*)` and `.)` were no catastrophic target, and in scratch they ran.
check "* in \"\$( )\", from scratch"          deny  'echo "$(rm -rf *)"' "$S"
check ". in a body's \$( ), from scratch"     deny  $'cat <<EOF > /dev/null\n$(rm -rf .)\nEOF' "$S"
check "a folder in home, in \"\$( )\""        ask   'echo "$(rm -rf build)"' "$HOME"
check "a job's folder in \"\$( )\""           allow 'echo "$(rm -rf build)"' "$S"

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
