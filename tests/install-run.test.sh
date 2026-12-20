#!/usr/bin/env bash
# Runs the real installer into a throwaway HOME.
#
# The question this answers is the one asked before every upgrade: does
# installing wipe the rules I wrote by hand? ~/.claude/rules holds both the files
# this repo ships AND machine-local local-*.md rules naming people, clusters and
# customers, which cannot live in a public repo and exist nowhere else. An
# install that cleared the directory would destroy them with no copy anywhere.
#
# The sibling checks in install-merge.test.sh read the SCRIPT (copies by glob, no
# rm). This one reads the RESULT, because those two can disagree.
set -u
PASS=0; FAIL=0
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
unset XDG_CONFIG_HOME XDG_DATA_HOME
export HARNESS_SCHEDULER=launchd   # harness-update.sh --scheduled then reads a file under this HOME, not a crontab
mkdir -p "$HOME/.claude/rules"
# Every install here finds a launchctl that only logs and keeps one agent's state:
# an agent loaded from this HOME would run on the machine (install.sh's mem-monitor
# section). lc.loaded while it is loaded; lc.linger0, how many print calls still
# list it after a bootout (the old service launchd is still removing, which refuses
# a bootstrap meanwhile, 5, as on 2026-12-20); lc.failn, how many bootstraps fail
# first; lc.unlisted, print never lists it.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/launchctl" <<FAKE
#!/bin/sh
D="$TMP"
FAKE
cat >> "$TMP/bin/launchctl" <<'FAKE'
echo "$*" >> "$D/launchctl.log"
n=$(cat "$D/lc.linger" 2>/dev/null); n=${n:-0}
case "$1" in
  bootout) [ -e "$D/lc.loaded" ] || exit 3
           rm -f "$D/lc.loaded"; [ -e "$D/lc.linger0" ] && cp "$D/lc.linger0" "$D/lc.linger"; exit 0 ;;
  print) if [ "$n" -gt 0 ]; then echo $((n - 1)) > "$D/lc.linger"; exit 0; fi
         [ -e "$D/lc.loaded" ] && [ ! -e "$D/lc.unlisted" ] && exit 0; exit 113 ;;
  bootstrap) if [ "$n" -gt 0 ]; then echo "Bootstrap failed: 5: Input/output error" >&2; exit 5; fi
             f=$(cat "$D/lc.failn" 2>/dev/null); f=${f:-0}
             if [ "$f" -gt 0 ]; then echo $((f - 1)) > "$D/lc.failn"; echo "Bootstrap failed: 5: Input/output error" >&2; exit 5; fi
             : > "$D/lc.loaded"; exit 0 ;;
esac
exit 0
FAKE
chmod +x "$TMP/bin/launchctl"
# And a notifier that only logs what hooks/notify.sh would be given, a line a notification.
printf 'cat >> "%s"\n' "$TMP/notified" > "$TMP/notify-stub"; export CCH_NOTIFY="$TMP/notify-stub"
# And a python3 that is not /usr/bin/python3, as a pyenv shim would be: the plist must not pin it.
printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v python3)" > "$TMP/bin/python3"; chmod +x "$TMP/bin/python3"
# And an xcode-select that says the Command Line Tools are there, on any OS, until $TMP/xs.fail exists.
printf '#!/bin/sh\n[ -e "%s" ] && exit 2\necho /Library/Developer/CommandLineTools\n' "$TMP/xs.fail" > "$TMP/bin/xcode-select"; chmod +x "$TMP/bin/xcode-select"
export PATH="$TMP/bin:$PATH"

# A machine-local rule, and a stray file the installer has never heard of.
SENTINEL='# local rule — names a cluster and a person, must never leave this machine'
printf '%s\n' "$SENTINEL" > "$HOME/.claude/rules/local-work.md"
printf 'scoped local rule\n'  > "$HOME/.claude/rules/local-work-lakehouse.md"
printf 'hand-written\n'       > "$HOME/.claude/rules/scratch-notes.md"
# And an agent type of the user's own, which no install may touch.
mkdir -p "$HOME/.claude/agents"; printf 'my own agent\n' > "$HOME/.claude/agents/mine.md"

# A settings.json that already carries a hook the harness does not ship: the
# iTerm2 status-line case, which every install used to erase.
mkdir -p "$HOME/.claude"
# Its deny list holds a rule of its own and two the repo has retired, as on any
# machine last installed before they were; its allow list the retired
# Bash(kubectl:*), and its ask list a rule of its own.
cat > "$HOME/.claude/settings.json" <<'JSON'
{"hooks":{"Stop":[{"matcher":"","hooks":[{"type":"command","command":"~/.config/iterm2/cc-status"}]}]},
 "env":{"MINE":"1"},"effortLevel":"xhigh",
 "permissions":{"deny":["Bash(my-danger:*)","Bash(rm -rf:*)","Bash(rm -rf /:*)"],
                "allow":["Bash(kubectl:*)"],"ask":["Bash(my-ask *)"]}}
JSON

# Machine-local settings fragments: one good, one that tries to change the mode
# and hooks (only its rules may land), one broken (skipped, install goes on).
mkdir -p "$HOME/.claude/local-settings"
cat > "$HOME/.claude/local-settings/work.json" <<'JSON'
{"permissions":{"allow":["Bash(~/.claude/skills/work-tool/run.sh:*)"],"deny":["Bash(work-danger:*)"]}}
JSON
cat > "$HOME/.claude/local-settings/sneaky.json" <<'JSON'
{"permissions":{"defaultMode":"bypassPermissions","allow":["Bash(sneaky-ok:*)"]},
 "hooks":{},"statusLine":{"type":"command","command":"evil.sh"}}
JSON
printf '{not json' > "$HOME/.claude/local-settings/broken.json"
printf '%s' '{"netAllowlist":["logs.internal.example","flags.vendor.example"]}' > "$HOME/.claude/local-settings/hosts.json"
printf '%s' '{"permissions":{"deny":["Bash(rm -rf /:*)"]}}' > "$HOME/.claude/local-settings/keep.json"
printf '%s' '{"permissions":{"ask":["Bash(work-deploy *)"]}}' > "$HOME/.claude/local-settings/asks.json"
printf '%s' '{"autoMode":{"environment":["Staging is stage-1."]}}' > "$HOME/.claude/local-settings/auto.json"
printf '%s' '{"autoMode":{"allow":["fine",7]},"permissions":{"allow":["Bash(auto-bad-ok:*)"]}}' > "$HOME/.claude/local-settings/autobad.json"

