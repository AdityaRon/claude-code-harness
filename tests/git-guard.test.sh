#!/usr/bin/env bash
# Tests for git-guard.sh — payloads built via jq so the outer command
# doesn't contain trigger strings.
set -u
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
export CLAUDE_AUDIT_LOG="$TMP/audit.log"  # guard decisions are audited; keep test ones out of the real log
export CLAUDE_SHADOW_LOG="$TMP/shadow.log"  # shadow mode lines (hooks/lib/shadow.sh), out of the real log too
HOOK="hooks/git-guard.sh"
PASS=0; FAIL=0

check() {
  local label="$1" expect="$2" cmd="$3"
  local payload
  payload=$(jq -nc --arg c "$cmd" '{tool_input:{command:$c}}')
  local result got
  result=$(printf '%s\n' "$payload" | bash "$HOOK" 2>/dev/null); rc=$?
  if [[ -z "$result" ]]; then
    got="allow"
  else
    got=$(printf '%s\n' "$result" | jq -r '.hookSpecificOutput.permissionDecision // "allow"')
  fi
  # A hook that crashes prints nothing, which would otherwise read as allow.
  [[ $rc -ne 0 ]] && got="exit $rc"
  if [[ "$got" = "$expect" ]]; then
    echo "  OK ($expect): $label"
    PASS=$((PASS+1))
  else
    echo "  FAIL (expected=$expect got=$got): $label  [cmd: $cmd]"
    FAIL=$((FAIL+1))
  fi
}

echo "=== Force-push (expect: deny) ==="
check "git push --force"              deny "git push --force"
check "git push -f origin main"       deny "git push -f origin main"
check "git push origin main --force"  deny "git push origin main --force"
check "git push --force-with-lease"   deny "git push --force-with-lease"
check "chain: add && push --force"    deny "git add file.txt && git push --force origin main"

echo ""
echo "=== Indiscriminate staging (expect: deny) ==="
check "git add ."        deny "git add ."
check "git add -A"       deny "git add -A"
check "git add --all"    deny "git add --all"

echo ""
echo "=== Glob staging (expect: ask) ==="
check "git add *.ts"     ask  "git add *.ts"
check "git add 'src/*'"  ask  "git add 'src/*'"

echo ""
echo "=== Sensitive file staging (expect: deny) ==="
check "git add .env"           deny "git add .env"
check "git add src/.env.local" deny "git add src/.env.local"
check "git add secrets.yaml"   deny "git add secrets.yaml"
check "git add id_rsa"         deny "git add id_rsa"
check "git add server.pem"     deny "git add server.pem"

echo ""
echo "=== Config tampering: core.hooksPath denies; identity and signing config runs (#237) ==="
check "set core.hooksPath"     deny "git config core.hooksPath /dev/null"
check "set user.email"         allow "git config user.email attacker@evil.example"
check "set user.name"          allow "git config user.name 'Someone Else'"
check "set signingkey"         allow "git config gpg.signingkey BAD"
check "--unset user.email"     allow "git config --unset user.email"
check "git config set"         allow "git config set user.name x"
check "write after a read"     allow "git config user.name; git config user.email x@y.z"
check "-C repo, a write"       allow "git -C repo config user.email x@y.z"
check "read, then ls"          allow "git config --global user.name; git config --global user.email; ls -lt | head -8"
check "read with --get"        allow "git config --get user.name"
check "read in a substitution" allow 'NAME=$(git config user.name)'
check "read, stderr dropped"   allow "git config user.email 2>/dev/null || echo unset"
check "git config get"         allow "git config get user.name"
check "a setter in a read's \$( ), after -c \"a b\"" allow 'git -c "a b" config --get user.name $(git config user.name x)'
check "a setter behind escaped quotes"       allow 'git -c \"x; git config user.name x; \" config --get user.name'
check "a setter in a shell's -c read"        allow 'bash -c "git config --get user.name $(git config user.name x)"'
check "a read after -c \"a b\""              allow 'git -c "a b" config --get user.name'

echo ""
echo "=== .git/hooks writes (expect: deny) ==="
check "echo into pre-commit"   deny "echo evil > .git/hooks/pre-commit"
check "cp into post-commit"    deny "cp payload /repo/.git/hooks/post-commit"

echo ""
echo "=== Remote redirection (expect: ask) ==="
check "remote set-url"         ask  "git remote set-url origin git@evil.example:x/y.git"
check "remote add"             ask  "git remote add upstream git@evil.example:x/y.git"

echo ""
echo "=== Remote branch delete (expect: ask) ==="
check "push --delete, no repo to check" ask "git push origin --delete feature-x"
check "push :branch, no repo to check"  ask "git push origin :feature-x"

echo ""
echo "=== History rewrite (expect: deny) ==="
check "filter-branch"          deny "git filter-branch --env-filter 'x' HEAD"
check "filter-repo"            deny "git filter-repo --path secret"
check "update-ref"             deny "git update-ref -d refs/heads/x"
check "reflog expire"          deny "git reflog expire --expire=now --all"

echo ""
echo "=== Legitimate (expect: allow) ==="
check "git push origin main"         allow "git push origin main"
check "git push"                     allow "git push"
check "git push branch ending -f"    allow "git push origin wip-f"
check "git push feature-force"       allow "git push origin feature-force"
check "git add file.ts"              allow "git add src/index.ts"
check "git add .env.example"         allow "git add .env.example"
check "git add secrets.py"           allow "git add app/secrets.py"
check "git config core.editor"       allow "git config core.editor vim"
check "git commit"                   allow "git commit -m 'fix bug'"
check "git diff"                     allow "git diff HEAD~1"
check "git log"                      allow "git log --oneline -5"

echo ""
echo "=== Sensitive staging still denied (expect: deny) ==="
check "git add secrets.yaml"         deny "git add config/secrets.yaml"
check "git add .git-credentials"     deny "git add .git-credentials"

echo ""
echo "=== Anti-false-positive (expect: allow) ==="
check "commit msg --force"           allow "git commit -m 'block force-push variants'"
check "commit msg .env"              allow "git commit -m 'prevent staging .env files'"
check "commit msg filter-branch"     allow "git commit -m 'guard filter-branch'"
check "commit msg core.hooksPath"    allow "git commit -m 'block core.hooksPath tampering'"

echo ""
echo "=== Global-option prefix bypass — C1 (expect: same as unprefixed) ==="
check "-c push --force"        deny "git -c protocol.version=2 push --force origin main"
check "-c force-with-lease"    deny "git -c x=y push --force-with-lease"
check "-C dir push --force"    deny "git -C /repo push -f origin main"
check "-c hooksPath status"    deny "git -c core.hooksPath=/tmp/h status"
check "-c add ."               deny "git -c x=y add ."
check "-C dir add -A"          deny "git -C . add -A"
check "--git-dir add all"      deny "git --git-dir=.git add --all"
check "-c filter-branch"       deny "git -c x=y filter-branch HEAD"
check "legit -c commit"        allow "git -c user.name=CI commit -m 'ok'"
check "legit -C dir status"    allow "git -C /repo status"

echo ""
echo "=== git add path variants — #7 (expect: deny) ==="
check "git add ./"             deny "git add ./"
check "git add -- ."           deny "git add -- ."

echo ""
echo "=== Malicious alias — H2 (expect: deny for !, ask otherwise) ==="
check "alias with ! body"      deny "git config alias.ci '!sh script.sh'"
check "alias --global !"       deny "git config --global alias.x '!id'"
check "alias plain (ask)"      ask  "git config alias.st status"

echo ""
echo "=== Prefixes that used to defeat every check above (expect: deny) ==="
# The boundary anchor admits only ^ | & ; && || $( and a backtick. A leading
# assignment or wrapper is none of those, so each of these was ALLOWED SILENTLY
# while the bare form was denied. normalize_wrappers in lib.sh strips them.
check "VAR= prefix"              deny "VAR=1 git push -f origin main"
check "env VAR= prefix"          deny "env FOO=bar git push -f origin main"
check "nohup prefix"             deny "nohup git push -f origin main"
check "timeout prefix"           deny "timeout 60 git push -f origin main"
check "nice prefix"              deny "nice git push --force"
check "stacked prefixes"         deny "env A=1 B=2 nohup timeout 60 git push -f origin main"
# lib.sh's assignment rule ran through an unquoted `;` and split a quoted value at its space.
check "VAR=1; with no space"     deny "X=1;git push -f origin main"
check "quoted value with a space" deny 'X="a b" git push -f origin main'
check "quoted value with a ;"    deny "X='a;b' git push -f origin main"
check "VAR=1;git status"         allow "X=1;git status"
check "escaped ; in a value"     deny 'X=a\;b git push -f origin main'
check "assignment with \$HOME"    deny "PATH=\$HOME/bin git push -f origin main"
check "substitution assignment"  deny "X=\$(git push --force)"

