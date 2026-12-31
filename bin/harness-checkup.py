#!/usr/bin/env python3
"""The three largest costs on this machine, from the harness's own local tools.

  python3 ~/.claude/harness-checkup.py              the last 7 days, as text a skill can read
  python3 ~/.claude/harness-checkup.py --days 30 --json

Runs, from beside this file (installed: ~/.claude; in the clone: bin/):
  spend-report.py --json             cache rewrites after a lapsed TTL, by cause; advisor and subagent
                                     shares of spend
  permission-friction.py --json      time calls were held by a prompt that was then approved
  hook-latency.py --total --json     the slowest Bash guard's p95 (bash-guards' timing log)
  disk-space.py report --json        what the job folders hold, unless the disk stamp is fresh
  harness-update.sh --scheduled      whether the daily update is installed (local files, no network)
and reads each memory index itself against its load limit, the disk stamp's measured= epoch, and the weekly
snapshots spend-report.py --snapshot writes (~/.claude/state/spend-weeks) for the week-over-week lines: the newest
week against the one seven days before it. memory-verify.sh is left to its own
command: it took 214 of a 240 s checkup on a machine with many stores (work machine, 2026-11-23).

Each cost is measured against a line: the one session-start already warns at where there is one,
else one set in LINES below. They are ranked by measured / line, and that multiplier is printed
with the value, its n and its window.

It reads numbers from each tool's JSON and prints only those and fixed words: never prompt or chat
text, never a dollar amount (spend shows as a share, or as a percent change on the week before), never
a tool's own output. It clones
nothing, installs nothing and uses no network: disk-space is pointed at `false` for
`claude agents`, so job liveness reads unknown (sizes do not need it).

Each step prints its name and seconds on stderr as it ends (`spend-report 141 s`), and --json
carries them as `steps`; stdout is unchanged. Nothing of its own is cached between runs, but the
job folders' cost is read from harness-update.sh's disk stamp (~/.claude/state/disk-usage) when it
is under STALE_STAMP_DAYS old, measured whole (partial=0), measured ~/.claude/jobs and
~/.claude/projects (its jobs_dir= and projects_dir=), and holds measured, jobs_bytes, jobs_count,
transcripts_big and transcript_mb: disk-space took 14 s of a 22.5 s checkup on the work machine. Its
line then gives the stamp's age as its window, and its step `"from": "the disk stamp"` with 0
seconds. A prune after the stamp shows at the next stamp; the window says how old this one is.

Exit status: 0; 2 on a bad argument. A tool that fails is named, with its exit status, and its
cost is left out of the ranking.
"""
import argparse, datetime as dt, json, math, os, re, shutil, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.expanduser('~')
# key: (line, unit, where the line comes from)
LINES = {
    'ttl-gap': (10.0, '% of cache-write tokens', 'set here: a compaction must rewrite, a lapsed TTL need not'),
    'asks': (1.0, 'h a day', 'set here'),
    'guard': (1000.0, 'ms', "session-start's guard warning, CLAUDE_GUARD_P90_WARN_MS"),
    'jobs': (50.0, 'GB', "session-start's job folder warning, CLAUDE_DISK_WARN_JOBS_GB"),
    'memory': (100.0, '% of its load limit', "Claude Code's 200 lines or 25,000 bytes"),
    'advisor': (20.0, '% of spend', 'set here, from two weeks on one machine'),
    'subagents': (50.0, '% of spend', 'set here, from two weeks on one machine'),
}
TIMEOUT = 600
STALE_STAMP_DAYS = 2   # session-start's notices say nothing past this age
SCHEDULE_CMD = '~/.claude/harness-update.sh --schedule'
WEEKS = os.path.join(HOME, '.claude', 'state', 'spend-weeks')


