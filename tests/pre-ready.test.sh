#!/usr/bin/env bash
# Tests for .github/pre-ready.sh, run from a copy of it beside stub suites.
set -u
SCRIPT="$PWD/.github/pre-ready.sh"
PASS=0; FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1
check_eq(){ if [ "$3" = "$2" ]; then pass "$1"; else fail "$1" "expect=[$2] got=[$3]"; fi; }
check_contains(){ case "$3" in *"$2"*) pass "$1" ;; *) fail "$1" "expected [$2] in [$3]" ;; esac; }

# A tree with the script and one stub per suite: $1 and $2 are each stub's exit status.
tree(){
  rm -rf "$TMP/t"; mkdir -p "$TMP/t/.github" "$TMP/t/tests"
  cp "$SCRIPT" "$TMP/t/.github/pre-ready.sh"
  printf '#!/usr/bin/env bash\necho "FAIL: x"\necho "--- Results: 5 passed, %s failed ---"\nexit %s\n' "$1" "$1" > "$TMP/t/tests/repo-layout.test.sh"
  printf '#!/usr/bin/env bash\necho "--- Results: 7 passed, %s failed ---"\nexit %s\n' "$2" "$2" > "$TMP/t/tests/install-merge.test.sh"
}
run(){ OUT=$(cd "$TMP" && bash t/.github/pre-ready.sh 2>&1); RC=$?; }

echo "=== both suites pass ==="
tree 0 0; run
check_eq "exit 0" 0 "$RC"
check_contains "layout results line" "tests/repo-layout.test.sh: --- Results: 5 passed, 0 failed ---" "$OUT"
check_contains "install-merge results line" "tests/install-merge.test.sh: --- Results: 7 passed, 0 failed ---" "$OUT"

echo "=== either suite failing fails it, and the other still runs ==="
tree 2 0; run
check_eq "layout fails: exit 1" 1 "$RC"
check_contains "layout fails: its line" "Results: 5 passed, 2 failed" "$OUT"
check_contains "layout fails: install-merge still ran" "Results: 7 passed, 0 failed" "$OUT"
tree 0 3; run
check_eq "install-merge fails: exit 1" 1 "$RC"

echo "=== a suite that prints no Results line fails it ==="
tree 0 0; printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/t/tests/install-merge.test.sh"; run
check_eq "no results line: exit 1" 1 "$RC"
check_contains "no results line: said" "no Results line" "$OUT"

echo "=== a missing suite fails it ==="
tree 0 0; rm "$TMP/t/tests/install-merge.test.sh"; run
check_eq "missing suite: exit 1" 1 "$RC"
check_contains "missing suite: said" "tests/install-merge.test.sh is missing" "$OUT"

results
