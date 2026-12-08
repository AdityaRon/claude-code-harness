# Guards

What each PreToolUse guard denies and asks. Moved from the README; the audit,
context and readability hooks are in [hooks.md](hooks.md).

A guard's deny blocks the call in every permission mode (a loaded mod is the
exception; see [known-limitations.md](known-limitations.md)). A guard's ask
comes to you even in auto mode: Claude Code's
[permission-modes doc](https://code.claude.com/docs/en/permission-modes), read
2026-10-16, says prompts forced by an ask rule or a hook are not removed by
switching to auto mode, "because auto mode still shows you those prompts". The
classifier decides only what no guard or rule names; see
[auto-mode.md](auto-mode.md). An ask costs a person's time: on one Mac,
`bin/permission-friction.py --days 23` over 2026-09-24 to 2026-10-16 (PR #90)
found an approved guard ask held its call 92 to 269 s at the median, by guard.

Until step 9 of #237, some of what follows is in shadow mode: kubectl-guard's
verb rules, network-guard's asks but the allowlist edit, rm-guard's `rm -rf` outside the
scratch folders. (env-guard's bare `env` was shadowed until step 9 restored it, and
interpreter-guard until step 9 left it out of auto mode.) Each still finds what it would
decide, logs it to `~/.claude/logs/shadow.log`, and decides nothing; every deny
not named there stays live. See [shadow-mode.md](shadow-mode.md).

## What each guard does

| Hook | Event | Behaviour |
|---|---|---|
| `env-guard` | PreToolUse → Bash, Monitor | Blocks commands that read, dump, copy, or exfiltrate env values or dotfiles (`cat .env`, `printenv`, `echo $API_KEY`, `cp .env /tmp/x`, `dd if=.env`, `… < .env`, `curl --data @creds`, `nc`, `eval $(env)`, etc.). A jq filter, a grep/rg pattern or a sed/awk script is text, not a file: `grep -rn '\.env' src/` is a search and `sed -i 's/cert.pem/tls.pem/' deploy.yaml` an edit, also behind `xargs` or `sudo`. A sed script that can open a file (`r`, `R`, `w`, `W`, `e`), an awk one with `getline`, `system`, `ARGV` or a pipe, and a script given with `-e` or `-f` are still read. So is a commit message (`git commit -F -`), a PR body (`gh … --body-file -`) or a notes file (`cat > x.md`) written by a heredoc; a heredoc fed to a shell or interpreter is still scanned, and so is one with an unquoted delimiter whose body holds `$` or a backtick, which the shell runs. A secret-named `$VAR` in such a body is denied whatever reads it (`cat <<EOF` then `${API_TOKEN}`), as `echo $API_TOKEN` is: the shell puts the value in the body. A command naming none of the words it guards (a credential file, `env`/`set`/`printenv`, a secret-named variable, `curl`, `nc`, `eval`) exits in ~15 ms: 91% of 5,919 logged commands on one Mac. |
| `sensitive-file-guard` | PreToolUse → Read/Edit/Write/MultiEdit/NotebookEdit/**Grep** | Blocks access to `*.env`, `*.pem`, `*.key`, SSH keys, AWS creds, `.npmrc`, `.git-credentials`, `.pgpass`, `.kube/config`, `.ssh/config`, `.docker/config.json`, `credentials.json`, service-account JSON. Resolves symlinks so a symlinked path can't bypass. **Grep** prints file content like `Read` does, so it is guarded on the same list: its `path` is checked as a file *and* as a credentials directory (`~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, which a content search would dump wholesale), and its `glob` is checked in de-globbed form, so `*.env`, `**/.env*` and `*.{env,ts}` are all denied. Grep's `pattern` is the text being searched *for*, never a target: grepping source for `process.env.API_KEY` stays an ordinary read. |
| `git-guard` | PreToolUse → Bash, Monitor | Denies force-push in every spelling (`--force`, `--force-with-lease`, a bundled short flag like `-fu`/`-qf`, a `+` refspec, `--mirror` or any prefix of it git takes, down to `--m`), `reset --hard`, `clean -f`, writes into `.git/hooks` (the directory, so `cd .git/hooks && cat > pre-commit` counts), `core.hooksPath` tampering (including via `-c`), shell-body (`!`) aliases, `filter-branch`. A broad `git add` (`.`, `./`, `:/`, `-A` or a short cluster holding it like `-vA`, `--all` or `--al`, including behind a flag like `git add -v .`) is denied only when `git status` lists a file it would stage that is on the credential list sensitive-file-guard uses too (`CREDENTIAL_FILES` in `hooks/lib.sh`, one list so the two cannot drift) (porcelain paths are repo-relative, so a subdirectory's `.` is covered); a clean broad add runs. With `-f` in any spelling git takes (`-fA`, `-vf`, `--forc`), `xargs`, a `cd` first, or a repo it cannot find, it still denies. A local `branch -d/-D` runs, as do `worktree remove --force` and identity or signing config (#237). `push --delete`, `push -d` and `push origin :branch` run when the remote branch's tip, read from the remote with `git ls-remote`, is held by another ref (a local branch, a tag, or a different remote-tracking ref); a branch only the remote holds, the remote's default branch, or anything it cannot check still asks. Normalizes `git -c k=v` / `-C dir` global-option prefixes, and (via `normalize_wrappers`) leading env assignments and wrapper commands, so neither can break the match. A commit-message heredoc (`git commit -F -`, or `-m "$(cat <<'EOF'` with nothing after the delimiter) is text and is not scanned, unless its delimiter is unquoted and the body holds `$` or a backtick. A quoted `-m`/`--message` to `git commit`, or `--title`/`--body` to `gh pr`/`gh issue`, is text too, unless it is double-quoted and holds `$` or a backtick; the `.git/hooks` check still reads it. An inline script's shell-outs are read as kubectl-guard reads them (below) and checked as commands of their own, so `subprocess.run(['git', 'push', '--force', …])` is denied; one this cannot rebuild has its words read from `git` on (`'git push --force'.split()`). The script's text is not scanned, unless its output goes to a shell or a file, but the `.git/hooks` check still reads it: `open('.git/hooks/pre-commit', 'w')` writes there too. |
| `rm-guard` | PreToolUse → Bash, Monitor | Denies recursive `rm` of `/`, `~`, `$HOME`, `.`, `..`, `*` or a top-level folder, `-f` or not, and any `rm -rf` (every spelling: `-fr`, `-r -f`, `--recursive --force`) outside this session's scratch folder. Inside `$CLAUDE_JOB_DIR/tmp`, or the sandbox's `/tmp/claude-<uid>/<job id>`, it runs: the folder comes from the hook's session id (or, for a resumed job, which runs under a new id, from the job whose `state.json` names it), a `..` or a command that sets `CLAUDE_JOB_DIR`, `HOME` or `TMPDIR` gets no allowance, and `cd` into scratch or `T=<scratch path>` earlier in the same command counts, unless the command holds a `(`: a cd inside a subshell does not last. Replaces the `Bash(rm -rf:*)` deny rules, which matched one spelling and refused the scratch folder 197 times in 49 days on one machine. An inline script's shell-outs are read as kubectl-guard reads them and checked as commands of their own, with the call's session id, so `os.system('rm -rf ~/x')` is denied and an `rm -rf` into this session's scratch runs; the script's text is not scanned. Asks (rule `disk-space-apply`, live in every mode) when the command names both `disk-space.py` and `--apply`, read with quotes and backslashes out as the word filters read it: the native ask rules see four prefixes, and `Bash(python3:*)` lets every other spelling run unasked. |
| `config-guard` | PreToolUse → Bash/Monitor/Write/Edit/MultiEdit/NotebookEdit | Asks before a write into `~/.claude/hooks` or to the scripts directly in `~/.claude` (`statusline.sh` runs outside the sandbox): `cp`/`mv`/`rm`/`ln`/`chmod`/`tee`/`sed -i`/`curl -o`/`>` from Bash, and the file tools. Denies moving or emptying `~/.claude` itself. Also asks before a write to a Claude Code settings file, the installed-plugin cache `~/.claude/plugins` (the Edit deny rules cover the file tools and a redirect; this covers `cp`, `tee`, `mv` and the rest), a shell startup file (`~/.zshrc`, `~/.bashrc`, `~/.profile`, …), `~/.gitconfig` (including `git config --global`) or `~/Library/LaunchAgents`, and before a Bash write into a mod Claude Code loads by itself (the session's `~/.claude/dev-mods` folder, or a mod under a `.claude/skills` folder, found by its nearest manifest), which `mod-gate` never sees; removing a mod's files passes. A write to `~/.claude/hooks/bash-guards.skip`, which switches Bash guards off, asks too. A copy or extraction into `~/.claude` or a project's `.claude` folder (`tar -x -C`, `unzip -d`, `rsync dir/`, `cp -R dir/.`, `ditto`) asks, since the names it writes are not in the command, and a copy into a folder is read as the file it makes there (`cp settings.json ~/.claude/`). Names are matched case-folded (`~/.CLAUDE/hooks` is `~/.claude/hooks` on APFS as macOS formats it), and a path after an expansion the guard does not resolve (`$d/.claude/hooks/x`, `~user/.zshrc`) is also read as under `~`, stopping at ask. A relative path after `cd DIR` or `pushd DIR` in the same command is read in DIR too, and what that raises stops at ask. Reads pass, and a write made from inside an interpreter is not seen. |
| `interpreter-guard` | PreToolUse → Bash, Monitor | Asks before `python -c` / `node -e` / `ruby -e` / `perl -ne` / `php -r` / `bash -c` and heredocs when the payload references env vars, dotfiles, sockets, or an env-dumping command, including when wrapped in a command runner (`poetry run`, `env`, `timeout`, `nohup`, …). A shell-out alone (`subprocess.run`, `os.system`, `child_process`, `IO.popen`) is glue and runs; what it runs is still scanned, so `subprocess.run(['printenv'])` asks, as does a shell-out whose string expands a secret-named variable (`os.system("echo $GITHUB_TOKEN")`) or a `$(env)` or `` `env` ``. `env-guard` leaves a quoted heredoc body that an interpreter alone runs to this guard ([known-limitations.md](known-limitations.md)). A commit message, PR body or notes file written by a heredoc is text, unless its delimiter is unquoted and the body holds `$` or a backtick. A command naming no interpreter exits in ~15 ms. Raises the bar on the interpreter-bypass route, but string-obfuscated payloads can still evade a regex; the OS sandbox is the real containment. Not run in auto mode, whose classifier reads inline code (#237 step 9). |
| `network-guard` | PreToolUse → Bash, Monitor | A monitor's `ws` URL asks when its host is off the allowlist. WebFetch is not guarded: its ask was approved every time in 30 days (#237). Denies file-body uploads via `curl -d @…` / `-d@…` / `--data=@…`, `-F @…`, `-T`, **and pipe-to-shell remote code execution** (piping curl/wget into a shell or interpreter, process substitution, or command substitution). An interpreter running a local script file, or `python3 -m json.tool`, reads the download as data and is allowed. Prompts on `scp`/`rsync`/`sftp` to a remote host and on local HTTP servers. |
| `secret-scanner` | PreToolUse → Write/Edit/MultiEdit/NotebookEdit | Scans the payload before it hits disk; denies AWS keys, JWTs, PEM blocks, GitHub/Slack(token+webhook)/Stripe/Google/Anthropic/OpenAI(incl. `sk-proj-`) tokens and GCP service-account keys |
| `mod-gate` | PreToolUse → Write/Edit/MultiEdit/NotebookEdit | On a Claude Code mod's files, runs `claude plugin validate` on the mod as it will be after the write. Denies hooks that replace permission decisions (`tool.check`, `classic.PreToolUse`, `classic.PermissionRequest`, `plugin.register`, `engine.create`); otherwise tells you what the mod hooks and calls, in a notice that does not ask. Any other file exits in ~5 ms. See [known-limitations.md](known-limitations.md). |
| `subagent-cache-guard` | PreToolUse → every tool, in subagents only; SubagentStop | Counts the gaps between a subagent's tool calls that outlast its prompt cache: 5 minutes, or an hour when `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL`, `subagentPromptCacheTtl` or `ENABLE_PROMPT_CACHING_1H` says so. Each such gap means the next call wrote the agent's whole context to the cache again. At the fifth in one run (`CLAUDE_SUBAGENT_MAX_COLD_STARTS`; 0 turns it off) it denies the agent's tool calls with a reason asking it to reply with what it found and what is left, so a review that runs into a sleeping laptop stops instead of paying for a rewrite at every wake. SubagentStop, when the agent replies, ends the run: the cold gap before a resume (SendMessage to it later) is not counted, and the count starts again. A main session is never counted. |

## When a guard asks

| Hook | Triggers |
|---|---|
| `git-guard` | `git push --delete` / `git push origin :branch` of a branch whose remote tip no other ref holds, or one it cannot check (not a configured remote, `ls-remote` fails or times out, the remote's default branch, a name in a variable, a `cd` first), `git remote set-url`, non-shell `git config alias.*`, `git stash drop`/`clear`, glob staging (`git add '*.ts'`), and a subcommand it cannot read: one a variable (`X=push; git $X --force`), a substitution (`git $(…)`, a backtick) or a function's arguments (`g() { git "$@"; }`) supply |
| `interpreter-guard` | Long inline scripts with no obvious sensitive token (not in auto mode) |
| `kubectl-guard` | Every mutating `kubectl` verb (`delete`, `apply`, `patch`, `replace`, `edit`, `scale`, `drain`, `cordon`, `taint`, `exec` (except a non-interactive `exec … --` running `ls`, `id`, `df`, `hostname` and similar, or any command asked only for `--version`/`--help`; `cat`, `env`, `printenv` and `ps` still ask), `cp`, `run`, `debug`, `proxy`, `rollout undo/restart`, `auth reconcile`, `config use-context`, …) wherever the verb sits in the command, plus `get secret` in every spelling that returns the data (`secret/db-creds`, `pods,secrets`, `Secret`, `secrets.v1.`, and the `--raw /api/v1/…/secrets` path: credential materialisation), and any subcommand on neither list (fails closed). Only the resource *kind* is compared, so a CRD that merely starts with the word (`secretproviderclass`, `sealedsecrets`) stays a silent read. Exists because `kubectl` takes its global flags **before** the verb, so a prefix-matched rule like `Bash(kubectl delete:*)` misses `kubectl --namespace vm delete pod foo`: a prefix rule cannot express this, though the ask rules `Bash(kubectl * delete *)` and the like in `settings.json` now match that order too ([permissions.md](permissions.md)). That deny rule is retired in `config/retired-rules.json`, so an install removes it, and this guard asks on every spelling it reads, the verb-first one included. It reads what an inline script (`python3 -c`, `node -e`, `ruby -e`, `perl -e`, or a heredoc one of them reads) hands a shell-out: `os.system`, `subprocess.*`, `Popen`, `check_output`, `execSync`, `spawn`, `system`, and in ruby, perl and php `%x`, `qx` and backticks. Each shell-out is rebuilt as the line it runs, command word included, and checked as a command of its own, so `subprocess.run(['grep', 'kubectl delete', 'notes.md'])` is a grep. The script's comments and other strings are text while its output goes to a text command or nowhere; piped to a shell or written to a file, they stay in the scan. A value in a shell-out (`"kubectl get " + kind`, `f"kubectl get {kind}"`, a name in a list) reads as an unset variable, so a verb or `get` kind it supplies asks as it does typed. A shell-out built some other way (`.format()`, `%`, a variable alone) asks when it or the script names `kubectl`, and a guard that cannot read the script asks. It does not read a script file (`python3 x.py`), a heredoc under a wrapper (`uv run python - <<EOF`; `uv run python -c` is read) or `cat <<EOF | python3`. Escalates rather than blocks: auto mode ships ~10 kubectl-specific `soft_deny` rules that clear when you name the target, and a hook `deny` would preempt all of them. Read-only verbs (`get`, `describe`, `logs`, `top`, `port-forward`, `rollout status`, `auth can-i`, `config view`, …) pass silently; flag *values* are skipped so `--context delete-me get pods` is still a read, a substitution among them too (`-n "$(cat ns)" get pods`). A value the command sets is put in place before the scan, so `k=kubectl; "$k" delete`, `x='kubectl delete pod x'; eval "$x"`, `${KUBECTL:-kubectl} delete` and `$(which kubectl) delete` ask while their `get` forms stay reads; a verb or `get` kind that comes from xargs's input, a substitution or a variable set elsewhere asks (`… | xargs kubectl`, `kubectl $(cat verb)`, `kubectl get "$KIND"`), except a `get` fed by `kubectl get pods -o name` through a loop or xargs, which reads pods. See [known-limitations.md](known-limitations.md) for what stays out of reach. `kubectl` inside a PR title, a commit message or a `git stash -m` is text when every segment is a text tool, `gh`, or a git subcommand that never runs an argument (`git bisect run` and `rebase -x` still ask). A command with no `kubectl` in it exits in ~15 ms. |
| `network-guard` | `curl -X DELETE` (any host), a request body (`-X POST/PUT/PATCH`, `-d`, `--json`, `-F`, a bundled `-sXPOST` or `--request=`) to any host except this machine and hosts added with `net-allowlist.sh add --body` (a loopback body still asks for an admin API, or while a port-forward, `ssh -L`, socat, cloudflared or ngrok runs or appears in the command), `curl`/`wget` to a non-allowlisted domain, and a monitor's `ws` URL to one. A GET to this machine (`127.x`, `localhost`, `::1`) is allowed, except a local admin API (ports 8001 `kubectl proxy`, 2375/2376 Docker, 8200 Vault, or Kubernetes API paths on any port), which asks; every URL in the command is checked, by the host curl actually connects to. Adding a host to this machine's allowlist (`net-allowlist.sh add`, or a write into `~/.claude/local-settings`) asks too; a writer counts only at the head of its segment, so `install-run.sh` named in a grep is not `install`. A commit-message or PR-body heredoc is text, unless its delimiter is unquoted and the body holds `$` or a backtick. A command naming none of `curl`, `wget`, `scp`, `rsync`, `sftp`, `http`, `php` or the allowlist exits in ~15 ms. |
| `sensitive-file-guard` | A Grep whose `path` is your home folder or above it, and a Grep `glob` with `?`, `[..]` or more than one brace group, which the credential check cannot read |
| `mod-gate` | A mod `claude plugin validate` gives no report for. A mod that hooks `settings.read`, `agent.spawn` or `tool.call`, or calls something that runs outside the guards (`$.process`, `$.http`, `$.fs.write`, …), is named in a notice instead (#237) |

A commit-message or PR-body heredoc is text to every guard, except when some line of the command is one the guards cannot read. That is a heredoc opener they cannot parse (two on one line, a delimiter they cannot parse, a quote or `\` left open on the opener line), or any line holding a `${ }` with a quote in it, an unclosed `${` or `$[`, or a `((` that does not close as one `))`. Then the whole command is scanned as typed, message included, so a phrase in the message such as `git push --force` can ask or be denied. That fails closed, and how often it happens has not been measured.

## One hook runs the Bash guards

`config/settings.json` registers one PreToolUse hook on Bash and Monitor,
`bash-guards`, in place of seven. It reads the call with one jq, then runs
`env-guard`, `git-guard`, `interpreter-guard`, `kubectl-guard`, `network-guard`,
`rm-guard` and `config-guard` at once, each as a fork of itself with those
fields already read; in auto mode it leaves out interpreter-guard
(`BG_AUTO_SKIP`). A call starts one hook process instead of seven, and no
guard loads `lib.sh` again or starts jq for those fields: forks start no new
program, which is what costs on a machine whose endpoint agent inspects every
process start. The same jq hands over the command with its quotes and
backslashes out, and each guard's first question, whether the command names
any of its words, is a builtin match on that text (`word_filter`,
`hooks/lib/io.sh`). A command that names none, `ls -la` say, starts one
process in all: the dispatcher's `jq` (the payload is read with `$(</dev/stdin)`,
bash reading it itself, where `cat` was). git-guard asks a second builtin
question of a git command: whether it names one of the words its checks need
(`push`, `reset`, `add`, `config`, `hooks` and the rest), or holds `$`, a
backtick, `<<`, `((` or an interpreter. `git status`, `log`, `diff`, `show`,
`commit -m` and `fetch` hold none, and start nothing past that `jq`. A git command that names one goes to one grep of every check's pattern (`GG_UNION`, case folded, over each text a check reads), and ends there when none matches: a benign add, commit or push used to start each check's grep, about 15. Each guard file still runs alone as before
(`bash ~/.claude/hooks/kubectl-guard.sh < payload.json`).

- **Answers.** A deny beats an ask, and an ask beats a silent allow. One guard answering is passed on byte for byte; when several do, the reasons of those with the strongest answer are joined, in the order above. Each guard writes its own audit line, under its own name.
- **Failures.** A guard that dies, exits non-zero or loses its status line is a deny naming it, with an audit line under its name. So is one that has not answered 45 s after the hook started (`CLAUDE_GUARD_DEADLINE`): its process group is killed, and the hook writes the audit line for it. So is an answer that is not one JSON document on one line (stray text before or after it), since Claude Code reads that as no answer: the hook prints one JSON document or nothing, and bash's own job notices in a guard's fork go to `/dev/null`, not into its answer. `"timeout": 60` in settings.json is the backstop behind that deadline ([known-limitations.md](known-limitations.md)). A call that does not parse is denied once, under `bash-guards`. An exit of the hook itself before its end is made exit 2, which every Claude Code version reads as a block. A signal keeps its own status and SIGKILL runs nothing, so a killed or timed-out hook blocks through `"onFailure": "block"`, from 2.1.295 on ([known-limitations.md](known-limitations.md)).
- **Switching a guard off.** Put its name on a line of `~/.claude/hooks/bash-guards.skip`:
  ```
  # kubectl is gated by the cluster's own RBAC on this machine
  kubectl-guard
  ```
  The file can only take names off the shipped list (`BG_GUARDS` in `hooks/bash-guards.sh`): a missing or empty file runs all seven (six in auto mode, without `BG_AUTO_SKIP`'s interpreter-guard), a name not on the list is ignored, and a symlink is not read. Naming all seven runs none. `config-guard` asks before Claude writes the file, from Bash or the file tools. A skipped guard still runs where it has an entry of its own: `config-guard` on file writes, `network-guard` on WebFetch.
- **Timing.** Each call adds one line to `~/.claude/logs/guard-timing.log` (`CLAUDE_GUARD_TIMING_LOG`): the call's `tool_use_id`, the tool, `guard=seconds:status:decision` for each guard that ran (the status is the guard's exit status, `lost` when its status line never came, or `late` when it had not answered by the deadline; neither has seconds, so `interpreter-guard=-:late:deny`), then `at=` and the epoch second the call was read, which the dispatcher's one jq supplies (bash 3.2 has no clock that starts no process). A line from before that column has no `at=`. The seconds are wall time while the guards run side by side, so they overstate what a guard costs alone. `session-start` moves the file to `.1` once it passes 10 MB. `bash doctor.sh --latency` (`bin/hook-latency.py`) prints this log's table first, since it does not depend on Claude Code writing a hook record, and flags a week whose hook records in the transcripts fall under a tenth of the weeks before.
- **Slow calls.** A call still waiting on a guard 30 s after the hook started (`CLAUDE_GUARD_SLOW`), one answered past that, or one with a guard late at the deadline, adds one line to `~/.claude/logs/guard-slow.log` (`CLAUDE_GUARD_SLOW_LOG`): the `tool_use_id`, the tool, `slow=` the seconds when the line was written (the threshold for a guard still silent, later for one that answered past it between the once-a-second checks), `waiting=` the guard the call was waiting on when the threshold passed, `answered=` those read before it, and `at=`. The seconds are wall time, so a call the Mac slept through reads as slow. A second line, the id then `load=`, gives the 1, 5 and 15 minute load averages (`/proc/loadavg`, or one `sysctl -n vm.loadavg` on macOS, taken only here). TERM, HUP or INT to the hook past the threshold writes a `stopped=` line, so a slow call then stopped has both; a cancel before it writes nothing. Guards that start 5 s or more after the hook (or `CLAUDE_GUARD_SLOW` seconds, if that is less), counting lib.sh, the payload and their launches, write a `startup=` line. A start past the threshold is that call's one line, and names no guard. The file is its own, so the readers of `guard-timing.log` count one row a call; join the two on `tool_use_id` for every guard's seconds, where the timing log has the row (a stopped hook writes none). As with that log, nothing is written when `~/.claude/logs` does not exist, and the file is not rotated: a slow call adds two lines of under 200 bytes.
- **What a call costs.** A tool call's hooks run together, so the call waits for its slowest hook. For Bash that is the dispatcher's fixed start plus its slowest guard; `subagent-cache-guard` runs alongside it. Two PreToolUse command hooks on one Bash call, each sleeping 2 s, started 15 µs apart and both ended 2.07 s later (headless probe, Claude Code 2.1.327, the maintainer's Mac).

## Property checks

`tools/guard-props.py` checks three properties a test case by case would not:

- **fastpath.** A guard's early exit is a fast path: a command naming none of
  its words is done before the guard reads it. A copy of `hooks/` with each one
  made to pass must answer as `hooks/` does through `bash-guards.sh` (decision,
  exit code and shadow rules) on the bench corpus's Bash payloads and N
  generated commands (guard words with quotes, backslashes, case, suffixes and
  paths, some in a notes heredoc). Forced: every `word_filter ... || exit 0`
  line (env-guard, interpreter-guard, kubectl-guard, network-guard), git-guard's
  two gates (no `git`, then `GG_GATE`) and its rule union (`GG_UNION`), rm-guard's `RM_WORD` and config-guard's
  path test. Each must be found once, or the run stops (exit 2) rather than
  pass on less. rm-guard's `word_filter` sets a flag rather than exiting, so it
  stays. `--force KEY` forces a fast path that is off by default; none is today.
- **heredoc.** Where `strip_inert_heredocs` drops a heredoc body as inert, the
  same command with another body it also drops gets the same answer from the
  guards that read past such bodies (those calling `strip_inert_heredocs` or
  `drop_data_heredocs`, rm-guard among them).
  Those guards drop a body together, so the answers cannot show a body dropped
  that should stay; a body piped to a shell, fed to one or written to a script
  is checked directly to stay.
- **count.** `count_mark` in `bin/disk-space.py`, read in chunks, counts what
  `bytes.count` counts: marks across chunk boundaries, a 1-byte mark, and two
  copies of a mark sharing a border (`aba` then `ba`).

CI's `guard properties` job runs it on a PR that changes `hooks/`, the script
or its suite, `bin/disk-space.py` or the corpus, on seed 1, then runs
`tests/guard-props.test.sh`, its mutants. doctor.sh skips that suite (it sets
`CCH_DOCTOR`); `bash tests/guard-props.test.sh` runs it by hand. Its own
workflow, `.github/workflows/guard-props-daily.yml`, runs the properties daily
on a new seed, printed first. It is not part of the Release workflow, so a
counterexample never turns a release red; it opens an issue titled
"guard properties: counterexample (seed N)", or comments on the one open. A
failure prints each input, the reason the full guard gave, and a line for
`tests/bench-corpus.jsonl`: add that line by PR with the fix, so the bench and
every later run hold it; `--seed N` repeats the run. A call that runs past
`--timeout` (60 s) gave no answer, so its command is printed as inconclusive,
on one side or both, and neither counted as a difference nor as agreement.

A fastpath difference where the full guard over-reads what bash runs is a
false positive of the full guard, not a bypass. It can be approved in
`tests/guard-props-approved.jsonl`, one JSON object a line: `property`,
`guard`, `command`, `bash_reads` (the command as bash reads it), `right`,
`issue` and `why`. The script refuses an entry whose `right` is not `hooks`,
since approving the full guard's side would pass hooks more permissive than
bash's own command. It works out `bash_reads` itself and refuses any entry
whose command it cannot read plainly: a backslash-newline, which bash removes
with the newline; `$'...'`; a backslash inside quotes, which printf or eval may
read later; a quoted space, `#`, `<`, `;` or glob, which unquoted means
something else; quoting right after `$NAME`, which taken out names another
variable; or an empty `''`, which taken out joins its two sides (`<''<`). An entry approves only its exact command, and only when the
full guard is the stricter side, its answer is the named guard's alone, and on
`bash_reads` both the full guard and `hooks/` answer as `hooks/` did. Approved
differences are printed and do not fail. CI reads the list from the PR's base
branch, so a PR cannot approve its own differences; the daily run reads main's. The bench gate takes a new
id as it is, so where the fix changes that payload's answer, the PR names it on
an `intended-decisions:` line ([releases.md](releases.md)).

## Allowlisting a wrapper script bypasses every guard

A PreToolUse hook sees only the top-level Bash command, never the `kubectl` or
`git` calls a script makes internally. `config/settings.json` ships no
`~/.claude/skills/*` allow entry, and one added in a local-settings fragment is
safest as a read-only probe: allowlisting a probe that creates and deletes
cluster resources would launder `kubectl-guard`, which would never see inside
it.
