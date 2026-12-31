# Install, installed files and tests

What `install.sh` does, what it leaves in `~/.claude`, and how the harness is
tested. Moved from the README.

## Requirements

macOS or Linux with bash, `jq` (the guards fail closed without it), `gh`,
`python3` (for `tools/hook-bench.py` and `bin/permission-friction.py`; 3.10 or
newer with a TOML reader for the comms-hub and skill-forge skills) and `claude`.

```bash
git clone https://github.com/AdityaRon/claude-code-harness.git
cd claude-code-harness
bash install.sh
```

Updating a machine after that: [releases.md](releases.md#updating-a-machine).

## What the installer does

- Merges into any existing `~/.claude/settings.json` (user keys preserved, allow/ask/deny lists unioned, hooks owned by harness). Details in [customization.md](customization.md#what-an-install-keeps).
- Backs up the previous file as `settings.json.bak.<timestamp>`, and keeps the newest 10 (`CCH_KEEP_BACKUPS` changes the count).
- Folds in machine-local allow/ask/deny rules from `~/.claude/local-settings/*.json` (see [customization.md](customization.md)).
- Clones claude-code-skills into `~/.claude/skills-src` at the release
  `config/skills.pin` names, verifies its commit and runs its `install.sh`
  (`bin/skills-sync.sh`). If that fetch fails, the installed skills stay as
  they were, the install says so and finishes, and `harness-update.sh` retries.
- On macOS, installs the memory monitor (`bin/mem-monitor.py`) as a KeepAlive launchd agent, `~/Library/LaunchAgents/com.claude-code-harness.mem-monitor.plist`, booted out and bootstrapped again on each install so the new copy runs, the bootstrap waiting until launchd has let go of the old one (up to 10 s a try, three tries, so about 32 s at most); each `harness-update.sh` run (not `--check`) also reloads it when launchd no longer lists it, and notifies when that fails ([hooks.md](hooks.md#memory-kills-and-restarts)). It runs under `/usr/bin/python3`, the Command Line Tools' Python, which the harness's git on macOS already needs, not whichever `python3` PATH finds: a pyenv shim or a Homebrew Python can go away. Without the Command Line Tools that path is a stub that offers to install them, so the agent is skipped, and one left from an earlier install removed, when `xcode-select -p` fails (the stub is then never run) or `/usr/bin/python3 -c 1` fails; install prints which, and `doctor.sh` says it too. Since `harness-update.sh` runs install unattended, a skip for either reason, or a failed `launchctl bootstrap`, also posts one desktop notification through `notify.sh` naming why and `doctor.sh --smoke` (with `jq`; none for the opt-out marker below). A `HOME` that is not the user's own (a test's) gets the plist and no load, and no notification. Linux skips it. `doctor.sh` says when it is not installed, has no heartbeat in 3 minutes, could not read its memory gauges at its last poll, or finds Claude Code's session files changed shape. Once a monitor has run (its heartbeat exists) and is not turned off, an attended `session-start` says so too, once a day, with one line of context telling the model to tell the user and one notification: its plist gone, its heartbeat over 10 minutes old, or its last poll without the gauges. To remove it and keep it off: `bash install.sh --uninstall-mem-monitor`, which boots it out, deletes the plist and writes `~/.claude/state/mem-monitor.off`; every later `install.sh` and `harness-update.sh` run then leaves it off (and removes a plist it finds), and `doctor.sh` stops asking for it. To turn it back on, delete that file and run `bash install.sh`.
- Runs `doctor.sh` to verify every hook after install.
- Removes from `~/.claude` a file deleted in a commit between the last install's and HEAD, when install wrote it and nothing uses it. All of these must hold: the clone is its own git repo; HEAD descends from the last install's commit; this install writes no file of that name in any case; the file is a plain file, not reached through a symlinked folder outside `~/.claude`, with the bytes it had at that commit; and nothing names its basename: a `*.json` at the top of `~/.claude`, `~/.claude.json`, the shell startup files (`~/.zshrc`, `~/.zprofile`, `~/.zshenv`, `~/.bashrc`, `~/.bash_profile`, `~/.profile`), any file under `~/.claude/commands` or `~/.claude/agents`, a `*.sh`, `*.py`, `*.md` or `*.toml` under `~/.claude` (outside projects/, logs/, jobs/, state/, todos/ and shell-snapshots/), `crontab -l` or `~/Library/LaunchAgents/*.plist`. The search is for text, so a path built at runtime, such as `$(echo old).sh`, is not found. Any other such file stays, and the report at the end names it with the reason, and for a name found, where. A first install, or one whose clone lacks the last install's commit, removes nothing. `harness.version` is written last, so an install that stops early reports and removes from the same commit next time.

Then open Claude Code and run `/hooks` to confirm everything is registered.

**zsh's options.** session-start puts `setopt no_nomatch no_equals` in each
session's `$CLAUDE_ENV_FILE`, so Claude's zsh reads an unmatched glob and
`=word` as bash does. If a Bash call still fails with `no matches found`
(a Claude Code version that does not source that file, or hooks turned off),
the same effect from `~/.zshenv`, for Claude's shells only:
`[[ -n $CLAUDECODE ]] && setopt no_nomatch no_equals`.

**On a new machine**, put the machine-local files in place before
`bash install.sh`: rules in `~/.claude/rules/local-*.md`, and allow rules for
work tools and hosts in `~/.claude/local-settings/<name>.json`. This repo is public and
ships neither, so they come from wherever you keep them, such as the repo that
holds your work skills. A machine that already has its rules in
`settings.json` keeps them, because the merge never removes an allow rule.

## A fork, or a fresh copy

Clone your own copy instead, then run `tools/fork-setup.sh` from it. It reports
what GitHub needs before this repo's workflows run: Actions on, the workflows
GitHub turns off on a fork back on, Actions allowed to open pull requests
(Release and Upstream drift open them), and the `CLAUDE_CODE_OAUTH_TOKEN`
secret. `tools/fork-setup.sh --apply` turns on what is off; the secret you set
yourself, with `/install-github-app` in Claude Code.

## File layout after install

As written by `install.sh`, plus what the hooks and
`harness-update.sh` write as they run.
Paths inside `~/.claude` are flat: every file in the repo's `bin/` lands at
`~/.claude/<name>`, and `tools/` stays in the clone. The grouping in
[layout.md](layout.md) is for reading the repo, not for the installed tree.

```
~/.claude/
  settings.json            ← merged with harness defaults (user keys preserved)
  settings.json.bak.<ts>   ← one per install, newest 10 kept
  hooks/                   ← every hooks/*.sh and hooks/lib/*.sh, by glob; beside them your
                             bash-guards.skip, if you make one: Bash guards to switch off (guards.md)
  statusline.sh            ← model, repo:branch, context, tokens, cost, rate limits, plan and wf links
  memory-verify.sh         ← checks memories against GitHub; run on demand, not a hook
  memory-fix.sh  memory-index.sh  memory-provenance.sh
  session-route.sh         ← which session owns this PR
  net-allowlist.sh  sandbox.sh  sandbox-trial.sh
  spend-report.py          ← what sessions, subagents and loop ticks cost; comms-hub's tick runs it daily;
                             each run of harness-update.sh has it write the last two closed weeks' totals
                             it lacks into state/spend-weeks/ (no session, project or prompt), once each; a saved week
                             is redone when a model it left unpriced has a price now, unless its transcripts are
                             partly gone: then its `not_redone` names the model (delete that to retry)
  disk-space.py            ← what job folders and Bazel output bases hold; a run of harness-update.sh
                             writes its stamp (daily only once `harness-update.sh --schedule` is set up), and again after each install, into state/disk-usage (sizes, idle transcripts of 150 MB
                             or more, the guards' p90), which session-start reads; report also
                             sizes ~/.claude/projects and pre-compact.sh's copies;
                             prune, clone and bazel --sweep delete by digest, behind ask rules
                             after a stamp it wrote, so only on a run of it, harness-update.sh posts one desktop notification per
                             condition that was not true at the previous stamp (jobs or Bazel past their limit, idle
                             transcripts), edge-triggered through state/disk-notified; background-only machines see no
                             session-start notice
  claude-json-keys.py      ← installMethod, numStartups, skill and plugin usage numbers and MCP server names from ~/.claude.json, and how many names it left out
  tracker-prune.py         ← moves a tracker's settled rows to <name>-archive.md; a dry run unless --write
  permission-friction.py  hook-latency.py  hooknames.py
                           ← which guard asks cost the most, and each hook's wall time, from transcripts;
                             hook-latency.py --by-release groups guard times by the release installed
                             then, from state/install-history, a line install.sh appends each install
  harness-checkup.py       ← the three largest costs on this machine, from the tools above and
                             each memory index, then week over week from state/spend-weeks/;
                             no network, no prompt text, no dollar amounts
  relocate-clones.sh       ← moves a clone out of ~/Desktop, ~/Documents or ~/Downloads
  mem-monitor.py           ← macOS: the launchd agent that, under memory pressure, pauses a
                             session's process at half of RAM or more, alerts and latches
  harness-update.sh        ← moves this machine to the newest release
  harness-update.conf      ← with_cli=1 or 0, from --with-cli or --no-cli
  harness-src/             ← harness-update.sh's own clone, made on its first run
  harness.version          ← version, commit, the clone it came from and its origin, install time
  skills-sync.sh           ← installs the claude-code-skills release skills.pin names
  skills.pin               ← that release's URL, tag and commit, from config/skills.pin
  skills-src/              ← skills-sync.sh's clone of claude-code-skills, at that tag
  skills/                  ← written by that clone's install.sh, never by this repo's:
                             memory-audit, memory-archive, pr-review, comms-hub (with its panel mod),
                             slack-draft, harness-checkup, agent-run-forensics,
                             skill-forge (its templates go to ~/.local/share/skill-forge/)
  skills.manifest  skills.version  ← what claude-code-skills' install.sh wrote, and its release
  rules/*.md               ← copied from rules/; local-*.md and other files left alone
  local-settings/*.json    ← yours, read by install.sh and network-guard
  logs/
    audit.log              ← append-only audit trail, created 0600, rotated
    guard-timing.log       ← each Bash guard's seconds, status and decision per call, rotated at 10 MB
    harness-update.log     ← scheduled update runs
    harness-update-doctor.log  ← the doctor run the last update was gated on
    install-doctor.log     ← the doctor run the last install.sh verified with
    mem-monitor.log        ← the memory monitor's starts, alerts and pauses (macOS)
  transcripts/
    transcript_<trigger>_<ts>_<session>.jsonl  ← pre-compact backups: one per session, newest 20, 1000 MB
  state/
    sessions/<session_id>.json  ← per-session edit snapshot, 0600, newest 50 kept
    sessions/memory-index/      ← when session-start last reordered each memory index
    plans/<session_id>.path     ← pointer to the session's latest rendered plan (statusline link)
    harness-latest              ← newest release harness-update.sh fetched
    cli-upgraded                ← harness-update.sh's last CLI upgrade and the pids it cut off
    effort-high.migrated        ← the one-time move of an installed xhigh effortLevel to high has run
    local-settings.merged       ← the local-settings fragments install.sh last merged; harness-update.sh runs it again when they change
    kill-latch/<session_id>     ← a memory kill for that session: tcc-check stops the turn, git-guard denies commit, push and
                                  gh pr merge; latch-lift removes it at the user's next prompt once the model was told, or 6 h
    reboot-latch/<session_id>   ← macOS: the machine restarted while that session was busy; bash-guards denies Bash and Monitor
                                  until the user answers (latch-lift), or 6 h
    mem-monitor.off             ← install.sh --uninstall-mem-monitor: installs and updates leave the memory monitor off
    boot/<session_id>           ← the boot the session last started in, for session-start's restart check
    session-status/<session_id> ← its status (busy, idle, ended), boot, name and cwd, copied by mem-monitor every 30 s
    mem-monitor/                ← heartbeat, last-alert, and contract: whether the session-file fields it reads were there;
                                  session-start's start-notice claim (one a day) and start-clock (bash 3.2's time)
  plans-html/
    plan-<ts>.html         ← rendered plan, opened in browser, newest 50 kept
```

## Rules and skills it installs

Rules go to `~/.claude/rules/` and load in every session in every project:

- `prose-and-comments.md`: length, voice, and the reader.
- `collaboration.md`: before replying, and handing work back.
- `working-agreement.md`: keep going, evidence, cost, finishing the loop.
- `environment.md`: git and Claude Code facts that hold on this machine.
- `python-tests.md`: path-scoped, so it loads only when Claude opens Python or a
  file under a `tests/` folder.

Skills come from [claude-code-skills](https://github.com/AdityaRon/claude-code-skills)
at the release `config/skills.pin` names, installed by that repo's `install.sh`:
`memory-audit`, `memory-archive`, `pr-review`, `comms-hub`, `slack-draft`,
`harness-checkup`, `agent-run-forensics` and `skill-forge`. Each one's protocol
and tests are there. If the fetch fails, the
skills already installed stay as they were, `install.sh` says why and finishes,
and `harness-update.sh` retries at its next run. A machine whose
`HARNESS_UPDATE_URL` names another clone of this repo sets `HARNESS_SKILLS_URL`
to a clone of that one.

They were split out of this repo at 6699a5c: comms-hub and slack-draft (one session speaks
on Slack for all of them, with a panel mod beside its chat), skill-forge (one
skill per recurring question in a new job), pr-review, memory-audit and
memory-archive. Their protocols, tests and changelog are there.

- `config/skills.pin` names the release this harness installs: its URL, tag and
  commit. `install.sh` and `harness-update.sh` both install it through
  `bin/skills-sync.sh`, so `harness-update.sh` stays the one entry point.
  `HARNESS_SKILLS_URL` points at another clone of it, as `HARNESS_UPDATE_URL`
  does for this repo; `HARNESS_SKILLS_CLONE` moves `~/.claude/skills-src`.
- That repo's `install.sh` owns `~/.claude/skills` and skill-forge's templates in
  `~/.local/share/skill-forge/`, and records what it wrote in
  `~/.claude/skills.manifest`. This repo writes nothing there and removes nothing
  there (`tools/pickup-report.sh`).
- Several skills run tools this repo installs in `~/.claude`: `memory-verify.sh`,
  `memory-index.sh`, `session-route.sh` and `spend-report.py`.
- `bash doctor.sh --skill comms-hub` runs that skill's prerequisite check from
  `~/.claude/skills-src`.

## comms-hub's config and state

Neither lives in a repo or in `~/.claude`, and no `install.sh` creates either:

- Config: `~/.config/comms-hub/config.toml` (`$XDG_CONFIG_HOME` is honoured),
  written by `hub.py init` (in `~/.claude/skills/comms-hub/bin/`, run with the
  Python that `python.sh` beside it prints) from the example beside the skill,
  with your GitHub login and this machine's time zone filled in; it refuses to
  overwrite one. It holds your logins, Slack ids and session names, so it never
  goes in a repo.
- State: `~/.local/state/comms-hub/` (`$XDG_STATE_HOME`, or `state_dir` in the
  config): the daily log, the messages as sent, the Slack snapshot, the gate's
  pass records, the drafts held between ticks, the session's preflight record
  and the feedback backlog.

If you keep your home directory's dotfiles in git, ignore both:

```gitignore
.config/comms-hub/
.local/state/comms-hub/
```

Then `bash doctor.sh --skill comms-hub` (from `~/.claude/skills-src`) checks every prerequisite: `gh` signed
in as the config's login, Python 3.10+ with a TOML reader, `jq`, a connected
Slack MCP server (any server whose name contains `slack`, added with
`claude mcp add` or `/mcp`), SendMessage and ListAgents not denied, and the
comms session's own record of its tools and trigger. The last one fails until
the comms session has run step 0 of the skill once; the others are fixable
before that, on macOS or Linux, and each failure line says how.

## Testing the harness

```bash
bash doctor.sh
```

Runs every test in `tests/*.test.sh` and prints a summary. The suite covers known bypass attempts (symlinked dotfiles, quoted paths, commit messages containing trigger strings, `git -c`/`-C` global-option prefixes, shell-body git aliases, interpreter inline-code escapes and heredocs, combined interpreter flags, `@file` upload variants, stage-then-exfil copies, and mutating HTTP methods), a **fail-closed** check that every Bash/file guard denies when jq is unavailable, the plan-renderer (UTF-8 round-trip, script-injection containment, retention cap), and the settings merge (`config/merge-settings.jq`: that a stale `defaultMode` is replaced, allow/deny lists are unioned, user keys survive, and re-running the installer is a no-op).

The skills' own suites run in claude-code-skills. Three suites here read the skills at the pinned commit, from `$CCH_SKILLS_CLONE` or `~/.claude/skills-src`: `tests/skills-sync.test.sh` (harness v1.4.2 upgraded to this tree leaves `~/.claude/skills` byte for byte), `tests/token-shapes.test.sh` (comms-hub's draft gate and skill_lint against the secret scanner) and part of `tests/heredoc-openers.test.sh` (skill-forge's heredoc reader against bash). Without a clone they skip, except in CI, which clones it.

`.github/workflows/skill-triggers.yml` runs `tools/skill-triggers.py`: for each skill's `triggers.toml` (in claude-code-skills) it runs `claude -p` on each prompt in a fake HOME holding the pinned release, and checks that the first tool call is, or is not, the Skill tool naming that skill. It runs weekly (Monday 07:41 UTC: the pinned release, `runs` 1, every skill) and on dispatch (inputs `ref`, `runs` from 1 to 5, `only`); there is no push or PR trigger, and runs queue one at a time. The baseline, every case 5 times on 2026-12-09 (run 48283582136), exited 0: no case was wrong twice. A case wrong once is reported flaky, which exit 0 allows; that run's report lists any. The CLI runs with a scrubbed environment (the token and the minimum to start) and is killed at any tool call that is not the Skill tool, first or after a Skill call. The report is public, so it holds short categories only; detail goes to the job log. It uses the existing `CLAUDE_CODE_OAUTH_TOKEN` secret, only in the run step, and costs about $0.055 per `claude -p` call in CI (the baseline's $6.65 for at least 121 calls: 24 cases 5 times and the control once), so about $1.40 a week for 25 calls, plus 2 calls for each case wrong once. Exit 1 opens or comments on one issue, "skill triggers: a description stopped loading", and a full green run (every skill covered, none skipped, no `only`) closes it; exit 2 (not logged in, a timeout, a skill missing from the init event, or no case ran at all) is a red run only when dispatched. On a schedule, exit 2 or a step failing before the run opens or comments on "skill triggers: the weekly run could not run", and the next run of the pinned release and every skill that ran (exit 0 or 1, scheduled or dispatched) closes it. A green run is weak evidence: a clean HOME lacks the rules, memory and other skills of a real session. `tests/skill-triggers.test.sh` covers the tool against a stub `claude`.

A new suite sources `tests/lib.sh` for `pass` and `fail`. `bash doctor.sh --smoke`
runs the few in `tests/smoke.list` that name every wired hook, which is what
`install.sh` runs (`install.sh --full` runs all). A suite gets 30 minutes
(`CCH_SUITE_TIMEOUT`); the summary lists wall times slowest first and names a
suite stopped by a signal KILLED and one past its limit TIMEOUT, apart from
failures.

CI (`.github/workflows/ci.yml`) runs `doctor.sh` on both Linux and macOS, with
Python 3.12, lints the scripts and suites with `shellcheck`, and compiles every
Python file in a `python:3.9-slim` container on Ubuntu (3.9 is the oldest
interpreter the scripts run under, as macOS's `/usr/bin/python3` is), on each push and PR. On a
PR it also runs the hook benchmark against the base branch; see
[releases.md](releases.md).

GitHub sometimes never starts a macOS job and cancels it with "The job was not acquired by Runner". `.github/workflows/rerun-unstarted.yml` reruns such a run (failed jobs only, at most twice) when every job that did not succeed is one of those; a run with a job that started and failed, or a job cancelled by hand, is left alone.
