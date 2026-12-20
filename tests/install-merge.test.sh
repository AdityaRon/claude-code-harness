#!/usr/bin/env bash
# Tests for merge-settings.jq — the filter install.sh runs when merging the
# harness settings into an existing ~/.claude/settings.json.
#
# The load-bearing case: a machine already carrying permissions.defaultMode
# ("default", from a previous install or the /config UI) must end up on the
# harness value, since a plain `$new * $old` merge lets the stale value win.
set -u
FILTER="config/merge-settings.jq"
PASS=0; FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1

# merge OLD_JSON NEW_JSON -> merged JSON on stdout
merge(){
  printf '%s' "$1" > "$TMP/old.json"
  printf '%s' "$2" > "$TMP/new.json"
  local retired="${RETIRED:-}"; [[ -n "$retired" ]] || retired='{}'
  jq -s --arg home "${MERGE_HOME:-$HOME}" --argjson owned "$OWNED" --argjson retired "$retired" \
    --arg effort_was "${EFFORT_WAS:-}" -f "$FILTER" "$TMP/old.json" "$TMP/new.json"
}
# The hook file names the harness ships, passed the way install.sh passes them.
OWNED=$(cd hooks && printf '%s\n' *.sh | jq -R . | jq -sc .)

HARNESS='{
  "permissions": {"defaultMode":"auto","allow":["Bash(ls:*)"],"deny":["Bash(sudo:*)"]},
  "hooks": {"SessionEnd":[{"matcher":"","hooks":[{"type":"command","command":"~/.claude/hooks/audit.sh"}]}]},
  "statusLine": {"type":"command","command":"~/.claude/statusline.sh"},
  "effortLevel": "high"
}'

echo "=== A stale permissions.defaultMode is replaced by the harness value ==="
OUT=$(merge '{"permissions":{"defaultMode":"default"}}' "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -r '.permissions.defaultMode')" == "auto" ]] \
  && pass "stale defaultMode overridden" || fail "stale defaultMode overridden" "$OUT"

echo ""
echo "=== defaultMode is set when the user had none ==="
OUT=$(merge '{"env":{"FOO":"bar"}}' "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -r '.permissions.defaultMode')" == "auto" ]] \
  && pass "defaultMode installed fresh" || fail "defaultMode installed fresh" "$OUT"

echo ""
echo "=== No null defaultMode key when the source has dropped it ==="
OUT=$(merge '{"permissions":{"allow":[]}}' '{"permissions":{"allow":[]},"hooks":{},"statusLine":{}}')
[[ "$(printf '%s' "$OUT" | jq -r '.permissions | has("defaultMode")')" == "false" ]] \
  && pass "no null defaultMode written" || fail "no null defaultMode written" "$OUT"

echo ""
echo "=== A user's own defaultMode survives if the source matches it ==="
OUT=$(merge '{"permissions":{"defaultMode":"auto"}}' "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -r '.permissions.defaultMode')" == "auto" ]] \
  && pass "matching mode preserved" || fail "matching mode preserved" "$OUT"

echo ""
echo "=== allow / deny lists are unioned, not replaced ==="
OUT=$(merge '{"permissions":{"allow":["Bash(mycmd:*)"],"deny":["Bash(evil:*)"]}}' "$HARNESS")
ALLOW=$(printf '%s' "$OUT" | jq -r '.permissions.allow | sort | join(",")')
DENY=$(printf '%s' "$OUT" | jq -r '.permissions.deny | sort | join(",")')
[[ "$ALLOW" == "Bash(ls:*),Bash(mycmd:*)" ]] \
  && pass "allow unioned" || fail "allow unioned" "$ALLOW"
[[ "$DENY" == "Bash(evil:*),Bash(sudo:*)" ]] \
  && pass "deny unioned" || fail "deny unioned" "$DENY"

echo ""
echo "=== Harness owns ITS hooks, and the statusLine ==="
# This assertion used to require the user's whole hooks block to disappear. That
# contract is gone on purpose: it took a real machine's iTerm2 status hooks to
# zero on every install. The harness now removes only the entries it installed.
OUT=$(merge '{"hooks":{"Stop":[{"matcher":"","hooks":[{"type":"command","command":"mine.sh"}]}]},"statusLine":{"type":"command","command":"mine.sh"}}' "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -r '.hooks | keys | sort | join(",")')" == "SessionEnd,Stop" ]] \
  && pass "harness hooks added, the user's kept" || fail "harness hooks added, the user's kept" "$OUT"
[[ "$(printf '%s' "$OUT" | jq -r '.hooks.Stop[0].hooks[0].command')" == "mine.sh" ]] \
  && pass "the user's own hook is untouched" || fail "the user's own hook is untouched" "$OUT"
[[ "$(printf '%s' "$OUT" | jq -r '.statusLine.command')" == "~/.claude/statusline.sh" ]] \
  && pass "statusline replaced by harness" || fail "statusline replaced by harness" "$OUT"

echo ""
echo "=== Unrelated user keys are preserved ==="
OUT=$(merge '{"env":{"CLAUDE_AUDIT_LOG":"~/mine.log"},"tui":"fullscreen"}' "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -r '.env.CLAUDE_AUDIT_LOG')" == "~/mine.log" ]] \
  && pass "user env preserved" || fail "user env preserved" "$OUT"
[[ "$(printf '%s' "$OUT" | jq -r '.tui')" == "fullscreen" ]] \
  && pass "unrelated user key preserved" || fail "unrelated user key preserved" "$OUT"
[[ "$(printf '%s' "$OUT" | jq -r '.effortLevel')" == "high" ]] \
  && pass "harness key added" || fail "harness key added" "$OUT"

echo ""
echo "=== The shipped settings.json is valid and sets auto mode ==="
[[ "$(jq -r '.permissions.defaultMode' config/settings.json)" == "auto" ]] \
  && pass "shipped settings.json uses auto" || fail "shipped settings.json uses auto" "$(jq -r '.permissions.defaultMode' config/settings.json)"

echo ""
echo "=== CLAUDE_CODE_AUTO_COMPACT_WINDOW is a plain integer in the CLI's accepted range ==="
# Auto-compact fires at (assumed_window - min(max_output,20000) - 13000). Shrinking
# the assumed window is how that fire point is pulled in: at 600000 a 1M session
# compacts at 567k instead of 967k, while a session on a <=600k model is untouched
# because the CLI takes min(real_window, configured).
#
# The value is parsed with a suffix-aware attempt falling back to parseInt, and an
# unparseable result falls back to the 100000 FLOOR rather than erroring. So "600k"
# reads as 600, floors to 100000, and would silently compact a 1M session at 67k.
# Only a bare decimal integer is safe, and only inside [100000, 1000000] - under the
# floor is raised and over the cap is capped, both without any failure.
ACW=$(jq -r '.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW // empty' config/settings.json)
[[ -n "$ACW" ]] \
  && pass "auto-compact window is set" || fail "auto-compact window is set" "(key absent)"
[[ "$ACW" =~ ^[0-9]+$ ]] \
  && pass "value is a bare decimal integer" \
  || fail "value is a bare decimal integer" "got '$ACW' - a k/m suffix parses to the 100000 floor"
