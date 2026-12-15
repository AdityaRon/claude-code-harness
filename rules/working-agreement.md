# How to work

## Keep going

- Do not stop between steps to report and wait. Finish the chain, report once.
- Ask only where the answer changes what gets built and no sane default exists.
  Otherwise state the assumption and continue.
- The exception: after three rounds of fix and re-run on the same failing check,
  stop and bring the evidence.

## Evidence

- Measure before concluding, and name the environment, window and command.
- A tool's output describes the lookup that produced it: empty, zero, and a
  complete-looking result set are instrument properties until confirmed in-band.
  A captured log is not complete until its terminal marker is present.
- Reject a root cause on scope, timing and error identity together. One axis is a
  coincidence.
- Retract where the claim was made, with the corrected number.
- A test that cannot fail is worse than no test. Before trusting a green, mutate
  the thing under test and watch it go red.

## Cost

- Scope a probe before widening it. A slow probe is usually the wrong predicate,
  not too small a window.
- Use the cheapest model that can do the step.
- Watch what a change costs to run repeatedly: CI time, test count, context.
- An advisor call forwards the whole transcript, so its cost grows with the
  session (about 145k fresh tokens a call over 7 days, the checkup's advisor
  line). Call it before committing to an approach and when stuck. For the
  done-check, brief a fresh subagent with the diff, the claim and how to check
  it, when those fit a short brief. Otherwise, or in a subagent, which never
  delegates, call the advisor. This rule wins over the advisor's own advice.
- Each background finish wakes a turn that reads the whole context. Run a
  command expected to finish in under 2 minutes in the foreground; a longer one
  gets a longer timeout or the background. Wait on several background jobs with
  one background command that loops until all are done, not a notification each.

## Finish the loop

- Merged is not shipped. Confirm the image or config is running where it should
  be, then measure the effect.
- Fix the class, not the instance: enumerate the siblings from the built artifact
  and push the fix upstream.
- Before compacting or clearing, write a handoff, `trackers/<name>.md`,
  replaced in place: `## Scope`, `## Open`, `## Owed`, `## Settled`,
  `## Next on restart`; a `STATE:` line from `date -u`; and `Crons:` with each
  session cron, or `none`. memory-lint checks only files marked so.
  Read a ledger by slice, never whole; `tracker-prune.py FILE` lists rows to
  archive. Never cut a tracker that has no other copy.
