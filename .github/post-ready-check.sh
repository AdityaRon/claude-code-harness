#!/usr/bin/env bash
# Posts `ready-check` on the changelog PR head only if it is one CHANGELOG.md-only
# commit on origin/main and the PR's head and base agree; else warns, posts nothing.
# Usage: post-ready-check.sh <PR>, after the push. Needs GITHUB_REPOSITORY, GH_TOKEN.
set -u

PR=${1:-}
warn(){ echo "::warning::ready-check not posted for PR #$PR: $*; it waits for a person."; exit 0; }

printf '%s' "$PR" | grep -qE '^[0-9]+$' || warn "bad PR number"
[ -n "${GITHUB_REPOSITORY:-}" ] || warn "no GITHUB_REPOSITORY"
SHA=$(git rev-parse HEAD 2>/dev/null) || warn "no local HEAD"
MAIN=$(git rev-parse origin/main 2>/dev/null) || warn "no origin/main"

# 1. One commit, on top of main.
[ "$(git rev-parse HEAD~1 2>/dev/null)" = "$MAIN" ] || warn "check 1 failed: HEAD~1 is not origin/main"
# 2. Nothing but CHANGELOG.md. The "only CHANGELOG.md" guard in the plan step
#    covers main since the tag, not this head. --no-renames: with rename detection,
#    another file moved onto a new CHANGELOG.md lists as CHANGELOG.md alone.
[ "$(git diff --no-renames --name-only origin/main HEAD)" = "CHANGELOG.md" ] || warn "check 2 failed: the diff against origin/main is not exactly CHANGELOG.md"
# 3. The PR's head is this commit, and its base is main.
INFO=$(gh pr view "$PR" --json headRefOid,baseRefName 2>/dev/null) || warn "check 3 failed: could not read the PR"
[ "$(printf '%s' "$INFO" | jq -r '.headRefOid // empty')" = "$SHA" ] || warn "check 3 failed: the PR head is not the local commit $SHA"
[ "$(printf '%s' "$INFO" | jq -r '.baseRefName // empty')" = main ] || warn "check 3 failed: the PR base is not main"

# 4. To the SHA, never the branch name: a later push to changelog has no status.
if gh api -X POST "repos/$GITHUB_REPOSITORY/statuses/$SHA" -f state=success -f context=ready-check \
     -f description="generated: CHANGELOG.md only, by Release" >/dev/null; then
  echo "Posted ready-check on $SHA for PR #$PR."
else
  warn "the status call failed"
fi
exit 0