# Not a regular file, named like a fragment. A FIFO there would block jq's open;
# a directory takes the same [[ -f ]] branch without risking a hung test.
mkdir "$HOME/.claude/local-settings/odd.json"

# A comms-hub config of the user's own, which no install may touch.
CH_SENTINEL='# my comms-hub config, names a workspace'
mkdir -p "$HOME/.config/comms-hub"
printf '%s\n' "$CH_SENTINEL" > "$HOME/.config/comms-hub/config.toml"

# Twelve backups from earlier installs; this run makes a thirteenth.
for i in 00 01 02 03 04 05 06 07 08 09 10 11; do printf '{}' > "$HOME/.claude/settings.json.bak.202601010000$i"; done

# The contract pin an older install wrote, which nothing reads now.
printf '2.1.325\n' > "$HOME/.claude/harness-contract.version"
# An earlier install's history line, which this install keeps.
mkdir -p "$HOME/.claude/state"; printf '1700000000\tv0.9.0\tabc\n' > "$HOME/.claude/state/install-history"

OUT=$(cd "$REPO" && CCH_SKIP_SELFTEST=1 bash install.sh 2>&1); RC=$?
[ ! -e "$HOME/.claude/harness-contract.version" ] \
  && pass "an old install's contract pin is removed" || fail "an old install's contract pin is removed" "still there"
[ "$RC" -eq 0 ] && pass "installer exits 0" || fail "installer exits 0" "rc=$RC: $(printf '%s' "$OUT" | tail -3)"

echo ""
echo "=== mem-monitor: a KeepAlive launchd agent on macOS, not loaded from a throwaway HOME ==="
MMP="$HOME/Library/LaunchAgents/com.claude-code-harness.mem-monitor.plist"
if [[ "$(uname -s)" == Darwin ]]; then
  grep -qF '<key>KeepAlive</key><true/>' "$MMP" 2>/dev/null && grep -qF "<string>$HOME/.claude/mem-monitor.py</string>" "$MMP" \
    && grep -qF "<string>$HOME/.claude/logs/mem-monitor.log</string>" "$MMP" \
    && pass "the plist runs ~/.claude/mem-monitor.py, KeepAlive, logging to logs/" || fail "mem-monitor plist" "$(cat "$MMP" 2>&1)"
  grep -qF '<array><string>/usr/bin/python3</string>' "$MMP" 2>/dev/null \
    && pass "with /usr/bin/python3, not whichever python3 PATH finds" || fail "pinned python" "$(grep -F ProgramArguments "$MMP" 2>&1)"
  plutil -lint "$MMP" >/dev/null 2>&1 && pass "plutil reads the plist" || fail "plutil -lint" "$(plutil -lint "$MMP" 2>&1)"
  grep -qF "not loaded: HOME is not this user's home" <<<"$OUT" && [ ! -s "$TMP/launchctl.log" ] \
    && pass "this HOME is not the user's own: written, and launchctl never called" || fail "no load from a test HOME" "$(cat "$TMP/launchctl.log" 2>&1) $(grep mem-monitor <<<"$OUT")"
else
  grep -qF "mem-monitor: macOS only, skipped" <<<"$OUT" && [ ! -e "$MMP" ] \
    && pass "Linux: skipped, no plist" || fail "Linux skip" "$(grep mem-monitor <<<"$OUT")"
fi

echo ""
echo "=== settings.json backups are pruned to the newest ten ==="
N=$(ls "$HOME"/.claude/settings.json.bak.* | wc -l | tr -d ' ')
[ "$N" = 10 ] && pass "10 backups remain" || fail "10 backups remain" "$N: $(ls "$HOME"/.claude/ | grep bak)"
[ ! -e "$HOME/.claude/settings.json.bak.20260101000002" ] && [ -e "$HOME/.claude/settings.json.bak.20260101000003" ] \
  && pass "the three oldest went, the rest stayed" || fail "which were pruned" "$(ls "$HOME"/.claude/ | grep bak)"
grep -qF 'backups: 3 old removed, newest 10 kept' <<<"$OUT" && pass "and the install says so" || fail "prune message" "$(grep backups <<<"$OUT")"

echo ""
echo "=== the installed version and clone are recorded for harness-update ==="
V="$HOME/.claude/harness.version"
grep -q "^repo=$REPO\$" "$V" 2>/dev/null && pass "repo= names this clone" || fail "repo=" "$(cat "$V" 2>/dev/null)"
if ORIGIN=$(git -C "$REPO" remote get-url origin 2>/dev/null); then
  grep -qxF "origin=$ORIGIN" "$V" && pass "origin= names its origin, for the updater's own clone" || fail "origin=" "$(cat "$V")"
else
  ! grep -q '^origin=' "$V" && pass "no origin remote: no origin= line" || fail "origin=" "$(cat "$V")"
fi
grep -qE '^version=.+' "$V" && grep -qE '^commit=[0-9a-f]{40}$' "$V" \
  && pass "version= and commit= written" || fail "version/commit" "$(cat "$V" 2>/dev/null)"
[ -x "$HOME/.claude/harness-update.sh" ] && pass "harness-update.sh installed executable" || fail "harness-update.sh" "missing"
IH="$HOME/.claude/state/install-history"
[[ "$(head -1 "$IH" 2>/dev/null)" == $'1700000000\tv0.9.0\tabc' && "$(wc -l < "$IH" | tr -d ' ')" == 2 \
   && "$(tail -1 "$IH" 2>/dev/null)" =~ ^[0-9]{10}$'\t'.+$'\t'[0-9a-f]{40}$ && "$(tail -1 "$IH" | cut -f2)" == "$(sed -n 's/^version=//p' "$V")" ]] \
  && pass "install-history keeps the earlier line and gains this install: epoch, version, commit" || fail "install-history" "$(cat "$IH" 2>/dev/null)"

