#!/usr/bin/env bash
# Tests for bin/claude-json-keys.py: it prints only the typed keys /doctor checks,
# counts what it leaves out, nothing planted elsewhere in ~/.claude.json reaches
# its output or its errors, and the guards' denies of that file name it.
# Fixtures are invented. A mutation run points CCH_CLAUDE_JSON_KEYS_PY at a changed copy.
set -u
PASS=0; FAIL=0
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CJ=${CCH_CLAUDE_JSON_KEYS_PY:-$REPO/bin/claude-json-keys.py}
TMP=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX")" && pwd -P)   # resolved, as a real home is
trap 'rm -rf "$TMP"' EXIT
H="$TMP/Home"; mkdir -p "$H"   # a capital: env-guard matches the path lowercased
F="$H/.claude.json"
# Splits the token-shaped fixtures for the secret scanner, as secret-scanner.test.sh does.
ZZ=''
OUT="" ERR="" RC=0
run() { OUT=$(HOME="$H" env -u CLAUDE_CONFIG_DIR python3 "$CJ" "$@" 2>"$TMP/err"); RC=$?; ERR=$(cat "$TMP/err"); }
check_eq() { if [ "$3" = "$2" ]; then pass "$1"; else fail "$1" "expect=$2 got=$3"; fi; }
no_leak() {   # LABEL: nothing planted reaches stdout or stderr
  case "$OUT$ERR" in
    *SECRET*|*ghp_*|*sk-ant*|*xoxb*|*AKIA*|*eyJ*|*project-server*|*Traceback*) fail "$1" "leaked into: $OUT $ERR" ;;
    *) pass "$1" ;;
  esac
}
q() { printf '%s' "$OUT" | jq -c "$1" 2>/dev/null; }

echo "=== Only the typed keys /doctor checks, and a count of what was left out ==="
cat > "$F" <<JSON
{
  "installMethod": "native",
  "numStartups": 42,
  "primaryApiKey": "SECRET-api-key",
  "oauthAccount": {"emailAddress": "SECRET-person@example.com", "accountUuid": "SECRET-uuid"},
  "userID": "SECRET-user-id",
  "customApiKeyResponses": {"approved": ["SECRET-approved"]},
  "skillUsage": {
    "pr-review": {"usageCount": 3, "lastUsedAt": 1734000000000, "note": "SECRET-in-a-skill"},
    "plugin:skill_x": {"usageCount": 1},
    "ghp${ZZ}_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789": {"usageCount": 1},
    "as-a-string": "SECRET-string-value",
    "as-a-list": [1, "SECRET-in-a-list"],
    "deep": {"a": {"b": {"c": 7}}},
    "flag": true,
    "not-a-number": {"usageCount": NaN},
    "infinite": {"usageCount": Infinity}
  },
  "pluginUsage": {"claude-code-harness@AdityaRon": {"usageCount": 2}, "other@market": 5},
  "mcpServers": {
    "claude_ai_Drive": {"command": "npx", "args": ["SECRET-arg"], "env": {"TOKEN": "SECRET-env"}},
    "remote": {"type": "http", "url": "https://SECRET-host.example", "headers": {"Authorization": "Bearer SECRET-header"}},
    "sk-ant${ZZ}-api03-ABCDEFGHIJKLMNOPQRSTUVWXYZabcdef": {},
    "xoxb${ZZ}-1234-5678-ABCDEFGHIJKLMNOPQRSTUVWX": {}
  },
  "projects": {"/work/repo": {"mcpServers": {"project-server": {"env": {"K": "SECRET-project"}}}, "allowedTools": ["SECRET-tool"]}}
}
JSON
run
check_eq "exit 0" 0 "$RC"
no_leak "no planted value, token-shaped name or project server in the output"
check_eq "the five keys and the count" '["installMethod","mcpServers","numStartups","omitted","pluginUsage","skillUsage"]' "$(q 'keys')"
check_eq "installMethod" '"native"' "$(q '.installMethod')"
check_eq "numStartups" '42' "$(q '.numStartups')"
check_eq "a skill's numbers, its string dropped" '{"lastUsedAt":1734000000000,"usageCount":3}' "$(q '.skillUsage["pr-review"]')"
check_eq "skill names kept: safe ones with numbers only" '["plugin:skill_x","pr-review"]' "$(q '.skillUsage | keys')"
check_eq "plugin usage, nested and flat" '{"claude-code-harness@AdityaRon":{"usageCount":2},"other@market":5}' "$(q '.pluginUsage')"
check_eq "server names only, token-shaped ones dropped" '["claude_ai_Drive","remote"]' "$(q '.mcpServers')"
check_eq "each name left out is counted (7 skills, 2 servers)" '{"mcpServers":2,"skillUsage":7}' "$(q '.omitted')"

