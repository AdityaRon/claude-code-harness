# Contributing

Thank you for helping. These hooks run on every tool call on the owner's
machines, so every change is read before it merges. The steps below make that
quick.

## A pull request

- One fix or feature per PR, with the reason in its body.
- A behaviour change comes with a test in `tests/` that fails on `main` and
  passes with the change. Please say in the PR body that you ran it both ways.
- Run `bash doctor.sh`, which runs every suite in `tests/`
  ([install.md](../docs/install.md#testing-the-harness)).
  `bash doctor.sh --changed --run` runs only the suites your change calls for
  ([verify.md](../docs/verify.md)).
- A change to `hooks/` or `config/settings.json` is benchmarked against `main`
  in CI. The job fails when a payload's decision changes or its hooks start
  more processes, unless the PR body declares it with an `intended-decisions:`
  or `intended-launches:` line ([releases.md](../docs/releases.md)). To run it
  yourself, commit first, then
  `python3 tools/hook-bench.py --base origin/main --head HEAD --launches shim --gate`
  (`--launches strace` on Linux).
- Leave `CHANGELOG.md` alone: the release workflow writes it.

## Guards

- Guard hardening is frozen since 2026-11-15
  ([#237](https://github.com/AdityaRon/claude-code-harness/issues/237)): no more
  lexer or bypass work goes into the regex guards, and a way past one is listed
  in [known-limitations.md](../docs/known-limitations.md). New deny coverage is
  the owner's call, case by case, on #237. To report a way past a guard, see
  [SECURITY.md](SECURITY.md).
- A guard that denies or asks on a safe command is a bug. A PR with that
  command as a test case is welcome.

## CI and merging

- GitHub holds the CI run on a first PR from a fork until the owner approves
  it. Runs from a fork get a read-only token and no secrets.
- `main` requires four checks: `doctor.sh` on Linux and on macOS, `shellcheck`,
  and the hook benchmark.
- The owner reviews and merges every PR. Merge rights stay with the owner
  because `harness-update.sh` installs each release on the owner's machines
  within six hours.
