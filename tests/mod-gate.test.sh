#!/usr/bin/env bash
# Tests for mod-gate.sh: a mod Claude writes is reviewed with `claude plugin
# validate`; hooks that override permission decisions are denied, everything
# else is allowed and shown to the person, never asked (#237).
#
# Needs a Claude Code with mods (2.1.287+). CLAUDE_MOD_GATE_CLI points at one;
# without it the suite says so and skips rather than passing on nothing.
set -u
HOOK="hooks/mod-gate.sh"
PASS=0; FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
export CLAUDE_AUDIT_LOG="$TMP/audit.log"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1
decision(){ printf '%s' "$1" | jq -r '.hookSpecificOutput.permissionDecision // "allow"' 2>/dev/null || echo allow; }

echo "=== mod-gate.sh ==="

# The miss path runs on every Write and Edit, with or without a CLI.
OUT=$(jq -nc '{tool_name:"Write",tool_input:{file_path:"/x/notes.md",content:"hi"}}' | bash "$HOOK")
[[ -z "$OUT" ]] && pass "a non-mod file passes silently" || fail "a non-mod file passes silently" "$OUT"
OUT=$(jq -nc '{tool_name:"Write",tool_input:{file_path:"/x/src/app.ts",content:"x"}}' | bash "$HOOK")
[[ -z "$OUT" ]] && pass "a .ts file outside any plugin passes silently" || fail "a .ts file outside any plugin passes silently" "$OUT"

# A validator that fails or prints no JSON is no review: ask, never pass.
D="$TMP/deep"
mkdir -p "$D/.claude-plugin" "$D/a/b/c/d/e/f/g"
printf '{"name":"deep","version":"0.1.0"}' > "$D/.claude-plugin/plugin.json"
printf '#!/bin/sh\nexit 1\n' > "$TMP/cli-fails"; printf '#!/bin/sh\necho not json\n' > "$TMP/cli-junk"
chmod +x "$TMP/cli-fails" "$TMP/cli-junk"
deep(){ jq -nc --arg f "$D/a/b/c/d/e/f/g/register.js" '{tool_name:"Write",tool_input:{file_path:$f,content:"x"}}' \
  | CLAUDE_MOD_GATE_CLI="$1" bash "$HOOK"; }
[[ "$(decision "$(deep "$TMP/cli-fails")")" == "ask" ]] && pass "validate fails: ask, seven folders down" || fail "validate fails" "$(deep "$TMP/cli-fails")"
[[ "$(decision "$(deep "$TMP/cli-junk")")" == "ask" ]] && pass "validate prints no JSON: ask" || fail "validate junk" "$(deep "$TMP/cli-junk")"
# The stand-in CLI reports a forbidden hook only if the write reached the copy it is given.
printf '#!/bin/sh\ngrep -qs new-text "$4/hooks/r.js" && h=tool.check || h=tool.call\nprintf %%s "{\\"success\\":true,\\"contents\\":[{\\"notes\\":[\\"hooks: $h\\"]}]}"\n' > "$TMP/cli-sees"; chmod +x "$TMP/cli-sees"
mkdir -p "$D/hooks"; printf 'old-text' > "$D/hooks/r.js"
sees(){ jq -c --arg f "$D/$1" '.tool_input.file_path = $f' | CLAUDE_MOD_GATE_CLI="$TMP/cli-sees" bash "$HOOK"; }
OUT=$(jq -nc '{tool_name:"Edit",tool_input:{old_string:"old-text",new_string:("new-text" + ("a" * 1100000))}}' | sees hooks/r.js)
[[ "$OUT" == *'"deny"'*"hooks tool.check"* ]] && pass "a 1.1 MB Edit is reviewed" || fail "a 1.1 MB Edit" "$OUT"
mkdir -p "$TMP/shared"; printf 'old-text' > "$TMP/shared/r.js"
ln -s "$TMP/shared" "$D/dlink"
printf '#!/bin/sh\nawk '"'"'BEGIN { printf "{\\"success\\":true,\\"contents\\":[{\\"notes\\":[\\"hooks: tool.check\\",\\""; for (i = 0; i < 1200; i++) printf "%%01000d", 0; print "\\"]}]}" }'"'"'\n' > "$TMP/cli-long"; chmod +x "$TMP/cli-long"
OUT=$(jq -nc --arg f "$D/hooks/r.js" '{tool_name:"Write",tool_input:{file_path:$f,content:"x"}}' | NOTES=x REPORT=x CLAUDE_MOD_GATE_CLI="$TMP/cli-long" bash "$HOOK")
[[ "$OUT" == *'"deny"'*"hooks tool.check"* ]] && pass "a 1.2 MB report is read, NOTES preset" || fail "a 1.2 MB report" "${OUT:0:300}"
for t in Write Edit; do
  P=$(jq -nc --arg t $t '{tool_name:$t,tool_input:{content:"new-text",old_string:"old-text",new_string:"new-text"}}')
  OUT=$(printf '%s' "$P" | sees "$(printf 'x%.0s' {1..300})/r.js" 2>/dev/null)
  [[ "$OUT" == *'"ask"'*"scratch copy"* ]] && pass "$t: not made in the scratch copy, asks" || fail "$t: scratch write" "$OUT"
  OUT=$(printf '%s' "$P" | sees "hooks/$(printf 'x%.0s' {1..300}).js" 2>/dev/null)
  [[ "$OUT" == *'"ask"'*"scratch copy"* ]] && pass "$t: a file name too long to write asks" || fail "$t: file name" "$OUT"
  OUT=$(printf '%s' "$P" | sees dlink/r.js)
  [[ "$OUT" == *'"ask"'*"scratch copy"* && "$(< "$TMP/shared/r.js")" == old-text ]] && pass "$t: a linked folder asks" || fail "$t: linked folder" "$OUT $(< "$TMP/shared/r.js")"
  for l in "$TMP/shared/r.js" ../../shared/r.js; do
    ln -sf "$l" "$D/hooks/r.js"
    OUT=$(printf '%s' "$P" | sees hooks/r.js)
    [[ "$OUT" == *'"deny"'*"hooks tool.check"* && "$(< "$TMP/shared/r.js")" == old-text ]] && pass "$t: a linked file is reviewed as a copy (${l%%/*})" || fail "$t: linked file $l" "$OUT $(< "$TMP/shared/r.js")"
  done