def run(name, argv, env=None):
    """(parsed JSON or None, why not). A tool's stdout and stderr are never printed."""
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=TIMEOUT, env=env, errors='replace')
    except subprocess.TimeoutExpired as e:
        # Its size tells a stall from slowness; its text is never printed. stdout can be bytes here.
        got = e.stdout or b''
        return None, f'{name} timed out after {TIMEOUT} s, {len(got):,} bytes of output'
    except (OSError, subprocess.SubprocessError) as e:
        return None, f'{name} did not run ({type(e).__name__})'
    out = p.stdout
    if p.returncode != 0:
        return None, f'{name} exited {p.returncode}'
    try:
        return json.loads(out), ''
    except ValueError:
        return None, f'{name} printed no JSON'


def tool(name):
    return os.path.join(HERE, name)


def py(name, *args):
    return [sys.executable, tool(name), *args]


def cost(key, name, value, n, window, source, detail=''):
    line, unit, why = LINES[key]
    return {'key': key, 'name': name, 'value': value, 'unit': unit, 'line': line, 'line_source': why,
            'x': value / line, 'n': n, 'window': window, 'source': source, 'detail': detail}


def stamp_jobs(now):
    """The job folders' cost from the disk stamp, or None to run disk-space: when the stamp is
    missing, older than STALE_STAMP_DAYS, from the future, partial, of other folders than the ones
    disk-space report reads here, or lacks a field."""
    same = lambda p, *rel: os.path.realpath(p) == os.path.realpath(os.path.join(HOME, '.claude', *rel))
    try:
        with open(os.path.join(HOME, '.claude', 'state', 'disk-usage')) as f:
            kv = dict(ln.split('=', 1) for ln in f.read().splitlines() if '=' in ln)
        v = {k: int(kv[k]) for k in ('measured', 'jobs_bytes', 'jobs_count', 'transcripts_big', 'transcript_mb')}
        if not (same(kv['jobs_dir'], 'jobs') and same(kv['projects_dir'], 'projects')):
            return None
    except (OSError, KeyError, ValueError):
        return None
    age = now.timestamp() - v['measured']
    if not 0 <= age < STALE_STAMP_DAYS * 86400 or kv.get('partial') != '0':
        return None
    ago = f'{age / 60:.0f} min' if age < 3600 else f'{age / 3600:.0f} h'
    return cost('jobs', 'job folders on disk', v['jobs_bytes'] / 1e9, f"{v['jobs_count']} folders",
                f'the disk stamp, measured {ago} ago', 'disk stamp (disk-space.py stamp)',
                f"{v['transcripts_big']} transcripts at or over {v['transcript_mb']} MB")


def ttl_gap(d, window):
    rc = d['rewrite_causes']
    written = sum(g['written'] for g in rc.values())
    gap = {k: sum(g[k]['calls'] for g in rc.values()) for k in ('ttl-gap', 'compaction', 'other')}
    toks = sum(g['ttl-gap']['tokens'] for g in rc.values())
    share = 100.0 * toks / written if written else 0.0
    per = ', '.join(f"{label} {100.0 * g['ttl-gap']['tokens'] / g['written']:.0f}%"
                    for label, g in (('main sessions', rc['main']), ('subagents', rc['subagents'])) if g['written'])
    return cost('ttl-gap', 'cache rewrites after a lapsed TTL', share,
                f"{gap['ttl-gap']:,} of {sum(gap.values()):,} rewrites in {d['calls']:,} calls", window,
                'spend-report.py', per or 'no cache writes')


