# Contributing to Jing

## Setup

- **Requirements**: macOS 14.0 or later and **Xcode 26** (Swift 6 and the macOS 26 SDK, required to compile `glassEffect` under `#available(macOS 26.0, *)`).
- **Project file**: Open the committed `Jing.xcodeproj` directly in Xcode and build the `Jing` scheme. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen) and run `xcodegen generate` only when you edit `project.yml`.
- **Code signing**: Sign local builds with your own signing identity in Xcode. Rebuilding unsigned or ad-hoc binaries can cause macOS privacy permissions (Full Disk Access, App Management, Finder Automation) to reset after each build, and administrator operations (`PrivilegedAuth`) require a signed `.app` bundle whose `codesign` code hash matches the running process.

## Tests

Run the Swift package tests, shell syntax checks, and regression suites from the repository root before submitting changes:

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

`Tests/privileged.sh` runs without `root` and verifies that root entry points keep their files private and start only system tools.

## Destructive Test Isolation

Every test that deletes files, moves items to the Trash, or exercises uninstallation **must** run inside an isolated temporary `HOME` and mock Trash directory (`MOLE_TEST_TRASH_DIR`, `MOLE_TEST_NO_AUTH=1`). Never point destructive commands or tests at the host user's real directories, installed applications, system services, or Homebrew setup.

## Alignment with Mole and Code Conventions

- **Upstream rule alignment**: Core cleanup, uninstallation, remnant matching, Homebrew Cask handling, and whitelist/protection rules must stay aligned with the vendored [tw93/Mole](https://github.com/tw93/Mole) snapshot pinned in [`Vendor/Mole/REVISION`](Vendor/Mole/REVISION). Do not add business-logic patches directly inside `Vendor/Mole` beyond the documented `_JING_CONFIRMED_TRASH_PATH` signal in `Vendor/Mole/lib/core/file_ops.sh`; when updating the snapshot, review the corresponding Swift ports in `Packages/JingCore` and bridge scripts in `Engine/` (see [`Vendor/README.md`](Vendor/README.md)).
- **Localization**: Swift source uses Simplified Chinese as the localization key (`project.yml` sets `developmentLanguage: en`); English translations live in `Jing/Localizable.xcstrings` and `Info.plist` texts live in `Jing/InfoPlist.xcstrings`. Simplified Chinese systems show Chinese, and all other system languages show English. Strings in `JingCore` are looked up in the app's catalog too, so they must be added to `Jing/Localizable.xcstrings` by hand. Program logic must use stable enums, identifiers, or protocol fields and must never compare displayed localized strings.
- **Detailed repository contract**: Read [`AGENTS.md`](AGENTS.md) and [`docs/Architecture.md`](docs/Architecture.md) before changing scanning, execution, or privilege elevation paths.
