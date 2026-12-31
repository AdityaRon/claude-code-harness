#!/usr/bin/env bash
# Moves this machine to the newest harness release: fetches tags into its own
# clone, checks the tag out detached, runs doctor.sh, installs on green.
#   harness-update.sh [--repo DIR] [--check] [--full] [--with-cli | --no-cli]
#   harness-update.sh --schedule | --unschedule   01:17, 07:17, 13:17, 19:17 local
#   harness-update.sh --newer A B                 exit 0 when tag A is newer
#   harness-update.sh --scheduled                 exit 0 when a schedule is installed
#   harness-update.sh --fragments-digest          local-settings/*.json as install.sh records them
#   harness-update.sh --reload-agent LABEL PLIST  bootout, then bootstrap once launchd lets go (install.sh)
# --with-cli first upgrades a Homebrew-cask Claude Code, on later runs too, until
# --no-cli. Uses --repo DIR, else $HARNESS_UPDATE_CLONE or ~/.claude/harness-src.
# --full gates the install on every doctor suite, not the smoke set.
# Refuses local changes or commits; never resets or replaces work the tag lacks.
# First, disk use once a day (disk-space.py stamp) and closed weeks' spend (spend-report.py --snapshot).
set -uo pipefail
# launchd and cron start with a PATH that has no Homebrew; appended, so a
# caller's own PATH still wins.
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin"

