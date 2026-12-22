# Jing

English | [简体中文](README.zh-CN.md)

## What Jing does

Jing is a macOS disk cleanup and application uninstaller with a native SwiftUI and AppKit interface (`Jing.app`) and a command-line entry point (`bin/jing`).

In the app, Swift scanners in `JingCore` inspect caches, logs, developer artifacts, downloaded installers, orphaned application files, installed applications, uninstall remnants, and read-only large storage locations (system-level cache preview runs through an elevated script). Deletion and uninstallation are carried out by Bash scripts in `Engine/` that use a bundled source subset of Mole (`Vendor/Mole`). You do not need to install `mo` separately.

## Before you delete

- **Clean deletes permanently**: Confirming a cleanup on the Clean page permanently deletes selected files and directories (and deletes unavailable CoreSimulator devices through `xcrun simctl delete`). It does **not** use the Trash, and deleted items cannot be restored from the Trash.
- **Uninstall uses the Trash, except Homebrew casks**: Uninstalling an app moves the selected `.app` bundle and associated files to `~/.Trash`. If an app is managed by a single-app Homebrew cask, Jing removes the app bundle by running `brew uninstall --cask <token>` (without `--zap`) followed by `brew autoremove`, while moving any selected associated files to the Trash. Casks that install multiple apps are not uninstalled through Homebrew; only the selected `.app` bundle is moved to the Trash.
- **What is preselected on Clean**: Only rebuildable caches and logs are preselected. Expensive developer and package caches (such as Maven, Gradle, Conda, Cargo, Go, npm, Yarn, pnpm, Bun, CocoaPods, NuGet, JetBrains, Xcode DeviceSupport, and editor workspace storage), communication app caches (such as WeChat, WeCom, Feishu/Lark, DingTalk, QQ, Slack, Discord, Telegram, WhatsApp, Teams, and Zoom), downloaded installers (`.dmg`, `.pkg`, `.mpkg`, `.iso`, `.xip`, and installer `.zip` archives), project build output (`node_modules`, `.build`, `target`, `dist`, `venv`, and similar directories), orphaned app leftovers, and Trash contents are **not** preselected. Large manual-management locations (such as iOS backups, local iCloud Drive copies, virtual machines, local AI models, other user folders, and system-managed indexes) are shown as read-only guidance.
- **What is preselected on Uninstall**: Only the app bundle (when doing a full uninstall), disposable caches and logs, and data matching the app's own bundle identifier (or its embedded extensions and helpers, excluding holdback locations such as browser profiles, group containers, and virtual machines) are preselected. Other personal data and system-level helpers must be selected manually by the user. When another copy of the same app or app family is installed, shared data is locked and kept.
- **Fresh re-scan and identity checks (GUI)**: Before removing selections confirmed in the app, the selective execution scripts run a fresh dry-run scan and check live file identity (`device:inode:mtime`, plus byte size for regular files on Clean, bundle and `Info.plist` stamps for apps, and SHA-256 digests for `launchd` property lists and native messaging manifests) immediately before each deletion or Trash move. If a file changed, or if a selected parent directory contains an unselected, protected, or changed child, it is skipped. The interactive CLI commands (`bin/jing clean --apply` and `bin/jing uninstall --apply`) instead use `Engine/preview.sh` or Mole's own interactive flow.
- **Interrupted operations (GUI)**: Once deletion or Trash moves start in the app, an interrupted operation still emits per-item receipts reporting what was completed before the interruption and marking unfinished items as `interrupted`.
- **Shared files with Mole**: Jing shares `~/.config/mole/whitelist`, `~/.cache/mole`, and `~/Library/Logs/mole` (and reads `~/.config/mole/purge_paths` when present) with the Mole CLI. Adding or removing protected paths in Jing edits `~/.config/mole/whitelist` for both tools. Preview runs use temporary files and do not overwrite `~/.config/mole/clean-list.txt`.

## Requirements

- **Operating system**: macOS 14.0 or later.
- **Architecture**: Prebuilt releases are for Apple Silicon (`arm64`) only.
- **Languages**: Simplified Chinese and English, following the macOS system language, with English used for all other system languages.

## Download and install

