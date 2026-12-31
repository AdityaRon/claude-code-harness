#!/usr/bin/env python3
"""What Claude Code spent, read from the local transcripts.

  bin/spend-report.py                         the last 7 days: totals, sessions, subagents
  bin/spend-report.py --since 2026-10-23T19:00 --until 2026-10-26T08:00
  bin/spend-report.py --since 24h --tick-prompt "comms-hub tick" --max-ticks 3
  bin/spend-report.py --since 7d --turns      every turn: what started it and what it cost

Every assistant record in ~/.claude/projects/**/*.jsonl (subagents' included) is
counted once, by message id and request id, and priced at PRICES below: API list
prices in USD. On a subscription they are what the usage would have cost at those
prices, not a bill. An advisor consulted inside a call is priced at its own model,
from the call's `usage.iterations`; the call's top-level usage leaves it out. Its
calls, fresh tokens and cost are also given by caller, main sessions and subagents
apart (`advisor_by` in --json).

Subagents by type: each subagent's own calls (an advisor inside one is in the advisor line)
by its agent type and model, split by whether the call that spawned it named a model (a
type's own model applies only when it named none) or its meta file predates that flag.
`general-purpose with no model named` is the spend the harness's agent types (agents/) are
meant to move. Redo by type: a spawn is judged once it ended 30 min before the window's end
and the Agent call that started it is found; it is redone when a later spawn from the same
transcript starts after it ended, within 30 min, with the same label, or with a label at
least half the same words on a higher model (haiku < sonnet < opus < fable). Parallel
spawns never pair. A type is read only at 50 judged and 6 redone; --max-redo PCT alerts on
a type other than general-purpose read over PCT. Labels are compared, never printed. In
--json: `subagent_types` (type, model: named / not named / unknown), `general_purpose_not_named`,
`named_flags_seen` (false when subagents ran in the window and none carries the flags, as a
rename upstream would make it; null when none ran), `redo` (type: judged, redone, unfinished, no_parent, armed).

Each call splits into input, output, cache read and cache write. A rewrite is a
call, after a transcript's first, that wrote at least half of a context of 20k
tokens or more: the cache had expired or changed under it. Each rewrite gets a
cause, from the call before it in the same transcript file:
  compaction  a compact_boundary record lies between the two calls;
  ttl-gap     otherwise, more than the file's cache TTL passed between them;
  other       neither.
A file's TTL is that of the majority of its cache-write tokens: 1 h, or 5 min
(the API default, and what a write that names no TTL is priced at). Not the
previous call's: one that only read the cache says nothing about the TTL.
A `<synthetic>` record (written when not logged in, the login expired or the API
was unreachable) is no call: it is left out, and a tick that got only those is
counted as failed. A call copied into a forked or resumed transcript keeps its
place in each file's own chain, so a gap is measured from the call before it in
that file; its cost is still counted once.
Away spend is what ran when no prompt had been typed in any session for --away
minutes, such as a loop's ticks overnight or a subagent still running after you left.

Restarts: what a cold cache cost when work resumed. Each ttl-gap rewrite is put in a
bucket by its idle gap (to 1 h, 1-3 h, 3-10 h, 10 h+; each up to and including its top)
and priced over reading the same tokens warm: its cache write less a cache read of them.
A burst is a run of main-session ttl-gap rewrites each within 20 min of the one before,
from two sessions or more, as when several sessions are resumed together. A compaction
in a main session after its TTL lapsed re-reads the history uncached in a call no
transcript records: counted from compactMetadata.preTokens and estimated at the input
price and speed of the call before it. It is timed from its boundary's timestamp, which
does not say whether that is when the compaction began or ended. A boundary is counted in
its own transcript file, on that file's TTL: one copied into a forked or resumed
transcript counts once per copy, and a copy can count where its original did not. Ones with precomputed: true, and ones with no
preTokens or an unpriced model, are counted apart. The cost over warm is an upper bound:
tokens new to a turn are written even with a warm cache. In --json, `restarts` holds the
same: `gaps` by main/subagents and bucket (calls, tokens, excess), `bursts` (count,
sessions in each, excess) and `idle_compactions` (count, tokens, estimate, precomputed,
unsized).

--snapshot keeps a week's totals for harness-checkup's week-over-week lines: it writes
each of the last two closed local weeks (Monday 00:00 to Monday 00:00) that DIR lacks as
DIR/<ISO year>-W<week>.json. It rewrites a saved week, however old, in one case: a model
the week left unpriced is in the price table now. First the week is totalled with every model
it left unpriced still left out, at today's prices. If that finds fewer calls, dollars or
unpriced calls than were saved (transcripts gone since, a --prices file not given this time, or
a price lowered), the saved totals stay and the week's `not_redone` names the models, so they
are not tried again; delete that field to retry, once the transcripts or the --prices file are
back. A session lost while calls worth as much were copied in does not show: a saved week names
no session to compare. A file holds the --json totals
(total, advisor, advisor_calls, advisor_fresh_tokens, away, subagent_total, unpriced,
rewrite_causes, restarts, calls, priced), counts of sessions, subagents, turns and turns whose first call was a ttl-gap
rewrite: no session id, project or prompt. The weeks it writes are read from the
transcripts once; a turn counts in the week it was typed in, even when its first call came
after that week's end. harness-update.sh runs it on every run, --check included; with both
weeks there and none to redo it reads no transcript.

--max-rewrites counts only the rewrites a compact window does not explain (ttl-gap
and other: the cache went cold or broke); compactions still show in each row's split.
In --json a session's or subagent's `rewrites` is every rewrite, `rewrite_causes`
its split by cause.

Exit status: 0; 1 when a --max-* limit is passed (each printed as ALERT); 2 on a
bad argument or a file it cannot read or write, named on stderr. --snapshot exits 0
whatever a --max-* limit says.
"""
import argparse, bisect, collections, copy, datetime as dt, glob, json, math, os, re, sys