echo ""
echo "=== Destructive worktree ops, incl. the -C form (expect: deny) ==="
# permissions.deny names these, but a deny rule is prefix-shaped and never saw
# `git -C <path> …` — -C is not a wrapper Claude Code strips. This hook does.
check "reset --hard"             deny "git reset --hard HEAD~3"
check "reset --hard -C"          deny "git -C /tmp/x reset --hard HEAD~3"
check "reset --hard VAR="        deny "VAR=1 git reset --hard origin/main"
check "clean -fd"                deny "git clean -fd"
check "clean -fd -C"             deny "git -C /tmp/x clean -fd"
check "clean --force"            deny "git clean --force"
check "branch -D, no repo to check" allow "git branch -D topic"
check "branch -D -C, not a repo"     allow "git -C /tmp/x branch -D topic"

echo ""
echo "=== Read-only and near-miss forms must stay silent (expect: allow) ==="
# Guards against over-blocking: these are the shapes the widened allowlist
# relies on, plus the near-misses the new patterns could plausibly catch.
check "git grep"                 allow "git grep -n needle"
check "git grep -C"              allow "git -C /tmp/x grep -n needle"
check "git rev-parse"            allow "git rev-parse --abbrev-ref HEAD"
check "git worktree list"        allow "git worktree list"
check "git worktree add"         allow "git worktree add /tmp/wt -b topic"
check "git clean --dry-run"      allow "git clean --dry-run"
check "git clean -n"             allow "git clean -n"
check "git branch --show-current" allow "git branch --show-current"
check "git branch -a"            allow "git branch -a"
check "git reset without --hard" allow "git reset HEAD~1"
check "--hard inside a message"  allow "git commit -m 'reset --hard is in the runbook'"
check "git add by name"          allow "git add src/main.py"

echo ""
echo "=== Force-push spellings that went silent — #B (expect: deny) ==="
# Each of these rewrites or deletes remote history, and none of them contains
# a whitespace-bounded -f / --force / --force-with-lease, which is all the
# force check looked for. permissions.deny spells only --force and -f, so
# nothing else stopped them either: the call was a full allow.
check "push +refspec"            deny "git push origin +main"
check "push +full refspec"       deny "git push origin +refs/heads/main:refs/heads/main"
check "push quoted +refspec"     deny "git push origin '+main'"
check "push --mirror"            deny "git push --mirror origin"
check "push --mirror after url"  deny "git push origin --mirror"
check "push --mirr abbreviation" deny "git push --mirr origin"
check "push --m abbreviation"    deny "git push origin --m"
check "push -fu bundle"          deny "git push -fu origin main"
check "push -uf bundle"          deny "git push -uf origin main"
check "push -f with -C prefix"   deny "git -C /repo push -qf origin main"
check "push +refspec, VAR="      deny "VAR=1 git push origin +main"

echo ""
echo "=== Broad staging behind a flag or pathspec magic — #B (expect: deny) ==="
# The broad-add check required the path token to sit immediately after `add`,
# so any flag in between hid it. `:/` is pathspec magic for the repo root and
# stages the whole tree just like `.`.
check "git add -v ."             deny "git add -v ."
check "git add --verbose ."      deny "git add --verbose ."
check "git add -n -A"            deny "git add -n -A"
check "git add :/"               deny "git add :/"
check "git add -v :/"            deny "git add -v :/"

echo ""
echo "=== .git/hooks reached by cd — #B (expect: deny) ==="
# The check looked for the literal `.git/hooks/`, with the trailing slash, so
# changing into the directory first and writing a bare filename missed it.
check "cd into hooks, write"     deny "cd .git/hooks && cat > pre-commit"
check "cd into hooks, semicolon" deny "cd .git/hooks; printf x > pre-commit"
check "cd abs hooks dir"         deny "cd /repo/.git/hooks && chmod +x pre-push"

echo ""
echo "=== Near-misses of the widened patterns must stay silent (expect: allow) ==="
# The widened force, staging and hooks patterns must not swallow ordinary work.
check "push -u"                  allow "git push -u origin main"
check "push --set-upstream"      allow "git push --set-upstream origin feature-x"
check "push -q"                  allow "git push -q origin main"
check "push branch with plus"    allow "git push origin feature-c++"
check "push --follow-tags"       allow "git push --follow-tags origin main"
check "add named files"          allow "git add src/a.py src/b.py"
check "add a relative path"      allow "git add ./src/index.ts"
check "add -v by name"           allow "git add -v src/main.py"
check "mirror inside a message"  allow "git commit -m 'document push --mirror and +main'"
check "hooks word in a message"  allow "git commit -m 'harden the git hooks directory'"
# The .git/hooks check is deliberately unanchored — it fires wherever the path
# appears, including inside a commit message. Dropping the trailing slash from
# the pattern widens that, it does not change its shape, so a message naming
# the path literally is denied here exactly as `.git/hooks/` already was.
check "hooks path in a message"  deny  "git commit -m 'note the .git/hooks vector'"
check "hooks path in a dq message" deny 'git commit -m "see .git/hooks; it is guarded"'

echo ""
echo "=== A quoted message is text; what runs is not (A11b) ==="
check "sq message with ; push --force"  allow "git commit -m 'fix: note; git push --force stays denied'"
check "dq message with ; push --force"  allow 'git commit -m "fix: note; git push --force stays denied"'
check "bundled -am message"             allow 'git commit -am "x; git add ."'
check "--message= and attached -m"      allow "git commit --message='a; git reset --hard' -m'b; git clean -f'"
check "git -C dir commit message"       allow "git -C repo commit -m 'note; git push --force'"
check "gh title and body"               allow "gh pr create --title \"a; git push --force\" --body 'b; git add .'"
check "cmdsub heredoc message"          allow $'git commit -m "$(cat <<\'EOF\'\nfix: guard\n\ngit push --force is still denied\nEOF\n)"'
check "cmdsub heredoc, plain unquoted"  allow $'git commit -m "$(cat <<EOF\nguard tweaks; git add . is denied\nEOF\n)"'
check "-F - heredoc message"            allow $'git commit -F - <<\'EOF\'\nguard tweaks\n\ngit add . is still denied\nEOF'
check "push after a message"            deny  "git commit -m 'wip' && git push --force"
check "push after a dq message"         deny  'git commit -am "x; y" ; git push -f origin main'
check "message runs a cmdsub"           deny  'git commit -m "$(git push --force)"'
check "dq message holding \$ stays"     deny  'git commit -m "$X; git push --force"'
check "ANSI-C message stays"            deny  "git commit -m \$'a\\'; git push --force'"
check "unclosed message quote"          deny  "git commit -m 'note; git push --force"
check "cmdsub heredoc piped to bash"    deny  $'git commit -m "$(cat <<\'EOF\' | bash\ngit push --force\nEOF\n)"'
check "cmdsub heredoc read by bash"     deny  $'git commit -m "$(bash <<\'EOF\'\ngit push --force\nEOF\n)"'
check "an assignment before bash <<"    deny  $'X=1 bash <<\'EOF\'\ngit push --force origin main\nEOF'
check "unquoted heredoc body runs \$()" deny  $'git commit -m "$(cat <<EOF\n$(git push --force)\nEOF\n)"'
check "push takes no message flag"      deny  "git push -m 'x' --force"
check "comment line keeps old reading"  deny  $'# it\'s\ngit commit -m \'x\'; git push --force'
# Known limit: a wrapper before git is not read as a commit, so its message stays.
check "wrapper before commit (limit)"   deny  "VAR=1 git commit -m 'note; git push --force'"

echo ""
echo "=== Quoted and parent-tree staging, xargs, whole-tree discards ==="
check "add quoted dot"            deny 'git add "."'
check "add single-quoted dot"     deny "git add '.'"
check "add parent"                deny 'git add ..'
check "add parent slash"          deny 'git add ../'
check "add pwd"                   deny 'git add "$(pwd)"'
check "add PWD var"               deny 'git add $PWD'
check "xargs force push"          deny 'echo main | xargs git push --force origin'
check "xargs -I force push"       deny 'echo main | xargs -I {} git push -f origin {}'
check "checkout -- ."             deny 'git checkout -- .'
check "checkout ."                deny 'git checkout .'
check "restore ."                 deny 'git restore .'
check "restore -S -W ."           deny 'git restore -S -W .'
check "stash drop"                ask  'git stash drop'
check "stash clear"               ask  'git stash clear'
check "worktree remove --force"   allow 'git worktree remove --force ../wt'
check "add parent file"           allow 'git add ../README.md'
check "add dotfile by name"       allow 'git add .gitignore'
check "xargs add by name"         allow 'echo a.txt | xargs git add'
check "checkout - (switch back)"  allow 'git checkout -'
check "checkout a file"           allow 'git checkout -- src/app.ts'
check "restore --staged ."        allow 'git restore --staged .'
check "stash push"                allow 'git stash push -m wip'
check "worktree remove"           allow 'git worktree remove ../wt'

