#!/bin/bash
# Sourced by the root entry points (preview.sh clean system, clean-selected.sh system,
# uninstall-selected.sh --privileged) before any of Mole's libraries.
# mole_root must be set and HOME must be the invoking user's home.
#
# Mole expects to run as the user, so its libraries write logs and caches below HOME and
# look tools up in PATH. As root that would follow symlinks and start programs the user can
# replace. Root therefore keeps its own files in JING_PRIVATE_DIR, which PrivilegedAuth
# creates for one run, and PATH holds only system directories. PrivilegedAuth appends the
# logs to the user's own files with the user's rights.
case "${JING_PRIVATE_DIR:-}" in
    /private/tmp/jing-elevated.*/state) ;;
    *) exit 77 ;;
esac
[[ -d "$JING_PRIVATE_DIR" && ! -L "$JING_PRIVATE_DIR" && -O "$JING_PRIVATE_DIR" ]] || exit 77

export PATH=/usr/bin:/bin:/usr/sbin:/sbin
# Only for commands started with sudo -u "$SUDO_USER".
readonly JING_USER_PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
# sudo tells its child that root called it. Mole would then act for root instead of the user.
readonly -a JING_AS_USER_ENV=(/usr/bin/env -u SUDO_USER -u SUDO_UID -u SUDO_GID -u SUDO_COMMAND -u MOLE_DELETE_LOG -u MOLE_PKG_RECEIPT_CACHE_FILE)

export MOLE_DELETE_LOG="$JING_PRIVATE_DIR/Library/Logs/mole/deletions.log"
export MOLE_PKG_RECEIPT_CACHE_FILE="$JING_PRIVATE_DIR/pkg_receipt_apps"

source "$mole_root/lib/core/base.sh"

# Root creates files in its private directory only.
_jing_is_private() {
    [[ "${1:-}" == "$JING_PRIVATE_DIR"/* && "$1/" != */../* ]]
}
ensure_user_dir() {
    _jing_is_private "${1:-}" || return 0
    /bin/mkdir -p "$1" 2> /dev/null || true
}
ensure_user_file() {
    _jing_is_private "${1:-}" || return 0
    ensure_user_dir "${1%/*}"
    [[ -e "$1" ]] || : >> "$1" 2> /dev/null || true
}

# log.sh fixes its file names from HOME when it is loaded.
_jing_home="$HOME"
HOME="$JING_PRIVATE_DIR"
source "$mole_root/lib/core/log.sh"
HOME="$_jing_home"
unset _jing_home

# Call after the command's own libraries are loaded; they define these names.
jing_privileged_overrides() {
    publish_installed_apps_cache() { return 0; }
    is_homebrew_available() { (PATH="$JING_USER_PATH"; command -v brew > /dev/null 2>&1); }
    # Never execute Homebrew probes as root.
    _mole_brew_probe() {
        local duration="$1"
        shift
        run_with_timeout "$duration" /usr/bin/sudo -n -u "$SUDO_USER" \
            "${JING_AS_USER_ENV[@]}" HOME="$HOME" PATH="$JING_USER_PATH" HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1 \
            /bin/bash --noprofile --norc -c 'brew "$@"' mole-brew-probe "$@"
    }
}