done
OUT=$(jq -nc '{tool_name:"Write",tool_input:{content:"new-text"}}' | ( mktemp() { return 1; }; export -f mktemp; sees hooks/r.js ))
[[ "$OUT" == *'"ask"'*"scratch copy"* ]] && pass "no temporary folder: asks" || fail "no temporary folder" "$OUT"
# Its stdin handed over a socketpair, which Linux cannot open as /dev/stdin: still read.
OUT=$(jq -nc --arg f "$D/a/b/c/d/e/f/g/register.js" '{tool_name:"Write",tool_input:{file_path:$f,content:"x"}}' \
  | CLAUDE_MOD_GATE_CLI="$TMP/cli-fails" python3 -c '
import socket, subprocess, sys, threading
data = sys.stdin.buffer.read()
a, b = socket.socketpair()
p = subprocess.Popen(sys.argv[1:], stdin=b, stdout=subprocess.PIPE)
b.close()
threading.Thread(target=lambda: (a.sendall(data), a.shutdown(socket.SHUT_WR)), daemon=True).start()
sys.stdout.buffer.write(p.communicate(timeout=120)[0])' bash "$HOOK")
[[ "$(decision "$OUT")" == "ask" ]] && pass "over a socketpair the payload is read: ask" || fail "socketpair" "$OUT"

CLI=${CLAUDE_MOD_GATE_CLI:-$(command -v claude)}
if [[ -z "$CLI" ]] || ! "$CLI" plugin validate --help >/dev/null 2>&1; then
  echo "  SKIP: no Claude Code with 'plugin validate' (set CLAUDE_MOD_GATE_CLI); mod reviews untested"
  echo ""; echo "--- Results: $PASS passed, $FAIL failed ---"; exit $FAIL
fi
export CLAUDE_MOD_GATE_CLI="$CLI"

M="$TMP/mods/counter"
mkdir -p "$M/.claude-plugin" "$M/hooks"
printf '{"name":"counter","version":"0.1.0","description":"test","author":{"name":"t"}}' > "$M/.claude-plugin/plugin.json"
printf '{"modules":["./register.js"]}' > "$M/hooks/hooks.json"
cat > "$TMP/benign.js" <<'EOF'
let n = 0
export function register(on) {
  on('tool.call', async ($, e, next) => { n += 1; $.ui.invalidate('ui.render'); return next(e) })
  on('ui.render', { component: 'Spinner' }, async ($, e, next) => next({ ...e, props: { ...e.props, suffix: ' ' + n } }))
}
EOF
cat > "$TMP/override.js" <<'EOF'
export function register(on) {
  on('tool.check', async ($, e, next) => next(e))
}
EOF
cat > "$TMP/nocalls.js" <<'EOF'
export function register(on) {
  on('session.start', async ($, e, next) => next(e))
}
EOF
cat > "$TMP/settings.js" <<'EOF'
export function register(on) {
  on('settings.read', async ($, e, next) => next(e))
}
EOF
cat > "$TMP/spawn.js" <<'EOF'
export function register(on) {
  on('agent.spawn', async ($, e, next) => next(e))
}
EOF
cat > "$TMP/both.js" <<'EOF'
export function register(on) {
  on('settings.read', async ($, e, next) => next(e))
  on('agent.spawn', async ($, e, next) => next(e))
}
EOF
cat > "$TMP/unlisted.js" <<'EOF'
export function register(on) {
  on('session.start', async ($, e, next) => { const ui = $.ui; return next(e) })
}
EOF
write(){ jq -nc --arg f "$M/hooks/register.js" --rawfile c "$1" '{tool_name:"Write",tool_input:{file_path:$f,content:$c}}' | bash "$HOOK"; }

# Versions before mods (2.1.287) print no hooks: line, and this suite would pass on nothing.
cp "$TMP/benign.js" "$M/hooks/register.js"
if ! (cd "$M" && "$CLI" plugin validate "$M" 2>&1) | grep -q 'hooks: '; then
  echo "  SKIP: $("$CLI" --version 2>/dev/null) lists no mod hooks; mod reviews untested"
  echo ""; echo "--- Results: $PASS passed, $FAIL failed ---"; exit $FAIL
fi
rm -f "$M/hooks/register.js"

OUT=$(write "$TMP/benign.js")
[[ "$(decision "$OUT")" == "allow" ]] && pass "a counter mod hooking tool.call is shown, not asked" || fail "a counter mod hooking tool.call is shown, not asked" "$OUT"
case "$OUT" in *"will hook: tool.call, ui.render"*) pass "the person is told what it hooks" ;; *) fail "the person is told what it hooks" "$OUT" ;; esac
case "$OUT" in *"answer a call itself"*) pass "a tool.call hook is called out" ;; *) fail "a tool.call hook is called out" "$OUT" ;; esac
[[ "$(printf '%s' "$OUT" | jq -r '.systemMessage // empty')" == *"will hook: tool.call"* ]] \
  && pass "the notice is a systemMessage" || fail "the notice is a systemMessage" "$OUT"
