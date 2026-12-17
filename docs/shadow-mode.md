# Shadow mode

Step 4 of [#237](https://github.com/AdityaRon/claude-code-harness/issues/237).
Some guards and rules may no longer be needed now that auto mode's classifier
runs on every action. For two weeks they run in shadow mode: each one still
works out what it would have decided, writes that down, and decides nothing.
The call goes on to the permission rules and the classifier as if the rule were
not there. Step 9, on or after 2026-11-29, reads the report below and retires
or restores each one.

Only in auto mode. In any other mode (default, acceptEdits, plan,
bypassPermissions) no classifier stands behind the rule, so it decides live as
before. A headless probe on Claude Code 2.1.325 in default mode, with hooks
disabled and `Bash(python3:*)` allowed, ran `python3 -c 'print(6*7)'` with no
prompt; without that rule it needed approval. A payload with no
`permission_mode` (an older Claude Code, the bench corpus) counts as auto.
interpreter-guard's skip (below) is stricter: only a payload whose
`permission_mode` is exactly `auto` leaves it out.

## What is shadowed, and what covers it meanwhile

The list is `SHADOW` in [`hooks/lib/shadow.sh`](../hooks/lib/shadow.sh), one
entry a line. A guard's name covers every decision it makes; `guard:rule`
covers one rule.

| Entry | Cover while it is shadowed |
|---|---|
| `rm-guard:rf-elsewhere` | A recursive `rm` that is neither catastrophic nor of a folder near the top of home. `rm` has no allow rule, and auto mode drops `Bash(python3:*)`, so the classifier sees it. |
| `kubectl-guard:unknown-verb` | A verb on neither list. No kubectl allow rule matches one, and auto mode's classifier sees it. |
| `kubectl-guard:inline-*` | Auto mode drops interpreter allow wildcards such as `Bash(python3:*)`, so the classifier sees an inline script this guard cannot read. |
| `network-guard:` each ask but one | No allow rule covers curl, wget, scp, rsync or sftp, so the classifier sees each call. |
| `peer-redirect:redirect-uds` | Not a guard: it removes a prompt, so shadowing it leaves Claude Code's own `isolatePeerMachines` prompt. Auto mode's classifier refused 4 of 5 resends to a `uds:` path named only in a hook's deny (headless haiku, CLI 2.1.330, 2026-11-22; [permissions.md](permissions.md)). |

kubectl-guard's other verb rules left the list at step 9 (2026-12-17). On one Mac, from
2026-11-15 to 12-17 (`tools/shadow-report.py`), 26 cluster changes and 22 `exec`s
ran on the classifier's allow with no prompt; all 26 changes named a context, and
25 of them reached kubectl through a variable, a function or a path, or quoted for
a shell, ssh or xargs, where no native ask rule matches. So `mutating-verb`,
`subverb-change`, `exec`, `input-verb` and `ambiguous-var` ask again in auto mode.
`unknown-verb` stays off in auto mode: 27 of its 35 hits ran, mostly on words that
were no verb. Elsewhere it asks, since it also catches a change whose verb the guard
misreads (`kubectl --grace-period 0 delete`) inside an allowed `python3 -c`.

rm-guard's `rf-outside-scratch` left at step 9 too (2026-12-17), and is gone: it
denied every `rm -rf` outside the session's scratch folder. Over the same days the
classifier let 314 of 353 such calls on two Macs run, most in job, temp or build
folders; about 19 touched home, `~/.claude` or another part of the disk. A recursive
`rm` of a folder near the top of home, or in `~/.claude`, now asks in every mode. Any
other asks outside auto mode only (`rf-elsewhere`, on the list above).

interpreter-guard left the list at step 9 (2026-12-01): on its shadow log, the
classifier allowed 75 of its 99 would-be asks on the personal machine, and a
hand read of 74 found none harmful. `hooks/bash-guards.sh` now does not run it
when `permission_mode` is `auto` (`BG_AUTO_SKIP`), which also takes its time
off each call. Auto mode drops interpreter allow wildcards such as
`Bash(python3:*)`, so the classifier sees inline code. In every other mode it
runs and asks as before. A payload with no `permission_mode` (an older Claude
Code), which counted as auto and was shadowed, now runs it, and it asks.

These stay live:

- every network-guard deny (curl or wget into a shell, file uploads);
- network-guard's ask on a change to this machine's network allowlist. A lone
  `cp`, `mv`, `sed` or `echo` into `~/.claude/local-settings` matches an allow
  rule, so nothing else would read it, and a widened allowlist would also hide
  later asks from the shadow log;
- rm-guard's denies on catastrophic targets (`/`, `~`, `.`, a top-level folder);
- every env-guard deny (`printenv`, `export -p`, reading `.env`, `nc`, …). A bare
  `env` was shadowed until #237 step 9 restored it: in auto mode the classifier
  ran an `env | grep | sed` that printed a session token, 1 of 10 would-be denies
  on one Mac from 2026-11-15 to 11-30 (the other 9 were benign);
- git-guard's broad `git add` deny. `Bash(git add:*)` is allowed, so nothing
  else would read the call;
- every fail-closed deny: a payload that does not parse, no jq, a guard that dies;
- kubectl-guard's changes and `exec`, above, and its credential reads: `get` or
  `describe` of a Secret in any case or spelling, `--raw` secrets paths, `config
  view --raw` or `--flatten`, and a `get` kind from a variable, a substitution or
  xargs. A 2.1.325 headless probe ran `get Secret`, `get SECRETS` and `describe
  secret` with no prompt, because each matches a read allow rule and no ask rule
  (native rules are case-sensitive, and none covers describe);
- kubectl-guard's `dynamic-verb`: kubectl behind a function (`k(){ kubectl "$@"; }`,
  seen 7 times on the work machine) hands its verb over as `"$@"`, so
  `k get secret` never reaches the credential rules, and no probe has shown the
  classifier stops it when the user did not ask for it. It asks on wrapper
  reads too: 14 such asks in 30 days on that machine;
