#!/usr/bin/env python3
"""Does each skill's description still make Claude load it on a cold prompt?

For every skill with a triggers.toml in a claude-code-skills checkout, run
`claude -p` once per prompt in a fake HOME that holds the skills under test, read
the stream-json events, and note whether the first main-thread tool call is the
Skill tool naming that skill. A [[load]] case wants a load; a [[skip]] case
(a near miss) wants none.

  skill-triggers.py --cases DIR --home DIR [--runs N] [--only NAME]
                    [--claude PATH] [--timeout S] [--grace S] [--summary FILE]

  --cases DIR   a skills checkout; reads <DIR>/skills/*/triggers.toml
  --home DIR    the fake HOME, with the skills under test in .claude/skills
  --runs N      runs per case before the retry rule (1 to 5, default 1)
  --only NAME   one skill only
  --claude PATH the claude binary (default: claude); tests point it at a stub
  --timeout S   seconds per run (default 120)
  --grace S     after a Skill call, seconds to wait for the result event, for
                its cost (default 30)
  --summary F   write the markdown report to F, rewritten after each skill so a
                cancelled run keeps what ran (default: $GITHUB_STEP_SUMMARY if
                set, else stdout at the end)

A case passes when every run came out as wanted. After N runs with one wrong
outcome, two more runs: 2 wrong of the runs is a fail, 1 wrong is "flaky"
(listed, not failed). A fixed control prompt must load no skill at all.
A skill whose folder is not in <home>/.claude/skills is skipped with a notice;
one that is there but absent from the init event's skills list could not run.

The CLI runs with a scrubbed environment (HOME, PATH, the OAuth token and a few
locale and terminal variables), and is killed as soon as any main-thread tool
call that is not Skill appears in its stream, first or after a Skill call. Whether
the CLI starts that tool before the event reaches us is not known, so a read-only
tool may get a moment with the token in its environment.

The report is public (a step summary, an issue body): it carries short
categories only. The model's result text and the CLI's stderr go to this
program's stderr (the job log, where secrets are masked).

Exit 0 all pass (flaky and skipped included), 1 a case or the control failed,
2 something could not run, or no load/skip case ran at all, and nothing failed.
Needs python 3.11+ (tomllib).
"""
import sys

if sys.version_info < (3, 11):
    sys.stderr.write(
        "skill-triggers.py needs python3.11 or newer (tomllib); this is python%d.%d. "
        "Run it as python3.11 tools/skill-triggers.py (or newer).\n" % sys.version_info[:2]
    )
    sys.exit(2)

import argparse
import json
import os
import select
import shutil
import signal
import subprocess
import tempfile
import time
import tomllib

CONTROL_PROMPT = "What is 17 times 23?"
NOT_LOGGED_IN = "Not logged in"
GRACE = 30  # seconds to wait for the result event, for its cost, after a Skill call
MAX_RUNS = 5
# The only parts of the caller's environment the CLI gets. The token is the one secret.
ENV_KEEP = ("PATH", "CLAUDE_CODE_OAUTH_TOKEN", "LANG", "LC_ALL", "TMPDIR", "USER", "TERM")

CURRENT = {"pgid": None}   # the running child's process group, for the signal handler
STATE = {}                 # what the report is made from, see main()


class Terminated(BaseException):
    """SIGTERM or SIGINT: a cancelled Actions run."""


def log(msg):
    sys.stderr.write("skill-triggers: %s\n" % " ".join(str(msg).split()))
    sys.stderr.flush()


class Run:
    """What one `claude -p` run printed, up to the verdict and the result."""

    def __init__(self):
        self.init = None        # the system/init event
        self.first_tool = None  # (name, input) of the first main-thread tool_use
        self.other_tool = False  # any main-thread tool_use that is not Skill, in any message
        self.result = None      # the result event
        self.timed_out = False
        self.spawn_error = ""
        self.stderr = ""
        self.exit_code = None   # the CLI's own exit status, None when we stopped it

    @property
    def skills(self):
        return (self.init or {}).get("skills") or []

    @property
    def cost(self):
        return float((self.result or {}).get("total_cost_usd") or 0)


def child_env(home):
    env = {"HOME": home}
    for k in ENV_KEEP:
        if k in os.environ:
            env[k] = os.environ[k]
    return env


def kill_group(pgid):
    if pgid:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except OSError:
            pass


