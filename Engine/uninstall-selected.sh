#!/bin/bash
# Non-interactive selective uninstall and associated-data Trash execution.
# fd 3 is reserved exclusively for 3-field NUL-terminated receipts:
#   path\0status\0reason\0
# All diagnostics and upstream library output go to stderr.
set -euo pipefail
exec 3>&1 1>&2

script_dir="$(cd "$(dirname "$0")" && pwd)"
preview_script="$script_dir/preview.sh"
mole_root="$(cd "$script_dir/../Vendor/Mole" && pwd)"
if [[ ! -f "$preview_script" || ! -f "$mole_root/bin/uninstall.sh" ]]; then
    echo 'Missing preview.sh or Vendor/Mole uninstall library' >&2
    exit 78
fi

is_valid_stamp() {
    [[ "${1:-}" =~ ^[0-9]+:[0-9]+:-?[0-9]+$ ]]
}

is_valid_bundle_id() {
    [[ "${1:-}" =~ ^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+$ ]]
}

is_valid_abs_path() {
    local LC_ALL=C
    local p="${1:-}"
    [[ -n "$p" && "$p" == /* && "$p" != "/" ]] || return 1
    [[ "$p" != *[[:cntrl:]]* ]] || return 1
    [[ "$p" != *//* && "$p" != */./* && "$p" != */. && "$p" != */ ]] || return 1
    [[ ! "$p" =~ (^|/)\.\.(/|$) ]] || return 1
    return 0
}

