#!/usr/bin/env python3
"""The few keys of ~/.claude.json that Claude Code's /doctor checks, and nothing else.

The guards deny reading ~/.claude.json, which can hold an API key and MCP server
tokens. This prints, as JSON, only:
  installMethod   a short word
  numStartups     an integer
  skillUsage      skill names and their numbers (counts, timestamps)
  pluginUsage     plugin names and their numbers
  mcpServers      the names of the user-scope MCP servers, never their settings
  omitted         how many names under each key were left out, so a short list says so
                  (a field dropped inside a kept entry is not counted)
Each value is checked by type, and anything else is left out: a string under the
usage keys, a name that looks like a token, per-project servers. It takes no
arguments, so what it reads and what it prints are fixed. With CLAUDE_CONFIG_DIR
set, Claude Code keeps its config there and a ~/.claude.json left behind is stale,
so it prints nothing and exits 1.
"""
import json
import os
import re
import stat
import sys

NAME = re.compile(r'[A-Za-z0-9][A-Za-z0-9_.@:/+-]{0,63}')
WORD = re.compile(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,31}')
# A name or word with a long unbroken run of letters and digits, or one that
# starts as a known credential does, reads as a token and is never printed. A
# full-length key is also longer than NAME's 64 characters.
LONG_RUN = re.compile(r'[A-Za-z0-9]{24,}')
TOKEN_PREFIX = re.compile(r'sk-|ghp_|gho_|ghu_|ghs_|ghr_|github_pat_|xox[abprse]-|AKIA|ASIA|eyJ|glpat-|ya29\.|AIza')


def safe(s, shape):
    return (isinstance(s, str) and shape.fullmatch(s) is not None
            and LONG_RUN.search(s) is None and TOKEN_PREFIX.match(s) is None)


def is_number(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool) and v == v and v not in (float('inf'), float('-inf'))


def numbers(v, depth):
    """V if a number; a dict of safe names to numbers, two levels down at most; else None."""
    if is_number(v):
        return v
    if isinstance(v, dict) and depth < 2:
        out = {}
        for k, x in v.items():
            y = numbers(x, depth + 1) if safe(k, NAME) else None
            if y is not None and y != {}:
                out[k] = y
        return out
    return None


def pick(data):
    out, omitted = {}, {}

    def skip(key):
        omitted[key] = omitted.get(key, 0) + 1

    if 'installMethod' in data:
        if safe(data['installMethod'], WORD):
            out['installMethod'] = data['installMethod']
        else:
            skip('installMethod')
    if 'numStartups' in data:
        v = data['numStartups']
        if isinstance(v, int) and not isinstance(v, bool):
            out['numStartups'] = v
        else:
            skip('numStartups')
    for key in ('skillUsage', 'pluginUsage'):
        if key not in data:
            continue
        v = data[key]
        if not isinstance(v, dict):
            skip(key)
            continue
        out[key] = {}
        for name, x in v.items():
            y = numbers(x, 1) if safe(name, NAME) else None
            if y is None or y == {}:
                skip(key)
            else:
                out[key][name] = y
    if 'mcpServers' in data:
        v = data['mcpServers']
        if not isinstance(v, dict):
            skip('mcpServers')
        else:
            out['mcpServers'] = sorted(n for n in v if safe(n, NAME))
            for n in v:
                if not safe(n, NAME):
                    skip('mcpServers')
    if omitted:
        out['omitted'] = omitted
    return out


def read(path):
    """The file's JSON object, or None. A FIFO or device is never opened."""
    if not stat.S_ISREG(os.stat(path).st_mode):
        return None
    with open(path, 'rb') as f:
        data = json.loads(f.read())
    return data if isinstance(data, dict) else None


def main(argv):
    if len(argv) > 1:
        print('usage: claude-json-keys.py (no arguments: it reads ~/.claude.json only)', file=sys.stderr)
        return 2
    if os.environ.get('CLAUDE_CONFIG_DIR'):
        print('claude-json-keys: CLAUDE_CONFIG_DIR is set, and this reads ~/.claude.json only',
              file=sys.stderr)
        return 1
    try:
        data = read(os.path.join(os.path.expanduser('~'), '.claude.json'))
    except (OSError, ValueError, UnicodeDecodeError, RecursionError):
        data = None
    if data is None:
        # A fixed message: the parser's detail helps no one here.
        print('claude-json-keys: ~/.claude.json is missing, not a regular file or not a JSON object',
              file=sys.stderr)
        return 1
    json.dump(pick(data), sys.stdout, indent=1, sort_keys=True)
    print()
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv))
    except Exception:   # a traceback could quote a value
        print('claude-json-keys: failed', file=sys.stderr)
        sys.exit(1)