if [[ "$ACW" =~ ^[0-9]+$ ]] && (( ACW >= 100000 && ACW <= 1000000 )); then
  pass "value is within [100000, 1000000]"
else
  fail "value is within [100000, 1000000]" "got '$ACW'"
fi

echo ""
echo "=== The merge delivers the auto-compact window to the installed file ==="
# A setting the repo declares but the merge drops would leave the fire point
# unchanged with nothing to show for it.
OUT=$(merge '{"env":{"CLAUDE_AUDIT_LOG":"~/mine.log"}}' "$(cat config/settings.json)")
[[ "$(printf '%s' "$OUT" | jq -r '.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW')" == "$ACW" ]] \
  && pass "auto-compact window survives the merge" \
  || fail "auto-compact window survives the merge" "$(printf '%s' "$OUT" | jq -c '.env')"

echo ""
echo "=== A ~/ rule gains a \$HOME-expanded twin, in allow AND deny ==="
# Whether the CLI expands `~` when matching a Bash rule is undocumented, so
# both spellings must ship. Pin HOME so the assertion is deterministic.
TILDE='{
  "permissions": {
    "defaultMode":"auto",
    "allow":["Bash(~/.claude/skills/example/run.sh:*)"],
    "deny":["Bash(~/bin/danger.sh:*)"]
  }
}'
OUT=$(MERGE_HOME=/home/testuser merge '{}' "$TILDE")
[[ "$(printf '%s' "$OUT" | jq -r '.permissions.allow | join(",")')" \
   == "Bash(/home/testuser/.claude/skills/example/run.sh:*),Bash(~/.claude/skills/example/run.sh:*)" ]] \
  && pass "allow keeps both spellings" || fail "allow keeps both spellings" "$OUT"
[[ "$(printf '%s' "$OUT" | jq -r '.permissions.deny | join(",")')" \
   == "Bash(/home/testuser/bin/danger.sh:*),Bash(~/bin/danger.sh:*)" ]] \
  && pass "deny keeps both spellings" || fail "deny keeps both spellings" "$OUT"

echo ""
echo "=== A rule with no ~/ is not duplicated or rewritten ==="
OUT=$(MERGE_HOME=/home/testuser merge '{}' '{"permissions":{"allow":["Bash(ls:*)"],"deny":[]}}')
[[ "$(printf '%s' "$OUT" | jq -r '.permissions.allow | join(",")')" == "Bash(ls:*)" ]] \
  && pass "plain rule untouched" || fail "plain rule untouched" "$OUT"

echo ""
echo "=== Re-running install.sh is stable (merge is idempotent after the first pass) ==="
# The first merge deliberately grows the lists (tilde expansion), so the
# invariant install.sh needs is that a SECOND run changes nothing further.
norm(){ jq -S '.permissions.allow |= sort | .permissions.deny |= sort' "$1"; }
printf '%s' "$(merge '{}' "$(cat config/settings.json)")" > "$TMP/pass1.json"
printf '%s' "$(merge "$(cat "$TMP/pass1.json")" "$(cat config/settings.json)")" > "$TMP/pass2.json"
if [[ "$(norm "$TMP/pass2.json")" == "$(norm "$TMP/pass1.json")" ]]; then
  pass "second install run is a no-op"
else
  fail "second install run is a no-op" "$(diff <(norm "$TMP/pass1.json") <(norm "$TMP/pass2.json") | head -20)"
fi

echo ""
echo "=== Every shipped ~/ rule reaches the merged output in expanded form ==="
SHIPPED_TILDE=$(jq -r '[.permissions.allow[], .permissions.deny[]] | map(select(contains("~/"))) | length' config/settings.json)
GOT_EXPANDED=$(jq -r --arg h "$HOME" '[.permissions.allow[], .permissions.deny[]] | map(select(contains("(" + $h + "/"))) | length' "$TMP/pass1.json")
# Any tool, not just Bash: the plugin rules are Edit(~/...). Zero shipped would
# fall back to the fixture above, so it is not a silent pass of nothing.
if [[ "$SHIPPED_TILDE" -eq 0 ]]; then
  pass "no shipped ~/ rules (expansion covered by the fixture above)"
else
  [[ "$GOT_EXPANDED" == "$SHIPPED_TILDE" ]] \
    && pass "all $SHIPPED_TILDE tilde rules expanded" \
    || fail "all tilde rules expanded" "shipped=$SHIPPED_TILDE expanded=$GOT_EXPANDED"
fi

echo ""
echo "=== Every SessionEnd hook carries its own timeout past the 1.5 s default ==="
# Another entry's timeout raises only the shared budget, not this hook's own 1.5 s
# (hooks page, read 2026-11-25; a claude -p probe on CLI 2.1.331 agreed).
END_T='[.hooks.SessionEnd[].hooks[] | select(.command | test("(audit|session-snapshot)[.]sh$")) | (.timeout // 0)] | if length == 2 then min else 0 end'
[[ "$(jq -r "$END_T" config/settings.json)" -ge 5 ]] \
  && pass "shipped settings.json: audit's and session-snapshot's SessionEnd entries each have a timeout of 5 s or more" \
  || fail "shipped settings.json: a SessionEnd timeout" "$(jq -c .hooks.SessionEnd config/settings.json)"
OUT=$(merge '{}' "$(cat config/settings.json)")
[[ "$(printf '%s' "$OUT" | jq -r "$END_T")" -ge 5 ]] \
  && pass "a fresh merge carries them" || fail "a fresh merge carries the SessionEnd timeouts" "$(printf '%s' "$OUT" | jq -c .hooks.SessionEnd)"
OLD='{"hooks":{"SessionEnd":[{"matcher":"","hooks":[{"type":"command","command":"~/.claude/hooks/audit.sh"}]},{"matcher":"","hooks":[{"type":"command","command":"~/.claude/hooks/session-snapshot.sh"}]}]}}'
OUT=$(merge "$OLD" "$(cat config/settings.json)")
[[ "$(printf '%s' "$OUT" | jq -r "$END_T")" -ge 5 ]] \
  && pass "an install from before the timeouts gets them on merge" || fail "an older install gets the SessionEnd timeouts" "$(printf '%s' "$OUT" | jq -c .hooks.SessionEnd)"

echo "=== Every hook settings.json registers actually exists in hooks/ ==="
# install.sh used to copy an explicit list of filenames. It named 15 and hooks/
# holds 15 real hooks plus lib.sh — but they were different sets: the list
# carried lib.sh and omitted memory-lint.sh, which settings.json registers on
# Write|Edit|MultiEdit. The result was a wired-up hook that install.sh never
# copied, running two weeks stale in ~/.claude with re-installs changing
# nothing. Counting would not have caught it; comparing the sets does.
MISSING=""
for ref in $(grep -oE '~/\.claude/hooks/[a-z0-9-]+\.sh' config/settings.json | sed 's|.*/||' | sort -u); do
  [ -f "hooks/$ref" ] || MISSING="$MISSING $ref"
done
[ -z "$MISSING" ] \
  && pass "every registered hook has a file in hooks/" \
  || fail "every registered hook has a file in hooks/" "missing:$MISSING"

