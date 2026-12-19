# Hooks

Every hook the harness wires, then the audit, context and readability hooks in
detail, as registered in `config/settings.json`. Each guard in detail is in
[guards.md](guards.md).

## Every hook

| Hook | Runs on | Behaviour |
|---|---|---|
| `bash-guards` | Bash, Monitor | Runs the seven Bash guards below as one hook (six in auto mode, without interpreter-guard): one parse of the call, each guard a fork, deny over ask over allow. A guard that dies is a deny naming it. `~/.claude/hooks/bash-guards.skip` switches one off ([guards.md](guards.md)). Deny: every call of a session the Mac restarted under while it was busy, until that turn ends ([below](#memory-kills-and-restarts)) |
| `env-guard` | Bash | Deny: reading, dumping, copying or sending env values and dotfiles (a bare `env`, `cat .env`, `printenv`, `nc`) |
| `sensitive-file-guard` | Read, Grep, file writes | Deny: `.env`, keys, SSH and cloud credentials, credential folders. Ask: a Grep at or above your home folder |
| `secret-scanner` | file writes | Deny: high-confidence token shapes (AWS, GitHub, Slack, Stripe, Google, Anthropic, OpenAI, PEM) in written content |
| `git-guard` | Bash | Deny: force push in any spelling, `reset --hard`, `clean -f`, hook tampering, a broad `git add` that would stage a credential file or that it cannot check, and commit or push while a memory kill is latched for the session ([below](#memory-kills-and-restarts)). Ask: deleting a remote branch whose tip no other ref holds, remote changes, stash drop. Runs: local branch deletes, `worktree remove --force`, identity and signing config |
| `rm-guard` | Bash | Deny: recursive `rm` of home, every dotfile in it (`~/.*`), root or a top-level folder. Ask: recursive `rm` of a folder one or two levels under home, or in `~/.claude` outside job folders and worktrees; `disk-space.py` with `--apply`, in any spelling. Off in auto mode: any other recursive `rm` |
| `config-guard` | Bash, file writes | Ask: writes to installed hooks, settings, the Bash guards' skip file, shell startup files, `~/.gitconfig`, LaunchAgents, Bash writes into a mod Claude Code loads by itself, and copies or extractions into a `.claude` folder. Deny: moving or emptying `~/.claude` |
| `network-guard` | Bash | Deny: file uploads and pipe-to-shell. Ask: edits to the machine-local network allowlist, and `curl`/`wget` to a local admin API (kubectl proxy, Docker, Vault). Off in auto mode: request bodies, `DELETE`, `curl`/`wget` to hosts off the allowlist, `scp`/`rsync`, local servers. WebFetch is not guarded |
| `interpreter-guard` | Bash | Ask, outside auto mode: inline code (`python -c`, `node -e`, heredocs) that touches env, dotfiles, sockets or an env-dumping command, and long inline scripts. Auto mode drops `Bash(python3:*)`, so its classifier sees them, and `bash-guards` does not run this guard there |
| `kubectl-guard` | Bash | Asks on a Secret read in any spelling (`get Secret`, `describe secret`, a kind from xargs), on kubeconfig credentials, on `exec` (but for a probe such as `ls`), and on every mutating verb it reads, also where kubectl comes from a variable, a function, `bash -c`, ssh or xargs. Native ask rules in `config/settings.json` cover a mutating verb only where the command starts with `kubectl`. Off in auto mode: a verb on neither of its lists, and an inline script it cannot read |
| `subagent-cache-guard` | a subagent's tool calls, SubagentStop, a main session's SendMessage | Deny: a subagent's tool calls once its prompt cache went cold 5 times in one run (`CLAUDE_SUBAGENT_MAX_COLD_STARTS`), until it replies with where it got to. A main session is not counted; its SendMessage to a stopped subagent that sat idle past the cache TTL with 100k tokens or more of context (`CLAUDE_SUBAGENT_RESUME_WARN_TOKENS`, 0 is off) gets a notice with the numbers, never a block |
| `peer-redirect` | SendMessage | Deny and redirect: a send to a Remote Control address (`bridge:session_…`) whose session is running on this machine, pointing the model at that session's ListAgents `name [ref]`, so the resend skips the `isolatePeerMachines` prompt ([permissions.md](permissions.md)). Live in default, acceptEdits and auto mode, and on a payload with no mode; silent in plan and bypassPermissions. A name that is not plain text, or that another live session here shares, is never shown: the hook is silent then, as when it cannot show the session live and local; fails open; `CLAUDE_PEER_REDIRECT=off` turns it off |
| `mod-gate` | file writes | Deny: a mod hooking `tool.check` or another permission override. Ask: a mod it cannot review. Anything else it hooks or calls, outside the guards included, is shown in a notice |
| `audit` | most events | Log: edits, Bash, MCP calls (field names only), agents, messages, artifacts, failures, auto-mode denials, model switches, settings changes, session end |
| `memory-lint` | file writes | Advise: name, type, description, `verify:` block and index tier of a memory file. In a `trackers/` folder, only a marked handoff: its shape, size, `STATE:` stamp and `Crons:`, and lines telling a session to read a ledger over 20 KB first; ledgers, reports and archives are not linted, nor a ledger with its own `STATE:` line that a handoff beside it names; one that no handoff names gets a single finding (`CLAUDE_TRACKER_LINT=off`) |
| `memory-lint-stop` | Stop | Advise at the end of the turn: a memory still with no index line, or a handoff whose `STATE:` is older than its write (the two-write saves `memory-lint` defers) |
| `comment-budget` | file writes | Advise: a comment block an edit grew past 6 lines |
| `tcc-check` | Bash results and failures | Advise: names macOS privacy control (TCC) when a Bash call prints an "Operation not permitted" error (a tool's, zsh's or python's) for a path in `~/Desktop`, `~/Documents`, `~/Downloads` or iCloud Drive, or for no path while the cwd (or a `cd` in the command) is in one. A line quoting one, in backticks or after grep -n's `file:line:`, is not an error; a log line printed whole still is. Stop: a call ended by SIGKILL (`Exit code 137`), or any call while a memory kill is latched for the session, tells the model not to re-run or commit and to end the turn ([below](#memory-kills-and-restarts)) |
| `session-start` | SessionStart | Inject: branch, status and recent commits; on resume, files that drifted since the last session; once per stamp, a warning when job folders or Bazel output bases pass a size (machine-wide notices on attended starts only); after a restart, what to do about work it cut off ([below](#memory-kills-and-restarts)) |
| `session-snapshot` | Stop, SessionEnd | Record: hashes of the files the session edited, for the resume drift check. On Stop, lifts the session's memory-kill and reboot latches |
| `pre-compact` | PreCompact | Back up: the transcript before compaction, one per session, newest 20 within 1000 MB |
| `compact-keep` | PreCompact | Ask: the summary to keep a handoff's headings and name its file |
| `notify` | Notification | Notify: a desktop alert titled with the session name |
| `plan-to-html` | ExitPlanMode | Render: the plan as HTML in your browser, without delaying the prompt |
| status line | every refresh | Show: model and effort, branch, context, cost, rate limits, plan and workflow links, a cold-cache warning |

A guard's deny runs before the permission system, so it holds in every
permission mode. The exception is a loaded mod. A guard's ask still comes to
you in auto mode: Claude Code's [permission-modes doc](https://code.claude.com/docs/en/permission-modes)
says auto mode "still shows you those prompts". The auto-mode classifier
decides only what no guard or rule names. "Off in auto mode" above means the
rule decides nothing in auto mode and asks in every other; the list is
`AUTO_OFF` in `hooks/lib/auto-off.sh` ([permissions.md](permissions.md#off-in-auto-mode)).
Every row in full: [guards.md](guards.md), the sections below, and
[auto-mode.md](auto-mode.md).

## Audit

Async and non-blocking, except the SessionEnd line, which runs synchronously,
within its own 10 s timeout, so it is written before the session exits, and the
PostModelSwitch line, which is synchronous because Claude Code shows a
`systemMessage` to the user only from a hook that is not async.

| Hook | Event | Behaviour |
|---|---|---|
| `audit` | PostToolUse → Edit/MultiEdit/Write/NotebookEdit | Logs every file Claude touches |
| `audit` | PostToolUse → Bash | Logs every Bash command Claude runs (sanitized to one line) |
| `audit` | PostToolUse → Monitor | Logs each monitor's command, or `ws <url>` for a WebSocket one, never its description |
| `audit` | PostToolUseFailure | Logs failed tool calls with error summary |
| guards | PreToolUse deny / ask | Every guard decision is one line, `GUARD \| deny\|ask \| <hook> \| <command, path or URL>`, never file content; a Bash guard run by `bash-guards` logs under its own name. A denied call never reaches PostToolUse, so without it the harness's own blocks left no record: `grep ' | GUARD | ' ~/.claude/logs/audit.log`. A call a [mod](known-limitations.md) answers itself reaches neither the guards nor PostToolUse, so it leaves no line at all. |
| `audit` | PermissionDenied | Logs a call auto mode refused: `DENIED \| <tool> \| id=<tool_use_id> mode=<permission mode> \| <command, ws URL or path> \| <reason>`. The id comes before the command, which can hold ` \| `, so a reader can join on it. Log-only: it emits no `retry`, so the denial stands. |
| `audit` | PostModelSwitch | Logs `model_switch \| <from> -> <to>` when a session changes model, since no other line records which model was running. Also prints a one-line `systemMessage` asking you to run `/doctor prompt-audit` in an interactive session, which reviews CLAUDE.md, rules and skills against the new model and changes nothing until you accept. No other event prints it, and it adds no process (a literal `printf`). |
| `audit` | ConfigChange | Logs any settings file modified mid-session |
| `audit` | PostToolUse → `mcp__.*` | Logs every MCP tool call: the tool name and the *names* of the fields it was called with, never their values (a `send_message` payload carries the message body). No PreToolUse guard inspects MCP calls, so this line is the only record one happened. It is a census, not a control: read it with `grep ' | mcp__' ~/.claude/logs/audit.log` to see which connectors actually get used before deciding what to guard. |
| `audit` | PostToolUse → Agent/SendMessage | Logs each subagent spawn (`type`, `model` or `inherit`, `isolation`) and each peer message (`to`, character count, `notify_when_idle`). Never the prompt, description, summary or message body. Evidence for subagent model choices and a sender-side trail for work handed between sessions: `grep -E ' \| (Agent|SendMessage) \| ' ~/.claude/logs/audit.log`. |
| `audit` | PostToolUse → Artifact/ArtifactData/ArtifactComments | Logs each publish, database write and comment action: `action`, `url`, the published file's path, `collection`/`doc_id`, `thread_id`. Never page content, `data`, or comment text. Since 2.1.268 `WebFetch` rules no longer cover these tools, so this is the only record of what went to claude.ai. |
| `audit` | SessionEnd | Logs a session-end line **once per session**: session id, why the session ended (`clear` / `logout` / `exit`), and `turns=` when the payload carries `num_turns`, else `n/a` (cost isn't exposed to hooks). It does not read the transcript: `jq -s` over a 116 MB one took 1.27 s and 430 MB on one Mac (CLI 2.1.332, 2026-11-25), and a work Mac with larger ones logged no session-end line from 11-18 to 11-26. One jq reads the fields, and the entry sets `"timeout": 10`. Previously wired to `Stop`, which fires at *every* turn end and so wrote a mislabelled `session_end` line per turn. The hook still accepts `Stop` if you rewire it. |

All entries go to `~/.claude/logs/audit.log` (`0600` perms, rotated at 10 MB, 5 backups retained).

## Advisory checks on writes

Both run on PostToolUse, after the write has happened, so they cannot block it;
their notes go back to Claude while the edit is still in context. A finding
exits 2, which Claude Code shows as "hook reported a problem" and hands to the
model. Both exit quietly when jq is missing.

Two `memory-lint` findings are about the state between two writes, so they wait
for the end of the turn ([`memory-lint-stop`](#advisory-checks-on-writes), below):
a memory with no `MEMORY.md` line yet (the file is written first, the line
second), and a handoff whose `STATE:` stamp is older than the write (the body is
edited first, the stamp second). PostToolUse records `epoch path` in
`~/.claude/state/sessions/lint-pending/<session id>` with a builtin `printf`.
Stop reads the list once, reports what is still missing, and empties it. An
interrupted turn never reaches Stop, so session-start deletes lists over a day
old once per daily measurement.

| Hook | Event | Behaviour |
|---|---|---|
| `memory-lint` | PostToolUse → Write/Edit/MultiEdit | On a file under a `memory/` folder: name matches filename, a valid type, a state-free description, a `verify:` block on any in-flight claim, link typos, an index line in the right tier. See [memory.md](memory.md). On a file under a `trackers/` folder, only a handoff: a file of at most 20,000 bytes (`TRACKER_LEDGER_BYTES`), with no `<name>-archive.md` beside it, marked by a `STATE:` or `Crons:` line or a `## Next on restart` heading. A file there named `*-handoff*.md` (any case) that passes the size and archive tests but has none of those markers gets one finding, saying so and to add them if it is a handoff or leave it if not; no size, heading or stamp finding until it is marked. A file marked only by a `STATE:` or `Crons:` line, not named `*-handoff*.md`, with no heading starting "Next on restart" and not both a Scope and an Owed heading (in any case), is a weak mark: silent when a `*-handoff*.md` beside it (not an archive) names it by its whole filename, otherwise one finding, saying to give it the five headings if it is a handoff, or, for a ledger, to rename `STATE:` to `Updated:` and move its `Crons:` block into the handoff. A weak mark gets no size, stamp or `Crons:` finding and no Stop check. It checks the five headings once each and in order, at most 5,000 bytes (`TRACKER_MAX_BYTES`), the `STATE:` stamp against the clock and the `Crons:` lines, and flags a line that tells a session to read a ledger over 20,000 bytes beside it first. Every other file there (ledgers, reports, logs, archives) is not linted on its own writes, and no finding says to cut, overwrite or `--write`: a folder of trackers may have no other copy. `CLAUDE_TRACKER_LINT=off` in settings.json `env` turns the tracker lint off. `tracker-prune.py FILE` lists a ledger's settled rows; `--write` moves them to `<name>-archive.md` under a folder lock, and a run that fails leaves a row in both files, never neither. |
| `memory-lint` | PostToolUse, what it hands the model | A new `feedback_` memory in a store with principle hubs gets the hub advice as `hookSpecificOutput.additionalContext` with exit 0: advice, not a problem notice. A `STATE:` stamp ahead of the clock or not a UTC time is reported at the write; an old one waits for Stop. One jq reads the tool name, path and session id (it was two, three when it stamped `originSessionId`); recording a pending entry starts no process on bash 5, and none for a memory on bash 3.2. A handoff entry asks `date` on 3.2, which that write already outweighs. |
| `memory-lint-stop` | Stop | Reads the session's pending list. A memory still with no line in `MEMORY.md` or `MEMORY_ARCHIVE.md` and a handoff whose `STATE:` is more than 5 min older than the write recorded for it (the write's time, not Stop's) are reported once as `hookSpecificOutput.additionalContext`, which continues the turn as Stop hook feedback with no error notice; `decision: "block"` would show a hook error for advice. Silent and empty when `stop_hook_active` is true (the list stays for the next Stop). With nothing pending it starts no process and loads no `lib.sh`; with a list, one jq, and only when a handoff is on it. Synchronous, unlike the `session-snapshot` Stop entry beside it. |
| `comment-budget` | PostToolUse → Edit/MultiEdit/Write | Flags a comment run that this edit grew past 6 lines (`MAX_RUN` in the hook); a long block the file already carried stays silent. Steps aside in a repo that ships its own `.claude/hooks/comment-budget.py`. |

## Context & continuity

| Hook | Event | Behaviour |
|---|---|---|
| `session-start` | SessionStart | On every start, writes `setopt no_nomatch no_equals` for zsh into `$CLAUDE_ENV_FILE`, which Claude Code sources before each Bash call and nowhere else, so an unmatched glob (`ls x* 2>/dev/null`) or `=word` no longer fails a call written for bash while interactive shells keep their options (`CLAUDE_ZSH_OPTS=off` skips it). On resume, compact and fork, injects git branch, status and last 5 commits (the CLI's own gitStatus covers startup and clear). On `source=resume`, also diffs each file the prior session edited against a content-hash snapshot and surfaces any drift (file reverted, missing, or HEAD moved) so Claude re-verifies before trusting the prior transcript's narrative. On every start, names the session host when its binary no longer exists (a CLI upgrade under a running background session: [known-limitations.md](known-limitations.md)). Once per measurement, so once per stamped run (a day apart when scheduled), again after each harness install, and again when the installed `disk-space.py` is newer than the stamp (`transcripts --apply` and `--restore` also update its idle count), warns when `~/.claude/jobs` passes 50 GB or the Bazel output root 100 GB (`CLAUDE_DISK_WARN_JOBS_GB`, `CLAUDE_DISK_WARN_BAZEL_GB`), and names `python3 ~/.claude/disk-space.py report` or `bazel`. `report`, on demand only, also lists each transcript past that size with its last write, who has it open (a pid from `lsof`, or idle days, or `?` when lsof cannot tell, never idle then) and the date Claude Code removes it (last write plus `cleanupPeriodDays` from settings.json, default 30); it deletes none, since a transcript is still read after its session ends (`claude --resume`, permission-friction, session-census, spend-report). From the same measurement, once each: on resume or compact, when this session's transcript is listed (150 MB or more, `CLAUDE_TRANSCRIPT_WARN_MB`), its size and compaction count, with the handoff to write (`trackers/<name>.md` in the working-agreement shape) and a restart; on any start, how many transcripts past that size and idle 30 days or more the stamp counted, up to that many and the GB they hold, pointing at `disk-space.py transcripts` (a notice about disk space; it counts as the listing does, but without `claude`, so a job live by pid alone may be counted though the listing keeps it); and on any start, when 1 Bash call in 10 waited over 1 s for its slowest guard (the p90 over the last 200 calls in the guard timing log; `CLAUDE_GUARD_P90_WARN_MS`), the `doctor.sh --latency` command. It reads `~/.claude/state/disk-usage`, which a run of `harness-update.sh` writes with `disk-space.py stamp` (daily only after `~/.claude/harness-update.sh --schedule`, which `install.sh` does not add), and sizes nothing itself; a stamp over two days old says nothing, and `harness-checkup.py` reports a missing schedule and an old stamp. Because a machine that runs only background sessions never shows these notices, `harness-update.sh` itself, on a run that writes the stamp (daily once scheduled), posts a desktop notification (title "Claude Code harness", as `notify.sh` does) after a stamp it wrote, once for each of these that was not true at the previous stamp: jobs or Bazel past their limits (read from settings.json `env`, since launchd does not pass it, else the process env, else 50 and 100 GB) or any idle transcripts counted. The previous state is `~/.claude/state/disk-notified`, one `jobs=`, `bazel=` and `idle=` flag each, written only by `harness-update.sh`; a missing file reads as all 0, so the first run notifies once for what is over, and slow guards are never notified. The four machine-wide notices (the release nudge, disk, idle transcripts, slow guards) claim and print only on an attended start, where `CLAUDE_CODE_SESSION_ATTENDED` is not `0` (unset counts as attended, since the variable is undocumented); then stdout is one JSON object: the notices as `systemMessage`, which a terminal shows, and everything the hook prints as `additionalContext`, which the model reads (plain stdout reaches only the model). A background or `claude -p` start claims none, so a notice goes to a start that can show it; without `jq`, or with no notice to show, the output is plain text as before. This session's transcript notice and the housekeeping (index reorder, pending-list prune, timing-log rotation) run on every start. Measured on a work machine with CLI 2.1.331: an agent-view start ran SessionStart twice, first in a pre-started spare process whose output went nowhere and then in the kept one, so the first run could use up a claim unseen; the variable was 1 for a terminal start and 0 for both agent-view runs; a `systemMessage` showed in a terminal. Measured on a Mac with CLI 2.1.332: a clean-environment `claude -p` start read the variable as 0, and `additionalContext` in that JSON shape reached the model. Why: [long-running-sessions.md](long-running-sessions.md). |
| `session-start` | SessionStart, the handoff to pick up | On startup, `/clear` and after a compaction, one line with the path and `STATE:` of the last handoff this session wrote. `memory-lint` records it at the write, in `~/.claude/state/sessions/handoffs/`, by job folder and by session name. Both match exactly or nothing is said. A foreground session that was never named (`-n`, `/rename`) has neither, so nothing is said after its `/clear`. `CLAUDE_TRACKER_LINT=off` records nothing |
| `tcc-check` | PostToolUse, PostToolUseFailure → Bash | When a Bash call prints an `Operation not permitted` error line (`x: Operation not permitted` from BSD tools, bash, git, Go and Rust, zsh's `(eval):1: operation not permitted: x`, python's `PermissionError: [Errno 1]`, node's `EPERM`) for a path in `~/Desktop`, `~/Documents`, `~/Downloads` or iCloud Drive, absolute, `~/`, or relative to the cwd or a `cd` in the command, or for no path while one of those is in such a folder (getcwd), says that this is macOS privacy control, quotes the line, names a session host whose binary an upgrade deleted, and gives the fix. A line naming only paths elsewhere, or quoting an error (in backticks, after grep -n's `file:line:`), stays silent; a log line printed whole still fires. A call that fails goes to PostToolUseFailure, with its output in `.error`, not to PostToolUse, so it is registered on both. Synchronous (exit 2 with stderr is what reaches the model); on every other call it is one substring test on the raw payload, no jq. |
| `session-snapshot` | Stop (async), SessionEnd | Records the hashes of every file the session edited, plus `git HEAD`, to `~/.claude/state/sessions/<session_id>.json` (0600, keeps newest 50). Feeds the resume-drift check above. Async on Stop because it reads the whole transcript (2.2 s on a 40 MB one); the SessionEnd run catches the last turn if you quit right after it. Each SessionEnd hook gets 1.5 s unless its own entry sets `timeout`: another entry's timeout raises only the shared budget, up to 60 s (hooks page, read 2026-11-25; in a `claude -p` probe on CLI 2.1.331, a 3 s hook with no timeout of its own was cut off). So both SessionEnd entries set `"timeout": 10`. At 2.2 s per 40 MB, a transcript past about 180 MB (inferred) still outruns it; the async Stop run has recorded every turn but the last. |
| `pre-compact` | PreCompact | Backs up the full session transcript before compaction. Keeps one copy per session: an earlier copy no larger than the new one goes (each is a byte prefix of the next), a larger one (a truncated source) stays. Then the newest 20 within `CLAUDE_TRANSCRIPT_BACKUP_MAX_MB` (1000; 0 for no cap; the newest always stays), and none older than Claude Code's own `cleanupPeriodDays` (default 30). Touches only `transcript_*.jsonl` in its own folder. Why: [long-running-sessions.md](long-running-sessions.md). |
| `compact-keep` | PreCompact | Prints instructions for the compaction summary: keep Open, Owed, Settled and Next on restart, with exact paths and ids, and name the session's handoff file. Claude Code adds a PreCompact hook's stdout to the summary instructions only when it waits for the hook, so this one is sync, and loads no `lib.sh`, which exits 2 on a broken install and would block the compaction |
| `notify` | Notification | Desktop alert when Claude needs input, titled with the session name (`/rename`, else the generated title, else the folder) and carrying Claude Code's own message (async) |

## Memory kills and restarts

On 2026-12-19 a background session's mutation tests made a test read
`/dev/zero` with no end. macOS killed the Python process "due to low-swap" three
times in 20 minutes, at 91 to 99% of the compressor limit, and the Mac restarted
twice. The 137 showed only inside test output (`got=137`), so the session
committed a minute later, and after each restart Claude Code resumed the work
without asking. Three controls answer that.

| Control | Where | What it does |
|---|---|---|
| Memory monitor | `bin/mem-monitor.py`, a launchd agent (macOS only) | Reads `vm.compressor.pages_compressed`, its limit and `kern.memorystatus_vm_pressure_level` in-process every 5 s, every 1 s above 10% of the limit; a poll starts no process. At 10%, or pressure warning or worse: finds the largest process by footprint, names its session (`CLAUDE_CODE_SESSION_ID` in its environment, else its parent chain up to a `claude` process and that process's `~/.claude/sessions/<pid>.json`), notifies through `notify.sh` with the session, command, pid, GiB and `kill <pid>`, and writes `state/kill-latch/<session id>`. At 40%, when that process is in a session and holds more than half of what the compressor holds: `SIGSTOP`, and an alert that stays until dismissed, naming `kill -CONT <pid>` and `kill <pid>`. It never signals a `claude` process. `CLAUDE_MEM_MONITOR_PAUSE=off` (its environment, or settings.json `env`, since launchd passes it none) keeps it to alerts. Every 30 s it copies each session's `status` into `state/session-status/<session id>`, since the session files are gone after a restart |
| Stop on a kill | `tcc-check` (PostToolUse, PostToolUseFailure on Bash), `git-guard`, `session-snapshot` | Two triggers, never output text: the session's kill latch, and a failure whose `.error` starts `Exit code 137`. Either exits 2 telling the model the call was killed, not to re-run or commit, and to end the turn and report; the monitor's last alert is quoted. A 137 writes the latch too. While it stands, `git-guard` denies any git command naming `commit` or `push` for that session. Stop removes it (`session-snapshot`); it expires after 6 h, since Stop does not fire on an interrupt. Any error reading it fails open |
| Resume check | `session-start`, `bash-guards` | Each start stamps the boot id (`sysctl -n kern.bootsessionuuid`, or `/proc/sys/kernel/random/boot_id`) in `state/boot/<session id>`. A changed one, with the session's last copied status busy or not copied: on macOS a latch, `state/reboot-latch/<session id>`, has `bash-guards` deny Bash and Monitor until the turn ends; the model is told the time of the restart, to list what was in flight and to ask the user before restarting it; and one desktop notification goes out per boot. Idle: one line of context. Linux: the text, never a deny |

Cost on the hot path: with no latch on the machine, `tcc-check` adds a glob and
two substring tests and starts nothing (`tests/host-binary.test.sh` counts it), and
`bash-guards` one file test on a session id its one jq already read
(`tests/guard-execs.test.sh`). A start on macOS runs one `sysctl`. The monitor's
reads, measured on the 8 GB Apple M2 where the kills happened (macOS 27.3, 2026-12-19,
`python3 bin/mem-monitor.py --bench`): 1.57 µs a sysctl read, 7.4 µs a poll, 2.2 ms
to scan the 428 processes it could read of 714, 10.2 MB footprint.

## Readability

| Hook | Event | Behaviour |
|---|---|---|
| `plan-to-html` | PreToolUse → ExitPlanMode | Renders the proposed plan as a styled HTML file and opens it in your browser, so long plans are comfortable to read before you approve/reject in the terminal. Runs `async`, so it never blocks or delays the approval prompt. Markdown is base64-embedded (no escaping can break the page) and decoded as UTF-8 client-side via [marked](https://marked.js.org/) and rendered with a GitHub-dark theme plus [highlight.js](https://highlightjs.org/) syntax highlighting for fenced code. The page loads `marked`/`highlight.js` from a CDN, so it is not fully self-contained, and falls back to readable raw markdown when offline. Plans authored as a **full HTML document** are served verbatim (no double-wrap). Output lands in `~/.claude/plans-html/` (newest 50 kept), and the session's latest plan is linked from the status line. |

## Status line

`bin/statusline.sh`, installed as `~/.claude/statusline.sh`, shows model and
effort, repo and branch, context, tokens, cost and duration, lines changed,
rate limits, and the plan and workflow links as clickable OSC-8 hyperlinks. The
`wf` link is the newest script this session's Workflow runs saved, which Claude
Code writes to `workflows/scripts` in the session's folder beside its
transcript; it opens in your editor (auto-detects VS Code, Cursor or Zed;
override with `CLAUDE_EDITOR_URI`). It
also warns `cold: next msg re-caches Nk` when upstream's
`prompt_cache.expires_at` has passed and `recache_tokens_if_cold` is at least
100k: the first message after the cache goes cold re-sends everything at write
price. It re-runs every 300 s (`refreshInterval`) so a terminal left open
overnight shows it before you type. The model is followed by the live effort
level (yellow at `low` or `medium`), plus `fast` and `no-think` when those
apply, because 2.1.280 started new models at their default effort without
saying so.
