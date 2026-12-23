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
# Per type, as Fable set them: search and done-check write nothing; search and measure stop
# at a turn limit; done-check has none, since a check cut short is worse than a dear one.
POLICY = {'search': (True, True), 'measure': (False, True), 'done-check': (True, False)}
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
        # A strict YAML reader (GitHub's page) refuses these unquoted; Claude Code does not.
        if re.search(r'^[^"\'].*(:(\s|$)|\s#)|^[#&*!|>%@`\[{]', fm[k]):
            print(f'{stem}: {k} needs quotes in YAML')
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
    no_write, turns = POLICY.get(stem, (False, None))
    if no_write and 'Write' not in denied:
        print(f'{stem}: Write is not in disallowedTools')
    if turns and not re.fullmatch(r'[1-9][0-9]*', fm.get('maxTurns', '')):
        print(f'{stem}: maxTurns {fm.get("maxTurns")!r} is not a positive whole number')
    if turns is False and 'maxTurns' in fm:
        print(f'{stem}: a maxTurns, which cuts a check short')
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
broken search  's/, NotebookEdit//'                                   "NotebookEdit is not in disallowedTools" "a type that may edit notebooks"
broken search  's/^model: sonnet$/model: sonnet\ntools: Read, Grep/'   "a tools allowlist" "a tools allowlist"
broken search  's/^maxTurns: 40$/maxTurns: 40\njust words/'          "not a key: value line" "a frontmatter line that is not key: value"
broken search  's/Write, //'                                          "Write is not in disallowedTools" "search may write"
broken search  '/^maxTurns:/d'                                        "maxTurns None"    "search with no turn limit"
broken search  's/^maxTurns: 40$/maxTurns: 0/'                        "maxTurns '0'"     "a turn limit of 0"
broken search  's/^maxTurns: 40$/max turns: 40/'                     "not a key: value line" "a key with a space"
broken search  's/^description: Find and read /description: Find and read: /'  "description needs quotes in YAML" "a colon and a space in a description"
broken search  's/^description: /description: #/'                     "description needs quotes in YAML" "a description YAML reads as a comment"
# measure's and done-check's own rules, on copies of them.
sed '/^maxTurns:/d' agents/measure.md > "$TMP/measure.md"
o=$(check "$TMP/measure.md" | grep -v '^MODEL ')
[[ "$o" == *"measure: maxTurns None"* ]] && pass "measure with no turn limit" || fail "measure with no turn limit" "got [$o]"
sed 's/^model: opus$/model: opus\nmaxTurns: 10/' agents/done-check.md > "$TMP/done-check.md"
o=$(check "$TMP/done-check.md" | grep -v '^MODEL ')
[[ "$o" == *"a maxTurns, which cuts a check short"* ]] && pass "done-check with a turn limit" || fail "done-check with a turn limit" "got [$o]"
sed 's/Write, //' agents/done-check.md > "$TMP/done-check.md"
o=$(check "$TMP/done-check.md" | grep -v '^MODEL ')
[[ "$o" == *"Write is not in disallowedTools"* ]] && pass "done-check may write" || fail "done-check may write" "got [$o]"
results