def spend_costs(d, window, errors):
    """The three costs spend-report's JSON gives: ttl-gap rewrites, and the advisor's and the
    subagents' shares of spend, each with its n. The two shares are of priced spend; spend-report's
    unpriced count (its "calls") is named in `errors`, which print whatever the ranking. A window with
    no priced spend, or JSON of another shape, measures neither share (said there too) and keeps the
    ttl-gap cost."""
    out = [ttl_gap(d, window)]
    try:
        spend, adv, sub = (sum(d[k].values()) for k in ('total', 'advisor', 'subagent_total'))
        if not all(math.isfinite(x) for x in (spend, adv, sub)):   # a transcript's 1e400 reads as inf
            raise OverflowError
        unpriced = sum((d.get('unpriced') or {}).values())
        calls, fresh = int(d.get('advisor_calls') or 0), int(d.get('advisor_fresh_tokens') or 0)
        n_calls, n_subs = int(d['calls']), len(d.get('subagents') or {})
        by = [(name, sum(a['cost'].values()), int(a['calls']), int(a['fresh_tokens']))
              for name, a in (('main sessions', d['advisor_by']['main']), ('subagents', d['advisor_by']['subagents']))]
        if not all(math.isfinite(x[1]) for x in by):
            raise OverflowError
    except (AttributeError, KeyError, TypeError, ValueError, OverflowError) as e:
        errors.append(f'spend-report: the advisor and subagents shares, its JSON is not the shape this reads ({type(e).__name__})')
        return out
    note = f' ({unpriced:,} unpriced calls, as spend-report counts them, are left out of every total)' if unpriced else ''
    if not spend:
        errors.append(f'spend-report: no priced spend in the window, so the advisor and subagents shares were not measured{note}')
        return out
    if unpriced:
        errors.append(f'spend-report: the advisor and subagents shares are of priced spend only{note}')
    return out + [
        cost('advisor', 'the advisor, share of spend', 100.0 * adv / spend,
             f"{calls:,} advisor calls in {n_calls:,} calls", window, 'spend-report.py',
             f"{fresh // calls:,} fresh tokens a call (input and cache writes); called from "
             + ', '.join(f"{name} {100.0 * usd / spend:.0f}% of spend"
                         + (f" ({n:,} calls, {f // n:,} each)" if n else '') for name, usd, n, f in by)
             if calls else 'no advisor call'),
        cost('subagents', 'subagents, share of spend', 100.0 * sub / spend, f"{n_subs:,} subagents", window,
             'spend-report.py', "a subagent's cost includes its advisor's, so the two shares overlap")]


def asks(d, days, window):
    """Each group's approved prompts times its median hold: a few prompts left for hours while no one
    was at the keyboard carry the plain sum (on one Mac, 11 of 284 made 47 of its 83 hours), and
    should not carry the rank. A hold runs from the call to its result, so it holds the run time too."""
    groups = [(w.get('asks') or 0, w.get('ask_p50') or 0, w.get('ask_total_h') or 0) for w in d['waits'].values()]
    groups += [(g['count'], g.get('wait_p50_s') or 0, g.get('wait_total_h') or 0) for g in d['prompt_approved']]
    n = sum(c for c, _, _ in groups)
    hours = sum(c * p50 for c, p50, _ in groups) / 3600
    held = sum(t for _, _, t in groups)
    return cost('asks', 'calls held by prompts that were then approved, count x median hold', hours / days,
                f"{n:,} approved prompts of {d['totals']['tool_calls']:,} tool calls", window, 'permission-friction.py',
                f'held from call to result, run time included; {held:.1f} h summed, which a few long holds carry')


def guard(d, window):
    """From bash-guards' timing log, which has every Bash call; hook records cover only the calls a hook answered."""
    rows = [g for g in d.get('guards') or [] if g.get('p95') is not None]
    if not rows:
        return None
    g = max(rows, key=lambda r: r['p95'])
    return cost('guard', 'slowest Bash guard, p95 per call', float(g['p95']), f"{g['n']:,} calls", window,
                'hook-latency.py', f"{g['guard']}, from bash-guards' timing log")


def jobs(d):
    gb = (d.get('total_bytes') or 0) / 1e9
    big = len(d.get('transcripts') or [])
    return cost('jobs', 'job folders on disk', gb, f"{len(d.get('jobs') or [])} folders", 'now', 'disk-space.py report',
                f'{big} transcripts at or over CLAUDE_TRANSCRIPT_WARN_MB')