echo ""
echo "=== Names: the character set, the length cap, credential prefixes ==="
L65=$(printf 'ab-%.0s' $(seq 1 21))ab      # 65 characters, no run past 2
cat > "$F" <<JSON
{"mcpServers": {"ok-server": {}, "has space": {}, "has\\"quote": {}, "$L65": {},
  "sk${ZZ}-oat01-ab-cd-ef": {}, "AKIA${ZZ}ABCDEFGHIJKLMNOP": {}, "eyJ${ZZ}hbGc.eyJzdWI.sig": {},
  "123e4567-e89b-12d3-a456-426614174000": {}}}
JSON
run
check_eq "only the safe names, a UUID among them" '["123e4567-e89b-12d3-a456-426614174000","ok-server"]' "$(q '.mcpServers')"
check_eq "six left out, counted" '{"mcpServers":6}' "$(q '.omitted')"
no_leak "no credential-prefixed name printed"
printf '%s' '{"installMethod": "abc-def-ghi-jkl-mno-pqr-stu-vwx-y"}' > "$F"   # 33 characters
run
check_eq "an installMethod past 32 characters: left out, counted" '{"omitted":{"installMethod":1}}' "$(q '.')"

echo ""
echo "=== A value of the wrong type is left out and counted ==="
cat > "$F" <<'JSON'
{"installMethod": "ABCDEFGHIJKLMNOPQRSTUVWXYZ012345", "numStartups": "42",
 "skillUsage": ["SECRET-list"], "pluginUsage": "SECRET-string", "mcpServers": ["SECRET-name"]}
JSON
run
check_eq "all five: only counts" '{"omitted":{"installMethod":1,"mcpServers":1,"numStartups":1,"pluginUsage":1,"skillUsage":1}}' "$(q '.')"
no_leak "nothing printed from them"
printf '%s' '{"numStartups": true, "installMethod": "npm global"}' > "$F"
run
check_eq "a boolean count and a spaced word: counted" '{"omitted":{"installMethod":1,"numStartups":1}}' "$(q '.')"
printf '%s' '{"theme": "dark"}' > "$F"
run
check_eq "none of the keys present: {}" '{}' "$(q '.')"
printf '%s' '{"skillUsage": {"deep": {"a": {"b": 1}}, "ok": {"n": 1}}}' > "$F"
run
check_eq "numbers three levels down: the entry left out and counted" '{"omitted":{"skillUsage":1},"skillUsage":{"ok":{"n":1}}}' "$(q '.')"
printf '%s' '{"installMethod": "native"}' > "$F"
# Any other error reaches the last handler: here a write that raises, carrying a
# value. (A closed stdout is no trigger: Linux runners gave it a writable fd.)
HOME="$H" env -u CLAUDE_CONFIG_DIR python3 -c '
import json, runpy, sys
def dump(*a, **k): raise ValueError("SECRET-in-error")
json.dump = dump
sys.argv = [sys.argv[1]]
runpy.run_path(sys.argv[0], run_name="__main__")' "$CJ" >/dev/null 2>"$TMP/err"; RC=$?; ERR=$(cat "$TMP/err")
check_eq "an error past the reader's own checks: the fixed line, nothing it carried" "1 claude-json-keys: failed" "$RC $ERR"

