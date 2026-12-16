#!/usr/bin/env bash
# Tests for tools/hook-pipes.py, and the rule it holds the hooks to: a reader
# that stops early (grep -q, head) leaves no "Broken pipe" on a hook's stderr.
set -u
cd "$(dirname "$0")/.." || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
# shellcheck source-path=SCRIPTDIR source=lib.sh
source tests/lib.sh || exit 1
PASS=0; FAIL=0
ALL=(hooks/*.sh hooks/lib/*.sh)

echo "=== hook-pipes.py: each shape that can break a pipe, and each that cannot ==="
# A line ending in "# bad" is one it must report; any other, one it must not.
cat > "$TMP/shapes.sh" <<'SH'
printf '%s\n' "$x" | grep -q a  # bad
echo "$x" | head -1  # bad
y=$(printf '%s' "$x" | head -1 | sed 's/a/b/')  # bad
z="a $(sed -n p "$f" | grep -m1 'a|b')"  # bad
herestr "$x" tr a b 2>/dev/null | grep -E c | grep -qv d  # bad
printf '%s' "$x" | tr a b 2>/dev/null | head_utf8 200  # bad
printf '%s\n' "$x" | awk '/a/ { print; exit }'  # bad
cat "$f" | sed -n '/a/{p;q;}'  # bad
{ echo a; echo b; } | grep -q a  # bad
while read -r l; do [[ $l ]] && break; done < <(printf '%s\n' "$x" | sort)  # bad
while read -r l; do f "$l" || deny "$l"; done < <(g "$x")  # bad
herestr "$x" grep -q 'a|b'
sed -n p "$f" 2>/dev/null | grep -q a
{ echo a; echo b; } 2>/dev/null | head -1
printf '%s\n' "$x" | grep -E '-q|head'
printf '%s\n' "$x" | awk '{ n++ } END { exit n }'
while read -r l; do [[ $l ]] && break; done < <(exec 2>/dev/null; printf '%s\n' "$x" | sort)
while read -r l; do n=$l; done < <(printf '%s\n' "$x" | sort)
case $w in grep|head) : ;; esac
[[ -n "$x" ]] || head -1 "$f"
# printf x | grep -q y
cat <<DOC
printf x | grep -q y
DOC
SH
WANT=$(grep -n '# bad$' "$TMP/shapes.sh" | cut -d: -f1 | tr '\n' ' ')
GOT=$(python3 tools/hook-pipes.py "$TMP/shapes.sh"); RC=$?
LINES=$(printf '%s\n' "$GOT" | sed -E 's/^[^:]*:([0-9]+):.*/\1/' | sort -n | tr '\n' ' ')
[[ "$LINES" == "$WANT" && $RC -eq 1 ]] && pass "reports the 11 bad shapes and nothing else, exit 1" \
  || fail "shapes" "rc=$RC want=$WANT got=$LINES"

echo ""
echo "=== the hooks ==="
GOT=$(python3 tools/hook-pipes.py "${ALL[@]}"); RC=$?
[[ $RC -eq 0 && -z "$GOT" ]] && pass "no hook holds one (${#ALL[@]} files)" || fail "hooks" "rc=$RC $GOT"
# Quoting it misreads could hide the rest of a file: one line more must be seen.
MISSED=""
for f in "${ALL[@]}"; do
  { cat "$f"; printf '\nprintf x | grep -q appended\n'; } > "$TMP/appended.sh"
  SEEN=$(python3 tools/hook-pipes.py "$TMP/appended.sh")
  [[ "$SEEN" == *"grep -q appended"* ]] || MISSED="$MISSED $f"
done
[[ -z "$MISSED" ]] && pass "each file is read to its end" || fail "read to the end" "not seen in:$MISSED"

echo ""
echo "=== a command past the pipe's buffer, SIGPIPE ignored ==="
# Guards run alone: bash-guards.sh would time a slow runner, not the pipes.
export HOME="$TMP/home" CLAUDE_AUDIT_LOG="$TMP/audit.log" CLAUDE_GUARD_TIMING_LOG="$TMP/timing.log" CLAUDE_SHADOW_LOG="$TMP/shadow.log"
export CLAUDE_NET_ALLOWLIST="" CLAUDE_LOCAL_SETTINGS_DIR="$TMP/no-local"
mkdir -p "$HOME/.claude" "$TMP/cwd"
while read -r guard id want; do
  python3 - "$id" "$TMP/cwd" > "$TMP/payload" <<'PY'
import json, sys
row = next(r for r in map(json.loads, open('tests/bench-corpus.jsonl')) if r['id'] == sys.argv[1])
row['tool_input']['command'] += ''.join('\n# padding %04d %s' % (i, 'x' * 80) for i in range(1000))
print(json.dumps({'tool_name': 'Bash', 'tool_input': row['tool_input'], 'cwd': sys.argv[2],
                  'hook_event_name': 'PreToolUse', 'session_id': 't'}))
PY
  (trap '' PIPE; bash "hooks/$guard.sh" < "$TMP/payload" > "$TMP/out" 2> "$TMP/err")
  got=$(jq -r '.hookSpecificOutput.permissionDecision' "$TMP/out" 2>/dev/null); got=${got:-allow}
  [[ "$got" == "$want" && ! -s "$TMP/err" ]] && pass "$guard: $want, and nothing on stderr" \
    || fail "$guard ($id)" "want=$want got=$got stderr=$(head -3 "$TMP/err")"
done <<'ROWS'
git-guard friction-hole-git-bang deny
kubectl-guard friction-pin-kubectl-write-then-run allow
network-guard friction-ok-net-heredoc-assign-md deny
interpreter-guard friction-hole-interp-if ask
env-guard bash-curl-gh-api allow
config-guard bash-write-hook ask
ROWS

echo ""
results