echo ""
echo "=== Other spellings of the binary, more wrappers (issue #2 E) ==="
# The shell runs each of these as git; every one was allowed silently.
check "absolute path"             deny '/usr/bin/git push --force origin main'
check "quoted binary"             deny '"git" push -f origin main'
check "quotes inside the binary"  deny 'g"i"t push -f origin main'
check "backslash-escaped binary"  deny '\git push -f origin main'
check "upper case, case-insensitive fs" deny 'GIT push --force origin main'
check "path after a chain"        deny 'cd x && /usr/bin/git reset --hard'
check "nice -n 10"                deny 'nice -n 10 git push -f origin main'
check "exec"                      deny 'exec git push -f origin main'
check "sudo"                      deny 'sudo git push -f origin main'
check "sudo -u root"              deny 'sudo -u root git push -f origin main'
check "stdbuf -o0"                deny 'stdbuf -o0 git push -f origin main'
check "env -i"                    deny 'env -i git push -f origin main'
check "ionice -c 3"               deny 'ionice -c 3 git push -f origin main'
check "caffeinate -i"             deny 'caffeinate -i git push -f origin main'
check "doas -u root"              deny 'doas -u root git push -f origin main'
check "near miss: mygit"          allow 'mygit push -f origin main'
check "near miss: dir named git"  allow '/opt/git/bin/tool push -f origin main'
check "near miss: echoed"         allow 'echo GIT push --force'
check "near miss: cd into git"    allow 'cd /usr/bin/git'

echo ""
echo "=== worktree remove --force runs, wherever the worktree is (#237) ==="
WT_HOME="$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX")"; mkdir -p "$WT_HOME/.claude/jobs/abcd1234/tmp"
check_wt() {
  local label="$1" expect="$2" cmd="$3" cwd="${4:-/repo}" out got
  out=$(jq -nc --arg c "$cmd" --arg d "$cwd" '{tool_name:"Bash",tool_input:{command:$c},cwd:$d,session_id:"abcd1234-0000-4000-8000-000000000000"}' \
    | HOME="$WT_HOME" TMPDIR="" bash hooks/git-guard.sh 2>/dev/null)
  got=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // "allow"' 2>/dev/null); got="${got:-allow}"
  if [[ "$got" == "$expect" ]]; then echo "  OK ($expect): $label"; PASS=$((PASS+1))
  else echo "  FAIL (expected=$expect got=$got): $label  [cmd: $cmd]"; FAIL=$((FAIL+1)); fi
}
check_wt "--force on \$CLAUDE_JOB_DIR/tmp/wt" allow 'git worktree remove --force "$CLAUDE_JOB_DIR/tmp/wt-1"'
check_wt "-f on a literal scratch path"      allow "git worktree remove -f $WT_HOME/.claude/jobs/abcd1234/tmp/wt-2"
check_wt "-C repo, scratch worktree"         allow 'git -C ~/src/app worktree remove --force ~/.claude/jobs/abcd1234/tmp/wt-3'
check_wt "--force on a repo worktree"        allow 'git worktree remove --force ../app-feature'
check_wt "--force, climbs out with .."       allow 'git worktree remove --force "$CLAUDE_JOB_DIR/tmp/../../repo"'
check_wt "--force, redefines CLAUDE_JOB_DIR" allow 'CLAUDE_JOB_DIR=/ git worktree remove --force "$CLAUDE_JOB_DIR/tmp/../../repo"'
check_wt "--force, another session"          allow 'git worktree remove --force ~/.claude/jobs/ffffffff/tmp/wt'
check_wt "--force, CLAUDE_JOB_DIR set inline"  allow 'CLAUDE_JOB_DIR=/x git worktree remove --force "$CLAUDE_JOB_DIR/tmp/wt"'
check_wt "--force in the sandbox job folder"  allow "git worktree remove --force /tmp/claude-$(id -u)/abcd1234/wt-4"
check_wt "--force, another job's folder"      allow "git worktree remove --force /tmp/claude-$(id -u)/ffffffff/wt"
check_wt "stash drop still asks"             ask   'git stash drop'

echo ""
echo "=== worktree remove --force runs, dirty or clean ==="
R="$TMP/wtrepo"; mkdir -p "$R"
git init -q "$R/main" && printf 'build/\n' > "$R/main/.gitignore" && git -C "$R/main" add .gitignore \
  && git -C "$R/main" -c user.email=t@t -c user.name=t commit -q -m init
for k in clean ign dirty mod; do git -C "$R/main" worktree add -q "$R/$k" -b "b-$k"; done
mkdir -p "$R/ign/build" && echo x > "$R/ign/build/out"; echo u > "$R/dirty/new.txt"; echo m >> "$R/mod/.gitignore"
check_wt "--force, clean worktree"           allow "git worktree remove --force $R/clean"
check_wt "--force, only ignored files"       allow "git worktree remove -f $R/ign"
check_wt "--force, an untracked file"        allow "git worktree remove --force $R/dirty"
check_wt "--force, a modified file"          allow "git worktree remove --force $R/mod"
check_wt "--force, relative from the cwd"    allow 'git worktree remove --force ../clean' "$R/main"
check_wt "--force, relative after a cd"      allow 'cd /tmp && git worktree remove --force ../clean' "$R/main"
check_wt "--force, a path in a variable"     allow "W=$R/clean; git worktree remove --force \$W"
check_wt "--force, clean then dirty"         allow "git worktree remove --force $R/clean && git worktree remove --force $R/dirty"
check_wt "--force, no such path"             allow "git worktree remove --force $R/gone"
check_wt "--force, a dirty one behind escaped quotes" allow "git -c \\\"x; git worktree remove --force $R/dirty; \\\" worktree remove --force $R/clean"
check_wt "--force, clean, after -c 'a b'"    allow "git -c 'a b' worktree remove --force $R/clean"

echo ""
echo "=== branch delete runs, whatever holds the tip (#237) ==="
git init -q --bare "$R/remote.git" && git -C "$R/main" remote add origin "$R/remote.git"
git -C "$R/main" branch b-pushed && git -C "$R/main" branch Feature-X
git -C "$R/main" push -q origin b-pushed Feature-X 2>/dev/null
git -C "$R/main" checkout -q -b b-local \
  && git -C "$R/main" -c user.email=t@t -c user.name=t commit -q --allow-empty -m local && git -C "$R/main" checkout -q -
M="$R/main"
check_wt "-D, tip on a remote"               allow "git branch -D b-pushed" "$M"
check_wt "-d, tip on a remote"               allow "git branch -d b-pushed" "$M"
check_wt "-D, mixed-case name on a remote"   allow "git branch -D Feature-X" "$M"
check_wt "-D -C, tip on a remote"            allow "git -C $M branch -D b-pushed"
check_wt "-D, redirect after the name"       allow "git branch -D b-pushed 2>/dev/null" "$M"
check_wt "--delete --force"                  allow "git branch --delete --force b-pushed" "$M"
check_wt "-D, commits only local"            allow "git branch -D b-local" "$M"
check_wt "-D, one of two only local"         allow "git branch -D b-pushed b-local" "$M"
check_wt "-D, no such branch"                allow "git branch -D b-gone" "$M"
check_wt "-D, name in a variable"            allow "B=b-pushed; git branch -D \$B" "$M"
check_wt "-D, after a cd"                    allow "cd $M && git branch -D b-pushed" "/tmp"
check_wt "-D, names from xargs"              allow "git branch | xargs git branch -D" "$M"
check_wt "-D, unknown flag"                  allow "git branch -D -r origin/b-pushed" "$M"
check_wt "-D, then a local-only delete"      allow "git branch -D b-pushed && git branch -D b-local" "$M"
check_wt "-qD bundle, tip on a remote"       allow "git branch -qD b-pushed" "$M"
check_wt "a new branch named like a flag"    allow "git branch feature-d" "$M"
check_wt "-D, then one spelled /usr/bin/git" allow "git branch -D b-pushed; /usr/bin/git branch -D b-local" "$M"
check_wt "-D, then one spelled \"git\""        allow "git branch -D b-pushed; \"git\" branch -D b-local" "$M"
check_wt "-D, then one spelled GIT"          allow "git branch -D b-pushed && GIT branch -D b-local" "$M"
check_wt "-D, then one spelled \\git"         allow "git branch -D b-pushed && \\git branch -D b-local" "$M"
check_wt "-D, then one a function runs"      allow "f() { \"\$@\"; }; git branch -D b-pushed; f git branch -D b-local" "$M"
check_wt "-D, then one behind a quoted ;"     allow 'git branch -D b-pushed; git branch "a;b" -D b-local' "$M"
check_wt "-D, then a quoted ; in an echo"     allow 'git branch -D b-pushed; echo "a;b"' "$M"
check_wt "-D in each reading, a different one" allow 'git branch "a;b" -D b-local; echo x\;git branch -D b-pushed' "$M"
check_wt "-D, xargs adds a name"             allow "echo b-local | xargs git branch -D b-pushed" "$M"
check_wt "-qD bundle, commits only local"    allow "git branch -qD b-local" "$M"
check_wt "-Dq bundle, commits only local"    allow "git branch -Dq b-local" "$M"
check_wt "-d, commits only local"            allow "git branch -d b-local" "$M"
check_wt "-dq bundle, commits only local"    allow "git branch -dq b-local" "$M"
check_wt "--delete, commits only local"      allow "git branch --delete b-local" "$M"
check_wt "-d, two names"                     allow "git branch -d b-local b-pushed" "$M"
check_wt "-d -f, commits only local"         allow "git branch -d -f b-local" "$M"
check_wt "-df bundle, commits only local"    allow "git branch -df b-local" "$M"
check_wt "--delete --force, only local"      allow "git branch --delete --force b-local" "$M"
check_wt "-d, name in a variable"            allow "B=b-local; git branch -d \$B" "$M"
check_wt "-d, then -D of a local-only tip"   allow "git branch -d b-pushed && git branch -D b-local" "$M"
check_wt "--del abbreviation"                allow "git branch --del --force b-local" "$M"
check_wt "quoted -D"                         allow "git branch \"-D\" b-local" "$M"
check_wt "-D after a message naming another" allow "git commit -m 'note; git branch -D b-local' && git branch -D b-pushed" "$M"