echo ""
echo "=== A file it cannot read prints no content ==="
printf '%s' '{"primaryApiKey": "SECRET-in-broken-json", ' > "$F"
run
check_eq "broken JSON: exit 1" 1 "$RC"
no_leak "broken JSON: the error quotes nothing"
check_eq "broken JSON: only the fixed line on stderr" \
  "claude-json-keys: ~/.claude.json is missing, not a regular file or not a JSON object" "$ERR"
printf '%s' '[{"primaryApiKey": "SECRET-in-a-list"}]' > "$F"
run
check_eq "a top-level list: exit 1" 1 "$RC"
no_leak "a top-level list: nothing printed"
python3 -c 'import sys; sys.stdout.write("[" * 200000)' > "$F"
run
check_eq "nesting past the recursion limit: exit 1" 1 "$RC"
no_leak "nesting past the recursion limit: no traceback"
printf '\xff\xfe{"k": "SECRET-bad-bytes"}' > "$F"
run
check_eq "bytes that are not text: exit 1" 1 "$RC"
no_leak "bytes that are not text: nothing printed"
rm -f "$F"; printf 'machine x login SECRET-netrc\n' > "$H/.netrc"; ln -s "$H/.netrc" "$F"
run
check_eq "a link to a file that is not JSON: exit 1" 1 "$RC"
no_leak "a link to a file that is not JSON: nothing printed"
# No device row: a mutant that drops the regular-file check would read /dev/zero
# without end. This FIFO row covers that check, bounded at 5 s.
rm -f "$F"; mkfifo "$F"
( HOME="$H" python3 "$CJ" >/dev/null 2>&1; echo "$?" > "$TMP/fifo.rc" ) & FP=$!
for _ in $(seq 1 50); do kill -0 "$FP" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$FP" 2>/dev/null; then
  exec 3<>"$F"; exec 3>&-   # a writer, then EOF, frees the stuck reader
  fail "a FIFO at the path is never opened" "it hung"
else
  check_eq "a FIFO at the path is never opened: exit 1" 1 "$(cat "$TMP/fifo.rc")"
fi
wait "$FP" 2>/dev/null; rm -f "$F"
run
check_eq "no file: exit 1" 1 "$RC"
printf '%s' '{"installMethod": "native"}' > "$F"
run --path /etc/passwd
check_eq "an argument: exit 2" 2 "$RC"
check_eq "an argument: nothing printed" "" "$OUT"
OUT=$(HOME="$H" CLAUDE_CONFIG_DIR="$H/moved" python3 "$CJ" 2>"$TMP/err"); RC=$?; ERR=$(cat "$TMP/err")
check_eq "CLAUDE_CONFIG_DIR set: exit 1" 1 "$RC"
check_eq "CLAUDE_CONFIG_DIR set: the home file is not printed" "" "$OUT"
check_eq "CLAUDE_CONFIG_DIR set: a fixed line" \
  "claude-json-keys: CLAUDE_CONFIG_DIR is set, and this reads ~/.claude.json only" "$ERR"

