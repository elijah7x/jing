#!/bin/bash
# Loads the root entry points' libraries without root and checks that nothing below the
# user's home is written and no program outside the system directories is started.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
[[ $EUID -ne 0 ]] || { echo 'Run without root' >&2; exit 1; }
box=$(mktemp -d /private/tmp/jing-elevated.test.XXXXXX)
trap 'chmod -R u+w "$box"; rm -rf "$box"' EXIT
mkdir -m 0700 "$box/state"
mkdir -p "$box/home/Library/Logs" "$box/victim" "$box/bin"
ln -s "$box/victim" "$box/home/Library/Logs/mole"
for tool in gtimeout timeout brew perl; do
    printf '#!/bin/bash\necho %s >> "%s/started"\nexit 1\n' "$tool" "$box" > "$box/bin/$tool"
    chmod +x "$box/bin/$tool"
done
for command in clean uninstall; do
    env -i HOME="$box/home" PATH="$box/bin:/usr/bin:/bin" JING_PRIVATE_DIR="$box/state" MOLE_TEST_NO_AUTH=1 \
        SUDO_USER="$(id -un)" SUDO_UID="$(id -u)" SUDO_GID="$(id -g)" MOLE_CURRENT_COMMAND="$command" \
        /bin/bash -c '
            set -euo pipefail
            mole_root="$1/Vendor/Mole"
            source "$1/Engine/privileged.sh"
            source "$mole_root/bin/$2.sh"
            jing_privileged_overrides
            [[ "$HOME" == "$3/home" && "$PATH" == /usr/bin:/bin:/usr/sbin:/sbin ]]
            [[ "${MO_TIMEOUT_BIN:-/usr/bin/timeout}" == /usr/bin/* ]]
            [[ "$LOG_FILE" == "$3/state/"* && "$OPERATIONS_LOG_FILE" == "$3/state/"* ]]
            ensure_user_dir "$HOME/.cache/mole"
            ensure_user_file "$HOME/.cache/mole/x"
            log_operation "$2" REMOVED /tmp/example 1KB
            _mole_delete_log trash 1 ok /tmp/example
            log_info done > /dev/null
            # What sudo -u leaves in the environment must not make Mole act for root.
            [[ "$(SUDO_USER=root SUDO_UID=0 SUDO_GID=0 "${JING_AS_USER_ENV[@]}" HOME="$HOME" /bin/bash -c '"'"'
                source "$1/lib/core/base.sh"
                printf "%s %s %s" "$(get_invoking_uid)" "$(get_invoking_home)" "${MOLE_DELETE_LOG-}"
            '"'"' _ "$mole_root")" == "$(/usr/bin/id -u) $HOME " ]]
        ' _ "$root" "$command" "$box" > /dev/null
done
[[ -s "$box/state/Library/Logs/mole/operations.log" && -s "$box/state/Library/Logs/mole/deletions.log" ]]
[[ ! -e "$box/started" && ! -e "$box/home/.cache" && -z "$(ls -A "$box/victim")" ]]
for private in "" /tmp "$box/home"; do
    rc=0
    env -i HOME="$box/home" PATH=/usr/bin:/bin JING_PRIVATE_DIR="$private" /bin/bash -c \
        'mole_root="$1/Vendor/Mole"; source "$1/Engine/privileged.sh"' _ "$root" || rc=$?
    [[ $rc -eq 77 ]]
done
echo 'PASS: root keeps its files private and starts system tools only'
