# Changelog

## [Unreleased]

### Added

- Native macOS 14+ application (`Jing.app`, SwiftUI and AppKit) for disk cleanup and application uninstallation, alongside the `bin/jing` command-line tool.
- Swift scanners in `JingCore` for user caches, logs, developer artifacts, downloaded installers, orphaned application leftovers, read-only manual storage guidance, installed application inventory, and uninstall remnants.
- Selective execution and receipt scripts in `Engine/` built on a bundled GPL-3.0 source subset of `tw93/Mole`, with fresh pre-execution re-scans, live file identity checks, and per-item receipts including interrupted runs.
- Permanent deletion workflow for Clean and Trash-based workflow for Uninstall (with `brew uninstall --cask` and `brew autoremove` for single-app Homebrew casks, running-app quit and force-quit support, and automatic Trash monitoring for newly trashed apps when Full Disk Access is granted).
- Shared Mole state support (`~/.config/mole/whitelist`, `~/.cache/mole`, and `~/Library/Logs/mole`).
- On-demand administrator execution (`PrivilegedAuth` and `Engine/privileged.sh`) verifying a root-owned bundle copy against the running process code hash, restricting root `PATH` to system directories, isolating root logs and caches to a private root-owned state directory, and appending logs to `~/Library/Logs/mole` with the invoking user's rights.
- GitHub Releases update checker and verified DMG installer (`JingUpdater`), with no telemetry.
- Simplified Chinese and English interface localization.