echo ""
echo "=== The guards' denies of ~/.claude.json name the reader ==="
reason() {   # HOOK TOOL INPUT-JSON -> decision and reason, one line; no output is allow
  local o
  o=$(jq -nc --arg t "$2" --argjson i "$3" '{tool_name:$t, tool_input:$i, session_id:"t", hook_event_name:"PreToolUse", cwd:"/tmp"}' \
    | HOME="$H" CLAUDE_AUDIT_LOG="$TMP/audit.log" bash "$REPO/hooks/$1" 2>/dev/null)
  [[ -n "$o" ]] || { echo "allow "; return; }
  printf '%s' "$o" | jq -r '"\(.hookSpecificOutput.permissionDecision // "allow") \(.hookSpecificOutput.permissionDecisionReason // "")"'
}
hint_is() {   # LABEL WANT(yes|no) HOOK TOOL INPUT
  local r; r=$(reason "$3" "$4" "$5")
  if [[ "$2" == yes && "$r" == deny*"python3 -I ~/.claude/claude-json-keys.py"* ]] || [[ "$2" == no && "$r" == deny* && "$r" != *claude-json-keys* ]]; then
    pass "$1"
  else
    fail "$1" "$r"
  fi
}
hint_is "env-guard: /doctor's jq read"            yes env-guard.sh Bash '{"command":"jq '"'"'.installMethod'"'"' ~/.claude.json"}'
hint_is "env-guard: cat of the file"              yes env-guard.sh Bash '{"command":"cat ~/.claude.json"}'
hint_is "env-guard: \$HOME spelling"               yes env-guard.sh Bash '{"command":"cat $HOME/.claude.json"}'
hint_is "env-guard: another dotfile, no hint"     no  env-guard.sh Bash '{"command":"cat ~/.netrc"}'
hint_is "env-guard: a project's file, no hint"    no  env-guard.sh Bash '{"command":"cat repo/.claude.json"}'
hint_is "env-guard: the .backup copy, no hint"    no  env-guard.sh Bash '{"command":"cat ~/.claude.json.backup"}'
hint_is "env-guard: the file, then a pipe"        yes env-guard.sh Bash '{"command":"cat ~/.claude.json | jq .installMethod"}'
hint_is "env-guard: \${HOME} spelling"             yes env-guard.sh Bash '{"command":"cat ${HOME}/.claude.json"}'
hint_is "env-guard: \"\$HOME\" quoted"              yes env-guard.sh Bash '{"command":"cat \"$HOME\"/.claude.json"}'
hint_is "env-guard: the expanded path, any case"  yes env-guard.sh Bash "{\"command\":\"cat $H/.claude.json\"}"
hint_is "env-guard: the .backup copy, then the file" yes env-guard.sh Bash '{"command":"cat ~/.claude.json.backup; cat ~/.claude.json"}'
hint_is "env-guard: the .backup copy, then the file on the next line" yes env-guard.sh Bash \
  "$(jq -nc --arg c "$(printf 'cat ~/.claude.json.backup\ncat ~/.claude.json')" '{command:$c}')"
hint_is "env-guard: \"\${HOME}\" quoted"            yes env-guard.sh Bash '{"command":"cat \"${HOME}\"/.claude.json"}'
SECONDS=0
hint_is "env-guard: an 80 KB command naming the file" yes env-guard.sh Bash \
  "$(jq -nc --arg c "echo $(printf 'a %.0s' $(seq 40000))"$'\n'"cat ~/.claude.json" '{command:$c}')"
if (( SECONDS < 20 )); then pass "and it took under 20 s (a quadratic hint check took 56)"
else fail "and it took under 20 s (a quadratic hint check took 56)" "${SECONDS} s"; fi
SECONDS=0
hint_is "env-guard: 3,000 reads of the .backup copy, no hint" no env-guard.sh Bash \
  "$(jq -nc --arg c "$(printf 'cat ~/.claude.json.backup; %.0s' $(seq 3000))" '{command:$c}')"
if (( SECONDS < 20 )); then pass "and it took under 20 s (one glob per repeated match took 82)"
else fail "and it took under 20 s (one glob per repeated match took 82)" "${SECONDS} s"; fi
SECONDS=0
hint_is "env-guard: 3,000 distinct reads of the .backup copy, no hint" no env-guard.sh Bash \
  "$(jq -nc --arg c "$(for i in $(seq 3000); do printf 'head -n%s ~/.claude.json.backup; ' "$i"; done)" '{command:$c}')"
if (( SECONDS < 20 )); then pass "and it took under 20 s (the cap holds it to 20 globs)"
else fail "and it took under 20 s (the cap holds it to 20 globs)" "${SECONDS} s"; fi
# The cap counts distinct matches with the file name in them: another file's match
# never counts, and a repeat counts once.
others() { local i; for i in $(seq "$1"); do printf 'head -n%s ~/.netrc; ' "$i"; done; }
backups() { local i; for i in $(seq "$1"); do printf 'head -n%s ~/.claude.json.backup; ' "$i"; done; }
hint_is "env-guard: one other read, then the file" yes env-guard.sh Bash \
  "$(jq -nc --arg c "$(others 1)cat ~/.claude.json" '{command:$c}')"
