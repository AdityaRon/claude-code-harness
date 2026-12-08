# Security

## Reporting

Please report privately, not in a public issue or PR: use **Report a
vulnerability** on this repo's Security tab
(<https://github.com/AdityaRon/claude-code-harness/security/advisories/new>).

Worth a private report:

- a hook or script that runs code taken from its input, or writes a secret to a
  log, a state file or a transcript;
- a way past a guard. Under the
  [#237](https://github.com/AdityaRon/claude-code-harness/issues/237) freeze the
  owner decides whether it is fixed or listed in
  [known-limitations.md](../docs/known-limitations.md);
- anything that makes `install.sh` or `harness-update.sh` install code other
  than the release they name;
- a workflow that gives a fork, or a comment from someone other than the owner,
  the repo's token or secrets.

## Supported versions

Only the latest release. `harness-update.sh` installs each new release within
six hours, so a fix ships as a new patch release.

## What to expect

One person maintains this repo. Reports are read as time allows, with no fixed
response time.
