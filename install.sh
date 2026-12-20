#!/usr/bin/env bash
# Installs the Claude Code harness to ~/.claude
# Run once per machine: bash install.sh   (--full: verify with every suite, not the smoke set)
# bash install.sh --uninstall-mem-monitor: remove the macOS memory monitor and keep it off
#
# Safe to re-run: existing settings.json is backed up; custom keys are
# preserved when the user has jq installed and a mergeable file.

set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Live sessions run or read these files while this runs: a hook on every tool
# call, the status line, a skill's tick. cp rewrites a file in place, so a reader
# can catch it half written (a Bash call was once denied with a hook's "syntax
# error near unexpected token"). place copies beside the target and renames it
# over, so a reader gets the old file or the new one. MODE, if given, is chmod's.
place() {  # SRC DEST [MODE]
  local tmp
  tmp=$(mktemp "$(dirname "$2")/.$(basename "$2").XXXXXX")
  if cp -p "$1" "$tmp" && { [[ -z "${3:-}" ]] || chmod "$3" "$tmp"; } && mv -f "$tmp" "$2"; then return 0; fi
  rm -f "$tmp"
  return 1
}

# The memory monitor's launchd agent (macOS; its install is further down). launchctl
# is called for this user's own HOME only, or through the seam: CCH_LAUNCHCTL, and
# CCH_OS for uname. --uninstall-mem-monitor boots it out, deletes it and leaves the
# opt-out marker that every later install and harness-update.sh run honours.
MM_LABEL=com.claude-code-harness.mem-monitor
MM_PLIST="$HOME/Library/LaunchAgents/$MM_LABEL.plist"
MM_OFF="$HOME/.claude/state/mem-monitor.off"
mm_own_home() {  # HOME is this user's own, not a test's
  local u h=""
  u=$(id -un 2>/dev/null) && [[ "$u" =~ ^[A-Za-z0-9._-]+$ ]] && eval "h=~$u"
  [[ -n "$h" && "$HOME" == "$h" ]]
}
mm_may_load() { [[ -n "${CCH_LAUNCHCTL:-}" ]] || mm_own_home; }
# lc_reload: begin (install.sh and bin/harness-update.sh hold the same lines;
# tests/harness-update.test.sh checks they match).
# Load a launchd agent fresh. bootout returns before launchd has removed the old
# service, which print lists until then, and a bootstrap meanwhile fails (37,
# "Operation already in progress", or 5) and leaves no agent (2026-12-20, twice).
# So each of 3 tries waits for print to fail (CCH_LC_POLLS reads 0.2 s apart; 50
# is 10 s), and only then bootstraps; loaded means bootstrap returned 0 and print
# lists it after. A listing before the wait ends is the old service, not this one.
LC_ERR=""
lc_reload() {  # LAUNCHCTL LABEL PLIST
  local lc=$1 svc i n gone
  svc="gui/$(id -u)/$2"
  "$lc" bootout "$svc" >/dev/null 2>&1 || true
  for i in 1 2 3; do
    gone=0
    for ((n = 0; n < ${CCH_LC_POLLS:-50}; n++)); do
      if ! "$lc" print "$svc" >/dev/null 2>&1; then gone=1; break; fi
      sleep 0.2
    done
    if [[ $gone == 0 ]]; then
      LC_ERR="launchd still lists the old $2 after a bootout"
    elif LC_ERR=$("$lc" bootstrap "gui/$(id -u)" "$3" 2>&1); then
      "$lc" print "$svc" >/dev/null 2>&1 && return 0
      LC_ERR="bootstrap returned 0, and launchd does not list $2"
    fi
    [[ $i == 3 ]] || sleep 1
  done
  LC_ERR=${LC_ERR%%$'\n'*}
  return 1
}
# lc_reload: end
mm_remove() {
  if mm_may_load; then "${CCH_LAUNCHCTL:-launchctl}" bootout "gui/$(id -u)/$MM_LABEL" >/dev/null 2>&1 || true; fi
  rm -f "$MM_PLIST"
}
# Why the agent's python cannot run, or nothing; doctor.sh has the same check. Without
# the Command Line Tools /usr/bin/python3 is a stub that offers to install them, so
# it runs only after xcode-select -p. Here and in doctor, never in a hook.
MM_PY=${CCH_MM_PYTHON:-/usr/bin/python3}
mm_python_why() {
  if [[ ! -x "$MM_PY" ]]; then echo "there is no $MM_PY"
  elif ! xcode-select -p >/dev/null 2>&1; then echo "xcode-select -p fails, so $MM_PY is the Command Line Tools' stub"
  elif ! "$MM_PY" -c 1 >/dev/null 2>&1; then echo "$MM_PY -c 1 fails"
  fi
}
# One desktop notification, through hooks/notify.sh, when the agent is skipped or
# removed for a reason other than the opt-out marker: harness-update.sh runs this
# unattended, so the ⚠ line reaches only its log. Needs jq, as notify.sh does.
# CCH_NOTIFY (a script, run with bash) is the test seam; a HOME that is not this
# user's own (a test's) gets no notification without it.
mm_notify() {  # WHAT, the sentence after "The memory monitor"
  [[ -n "${CCH_NOTIFY:-}" ]] || mm_own_home || return 0
  command -v jq >/dev/null 2>&1 || return 0
  jq -nc --arg m "The memory monitor $1. For the fix: bash $REPO/doctor.sh --smoke" --arg c "$REPO" \
    '{hook_event_name:"Notification", message:$m, cwd:$c}' | bash "${CCH_NOTIFY:-$REPO/hooks/notify.sh}" >/dev/null 2>&1 || true
}
if [[ "${1:-}" == --uninstall-mem-monitor ]]; then
  mkdir -p "${MM_OFF%/*}" && : > "$MM_OFF"
  if [[ "${CCH_OS:-$(uname -s)}" == Darwin ]]; then mm_remove; fi
  echo "mem-monitor: removed, and off for later installs and updates ($MM_OFF; delete it and re-run install.sh to turn it on)"
  exit 0
