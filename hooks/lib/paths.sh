#!/usr/bin/env bash
# hooks/lib.sh sources this: paths: ~ expansion, canonical paths, file hashes, credential file names.

# Expand leading ~ in a path; needed because the hook runtime passes env
# values verbatim without shell expansion.
expand_tilde() {
  local p="$1"
  printf '%s\n' "${p/#\~/$HOME}"
}

# SHA-256 of a file's contents. Empty output if file is missing or unreadable.
# Prefers shasum (macOS default), falls back to sha256sum (Linux default).
# sha256_files PATH...: "HASH  PATH" for each readable file, from one process.
sha256_files() {
  if command -v shasum &>/dev/null; then
    shasum -a 256 -- "$@" 2>/dev/null
  elif command -v sha256sum &>/dev/null; then
    sha256sum -- "$@" 2>/dev/null
  fi
  return 0
}

sha256_file() {
  local p="$1"
  [[ -z "$p" || ! -f "$p" ]] && return 0
  if command -v shasum &>/dev/null; then
    shasum -a 256 "$p" 2>/dev/null | awk '{print $1}'
  elif command -v sha256sum &>/dev/null; then
    sha256sum "$p" 2>/dev/null | awk '{print $1}'
  fi
}

# Credential file paths, as extended regexes matched without case. One list for
# sensitive-file-guard and git-guard's broad add, so the two cannot drift.
# shellcheck disable=SC2034  # read by the hooks that source this file
CREDENTIAL_FILES=(
  '\.env$'                     # .env, prod.env, local.env (any *.env)
  '(^|/)\.env\.'               # .env.local, .env.production
  '(^|/)\.envrc$'
  '\.pem$'
  '\.key$'
  '(^|/)id_(rsa|dsa|ecdsa|ed25519)'
  # Whole folders: ~/.ssh holds keys under any name, ~/.aws keeps SSO and CLI
  # token caches beside credentials, and gcloud and Azure keep tokens in theirs.
  '(^|/)\.ssh/'
  '(^|/)\.aws/'
  '(^|/)\.gnupg/'
  '(^|/)\.config/gcloud/'
  '(^|/)\.azure/'
  '(^|/)\.netrc$'
  # Config-shaped secret files only, not secrets.py / secrets.ts (source code).
  '(^|/)secrets\.(ya?ml|json|txt|env|cfg|conf|ini|properties|toml|enc)$'
  '(^|/)\.npmrc$'
  '(^|/)\.pypirc$'
  '(^|/)\.git-credentials$'
  '(^|/)\.pgpass$'
  '(^|/)\.kube/config$'
  '(^|/)kubeconfig(\.ya?ml)?$'
  '\.kubeconfig$'
  '(^|/)\.docker/config\.json$'
  '(^|/)credentials\.json$'
  'service[_-]account.*\.json$'
  '(^|/)\.credentials\.json$'   # ~/.claude: the Claude Code OAuth token
  '(^|/)\.claude\.json$'        # can hold an API key and MCP server tokens
  'terraform\.tfstate(\.backup)?$'
  '\.tfvars$'
  '\.(p12|pfx|jks|keystore)$'
  '(^|/)gh/hosts\.yml$'
)
# A deny of ~/.claude.json names the reader of what /doctor checks in it.
# shellcheck disable=SC2034  # read by the hooks that source this file
CLAUDE_JSON_HINT=" For /doctor's checks of it (install method, startup count, skill and plugin usage, MCP server names), run \`python3 -I ~/.claude/claude-json-keys.py\`: it prints only those, and how many it left out."
# Whether TEXT names $HOME's .claude.json, the one file that reader reads: not a
# project's, not .claude.json.backup. Any case: env-guard matches lowercased text.
names_home_claude_json() {   # TEXT
  local p r=1 nc=""
  shopt -q nocasematch && nc=1
  shopt -s nocasematch
  for p in "~" '$HOME' '${HOME}' '"$HOME"' '"${HOME}"' "$HOME"; do
    [[ "$1" == *"$p/.claude.json" || "$1" == *"$p/.claude.json"[!A-Za-z0-9._-]* ]] && { r=0; break; }
  done
  [[ -n "$nc" ]] || shopt -u nocasematch
  return $r
}
# Whether a match (one per line of M) is a read of $HOME's .claude.json in TEXT. A
# match stops at \b, so it counts where TEXT has it with no name character after
# (not .claude.json.backup). Each glob reads all of TEXT, so of the matches with
# that file name in them, each distinct one is read once and the first 20 at most;
# past those, no hint. Without that, a long command repeating one read took 82 s.
# Other files' matches skip all of it on one inline glob: a call per line doubled
# the time on 3,000 reads of another dotfile.
match_names_home_claude_json() {   # M TEXT
  local m seen=$'\n' n=0
  while IFS= read -r m; do
    [[ "$m" == */.[Cc][Ll][Aa][Uu][Dd][Ee].[Jj][Ss][Oo][Nn]* && "$seen" != *$'\n'"$m"$'\n'* ]] || continue
    seen+="$m"$'\n'
    (( ++n <= 20 )) || return 1
    names_home_claude_json "$m" || continue
    [[ "$2" == *"$m" || "$2" == *"$m"[!A-Za-z0-9._-]* ]] && return 0
  done <<< "$1"
  return 1
}

byte_length() { local LC_ALL=C; BYTES=${#1}; }

# A path over macOS's PATH_MAX (1,024 bytes) is denied, not resolved.
path_length_or_deny() {   # PATH...
  local p BYTES
  for p in "$@"; do
    byte_length "$p"; (( BYTES > 1024 )) || continue
    emit_deny "Blocked: this path or glob is $BYTES bytes long, and the guards read at most 1,024. Use a plain absolute path and a short glob."
    exit 0
  done
}

# Resolve a path to its canonical form (symlinks, /private/var aliases).
# Falls back gracefully when the path does not exist.
canonical_path() {
  local p="$1"
  [[ -z "$p" ]] && return 0
  p=$(expand_tilde "$p")
  local out=""
  # GNU realpath: accepts nonexistent paths. BSD realpath (macOS default): does not,
  # but resolves symlinks when the target exists. Fall back to python3 for the
  # nonexistent case — python's os.path.realpath always returns a normalized path.
  if command -v realpath &>/dev/null; then
    out=$(realpath "$p" 2>/dev/null) || out=""
  fi
  if [[ -z "$out" ]] && command -v python3 &>/dev/null; then
    out=$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$p" 2>/dev/null) || out=""
  fi
  [[ -z "$out" ]] && out="$p"
  printf '%s\n' "$out"
}