VERSION_FILE="$HOME/.claude/harness.version"
LATEST_FILE="$HOME/.claude/state/harness-latest"
UPGRADED="$HOME/.claude/state/cli-upgraded"
FRAG_MARK="$HOME/.claude/state/local-settings.merged"
LOG="$HOME/.claude/logs/harness-update.log"
CONF="$HOME/.claude/harness-update.conf"
LABEL=com.claude-code-harness.update
RE='^v[0-9]+\.[0-9]+\.[0-9]+$'
# Last resort when harness.version records no origin= and repo= is unreadable:
# this project's repo, which is not a fork's. HARNESS_UPDATE_URL overrides it.
DEFAULT_URL=${HARNESS_UPDATE_URL:-https://github.com/AdityaRon/claude-code-harness.git}
# Local time, minute 17: a tag is installed within six hours.
HOURS="1 7 13 19"

usage() { sed -n '2,13s/^# \{0,1\}//p' "$0"; exit 2; }
say() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
# Load a launchd agent fresh. bootout returns before launchd has removed the old
# service, and a bootstrap meanwhile fails (37, "Operation already in progress",
# or 5) and leaves no agent (2026-12-20). So each of 3 tries waits for launchctl
# print to stop listing it (CCH_LC_POLLS reads 0.2 s apart; 50 is 10 s), then
# bootstraps; loaded when bootstrap returns 0. install.sh calls it through
# --reload-agent; --schedule and monitor_check call it here.
LC_ERR=""
lc_reload() {  # LAUNCHCTL LABEL PLIST
  local lc=$1 svc i n
  svc="gui/$(id -u)/$2"
  "$lc" bootout "$svc" >/dev/null 2>&1 || true
  for i in 1 2 3; do
    for ((n = 0; n < ${CCH_LC_POLLS:-50}; n++)); do
      "$lc" print "$svc" >/dev/null 2>&1 || break
      sleep 0.2
    done
    LC_ERR=$("$lc" bootstrap "gui/$(id -u)" "$3" 2>&1) && return 0
    [[ $i == 3 ]] || sleep 1
  done
  LC_ERR=${LC_ERR%%$'\n'*}
  return 1
}

# The memory monitor's agent (install.sh writes and loads it), reloaded when launchd
# has lost it: an install that could not load it, or anything since that unloaded
# it, was otherwise fixed only by the next release's install (2026-12-20: 4.5 h
# without it). Its plist, without the opt-out marker, says it should run. Only for
# this user's own HOME, or through the CCH_LAUNCHCTL seam. A failed reload notifies
# on each update run until one works.
own_home() {
  local u h=""
  u=$(id -un 2>/dev/null) && [[ "$u" =~ ^[A-Za-z0-9._-]+$ ]] && eval "h=~$u"
  [[ -n "$h" && "$HOME" == "$h" ]]
}
monitor_check() {
  local label=com.claude-code-harness.mem-monitor lc=${CCH_LAUNCHCTL:-launchctl}
  local plist="$HOME/Library/LaunchAgents/com.claude-code-harness.mem-monitor.plist"
  [[ "${CCH_OS:-$(uname -s)}" == Darwin && -e "$plist" && ! -e "$HOME/.claude/state/mem-monitor.off" ]] || return 0
  [[ -n "${CCH_LAUNCHCTL:-}" ]] || own_home || return 0
  "$lc" print "gui/$(id -u)/$label" >/dev/null 2>&1 && return 0
  if lc_reload "$lc" "$label" "$plist"; then
    say "mem-monitor: launchd did not list it; reloaded"
  else
    notify_desktop "mem-monitor: launchd does not list it, and a reload failed ($LC_ERR). Log: $LOG"
  fi
}
# doctor's SUMMARY line and the suites it names, on one line, then where its log is.
doctor_says() {
  local s
  s=$(awk '/^(SUMMARY|FAILED|KILLED|TIMEOUT):/ { printf "%s%s", (n++ ? "; " : ""), $0 }' "$1" 2>/dev/null)
  echo "${s:-no SUMMARY line}; log: $1"
}
# doctor.sh on the tag checked out, its output in $DOC. A Mac that sleeps partway
# fails the suites that time things: v1.4.73 failed 4 installs that way, each on
# other suites, and passed awake (2026-12-24). So caffeinate holds off idle sleep;
# a closed lid still sleeps, and kern.sleeptime, the last time this Mac slept,
# short wakes included, then changes. Neither off a Mac, where a caffeinate can
# be another program (Debian's caffeine) that would fail every run.
# 0 green, 1 red, 2 red and the Mac slept during the run.
on_mac() { [[ "${CCH_OS:-$(uname -s)}" == Darwin ]]; }
last_sleep() {   # "{ sec = N": the rest is usec and a date in the local time zone
  local s=""
  on_mac && s=$(sysctl -n kern.sleeptime 2>/dev/null)
  echo "${s%%,*}"
}
run_doctor() {
  local before awake=""
  before=$(last_sleep)
  on_mac && command -v caffeinate >/dev/null 2>&1 && awake="caffeinate -i"
  # shellcheck disable=SC2086  # both are flags or nothing
  $awake bash "$REPO/doctor.sh" $SET > "$DOC" 2>&1 && return 0
  [[ "$(last_sleep)" == "$before" ]] || return 2
  return 1
}
slots() {   # 01:17, 07:17, 13:17 and 19:17
  local h s=""
  for h in $HOURS; do s="$s, $(printf '%02d:17' "$h")"; done
  s=${s#, }; echo "${s%, *} and ${s##*, }"
}
with_cli() {   # with_cli [kept]: a clause for the schedule messages
  [[ "$CLI" == 1 ]] || return 0
  if [[ "${1:-}" == kept ]]; then echo "; the CLI upgrade stays on for runs by hand (--no-cli turns it off)"
  else echo ", with the CLI upgrade"; fi
}

# newer A B: is release tag A newer than B? 2 when either is not a release tag.
newer() {
  [[ "$1" =~ $RE && "$2" =~ $RE ]] || return 2
  local a b i
  IFS=. read -r -a a <<< "${1#v}"; IFS=. read -r -a b <<< "${2#v}"
  for i in 0 1 2; do
    (( ${a[$i]} > ${b[$i]} )) && return 0
    (( ${a[$i]} < ${b[$i]} )) && return 1
  done
  return 1
}

latest_tag() {   # newest release tag the clone knows
  git -C "$1" tag -l 'v*' | grep -E "$RE" | sed 's/^v//' | sort -t. -k1,1n -k2,2n -k3,3n | tail -1 | sed 's/^/v/'
}

recorded() { sed -n "s/^$1=//p" "$VERSION_FILE" 2>/dev/null | head -1; }

# Not the clone install.sh ran from: macOS denies launchd jobs ~/Desktop,
# ~/Documents, ~/Downloads and iCloud Drive, and that clone is someone's work.
find_repo() {
  if [[ -z "$REPO" ]]; then
    OWN=1; REPO=${HARNESS_UPDATE_CLONE:-$HOME/.claude/harness-src}
    [[ -e "$REPO" ]] || make_clone
  fi
  [[ -f "$REPO/install.sh" ]] || { say "no install.sh in $REPO; pass --repo DIR"; exit 1; }
  git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1 || { say "$REPO is not a git clone"; exit 1; }
}

make_clone() {
  local url from dev
  url=$(recorded origin); from="origin= in $VERSION_FILE"
  dev=$(recorded repo)
  if [[ -z "$url" && -n "$dev" ]]; then
    url=$(git -C "$dev" remote get-url origin 2>/dev/null); from="the origin of $dev"
  fi
  [[ -n "$url" ]] || { url=$DEFAULT_URL; from="the default: no origin recorded or readable; a fork sets HARNESS_UPDATE_URL or passes --repo"; }
  say "cloning $url into $REPO ($from)"
  mkdir -p "$(dirname "$REPO")"
  git clone --quiet "$url" "$REPO" 2>>"$LOG" || { say "git clone of $url failed (see $LOG)"; exit 1; }
}

installed_version() { recorded version; }

# Each regular local-settings/*.json by name, size and checksum, in C order: the
# set install.sh merged, which it records in FRAG_MARK by calling this. Not
# mtimes: Claude Code rewrites settings.json itself. A FIFO is never opened.
fragments_digest() {
  local f
  for f in "$HOME"/.claude/local-settings/*.json; do
    [[ -f "$f" ]] && printf '%s %s\n' "${f##*/}" "$(cksum < "$f")"
  done | LC_ALL=C sort
}

# Only install.sh merges local-settings, so on a machine already on the newest
# tag a fragment saved since then waited for the next release (2026-12-19). Run
# it again, from the commit installed as it was installed and nothing else.
fragments_remerge() {
  [[ "$(fragments_digest)" != "$(cat "$FRAG_MARK" 2>/dev/null)" ]] || return 0
  if [[ "$CHECK" == 1 ]]; then
    say "local-settings changed since the last install; run $0 to merge it"; return 0
  fi
  local want
  want=$(recorded commit)
  [[ "$want" =~ ^[0-9a-f]{7,40}$ ]] || want="$INSTALLED"
  want=$(git -C "$REPO" rev-parse -q --verify "$want^{commit}" 2>/dev/null)
  if [[ "$INSTALLED" == *-dirty || -z "$want" || "$(git -C "$REPO" rev-parse HEAD 2>/dev/null)" != "$want" \
        || -n "$(git -C "$REPO" status --porcelain --untracked-files=no)" ]]; then
    say "local-settings changed since the last install, but $REPO is not on the commit installed, unchanged; merge it with bash install.sh from that checkout"
    return 0
  fi
  say "local-settings changed since the last install; running install.sh from $INSTALLED to merge it"
  if CCH_SKIP_SELFTEST=1 bash "$REPO/install.sh"; then say "merged local-settings ($INSTALLED)"
  else say "install.sh failed; local-settings not merged, retried next run"; fi
}

# The harness is current, but a skills fetch that failed when it installed left
# ~/.claude/skills behind its pin: retried here, from the installed pin.
skills_retry() {
  [[ "$CHECK" == 1 || ! -f "$HOME/.claude/skills.pin" || ! -f "$HOME/.claude/skills-sync.sh" ]] && return 0
  local out
  if out=$(bash "$HOME/.claude/skills-sync.sh" --if-behind 2>&1); then
    [[ -n "$out" ]] && say "skills retry: $(printf '%s\n' "$out" | head -1 | sed 's/^ *//')"
  else
    say "skills: still behind the pin; the next run retries: $(printf '%s\n' "$out" | grep -m1 '⚠')"
  fi
  [[ -n "$out" ]] && printf '%s\n' "$out"
  return 0
}

# Before the harness, so a release that needs a newer CLI finds it. Never
# fails the run. CLAUDE_CLI_BIN is a testing seam, as in upstream-check.sh.
cli_update() {
  local bin real cask before after hosts
  bin=${CLAUDE_CLI_BIN:-$(command -v claude 2>/dev/null)}
  [[ -n "$bin" && -x "$bin" ]] || { say "claude: not on PATH; nothing to upgrade"; return 0; }
  real=$(readlink -f "$bin" 2>/dev/null || echo "$bin")
  case "$real" in
    */Caskroom/*/*) cask=${real#*/Caskroom/}; cask=${cask%%/*} ;;
    */node_modules/@anthropic-ai/claude-code/*)
      say "claude: npm install at $real; not touched (npm i -g @anthropic-ai/claude-code updates it)"; return 0 ;;
    */.local/share/claude/versions/*) say "claude: native install at $real; Claude Code updates itself"; return 0 ;;
    *) say "claude: unrecognised install at $real; not touched"; return 0 ;;
  esac
  command -v brew >/dev/null || { say "claude: Homebrew cask $cask, but no brew on PATH; not touched"; return 0; }
  before=$("$bin" --version 2>/dev/null | cut -d' ' -f1)
  if [[ "$CHECK" == 1 ]]; then
    say "claude: Homebrew cask $cask ($before) at $real; a run without --check upgrades it"; return 0
  fi
  say "claude: Homebrew cask $cask ($before) at $real; running brew upgrade"
  # brew deletes the old version's directory; a process running from it goes on
  # from memory, and a background session host loses ~/Desktop, ~/Documents and
  # ~/Downloads when tccd next restarts (docs/known-limitations.md). Named here
  # and in $UPGRADED, which session-start reads, so the next failure is explained.
  hosts=$(ps -axo pid=,comm= 2>/dev/null | awk -v b="$real" '$2 == b { print $1 }' | tr '\n' ' '); hosts=${hosts% }
  [[ -n "$hosts" ]] && say "claude: running from $real: pids $hosts; after the upgrade each runs on a deleted binary, and a background session host loses ~/Desktop, ~/Documents and ~/Downloads when tccd next restarts; save work and restart them"
  if HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_INSTALL_CLEANUP=1 brew update --quiet >>"$LOG" 2>&1 \
     && HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_INSTALL_CLEANUP=1 brew upgrade --cask "$cask" >>"$LOG" 2>&1; then
    after=$("$bin" --version 2>/dev/null | cut -d' ' -f1)
    if [[ "$after" == "$before" ]]; then say "claude: $cask up to date ($after)"
    else
      say "claude: $cask $before -> $after"
      mkdir -p "$(dirname "$UPGRADED")" \
        && printf '%s %s -> %s at %s; pids running the old binary: %s\n' "$cask" "$before" "$after" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${hosts:-none}" > "$UPGRADED"
    fi
  else
    # brew's lock, held by a session's own upgrade, lands here too; the next slot retries.
    say "claude: brew update or upgrade --cask $cask failed (see $LOG); the harness update continues"
  fi
}

# Once a day, and again when the installed tool is newer than the stamp, what the
# job folders and the Bazel output root hold, for session-start's warning. First
# in update(), so a run that stops at "up to date" or a failed fetch measures
# too; after an install again with "force", since cp -p can date the new tool
# before today's stamp. Never fails the run. Only a stamp written here is
# checked for notifications; a skipped or failed one posts nothing.
disk_stamp() {
  local tool="$HOME/.claude/disk-space.py" stamp="$HOME/.claude/state/disk-usage" out
  [[ -f "$tool" ]] || return 0
  [[ "${1:-}" != force && "$(sed -n 's/^date=//p' "$stamp" 2>/dev/null)" == "$(date +%Y-%m-%d)" && ! "$tool" -nt "$stamp" ]] && return 0
  if out=$(python3 "$tool" stamp --out "$stamp" 2>&1); then say "$out"; disk_notify
  else say "disk-space: ${out:-no stamp written}"; fi
  return 0
}

# Each run, beside disk_stamp: the last two closed weeks' spend totals that
# ~/.claude/state/spend-weeks lacks, for harness-checkup's week-over-week lines, and any
# saved week whose unpriced models have a price now. spend-report.py returns at once,
# reading no transcript, when there is neither; the first run reads two weeks of them. Never fails the run.
spend_weeks() {
  local tool="$HOME/.claude/spend-report.py" out
  [[ -f "$tool" ]] || return 0
  local l
  if out=$(python3 "$tool" --snapshot "$HOME/.claude/state/spend-weeks" 2>&1); then
    [[ -z "$out" ]] || while IFS= read -r l; do say "$l"; done <<< "$out"
  else
    while IFS= read -r l; do
      if [[ "$l" == spend-report:* ]]; then say "$l"; else say "spend-report: $l"; fi
    done <<< "${out:-no week written}"
  fi
  return 0
}

# Desktop notification, as hooks/notify.sh: osascript with the text as arguments,
# else notify-send. CLAUDE_NOTIFY_DRY_RUN prints it instead (test seam).
notify_desktop() {
  local title="Claude Code harness"
  say "$1"
  if [[ -n "${CLAUDE_NOTIFY_DRY_RUN:-}" ]]; then printf '%s\n%s\n' "$title" "$1"
  elif command -v osascript >/dev/null 2>&1; then
    osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
      -e 'end run' "$title" "$1" 2>/dev/null
  elif command -v notify-send >/dev/null 2>&1; then notify-send -- "$title" "$1" 2>/dev/null
  else return 1   # nothing to show it with
  fi
}

# Called only after a stamp this run wrote: one notification per condition whose
# flag in state/disk-notified goes 0 to 1 (jobs and bazel past their limits, any
# idle transcripts). The launchd job gets no settings.json env, so the limits
# are read from it here, then the process env, then the defaults.
disk_notify() {
  local stamp="$HOME/.claude/state/disk-usage" flags="$HOME/.claude/state/disk-notified"
  local k v jobs=0 bazel=0 idn=0 idb=0 jl bl sj="" sb="" new f_jobs=0 f_bazel=0 f_idle=0 n_jobs=0 n_bazel=0 n_idle=0
  [[ -f "$stamp" ]] || return 0
  while IFS='=' read -r k v || [[ -n "$k" ]]; do
    case "$k" in
      transcripts_idle)  # COUNT BYTES DAYS
        [[ "$v" =~ ^([0-9]{1,6})\ ([0-9]{1,15})\ ([0-9]{1,4})$ ]] && idn=$((10#${BASH_REMATCH[1]})) idb=$((10#${BASH_REMATCH[2]})) ;;
      jobs_bytes) [[ "$v" =~ ^[0-9]{1,15}$ ]] && jobs=$((10#$v)) ;;
      bazel_bytes) [[ "$v" =~ ^[0-9]{1,15}$ ]] && bazel=$((10#$v)) ;;
    esac
  done < "$stamp"
  if command -v jq >/dev/null 2>&1 && [[ -f "$HOME/.claude/settings.json" ]]; then
    { IFS='|' read -r sj sb; } < <(jq -r '(.env // {}) | [(.CLAUDE_DISK_WARN_JOBS_GB // "" | tostring), (.CLAUDE_DISK_WARN_BAZEL_GB // "" | tostring)] | join("|")' \
      "$HOME/.claude/settings.json" 2>/dev/null) || true
  fi
  jl=${sj:-${CLAUDE_DISK_WARN_JOBS_GB:-50}} bl=${sb:-${CLAUDE_DISK_WARN_BAZEL_GB:-100}}
  [[ "$jl" =~ ^[0-9]{1,6}$ ]] || jl=50
  [[ "$bl" =~ ^[0-9]{1,6}$ ]] || bl=100
  jl=$((10#$jl)) bl=$((10#$bl))
  (( jobs > jl * 1000000000 )) && n_jobs=1
  (( bazel > bl * 1000000000 )) && n_bazel=1
  (( idn > 0 )) && n_idle=1
  if [[ -f "$flags" ]]; then
    while IFS='=' read -r k v || [[ -n "$k" ]]; do
      [[ "$v" == 1 ]] || continue
      case "$k" in jobs) f_jobs=1 ;; bazel) f_bazel=1 ;; idle) f_idle=1 ;; esac
    done < "$flags"
  fi
  gb() { local t=$(( ($1 + 50000000) / 100000000 )); printf '%d.%d GB' $((t / 10)) $((t % 10)); }
  (( n_jobs && ! f_jobs )) && notify_desktop "Job folders in ~/.claude/jobs hold $(gb "$jobs") (past $jl GB): python3 ~/.claude/disk-space.py report"
  (( n_bazel && ! f_bazel )) && notify_desktop "The Bazel output root holds $(gb "$bazel") (past $bl GB): python3 ~/.claude/disk-space.py bazel"
  if (( idn == 1 )); then k="1 idle session transcript holds"; else k="$idn idle session transcripts hold"; fi
  (( n_idle && ! f_idle )) && notify_desktop "$k $(gb "$idb"): python3 ~/.claude/disk-space.py transcripts"
  new=$(printf 'jobs=%s\nbazel=%s\nidle=%s' "$n_jobs" "$n_bazel" "$n_idle")
  if [[ ! -f "$flags" || "$(< "$flags")" != "$new" ]]; then
    printf '%s\n' "$new" > "$flags.tmp" 2>/dev/null && mv "$flags.tmp" "$flags" 2>/dev/null
  fi
  return 0
}

update() {
  disk_stamp
  spend_weeks
  [[ "$CHECK" == 1 ]] || monitor_check
  if [[ "$CLI" == 1 ]]; then cli_update; fi
  find_repo
  if ! git -C "$REPO" fetch --tags --quiet origin 2>>"$LOG"; then
    say "fetch from origin failed (see $LOG)"; exit 1
  fi
  LATEST=$(latest_tag "$REPO")
  [[ -n "$LATEST" ]] || { say "origin has no release tags yet"; exit 0; }
  mkdir -p "$(dirname "$LATEST_FILE")" && printf '%s %s\n' "$LATEST" "$(date -u +%Y-%m-%d)" > "$LATEST_FILE"
  INSTALLED=$(installed_version)
  if [[ "$INSTALLED" =~ $RE ]] && ! newer "$LATEST" "$INSTALLED"; then
    say "up to date: $INSTALLED"; fragments_remerge; skills_retry; exit 0
  fi
  # An install past the tag (v1.0.0-11-gabc1234) already holds LATEST. One from
  # another clone may hold what LATEST lacks: unpushed or unmerged commits, or
  # uncommitted changes. Neither is replaced.
  INSTALLED_COMMIT=$(recorded commit)
  [[ -n "$INSTALLED_COMMIT" ]] || INSTALLED_COMMIT=$(sed -nE 's/^v[0-9.]+-[0-9]+-g([0-9a-f]+)(-dirty)?$/\1/p' <<< "$INSTALLED")
  [[ "$INSTALLED_COMMIT" =~ ^[0-9a-f]{7,40}$ ]] || INSTALLED_COMMIT=""   # install.sh may write "unknown"
  SHORT=${INSTALLED_COMMIT:0:12}
  if [[ -n "$INSTALLED_COMMIT" ]]; then
    if ! git -C "$REPO" cat-file -e "$INSTALLED_COMMIT^{commit}" 2>/dev/null; then
      say "installed from $SHORT, which origin does not have; not changing it"; exit 0
    fi
    if git -C "$REPO" merge-base --is-ancestor "$LATEST" "$INSTALLED_COMMIT" 2>/dev/null; then
      say "up to date: $INSTALLED already includes $LATEST"; fragments_remerge; skills_retry; exit 0
    fi
    if ! git -C "$REPO" merge-base --is-ancestor "$INSTALLED_COMMIT" "$LATEST" 2>/dev/null; then
      say "installed from $SHORT, which $LATEST does not include; not changing it"; exit 0
    fi
  fi
  if [[ "$INSTALLED" == *-dirty ]]; then
    say "installed from ${SHORT:-$INSTALLED} with uncommitted changes; not changing it"; exit 0
  fi
  if [[ "$CHECK" == 1 ]]; then
    say "$LATEST is available (installed: ${INSTALLED:-none}); run $0 to install it"; exit 0
  fi
  if [[ -n "$(git -C "$REPO" status --porcelain --untracked-files=no)" ]]; then
    say "refusing: $REPO has uncommitted changes; commit or stash them first"; exit 1
  fi
  # Commits origin lacks, not commits LATEST lacks: a fresh clone sits on the
  # default branch, usually past the newest tag.
  if [[ -n "$(git -C "$REPO" rev-list -n1 HEAD --not --remotes=origin --tags)" ]]; then
    say "refusing: $REPO has commits origin does not ($(git -C "$REPO" rev-parse --short HEAD)); check the tag out yourself"; exit 1
  fi
  PREV=$(git -C "$REPO" symbolic-ref --short -q HEAD || git -C "$REPO" rev-parse HEAD)
  if [[ "$(git -C "$REPO" rev-parse HEAD)" != "$(git -C "$REPO" rev-parse "$LATEST^{commit}")" ]]; then
    git -C "$REPO" checkout --quiet --detach "$LATEST" || { say "checkout of $LATEST failed"; exit 1; }
  fi
  # The smoke set, as install.sh runs: CI runs every suite on the tag before it
  # is cut, and every suite took 3 h 14 min on a machine where a process start
  # costs ~90 ms. The log is kept in logs/, not $TMPDIR, which a reboot empties.
  say "checked out $LATEST (was $PREV); running doctor.sh ${SET:-(every suite)}"
  DOC="$HOME/.claude/logs/harness-update-doctor.log"
  local rc
  run_doctor; rc=$?
  if [[ $rc == 2 ]]; then
    say "doctor.sh failed on $LATEST, but this Mac slept during the run; running it once more: $(doctor_says "$DOC")"
    run_doctor; rc=$?
  fi
  if [[ $rc != 0 ]]; then
    git -C "$REPO" checkout --quiet "$PREV" 2>/dev/null
    if [[ $rc == 2 ]]; then   # says nothing about the tag: no refusal, no notification
      say "this Mac slept during both doctor.sh runs on $LATEST; back on $PREV, nothing installed, the next update retries it: $(doctor_says "$DOC")"
      exit 1
    fi
    say "doctor.sh failed on $LATEST; back on $PREV, nothing installed: $(doctor_says "$DOC")"
    # A refusal left in the log only kept a machine two releases behind unseen
    # (2026-12-01). Once a tag, recorded only when shown: each run retries it.
    if [[ "$(cat "$HOME/.claude/state/update-refused" 2>/dev/null)" != "$LATEST" ]] \
       && notify_desktop "$LATEST was not installed: doctor.sh failed on it (log: $DOC). The next update retries it."; then
      mkdir -p "$HOME/.claude/state" && printf '%s\n' "$LATEST" > "$HOME/.claude/state/update-refused"
    fi
    exit 1
  fi
  say "$(doctor_says "$DOC")"
  if ! CCH_SKIP_SELFTEST=1 bash "$REPO/install.sh"; then
    say "install.sh failed on $LATEST; the clone stays at $LATEST, ~/.claude may hold a mix"; exit 1
  fi
  if [[ "$OWN" == 1 ]]; then say "installed $LATEST (was ${INSTALLED:-none}) from $REPO"
  else say "installed $LATEST (was ${INSTALLED:-none}); to work on the clone again: git -C $REPO checkout $PREV"; fi
  rm -f "$HOME/.claude/state/update-refused"   # a later refusal of any tag is news again
  disk_stamp force   # cp -p can date the new tool before today's stamp
}

scheduler() {
  if [[ -n "${HARNESS_SCHEDULER:-}" ]]; then echo "$HARNESS_SCHEDULER"
  elif [[ "$(uname -s)" == Darwin ]]; then echo launchd
  elif command -v systemctl >/dev/null && systemctl --user show-environment >/dev/null 2>&1; then echo systemd
  else echo cron; fi
}

schedule() {
  local target="$HOME/.claude/harness-update.sh" plist unit h cal="" hh="" h2=""
  [[ -x "$target" ]] || { say "no $target: run bash install.sh first"; exit 1; }
  mkdir -p "$(dirname "$LOG")"
  for h in $HOURS; do
    cal="$cal<dict><key>Hour</key><integer>$h</integer><key>Minute</key><integer>17</integer></dict>"
    hh="$hh,$h"; h2="$h2,$(printf '%02d' "$h")"
  done
  hh=${hh#,} h2=${h2#,}
  # The job runs with no arguments, so a reinstall keeps --with-cli: it is in $CONF.
  case "$(scheduler)" in
    launchd)
      plist="$HOME/Library/LaunchAgents/$LABEL.plist"
      mkdir -p "$(dirname "$plist")"
      cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$target</string></array>
  <key>StartCalendarInterval</key><array>$cal</array>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF
      lc_reload "${CCH_LAUNCHCTL:-launchctl}" "$LABEL" "$plist" || { say "launchctl bootstrap failed ($LC_ERR); agent file is $plist"; exit 1; }
      say "scheduled at $(slots) local$(with_cli) via launchd ($plist); log: $LOG" ;;
    systemd)
      unit="$HOME/.config/systemd/user"; mkdir -p "$unit"
      printf '[Unit]\nDescription=Claude Code harness update\n[Service]\nType=oneshot\nExecStart=/bin/bash %s\nStandardOutput=append:%s\nStandardError=append:%s\n' \
        "$target" "$LOG" "$LOG" > "$unit/$LABEL.service"
      printf '[Unit]\nDescription=Claude Code harness update, four times a day\n[Timer]\nOnCalendar=*-*-* %s:17:00\nPersistent=true\n[Install]\nWantedBy=timers.target\n' \
        "$h2" > "$unit/$LABEL.timer"
      systemctl --user daemon-reload && systemctl --user enable --now "$LABEL.timer" || { say "systemctl failed"; exit 1; }
      say "scheduled at $(slots) local$(with_cli) via a systemd user timer; log: $LOG" ;;
    cron)
      { crontab -l 2>/dev/null | grep -vF "# $LABEL"; echo "17 $hh * * * /bin/bash $target >> $LOG 2>&1 # $LABEL"; } | crontab - \
        || { say "crontab failed"; exit 1; }
      say "scheduled at $(slots) local$(with_cli) via crontab; log: $LOG" ;;
  esac
}

# Is this scheduler's entry there? Local files and the crontab only, no network.
scheduled() {
  case "$(scheduler)" in
    launchd) [[ -f "$HOME/Library/LaunchAgents/$LABEL.plist" ]] ;;
    systemd) [[ -f "$HOME/.config/systemd/user/$LABEL.timer" ]] ;;
    cron) crontab -l 2>/dev/null | grep -qF "# $LABEL" ;;
  esac
}

unschedule() {
  case "$(scheduler)" in
    launchd)
      launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1
      rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"; say "launchd agent removed$(with_cli kept)" ;;
    systemd)
      systemctl --user disable --now "$LABEL.timer" >/dev/null 2>&1
      rm -f "$HOME/.config/systemd/user/$LABEL.service" "$HOME/.config/systemd/user/$LABEL.timer"
      systemctl --user daemon-reload >/dev/null 2>&1; say "systemd timer removed$(with_cli kept)" ;;
    cron)
      crontab -l 2>/dev/null | grep -vF "# $LABEL" | crontab - ; say "crontab line removed$(with_cli kept)" ;;
  esac
}

REPO="" OWN=0 CHECK=0 MODE=update CLI="" SET=--smoke
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="$2"; shift 2 ;;
    --check) CHECK=1; shift ;;
    --full) SET=""; shift ;;
    --with-cli) CLI=1; shift ;;
    --no-cli) CLI=0; shift ;;
    --schedule) MODE=schedule; shift ;;
    --unschedule) MODE=unschedule; shift ;;
    --scheduled) scheduled; exit $? ;;
    --newer) newer "${2:-}" "${3:-}"; exit $? ;;
    --fragments-digest) fragments_digest; exit 0 ;;
    --reload-agent) lc_reload "${CCH_LAUNCHCTL:-launchctl}" "${2:?label}" "${3:?plist}" && exit 0
                    echo "$LC_ERR"; exit 1 ;;
    -h|--help) usage ;;
    *) echo "unknown option: $1" >&2; usage ;;
  esac
done
mkdir -p "$(dirname "$LOG")"
if [[ -n "$CLI" ]]; then
  printf 'with_cli=%s\n' "$CLI" > "$CONF"
else
  CLI=$(sed -n 's/^with_cli=//p' "$CONF" 2>/dev/null | tail -1)
fi
case "$MODE" in
  update) update ;;
  schedule) schedule ;;
  unschedule) unschedule ;;
esac
