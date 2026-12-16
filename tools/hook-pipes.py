#!/usr/bin/env python3
"""Find pipes in the hooks that can print "Broken pipe" on stderr.

A reader that stops early (grep -q, head) closes the pipe while its writer may
still be writing. Where SIGPIPE is ignored, as on a CI runner, the writer then
prints an error instead of dying quietly. Two rules:

  pipe  every stage before a reader that can stop early sends its stderr to
        /dev/null. One value into one command needs no pipe: `herestr "$x" grep -q re`
        (hooks/lib/command.sh).
  loop  a `while ... done < <(...)` that can leave early (break, continue 2,
        return, exit, deny, block) opens its list with `exec 2>/dev/null;`.

Not seen: jq, which stops early only on JSON it cannot parse; a `| while read`
loop that leaves early; `read x < <(...)`; a function other than head_utf8, deny
and block that stops reading or exits; an early reader inside { }, ( ) or ${ }, or
after another word (command, env); an awk or sed program not in single quotes.

usage: hook-pipes.py FILE...    prints FILE:LINE: RULE: text; exit 1 if any
"""
import re
import sys

JOIN, CASE = '\x01', '\x02'   # a newline that ends no command; the ) of a case pattern
LEAD = re.compile(r'^(?:\s*(?:!|if|then|else|elif|do|time|[A-Za-z_]\w*=\S*)(?=\s))*\s*')
EARLY = re.compile(r'(?:[ef]?grep\b.*?\s(?:-[A-Za-z0-9]*[qmlL]|--(?:quiet|silent|max-count|files-with))'
                   r'|grep\b.*(?:&|(?<![\d&]))>\s*/dev/null'   # GNU grep then stops at its first match
                   r'|head\b|head_utf8\b|read\b)')
QUIET = re.compile(r'2>\s*/dev/null')
LEAVES = re.compile(r'(?<![\w$-])(?:break|continue\s+[2-9]|return|exit|deny|block)(?![\w-])')
WORD = re.compile(r'(?<![\w$-])(while|for|until|select|done)(?![\w-])')


def blank(s):
    """s with quoted text, comments and heredoc bodies blanked, every offset kept, and
    the offsets of single-quoted programs that stop early (awk's exit, sed's q)."""
    out, stops, stack, docs = list(s), set(), [], []

    def wipe(a, b):
        for k in range(a, min(b, len(s))):
            out[k] = JOIN if s[k] == '\n' else ' '

    i, n = 0, len(s)
    while i < n:
        c = s[i]
        if stack and stack[-1] == '"':
            if c == '"':
                stack.pop()
            elif s.startswith('$(', i) and not s.startswith('$((', i):
                stack.append('(')
                i += 1
            else:
                wipe(i, i + (2 if c == '\\' else 1))
                i += c == '\\'
        elif c == '\\':
            wipe(i, i + 2)
            i += 1
        elif c == "'":
            j = i + 1
            while j < n and s[j] != "'":
                j += 2 if s[j] == '\\' and s[i - 1:i] == '$' else 1
            prog = re.sub(r'#[^\n]*|\bEND\s*\{.*', '', s[i + 1:j], flags=re.S)
            if re.search(r'\bexit\b|(?:^|[;{\d$/ ])q\s*(?:[;}]|$)', prog):
                stops.add(i)
            wipe(i + 1, j)
            i = j
        elif c == '"':
            stack.append('"')
        elif c == '#' and (i == 0 or s[i - 1] in ' \t\n;&|('):
            j = s.find('\n', i)
            j = n if j < 0 else j
            wipe(i, j)
            i = j - 1
        elif s.startswith('<<<', i):
            i += 2
        elif re.match(r'<<-?\s*[\'"\\]?\w', s[i:i + 8]):
            m = re.match(r'<<-?\s*[\'"\\]?(\w+)[\'"]?', s[i:])
            docs.append(m.group(1))
            wipe(i, i + m.end())
            i += m.end() - 1
        elif c == '\n' and docs:
            j = i + 1
            while docs and j < n:
                k = s.find('\n', j)
                k = n if k < 0 else k
                if s[j:k].strip() == docs[0]:
                    docs.pop(0)
                wipe(j, k)
                if k < n:
                    out[k] = JOIN if docs else '\n'
                j = k + 1
            i = j - 1
        elif s.startswith('$((', i) or s.startswith('${', i):
            pair, depth, j = ('()' if s[i + 1] == '(' else '{}'), 0, i + 1
            while j < n:
                depth += (s[j] == pair[0]) - (s[j] == pair[1])
                if s[j] == '\\':
                    j += 1
                elif depth == 0:
                    break
                j += 1
            wipe(i, j + 1)
            i = j
        elif c == '(':
            stack.append('(')
        elif c == ')':
            if stack:
                stack.pop()
            else:
                out[i] = CASE
        i += 1
    return ''.join(out), stops


