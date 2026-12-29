# How to work

## Keep going

- Do not stop between steps to report and wait. Finish the chain, report once.
  Never end a turn on a step you just named: start it, or say what it waits for.
- Ask only where the answer changes what gets built and no sane default exists.
  Otherwise state the assumption and continue. Read-only checks you already have
  access to, and edits to your own unpublished drafts, need no question.
- Collect the approvals one piece of work needs into one question, each act and
  its target named. A yes covers the acts it named, and no others.
- After three rounds of fix and re-run on the same failing check, stop and
  bring the evidence.

## Evidence

- Measure before concluding, and name the environment, window and command.
- A tool's output describes the lookup that produced it: empty, zero, and a
  complete-looking result set are instrument properties until confirmed in-band.
  A captured log is not complete until its terminal marker is present.
- Reject a root cause on scope, timing and error identity together. One axis is a
  coincidence.
- Retract where the claim was made, with the corrected number.
- Before trusting a green, mutate the thing under test and watch it go red.

## Cost

- Scope a probe before widening it. A slow probe is usually the wrong predicate,
  not too small a window.
- Cheapest model per step: name an agent type.
- Watch what a change costs to run repeatedly: CI time, test count, context.
- Before saying done: run the repo's `verify` skill or steps (none: offer to
  write one, once), then a done-check subagent with the diff and the claim.
  Stuck: a main session says so and suggests a stronger `/model`; a subagent
  hands back.
- A background finish wakes a whole-context turn: run commands under 2 minutes
  in the foreground (longer: a longer timeout, or background), and wait on a
  batch with one background loop.

## Finish the loop

- Merged is not shipped. Confirm the image or config runs where it should,
  then measure the effect.
- Fix the class, not the instance: enumerate the siblings from the built artifact
  and push the fix upstream.
- Before compacting or clearing, write a handoff, `trackers/<name>.md`,
  replaced in place: `## Scope`, `## Open`, `## Owed`, `## Settled`,
  `## Next on restart`; a `STATE:` line from `date -u`; and `Crons:` with each
  session cron, or `none`. Read a ledger by slice, never whole;
  `~/.claude/tracker-prune.py FILE` lists rows to archive. Never cut a tracker
  that has no other copy.
