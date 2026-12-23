#!/usr/bin/env bash
# Pushes back on a long comment block the moment it lands, not at review time.
#
# A comment run that grows past ~6 lines is usually rationale that belongs in
# the PR body, not the file — and once it ships, nothing flags it again; the
# next reader just inherits the wall of text. This only compares the run
# length BEFORE and AFTER the edit, so touching a file that already carries a
# long block (inherited, not introduced) stays silent.
#
# Three work repos ship their own `.claude/hooks/comment-budget.py`, which
# also checks for ticket keys in comments — a check this copy cannot carry,
# because it ships in the PUBLIC harness and must never encode a work ticket
# prefix. Where a repo has its own copy, this hook steps aside so the same
# edit does not get flagged twice.
#
# Advisory only: PostToolUse, exit 2 feeds the note back to Claude while the
# edit is still hot, and never blocks the write.
if [[ "$0" == */* ]]; then source "${0%/*}/lib.sh"; else source ./lib.sh; fi   # dirname "$0", with no process

read_input
command -v jq &>/dev/null || exit 0     # advisory only; never fail a write
jq_fields TOOL .tool_name FILE .tool_input.file_path OLD .tool_input.old_string NEW '
  .tool_input | .new_string // .content // .file_text // .file_content'

case "$TOOL" in
  Edit|MultiEdit|Write) ;;
  *) exit 0 ;;
esac
[ -n "$FILE" ] || exit 0

# A repo that ships its own comment-budget.py owns this check for itself.
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-}"
if [ -n "$PROJECT_DIR" ] && [ -f "$PROJECT_DIR/.claude/hooks/comment-budget.py" ]; then
  exit 0
fi

# The comment markers of each language: `---` is a YAML document start, and
# `--` is a comment only in SQL.
case "${FILE##*.}" in
  py|sh|yaml|yml)          PFX='#' ;;
  ts|tsx|js|java|go|scala) PFX='//|/\*|\*' ;;
  sql)                     PFX='--|/\*|\*' ;;
  j2)                      PFX='\{#|#' ;;
  *) exit 0 ;;
esac

MAX_RUN=6

# Longest run of consecutive comment lines in stdin. A shebang line resets the
# run instead of extending it — `#!/usr/bin/env bash` is not a comment block.
# A license header or a doc comment with tags (@param, @returns) is not
# rationale, so such a run does not count.
longest_run() {
  # Through the environment: awk -v would unescape the \* in it.
  PFX="$PFX" awk '
    BEGIN { pfx = ENVIRON["PFX"] }
    function close_run() { if (run > best && !exempt) best = run; run = 0; exempt = 0 }
    {
      trimmed = $0
      sub(/^[ \t]*/, "", trimmed)
      if (trimmed ~ /^#!/) { close_run(); next }
      if ($0 ~ ("^[ \t]*(" pfx ")")) {
        run++
        if ($0 ~ /Copyright|License|SPDX-License-Identifier|@(param|returns?|throws|example|typedef|type|template|see|deprecated)([^A-Za-z]|$)/) exempt = 1
      } else close_run()
    }
    END { close_run(); print best + 0 }
  '
}

FOUND=""

over_budget() {   # NEW: sets RUN_NEW; no process for text of too few lines to hold a long run
  local nl=$'\n'
  [[ "$1" == *"$nl"*"$nl"*"$nl"*"$nl"*"$nl"*"$nl"* ]] || return 1
  RUN_NEW=$(printf '%s\n' "$1" | longest_run)
  [ "$RUN_NEW" -gt "$MAX_RUN" ]
}
# Flags NEW only when its run is also longer than what was already there, so an
# untouched pre-existing block never fires.
longer_than() { [ "$RUN_NEW" -gt "$(printf '%s\n' "$1" | longest_run)" ] && FOUND=$RUN_NEW; }

case "$TOOL" in
  Edit)
    over_budget "$NEW" && longer_than "$OLD"
    ;;
  Write)
    # The committed copy is the old side, so re-writing a file whose block was
    # already there stays silent.
    over_budget "$NEW" \
      && longer_than "$(cd "$(dirname "$FILE")" 2>/dev/null && git show "HEAD:./$(basename "$FILE")" 2>/dev/null)"
    ;;
  MultiEdit)
    # Fields go through base64: old_string and new_string can hold anything. Split
    # on "," (never in base64), not tab: read drops an empty first field when IFS
    # is whitespace, so an empty old_string shifted new into old.
    while IFS=, read -r ob nb; do
      [ -n "$nb" ] || continue
      over_budget "$(printf '%s' "$nb" | base64 --decode 2>/dev/null)" \
        && longer_than "$(printf '%s' "$ob" | base64 --decode 2>/dev/null)" && break
    done < <(exec 2>/dev/null; printf '%s' "$INPUT" | jq -r '.tool_input.edits[]? | [(.old_string // "" | @base64), (.new_string // "" | @base64)] | join(",")')
    ;;
esac

[ -n "$FOUND" ] || exit 0

printf '%s: added a comment block of %s lines. Say only what the code cannot (trap, constraint, reason) and move the rationale to the PR body.\n' \
  "$FILE" "$FOUND" >&2
exit 2
