#!/usr/bin/env bash
# Injects current git state as context at session start.
# Stdout from SessionStart hooks is added directly to Claude's context window —
# no prompt needed. Claude starts every session already knowing where it is.
#
# On source=resume, also diffs against the snapshot written by
# session-snapshot.sh at the prior session's Stop: if the files the prior
# session edited no longer match their recorded hashes, surface that drift so
# Claude re-verifies before trusting the transcript's narrative.
if [[ "$0" == */* ]]; then source "${0%/*}/lib.sh"; else source ./lib.sh; fi   # dirname "$0", with no process

read_input
# One jq for the four fields, where jq_get would start one each. @sh quotes
# every value for the eval; with no jq, or input that is not an object, all stay empty.
SOURCE="" SESSION_ID="" LAUNCH_DIR="" TITLE=""
if command -v jq &>/dev/null; then
  eval "$(printf '%s\n' "$INPUT" | jq -r '@sh "SOURCE=\(.source // "") SESSION_ID=\(.session_id // "") LAUNCH_DIR=\(.cwd // "") TITLE=\(.session_title // "")"' 2>/dev/null)"
fi

# zsh's NOMATCH and EQUALS abort bash-shaped commands. $CLAUDE_ENV_FILE is sourced
# before each Bash call only, so interactive shells keep their options. `if`, not
# `&&`: status 0 under bash. Outside the budget, so no start skips it.
ZSH_OPTS='if [ -n "${ZSH_VERSION:-}" ]; then setopt no_nomatch no_equals; fi'
if [[ -n "${CLAUDE_ENV_FILE:-}" && "${CLAUDE_ZSH_OPTS:-on}" != off ]]; then
  _have=""
  if [[ -f "$CLAUDE_ENV_FILE" ]]; then
    while IFS= read -r _l || [[ -n "$_l" ]]; do [[ "$_l" == "$ZSH_OPTS" ]] && { _have=1; break; }; done < "$CLAUDE_ENV_FILE"
  fi
  [[ -n "$_have" ]] || printf '%s\n' "$ZSH_OPTS" >> "$CLAUDE_ENV_FILE" 2>/dev/null || true
  unset _have _l
fi

# --- time budget -------------------------------------------------------------
# Every section below is context or housekeeping the session can start without.
# One that would start past the budget (bash's whole-second SECONDS: 3.2 has no
# finer clock, so 3 means between two and three seconds) is skipped and named on
# one line at exit. A section already running is not stopped, so the hook can
# overrun by one; settings.json's 30 s timeout is the hard stop (Claude Code's
# own default is 10 minutes). A section skipped for time claims and stamps
# nothing, so the nudge it would have shown waits for the next start that
# reaches it: on a loaded machine a resume storm defers the nudge, not loses it.
BUDGET=${CLAUDE_SESSION_START_BUDGET:-3} SECONDS=0
SKIPPED=""
in_budget() { (( SECONDS < BUDGET )) && return 0; SKIPPED="$SKIPPED $1"; return 1; }

# Output is buffered and written once, at exit, so every early `exit 0` and the
# line below pass through one place. out adds to what the model reads; out_n also
# to NOTICE, the machine-wide notices a person sees. No subshell, no process.
OUT="" NOTICE="" HAVE_JQ=""
command -v jq &>/dev/null && HAVE_JQ=1
out() { OUT+="$1"$'\n'; }
out_n() { OUT+="$1"$'\n'; NOTICE+="$1"$'\n'; }
finish() {
  local l
  if [[ -n "$SKIPPED" ]]; then
    printf -v l '\nsession-start: past its %s s budget, skipped:%s\n' "$BUDGET" "$SKIPPED"; OUT+=$l
  fi
  if [[ -n "$NOTICE" && -n "$HAVE_JQ" ]]; then
    jq -nc --arg m "${NOTICE#$'\n'}" --arg c "$OUT" \
      '{systemMessage:($m | rtrimstr("\n")), hookSpecificOutput:{hookEventName:"SessionStart", additionalContext:$c}}' \
      || printf '%s' "$OUT"
  else
    printf '%s' "$OUT"
  fi
}
trap finish EXIT

# CLAUDE_CODE_SESSION_ATTENDED is 0 for a background or `claude -p` start, whose
# output nobody sees, and 1 in a terminal. Unset (undocumented) counts as attended.
# The machine-wide notices claim and print only when attended.
ATT=1; [[ "${CLAUDE_CODE_SESSION_ATTENDED-}" == 0 ]] && ATT=0

# claim FILE STAMP: true for one of the sessions that race to do what STAMP names
# (a day's nudge, one state of an index), so a resume storm does it once. A
# noclobber create is atomic, starts no process and never expires: a run killed
# after it claims loses that one nudge or rewrite. The winner clears older claims.
claim() {
  local c="$1.claim.${2//[^A-Za-z0-9._-]/_}" o old=()
  [[ -w "${1%/*}" ]] || return 0   # an unwritable state folder: every session, as before
  set -C; { : > "$c"; } 2>/dev/null || { set +C; return 1; }; set +C
  for o in "$1".claim.*; do [[ "$o" == "$c" ]] || old+=("$o"); done
  [[ ${#old[@]} -eq 0 ]] || rm -f "${old[@]}"
}

# hook_clock FILE: HC_NOW (epoch) and HC_DAY (local date) with no process. printf's
# %()T is bash 4.2 and later; macOS's /bin/bash is 3.2, whose one clock is the time
# history stamps on an entry, read back through FILE, since $( ) would fork. Neither
# (FILE not writable): one date.
hook_clock() {
  HC_NOW="" HC_DAY=""
  if printf -v HC_NOW '%(%s)T' -1 2>/dev/null; then
    printf -v HC_DAY '%(%Y-%m-%d)T' -1
  else
    local HISTTIMEFORMAT='%Y-%m-%d %s ' HISTFILE='' HISTIGNORE='' HISTCONTROL='' HISTSIZE=1 _n
    set -o history; history -s clock
    { history 1 > "$1"; } 2>/dev/null
    set +o history; history -c
    { read -r _n HC_DAY HC_NOW _n; } 2>/dev/null < "$1"
  fi
  [[ "$HC_NOW" =~ ^[0-9]+$ && "$HC_DAY" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] \
    || read -r HC_DAY HC_NOW < <(date '+%Y-%m-%d %s' 2>/dev/null)
}

# --- the machine restarted under this session ----------------------------------
# state/boot/<id> holds the boot this session last started in. When it changed, the
# status bin/mem-monitor.py last copied (state/session-status/<id>) says whether the
# session was working when the machine went down. Not idle: on macOS a latch holds
# Bash and Monitor (bash-guards.sh) through the first turn, until the user answers
# (latch-lift.sh); on Linux, the text only.
# Outside the budget, as a safety notice. One sysctl on macOS, none on Linux.
HSTATE=${CLAUDE_HARNESS_STATE:-$HOME/.claude/state}; HSTATE=${HSTATE/#\~/$HOME}
B_OS=${CLAUDE_OSTYPE:-$OSTYPE} B_ID="" B_AT="" B_WHEN=""
if [[ "$SESSION_ID" =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$ ]]; then
  if [[ -n "${CLAUDE_BOOT_ID_FILE:-}" ]]; then   # test seam: id, epoch, the time as text
    { IFS= read -r B_ID; IFS= read -r B_AT; IFS= read -r B_WHEN; } 2>/dev/null < "$CLAUDE_BOOT_ID_FILE"
  elif [[ "$B_OS" == darwin* ]]; then   # { sec = 1797670850, usec = 838409 } Sat Dec 19 01:00:50 2026
    B_SYSCTL=/usr/sbin/sysctl; command -v sysctl >/dev/null && B_SYSCTL=sysctl
    { IFS= read -r B_ID; IFS= read -r B_WHEN; } < <("$B_SYSCTL" -n kern.bootsessionuuid kern.boottime 2>/dev/null)
    B_AT=${B_WHEN#*sec = }; B_AT=${B_AT%%,*}; B_WHEN=${B_WHEN#*\} }
  elif [[ -r /proc/sys/kernel/random/boot_id ]]; then
    IFS= read -r B_ID < /proc/sys/kernel/random/boot_id
    while read -r _k _v; do [[ "$_k" == btime ]] && { B_AT=$_v; break; }; done < /proc/stat
  fi
fi
if [[ -n "$B_ID" && "$B_ID" != *[!A-Za-z0-9-]* ]]; then
  B_PREV="" B_ST="" B_HELD=""
  [[ -f "$HSTATE/boot/$SESSION_ID" ]] && { IFS= read -r B_PREV; } 2>/dev/null < "$HSTATE/boot/$SESSION_ID"
  [[ -f "$HSTATE/session-status/$SESSION_ID" ]] && { IFS= read -r B_ST; } 2>/dev/null < "$HSTATE/session-status/$SESSION_ID"
  if [[ "$B_PREV" != "$B_ID" ]]; then   # read before this write: mem-monitor waits for it
    [[ -d "$HSTATE/boot" ]] || mkdir -p "$HSTATE/boot" 2>/dev/null
    { printf '%s\n' "$B_ID" > "$HSTATE/boot/$SESSION_ID"; } 2>/dev/null
  fi
  if [[ -n "$B_PREV" && "$B_PREV" != "$B_ID" ]]; then
    if [[ -z "$B_WHEN" && "$B_AT" =~ ^[0-9]+$ ]]; then B_WHEN=$(date -d "@$B_AT" 2>/dev/null || date -r "$B_AT" 2>/dev/null); fi
    B_WHEN=${B_WHEN:-a time not read}
    case "$B_ST" in
      idle|ended) out "The machine restarted at $B_WHEN since this session last started; it was $B_ST then, so none of its work was cut off." ;;
      *)
        if [[ "$B_ST" == busy ]]; then B_WAS=busy; else B_WAS="not recorded as idle (status: ${B_ST:-none copied})"; fi
        if [[ "$B_OS" == darwin* ]]; then
          B_NOW=${EPOCHSECONDS:-}; [[ "$B_NOW" =~ ^[0-9]+$ ]] || B_NOW=$(date +%s)
          [[ -d "$HSTATE/reboot-latch" ]] || mkdir -p "$HSTATE/reboot-latch" 2>/dev/null
          if { printf '%s\n%s\n' "$((B_NOW + 21600))" "this Mac restarted at $B_WHEN while this session was $B_WAS" \
                 > "$HSTATE/reboot-latch/$SESSION_ID"; } 2>/dev/null; then
            B_HELD=" Bash and Monitor calls are denied for this turn, until the user answers ($HSTATE/reboot-latch/$SESSION_ID; it expires in 6 h)."
          fi
        fi
        out ""
        out "## The machine restarted at $B_WHEN"
        out "This session was $B_WAS when it went down, so what it was running was cut off. List what was in flight (commands, test runs, background jobs, commits not made) and ask the user before restarting any of it.$B_HELD"
        # One desktop notification per boot, through hooks/notify.sh.
        if [[ -n "$HAVE_JQ" ]] && claim "$HSTATE/boot/notice" "$B_ID"; then
          _hd=${0%/*}; [[ "$_hd" == "$0" ]] && _hd=.
          jq -nc --arg m "The machine restarted at $B_WHEN while a Claude Code session was working (${TITLE:-$SESSION_ID}). Sessions that were busy ask before restarting their work." \
            --arg c "${LAUNCH_DIR:-$PWD}" '{hook_event_name:"Notification", message:$m, cwd:$c}' \
            | run_bounded 10 bash "$_hd/notify.sh" 1>&2
        fi ;;
    esac
  fi
fi

# Skipped on startup: the CLI's own system prompt already carries branch,
# main branch, status and `git log --oneline -n 5` (its gitStatus block), so
# this was a second copy. A cleared conversation gets a fresh gitStatus too.
# On resume/compact/fork that snapshot may be stale.
if [[ "$SOURCE" != "startup" && "$SOURCE" != "clear" ]] && in_budget git-context && git rev-parse --git-dir &>/dev/null 2>&1; then
  BRANCH=$(git branch --show-current 2>/dev/null || echo "detached HEAD")
  DIRTY=$(git status --short 2>/dev/null | head -10)
  COMMITS=$(git log --oneline -5 2>/dev/null)
  STASHES=$(git stash list 2>/dev/null | wc -l | tr -d ' ')

  out "## Git context"
  out "Branch: $BRANCH"

  if [[ -n "$DIRTY" ]]; then
    out "Uncommitted changes:"
    out "$DIRTY"
  else
    out "Working tree: clean"
  fi

  out ""
  out "Recent commits:"
  out "$COMMITS"

  if [[ "$STASHES" -gt 0 ]]; then
    out ""
    out "Stashes: $STASHES stash(es) present"
  fi
fi

STATE_DIR=$(expand_tilde "${CLAUDE_STATE_DIR:-$HOME/.claude/state/sessions}")

# --- the handoff this session should pick up --------------------------------
# memory-lint.sh records the last handoff a session wrote, by job folder and by
# session name. Both match exactly or nothing is said. Only its path: the session
# has to Read the file before it can edit it. Builtins only. A resumed or forked
# session still has its conversation.
if [[ "$SOURCE" == startup || "$SOURCE" == clear || "$SOURCE" == compact ]]; then
  H_FILE="" H_NAME="" H_STATE="" _j=${CLAUDE_JOB_DIR:-}; _j=${_j%/}; _j=${_j##*/}
  if [[ "$_j" =~ ^[A-Za-z0-9_-]+$ && -f "$STATE_DIR/handoffs/job-$_j" ]]; then
    IFS= read -r H_FILE < "$STATE_DIR/handoffs/job-$_j" || true
  elif [[ -n "$TITLE" ]]; then
    _j=${TITLE//[^A-Za-z0-9._-]/_}; _j="$STATE_DIR/handoffs/name-${_j:0:100}"
    if [[ -f "$_j" ]]; then
      { IFS= read -r H_FILE; IFS= read -r H_NAME; } < "$_j" || true
      [[ "$H_NAME" == "$TITLE" ]] || H_FILE=""
    fi
  fi
  if [[ -n "$H_FILE" && -f "$H_FILE" && -r "$H_FILE" ]]; then
    while IFS= read -r _j; do [[ "$_j" == STATE:* ]] && { H_STATE=" ($_j)"; break; }; done < "$H_FILE"
    out "Handoff: $H_FILE$H_STATE, the last one written by this session or an earlier one of the same name. Read it before continuing that work. If it lists Crons, run CronList before recreating any."
  fi
fi

# --- keep the memory index in tier order, when that can matter --------------
# MEMORY.md is cut tail-first at 200 lines and the memory writer appends at the
# end, so a feedback_ entry can land past the cut, where it never loads.
# memory-index.sh restores tier order as a pure permutation. It was most of
# session start, so it runs only when all three hold:
#   - the index is under pressure (memory-lint.sh's thresholds);
#   - the index changed since the last run (mtime and size, stamped below);
#   - auto-dream's .consolidate-lock is older than its 1 h TTL: a younger one
#     means the CLI's own consolidation may be rewriting this store.
# Only THIS session's store: the others are not being loaded here.
PROJECTS_DIR=$(expand_tilde "${CLAUDE_MEMORY_PROJECTS_DIR:-$HOME/.claude/projects}")
[[ -z "$LAUNCH_DIR" ]] && LAUNCH_DIR="$PWD"
# The store slug is the launch path with every non-alphanumeric a dash, as the
# CLI does it. A path over 200 characters also gets a hash suffix; not found, skipped.
STORE_SLUG=$(store_slug "$LAUNCH_DIR")
MEM_DIR="$PROJECTS_DIR/$STORE_SLUG/memory"
IDX_LINES=0 IDX_BYTES=0
[[ -f "$MEM_DIR/MEMORY.md" ]] && read -r IDX_LINES IDX_BYTES < <(wc -lc < "$MEM_DIR/MEMORY.md")
# The stamp and the lock are read only under pressure, the rare case. Pressure is
# memory-lint's definition, from the file both read; unreadable, no reorder.
_hook_dir=${0%/*}; [[ "$_hook_dir" == "$0" ]] && _hook_dir=.
# shellcheck source=lib/memory-limits.sh
if source "$_hook_dir/lib/memory-limits.sh" 2>/dev/null && memory_pressure "$IDX_LINES" "$IDX_BYTES" \
   && in_budget memory-index; then
  STAMP_FILE="$STATE_DIR/memory-index/$STORE_SLUG"
  STAMP="$(date -r "$MEM_DIR/MEMORY.md" +%s 2>/dev/null) $IDX_BYTES"
  LOCK_FRESH=""
  [[ -f "$MEM_DIR/.consolidate-lock" ]] && LOCK_FRESH=$(find "$MEM_DIR/.consolidate-lock" -mmin -60 2>/dev/null)
  if [[ "$(head -1 "$STAMP_FILE" 2>/dev/null)" != "$STAMP" ]] && [[ -z "$LOCK_FRESH" ]]; then
    INDEX_TOOL=""
    for cand in "$(dirname "$0")/../memory-index.sh" "$(dirname "$0")/../bin/memory-index.sh"; do
      [[ -f "$cand" ]] && INDEX_TOOL="$cand" && break
    done
    # Silent: a pure permutation leaves the model nothing to act on. Stamped
    # after the write so the stamp records the index as it is now. One session
    # per store and index state writes.
    [[ -d "$STATE_DIR/memory-index" ]] || mkdir -p "$STATE_DIR/memory-index" 2>/dev/null
    if [[ -n "$INDEX_TOOL" ]] && claim "$STAMP_FILE" "$STAMP"; then
      CLAUDE_MEMORY_PROJECTS_DIR="$PROJECTS_DIR" \
        bash "$INDEX_TOOL" --store "$STORE_SLUG" --write >/dev/null 2>&1 || true
      printf '%s %s\n' "$(date -r "$MEM_DIR/MEMORY.md" +%s 2>/dev/null)" "$(wc -c < "$MEM_DIR/MEMORY.md" | tr -d ' ')" > "$STAMP_FILE" 2>/dev/null
    fi
  fi
fi

# --- worktree records whose folder is gone ------------------------------------
# A session's scratch worktree goes when its job folder does, but the repo keeps
# the record, and the branch stays checked out there: it cannot be deleted or
# checked out again. Prune the launch repo and the repos one level under it.
# Reading the records forks nothing; git runs only when one is stale, detached.
in_budget worktree-prune && for g in "$LAUNCH_DIR/.git" "$LAUNCH_DIR"/*/.git; do
  [[ -d "$g/worktrees" ]] || continue
  for f in "$g"/worktrees/*/gitdir; do
    [[ -f "$f" ]] || continue
    IFS= read -r wt < "$f" || continue
    if [[ ! -e "$wt" ]]; then
      (git --git-dir="$g" worktree prune >/dev/null 2>&1 &)
      break
    fi
  done
done

# --- the host's binary is gone: an upgrade deleted it under a running session --
# Every source, no stamp: a restart is the only fix, and each host is one.
# One ps; CLAUDE_HOST_PS and CLAUDE_HOST_START are the test seams (lib.sh).
if ! host_binary_check; then out ""; fi

# --- a newer harness release ------------------------------------------------
# harness-update.sh writes the newest tag it fetched; nothing here touches the
# network. Only a machine installed from a plain tag is nudged: a clone past
# the tag is being worked on.
LATEST_FILE=$(expand_tilde "${CLAUDE_HARNESS_LATEST:-$HOME/.claude/state/harness-latest}")
VERSION_FILE=$(expand_tilde "${CLAUDE_HARNESS_VERSION:-$HOME/.claude/harness.version}")
if [[ "$ATT" == 1 && -f "$LATEST_FILE" && -f "$VERSION_FILE" ]] && in_budget release-nudge; then
  LATEST="" INSTALLED=""
  read -r LATEST _ < "$LATEST_FILE" || true
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == version=* ]] && { INSTALLED=${line#version=}; break; }
  done < "$VERSION_FILE"
  SEMVER='^v[0-9]+\.[0-9]+\.[0-9]+$'
  if [[ "$LATEST" =~ $SEMVER && "$INSTALLED" =~ $SEMVER && "$LATEST" != "$INSTALLED" \
        && "$(printf '%s\n%s\n' "$LATEST" "$INSTALLED" | sort -V | tail -1)" == "$LATEST" ]]; then
    STAMP_FILE="$STATE_DIR/release-nudge"
    STAMP="$LATEST $(date +%Y-%m-%d)"
    CUR="" && { { read -r CUR < "$STAMP_FILE"; } 2>/dev/null || true; }
    [[ "$CUR" != "$STAMP" && ! -d "$STATE_DIR" ]] && mkdir -p "$STATE_DIR" 2>/dev/null
    if [[ "$CUR" != "$STAMP" ]] && claim "$STAMP_FILE" "$STAMP"; then
      out_n ""
      out_n "## Harness $LATEST is available; $INSTALLED is installed. Run ~/.claude/harness-update.sh."
      printf '%s\n' "$STAMP" > "$STAMP_FILE" 2>/dev/null
    fi
  fi
fi

# --- the memory monitor stopped watching (macOS) -------------------------------
# An unattended install that drops its agent says so only in a log. Once one has run
# here (a heartbeat exists): once a day, builtins only, so a healthy start costs nothing.
MM_DIR="$HSTATE/mem-monitor"
MM_PLIST=${CLAUDE_MEM_MONITOR_PLIST:-$HOME/Library/LaunchAgents/com.claude-code-harness.mem-monitor.plist}
if [[ "$B_OS" == darwin* && "$ATT" == 1 && -f "$MM_DIR/heartbeat" && ! -e "$HSTATE/mem-monitor.off" ]] \
   && in_budget mem-monitor; then
  MM_E="" MM_G="" MM_WHY=""
  hook_clock "$MM_DIR/start-clock"
  { IFS= read -r MM_E; IFS= read -r MM_G; } 2>/dev/null < "$MM_DIR/heartbeat"
  if [[ ! -f "$MM_PLIST" ]]; then MM_WHY="its launchd agent is not installed"
  elif [[ ! "$MM_E" =~ ^[0-9]+$ ]]; then MM_WHY="its heartbeat cannot be read"
  elif [[ "$HC_NOW" =~ ^[0-9]+$ ]] && (( HC_NOW - 10#$MM_E > 600 )); then MM_WHY="its heartbeat is $(( (HC_NOW - 10#$MM_E) / 60 )) min old"
  elif [[ "$MM_G" == "gauges not read" ]]; then MM_WHY="its last poll could not read the compressor's gauges"
  fi
  if [[ -n "$MM_WHY" && -n "$HC_DAY" ]] && claim "$MM_DIR/start-notice" "$HC_DAY"; then
    MM_REPO="$HOME/.claude/harness-src"
    if [[ -f "$VERSION_FILE" ]]; then
      while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == repo=?* ]] && { MM_REPO=${line#repo=}; break; }
      done < "$VERSION_FILE"
    fi
    out ""
    out "The memory monitor (bin/mem-monitor.py) is not watching: $MM_WHY, so nothing warns as memory runs short. Tell the user, with the command whose MEM-MONITOR line names the fix: bash $MM_REPO/doctor.sh --smoke"
    if [[ -n "$HAVE_JQ" ]]; then
      _hd=${0%/*}; [[ "$_hd" == "$0" ]] && _hd=.
      jq -nc --arg m "The memory monitor is not watching: $MM_WHY. For the fix: bash $MM_REPO/doctor.sh --smoke" \
        --arg c "${LAUNCH_DIR:-$PWD}" '{hook_event_name:"Notification", message:$m, cwd:$c}' \
        | run_bounded 10 bash "$_hd/notify.sh" 1>&2
    fi
  fi
fi

# --- job folders and Bazel output bases past a size -------------------------
# harness-update.sh measures once a day (disk-space.py stamp); this reads its
# stamp with builtins and sizes nothing. Over a threshold, one warning per
# measurement, so once a day. A stamp over two days old says nothing: its
# numbers may no longer hold. The one process, date, runs once per measurement.
DISK_STAMP=$(expand_tilde "${CLAUDE_DISK_STAMP:-$HOME/.claude/state/disk-usage}")
if [[ -f "$DISK_STAMP" ]] && in_budget disk-warning; then
  D_JOBS=0 D_BAZEL=0 D_ORPH=0 D_N=0 D_AT=0 D_DATE="" D_TB="" D_TC="" D_GP=0 D_GC=0 D_IN=0 D_IB=0 D_ID=0 D_TM=150
  while IFS='=' read -r k v || [[ -n "$k" ]]; do
    case "$k" in
      date) [[ "$v" =~ ^[0-9-]+$ ]] && D_DATE=$v; continue ;;
      transcript)  # SESSION BYTES COMPACTIONS; only this session's, on resume or compact
        [[ ( "$SOURCE" == resume || "$SOURCE" == compact ) && -n "$SESSION_ID" && "$v" =~ ^([A-Za-z0-9_-]+)\ ([0-9]{1,15})\ ([0-9]{1,6})$ \
           && "${BASH_REMATCH[1]}" == "$SESSION_ID" ]] && D_TB=${BASH_REMATCH[2]} D_TC=${BASH_REMATCH[3]}
        continue ;;
      transcripts_idle)  # COUNT BYTES DAYS: what `disk-space.py transcripts` would list, from the stamp
        [[ "$v" =~ ^([0-9]{1,6})\ ([0-9]{1,15})\ ([0-9]{1,4})$ ]] \
          && D_IN=$((10#${BASH_REMATCH[1]})) D_IB=$((10#${BASH_REMATCH[2]})) D_ID=$((10#${BASH_REMATCH[3]}))
        continue ;;
    esac
    [[ "$v" =~ ^[0-9]{1,15}$ ]] || continue
    case "$k" in
      jobs_bytes) D_JOBS=$v ;; bazel_bytes) D_BAZEL=$v ;; orphan_bytes) D_ORPH=$v ;;
      orphans) D_N=$v ;; measured) D_AT=$v ;; guard_p90_ms) D_GP=$v ;; guard_calls) D_GC=$v ;; transcript_mb) D_TM=$v ;;
    esac
  done < "$DISK_STAMP"
  D_JL=${CLAUDE_DISK_WARN_JOBS_GB:-50} D_BL=${CLAUDE_DISK_WARN_BAZEL_GB:-100}
  [[ "$D_JL" =~ ^[0-9]{1,6}$ ]] || D_JL=50
  [[ "$D_BL" =~ ^[0-9]{1,6}$ ]] || D_BL=100
  if [[ "$ATT" == 1 ]] && (( D_AT > 0 )) && (( D_JOBS > D_JL * 1000000000 || D_BAZEL > D_BL * 1000000000 )); then
    STAMP_FILE="$STATE_DIR/disk-warning"
    CUR="" && { { read -r CUR < "$STAMP_FILE"; } 2>/dev/null || true; }
    [[ "$CUR" != "$D_AT" && ! -d "$STATE_DIR" ]] && mkdir -p "$STATE_DIR" 2>/dev/null
    if [[ "$CUR" != "$D_AT" ]] && claim "$STAMP_FILE" "$D_AT"; then
      NOW=${EPOCHSECONDS:-}
      [[ "$NOW" =~ ^[0-9]+$ ]] || NOW=$(date +%s)
      if (( NOW - D_AT <= 2 * 86400 )); then
        gb() { local t=$(( ($2 + 50000000) / 100000000 )); printf -v "$1" '%d.%d GB' $((t / 10)) $((t % 10)); }
        gb G_JOBS "$D_JOBS"; gb G_BAZEL "$D_BAZEL"; gb G_ORPH "$D_ORPH"
        out_n ""
        out_n "## Disk, as harness-update.sh measured it on ${D_DATE:-its last run}"
        (( D_JOBS > D_JL * 1000000000 )) && out_n "Job folders in ~/.claude/jobs hold $G_JOBS (warns past $D_JL GB). Each job folder's size and tmp entries: python3 ~/.claude/disk-space.py report"
        (( D_BAZEL > D_BL * 1000000000 )) && out_n "The Bazel output root holds $G_BAZEL (warns past $D_BL GB), $G_ORPH of it in $D_N output bases whose workspace is gone. Each base: python3 ~/.claude/disk-space.py bazel"
      fi
      printf '%s\n' "$D_AT" > "$STAMP_FILE" 2>/dev/null
    fi
  fi
  # Once per session and measurement: claim's file is per session.
  if [[ -n "$D_TB" ]] && (( D_AT > 0 )); then
    [[ -d "$STATE_DIR" ]] || mkdir -p "$STATE_DIR" 2>/dev/null
    if claim "$STATE_DIR/$SESSION_ID.transcript" "$D_AT"; then
      NOW=${EPOCHSECONDS:-}
      [[ "$NOW" =~ ^[0-9]+$ ]] || NOW=$(date +%s)
      if (( NOW - D_AT <= 2 * 86400 )); then
        out ""
        out "## This session's transcript"
        out "It held $(( (D_TB + 500000) / 1000000 )) MB after $D_TC compactions when harness-update.sh measured it on ${D_DATE:-its last run}. Write the handoff to trackers/<name>.md (Scope, Open, Owed, Settled, Next on restart; rules/working-agreement.md), then restart in a fresh session. Every large transcript: python3 ~/.claude/disk-space.py report"
      fi
    fi
  fi
  # Machine-wide, any start, once per measurement.
  if [[ "$ATT" == 1 ]] && (( D_IN > 0 && D_AT > 0 )); then
    [[ -d "$STATE_DIR" ]] || mkdir -p "$STATE_DIR" 2>/dev/null
    if claim "$STATE_DIR/transcripts-warning" "$D_AT"; then
      NOW=${EPOCHSECONDS:-}
      [[ "$NOW" =~ ^[0-9]+$ ]] || NOW=$(date +%s)
      if (( NOW - D_AT <= 2 * 86400 )); then
        if (( D_IN == 1 )); then t="Up to 1 session transcript"; else t="Up to $D_IN session transcripts"; fi
        g=$(( (D_IB + 50000000) / 100000000 ))
        out_n ""
        out_n "## Idle session transcripts"
        out_n "$t past $D_TM MB, idle $D_ID days or more, hold $(( g / 10 )).$(( g % 10 )) GB in ~/.claude/projects (harness-update.sh, ${D_DATE:-its last run}). This is disk space; no speed effect was measured. The listing checks each against live sessions and jobs and moves nothing without its digest: python3 ~/.claude/disk-space.py transcripts"
      fi
    fi
  fi
  # memory-lint's pending lists (hooks/memory-lint-stop.sh clears them at Stop). A
  # turn that ended by interrupt never reaches Stop, so its list stays: once per
  # measurement, one detached find removes the ones a day old.
  if (( D_AT > 0 )) && [[ -d "$STATE_DIR/lint-pending" ]] && claim "$STATE_DIR/lint-pending-prune" "$D_AT"; then
    ( find "$STATE_DIR/lint-pending" -type f -mtime +0 -delete
      find "$STATE_DIR/handoffs" -type f -mtime +90 -delete
      find "$HSTATE/boot" "$HSTATE/session-status" -type f -mtime +30 -delete ) >/dev/null 2>&1 &
  fi
  D_GL=${CLAUDE_GUARD_P90_WARN_MS:-1000}
  [[ "$D_GL" =~ ^[0-9]{1,7}$ ]] || D_GL=1000
  if [[ "$ATT" == 1 ]] && (( D_GP > D_GL && D_AT > 0 )); then
    [[ -d "$STATE_DIR" ]] || mkdir -p "$STATE_DIR" 2>/dev/null
    if claim "$STATE_DIR/guard-latency" "$D_AT"; then
      NOW=${EPOCHSECONDS:-}
      [[ "$NOW" =~ ^[0-9]+$ ]] || NOW=$(date +%s)
      if (( NOW - D_AT <= 2 * 86400 )); then
        t=$(( (D_GP + 50) / 100 )) l=$(( (D_GL + 50) / 100 ))
        out_n ""
        out_n "## Bash guards"
        out_n "In the last $D_GC Bash calls before ${D_DATE:-the last measurement}, 1 in 10 waited $((t / 10)).$((t % 10)) s or more for its slowest guard (says so past $((l / 10)).$((l % 10)) s). Which guard: bash ~/.claude/harness-src/doctor.sh --latency"
      fi
    fi
  fi
fi

# --- the Bash guards' timing log ----------------------------------------------
# bash-guards.sh appends a line a call with a builtin and never sizes the file.
# Past 10 MB it moves to .1, replacing the last one; detached, as the prune is.
TIMING_LOG=$(expand_tilde "${CLAUDE_GUARD_TIMING_LOG:-$HOME/.claude/logs/guard-timing.log}")
if [[ -f "$TIMING_LOG" ]] && in_budget guard-timing; then
  ( [[ -n "$(find "$TIMING_LOG" -size +10240k 2>/dev/null)" ]] && mv -f "$TIMING_LOG" "$TIMING_LOG.1" ) >/dev/null 2>&1 &
fi

# --- kill and reboot latches past their 6 h --------------------------------------
# Every start, outside the budget, since without mem-monitor nothing else removes
# them: a glob, and one detached find only when either folder holds a file.
for _l in "$HSTATE"/kill-latch/* "$HSTATE"/reboot-latch/*; do
  [[ -e "$_l" ]] || continue
  ( find "$HSTATE/kill-latch" "$HSTATE/reboot-latch" -type f -mmin +360 -delete ) >/dev/null 2>&1 &
  break
done

# Resume-drift detection. Only meaningful for source=resume, and only when
# jq and a prior snapshot both exist.
[[ "$SOURCE" != "resume" ]] && exit 0
[[ -z "$SESSION_ID" ]] && exit 0

# A mod Claude wrote in this session loads when it resumes, even if hot reload
# was declined with "Not now". Name each one rather than let it arrive unseen.
# Outside the budget: it starts no process, and it is a safety notice.
DEV_MODS=$(expand_tilde "${CLAUDE_DEV_MODS_DIR:-$HOME/.claude/dev-mods}")/$SESSION_ID
for m in "$DEV_MODS"/*/; do
  [[ -f "$m.claude-plugin/plugin.json" ]] || continue
  out "Mod loading from this session: ${m%/} (review: claude plugin validate ${m%/})"
done
in_budget resume-drift || exit 0
command -v jq &>/dev/null || exit 0

SNAP="$STATE_DIR/${SESSION_ID}.json"
[[ ! -f "$SNAP" ]] && exit 0

# Compare HEAD.
SNAP_HEAD=$(jq -r '.git_head // ""' "$SNAP" 2>/dev/null)
CUR_HEAD=""
git rev-parse --git-dir &>/dev/null 2>&1 && CUR_HEAD=$(git rev-parse HEAD 2>/dev/null)

# Walk edited_files, classify each. One hash process for all of them, not one
# each: a long session edits dozens. A file the hasher cannot read has drifted.
# An empty sha256 is sent as "-": a tab split drops an empty field and shifts
# the rest, which read exists:true with no hash (a file unreadable at the
# snapshot) as no "exists" and lost its "missing:" line. "-" matches no hash, so
# a file present with none recorded (absent then, or unreadable then) drifted.
DRIFT_LINES=() PATHS=() WANT=() GOT_P=() GOT_H=()
while IFS=$'\t' read -r path expected_hash expected_exists; do
  [[ -z "$path" ]] && continue
  if [[ ! -f "$path" ]]; then
    if [[ "$expected_exists" == "true" ]]; then
      DRIFT_LINES+=("missing: $path")
    fi
    continue
  fi
  PATHS+=("$path"); WANT+=("$expected_hash")
done < <(jq -r '.edited_files[]? | select((.path // "") != "")
  | [.path, (.sha256 // "" | if . == "" then "-" else . end), (.exists | tostring)] | @tsv' "$SNAP" 2>/dev/null)
if [[ ${#PATHS[@]} -gt 0 ]]; then
  while IFS= read -r line; do
    GOT_H+=("${line%%  *}"); GOT_P+=("${line#*  }")
  done < <(sha256_files "${PATHS[@]}")
  for ((i = 0; i < ${#PATHS[@]}; i++)); do
    actual_hash=""
    for ((j = 0; j < ${#GOT_P[@]}; j++)); do
      [[ "${GOT_P[$j]}" == "${PATHS[$i]}" ]] && { actual_hash=${GOT_H[$j]}; break; }
    done
    [[ "$actual_hash" != "${WANT[$i]}" ]] && DRIFT_LINES+=("drifted: ${PATHS[$i]}")
  done
fi

HEAD_CHANGED=0
if [[ -n "$SNAP_HEAD" && -n "$CUR_HEAD" && "$SNAP_HEAD" != "$CUR_HEAD" ]]; then
  HEAD_CHANGED=1
fi

[[ ${#DRIFT_LINES[@]} -eq 0 && "$HEAD_CHANGED" -eq 0 ]] && exit 0

out ""
out "## Resume drift detected"
if [[ ${#DRIFT_LINES[@]} -gt 0 ]]; then
  out "The prior session recorded edits to the files below, but the current"
  out "on-disk state no longer matches. Re-verify before trusting conclusions"
  out "from prior-session tool results."
  out ""
fi

if [[ "$HEAD_CHANGED" -eq 1 ]]; then
  out "HEAD changed: ${SNAP_HEAD:0:12} → ${CUR_HEAD:0:12}"
fi

MAX=20
COUNT=${#DRIFT_LINES[@]}
if [[ "$COUNT" -le "$MAX" ]]; then
  for line in "${DRIFT_LINES[@]}"; do
    out "$line"
  done
else
  for ((i=0; i<MAX; i++)); do
    out "${DRIFT_LINES[$i]}"
  done
  out "... and $((COUNT - MAX)) more"
fi
