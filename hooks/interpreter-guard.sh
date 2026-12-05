#!/usr/bin/env bash
# Interpreter-bypass guard.
#
# Wildcard allows for python/node/ruby/perl/php/bash -c let Claude sidestep
# every regex-based guard by writing a tiny script that reads env vars or
# dotfiles. This hook inspects inline-code flags (-c, -e, --eval, combined
# short flags like -ne, -r, a trailing -, and heredoc payloads) and asks
# when the payload references env vars, dotfile paths, raw sockets, network
# exfil APIs, or an env-dumping command. A shell-out alone (subprocess,
# os.system, child_process) runs. It sees through common command runners
# (poetry run, env, timeout, nohup, …) so wrapping an interpreter doesn't
# evade the check. bash-guards.sh does not run it in auto mode (BG_AUTO_SKIP).
#
# The hook is conservative: only triggers when BOTH an interpreter is used
# AND the payload contains a sensitive token. Running "python script.py"
# or "node server.js" is untouched.
#
# This raises the bar but is NOT airtight: string-obfuscated payloads
# (getattr(os, "en"+"viron"), base64/hex-encoded source) can still evade a
# token list. The OS sandbox is the real containment for that class — see
# docs/customization.md "OS sandbox".
if [[ "$0" == */* ]]; then source "${0%/*}/lib.sh"; else source ./lib.sh; fi   # dirname "$0", with no process

read_input
require_jq_or_deny
require_parsable_or_deny
jq_set CMD .tool_input.command
[[ -z "$CMD" ]] && exit 0
joined_pass "$CMD"   # the command as bash joins its lines too (lib/io.sh)
# Every check below names an interpreter. Normalizing drops quotes, backslashes
# and case but never adds a letter, so a command naming none once those are
# gone is done before ~20 ms of normalizing. `sh` counts only as its own word:
# `push`, `x.sh` and `ssh` are not shells, `/bin/sh` and `;sh` are.
word_filter 'python|node|ruby|perl|php|bash|zsh|deno|bun|(^|[^a-z0-9_.-])sh([^a-z0-9_-]|$)' "$CMD" || exit 0
# A commit message or a notes file is text, not a command (lib.sh).
CMD=$(strip_inert_heredocs "$CMD")
unreadable_check interpreter-guard "$CMD"
# `/usr/bin/python3` and `PYTHON3` run python too. ICMD adds the normalized form
# (lib.sh) as a second line; the stream-edit exemption below keeps to CMD.
two_lines ICMD "$CMD" "$(normalize_command "$CMD")"
# A quoted or escaped ; | or & ended the [^|;&] spans below, so `python3 -X "a;b"
# -c …` never reached its -c. The reading with those hidden (lib.sh) is added,
# not swapped in: `bash -c "true; python3 -c …"` does split there. The
# stream-edit exemption and the length rule below read both.
NQS=""; NCMD=""; TYPED=$ICMD
[[ "$CMD" == *[\"\'\\]* && "$CMD" == *[\;\&\|]* ]] && NQS=$(neutralize_quoted_separators "$CMD")
[[ "$NQS" == "$CMD" ]] && NQS=""
[[ -n "$NQS" ]] && two_lines NCMD "$NQS" "$(normalize_command "$NQS")" && two_lines ICMD "$ICMD" "$NCMD"

A='(^|[|&;]|&&|\|\||\$\(|`)\s*'

# Command runners that wrap another command, moving the interpreter off the
# command boundary and evading the anchored match below:
#   poetry run python -c …   env X=1 node -e …   timeout 5 ruby -e …   nohup python -c …
# RUNSEG matches one runner plus its typical args (flags, a duration, or VAR=val
# for env). The arg shapes deliberately do NOT match a bare word, so the runner
# never swallows the interpreter token that follows. IB = boundary + any runners.
RUNSEG='(poetry\s+run|sudo|env|nohup|setsid|command|time|timeout|nice|ionice|xargs|stdbuf|caffeinate)(\s+(--?[A-Za-z0-9][A-Za-z0-9-]*|[0-9]+[smhd]?|[A-Za-z_][A-Za-z0-9_]*=[^[:space:]|;&]*))*\s+'
IB="${A}(${RUNSEG})*"

# Interpreters that commonly accept inline code.
INTERP='(python3?|node|ruby|perl|php|bash|sh|zsh|deno|bun)'

# Inline-code flags. The `-[A-Za-z]*[ce]` form catches combined short flags
# (perl -ne, perl -pe, ruby -ne) that would evade a bare -c/-e. -r is php/ruby
# inline. A trailing "-" means "read from stdin".
# Each flag must open a token: `team-performance` and `--store` end in c/e but are not flags.
INLINE='(\s-[A-Za-z]*[ce]\b|\s--eval\b|\s--exec\b|\s-r\b|\s-(\s|$))'
# Inline flags that only one family has. node -p evaluates and prints, perl -E
# is -e with features on. Kept out of INLINE because `python -m pytest -p x`
# and `python -E` are not inline code, and INLINE also drives the long-script ask.
INLINE_ONLY="${IB}((node|bun|deno)\s([^|;&]*\s)?(-p|--print)\b|perl\s([^|;&]*\s)?-[A-Za-z]*E\b)"

# Sensitive tokens that should not appear inside inline code payloads.
# (Matches both source-code references and network exfil APIs.)
SENSITIVE_TOKENS=(
  # env-var lookup APIs
  'os\.environ'
  'os\.getenv'
  'process\.env'
  'ENV\['
  '\bENV\.'
  'getenv\s*\('
  '\$ENV\{'
  '%ENV\b'
  # dotfile / credential paths
  '\.env\b'
  '\.envrc\b'
  '\.aws/credentials'
  '\.netrc\b'
  'id_rsa\b'
  'id_ed25519\b'
  # raw sockets / exfil
  'socket\.socket'
  'http\.client'
  'urllib\.request'
  'requests\.(post|put|patch)'
  'net\.Socket'
  'https?\.request'
  'fetch\s*\('
  # A shell-out whose command is an env dump. A shell-out alone is glue and
  # runs; what it runs is still scanned.
  '(run|call|check_output|check_call|Popen|exec|execSync|execFile|execFileSync|spawn|spawnSync|system|popen)\s*\(\s*\[?\s*\\?['"'"'"](printenv|env)(\\?['"'"'"]|\s)'
  # A shell-out whose string arguments expand a secret-named variable, or a
  # substitution that dumps the environment. env-guard reads no quoted body that
  # an interpreter alone runs, so these asks are what is left for one. `run`,
  # `call`, `system`, `popen` and `exec` count bare or on os, subprocess or
  # child_process only: `re.exec(` and `x.run(` are not shell-outs. A list counts
  # only when a shell runs it. Nothing else is read (docs/known-limitations.md).
  '(os\.(system|popen)|subprocess\.[A-Za-z_]+|(^|[^A-Za-z0-9_])(child_process|childProcess|cp)\.[A-Za-z]+|child_process['"'"'"]\)\.[A-Za-z]+|IO\.popen|Open3\.[a-z0-9_]+|(execSync|execFile|execFileSync|spawn|spawnSync|check_output|check_call|Popen|getoutput|getstatusoutput)|(^|[^.A-Za-z0-9_])(run|call|system|popen|exec))\s*\(\s*([A-Za-z_][A-Za-z0-9_]*\s*=\s*)?(\[\s*\\?['"'"'"](/bin/|/usr/bin/)?(ba|z|da|k)?sh\\?['"'"'"]|\\?['"'"'"](/bin/|/usr/bin/)?(ba|z|da|k)?sh\\?['"'"'"]\s*,\s*\[)?(\s|,|[A-Za-z_][A-Za-z0-9_]*\s*=|\\?'"'"'[^'"'"']*\\?'"'"'|\\?"[^"]*\\?")*(\\?'"'"'[^'"'"']*|\\?"[^"]*|`[^`]*)\$\{?([A-Za-z0-9_]*(SECRET|PASSWORD|PASSWD)|([A-Za-z0-9_]*_)?(KEY|TOKEN|CREDENTIALS?)([^A-Za-z0-9_]|$))'
  '(\$\(|`)\s*(env|set|export\s+-p|declare\s+-[px])\s*(\)|`)'
  # bare commands that leak env, even when invoked via bash/sh -c
  '\bprintenv\b'
  '\bcompgen\s+-e\b'
  '\benv\b\s*$'
  '\bset\b\s*$'
  # base64 is a common wrapper for obfuscated payloads
  'base64\.(b64decode|decode)'
  'Buffer\.from\([^)]*[\x27"]base64'
)

# Does the command invoke an interpreter with inline code (flag) or a heredoc?
# Heredocs (python3 <<EOF … EOF) carry a payload with no -c flag, so match them
# too and let the token scan below inspect the heredoc body.
INTERP_INLINE_RE="${IB}${INTERP}\b[^|;&]*${INLINE}"
INTERP_HEREDOC_RE="${IB}${INTERP}\b[^|;&]*<<-?"
# The three read ICMD with -E, so one grep of their alternation answers as they did.
herestr "$ICMD" grep -qE "($INTERP_INLINE_RE)|($INLINE_ONLY)|($INTERP_HEREDOC_RE)" || exit 0

# Yes — scan the payload for sensitive tokens.
# `templates.env.filters` or `self.env["X"]` is an attribute, not the .env file.
ICMD_NOATTR=$(herestr "$ICMD" sed -E 's/([]A-Za-z0-9_)])\.env(\.[A-Za-z_]|\[|\()/\1_envattr\2/g')
# One grep for the whole list, since every token gets the same ask. A grep each
# was 28 process starts on inline code holding none, ~88 ms apiece on a laptop
# whose endpoint agent inspects every exec. `.env` reads ICMD_NOATTR, the rest ICMD.
TOKENS_RE="" NOATTR_RE=""
for T in "${SENSITIVE_TOKENS[@]}"; do
  if [[ "$T" == '\.env\b' ]]; then NOATTR_RE="${NOATTR_RE:+$NOATTR_RE|}($T)"; else TOKENS_RE="${TOKENS_RE:+$TOKENS_RE|}($T)"; fi
done
if herestr "$ICMD" grep -qE "$TOKENS_RE" \
   || { [[ -n "$NOATTR_RE" ]] && herestr "$ICMD_NOATTR" grep -qE "$NOATTR_RE"; }; then
  # Asks rather than denies (#72): a deny had Claude rewrite routine glue as a
  # script file: 15 unique commands in the 16 days to 2026-10-15.
  decide ask sensitive-token "Inline code passed to an interpreter references env vars, dotfiles, sockets, or an env-dumping command. Review the payload before running it."
fi

# A perl/ruby one-liner in stream-edit mode whose payload is one substitution
# is `sed -i`, which this harness does not guard at all, so the length test
# below was asking about reach it had already allowed elsewhere. An ask is a
# hard stop for a run with nobody in the loop.
#
# Exempt only a single-quoted payload holding one s///, tr/// or y///. The `e`
# modifier compiles the replacement as code, and `@{...}` / `${\...}` reach
# code from an ordinary replacement, so those still fall through to the ask.
# The token scan above has already exited, so a dotfile payload never gets here.
STREAM_EDIT_RE="${IB}(perl|ruby)\s+(-[A-Za-z0-9]*[pni][A-Za-z0-9]*\s+)"

payload_is_pure_substitution() {
  local p="$1" re
  case "$p" in *'@{'*|*'${\'*) return 1 ;; esac
  for re in \
    '^[[:space:]]*(s|tr|y)/([^/\]|\\.)*/([^/\]|\\.)*/[gimsxr]*[[:space:]]*;?[[:space:]]*$' \
    '^[[:space:]]*(s|tr|y)\|([^|\]|\\.)*\|([^|\]|\\.)*\|[gimsxr]*[[:space:]]*;?[[:space:]]*$' \
    '^[[:space:]]*(s|tr|y)#([^#\]|\\.)*#([^#\]|\\.)*#[gimsxr]*[[:space:]]*;?[[:space:]]*$' \
    '^[[:space:]]*(s|tr|y),([^,\]|\\.)*,([^,\]|\\.)*,[gimsxr]*[[:space:]]*;?[[:space:]]*$'
  do
    printf '%s' "$p" | grep -qE "$re" && return 0
  done
  return 1
}

# This hook runs before every Bash command, so a command with no perl or ruby
# in it must not pay for the greps below. Measured on an idle machine, the
# block costs about 250ms on the perl path; `ls` and `git commit` are unchanged
# because they do not get past this case.
case "$CMD" in *perl*|*ruby*) ;; *) STREAM_EDIT_CANDIDATE=no ;; esac

