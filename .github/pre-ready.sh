#!/usr/bin/env bash
# The suites to run before a PR is marked ready, from the repo root or anywhere
# in the checkout: bash .github/pre-ready.sh. claude-code-skills' ready-check.sh
# runs it, at the PR head, before it says READY. These two were the most common
# real CI failures in the 30 days to 2026-12-18 (10 failed jobs each, from a read
# of failed-job logs), and both run in seconds without the network. Prints each
# suite's Results line; exits 1 if either suite fails, 0 otherwise.
set -u

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
SUITES=(tests/repo-layout.test.sh tests/install-merge.test.sh)
BAD=0
for s in "${SUITES[@]}"; do
  if [ ! -f "$s" ]; then
    echo "pre-ready: $s is missing"; BAD=1; continue
  fi
  OUT=$(bash "$s" 2>&1); RC=$?
  RES=$(printf '%s\n' "$OUT" | grep -E '^--- Results: ' | tail -n 1)
  echo "$s: ${RES:-no Results line}"
  if [ "$RC" -ne 0 ] || [ -z "$RES" ]; then
    BAD=1
    printf '%s\n' "$OUT" | grep -E 'FAIL' | tail -n 10
  fi
done
exit "$BAD"
