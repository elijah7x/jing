# Security Policy

## Supported Versions

No tagged public release has been published yet. Security fixes currently apply to the latest commit on `main`. Once releases are published, only the latest release running on macOS 14.0 or later will receive security updates.

| Version | Supported |
| --- | --- |
| `main` (unreleased) | Yes |
| Older snapshots | No |

## Reporting a Vulnerability

Please do **not** report security vulnerabilities through public GitHub issues, pull requests, or discussions. This includes issues involving privilege elevation (`PrivilegedAuth`), symlink or time-of-check/time-of-use (TOCTOU) path validation, unintended deletion outside selected items, code-signature checks, or update verification (`Jing/JingUpdates.swift` and `Packages/AppUpdateKit`).

Report suspected vulnerabilities privately using [GitHub Security Advisories](https://github.com/elijah7x/jing/security/advisories/new).

When submitting a report, please include:

- The Jing version and build number (or commit SHA if built from source)
- Your macOS version
- Minimal steps or a synthetic test case to reproduce the issue
- What happened and what security boundary was crossed

## Removing Personal Paths from Logs

Jing shares `~/Library/Logs/mole` (including `operations.log` and `deletions.log`) with the Mole CLI. Those log files record full filesystem paths of scanned, skipped, trashed, or deleted items.

Before attaching log excerpts, crash reports, or terminal output to an advisory, remove or redact your macOS username, home directory path, external volume names, project folder names, and any other personal or sensitive paths.