No prebuilt release is available yet. When releases are published, signed and notarized Apple Silicon DMG packages will appear on [GitHub Releases](https://github.com/elijah7x/jing/releases). Until then, build Jing from source (see [Building from source](#building-from-source)).

Place `Jing.app` in `/Applications` so permission checks and in-app updates work as expected.

## Permissions

Jing runs unsandboxed with Hardened Runtime enabled. You can review and grant macOS privacy permissions in **Settings → Permissions**:

- **Full Disk Access**: Needed to scan protected application caches, sandbox containers, uninstall remnants, and `~/.Trash` (including automatic Trash monitoring for newly trashed apps).
- **App Management**: Needed for macOS to allow moving or modifying application bundles in `/Applications`.
- **Finder Automation**: Used when moving items to the Trash through Finder so "Put Back" metadata is preserved.

Some items require an **administrator password**: scanning or cleaning system caches and logs (`System` data), removing applications from root-owned or non-writable folders, and trashing system-level launch agents, launch daemons, privileged helper tools, or package receipts. Jing requests elevation on demand through the standard macOS authentication prompt (`osascript` with administrator privileges) and does not install a persistent privileged helper or `sudoers` rule.

## Using the app

- **Clean**: Run a scan to inspect user caches, logs, developer artifacts, installers, orphaned leftovers, Trash contents, and read-only storage guidance. You can optionally run a system data scan (prompts for an administrator password). Expand any group to review individual paths, change checkboxes, or click the shield button to add or remove a path in `~/.config/mole/whitelist`. Paths held by a running app show the blocking app's name. Confirming deletion permanently removes the selected items and opens a per-item receipt (`deleted`, `skipped`, `failed`).
- **Uninstall**: Choose an installed app to inspect its bundle and associated files, or switch to data-only mode to keep the `.app` bundle. If the target app is running, Jing can ask it to quit normally and, if processes remain running, force quit processes belonging to that app bundle before re-inspecting. Review preselected caches, logs, and identifier data, optionally select other personal data or system helpers, and confirm. When Full Disk Access is granted, Jing also monitors `~/.Trash` for newly trashed `.app` bundles (ignoring apps Jing itself moved) and lets you review and trash their remnants while leaving the original `.app` in the Trash.

## Command line

Run `bin/jing` from a source checkout as a normal user (it refuses to run as `root`). All read-only commands write JSON to standard output and send diagnostics to standard error; clean previews (`clean`, `clean --full`) and single-app uninstall preview (`uninstall "/Applications/Example.app"`) compile and run the `jing-plan` Swift target on first use, while `uninstall --list` and `history` use the bundled Mole scripts directly:

```sh
bin/jing clean
bin/jing clean --full
bin/jing uninstall --list
bin/jing uninstall "/Applications/Example.app"
bin/jing history --limit 10
```

Interactive commands require a terminal (`TTY`); saved JSON plans cannot authorize file removal:

| Command | Behavior |
| --- | --- |
| `bin/jing clean --apply` | Scans user caches, logs, and diagnostic reports (`~/Library/Caches`, `~/Library/Logs`, `~/Library/Logs/DiagnosticReports`), prompts for item numbers, and moves selected items to the Trash after you type `TRASH`. Unlike the GUI Clean page, this command uses the Trash and does not delete broader `--full` categories. |
| `bin/jing clean --whitelist` | Opens the interactive Mole whitelist editor for `~/.config/mole/whitelist`. |
| `bin/jing uninstall --apply ["/Applications/Example.app" ...]` | Runs the interactive Mole uninstaller (`--keep-data` by default; press `D` to review personal data, `Enter` to confirm, `Esc` or `Q` to cancel). Handles running apps, login items, Dock entries, LaunchServices, and Homebrew casks (`brew uninstall --cask` and `brew autoremove`). |

## Privacy, network and updates

- **No telemetry**: Jing collects no analytics, usage telemetry, or crash reports, and requires no account.
- **Update checks**: The only automatic network requests check for new versions shortly after launch and every 6 hours while running, then download the update if there is one. Jing reads a public `updates.json` from GitHub Pages (or `raw.githubusercontent.com`) and falls back to the GitHub Releases API, using an ephemeral `URLSession` with cookies and URL caching disabled. No device identifier, channel, or usage data is sent.
- **User control**: Automatic updates are on by default. Turn them off in **Settings → About → Update Preferences** to check, download, and install only when you click. The same place switches between the Stable, Preview, and Beta channels.
- **Verified installation**: Updates download over HTTPS from GitHub hosts only. Jing verifies file size, SHA-256 digest, bundle identifier, version and build, Developer ID code signature, and Gatekeeper status before anything is replaced. A verified update installs when you quit Jing, when you click **Restart to Update**, or while Jing is idle with its window closed; it never interrupts a scan, clean, or uninstall. If the swap fails, the previous version is restored.

## Known limits

- Prebuilt releases and `scripts/release_notarize.sh` target Apple Silicon (`arm64`) only.
- File identity checks (`device:inode:mtime` and regular-file size) verify the directory or file node itself; they cannot prove that every nested file inside a directory subtree remained unchanged if the top-level directory timestamp did not change.
- Missing permissions, running processes, active SQLite databases or downloads, cloud-synced project directories, and scan timeouts narrow coverage. An empty result does not guarantee every location was readable.
- Apps that require an official vendor uninstaller (such as endpoint security tools) or reside in restricted layouts under mutable parent directories are marked read-only and are not removed automatically.
- Moving items to the Trash during Uninstall does not free disk space until you empty the Trash in Finder.

## Removing Jing

1. Quit Jing and move `/Applications/Jing.app` to the Trash.
2. Optionally remove Jing's own preferences, caches, and state files:
   - `~/Library/Preferences/com.elijah7x.Jing.plist`
   - `~/Library/Caches/com.elijah7x.Jing`
   - `~/Library/Application Support/Jing` (downloaded updates)
   - `~/Library/Saved Application State/com.elijah7x.Jing.savedState`
3. `~/.config/mole/whitelist`, `~/.cache/mole`, and `~/Library/Logs/mole` are shared with the Mole CLI. Remove them only if you do not use `mo` or no longer want to keep shared whitelist rules, caches, and logs.

## Relationship to Mole

Jing includes a GPL-3.0 source subset of the [tw93/Mole](https://github.com/tw93/Mole) CLI in `Vendor/Mole` (pinned to the commit in [`Vendor/Mole/REVISION`](Vendor/Mole/REVISION); see [`Vendor/README.md`](Vendor/README.md)). Jing builds on Mole's cleaning, uninstall, and protection rules, and adds its own Swift scanners, selective execution and receipt scripts, privilege elevation wrapper, and native macOS interface. Not all scanning or classification rules come from the upstream Mole CLI.

"Mole" and the Mole logo are trademarks of the Mole project (see [`Vendor/Mole/TRADEMARK.md`](Vendor/Mole/TRADEMARK.md)). Jing is an independent open-source project and is not affiliated with or endorsed by Mole.

## Building from source

- **Xcode 26** (with the macOS 26 SDK and Swift 6) is required to build `Jing.app`, because the window backdrop and permission companion compile against SwiftUI's `glassEffect` API (`#available(macOS 26.0, *)`) while targeting macOS 14.0 and later at runtime.
- Open the committed `Jing.xcodeproj` directly in Xcode and build the `Jing` scheme. [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`xcodegen generate`) is only needed when regenerating the project after editing `project.yml`.
- **Code signing**: Sign local builds with your own signing identity in Xcode (such as an Apple Development or Developer ID certificate). Without a stable signing identity, macOS privacy permissions (Full Disk Access, App Management, Finder Automation) may reset after each build. Administrator operations also require a signed `.app` bundle whose `codesign` code hash matches the running process (`Packages/JingCore/Sources/JingCore/PrivilegedAuth.swift`).

## Tests

Run the Swift package tests, shell syntax check, and isolated regression tests from the repository root:

```sh
swift test --package-path Packages/JingCore
swift build --package-path Packages/JingCore
for file in bin/jing Engine/*.sh scripts/*.sh Tests/*.sh; do /bin/bash -n "$file" || exit 1; done
python3 Tests/engine.py
python3 Tests/selection_regression.py
python3 Tests/selected.py
python3 Tests/clean_interrupt.py
python3 Tests/uninstall_interrupt.py
/bin/bash Tests/uninstall.sh
/bin/bash Tests/privileged.sh
```

All destructive integration tests create an isolated temporary `HOME` and mock Trash directory and disable elevation (`MOLE_TEST_NO_AUTH=1`), so they never modify your real home directory, installed apps, or Homebrew state. `Tests/privileged.sh` runs without `root` to verify that root entry points keep their files private and start only system tools.

## License

Jing is licensed under [`GPL-3.0-only`](LICENSE). Bundled Mole CLI files in `Vendor/Mole` are licensed under [`GPL-3.0`](Vendor/Mole/LICENSE), subject to [`Vendor/Mole/TRADEMARK.md`](Vendor/Mole/TRADEMARK.md).

See [`docs/Architecture.md`](docs/Architecture.md) for architecture details, [`CONTRIBUTING.md`](CONTRIBUTING.md) for contributor guidelines, and [`SECURITY.md`](SECURITY.md) for vulnerability reporting.
