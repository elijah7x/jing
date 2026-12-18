#!/bin/bash
# Non-interactive selective uninstall and associated-data Trash execution.
# fd 3 is reserved exclusively for 3-field NUL-terminated receipts:
#   path\0status\0reason\0
# All diagnostics and upstream library output go to stderr.
set -euo pipefail
[[ $EUID -ne 0 && ${HOME:-} == /* && $HOME != / ]] || exit 77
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
if [[ $# -eq 4 ]]; then
    :
elif [[ $# -eq 5 && "$5" == "--trash-remnants" ]]; then
    trash_remnants=true
else
    echo 'Usage: uninstall-selected.sh /absolute/Target.app bundleID appStamp infoStamp [--trash-remnants]' >&2
    exit 64
fi
target_app="$1"
expected_bundle_id="$2"
expected_app_stamp="$3"
expected_info_stamp="$4"

if ! is_valid_abs_path "$target_app" || [[ "$target_app" != /*.app || "$target_app" == *'|'* ]]; then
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
source "$mole_root/bin/uninstall.sh"
MOLE_DRY_RUN=0
DRY_RUN=false

home_root="${HOME%/}"
[[ -n "$home_root" && "$home_root" == /* && "$home_root" != "/" ]] || exit 77
phys_home=""
phys_app=""
app_label="${target_app##*/}"
app_label="${app_label%.app}"

emit_receipts() {
    local i=0
    while [[ $i -lt ${#req_paths[@]} ]]; do
        printf '%s\0%s\0%s\0' "${req_paths[$i]}" "${item_status[$i]}" "${item_reason[$i]}" >&3
        i=$((i + 1))
    done
}

mark_item() {
    local idx="$1" st="$2" rsn="$3"
    item_status[$idx]="$st"
    item_reason[$idx]="$rsn"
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

# 4. Enforce real app bundle strictly inside /Applications or $HOME/Applications
# (or direct child of $HOME/.Trash only when --trash-remnants is explicitly set)
# without any redirected parent directory or symlinked bundle.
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
                    skip_all_and_exit unsupported "Trash remnants mode only accepts direct real applications in \$HOME/.Trash: $app"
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
        if [[ ! -O "$allowed_root" ]]; then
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
    else
        case "$app" in
            /System/* | /Library/* | /usr/* | /bin/* | /sbin/* | /private/*)
                skip_all_and_exit protected "System or protected application location is not allowed: $app"
                ;;
            *)
                skip_all_and_exit unsupported "Only real applications in /Applications or \$HOME/Applications are accepted: $app"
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

    if [[ -L "$app" ]]; then
        skip_all_and_exit unsupported "Symlinked application bundles are not supported"
    fi
    if [[ ! -e "$app" ]]; then
        skip_all_and_exit missing "Target application does not exist"
    fi
    if [[ ! -d "$app" ]]; then
        skip_all_and_exit unsupported "Target application is not a directory bundle"
    fi
    phys_app=$(cd -P -- "$app" 2> /dev/null && pwd -P) || {
        skip_all_and_exit permission "Cannot resolve target application bundle"
    }
    if [[ "$phys_app" != "$expected_phys_root/$rel" ]]; then
        skip_all_and_exit unsupported "Target application resolved outside expected path"
    fi

    if [[ -L "$app/Contents" || ! -d "$app/Contents" ]]; then
        skip_all_and_exit unsupported "Target application lacks a real Contents directory"
    fi
    if [[ -L "$app/Contents/Info.plist" ]]; then
        skip_all_and_exit unsupported "Target application Info.plist is a symlink"
    fi
    if [[ ! -f "$app/Contents/Info.plist" ]]; then
        skip_all_and_exit changed "Target application Contents/Info.plist is missing"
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
    local exec_name=""
    if [[ -f "$target_app/Contents/Info.plist" && ! -L "$target_app/Contents/Info.plist" ]]; then
        exec_name=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
            /usr/bin/plutil -extract CFBundleExecutable raw "$target_app/Contents/Info.plist" 2> /dev/null) || exec_name=""
    fi
    if _uninstall_app_running_by_executable "$app_label" "$exec_name"; then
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

    local del_rc=0 _JING_CONFIRMED_TRASH_PATH=""
    MOLE_DRY_RUN=0 MOLE_DELETE_MODE=trash MOLE_UNINSTALL_MODE=1 \
        mole_delete "$path" "false" "$expected_stamp" "$expected_sha256" "$absent_path" || del_rc=$?

    if [[ $del_rc -ge 128 ]]; then
        exit "$del_rc"
    fi
    if mole_rc_timeout "$del_rc"; then
        TRASH_RESULT_STATUS="failed"
        TRASH_RESULT_REASON="error"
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

    local last_refusal=""
    if [[ ${#_MOLE_UNINSTALL_REFUSAL_REASONS[@]} -gt 0 ]]; then
        last_refusal="${_MOLE_UNINSTALL_REFUSAL_REASONS[$((${#_MOLE_UNINSTALL_REFUSAL_REASONS[@]} - 1))]}"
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
            TRASH_RESULT_REASON="permission"
            return 0
            ;;
    esac

    case "$del_rc" in
        "$MOLE_ERR_PRIVACY_DENIED" | "$MOLE_ERR_AUTH_FAILED" | "$MOLE_ERR_READONLY_FS")
            TRASH_RESULT_STATUS="failed"
            TRASH_RESULT_REASON="permission"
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

# Detect Homebrew cask ownership for a trashed app bundle (whose path is now under
# $HOME/.Trash rather than /Applications, so direct path matching alone can miss it).
# Returns: 0 = Homebrew-managed, 1 = confirmed not managed, 2 = unverifiable, 124/128+ = timeout/signal.
check_trash_app_brew_managed() {
    local app="$1"
    is_homebrew_available || return 1

    if declare -f get_brew_cask_name > /dev/null 2>&1; then
        local direct_cask="" direct_rc=0
        direct_cask=$(get_brew_cask_name "$app" 2> /dev/null) || direct_rc=$?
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
    if [[ "$app_label" =~ ^(.+)[[:space:]]+[0-9]{1,2}\.[0-9]{2}\.[0-9]{2}$ ]]; then
        raw_names+=("${BASH_REMATCH[1]}")
    elif [[ "$app_label" =~ ^(.+)[[:space:]]+[0-9]+$ ]]; then
        raw_names+=("${BASH_REMATCH[1]}")
    fi

    local -a candidate_bundles=()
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
            candidate_bundles+=("$cand_app")
            candidate_lower+=("$cand_low")
        fi
    done

    if [[ ${#candidate_bundles[@]} -eq 0 ]]; then
        return 2
    fi

    local room="" entry="" token="" receipt_app="" receipt_low="" inst_rc=0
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
            if declare -f brew_cask_token_app_names > /dev/null 2>&1; then
                local matched_receipt=false
                while IFS= read -r receipt_app; do
                    [[ -n "$receipt_app" ]] || continue
                    mole_ascii_lowercase receipt_low "$receipt_app"
                    for cand_low in "${candidate_lower[@]}"; do
                        if [[ "$receipt_low" == "$cand_low" ]]; then
                            matched_receipt=true
                            break
                        fi
                    done
                    [[ "$matched_receipt" != true ]] || break
                done < <(brew_cask_token_app_names "$token" 2> /dev/null || true)
                if [[ "$matched_receipt" == true ]]; then
                    if declare -f is_brew_cask_installed > /dev/null 2>&1; then
                        inst_rc=0
                        is_brew_cask_installed "$token" || inst_rc=$?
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
                fi
            fi
        done
    done < <(_mole_brew_caskroom_roots)

    local probe_rc=0
    for cand_app in "${candidate_bundles[@]}"; do
        if declare -f _detect_cask_via_caskroom_search > /dev/null 2>&1; then
            probe_rc=0
            _detect_cask_via_caskroom_search "$cand_app" "/Applications/$cand_app" > /dev/null 2>&1 || probe_rc=$?
            if mole_rc_timeout_or_signal "$probe_rc"; then
                return "$probe_rc"
            elif [[ $probe_rc -eq 0 ]]; then
                return 0
            elif [[ $probe_rc -ne 1 ]]; then
                return 2
            fi
        fi
        if declare -f _detect_cask_via_brew_list > /dev/null 2>&1; then
            probe_rc=0
            _detect_cask_via_brew_list "/Applications/$cand_app" "$cand_app" > /dev/null 2>&1 || probe_rc=$?
            if mole_rc_timeout_or_signal "$probe_rc"; then
                return "$probe_rc"
            elif [[ $probe_rc -eq 0 ]]; then
                return 0
            elif [[ $probe_rc -ne 1 ]]; then
                return 2
            fi
        fi
    done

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
    if [[ ! -O "$trash_root" ]]; then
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

    if [[ -L "$target_app" ]]; then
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
    if ! validate_home_item_ancestors "$p"; then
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
    local p_parent="${p%/*}"
    if [[ ! -w "$p_parent" ]] || [[ ! -L "$p" && -k "$p_parent" && ! -O "$p" ]]; then
        RECHECK_ITEM_REASON="permission"
        return 1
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
    elif [[ "$tag" == "agent" ]]; then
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

bundle_display_name=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
    /usr/bin/plutil -extract CFBundleName raw "$target_app/Contents/Info.plist" 2> /dev/null) || bundle_display_name=""
bundle_cf_display_name=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
    /usr/bin/plutil -extract CFBundleDisplayName raw "$target_app/Contents/Info.plist" 2> /dev/null) || bundle_cf_display_name=""
if official_uninstaller_vendor "$expected_bundle_id" "$app_label" "$target_app" > /dev/null 2>&1 ||
    { [[ -n "$bundle_display_name" ]] && official_uninstaller_vendor "$expected_bundle_id" "$bundle_display_name" "$target_app" > /dev/null 2>&1; } ||
    { [[ -n "$bundle_cf_display_name" ]] && official_uninstaller_vendor "$expected_bundle_id" "$bundle_cf_display_name" "$target_app" > /dev/null 2>&1; }; then
    skip_all_and_exit unsupported "Application requires its official vendor uninstaller"
fi

# 5. Re-fetch authoritative 6-field candidates from sibling preview.sh.
preview_file=$(create_temp_file) || { echo 'Failed to create temporary file for preview' >&2; exit 1; }
preview_rc=0
MOLE_DRY_RUN=1 /bin/bash "$preview_script" uninstall "$target_app" > "$preview_file" || preview_rc=$?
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

if [[ "$remove_app" == true ]]; then
    if [[ "$preview_app_reason" == "homebrew" ]]; then
        skip_all_and_exit unsupported "Homebrew-managed cask cannot be selectively trashed"
    fi
    if declare -f get_brew_cask_name > /dev/null 2>&1; then
        brew_rc=0
        detected_cask=$(get_brew_cask_name "$target_app" 2> /dev/null) || brew_rc=$?
        if mole_rc_timeout_or_signal "$brew_rc"; then
            exit "$brew_rc"
        elif [[ $brew_rc -eq 0 && -n "$detected_cask" ]]; then
            skip_all_and_exit unsupported "Homebrew-managed cask cannot be selectively trashed: $detected_cask"
        elif [[ $brew_rc -ne 1 ]]; then
            skip_all_and_exit unsupported "Unable to verify Homebrew cask ownership"
        fi
    fi

    if [[ "$preview_app_reason" == "adminRequired" || ! -w "${target_app%/*}" ]] ||
        [[ -k "${target_app%/*}" && ! -O "$target_app" ]]; then
        skip_all_and_exit permission "Removing application requires administrator permissions"
    fi

    app_val_rc=0
    MOLE_UNINSTALL_MODE=1 validate_path_for_deletion "$target_app" || app_val_rc=$?
    mole_rc_timeout_or_signal "$app_val_rc" && exit "$app_val_rc"
    if [[ $app_val_rc -ne 0 ]]; then
        skip_all_and_exit protected "Application path failed deletion validation"
    fi
fi

# Capture JetBrains selector (when applicable) while the app bundle is intact.
expected_jetbrains_selector=""
lower_expected_bid=""
mole_ascii_lowercase lower_expected_bid "$expected_bundle_id"
if [[ "$lower_expected_bid" == com.jetbrains.* ]]; then
    jb_rc=0
    expected_jetbrains_selector=$(mole_uninstall_jetbrains_selector "$target_app" "$expected_bundle_id") || jb_rc=$?
    mole_rc_signal "$jb_rc" && exit "$jb_rc"
    [[ $jb_rc -eq 0 ]] || expected_jetbrains_selector=""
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

    if [[ "$p" != "$home_root/"* ]]; then
        mark_item "$i" skipped protected
        i=$((i + 1))
        continue
    fi

    if [[ "$p" == "$home_root/Library/Group Containers" || "$p" == "$home_root/Library/Group Containers/"* ]]; then
        mark_item "$i" skipped shared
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

    if ! validate_home_item_ancestors "$p"; then
        mark_item "$i" skipped unsupported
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

    parent_dir="${p%/*}"
    if [[ ! -w "$parent_dir" ]] || [[ ! -L "$p" && -k "$parent_dir" && ! -O "$p" ]]; then
        mark_item "$i" skipped permission
        i=$((i + 1))
        continue
    fi

    if MOLE_UNINSTALL_MODE=1 should_protect_path "$p"; then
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
    elif [[ "${p%/*}" == "$home_root/Library/LaunchAgents" ]]; then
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
        item_kind_tag[$i]="agent"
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

# 10. Execute app bundle removal first when selected.
if [[ "$remove_app" == true && -z "${item_status[$app_req_index]}" ]]; then
    if is_target_app_running; then
        mark_item "$app_req_index" skipped running
    else
        recheck_rc=0
        _batch_selected_app_plan_matches "$target_app" "$expected_app_stamp" "$expected_info_stamp" || recheck_rc=$?
        if mole_rc_timeout_or_signal "$recheck_rc"; then
            MOLE_DRY_RUN=0 log_operation_session_end uninstall "$trashed_count" 0
            exit "$recheck_rc"
        elif [[ $recheck_rc -ne 0 ]]; then
            mark_item "$app_req_index" skipped changed
        elif [[ -n "$expected_jetbrains_selector" ]]; then
            cur_jb="" cur_jb_rc=0
            cur_jb=$(mole_uninstall_jetbrains_selector "$target_app" "$expected_bundle_id") || cur_jb_rc=$?
            if mole_rc_signal "$cur_jb_rc"; then
                MOLE_DRY_RUN=0 log_operation_session_end uninstall "$trashed_count" 0
                exit "$cur_jb_rc"
            fi
            if [[ $cur_jb_rc -ne 0 || "$cur_jb" != "$expected_jetbrains_selector" ]]; then
                mark_item "$app_req_index" skipped changed
            fi
        fi
    fi

    if [[ -z "${item_status[$app_req_index]}" ]]; then
        trash_one_path "$target_app" "$expected_app_stamp" "" "" "app"
        mark_item "$app_req_index" "$TRASH_RESULT_STATUS" "$TRASH_RESULT_REASON"
    fi

    if [[ "${item_status[$app_req_index]}" != "trashed" ]]; then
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
        MOLE_DRY_RUN=0 log_operation_session_end uninstall "$trashed_count" 0
        emit_receipts
        exit 0
    fi
    trashed_count=$((trashed_count + 1))
fi

# 11. Collect remaining ready leftovers and sort shallow-before-deep.
declare -a ready_leftovers=()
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
        if [[ -e "$target_app" || -L "$target_app" ]]; then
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
                MOLE_DRY_RUN=0 log_operation_session_end uninstall "$trashed_count" 0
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
        if [[ $live_sib_rc -ge 128 ]]; then
            MOLE_DRY_RUN=0 log_operation_session_end uninstall "$trashed_count" 0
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

        li=0
        while [[ $li -lt ${#ready_leftovers[@]} ]]; do
            idx="${ready_leftovers[$li]}"
            if [[ -n "${item_status[$idx]}" ]]; then
                li=$((li + 1))
                continue
            fi

            p="${req_paths[$idx]}"
            p_lower="${req_paths_lower[$idx]}"

            # If selected children sit inside this directory, verify none changed before moving parent.
            child_changed=false
            cj=0
            while [[ $cj -lt ${#ready_leftovers[@]} ]]; do
                d_idx="${ready_leftovers[$cj]}"
                if [[ $d_idx -ne $idx && -z "${item_status[$d_idx]}" && "${req_paths_lower[$d_idx]}" == "$p_lower/"* ]]; then
                    d_path="${req_paths[$d_idx]}"
                    if [[ ! -e "$d_path" && ! -L "$d_path" ]]; then
                        mark_item "$d_idx" skipped missing
                        child_changed=true
                    else
                        d_stamp="" d_rc=0
                        d_stamp=$(mole_deletion_identity "$d_path") || d_rc=$?
                        if mole_rc_timeout_or_signal "$d_rc"; then
                            MOLE_DRY_RUN=0 log_operation_session_end uninstall "$trashed_count" 0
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
                    if [[ $per_sib_rc -ge 128 ]]; then
                        MOLE_DRY_RUN=0 log_operation_session_end uninstall "$trashed_count" 0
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

            trash_one_path "$p" "${req_stamps[$idx]}" "${item_sha256[$idx]}" "$absent_arg" "${item_kind_tag[$idx]}"
            mark_item "$idx" "$TRASH_RESULT_STATUS" "$TRASH_RESULT_REASON"

            if [[ "$TRASH_RESULT_STATUS" == "trashed" ]]; then
                trashed_count=$((trashed_count + 1))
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
            fi

            li=$((li + 1))
        done
    fi
fi

MOLE_DRY_RUN=0 log_operation_session_end uninstall "$trashed_count" 0
emit_receipts
exit 0