def run_claude(args, prompt):
    cwd = tempfile.mkdtemp(prefix="skill-triggers.")
    errf = tempfile.TemporaryFile()
    cmd = [
        args.claude, "-p", prompt, "--model", "opus", "--effort", "high",
        "--output-format", "stream-json", "--verbose", "--max-turns", "1",
        "--permission-mode", "dontAsk", "--setting-sources", "user",
        "--no-session-persistence", "--max-budget-usd", "0.50",
    ]
    run = Run()
    p = None
    try:
        try:
            p = subprocess.Popen(cmd, cwd=cwd, env=child_env(args.home), stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=errf, start_new_session=True)
        except OSError as e:
            run.spawn_error = "cannot start %s: %s" % (args.claude, e)
            return run
        CURRENT["pgid"] = p.pid
        fd = p.stdout.fileno()
        deadline = time.monotonic() + args.timeout
        buf = b""
        stop = False
        while not stop:
            left = deadline - time.monotonic()
            if left <= 0:
                # Past the verdict this is only the cost we stopped waiting for.
                run.timed_out = run.first_tool is None and run.result is None
                break
            ready, _, _ = select.select([fd], [], [], left)
            if not ready:
                continue
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(ev, dict):
                    continue
                had_tool = run.first_tool is not None
                feed(run, ev)
                if run.other_tool:
                    # The model chose a tool other than Skill (first, or after a Skill
                    # call in the same or a later message) that would run next with the
                    # token in reach: stop now. The verdict is already set by first_tool.
                    stop = True
                elif run.first_tool is not None and not had_tool:
                    deadline = min(deadline, time.monotonic() + args.grace)
            if run.result is not None:
                break
    finally:
        if p is not None:
            run.exit_code = p.poll()
            kill_group(p.pid)
            p.wait()
            p.stdout.close()
        CURRENT["pgid"] = None
        try:
            errf.seek(0)
            run.stderr = errf.read()[-400:].decode("utf-8", "replace").strip()
        except OSError:
            pass
        errf.close()
        shutil.rmtree(cwd, ignore_errors=True)
    return run


def feed(run, ev):
    t = ev.get("type")
    if t == "system" and ev.get("subtype") == "init":
        run.init = ev
    elif t == "assistant" and ev.get("parent_tool_use_id") is None:
        content = (ev.get("message") or {}).get("content")
        for b in content if isinstance(content, list) else []:
            if isinstance(b, dict) and b.get("type") == "tool_use":
                inp = b.get("input")
                if run.first_tool is None:
                    run.first_tool = (b.get("name"), inp if isinstance(inp, dict) else {})
                if b.get("name") != "Skill":
                    run.other_tool = True
    elif t == "result":
        run.result = ev


def names_skill(tool, name):
    if not tool or tool[0] != "Skill":
        return False
    got = tool[1].get("skill")
    return isinstance(got, str) and (got == name or got.endswith(":" + name))


def in_init(skills, name):
    return any(s == name or s.endswith(":" + name) for s in skills if isinstance(s, str))


def problem(run):
    """-> (category, detail). The category is short and safe for a public report; the
    detail (model or CLI text) is for the job log only. ("", "") is a valid run."""
    if run.spawn_error:
        return "cannot start claude", run.spawn_error
    if run.timed_out:
        return "timeout", ""
    if run.init is None:
        return "no init event (exit %s)" % ("none" if run.exit_code is None else run.exit_code), run.stderr
    r = run.result
    if r is not None and r.get("is_error") and NOT_LOGGED_IN in str(r.get("result", "")):
        return "not logged in", str(r.get("result", ""))[:120]
    if run.first_tool is None:
        if r is None:
            return "no result", run.stderr
        if r.get("is_error"):
            return "error result %s" % str(r.get("subtype", ""))[:30].replace("|", "/"), str(r.get("result", ""))[:120]
    return "", ""


def note_init(run, counters):
    if run.init:
        if not counters["model"]:
            counters["model"] = str(run.init.get("model") or "")
        if not counters["version"]:
            counters["version"] = str(run.init.get("claude_code_version") or "")


