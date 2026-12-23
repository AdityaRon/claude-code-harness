#!/usr/bin/env bash
# Tests for the deleted-host-binary diagnosis: lib.sh's claude_host,
# host_binary_check and stale_claude_hosts on a ps snapshot file
# (CLAUDE_HOST_PS), the session-start call, hooks/tcc-check.sh on Bash output,
# and doctor.sh --hosts. No real TCC denial is needed: the check tests whether
# the host's binary path exists, which is the measured cause.
set -u
PASS=0; FAIL=0
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1
has() { if printf '%s' "$3" | grep -qF -- "$2"; then pass "$1"; else fail "$1" "missing: $2 in [$3]"; fi; }
lacks() { if printf '%s' "$3" | grep -qF -- "$2"; then fail "$1" "unexpected: $2 in [$3]"; else pass "$1"; fi; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
mkdir -p "$HOME/Desktop" "$HOME/.claude/state" "$TMP/repo"
export CLAUDE_STATE_DIR="$TMP/state" CLAUDE_MEMORY_PROJECTS_DIR="$TMP/projects"
export CLAUDE_HARNESS_LATEST="$TMP/no-latest" CLAUDE_HARNESS_VERSION="$TMP/no-version"
export CLAUDE_CLI_UPGRADED="$TMP/cli-upgraded" CLAUDE_AUDIT_LOG="$TMP/audit.log"
mkdir -p "$CLAUDE_STATE_DIR" "$CLAUDE_MEMORY_PROJECTS_DIR"

# A background session: launchd → host → resume client → zsh → bash (400), and a
# terminal one: iTerm2 → zsh → claude → zsh (530). Both binaries start out deleted.
BIN="$TMP/Caskroom/claude-code@latest/2.1.307/claude"
TBIN="$TMP/Caskroom/claude-code@latest/2.1.300/claude"
mkdir -p "$(dirname "$BIN")" "$(dirname "$TBIN")"
export CLAUDE_HOST_PS="$TMP/ps.txt"
cat > "$CLAUDE_HOST_PS" <<EOF
    1     0 /sbin/launchd
  100     1 $BIN
  200   100 $BIN
  300   200 /bin/zsh
  400   300 /bin/bash
  500     1 /Applications/iTerm.app/Contents/MacOS/iTerm2
  510   500 /bin/zsh
  520   510 $TBIN
  530   520 /bin/zsh
  600     1 /Applications/Claude.app/Contents/Frameworks/Electron Framework.framework/Helpers/chrome_crashpad_handler
EOF
lib() { bash -c "source hooks/lib.sh; $*"; }

echo "=== claude_host: the top-most claude above a pid, and its parent ==="
OUT=$(lib 'claude_host 400')
[ "$OUT" = "$(printf '100\t1\t%s\tlaunchd' "$BIN")" ] && pass "background: the host (100), not the client (200); parent launchd" || fail "background chain" "[$OUT]"
OUT=$(lib 'claude_host 530')
[ "$OUT" = "$(printf '520\t510\t%s\t/Applications/iTerm.app/Contents/MacOS/iTerm2' "$TBIN")" ] && pass "terminal: the one claude, and the app above it" || fail "terminal chain" "[$OUT]"
[ -z "$(lib 'claude_host 600')" ] && pass "no claude above: nothing" || fail "no claude" "$(lib 'claude_host 600')"

echo ""
echo "=== host_binary_check: a deleted host binary is named, with the fix ==="
OUT=$(CLAUDE_HOST_START=400 lib 'host_binary_check'); RC=$?
[ "$RC" = 1 ] && pass "returns 1" || fail "returns 1" "rc=$RC"
has "heads the diagnosis" "## This session's Claude Code binary is gone" "$OUT"
has "names the host pid and the path" "pid 100, runs from $BIN, which no longer exists" "$OUT"
has "names the symptom" "'Operation not permitted'" "$OUT"
has "and the fix" "restart this session" "$OUT"
has "and the way out, at the installed path" "~/.claude/relocate-clones.sh" "$OUT"
has "and the all-hosts check, from the installed lib.sh" "source ~/.claude/hooks/lib.sh; stale_claude_hosts" "$OUT"
lacks "no marker: no updater line" "harness-update.sh's last CLI upgrade" "$OUT"
printf 'claude-code@latest 2.1.306 -> 2.1.307 at 2026-10-22T21:27:26Z; pids running the old binary: 100\n' > "$CLAUDE_CLI_UPGRADED"
OUT=$(CLAUDE_HOST_START=400 lib 'host_binary_check')
has "the updater's record is named when present" "harness-update.sh's last CLI upgrade: claude-code@latest 2.1.306 -> 2.1.307" "$OUT"
rm -f "$CLAUDE_CLI_UPGRADED"

echo ""
echo "=== silent when the binary exists, or the session is under a terminal app ==="
: > "$BIN"
OUT=$(CLAUDE_HOST_START=400 lib 'host_binary_check'); RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && pass "binary present: silent, returns 0" || fail "present" "rc=$RC [$OUT]"
rm -f "$BIN"
OUT=$(CLAUDE_HOST_START=530 lib 'host_binary_check'); RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && pass "under iTerm2, binary gone: silent (the app's grant covers it)" || fail "terminal" "rc=$RC [$OUT]"
OUT=$(CLAUDE_HOST_START=600 lib 'host_binary_check'); RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && pass "no claude above: silent" || fail "none" "rc=$RC [$OUT]"
OUT=$(CLAUDE_HOST_BIN="$TMP/none/claude" CLAUDE_HOST_PID=77 lib 'host_binary_check'); RC=$?
[ "$RC" = 1 ] && [[ "$OUT" == *"pid 77, runs from $TMP/none/claude"* ]] && pass "CLAUDE_HOST_BIN seam stands in for the walk" || fail "seam" "rc=$RC [$OUT]"
OUT=$(CLAUDE_HOST_BIN=claude lib 'host_binary_check'); RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && pass "a bare comm (Linux ps): nothing to test, silent" || fail "bare comm" "rc=$RC [$OUT]"

echo ""
echo "=== stale_claude_hosts: every claude process whose binary is gone ==="
OUT=$(lib 'stale_claude_hosts')
[ "$OUT" = "$(printf '100\t%s\n200\t%s\n520\t%s' "$BIN" "$BIN" "$TBIN")" ] && pass "three stale, in ps order" || fail "stale list" "[$OUT]"
: > "$BIN"
OUT=$(lib 'stale_claude_hosts')
[ "$OUT" = "$(printf '520\t%s' "$TBIN")" ] && pass "only the one still gone" || fail "stale list after restore" "[$OUT]"
rm -f "$BIN"

echo ""
echo "=== session-start names the host on every start; silent once it exists ==="
ss() { jq -nc --arg s "$1" --arg d "$TMP/repo" '{source:$s, session_id:"sess-host", cwd:$d, hook_event_name:"SessionStart"}' | CLAUDE_HOST_START=400 bash hooks/session-start.sh 2>/dev/null; }
for s in startup resume compact clear; do
  has "$s: names the deleted binary" "pid 100, runs from $BIN" "$(ss "$s")"
done
: > "$BIN"
lacks "binary present: nothing" "binary is gone" "$(ss startup)"
rm -f "$BIN"

echo ""
echo "=== tcc-check: an 'Operation not permitted' error under a TCC folder names the cause ==="
hook() {   # hook EVENT CWD STDOUT STDERR [TOOL] [COMMAND]: one payload, shaped as Claude Code sends it
  # (captured from a headless run): a failure's output follows "Exit code N" in
  # .error, stdout then stderr, one line each.
  jq -nc --arg ev "$1" --arg d "$2" --arg o "$3" --arg e "$4" --arg t "${5:-Bash}" --arg c "${6:-x}" \
    '{tool_name:$t, hook_event_name:$ev, tool_input:{command:$c}, cwd:$d, session_id:"sess-host"}
     + if $ev == "PostToolUseFailure" then {error:([("Exit code 1"), $o, $e] | map(select(. != "")) | join("\n"))}
       else {tool_response:{stdout:$o, stderr:$e, interrupted:false}} end' \
    | CLAUDE_HOST_START=400 bash hooks/tcc-check.sh 2>&1 >/dev/null; echo "rc=$?"
}
post() { hook PostToolUse "$1" "" "$2" "${3:-Bash}"; }   # post CWD STDERR [TOOL]
failed() { hook PostToolUseFailure "$1" "" "$2"; }      # failed CWD ERROR
fires() { if [[ "$2" == *rc=2* ]]; then pass "$1"; else fail "$1" "[$2]"; fi; }
silent() { if [ "$2" = "rc=0" ]; then pass "$1"; else fail "$1" "[$2]"; fi; }
P="Operation not permitted"
D="$HOME/Desktop/repo"
GETCWD="shell-init: error retrieving current directory: getcwd: cannot access parent directories: $P"
ERR="fatal: couldn't read $D/.git/packed-refs: $P"
OUT=$(post "$D" "$ERR")
has "exit 2, so the text reaches the model" "rc=2" "$OUT"
has "says it is TCC" "macOS privacy control (TCC)" "$OUT"
has "quotes the line it read" "From: $ERR" "$OUT"
has "names the host" "pid 100, runs from $BIN" "$OUT"
fires "a failed call (PostToolUseFailure), read from .error" "$(failed "$D" "$ERR")"
fires "a call that exited 0, the denial in stdout" "$(hook PostToolUse "$TMP/repo" "ls: $HOME/Documents/x: $P" "")"
fires "cwd elsewhere, the line names a Desktop path" "$(post "$TMP/repo" "ls: $HOME/Desktop: $P")"
fires "zsh's own error, a relative path in a TCC cwd" "$(failed "$D" "(eval):1: operation not permitted: notes.txt")"
fires "python's error names a Downloads path" "$(failed "$TMP/repo" "PermissionError: [Errno 1] $P: '$HOME/Downloads/a.csv'")"
fires "getcwd in a TCC cwd" "$(failed "$D" "$GETCWD")"
fires "iCloud Drive" "$(post "$TMP/repo" "cp: $HOME/Library/Mobile Documents/com~apple~CloudDocs/a: $P")"
fires "from the home folder, a relative Desktop path" "$(post "$HOME" "ls: Desktop: $P")"
fires "node's EPERM" "$(failed "$TMP/repo" "Error: EPERM: operation not permitted, open '$HOME/Desktop/a.txt'")"
fires "Go's lower-case error" "$(failed "$TMP/repo" "open $HOME/Desktop/a: operation not permitted")"
fires "Rust's (os error 1)" "$(failed "$TMP/repo" "rg: $HOME/Desktop/a: Operation not permitted (os error 1)")"
fires "zsh's error with a zsh:1: prefix" "$(failed "$D" "zsh:1: operation not permitted: notes.txt")"
fires "a ~/ path, from elsewhere" "$(post "$TMP/repo" "cp: ~/Desktop/a: Operation not permitted")"
fires "a relative ../Desktop from a home subfolder" "$(post "$HOME/code" "ls: ../Desktop: Operation not permitted")"
fires "a relative protected path beside an absolute one" "$(post "$HOME" "mv: rename Desktop/a to /tmp/a: Operation not permitted")"
fires "a relative name after the command's own cd" \
  "$(hook PostToolUseFailure "$TMP/repo" "" "rm: f: $P" Bash "cd ~/Desktop/repo && rm f")"
fires "both streams of a failure, stdout first" "$(hook PostToolUseFailure "$TMP/repo" "partial" "ls: $HOME/Desktop: $P")"
silent "a relative name after a cd elsewhere" \
  "$(hook PostToolUseFailure "$TMP/repo" "" "rm: f: $P" Bash "cd /opt && rm f")"
silent "grep -n output holding zsh's shape" "$(hook PostToolUse "$D" "notes.md:3:(eval):1: operation not permitted: f" "")"
silent "grep -n output of a log line" "$(hook PostToolUse "$D" "app.log:12:open failed: $P" "")"
silent "prose quoting zsh's error in backticks" "$(hook PostToolUse "$D" "\`(eval):1: operation not permitted: f\` is zsh's form" "")"
silent "a PR body quoting python's error" "$(hook PostToolUse "$D" "  - \`PermissionError: [Errno 1] $P: 'f'\` (python)" "")"
silent "a PR body quoting node's error" "$(hook PostToolUse "$D" "- node's \`EPERM: operation not permitted, open 'f'\`" "")"
silent "getcwd elsewhere" "$(failed "$TMP/repo" "$GETCWD")"
silent "not a TCC folder" "$(post "$TMP/repo" "ls: /opt/x: $P")"
silent "a TCC cwd, but the line names a path outside it" "$(post "$D" "rm: /opt/x: $P")"
silent "a folder that only starts like one" "$(post "$TMP/repo" "ls: $HOME/Desktop2/x: $P")"
silent "grep output quoting the phrase, in a TCC cwd" \
  "$(hook PostToolUse "$D" "hooks/tcc-check.sh:13:case \"\$INPUT\" in *\"$P\"*) ;;" "")"
silent "a test file's quoted error naming a Desktop path" \
  "$(hook PostToolUse "$D" "tests/host-binary.test.sh:118:ERR=\"fatal: couldn't read $D/.git/packed-refs: $P\"" "")"
silent "prose quoting it, in a TCC cwd" "$(hook PostToolUse "$D" "when a Bash result holds \"$P\" and the cwd" "")"
silent "a failure whose output only quotes it" "$(failed "$D" "grep: \"$P\" is quoted here")"
silent "not a Bash call" "$(post "$D" "$ERR" Read)"
OUT=$(jq -nc --arg d "$D" --arg c "true # ls: $D: $P" \
  '{tool_name:"Bash", hook_event_name:"PostToolUse", tool_input:{command:$c}, tool_response:{stdout:"ok", stderr:""}, cwd:$d}' \
  | bash hooks/tcc-check.sh 2>&1; echo "rc=$?")
silent "the words only in the command, not the result" "$OUT"
OUT=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls"},"tool_response":{"stdout":"ok"},"cwd":"/x"}' | bash hooks/tcc-check.sh 2>&1; echo "rc=$?")
silent "an ordinary result" "$OUT"
REG=$(jq -r '.hooks | to_entries[] | .key as $e | .value[] | select(.matcher == "Bash")
             | .hooks[] | select(.command | endswith("/tcc-check.sh")) | $e' config/settings.json | sort | tr '\n' ' ')
[ "$REG" = "PostToolUse PostToolUseFailure " ] && pass "settings.json runs it after Bash calls that pass and that fail" \
  || fail "settings.json runs it after Bash calls that pass and that fail" "[$REG]"
: > "$BIN"
OUT=$(post "$D" "$ERR")
has "binary present: TCC named, the grant itself pointed at" "host binary exists" "$OUT"
has "and the installed relocate tool" "~/.claude/relocate-clones.sh" "$OUT"
# The quoted line is cut at 300 bytes, whole characters only, whatever the locale.
# Two lines a byte apart, so one of them puts byte 300 inside a two-byte é.
for tool in ls lsx; do
  LONG="$tool: $HOME/Desktop/$(printf 'é%.0s' $(seq 1 200)): $P"
  OUT=$(jq -nc --arg d "$D" --arg e "$LONG" '{tool_name:"Bash", hook_event_name:"PostToolUse", tool_input:{command:"x"}, tool_response:{stdout:$e, stderr:""}, cwd:$d}' \
    | LC_ALL=C CLAUDE_HOST_START=400 bash hooks/tcc-check.sh 2>&1 >/dev/null)
  printf '%s' "$OUT" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 && pass "the quoted line stays valid UTF-8 in the C locale ($tool)" \
    || fail "the quoted line in the C locale ($tool)" "cut mid-character"
done
lacks "and no deleted-binary line" "binary is gone" "$OUT"
rm -f "$BIN"

echo ""
echo "=== tcc-check: a SIGKILL or a memory monitor's latch stops the turn; text does not ==="
export CLAUDE_HARNESS_STATE="$TMP/hstate"
KLD="$CLAUDE_HARNESS_STATE/kill-latch"
kp() {   # kp EVENT SID STDOUT|ERROR [TOOL]: rc and stderr of one payload
  jq -nc --arg ev "$1" --arg s "$2" --arg o "$3" --arg t "${4:-Bash}" \
    '{tool_name:$t, hook_event_name:$ev, tool_input:{command:"python3 -m pytest tests/mutants"}, cwd:"/w", session_id:$s}
     + if $ev == "PostToolUseFailure" then {error:$o} else {tool_response:{stdout:$o, stderr:"", interrupted:false}} end' \
    | bash hooks/tcc-check.sh 2>&1; echo "rc=$?"
}
OUT=$(kp PostToolUseFailure k1 $'Exit code 137\nKilled: 9')
fires "Exit code 137: exit 2" "$OUT"
has "says SIGKILL" "ended by SIGKILL (Exit code 137)" "$OUT"
has "says do not re-run, commit, push or merge, end the turn" "Do not re-run the command, its tests or mutants, and do not commit, push or merge" "$OUT"
has "says a partial output is not a result" "its output is incomplete. Discard it." "$OUT"
has "names the latch" "$KLD/k1" "$OUT"
has "and how it lifts" "The latch lifts at the user's next prompt, or expires 6 h after it was written." "$OUT"
[[ "$(sed -n 2p "$KLD/k1" 2>/dev/null)" == "tcc-check "* && "$(sed -n 3p "$KLD/k1")" == "Exit code 137 from: python3 -m pytest tests/mutants" ]] \
  && pass "and writes it, for git-guard" || fail "137 latch" "$(cat "$KLD/k1" 2>&1)"
[[ "$(sed -n 4p "$KLD/k1" 2>/dev/null)" == armed ]] && pass "armed: the model was told, so the next prompt lifts it" || fail "137 latch armed" "$(cat "$KLD/k1" 2>&1)"
fires "the latch: the next call in that session, a clean one, is told too" "$(kp PostToolUse k1 ok)"
[[ "$(grep -c '^armed$' "$KLD/k1")" == 1 ]] && pass "and the latch is armed once, not again" || fail "armed once" "$(cat "$KLD/k1")"
silent "another session: silent" "$(kp PostToolUse k2 ok)"
silent "exit 137 only in the output's text: silent" "$(kp PostToolUseFailure k2 $'Exit code 1\nFAIL test_x: got=137')"
silent "a 137 quoted in stdout: silent" "$(kp PostToolUse k2 '"error":"Exit code 137')"
silent "Exit code 1370 is not 137" "$(kp PostToolUseFailure k2 'Exit code 1370')"
silent "not a Bash call: silent" "$(kp PostToolUse k1 ok Read)"
printf '%s\nmem-monitor 2026-12-19T00:47:00-0800\nPaused pid 45288\n' "$(( $(date +%s) + 600 ))" > "$KLD/k3"
OUT=$(kp PostToolUse k3 ok)
fires "the monitor's latch: exit 2" "$OUT"
has "says the monitor found it" "mem-monitor found a process in this session's work holding at least half of RAM, under memory pressure" "$OUT"
has "and quotes its alert" "mem-monitor's alert: Paused pid 45288" "$OUT"
[[ "$(sed -n 4p "$KLD/k3")" == armed ]] && pass "telling the model arms the monitor's latch" || fail "monitor latch armed" "$(cat "$KLD/k3")"
mkdir -p "$CLAUDE_HARNESS_STATE/mem-monitor"
printf '%s\nk4\nMemory: pid 70245, 30.1 GiB\n' "$(( $(date +%s) - 120 ))" > "$CLAUDE_HARNESS_STATE/mem-monitor/last-alert"
has "a 137 with a recent monitor alert naming this session: quotes it" "mem-monitor's last alert (2 min ago): Memory: pid 70245, 30.1 GiB" "$(kp PostToolUseFailure k4 'Exit code 137')"
OUT=$(kp PostToolUseFailure k7 'Exit code 137')
fires "a 137 in another session: stops it" "$OUT"
lacks "but never quotes an alert that names a different session" "70245" "$OUT"
printf '%s\n-\nMemory: pid 70245, 30.1 GiB\n' "$(( $(date +%s) - 120 ))" > "$CLAUDE_HARNESS_STATE/mem-monitor/last-alert"
AT=$(( $(date +%s) - 120 ))
printf '%s\nk2\nPaused pid 111\n%s\nk20\nPaused pid 222\n%s\nk20\nPaused pid 333\n' "$AT" "$AT" "$AT" > "$CLAUDE_HARNESS_STATE/mem-monitor/last-alert"
OUT=$(kp PostToolUseFailure k20 'Exit code 137')
has "of several alerts, the newest to this session is quoted" "last alert (2 min ago): Paused pid 222" "$OUT"
lacks "and not another session's newer one" "pid 111" "$OUT"
printf '%s\n-\nMemory: pid 70245, 30.1 GiB\n' "$AT" > "$CLAUDE_HARNESS_STATE/mem-monitor/last-alert"
lacks "nor one that names no session" "70245" "$(kp PostToolUseFailure k8 'Exit code 137')"
printf '%s\nmem-monitor x\nold\n' "$(( $(date +%s) - 1 ))" > "$KLD/k5"
silent "an expired latch: silent" "$(kp PostToolUse k5 ok)"
[[ ! -e "$KLD/k5" ]] && pass "and deleted, so this session's next calls start no jq" || fail "expired latch deleted" "still there"
printf 'garbage\n' > "$KLD/k6"
silent "a latch it cannot read: silent (fails open)" "$(kp PostToolUse k6 ok)"
# A subagent's call carries its parent's session_id and its own agent_id (hooks
# reference: common input fields). Telling the subagent is not telling the main
# model, so it arms nothing and latch-lift.sh tells the main model at the next prompt.
kpa() {   # kpa EVENT SID STDOUT|ERROR: kp, from a subagent
  jq -nc --arg ev "$1" --arg s "$2" --arg o "$3" \
    '{tool_name:"Bash", hook_event_name:$ev, tool_input:{command:"python3 -m pytest tests/mutants"}, cwd:"/w", session_id:$s,
      agent_id:"a1b2c3", agent_type:"general-purpose"}
     + if $ev == "PostToolUseFailure" then {error:$o} else {tool_response:{stdout:$o, stderr:"", interrupted:false}} end' \
    | bash hooks/tcc-check.sh 2>&1; echo "rc=$?"
}
fires "a subagent's 137: stops the subagent" "$(kpa PostToolUseFailure k10 'Exit code 137')"
[[ "$(sed -n 3p "$KLD/k10" 2>/dev/null)" == "Exit code 137 from: python3 -m pytest tests/mutants" && -z "$(sed -n 4p "$KLD/k10")" ]] \
  && pass "and writes the latch unarmed: the main model was not told" || fail "subagent 137 latch" "$(cat "$KLD/k10" 2>&1)"
fires "the subagent's next call: told again" "$(kpa PostToolUse k10 ok)"
[[ "$(grep -c '^armed$' "$KLD/k10")" == 0 ]] && pass "and still unarmed" || fail "subagent armed" "$(cat "$KLD/k10")"
fires "the main session's own call: told" "$(kp PostToolUse k10 ok)"
[[ "$(grep -c '^armed$' "$KLD/k10")" == 1 ]] && pass "and that arms it" || fail "main arms" "$(cat "$KLD/k10")"
printf '%s\nmem-monitor x\nMemory: pid 1\n' "$(( $(date +%s) + 600 ))" > "$KLD/k11"
fires "the monitor's latch, a subagent's call: told" "$(kpa PostToolUse k11 ok)"
[[ "$(grep -c '^armed$' "$KLD/k11")" == 0 ]] && pass "and not armed" || fail "monitor latch, subagent" "$(cat "$KLD/k11")"
rm -f "$KLD/k10" "$KLD/k11"
# Counted, not timed: with no latch on the machine, a result or a failure starts no
# program and no subshell; with another session's latch, one jq. Shims log the
# programs on lib.sh's PATH; subshells are the rises in BASH_SUBSHELL in a trace.
XSH="$TMP/xshim" XLOG="$TMP/xlog"; mkdir -p "$XSH" "$TMP/xh"; cp -R hooks/. "$TMP/xh/"
for n in jq date mkdir mv rm head iconv grep sed cat ps; do
  r=$(command -v "$n" 2>/dev/null) || continue
  printf '#!/bin/sh\necho %s >> "%s"\nexec "%s" "$@"\n' "$n" "$XLOG" "$r" > "$XSH/$n"; chmod +x "$XSH/$n"
done
sed "s#^export PATH=\"#export PATH=\"$XSH:#" hooks/lib.sh > "$TMP/xh/lib.sh"
xcount() {   # xcount EVENT: sets XE (programs), XW (which) and XS (subshells)
  local o=ok; [[ $1 == PostToolUseFailure ]] && o=$'Exit code 1\nFAIL'
  PL=$(jq -nc --arg ev "$1" --arg o "$o" '{tool_name:"Bash", hook_event_name:$ev, tool_input:{command:"make"}, cwd:"/w", session_id:"k9"}
    + if $ev == "PostToolUseFailure" then {error:$o} else {tool_response:{stdout:$o, stderr:""}} end')
  : > "$XLOG"
  printf '%s' "$PL" | bash "$TMP/xh/tcc-check.sh" >/dev/null 2>&1
  XE=$(wc -l < "$XLOG" | tr -d ' ') XW=$(sort "$XLOG" | uniq -c | tr -s ' \n' ' ')
  XS=$(printf '%s' "$PL" | PS4='+@${BASH_SUBSHELL}@ ' bash -x "$TMP/xh/tcc-check.sh" 2>&1 >/dev/null \
    | sed -n 's/^+*@\([0-9]*\)@.*/\1/p' | awk 'BEGIN { p = 0 } { if ($1 > p) n += $1 - p; p = $1 } END { print n + 0 }')
}
mv "$KLD" "$KLD.aside"
for ev in PostToolUse PostToolUseFailure; do
  xcount "$ev"
  [[ "$XE" == 0 && "$XS" == 0 ]] && pass "$ev, no latch on the machine: no program, no subshell" \
    || fail "$ev, no latch: process count" "$XE programs ($XW), $XS subshells"
done
mkdir -p "$KLD"; printf '%s\nmem-monitor x\nold\n' "$(( $(date +%s) - 1 ))" > "$KLD/k9"
xcount PostToolUse
[[ ! -e "$KLD/k9" && "$XW" == *rm* ]] && pass "the session's own expired latch: deleted" || fail "own expired latch" "$XE programs ($XW)"
xcount PostToolUse
[[ "$XE" == 0 ]] && pass "and its next call starts no program" || fail "after the expired latch" "$XE programs ($XW)"
rm -rf "$KLD"; mv "$KLD.aside" "$KLD"
xcount PostToolUse
[[ "$XE" == 1 && "$XW" == *"1 jq"* ]] && pass "another session's latch: one jq, to read the session id" || fail "other session's latch: process count" "$XE programs ($XW)"
unset CLAUDE_HARNESS_STATE

echo ""
echo "=== doctor.sh --hosts: lists the stale processes, exit 1; exit 0 when none ==="
OUT=$(bash doctor.sh --hosts 2>&1); RC=$?
[ "$RC" = 1 ] && pass "exit 1 with stale hosts" || fail "exit 1" "rc=$RC"
has "lists pid 100" "pid 100  $BIN" "$OUT"
has "lists pid 520" "pid 520  $TBIN" "$OUT"
: > "$BIN"; : > "$TBIN"
OUT=$(bash doctor.sh --hosts 2>&1); RC=$?
[ "$RC" = 0 ] && [[ "$OUT" == *"still has its binary"* ]] && pass "every binary present: exit 0" || fail "exit 0" "rc=$RC [$OUT]"

echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit $FAIL
