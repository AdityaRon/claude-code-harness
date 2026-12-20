#!/usr/bin/env bash
# Tests for agents/*.md, the subagent types install.sh puts in ~/.claude/agents: each
# parses as Claude Code reads one, pins the model it was shipped for, can neither spawn
# nor edit, and keeps the privacy line. Broken copies prove each check can fail.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
# shellcheck source-path=SCRIPTDIR source=lib.sh
source tests/lib.sh || exit 1
command -v python3 >/dev/null || { echo "  SKIP: no python3"; exit 0; }

# The types this repo ships and their models. A rollback (spend-report.py's redo line)
# edits the model here and in the file together.
WANT='done-check=opus measure=sonnet search=sonnet'
# Every session pays for each description in its context: keep them short.
DESC_BUDGET=400

check() {  # FILE...: one line per problem; nothing when every file is sound
  python3 - "$@" <<'PY'
import os, re, sys
for path in sys.argv[1:]:
    stem = os.path.basename(path)[:-len('.md')]
    lines = open(path).read().split('\n')
    if lines[0] != '---' or '---' not in lines[1:]:
        print(f'{stem}: no frontmatter between --- lines'); continue
    end = lines.index('---', 1)
    fm = {}
    for ln in lines[1:end]:
        k, sep, v = ln.partition(':')
        if not sep or not re.fullmatch(r'[A-Za-z]+', k):
            print(f'{stem}: not a key: value line: {ln[:40]}'); continue
        fm[k] = v.strip()
    body = '\n'.join(lines[end + 1:])
    if fm.get('name') != stem:
        print(f'{stem}: name is {fm.get("name")!r}, not the file name')
    if not fm.get('description'):
        print(f'{stem}: no description')
    if fm.get('model') not in ('sonnet', 'opus', 'haiku', 'fable'):
        print(f'{stem}: model {fm.get("model")!r} is not sonnet, opus, haiku or fable')
    denied = {t.strip() for t in fm.get('disallowedTools', '').split(',')}
    for t in ('Agent', 'Edit', 'NotebookEdit'):
        if t not in denied:
            print(f'{stem}: {t} is not in disallowedTools')
    if 'tools' in fm:
        print(f'{stem}: a tools allowlist: the types deny instead, so a new tool is not lost')
    if '~/.claude/projects' not in body:
        print(f'{stem}: the body lacks the privacy line on ~/.claude/projects')
    print(f'MODEL {stem}={fm.get("model")} DESC {len(fm.get("description", "").encode())}')
PY
}

echo "=== the shipped types ==="
OUT=$(check agents/*.md)
PROBLEMS=$(grep -v '^MODEL ' <<<"$OUT")
[[ -z "$PROBLEMS" ]] && pass "every agents/*.md parses and keeps its limits" || fail "agents/*.md" "$PROBLEMS"
GOT=$(sed -n 's/^MODEL \([^ ]*\) .*/\1/p' <<<"$OUT" | sort | tr '\n' ' ' | sed 's/ $//')
[[ "$GOT" == "$WANT" ]] && pass "the types and their models: $GOT" || fail "types and models" "want $WANT, got $GOT"
DESC=$(sed -n 's/^MODEL .* DESC \([0-9]*\)$/\1/p' <<<"$OUT" | awk '{ n += $1 } END { print n + 0 }')
[[ "$DESC" -le "$DESC_BUDGET" ]] && pass "descriptions total $DESC bytes, within $DESC_BUDGET" \
  || fail "description budget" "$DESC bytes, over $DESC_BUDGET"
for f in agents/*.md; do
  [[ "$(basename "$f")" != local-* ]] || fail "no shipped type claims the reserved local-* name" "$f"
done

echo ""
echo "=== each check catches a broken copy ==="
broken() {  # NAME SED-EXPR WANT-SUBSTRING WHAT
  sed "$2" agents/search.md > "$TMP/$1.md"
  local o; o=$(check "$TMP/$1.md" | grep -v '^MODEL ')
  [[ "$o" == *"$3"* ]] && pass "$4" || fail "$4" "wanted [$3], got [$o]"
}
broken search  's/^name: search$/name: finder/'                       "name is 'finder'" "a name that is not the file name"
broken search  '/^model:/d'                                           "model None"       "no model"
broken search  's/^model: sonnet$/model: gpt/'                        "model 'gpt'"      "a model Claude Code has no alias for"
broken search  's/^disallowedTools: Agent, /disallowedTools: /'       "Agent is not in disallowedTools" "a type that may spawn"
broken search  's/Edit, //'                                           "Edit is not in disallowedTools"  "a type that may edit"
broken search  's#~/.claude/projects#the transcripts#'                "privacy line"     "no privacy line"
broken search  '1d'                                                   "no frontmatter"   "no opening ---"
broken search  '/^description:/d'                                     "no description"   "no description"
results