def limits():
    """(max lines, max bytes) from hooks/lib/memory-limits.sh, beside this file or in the clone."""
    lines, chars = 200, 25000
    for p in (os.path.join(HERE, 'hooks', 'lib', 'memory-limits.sh'),
              os.path.join(HERE, '..', 'hooks', 'lib', 'memory-limits.sh')):
        try:
            text = open(p).read()
        except OSError:
            continue
        m = re.search(r'MEMORY_MAX_LINES="\$\{MEMORY_INDEX_MAX_LINES:-(\d+)\}"', text)
        c = re.search(r'MEMORY_MAX_BYTES="\$\{MEMORY_INDEX_MAX_CHARS:-(\d+)\}"', text)
        lines = int(os.environ.get('MEMORY_INDEX_MAX_LINES') or (m and m[1]) or lines)
        chars = int(os.environ.get('MEMORY_INDEX_MAX_CHARS') or (c and c[1]) or chars)
        break
    return lines, chars


def memory(projects):
    max_lines, max_chars = limits()
    worst, stores = 0.0, 0
    for name in sorted(os.listdir(projects)) if os.path.isdir(projects) else []:
        idx = os.path.join(projects, name, 'memory', 'MEMORY.md')
        try:
            data = open(idx, 'rb').read()
        except OSError:
            continue
        stores += 1
        worst = max(worst, 100.0 * data.count(b'\n') / max_lines, 100.0 * len(data) / max_chars)
    if not stores:
        return None
    return cost('memory', 'the largest memory index', worst, f'{stores} stores', 'now',
                'each MEMORY.md, read here',
                'its findings: bash ~/.claude/memory-verify.sh --offline')


def scheduled():
    """harness-update.sh --scheduled's exit: 0 scheduled, 1 not, 2 unknown."""
    try:
        return subprocess.run(['bash', tool('harness-update.sh'), '--scheduled'], capture_output=True,
                              timeout=30, env=dict(os.environ, PYTHONDONTWRITEBYTECODE='1')).returncode
    except (OSError, subprocess.SubprocessError):
        return 2


def pct(part, whole):
    return 100.0 * part / whole if whole else None


MISSING = object()   # a line whose fields a snapshot does not hold, as one written by an older version
WEEK_LINES = (   # key, label, unit, value from a snapshot and its spend
    ('write', 'cache writes', '% of spend', lambda d, spend: pct(d['total']['write'], spend)),
    ('ttl-gap', 'ttl-gap rewrites', '% of cache-write tokens',
     lambda d, spend: pct(sum(g['ttl-gap']['tokens'] for g in d['rewrite_causes'].values()),
                          sum(g['written'] for g in d['rewrite_causes'].values()))),
    ('away', 'spent away', '% of spend', lambda d, spend: pct(sum(d['away'].values()), spend)),
    ('advisor', 'advisor', '% of spend', lambda d, spend: pct(sum(d['advisor'].values()), spend)),
    ('subagents', 'subagents', '% of spend', lambda d, spend: pct(sum(d['subagent_total'].values()), spend)),
    ('cold-turns', 'turns whose first call was a ttl-gap rewrite', '', lambda d, spend: int(d['turns_ttl_gap_first'])),
    ('bursts', 'restart bursts', '', lambda d, spend: int(d['restarts']['bursts']['count'])),
)


def week_value(f, d, spend):
    try:
        return f(d, spend)
    except (AttributeError, KeyError, TypeError, ValueError):
        return MISSING


def unpriced_calls(d):
    """How many of a snapshot's calls had no price, so are in none of its spend; None when unreadable."""
    try:
        n = sum((d.get('unpriced') or {}).values())
        f'{n:,}'
        return n
    except (AttributeError, TypeError, ValueError):
        return None


def iso_week(name):
    """Whether NAME ('2026-W50') is a real ISO week: 2026-W54 matches the pattern and is not."""
    try:
        y, w = map(int, name.split('-W'))
        dt.date.fromisocalendar(y, w, 1)
        return True
    except ValueError:
        return False


