#!/usr/bin/env python3
"""Does each skill's description still make Claude load it on a cold prompt?

For every skill with a triggers.toml in a claude-code-skills checkout, run
`claude -p` once per prompt in a fake HOME that holds the skills under test, read
the stream-json events, and note whether the first main-thread tool call is the
Skill tool naming that skill. A [[load]] case wants a load; a [[skip]] case
(a near miss) wants none.

  skill-triggers.py --cases DIR --home DIR [--runs N] [--only NAME]
                    [--claude PATH] [--timeout S] [--summary FILE]

  --cases DIR   a skills checkout; reads <DIR>/skills/*/triggers.toml
  --home DIR    the fake HOME, with the skills under test in .claude/skills
  --runs N      runs per case before the retry rule (default 1)
  --only NAME   one skill only
  --claude PATH the claude binary (default: claude); tests point it at a stub
  --timeout S   seconds per run (default 120)
  --summary F   write the markdown report to F (default: $GITHUB_STEP_SUMMARY
                if set, else stdout)

A case passes when every run came out as wanted. After N runs with one wrong
outcome, two more runs: 2 wrong of the runs is a fail, 1 wrong is "flaky"
(listed, not failed). A fixed control prompt must load no skill at all.
A skill whose folder is not in <home>/.claude/skills is skipped with a notice;
one that is there but absent from the init event's skills list could not run.

Exit 0 all pass (flaky and skipped included), 1 a case or the control failed,
2 something could not run and nothing failed. Needs python 3.11+ (tomllib).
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
GRACE = 30  # seconds to wait for the result event, for its cost, after the verdict


class Run:
    """What one `claude -p` run printed, up to the verdict and the result."""

    def __init__(self):
        self.init = None        # the system/init event
        self.first_tool = None  # (name, input) of the first main-thread tool_use
        self.result = None      # the result event
        self.timed_out = False
        self.spawn_error = ""
        self.stderr = ""

    @property
    def skills(self):
        return (self.init or {}).get("skills") or []

    @property
    def cost(self):
        return float((self.result or {}).get("total_cost_usd") or 0)


def run_claude(args, prompt):
    cwd = tempfile.mkdtemp(prefix="skill-triggers.")
    errf = tempfile.TemporaryFile()
    cmd = [
        args.claude, "-p", prompt, "--model", "opus", "--effort", "high",
        "--output-format", "stream-json", "--verbose", "--max-turns", "1",
        "--permission-mode", "dontAsk", "--setting-sources", "user",
        "--no-session-persistence", "--max-budget-usd", "0.50",
    ]
    env = dict(os.environ, HOME=args.home)
    run = Run()
    p = None
    try:
        try:
            p = subprocess.Popen(cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=errf, start_new_session=True)
        except OSError as e:
            run.spawn_error = "cannot start %s: %s" % (args.claude, e)
            return run
        fd = p.stdout.fileno()
        deadline = time.monotonic() + args.timeout
        buf = b""
        while True:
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
                if run.first_tool is not None and not had_tool:
                    deadline = min(deadline, time.monotonic() + GRACE)
            if run.result is not None:
                break
    finally:
        if p is not None:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except OSError:
                pass
            p.wait()
            p.stdout.close()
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
        if run.first_tool is None:
            content = (ev.get("message") or {}).get("content")
            for b in content if isinstance(content, list) else []:
                if isinstance(b, dict) and b.get("type") == "tool_use":
                    inp = b.get("input")
                    run.first_tool = (b.get("name"), inp if isinstance(inp, dict) else {})
                    break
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
    """Why this run says nothing about triggering, or "" when it is a valid run."""
    if run.spawn_error:
        return run.spawn_error
    if run.timed_out:
        return "timed out"
    if run.init is None:
        return "no init event" + (": " + run.stderr if run.stderr else "")
    r = run.result
    if r is not None and r.get("is_error") and NOT_LOGGED_IN in str(r.get("result", "")):
        return "not logged in"
    if run.first_tool is None:
        if r is None:
            return "the stream ended with no result"
        if r.get("is_error"):
            return "error result %s: %s" % (r.get("subtype"), str(r.get("result", ""))[:120])
    return ""


def judge(args, skill, want_load, prompt, counters):
    """-> (status, detail, runs_total, wrong): status pass, flaky, fail or could not run."""
    wrong = total = 0

    def once():
        nonlocal wrong, total
        run = run_claude(args, prompt)
        counters["cost"] += run.cost
        if run.init and not counters["model"]:
            counters["model"] = run.init.get("model") or ""
        why = problem(run)
        if not why and not in_init(run.skills, skill):
            why = "%s is not in the init skills list" % skill
        if why:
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
    if run.init and not counters["model"]:
        counters["model"] = run.init.get("model") or ""
    why = problem(run)
    if why:
        return "could not run", why
    if run.first_tool and run.first_tool[0] == "Skill":
        return "fail", "loaded %s" % run.first_tool[1].get("skill")
    return "pass", ""


def cell(s, n=70):
    s = " ".join(str(s).split()).replace("|", "\\|")
    return s if len(s) <= n else s[: n - 3] + "..."


def main():
    ap = argparse.ArgumentParser(description="Do skill descriptions still trigger?")
    ap.add_argument("--cases", required=True)
    ap.add_argument("--home", required=True)
    ap.add_argument("--runs", type=int, default=1)
    ap.add_argument("--only")
    ap.add_argument("--claude", default="claude")
    ap.add_argument("--timeout", type=float, default=120)
    ap.add_argument("--summary")
    args = ap.parse_args()
    if args.runs < 1:
        ap.error("--runs must be at least 1")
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

    counters = {"cost": 0.0, "model": ""}
    rows = []       # (skill, kind, prompt, status, detail)
    notices = []
    failed = unrun = False

    ctl, why = control(args, counters)
    rows.append(("(control)", "control", CONTROL_PROMPT, ctl, why))
    if ctl == "could not run":
        failed, unrun, names = False, True, []
    elif ctl == "fail":
        failed = True

    installed = os.path.join(args.home, ".claude", "skills")
    for name in names:
        try:
            with open(os.path.join(cases_dir, name, "triggers.toml"), "rb") as f:
                spec = tomllib.load(f)
        except (OSError, ValueError) as e:
            rows.append((name, "-", "", "could not run", "triggers.toml: %s" % e))
            unrun = True
            continue
        if "exempt" in spec:
            reason = spec["exempt"]
            if not isinstance(reason, str) or not reason.strip():
                rows.append((name, "-", "", "could not run", "exempt has no reason"))
                unrun = True
            else:
                rows.append((name, "exempt", "", "exempt", reason))
            continue
        cases = [("load", c) for c in spec.get("load", [])] + [("skip", c) for c in spec.get("skip", [])]
        if not cases:
            rows.append((name, "-", "", "could not run", "no cases and no exempt"))
            unrun = True
            continue
        if not os.path.isdir(os.path.join(installed, name)):
            notices.append("%s: not installed in the fake HOME (absent from the pinned release); skipped" % name)
            rows.append((name, "-", "", "skipped", "not in the installed release"))
            continue
        for kind, c in cases:
            prompt = c.get("prompt") if isinstance(c, dict) else None
            if not isinstance(prompt, str) or not prompt.strip():
                rows.append((name, kind, "", "could not run", "a case has no prompt"))
                unrun = True
                continue
            status, detail, total, wrong = judge(args, name, kind == "load", prompt, counters)
            if status in ("pass", "flaky", "fail"):
                detail = "%d of %d runs wrong" % (wrong, total)
            rows.append((name, kind, prompt, status, detail))
            if status == "fail":
                failed = True
            elif status == "could not run":
                unrun = True

    out = ["## Skill trigger tests", ""]
    out.append("| Skill | Case | Result | Detail | Prompt |")
    out.append("|---|---|---|---|---|")
    for skill, kind, prompt, status, detail in rows:
        mark = {"pass": "pass", "fail": "FAIL", "flaky": "flaky", "exempt": "exempt",
                "skipped": "skipped", "could not run": "COULD NOT RUN"}[status]
        out.append("| %s | %s | %s | %s | %s |" % (cell(skill), kind, mark, cell(detail, 90), cell(prompt)))
    out.append("")
    for n in notices:
        out.append("Notice: %s" % n)
    out.append("Model: %s" % (counters["model"] or "unknown"))
    out.append("Total cost: $%.4f (sum of the result events' total_cost_usd)" % counters["cost"])
    code = 1 if failed else 2 if unrun else 0
    out.append("Exit: %d (%s)" % (code, {0: "all pass", 1: "a case failed", 2: "something could not run"}[code]))
    text = "\n".join(out) + "\n"

    dest = args.summary or os.environ.get("GITHUB_STEP_SUMMARY")
    if dest:
        with open(dest, "a") as f:
            f.write(text)
        print("skill-triggers: exit %d; model %s; cost $%.4f; %d rows (report in %s)"
              % (code, counters["model"] or "unknown", counters["cost"], len(rows), dest))
    else:
        sys.stdout.write(text)
    return code


if __name__ == "__main__":
    try:
        code = main()
    except KeyboardInterrupt:
        code = 2
    except Exception as e:  # an uncaught error would exit 1, which means "a case failed"
        sys.stderr.write("skill-triggers.py: %s: %s\n" % (type(e).__name__, e))
        code = 2
    sys.exit(code)
