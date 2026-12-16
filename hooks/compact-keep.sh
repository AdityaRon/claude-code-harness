#!/usr/bin/env bash
# Asks the compaction summary to keep what a handoff keeps: PreCompact's stdout
# becomes summary instructions. It runs sync, so it loads no lib.sh, whose exit 2
# on a broken install would block the compaction. pre-compact.sh, the backup, is async.
[ -t 0 ] || IFS= read -r -d '' _ || true
printf '%s\n' 'On top of any other instructions, keep these in the summary under their own headings, with exact paths, ids, branches and numbers: Open (work in progress), Owed (what was promised, and to whom), Settled (decisions, and what was ruled out and why), Next on restart (the next step). If this session keeps a handoff file under trackers/, give its path and say to read it before continuing.'
exit 0