def weeks_or_note(folder, sched):
    """weeks(), or, for a snapshot of a shape no line foresaw, a note: the checkup goes on."""
    try:
        return weeks(folder, sched)
    except Exception as e:
        return {'latest': None, 'earlier': None, 'lines': [],
                'notes': [f'the weekly snapshots could not be read ({type(e).__name__})']}


def weeks(folder, sched):
    """The newest weekly snapshot against the one whose Monday is seven days before its own:
    never the two newest files, which skip a missing week."""
    try:
        names = sorted(n[:-len('.json')] for n in os.listdir(folder)
                       if re.fullmatch(r'\d{4}-W\d{2}\.json', n) and iso_week(n[:-len('.json')]))
    except OSError:
        names = []
    r = {'latest': names[-1] if names else None, 'earlier': None, 'lines': [], 'notes': []}
    if names:
        y, w = map(int, names[-1].split('-W'))
        ey, ew, _ = (dt.date.fromisocalendar(y, w, 1) - dt.timedelta(days=7)).isocalendar()
        r['earlier'] = f'{ey}-W{ew:02d}'
    try:
        new = json.load(open(os.path.join(folder, r['latest'] + '.json')))
        old = json.load(open(os.path.join(folder, r['earlier'] + '.json')))
    except (TypeError, OSError, ValueError) as e:
        gone = r['earlier'] and not os.path.exists(os.path.join(folder, r['earlier'] + '.json'))
        why = (f"{len(names)} snapshot{'' if len(names) == 1 else 's'} in ~/.claude/state/spend-weeks"
               + (f", none for {r['earlier']}" if gone else
                  f", {r['latest']} or {r['earlier']} could not be read ({type(e).__name__})" if r['earlier'] else '')
               + ('; no daily update is scheduled, so none are written' if sched == 1
                  else '; harness-update.sh writes the last two closed weeks on its scheduled runs'))
        r['earlier'] = None
        r['notes'].append(f'no earlier week ({why})')
        return r
    try:
        spend_new, spend_old = sum(new['total'].values()), sum(old['total'].values())
    except (AttributeError, KeyError, TypeError, ValueError) as e:
        r['notes'].append(f"{r['latest']} or {r['earlier']} is not the shape this reads ({type(e).__name__})")
        return r
    # A week with unpriced calls has less spend than it cost, by no known amount: a line drawn from
    # its spend is n/a. Counts and token shares do not use prices. An unpriced field this cannot
    # read is a note only, and its lines still print.
    counts = ((r['earlier'], unpriced_calls(old)), (r['latest'], unpriced_calls(new)))
    short = [n for n, x in counts if x]
    r['lines'].append({'key': 'spend', 'label': 'spend', 'value': None, 'unit': '',
                       'change': None if short else pct(spend_new - spend_old, spend_old), 'change_unit': '%',
                       **({'unpriced': short} if short else {})})
    for k, label, unit, f in WEEK_LINES:
        v, v0 = week_value(f, new, spend_new), week_value(f, old, spend_old)
        line = {'key': k, 'label': label, 'value': None if v is MISSING else v, 'unit': unit,
                'change': None if MISSING in (v, v0) or v is None or v0 is None else v - v0,
                'change_unit': ' points' if unit.startswith('%') else ''}
        if MISSING in (v, v0):   # a field an older snapshot does not hold: this line alone is n/a
            line['missing'] = ' and '.join(n for n, x in ((r['earlier'], v0), (r['latest'], v)) if x is MISSING)
        if short and unit == '% of spend':
            line['change'] = None
            if r['latest'] in short:
                line['value'] = None
            if r['latest'] in short or line['value'] is not None:   # else this week spent nothing: that is why
                line['unpriced'] = short
        r['lines'].append(line)
    if new.get('version', 1) != old.get('version', 1):
        r['notes'].append(f"the two weeks were written by different spend-report versions ({old.get('version', 1)} and "
                          f"{new.get('version', 1)}), so a count whose definition changed between them compares two definitions")
    if new.get('priced') != old.get('priced'):
        r['notes'].append(f"the two weeks were priced at different tables ({old.get('priced')} and {new.get('priced')})"
                          + ('' if short else ', so the spend change mixes them'))
    for name, n in counts:
        if n is None:
            r['notes'].append(f'{name} has an unpriced field this cannot read')
        elif n:
            r['notes'].append(f'{name} has {n:,} unpriced calls, left out of its totals')
    return r