PRICED = '2026-12-30'
# model: input, output, cache read, in USD per million tokens. A cache write costs
# 1.25x input with the 5-minute TTL and 2x with the 1-hour one; fast mode doubles all.
PRICES = {
    'claude-fable-5-2': (8, 40, 0.20), 'claude-mythos-5-2': (8, 40, 0.20),
    'claude-fable-5-1': (10, 50, 0.25), 'claude-mythos-5-1': (10, 50, 0.25),
    'claude-fable-5': (10, 50, 1.00), 'claude-mythos-5': (10, 50, 1.00),
    'claude-opus-5-6': (4, 20, 0.20), 'claude-opus-5-5': (4, 20, 0.20), 'claude-opus-5': (5, 25, 0.50),
    'claude-opus-4-8': (5, 25, 0.50), 'claude-opus-4-7': (5, 25, 0.50), 'claude-opus-4-6': (5, 25, 0.50),
    'claude-sonnet-5-6': (2, 10, 0.10), 'claude-sonnet-5-5': (2, 10, 0.10), 'claude-sonnet-5': (2, 10, 0.20), 'claude-sonnet-4-6': (3, 15, 0.30),
    'claude-haiku-5-5': (0.10, 0.50, 0.01), 'claude-haiku-4-5': (1, 5, 0.10),
}
# Claude Haiku 5.5 costs more once the prompt passes 100k tokens.
TIERS = {'claude-haiku-5-5': (100_000, (0.50, 2.50, 0.05))}
BUCKETS = ('input', 'output', 'read', 'write')
REWRITE_MIN = 20_000
CAUSES = ('ttl-gap', 'compaction', 'other')
TTL_1H, TTL_5M = dt.timedelta(hours=1), dt.timedelta(minutes=5)
# Idle-gap buckets of a ttl-gap rewrite: name, top (inclusive); the last has none.
GAPS = (('to 1 h', TTL_1H), ('1-3 h', dt.timedelta(hours=3)), ('3-10 h', dt.timedelta(hours=10)), ('10 h+', None))
BURST = dt.timedelta(minutes=20)
# Raised when a snapshot count changes its definition: harness-checkup names a pair of weeks
# written by different versions. 2: turns count peer messages and other non-human prompts
# (a peer's or a task notification's turn), not only typed and scheduled ones.
SNAPSHOT_VERSION = 2


def when(s, now):
    """`7d`, `24h`, `90m`, or an ISO date or time (local when it names no zone)."""
    m = re.fullmatch(r'(\d+)([dhm])', s)
    if m:
        return now - dt.timedelta(**{dict(d='days', h='hours', m='minutes')[m[2]]: int(m[1])})
    t = dt.datetime.fromisoformat(s)
    return t if t.tzinfo else t.astimezone()


def stamp(s):
    try:
        return dt.datetime.fromisoformat(s.replace('Z', '+00:00'))
    except (AttributeError, ValueError):
        return None


def undated(model):
    """The model's name in the price table: without a -YYYYMMDD at its end."""
    return re.sub(r'-\d{8}$', '', model or '')


def price_table(args):
    prices = dict(PRICES)
    if args.prices:
        prices.update({k: tuple(v) for k, v in json.load(open(args.prices)).items()})
    for m in getattr(args, 'leave_out', ()):   # snapshot()'s, for a week as it was saved
        prices.pop(undated(m), None)
    return prices


def price(model, usage, prices):
    """Cost of one usage block, split into BUCKETS; None when the model is not in the table."""
    model = undated(model)
    if model not in prices:
        return None
    i, o, r = prices[model]
    cw = usage.get('cache_creation_input_tokens') or 0
    ctx = (usage.get('input_tokens') or 0) + cw + (usage.get('cache_read_input_tokens') or 0)
    if model in TIERS and ctx > TIERS[model][0]:
        i, o, r = TIERS[model][1]
    if usage.get('speed') == 'fast':
        i, o, r = 2 * i, 2 * o, 2 * r
    w1 = (usage.get('cache_creation') or {}).get('ephemeral_1h_input_tokens') or 0
    return {'input': (usage.get('input_tokens') or 0) * i / 1e6,
            'output': (usage.get('output_tokens') or 0) * o / 1e6,
            'read': (usage.get('cache_read_input_tokens') or 0) * r / 1e6,
            'write': ((cw - w1) * 1.25 + w1 * 2) * i / 1e6}


def call_cost(model, usage, prices, unpriced):
    """The call's own cost and its advisor's, each split into BUCKETS."""
    own, adv = dict.fromkeys(BUCKETS, 0.0), dict.fromkeys(BUCKETS, 0.0)
    for it in usage.get('iterations') or [dict(usage, type='message')]:
        is_adv = it.get('type') == 'advisor_message'
        m = it.get('model') if is_adv else model
        c = price(m, dict(it, speed=usage.get('speed')), prices)
        if c is None:
            unpriced[m or '?'] += 1
            continue
        for k in BUCKETS:
            (adv if is_adv else own)[k] += c[k]
    return own, adv


def where(path, root):
    """(session id, agent id or '', project dir) of a transcript."""
    rel = os.path.relpath(path, root).split(os.sep)
    stem = os.path.basename(path)[:-len('.jsonl')]
    if 'subagents' in rel[2:-1]:   # in it, or in a folder below it
        sid = rel[rel.index('subagents', 2) - 1]
        return sid, stem[len('agent-'):] if stem.startswith('agent-') else stem, rel[0]
    return stem, '', rel[0]


def human(d):
    if d.get('isMeta') or d.get('isCompactSummary'):
        return False
    return (d.get('origin') or {}).get('kind') == 'human' or d.get('turnOrigin') == 'human'


def origin_kind(d):
    """The kind a turn was started by, as recorded; a cron or /loop fire is 'scheduled' first."""
    if d.get('scheduledFireId'):
        return 'scheduled'
    return (d.get('origin') or {}).get('kind') or d.get('turnOrigin') or 'unknown'


# The brief's four origins; any other kind (sdk, unknown, system) is 'other', its kinds named.
ORIGINS = {'scheduled': 'tick', 'peer': 'peer', 'human': 'user',
           'task-notification': 'task notification', 'task_notification': 'task notification'}
ORIGIN_ORDER = ('tick', 'peer', 'user', 'task notification', 'other')
ACTS = ('send', 'route', 'spawn', 'react')


def act_of(tool):
    """What a tool call does for a turn's outcome, by the name after its last '__': route
    (SendMessage, to a peer session or to resume a subagent alike), spawn (Agent, Task), send
    (a tool sending, scheduling or posting a message) or react (one adding a reaction); else None."""
    n = tool.rsplit('__', 1)[-1]
    if n == 'SendMessage':
        return 'route'
    if n in ('Agent', 'Task'):
        return 'spawn'
    if n.endswith(('send_message', 'schedule_message', 'post_message')):
        return 'send'
    if n == 'slack_react' or n.endswith('add_reaction'):
        return 'react'
    return None


def prompt_of(d):
    """(kind, text) of a user record that starts a turn, or None for a tool result.
    A /loop or cron fire is recorded isMeta with a scheduledFireId: dropping every
    isMeta prompt counted 0 ticks and $0.00 on every run, so the tick alert never fired.
    A message from a peer session is recorded isMeta too, with origin kind peer: dropping
    it charged each peer-started turn to the turn before."""
    c = (d.get('message') or {}).get('content')
    if isinstance(c, list):
        if not c or not isinstance(c[0], dict) or c[0].get('type') == 'tool_result':
            return None
        c = ' '.join(b.get('text', '') for b in c if isinstance(b, dict) and b.get('type') == 'text')
    # Of the other isMeta records only a peer's message starts a turn (by origin kind or turnOrigin):
    # reminders and skill bodies carry neither, and arrive inside a turn.
    by = (d.get('origin') or {}).get('kind') or d.get('turnOrigin')
    if not isinstance(c, str) or (d.get('isMeta') and not d.get('scheduledFireId') and by != 'peer') \
            or d.get('isCompactSummary'):
        return None
    return origin_kind(d), ' '.join(c.split())


