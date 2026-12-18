#!/usr/bin/env bash
# hooks/lib.sh sources this: the rules that answer nothing in auto mode (#237
# step 9, docs/permissions.md). Each entry is guard:rule. In auto mode the call
# goes on to the permission rules and the classifier as if the rule were not
# there; in any other mode, a payload with no permission_mode included, the
# rule decides. Delete a line to have that rule decide in auto mode too. A guard
# left out of auto mode whole is bash-guards.sh's BG_AUTO_SKIP.
AUTO_OFF=(
  rm-guard:rf-elsewhere            # rm has no allow rule, and auto mode drops Bash(python3:*)
  kubectl-guard:unknown-verb       # mostly a word that is no verb; the classifier sees it
  kubectl-guard:inline-unreadable  # auto mode drops interpreter allow rules, so the
  kubectl-guard:inline-opaque      # classifier sees an inline script this guard cannot read
  kubectl-guard:inline-unchecked
  network-guard:monitor-ws-host    # the asks below: no network allow rule, so the classifier sees each.
                                   # Not allowlist-edit: a cp or echo into local-settings is allow-ruled.
  network-guard:remote-copy        # Not local-admin-api either: it decides in every mode.
  network-guard:http-server
  network-guard:curl-reroute
  network-guard:proxy-unlisted
  network-guard:sends-body
  network-guard:no-scheme
  network-guard:host-unlisted
  network-guard:unreadable
)

# auto_off RULE: 0 when this guard's RULE is on the list and the payload's
# permission_mode is exactly auto, else 1. The mode is read only for a listed
# rule, with jq_set: under bash-guards.sh that is the preset field, no process.
auto_off() {
  local g=${GUARD_NAME:-${0##*/}} m
  [[ -n "${1:-}" ]] || return 1
  case " ${AUTO_OFF[*]} " in *" ${g%.sh}:$1 "*) ;; *) return 1 ;; esac
  jq_set m .permission_mode
  [[ "$m" == auto ]]
}

# decide ask|deny RULE REASON: the guard's answer, and the guard ends. A RULE
# auto_off holds answers nothing and logs nothing, and the guard goes on as if
# the rule were not there, so a deny or ask after it still decides. A decision
# with no RULE (a fail-closed deny) always decides.
decide() {
  auto_off "${2:-}" && return 0
  "emit_$1" "$3"
  exit 0
}