def findings(now, errors, rc):
    """Why session-start's disk notices could be silent: no daily update, or a stamp over two days old."""
    out = []
    if rc == 1:
        out.append(f'no daily update is scheduled, so the disk stamp is written only when harness-update.sh '
                   f'is run by hand: {SCHEDULE_CMD} schedules it')
    elif rc != 0:
        errors.append('schedule: harness-update.sh --scheduled could not be read')
    path = os.path.join(HOME, '.claude', 'state', 'disk-usage')
    try:
        with open(path) as f:
            m = re.search(r'^measured=(\d+)$', f.read(), re.M)
    except OSError:
        m = None
    if not m:
        out.append('there is no disk stamp (~/.claude/state/disk-usage), so the disk, idle-transcript and '
                   'guard notices are silent until a run of harness-update.sh writes one')
        return out
    age = (now.timestamp() - int(m[1])) / 86400
    if age > STALE_STAMP_DAYS:
        out.append(f'the disk stamp is {age:.1f} days old (measured= in ~/.claude/state/disk-usage), so the disk, '
                   f'idle-transcript and guard notices are silent until a fresh stamp; '
                   f'bash ~/.claude/harness-update.sh writes one')
    return out


def gather(days):
    now = dt.datetime.now(dt.timezone.utc)
    window = f"last {days:g} days, {(now - dt.timedelta(days=days)):%Y-%m-%d} to {now:%Y-%m-%d}"
    projects = os.path.join(HOME, '.claude', 'projects')
    # No __pycache__ beside the installed tools: the checkup writes nothing.
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE='1')
    jobs_env = dict(env, CLAUDE_CLI_BIN=shutil.which('false') or '/usr/bin/false')
    costs, errors = [], []
    steps = [
        ('spend-report', py('spend-report.py', '--since', f'{days:g}d', '--top', '0', '--json'), env,
         lambda d: spend_costs(d, window, errors)),
        ('permission-friction', py('permission-friction.py', '--days', f'{days:g}', '--json'), env,
         lambda d: asks(d, days, window)),
        ('hook-latency', py('hook-latency.py', '--days', f'{days:g}', '--total', '--json'), env,
         lambda d: guard(d, window)),
    ]
    stamped = stamp_jobs(now)
    if not stamped:
        steps.append(('disk-space', py('disk-space.py', 'report', '--json'), jobs_env, jobs))
    timings = []
    for name, argv, env, read in steps:
        began = time.monotonic()
        d, why = run(name, argv, env)
        took = time.monotonic() - began
        # Progress goes to stderr only: stdout is the report, or the --json a caller parses.
        print(f'{name} {took:.0f} s', file=sys.stderr, flush=True)
        timings.append({'name': name, 'seconds': round(took, 1)})
        if d is None:
            errors.append(why)
            continue
        try:
            c = read(d)
        except (AttributeError, KeyError, TypeError, ValueError, ZeroDivisionError) as e:
            errors.append(f'{name}: its JSON is not the shape this reads ({type(e).__name__})')
            continue
        if c:
            costs.extend(c if isinstance(c, list) else [c])
        else:
            errors.append(f'{name}: nothing to measure in the window')
    if stamped:
        print('disk-space 0 s', file=sys.stderr, flush=True)
        timings.append({'name': 'disk-space', 'seconds': 0.0, 'from': 'the disk stamp'})
        costs.append(stamped)
    try:
        c = memory(projects)
    except (OSError, ValueError, ZeroDivisionError) as e:
        errors.append(f'memory: the indexes could not be measured ({type(e).__name__})')
    else:
        if c:
            costs.append(c)
        else:
            errors.append('memory: no memory index to measure')
    costs.sort(key=lambda c: -c['x'])
    sched = scheduled()
    wk = weeks_or_note(WEEKS, sched)
    # The advisor's and subagents' lines carry their change on the week before, from the snapshots.
    for c in costs:
        x = next((x for x in wk['lines'] if x['key'] == c['key'] and x['key'] in ('advisor', 'subagents')), None)
        if x:
            c['detail'] += f"; week over week {week_line(x)}, {wk['latest']} against {wk['earlier']}"
    return {'generated': now.strftime('%Y-%m-%dT%H:%M:%SZ'), 'days': days, 'costs': costs,
            'weeks': wk, 'findings': findings(now, errors, sched), 'errors': errors, 'steps': timings}