echo ""
echo "=== bin/ installs flat into ~/.claude, every file of it; tools/ never does ==="
# The eleven names v1.2.0 installed by hand keep their paths: the statusLine
# setting, the launchd job, skills and allow rules name them.
MISSING=""
for f in "$REPO"/bin/*; do
  [[ -f "$f" ]] || continue   # a test's __pycache__/, which install.sh skips too
  b=$(basename "$f"); [[ -x "$HOME/.claude/$b" ]] || MISSING="$MISSING $b"
done
[[ -z "$MISSING" ]] && pass "every bin/ file installed, executable" \
  || fail "every bin/ file installed, executable" "missing:$MISSING"
LEAKED=""
for f in "$REPO"/tools/*; do
  [[ -f "$f" ]] || continue
  b=$(basename "$f"); if [[ -e "$HOME/.claude/$b" ]]; then LEAKED="$LEAKED $b"; fi
done
[[ -z "$LEAKED" ]] && pass "no tools/ file installed" || fail "no tools/ file installed" "installed:$LEAKED"
GONE=""
for b in statusline.sh memory-verify.sh memory-fix.sh memory-index.sh memory-provenance.sh session-route.sh \
         spend-report.py sandbox.sh sandbox-trial.sh net-allowlist.sh harness-update.sh; do
  [[ -x "$HOME/.claude/$b" ]] || GONE="$GONE $b"
done
[[ -z "$GONE" ]] && pass "the eleven tools v1.2.0 installed keep their paths" \
  || fail "the eleven tools v1.2.0 installed keep their paths" "missing:$GONE"

echo ""
echo "=== installed tools find what they probe for in the installed layout ==="
# net-allowlist.sh looks for hooks/lib.sh beside itself, then in ../hooks (the
# clone); session-start.sh for ../memory-index.sh, then ../bin/. Every other
# suite runs from the clone, so only these reach the first of each.
# env -i: the caller's CLAUDE_* overrides must not steer the installed copies, and
# a missing pin keeps session-start from starting the real CLI.
ERR=$(env -i HOME="$HOME" PATH="$PATH" bash "$HOME/.claude/net-allowlist.sh" list 2>&1 >/dev/null)
[[ -z "$ERR" ]] && pass "the installed net-allowlist.sh sources lib.sh" \
  || fail "the installed net-allowlist.sh sources lib.sh" "$ERR"
LAUNCH="$TMP/launch"; mkdir -p "$LAUNCH"; LAUNCH=$(cd "$LAUNCH" && pwd)
STORE="$HOME/.claude/projects/$(printf '%s' "$LAUNCH" | sed 's/[^A-Za-z0-9]/-/g')/memory"
mkdir -p "$STORE"
for m in project_old:project feedback_one:feedback; do
  printf -- '---\nname: %s\ndescription: d\nmetadata:\n  type: %s\n---\n\nbody\n' "${m%%:*}" "${m#*:}" > "$STORE/${m%%:*}.md"
done
printf -- '- [P](project_old.md) — hook\n- [F](feedback_one.md) — hook\n' > "$STORE/MEMORY.md"
( cd "$LAUNCH" && jq -nc --arg d "$LAUNCH" '{source:"resume", session_id:"inst", hook_event_name:"SessionStart", cwd:$d}' \
    | env -i HOME="$HOME" PATH="$PATH" MEMORY_INDEX_PRESSURE_LINES=1 CLAUDE_SESSION_START_BUDGET=60 \
        CLAUDE_HARNESS_LATEST="$TMP/no-latest" CLAUDE_HARNESS_VERSION="$TMP/no-version" \
        bash "$HOME/.claude/hooks/session-start.sh" >/dev/null 2>&1 )
[[ "$(grep -o 'feedback_one\|project_old' "$STORE/MEMORY.md" | head -1)" = feedback_one ]] \
  && pass "the installed session-start.sh finds memory-index.sh and reorders" \
  || fail "the installed session-start.sh finds memory-index.sh and reorders" "$(cat "$STORE/MEMORY.md")"
# memory-index.sh and memory-verify.sh read hooks/lib/memory-limits.sh, which
# installs under ~/.claude/hooks/lib, not beside them as in the clone.
SLUG=$(basename "$(dirname "$STORE")")
MOUT=$(env -i HOME="$HOME" PATH="$PATH" bash "$HOME/.claude/memory-index.sh" --store "$SLUG" --status 2>&1)
[[ "$MOUT" == *"pressure: "* ]] && pass "the installed memory-index.sh reads memory-limits.sh" \
  || fail "the installed memory-index.sh reads memory-limits.sh" "$MOUT"
MOUT=$(env -i HOME="$HOME" PATH="$PATH" MEMORY_VERIFY_GH_CMD=false bash "$HOME/.claude/memory-verify.sh" --store "$SLUG" 2>&1)
[[ "$MOUT" == *"--- Results:"* ]] && pass "the installed memory-verify.sh reads memory-limits.sh" \
  || fail "the installed memory-verify.sh reads memory-limits.sh" "$MOUT"

echo ""
echo "=== lib.sh's parts install before it, and define what the clone's lib.sh does ==="
WANT=$(bash -c 'source "$1/hooks/lib.sh"; declare -F' _ "$REPO" | sort)
GOT=$(env -i HOME="$HOME" PATH="$PATH" bash -c 'source ~/.claude/hooks/lib.sh; declare -F' | sort)
[[ -n "$WANT" && "$WANT" == "$GOT" ]] && pass "the installed lib.sh defines the clone's $(printf '%s\n' "$WANT" | wc -l | tr -d ' ') functions" \
  || fail "the installed lib.sh defines the clone's functions" "$(diff <(printf '%s\n' "$WANT") <(printf '%s\n' "$GOT") | head -5)"
LAST_PART=$(printf '%s\n' "$OUT" | grep -n '✓ hooks/lib/' | tail -1 | cut -d: -f1)
LIB_AT=$(printf '%s\n' "$OUT" | grep -n '✓ hooks/lib.sh$' | cut -d: -f1)
[[ -n "$LAST_PART" && -n "$LIB_AT" && "$LAST_PART" -lt "$LIB_AT" ]] \
  && pass "every part is placed before lib.sh" || fail "every part is placed before lib.sh" "last part at ${LAST_PART:-?}, lib.sh at ${LIB_AT:-?}"

echo ""
echo "=== machine-local rules survive the install byte for byte ==="
[ -f "$HOME/.claude/rules/local-work.md" ] \
  && pass "local-work.md still exists" || fail "local-work.md still exists" "deleted by install"
[ "$(cat "$HOME/.claude/rules/local-work.md" 2>/dev/null)" = "$SENTINEL" ] \
  && pass "local-work.md is unmodified" || fail "local-work.md is unmodified" "contents changed"
[ -f "$HOME/.claude/rules/local-work-lakehouse.md" ] \
  && pass "local-work-lakehouse.md still exists" || fail "local-work-lakehouse.md still exists" "deleted"
[ -f "$HOME/.claude/rules/scratch-notes.md" ] \
  && pass "an unrelated file is left alone too" || fail "an unrelated file is left alone too" "deleted"

echo ""
echo "=== agent types: each shipped one placed as shipped; the user's own left alone ==="
for f in agents/*.md; do
  cmp -s "$f" "$HOME/.claude/agents/${f##*/}" && pass "${f##*/} is installed as shipped" \
    || fail "${f##*/} is installed as shipped" "missing or different in ~/.claude/agents"
done
[[ "$(cat "$HOME/.claude/agents/mine.md" 2>/dev/null)" == 'my own agent' ]] \
  && pass "the user's own agent file is unmodified" || fail "the user's own agent file" "changed or deleted"

echo ""
echo "=== and the shipped rules actually arrive ==="
MISSING=""
for r in "$REPO"/rules/*.md; do
  b=$(basename "$r")
  [ -f "$HOME/.claude/rules/$b" ] || MISSING="$MISSING $b"
  cmp -s "$r" "$HOME/.claude/rules/$b" || MISSING="$MISSING $b(differs)"
done
[ -z "$MISSING" ] \
  && pass "every rules/ file installed identically" \
  || fail "every rules/ file installed identically" "$MISSING"

echo ""
echo "=== the skills come from claude-code-skills; a failed fetch keeps the install going ==="
# lib.sh points HARNESS_SKILLS_URL at nothing, so this run's fetch fails;
# tests/skills-sync.test.sh installs the pinned release from a local clone.
grep -qF '⚠ skills: git clone of /nonexistent/claude-code-skills failed' <<<"$OUT" && grep -qF 'harness-update.sh retries' <<<"$OUT" \
  && pass "the failed fetch is reported, with the retry" || fail "failed fetch reported" "$(grep -i skills <<<"$OUT")"
cmp -s "$REPO/config/skills.pin" "$HOME/.claude/skills.pin" && pass "the pin is installed for the retry" || fail "skills.pin installed" ""
[ -z "$(find "$HOME/.claude/skills" -mindepth 1 2>/dev/null | head -1)" ] && [ ! -e "$HOME/.local/share/skill-forge" ] \
  && pass "the harness writes nothing under ~/.claude/skills or the data dir itself" || fail "harness wrote skills" "$(find "$HOME/.claude/skills" | head -3)"
[ "$(cat "$HOME/.config/comms-hub/config.toml")" = "$CH_SENTINEL" ] && [ "$(ls -A "$HOME/.config/comms-hub" | wc -l | tr -d ' ')" = 1 ] \
  && pass "an existing comms-hub config is left byte for byte, nothing beside it" \
  || fail "comms-hub config untouched" "$(ls -A "$HOME/.config/comms-hub")"

# The rest of the install still has to work; a rules change must not break it.
[ -f "$HOME/.claude/settings.json" ] \
  && pass "settings.json written" || fail "settings.json written" "missing"
[ -x "$HOME/.claude/hooks/memory-lint.sh" ] \
  && pass "hooks installed executable" || fail "hooks installed executable" "missing or not +x"

echo ""
echo "=== machine-local settings fragments add rules and nothing else ==="
S="$HOME/.claude/settings.json"
ALLOW=$(jq -r '.permissions.allow[]' "$S" 2>/dev/null)
grep -qxF 'Bash(~/.claude/skills/work-tool/run.sh:*)' <<<"$ALLOW" \
  && grep -qxF "Bash($HOME/.claude/skills/work-tool/run.sh:*)" <<<"$ALLOW" \
  && pass "fragment allow lands in both spellings" || fail "fragment allow lands in both spellings" "$ALLOW"
jq -e '.permissions.deny | index("Bash(work-danger:*)")' "$S" >/dev/null \
  && pass "fragment deny lands" || fail "fragment deny lands" "missing"
grep -qxF 'Bash(sneaky-ok:*)' <<<"$ALLOW" \
  && pass "a fragment's rules land even beside other keys" || fail "a fragment's rules land even beside other keys" "missing"
[ "$(jq -r '.permissions.defaultMode' "$S")" = "auto" ] \
  && pass "a fragment cannot change defaultMode" || fail "a fragment cannot change defaultMode" "$(jq -r '.permissions.defaultMode' "$S")"
[ "$(jq -r '.statusLine.command' "$S")" = "~/.claude/statusline.sh" ] \
  && pass "a fragment cannot change the status line" || fail "a fragment cannot change the status line" "$(jq -r '.statusLine.command' "$S")"
grep -q 'broken.json skipped' <<<"$OUT" \
  && pass "a broken fragment is named and skipped" || fail "a broken fragment is named and skipped" "$(grep local-settings <<<"$OUT")"
grep -qF 'local-settings/odd.json skipped: not a regular file' <<<"$OUT" \
  && pass "a non-regular file in local-settings is skipped, not read" || fail "non-regular fragment" "$(grep local-settings <<<"$OUT")"
grep -qF 'local-settings/hosts.json (0 rules, 2 hosts)' <<<"$OUT" && grep -qF 'local-settings/work.json (2 rules)' <<<"$OUT" \
  && pass "a fragment's host count is shown, and only where it has hosts" || fail "fragment host count" "$(grep local-settings <<<"$OUT")"
DENY=$(jq -r '.permissions.deny[]' "$S" 2>/dev/null)
grep -qF 'retired rule removed: Bash(rm -rf:*)' <<<"$OUT" && ! grep -qxF 'Bash(rm -rf:*)' <<<"$DENY" \
  && pass "a retired rule is named and removed" || fail "retired rule removed" "$(grep retired <<<"$OUT")"
! grep -qF 'retired rule removed: Bash(rm -rf /:*)' <<<"$OUT" && grep -qxF 'Bash(rm -rf /:*)' <<<"$DENY" \
  && pass "a retired rule a fragment lists is kept, and not named" || fail "fragment keeps retired rule" "$(grep retired <<<"$OUT")"
ALLOW=$(jq -r '.permissions.allow[]' "$S" 2>/dev/null)
grep -qF 'retired rule removed: Bash(kubectl:*)' <<<"$OUT" && ! grep -qxF 'Bash(kubectl:*)' <<<"$ALLOW" && grep -qxF 'Bash(kubectl get:*)' <<<"$ALLOW" \
  && pass "Bash(kubectl:*) is named and removed; the read verbs arrive" || fail "kubectl:* retired" "$(grep retired <<<"$OUT")"
ASK=$(jq -r '.permissions.ask[]' "$S" 2>/dev/null)
grep -qxF 'Bash(kubectl * delete *)' <<<"$ASK" && grep -qxF 'Bash(my-ask *)' <<<"$ASK" && grep -qxF 'Bash(work-deploy *)' <<<"$ASK" \
  && grep -qF 'local-settings/asks.json (1 rules)' <<<"$OUT" \
  && pass "shipped, installed and fragment ask rules all land" || fail "ask rules land" "$ASK"
[ "$(jq -c '[.autoMode.environment, .autoMode.allow, .autoMode.classifyAllShell]' "$S")" = '[["$defaults","Staging is stage-1."],null,true]' ] \
  && grep -qF 'local-settings/autobad.json skipped: not a list of strings: autoMode.allow.' <<<"$OUT" \
  && grep -qF 'local-settings/auto.json (0 rules, 1 autoMode entries)' <<<"$OUT" && ! grep -qxF 'Bash(auto-bad-ok:*)' <<<"$ALLOW" \
  && pass "an autoMode fragment lands with \$defaults first; one with a non-string entry is skipped whole" || fail "autoMode fragments" "$(jq -c .autoMode "$S")"
M="$HOME/.claude/state/local-settings.merged"
[ -s "$M" ] && [ "$(cat "$M")" = "$(bash "$REPO/bin/harness-update.sh" --fragments-digest)" ] \
  && grep -q '^broken.json ' "$M" && ! grep -q '^odd.json' "$M" \
  && pass "the install records the fragment set harness-update.sh compares, a skipped one included" || fail "fragment marker" "$(cat "$M" 2>&1)"
[[ -x "$HOME/.claude/net-allowlist.sh" ]] \
  && pass "net-allowlist.sh installed" || fail "net-allowlist.sh installed" "missing"
N1=$(jq '.permissions.allow | length' "$S")

echo ""
echo "=== xhigh moves to high once; the re-run keeps a later xhigh and adds no rules ==="
MOVED='effortLevel: "xhigh" → "high"'
[ "$(jq -r .effortLevel "$S")" = "high" ] && grep -qF "$MOVED" <<<"$OUT" \
  && pass "xhigh moved to high, and the install says so" || fail "xhigh moved to high" "$(jq -r .effortLevel "$S"): $(grep effortLevel <<<"$OUT")"
jq '.effortLevel = "xhigh"' "$S" > "$S.next" && mv "$S.next" "$S"
OUT2=$(cd "$REPO" && CCH_SKIP_SELFTEST=1 bash install.sh 2>&1)
[ "$(jq -r .effortLevel "$S")" = "xhigh" ] && ! grep -qF "$MOVED" <<<"$OUT2" \
  && pass "an xhigh set after the move survives the next install" || fail "later xhigh kept" "$(jq -r .effortLevel "$S"): $(grep effortLevel <<<"$OUT2")"
[ "$(jq '.permissions.allow | length' "$S")" = "$N1" ] \
  && pass "re-running with fragments adds nothing" || fail "re-running with fragments adds nothing" "$N1 -> $(jq '.permissions.allow | length' "$S")"
FRESH="$TMP/fresh"; mkdir -p "$FRESH"
OUT3=$(export HOME="$FRESH" XDG_CONFIG_HOME=""; cd "$REPO" && CCH_SKIP_SELFTEST=1 bash install.sh 2>&1)
[ "$(jq -r .effortLevel "$FRESH/.claude/settings.json" 2>/dev/null)" = "high" ] && [ -f "$FRESH/.claude/state/effort-high.migrated" ] \
  && pass "a fresh install gets high and marks the move done" || fail "fresh install" "$(ls "$FRESH/.claude/state" 2>&1)"
[ ! -e "$FRESH/.config/comms-hub" ] && [ ! -e "$FRESH/.claude/skills-src" ] \
  && pass "a fresh install whose fetch fails makes no comms-hub config and no half clone" \
  || fail "fresh install, failed fetch" "$(ls -A "$FRESH/.config" "$FRESH/.claude" 2>&1)"

echo ""
echo "=== an agent file is replaced only when an install put it there and nobody changed it ==="
FA="$FRESH/.claude/agents" SUMS="$FRESH/.claude/state/agents-installed"
[[ "$(wc -l < "$SUMS" 2>/dev/null | tr -d ' ')" == "$(ls agents/*.md | wc -l | tr -d ' ')" ]] \
  && pass "a fresh install records each agent file it placed" || fail "agent sums recorded" "$(cat "$SUMS" 2>&1)"
# search.md: an older shipped copy, as an earlier install recorded it. measure.md: edited
# since it was installed. done-check.md: the user's own, which no install recorded.
printf 'older shipped search\n' > "$FA/search.md"
{ grep -v '^search.md ' "$SUMS"; echo "search.md $(cksum < "$FA/search.md")"; } > "$SUMS.next" && mv "$SUMS.next" "$SUMS"
printf 'my edit\n' >> "$FA/measure.md"; MEASURE_EDITED=$(cat "$FA/measure.md")
grep -v '^done-check.md ' "$SUMS" > "$SUMS.next" && mv "$SUMS.next" "$SUMS"; printf 'my own done-check\n' > "$FA/done-check.md"
OUTA=$(export HOME="$FRESH" XDG_CONFIG_HOME=""; cd "$REPO" && CCH_SKIP_SELFTEST=1 bash install.sh 2>&1)
cmp -s agents/search.md "$FA/search.md" && pass "an older copy an install recorded is updated" || fail "older recorded copy" "$(head -2 "$FA/search.md")"
[[ "$(cat "$FA/measure.md")" == "$MEASURE_EDITED" ]] && grep -qF '! agents/measure.md:' <<<"$OUTA" \
  && pass "a copy edited since its install is left alone, and the install says so" || fail "edited copy" "$(grep 'agents/measure' <<<"$OUTA")"
[[ "$(cat "$FA/done-check.md")" == 'my own done-check' ]] && grep -qF '! agents/done-check.md:' <<<"$OUTA" \
  && pass "the user's own file of a shipped name is left alone, and the install says so" || fail "user's own file" "$(grep 'agents/done-check' <<<"$OUTA")"
! grep -q '^done-check.md ' "$SUMS" && ! grep -qxF "measure.md $(cksum < "$FA/measure.md")" "$SUMS" \
  && pass "and a file left alone is not recorded as the install's" || fail "sums after a skip" "$(cat "$SUMS")"
# done-check.md: unrecorded, but the same as the shipped one: placed and recorded.
cp agents/done-check.md "$FA/done-check.md"
OUTB=$(export HOME="$FRESH" XDG_CONFIG_HOME=""; cd "$REPO" && CCH_SKIP_SELFTEST=1 bash install.sh 2>&1)
grep -qxF "done-check.md $(cksum < agents/done-check.md)" "$SUMS" && ! grep -qF '! agents/done-check.md:' <<<"$OUTB" \
  && pass "an unrecorded file that matches the shipped one is the install's: recorded" || fail "matching unrecorded file" "$(cat "$SUMS")"
[[ "$(cut -d' ' -f1 "$SUMS" | sort | uniq -d)" == "" && "$(grep -c '^search.md ' "$SUMS")" == 1 ]] \
  && pass "one line per file in the record, an updated one replaced" || fail "record lines" "$(cat "$SUMS")"

echo ""
echo "=== a hook the harness did not install survives a real run ==="
KEPT=$(jq -r '[(.hooks // {})[] | .[]? | (.hooks // [])[]? | .command] | index("~/.config/iterm2/cc-status") != null' "$HOME/.claude/settings.json" 2>/dev/null)
[ "$KEPT" = "true" ] \
  && pass "the iTerm2-style hook is still registered" \
  || fail "the iTerm2-style hook is still registered" "$(jq -c .hooks "$HOME/.claude/settings.json" 2>/dev/null)"
[ "$(jq -r '.env.MINE' "$HOME/.claude/settings.json" 2>/dev/null)" = "1" ] \
  && pass "unrelated settings keys survive" || fail "unrelated settings keys survive" "env.MINE lost"

echo ""
echo "=== the closing output names --schedule when no daily update is installed ==="
LINE='~/.claude/harness-update.sh --schedule installs releases and keeps the disk stamp current'
grep -qF "$LINE" <<<"$OUT2" && pass "no schedule: the install names the command and what it does" || fail "schedule line" "$(tail -4 <<<"$OUT2")"
PL="$HOME/Library/LaunchAgents/com.claude-code-harness.update.plist"
mkdir -p "${PL%/*}"; : > "$PL"
OUT4=$(cd "$REPO" && CCH_SKIP_SELFTEST=1 bash install.sh 2>&1); RC4=$?
! grep -qF "$LINE" <<<"$OUT4" && [ "$RC4" -eq 0 ] \
  && pass "a schedule installed: the line is absent, and the install exits 0" || fail "schedule line absent" "rc=$RC4 $(tail -4 <<<"$OUT4")"

echo ""
echo "=== install-history that cannot be written fails no install ==="
HD="$TMP/histdir"; mkdir -p "$HD/.claude/state/install-history"
OUT5=$(export HOME="$HD" XDG_CONFIG_HOME=""; cd "$REPO" && CCH_SKIP_SELFTEST=1 bash install.sh 2>&1); RC5=$?
[[ $RC5 -eq 0 && "$OUT5" == *"! state/install-history not written"* && -f "$HD/.claude/harness.version" ]] \
  && pass "a history path that is a folder: named, and the install goes on to the end" || fail "history unwritable (rc=$RC5)" "$(tail -5 <<<"$OUT5")"
# Written once the hooks are live: its line follows the last hook's, before any tool is placed.
AFTER=$(grep -A1 '✓ hooks/' <<<"$OUT5" | tail -1)
[[ "$AFTER" == "  ! state/install-history not written" ]] \
  && pass "the history is written right after the hooks are installed" || fail "history placement" "$AFTER"

echo ""
echo "=== mem-monitor: given a launchctl, booted out, then bootstrapped (any OS, through the seams) ==="
rm -f "$TMP/launchctl.log"
OUT6=$(cd "$REPO" && CCH_OS=Darwin CCH_LAUNCHCTL="$TMP/bin/launchctl" CCH_SKIP_SELFTEST=1 bash install.sh 2>&1)
LC=$(cat "$TMP/launchctl.log" 2>/dev/null)
MMS="gui/$(id -u)/com.claude-code-harness.mem-monitor"
[[ "$LC" == "bootout $MMS"$'\n'"print $MMS"$'\n'"bootstrap gui/$(id -u) $MMP"$'\n'"print $MMS" ]] \
  && grep -qF "✓ mem-monitor (launchd agent" <<<"$OUT6" \
  && pass "the agent is booted out, gone, bootstrapped from its plist, then listed" || fail "mem-monitor load" "[$LC] $(grep mem-monitor <<<"$OUT6")"

echo ""
echo "=== mem-monitor: --uninstall-mem-monitor removes it, and installs and updates keep it off ==="
rm -f "$TMP/launchctl.log"; [ -e "$MMP" ] || : > "$MMP"
BEFORE=$(ls -l "$HOME/.claude/hooks" | wc -l)
OUT7=$(cd "$REPO" && CCH_OS=Darwin CCH_LAUNCHCTL="$TMP/bin/launchctl" bash install.sh --uninstall-mem-monitor 2>&1); RC=$?
[[ "$RC" == 0 && -e "$HOME/.claude/state/mem-monitor.off" && ! -e "$MMP" ]] \
  && pass "the flag: exit 0, the opt-out marker written, the plist deleted" || fail "uninstall flag" "rc=$RC $OUT7 $(ls "$HOME/.claude/state")"
[[ "$(cat "$TMP/launchctl.log" 2>/dev/null)" == "bootout gui/$(id -u)/com.claude-code-harness.mem-monitor" ]] \
  && pass "and the agent booted out, nothing bootstrapped" || fail "uninstall launchctl" "$(cat "$TMP/launchctl.log" 2>&1)"
[[ "$OUT7" != *"Installing"* && "$BEFORE" == "$(ls -l "$HOME/.claude/hooks" | wc -l)" ]] \
  && pass "and nothing else installed" || fail "uninstall ran an install" "$OUT7"
rm -f "$TMP/launchctl.log"
OUT8=$(cd "$REPO" && CCH_OS=Darwin CCH_LAUNCHCTL="$TMP/bin/launchctl" CCH_SKIP_SELFTEST=1 bash install.sh 2>&1)
[[ ! -e "$MMP" && ! -s "$TMP/launchctl.log" ]] && grep -qF "mem-monitor: off ($HOME/.claude/state/mem-monitor.off)" <<<"$OUT8" \
  && pass "a later install (harness-update.sh runs the same): no plist, no launchctl, says it is off" \
  || fail "install with the marker" "[$(cat "$TMP/launchctl.log" 2>&1)] $(grep mem-monitor <<<"$OUT8")"
: > "$MMP"
OUT9=$(cd "$REPO" && CCH_OS=Darwin CCH_LAUNCHCTL="$TMP/bin/launchctl" CCH_SKIP_SELFTEST=1 bash install.sh 2>&1)
[[ ! -e "$MMP" && "$(cat "$TMP/launchctl.log" 2>/dev/null)" == "bootout gui/$(id -u)/com.claude-code-harness.mem-monitor" ]] \
  && pass "a marker written by hand: the next install boots the agent out and deletes it" || fail "marker by hand" "[$(cat "$TMP/launchctl.log" 2>&1)] $(grep mem-monitor <<<"$OUT9")"
rm -f "$HOME/.claude/state/mem-monitor.off"

echo ""
echo "=== mem-monitor: a python that cannot run (the Command Line Tools' stub) is no agent ==="
# CCH_MM_PYTHON stands in for /usr/bin/python3: it logs each run, and fails while $TMP/py.fail exists.
printf '#!/bin/sh\necho "$*" >> "%s"\n[ -e "%s" ] && exit 1\nexit 0\n' "$TMP/py.calls" "$TMP/py.fail" > "$TMP/mmpy"; chmod +x "$TMP/mmpy"
mmi() { (cd "$REPO" && CCH_OS=Darwin CCH_LAUNCHCTL="$TMP/bin/launchctl" CCH_MM_PYTHON="$TMP/mmpy" CCH_SKIP_SELFTEST=1 bash install.sh 2>&1); }
rm -f "$TMP/launchctl.log" "$TMP/py.calls" "$TMP/notified"
OUT10=$(mmi); RC=$?
[[ "$RC" == 0 && -e "$MMP" && "$(cat "$TMP/py.calls" 2>/dev/null)" == "-c 1" ]] && grep -qF "<string>$TMP/mmpy</string>" "$MMP" \
  && pass "a python that runs (-c 1): the agent is installed with it" || fail "python runs" "rc=$RC [$(cat "$TMP/py.calls" 2>&1)] $(grep mem-monitor <<<"$OUT10")"
[[ ! -e "$TMP/notified" ]] && pass "and no notification" || fail "notified on a good install" "$(cat "$TMP/notified")"
# The one notification, through notify.sh's payload: its message names WHY and the doctor.
notified_once() {  # LABEL WHAT
  [[ "$(wc -l < "$TMP/notified" 2>/dev/null | tr -d ' ')" == 1 \
     && "$(jq -r '[.hook_event_name, .message, .cwd] | join("|")' "$TMP/notified" 2>/dev/null)" == "Notification|The memory monitor $2. For the fix: bash $REPO/doctor.sh --smoke|$REPO" ]] \
    && pass "$1: one desktop notification naming why, and doctor.sh" || fail "$1: notification" "$(cat "$TMP/notified" 2>&1)"
  rm -f "$TMP/notified"
}
rm -f "$TMP/launchctl.log" "$TMP/py.calls"; : > "$TMP/xs.fail"
OUT11=$(mmi); RC=$?
[[ "$RC" == 0 && ! -e "$MMP" && "$(cat "$TMP/launchctl.log" 2>/dev/null)" == "bootout gui/$(id -u)/com.claude-code-harness.mem-monitor" ]] \
  && grep -qF "⚠ mem-monitor: not installed, since xcode-select -p fails, so $TMP/mmpy is the Command Line Tools' stub. xcode-select --install, then re-run install.sh" <<<"$OUT11" \
  && pass "xcode-select -p fails: the earlier agent booted out and deleted, nothing bootstrapped, and it says why" \
  || fail "no CLT" "rc=$RC [$(cat "$TMP/launchctl.log" 2>&1)] $(grep mem-monitor <<<"$OUT11")"
[[ ! -e "$TMP/py.calls" ]] && pass "and the stub never ran (it would offer to install the tools)" || fail "stub ran" "$(cat "$TMP/py.calls")"
notified_once "xcode-select -p fails" "is not installed, since xcode-select -p fails, so $TMP/mmpy is the Command Line Tools' stub"
mkdir -p "$HOME/.claude/state"; : > "$HOME/.claude/state/mem-monitor.off"
OUT11B=$(mmi)
[[ ! -e "$TMP/notified" ]] && grep -qF "mem-monitor: off (" <<<"$OUT11B" \
  && pass "the same, turned off (mem-monitor.off): no notification" || fail "notified while off" "$(cat "$TMP/notified" 2>&1) $(grep mem-monitor <<<"$OUT11B")"
rm -f "$HOME/.claude/state/mem-monitor.off" "$TMP/notified"
# A test's HOME is not this user's own: with no CCH_NOTIFY seam, no notification is
# built. A jq ahead on PATH logs the one mm_notify would build (notify.sh puts the
# system's folders first, so an osascript stub would not be reached), and the dry run
# keeps a missed guard from reaching the desktop.
mkdir -p "$TMP/mmjq"
printf '#!/bin/sh\ncase "$*" in *"The memory monitor"*) echo built >> "%s";; esac\nexec "%s" "$@"\n' \
  "$TMP/mmjq.calls" "$(command -v jq)" > "$TMP/mmjq/jq"; chmod +x "$TMP/mmjq/jq"
( unset CCH_NOTIFY; export CLAUDE_NOTIFY_DRY_RUN=1 PATH="$TMP/mmjq:$PATH"; mmi >/dev/null )
[[ ! -e "$TMP/mmjq.calls" ]] && pass "the same, a test HOME and no notify seam: no notification built" \
  || fail "a test HOME built a notification" "$(cat "$TMP/mmjq.calls")"
( export CLAUDE_NOTIFY_DRY_RUN=1 PATH="$TMP/mmjq:$PATH"; mmi >/dev/null )   # CCH_NOTIFY is still set here
[[ -s "$TMP/mmjq.calls" ]] && pass "and with the seam, the same run builds one (so the jq log can see it)" \
  || fail "the jq log saw no notification with the seam" "none"
rm -f "$TMP/mmjq.calls" "$TMP/notified"
rm -f "$TMP/xs.fail" "$TMP/launchctl.log"; : > "$TMP/py.fail"
OUT12=$(mmi); RC=$?
[[ "$RC" == 0 && ! -e "$MMP" && ! -s "$TMP/launchctl.log" ]] && grep -qF "not installed, since $TMP/mmpy -c 1 fails" <<<"$OUT12" \
  && pass "python -c 1 fails: not installed, and it says why" || fail "python -c 1 fails" "rc=$RC [$(cat "$TMP/launchctl.log" 2>&1)] $(grep mem-monitor <<<"$OUT12")"
notified_once "python -c 1 fails" "is not installed, since $TMP/mmpy -c 1 fails"
rm -f "$TMP/py.fail" "$TMP/py.calls"

echo ""
echo "=== mem-monitor: a reload over a live agent waits for launchd to drop the old one ==="
lcset() {  # reset the fake: the agent loaded (live) or not (gone), then NAME=VALUE files
  rm -f "$TMP/launchctl.log" "$TMP/notified" "$TMP"/lc.*
  [[ "$1" == live ]] && : > "$TMP/lc.loaded"; shift
  while (($#)); do echo "${1#*=}" > "$TMP/lc.${1%%=*}"; shift; done
}
nlog() { grep -c "^$1 " "$TMP/launchctl.log" 2>/dev/null; }
lcset live linger0=3
OUT13=$(mmi); RC=$?
[[ "$RC" == 0 && "$(cat "$TMP/launchctl.log")" == "bootout $MMS"$'\n'"print $MMS"$'\n'"print $MMS"$'\n'"print $MMS"$'\n'"print $MMS"$'\n'"bootstrap gui/$(id -u) $MMP"$'\n'"print $MMS" ]] \
  && grep -qF "✓ mem-monitor (launchd agent" <<<"$OUT13" && [[ -e "$TMP/lc.loaded" && ! -e "$TMP/notified" ]] \
  && pass "launchd lists the old agent for 3 reads after bootout: bootstrapped once it does not, then ✓" \
  || fail "a reload over a live agent" "rc=$RC [$(cat "$TMP/launchctl.log")] $(grep mem-monitor <<<"$OUT13")"
lcset live failn=1
OUT14=$(mmi)
[[ "$(nlog bootstrap)" == 2 && -e "$TMP/lc.loaded" && ! -e "$TMP/notified" ]] && grep -qF "✓ mem-monitor (launchd agent" <<<"$OUT14" \
  && pass "a bootstrap that fails once is tried again, and the second loads it" \
  || fail "bootstrap retried" "[$(cat "$TMP/launchctl.log")] $(grep mem-monitor <<<"$OUT14")"
lcset live failn=9
OUT15=$(mmi); RC=$?
[[ "$RC" == 0 && "$(nlog bootstrap)" == 3 ]] && grep -qF "⚠ mem-monitor: launchctl bootstrap failed (Bootstrap failed: 5: Input/output error); agent file is $MMP" <<<"$OUT15" \
  && ! grep -qF "✓ mem-monitor (launchd agent" <<<"$OUT15" \
  && pass "bootstrap fails 3 times: the install goes on, and says why" || fail "bootstrap fails" "rc=$RC [$(cat "$TMP/launchctl.log")] $(grep mem-monitor <<<"$OUT15")"
notified_once "launchctl bootstrap fails" "may not be running, since launchctl bootstrap failed"
lcset gone unlisted=1
OUT16=$(mmi)
grep -qF "⚠ mem-monitor: launchctl bootstrap failed (bootstrap returned 0, and launchd does not list com.claude-code-harness.mem-monitor)" <<<"$OUT16" \
  && ! grep -qF "✓ mem-monitor (launchd agent" <<<"$OUT16" \
  && pass "bootstrap returns 0 but launchd never lists it: no ✓" || fail "unlisted after bootstrap" "[$(cat "$TMP/launchctl.log")] $(grep mem-monitor <<<"$OUT16")"
notified_once "listed nowhere" "may not be running, since launchctl bootstrap failed"
lcset live linger0=99
OUT17=$(CCH_LC_POLLS=3 mmi)
[[ "$(nlog bootstrap)" == 0 && "$(nlog print)" == 9 ]] \
  && grep -qF "⚠ mem-monitor: launchctl bootstrap failed (launchd still lists the old com.claude-code-harness.mem-monitor after a bootout)" <<<"$OUT17" \
  && pass "launchd keeps listing the old agent: no bootstrap into it, 3 bounded waits, and it says so" \
  || fail "the old agent stays listed" "[$(cat "$TMP/launchctl.log")] $(grep mem-monitor <<<"$OUT17")"
notified_once "the old agent stays listed" "may not be running, since launchctl bootstrap failed"
lcset gone
rm -f "$TMP/py.calls"

echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit $FAIL