- the floor that turns an unreadable command into an ask, in rm-guard, env-guard
  and kubectl-guard;
- every guard not named above.

A shadowed hit does not end its guard. The guard goes on as if the rule were
not there, so a shadowed `scp` before a `curl … | sh` still denies on the pipe.

`~/.claude/hooks/bash-guards.skip` still wins: a skipped guard does not run,
so it writes nothing to the log either.

## The log

`~/.claude/logs/shadow.log` (`CLAUDE_SHADOW_LOG`) gets one JSON line for each
guard on each call, written for the first hit only:

```json
{"ts":"…","session_id":"…","tool_use_id":"toolu_…","permission_mode":"auto",
 "guard":"network-guard","rule":"remote-copy","reason":"…","would":"ask",
 "tool":"Bash","command":"scp a.txt u@h.example:/x"}
```

The command and reason are cleaned as `audit.sh` cleans a field: one line, no
control bytes, at most 200 characters for the command and 300 for the reason,
with secrets redacted. The file is created with mode 0600. A shadowed hit
writes no `GUARD` line to the audit log, so `bin/permission-friction.py` does
not count it as a prompt. A run on the command's joined lines, or on an inline
script's shell-out, reports its hit to the outer run, which writes the line.

PreToolUse payloads carry `tool_use_id` and `permission_mode`. A headless probe
on Claude Code 2.1.325 recorded both. The PermissionDenied payload carries them
too, by the hooks doc, so `audit.sh` now writes them into each denial:

```
<ts> | DENIED | <tool> | id=<tool_use_id> mode=<permission mode> | <command, ws URL or path> | <reason> | <dir>
```

The reason is read from `reason`, the documented field. Before this change,
`denial_reason` was read: all 27 denial lines in one Mac's audit log, 2026-09-19
to 2026-11-13, say `no reason given`.

## The report

```bash
python3 tools/shadow-report.py --days 14
python3 tools/shadow-report.py --since 2026-11-01   # UTC, in place of --days
```

It joins the log on `tool_use_id` to three sources: the denials in the audit
log, the Bash guards' timing log, and how each call's permission resolved in
the transcripts. It then prints one row per guard and rule, followed by the
`tool_use_id`s for each outcome. It never prints a command or a reason.

Each decision lands in exactly one outcome column, so the outcome columns of a
row add up to its asks plus denies:

| Column | Meaning |
|---|---|
| Classifier denied | Auto mode refused it, with a verdict (`[Category]`). |
| Denied, no verdict | Auto mode refused it without judging it (no verdict, or the classifier was unavailable). |
| Rule prompt approved, Rule prompt rejected | A native ask rule had Claude Code ask a human, and this was the answer. |
| Other prompt | Claude Code asked a human for another reason (a built-in safety check), or the transcript does not say why. |
| Native deny | A deny rule or a built-in check refused it. |
| Live guard | A guard that is still live asked or denied the same call. |
| Ran: allow rule | An allow rule let it run, so neither the classifier nor a person saw it. |
| Ran: classifier | The classifier saw it and let it run. |
| Ran: other | The permission mode let it run, or the transcript does not record how. |
| No outcome | The window holds no transcript result for it. |
| No id | Its payload had no `tool_use_id`. |

"Not in auto mode" counts the decisions made while no classifier was running,
whatever happened next. Since shadowing became auto-only, such a call is decided
live and writes no line here, so a count above 0 comes from an older install.

## How step 9 reads it

For each row:

- **Covered:** classifier denied, a rule prompt, a native deny, or a live guard. If
  every decision is in these columns, delete the rule, or the whole guard, with
  its tests and its line in `SHADOW`.
- **Look at the ids:** Ran: classifier, and Other prompt. The classifier saw
  the call and allowed it, or a person was asked for some other reason. For a
  rule that would have denied, read those calls before retiring it.
- **Not covered:** Ran: allow rule, Ran: other, Denied, no verdict, and any
  decision made outside auto mode. Restore the rule, which means deleting its
  line in `SHADOW`, or add a native rule that covers those calls first.
- **Unknown:** No outcome, No id. Find the call before counting it either way.

A row with no decisions in two weeks says nothing about cover. It only shows
that the rule never fired.