def number(v, unit):
    if unit.startswith('%'):
        return f'{v:.0f}{unit}'
    return f'{v:,.0f} {unit}' if unit == 'ms' else f'{v:.1f} {unit}'


def week_line(x):
    """'24% of spend (+3.1 points)', '8 (+2)', '+12.0% on the week before', or n/a where a week had none
    or its spend leaves out unpriced calls."""
    short = f"n/a: unpriced calls in {' and '.join(x['unpriced'])}" if x.get('unpriced') else ''
    if x['key'] == 'spend':
        return short or 'n/a: no spend the week before' if x['change'] is None else f"{x['change']:+.1f}% on the week before"
    if x.get('missing'):
        return f"n/a: the {x['missing']} snapshot holds no value for it"
    base = x['unit'][len('% of '):] if x['unit'].startswith('% of ') else 'value'   # what a share is of
    if x['value'] is None:
        return short or f'n/a: no {base} this week'
    now = f"{x['value']:.0f}{x['unit']}" if x['unit'] else f"{x['value']:,}"
    if x['change'] is None:
        return f"{now} ({short or f'n/a: no {base} the week before'})"
    return f"{now} ({x['change']:+.1f}{x['change_unit']})" if x['change_unit'] else f"{now} ({x['change']:+,})"


def text(r):
    out = [f"harness-checkup, {r['generated']}: the three largest costs on this machine, "
           'ranked by measured / line']
    top, rest = r['costs'][:3], r['costs'][3:]
    for i, c in enumerate(top, 1):
        out.append(f"{i}. {c['name']}: {number(c['value'], c['unit'])}, {c['x']:.1f}x the line of "
                   f"{number(c['line'], c['unit'][:1] if c['unit'].startswith('%') else c['unit'])} ({c['line_source']})")
        out.append(f"   n = {c['n']}; {c['window']}; {c['source']}; {c['detail']}")
    if len(top) < 3:
        out.append(f'Only {len(top)} of {len(LINES)} costs could be measured.')
    if rest:
        out.append('Below these: ' + '; '.join(f"{c['name']} {c['x']:.2f}x" for c in rest) + '.')
    w = r['weeks']
    if w['lines']:
        out.append(f"Week over week, from spend-report's weekly snapshots: {w['latest']} against {w['earlier']}.")
        for x in w['lines']:
            out.append(f"   {x['label']}: {week_line(x)}")
    for note in w['notes']:
        out.append(f'Week over week: {note}.')
    for f in r['findings']:
        out.append(f'Finding: {f}.')
    for e in r['errors']:
        out.append(f'Not measured: {e}.')
    return '\n'.join(out)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    ap.add_argument('--days', type=int, default=7, help='the window for spend, prompts and guard times (default 7)')
    ap.add_argument('--json', action='store_true')
    a = ap.parse_args(argv)
    if not a.days > 0:
        ap.error('--days must be above 0')
    r = gather(a.days)
    print(json.dumps(r, indent=1) if a.json else text(r))
    return 0


if __name__ == '__main__':
    sys.exit(main())
