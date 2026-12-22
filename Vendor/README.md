# Mole CLI

Vendored from [tw93/Mole](https://github.com/tw93/Mole/tree/63bbec22994ccd0bc7dffc76b85afcdf18955225), under [GPL-3.0](Mole/LICENSE). See [upstream brand policy](Mole/TRADEMARK.md). Jing is an independent project and is not affiliated with or endorsed by Mole.

The files in Mole are a source subset of the macOS CLI at the commit in Mole/REVISION, plus that revision marker. The source selection is bin/clean.sh, bin/installer.sh (verbatim from 63bbec22, no local patches), bin/uninstall.sh, bin/history.sh, lib/clean, lib/core, lib/ui, lib/uninstall, lib/manage/whitelist.sh, lib/optimize/catalog.sh, LICENSE and TRADEMARK.md. The catalog is a dependency of the whitelist editor. No binary downloads, updater, closed-source code or official artwork are included.

Local modification (2026-12-17): lib/core/file_ops.sh resets _JING_CONFIRMED_TRASH_PATH on entry to mole_delete and sets it only after _mole_move_to_trash succeeds. Keep this signal when updating the snapshot. Jing requires it for positive Trash receipts, since upstream also returns zero when the object is already missing.

Whenever this snapshot is updated, review the Swift ports in Packages/JingCore (NativeCleanScanner, CleanUserCachesScanner, CleanDeveloperScanner, CleanAppsAndLeftoversScanner, InstallerScanner, PurgeScanner, CleanProtection, MoleWhitelist, MolePlan, AppInventoryScanner and UninstallRemnantScanner) and the bridge scripts in Engine/ (preview.sh, clean-selected.sh, uninstall-selected.sh, privileged.sh, running-bridge.sh, purge-bridge.sh, installer-bridge.sh, review.sh and match.sh) so preview rules, protection patterns, whitelist parsing and execution guards stay aligned.

Before replacing this snapshot, check the field order in emit_deduplicated_dry_run_ledger, _batch_scan_app_details / _batch_scan_app_details_impl and load_applications, the meaning of --keep-data, and the signature of mole_delete. Then run the checks listed in the root README.md. Do not point a destructive command at the host during integration tests.