fi

echo "Installing Claude Code harness..."

# ---- Directories ------------------------------------------------------
mkdir -p ~/.claude/hooks ~/.claude/logs ~/.claude/transcripts ~/.claude/state/sessions ~/.claude/state/plans ~/.claude/state/workflows ~/.claude/plans-html ~/.claude/skills
echo "  ✓ directories"

# ---- Hooks + lib ------------------------------------------------------
# Glob the directory rather than listing names. The list held 15 entries and so
# does hooks/ once lib.sh is counted — but they were different fifteens: the
# array carried lib.sh, which settings.json never references, and omitted
# memory-lint.sh, which settings.json registers as a PostToolUse hook. So a hook
# this repo ships and wires up was never installed, the copy in ~/.claude sat two
# weeks stale, and re-running install.sh fixed nothing. The matching counts are
# why it survived review: a count check passes on two lists that disagree.
#
# The same failure had already happened once here with the memory tools — see the
# note below. Naming files by hand is the shape of the bug, so the shape is gone.
# tests/install-merge.test.sh now asserts the invariant that actually matters:
# every hook settings.json names exists in hooks/, and so gets installed.
#
# lib.sh sources hooks/lib/*.sh, so the parts land first: a hook that starts
# mid-install reads either the old lib.sh, whole, or the new one with its parts.
mkdir -p ~/.claude/hooks/lib
for f in "$REPO"/hooks/lib/*.sh; do
  b=$(basename "$f")
  place "$f" ~/.claude/hooks/lib/"$b" 755
  echo "  ✓ hooks/lib/$b"
done
for f in "$REPO"/hooks/*.sh; do
  b=$(basename "$f")
  place "$f" ~/.claude/hooks/"$b" 755
  echo "  ✓ hooks/$b"
done
# One line an install, once its hooks are live, for hook-latency.py --by-release: when each
# release's guards began timing calls. An install that stops later still ran these hooks.
# Never fails the install.
VER=$(git -C "$REPO" describe --tags --match 'v[0-9]*' --always --dirty 2>/dev/null || echo unknown)
{ printf '%s\t%s\t%s\n' "$(date +%s)" "$VER" "$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo unknown)" \
    >> ~/.claude/state/install-history; } 2>/dev/null || echo "  ! state/install-history not written"

# ---- Tools: every file in bin/, flat into ~/.claude -------------------
# Globbed like hooks/, so a new tool installs the day it lands; clone-only
# tools live in tools/ and never install. Flat, because settings.json's
# statusLine, the launchd job and the skills name ~/.claude/<tool>. None is a
# hook: memory-audit runs the memory tools on demand, comms-hub's tick runs
# spend-report.py, harness-checkup.py imports permission-friction.py,
# hook-latency.py and hooknames.py from beside it, and harness-update.sh
# updates from ~/.claude/harness-src.
for f in "$REPO"/bin/*; do
  [[ -f "$f" ]] || continue
  b=$(basename "$f")
  place "$f" ~/.claude/"$b" 755
  echo "  ✓ $b"
done

# ---- Memory monitor: a launchd agent, macOS only ----------------------
# mem-monitor.py (copied above) runs resident and restarts if it dies (KeepAlive),
# as harness-update.sh's agent is loaded: lc_reload (bootout, a wait, bootstrap),
# so each install runs the new copy; each harness-update.sh run reloads it if
# launchd has lost it. A HOME that is not this user's own (a test's) gets the plist
# and no load, and no notification: the agent was never meant to run for it.
# ~/.claude/state/mem-monitor.off (--uninstall-mem-monitor) keeps it off, silently.
# /usr/bin/python3, not PATH's: a pyenv shim or Homebrew python can go away.
if [[ "${CCH_OS:-$(uname -s)}" == Darwin ]]; then
  if [[ -e "$MM_OFF" ]]; then
    [[ ! -e "$MM_PLIST" ]] || mm_remove
    echo "  - mem-monitor: off ($MM_OFF); delete that file and re-run install.sh to turn it on"
  elif MM_WHY=$(mm_python_why) && [[ -n "$MM_WHY" ]]; then
    # An agent left from before would keep restarting into the stub (KeepAlive): removed.
    [[ ! -e "$MM_PLIST" ]] || mm_remove
    echo "  ⚠ mem-monitor: not installed, since $MM_WHY. xcode-select --install, then re-run install.sh"
    mm_notify "is not installed, since $MM_WHY"
  else
    mkdir -p "$HOME/Library/LaunchAgents" ~/.claude/logs
    cat > "$MM_PLIST.part" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$MM_LABEL</string>
  <key>ProgramArguments</key><array><string>$MM_PY</string><string>$HOME/.claude/mem-monitor.py</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$HOME/.claude/logs/mem-monitor.log</string>
  <key>StandardErrorPath</key><string>$HOME/.claude/logs/mem-monitor.log</string>
</dict>
</plist>
EOF
    mv -f "$MM_PLIST.part" "$MM_PLIST"
    if ! mm_may_load; then
      echo "  ✓ mem-monitor plist written, not loaded: HOME is not this user's home ($MM_PLIST)"
    else
      if lc_reload "${CCH_LAUNCHCTL:-launchctl}" "$MM_LABEL" "$MM_PLIST"; then
        echo "  ✓ mem-monitor (launchd agent $MM_LABEL; log: ~/.claude/logs/mem-monitor.log)"
      else
        echo "  ⚠ mem-monitor: launchctl bootstrap failed ($LC_ERR); agent file is $MM_PLIST"
        mm_notify "may not be running, since launchctl bootstrap failed"
      fi
    fi
  fi
else
  echo "  - mem-monitor: macOS only, skipped"
fi

# Nothing reads the contract pin an older install wrote.
rm -f ~/.claude/harness-contract.version

# The commit the last install recorded: the report at the end diffs from it, and
# removes what it wrote that the clone has since deleted. A first install has
# none, and a failed read must not end the install under set -e.
PREV_COMMIT=$(sed -n '/^commit=/{s///p;q;}' ~/.claude/harness.version 2>/dev/null) || PREV_COMMIT=""

# ---- Skills: the claude-code-skills release config/skills.pin names ----
# That repo's install.sh owns ~/.claude/skills; this one writes nothing there.
# A failed fetch keeps the installed skills and this install going, and
# harness-update.sh retries it from the installed pin.
place "$REPO/config/skills.pin" ~/.claude/skills.pin
bash "$REPO/bin/skills-sync.sh" --pin "$REPO/config/skills.pin" \
  || echo "     harness-update.sh retries at its next run; now: ~/.claude/skills-sync.sh"

# ---- Personal rules --------------------------------------------------
# ~/.claude/rules/ is user scope: every file here loads in every session, in
# every project on this machine, and needs no per-project approval the way an
# external import into a project CLAUDE.md does.
#
# Copied by GLOB, never from an explicit list. The hooks block used to name its
# files and the list drifted out of sync with the directory, so a wired-up hook
# silently stopped shipping; there is no reason to repeat that here.
#
# ADDITIVE on purpose. A file already in ~/.claude/rules that this repo does not
# carry is left alone, because that is where machine-local rules live — the ones
# naming people, clusters or customers, which must never enter this repo, since
# it is PUBLIC. Those are named `local-*.md`, a prefix nothing here may ship (a
# test enforces it), so no upgrade can overwrite one.
mkdir -p ~/.claude/rules
for rule in "$REPO"/rules/*.md; do
  [[ -f "$rule" ]] || continue
  place "$rule" ~/.claude/rules/"$(basename "$rule")"
  echo "  ✓ rules/$(basename "$rule")"
done

# ---- Agent types -----------------------------------------------------
# agents/*.md become subagent types: search and measure on Sonnet, done-check on Opus.
# A type's model applies only when the spawning call names none (bin/spend-report.py
# shows which did). The names are common ones, so a file there is replaced only when it
# is what an install put there (its cksum is in AGENTS_SUMS) or already matches: the
# user's own, or a copy edited since, is left alone with a line saying so. A type this
# repo stops shipping stays until removed.
AGENTS_SUMS=~/.claude/state/agents-installed
mkdir -p ~/.claude/agents ~/.claude/state
for agent in "$REPO"/agents/*.md; do
  [[ -f "$agent" ]] || continue
  name=$(basename "$agent") dest=~/.claude/agents/$(basename "$agent")
  if [[ -f "$dest" ]] && ! cmp -s "$agent" "$dest" \
     && ! grep -qxF "$name $(cksum < "$dest")" "$AGENTS_SUMS" 2>/dev/null; then
    echo "  ! agents/$name: ~/.claude/agents/$name is not what an install put there (yours, or edited since): left alone"
    continue
  fi
  place "$agent" "$dest" || continue
  { grep -v "^$name " "$AGENTS_SUMS" 2>/dev/null; echo "$name $(cksum < "$dest")"; } > "$AGENTS_SUMS.next" \
    && mv -f "$AGENTS_SUMS.next" "$AGENTS_SUMS"
  echo "  ✓ agents/$name"
done

# ---- Settings (merge-safe) -------------------------------------------
TARGET=~/.claude/settings.json
SOURCE="$REPO/config/settings.json"

# Machine-local rules: ~/.claude/local-settings/*.json, the settings side of
# rules/local-*.md, for work tools a public repo cannot name. Only
# permissions.allow, .ask and .deny, and the autoMode lists environment, allow,
# soft_deny and hard_deny, are read (config/merge-fragment.jq), so a fragment can
# add rules but never change the mode, hooks or anything else; the guards still
# run first.
LOCAL_SETTINGS=~/.claude/local-settings
# The fragment set, taken before the merge reads it: one saved during this run is
# then missing from the record, so harness-update.sh merges it on its next run.
FRAG_SET=$(bash "$REPO/bin/harness-update.sh" --fragments-digest 2>/dev/null) || FRAG_SET=$'\n'
if compgen -G "$LOCAL_SETTINGS/*.json" >/dev/null && command -v jq &>/dev/null; then
  COMBINED=$(mktemp)
  cp "$SOURCE" "$COMBINED"
  for frag in "$LOCAL_SETTINGS"/*.json; do
    # jq blocks opening a FIFO; only a regular file (or a link to one) is read.
    [[ -f "$frag" ]] || { echo "  ⚠ local-settings/$(basename "$frag") skipped: not a regular file."; continue; }
    if why=$(jq --slurpfile f "$frag" -f "$REPO/config/merge-fragment.jq" "$COMBINED" 2>&1 >"$COMBINED.next"); then
      mv "$COMBINED.next" "$COMBINED"
      echo "  ✓ local-settings/$(basename "$frag") ($(jq -r '"\((.permissions.allow // []) + (.permissions.ask // []) + (.permissions.deny // []) | length) rules"
        + (if (.netAllowlist | type) == "array" then ", \(.netAllowlist | length) hosts" else "" end)
        + (([.autoMode | objects | [.environment, .allow, .soft_deny, .hard_deny] | map(arrays | length) | add] | add // 0)
           | if . > 0 then ", \(.) autoMode entries" else "" end)' "$frag"))"
    else
      rm -f "$COMBINED.next"
      # jq's own words, cut to the reason: "not a list of strings: autoMode.allow".
      why=$(printf '%s' "$why" | head -n 1 | sed -e 's/^jq: error (at [^)]*): //' -e 's/^jq: //')
      echo "  ⚠ local-settings/$(basename "$frag") skipped: ${why:-not JSON, or a permissions or autoMode list is not a list of strings}."
    fi
  done
  SOURCE="$COMBINED"
fi

# effortLevel shipped as xhigh until 2026-10-17. Until this marker exists the
# merge moves an installed xhigh to the shipped value. Every install writes it,
# so that happens once per machine and an xhigh chosen later is kept.
EFFORT_MARK=~/.claude/state/effort-high.migrated

if [[ ! -f "$TARGET" ]]; then
  place "$SOURCE" "$TARGET"
  echo "  ✓ settings.json (installed fresh)"
elif ! command -v jq &>/dev/null; then
  cp "$TARGET" "$TARGET.bak.$(date +%Y%m%d%H%M%S)"
  place "$SOURCE" "$TARGET"
  echo "  ⚠ settings.json (jq not found — overwrote; backup saved with timestamp)"
else
  # Merge: harness owns hooks + deny + the status line; existing user keys
  # (env, custom allow entries, unrelated top-level keys) are preserved.
  # Allow entries are unioned so projects / users can extend.
  BACKUP="$TARGET.bak.$(date +%Y%m%d%H%M%S)"
  cp "$TARGET" "$BACKUP"

  # The harness owns the hook entries IT installed. Anything else in the block —
  # an iTerm2 status hook, say — is carried across by merge-settings.jq. Say how
  # many, so a machine that loses one has a number to notice it by. Ownership is
  # by file name, so a user's own script in ~/.claude/hooks is foreign too.
  OWNED=$(cd "$REPO/hooks" && printf '%s\n' *.sh | jq -R . | jq -sc .)
  FOREIGN=$(jq --arg home "$HOME" --argjson owned "$OWNED" '[(.hooks // {})[] | .[]? | (.hooks // [])[]?
                 | (.command // "") as $c
                 | select([("~/.claude/hooks/", $home + "/.claude/hooks/") as $p | select($c | startswith($p))
                           | $c | ltrimstr($p) | split(" ")[0] | . as $n | any($owned[]; . == $n)] | any | not)] | length' \
            "$TARGET" 2>/dev/null || echo 0)
  if [[ "${FOREIGN:-0}" -gt 0 ]]; then
    echo "  ℹ $FOREIGN hook entr$([[ "$FOREIGN" == 1 ]] && echo y || echo ies) not installed by the harness — preserved."
  fi

  # permissions.defaultMode is harness-owned (see below), so an existing value
  # gets replaced rather than winning the merge. Say so before it happens.
  OLD_MODE=$(jq -r '.permissions.defaultMode // empty' "$TARGET" 2>/dev/null)
  NEW_MODE=$(jq -r '.permissions.defaultMode // empty' "$SOURCE" 2>/dev/null)
  if [[ -n "$OLD_MODE" && "$OLD_MODE" != "$NEW_MODE" ]]; then
    echo "  ⚠ permissions.defaultMode: \"$OLD_MODE\" → \"$NEW_MODE\" (harness-owned)."
    echo "     Keep your own with: jq '.permissions.defaultMode=\"$OLD_MODE\"' ~/.claude/settings.json"
  fi

  if [[ ! -f "$REPO/config/merge-settings.jq" ]]; then
    echo "  ✗ config/merge-settings.jq missing from $REPO — settings.json left untouched."
    echo "     Re-clone the repo, or copy settings.json into place by hand."
    exit 1
  fi

  EFFORT_WAS=""
  if [[ ! -f "$EFFORT_MARK" ]]; then
    EFFORT_WAS=xhigh
    if [[ "$(jq -r '.effortLevel // empty' "$TARGET" 2>/dev/null)" == "$EFFORT_WAS" ]]; then
      echo "  ✓ effortLevel: \"$EFFORT_WAS\" → \"$(jq -r '.effortLevel' "$SOURCE")\" (the old shipped default, moved once; set it again and later installs keep it)."
    fi
  fi

  RETIRED=$(jq -c . "$REPO/config/retired-rules.json" 2>/dev/null || echo '{}')
  # Only a message, so a failure here must not stop the install; a rule a
  # fragment lists is kept by the merge, so it is not named.
  jq -r --argjson r "$RETIRED" --slurpfile s "$SOURCE" '
      ([$r.permissions.deny, $r.permissions.ask, $r.permissions.allow] | map(. // []) | add) as $gone
      | ([$s[0].permissions.deny, $s[0].permissions.ask, $s[0].permissions.allow] | map(. // []) | add) as $kept
      | [(.permissions.deny // [])[], (.permissions.ask // [])[], (.permissions.allow // [])[]]
      | map(select(. as $x | any($gone[]; . == $x) and (any($kept[]; . == $x) | not))) | unique[]' "$TARGET" 2>/dev/null \
    | while IFS= read -r rule; do echo "  ✓ retired rule removed: $rule"; done \
    || echo "  ⚠ could not list retired rules; the merge below still removes them."

  # Beside the target, so the mv below is a rename on one filesystem, not a copy.
  TMP=$(mktemp "$TARGET.XXXXXX")
  if ! jq -s --arg home "$HOME" --argjson owned "$OWNED" --argjson retired "$RETIRED" --arg effort_was "$EFFORT_WAS" \
          -f "$REPO/config/merge-settings.jq" "$TARGET" "$SOURCE" > "$TMP"; then
    rm -f "$TMP"
    echo "  ✗ settings.json merge failed — left untouched (backup: $BACKUP)"
    exit 1
  fi
  mv "$TMP" "$TARGET"
  echo "  ✓ settings.json (merged; backup: $BACKUP)"
fi
touch "$EFFORT_MARK"
[[ -n "${COMBINED:-}" ]] && rm -f "$COMBINED"
# The set merged above: harness-update.sh runs this script again when it changes,
# so a fragment saved on a machine already on the newest tag is merged. A set
# that could not be read is no record, and the next run merges again.
if [[ "$FRAG_SET" == $'\n' ]]; then rm -f ~/.claude/state/local-settings.merged
else printf '%s' "$FRAG_SET" > ~/.claude/state/local-settings.merged; fi

# One backup per run and nothing removed them: 45 on one machine by 2026-10-16.
KEEP=${CCH_KEEP_BACKUPS:-10}
PRUNED=0
while IFS= read -r old; do
  [[ -n "$old" ]] || continue
  rm -f "$old" && PRUNED=$((PRUNED + 1))
done < <(ls -1 "$TARGET".bak.* 2>/dev/null | sort -r | tail -n +"$((KEEP + 1))")
[[ "$PRUNED" -gt 0 ]] && echo "  ✓ settings.json backups: $PRUNED old removed, newest $KEEP kept"

# ---- Sanity checks ----------------------------------------------------
echo ""
if command -v jq &>/dev/null; then
  echo "  ✓ jq installed"
else
  echo "  ✗ jq not installed — hooks require jq. Run: brew install jq (macOS), apt-get install jq or dnf install jq (Linux)"
fi

if command -v gh &>/dev/null && gh auth status &>/dev/null 2>&1; then
  echo "  ✓ gh CLI authenticated"
else
  echo "  ✗ gh CLI not set up — run: gh auth login"
fi

# ---- Self-test --------------------------------------------------------
# CCH_SKIP_SELFTEST exists so a test can run this installer. doctor.sh runs every
# suite in tests/, and one of those suites installs into a temp HOME to prove the
# install preserves local-*.md — without the guard that suite would re-enter the
# installer through doctor and recurse until something gave way.
# The smoke set covers every wired hook in seconds; the whole run took 18 to 84
# minutes on a machine where each process start costs ~90 ms, blocking install.
if [[ -z "${CCH_SKIP_SELFTEST:-}" && -x "$REPO/doctor.sh" ]]; then
  SET=--smoke; [[ "${1:-}" == "--full" ]] && SET=""
  echo ""
  echo "Running doctor.sh ${SET:-(every suite)} to verify hooks..."
  # In logs/, not $TMPDIR: macOS empties that on a reboot, the log with it.
  log=~/.claude/logs/install-doctor.log
  mkdir -p ~/.claude/logs
  if bash "$REPO/doctor.sh" $SET > "$log" 2>&1; then
    echo "  ✓ $(grep '^SUMMARY:' "$log")"
    [[ -n "$SET" ]] && echo "    the smoke set; every suite: bash $REPO/doctor.sh"
  elif ! grep -q '^SUMMARY:' "$log" || grep -q '^SUMMARY: KILLED' "$log"; then
    echo "  ✗ doctor.sh was stopped before it finished, so this is not a test result. See $log"
  else
    echo "  ✗ $(grep '^SUMMARY:' "$log"). See $log"
    grep -E '^(FAILED|KILLED|TIMEOUT):' "$log" | sed 's/^/    /'
  fi
fi

echo ""
bash "$REPO/tools/pickup-report.sh" --prune "$PREV_COMMIT" "$REPO" || true

# ---- Installed version ------------------------------------------------
# Written last, so an install that stops early leaves the old commit and the
# next one reports and prunes from it again. A plain tag only when the clone
# sits exactly on one, clean; session-start nudges about a newer release only
# then. harness-update.sh reads version=, commit= and origin=; repo= only when
# there is no origin=.
VER=$(git -C "$REPO" describe --tags --match 'v[0-9]*' --always --dirty 2>/dev/null || echo unknown)
ORIGIN=$(git -C "$REPO" remote get-url origin 2>/dev/null || true)
{
  echo "version=$VER"
  echo "commit=$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo unknown)"
  echo "repo=$REPO"
  if [[ -n "$ORIGIN" ]]; then echo "origin=$ORIGIN"; fi
  echo "installed=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > ~/.claude/harness.version
echo "  ✓ harness.version ($VER)"
echo ""
echo "Done. Open Claude Code and run /hooks to verify."
echo "Audit log:   ~/.claude/logs/audit.log"
echo "Transcripts: ~/.claude/transcripts/"
# The disk stamp and its notification come from a run of harness-update.sh; only a
# schedule makes that daily. Local check, never fails the install.
if ! bash ~/.claude/harness-update.sh --scheduled >/dev/null 2>&1; then
  echo "No daily update is scheduled: ~/.claude/harness-update.sh --schedule installs releases and keeps the disk stamp current."
fi