def agent_meta(path):
    """A subagent's meta file, as far as this report reads it: its type, the label its caller
    wrote (compared, never printed), whether the spawn named a model, whether it finished, and
    the id of the Agent call that spawned it. Anything else, or a missing file, reads as unknown."""
    try:
        m = json.load(open(path))
    except (OSError, ValueError):
        m = {}
    m = m if isinstance(m, dict) else {}
    s = lambda v: v if isinstance(v, str) else ''
    return {'type': s(m.get('agentType')), 'label': s(m.get('description')).strip().lower(),
            # True: the call named a model; False: it named none; None: a meta file older than the flags.
            'named': True if m.get('launchedOnNamedModel') is True else
                     False if m.get('modelNotNamed') is True or m.get('launchedWithDefaults') is True else None,
            'finished': m.get('finished') if isinstance(m.get('finished'), bool) else None,
            'use': s(m.get('toolUseId'))}


REDO_GAP = dt.timedelta(minutes=30)
REDO_MIN = (50, 6)   # spawns judged and redone before a type's rate is read
RANKS = (('fable', 4), ('opus', 3), ('sonnet', 2), ('haiku', 1))


def model_rank(model):
    return next((r for n, r in RANKS if n in (model or '')), 0)


def redoes(a, b):
    """Whether spawn b redoes spawn a: the same label on any model, or a label at least half
    the same words (Jaccard over lower-case words) on a higher-ranked model."""
    if a['label'] and a['label'] == b['label']:
        return True
    if model_rank(b['model']) <= model_rank(a['model']):
        return False
    wa, wb = (set(re.findall(r'[a-z0-9]+', x['label'])) for x in (a, b))
    return bool(wa and wb) and 2 * len(wa & wb) >= len(wa | wb)


def redo_counts(spawns, until):
    """Per agent type: spawns judged, redone, unfinished and not redone, and with no parent found.
    A spawn is judged when it ended REDO_GAP or more before `until` and the call that spawned it
    was found. It is redone when a later spawn from the same file starts after it ended, within
    REDO_GAP, and redoes() it. Parallel spawns never pair: the second starts before the first ends."""
    out = collections.defaultdict(lambda: {'judged': 0, 'redone': 0, 'unfinished': 0, 'no_parent': 0})
    by_parent = collections.defaultdict(list)
    for sp in spawns:
        if sp['parent']:
            by_parent[sp['parent']].append(sp)
    for sp in spawns:
        o = out[sp['type'] or '(no type)']
        if not sp['parent']:
            o['no_parent'] += 1
            continue
        if sp['end'] > until - REDO_GAP:
            continue
        o['judged'] += 1
        if any(sp['end'] < b['start'] <= sp['end'] + REDO_GAP and redoes(sp, b) for b in by_parent[sp['parent']]):
            o['redone'] += 1
        elif sp['finished'] is False:
            o['unfinished'] += 1
    for o in out.values():
        o['armed'] = o['judged'] >= REDO_MIN[0] and o['redone'] >= REDO_MIN[1]
    return dict(out)


def load(root, oldest):
    """Every transcript written since `oldest`: calls, prompts, agent types, the times of
    each file's compact_boundary records, and those records' time, file and metadata."""
    chain, synth, compacts, tools, spawned = {}, {}, [], collections.defaultdict(dict), {}
    prompts, agents, bounds = collections.defaultdict(list), {}, collections.defaultdict(list)
    for path in sorted(glob.glob(os.path.join(root, '**', '*.jsonl'), recursive=True)):
        try:
            if os.path.getmtime(path) < oldest.timestamp():
                continue
            fh = open(path, errors='replace')
        except OSError:
            continue
        sid, aid, project = where(path, root)
        if aid:
            agents[(sid, aid)] = agent_meta(path[:-len('.jsonl')] + '.meta.json')
        with fh:
            for line in fh:
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                t = stamp(d.get('timestamp'))
                if t is None:
                    continue
                if d.get('type') == 'system' and d.get('subtype') == 'compact_boundary':
                    bounds[path].append(t)
                    cm = d.get('compactMetadata') if isinstance(d.get('compactMetadata'), dict) else {}
                    pre = cm.get('preTokens')
                    compacts.append({'t': t, 'path': path, 'aid': aid,
                                     'pre': pre if type(pre) is int and pre > 0 else 0,
                                     'precomputed': cm.get('precomputed') is True})
                    continue
                if d.get('type') == 'user' and not aid:
                    p = prompt_of(d)
                    if p:
                        prompts[sid].append((t, p[0], p[1], human(d)))
                    continue
                m = d.get('message') if d.get('type') == 'assistant' else None
                if not isinstance(m, dict) or not m.get('id') or not isinstance(m.get('usage'), dict):
                    continue
                key = (m['id'], d.get('requestId'))
                content = m.get('content')
                for b in content if isinstance(content, list) else []:
                    if isinstance(b, dict) and b.get('type') == 'tool_use' and isinstance(b.get('name'), str):
                        # By its id: a call's streamed records, and a fork's copy, repeat a tool use;
                        # three Agent calls in one message are three. One with no string id counts
                        # once per name in its call.
                        tid = b.get('id')
                        tools[key][tid if isinstance(tid, str) and tid else ('no id', b['name'])] = b['name']
                        if b['name'] in ('Agent', 'Task') and isinstance(tid, str) and tid:
                            # The file that made the call; a fork's copy of it sorts after its parent.
                            spawned.setdefault(tid, path)
                if m.get('model') == '<synthetic>':
                    if not aid:
                        synth[key] = (t, sid)
                    continue
                # A streamed message is logged once per content block; the last
                # one carries the final output count.
                k = (key, path)
                if k in chain and (m['usage'].get('output_tokens') or 0) < (chain[k]['usage'].get('output_tokens') or 0):
                    continue
                chain[k] = {'t': t, 'model': m.get('model'), 'usage': m['usage'], 'sid': sid, 'aid': aid,
                            'project': project, 'path': path}
    for v in prompts.values():
        v.sort(key=lambda p: p[0])
    for v in bounds.values():
        v.sort()
    # One copy of a call carries its cost; every copy sits in its own file's chain.
    # A main transcript's copy first: a fork subagent's first line repeats its
    # parent's call, which belongs to the parent's turn. Then the most output.
    rank = lambda c: (not c['aid'], c['usage'].get('output_tokens') or 0)
    best = {}
    for (key, _), c in chain.items():
        if key not in best or rank(c) >= rank(best[key]):
            best[key] = c
    for (key, _), c in chain.items():
        c['counted'] = False
        c['tools'] = list(tools.get(key, {}).values())
    for c in best.values():
        c['counted'] = True
    for a in agents.values():
        a['parent'] = spawned.get(a['use'])
    return list(chain.values()), list(synth.values()), prompts, agents, bounds, compacts