def pipelines(t):
    """[(start, end) of each stage] for each pipeline of two stages or more in blanked text."""
    found = []

    def walk(i):
        stages, a = [], i

        def finish(at):
            if stages:
                found.append(stages + [(a, at)])

        while i < len(t):
            c = t[i]
            if c == '(':
                i = walk(i + 1)
                continue
            if c == ')':
                finish(i)
                return i + 1
            two = t[i:i + 2]
            if c == '|' and two != '||':
                stages.append((a, i))
                a = i + 1
            elif c == '\n' and stages and not t[a:i].strip(' \t\n' + JOIN):
                pass   # `cmd |` goes on below
            elif c == '&' and (t[i - 1:i] in ('>', '<') or two == '&>'):
                pass   # a redirect
            elif c in ';\n`{}&|' + CASE:
                if c != CASE:
                    finish(i)
                i += two in ('||', '&&', ';;')
                stages, a = [], i + 1
            i += 1
        finish(i)
        return i

    i = 0
    while i < len(t):
        i = walk(i)
    return found


def outer(stage):
    """stage without its ( ) groups: a redirect inside one quiets only that."""
    while (less := re.sub(r'\([^()]*\)', '', stage)) != stage:
        stage = less
    return stage


def findings(src):
    t, stops = blank(src)
    line = lambda at: src.count('\n', 0, at) + 1
    text = lambda a, b: ' '.join(src[a:b].split())[:110]
    out = []
    for stages in pipelines(t):
        for k in range(1, len(stages)):
            a, b = stages[k]
            reader = LEAD.sub('', t[a:b].replace(JOIN, ' ')).strip()
            program = re.match(r'(?:LC_ALL=C\s+)?(?:awk|sed)\b', reader) and any(a <= p < b for p in stops)
            if not (program or EARLY.match(reader)):
                continue
            if any(not QUIET.search(outer(t[x:y])) for x, y in stages[:k]):
                a += re.match(r'\s*', src[a:b]).end()   # `cmd |` and the reader on the next line
                out.append((line(a), 'pipe', text(stages[0][0], b)))
                break
    loops = []
    for m in WORD.finditer(t):
        if m.group(1) != 'done':
            loops.append(m)
        elif loops:
            top = loops.pop()
            feed = re.match(r'[ \t]*<[ \t]*<\(\s*(exec 2>/dev/null;)?', t[m.end():])
            if feed and top.group(1) in ('while', 'until') and not feed.group(1) and LEAVES.search(t[top.end():m.start()]):
                out.append((line(m.start()), 'loop', text(m.start(), m.start() + 110)))
    return sorted(set(out))


if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    bad = [(f, *x) for f in sys.argv[1:] for x in findings(open(f, encoding='utf-8').read())]
    for f, n, rule, what in bad:
        print(f'{f}:{n}: {rule}: {what}')
    sys.exit(1 if bad else 0)