# 1. Validate CLI protocol arguments before touching disk or sourcing Mole.
trash_remnants=false
expected_homebrew=false
privileged=false
if [[ $# -eq 4 ]]; then
    :
elif [[ $# -eq 5 && "$5" == "--trash-remnants" ]]; then
    trash_remnants=true
elif [[ $# -eq 5 && "$5" == "--homebrew" ]]; then
    expected_homebrew=true
elif [[ $# -eq 5 && "$5" == "--privileged" ]]; then
    privileged=true
elif [[ $# -eq 6 && "$5" == "--trash-remnants" && "$6" == "--privileged" ]]; then
    trash_remnants=true
    privileged=true
elif [[ $# -eq 6 && "$5" == "--homebrew" && "$6" == "--privileged" ]]; then
    expected_homebrew=true
    privileged=true
else
    echo 'Usage: uninstall-selected.sh /absolute/Target.app bundleID appStamp infoStamp [--trash-remnants|--homebrew] [--privileged]' >&2
    exit 64
fi

if [[ "$privileged" == true ]]; then
    _jing_user_home="${JING_USER_HOME:-}"
    _jing_user_home="${_jing_user_home%/}"
    if [[ $EUID -ne 0 ]] ||
        ! is_valid_abs_path "$_jing_user_home" ||
        [[ ! -d "$_jing_user_home" || -L "$_jing_user_home" ]] ||
        [[ -z "${SUDO_USER:-}" || "$SUDO_USER" == "root" || ! "$SUDO_USER" =~ ^[A-Za-z0-9._-]+$ ]] ||
        [[ ! "${SUDO_UID:-}" =~ ^[0-9]+$ || "$SUDO_UID" -eq 0 ]] ||
        [[ ! "${SUDO_GID:-}" =~ ^[0-9]+$ ]]; then
        exit 77
    fi
    _resolved_sudo_uid="$(id -u "$SUDO_USER" 2> /dev/null || true)"
    [[ "$_resolved_sudo_uid" == "$SUDO_UID" ]] || exit 77
    export HOME="$_jing_user_home"
    unset _jing_user_home _resolved_sudo_uid
else
    [[ $EUID -ne 0 && ${HOME:-} == /* && $HOME != / ]] || exit 77
fi
target_app="$1"
expected_bundle_id="$2"
expected_app_stamp="$3"
expected_info_stamp="$4"

if ! is_valid_abs_path "$target_app" || [[ "$target_app" != /*.[aA][pP][pP] || "$target_app" == *'|'* ]]; then
    echo 'Invalid target application path' >&2
    exit 64
fi
if ! is_valid_bundle_id "$expected_bundle_id"; then
    echo 'Invalid bundle identifier' >&2
    exit 64
fi
if ! is_valid_stamp "$expected_app_stamp" || ! is_valid_stamp "$expected_info_stamp"; then
    echo 'Invalid application or Info.plist stamp' >&2
    exit 64
fi

# 2. Parse NUL-terminated (path, stamp) pairs from stdin.
declare -a req_paths=()
declare -a req_stamps=()
declare -a item_status=()
declare -a item_reason=()
declare -a item_cand_idx=()
declare -a item_sha256=()
declare -a item_kind_tag=()
remove_app=false
app_req_index=-1

while true; do
    req_path=""
    if ! IFS= read -r -d '' req_path; then
        if [[ -n "$req_path" ]]; then
            echo 'Malformed stdin: unterminated path record' >&2
            exit 64
        fi
        break
    fi
    req_stamp=""
    if ! IFS= read -r -d '' req_stamp; then
        echo 'Malformed stdin: missing or unterminated stamp record' >&2
        exit 64
    fi
    if ! is_valid_abs_path "$req_path"; then
        echo 'Invalid path in stdin selection' >&2
        exit 64
    fi
    if ! is_valid_stamp "$req_stamp"; then
        echo 'Invalid stamp in stdin selection' >&2
        exit 64
    fi
    dup_i=0
    while [[ $dup_i -lt ${#req_paths[@]} ]]; do
        if [[ "${req_paths[$dup_i]}" == "$req_path" ]]; then
            echo 'Duplicate path in stdin selection' >&2
            exit 64
        fi
        dup_i=$((dup_i + 1))
    done

    req_idx=${#req_paths[@]}
    req_paths+=("$req_path")
    req_stamps+=("$req_stamp")
    item_status+=("")
    item_reason+=("")
    item_cand_idx+=("-1")
    item_sha256+=("")
    item_kind_tag+=("normal")
    if [[ "$trash_remnants" != true && "$req_path" == "$target_app" ]]; then
        remove_app=true
        app_req_index=$req_idx
        item_kind_tag[$req_idx]="app"
    fi
done

if [[ ${#req_paths[@]} -eq 0 ]]; then
    exit 0
fi

# 3. Load upstream Mole uninstall libraries (Trash-only, never permanent).
export MOLE_DELETE_MODE=trash MOLE_CURRENT_COMMAND=uninstall HOMEBREW_NO_AUTO_UPDATE=1
if [[ "$privileged" == true ]]; then
    source "$mole_root/../../Engine/privileged.sh"
    _jing_mole_bin_dir="$mole_root/bin"
    _jing_mole_src_body="$(/usr/bin/awk '
        NR <= 15 && $0 == "if [[ \"$EUID\" -eq 0 ]]; then" { skip_euid = 1; next }
        skip_euid && $0 == "fi" { skip_euid = 0; next }
        skip_euid { next }
        $0 == "SCRIPT_DIR=\"$(cd \"$_mole_dir\" && pwd)\"" { print "SCRIPT_DIR=\"$_jing_mole_bin_dir\""; next }
        $0 == "[[ \"${BASH_SOURCE[0]}\" != \"$0\" ]] || main \"$@\"" { next }
        { print }
    ' "$mole_root/bin/uninstall.sh")"
    eval "$_jing_mole_src_body"
    unset _jing_mole_src_body _jing_mole_bin_dir
    jing_privileged_overrides
else
    source "$mole_root/bin/uninstall.sh"
fi
# Keep discovery and deadlines in sync with Mole. Filter once per BOM.
find_app_receipt_files() {
    local bundle_id="$1"
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}"

    # Skip if no bundle ID
    [[ -z "$bundle_id" || "$bundle_id" == "unknown" ]] && return 0

    # Validate bundle_id format to prevent wildcard or defaults-domain abuse.
    if ! mole_is_reverse_dns_bundle_id "$bundle_id"; then
        debug_log "Invalid bundle_id format: $bundle_id"
        return 0
    fi

    local -a receipt_files=()
    local -a bom_files=()
    local receipt_scan_file=""
    receipt_scan_file=$(create_temp_file) || return 1

    # Find receipts matching the bundle ID
    # Usually in /var/db/receipts/
    if [[ -d /private/var/db/receipts ]]; then
        local receipt_scan_rc=0
        _mole_uninstall_materialize_find0 "$receipt_scan_file" \
            /private/var/db/receipts -maxdepth 1 -name "*.bom" \
            -print0 || receipt_scan_rc=$?
        if [[ $receipt_scan_rc -ne 0 ]]; then
            rm -f -- "$receipt_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$receipt_scan_rc"
        fi
        while IFS= read -r -d '' bom; do
            if mole_name_starts_with_bundle_id_boundary "$bom" "$bundle_id"; then
                bom_files+=("$bom")
            fi
        done < "$receipt_scan_file"
    fi

    # Process bom files if any found
    if [[ ${#bom_files[@]} -gt 0 ]]; then
        for bom_file in "${bom_files[@]}"; do
            [[ ! -f "$bom_file" ]] && continue

            # Parse bom file
            # lsbom -f: file paths only
            # -s: suppress output (convert to text)
            local bom_content=""
            local bom_rc=0
            local bom_timeout=""
            bom_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
                "$_MOLE_UNINSTALL_DISCOVERY_DEADLINE") || bom_rc=$?
            if [[ $bom_rc -eq 0 ]]; then
                bom_content=$(run_with_timeout "$bom_timeout" lsbom \
                    -f -s "$bom_file" < /dev/null 2> /dev/null) || bom_rc=$?
            fi
            if [[ $bom_rc -ne 0 ]]; then
                if mole_rc_timeout_or_signal "$bom_rc"; then
                    rm -f -- "$receipt_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                    return "$bom_rc"
                fi
                debug_log "Skipping unreadable uninstall receipt: $bom_file"
                continue
            fi

            # Compare literal bundle IDs, including dots. Match the basename
            # under each permitted prefix just like receipt_payload_path_is_allowlisted.
            local candidates="" clean_path
            candidates=$(LC_ALL=C /usr/bin/awk -v bid="$bundle_id" '
                {
                    sub(/^\./, "")
                    if (substr($0, 1, 1) != "/") $0 = "/" $0
                    if (index($0, "..")) next
                    gsub(/\/+/, "/")
                    base = $0
                    sub(/\/$/, "", base)
                    sub(/^.*\//, "", base)
                    prefix = (index(base, bid ".") == 1)
                    if (/^\/Library\/Launch(Agents|Daemons)\/.*\.plist$/) {
                        if (prefix) print
                    } else if (index($0, "/Library/PrivilegedHelperTools/") == 1) {
                        if (("x" base) == ("x" bid) || prefix) print
                    } else if (index($0, "/private/var/db/receipts/") == 1 && prefix) print
                }
            ' <<< "$bom_content") || {
                local filter_rc=$?
                rm -f -- "$receipt_scan_file" 2> /dev/null || true
                return "$filter_rc"
            }
            [[ -n "$candidates" ]] || continue
            while IFS= read -r clean_path; do
                [[ -e "$clean_path" ]] || continue
                [[ "$clean_path" != /Applications && "$clean_path" != /Library ]] || continue
                if declare -F should_protect_path >/dev/null 2>&1 && should_protect_path "$clean_path"; then
                    continue
                fi
                receipt_files+=("$clean_path")
            done <<< "$candidates"
        done
    fi
    if [[ ${#receipt_files[@]} -gt 0 ]]; then
        printf '%s\n' "${receipt_files[@]}"
    fi
    rm -f -- "$receipt_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    return 0
}
MOLE_DRY_RUN=0
DRY_RUN=false

home_root="${HOME%/}"
[[ -n "$home_root" && "$home_root" == /* && "$home_root" != "/" ]] || exit 77

_is_owned_by_invoking_user() {
    local p="$1"
    if [[ "$privileged" != true ]]; then
        [[ -O "$p" ]]
        return $?
    fi
    local owner_uid=""
    owner_uid=$("$STAT_BSD" -f%u "$p" 2> /dev/null || true)
    [[ "$owner_uid" == "$SUDO_UID" ]]
}
phys_home=""
phys_app=""
app_label="${target_app##*/}"
app_label="${app_label%.[aA][pP][pP]}"

emit_receipts() {
    local i=0
    while [[ $i -lt ${#req_paths[@]} ]]; do
        printf '%s\0%s\0%s\0' "${req_paths[$i]}" "${item_status[$i]}" "${item_reason[$i]}" >&3
        i=$((i + 1))
    done
}

mark_item() {
    local idx="$1" st="$2" rsn="$3"
    item_status[$idx]="$st" item_reason[$idx]="$rsn"
}

skip_all_and_exit() {
    local rsn="$1"
    local msg="${2:-}"
    [[ -z "$msg" ]] || echo "$msg" >&2
    local i=0
    while [[ $i -lt ${#req_paths[@]} ]]; do
        if [[ -z "${item_status[$i]}" ]]; then
            item_status[$i]="skipped"
            item_reason[$i]="$rsn"
        fi
        i=$((i + 1))
    done
    emit_receipts
    exit 0
}

# 4. Enforce target app bundle inside upstream-aligned application search roots
# (Vendor/Mole/bin/uninstall.sh:726-757: /Applications, $HOME/Applications,
# /Library/Input Methods, $HOME/Library/Input Methods, /Volumes/<vol>/Applications,
# or direct child of $HOME/.Trash only when --trash-remnants is explicitly set).
# Allows legitimate symlinked .app bundles pointing to existing targets outside
# protected system roots (/System, /usr, /bin, /sbin, /private/etc) without
# nested .app components, .. traversal, or redirected parent directories.
validate_target_app_location() {
    local app="$1"
    if [[ ! -d "$home_root" || -L "$home_root" ]]; then
        skip_all_and_exit unsupported "Home directory is missing or redirected: $home_root"
    fi
    phys_home=$(cd -P -- "$home_root" 2> /dev/null && pwd -P) || {
        skip_all_and_exit unsupported "Cannot resolve physical home directory"
    }

    local allowed_root="" expected_phys_root="" max_depth=3
    if [[ "$trash_remnants" == true ]]; then
        if [[ "$app" != "$home_root/.Trash/"* ]]; then
            case "$app" in
                /System/* | /Library/* | /usr/* | /bin/* | /sbin/* | /private/*)
                    skip_all_and_exit protected "System or protected application location is not allowed: $app"
                    ;;
                *)
                    skip_all_and_exit unsupported "Trash remnants mode only accepts direct applications in \$HOME/.Trash: $app"
                    ;;
            esac
        fi
        allowed_root="$home_root/.Trash"
        max_depth=1
        if [[ -L "$allowed_root" ]]; then
            skip_all_and_exit unsupported "User Trash root is redirected"
        fi
        if [[ ! -e "$allowed_root" ]]; then
            skip_all_and_exit missing "User Trash root does not exist"
        fi
        if [[ ! -d "$allowed_root" ]]; then
            skip_all_and_exit unsupported "User Trash root is not a directory"
        fi
        if ! _is_owned_by_invoking_user "$allowed_root"; then
            skip_all_and_exit permission "User Trash root is not owned by the current user"
        fi
        expected_phys_root=$(cd -P -- "$allowed_root" 2> /dev/null && pwd -P) || {
            skip_all_and_exit unsupported "Cannot resolve user Trash root"
        }
        if [[ "$expected_phys_root" != "$phys_home/.Trash" ]]; then
            skip_all_and_exit unsupported "User Trash root resolved outside HOME"
        fi
    elif [[ "$app" == "/Applications/"* ]]; then
        allowed_root="/Applications"
        if [[ -L "$allowed_root" ]]; then
            skip_all_and_exit unsupported "Applications root is redirected"
        fi
        if [[ ! -e "$allowed_root" ]]; then
            skip_all_and_exit missing "Applications root does not exist"
        fi
        if [[ ! -d "$allowed_root" ]]; then
            skip_all_and_exit unsupported "Applications root is not a directory"
        fi
        expected_phys_root=$(cd -P -- "$allowed_root" 2> /dev/null && pwd -P) || {
            skip_all_and_exit unsupported "Cannot resolve /Applications"
        }
        if [[ "$expected_phys_root" != "/Applications" && "$expected_phys_root" != "/System/Volumes/Data/Applications" ]]; then
            skip_all_and_exit unsupported "Applications root resolved outside expected location"
        fi
    elif [[ "$app" == "$home_root/Applications/"* ]]; then
        allowed_root="$home_root/Applications"
        if [[ -L "$allowed_root" ]]; then
            skip_all_and_exit unsupported "User Applications root is redirected"
        fi
        if [[ ! -e "$allowed_root" ]]; then
            skip_all_and_exit missing "User Applications root does not exist"
        fi
        if [[ ! -d "$allowed_root" ]]; then
            skip_all_and_exit unsupported "User Applications root is not a directory"
        fi
        expected_phys_root=$(cd -P -- "$allowed_root" 2> /dev/null && pwd -P) || {
            skip_all_and_exit unsupported "Cannot resolve user Applications root"
        }
        if [[ "$expected_phys_root" != "$phys_home/Applications" ]]; then
            skip_all_and_exit unsupported "User Applications root resolved outside HOME"
        fi
    elif [[ "$app" == "/Library/Input Methods/"* ]]; then
        allowed_root="/Library/Input Methods"
        if [[ -L "/Library" || -L "$allowed_root" ]]; then
            skip_all_and_exit unsupported "Input Methods root is redirected"
        fi
        if [[ ! -e "$allowed_root" ]]; then
            skip_all_and_exit missing "Input Methods root does not exist"
        fi
        if [[ ! -d "$allowed_root" ]]; then
            skip_all_and_exit unsupported "Input Methods root is not a directory"
        fi
        expected_phys_root=$(cd -P -- "$allowed_root" 2> /dev/null && pwd -P) || {
            skip_all_and_exit unsupported "Cannot resolve /Library/Input Methods"
        }
        if [[ "$expected_phys_root" != "/Library/Input Methods" && "$expected_phys_root" != "/System/Volumes/Data/Library/Input Methods" ]]; then
            skip_all_and_exit unsupported "Input Methods root resolved outside expected location"
        fi
    elif [[ "$app" == "$home_root/Library/Input Methods/"* ]]; then
        allowed_root="$home_root/Library/Input Methods"
        if [[ -L "$home_root/Library" || -L "$allowed_root" ]]; then
            skip_all_and_exit unsupported "User Input Methods root is redirected"
        fi
        if [[ ! -e "$allowed_root" ]]; then
            skip_all_and_exit missing "User Input Methods root does not exist"
        fi
        if [[ ! -d "$allowed_root" ]]; then
            skip_all_and_exit unsupported "User Input Methods root is not a directory"
        fi
        expected_phys_root=$(cd -P -- "$allowed_root" 2> /dev/null && pwd -P) || {
            skip_all_and_exit unsupported "Cannot resolve user Input Methods root"
        }
        if [[ "$expected_phys_root" != "$phys_home/Library/Input Methods" ]]; then
            skip_all_and_exit unsupported "User Input Methods root resolved outside HOME"
        fi
    elif [[ "$app" == "$home_root/Library/Containers/io.playcover.PlayCover/Applications/"* ]]; then
        allowed_root="$home_root/Library/Containers/io.playcover.PlayCover/Applications"
        max_depth=1
        if [[ -L "$home_root/Library" || -L "$home_root/Library/Containers" ||
            -L "$home_root/Library/Containers/io.playcover.PlayCover" || -L "$allowed_root" ]]; then
            skip_all_and_exit unsupported "PlayCover Applications root is redirected"
        fi
        if [[ ! -e "$allowed_root" ]]; then
            skip_all_and_exit missing "PlayCover Applications root does not exist"
        fi
        if [[ ! -d "$allowed_root" ]]; then
            skip_all_and_exit unsupported "PlayCover Applications root is not a directory"
        fi
        expected_phys_root=$(cd -P -- "$allowed_root" 2> /dev/null && pwd -P) || {
            skip_all_and_exit unsupported "Cannot resolve PlayCover Applications root"
        }
        if [[ "$expected_phys_root" != "$phys_home/Library/Containers/io.playcover.PlayCover/Applications" ]]; then
            skip_all_and_exit unsupported "PlayCover Applications root resolved outside HOME"
        fi
    elif [[ "$app" == "/Volumes/"*"/Applications/"* ]]; then
        local vol_rest="${app#/Volumes/}"
        local vol_name="${vol_rest%%/*}"
        if [[ -z "$vol_name" || "$app" != "/Volumes/$vol_name/Applications/"* ]]; then
            skip_all_and_exit unsupported "Application path is not inside an allowed volume Applications directory: $app"
        fi
        local vol_root="/Volumes/$vol_name"
        allowed_root="$vol_root/Applications"
        if [[ -L "/Volumes" || -L "$vol_root" || -L "$allowed_root" ]]; then
            skip_all_and_exit unsupported "Volume Applications root is redirected"
        fi
        if [[ ! -e "$allowed_root" ]]; then
            skip_all_and_exit missing "Volume Applications root does not exist"
        fi
        if [[ ! -d "$vol_root" || ! -d "$allowed_root" ]]; then
            skip_all_and_exit unsupported "Volume Applications root is not a directory"
        fi
        if declare -F uninstall_volume_holds_another_macos > /dev/null 2>&1 &&
            uninstall_volume_holds_another_macos "$vol_root"; then
            skip_all_and_exit unsupported "Volume holds another macOS installation: $vol_root"
        fi
        local phys_vol=""
        phys_vol=$(cd -P -- "$vol_root" 2> /dev/null && pwd -P) || {
            skip_all_and_exit unsupported "Cannot resolve volume root"
        }
        expected_phys_root=$(cd -P -- "$allowed_root" 2> /dev/null && pwd -P) || {
            skip_all_and_exit unsupported "Cannot resolve volume Applications root"
        }
        if [[ -z "$phys_vol" || "$phys_vol" == "/" || "$expected_phys_root" != "$phys_vol/Applications" ]]; then
            skip_all_and_exit unsupported "Volume Applications root resolved outside expected location"
        fi
    else
        case "$app" in
            /System/* | /Library/* | /usr/* | /bin/* | /sbin/* | /private/*)
                skip_all_and_exit protected "System or protected application location is not allowed: $app"
                ;;
            *)
                skip_all_and_exit unsupported "Application is outside allowed search roots: $app"
                ;;
        esac
    fi

    local rel="${app#"$allowed_root"/}"
    local rest="$rel" seg="" cur="$allowed_root" depth=0 rel_parent=""
    while [[ "$rest" == */* ]]; do
        seg="${rest%%/*}"
        rest="${rest#*/}"
        depth=$((depth + 1))
        if [[ $depth -ge $max_depth ]]; then
            skip_all_and_exit unsupported "Application path exceeds maximum directory depth"
        fi
        if [[ "$seg" == *.[aA][pP][pP] ]]; then
            skip_all_and_exit unsupported "Nested application bundles are not supported"
        fi
        cur="$cur/$seg"
        if [[ -L "$cur" ]]; then
            skip_all_and_exit unsupported "Redirected parent directory is not allowed: $cur"
        fi
        if [[ ! -e "$cur" ]]; then
            skip_all_and_exit missing "Application parent directory does not exist: $cur"
        fi
        if [[ ! -d "$cur" ]]; then
            skip_all_and_exit unsupported "Application parent is not a directory: $cur"
        fi
        rel_parent="${rel_parent:+$rel_parent/}$seg"
    done

    local parent_dir="${app%/*}"
    local phys_parent=""
    phys_parent=$(cd -P -- "$parent_dir" 2> /dev/null && pwd -P) || {
        skip_all_and_exit permission "Cannot resolve application parent directory"
    }
    local expected_phys_parent="$expected_phys_root"
    [[ -z "$rel_parent" ]] || expected_phys_parent="$expected_phys_root/$rel_parent"
    if [[ "$phys_parent" != "$expected_phys_parent" ]]; then
        skip_all_and_exit unsupported "Application parent directory resolved unexpectedly"
    fi

    if [[ ! -e "$app" && ! -L "$app" ]]; then
        skip_all_and_exit missing "Target application does not exist"
    fi
    if [[ -L "$app" ]]; then
        if [[ "$trash_remnants" == true ]]; then
            skip_all_and_exit unsupported "Trash remnants target must be a real application bundle, not a symlink"
        fi
        if [[ ! -e "$app" ]]; then
            skip_all_and_exit unsupported "Symlinked application target does not exist"
        fi
        if [[ ! -d "$app" ]]; then
            skip_all_and_exit unsupported "Symlinked application target is not a directory bundle"
        fi
        phys_app=$(cd -P -- "$app" 2> /dev/null && pwd -P) || {
            skip_all_and_exit permission "Cannot resolve symlinked application target"
        }
        local phys_app_parent="${phys_app%/*}"
        if [[ "$phys_app_parent" == *.[aA][pP][pP] || "$phys_app_parent" == *.[aA][pP][pP]/* ]]; then
            skip_all_and_exit unsupported "Nested application bundles are not supported"
        fi
        local phys_app_lower=""
        mole_ascii_lowercase phys_app_lower "$phys_app"
        case "$phys_app_lower" in
            /usr/local/caskroom/*)
                ;;
            /system | /system/* | /usr | /usr/* | /bin | /bin/* | /sbin | /sbin/* | /private/etc | /private/etc/* | /etc | /etc/*)
                skip_all_and_exit protected "Symlinked application points to protected system location: $phys_app"
                ;;
        esac
    else
        if [[ ! -d "$app" ]]; then
            skip_all_and_exit unsupported "Target application is not a directory bundle"
        fi
        phys_app=$(cd -P -- "$app" 2> /dev/null && pwd -P) || {
            skip_all_and_exit permission "Cannot resolve target application bundle"
        }
        if [[ "$phys_app" != "$expected_phys_root/$rel" ]]; then
            skip_all_and_exit unsupported "Target application resolved outside expected path"
        fi
    fi

    if mole_is_playcover_app "$app"; then
        if [[ -L "$app/Info.plist" ]]; then
            skip_all_and_exit unsupported "Target application Info.plist is a symlink"
        fi
        if [[ ! -f "$app/Info.plist" ]]; then
            skip_all_and_exit changed "Target application Info.plist is missing"
        fi
    else
        if [[ -L "$app/Contents" || ! -d "$app/Contents" ]]; then
            skip_all_and_exit unsupported "Target application lacks a real Contents directory"
        fi
        if [[ -L "$app/Contents/Info.plist" ]]; then
            skip_all_and_exit unsupported "Target application Info.plist is a symlink"
        fi
        if [[ ! -f "$app/Contents/Info.plist" ]]; then
            skip_all_and_exit changed "Target application Contents/Info.plist is missing"
        fi
    fi
}

target_info_plist_path() {
    local app="${1:-$target_app}"
    if mole_is_playcover_app "$app"; then
        printf '%s/Info.plist\n' "$app"
    else
        printf '%s/Contents/Info.plist\n' "$app"
    fi
}

validate_home_item_ancestors() {
    local p="$1"
    [[ "$p" == "$home_root/"* ]] || return 1
    local rel="${p#"$home_root"/}"
    local rest="$rel" seg="" cur="$home_root"
    while [[ "$rest" == */* ]]; do
        seg="${rest%%/*}"
        rest="${rest#*/}"
        cur="$cur/$seg"
        if [[ -L "$cur" || ! -d "$cur" ]]; then
            return 1
        fi
    done
    local parent_dir="${p%/*}"
    local phys_parent=""
    phys_parent=$(cd -P -- "$parent_dir" 2> /dev/null && pwd -P) || return 1
    [[ "$phys_parent" == "$phys_home" || "$phys_parent" == "$phys_home/"* ]] || return 1
    return 0
}

is_target_app_running() {
    if _uninstall_app_running_by_executable "$app_label" "$jing_target_executable"; then
        return 0
    fi

    local ps_comms="" ps_rc=0
    ps_comms=$(ps -axo comm= 2> /dev/null) || ps_rc=$?
    if [[ $ps_rc -ne 0 ]]; then
        return 0
    fi
    local target_lower="" phys_lower="" comm_line="" comm_lower=""
    mole_ascii_lowercase target_lower "$target_app/"
    mole_ascii_lowercase phys_lower "$phys_app/"
    while IFS= read -r comm_line; do
        comm_line="${comm_line#"${comm_line%%[![:space:]]*}"}"
        [[ -n "$comm_line" ]] || continue
        mole_ascii_lowercase comm_lower "$comm_line"
        case "$comm_lower" in
            "$target_lower"* | "$phys_lower"*)
                return 0
                ;;
        esac
    done <<< "$ps_comms"
    return 1
}

_wait_test_trash_slot() {
    local path="$1"
    if [[ -n "${MOLE_TEST_TRASH_DIR:-}" ]] &&
        [[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ]]; then
        local base="${path##*/}"
        local tries=0 ts=""
        while [[ $tries -lt 15 ]]; do
            ts=$(date +%s 2> /dev/null || echo 0)
            [[ -e "$MOLE_TEST_TRASH_DIR/${base}.$$.${ts}" || -L "$MOLE_TEST_TRASH_DIR/${base}.$$.${ts}" ]] || break
            sleep 0.2 || break
            tries=$((tries + 1))
        done
    fi
}

_path_needs_sudo_for_trash() {
    local p="$1"
    local ktag="${2:-normal}"
    local parent="${p%/*}"
    [[ -n "$parent" ]] || parent="/"
    local parent_uid="" item_uid=""
    parent_uid=$("$STAT_BSD" -f%u "$parent" 2> /dev/null || true)
    item_uid=$("$STAT_BSD" -f%u "$p" 2> /dev/null || true)
    local user_can_write_parent=false
    if /usr/bin/sudo -n -u "$SUDO_USER" /bin/test -w "$parent" < /dev/null 2> /dev/null; then
        user_can_write_parent=true
    fi
    local sticky_foreign=false
    if [[ ! -L "$p" && -k "$parent" && "$item_uid" != "$SUDO_UID" ]]; then
        sticky_foreign=true
    fi
    if [[ "$p" == "$home_root/"* ]]; then
        if [[ "$user_can_write_parent" == true && "$parent_uid" == "$SUDO_UID" && "$sticky_foreign" != true ]]; then
            return 1
        fi
        return 0
    fi
    # App bundles in a user-writable mutable directory (e.g. /Applications 0775)
    # should move under $SUDO_USER authority so upstream mole_delete does not
    # refuse the mutable parent (#1266) and ~/.Trash keeps user ownership.
    if [[ "$ktag" == "app" && "$user_can_write_parent" == true && "$sticky_foreign" != true ]] &&
        _mole_privileged_path_has_mutable_ancestor "$p"; then
        return 1
    fi
    return 0
}

TRASH_RESULT_STATUS=""
TRASH_RESULT_REASON=""
trash_one_path() {
    local path="$1"
    local expected_stamp="$2"
    local expected_sha256="${3:-}"
    local absent_path="${4:-}"
    local kind_tag="${5:-normal}"

    TRASH_RESULT_STATUS=""
    TRASH_RESULT_REASON=""

    if [[ ! -e "$path" && ! -L "$path" ]]; then
        TRASH_RESULT_STATUS="skipped"
        TRASH_RESULT_REASON="missing"
        return 0
    fi

    _wait_test_trash_slot "$path"

    local _MOLE_UNINSTALL_REFUSALS_ACTIVE=1
    local -a _MOLE_UNINSTALL_REFUSAL_PATHS=()
    local -a _MOLE_UNINSTALL_REFUSAL_REASONS=()
    local _MOLE_UNINSTALL_UUID_PATH=""
    local _MOLE_UNINSTALL_UUID_OWNER=""
    if [[ "$kind_tag" == "uuid" ]]; then
        _MOLE_UNINSTALL_UUID_PATH="$path"
        _MOLE_UNINSTALL_UUID_OWNER="$expected_bundle_id"
    fi
    _MOLE_VALIDATION_REASON=""

    local del_rc=0 last_refusal=""
    _JING_CONFIRMED_TRASH_PATH=""
    local use_sudo=false
    if [[ "$privileged" == true ]]; then
        if _path_needs_sudo_for_trash "$path" "$kind_tag"; then
            use_sudo=true
        fi
    fi

    if [[ "$privileged" == true && "$use_sudo" == false ]]; then
        # Run user-owned / user-writable moves strictly under $SUDO_USER authority
        # so ~/.Trash never receives root-owned entries and Finder/Trash semantics match.
        local sub_out="" sub_rc=0
        sub_out=$(create_temp_file 2> /dev/null) || {
            TRASH_RESULT_STATUS="failed"
            TRASH_RESULT_REASON="error"
            return 0
        }
        begin_changes
        jing_defer_signal=true
        /usr/bin/sudo -n -u "$SUDO_USER" \
            "${JING_AS_USER_ENV[@]}" \
                HOME="$home_root" \
                PATH="$JING_USER_PATH" \
                MOLE_DRY_RUN=0 \
                MOLE_DELETE_MODE=trash \
                MOLE_UNINSTALL_MODE=1 \
                MOLE_CURRENT_COMMAND=uninstall \
                HOMEBREW_NO_AUTO_UPDATE=1 \
                MOLE_TEST_MODE="${MOLE_TEST_MODE:-0}" \
                MOLE_TEST_NO_AUTH="${MOLE_TEST_NO_AUTH:-0}" \
                MOLE_TEST_TRASH_DIR="${MOLE_TEST_TRASH_DIR:-}" \
            /bin/bash -c '
                set -euo pipefail
                _mr="$1"; _p="$2"; _st="$3"; _sha="$4"; _abs="$5"; _kt="$6"; _bid="$7"
                source "$_mr/bin/uninstall.sh"
                _MOLE_UNINSTALL_REFUSALS_ACTIVE=1
                _MOLE_UNINSTALL_REFUSAL_PATHS=()
                _MOLE_UNINSTALL_REFUSAL_REASONS=()
                _MOLE_UNINSTALL_UUID_PATH=""
                _MOLE_UNINSTALL_UUID_OWNER=""
                if [[ "$_kt" == "uuid" ]]; then
                    _MOLE_UNINSTALL_UUID_PATH="$_p"
                    _MOLE_UNINSTALL_UUID_OWNER="$_bid"
                fi
                _MOLE_VALIDATION_REASON=""
                _JING_CONFIRMED_TRASH_PATH=""
                _rc=0
                MOLE_DRY_RUN=0 MOLE_DELETE_MODE=trash MOLE_UNINSTALL_MODE=1 \
                    mole_delete "$_p" "false" "$_st" "$_sha" "$_abs" >&2 || _rc=$?
                _lr=""
                if [[ ${#_MOLE_UNINSTALL_REFUSAL_REASONS[@]} -gt 0 ]]; then
                    _lr="${_MOLE_UNINSTALL_REFUSAL_REASONS[$((${#_MOLE_UNINSTALL_REFUSAL_REASONS[@]} - 1))]}"
                fi
                printf "%s\0%s\0%s\0%s\0" "$_rc" "$_JING_CONFIRMED_TRASH_PATH" "$_lr" "${_MOLE_VALIDATION_REASON:-}"
            ' _ "$mole_root" "$path" "$expected_stamp" "$expected_sha256" "$absent_path" "$kind_tag" "$expected_bundle_id" \
            > "$sub_out" 3>&- || sub_rc=$?
        local sub_del_rc="" sub_confirmed="" sub_refusal="" sub_val_reason=""
        if {
            IFS= read -r -d '' sub_del_rc &&
            IFS= read -r -d '' sub_confirmed &&
            IFS= read -r -d '' sub_refusal &&
            IFS= read -r -d '' sub_val_reason
        } < "$sub_out" && [[ "$sub_del_rc" =~ ^[0-9]+$ ]]; then
            del_rc="$sub_del_rc"
            if [[ "$sub_confirmed" == "$path" ]]; then
                _JING_CONFIRMED_TRASH_PATH="$path"
            fi
            last_refusal="$sub_refusal"
            _MOLE_VALIDATION_REASON="$sub_val_reason"
        else
            sub_del_rc=""
        fi
        rm -f -- "$sub_out" 2> /dev/null || true
        if mole_rc_signal "$sub_rc"; then
            exit "$sub_rc"
        fi
        if [[ $sub_rc -ne 0 || -z "$sub_del_rc" ]]; then
            resume_signals
            TRASH_RESULT_STATUS="failed"
            TRASH_RESULT_REASON="error"
            return 0
        fi
    else
        begin_changes
        jing_defer_signal=true
        MOLE_DRY_RUN=0 MOLE_DELETE_MODE=trash MOLE_UNINSTALL_MODE=1 \
            mole_delete "$path" "$use_sudo" "$expected_stamp" "$expected_sha256" "$absent_path" || del_rc=$?
        if [[ ${#_MOLE_UNINSTALL_REFUSAL_REASONS[@]} -gt 0 ]]; then
            last_refusal="${_MOLE_UNINSTALL_REFUSAL_REASONS[$((${#_MOLE_UNINSTALL_REFUSAL_REASONS[@]} - 1))]}"
        fi
    fi

    resume_signals
    if mole_rc_signal "$del_rc"; then
        exit "$del_rc"
    fi
    # Mole confirmed this move even if a later step ran out of time.
    if [[ "$_JING_CONFIRMED_TRASH_PATH" == "$path" && ! -e "$path" && ! -L "$path" ]]; then
        del_rc=0
    fi
    if mole_rc_timeout "$del_rc"; then
        TRASH_RESULT_STATUS="failed"
        TRASH_RESULT_REASON="timeout"
        return 0
    fi

    if [[ $del_rc -eq 0 ]]; then
        if [[ "$_JING_CONFIRMED_TRASH_PATH" != "$path" ]]; then
            TRASH_RESULT_STATUS="skipped"
            TRASH_RESULT_REASON="missing"
        elif [[ ! -e "$path" && ! -L "$path" ]]; then
            TRASH_RESULT_STATUS="trashed"
            TRASH_RESULT_REASON="ok"
        else
            TRASH_RESULT_STATUS="failed"
            TRASH_RESULT_REASON="error"
        fi
        return 0
    fi

    case "$last_refusal" in
        live-cache)
            TRASH_RESULT_STATUS="skipped"
            TRASH_RESULT_REASON="running"
            return 0
            ;;
        protected)
            TRASH_RESULT_STATUS="skipped"
            TRASH_RESULT_REASON="protected"
            return 0
            ;;
        ownership-unverified | app-reappeared)
            TRASH_RESULT_STATUS="skipped"
            TRASH_RESULT_REASON="changed"
            return 0
            ;;
        shared-owner | owner-unknown)
            TRASH_RESULT_STATUS="skipped"
            TRASH_RESULT_REASON="shared"
            return 0
            ;;
        access-denied)
            TRASH_RESULT_STATUS="failed"
            TRASH_RESULT_REASON="permissionDenied"
            return 0
            ;;
    esac

    case "$del_rc" in
        "$MOLE_ERR_PRIVACY_DENIED")
            TRASH_RESULT_STATUS="failed"
            TRASH_RESULT_REASON="permissionDenied"
            return 0
            ;;
        "$MOLE_ERR_AUTH_FAILED" | "$MOLE_ERR_READONLY_FS")
            TRASH_RESULT_STATUS="failed"
            TRASH_RESULT_REASON="adminRequired"
            return 0
            ;;
        "$MOLE_ERR_SIP_PROTECTED" | "$MOLE_ERR_PROTECTED_PATH")
            TRASH_RESULT_STATUS="skipped"
            TRASH_RESULT_REASON="protected"
            return 0
            ;;
        "$MOLE_ERR_MUTABLE_PARENT")
            TRASH_RESULT_STATUS="skipped"
            TRASH_RESULT_REASON="unsupported"
            return 0
            ;;
        "$MOLE_ERR_OWNER_UNVERIFIED" | "$MOLE_ERR_APP_REAPPEARED")
            TRASH_RESULT_STATUS="skipped"
            TRASH_RESULT_REASON="changed"
            return 0
            ;;
    esac

    if [[ ! -e "$path" && ! -L "$path" ]]; then
        TRASH_RESULT_STATUS="skipped"
        TRASH_RESULT_REASON="missing"
        return 0
    fi

    local now_stamp=""
    if now_stamp=$(mole_deletion_identity "$path" 2> /dev/null) && [[ "$now_stamp" != "$expected_stamp" ]]; then
        TRASH_RESULT_STATUS="skipped"
        TRASH_RESULT_REASON="changed"
        return 0
    fi

    case "${_MOLE_VALIDATION_REASON:-}" in
        "live user cache" | "active or unknown SQLite database" | "active or unknown download")
            TRASH_RESULT_STATUS="skipped"
            TRASH_RESULT_REASON="running"
            return 0
            ;;
        "invalid path")
            TRASH_RESULT_STATUS="skipped"
            TRASH_RESULT_REASON="unsupported"
            return 0
            ;;
        "protected")
            if ! MOLE_UNINSTALL_MODE=1 validate_path_for_deletion "$path" > /dev/null 2>&1; then
                TRASH_RESULT_STATUS="skipped"
                TRASH_RESULT_REASON="protected"
                return 0
            fi
            ;;
    esac

    if [[ ! -w "${path%/*}" ]]; then
        TRASH_RESULT_STATUS="failed"
        TRASH_RESULT_REASON="permission"
        return 0
    fi

    TRASH_RESULT_STATUS="failed"
    TRASH_RESULT_REASON="error"
    return 0
}

# Extract .app basenames from `brew info --cask <token>` output (Apps / Artifacts sections).
# Returns: 0 on success (may print 0 lines), 2 if info query failed, or timeout/signal status.
cask_info_app_names() {
    local token="$1"
    if ! declare -f _mole_brew_cask_info > /dev/null 2>&1; then
        return 2
    fi
    local info_out="" info_rc=0
    info_out=$(_mole_brew_cask_info "$token" 2> /dev/null 3>&-) || info_rc=$?
    mole_rc_timeout_or_signal "$info_rc" && return "$info_rc"
    [[ $info_rc -eq 0 ]] || return 2

    local in_apps=false line="" trimmed="" cand="" parsed_app_count=0
    local re_tagged='^(.*\.[aA][pP][pP])[[:space:]]+\([aA][pP][pP]\)$'
    local re_bare='^(.*\.[aA][pP][pP])$'
    while IFS= read -r line; do
        if [[ "$line" == "==> "* ]]; then
            case "$line" in
                "==> Apps"* | "==> Artifacts"*) in_apps=true ;;
                *) in_apps=false ;;
            esac
            continue
        fi
        trimmed="${line#"${line%%[![:space:]]*}"}"
        trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
        [[ -n "$trimmed" ]] || continue
        cand=""
        if [[ "$trimmed" =~ $re_tagged ]]; then
            cand="${BASH_REMATCH[1]##*/}"
        elif [[ "$in_apps" == true && "$trimmed" =~ $re_bare ]]; then
            cand="${BASH_REMATCH[1]##*/}"
        fi
        [[ -n "$cand" ]] || continue
        printf '%s\n' "$cand"
        parsed_app_count=$((parsed_app_count + 1))
    done <<< "$info_out"
    [[ $parsed_app_count -gt 0 ]] || return 2
    return 0
}

# Detect Homebrew cask ownership for a trashed app bundle (whose path is now under
# $HOME/.Trash rather than /Applications, so direct path matching alone can miss it).
# Returns: 0 = Homebrew-managed, 1 = confirmed not managed, 2 = unverifiable, 124/128+ = timeout/signal.
check_trash_app_brew_managed() {
    local app="$1"
    is_homebrew_available || return 1

    if declare -f get_brew_cask_name > /dev/null 2>&1; then
        local direct_cask="" direct_rc=0
        direct_cask=$(get_brew_cask_name "$app" 2> /dev/null 3>&-) || direct_rc=$?
        if mole_rc_timeout_or_signal "$direct_rc"; then
            return "$direct_rc"
        elif [[ $direct_rc -eq 0 && -n "$direct_cask" ]]; then
            return 0
        elif [[ $direct_rc -ne 1 ]]; then
            return 2
        fi
    fi

    local -a raw_names=("$app_label")
    [[ -z "${bundle_display_name:-}" ]] || raw_names+=("$bundle_display_name")
    [[ -z "${bundle_cf_display_name:-}" ]] || raw_names+=("$bundle_cf_display_name")

    local -a candidate_lower=()
    local raw_name="" cand_app="" cand_low="" existing="" dup=false
    for raw_name in "${raw_names[@]}"; do
        [[ -n "$raw_name" ]] || continue
        raw_name="${raw_name%.[aA][pP][pP]}"
        [[ -n "$raw_name" && "$raw_name" != */* && "$raw_name" != *[[:cntrl:]]* ]] || continue
        cand_app="${raw_name}.app"
        mole_ascii_lowercase cand_low "$cand_app"
        dup=false
        if [[ ${#candidate_lower[@]} -gt 0 ]]; then
            for existing in "${candidate_lower[@]}"; do
                [[ "$existing" == "$cand_low" ]] && dup=true && break
            done
        fi
        if [[ "$dup" != true ]]; then
            candidate_lower+=("$cand_low")
        fi
    done

    if [[ ${#candidate_lower[@]} -eq 0 ]]; then
        return 2
    fi

    local checked_tokens="|"
    local saw_unverifiable=false
    local room="" entry="" token="" receipt_out="" receipt_rc=0 receipt_app="" receipt_low="" inst_rc=0
    local info_apps="" info_rc=0 room_app="" room_base="" room_low=""
    local -a room_entries=()
    local nullglob_was_set=0
    while IFS= read -r room; do
        [[ -n "$room" ]] || continue
        if [[ -L "$room" || ! -r "$room" || ! -x "$room" ]]; then
            return 2
        fi
        nullglob_was_set=0
        shopt -q nullglob && nullglob_was_set=1
        shopt -s nullglob
        room_entries=("$room"/*)
        [[ $nullglob_was_set -eq 1 ]] || shopt -u nullglob
        if [[ ${#room_entries[@]} -eq 0 ]]; then
            continue
        fi
        for entry in "${room_entries[@]}"; do
            [[ -d "$entry" && ! -L "$entry" ]] || continue
            token="${entry##*/}"
            [[ "$token" == .* ]] && continue
            checked_tokens="${checked_tokens}${token}|"

            local matched_app=false verified_token=false
            if declare -f brew_cask_token_app_names > /dev/null 2>&1; then
                receipt_out="" receipt_rc=0
                receipt_out=$(brew_cask_token_app_names "$token" 2> /dev/null 3>&-) || receipt_rc=$?
                if [[ $receipt_rc -eq 0 ]]; then
                    verified_token=true
                    while IFS= read -r receipt_app; do
                        [[ -n "$receipt_app" ]] || continue
                        mole_ascii_lowercase receipt_low "$receipt_app"
                        for cand_low in "${candidate_lower[@]}"; do
                            if [[ "$receipt_low" == "$cand_low" ]]; then
                                matched_app=true
                                break
                            fi
                        done
                        [[ "$matched_app" != true ]] || break
                    done <<< "$receipt_out"
                fi
            fi

            if [[ "$matched_app" == true ]]; then
                if declare -f is_brew_cask_installed > /dev/null 2>&1; then
                    inst_rc=0
                    is_brew_cask_installed "$token" 3>&- || inst_rc=$?
                    if mole_rc_timeout_or_signal "$inst_rc"; then
                        return "$inst_rc"
                    elif [[ $inst_rc -eq 0 ]]; then
                        return 0
                    elif [[ $inst_rc -ne 1 ]]; then
                        return 2
                    fi
                else
                    return 0
                fi
                continue
            fi

            if [[ "$verified_token" != true ]]; then
                # Receipt missing or unparseable: check whether Homebrew still tracks this cask,
                # inspect Caskroom .app bundles and `brew info --cask`, and fail closed if unverifiable.
                inst_rc=0
                if declare -f is_brew_cask_installed > /dev/null 2>&1; then
                    is_brew_cask_installed "$token" 3>&- || inst_rc=$?
                fi
                if mole_rc_timeout_or_signal "$inst_rc"; then
                    return "$inst_rc"
                elif [[ $inst_rc -eq 1 ]]; then
                    continue
                elif [[ $inst_rc -ne 0 ]]; then
                    return 2
                fi

                while IFS= read -r -d '' room_app; do
                    room_base="${room_app##*/}"
                    mole_ascii_lowercase room_low "$room_base"
                    for cand_low in "${candidate_lower[@]}"; do
                        if [[ "$room_low" == "$cand_low" ]]; then
                            return 0
                        fi
                    done
                done < <(/usr/bin/find "$entry" -maxdepth 2 -iname '*.app' -print0 2> /dev/null)

                info_apps="" info_rc=0
                info_apps=$(cask_info_app_names "$token") || info_rc=$?
                if mole_rc_timeout_or_signal "$info_rc"; then
                    return "$info_rc"
                elif [[ $info_rc -ne 0 ]]; then
                    saw_unverifiable=true
                    continue
                fi
                while IFS= read -r receipt_app; do
                    [[ -n "$receipt_app" ]] || continue
                    mole_ascii_lowercase receipt_low "$receipt_app"
                    for cand_low in "${candidate_lower[@]}"; do
                        if [[ "$receipt_low" == "$cand_low" ]]; then
                            return 0
                        fi
                    done
                done <<< "$info_apps"
            fi
        done
    done < <(_mole_brew_caskroom_roots)

    if declare -f _mole_brew_detection_list > /dev/null 2>&1; then
        local brew_list="" brew_list_rc=0
        brew_list=$(_mole_brew_detection_list 2> /dev/null 3>&-) || brew_list_rc=$?
        if mole_rc_timeout_or_signal "$brew_list_rc"; then
            return "$brew_list_rc"
        elif [[ $brew_list_rc -ne 0 ]]; then
            return 2
        fi
        while IFS= read -r token; do
            [[ -n "$token" ]] || continue
            [[ "$checked_tokens" == *"|${token}|"* ]] && continue
            checked_tokens="${checked_tokens}${token}|"

            receipt_out="" receipt_rc=0
            if declare -f brew_cask_token_app_names > /dev/null 2>&1; then
                receipt_out=$(brew_cask_token_app_names "$token" 2> /dev/null 3>&-) || receipt_rc=$?
            else
                receipt_rc=1
            fi
            if [[ $receipt_rc -eq 0 ]]; then
                while IFS= read -r receipt_app; do
                    [[ -n "$receipt_app" ]] || continue
                    mole_ascii_lowercase receipt_low "$receipt_app"
                    for cand_low in "${candidate_lower[@]}"; do
                        if [[ "$receipt_low" == "$cand_low" ]]; then
                            return 0
                        fi
                    done
                done <<< "$receipt_out"
                continue
            fi

            info_apps="" info_rc=0
            info_apps=$(cask_info_app_names "$token") || info_rc=$?
            if mole_rc_timeout_or_signal "$info_rc"; then
                return "$info_rc"
            elif [[ $info_rc -ne 0 ]]; then
                saw_unverifiable=true
                continue
            fi
            while IFS= read -r receipt_app; do
                [[ -n "$receipt_app" ]] || continue
                mole_ascii_lowercase receipt_low "$receipt_app"
                for cand_low in "${candidate_lower[@]}"; do
                    if [[ "$receipt_low" == "$cand_low" ]]; then
                        return 0
                    fi
                done
            done <<< "$info_apps"
        done <<< "$brew_list"
    fi

    [[ "$saw_unverifiable" == true ]] && return 2
    return 1
}

# Re-verify the trashed app bundle is still intact at its exact $HOME/.Trash path
# with identical appStamp, infoStamp, and bundle ID (detects Put Back, emptying, or replacement).
TRASH_APP_CHECK_REASON=""
reverify_trash_app_intact() {
    TRASH_APP_CHECK_REASON=""
    local trash_root="$home_root/.Trash"
    if [[ -L "$trash_root" || ! -d "$trash_root" ]]; then
        TRASH_APP_CHECK_REASON="unsupported"
        return 1
    fi
    if ! _is_owned_by_invoking_user "$trash_root"; then
        TRASH_APP_CHECK_REASON="permission"
        return 1
    fi
    local cur_phys_trash=""
    cur_phys_trash=$(cd -P -- "$trash_root" 2> /dev/null && pwd -P) || {
        TRASH_APP_CHECK_REASON="permission"
        return 1
    }
    if [[ "$cur_phys_trash" != "$phys_home/.Trash" ]]; then
        TRASH_APP_CHECK_REASON="unsupported"
        return 1
    fi

    if [[ ! -e "$target_app" ]]; then
        TRASH_APP_CHECK_REASON="missing"
        return 1
    fi
    if [[ ! -d "$target_app" || -L "$target_app/Contents" || ! -d "$target_app/Contents" ]]; then
        TRASH_APP_CHECK_REASON="changed"
        return 1
    fi
    if [[ -L "$target_app/Contents/Info.plist" || ! -f "$target_app/Contents/Info.plist" ]]; then
        TRASH_APP_CHECK_REASON="changed"
        return 1
    fi

    local cur_phys_app=""
    cur_phys_app=$(cd -P -- "$target_app" 2> /dev/null && pwd -P) || {
        TRASH_APP_CHECK_REASON="permission"
        return 1
    }
    if [[ "$cur_phys_app" != "$phys_app" ]]; then
        TRASH_APP_CHECK_REASON="changed"
        return 1
    fi

    local match_rc=0
    _batch_selected_app_plan_matches "$target_app" "$expected_app_stamp" "$expected_info_stamp" || match_rc=$?
    if mole_rc_timeout_or_signal "$match_rc"; then
        MOLE_DRY_RUN=0 log_operation_session_end uninstall "${trashed_count:-0}" 0
        exit "$match_rc"
    elif [[ $match_rc -ne 0 ]]; then
        TRASH_APP_CHECK_REASON="changed"
        return 1
    fi

    local cur_bid=""
    cur_bid=$(uninstall_resolve_bundle_id "$target_app" "")
    if [[ "$cur_bid" != "$expected_bundle_id" ]]; then
        TRASH_APP_CHECK_REASON="changed"
        return 1
    fi
    return 0
}

# Re-verify a single leftover path right before calling mole_delete.
RECHECK_ITEM_REASON=""
reverify_leftover_before_trash() {
    local idx="$1"
    local p="${req_paths[$idx]}"
    local s="${req_stamps[$idx]}"
    local tag="${item_kind_tag[$idx]}"
    local sha="${item_sha256[$idx]}"
    RECHECK_ITEM_REASON=""

    if [[ ! -e "$p" && ! -L "$p" ]]; then
        RECHECK_ITEM_REASON="missing"
        return 1
    fi
    if [[ "$p" == "$home_root/"* ]]; then
        if ! validate_home_item_ancestors "$p"; then
            RECHECK_ITEM_REASON="unsupported"
            return 1
        fi
    elif [[ "$privileged" == true ]]; then
        if _mole_privileged_path_has_mutable_ancestor "$p"; then
            RECHECK_ITEM_REASON="unsupported"
            return 1
        fi
    else
        RECHECK_ITEM_REASON="unsupported"
        return 1
    fi
    local cur_stamp="" id_rc=0
    cur_stamp=$(mole_deletion_identity "$p") || id_rc=$?
    if mole_rc_timeout_or_signal "$id_rc"; then
        MOLE_DRY_RUN=0 log_operation_session_end uninstall "${trashed_count:-0}" 0
        exit "$id_rc"
    fi
    if [[ $id_rc -ne 0 || "$cur_stamp" != "$s" ]]; then
        RECHECK_ITEM_REASON="changed"
        return 1
    fi
    if [[ "$privileged" != true ]]; then
        local p_parent="${p%/*}"
        if [[ ! -w "$p_parent" ]] || [[ ! -L "$p" && -k "$p_parent" && ! -O "$p" ]]; then
            RECHECK_ITEM_REASON="permission"
            return 1
        fi
    fi
    if MOLE_UNINSTALL_MODE=1 should_protect_path "$p"; then
        RECHECK_ITEM_REASON="protected"
        return 1
    fi
    if declare -f holds_compiled_model_cache > /dev/null 2>&1 && holds_compiled_model_cache "$p" 2> /dev/null; then
        RECHECK_ITEM_REASON="protected"
        return 1
    fi
    if app_support_path_held_by_singleton "$p"; then
        RECHECK_ITEM_REASON="running"
        return 1
    fi
    _MOLE_VALIDATION_REASON=""
    local val_rc=0
    MOLE_UNINSTALL_MODE=1 validate_path_for_deletion "$p" || val_rc=$?
    if mole_rc_timeout_or_signal "$val_rc"; then
        MOLE_DRY_RUN=0 log_operation_session_end uninstall "${trashed_count:-0}" 0
        exit "$val_rc"
    fi
    if [[ $val_rc -ne 0 ]]; then
        case "${_MOLE_VALIDATION_REASON:-}" in
            "live user cache" | "active or unknown SQLite database" | "active or unknown download")
                RECHECK_ITEM_REASON="running"
                ;;
            "invalid path")
                RECHECK_ITEM_REASON="unsupported"
                ;;
            *)
                RECHECK_ITEM_REASON="protected"
                ;;
        esac
        return 1
    fi
    local sp_rc=0
    _uninstall_container_holds_system_protected_entry "$p" || sp_rc=$?
    if mole_rc_signal "$sp_rc"; then
        MOLE_DRY_RUN=0 log_operation_session_end uninstall "${trashed_count:-0}" 0
        exit "$sp_rc"
    fi
    if [[ $sp_rc -eq 0 ]]; then
        RECHECK_ITEM_REASON="protected"
        return 1
    fi
    if [[ "$tag" == "uuid" ]]; then
        local own_rc=0
        mole_uninstall_uuid_container_owned "$p" "$expected_bundle_id" || own_rc=$?
        if mole_rc_timeout_or_signal "$own_rc"; then
            MOLE_DRY_RUN=0 log_operation_session_end uninstall "${trashed_count:-0}" 0
            exit "$own_rc"
        fi
        if [[ $own_rc -ne 0 ]]; then
            RECHECK_ITEM_REASON="protected"
            return 1
        fi
    elif [[ "$tag" == "agent" || "$tag" == "sysagent" || "$tag" == "daemon" ]]; then
        local own_rc=0 cur_sha="" sha_rc=0
        mole_uninstall_launch_agent_owned_by_app "$p" "$expected_bundle_id" "$target_app" || own_rc=$?
        if mole_rc_timeout_or_signal "$own_rc"; then
            MOLE_DRY_RUN=0 log_operation_session_end uninstall "${trashed_count:-0}" 0
            exit "$own_rc"
        fi
        if [[ $own_rc -ne 0 ]]; then
            RECHECK_ITEM_REASON="protected"
            return 1
        fi
        cur_sha=$(mole_file_sha256 "$p") || sha_rc=$?
        if mole_rc_timeout_or_signal "$sha_rc"; then
            MOLE_DRY_RUN=0 log_operation_session_end uninstall "${trashed_count:-0}" 0
            exit "$sha_rc"
        fi
        if [[ $sha_rc -ne 0 || "$cur_sha" != "$sha" ]]; then
            RECHECK_ITEM_REASON="changed"
            return 1
        fi
    elif [[ "$tag" == "native" ]]; then
        local own_rc=0 cur_sha="" sha_rc=0
        mole_uninstall_native_manifest_owned "$p" "$target_app" || own_rc=$?
        if mole_rc_timeout_or_signal "$own_rc"; then
            MOLE_DRY_RUN=0 log_operation_session_end uninstall "${trashed_count:-0}" 0
            exit "$own_rc"
        fi
        if [[ $own_rc -ne 0 ]]; then
            RECHECK_ITEM_REASON="protected"
            return 1
        fi
        cur_sha=$(mole_file_sha256 "$p") || sha_rc=$?
        if mole_rc_timeout_or_signal "$sha_rc"; then
            MOLE_DRY_RUN=0 log_operation_session_end uninstall "${trashed_count:-0}" 0
            exit "$sha_rc"
        fi
        if [[ $sha_rc -ne 0 || "$cur_sha" != "$sha" ]]; then
            RECHECK_ITEM_REASON="changed"
            return 1
        fi
    fi
    return 0
}

# Run target location and identity verification.
validate_target_app_location "$target_app"

if should_protect_from_uninstall "$expected_bundle_id"; then
    skip_all_and_exit protected "Protected application cannot be uninstalled: $expected_bundle_id"
fi

plan_match_rc=0
_batch_selected_app_plan_matches "$target_app" "$expected_app_stamp" "$expected_info_stamp" || plan_match_rc=$?
if mole_rc_timeout_or_signal "$plan_match_rc"; then
    exit "$plan_match_rc"
elif [[ $plan_match_rc -ne 0 ]]; then
    skip_all_and_exit changed "Application or Info.plist stamp changed since preview"
fi

if [[ "$remove_app" == true && "${req_stamps[$app_req_index]}" != "$expected_app_stamp" ]]; then
    skip_all_and_exit changed "Selected application stamp does not match preview identity"
fi

live_bundle_id=$(uninstall_resolve_bundle_id "$target_app" "")
if should_protect_from_uninstall "$live_bundle_id"; then
    skip_all_and_exit protected "Protected application cannot be uninstalled: $live_bundle_id"
fi
if ! uninstall_app_is_currently_eligible "$target_app" "$live_bundle_id"; then
    skip_all_and_exit protected "Application is not eligible for uninstallation"
fi
if [[ "$live_bundle_id" != "$expected_bundle_id" ]]; then
    skip_all_and_exit changed "Application bundle identifier changed since preview"
fi

target_info_plist=$(target_info_plist_path "$target_app")
jing_target_executable=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
    /usr/bin/plutil -extract CFBundleExecutable raw "$target_info_plist" 2> /dev/null) || jing_target_executable=""
bundle_display_name=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
    /usr/bin/plutil -extract CFBundleName raw "$target_info_plist" 2> /dev/null) || bundle_display_name=""
bundle_cf_display_name=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
    /usr/bin/plutil -extract CFBundleDisplayName raw "$target_info_plist" 2> /dev/null) || bundle_cf_display_name=""
if official_uninstaller_vendor "$expected_bundle_id" "$app_label" "$target_app" > /dev/null 2>&1 ||
    { [[ -n "$bundle_display_name" ]] && official_uninstaller_vendor "$expected_bundle_id" "$bundle_display_name" "$target_app" > /dev/null 2>&1; } ||
    { [[ -n "$bundle_cf_display_name" ]] && official_uninstaller_vendor "$expected_bundle_id" "$bundle_cf_display_name" "$target_app" > /dev/null 2>&1; }; then
    skip_all_and_exit unsupported "Application requires its official vendor uninstaller"
fi

# 5. Re-fetch authoritative 6-field candidates from sibling preview.sh.
preview_file=$(create_temp_file) || { echo 'Failed to create temporary file for preview' >&2; exit 1; }
preview_rc=0
cask_meta_file=""
if [[ "$remove_app" == true ]]; then
    cask_meta_file=$(create_temp_file) || exit 1
    register_temp_file "$cask_meta_file"
fi
if [[ "$privileged" == true ]]; then
    # sudo closes descriptors above 2. Pass the already-open private file
    # through unused stdin, then restore stdin before any discovery probe.
    /usr/bin/sudo -n -u "$SUDO_USER" \
        "${JING_AS_USER_ENV[@]}" HOME="$home_root" PATH="$JING_USER_PATH" MOLE_DRY_RUN=1 HOMEBREW_NO_AUTO_UPDATE=1 \
        JING_PREVIEW_SKIP_SIZES=1 /bin/bash -c '
            if [[ "$3" == true ]]; then
                exec 4>&0
                export JING_PREVIEW_CASK_META_FILE=/dev/fd/4
            fi
            exec /bin/bash "$1" uninstall "$2" < /dev/null
        ' _ "$preview_script" "$target_app" "$remove_app" 0<> "${cask_meta_file:-/dev/null}" > "$preview_file" || preview_rc=$?
else
    # Keep errexit active within preview (an enclosing || disables it).
    set +e
    (
        set -e
        JING_PREVIEW_LIBRARY_ONLY=1 source "$preview_script"
        MOLE_DRY_RUN=1 JING_PREVIEW_SKIP_SIZES=1 JING_PREVIEW_SKIP_SYSTEM=1 \
            JING_PREVIEW_CASK_META_FILE="$cask_meta_file" \
            jing_preview_uninstall_app "$target_app" 3>"$preview_file" 1>&2
    )
    preview_rc=$?
    set -e
fi
preview_cask_meta=""
if [[ -n "$cask_meta_file" ]]; then
    IFS= read -r preview_cask_meta < "$cask_meta_file" || preview_cask_meta=""
    rm -f -- "$cask_meta_file" || true
fi
if mole_rc_timeout_or_signal "$preview_rc"; then
    exit "$preview_rc"
fi
if [[ $preview_rc -eq 77 ]]; then
    skip_all_and_exit protected "Preview rejected application as protected or ineligible"
elif [[ $preview_rc -ne 0 ]]; then
    if [[ ! -e "$target_app" && ! -L "$target_app" ]]; then
        skip_all_and_exit missing "Target application disappeared during preview"
    fi
    if ! _batch_selected_app_plan_matches "$target_app" "$expected_app_stamp" "$expected_info_stamp" > /dev/null 2>&1; then
        skip_all_and_exit changed "Target application changed during preview"
    fi
    echo "Preview failed with exit status $preview_rc" >&2
    exit "$preview_rc"
fi

declare -a cand_kinds=()
declare -a cand_paths=()
declare -a cand_bids=()
declare -a cand_policies=()
declare -a cand_reasons=()
declare -a cand_amounts=()

while true; do
    p_kind=""
    if ! IFS= read -r -d '' p_kind; then
        if [[ -n "$p_kind" ]]; then
            echo 'Malformed preview output: unterminated record' >&2
            exit 1
        fi
        break
    fi
    p_path="" p_bid="" p_policy="" p_reason="" p_amount=""
    if ! { IFS= read -r -d '' p_path &&
        IFS= read -r -d '' p_bid &&
        IFS= read -r -d '' p_policy &&
        IFS= read -r -d '' p_reason &&
        IFS= read -r -d '' p_amount; }; then
        echo 'Malformed preview output: truncated 6-field record' >&2
        exit 1
    fi
    cand_kinds+=("$p_kind")
    cand_paths+=("$p_path")
    cand_bids+=("$p_bid")
    cand_policies+=("$p_policy")
    cand_reasons+=("$p_reason")
    cand_amounts+=("$p_amount")
done < "$preview_file"

if [[ ${#cand_paths[@]} -eq 0 || "${cand_kinds[0]}" != "app" || "${cand_paths[0]}" != "$target_app" || "${cand_bids[0]}" != "$expected_bundle_id" ]]; then
    echo 'Preview output did not match target application identity' >&2
    exit 1
fi
chk_i=1
while [[ $chk_i -lt ${#cand_paths[@]} ]]; do
    if [[ "${cand_bids[$chk_i]}" != "$expected_bundle_id" ]]; then
        echo 'Preview output contained mismatched bundle identifier' >&2
        exit 1
    fi
    chk_i=$((chk_i + 1))
done

export MOLE_UNINSTALL_MODE=1

preview_app_policy="${cand_policies[0]}"
preview_app_reason="${cand_reasons[0]}"

# 6. App-level eligibility checks (no blind kill, no privilege escalation, no brew/vendor mismatch).
if [[ "$preview_app_policy" == "blocked" || "$preview_app_reason" == "manualRemoval" ]]; then
    skip_all_and_exit unsupported "Application requires manual or official removal"
fi

if [[ "$preview_app_reason" == "running" ]] || is_target_app_running; then
    skip_all_and_exit running "Application is currently running"
fi

if [[ "$trash_remnants" == true ]]; then
    if [[ "$preview_app_reason" == "homebrew" ]]; then
        skip_all_and_exit unsupported "Homebrew-managed cask remnants are kept"
    fi
    trash_brew_rc=0
    check_trash_app_brew_managed "$target_app" || trash_brew_rc=$?
    if mole_rc_timeout_or_signal "$trash_brew_rc"; then
        exit "$trash_brew_rc"
    elif [[ $trash_brew_rc -eq 0 ]]; then
        skip_all_and_exit unsupported "Homebrew-managed cask remnants are kept"
    elif [[ $trash_brew_rc -ne 1 ]]; then
        skip_all_and_exit unsupported "Unable to verify Homebrew cask ownership"
    fi
fi

# Returns: 0 if the cask installs another distinct .app besides target_app (shared cask),
# 1 if confirmed single-app cask, 2 if unverifiable, or timeout/signal status.
cask_has_other_apps() {
    local token="$1" app_path="$2"
    local target_lower="" line="" cand="" cand_lower=""
    mole_ascii_lowercase target_lower "$(basename "$app_path")"

    local receipt_apps=""
    if declare -f brew_cask_token_app_names > /dev/null 2>&1 &&
        receipt_apps=$(brew_cask_token_app_names "$token" 2> /dev/null 3>&-) && [[ -n "$receipt_apps" ]]; then
        while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            mole_ascii_lowercase cand_lower "$line"
            if [[ "$cand_lower" != "$target_lower" ]]; then
                return 0
            fi
        done <<< "$receipt_apps"
        return 1
    fi

    if ! declare -f _mole_brew_cask_info > /dev/null 2>&1; then
        return 2
    fi
    local info_out="" info_rc=0
    info_out=$(_mole_brew_cask_info "$token" 2> /dev/null 3>&-) || info_rc=$?
    mole_rc_timeout_or_signal "$info_rc" && return "$info_rc"
    [[ $info_rc -eq 0 ]] || return 2

    local in_apps=false trimmed="" parsed_app_count=0
    local re_tagged='^(.*\.[aA][pP][pP])[[:space:]]+\([aA][pP][pP]\)$'
    local re_bare='^(.*\.[aA][pP][pP])$'
    while IFS= read -r line; do
        if [[ "$line" == "==> "* ]]; then
            case "$line" in
                "==> Apps"* | "==> Artifacts"*) in_apps=true ;;
                *) in_apps=false ;;
            esac
            continue
        fi
        trimmed="${line#"${line%%[![:space:]]*}"}"
        trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
        [[ -n "$trimmed" ]] || continue
        cand=""
        if [[ "$trimmed" =~ $re_tagged ]]; then
            cand="${BASH_REMATCH[1]##*/}"
        elif [[ "$in_apps" == true && "$trimmed" =~ $re_bare ]]; then
            cand="${BASH_REMATCH[1]##*/}"
        fi
        [[ -n "$cand" ]] || continue
        parsed_app_count=$((parsed_app_count + 1))
        mole_ascii_lowercase cand_lower "$cand"
        if [[ "$cand_lower" != "$target_lower" ]]; then
            return 0
        fi
    done <<< "$info_out"
    return 1
}

is_brew_cask_app=false
target_cask_name=""
if [[ "$remove_app" == true ]]; then
    detected_single_brew=false
    if declare -f get_brew_cask_name > /dev/null 2>&1; then
        brew_rc=0
        detected_cask="${preview_cask_meta#*|}"
        shared_cask_rc=""
        # batch.sh propagates every detection error except rc=1 (not installed).
        case "$preview_cask_meta" in
            none\|) brew_rc=1 ;;
            single\|?*) shared_cask_rc=1 ;;
            shared\|?*) shared_cask_rc=0 ;;
            unverifiable\|?*) shared_cask_rc=2 ;;
            *) detected_cask=$(get_brew_cask_name "$target_app" 2> /dev/null 3>&-) || brew_rc=$? ;;
        esac
        if mole_rc_timeout_or_signal "$brew_rc"; then
            exit "$brew_rc"
        elif [[ $brew_rc -eq 0 && -n "$detected_cask" ]]; then
            if [[ -z "$shared_cask_rc" ]]; then
                shared_cask_rc=0
                cask_has_other_apps "$detected_cask" "$target_app" || shared_cask_rc=$?
            fi
            if mole_rc_timeout_or_signal "$shared_cask_rc"; then
                exit "$shared_cask_rc"
            elif [[ $shared_cask_rc -eq 0 ]]; then
                if [[ "$expected_homebrew" == true ]]; then
                    skip_all_and_exit changed "Homebrew cask manages multiple applications; rescan to remove only this app to Trash"
                fi
                : # Shared multi-app cask: stay on confirmed single-app Trash path.
            elif [[ $shared_cask_rc -eq 1 ]]; then
                detected_single_brew=true
                target_cask_name="$detected_cask"
            else
                skip_all_and_exit unsupported "Unable to verify Homebrew cask app list"
            fi
        elif [[ $brew_rc -eq 1 ]]; then
            : # Not managed by Homebrew.
        else
            skip_all_and_exit unsupported "Unable to verify Homebrew cask ownership"
        fi
    fi

    if [[ "$expected_homebrew" == true ]]; then
        if [[ "$detected_single_brew" != true ]]; then
            skip_all_and_exit changed "Application Homebrew management changed after preview; rescan and confirm again"
        fi
        is_brew_cask_app=true
    elif [[ "$detected_single_brew" == true ]]; then
        skip_all_and_exit changed "Application is now managed by Homebrew; rescan and confirm Homebrew uninstall"
    fi

    if [[ "$is_brew_cask_app" != true && "$privileged" != true ]]; then
        if [[ "$preview_app_reason" == "adminRequired" || ! -w "${target_app%/*}" ]] ||
            [[ ! -L "$target_app" && -k "${target_app%/*}" && ! -O "$target_app" ]]; then
            skip_all_and_exit adminRequired "Removing application requires administrator permissions"
        fi
    fi

    if declare -f load_mole_whitelist > /dev/null 2>&1; then
        if ! load_mole_whitelist "$home_root" 3>&-; then
            skip_all_and_exit protected "Unable to load shared Mole whitelist"
        fi
    fi

    app_val_rc=0
    MOLE_UNINSTALL_MODE=1 validate_path_for_deletion "$target_app" || app_val_rc=$?
    mole_rc_timeout_or_signal "$app_val_rc" && exit "$app_val_rc"
    if [[ $app_val_rc -ne 0 ]] ||
        { declare -f is_path_whitelisted > /dev/null 2>&1 && is_path_whitelisted "$target_app"; }; then
        skip_all_and_exit protected "Application path failed deletion validation"
    fi
else
    if declare -f load_mole_whitelist > /dev/null 2>&1; then
        if ! load_mole_whitelist "$home_root" 3>&-; then
            skip_all_and_exit protected "Unable to load shared Mole whitelist"
        fi
    fi
fi

# Capture JetBrains selector and LoginItems helper bundle IDs (when applicable)
# while the app bundle is still on disk.
expected_jetbrains_selector=""
lower_expected_bid=""
mole_ascii_lowercase lower_expected_bid "$expected_bundle_id"
if [[ "$lower_expected_bid" == com.jetbrains.* ]]; then
    jb_rc=0
    expected_jetbrains_selector=$(mole_uninstall_jetbrains_selector "$target_app" "$expected_bundle_id") || jb_rc=$?
    mole_rc_signal "$jb_rc" && exit "$jb_rc"
    [[ $jb_rc -eq 0 ]] || expected_jetbrains_selector=""
fi

login_item_helpers=""
if [[ "$remove_app" == true && "${MOLE_TEST_MODE:-0}" != "1" && "${MOLE_TEST_NO_AUTH:-0}" != "1" ]] &&
    declare -F discover_login_item_helper_bundle_ids > /dev/null 2>&1; then
    lh_rc=0
    login_item_helpers=$(discover_login_item_helper_bundle_ids "$target_app" 2> /dev/null 3>&-) || lh_rc=$?
    mole_rc_signal "$lh_rc" && exit "$lh_rc"
    [[ $lh_rc -eq 0 ]] || login_item_helpers=""
fi

sibling_shared=false
[[ "$preview_app_reason" != "sharedDataKept" ]] || sibling_shared=true

declare -a family_leaves=()
if [[ "$sibling_shared" != true ]]; then
    family_leaf_line=""
    while IFS= read -r family_leaf_line; do
        [[ -n "$family_leaf_line" ]] && family_leaves+=("$family_leaf_line")
    done < <(_mole_app_family_shared_leaves "$app_label" "$target_app")
fi

# 7. Per-item pre-validation (membership, policy, ancestors, stamp, permissions, protection, ownership).
i=0
while [[ $i -lt ${#req_paths[@]} ]]; do
    if [[ $i -eq $app_req_index ]]; then
        item_cand_idx[$i]=0
        i=$((i + 1))
        continue
    fi

    p="${req_paths[$i]}"
    s="${req_stamps[$i]}"

    if [[ "$trash_remnants" == true ]]; then
        p_low_chk="" trash_low_chk="" app_low_chk=""
        mole_ascii_lowercase p_low_chk "$p"
        mole_ascii_lowercase trash_low_chk "$home_root/.Trash"
        mole_ascii_lowercase app_low_chk "$target_app"
        if [[ "$p_low_chk" == "$app_low_chk" || "$p_low_chk" == "$app_low_chk/"* ||
            "$p_low_chk" == "$trash_low_chk" || "$p_low_chk" == "$trash_low_chk/"* ]]; then
            mark_item "$i" skipped unsupported
            i=$((i + 1))
            continue
        fi
    fi

    ci=-1
    k=1
    while [[ $k -lt ${#cand_paths[@]} ]]; do
        if [[ "${cand_paths[$k]}" == "$p" ]]; then
            ci=$k
            break
        fi
        k=$((k + 1))
    done
    item_cand_idx[$i]=$ci

    if [[ "$privileged" != true && "$p" != "$home_root/"* ]]; then
        mark_item "$i" skipped protected
        i=$((i + 1))
        continue
    fi

    if [[ "$sibling_shared" == true ]]; then
        mark_item "$i" skipped shared
        i=$((i + 1))
        continue
    fi

    if [[ ! -e "$p" && ! -L "$p" ]]; then
        mark_item "$i" skipped missing
        i=$((i + 1))
        continue
    fi

    if [[ $ci -lt 0 ]]; then
        if MOLE_UNINSTALL_MODE=1 should_protect_path "$p"; then
            mark_item "$i" skipped protected
        else
            mark_item "$i" skipped unsupported
        fi
        i=$((i + 1))
        continue
    fi

    if [[ "${cand_policies[$ci]}" == "blocked" ]]; then
        if [[ "${cand_reasons[$ci]}" == "shared" ]]; then
            mark_item "$i" skipped shared
        else
            mark_item "$i" skipped protected
        fi
        i=$((i + 1))
        continue
    fi

    if [[ ${#family_leaves[@]} -gt 0 ]] && _mole_path_is_family_leaf "$p" "${family_leaves[@]}"; then
        mark_item "$i" skipped shared
        i=$((i + 1))
        continue
    fi

    if [[ "$p" == "$home_root/"* ]]; then
        if ! validate_home_item_ancestors "$p"; then
            mark_item "$i" skipped unsupported
            i=$((i + 1))
            continue
        fi
    elif [[ "$privileged" == true ]]; then
        if _mole_privileged_path_has_mutable_ancestor "$p"; then
            mark_item "$i" skipped unsupported
            i=$((i + 1))
            continue
        fi
    else
        mark_item "$i" skipped protected
        i=$((i + 1))
        continue
    fi

    if [[ -L "$p" ]]; then
        link_target=""
        if ! link_target=$(readlink -n -- "$p" 2> /dev/null && printf x); then
            mark_item "$i" skipped protected
            i=$((i + 1))
            continue
        fi
        link_target="${link_target%x}"
        if ! _mole_resolve_symlink_target_path "$p" "$link_target"; then
            mark_item "$i" skipped protected
            i=$((i + 1))
            continue
        fi
        if [[ -n "$_MOLE_RESOLVED_SYMLINK_TARGET" ]] &&
            MOLE_UNINSTALL_MODE=1 should_protect_path "$_MOLE_RESOLVED_SYMLINK_TARGET"; then
            mark_item "$i" skipped protected
            i=$((i + 1))
            continue
        fi
    fi

    cur_stamp="" id_rc=0
    cur_stamp=$(mole_deletion_identity "$p") || id_rc=$?
    mole_rc_timeout_or_signal "$id_rc" && exit "$id_rc"
    if [[ $id_rc -ne 0 || "$cur_stamp" != "$s" ]]; then
        mark_item "$i" skipped changed
        i=$((i + 1))
        continue
    fi

    if [[ "$privileged" != true ]]; then
        parent_dir="${p%/*}"
        if [[ ! -w "$parent_dir" ]] || [[ ! -L "$p" && -k "$parent_dir" && ! -O "$p" ]]; then
            mark_item "$i" skipped adminRequired
            i=$((i + 1))
            continue
        fi
    fi

    if MOLE_UNINSTALL_MODE=1 should_protect_path "$p" ||
        { declare -f is_path_whitelisted > /dev/null 2>&1 && is_path_whitelisted "$p"; }; then
        mark_item "$i" skipped protected
        i=$((i + 1))
        continue
    fi

    if declare -f holds_compiled_model_cache > /dev/null 2>&1 && holds_compiled_model_cache "$p" 2> /dev/null; then
        mark_item "$i" skipped protected
        i=$((i + 1))
        continue
    fi

    if app_support_path_held_by_singleton "$p"; then
        mark_item "$i" skipped running
        i=$((i + 1))
        continue
    fi

    _MOLE_VALIDATION_REASON=""
    val_rc=0
    MOLE_UNINSTALL_MODE=1 validate_path_for_deletion "$p" || val_rc=$?
    mole_rc_timeout_or_signal "$val_rc" && exit "$val_rc"
    if [[ $val_rc -ne 0 ]]; then
        case "${_MOLE_VALIDATION_REASON:-}" in
            "live user cache" | "active or unknown SQLite database" | "active or unknown download")
                mark_item "$i" skipped running
                ;;
            "invalid path")
                mark_item "$i" skipped unsupported
                ;;
            *)
                mark_item "$i" skipped protected
                ;;
        esac
        i=$((i + 1))
        continue
    fi

    sp_rc=0
    _uninstall_container_holds_system_protected_entry "$p" || sp_rc=$?
    mole_rc_signal "$sp_rc" && exit "$sp_rc"
    if [[ $sp_rc -eq 0 ]]; then
        mark_item "$i" skipped protected
        i=$((i + 1))
        continue
    fi

    # Ownership verification for UUID containers, user LaunchAgents, and NativeMessagingHosts
    # while the target app bundle is still on disk.
    if [[ "${p%/*}" == "$home_root/Library/Containers" &&
        "${p##*/}" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]; then
        own_rc=0
        mole_uninstall_uuid_container_owned "$p" "$expected_bundle_id" || own_rc=$?
        mole_rc_timeout_or_signal "$own_rc" && exit "$own_rc"
        if [[ $own_rc -ne 0 ]]; then
            mark_item "$i" skipped protected
            i=$((i + 1))
            continue
        fi
        item_kind_tag[$i]="uuid"
    elif [[ "${p%/*}" == "$home_root/Library/LaunchAgents" ||
        ("$privileged" == true && ("${p%/*}" == "/Library/LaunchAgents" || "${p%/*}" == "/Library/LaunchDaemons")) ]]; then
        own_rc=0
        mole_uninstall_launch_agent_owned_by_app "$p" "$expected_bundle_id" "$target_app" || own_rc=$?
        mole_rc_timeout_or_signal "$own_rc" && exit "$own_rc"
        if [[ $own_rc -ne 0 ]]; then
            mark_item "$i" skipped protected
            i=$((i + 1))
            continue
        fi
        sha="" sha_rc=0
        sha=$(mole_file_sha256 "$p") || sha_rc=$?
        mole_rc_timeout_or_signal "$sha_rc" && exit "$sha_rc"
        if [[ $sha_rc -ne 0 || -z "$sha" ]]; then
            mark_item "$i" skipped changed
            i=$((i + 1))
            continue
        fi
        item_sha256[$i]="$sha"
        if [[ "${p%/*}" == "/Library/LaunchDaemons" ]]; then
            item_kind_tag[$i]="daemon"
        elif [[ "${p%/*}" == "/Library/LaunchAgents" ]]; then
            item_kind_tag[$i]="sysagent"
        else
            item_kind_tag[$i]="agent"
        fi
    elif [[ "${p%/*}" == "$home_root/Library/Application Support/"*/NativeMessagingHosts ]]; then
        own_rc=0
        mole_uninstall_native_manifest_owned "$p" "$target_app" || own_rc=$?
        mole_rc_timeout_or_signal "$own_rc" && exit "$own_rc"
        if [[ $own_rc -ne 0 ]]; then
            mark_item "$i" skipped protected
            i=$((i + 1))
            continue
        fi
        sha="" sha_rc=0
        sha=$(mole_file_sha256 "$p") || sha_rc=$?
        mole_rc_timeout_or_signal "$sha_rc" && exit "$sha_rc"
        if [[ $sha_rc -ne 0 || -z "$sha" ]]; then
            mark_item "$i" skipped changed
            i=$((i + 1))
            continue
        fi
        item_sha256[$i]="$sha"
        item_kind_tag[$i]="native"
    fi

    i=$((i + 1))
done

# 8. Block any selected parent directory that covers an unselected or skipped child path.
declare -a req_paths_lower=()
declare -a cand_paths_lower=()
i=0
while [[ $i -lt ${#req_paths[@]} ]]; do
    low=""
    mole_ascii_lowercase low "${req_paths[$i]%/}"
    req_paths_lower+=("$low")
    i=$((i + 1))
done
k=0
while [[ $k -lt ${#cand_paths[@]} ]]; do
    low=""
    mole_ascii_lowercase low "${cand_paths[$k]%/}"
    cand_paths_lower+=("$low")
    k=$((k + 1))
done

changed_pass=true
while [[ "$changed_pass" == true ]]; do
    changed_pass=false
    i=0
    while [[ $i -lt ${#req_paths[@]} ]]; do
        if [[ -n "${item_status[$i]}" || $i -eq $app_req_index ]]; then
            i=$((i + 1))
            continue
        fi
        p_lower="${req_paths_lower[$i]}"
        block_reason=""

        k=0
        while [[ $k -lt ${#cand_paths[@]} ]]; do
            c_lower="${cand_paths_lower[$k]}"
            if [[ "$c_lower" == "$p_lower/"* ]]; then
                found_sel=-1
                j=0
                while [[ $j -lt ${#req_paths[@]} ]]; do
                    if [[ "${req_paths_lower[$j]}" == "$c_lower" ]]; then
                        found_sel=$j
                        break
                    fi
                    j=$((j + 1))
                done
                if [[ $found_sel -lt 0 ]]; then
                    if [[ "${cand_policies[$k]}" == "blocked" ]]; then
                        if [[ "${cand_reasons[$k]}" == "shared" ]]; then
                            block_reason="shared"
                        else
                            block_reason="protected"
                        fi
                    else
                        block_reason="unsupported"
                    fi
                    break
                elif [[ -n "${item_status[$found_sel]}" ]]; then
                    block_reason="${item_reason[$found_sel]}"
                    [[ -n "$block_reason" ]] || block_reason="unsupported"
                    break
                fi
            fi
            k=$((k + 1))
        done

        if [[ -z "$block_reason" ]]; then
            j=0
            while [[ $j -lt ${#req_paths[@]} ]]; do
                if [[ $j -ne $i && -n "${item_status[$j]}" && "${req_paths_lower[$j]}" == "$p_lower/"* ]]; then
                    block_reason="${item_reason[$j]}"
                    [[ -n "$block_reason" ]] || block_reason="unsupported"
                    break
                fi
                j=$((j + 1))
            done
        fi

        if [[ -n "$block_reason" ]]; then
            mark_item "$i" skipped "$block_reason"
            changed_pass=true
        fi
        i=$((i + 1))
    done
done

# 9. Check whether anything remains ready to execute.
any_ready=false
i=0
while [[ $i -lt ${#req_paths[@]} ]]; do
    if [[ -z "${item_status[$i]}" ]]; then
        any_ready=true
        break
    fi
    i=$((i + 1))
done

if [[ "$any_ready" != true ]]; then
    emit_receipts
    exit 0
fi

MOLE_DRY_RUN=0 log_operation_session_start uninstall
trashed_count=0
post_teardown_pid=""

# Mole installs cleanup as its EXIT trap. Take ownership only at the first
# mutation and call that same cleanup after the single receipt emission.
jing_started=false
jing_defer_signal=false
jing_interrupted=false
_JING_CONFIRMED_TRASH_PATH=""
declare -a ready_leftovers=()

begin_changes() {
    [[ "$jing_started" == false ]] || return 0
    trap finish_uninstall EXIT
    trap 'jing_interrupted=true; if [[ "$jing_defer_signal" != true ]]; then exit 130; fi' INT TERM HUP
    jing_started=true
}

# Let Mole publish the result of the current move before unwinding. The
# per-move batch guard also checks this flag before allowing the next path.
resume_signals() {
    jing_defer_signal=false
    [[ "$jing_interrupted" == false ]] || exit 130
}

finish_uninstall() {
    trap '' INT TERM HUP
    trap - EXIT
    set +eu
    local n path moved deadline
    if [[ -n "$post_teardown_pid" ]]; then
        deadline=$((SECONDS + 10))
        while kill -0 "$post_teardown_pid" 2>/dev/null && (( SECONDS < deadline )); do
            sleep 0.1
        done
        if kill -0 "$post_teardown_pid" 2>/dev/null; then
            kill -TERM "$post_teardown_pid" 2>/dev/null
            sleep 0.2
            kill -KILL "$post_teardown_pid" 2>/dev/null
        fi
        wait "$post_teardown_pid" 2>/dev/null
    fi
    # Keep positive evidence outside function-local scopes so EXIT also
    # recovers it on errexit, including a partially completed Mole batch.
    for ((n=0; n<${#req_paths[@]}; n++)); do
        [[ -z "${item_status[$n]}" ]] || continue
        path="${req_paths[$n]}"
        for moved in "$_JING_CONFIRMED_TRASH_PATH" "${_MOLE_TRASH_BATCH_MOVED_PATHS[@]}"; do
            [[ "$moved" == "$path" && ! -e "$path" && ! -L "$path" ]] || continue
            mark_item "$n" trashed ok
            if [[ $n -ne $app_req_index ]]; then
                mark_moved_descendants "$n"
            fi
            break
        done
    done
    trashed_count=0
    for ((n=0; n<${#req_paths[@]}; n++)); do
        case "${item_status[$n]}" in
            "") mark_item "$n" failed interrupted ;;
            trashed|uninstalled) trashed_count=$((trashed_count + 1)) ;;
        esac
    done
    emit_receipts
    MOLE_DRY_RUN=0 log_operation_session_end uninstall "$trashed_count" 0
    # cleanup resets signal traps and calls exit. Isolate both so a
    # second signal during cleanup cannot change the receipt exit status.
    ( cleanup 0 )
    exit 0
}

# 10. Execute app bundle removal first when selected.
if [[ "$remove_app" == true && -z "${item_status[$app_req_index]}" ]]; then
    if is_target_app_running; then
        mark_item "$app_req_index" skipped running
    else
        recheck_rc=0
        _batch_selected_app_plan_matches "$target_app" "$expected_app_stamp" "$expected_info_stamp" || recheck_rc=$?
        if mole_rc_timeout_or_signal "$recheck_rc"; then
            exit "$recheck_rc"
        elif [[ $recheck_rc -ne 0 ]]; then
            mark_item "$app_req_index" skipped changed
        elif [[ -n "$expected_jetbrains_selector" ]]; then
            cur_jb="" cur_jb_rc=0
            cur_jb=$(mole_uninstall_jetbrains_selector "$target_app" "$expected_bundle_id") || cur_jb_rc=$?
            if mole_rc_signal "$cur_jb_rc"; then
                exit "$cur_jb_rc"
            fi
            if [[ $cur_jb_rc -ne 0 || "$cur_jb" != "$expected_jetbrains_selector" ]]; then
                mark_item "$app_req_index" skipped changed
            fi
        fi
    fi

    if [[ -z "${item_status[$app_req_index]}" ]]; then
        begin_changes
        # Upstream unregister_app_bundle requires the bundle path to still exist on disk
        # (Vendor/Mole/lib/uninstall/batch.sh:672-677), so run pre-removal teardown first.
        if [[ "${MOLE_TEST_MODE:-0}" != "1" && "${MOLE_TEST_NO_AUTH:-0}" != "1" ]]; then
            pre_teardown_bid="$expected_bundle_id"
            [[ "$sibling_shared" != true ]] || pre_teardown_bid="unknown"
            if [[ "$privileged" == true ]]; then
                pre_td_rc=0
                /usr/bin/sudo -n -u "$SUDO_USER" \
                    "${JING_AS_USER_ENV[@]}" HOME="$home_root" PATH="$JING_USER_PATH" MOLE_DRY_RUN=0 \
                        MOLE_DELETE_MODE=trash MOLE_CURRENT_COMMAND=uninstall HOMEBREW_NO_AUTO_UPDATE=1 \
                    /bin/bash -c '
                        set -euo pipefail
                        source "$1/bin/uninstall.sh"
                        declare -F stop_launch_services > /dev/null 2>&1 && { stop_launch_services "$2" false "$3" || true; }
                        declare -F unregister_app_bundle > /dev/null 2>&1 && { unregister_app_bundle "$3" || true; }
                    ' _ "$mole_root" "$pre_teardown_bid" "$target_app" >&2 3>&- || pre_td_rc=$?
                if mole_rc_signal "$pre_td_rc"; then
                    exit "$pre_td_rc"
                fi
            else
                if declare -F stop_launch_services > /dev/null 2>&1; then
                    pre_td_rc=0
                    stop_launch_services "$pre_teardown_bid" false "$target_app" >&2 3>&- || pre_td_rc=$?
                    if mole_rc_signal "$pre_td_rc"; then
                        exit "$pre_td_rc"
                    fi
                fi
                if declare -F unregister_app_bundle > /dev/null 2>&1; then
                    pre_td_rc=0
                    unregister_app_bundle "$target_app" >&2 3>&- || pre_td_rc=$?
                    if mole_rc_signal "$pre_td_rc"; then
                        exit "$pre_td_rc"
                    fi
                fi
            fi
        fi

        if [[ "$is_brew_cask_app" == true && -n "$target_cask_name" ]]; then
            brew_out_file=""
            if ! brew_out_file=$(create_temp_file 2> /dev/null); then
                mark_item "$app_req_index" failed brewFailed
            else
                brew_uninstall_rc=0
                jing_defer_signal=true
                if [[ "$privileged" == true ]]; then
                    /usr/bin/sudo -n -u "$SUDO_USER" \
                        "${JING_AS_USER_ENV[@]}" HOME="$home_root" PATH="$JING_USER_PATH" MOLE_DRY_RUN=0 HOMEBREW_NO_AUTO_UPDATE=1 \
                            MOLE_DELETE_MODE=trash MOLE_CURRENT_COMMAND=uninstall \
                        /bin/bash -c '
                            set -euo pipefail
                            source "$1/bin/uninstall.sh"
                            MOLE_DRY_RUN=0 brew_uninstall_cask "$2" "$3" "nozap"
                        ' _ "$mole_root" "$target_cask_name" "$target_app" \
                        > "$brew_out_file" 2>&1 3>&- || brew_uninstall_rc=$?
                else
                    MOLE_DRY_RUN=0 brew_uninstall_cask "$target_cask_name" "$target_app" "nozap" \
                        > "$brew_out_file" 2>&1 3>&- || brew_uninstall_rc=$?
                fi
                if [[ $brew_uninstall_rc -eq 0 && ! -e "$target_app" && ! -L "$target_app" ]]; then
                    mark_item "$app_req_index" uninstalled brewUninstalled
                fi
                resume_signals
                brew_output=""
                if [[ -s "$brew_out_file" ]]; then
                    cat -- "$brew_out_file" >&2 || true
                    brew_output=$(cat -- "$brew_out_file" 2> /dev/null) || brew_output=""
                fi
                rm -f -- "$brew_out_file"

                if [[ $brew_uninstall_rc -eq 0 ]]; then
                    if [[ -z "${item_status[$app_req_index]}" ]]; then
                        mark_item "$app_req_index" failed brewFailed
                    fi
                elif mole_rc_timeout "$brew_uninstall_rc"; then
                    mark_item "$app_req_index" failed brewTimeout
                elif mole_rc_signal "$brew_uninstall_rc"; then
                    exit "$brew_uninstall_rc"
                else
                    cask_state=2
                    if declare -f is_brew_cask_installed > /dev/null 2>&1; then
                        cask_state=0
                        is_brew_cask_installed "$target_cask_name" 3>&- || cask_state=$?
                    fi
                    if mole_rc_signal "$cask_state"; then
                        exit "$cask_state"
                    elif [[ $cask_state -eq 1 ]]; then
                        fallback_match_rc=0
                        _batch_selected_app_plan_matches "$target_app" "$expected_app_stamp" "$expected_info_stamp" || fallback_match_rc=$?
                        if mole_rc_timeout_or_signal "$fallback_match_rc"; then
                            exit "$fallback_match_rc"
                        elif [[ $fallback_match_rc -ne 0 ]]; then
                            mark_item "$app_req_index" skipped changed
                        elif [[ "$privileged" != true ]] && { [[ ! -w "${target_app%/*}" ]] || [[ ! -L "$target_app" && -k "${target_app%/*}" && ! -O "$target_app" ]]; }; then
                            mark_item "$app_req_index" skipped adminRequired
                        else
                            trash_one_path "$target_app" "$expected_app_stamp" "" "" "app"
                            mark_item "$app_req_index" "$TRASH_RESULT_STATUS" "$TRASH_RESULT_REASON"
                        fi
                    elif [[ $cask_state -eq 0 ]]; then
                        brew_output_lower=""
                        brew_output_lower=$(printf '%s' "$brew_output" | LC_ALL=C tr '[:upper:]' '[:lower:]') || brew_output_lower=""
                        case "$brew_output_lower" in
                            *"no tty present and no askpass program specified"* | \
                                *"a terminal is required to read the password"* | \
                                *"sudo: a password is required"*)
                                mark_item "$app_req_index" skipped brewNeedsAdmin
                                ;;
                            *)
                                mark_item "$app_req_index" failed brewFailed
                                ;;
                        esac
                    else
                        mark_item "$app_req_index" failed brewStateUnknown
                    fi
                fi
            fi
        else
            trash_one_path "$target_app" "$expected_app_stamp" "" "" "app"
            mark_item "$app_req_index" "$TRASH_RESULT_STATUS" "$TRASH_RESULT_REASON"
        fi
    fi

    if [[ "${item_status[$app_req_index]}" != "trashed" && "${item_status[$app_req_index]}" != "uninstalled" ]]; then
        # Never delete associated data when the selected app bundle was not removed.
        app_fail_reason="${item_reason[$app_req_index]}"
        [[ -n "$app_fail_reason" ]] || app_fail_reason="unsupported"
        i=0
        while [[ $i -lt ${#req_paths[@]} ]]; do
            if [[ -z "${item_status[$i]}" ]]; then
                mark_item "$i" skipped "$app_fail_reason"
            fi
            i=$((i + 1))
        done
        finish_uninstall
    fi
    trashed_count=$((trashed_count + 1))

    # Boot out helpers before removing their data. The remaining OS updates
    # are best effort and must not hold the receipt or osascript pipes open.
    if [[ "${MOLE_TEST_MODE:-0}" != "1" && "${MOLE_TEST_NO_AUTH:-0}" != "1" ]]; then
        dock_target="${target_app}|${expected_bundle_id}"
        [[ "$sibling_shared" != true ]] || dock_target="$target_app"
        if [[ "$sibling_shared" != true && -n "$login_item_helpers" ]]; then
            td_rc=0
            if [[ "$privileged" == true ]]; then
                /usr/bin/sudo -n -u "$SUDO_USER" \
                    "${JING_AS_USER_ENV[@]}" HOME="$home_root" PATH="$JING_USER_PATH" MOLE_DRY_RUN=0 \
                    MOLE_DELETE_MODE=trash MOLE_CURRENT_COMMAND=uninstall HOMEBREW_NO_AUTO_UPDATE=1 \
                    /bin/bash -c '
                        source "$1/bin/uninstall.sh"
                        if declare -F bootout_login_item_helpers >/dev/null; then
                            bootout_login_item_helpers "$2"
                        fi
                    ' _ "$mole_root" "$login_item_helpers" >&2 3>&- || td_rc=$?
            elif declare -F bootout_login_item_helpers >/dev/null; then
                bootout_login_item_helpers "$login_item_helpers" >&2 3>&- || td_rc=$?
            fi
            if mole_rc_signal "$td_rc"; then
                exit "$td_rc"
            fi
        fi

        # Run login-item, Dock, and LaunchServices cleanup concurrently with
        # Step 11 leftovers, then await completion before emit_receipts so
        # delayed cleanup can never race a subsequent reinstall.
        jing_post_uninstall() {
            local sib="$1" label="$2" bid="$3" dock="$4" app="$5"
            if [[ "$sib" != true && ! -e "$app" && ! -L "$app" ]] &&
                declare -F remove_login_item >/dev/null; then
                remove_login_item "$label" "$bid" || true
            fi
            if [[ ! -e "$app" && ! -L "$app" ]] &&
                declare -F remove_apps_from_dock >/dev/null; then
                remove_apps_from_dock "$dock" || true
            fi
            if declare -F refresh_launch_services_after_uninstall >/dev/null; then
                refresh_launch_services_after_uninstall || true
            fi
        }
        jing_defer_signal=true
        (
            export MOLE_DRY_RUN=0
            set -- "$sibling_shared" "$app_label" "$expected_bundle_id" "$dock_target" "$target_app"
            if [[ "$privileged" == true ]]; then
                exec /usr/bin/sudo -n -u "$SUDO_USER" \
                    "${JING_AS_USER_ENV[@]}" HOME="$home_root" PATH="$JING_USER_PATH" MOLE_DRY_RUN=0 \
                    MOLE_DELETE_MODE=trash MOLE_CURRENT_COMMAND=uninstall HOMEBREW_NO_AUTO_UPDATE=1 \
                    /bin/bash -c "$(declare -f jing_post_uninstall)"'
                        source "$1/bin/uninstall.sh"
                        shift
                        jing_post_uninstall "$@"
                    ' _ "$mole_root" "$@"
            fi
            jing_post_uninstall "$@"
        ) < /dev/null >&2 3>&- &
        post_teardown_pid=$!
        resume_signals

        if [[ "${item_status[$app_req_index]}" == "uninstalled" ]]; then
            (
                trap '' HUP
                if [[ "$privileged" == true ]]; then
                    run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" /usr/bin/sudo -n -u "$SUDO_USER" \
                        "${JING_AS_USER_ENV[@]}" HOME="$home_root" PATH="$JING_USER_PATH" \
                        HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1 NONINTERACTIVE=1 \
                        brew autoremove
                else
                    HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1 NONINTERACTIVE=1 \
                        run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" brew autoremove || true
                fi
            ) < /dev/null > /dev/null 2>&1 3>&- &
            disown "$!" 2>/dev/null || true
        fi
    fi
fi

check_selected_children() {
    local idx="$1" cj d_idx d_path d_stamp d_rc
    local p_lower="${req_paths_lower[$idx]}"
    # If selected children sit inside this directory, verify none changed or were skipped before moving parent.
    child_changed=false
    cj=0
    while [[ $cj -lt ${#ready_leftovers[@]} ]]; do
        d_idx="${ready_leftovers[$cj]}"
        if [[ $d_idx -ne $idx && "${req_paths_lower[$d_idx]}" == "$p_lower/"* ]]; then
            if [[ -n "${item_status[$d_idx]}" ]]; then
                if [[ "${item_status[$d_idx]}" != "trashed" ]]; then
                    child_changed=true
                fi
                cj=$((cj + 1))
                continue
            fi
            d_path="${req_paths[$d_idx]}"
            if [[ ! -e "$d_path" && ! -L "$d_path" ]]; then
                mark_item "$d_idx" skipped missing
                child_changed=true
            else
                d_stamp="" d_rc=0
                d_stamp=$(mole_deletion_identity "$d_path") || d_rc=$?
                if mole_rc_timeout_or_signal "$d_rc"; then
                    exit "$d_rc"
                fi
                if [[ $d_rc -ne 0 || "$d_stamp" != "${req_stamps[$d_idx]}" ]]; then
                    mark_item "$d_idx" skipped changed
                    child_changed=true
                fi
            fi
        fi
        cj=$((cj + 1))
    done
}

mark_moved_descendants() {
    local idx="$1" cj d_idx
    local p_lower="${req_paths_lower[$idx]}"
    # Any validated selected descendant moved inside this parent is now trashed.
    cj=0
    while [[ $cj -lt ${#ready_leftovers[@]} ]]; do
        d_idx="${ready_leftovers[$cj]}"
        if [[ $d_idx -ne $idx && -z "${item_status[$d_idx]}" && "${req_paths_lower[$d_idx]}" == "$p_lower/"* ]]; then
            if [[ ! -e "${req_paths[$d_idx]}" && ! -L "${req_paths[$d_idx]}" ]]; then
                mark_item "$d_idx" trashed ok
                trashed_count=$((trashed_count + 1))
            fi
        fi
        cj=$((cj + 1))
    done
}

# Re-verify full dev:ino:mtime stamp, selected children, and app absence
# immediately before each individual move inside _mole_move_to_trash_batch.
_jing_batch_verify_item_before_move() {
    [[ "${jing_batch_active:-0}" == 1 ]] || return 0
    [[ "$jing_interrupted" == false ]] || exit 130
    local p="$1" b_idx matched=-1 cur_stamp="" id_rc=0 child_changed=false
    _mole_expected_path_absent "${jing_batch_absent:-}" || return "$MOLE_ERR_APP_REAPPEARED"
    for b_idx in "${jing_batch_indices[@]}"; do
        if [[ "${req_paths[$b_idx]}" == "$p" ]]; then
            matched="$b_idx"
            break
        fi
    done
    [[ $matched -ge 0 ]] || return 1
    if [[ ! -e "$p" && ! -L "$p" ]]; then
        mark_item "$matched" skipped missing
        return 1
    fi
    cur_stamp=$(mole_deletion_identity "$p") || id_rc=$?
    if mole_rc_timeout_or_signal "$id_rc"; then
        return "$id_rc"
    fi
    if [[ $id_rc -ne 0 || "$cur_stamp" != "${req_stamps[$matched]}" ]]; then
        mark_item "$matched" skipped changed
        return 1
    fi
    check_selected_children "$matched"
    if [[ "$child_changed" == true ]]; then
        mark_item "$matched" skipped changed
        return 1
    fi
    [[ "$jing_interrupted" == false ]] || exit 130
    return 0
}

# Mole's batch API binds parent and target dev:ino, but does not re-check mtime,
# selected children, or mole_delete's absent-app argument immediately before
# each move. Enforce all three at the final move boundary.
install_batch_move_guard() {
    local definition
    if [[ -n "${MOLE_TEST_TRASH_DIR:-}" &&
        ( "${MOLE_TEST_MODE:-0}" == 1 || "${MOLE_TEST_NO_AUTH:-0}" == 1 ) ]]; then
        definition=$(declare -f _mole_trash_target_still_safe) || return 1
        eval "${definition/#_mole_trash_target_still_safe/_jing_original_trash_safe}"
        _mole_trash_target_still_safe() {
            _jing_original_trash_safe "$@" || return $?
            _jing_batch_verify_item_before_move "$1" || return $?
        }
    else
        definition=$(declare -f _mole_move_path_to_user_trash) || return 1
        eval "${definition/#_mole_move_path_to_user_trash/_jing_original_user_trash}"
        _mole_move_path_to_user_trash() {
            if [[ "${jing_batch_active:-0}" == 1 && $# -eq 5 ]]; then
                _jing_batch_verify_item_before_move "$1" || return $?
                if [[ -n "${jing_batch_absent:-}" ]]; then
                    _jing_original_user_trash "$@" "" "$jing_batch_absent"
                else
                    _jing_original_user_trash "$@"
                fi
            else
                _jing_original_user_trash "$@"
            fi
        }
    fi
}

# Queue one contiguous run. Leave unconfirmed entries pending for the
# original loop, which revalidates children and obtains per-item refusals.
batch_ready_leftovers() {
    local pos="$1" idx p p_lower child_changed parent stamp rc moved
    local -a indices=()
    local -a _MOLE_TRASH_BATCH_SNAPSHOT_PATHS=() _MOLE_TRASH_BATCH_SNAPSHOT_PARENTS=()
    local -a _MOLE_TRASH_BATCH_SNAPSHOT_PARENT_IDS=() _MOLE_TRASH_BATCH_SNAPSHOT_TARGET_IDS=()
    _MOLE_TRASH_BATCH_MOVED_PATHS=()
    local jing_batch_absent="$absent_arg"
    local jing_batch_active=0
    local -a jing_batch_indices=()
    local MOLE_DRY_RUN=0
    batch_until=$((pos + 1))
    while [[ $pos -lt ${#ready_leftovers[@]} ]]; do
        idx="${ready_leftovers[$pos]}"
        p="${req_paths[$idx]}"
        p_lower="${req_paths_lower[$idx]}"
        # Step 2 uses "normal" for untagged requests.
        [[ -z "${item_status[$idx]}" && "${item_kind_tag[$idx]}" == normal &&
            "$p" == "$home_root/"* && ! -L "$p" && -O "$p" ]] || break
        if [[ ${#indices[@]} -gt 0 ]]; then
            for parent in "${indices[@]}"; do
                [[ "$p_lower" != "${req_paths_lower[$parent]}/"* ]] || break 2
            done
        fi
        _mole_path_requires_direct_trash "$p" && break
        check_selected_children "$idx"
        if [[ "$child_changed" == true ]] || ! _mole_expected_path_absent "$absent_arg"; then
            mark_item "$idx" skipped changed
            break
        fi
        validate_path_for_deletion "$p" || break
        _mole_snapshot_path_identity "$p" || break
        rc=0
        stamp=$(mole_deletion_identity "$p") || rc=$?
        if mole_rc_timeout_or_signal "$rc"; then
            exit "$rc"
        fi
        if [[ $rc -ne 0 || "$stamp" != "${req_stamps[$idx]}" ||
            "${stamp%:*}" != "$_MOLE_PATH_SNAPSHOT_TARGET_ID" ]]; then
            mark_item "$idx" skipped changed
            break
        fi
        [[ ! -L "$p" ]] || break
        indices+=("$idx")
        _MOLE_TRASH_BATCH_SNAPSHOT_PATHS+=("$p")
        _MOLE_TRASH_BATCH_SNAPSHOT_PARENTS+=("$_MOLE_PATH_SNAPSHOT_PARENT")
        _MOLE_TRASH_BATCH_SNAPSHOT_PARENT_IDS+=("$_MOLE_PATH_SNAPSHOT_PARENT_ID")
        _MOLE_TRASH_BATCH_SNAPSHOT_TARGET_IDS+=("$_MOLE_PATH_SNAPSHOT_TARGET_ID")
        pos=$((pos + 1))
        batch_until=$pos
    done
    [[ ${#indices[@]} -gt 0 ]] || return 0
    _mole_expected_path_absent "$absent_arg" || return 0
    jing_batch_indices=("${indices[@]}")
    jing_batch_active=1
    rc=0
    begin_changes
    jing_defer_signal=true
    _mole_move_to_trash_batch "${_MOLE_TRASH_BATCH_SNAPSHOT_PATHS[@]}" || rc=$?
    resume_signals
    jing_batch_active=0
    jing_batch_indices=()
    _MOLE_TRASH_BATCH_SNAPSHOT_PATHS=() _MOLE_TRASH_BATCH_SNAPSHOT_PARENTS=()
    _MOLE_TRASH_BATCH_SNAPSHOT_PARENT_IDS=() _MOLE_TRASH_BATCH_SNAPSHOT_TARGET_IDS=()
    if [[ ${#_MOLE_TRASH_BATCH_MOVED_PATHS[@]} -gt 0 ]]; then
        for moved in "${_MOLE_TRASH_BATCH_MOVED_PATHS[@]}"; do
            for idx in "${indices[@]}"; do
                [[ "${req_paths[$idx]}" == "$moved" && -z "${item_status[$idx]}" ]] || continue
                mark_item "$idx" trashed ok
                trashed_count=$((trashed_count + 1))
                if declare -F _mole_delete_log >/dev/null; then
                    _mole_delete_log trash 0 ok "$moved"
                fi
                log_operation uninstall TRASHED "$moved" batch
                mark_moved_descendants "$idx"
                break
            done
        done
    fi
    # After a timeout the remaining items are checked and moved one by one.
    if mole_rc_signal "$rc"; then
        exit "$rc"
    fi
    return 0
}

# 11. Collect remaining ready leftovers and sort shallow-before-deep.
i=0
while [[ $i -lt ${#req_paths[@]} ]]; do
    if [[ $i -ne $app_req_index && -z "${item_status[$i]}" ]]; then
        ready_leftovers+=("$i")
    fi
    i=$((i + 1))
done

if [[ ${#ready_leftovers[@]} -gt 0 ]]; then
    # Authoritative pre-leftover app-state & sibling boundary gate.
    leftover_gate_reason=""
    if [[ "$remove_app" == true ]]; then
        if [[ ( "${item_status[$app_req_index]}" != trashed && "${item_status[$app_req_index]}" != uninstalled ) ||
            -e "$target_app" || -L "$target_app" ]]; then
            leftover_gate_reason="changed"
        fi
    elif [[ "$trash_remnants" == true ]]; then
        if ! reverify_trash_app_intact; then
            leftover_gate_reason="$TRASH_APP_CHECK_REASON"
        elif is_target_app_running; then
            leftover_gate_reason="running"
        fi
    else
        if is_target_app_running; then
            leftover_gate_reason="running"
        else
            keep_rc=0
            _batch_selected_app_plan_matches "$target_app" "$expected_app_stamp" "$expected_info_stamp" || keep_rc=$?
            if mole_rc_timeout_or_signal "$keep_rc"; then
                exit "$keep_rc"
            elif [[ $keep_rc -ne 0 ]]; then
                leftover_gate_reason="changed"
            fi
        fi
    fi

    if [[ -z "$leftover_gate_reason" ]]; then
        live_sib_rc=0
        _MOLE_UNINSTALL_SELECTOR_APP="$target_app" \
            _MOLE_UNINSTALL_SELECTED_SELECTOR="$expected_jetbrains_selector" \
            uninstall_live_bundle_has_other_install "$expected_bundle_id" "$target_app" || live_sib_rc=$?
        if mole_rc_signal "$live_sib_rc"; then
            exit "$live_sib_rc"
        elif [[ $live_sib_rc -ne 1 ]]; then
            leftover_gate_reason="shared"
        fi
    fi

    if [[ -n "$leftover_gate_reason" ]]; then
        li=0
        while [[ $li -lt ${#ready_leftovers[@]} ]]; do
            mark_item "${ready_leftovers[$li]}" skipped "$leftover_gate_reason"
            li=$((li + 1))
        done
    else
        # Sort ready_leftovers by path length ascending (parents before validated selected children).
        si=1
        while [[ $si -lt ${#ready_leftovers[@]} ]]; do
            key_idx="${ready_leftovers[$si]}"
            key_len=${#req_paths[$key_idx]}
            sj=$((si - 1))
            while [[ $sj -ge 0 ]]; do
                cmp_idx="${ready_leftovers[$sj]}"
                if [[ ${#req_paths[$cmp_idx]} -le $key_len ]]; then
                    break
                fi
                ready_leftovers[$((sj + 1))]=$cmp_idx
                sj=$((sj - 1))
            done
            ready_leftovers[$((sj + 1))]=$key_idx
            si=$((si + 1))
        done

        absent_arg=""
        [[ "$remove_app" != true ]] || absent_arg="$target_app"

        batch_until=0
        if [[ "$privileged" == true || "$trash_remnants" == true ]]; then
            batch_until=${#ready_leftovers[@]}
        else
            install_batch_move_guard
        fi
        li=0
        while [[ $li -lt ${#ready_leftovers[@]} ]]; do
            idx="${ready_leftovers[$li]}"
            if [[ $li -ge $batch_until && -z "${item_status[$idx]}" ]]; then
                batch_ready_leftovers "$li"
            fi
            if [[ -n "${item_status[$idx]}" ]]; then
                li=$((li + 1))
                continue
            fi

            p="${req_paths[$idx]}"
            check_selected_children "$idx"
            if [[ "$child_changed" == true ]]; then
                mark_item "$idx" skipped changed
                li=$((li + 1))
                continue
            fi

            if [[ "$remove_app" == true && (-e "$target_app" || -L "$target_app") ]]; then
                mark_item "$idx" skipped changed
                li=$((li + 1))
                continue
            fi

            if [[ "$trash_remnants" == true ]]; then
                item_abort_reason=""
                if ! reverify_trash_app_intact; then
                    item_abort_reason="$TRASH_APP_CHECK_REASON"
                elif is_target_app_running; then
                    item_abort_reason="running"
                elif [[ $li -gt 0 ]]; then
                    per_sib_rc=0
                    _MOLE_UNINSTALL_SELECTOR_APP="$target_app" \
                        _MOLE_UNINSTALL_SELECTED_SELECTOR="$expected_jetbrains_selector" \
                        uninstall_live_bundle_has_other_install "$expected_bundle_id" "$target_app" || per_sib_rc=$?
                    if mole_rc_signal "$per_sib_rc"; then
                        exit "$per_sib_rc"
                    elif [[ $per_sib_rc -ne 1 ]]; then
                        item_abort_reason="shared"
                    fi
                fi
                if [[ -n "$item_abort_reason" ]]; then
                    rj=$li
                    while [[ $rj -lt ${#ready_leftovers[@]} ]]; do
                        r_idx="${ready_leftovers[$rj]}"
                        if [[ -z "${item_status[$r_idx]}" ]]; then
                            mark_item "$r_idx" skipped "$item_abort_reason"
                        fi
                        rj=$((rj + 1))
                    done
                    break
                fi
                if ! reverify_leftover_before_trash "$idx"; then
                    mark_item "$idx" skipped "$RECHECK_ITEM_REASON"
                    li=$((li + 1))
                    continue
                fi
            fi

            if [[ "$privileged" == true && "${item_kind_tag[$idx]}" == "daemon" &&
                "${p%/*}" == "/Library/LaunchDaemons" && "$p" == *.plist &&
                -f "$p" && ! -L "$p" &&
                "${MOLE_TEST_MODE:-0}" != "1" && "${MOLE_TEST_NO_AUTH:-0}" != "1" ]]; then
                if ! _mole_privileged_path_has_mutable_ancestor "$p"; then
                    bo_stamp="" bo_sha="" bo_id_rc=0 bo_sha_rc=0
                    bo_stamp=$(mole_deletion_identity "$p" 2> /dev/null) || bo_id_rc=$?
                    if mole_rc_timeout_or_signal "$bo_id_rc"; then
                        exit "$bo_id_rc"
                    fi
                    if [[ $bo_id_rc -eq 0 && "$bo_stamp" == "${req_stamps[$idx]}" ]]; then
                        bo_sha=$(mole_file_sha256 "$p" 2> /dev/null) || bo_sha_rc=$?
                        if mole_rc_timeout_or_signal "$bo_sha_rc"; then
                            exit "$bo_sha_rc"
                        fi
                        if [[ $bo_sha_rc -eq 0 && "$bo_sha" == "${item_sha256[$idx]}" ]]; then
                            bo_rc=0
                            begin_changes
                            run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
                                /bin/launchctl bootout system "$p" > /dev/null 2>&1 || bo_rc=$?
                            if mole_rc_signal "$bo_rc"; then
                                exit "$bo_rc"
                            fi
                        fi
                    fi
                fi
            fi

            trash_one_path "$p" "${req_stamps[$idx]}" "${item_sha256[$idx]}" "$absent_arg" "${item_kind_tag[$idx]}"
            mark_item "$idx" "$TRASH_RESULT_STATUS" "$TRASH_RESULT_REASON"

            if [[ "$TRASH_RESULT_STATUS" == "trashed" ]]; then
                trashed_count=$((trashed_count + 1))
                mark_moved_descendants "$idx"
            fi

            li=$((li + 1))
        done
    fi
fi

finish_uninstall