def written(u):
    """(cache-write tokens, of them 1 h). A write that names no TTL is the API's 5 min."""
    cw = u.get('cache_creation_input_tokens') or 0
    return cw, min(cw, (u.get('cache_creation') or {}).get('ephemeral_1h_input_tokens') or 0)


def file_ttls(calls):
    """{path: TTL}: 1 h where most of the file's cache-write tokens were 1 h writes, else 5 min."""
    w = collections.defaultdict(lambda: [0, 0])
    for c in calls:
        cw, w1 = written(c['usage'])
        w[c['path']][0] += cw - w1
        w[c['path']][1] += w1
    return {p: TTL_1H if w1 > w5 else TTL_5M for p, (w5, w1) in w.items()}


def cause(prev_t, t, ttl, bounds):
    """Why a rewrite at `t` rewrote, from the call before it at `prev_t` in the same file."""
    i = bisect.bisect_right(bounds, prev_t)
    if i < len(bounds) and bounds[i] <= t:
        return 'compaction'
    return 'ttl-gap' if t - prev_t > ttl else 'other'


def gap_bucket(gap):
    for name, top in GAPS:
        if top is None or gap <= top:
            return name


def over_warm(c, prices):
    """A rewrite's cache write less a warm read of the same tokens, at its model's prices and
    the tier of its whole context. An upper bound: tokens new to the turn are written warm too."""
    warm = price(c['model'], {'cache_read_input_tokens': c['ctx'], 'speed': c['usage'].get('speed')}, prices)
    return c['own']['write'] - warm['read'] * c['written'] / c['ctx'] if warm else 0.0


def bursts(rewrites):
    """Runs of (time, session, cost) each within BURST of the one before, from two sessions or more."""
    runs, run = [], []
    for r in sorted(rewrites, key=lambda r: r[0]):
        if run and r[0] - run[-1][0] > BURST:
            runs.append(run)
            run = []
        run.append(r)
    runs.append(run)
    return [r for r in runs if len({s for _, s, _ in r}) >= 2]


def idle_compactions(compacts, calls, ttls, since, until, prices):
    """Compactions in main sessions after the file's TTL lapsed: count, history tokens and
    their estimated uncached cost; those precomputed, and those with no preTokens or no price
    for the call before, apart. Each file's boundaries are its own, judged on its TTL: one
    copied into a fork counts once per copy."""
    by_path = collections.defaultdict(list)
    for c in calls:
        by_path[c['path']].append(c)
    out = {'count': 0, 'tokens': 0, 'estimate': 0.0, 'precomputed': 0, 'unsized': 0}
    for b in compacts:
        if b['aid'] or not since <= b['t'] < until:
            continue
        chain = by_path.get(b['path'], [])
        i = bisect.bisect_left([c['t'] for c in chain], b['t'])
        if i == 0 or b['t'] - chain[i - 1]['t'] <= ttls[b['path']]:
            continue
        prev = chain[i - 1]
        p = price(prev['model'], {'input_tokens': b['pre'], 'speed': prev['usage'].get('speed')}, prices)
        if b['precomputed']:
            out['precomputed'] += 1
        elif not b['pre'] or p is None:
            out['unsized'] += 1
        else:
            out['count'] += 1
            out['tokens'] += b['pre']
            out['estimate'] += p['input']
    return out


def toks(n):
    return f'{n / 1e6:.1f}M' if n >= 1e6 else f'{n / 1e3:.0f}k' if n >= 1e3 else str(n)


def add(acc, c):
    for k in BUCKETS:
        acc[k] += c[k]


def total(acc):
    return sum(acc[k] for k in BUCKETS)


def share(acc):
    t = total(acc)
    return round(100 * acc['write'] / t) if t else 0


def split(s):
    """A row's rewrites by cause, as ' rewrites 13 (ttl-gap 3, compaction 9, other 1)'; '' when there are none."""
    if not s['rewrites']:
        return ''
    return f" rewrites {s['rewrites']} (" + ', '.join(f"{k} {s['rewrite_causes'][k]}" for k in CAUSES) + ')'


def cold(s):
    """Rewrites that cost money a compact window does not explain: the cache lapsed or broke."""
    return s['rewrites'] - s['rewrite_causes']['compaction']


def first_cause(turn):
    """The cause of the rewrite a turn's first call made, or 'none'."""
    return turn['first'] and turn['first']['cause'] or 'none'