hint_is "env-guard: 25 reads of another dotfile, then the file" yes env-guard.sh Bash \
  "$(jq -nc --arg c "$(others 25)cat ~/.claude.json" '{command:$c}')"
hint_is "env-guard: one .backup read 30 times, then the file" yes env-guard.sh Bash \
  "$(jq -nc --arg c "$(printf 'head -n1 ~/.claude.json.backup; %.0s' $(seq 30))cat ~/.claude.json" '{command:$c}')"
hint_is "env-guard: 19 distinct .backup reads, then the file (20)" yes env-guard.sh Bash \
  "$(jq -nc --arg c "$(backups 19)cat ~/.claude.json" '{command:$c}')"
hint_is "env-guard: 20 distinct .backup reads, then the file (21): no hint" no env-guard.sh Bash \
  "$(jq -nc --arg c "$(backups 20)cat ~/.claude.json" '{command:$c}')"
# Any case: env-guard matches some texts lowercased.
hint_is "env-guard: the expanded path in lower case" yes env-guard.sh Bash \
  "$(jq -nc --arg c "cat $(printf '%s' "$H" | tr '[:upper:]' '[:lower:]')/.claude.json" '{command:$c}')"
hint_is "env-guard: the file name in upper case" yes env-guard.sh Bash '{"command":"cat ~/.CLAUDE.JSON"}'
# The check on its own: a match at the very end of the text counts; one followed by
# a name character does not.
( source "$REPO/hooks/lib/paths.sh"; match_names_home_claude_json 'cat ~/.claude.json' 'cat ~/.claude.json' ) \
  && pass "a match at the end of the text names the file" || fail "a match at the end of the text names the file" "no"
( source "$REPO/hooks/lib/paths.sh"; match_names_home_claude_json 'cat ~/.claude.json' 'cat ~/.claude.json.bak' ) \
  && fail "a match followed by .bak does not" "yes" || pass "a match followed by .bak does not"
( source "$REPO/hooks/lib/paths.sh"; match_names_home_claude_json 'cat ~/.CLAUDE.JSON' 'cat ~/.CLAUDE.JSON' ) \
  && pass "a match in upper case names the file" || fail "a match in upper case names the file" "no"
hint_is "env-guard: another file denied, the home file only named" no env-guard.sh Bash '{"command":"cat ~/.netrc; ls -l ~/.claude.json"}'
hint_is "env-guard: a secret variable, the home file only named"   no env-guard.sh Bash '{"command":"echo $GITHUB_TOKEN; ls ~/.claude.json"}'
hint_is "env-guard: a project's file read, the home file only named" no env-guard.sh Bash '{"command":"cat repo/.claude.json && ls ~/.claude.json"}'
hint_is "Read of the file"                        yes sensitive-file-guard.sh Read "{\"file_path\":\"$H/.claude.json\"}"
ln -s "$H/.claude.json" "$H/cj-link.json"
hint_is "Read through a link to the file"         yes sensitive-file-guard.sh Read "{\"file_path\":\"$H/cj-link.json\"}"
hint_is "Edit of the file, no hint"               no  sensitive-file-guard.sh Edit "{\"file_path\":\"$H/.claude.json\",\"old_string\":\"a\",\"new_string\":\"b\"}"
hint_is "Read of another dotfile, no hint"        no  sensitive-file-guard.sh Read "{\"file_path\":\"$H/.netrc\"}"
R=$(reason env-guard.sh Bash "$(jq -nc --arg c "$(printf "python3 - <<EOF\nprint(\"it's\")\nEOF\ncat ~/.claude.json")" '{command:$c}')")
if [[ "$R" == deny*claude-json-keys.py*"an apostrophe in a heredoc body"* ]]; then pass "a heredoc's apostrophe: both hints"
else fail "a heredoc's apostrophe: both hints" "$R"; fi
check_eq "the reader's own command passes env-guard" "allow " "$(reason env-guard.sh Bash '{"command":"python3 -I ~/.claude/claude-json-keys.py"}')"

echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit $FAIL