# The converse is not an error — lib.sh is a sourced library, not a hook — but a
# hook file nobody registers is dead weight worth noticing.
# A guard on hooks/bash-guards.sh's list is registered through it.
DISPATCHED=" $(sed -nE 's/^BG_GUARDS=\((.*)\)$/\1/p' hooks/bash-guards.sh) "
grep -qF hooks/bash-guards.sh config/settings.json || DISPATCHED=" "
UNREGISTERED=""
for f in hooks/*.sh; do
  b=$(basename "$f")
  [ "$b" = "lib.sh" ] && continue
  [[ "$DISPATCHED" == *" ${b%.sh} "* ]] && continue
  grep -qF "hooks/$b" config/settings.json || UNREGISTERED="$UNREGISTERED $b"
done
[ -z "$UNREGISTERED" ] \
  && pass "no hook file is left unregistered" \
  || fail "no hook file is left unregistered" "unregistered:$UNREGISTERED"

echo ""
echo "=== a hook the harness did not install survives the merge ==="
# Replacing the whole hooks block cost a real machine its 10 iTerm2 status-line
# entries on EVERY install: nothing here ships them, so each run took them to
# zero and re-adding them by hand was the only recovery.
FOREIGN='{"hooks":{"Stop":[{"matcher":"","hooks":[{"type":"command","command":"~/.config/iterm2/cc-status"}]}],
                   "Custom":[{"matcher":"","hooks":[{"type":"command","command":"/opt/mine.sh"}]}]}}'
OUT=$(merge "$FOREIGN" "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -r '[.hooks.Stop[].hooks[].command] | index("~/.config/iterm2/cc-status") != null')" == "true" ]] \
  && pass "foreign hook kept on an event the harness also uses" \
  || fail "foreign hook kept on an event the harness also uses" "$(printf '%s' "$OUT" | jq -c .hooks)"
[[ "$(printf '%s' "$OUT" | jq -r '.hooks.Custom[0].hooks[0].command')" == "/opt/mine.sh" ]] \
  && pass "foreign hook kept on an event the harness does not use" \
  || fail "foreign hook kept on an event the harness does not use" "$(printf '%s' "$OUT" | jq -c .hooks)"
[[ "$(printf '%s' "$OUT" | jq -r '[.hooks.SessionEnd[].hooks[].command] | index("~/.claude/hooks/audit.sh") != null')" == "true" ]] \
  && pass "harness hooks still installed" || fail "harness hooks still installed" "$(printf '%s' "$OUT" | jq -c .hooks)"

# A stale copy of a harness hook must not survive, or every install would
# accumulate another duplicate of it.
STALE='{"hooks":{"SessionEnd":[{"matcher":"","hooks":[{"type":"command","command":"~/.claude/hooks/audit.sh"}]}]}}'
OUT=$(merge "$STALE" "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -r '[.hooks.SessionEnd[].hooks[].command] | length')" == "1" ]] \
  && pass "a harness hook is not duplicated" \
  || fail "a harness hook is not duplicated" "$(printf '%s' "$OUT" | jq -c .hooks.SessionEnd)"

# ~/.claude/hooks/ is also where a user puts their own script. Ownership is by
# file name, so only the names the harness ships are replaced (issue #2, H).
MINE='{"hooks":{"Stop":[{"matcher":"","hooks":[{"type":"command","command":"~/.claude/hooks/my-own.sh"}]}],
                "SessionEnd":[{"matcher":"","hooks":[{"type":"command","command":"'"$HOME"'/.claude/hooks/mine-too.sh --flag"}]}]}}'
OUT=$(merge "$MINE" "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -r '[.hooks.Stop[]?.hooks[].command] | index("~/.claude/hooks/my-own.sh") != null')" == "true" ]] \
  && pass "a user's own script in ~/.claude/hooks survives" \
  || fail "a user's own script in ~/.claude/hooks survives" "$(printf '%s' "$OUT" | jq -c .hooks)"
[[ "$(printf '%s' "$OUT" | jq -r '[.hooks.SessionEnd[].hooks[].command] | length')" == "2" ]] \
  && pass "and its expanded-path form beside a harness hook" \
  || fail "and its expanded-path form beside a harness hook" "$(printf '%s' "$OUT" | jq -c .hooks.SessionEnd)"
EXPANDED='{"hooks":{"SessionEnd":[{"matcher":"","hooks":[{"type":"command","command":"'"$HOME"'/.claude/hooks/audit.sh"}]}]}}'
OUT=$(merge "$EXPANDED" "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -r '[.hooks.SessionEnd[].hooks[].command] | length')" == "1" ]] \
  && pass "a shipped name in expanded form is still the harness's" \
  || fail "a shipped name in expanded form is still the harness's" "$(printf '%s' "$OUT" | jq -c .hooks.SessionEnd)"
grep -q -- '--argjson owned' install.sh \
  && pass "install.sh passes the shipped hook names" \
  || fail "install.sh passes the shipped hook names" "no --argjson owned"

echo ""
echo "=== rules/ ships by glob, and installing never deletes a local rule ==="
# Same failure mode as the hooks list above: an explicit list drifts out of sync
# with the directory and a file silently stops shipping.
grep -qE 'for rule in "\$REPO"/rules/\*\.md' install.sh \
  && pass "install.sh copies rules/ by glob" \
  || fail "install.sh copies rules/ by glob" "no glob loop over rules/*.md"

# The install must be additive. ~/.claude/rules is also where machine-local
# rules live — the ones naming people, clusters or customers that must never
# enter this repo — and an install that cleared the directory would delete them.
grep -qE 'rm -rf? .*\.claude/rules|rm .*\.claude/rules/\*' install.sh \
  && fail "install.sh never clears ~/.claude/rules" "found a delete" \
  || pass "install.sh never clears ~/.claude/rules"

# A rule carrying an identifier would be published the moment this repo is
# pushed. Keep the shipped set free of people, channels, tickets and customers.
LEAKS=""
for f in rules/*.md; do
  [ -f "$f" ] || continue
  grep -nEi '[A-Z]+_CDB_[A-Z0-9_]+|\b[UDC]0[A-Z0-9]{7,}\b|@[a-z0-9.-]+\.(com|net|io)|\b(INS|ANEP|RAIN|LINK|PSP)-[0-9]+' "$f" >/dev/null \
    && LEAKS="$LEAKS $(basename "$f")"
done
[ -z "$LEAKS" ] \
  && pass "no shipped rule carries an identifier" \
  || fail "no shipped rule carries an identifier" "$LEAKS"

# `local-*.md` is reserved for rules written straight into ~/.claude/rules on one
# machine — the ones naming people, clusters or customers, which cannot live in a
# PUBLIC repo. The install is already additive, but an upgrade that shipped a rule
# with the same name would silently overwrite one. Reserving the prefix makes that
# impossible rather than unlikely.
RESERVED=""
for f in rules/local-*.md; do [ -e "$f" ] && RESERVED="$RESERVED $(basename "$f")"; done
[ -z "$RESERVED" ] \
  && pass "no shipped rule claims the reserved local-* name" \
  || fail "no shipped rule claims the reserved local-* name" "$RESERVED"

# Every always-loaded rule costs window in EVERY session, in every project, for
# the whole life of the session. That is the budget this directory spends, and
# nothing else measures it: the index has a cap the tooling enforces, rules had
# none. A rule that only matters for some files carries `paths:` frontmatter and
# does not count here, because it loads only when Claude opens a matching file.
# 5,500 from 2026-12-15 (owner's call): the Cost rules on advisor calls and
# background waits, read on every call, pay back on one avoided advisor call a week.
# The advisor rule went on 2026-12-20 (Claude Code turns the advisor off
# 2027-01-05; the owner dropped it); the budget stayed.
BUDGET="${RULES_BYTE_BUDGET:-5500}"
LOADED=0
for f in rules/*.md; do
  [ -f "$f" ] || continue
  head -1 "$f" | grep -q '^---$' && continue    # path-scoped: not always loaded
  LOADED=$((LOADED + $(wc -c < "$f" | tr -d ' ')))
done
[ "$LOADED" -le "$BUDGET" ] \
  && pass "always-loaded rules fit the budget ($LOADED of $BUDGET bytes)" \
  || fail "always-loaded rules fit the budget" "$LOADED bytes, over $BUDGET — trim, or give a rule \`paths:\` frontmatter so it loads on demand"

echo ""
echo "=== Claude can't install third-party plugins or touch the plugin cache; it may write mods ==="
OUT=$(MERGE_HOME=/home/testuser merge '{}' "$(cat config/settings.json)")
for r in 'Edit(~/.claude/plugins/**)' 'Edit(/home/testuser/.claude/plugins/**)' \
         'Bash(claude plugin install:*)' 'Bash(claude plugin enable:*)' 'Bash(claude plugin update:*)' \
         'Bash(claude plugin marketplace add:*)' 'Bash(claude --plugin-url:*)' 'Bash(claude * --plugin-url*)'; do
  printf '%s' "$OUT" | jq -e --arg r "$r" '.permissions.deny | index($r)' >/dev/null \
    && pass "denies $r" || fail "denies $r" "missing from permissions.deny"
done
# Writing mods is allowed and reviewed by mod-gate.sh instead: validate, test and
# --plugin-dir stay usable, and the session's mods folder stays writable.
printf '%s' "$OUT" | jq -e '[.permissions.deny[] | select(test("plugin (validate|test)|plugin-dir|dev-mods"))] | length == 0' >/dev/null \
  && pass "leaves mod authoring alone" || fail "leaves mod authoring alone" "a deny rule names validate, test, --plugin-dir or dev-mods"

echo "=== claude.ai sync is off by default, and a user's own choice wins ==="
OUT=$(merge '{"env":{"A":"1"}}' "$(cat config/settings.json)")
[[ "$(printf '%s' "$OUT" | jq -c '[.syncClaudeAiSkills, .syncClaudeAiPlugins]')" == "[false,false]" ]] \
  && pass "both sync keys land false" || fail "both sync keys land false" "$(printf '%s' "$OUT" | jq -c '[.syncClaudeAiSkills, .syncClaudeAiPlugins]')"
OUT=$(merge '{"syncClaudeAiSkills":true}' "$(cat config/settings.json)")
[[ "$(printf '%s' "$OUT" | jq -r '.syncClaudeAiSkills')" == "true" ]] \
  && pass "an explicit user true is kept" || fail "an explicit user true is kept" "$(printf '%s' "$OUT" | jq -r '.syncClaudeAiSkills')"

echo ""
echo "=== Remote Control is on by default, guarded across machines, and a user's false wins ==="
OUT=$(merge '{"env":{"A":"1"}}' "$(cat config/settings.json)")
[[ "$(printf '%s' "$OUT" | jq -c '[.remoteControlAtStartup, .isolatePeerMachines]')" == "[true,true]" ]] \
  && pass "both keys land true" || fail "both keys land true" "$(printf '%s' "$OUT" | jq -c '[.remoteControlAtStartup, .isolatePeerMachines]')"
OUT=$(merge '{"remoteControlAtStartup":false}' "$(cat config/settings.json)")
[[ "$(printf '%s' "$OUT" | jq -r '.remoteControlAtStartup')" == "false" ]] \
  && pass "an explicit user false is kept" || fail "an explicit user false is kept" "$(printf '%s' "$OUT" | jq -r '.remoteControlAtStartup')"

echo ""
echo "=== auto-dream is on by default, and a user's false wins ==="
# A fresh install copies config/settings.json as is; a merge adds what is missing.
[[ "$(jq -r '.autoDreamEnabled' config/settings.json)" == "true" ]] \
  && pass "shipped settings.json sets autoDreamEnabled true" \
  || fail "shipped settings.json sets autoDreamEnabled true" "$(jq -r '.autoDreamEnabled' config/settings.json)"
OUT=$(merge '{"env":{"A":"1"}}' "$(cat config/settings.json)")
[[ "$(printf '%s' "$OUT" | jq -r '.autoDreamEnabled')" == "true" ]] \
  && pass "autoDreamEnabled lands true where unset" || fail "autoDreamEnabled lands true where unset" "$(printf '%s' "$OUT" | jq -r '.autoDreamEnabled')"
OUT=$(merge '{"autoDreamEnabled":false}' "$(cat config/settings.json)")
[[ "$(printf '%s' "$OUT" | jq -r '.autoDreamEnabled')" == "false" ]] \
  && pass "an explicit user autoDreamEnabled false is kept" \
  || fail "an explicit user autoDreamEnabled false is kept" "$(printf '%s' "$OUT" | jq -r '.autoDreamEnabled')"

echo ""
echo "=== The shipped config names no skill ==="
# The repo is public, and the merge unions allow, so a rule shipped here is never
# removed. The skills ship from claude-code-skills; a work skill's rules belong in
# a local-settings fragment.
NAMED=$(grep -oE '/\.claude/skills/[^/"]+' config/settings.json | sort -u | tr '\n' ' ')
[[ -z "$NAMED" ]] && pass "no rule names a path under ~/.claude/skills" || fail "rules naming a skill" "$NAMED"

echo ""
echo "=== retired rules leave an installed settings.json ==="
RETIRED=$(jq -c . config/retired-rules.json)
OUT=$(merge '{"permissions":{"deny":["Bash(rm -rf:*)","Bash(rm -rf /:*)","Bash(mine:*)"]}}' '{"permissions":{"deny":["Bash(sudo:*)"]}}')
DENY=$(printf '%s' "$OUT" | jq -c '.permissions.deny')
[[ "$DENY" != *'rm -rf'* ]] && pass "rm -rf rules removed from an installed settings.json" || fail "retired rules removed" "$DENY"
[[ "$DENY" == *'Bash(mine:*)'* && "$DENY" == *'Bash(sudo:*)'* ]] && pass "other installed and shipped deny rules kept" || fail "others kept" "$DENY"
OUT=$(merge '{"permissions":{"allow":["Bash(node:*)","Bash(python:*)","Bash(mine:*)"]}}' "$(cat config/settings.json)")
ALLOW=$(printf '%s' "$OUT" | jq -c '.permissions.allow')
[[ "$ALLOW" != *'Bash(node:*)'* && "$ALLOW" != *'Bash(python:*)'* && "$ALLOW" == *'Bash(mine:*)'* && "$ALLOW" == *'Bash(python3:*)'* ]] \
  && pass "retired allow rules leave too; the user's and python3 stay" || fail "retired allow rules removed" "$ALLOW"
OUT=$(merge '{"permissions":{"deny":["Bash(rm -rf:*)"]}}' '{"permissions":{"deny":["Bash(rm -rf:*)"]}}')
[[ "$(printf '%s' "$OUT" | jq -c '.permissions.deny')" == *'rm -rf'* ]] \
  && pass "a retired rule that arrives in NEW (a local-settings fragment) is kept" || fail "fragment keeps a retired rule" "$OUT"
jq -n -e 'input as $s | input as $r | [$s.permissions.deny[], $s.permissions.allow[], ($s.permissions.ask // [])[]] as $ship
    | ($ship - ([$r.permissions.deny, $r.permissions.allow, $r.permissions.ask] | map(. // []) | add)) | length == ($ship | length)' \
    config/settings.json config/retired-rules.json >/dev/null \
  && pass "nothing the repo ships is on the retired list" || fail "a shipped rule is retired" "$(jq -c '.permissions' config/retired-rules.json)"


echo ""
echo "=== kubectl: the blanket allow retires; read verbs allow and mutating verbs ask ==="
SHIPPED=$(cat config/settings.json)
OUT=$(merge '{"permissions":{"allow":["Bash(kubectl:*)","Bash(mine:*)"]}}' "$SHIPPED")
ALLOW=$(printf '%s' "$OUT" | jq -c '.permissions.allow')
[[ "$ALLOW" != *'"Bash(kubectl:*)"'* && "$ALLOW" == *'"Bash(kubectl get:*)"'* && "$ALLOW" == *'"Bash(mine:*)"'* ]] \
  && pass "an old install loses Bash(kubectl:*) and gains the read verbs" || fail "kubectl:* retired" "$ALLOW"
FRAG=$(printf '%s' "$SHIPPED" | jq -c '.permissions.allow += ["Bash(kubectl:*)"]')
OUT=$(merge '{"permissions":{"allow":["Bash(kubectl:*)"]}}' "$FRAG")
[[ "$(printf '%s' "$OUT" | jq -c '.permissions.allow')" == *'"Bash(kubectl:*)"'* ]] \
  && pass "a local-settings fragment that lists Bash(kubectl:*) keeps it" || fail "fragment keeps kubectl:*" "$(printf '%s' "$OUT" | jq -c '.permissions.allow')"
MISSING=""
for v in get describe logs top explain api-resources api-versions version cluster-info "config view" \
         "config get-contexts" "config current-context" "auth can-i" events; do
  jq -e --arg r "Bash(kubectl $v:*)" '.permissions.allow | index($r)' config/settings.json >/dev/null || MISSING="$MISSING allow:$v"
done
for v in delete apply create replace patch edit scale drain cordon uncordon taint label annotate set run exec cp \
         "rollout restart" "rollout undo" "rollout pause" "rollout resume"; do
  for r in "Bash(kubectl $v *)" "Bash(kubectl * $v *)"; do
    jq -e --arg r "$r" '.permissions.ask | index($r)' config/settings.json >/dev/null || MISSING="$MISSING $r"
  done
  jq -e --arg v "$v" '.permissions.allow | any(startswith("Bash(kubectl " + $v))' config/settings.json >/dev/null && MISSING="$MISSING allow:$v"
done
# port-forward changes nothing in the cluster, and rollout status and history only read.
EXTRA=$(jq -r '.permissions.ask[] | select(test("port-forward|rollout \\*|rollout (status|history)"))' config/settings.json)
[[ -n "$EXTRA" ]] && MISSING="$MISSING extra:$EXTRA"
[[ -z "$MISSING" ]] && pass "each read verb is allowed; every mutating verb asks in both orders, and none is allowed" || fail "kubectl ask rules" "$MISSING"
# A credential read the read prefixes allow asks: get secret(s) in every order and
# form a 2.1.325 headless probe matched, and config view --raw or --flatten (#237).
MISSING=""
for r in "Bash(kubectl get secret:*)" "Bash(kubectl get secrets:*)" "Bash(kubectl *get *secret)" "Bash(kubectl *get *secret *)" "Bash(kubectl *get *secret/*)" "Bash(kubectl *get *secret,*)" "Bash(kubectl *get *secret.*)" "Bash(kubectl *get *secrets)" "Bash(kubectl *get *secrets *)" "Bash(kubectl *get *secrets/*)" "Bash(kubectl *get *secrets,*)" "Bash(kubectl *get *secrets.*)" "Bash(kubectl config view --raw:*)" "Bash(kubectl *config view*--raw*)" "Bash(kubectl config view --flatten:*)" "Bash(kubectl *config view*--flatten*)"; do
  jq -e --arg r "$r" '.permissions.ask | index($r)' config/settings.json >/dev/null || MISSING="$MISSING $r"
done
[[ -z "$MISSING" ]] && pass "secret reads and config view --raw/--flatten ask, behind flags too" || fail "credential-read ask rules" "$MISSING"
# disk-space.py deletes or moves only with --apply right after prune, clone, transcripts or
# bazel --sweep (it refuses any other place), so these ask first, auto mode included.
MISSING=""
OUT=$(merge '{}' "$(cat config/settings.json)")
for r in "Bash(python3 ~/.claude/disk-space.py prune --apply:*)" "Bash(python3 ~/.claude/disk-space.py bazel --sweep --apply:*)" \
         "Bash(~/.claude/disk-space.py prune --apply:*)" "Bash(~/.claude/disk-space.py bazel --sweep --apply:*)" \
         "Bash(python3 ~/.claude/disk-space.py clone --apply:*)" "Bash(~/.claude/disk-space.py clone --apply:*)" \
         "Bash(python3 ~/.claude/disk-space.py transcripts --apply:*)" "Bash(~/.claude/disk-space.py transcripts --apply:*)" \
         "Bash(python3 ~/.claude/disk-space.py transcripts --restore:*)" "Bash(~/.claude/disk-space.py transcripts --restore:*)"; do
  jq -e --arg r "$r" '.permissions.ask | index($r)' config/settings.json >/dev/null || MISSING="$MISSING shipped:$r"
  printf '%s' "$OUT" | jq -e --arg r "$r" --arg t "${r//\~/$HOME}" '.permissions.ask | (index($r) != null) and (index($t) != null)' >/dev/null \
    || MISSING="$MISSING installed:$r"
  printf '%s' "$OUT" | jq -e --arg r "$r" '.permissions.allow | index($r) == null' >/dev/null || MISSING="$MISSING allowed:$r"
done
[[ -z "$MISSING" ]] && pass "disk-space.py prune, clone, transcripts (--apply, --restore) and bazel --sweep --apply ask; the ~ and \$HOME spellings both install" || fail "disk-space ask rules" "$MISSING"
unset RETIRED

echo ""
echo "=== permissions.ask is unioned like allow ==="
OUT=$(merge '{"permissions":{"ask":["Bash(mine-ask *)"]}}' '{"permissions":{"ask":["Bash(kubectl delete *)"]}}')
[[ "$(printf '%s' "$OUT" | jq -r '.permissions.ask | sort | join(",")')" == "Bash(kubectl delete *),Bash(mine-ask *)" ]] \
  && pass "ask unioned" || fail "ask unioned" "$(printf '%s' "$OUT" | jq -c '.permissions.ask')"
OUT=$(merge '{"permissions":{"ask":["Bash(mine-ask *)"]}}' "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -c '.permissions.ask')" == '["Bash(mine-ask *)"]' ]] \
  && pass "a user's ask survives a source with none" || fail "user ask kept" "$(printf '%s' "$OUT" | jq -c '.permissions.ask')"
OUT=$(merge '{"permissions":{"ask":["Bash(cat ~/x *)"]}}' "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -c '.permissions.ask')" == *"Bash(cat $HOME/x *)"* ]] \
  && pass "an ask rule with ~/ gains its expanded twin" || fail "ask expand_home" "$(printf '%s' "$OUT" | jq -c '.permissions.ask')"
OUT=$(RETIRED='{"permissions":{"ask":["Bash(old-ask *)"]}}' merge '{"permissions":{"ask":["Bash(old-ask *)","Bash(mine-ask *)"]}}' "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -c '.permissions.ask')" == '["Bash(mine-ask *)"]' ]] \
  && pass "a retired ask rule leaves" || fail "retired ask" "$(printf '%s' "$OUT" | jq -c '.permissions.ask')"
[[ "$(merge '{}' "$HARNESS" | jq -c '.permissions | has("ask")')" == false ]] \
  && pass "no ask key when neither side has one" || fail "no empty ask" "$(merge '{}' "$HARNESS" | jq -c .permissions)"

echo ""
echo "=== an install over the seven Bash guard entries leaves one bash-guards entry ==="
RETIRED=$(jq -c . config/retired-rules.json)
# As installed before hooks/bash-guards.sh: every guard its own Bash|Monitor
# entry, one spelled with the expanded home, beside a user's own Bash hook.
G='{"type":"command","command":"~/.claude/hooks/%s.sh","onFailure":"block"}'
SEVEN=$(for g in env-guard git-guard interpreter-guard kubectl-guard network-guard rm-guard; do printf "$G," "$g"; done)
OLD='{"hooks":{"PreToolUse":[{"matcher":"Bash|Monitor","hooks":['"$SEVEN"'{"type":"command","command":"'"$HOME"'/.claude/hooks/config-guard.sh"}]},
  {"matcher":"Write|Edit|MultiEdit|NotebookEdit","hooks":['"$(printf "$G" config-guard)"']},
  {"matcher":"WebFetch","hooks":['"$(printf "$G" network-guard)"']},
  {"matcher":"Bash","hooks":[{"type":"command","command":"/opt/mine.sh"}]}]}}'
OUT=$(merge "$OLD" "$(cat config/settings.json)")
on() { printf '%s' "$OUT" | jq -c --arg m "$1" '[.hooks.PreToolUse[] | select(.matcher == $m) | .hooks[] | {command, onFailure}]'; }
[[ "$(on 'Bash|Monitor')" == '[{"command":"~/.claude/hooks/bash-guards.sh","onFailure":"block"}]' ]] \
  && pass "Bash|Monitor runs bash-guards alone, onFailure block" || fail "Bash|Monitor entry" "$(on 'Bash|Monitor')"
[[ "$(on WebFetch)" == '[]' ]] \
  && pass "an installed network-guard entry on WebFetch leaves (#237)" || fail "WebFetch entry" "$(on WebFetch)"
[[ "$(on 'Write|Edit|MultiEdit|NotebookEdit')" == *'"~/.claude/hooks/config-guard.sh","onFailure":"block"'* ]] \
  && pass "config-guard stays on the file tools" || fail "file tools entry" "$(on 'Write|Edit|MultiEdit|NotebookEdit')"
[[ "$(on Bash)" == '[{"command":"/opt/mine.sh","onFailure":null}]' ]] \
  && pass "the user's own Bash hook is kept" || fail "user's Bash hook" "$(on Bash)"
# bash-guards' timeout is the backstop behind its own deadline (docs/guards.md).
BGT='[.hooks.PreToolUse[] | select(.matcher == "Bash|Monitor") | .hooks[] | select(.command == "~/.claude/hooks/bash-guards.sh") | .timeout]'
SHIPPED_T=$(jq -c "$BGT" config/settings.json)
UPGRADED_T=$(merge '{"hooks":{"PreToolUse":[{"matcher":"Bash|Monitor","hooks":['"$(printf "$G" bash-guards)"']}]}}' "$(cat config/settings.json)" | jq -c "$BGT")
[[ "$SHIPPED_T" =~ ^\[[0-9]+\]$ && "$(printf '%s' "$OUT" | jq -c "$BGT")" == "$SHIPPED_T" && "$UPGRADED_T" == "$SHIPPED_T" ]] \
  && pass "the bash-guards entry carries its timeout $SHIPPED_T, over the seven entries and over one without it" \
  || fail "bash-guards timeout" "shipped=$SHIPPED_T merged=$(printf '%s' "$OUT" | jq -c "$BGT") upgraded=$UPGRADED_T"
LEFT=$(printf '%s' "$OUT" | jq -r '[.hooks.PreToolUse[] | select(.matcher | test("Bash")) | .hooks[].command
  | select(test("(env|git|interpreter|kubectl|network|rm|config)-guard"))] | length')
[[ "$LEFT" == 0 ]] && pass "no guard is left on a Bash matcher of its own, in either spelling" || fail "stale guard entries" "$LEFT"

echo ""
echo "=== a retired hook's entry leaves an installed settings.json ==="
# Ownership is by shipped file name, so a hook dropped from hooks/ would read as
# the user's own, and every install would keep running its stale copy.
OLD='{"hooks":{"PostToolUse":[{"matcher":"Workflow","hooks":[{"type":"command","command":"~/.claude/hooks/workflow-record.sh","async":true}]},
                             {"matcher":"Write","hooks":[{"type":"command","command":"'"$HOME"'/.claude/hooks/workflow-record.sh"}]},
                             {"matcher":"","hooks":[{"type":"command","command":"~/.claude/hooks/my-own.sh"}]}]}}'
OUT=$(merge "$OLD" "$HARNESS")
[[ "$(printf '%s' "$OUT" | jq -r '[.. | .command? // empty | select(test("workflow-record"))] | length')" == "0" ]] \
  && pass "both spellings of a retired hook's entry are removed" || fail "retired hook removed" "$(printf '%s' "$OUT" | jq -c .hooks)"
[[ "$(printf '%s' "$OUT" | jq -r '[.. | .command? // empty] | index("~/.claude/hooks/my-own.sh") != null')" == "true" ]] \
  && pass "a user's own hook beside it is kept" || fail "user hook kept" "$(printf '%s' "$OUT" | jq -c .hooks)"
SHIPPED_RETIRED=""
for n in $(jq -r '.hooks[]?' config/retired-rules.json); do
  { [[ -e "hooks/$n" ]] || grep -qF "hooks/$n" config/settings.json; } && SHIPPED_RETIRED="$SHIPPED_RETIRED $n"
done
[[ -z "$SHIPPED_RETIRED" ]] && pass "no retired hook is still shipped" || fail "a retired hook is still shipped" "$SHIPPED_RETIRED"
unset RETIRED

echo ""
echo "=== effortLevel: an installed xhigh moves to high once; other values are kept ==="
# install.sh passes effort_was=xhigh until its marker exists, and nothing after.
SHIPPED=$(cat config/settings.json)
[[ "$(jq -r .effortLevel config/settings.json)" == "high" ]] \
  && pass "a fresh install gets high" || fail "a fresh install gets high" "$(jq -r .effortLevel config/settings.json)"
GOT=$(EFFORT_WAS=xhigh merge '{"effortLevel":"xhigh"}' "$SHIPPED" | jq -r .effortLevel)
[[ "$GOT" == "high" ]] && pass "an installed xhigh becomes high on the first install" || fail "installed xhigh becomes high" "$GOT"
GOT=$(merge '{"effortLevel":"xhigh"}' "$SHIPPED" | jq -r .effortLevel)
[[ "$GOT" == "xhigh" ]] && pass "an xhigh set after the move is kept" || fail "a later xhigh is kept" "$GOT"
GOT=$(EFFORT_WAS=xhigh merge '{"effortLevel":"medium"}' "$SHIPPED" | jq -r .effortLevel)
[[ "$GOT" == "medium" ]] && pass "another user value is kept" || fail "another user value is kept" "$GOT"

echo ""
echo "=== autoMode: classifyAllShell ships on, a user's value wins, fragments add lists ==="
SHIPPED=$(cat config/settings.json)
# frag FRAGMENT_JSON [BASE_JSON] -> the base (default: shipped settings) with one
# fragment folded in by the filter install.sh runs; non-zero when it skips it.
frag(){
  printf '%s' "$1" > "$TMP/frag.json"
  printf '%s' "${2:-$SHIPPED}" > "$TMP/base.json"
  jq --slurpfile f "$TMP/frag.json" -f config/merge-fragment.jq "$TMP/base.json" 2>"$TMP/frag.err"
}
GOT=$(merge '{"env":{"A":"1"}}' "$SHIPPED" | jq -c '.autoMode')
[[ "$GOT" == '{"classifyAllShell":true}' ]] && pass "classifyAllShell lands true, and no list is shipped" || fail "classifyAllShell lands true" "$GOT"
GOT=$(merge '{"autoMode":{"classifyAllShell":false}}' "$SHIPPED" | jq -c '.autoMode.classifyAllShell')
[[ "$GOT" == "false" ]] && pass "an explicit user false is kept" || fail "an explicit user false is kept" "$GOT"
GOT=$(jq -c '.autoMode.environment // [] | length' config/settings.json)
[[ "$GOT" == "0" ]] && pass "the public config ships no environment entries" || fail "the public config ships environment entries" "$GOT"

OUT=$(frag '{"autoMode":{"environment":["$defaults","Staging is stage-1."]}}')
GOT=$(printf '%s' "$OUT" | jq -c '.autoMode.environment')
[[ "$GOT" == '["$defaults","Staging is stage-1."]' ]] && pass "a fragment's environment entries land with \$defaults first" || fail "fragment environment lands" "$GOT"
[[ "$(printf '%s' "$OUT" | jq -c '.autoMode.classifyAllShell')" == "true" ]] \
  && pass "a fragment leaves classifyAllShell alone" || fail "fragment leaves classifyAllShell" "$OUT"
OUT=$(frag '{"autoMode":{"environment":["Staging is stage-1."],"soft_deny":["x"]}}')
GOT=$(printf '%s' "$OUT" | jq -c '[.autoMode.environment, .autoMode.soft_deny]')
[[ "$GOT" == '[["$defaults","Staging is stage-1."],["$defaults","x"]]' ]] \
  && pass "a fragment that omits \$defaults still gets it, in each list it fills" || fail "\$defaults added" "$GOT"
GOT=$(printf '%s' "$OUT" | jq -c '[.autoMode.allow, .autoMode.hard_deny]')
[[ "$GOT" == "[null,null]" ]] && pass "a list no fragment fills stays absent" || fail "empty lists stay absent" "$GOT"
OUT=$(frag '{"autoMode":{"environment":["b","$defaults","a","b"]}}' "$(frag '{"autoMode":{"environment":["a","c"]}}')")
GOT=$(printf '%s' "$OUT" | jq -c '.autoMode.environment')
[[ "$GOT" == '["$defaults","a","c","b"]' ]] && pass "duplicates collapse across fragments, and \$defaults appears once" || fail "duplicates collapse" "$GOT"
GOT=$(frag '{"autoMode":{"environment":["b","$defaults","a"]}}' | jq -c '.autoMode.environment')
[[ "$GOT" == '["b","$defaults","a"]' ]] && pass "a fragment's own \$defaults keeps its position" || fail "fragment \$defaults position" "$GOT"
ALLKEYS='{"autoMode":{"environment":["e"],"allow":["a"],"soft_deny":["s"],"hard_deny":["h"]}}'
GOT=$(frag "$ALLKEYS" | jq -c '.autoMode | [.environment, .allow, .soft_deny, .hard_deny]')
[[ "$GOT" == '[["$defaults","e"],["$defaults","a"],["$defaults","s"],["$defaults","h"]]' ]] \
  && pass "a fragment's environment, allow, soft_deny and hard_deny are all read" || fail "fragment reads all four keys" "$GOT"
GOT=$(merge '{"autoMode":{"allow":["mine-a"],"hard_deny":["mine-h"]}}' "$(frag "$ALLKEYS")" | jq -c '.autoMode | [.environment, .allow, .soft_deny, .hard_deny]')
[[ "$GOT" == '[["$defaults","e"],["$defaults","mine-a","a"],["$defaults","s"],["$defaults","mine-h","h"]]' ]] \
  && pass "the install merge unions allow and hard_deny with an installed list, along with the others" || fail "merge reads all four keys" "$GOT"
GOT=$(merge '{"autoMode":{"environment":["mine","$defaults","more"],"allow":["x","$defaults"]}}' "$(frag '{"autoMode":{"environment":["new"],"allow":["y"]}}')" | jq -c '.autoMode | [.environment, .allow]')
[[ "$GOT" == '[["mine","$defaults","more","new"],["x","$defaults","y"]]' ]] \
  && pass "a user's own \$defaults keeps its position; entries land after it" || fail "user \$defaults position" "$GOT"
GOT=$(merge '{"autoMode":{"environment":["mine"]}}' "$(frag '{"autoMode":{"environment":["new"]}}')" | jq -c '.autoMode.environment')
[[ "$GOT" == '["$defaults","mine","new"]' ]] && pass "a user list without \$defaults gets it at the front" || fail "\$defaults added to a user list" "$GOT"
GOT=$(merge '{"autoMode":{"environment":[]}}' "$(frag '{"autoMode":{"environment":["x","$defaults","y"]}}')" | jq -c '.autoMode.environment')
[[ "$GOT" == '["x","$defaults","y"]' ]] && pass "an empty user list takes the fragment's own \$defaults position" || fail "fragment position into an empty list" "$GOT"
frag '{"autoMode":{"allow":["fine",3]},"permissions":{"deny":[1]}}' >/dev/null; GOT=$(tr '\n' ' ' < "$TMP/frag.err")
[[ "$GOT" == *"permissions.deny, autoMode.allow"* ]] && pass "a skipped fragment's error names each bad list" || fail "error names the lists" "$GOT"
frag '{"autoMode":["x"]}' >/dev/null; GOT=$(tr '\n' ' ' < "$TMP/frag.err")
[[ "$GOT" == *"autoMode"* ]] && pass "a fragment whose autoMode is not an object is skipped, naming it" || fail "non-object autoMode" "$GOT"
OUT=$(frag '{"autoMode":{"environment":["ok"],"allow":["fine",3]}}'); RC=$?
[[ $RC -ne 0 && -z "$OUT" ]] && pass "a non-string autoMode entry skips the fragment and adds nothing" || fail "non-string entry skipped" "rc=$RC out=$OUT"
OUT=$(frag '{"autoMode":{"environment":"one string"}}'); RC=$?
[[ $RC -ne 0 && -z "$OUT" ]] && pass "an autoMode list that is not a list is skipped too" || fail "non-list skipped" "rc=$RC out=$OUT"
OUT=$(frag '{"permissions":{"allow":["Bash(x:*)"],"ask":["Bash(y *)"]}}')
[[ "$(printf '%s' "$OUT" | jq -c '.autoMode')" == '{"classifyAllShell":true}' \
   && "$(printf '%s' "$OUT" | jq -c '(.permissions.allow | index("Bash(x:*)")) != null and (.permissions.ask | index("Bash(y *)")) != null')" == "true" ]] \
  && pass "a fragment with only permissions behaves as before" || fail "permissions-only fragment" "$OUT"
OUT=$(frag '{"permissions":{"allow":[5]}}'); RC=$?
[[ $RC -ne 0 && -z "$OUT" ]] && pass "a non-string permissions entry is still skipped" || fail "non-string permissions skipped" "rc=$RC out=$OUT"

# Through the installer's merge: lists the user already has, and a fragment's
# entries arriving in NEW (the whole of NEW is what a fragment folds into).
NEWF=$(frag '{"autoMode":{"environment":["Staging is stage-1."]}}')
OUT=$(merge '{"autoMode":{"environment":["mine"],"allow":["keep me"]}}' "$NEWF")
GOT=$(printf '%s' "$OUT" | jq -c '[.autoMode.environment, .autoMode.allow, .autoMode.classifyAllShell]')
[[ "$GOT" == '[["$defaults","mine","Staging is stage-1."],["keep me"],true]' ]] \
  && pass "an installed list gains the fragment's entries, \$defaults first; a list the fragment lacks is the user's" || fail "installed list merged" "$GOT"
OUT=$(merge "$(printf '%s' "$OUT")" "$NEWF")
[[ "$(printf '%s' "$OUT" | jq -c .autoMode.environment)" == '["$defaults","mine","Staging is stage-1."]' ]] \
  && pass "installing twice adds nothing" || fail "second install is a no-op" "$(printf '%s' "$OUT" | jq -c .autoMode.environment)"

echo ""
echo "=== no Bash rule mixes a mid-pattern * with a trailing :* ==="
# 2.1.292 reads such a rule as a literal prefix: the * matches only a literal *,
# so the rule never fires, and it warns on every launch.
MIXED=$(jq -r '.permissions | (.allow + .deny + (.ask // []))[] | select(test("^Bash\\(.*\\*.*:\\*\\)$"))' config/settings.json)
[[ -z "$MIXED" ]] && pass "every shipped Bash rule can match" || fail "a shipped Bash rule can never match" "$MIXED"

echo ""
echo "=== git refuses a push with no refspec in Claude sessions (push.default=nothing via GIT_CONFIG_*) ==="
for K in GIT_CONFIG_COUNT:1 GIT_CONFIG_KEY_0:push.default GIT_CONFIG_VALUE_0:nothing; do
  [[ "$(jq -r --arg k "${K%%:*}" '.env[$k] // empty' config/settings.json)" == "${K#*:}" ]] \
    && pass "shipped env has ${K%%:*}=${K#*:}" || fail "shipped env has ${K%%:*}=${K#*:}" "$(jq -c '.env | keys' config/settings.json)"
done
PD="$TMP/pd"; mkdir -p "$PD"
git init -q --bare "$PD/remote.git"
git init -q -b work "$PD/repo"
git -C "$PD/repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m x
git -C "$PD/repo" remote add origin "$PD/remote.git"
# current: a bare push would succeed here, so only the env can make it fail.
git -C "$PD/repo" config push.default current
# The env block from the shipped file, exported the way Claude Code does for its children.
GENV=$(jq -r '.env | to_entries[] | select(.key | startswith("GIT_CONFIG_")) | "\(.key)=\(.value)"' config/settings.json)
if ( cd "$PD/repo" && env $GENV git push >/dev/null 2>&1 ); then
  fail "bare git push fails under the shipped env" "it succeeded"
else
  pass "bare git push fails under the shipped env"
fi
if ( cd "$PD/repo" && env $GENV git push origin work >/dev/null 2>&1 ) && git -C "$PD/remote.git" rev-parse -q --verify refs/heads/work >/dev/null; then
  pass "git push origin <branch> succeeds under the shipped env"
else
  fail "git push origin <branch> succeeds under the shipped env" "no branch on the remote"
fi
# Control: without the env the same bare push works, so the failure above is the env's doing.
git -C "$PD/repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m y
( cd "$PD/repo" && git push >/dev/null 2>&1 ) \
  && pass "control: the same bare push works without the env" || fail "control: the same bare push works without the env" "bare push failed"
# A suite run from a Claude session inherits that env; tests/lib.sh drops it, so the control holds there too.
GOT=$(env $GENV bash -c '. tests/lib.sh; echo "${GIT_CONFIG_COUNT-unset} ${GIT_CONFIG_KEY_0-unset} ${GIT_CONFIG_VALUE_0-unset}"')
[[ "$GOT" == "unset unset unset" ]] && pass "tests/lib.sh drops an inherited GIT_CONFIG_* env" || fail "lib.sh drops GIT_CONFIG_*" "$GOT"

echo ""
echo "=== A user's own GIT_CONFIG_* env wins per key over the shipped ones (documented in docs/customization.md) ==="
OUT=$(merge '{"env":{"GIT_CONFIG_COUNT":"1","GIT_CONFIG_KEY_0":"core.pager","GIT_CONFIG_VALUE_0":"cat"}}' "$(cat config/settings.json)")
[[ "$(printf '%s' "$OUT" | jq -c '[.env.GIT_CONFIG_COUNT,.env.GIT_CONFIG_KEY_0,.env.GIT_CONFIG_VALUE_0]')" == '["1","core.pager","cat"]' ]] \
  && pass "a user's own slot 0 replaces ours: push.default is not set for them" \
  || fail "user GIT_CONFIG slot 0" "$(printf '%s' "$OUT" | jq -c .env)"
OUT=$(merge '{"env":{"GIT_CONFIG_COUNT":"2"}}' "$(cat config/settings.json)")
[[ "$(printf '%s' "$OUT" | jq -c '[.env.GIT_CONFIG_COUNT,.env.GIT_CONFIG_KEY_0]')" == '["2","push.default"]' ]] \
  && pass "a user's COUNT alone wins and our slot 0 is kept (slot 1 is then theirs to define)" \
  || fail "user GIT_CONFIG_COUNT alone" "$(printf '%s' "$OUT" | jq -c .env)"

echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit $FAIL