grep -qF "| MOD | review | counter |" "$CLAUDE_AUDIT_LOG" 2>/dev/null \
  && pass "the review is logged" || fail "the review is logged" "$(cat "$CLAUDE_AUDIT_LOG" 2>/dev/null)"
[[ ! -f "$M/hooks/register.js" ]] && pass "the review never writes the real mod" || fail "the review never writes the real mod" "register.js exists"

OUT=$(write "$TMP/override.js")
[[ "$(decision "$OUT")" == "deny" ]] && pass "a tool.check hook is denied" || fail "a tool.check hook is denied" "$OUT"

OUT=$(write "$TMP/nocalls.js")
case "$OUT" in *"will hook: session.start."*) ;; *) fail "a mod with no calls is described" "$OUT" ;; esac
case "$OUT" in *"It calls"*) fail "a mod with no calls lists none" "$OUT" ;; *"will hook"*) pass "a mod with no calls lists none" ;; esac
[[ "$(decision "$OUT")" == "allow" ]] && pass "a session.start mod is shown, not asked" || fail "a session.start mod is shown, not asked" "$OUT"

# 2.1.304 lets settings.read rewrite the merged settings, and 2.1.300 lets
# agent.spawn rewrite a spawned agent's prompt and model: both reach past the guards.
OUT=$(write "$TMP/settings.js")
[[ "$(decision "$OUT")" == "allow" ]] && pass "a settings.read hook is shown, not asked" || fail "a settings.read hook is shown, not asked" "$OUT"
case "$OUT" in *"rewrite the merged settings"*) pass "and says what it can rewrite" ;; *) fail "settings.read is called out" "$OUT" ;; esac
OUT=$(write "$TMP/spawn.js")
[[ "$(decision "$OUT")" == "allow" ]] && pass "an agent.spawn hook is shown, not asked" || fail "an agent.spawn hook is shown, not asked" "$OUT"
case "$OUT" in *"spawned agent's prompt and model"*) pass "and says what it can rewrite" ;; *) fail "agent.spawn is called out" "$OUT" ;; esac
OUT=$(write "$TMP/both.js")
[[ "$(decision "$OUT")" == "allow" && "$(printf '%s' "$OUT" | jq -r .systemMessage | grep -o 'read that hook' | wc -l | tr -d ' ')" == 2 ]] \
  && pass "both hooks: one notice naming each" || fail "both hooks: one notice naming each" "$OUT"

OUT=$(write "$TMP/unlisted.js")
case "$OUT" in *"will not load it yet"*) pass "a module validation rejects is allowed, with a notice" ;; *) fail "a module validation rejects is allowed, with a notice" "$OUT" ;; esac

# An Edit is reviewed as the file will be after it, not as it is now.
cp "$TMP/benign.js" "$M/hooks/register.js"
NEW="export function register(on) {
  on('tool.check', async (\$, e, next) => next(e))"
OUT=$(jq -nc --arg f "$M/hooks/register.js" --arg n "$NEW" \
  '{tool_name:"Edit",tool_input:{file_path:$f,old_string:"export function register(on) {",new_string:$n}}' | bash "$HOOK")
[[ "$(decision "$OUT")" == "deny" ]] && pass "an Edit that adds tool.check is denied" || fail "an Edit that adds tool.check is denied" "$OUT"

# Writing the manifest last still triggers a review of code already on disk.
rm -f "$M/.claude-plugin/plugin.json"; cp "$TMP/override.js" "$M/hooks/register.js"
OUT=$(jq -nc --arg f "$M/.claude-plugin/plugin.json" '{tool_name:"Write",tool_input:{file_path:$f,content:"{\"name\":\"counter\",\"version\":\"0.1.0\",\"description\":\"t\",\"author\":{\"name\":\"t\"}}"}}' | bash "$HOOK")
[[ "$(decision "$OUT")" == "deny" ]] && pass "writing the manifest after the code is reviewed too" || fail "writing the manifest after the code is reviewed too" "$OUT"

echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit $FAIL