def judge(args, skill, want_load, prompt, counters):
    """-> (status, detail, runs_total, wrong): status pass, flaky, fail or could not run."""
    wrong = total = 0

    def once():
        nonlocal wrong, total
        run = run_claude(args, prompt)
        counters["cost"] += run.cost
        note_init(run, counters)
        why, detail = problem(run)
        if not why and not in_init(run.skills, skill):
            why, detail = "skill not in init", "%s is not in the init skills list" % skill
        if why:
            log("%s: %s%s" % (skill, why, ": " + detail if detail else ""))
            return why
        total += 1
        if names_skill(run.first_tool, skill) != want_load:
            wrong += 1
        return ""

    for _ in range(args.runs):
        why = once()
        if why:
            return "could not run", why, total, wrong
    if wrong == 1:
        for _ in range(2):
            why = once()
            if why:
                return "could not run", why, total, wrong
    if wrong >= 2:
        return "fail", "", total, wrong
    if wrong == 1:
        return "flaky", "", total, wrong
    return "pass", "", total, wrong


def control(args, counters):
    run = run_claude(args, CONTROL_PROMPT)
    counters["cost"] += run.cost
    note_init(run, counters)
    why, detail = problem(run)
    if why:
        log("control: %s%s" % (why, ": " + detail if detail else ""))
        return "could not run", why
    if run.first_tool and run.first_tool[0] == "Skill":
        log("control: loaded %s" % run.first_tool[1].get("skill"))
        return "fail", "loaded a skill"
    return "pass", ""


def clean(s):
    # A zero-width space after @ so no text in the report can mention anyone.
    return " ".join(str(s).split()).replace("@", "@\u200b")


def cell(s, n=70):
    s = clean(s)
    s = s if len(s) <= n else s[: n - 3] + "..."
    return s.replace("|", "\\|")


def code_cell(s, n=70):
    """A prompt as inline code: the fence is longer than any run of backticks inside."""
    s = clean(s)
    if not s:
        return ""
    s = s if len(s) <= n else s[: n - 3] + "..."
    longest = cur = 0
    for ch in s:
        cur = cur + 1 if ch == "`" else 0
        longest = max(longest, cur)
    fence = "`" * (longest + 1)
    return ("%s %s %s" % (fence, s, fence)).replace("|", "\\|")


def verdict():
    st = STATE
    if st["failed"]:
        return 1, "a case failed"
    if st["unrun"]:
        return 2, "something could not run"
    if st["ran"] == 0:
        return 2, "could not run: no case ran"
    return 0, "all pass"


def render(final):
    st = STATE
    out = ["## Skill trigger tests", ""]
    c = st["counters"]
    out.append("Claude Code: %s; model: %s" % (clean(c["version"] or "unknown"), clean(c["model"] or "unknown")))
    out.append("")
    out.append("| Skill | Case | Result | Detail | Prompt |")
    out.append("|---|---|---|---|---|")
    for skill, kind, prompt, status, detail in st["rows"]:
        mark = {"pass": "pass", "fail": "FAIL", "flaky": "flaky", "exempt": "exempt",
                "skipped": "skipped", "could not run": "COULD NOT RUN"}[status]
        out.append("| %s | %s | %s | %s | %s |" % (cell(skill), kind, mark, cell(detail, 90), code_cell(prompt)))
    out.append("")
    for n in st["notices"]:
        out.append("Notice: %s" % clean(n))
    out.append("Total cost: $%.4f (sum of the result events read; a run stopped at a non-Skill tool call may have none)" % c["cost"])
    full = final and not st["only"] and not any(r[3] == "skipped" for r in st["rows"])
    out.append("Coverage: %s" % ("full" if full else "partial"))
    if final:
        code, why = verdict()
        out.append("Exit: %d (%s)" % (code, why))
    else:
        out.append("Partial: the run did not finish; the rows above are what ran.")
    return "\n".join(out) + "\n"


def write_report(final):
    dest = STATE["dest"]
    if not dest:
        return
    try:
        with open(dest, "w") as f:  # a step's summary file is this step's alone
            f.write(render(final))
    except OSError as e:
        log("cannot write %s: %s" % (dest, e))


def on_signal(signum, frame):
    kill_group(CURRENT["pgid"])
    raise Terminated()


