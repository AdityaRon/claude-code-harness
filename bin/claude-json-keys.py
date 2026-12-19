#!/usr/bin/env python3
"""The few keys of ~/.claude.json that Claude Code's /doctor checks, and nothing else.

The guards deny reading ~/.claude.json, which can hold an API key and MCP server
tokens. This prints, as JSON, only:
  installMethod   a short word
  numStartups     an integer
  skillUsage      skill names and their numbers (counts, timestamps)
  pluginUsage     plugin names and their numbers
  mcpServers      the names of the user-scope MCP servers, never their settings
Each value is checked by type, and anything else is left out: a string under the
usage keys, a name that looks like a token, per-project servers. It takes no
arguments, so what it reads and what it prints are fixed.
"""
import json
import os
import re
import sys

NAME = re.compile(r'[A-Za-z0-9][A-Za-z0-9_.@:/+-]{0,63}')
WORD = re.compile(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,31}')
# A name or word with a long unbroken run of letters and digits reads as a
# credential (ghp_..., sk-ant-...), so it is never printed.
LONG_RUN = re.compile(r'[A-Za-z0-9]{24,}')


def safe(s, shape):
    return isinstance(s, str) and shape.fullmatch(s) is not None and LONG_RUN.search(s) is None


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
    out = {}
    if safe(data.get('installMethod'), WORD):
        out['installMethod'] = data['installMethod']
    v = data.get('numStartups')
    if isinstance(v, int) and not isinstance(v, bool):
        out['numStartups'] = v
    for key in ('skillUsage', 'pluginUsage'):
        v = data.get(key)
        if isinstance(v, dict):
            out[key] = {}
            for name, x in v.items():
                y = numbers(x, 1) if safe(name, NAME) else None
                if y is not None and y != {}:
                    out[key][name] = y
    v = data.get('mcpServers')
    if isinstance(v, dict):
        out['mcpServers'] = sorted(n for n in v if safe(n, NAME))
    return out


def main(argv):
    if len(argv) > 1:
        print('usage: claude-json-keys.py (no arguments: it reads ~/.claude.json only)', file=sys.stderr)
        return 2
    try:
        with open(os.path.join(os.path.expanduser('~'), '.claude.json'), 'rb') as f:
            data = json.loads(f.read())
    except (OSError, ValueError, UnicodeDecodeError, RecursionError):
        # A fixed message: the parser's detail helps no one here.
        print('claude-json-keys: ~/.claude.json is missing, unreadable or not JSON', file=sys.stderr)
        return 1
    if not isinstance(data, dict):
        print('claude-json-keys: ~/.claude.json is not a JSON object', file=sys.stderr)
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