# One inline flag only. Two means two payloads, and only the last is extracted.
if [ "${STREAM_EDIT_CANDIDATE:-yes}" = "yes" ] \
   && printf '%s\n' "$CMD" | grep -qE "$STREAM_EDIT_RE" \
   && [ "$(printf '%s\n' "$CMD" | grep -oE "[[:space:]]-[A-Za-z0-9]*e[[:space:]]*'" | wc -l | tr -d ' ')" = "1" ]; then
  PAYLOAD=$(printf '%s\n' "$CMD" \
    | sed -n "s/.*[[:space:]]-[A-Za-z0-9]*e[[:space:]]*'\([^']*\)'.*/\1/p" | head -1)
  if [ -n "$PAYLOAD" ] && payload_is_pure_substitution "$PAYLOAD"; then
    # The verdict covers the WHOLE command, so clearing it on one safe segment
    # would exempt anything chained onto the same line: measured, a long
    # `python3 -c` that asks on its own went to allow behind a harmless
    # `perl -pi -e 's/a/b/' f.md &&`. Blank out the substitution and require the
    # remainder to hold no other inline interpreter.
    #
    # The flag must be its own token here. The shared INLINE matches `-[a-z]*e`
    # mid-word, which is fine upstream where it only over-blocks, but here it
    # would read the `-file` in `my-file.md` as an inline flag and kill the
    # exemption for any target whose name happens to end a hyphenated segment
    # in c or e.
    REST=$(printf '%s\n%s\n' "$CMD" "$NQS" \
      | sed "s/[[:space:]]-[A-Za-z0-9]*e[[:space:]]*'[^']*'/ /")
    OTHER_INLINE="${IB}${INTERP}[^|;&]*[[:space:]](-[A-Za-z0-9]*[ce]|--eval|--exec|-r)([[:space:]]|$)"
    if ! printf '%s\n' "$REST" | grep -qE "$OTHER_INLINE" \
       && ! printf '%s\n' "$REST" | grep -qE "$INTERP_HEREDOC_RE"; then
      exit 0
    fi
  fi
fi

# Interpreter with inline code but no obvious sensitive token — ask.
# This catches novel payloads without producing false positives on trivial
# one-liners like `python -c "print(1)"`.
# Both spans stay inside the interpreter's own segment: a `grep -c` after && is not its flag.
# In the hidden-separator reading the flag is reached past a quoted ;, but each
# length still stops at one as it does in the command as typed, so a payload of
# short statements measures as it did. There each hidden one is a control byte,
# and % is escaped before hiding, so a length stops at those and at no % typed.
hidden_lengths() {
  local hs=$'\001' q
  q=$(neutralize_quoted_separators "$(printf '%s' "$CMD" | sed 's/%/%25/g')")
  printf '%s\n%s\n' "$q" "$(normalize_command "$q")" | sed "s/%3B/$hs/g; s/%7C/$hs/g; s/%26/$hs/g; s/%25/%/g" \
    | grep -qE "${IB}${INTERP}\b[^|;&$hs]{120,}${INLINE}|${IB}${INTERP}\b[^|;&]*${INLINE}[^|;&$hs]{200,}"
}
# On the joined lines (joined_pass, lib/io.sh) a quoted newline is the byte \001,
# and a length stops there as it does at the newline in the command as typed.
NB=""; [[ -n "${JOINED_PASS:-}" ]] && NB=$'\001'
if herestr "$TYPED" grep -qE "${IB}${INTERP}\b[^|;&$NB]{120,}${INLINE}|${IB}${INTERP}\b[^|;&]*${INLINE}[^|;&$NB]{200,}" \
   || { [[ -n "$NQS" ]] && hidden_lengths; }; then
  decide ask long-inline "Long inline script passed to an interpreter. Review the payload before running — inline code bypasses file-based review."
fi

exit 0
