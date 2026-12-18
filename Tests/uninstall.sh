#!/bin/bash
# Run inside a new HOME with a synthetic app, no system integrations.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/jing-uninstall.XXXXXXXX")
export HOME="$(cd "$work" && pwd -P)"
export TMPDIR="$HOME/tmp"
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 MOLE_TEST_TRASH_DIR="$HOME/Trash"
export MOLE_DELETE_MODE=trash
unset MOLE_DRY_RUN SUDO_USER
trap '/usr/bin/find "$work" -depth -delete' EXIT
mkdir -p "$TMPDIR" "$HOME/Applications" "$HOME/Library/Preferences" "$HOME/Trash"
id=org.jing.EphemeralFixture
app="$HOME/Applications/Jing Ephemeral Fixture.app"
cache="$HOME/Library/Caches/$id"
prefs="$HOME/Library/Preferences/$id.plist"
mkdir -p "$app/Contents" "$cache"
plutil -create xml1 "$app/Contents/Info.plist"
plutil -insert CFBundleIdentifier -string "$id" "$app/Contents/Info.plist"
echo payload > "$cache/data"
echo preserved > "$prefs"
(
    source "$PWD/Vendor/Mole/bin/uninstall.sh"
    _MOLE_UNINSTALL_LIVE_APP_ROOTS=("$HOME/Applications")
    _MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
    pkg_receipt_nonstandard_app_paths() { :; }
    get_brew_cask_name() { return 1; }
    stop_launch_services() { :; }
    unregister_app_bundle() { :; }
    refresh_launch_services_after_uninstall() { :; }
    remove_login_item() { :; }
    remove_apps_from_dock() { :; }
    force_kill_app() { :; }
    _uninstall_app_running_by_executable() { return 1; }
    _uninstall_match_loaded_background_items() { :; }
    drain_pending_input() { :; }
    MOLE_UNINSTALL_FAILED_APPS=0
    MOLE_UNINSTALL_WITH_DATA=0
    source "$PWD/Engine/match.sh"
    apps_data=("0|$app|Jing Ephemeral Fixture|$id|0|Never")
    match_apps_by_name "$app" "$app"
    [[ ${#selected_apps[@]} == 0 ]]
    match_apps_by_name "$app"
    [[ ${#selected_apps[@]} == 1 ]]
    batch_uninstall_applications <<< ""
    [[ $MOLE_UNINSTALL_FAILED_APPS -eq 0 ]]
)
[[ ! -e "$app" && ! -e "$cache" && -s "$prefs" ]]
[[ -n "$(find "$HOME/Trash" -name Info.plist -print -quit)" ]]
[[ -n "$(find "$HOME/Trash" -name data -print -quit)" ]]
echo 'PASS: app and cache moved to mock Trash, settings kept'