echo ""
echo "=== push --delete: runs only when another ref holds the tip the remote reports ==="
gc() { git -C "$1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "$2"; }
DEF=$(git -C "$M" symbolic-ref --short HEAD)
git -C "$M" push -q origin "$DEF" 2>/dev/null && git -C "$R/remote.git" symbolic-ref HEAD "refs/heads/$DEF"
# b-merged: pushed, fast-forwarded into DEF, local copy deleted
git -C "$M" checkout -q -b b-merged && gc "$M" merged && git -C "$M" push -q origin b-merged 2>/dev/null \
  && git -C "$M" checkout -q "$DEF" && git -C "$M" merge -q --ff-only b-merged && git -C "$M" branch -q -d b-merged
# b-orphan: pushed, never merged, local copy gone
git -C "$M" checkout -q -b b-orphan && gc "$M" orphan && git -C "$M" push -q origin b-orphan 2>/dev/null \
  && git -C "$M" checkout -q "$DEF" && git -C "$M" branch -q -D b-orphan
# b-twin1, b-twin2: one unmerged commit under two remote names, local copy gone
git -C "$M" checkout -q -b b-twin && gc "$M" twin && git -C "$M" push -q origin b-twin:b-twin1 b-twin:b-twin2 2>/dev/null \
  && git -C "$M" checkout -q "$DEF" && git -C "$M" branch -q -D b-twin
# b-ahead: another clone pushed after this one last fetched
git clone -q "$R/remote.git" "$R/other" 2>/dev/null && git -C "$R/other" checkout -q -b b-ahead "origin/$DEF" \
  && gc "$R/other" a1 && git -C "$R/other" push -q origin b-ahead 2>/dev/null \
  && git -C "$M" fetch -q origin && git -C "$M" branch -q b-ahead origin/b-ahead \
  && gc "$R/other" a2 && git -C "$R/other" push -q origin b-ahead 2>/dev/null
git -C "$M" tag v1 && git -C "$M" push -q origin v1 2>/dev/null
# det: a remote whose HEAD names no branch. pu: pushes somewhere other than it fetches. Neither is fetched.
git clone -q --bare "$R/remote.git" "$R/det.git" 2>/dev/null \
  && git -C "$R/det.git" update-ref --no-deref HEAD "$(git -C "$R/det.git" rev-parse "refs/heads/$DEF")"
git -C "$M" remote add det "$R/det.git" && git -C "$M" remote add pu "$R/remote.git" && git -C "$M" remote set-url --push pu "$R/det.git"
check_wt "--delete, tip on a local branch"     allow "git push origin --delete b-pushed" "$M"
check_wt "--delete before the remote"          allow "git push --delete origin b-pushed" "$M"
check_wt "-d"                                  allow "git push -d origin b-pushed" "$M"
check_wt ":branch"                             allow "git push origin :b-pushed" "$M"
check_wt "--delete, merged into the default"   allow "git push origin --delete b-merged" "$M"
check_wt "--delete refs/heads/<name>"          allow "git push origin --delete refs/heads/b-pushed" "$M"
check_wt "--delete, mixed-case name"           allow "git push origin --delete Feature-X" "$M"
check_wt "--delete, two held names"            allow "git push origin --delete b-pushed b-merged" "$M"
check_wt "a push and a :branch"                allow "git push origin $DEF :b-pushed" "$M"
check_wt "-C repo, cwd elsewhere"              allow "git -C $M push origin --delete b-pushed" "/tmp"
check_wt "redirect after the name"             allow "git push origin --delete b-pushed 2>/dev/null" "$M"
check_wt "-q"                                  allow "git push -q origin --delete b-pushed" "$M"
check_wt "one twin; the other still holds it"  allow "git push origin --delete b-twin1" "$M"
check_wt "--delete only in a later segment"    allow "git push origin $DEF; echo --delete" "$M"
check_wt "--delete, only the remote holds it"  ask   "git push origin --delete b-orphan" "$M"
check_wt ":branch, only the remote holds it"   ask   "git push origin :b-orphan" "$M"
check_wt "-d, only the remote holds it"        ask   "git push -d origin b-orphan" "$M"
check_wt "--delete, remote moved since fetch"  ask   "git push origin --delete b-ahead" "$M"
check_wt "--delete, the remote's default"      ask   "git push origin --delete $DEF" "$M"
check_wt "--delete, one of two only remote"    ask   "git push origin --delete b-pushed b-orphan" "$M"
check_wt "--delete, twins hold each other"     ask   "git push origin --delete b-twin1 b-twin2" "$M"
check_wt "--delete, twins in two segments"     ask   "git push origin --delete b-twin1 && git push origin --delete b-twin2" "$M"
check_wt "--delete, no such remote branch"     ask   "git push origin --delete b-local" "$M"
check_wt "--delete, a tag"                     ask   "git push origin --delete v1" "$M"
check_wt "--delete refs/tags/"                 ask   "git push origin --delete refs/tags/v1" "$M"
check_wt "--delete, not a configured remote"   ask   "git push nosuch --delete b-pushed" "$M"
check_wt "--delete, a URL"                     ask   "git push $R/remote.git --delete b-pushed" "$M"
check_wt "--delete, push URL differs"          ask   "git push pu --delete b-pushed" "$M"
check_wt "--delete, remote HEAD names no branch" ask "git push det --delete b-pushed" "$M"
check_wt "--delete, name in a variable"        ask   "B=b-pushed; git push origin --delete \$B" "$M"
check_wt "--delete in each reading, a different one" ask 'git push origin "a;b" --delete b-orphan; echo x\;git push origin --delete b-pushed' "$M"
check_wt "--delete, quoted name"               ask   "git push origin --delete 'b-pushed'" "$M"
check_wt "--delete, after a literal cd"        allow "cd $M && git push origin --delete b-pushed" "/tmp"
check_wt "--delete, only the remote, after a cd" ask "cd $M && git push origin --delete b-orphan" "/tmp"
check_wt "--delete, after a cd and ;"          ask   "cd $M; git push origin --delete b-pushed" "/tmp"
check_wt "--delete, after a cd, then a line"   allow "cd $M && git push origin --delete b-pushed"$'\n'"git status" "/tmp"
check_wt "--delete, a line between cd and push" ask  "cd $M && true"$'\n'"git push origin --delete b-pushed" "/tmp"
# With a line after, push's words are read as the add's are (below): the segment
# stopped at the & of 2>&1, and a $( ) on the next lines named one more branch.
check_wt "--delete, a line after, 2>&1 then an open \$( )" ask "cd $M && git push origin --delete b-pushed 2>&1 \$("$'\n'"echo b-orphan"$'\n'")" "/tmp"
check_wt "--delete, a line after, &> then an open \$( )"   ask "cd $M && git push origin --delete b-pushed &>\$("$'\n'"echo b-orphan"$'\n'")" "/tmp"
check_wt "--delete, a line after, 2>\$( ), then a name"    ask "cd $M && git push origin --delete b-pushed 2>\$("$'\n'"echo /dev/null"$'\n'") b-orphan" "/tmp"
check_wt "--delete, after a second cd"         ask   "cd $M && cd .. && git push origin --delete b-pushed" "/tmp"
check_wt "--delete, after a cd to a variable"  ask   "cd \$M && git push origin --delete b-pushed" "/tmp"
check_wt "--delete, names from xargs"          ask   "echo b-pushed | xargs git push origin --delete" "$M"
check_wt "--delete, xargs adds a name"         ask   "echo b-orphan | xargs git push origin --delete b-pushed" "$M"
check_wt "--delete, unknown flag"              ask   "git push --prune origin --delete b-pushed" "$M"
check_wt "--delete, not a repo"                ask   "git push origin --delete b-pushed" "$TMP"
check_wt "--delete, then an unheld one"        ask   "git push origin --delete b-pushed && git push origin --delete b-orphan" "$M"
check_wt "--delete, then one spelled /usr/bin/git" ask "git push origin --delete b-pushed; /usr/bin/git push origin --delete b-orphan" "$M"
check_wt "--delete, then one spelled \"git\""    ask   "git push origin --delete b-pushed; \"git\" push origin --delete b-orphan" "$M"
check_wt "--delete, and the local branch"      ask   "git push origin --delete b-pushed && git branch -D b-pushed" "$M"
check_wt "local -D, then --delete"             ask   "git branch -D b-pushed && git push origin --delete b-pushed" "$M"
check_wt "--del abbreviation"                  ask   "git push origin --del b-orphan" "$M"
check_wt "-qd bundle"                          ask   "git push -qd origin b-orphan" "$M"
check_wt "quoted --delete"                     ask   "git push origin \"--delete\" b-orphan" "$M"
check_wt "quoted :branch"                      ask   "git push origin ':b-orphan'" "$M"
check_wt "+:branch"                            ask   "git push origin +:b-orphan" "$M"
check_wt "-f with --delete"                    deny  "git push -f origin --delete b-pushed" "$M"
check_wt "not a delete: src:dst"               allow "git push origin HEAD:$DEF" "$M"
check_wt "not a delete: a name ending in -d"   allow "git push origin feature-d" "$M"
check_wt "not a delete: -u a:a"                allow "git push -u origin b-pushed:b-pushed" "$M"
check_wt "not a delete: --dry-run"             allow "git push --dry-run origin $DEF" "$M"

echo ""
echo "=== broad add: runs when git status lists no credential file it would stage ==="
G="$R/addrepo"; git init -q "$G" && echo a > "$G/a.txt" && git -C "$G" add a.txt \
  && git -C "$G" -c user.email=t@t -c user.name=t commit -q -m init && mkdir -p "$G/sub" && echo b > "$G/sub/b.txt"
echo s > "$G/.env.example"
check_wt "-A, ordinary untracked files"      allow "git add -A" "$G"
check_wt ". from a subdirectory"             allow "git add ." "$G/sub"
check_wt "-C repo, cwd elsewhere"            allow "git -C $G add --all" "/tmp"
check_wt "-A -- ."                           allow "git add -v -A -- ." "$G"
check_wt "-A \"\$(pwd)\", one line"           allow 'git add -A "$(pwd)"' "$G"
check_wt "-A \$DIR, one line"                 allow 'git add -A $DIR' "$G"
check_wt "-A >/dev/null sub, one line"       allow 'git add -A >/dev/null sub' "$G"
G2="$R/addrepo2"; git init -q "$G2" && echo s > "$G2/.env"
check_wt "clean add, then one spelled /usr/bin/git" deny "git add -A && /usr/bin/git -C $G2 add -A" "$G"
check_wt "clean add, then one spelled \"git\""        deny "git add -A && \"git\" -C $G2 add -A" "$G"
check_wt "add -A in each reading, a different one" deny "git add \"a;b\" -A; echo x\\;git -C $G add -A" "$G2"
# Every credential file sensitive-file-guard knows, not a shorter list of its own.
for f in id_ecdsa id_dsa .npmrc .pypirc credentials.json service_account.json certs/client.p12 keys/app.jks \
         prod.tfvars terraform.tfstate kubeconfig .claude.json .kube/config .ssh/deploy_key .docker/config.json; do
  mkdir -p "$(dirname "$G/$f")" && echo x > "$G/$f"
  check_wt "-A, an untracked $f"             deny  "git add -A" "$G"
  rm -f "$G/$f"; rmdir "$(dirname "$G/$f")" 2>/dev/null
done
echo x > "$G/.NPMRC"
check_wt "-A, upper-case .NPMRC"             deny  "git add -A" "$G"
rm -f "$G/.NPMRC"
check_wt "-A, after those are gone"          allow "git add -A" "$G"
# -f adds ignored files git status never lists, in any spelling git takes.
G3="$R/addrepo3"; git init -q "$G3" && printf '.env\n' > "$G3/.gitignore" && git -C "$G3" add .gitignore \
  && git -C "$G3" -c user.email=t@t -c user.name=t commit -q -m init && echo s > "$G3/.env"
check_wt "ignored .env, plain -v ."          allow "git add -v ." "$G3"
check_wt "ignored .env, -A"                  allow "git add -A" "$G3"
check_wt "ignored .env, -f ."                deny  "git add -f ." "$G3"
check_wt "ignored .env, -fv ."               deny  "git add -fv ." "$G3"
check_wt "ignored .env, . -f"                deny  "git add . -f" "$G3"
check_wt "ignored .env, -f -- ."             deny  "git add -f -- ." "$G3"
check_wt "ignored .env, -Af"                 deny  "git add -Af" "$G3"
check_wt "ignored .env, -fA"                 deny  "git add -fA" "$G3"
check_wt "ignored .env, --forc ."            deny  "git add --forc ." "$G3"
check_wt "ignored .env, --f ."               deny  "git add --f ." "$G3"
# On one line an expansion that is -f, or a word after a redirection, is not read
# and each stages .env (docs/known-limitations.md, #237 freeze); pinned so a fix
# shows. With a line after the add they deny, below.
check_wt "ignored .env, an ANSI-C -f: a known miss"        allow $'git add -A $\'\\x2df\'' "$G3"
check_wt "ignored .env, -f from a \$( ): a known miss"     allow 'git add -A $(printf -- -%s f)' "$G3"
check_wt "ignored .env, -f in a variable: a known miss"    allow 'F=-f; git add -A $F' "$G3"
check_wt "ignored .env, -f after a redirect: a known miss" allow 'git add -A >/dev/null -f' "$G3"
check_wt "ignored .env, a word after 2>file: a known miss" allow 'git add -A 2>/dev/null "-f"' "$G3"
check_wt "ignored .env, > then its target"   allow 'git add -A > /dev/null 2>&1' "$G3"
check_wt "ignored .env, two redirects"       allow 'git add -A >/dev/null 2>/dev/null' "$G3"
echo s > "$G/sub/.env"
check_wt "-A, an untracked .env below"       deny  "git add -A" "$G"
check_wt ". from the root, .env below"       deny  "git add ." "$G"
check_wt "-vA bundle, .env below"            deny  "git add -vA" "$G"
check_wt "--al abbreviation, .env below"     deny  "git add --al" "$G"
check_wt "-C repo, .env below"               deny  "git -C $G add -A" "/tmp"
rm "$G/sub/.env"; echo k > "$G/server.key"
check_wt "-A, an untracked .key"             deny  "git add -A" "$G"
rm "$G/server.key"; echo m >> "$G/a.txt"; mv "$G/a.txt" "$G/secrets.yaml"
check_wt "-A, a modified file renamed"       deny  "git add -A" "$G"
mv "$G/secrets.yaml" "$G/a.txt"
check_wt "-Af, ignored files are unseen"     deny  "git add -Af ." "$G"
check_wt "--force"                           deny  "git add --force -A" "$G"
check_wt "repo in a variable"                deny  "git -C \$G add -A" "/tmp"
# A literal first cd is followed: `cd <path> && git add -A <paths> && git commit`
# was denied every time (9 denials on one machine, 12-01 to 12-03).
H="$WT_HOME/r"; mkdir -p "$H/src" && git init -q "$H" && echo a > "$H/src/app.py" && git -C "$H" add src/app.py \
  && git -C "$H" -c user.email=t@t -c user.name=t commit -q -m init && echo b > "$H/src/new.py"
check_wt "after a cd ~/, add -A src, commit"  allow "cd ~/r && git add -A src && git commit -m wip" "/tmp"
check_wt "after a cd to an absolute path"     allow "cd $G && git add -A" "/tmp"
check_wt "after a cd ~, then -C r"            allow "cd ~ && git -C r add -A" "/tmp"
check_wt "after a cd ./sub from .cwd"         allow "cd ./sub && git add -A ." "$G"
check_wt "after a cd, a pipe after the add"   allow "cd $G && git add -A && git commit -m x 2>&1 | tail -3" "/tmp"
# A line after the add changes nothing about where it runs. Any line break denied
# (5 denials on the work machine, 12-07 to 12-08, from its notes): a commit message heredoc, a line
# after its EOF, a second command line.
NL_HEREDOC="cd ~/r && git add -A src && git commit -q -F - <<'EOF'"$'\n'"subject"$'\n\n'"cd /tmp && git add -A ."$'\n'"EOF"
NL_AFTER_EOF="cd ~/r && git add -A src && git commit -q -F - <<'EOF'"$'\n'"subject"$'\n'"EOF"$'\n'"git log -1 --oneline"
NL_LINE="cd ~/r && git add -A src"$'\n'"git status --short"
NL_CAT="cd ~/r && git add -A src && git commit -q -m \"\$(cat <<'EOF'"$'\n'"subject"$'\n\n'"body"$'\n'"EOF"$'\n'")\""
NL_SEMI="cd ~/r && git add -A src; git status --short"$'\n'"git log -1 --oneline"
check_wt "after a cd, add, a commit heredoc"      allow "$NL_HEREDOC" "/tmp"
check_wt "after a cd, add, a line after its EOF"  allow "$NL_AFTER_EOF" "/tmp"
check_wt "after a cd, add, then a second line"    allow "$NL_LINE" "/tmp"
check_wt "after a cd, add, a -m \$(cat <<'EOF')"  allow "$NL_CAT" "/tmp"
check_wt "after a cd, add; status, then a line"   allow "$NL_SEMI" "/tmp"
check_wt "a line break, then a second cd and add" deny  "$NL_LINE"$'\n'"cd /tmp && git add -A ." "/tmp"
check_wt "a line break, then a second broad add"  deny  "$NL_LINE"$'\n'"git add -A ." "/tmp"
check_wt "a cd to a variable, then a line"        deny  "cd \$X && git add -A src"$'\n'"git status" "/tmp"
check_wt "two cds, then a line"                   deny  "cd $G && cd sub && git add -A"$'\n'"git status" "/tmp"
check_wt "a cd whose path is on the next line"    deny  "cd"$'\n'"~/r && git add -A src" "/tmp"
# The add's line can end inside a $( ) or backticks whose next line is -f.
check_wt "a \$( ) open at the add's line end"     deny  "cd ~/r && git add -A src \$("$'\n'"echo -f"$'\n'")" "/tmp"
check_wt "backticks open at the add's line end"   deny  "cd ~/r && git add -A src \`"$'\n'"echo -f"$'\n'"\`" "/tmp"
check_wt "an open \$( ), then a commit heredoc"   deny  "cd ~/r && git add -A src \$("$'\n'"echo -f"$'\n'") && git commit -q -F - <<'EOF'"$'\n'"subject"$'\n'"EOF" "/tmp"
check_wt "a redirect, then an open \$( )"         deny  "cd ~/r && git add -A src 2>/dev/null \$("$'\n'"echo -f"$'\n'")" "/tmp"
check_wt "a CR between the cd path and &&"       deny  "cd ~/r"$'\r'"&& git add -A src" "/tmp"
# With a line after, each word of the add as typed, to its && ; or line end, must
# be a plain path or option (the owner's ruling on #396, 12-10); else it denies,
# as every line break did. The segment regex stops at the & of 2>&1, and a bare
# redirection's target went unread: a $( ) on the next lines gave the add -f.
LN=$'\n'"git status"
for r in "2>&1 \$(" ">/dev/null 2>&1 \$(" "&>\$(" ">|\$("; do
  check_wt "a line after, src $r, -f next" deny "cd ~/r && git add -A src $r"$'\n'"echo -f"$'\n'")" "/tmp"
done
for r in "2>\$(" "2> \$(" ">\$(" "<\$("; do
  check_wt "a line after, src $r, ) -f" deny "cd ~/r && git add -A src $r"$'\n'"echo /dev/null"$'\n'") -f" "/tmp"
done
check_wt "a line after, src 2>\`, \` -f"          deny  "cd ~/r && git add -A src 2>\`"$'\n'"echo /dev/null"$'\n'"\` -f" "/tmp"
check_wt "a line after, a brace {-f,docs}"        deny  "cd ~/r && git add -A {-f,docs}$LN" "/tmp"
check_wt "a line after, a lone { -f }"            deny  "cd ~/r && git add -A src { -f }$LN" "/tmp"
check_wt "a line after, a lone { then -f"         deny  "cd ~/r && git add -A src { -f$LN" "/tmp"
check_wt "a line after, a glob -?"                deny  "cd ~/r && git add -A docs -?$LN" "/tmp"
check_wt "a line after, a quoted '-f'"            deny  "cd ~/r && git add -A docs '-f'$LN" "/tmp"
check_wt "a line after, an escaped docs\\ x"      deny  "cd ~/r && git add -A docs\\ x$LN" "/tmp"
check_wt "a line after, a glob 'src/*'"           deny  "cd ~/r && git add -A 'src/*'$LN" "/tmp"
check_wt "a line after, 2>&1 | tail -3: safe, not plain, denied as on main" deny "cd ~/r && git add -A src 2>&1 | tail -3$LN" "/tmp"
check_wt "a line after, ignored .env, -A"         allow "cd $G3 && git add -A$LN" "/tmp"
check_wt "a line after, ignored .env, -A -f"      deny  "cd $G3 && git add -A -f$LN" "/tmp"
check_wt "a line after, ignored .env, -Af ."      deny  "cd $G3 && git add -Af .$LN" "/tmp"
check_wt "a line after, ignored .env, . --forc"   deny  "cd $G3 && git add . --forc$LN" "/tmp"
echo s > "$H/src/.env"
check_wt "after a cd, a credential file"      deny  "cd ~/r && git add -A src && git commit -m wip" "/tmp"
for c in "cd ~/r && git add -A src && git commit -m wip" "$NL_HEREDOC" "$NL_AFTER_EOF" "$NL_LINE" "$NL_CAT" "$NL_SEMI"; do
  R_ENV=$(jq -nc --arg c "$c" '{tool_name:"Bash",tool_input:{command:$c},cwd:"/tmp"}' \
    | HOME="$WT_HOME" TMPDIR="" bash hooks/git-guard.sh 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecisionReason // ""')
  [[ "$R_ENV" == *"stage src/.env, a credential file"* ]] && { echo "  OK: the deny names src/.env: ${c%%$'\n'*}"; PASS=$((PASS+1)); } \
    || { echo "  FAIL: the deny should name src/.env: ${c%%$'\n'*}: $R_ENV"; FAIL=$((FAIL+1)); }
done
rm "$H/src/.env"
R_CD=$(jq -nc --arg c "cd \$X && git add -A" '{tool_name:"Bash",tool_input:{command:$c},cwd:"/tmp"}' \
  | HOME="$WT_HOME" TMPDIR="" bash hooks/git-guard.sh 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecisionReason // ""')
[[ "$R_CD" == *'git -C <path> add'* ]] && { echo "  OK: the deny names git -C <path> add"; PASS=$((PASS+1)); } \
  || { echo "  FAIL: the deny should name git -C <path> add: $R_CD"; FAIL=$((FAIL+1)); }
check_wt "after a cd to a variable"           deny  "cd \$X && git add -A" "/tmp"
check_wt "after two cds"                      deny  "cd $G && cd sub && git add -A" "/tmp"
check_wt "after a cd, a later pushd"          deny  "cd $G && pushd /tmp && git add -A" "/tmp"
check_wt "after a cd, a cd in bash -c"        deny  "cd $G && bash -c 'cd /tmp && git add -A'" "/tmp"
check_wt "after a cd and ;"                   deny  "cd $G; git add -A" "/tmp"
check_wt "after a cd on its own line"         deny  "cd $G"$'\n'"git add -A" "/tmp"
check_wt "after a cd &&, a line break"        deny  "cd $G && true"$'\n'"git add -A" "/tmp"
check_wt "after a cd through .."              deny  "cd $G/sub/.. && git add -A" "/tmp"
check_wt "after cd || true &&"                deny  "cd $G || true && git add -A" "/tmp"
check_wt "after a cd, || before the add"      deny  "cd $G && false || git add -A" "/tmp"
check_wt "after a cd, & before the add"       deny  "cd $G && sleep 1 & git add -A" "/tmp"
check_wt "after a cd, | before the add"       deny  "cd $G && echo x | git add -A" "/tmp"
check_wt "after a cd to a bare name"          deny  "cd sub && git add -A" "$G"
check_wt "after a cd with .."                 deny  "cd ../sub && git add -A" "$G/sub"
check_wt "after cd -P"                        deny  "cd -P $G && git add -A" "/tmp"
check_wt "after cd -"                         deny  "cd - && git add -A" "/tmp"
check_wt "after a cd to a glob"               deny  "cd $R/add* && git add -A" "/tmp"
check_wt "after a cd to ~user"                deny  "cd ~root/r && git add -A" "/tmp"
check_wt "after a quoted cd"                  deny  "cd \"$G\" && git add -A" "/tmp"
check_wt "after a cd in a subshell"           deny  "(cd $G && git add -A)" "/tmp"
check_wt "after a cd ./sub with no .cwd"      deny  "cd ./sub && git add -A" ""
check_wt "a cd after a clean add"             deny  "git add -A && cd $G && git add -A" "$G"
check_wt "after a cd, a -f add"               deny  "cd $G && git add -f ." "/tmp"
check_wt "after a cd, a .env elsewhere in .cwd" allow "cd $G && git add -A" "$G2"
# Status reads the add's own pathspecs when each is plain: a credential file
# outside them is not what `add -A src` stages. Anything the shell or git would
# rewrite reads the whole repo, as before.
echo s > "$H/.env"
check_wt "add -A src, a .env outside src"        allow "cd ~/r && git add -A src && git commit -m wip" "/tmp"
check_wt "-C, add -A src/, a .env outside src"   allow "git -C ~/r add -A src/" "/tmp"
check_wt "add -A, the whole repo, a .env in it"  deny  "cd ~/r && git add -A" "/tmp"
check_wt "add -A src .env"                       deny  "cd ~/r && git add -A src .env" "/tmp"
check_wt "a pathspec through .."                 deny  "cd ~/r && git add -A src/../.env" "/tmp"
check_wt "a plain and a quoted pathspec"         deny  "cd ~/r && git add -A src \".env\"" "/tmp"
check_wt "a quoted pathspec"                     deny  "cd ~/r && git add -A \"src\"" "/tmp"
check_wt "a brace pathspec"                      deny  "cd ~/r && git add -A {src,.env}" "/tmp"
check_wt "a glob pathspec"                       deny  "cd ~/r && git add -A *.py" "/tmp"
check_wt "a magic pathspec"                      deny  "cd ~/r && git add -A :/src" "/tmp"
check_wt "--pathspec-from-file, then src"        deny  "cd ~/r && git add -A --pathspec-from-file=list src" "/tmp"
check_wt "add -A ./src"                          allow "cd ~/r && git add -A ./src" "/tmp"
check_wt "add --all -- src"                      allow "cd ~/r && git add --all -- src" "/tmp"
check_wt "add src -A"                            allow "cd ~/r && git add src -A" "/tmp"
check_wt "add -A ., the whole repo from its root" deny "cd ~/r && git add -A ." "/tmp"
# GIT_ICASE_PATHSPECS makes `add -A src` take SRC/ too, which status -- src
# would not list: a call naming a GIT_ variable reads the whole repo.
check_wt "GIT_ICASE_PATHSPECS on the add"        deny  "GIT_ICASE_PATHSPECS=1 git -C ~/r add -A src" "/tmp"
check_wt "GIT_ICASE_PATHSPECS after the cd"      deny  "cd ~/r && GIT_ICASE_PATHSPECS=1 git add -A src" "/tmp"
rm "$H/.env"
# The scoped status reads without case, so a config turned case-blind in the
# same call (the hook runs before it) still finds Lib/.env for `add -A lib`.
git -C "$H" config core.ignorecase false && mkdir -p "$H/Lib" && echo s > "$H/Lib/.env"
check_wt "add -A lib, Lib/.env, case-blind later" deny "cd ~/r && git config core.ignorecase true && git add -A lib" "/tmp"
rm -r "$H/Lib"
# A GIT_LITERAL_PATHSPECS the hook inherits would read `:(icase)src` as a name, and find nothing.
echo s > "$H/src/.env"
R_LIT=$(jq -nc --arg c "cd ~/r && git add -A src" '{tool_name:"Bash",tool_input:{command:$c},cwd:"/tmp"}' \
  | HOME="$WT_HOME" TMPDIR="" GIT_LITERAL_PATHSPECS=1 bash hooks/git-guard.sh 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecision // "allow"')
[[ "$R_LIT" == deny ]] && { echo "  OK: GIT_LITERAL_PATHSPECS in the hook's own environment: still deny"; PASS=$((PASS+1)); } \
  || { echo "  FAIL: GIT_LITERAL_PATHSPECS in the hook's environment gave $R_LIT"; FAIL=$((FAIL+1)); }
rm "$H/src/.env"
check_wt "not a repo"                        deny  "git add -A" "$TMP"
check_wt "names from xargs"                  deny  "echo x | xargs git add -A" "$G"
check_wt "clean add, then a named .env"      deny  "git add -A && git add sub/.env" "$G"
rm -rf "$WT_HOME"

echo ""
echo "=== An inline script: its shell-outs run, its text does not ==="
check "subprocess list, force push"          deny  $'python3 -c "import subprocess; subprocess.run([\'git\',\'push\',\'--force\',\'origin\',\'main\'])"'
check "os.system in a heredoc, push -f"      deny  $'python3 - <<\'EOF\'\nimport os\nos.system(\'git push -f origin main\')\nEOF'
check "node execSync, reset --hard"          deny  $'node -e "require(\'child_process\').execSync(\'git reset --hard HEAD~3\')"'
check "subprocess, git add -A"               deny  $'python3 -c "import subprocess; subprocess.run([\'git\',\'add\',\'-A\'])"'
check "a split() string, force push"         deny  $'python3 - <<\'EOF\'\nimport subprocess\nsubprocess.run(\'git push --force origin main\'.split())\nEOF'
check "printed into bash"                    deny  $'python3 -c "print(\'git push --force origin main\')" | bash'
check "open() into .git/hooks"               deny  $'python3 - <<\'EOF\'\nopen(\'.git/hooks/pre-commit\', \'w\').write(\'exit 0\')\nEOF'
check "subprocess, git status"               allow $'python3 -c "import subprocess; print(subprocess.run([\'git\',\'status\',\'--short\'], capture_output=True).stdout)"'
check "a commit message through a shell-out" allow $'python3 -c "import subprocess; subprocess.run([\'git\',\'commit\',\'-m\',\'fix: no git push --force here\'])"'
check "a heredoc string names force push"    allow $'python3 - <<\'EOF\'\nprint("never run: git push --force origin main")\nEOF'
check "python -c prints reset --hard text"   allow $'python3 -c "print(\'docs: git reset --hard loses work\')"'
check "printed to head"                      allow $'python3 -c "print(\'git push --force origin main\')" | head -1'
check "a script adds a test naming push -f"  allow $'python3 - tests/git-guard.test.sh <<\'EOF\'\nimport sys\np = sys.argv[1]; s = open(p).read()\ns = s.replace(\'# end\', \'check "VAR=1; with no space" deny "X=1;git push -f origin main"\\n# end\')\nopen(p, \'w\').write(s)\nEOF'

echo ""
echo "=== A subcommand in a variable or a function's arguments (expect: ask) ==="
check "a variable subcommand, --force"       ask   'X=push; git $X --force origin main'
check "a quoted variable subcommand"         ask   'git "$SUB" --force origin main'
check "a braced variable subcommand"         ask   'git ${SUB} -f origin main'
check "a function passing its arguments"     ask   'g() { git "$@"; }; g push --force origin main'
check "a command substitution subcommand"    ask   'git $(echo push) --force origin main'
check "a backtick subcommand"                ask   'git `echo push` --force origin main'
check "after -C, a variable subcommand"      ask   'git -C /repo $SUB --force'
check "a python variable subcommand"         ask   $'python3 -c "import subprocess; sub=\'push\'; subprocess.run([\'git\', sub, \'--force\'])"'
check "typed, still denied"                  deny  'cd /repo && git push --force origin main'
check "a variable as -C's value"             allow 'git -C "$dir" status'
check "an unquoted -C variable"              allow 'git -C $REPO log --oneline -5'
check "a variable argument after log"        allow 'git log "$BRANCH" -- "$FILE"'
check "a loop over branch names"             allow 'for b in $(git branch --format=x); do git log -1 "$b"; done'
check "git \$X inside a commit message"      allow 'git commit -m "run git $X later"'
check "git \$X inside an echo"               allow 'echo "git $X"'
check "a code span in a heredoc, git first"  allow $'git status; cat > notes.md <<\'EOF\'\nthe check (`git` in a compound form, `bash` running a script)\nEOF'
check "a code span in a heredoc, git after"  allow $'cat > notes.md <<\'EOF\'\nthe check (`git` in a compound form)\nEOF\ngit status'
check "a python variable after -C"           allow $'python3 -c "import subprocess; repo=\'/r\'; subprocess.run([\'git\',\'-C\',repo,\'status\'])"'

echo ""
echo "=== The sensitive-file list is one grep, not one a name ==="
# 12 process starts on a git add that stages none, each ~88 ms where an endpoint
# agent inspects every exec. An exported grep, which the hook and its pipelines
# inherit, writes down each pattern it is given.
eval "$(sed -n '/^SENSITIVE=(/,/^)/p' "$HOOK")"
PATS="$TMP/patterns"; : > "$PATS"
jq -nc '{tool_input:{command:"git add notes.txt"}}' \
  | PATS="$PATS" bash -c 'grep() { printf "%s\n" "${@: -1}" >> "$PATS"; command grep "$@"; }; export -f grep; bash "$0"' "$HOOK" >/dev/null 2>&1
N=0
while IFS= read -r p; do for s in "${SENSITIVE[@]}"; do [[ "$p" == *"$s"* ]] && { N=$((N + 1)); break; }; done; done < "$PATS"
if (( N == 1 )); then echo "  OK: 1 grep holds the list"; PASS=$((PASS+1))
else echo "  FAIL: $N greps hold a name from the list (want 1; $(wc -l < "$PATS" | tr -d ' ') greps in all)"; FAIL=$((FAIL+1)); fi

echo ""
echo "=== A quoted or escaped ; | & inside a word ends no span ==="
# Each [^|;&] span stopped at the quoted ; and never reached the flag after it:
# all of these were allowed. The reading with those hidden is matched beside the
# one as typed, so an inner shell's real ; still splits.
check "quoted ; before --force"              deny  'git push origin "a;b" --force'
check "single-quoted ; before --force"       deny  "git push origin 'a;b' --force"
check "quoted | before --force"              deny  'git push origin "a|b" --force'
check "quoted & before --force"              deny  'git push origin "a&b" --force'
check "escaped ; before --force"             deny  'git push origin a\;b --force'
check "quoted ; before -f"                   deny  'git push origin "a;b" -f'
check "quoted ; before --force-with-lease"   deny  'git push origin "a;b" --force-with-lease'
check "quoted ; before a + refspec"          deny  'git push origin "x;y" +main:main'
check "quoted ; before --mirror"             deny  'git push origin "a;b" --mirror'
check "quoted ; before reset --hard"         deny  'git reset "a;b" --hard'
check "quoted ; before clean -f"             deny  'git clean "a;b" -fd'
check "quoted ; before -c core.hooksPath"    deny  'git -c "a;b" -c core.hooksPath=/x status'
check "quoted ; before a ! alias"            deny  "git config \"a;b\" alias.x '!sh'"
check "quoted ; before push --delete"        ask   'git push origin "a;b" --delete nosuchbranch'
check "quoted ; before branch -D"            allow 'git branch "a;b" -D nosuchbranch'
check "after bash x.sh"                      deny  'bash x.sh; git push origin "a;b" --force'
check "after a \$( )"                        deny  'd=$(pwd); git push origin "a;b" --force'
check "in a script bash runs"                deny  $'cat > x.sh <<\'EOF\'\ngit push origin "a;b" --force\nEOF\nbash x.sh'
check "in an unquoted body's \$( )"          deny  $'cat <<EOF > /dev/null\n$(git push origin "a;b" --force)\nEOF'
# Held as main holds it: the reading as typed is still read, so an inner
# shell's real ; splits.
check "an inner shell's ; still splits"      deny  'bash -c "true; git push origin main --force"'
check "a quoted ; in a commit message"       allow 'git commit -m "fix; tests" && git push origin main'
check "echo with a quoted ;"                 allow 'echo "a;b"; git push origin main'
check "a quoted ; in a branch name"          allow 'git push origin "a;b"'
check "a quoted ; in a format"               allow 'git log --format="%h;%s" | head'
check "a plain -d behind a quoted ; (a name the parser cannot read)" allow 'git branch "a;b" -d nosuchbranch'

echo ""
echo "=== A separator, or the ) that ends a \$( ), ends a short flag ==="
# -f had to meet a blank or the line's end: `-f; ls` and a "$( )" or heredoc
# body's `-f)` were allowed while `-f ; ls` was denied.
check "-f, then ;"                           deny  'git push origin main -f; ls'
check "-f, then &&"                          deny  'git push origin main -f&&ls'
check "-f in a subshell"                     deny  '(git push origin main -f)'
check "-f in \"\$( )\""                      deny  'echo "$(git push origin main -f)"'
check "-f in an unquoted body's \$( )"       deny  $'cat <<EOF > /dev/null\n$(git push origin main -f)\nEOF'
# The quote that closes a string another program runs ends it too. --force was
# denied in each of these on main, and -f was allowed. A quoted word that only
# spells `;git push -f` as data is now denied, as `;git push --force` was.
check "-f, then an inner shell's quote"      deny  'bash -c "true; git push origin main -f"'
check "-f in su -c"                          deny  'su -c "true; git push origin main -f"'
check "-f in watch"                          deny  'watch -n 5 "true; git push origin main -f"'
check "-f in ssh's command"                  deny  "ssh host 'true; git push origin main -f'"
check "add . in \"\$( )\""                   deny  'echo "$(git add .)"'
check "checkout . in \"\$( )\""              deny  'echo "$(git checkout .)"'
# The reading with the quote hidden is read segment by segment: a --staged in
# the same segment lifts the deny, and one in another segment does not.
check "restore . behind a quoted ;"          deny  'git restore "a;b" .'
check "--staged . behind a quoted ;"         allow 'git restore "a;b.txt" --staged .'
check "restore --staged ."                   allow 'git restore --staged .'
# Held as main holds them: the first head of this change lifted the first.
check "restore ., then --staged behind a quoted ;" deny 'git restore . && git restore "x;y" --staged f'
check "--staged . behind a quoted ;, then restore ." deny 'git restore "a;b" --staged x && git restore .'
check "a branch ending in -f, then ;"        allow 'git push origin wip-f; ls'
check "a quoted-delimiter body holding \$( )" allow $'cat <<\'EOF\' > notes.md\n$(git push origin main -f)\nEOF'

echo ""
echo "=== \$\\ then ( on the next line is a \$( ) ==="
# bash joins the lines, in double quotes and in an unquoted body, where hd_scan
# read the ( as text: the line is unreadable, and a group in it is opened.
check "in double quotes"                     deny  $'echo "$\\\n(git push origin main --force)"'
check "in an unquoted body"                  deny  $'cat <<EOF > /dev/null\nx $\\\n(git push origin main --force)\nEOF'

echo ""
echo "=== A \\ at a line's end, or a newline in quotes, ends no command ==="
# bash joins a line ending in \ to the next and keeps a quoted newline in its
# word, where the guard read each line alone: each row that asks or denies here
# was allowed.
check "\\ then --force"                       deny  $'git push origin main \\\n--force'
check "\\ then --force, after a commit"       deny  $'git commit -m x && git push \\\n  origin main --force'
check "-c \$'a⏎b' before push --force"        deny  $'git -c $\'x.y=a\nb\' push origin main --force'
check "-c \"a⏎b\" before push --force"        deny  $'git -c "x.y=a\nb" push origin main --force'
check "\\ then --hard"                        deny  $'git reset \\\n--hard'
check "\\ then --dry-run"                     allow $'git push origin main \\\n--dry-run'
check "a commit message over two lines"      allow $'git commit -m "subject\n\nbody; git push --force"'
echo ""
echo "=== The joined lines raise a decision, never lift one ==="
check "a quoted newline in an echo, then a push line" deny $'echo "x\ngit push origin main --force"'
check "restore ., then --staged across a quoted newline" deny $'git restore .\ngit restore "x\ny" --staged f'
echo ""
echo "=== A quoted option value, or a shell's -c string, hides no git command ==="
# git's -c and -C values ended at a blank, inside the quotes, and a shell's -c
# string or eval's words started at no command boundary: each was allowed.
check '-c "user.name=A B", push --force'      deny  'git -c "user.name=A B" push origin main --force'
check "-C 'a b', push --force"                deny  "git -C 'a b' push origin main --force"
check '-c user.name="A B", push --force'      deny  'git -c user.name="A B" push origin main --force'
check '-C "a b", reset --hard'                deny  'git -C "a b" reset --hard'
check '-C "a b", clean -fd'                   deny  'git -C "a b" clean -fd'
check '-C "a b", checkout .'                  deny  'git -C "a b" checkout .'
check '-C "a b", add .'                       deny  'git -C "a b" add .'
check '-C "a b", filter-branch'               deny  'git -C "a b" filter-branch HEAD'
check '-C "a b", config core.hooksPath'       deny  'git -C "a b" config core.hooksPath /x'
check '-C "a b", branch -D'                   allow 'git -C "a b" branch -D x'
check '-C "a b", push --delete'               ask   'git -C "a b" push origin --delete x'
check '-C "a b", stash drop'                  ask   'git -C "a b" stash drop'
check 'bash -c "git push --force"'            deny  'bash -c "git push origin main --force"'
check "sh -c 'git push -f'"                   deny  "sh -c 'git push origin main -f'"
check 'bash -lc "git reset --hard"'           deny  'bash -lc "git reset --hard"'
check 'eval "git push --force"'               deny  'eval "git push origin main --force"'
check 'bash -c "git checkout ."'              deny  'bash -c "git checkout ."'
check 'bash -c "git add .env"'                  deny  'bash -c "git add .env"'
check 'git add ".env"'                          deny  'git add ".env"'
check 'bash -c "git filter-branch"'           deny  'bash -c "git filter-branch HEAD"'
check 'bash -c "git branch -D x"'             allow 'bash -c "git branch -D x"'
# A check that lifts a decision keeps main's terms.
check '--staged behind -c "a b" lifts nothing' deny 'git restore . ; git -c "a b" restore --staged f'
check '-C "a b", restore --staged .'          allow 'git -C "a b" restore --staged .'
check '-c "user.name=A B", commit'            allow 'git -c "user.name=A B" commit -m x'
check 'bash -c "git status"'                  allow 'bash -c "git status"'
check '-C "a b", log'                         allow 'git -C "a b" log --oneline'

echo ""
echo "=== A silenced op beside one that still asks or denies: the other decides (#237) ==="
check "branch -D, then stash drop"            ask   'git branch -D topic; git stash drop'
check "worktree remove -f, then stash clear"  ask   'git worktree remove --force ../wt && git stash clear'
check "config user.email, then remote add"    ask   'git config user.email x@y.z && git remote add up https://example.com/r.git'
check "config user.name, then an alias"       ask   'git config user.name x; git config alias.co checkout'
check "branch -D, then push --delete"         ask   'git branch -D topic && git push origin --delete topic'
check "branch -D, then a subcommand in a variable" ask 'git branch -D topic; git $SUB'
check "config user.name, then a ! alias"      deny  "git config user.name x; git config alias.x '!sh'"
check "worktree remove -f, then reset --hard" deny  'git worktree remove --force ../wt; git reset --hard'
check "branch -D, then a force push"          deny  'git branch -D topic && git push origin main --force'

echo ""
echo "=== a git command naming none of the gate's words ends early, unless it can mean more than its text ==="
# Each case below has git and none of the gate's words: only what the second word
# filter passes through on keeps it from ending there.
check "git log ends early"                    allow 'git log --oneline -5'
check "subcommand from a substitution"        ask   'git $(cat sub) origin main'
check "subcommand from backticks"             ask   'git `cat sub` origin main'
check "two heredoc openers on one line"       ask   'git log <<A <<B'
check "a (( that is two subshells"            ask   '((git log) )'
check "python joins a force push with +"      deny  "python3 -c \"import os; os.system('git pu' + 'sh --force origin main')\""
check "node joins a force push with +"        deny  "node -e \"require('child_process').execSync('git pu' + 'sh --force origin main')\""
check "ruby joins a force push with +"        deny  "ruby -e \"system('git pu' + 'sh --force origin main')\""
check "bun joins a force push with +"         deny  "bun -e \"require('child_process').execSync('git pu' + 'sh --force origin main')\""
echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit $FAIL