def report(args, now, emit=True, data=None):
    """data: load()'s result, when the caller read the transcripts once for several windows;
    report() writes into its calls, so each window gets its own copy."""
    since, until = when(args.since, now), when(args.until, now) if args.until else now
    away = dt.timedelta(minutes=args.away)
    calls, synth, prompts, agents, bounds, compacts = data if data is not None else load(args.root, since - away)
    prices = price_table(args)
    typed = sorted(p[0] for ps in prompts.values() for p in ps if p[3])
    starts = {sid: [p[0] for p in ps] for sid, ps in prompts.items()}
    unpriced = collections.Counter()
    calls.sort(key=lambda c: (c['path'], c['t']))
    ttls, prev, rows = file_ttls(calls), {}, []
    for c in calls:
        u = c['usage']
        cw = u.get('cache_creation_input_tokens') or 0
        ctx = (u.get('input_tokens') or 0) + cw + (u.get('cache_read_input_tokens') or 0)
        p = prev.get(c['path'])
        c['rewrite'] = p is not None and ctx >= REWRITE_MIN and cw * 2 >= ctx
        c['cause'] = cause(p['t'], c['t'], ttls[c['path']], bounds.get(c['path'], [])) if c['rewrite'] else ''
        c['gap'] = c['t'] - p['t'] if p else None
        c['ttl'] = ttls[c['path']]
        prev[c['path']] = c
        c['ctx'] = ctx
        c['written'] = cw
        if not c['counted'] or not since <= c['t'] < until:
            continue
        c['own'], c['adv'] = call_cost(c['model'], u, prices, unpriced)
        i = bisect.bisect_right(typed, c['t'])
        c['away'] = i == 0 or c['t'] - typed[i - 1] > away
        rows.append(c)

    def acc():
        return dict.fromkeys(BUCKETS, 0.0)

    tot, adv, away_acc = acc(), acc(), acc()
    # Advisor consultations and the tokens each sent fresh (input and cache writes, not cache reads).
    adv_by = {g: {'calls': 0, 'fresh_tokens': 0, 'cost': acc()} for g in ('main', 'subagents')}
    sessions = collections.defaultdict(lambda: {'cost': acc(), 'calls': 0, 'rewrites': 0, 'rewrite_causes': dict.fromkeys(CAUSES, 0), 'away': 0.0, 'project': ''})
    subs = collections.defaultdict(lambda: {'cost': acc(), 'calls': 0, 'rewrites': 0, 'rewrite_causes': dict.fromkeys(CAUSES, 0), 'away': 0.0, 'first': None})
    turns = collections.defaultdict(lambda: {'cost': acc(), 'calls': 0, 'ctx': 0, 'first': None, 'synthetic': 0,
                                             'read': 0, 'acts': collections.Counter(), 'act_tools': collections.Counter()})
    # Cache-write tokens, and each cause's rewrite calls and tokens, main sessions and subagents apart.
    causes = {g: {'written': 0, **{k: {'calls': 0, 'tokens': 0} for k in CAUSES}} for g in ('main', 'subagents')}
    gaps = {g: {b: {'calls': 0, 'tokens': 0, 'excess': 0.0} for b, _ in GAPS} for g in ('main', 'subagents')}
    cold_main = []
    for c in rows:
        g = causes['subagents' if c['aid'] else 'main']
        g['written'] += c['written']
        if c['cause']:
            g[c['cause']]['calls'] += 1
            g[c['cause']]['tokens'] += c['written']
        if c['cause'] == 'ttl-gap':
            b = gaps['subagents' if c['aid'] else 'main'][gap_bucket(c['gap'])]
            b['calls'] += 1
            b['tokens'] += c['written']
            b['excess'] += over_warm(c, prices)
            if not c['aid']:
                cold_main.append((c['t'], c['sid'], over_warm(c, prices)))
        both = {k: c['own'][k] + c['adv'][k] for k in BUCKETS}
        add(tot, c['own'])
        add(adv, c['adv'])
        a = adv_by['subagents' if c['aid'] else 'main']
        add(a['cost'], c['adv'])
        for it in c['usage'].get('iterations') or []:
            if isinstance(it, dict) and it.get('type') == 'advisor_message':
                a['calls'] += 1
                a['fresh_tokens'] += (it.get('input_tokens') or 0) + (it.get('cache_creation_input_tokens') or 0)
        if c['away']:
            add(away_acc, both)
        s = sessions[c['sid']]
        s['project'] = s['project'] or c['project']
        for r in [s] + ([subs[(c['sid'], c['aid'])]] if c['aid'] else []):
            add(r['cost'], both)
            r['calls'] += 1
            r['rewrites'] += c['rewrite']
            if c['cause']:
                r['rewrite_causes'][c['cause']] += 1
            r['away'] += total(both) if c['away'] else 0
        if c['aid']:
            sub = subs[(c['sid'], c['aid'])]
            sub['first'] = min(sub['first'] or c['t'], c['t'])
            continue
        j = bisect.bisect_right(starts.get(c['sid'], []), c['t']) - 1
        if j >= 0:
            tr = turns[(c['sid'], j)]
            add(tr['cost'], both)
            tr['calls'] += 1
            tr['ctx'] = max(tr['ctx'], c['ctx'])
            tr['read'] += c['usage'].get('cache_read_input_tokens') or 0
            for name in c['tools']:
                a_ = act_of(name)
                if a_:
                    tr['acts'][a_] += 1
                    tr['act_tools'][name] += 1
            if tr['first'] is None or c['t'] < tr['first']['t']:
                tr['first'] = c

    for t, sid in synth:
        j = bisect.bisect_right(starts.get(sid, []), t) - 1
        if j >= 0 and since <= t < until:
            turns[(sid, j)]['synthetic'] += 1
    alerts, out = [], []
    adv_calls, adv_fresh = (sum(a[k] for a in adv_by.values()) for k in ('calls', 'fresh_tokens'))
    grand = {k: tot[k] + adv[k] for k in BUCKETS}
    loc = lambda t: t.astimezone().strftime('%Y-%m-%d %H:%M')
    out.append(f"window {loc(since)} to {loc(until)} (local); {len({c['path'] for c in rows})} transcripts, "
               f"{len(rows)} calls; API list prices of {PRICED}, USD")
    out.append(f"total ${total(grand):.2f}: input ${tot['input']:.2f}, output ${tot['output']:.2f}, "
               f"cache read ${tot['read']:.2f}, cache write ${tot['write']:.2f} ({share(grand)}% writes), "
               f"advisor ${total(adv):.2f}"
               + (f" ({adv_calls} calls, {toks(adv_fresh // adv_calls)} fresh tokens each)" if adv_calls else ''))
    if adv_calls:
        out.append('  advisor called from: ' + '; '.join(
            f"{name} ${total(a['cost']):.2f}" + (f", {a['calls']} calls, {toks(a['fresh_tokens'] // a['calls'])} fresh tokens each" if a['calls'] else '')
            for name, a in (('main sessions', adv_by['main']), ('subagents', adv_by['subagents']))))
    if unpriced:
        out.append('unpriced, so left out of every total: ' + ', '.join(f'{m} ({n} calls)' for m, n in unpriced.most_common()))
    out.append(f"away (no prompt typed in the {args.away} min before): ${total(away_acc):.2f} "
               f"in {sum(c['away'] for c in rows)} calls")
    if args.max_away is not None and total(away_acc) > args.max_away:
        alerts.append(f"away spend ${total(away_acc):.2f} is over --max-away ${args.max_away:.2f}")
    out.append('rewrites by cause: calls, cache-write tokens, share of all cache-write tokens '
               '(ttl-gap: after the cache TTL lapsed; compaction: after a compact_boundary)')
    for name, g in (('main sessions', causes['main']), ('subagents', causes['subagents'])):
        out.append(f"  {name + ':':14s} {toks(g['written'])} written; " + ', '.join(
            f"{k} {g[k]['calls']} calls {toks(g[k]['tokens'])} "
            f"({100 * g[k]['tokens'] / g['written'] if g['written'] else 0:.0f}%)" for k in CAUSES))
    runs = bursts(cold_main)
    restarts = {'gaps': gaps,
                'bursts': {'count': len(runs), 'sessions': sorted(len({s for _, s, _ in r}) for r in runs),
                           'excess': sum(x for r in runs for _, _, x in r)},
                'idle_compactions': idle_compactions(compacts, calls, ttls, since, until, prices)}
    out.append('restarts: ttl-gap rewrites by idle gap: calls, cache-write tokens, cost over reading them warm')
    for name, g in (('main sessions', gaps['main']), ('subagents', gaps['subagents'])):
        out.append(f"  {name + ':':14s} " + ', '.join(
            f"{b} {g[b]['calls']} calls {toks(g[b]['tokens'])} ${g[b]['excess']:.2f}" for b, _ in GAPS))
    rb = restarts['bursts']
    out.append(f"  bursts (main-session ttl-gap rewrites each within {BURST.seconds // 60} min of the one before, "
               f"from 2 sessions or more): {rb['count']}"
               + (f", up to {max(rb['sessions'])} sessions, ${rb['excess']:.2f} over warm" if rb['count'] else ''))
    ic = restarts['idle_compactions']
    out.append(f"  compactions in main sessions after the TTL lapsed: {ic['count']}, {toks(ic['tokens'])} tokens of "
               f"history read uncached, est. ${ic['estimate']:.2f} at input prices, in no transcript call; "
               f"{ic['precomputed']} more precomputed, {ic['unsized']} more with no preTokens or an unpriced model")

    out.append('\nsessions: cost, calls, write share, rewrites, spent away, session, project')
    for sid, s in sorted(sessions.items(), key=lambda kv: -total(kv[1]['cost']))[:args.top]:
        out.append(f"  ${total(s['cost']):8.2f} {s['calls']:5d} {share(s['cost']):3d}% {s['rewrites']:3d} "
                   f"${s['away']:7.2f}  {sid[:8]}  {s['project']}{split(s)}")
    out.append('\nsubagents: cost, calls, write share, rewrites, spent away, started, session/agent, type')
    for (sid, aid), s in sorted(subs.items(), key=lambda kv: -total(kv[1]['cost']))[:args.top]:
        out.append(f"  ${total(s['cost']):8.2f} {s['calls']:5d} {share(s['cost']):3d}% {s['rewrites']:3d} "
                   f"${s['away']:7.2f}  {loc(s['first'])}  {sid[:8]}/{aid[:8]}  {agents.get((sid, aid), {}).get('type', '')}{split(s)}")
    # By agent type and model, split by whether the spawn named a model: a type's own model
    # applies only when the call names none. Then each type's redo count (redo_counts).
    types = collections.defaultdict(lambda: collections.defaultdict(lambda: {'named': 0.0, 'not named': 0.0, 'unknown': 0.0}))
    spans = {}
    for c in rows:
        if not c['aid']:
            continue
        k = (c['sid'], c['aid'])
        a = agents.get(k) or agent_meta('')
        # Its own cost: an advisor inside the call is priced at another model, in the advisor line.
        types[a['type'] or '(no type)'][c['model'] or '?'][
            {True: 'named', False: 'not named', None: 'unknown'}[a['named']]] += total(c['own'])
        sp = spans.get(k)
        if sp is None:
            spans[k] = {**a, 'parent': a.get('parent'), 'start': c['t'], 'end': c['t'], 'model': c['model']}
        else:
            sp['end'] = max(sp['end'], c['t'])
    gp_unnamed = sum(v['not named'] for v in types.get('general-purpose', {}).values())
    # None when no subagent ran: nothing to say, and not the rename signal.
    flags_seen = any(sp['named'] is not None for sp in spans.values()) if spans else None
    redo = redo_counts(list(spans.values()), until)
    if types:
        out.append('\nsubagents by type and model, their own calls: cost when the spawn named a model, when it '
                   'named none (only then does the type\'s own model apply), and unknown (a meta file older than '
                   'that flag)')
        for t_, ms in sorted(types.items(), key=lambda kv: -sum(sum(v.values()) for v in kv[1].values())):
            for m_, v in sorted(ms.items(), key=lambda kv: -sum(kv[1].values())):
                out.append(f"  {t_:18s} {m_:20s} named ${v['named']:.2f}, named none ${v['not named']:.2f}, "
                           f"unknown ${v['unknown']:.2f}")
        out.append(f"general-purpose with no model named: ${gp_unnamed:.2f} (the spend this harness's agent types "
                   "are meant to move)")
        if not flags_seen:
            out.append('  no subagent in the window carries the named-model flags (launchedOnNamedModel, modelNotNamed, '
                       'launchedWithDefaults), so every figure above reads unknown: if Claude Code renamed them, see '
                       'subagent_meta in config/upstream-contract.json')
        out.append(f"redo by type: a later spawn from the same transcript, starting within "
                   f"{REDO_GAP.seconds // 60} min after it ended, with the same label, or a like label on a higher "
                   "model; judged, redone, unfinished and not redone, no parent found")
        for t_, o in sorted(redo.items(), key=lambda kv: -kv[1]['judged']):
            rate = 100 * o['redone'] / o['judged'] if o['judged'] else 0
            note = ('the baseline' if t_ == 'general-purpose' else 'read' if o['armed'] else
                    f"too few to read (needs {REDO_MIN[0]} judged and {REDO_MIN[1]} redone)")
            out.append(f"  {t_}: {o['judged']} judged, {o['redone']} redone ({rate:.0f}%), {o['unfinished']} "
                       f"unfinished, {o['no_parent']} no parent; {note}")
            if (args.max_redo is not None and t_ != 'general-purpose' and o['armed']
                    and rate > args.max_redo):
                alerts.append(f"subagent type {t_} redone in {o['redone']} of {o['judged']} spawns ({rate:.0f}%), "
                              f"over --max-redo {args.max_redo}%: set its model back in the harness's agents/{t_}.md")
    for (sid, aid), s in subs.items():
        if args.max_write_share is not None and total(s['cost']) >= 1 and share(s['cost']) > args.max_write_share:
            alerts.append(f"subagent {sid[:8]}/{aid[:8]} spent {share(s['cost'])}% of ${total(s['cost']):.2f} "
                          f"on cache writes, over --max-write-share {args.max_write_share}%")
    for key, s in list(sessions.items()) + list(subs.items()):
        if args.max_rewrites is not None and cold(s) > args.max_rewrites:
            name = key if isinstance(key, str) else '/'.join(k[:8] for k in key)
            rc = s['rewrite_causes']
            n_c = rc['compaction']
            alerts.append(f"{name[:17]} rewrote its context {cold(s)} times after a cold or broken cache "
                          f"(ttl-gap {rc['ttl-gap']}, other {rc['other']}; "
                          f"{n_c} compaction{'' if n_c == 1 else 's'} not counted), "
                          f"over --max-rewrites {args.max_rewrites}"
                          + (f"; {args.rewrite_hint}" if args.rewrite_hint else ''))

    listed = []
    only = None
    if isinstance(args.turns, str):
        found = sorted({sid for sid, _ in turns if sid.startswith(args.turns)})
        if len(found) != 1:
            raise ValueError(f"--turns {args.turns}: {'no session' if not found else f'{len(found)} sessions'} "
                             'with a turn in the window start with that')
        only = found[0]
    for (sid, j), tr in turns.items():
        t, kind, text, _ = prompts[sid][j]
        if args.tick_prompt and (args.tick_prompt not in text or kind == 'peer') or only and sid != only:
            continue
        listed.append((t, sid, kind, text, tr))
    listed.sort(key=lambda x: x[0])
    act_tools = collections.Counter()
    for x in listed:
        act_tools.update(x[4]['act_tools'])
    origins = {o: {'turns': 0, 'calls': 0, 'read': 0, 'cost': acc(), 'ctx': [], 'acts': dict.fromkeys(ACTS, 0),
                   'no_act': 0, 'kinds': collections.Counter()} for o in ORIGIN_ORDER}
    for _, _, kind, _, tr in listed:
        o = origins[ORIGINS.get(kind, 'other')]
        o['turns'] += 1
        o['calls'] += tr['calls']
        o['read'] += tr['read']
        add(o['cost'], tr['cost'])
        o['ctx'].append(tr['ctx'])
        o['kinds'][kind] += 1
        for k_ in ACTS:
            o['acts'][k_] += tr['acts'][k_]
        o['no_act'] += not tr['acts']
    for o in origins.values():
        xs = sorted(o.pop('ctx'))
        o['median_ctx'] = xs[(len(xs) - 1) // 2] if xs else 0
        o['per_call_read'] = o['read'] / o['calls'] if o['calls'] else 0
    if args.tick_prompt:
        cost = sum(total(x[4]['cost']) for x in listed)
        n = len(listed)
        failed = sum(x[4]['first'] is None for x in listed)
        out.append(f"\nticks whose prompt contains {args.tick_prompt!r}: {n}, ${cost:.2f}, {failed} failed"
                   + (f", ${cost / n:.2f} and {sum(x[4]['calls'] for x in listed) / n:.1f} calls a tick, "
                      f"largest context {max(x[4]['ctx'] for x in listed) // 1000}k" if n else ''))
        if args.max_ticks is not None and cost > args.max_ticks:
            alerts.append(f"ticks cost ${cost:.2f}, over --max-ticks ${args.max_ticks:.2f}")
        if n > failed:
            out.append(f"  first call a ttl-gap rewrite in {sum(first_cause(x[4]) == 'ttl-gap' for x in listed)} of {n - failed} ticks")
        for t, sid, _, _, tr in listed:
            f = tr['first']
            if f is None:
                out.append(f"  {loc(t)}  {sid[:8]}  failed: no API call")
                continue
            what = (f"{first_cause(tr)} rewrite, {toks(f['written'])} written" if f['cause'] else 'no rewrite')
            gap = f", {f['gap'].total_seconds() / 60:.0f} min since this transcript's last call" if f['gap'] else ''
            ttl = f" (TTL {f['ttl'].total_seconds() / 60:.0f} min)" if f['gap'] and f['cause'] else ''
            out.append(f"  {loc(t)}  {sid[:8]}  first call: {what}{gap}{ttl}")
    if args.turns:
        out.append('\nturns: started, cost, calls, write share, largest context, session, started by, prompt')
        for t, sid, kind, text, tr in listed:
            out.append(f"  {loc(t)} ${total(tr['cost']):7.2f} {tr['calls']:4d} {share(tr['cost']):3d}% "
                       f"{tr['ctx'] // 1000:4d}k  {sid[:8]}  {kind}  {text[:40]}")
        out.append(f"\nturns by origin{' in ' + only[:8] if only else ''} (main sessions; a subagent's calls are in no turn): "
                   'turns, cost, calls, cache read, per call, median of each turn\'s largest context, '
                   'acts send/route/spawn/react, turns with no act')
        for name in ORIGIN_ORDER:
            o = origins[name]
            if not o['turns']:
                continue
            label = name if name != 'other' else 'other (' + ', '.join(f'{k} {n}' for k, n in o['kinds'].most_common()) + ')'
            out.append(f"  {label}: {o['turns']}, ${total(o['cost']):.2f}, {o['calls']} calls, {toks(o['read'])} read, "
                       f"{toks(round(o['per_call_read']))} a call, {toks(o['median_ctx'])}, "
                       + '/'.join(str(o['acts'][k_]) for k_ in ACTS) + f", {o['no_act']} with no act")
        out.append('  acts from: ' + (', '.join(f'{k} {n}' for k, n in act_tools.most_common()) or 'no tool call that acts'))
    out.extend(f'ALERT: {a}' for a in alerts)
    sub_total = acc()
    for s in subs.values():
        add(sub_total, s['cost'])
    payload = {'since': since.isoformat(), 'until': until.isoformat(), 'priced': PRICED,
               'calls': len(rows), 'total': grand, 'advisor': adv, 'away': away_acc, 'subagent_total': sub_total,
               'unpriced': dict(unpriced), 'alerts': alerts, 'rewrite_causes': causes,
               'advisor_calls': adv_calls, 'advisor_fresh_tokens': adv_fresh, 'advisor_by': adv_by,
               'restarts': restarts, 'origins': origins, 'act_tools': dict(act_tools),
               'subagent_types': {t_: dict(ms) for t_, ms in types.items()},
               'general_purpose_not_named': gp_unnamed, 'named_flags_seen': flags_seen, 'redo': redo,
               'sessions': sessions,
               'subagents': {'/'.join(k): {**v, 'first': v['first'] and v['first'].isoformat()}
                             for k, v in subs.items()},
               'turns': [{'start': t.isoformat(), 'session': sid, 'kind': kind, 'calls': tr['calls'],
                          'ctx': tr['ctx'], 'cost': tr['cost'], 'first_call': first_cause(tr),
                          'failed': tr['first'] is None}
                         for t, sid, kind, _, tr in listed]}
    if emit:
        print(json.dumps(payload, indent=1) if args.json else '\n'.join(out))
    return (1 if alerts else 0), payload


def closed_weeks(now):
    """The last two closed local weeks, older first: (name, Monday 00:00, next Monday 00:00).
    Each bound is a local midnight of its own date, so a week across a DST change is still
    Monday to Monday."""
    monday = now.date() - dt.timedelta(days=now.weekday())
    bound = lambda d: dt.datetime.combine(d, dt.time()).astimezone()
    out = []
    for back in (14, 7):
        start = monday - dt.timedelta(days=back)
        y, w, _ = start.isocalendar()
        out.append((f'{y}-W{w:02d}', bound(start), bound(start + dt.timedelta(days=7))))
    return out


def saved_week(path, away):
    """A saved week that names a model left unpriced and not yet tried: its bounds, calls, spend,
    unpriced counts, models tried before and whole content; else None. Whatever is wrong with a
    file, it is left alone: one bad file must not stop the other weeks."""
    try:
        with open(path) as f:
            old = json.load(f)
        unpriced, tried = old.get('unpriced') or {}, old.get('not_redone') or []
        if not unpriced.keys() - set(tried):
            return None
        start, end = (dt.datetime.fromisoformat(old[k]).astimezone() for k in ('since', 'until'))
        start - dt.timedelta(minutes=away), end + dt.timedelta(days=1)   # snapshot() reads this far
        spend = float(sum(old['total'].values()))
        if not (start < end and math.isfinite(spend) and isinstance(tried, list) and all(isinstance(m, str) for m in tried)
                and all(type(n) is int for n in (old['calls'], *unpriced.values()))):
            return None
    except Exception:
        return None
    return {'start': start, 'end': end, 'calls': old['calls'], 'spend': spend, 'unpriced': unpriced,
            'tried': tried, 'content': old}


def weeks_to_redo(args):
    """The saved weeks that left a model unpriced which the table has now, and that was not tried
    before: (name, start, end, path, saved_week(), those models)."""
    out, prices = [], None
    for f in sorted(os.listdir(args.snapshot)):
        path = os.path.join(args.snapshot, f)
        old = saved_week(path, args.away) if re.fullmatch(r'\d{4}-W\d{2}\.json', f) else None
        if old is None:
            continue
        prices = prices or price_table(args)
        models = sorted(m for m in old['unpriced'].keys() - set(old['tried']) if undated(m) in prices)
        if models:
            out.append((f[:-len('.json')], old['start'], old['end'], path, old, models))
    return out


def snapshot(args, now):
    """Write whichever of the last two closed weeks is missing from args.snapshot, as one JSON
    file each of totals only, and redo the saved ones weeks_to_redo() names. Prints a line per
    week written, redone or kept, nothing when there is none (then no transcript is read).
    Exit 0, whatever a --max-* limit says."""
    os.makedirs(args.snapshot, exist_ok=True)
    todo = [(name, start, end, os.path.join(args.snapshot, name + '.json'), None, None)
            for name, start, end in closed_weeks(now)]
    todo = [w for w in todo if not os.path.exists(w[3])]
    todo = sorted(todo + weeks_to_redo(args), key=lambda w: w[1])
    if not todo:
        return 0
    if not os.access(args.snapshot, os.W_OK | os.X_OK):
        raise OSError(f'{args.snapshot} is not writable, so no week was read')
    # One read of the transcripts for every week in todo, from the first one's start less --away.
    data = load(args.root, todo[0][1] - dt.timedelta(minutes=args.away))

    def run(since, until, leave_out=()):
        window = argparse.Namespace(**{**vars(args), 'since': since.isoformat(), 'until': until.isoformat(),
                                       'tick_prompt': None, 'turns': False, 'leave_out': leave_out})
        return report(window, now, emit=False, data=copy.deepcopy(data))[1]
    # Turns from one window reaching a day past the last week's end: a turn typed before a
    # Monday 00:00 whose first call came after counts in the week it was typed in, once.
    tail = run(todo[0][1], min(now, todo[-1][2] + dt.timedelta(days=1)))['turns']

    def write(path, snap):
        tmp = f'{path}.{os.getpid()}.tmp'
        with open(tmp, 'w') as f:
            json.dump(snap, f, indent=1)
        return tmp

    for name, start, end, path, old, models in todo:
        if old is not None:
            # The week as it was saved, from today's transcripts: short of it (a cent is rounding), a
            # redo would lose something, and with the new models in, their spend could hide that.
            was = run(start, end, leave_out=old['unpriced'])
            if (was['calls'] < old['calls'] or total(was['total']) < old['spend'] - 0.01
                    or any(was['unpriced'].get(m, 0) < n for m, n in old['unpriced'].items())):
                # First in the file, so that deleting its lines by hand leaves valid JSON.
                rest = {k: v for k, v in old['content'].items() if k != 'not_redone'}
                os.replace(write(path, {'not_redone': sorted({*old['tried'], *models}), **rest}), path)
                print(f"spend-weeks: kept {name} as saved, {', '.join(models)} unpriced: with its unpriced models left out, at today's prices, a redo finds "
                      f"{was['calls']:,} calls ({sum(was['unpriced'].values()):,} unpriced), ${total(was['total']):,.2f}, against "
                      f"{old['calls']:,} ({sum(old['unpriced'].values()):,}), ${old['spend']:,.2f} saved; to retry once lost "
                      f"transcripts or its --prices file are back, delete not_redone in {path}")
                continue
        d = run(start, end)
        turns = [t for t in tail if not t['failed'] and start <= dt.datetime.fromisoformat(t['start']) < end]
        snap = {'week': name, 'version': SNAPSHOT_VERSION, 'written': now.isoformat(),
                **{k: d[k] for k in ('since', 'until', 'priced', 'calls', 'total', 'advisor', 'away', 'subagent_total',
                                     'unpriced', 'rewrite_causes', 'restarts', 'advisor_calls', 'advisor_fresh_tokens')},
                'sessions': len(d['sessions']), 'subagents': len(d['subagents']), 'turns': len(turns),
                'turns_ttl_gap_first': sum(t['first_call'] == 'ttl-gap' for t in turns)}
        tmp = write(path, snap)
        if old is not None:
            os.replace(tmp, path)
            print(f"spend-weeks: redid {name} ({d['calls']:,} calls), {', '.join(models)} now priced, in {args.snapshot}")
            continue
        try:
            os.link(tmp, path)   # fails if another run wrote the week first: never overwritten
        except FileExistsError:
            pass
        else:
            print(f"spend-weeks: wrote {name} ({start:%Y-%m-%d} to {end:%Y-%m-%d} local, {d['calls']:,} calls) in {args.snapshot}")
        finally:
            os.unlink(tmp)
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    ap.add_argument('--since', default='7d', help='7d, 24h, 90m or an ISO time (default 7d)')
    ap.add_argument('--until', help='the window end, as --since (default now)')
    ap.add_argument('--root', default=os.path.expanduser('~/.claude/projects'))
    ap.add_argument('--away', type=int, default=60, metavar='MIN',
                    help='minutes after the last typed prompt that spend counts as away (default 60)')
    ap.add_argument('--tick-prompt', metavar='TEXT', help='count the turns whose prompt contains TEXT as ticks')
    ap.add_argument('--turns', nargs='?', const=True, metavar='SESSION',
                    help='list each turn and the turns by origin (only the ticks, with --tick-prompt); '
                         'SESSION, an id or its start, keeps one session\'s')
    ap.add_argument('--top', type=int, default=10, help='rows per table (default 10)')
    ap.add_argument('--prices', metavar='FILE', help='JSON {model: [input, output, cache read]} over the table')
    ap.add_argument('--json', action='store_true')
    ap.add_argument('--max-away', type=float, metavar='USD')
    ap.add_argument('--max-ticks', type=float, metavar='USD')
    ap.add_argument('--max-write-share', type=int, metavar='PCT', help='for a subagent that cost $1 or more')
    ap.add_argument('--max-redo', type=int, metavar='PCT',
                    help='for an agent type other than general-purpose, once judged on enough spawns')
    ap.add_argument('--max-rewrites', type=int, metavar='N', help='for any one session or subagent: rewrites after a cold or broken cache '
                    '(ttl-gap or other), not compactions, which still show in the report')
    ap.add_argument('--rewrite-hint', metavar='TEXT', help='what to change, appended to each rewrite ALERT')
    ap.add_argument('--snapshot', nargs='?', const=os.path.expanduser('~/.claude/state/spend-weeks'), metavar='DIR',
                    help='write the last two closed weeks that DIR lacks, totals only, and redo a saved week '
                         'whose unpriced models have a price now '
                         '(default DIR ~/.claude/state/spend-weeks); --since and --until are ignored')
    args = ap.parse_args(argv)
    # Before any transcript is read.
    if args.turns == '':
        ap.error('--turns: give a session id or its start, or no value for every session')
    if args.tick_prompt == '':
        ap.error('--tick-prompt: give words from the tick prompt')
    now = dt.datetime.now().astimezone()
    try:
        if args.snapshot:
            return snapshot(args, now)
        return report(args, now)[0]
    except (ValueError, OSError) as e:
        print(f'spend-report: {e}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