def main():
    ap = argparse.ArgumentParser(description="Do skill descriptions still trigger?")
    ap.add_argument("--cases", required=True)
    ap.add_argument("--home", required=True)
    ap.add_argument("--runs", type=int, default=1)
    ap.add_argument("--only")
    ap.add_argument("--claude", default="claude")
    ap.add_argument("--timeout", type=float, default=120)
    ap.add_argument("--grace", type=float, default=GRACE)
    ap.add_argument("--summary")
    args = ap.parse_args()
    if not 1 <= args.runs <= MAX_RUNS:
        ap.error("--runs must be from 1 to %d" % MAX_RUNS)
    args.home = os.path.abspath(args.home)

    cases_dir = os.path.join(args.cases, "skills")
    if not os.path.isdir(cases_dir):
        sys.stderr.write("no skills folder in %s\n" % args.cases)
        return 2
    names = sorted(
        n for n in os.listdir(cases_dir)
        if os.path.isfile(os.path.join(cases_dir, n, "triggers.toml"))
    )
    if args.only:
        names = [n for n in names if n == args.only]
        if not names:
            sys.stderr.write("no triggers.toml for --only %s\n" % args.only)
            return 2

    counters = {"cost": 0.0, "model": "", "version": ""}
    rows = []       # (skill, kind, prompt, status, detail)
    notices = []
    STATE.update(counters=counters, rows=rows, notices=notices, failed=False, unrun=False, ran=0,
                 only=args.only, dest=args.summary or os.environ.get("GITHUB_STEP_SUMMARY"))
    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    ctl, why = control(args, counters)
    rows.append(("(control)", "control", CONTROL_PROMPT, ctl, why))
    if ctl == "could not run":
        STATE["unrun"] = True
        names = []
    elif ctl == "fail":
        STATE["failed"] = True
    write_report(False)

    installed = os.path.join(args.home, ".claude", "skills")
    for name in names:
        try:
            with open(os.path.join(cases_dir, name, "triggers.toml"), "rb") as f:
                spec = tomllib.load(f)
        except (OSError, ValueError) as e:
            log("%s: triggers.toml: %s" % (name, e))
            rows.append((name, "-", "", "could not run", "triggers.toml does not parse"))
            STATE["unrun"] = True
            continue
        if "exempt" in spec:
            reason = spec["exempt"]
            if not isinstance(reason, str) or not reason.strip():
                rows.append((name, "-", "", "could not run", "exempt has no reason"))
                STATE["unrun"] = True
            else:
                rows.append((name, "exempt", "", "exempt", reason))
            continue
        cases = [("load", c) for c in spec.get("load", [])] + [("skip", c) for c in spec.get("skip", [])]
        if not cases:
            rows.append((name, "-", "", "could not run", "no cases and no exempt"))
            STATE["unrun"] = True
            continue
        if not os.path.isdir(os.path.join(installed, name)):
            notices.append("%s: not installed in the fake HOME (absent from the pinned release); skipped" % name)
            rows.append((name, "-", "", "skipped", "not in the installed release"))
            continue
        for kind, c in cases:
            prompt = c.get("prompt") if isinstance(c, dict) else None
            if not isinstance(prompt, str) or not prompt.strip():
                rows.append((name, kind, "", "could not run", "a case has no prompt"))
                STATE["unrun"] = True
                continue
            status, detail, total, wrong = judge(args, name, kind == "load", prompt, counters)
            if status in ("pass", "flaky", "fail"):
                detail = "%d of %d runs wrong" % (wrong, total)
                STATE["ran"] += 1
            rows.append((name, kind, prompt, status, detail))
            if status == "fail":
                STATE["failed"] = True
            elif status == "could not run":
                STATE["unrun"] = True
        write_report(False)

    code, why = verdict()
    if why == "could not run: no case ran":
        log(why)
    finish(args, code)
    return code


def finish(args, code, final=True):
    c = STATE["counters"]
    if STATE["dest"]:
        write_report(final)
        print("skill-triggers: exit %d; model %s; cost $%.4f; %d rows (report in %s)"
              % (code, c["model"] or "unknown", c["cost"], len(STATE["rows"]), STATE["dest"]))
    else:
        sys.stdout.write(render(final))


if __name__ == "__main__":
    try:
        code = main()
    except Terminated:
        code = 2
        if STATE:
            log("stopped by a signal; the report holds what ran")
            if STATE["dest"]:
                write_report(False)
            else:
                sys.stdout.write(render(False))
    except KeyboardInterrupt:
        code = 2
    except Exception as e:  # an uncaught error would exit 1, which means "a case failed"
        sys.stderr.write("skill-triggers.py: %s: %s\n" % (type(e).__name__, e))
        code = 2
    sys.exit(code)
