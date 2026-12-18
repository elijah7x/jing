#!/bin/bash
# Selective cleanup executor for Jing (Bash 3.2 compatible).
# Interface: /bin/bash Engine/clean-selected.sh user|full
#   stdin:  continuous NUL-terminated pairs: path\0stamp\0 (BSD stat -f%d:%i:%m)
#   stdout: reserved on fd 3 for NUL-terminated triples: path\0status\0reason\0
#           status in {trashed, skipped, failed}
#   stderr: all diagnostic and upstream log output
# Never uses sudo, never empties ~/.Trash, never falls back to permanent rm.
set -euo pipefail

export LC_ALL=C
export LANG=C

[[ $EUID -ne 0 && ${HOME:-} == /* && $HOME != / && -d "$HOME" && ! -L "$HOME" ]] || exit 77

if [[ $# -ne 1 ]]; then
    echo "Usage: clean-selected.sh user|full" >&2
    exit 64
fi
MODE="$1"
case "$MODE" in
    user | full) ;;
    *)
        echo "clean-selected: invalid mode: $MODE (expected user or full)" >&2
        exit 64
        ;;
esac

# Reserve fd 3 exclusively for NUL-delimited receipt records; send all else to stderr.
exec 3>&1 1>&2

# ----------------------------------------------------------------------------
# Pure Bash 3.2 helpers
# ----------------------------------------------------------------------------
_CS_NORM_PATH=""
_cs_normalize_path() {
    local p="$1"
    while [[ "$p" == *//* ]]; do
        p="${p//\/\//\/}"
    done
    while [[ ${#p} -gt 1 && "$p" == */ ]]; do
        p="${p%/}"
    done
    _CS_NORM_PATH="$p"
}

_CS_PATH_DEPTH=0
_cs_path_depth() {
    local rest="$1"
    local depth=0
    while [[ "$rest" == */* ]]; do
        rest="${rest#*/}"
        depth=$((depth + 1))
    done
    _CS_PATH_DEPTH="$depth"
}

_CS_SEP=$'\x1f'

# ----------------------------------------------------------------------------
# Strict stdin protocol parser: continuous path\0stamp\0 pairs
# ----------------------------------------------------------------------------
declare -a req_paths=()
declare -a req_norm_paths=()
declare -a req_stamps=()
declare -a req_statuses=()
declare -a req_reasons=()
declare -a req_is_dup=()

req_norm_joined=""
req_norm_joined_usable=true

_cs_is_requested_norm_path() {
    local needle="$1"
    if [[ "$req_norm_joined_usable" == "true" && "$needle" != *"$_CS_SEP"* ]]; then
        [[ "$req_norm_joined" == *"$_CS_SEP$needle$_CS_SEP"* ]]
        return $?
    fi
    local idx=0
    local total=${#req_norm_paths[@]}
    while [[ $idx -lt $total ]]; do
        if [[ "${req_norm_paths[$idx]}" == "$needle" ]]; then
            return 0
        fi
        idx=$((idx + 1))
    done
    return 1
}

_cs_find_request_index_by_norm() {
    local needle="$1"
    local idx=0
    local total=${#req_norm_paths[@]}
    _CS_FOUND_REQ_IDX=-1
    while [[ $idx -lt $total ]]; do
        if [[ "${req_is_dup[$idx]}" == "0" && "${req_norm_paths[$idx]}" == "$needle" ]]; then
            _CS_FOUND_REQ_IDX=$idx
            return 0
        fi
        idx=$((idx + 1))
    done
    return 1
}

_cs_re_dotdot='(^|/)\.\.?(/|$)'
_cs_re_stamp='^[0-9]+:[0-9]+:-?[0-9]+$'

while true; do
    _raw_path=""
    if IFS= read -r -d '' _raw_path; then
        _raw_stamp=""
        if ! IFS= read -r -d '' _raw_stamp; then
            echo "clean-selected: truncated or unterminated stdin record" >&2
            exit 65
        fi
    else
        if [[ -n "$_raw_path" ]]; then
            echo "clean-selected: trailing unterminated field on stdin" >&2
            exit 65
        fi
        break
    fi

    # Validate path syntax (absolute, no root, no control chars/newlines, no . or .. components).
    if [[ -z "$_raw_path" || "$_raw_path" != /* || "$_raw_path" == "/" ||
        "$_raw_path" == *[[:cntrl:]]* || "$_raw_path" == *$'\n'* ||
        "$_raw_path" =~ $_cs_re_dotdot ]]; then
        echo "clean-selected: invalid path field in stdin" >&2
        exit 65
    fi

    # Validate BSD stat -f%d:%i:%m identity stamp.
    if [[ ! "$_raw_stamp" =~ $_cs_re_stamp ]]; then
        echo "clean-selected: invalid stamp field in stdin" >&2
        exit 65
    fi

    _cs_normalize_path "$_raw_path"
    _norm="$_CS_NORM_PATH"
    if [[ -z "$_norm" || "$_norm" == "/" ]]; then
        echo "clean-selected: normalized path resolved to root" >&2
        exit 65
    fi

    _dup=0
    if [[ ${#req_norm_paths[@]} -gt 0 ]] && _cs_is_requested_norm_path "$_norm"; then
        _dup=1
    fi

    req_paths+=("$_raw_path")
    req_norm_paths+=("$_norm")
    req_stamps+=("$_raw_stamp")
    req_is_dup+=("$_dup")
    if [[ $_dup -eq 1 ]]; then
        req_statuses+=("skipped")
        req_reasons+=("duplicate")
    else
        req_statuses+=("")
        req_reasons+=("")
        if [[ "$_norm" == *"$_CS_SEP"* ]]; then
            req_norm_joined_usable=false
        else
            req_norm_joined+="${_CS_SEP}${_norm}${_CS_SEP}"
        fi
    fi
done

# Nothing requested: valid empty batch.
if [[ ${#req_paths[@]} -eq 0 ]]; then
    exit 0
fi

# ----------------------------------------------------------------------------
# Load upstream Mole libraries (non-sudo, Trash-only)
# ----------------------------------------------------------------------------
ENGINE_DIR="$(cd "$(dirname "$0")" && pwd)"
PREVIEW_SCRIPT="$ENGINE_DIR/preview.sh"
MOLE_ROOT="$(cd "$ENGINE_DIR/../Vendor/Mole" && pwd)"

if [[ ! -f "$PREVIEW_SCRIPT" || -L "$PREVIEW_SCRIPT" ]]; then
    echo "clean-selected: adjacent preview.sh missing or symlinked" >&2
    exit 1
fi

export MOLE_DRY_RUN=0
export MOLE_DELETE_MODE=trash
export HOMEBREW_NO_AUTO_UPDATE=1

# shellcheck source=../Vendor/Mole/bin/clean.sh
source "$MOLE_ROOT/bin/clean.sh"

# Strictly disable sudo, TCC probes, and background analyzer sweeps.
SYSTEM_CLEAN=false
DRY_RUN=false
export MOLE_DRY_RUN=0
export MOLE_DELETE_MODE=trash
export MOLE_CURRENT_COMMAND=clean
adopt_sudo_session() { return 1; }
check_tcc_permissions() { :; }
start_legacy_analyzer_cache_sweep() { :; }

# Canonicalize allowed non-sudo physical roots.
_cs_normalize_path "$HOME"
HOME_CLEAN="$_CS_NORM_PATH"
HOME_PHYSICAL="$(cd -P "$HOME_CLEAN" 2> /dev/null && pwd -P)" || exit 77
[[ -n "$HOME_PHYSICAL" && "$HOME_PHYSICAL" == /* && "$HOME_PHYSICAL" != "/" ]] || exit 77

DARWIN_CACHE_ROOT=""
DARWIN_CACHE_PHYSICAL=""
_raw_darwin_cache="$(getconf DARWIN_USER_CACHE_DIR 2> /dev/null || true)"
if [[ -n "$_raw_darwin_cache" && "$_raw_darwin_cache" == /* ]]; then
    _cs_normalize_path "$_raw_darwin_cache"
    if [[ -d "$_CS_NORM_PATH" && ! -L "$_CS_NORM_PATH" && -O "$_CS_NORM_PATH" ]]; then
        DARWIN_CACHE_ROOT="$_CS_NORM_PATH"
        DARWIN_CACHE_PHYSICAL="$(cd -P "$DARWIN_CACHE_ROOT" 2> /dev/null && pwd -P || true)"
        [[ -n "$DARWIN_CACHE_PHYSICAL" ]] || DARWIN_CACHE_ROOT=""
    fi
fi

DARWIN_TEMP_ROOT=""
DARWIN_TEMP_PHYSICAL=""
_raw_darwin_temp="$(getconf DARWIN_USER_TEMP_DIR 2> /dev/null || true)"
if [[ -n "$_raw_darwin_temp" && "$_raw_darwin_temp" == /* ]]; then
    _cs_normalize_path "$_raw_darwin_temp"
    if [[ -d "$_CS_NORM_PATH" && ! -L "$_CS_NORM_PATH" && -O "$_CS_NORM_PATH" ]]; then
        DARWIN_TEMP_ROOT="$_CS_NORM_PATH"
        DARWIN_TEMP_PHYSICAL="$(cd -P "$DARWIN_TEMP_ROOT" 2> /dev/null && pwd -P || true)"
        [[ -n "$DARWIN_TEMP_PHYSICAL" ]] || DARWIN_TEMP_ROOT=""
    fi
fi

BREW_LOG_ROOT=""
BREW_LOG_PHYSICAL=""
if declare -F brew_service_log_root > /dev/null 2>&1; then
    _raw_brew_log="$(brew_service_log_root 2> /dev/null || true)"
    if [[ -n "$_raw_brew_log" && "$_raw_brew_log" == /* ]]; then
        _cs_normalize_path "$_raw_brew_log"
        if [[ -d "$_CS_NORM_PATH" && ! -L "$_CS_NORM_PATH" ]]; then
            BREW_LOG_ROOT="$_CS_NORM_PATH"
            BREW_LOG_PHYSICAL="$(cd -P "$BREW_LOG_ROOT" 2> /dev/null && pwd -P || true)"
            [[ -n "$BREW_LOG_PHYSICAL" ]] || BREW_LOG_ROOT=""
        fi
    fi
fi

# Verify path sits physically beneath an allowed non-sudo root with zero
# symlinked ancestors and zero parent redirection.
# Returns: 0 ok, 1 redirected/symlinked parent (protected), 2 outside allowed roots (unsupported)
_cs_verify_physical_containment() {
    local norm_path="$1"
    local root="" root_phys=""

    if [[ "$norm_path" == "$HOME_CLEAN"/* ]]; then
        root="$HOME_CLEAN"
        root_phys="$HOME_PHYSICAL"
    elif [[ "$HOME_PHYSICAL" != "$HOME_CLEAN" && "$norm_path" == "$HOME_PHYSICAL"/* ]]; then
        root="$HOME_PHYSICAL"
        root_phys="$HOME_PHYSICAL"
    elif [[ -n "$DARWIN_CACHE_ROOT" && "$norm_path" == "$DARWIN_CACHE_ROOT"/* ]]; then
        root="$DARWIN_CACHE_ROOT"
        root_phys="$DARWIN_CACHE_PHYSICAL"
    elif [[ -n "$DARWIN_CACHE_PHYSICAL" && "$DARWIN_CACHE_PHYSICAL" != "$DARWIN_CACHE_ROOT" && "$norm_path" == "$DARWIN_CACHE_PHYSICAL"/* ]]; then
        root="$DARWIN_CACHE_PHYSICAL"
        root_phys="$DARWIN_CACHE_PHYSICAL"
    elif [[ -n "$DARWIN_TEMP_ROOT" && "$norm_path" == "$DARWIN_TEMP_ROOT"/* ]]; then
        root="$DARWIN_TEMP_ROOT"
        root_phys="$DARWIN_TEMP_PHYSICAL"
    elif [[ -n "$DARWIN_TEMP_PHYSICAL" && "$DARWIN_TEMP_PHYSICAL" != "$DARWIN_TEMP_ROOT" && "$norm_path" == "$DARWIN_TEMP_PHYSICAL"/* ]]; then
        root="$DARWIN_TEMP_PHYSICAL"
        root_phys="$DARWIN_TEMP_PHYSICAL"
    elif [[ -n "$BREW_LOG_ROOT" && "$norm_path" == "$BREW_LOG_ROOT"/* ]]; then
        root="$BREW_LOG_ROOT"
        root_phys="$BREW_LOG_PHYSICAL"
    elif [[ -n "$BREW_LOG_PHYSICAL" && "$BREW_LOG_PHYSICAL" != "$BREW_LOG_ROOT" && "$norm_path" == "$BREW_LOG_PHYSICAL"/* ]]; then
        root="$BREW_LOG_PHYSICAL"
        root_phys="$BREW_LOG_PHYSICAL"
    else
        return 2
    fi

    [[ -d "$root" && ! -L "$root" ]] || return 1

    local parent="${norm_path%/*}"
    local rel=""
    if [[ "$parent" == "$root" ]]; then
        rel=""
    elif [[ "$parent" == "$root"/* ]]; then
        rel="${parent#"$root"}"
        local cur="$root"
        local rem="${rel#/}"
        local seg=""
        while [[ -n "$rem" ]]; do
            if [[ "$rem" == */* ]]; then
                seg="${rem%%/*}"
                rem="${rem#*/}"
            else
                seg="$rem"
                rem=""
            fi
            cur="${cur}/${seg}"
            if [[ -L "$cur" || ! -d "$cur" ]]; then
                return 1
            fi
        done
    else
        return 1
    fi

    local phys_parent=""
    phys_parent="$(cd -P "$parent" 2> /dev/null && pwd -P)" || return 1
    if [[ "$phys_parent" != "${root_phys}${rel}" ]]; then
        return 1
    fi

    if [[ -d "$norm_path" ]]; then
        local phys_self=""
        phys_self="$(cd -P "$norm_path" 2> /dev/null && pwd -P)" || return 1
        if [[ "$phys_self" != "${root_phys}${norm_path#"$root"}" ]]; then
            return 1
        fi
    fi

    return 0
}

# Snapshot Logs and DiagnosticReports root/parent identities BEFORE preview
# enumeration (mirrors Vendor/Mole/lib/clean/user.sh _clean_user_log_directory).
_MOLE_USER_LOG_ROOT="$HOME_CLEAN/Library/Logs"
_MOLE_USER_LOG_PARENT=""
_MOLE_USER_LOG_PARENT_ID=""
_MOLE_USER_LOG_ROOT_ID=""
_MOLE_USER_REPORTS_PARENT=""
_MOLE_USER_REPORTS_ID=""
_CS_USER_LOGS_SNAP_OK=false
_CS_USER_REPORTS_SNAP_OK=false

_CS_LIB_DIAG_ROOT="$HOME_CLEAN/Library/DiagnosticReports"
_CS_LIB_DIAG_PARENT=""
_CS_LIB_DIAG_PARENT_ID=""
_CS_LIB_DIAG_ROOT_ID=""
_CS_LIB_DIAG_SNAP_OK=false

_cs_snapshot_log_roots() {
    _MOLE_USER_LOG_PARENT=""
    _MOLE_USER_LOG_PARENT_ID=""
    _MOLE_USER_LOG_ROOT_ID=""
    _MOLE_USER_REPORTS_PARENT=""
    _MOLE_USER_REPORTS_ID=""
    _CS_USER_LOGS_SNAP_OK=false
    _CS_USER_REPORTS_SNAP_OK=false
    _CS_LIB_DIAG_PARENT=""
    _CS_LIB_DIAG_PARENT_ID=""
    _CS_LIB_DIAG_ROOT_ID=""
    _CS_LIB_DIAG_SNAP_OK=false

    if [[ -d "$_MOLE_USER_LOG_ROOT" && ! -L "$_MOLE_USER_LOG_ROOT" ]] &&
        _cs_verify_physical_containment "$_MOLE_USER_LOG_ROOT" &&
        _mole_snapshot_path_identity "$_MOLE_USER_LOG_ROOT"; then
        _MOLE_USER_LOG_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
        _MOLE_USER_LOG_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
        _MOLE_USER_LOG_ROOT_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
        _CS_USER_LOGS_SNAP_OK=true

        local reports="$_MOLE_USER_LOG_ROOT/DiagnosticReports"
        if [[ -d "$reports" && ! -L "$reports" ]] &&
            _cs_verify_physical_containment "$reports" &&
            _mole_snapshot_path_identity "$reports" &&
            [[ "$_MOLE_PATH_SNAPSHOT_PARENT_ID" == "$_MOLE_USER_LOG_ROOT_ID" ]]; then
            _MOLE_USER_REPORTS_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
            _MOLE_USER_REPORTS_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
            _CS_USER_REPORTS_SNAP_OK=true
        fi
    fi

    if [[ -d "$_CS_LIB_DIAG_ROOT" && ! -L "$_CS_LIB_DIAG_ROOT" ]] &&
        _cs_verify_physical_containment "$_CS_LIB_DIAG_ROOT" &&
        _mole_snapshot_path_identity "$_CS_LIB_DIAG_ROOT"; then
        _CS_LIB_DIAG_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
        _CS_LIB_DIAG_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
        _CS_LIB_DIAG_ROOT_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
        _CS_LIB_DIAG_SNAP_OK=true
    fi
}

# Re-verify Logs and DiagnosticReports root/parent identities against pre-preview
# snapshots, reusing upstream _user_log_delete_guard for direct log/report items.
_cs_verify_log_root_identity() {
    local norm_path="$1"

    case "$norm_path" in
        "$HOME_CLEAN/Library/Logs/DiagnosticReports"/*)
            if [[ -L "$_MOLE_USER_LOG_ROOT" || -L "$_MOLE_USER_LOG_ROOT/DiagnosticReports" ]]; then
                _CS_GUARD_REASON="protected"
                return 1
            fi
            if [[ "$_CS_USER_LOGS_SNAP_OK" != "true" || "$_CS_USER_REPORTS_SNAP_OK" != "true" ]]; then
                _CS_GUARD_REASON="changed"
                return 1
            fi
            if [[ "${norm_path%/*}" == "$_MOLE_USER_LOG_ROOT/DiagnosticReports" ]]; then
                if ! _user_log_delete_guard "$norm_path"; then
                    _CS_GUARD_REASON="changed"
                    return 1
                fi
            else
                if ! _mole_path_matches_identity "$_MOLE_USER_LOG_ROOT" \
                    "$_MOLE_USER_LOG_PARENT" "$_MOLE_USER_LOG_PARENT_ID" "$_MOLE_USER_LOG_ROOT_ID" ||
                    ! _mole_path_matches_identity "$_MOLE_USER_LOG_ROOT/DiagnosticReports" \
                        "$_MOLE_USER_REPORTS_PARENT" "$_MOLE_USER_LOG_ROOT_ID" "$_MOLE_USER_REPORTS_ID"; then
                    _CS_GUARD_REASON="changed"
                    return 1
                fi
            fi
            ;;
        "$HOME_CLEAN/Library/Logs"/*)
            if [[ -L "$_MOLE_USER_LOG_ROOT" ]]; then
                _CS_GUARD_REASON="protected"
                return 1
            fi
            if [[ "$_CS_USER_LOGS_SNAP_OK" != "true" ]]; then
                _CS_GUARD_REASON="changed"
                return 1
            fi
            if [[ "${norm_path%/*}" == "$_MOLE_USER_LOG_ROOT" ]]; then
                if ! _user_log_delete_guard "$norm_path"; then
                    _CS_GUARD_REASON="changed"
                    return 1
                fi
            else
                if ! _mole_path_matches_identity "$_MOLE_USER_LOG_ROOT" \
                    "$_MOLE_USER_LOG_PARENT" "$_MOLE_USER_LOG_PARENT_ID" "$_MOLE_USER_LOG_ROOT_ID"; then
                    _CS_GUARD_REASON="changed"
                    return 1
                fi
            fi
            ;;
        "$HOME_CLEAN/Library/DiagnosticReports"/*)
            if [[ -L "$_CS_LIB_DIAG_ROOT" ]]; then
                _CS_GUARD_REASON="protected"
                return 1
            fi
            if [[ "$_CS_LIB_DIAG_SNAP_OK" != "true" ]]; then
                _CS_GUARD_REASON="changed"
                return 1
            fi
            if ! _mole_path_matches_identity "$_CS_LIB_DIAG_ROOT" \
                "$_CS_LIB_DIAG_PARENT" "$_CS_LIB_DIAG_PARENT_ID" "$_CS_LIB_DIAG_ROOT_ID"; then
                _CS_GUARD_REASON="changed"
                return 1
            fi
            ;;
    esac

    return 0
}

# Avoid same-second same-basename collision in MOLE_TEST_TRASH_DIR (matches
# uninstall-selected.sh _wait_test_trash_slot and file_ops.sh dest naming).
_CS_WAITED_TRASH_SLOT=0
_wait_test_trash_slot() {
    local path="$1"
    _CS_WAITED_TRASH_SLOT=0
    if [[ -n "${MOLE_TEST_TRASH_DIR:-}" ]] &&
        [[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ]]; then
        local base="${path##*/}"
        local tries=0 ts="" sleep_rc=0
        while [[ $tries -lt 15 ]]; do
            ts=$(date +%s 2> /dev/null || echo 0)
            [[ -e "$MOLE_TEST_TRASH_DIR/${base}.$$.${ts}" || -L "$MOLE_TEST_TRASH_DIR/${base}.$$.${ts}" ]] || break
            _CS_WAITED_TRASH_SLOT=1
            sleep_rc=0
            sleep 0.2 || sleep_rc=$?
            if [[ $sleep_rc -ge 128 ]]; then
                return "$sleep_rc"
            fi
            [[ $sleep_rc -eq 0 ]] || break
            tries=$((tries + 1))
        done
    fi
    return 0
}

# ----------------------------------------------------------------------------
# Obtain fresh deduplicated preview ledger via adjacent preview.sh
# Runs as its own clean-dry-run subprocess session BEFORE our real clean session.
# ----------------------------------------------------------------------------
_CS_SESSION_OPEN=0
LEDGER_FILE=""
_cs_on_exit() {
    local exit_rc=$?
    if [[ ${_CS_SESSION_OPEN:-0} -eq 1 ]]; then
        _CS_SESSION_OPEN=0
        log_operation_session_end "clean" "${files_cleaned:-0}" "${total_size_cleaned:-0}" 2> /dev/null || true
    fi
    if [[ -n "${LEDGER_FILE:-}" && -f "$LEDGER_FILE" && ! -L "$LEDGER_FILE" ]]; then
        rm -f -- "$LEDGER_FILE" 2> /dev/null || true
    fi
    if declare -F cleanup_temp_files > /dev/null 2>&1; then
        cleanup_temp_files 2> /dev/null || true
    fi
    return "$exit_rc"
}
trap '_cs_on_exit' EXIT

_cs_snapshot_log_roots

ensure_mole_temp_root
LEDGER_FILE="$(umask 077 && create_temp_file)" || exit 1
if [[ ! -f "$LEDGER_FILE" || -L "$LEDGER_FILE" || ! -O "$LEDGER_FILE" ]]; then
    echo "clean-selected: failed to create private temporary ledger file" >&2
    exit 1
fi
register_temp_file "$LEDGER_FILE"

preview_rc=0
MOLE_DRY_RUN=1 MOLE_DELETE_MODE=trash /bin/bash "$PREVIEW_SCRIPT" clean "$MODE" < /dev/null > "$LEDGER_FILE" || preview_rc=$?
if [[ $preview_rc -ne 0 ]]; then
    echo "clean-selected: fresh preview scan failed (exit $preview_rc)" >&2
    exit "$preview_rc"
fi

declare -a ledger_keys=()
declare -a ledger_kbs=()
declare -a ledger_counts=()
declare -a ledger_knowns=()
declare -a ledger_sections=()
declare -a ledger_paths=()
declare -a ledger_norm_paths=()
declare -a ledger_covered=()

ledger_norm_joined=""
ledger_norm_joined_usable=true

while true; do
    _lk="" _lkb="" _lcnt="" _lknown="" _lsec="" _lpath="" _lcov=""
    if IFS= read -r -d '' _lk; then
        if ! { IFS= read -r -d '' _lkb &&
            IFS= read -r -d '' _lcnt &&
            IFS= read -r -d '' _lknown &&
            IFS= read -r -d '' _lsec &&
            IFS= read -r -d '' _lpath &&
            IFS= read -r -d '' _lcov; }; then
            echo "clean-selected: truncated record in fresh preview ledger" >&2
            exit 1
        fi
    else
        if [[ -n "$_lk" ]]; then
            echo "clean-selected: malformed trailing bytes in fresh preview ledger" >&2
            exit 1
        fi
        break
    fi

    _cs_normalize_path "$_lpath"
    _lnorm="$_CS_NORM_PATH"
    ledger_keys+=("$_lk")
    ledger_kbs+=("$_lkb")
    ledger_counts+=("$_lcnt")
    ledger_knowns+=("$_lknown")
    ledger_sections+=("$_lsec")
    ledger_paths+=("$_lpath")
    ledger_norm_paths+=("$_lnorm")
    ledger_covered+=("$_lcov")
    if [[ "$_lnorm" == *"$_CS_SEP"* ]]; then
        ledger_norm_joined_usable=false
    else
        ledger_norm_joined+="${_CS_SEP}${_lnorm}${_CS_SEP}"
    fi
done < "$LEDGER_FILE"

_CS_LEDGER_IDX=-1
_cs_find_ledger_index() {
    local needle="$1"
    _CS_LEDGER_IDX=-1
    if [[ "$ledger_norm_joined_usable" == "true" && "$needle" != *"$_CS_SEP"* ]]; then
        if [[ "$ledger_norm_joined" != *"$_CS_SEP$needle$_CS_SEP"* ]]; then
            return 1
        fi
    fi
    local idx=0
    local total=${#ledger_norm_paths[@]}
    while [[ $idx -lt $total ]]; do
        if [[ "${ledger_norm_paths[$idx]}" == "$needle" ]]; then
            _CS_LEDGER_IDX=$idx
            return 0
        fi
        idx=$((idx + 1))
    done
    return 1
}

# ----------------------------------------------------------------------------
# Safety, containment, process-state, and category verification helpers
# ----------------------------------------------------------------------------

# Calls an upstream tri-state or boolean "running / in-use" probe where:
#   rc == 1  -> conclusively idle (returns 0 here)
#   rc == 0  -> running/busy (returns 1 here)
#   rc == 2  -> unknown/fail-closed (returns 1 here)
#   rc >= 128 -> signal (propagates rc)
_cs_probe_is_idle() {
    local fn="$1"
    shift
    declare -F "$fn" > /dev/null 2>&1 || return 0
    local rc=0
    "$fn" "$@" || rc=$?
    if [[ $rc -ge 128 ]]; then
        return "$rc"
    fi
    [[ $rc -eq 1 ]]
}

# Hard denials that are NEVER eligible via clean-selected.sh regardless of ledger.
# Sets _CS_DENY_REASON and returns 0 when denied, returns 1 when not hard-denied.
_CS_DENY_REASON=""
_cs_check_hard_denials() {
    local norm_path="$1"
    _CS_DENY_REASON=""

    case "$norm_path" in
        # Never empty Trash or touch Trash items.
        "$HOME_CLEAN/.Trash" | "$HOME_CLEAN/.Trash"/*)
            _CS_DENY_REASON="protected"
            return 0
            ;;
        # Multi-app shared Group Containers are blocked.
        "$HOME_CLEAN/Library/Group Containers" | "$HOME_CLEAN/Library/Group Containers"/*)
            _CS_DENY_REASON="protected"
            return 0
            ;;
        # Mole's own active logs.
        "$HOME_CLEAN/Library/Logs/mole" | "$HOME_CLEAN/Library/Logs/mole"/*)
            _CS_DENY_REASON="protected"
            return 0
            ;;
        # Root cache/log/DiagnosticReports/container directories themselves (only children may be cleaned).
        "$HOME_CLEAN/Library/Logs" | \
            "$HOME_CLEAN/Library/Logs/DiagnosticReports" | \
            "$HOME_CLEAN/Library/DiagnosticReports" | \
            "$HOME_CLEAN/Library/Caches" | \
            "$HOME_CLEAN/Library/Saved Application State" | \
            "$HOME_CLEAN/Library/Containers")
            _CS_DENY_REASON="protected"
            return 0
            ;;
        # Irreplaceable user data roots.
        "$HOME_CLEAN/Library/Mail" | "$HOME_CLEAN/Library/Mail"/* | \
            "$HOME_CLEAN/Library/Application Support/MobileSync/Backup" | \
            "$HOME_CLEAN/Library/Application Support/MobileSync/Backup"/* | \
            "$HOME_CLEAN/Library/Developer/Xcode/Archives" | \
            "$HOME_CLEAN/Library/Developer/Xcode/Archives"/* | \
            "$HOME_CLEAN/Library/Caches/mbx" | "$HOME_CLEAN/Library/Caches/mbx"/* | \
            "$HOME_CLEAN/Library/Caches/Homebrew/api" | "$HOME_CLEAN/Library/Caches/Homebrew/api"/*)
            _CS_DENY_REASON="protected"
            return 0
            ;;
        # Separate / high-risk non-cache surfaces: Preferences, Recent items, Mail Downloads.
        "$HOME_CLEAN/Library/Preferences" | "$HOME_CLEAN/Library/Preferences"/* | \
            "$HOME_CLEAN/Library/Application Support/com.apple.sharedfilelist" | \
            "$HOME_CLEAN/Library/Application Support/com.apple.sharedfilelist"/* | \
            "$HOME_CLEAN/Library/Mail Downloads" | "$HOME_CLEAN/Library/Mail Downloads"/* | \
            "$HOME_CLEAN/Library/Containers/com.apple.mail/Data/Library/Mail Downloads" | \
            "$HOME_CLEAN/Library/Containers/com.apple.mail/Data/Library/Mail Downloads"/*)
            _CS_DENY_REASON="unsupported"
            return 0
            ;;
        # Never mutate .app bundles or embedded framework versions.
        *.app | *.app/*)
            _CS_DENY_REASON="unsupported"
            return 0
            ;;
        # Version-retention, symlink-pinned, or flock-guarded self-updater payloads.
        "$HOME_CLEAN/Library/Application Support/Autodesk/webdeploy/production"/* | \
            "$HOME_CLEAN/Library/Application Support/JetBrains/Toolbox/apps"/* | \
            "$HOME_CLEAN/Library/Application Support/Microsoft/EdgeUpdater/apps"/* | \
            "$HOME_CLEAN/Library/Application Support/Claude/claude-code"/* | \
            "$HOME_CLEAN/Library/Application Support/Claude/claude-code-vm"/* | \
            "$HOME_CLEAN/.local/share/claude/versions"/* | \
            "$HOME_CLEAN/.local/share/cursor-agent/versions"/* | \
            "$HOME_CLEAN/.copilot/pkg/universal"/* | \
            "$HOME_CLEAN/.agent-browser/browsers"/* | \
            "$HOME_CLEAN/.codex/packages/app-server-daemon/releases"/* | \
            "$HOME_CLEAN/.codex/tmp/sparkle"* | \
            "$HOME_CLEAN/.codex/tmp/marketplace"* | \
            "$HOME_CLEAN/.codex/tmp/runtimes"*)
            _CS_DENY_REASON="unsupported"
            return 0
            ;;
    esac

    # Whole CoreSimulator device directories require `xcrun simctl`, not raw Trash.
    case "$norm_path" in
        "$HOME_CLEAN/Library/Developer/CoreSimulator/Devices/"*)
            local sim_rel="${norm_path#"$HOME_CLEAN/Library/Developer/CoreSimulator/Devices/"}"
            if [[ "$sim_rel" != */* ]]; then
                _CS_DENY_REASON="unsupported"
                return 0
            fi
            ;;
    esac

    return 1
}

# Universal upstream safety gates reused from Mole core.
# Sets _CS_GUARD_REASON on refusal. Returns: 0 allowed, 1 refused, >=128 signal.
_CS_GUARD_REASON=""
_cs_run_universal_guards() {
    local norm_path="$1"
    _CS_GUARD_REASON=""

    if should_protect_path "$norm_path" 2> /dev/null; then
        _CS_GUARD_REASON="protected"
        return 1
    fi
    if is_path_whitelisted "$norm_path" 2> /dev/null; then
        _CS_GUARD_REASON="protected"
        return 1
    fi
    if holds_compiled_model_cache "$norm_path" 2> /dev/null; then
        _CS_GUARD_REASON="protected"
        return 1
    fi

    # Reuse validate_path_for_deletion (live user cache, SQLite, incomplete downloads,
    # endpoint-security/licence darwin caches, critical paths, ancestor links).
    local val_rc=0
    validate_path_for_deletion "$norm_path" 2> /dev/null || val_rc=$?
    if [[ $val_rc -ge 128 ]]; then
        return "$val_rc"
    fi
    if [[ $val_rc -ne 0 ]]; then
        if mole_rc_timeout "$val_rc"; then
            _CS_GUARD_REASON="running"
            return 1
        fi
        case "${_MOLE_VALIDATION_REASON:-protected}" in
            "live user cache" | "active or unknown SQLite database" | "active or unknown download")
                _CS_GUARD_REASON="running"
                ;;
            *)
                _CS_GUARD_REASON="protected"
                ;;
        esac
        return 1
    fi

    # Application Support Chromium/Electron SingletonLock & running-process guard.
    case "$norm_path" in
        "$HOME_CLEAN/Library/Application Support"/*)
            if declare -F app_support_path_held_by_singleton > /dev/null 2>&1 &&
                app_support_path_held_by_singleton "$norm_path"; then
                _CS_GUARD_REASON="running"
                return 1
            fi
            ;;
    esac

    return 0
}

# Check user cache guards (Deno root, relocated Rust homes, shallow UNIX sockets,
# Chromium SingletonLock mirror). Pass $2="user_essentials" to also enforce the
# top-level User essentials exclusions that belong to dedicated sections.
_cs_guard_user_caches_path() {
    local norm_path="$1"
    local scope="${2:-}"
    local is_direct_child=false
    if [[ "${norm_path%/*}" == "$HOME_CLEAN/Library/Caches" ]]; then
        is_direct_child=true
    fi

    if [[ "$is_direct_child" == "true" ]]; then
        if [[ "$scope" == "user_essentials" ]]; then
            case "${norm_path##*/}" in
                Google | mbx | Homebrew | com.ardia.browser | typescript | TypeScript)
                    _CS_GUARD_REASON="protected"
                    return 1
                    ;;
            esac
        else
            case "${norm_path##*/}" in
                mbx | Homebrew)
                    _CS_GUARD_REASON="protected"
                    return 1
                    ;;
            esac
        fi
        if declare -F _user_cache_root_held_by_singleton > /dev/null 2>&1 &&
            _user_cache_root_held_by_singleton "$norm_path"; then
            _CS_GUARD_REASON="running"
            return 1
        fi
    fi

    local guard_rc=0
    local _MOLE_USER_CACHE_SOCKET_BATCH_READY=false
    local _MOLE_USER_CACHE_SOCKET_MATCHES=$'\n'
    _user_cache_delete_guard "$norm_path" || guard_rc=$?
    if [[ $guard_rc -ge 128 ]]; then
        return "$guard_rc"
    fi
    if [[ $guard_rc -ne 0 ]]; then
        if [[ $guard_rc -eq 75 ]]; then
            _CS_GUARD_REASON="protected"
        elif declare -F _user_cache_root_held_by_singleton > /dev/null 2>&1 &&
            _user_cache_root_held_by_singleton "$norm_path"; then
            _CS_GUARD_REASON="running"
        else
            _CS_GUARD_REASON="protected"
        fi
        return 1
    fi

    guard_rc=0
    _user_cache_final_guard "$norm_path" || guard_rc=$?
    if [[ $guard_rc -ge 128 ]]; then
        return "$guard_rc"
    fi
    if [[ $guard_rc -ne 0 ]]; then
        _CS_GUARD_REASON="protected"
        return 1
    fi

    return 0
}

# Check protected Service Worker domains before deleting CacheStorage entries.
_cs_guard_service_worker_cache() {
    local norm_path="$1"
    [[ ${#PROTECTED_SW_DOMAINS[@]} -gt 0 ]] || return 0
    local index_file="$norm_path/index.txt"
    local dom=""
    for dom in "${PROTECTED_SW_DOMAINS[@]}"; do
        case "$norm_path" in
            *"$dom"*)
                _CS_GUARD_REASON="protected"
                return 1
                ;;
        esac
        if [[ -f "$index_file" && ! -L "$index_file" ]] &&
            grep -Fqi "$dom" "$index_file" 2> /dev/null; then
            _CS_GUARD_REASON="protected"
            return 1
        fi
    done
    return 0
}

# Browser-specific running state and safe-leaf verification.
_cs_guard_browser_path() {
    local norm_path="$1"
    local rc=0

    # Ensure Application Support targets are strictly regenerable cache/crash/worker leaves.
    case "$norm_path" in
        "$HOME_CLEAN/Library/Caches"/*)
            _cs_guard_user_caches_path "$norm_path" || return $?
            ;;
        "$HOME_CLEAN/Library/Application Support"/*)
            case "$norm_path" in
                */Cache | */Cache/* | */"Code Cache" | */"Code Cache"/* | \
                    */GPUCache | */GPUCache/* | */DawnCache | */DawnCache/* | \
                    */DawnGraphiteCache | */DawnGraphiteCache/* | \
                    */DawnWebGPUCache | */DawnWebGPUCache/* | \
                    */GrShaderCache | */GrShaderCache/* | \
                    */ShaderCache | */ShaderCache/* | \
                    */"Service Worker/CacheStorage"/* | */"Service Worker/ScriptCache"/* | \
                    */Crashpad/completed/* | */"Crash Reports"/* | \
                    */OptGuideOnDeviceModel/* | */optimization_guide_model_store/* | \
                    */crx_cache/* | */cache2/* | */startupCache/* | */thumbnails/* | \
                    */"Component CRX Cache"/* | */"Media Cache"/*)
                    ;;
                *)
                    _CS_GUARD_REASON="unsupported"
                    return 1
                    ;;
            esac
            ;;
        *)
            _CS_GUARD_REASON="unsupported"
            return 1
            ;;
    esac

    case "$norm_path" in
        */"Service Worker/CacheStorage"/*)
            _cs_guard_service_worker_cache "$norm_path" || return $?
            ;;
    esac

    case "$norm_path" in
        *"/Google/Chrome"* | *"/com.google.Chrome"*)
            _cs_probe_is_idle is_google_chrome_running || rc=$?
            ;;
        *"/Chromium"*)
            _cs_probe_is_idle is_chromium_running || rc=$?
            ;;
        *"/Microsoft Edge"* | *"/com.microsoft.edgemac"*)
            _cs_probe_is_idle is_microsoft_edge_running || rc=$?
            ;;
        *"/BraveSoftware"* | *"/com.brave.Browser"*)
            _cs_probe_is_idle is_brave_browser_running || rc=$?
            ;;
        *"/Arc"* | *"/company.thebrowser.Browser"*)
            _cs_probe_is_idle _arc_process_state || rc=$?
            ;;
        *"/Vivaldi"* | *"/com.vivaldi.Vivaldi"*)
            _cs_probe_is_idle _vivaldi_process_state || rc=$?
            ;;
        *"/Firefox"* | *"/org.mozilla.firefox"*)
            _cs_probe_is_idle _firefox_process_state || rc=$?
            ;;
        *"/QQBrowser"* | *"/com.tencent.QQBrowser"*)
            _cs_probe_is_idle _qqbrowser_process_state || rc=$?
            ;;
        *"/BrowserOS"* | *"/com.browseros."*)
            _cs_probe_is_idle _browseros_process_state || rc=$?
            ;;
        *"/Ardia"* | *"/com.ardia.browser"*)
            _cs_probe_is_idle _ardia_cache_owner_state || rc=$?
            ;;
        *"/Dia"* | *"/company.thebrowser.dia"*)
            _cs_probe_is_idle mole_pgrep_any -x "Dia" || rc=$?
            ;;
        *"/Safari"* | *"/com.apple.Safari"*)
            _cs_probe_is_idle mole_pgrep_any -x "Safari" || rc=$?
            ;;
        *"/Zen"* | *"/app.zen-browser.zen"*)
            _cs_probe_is_idle mole_pgrep_any -x "zen" || rc=$?
            ;;
        *"/Helium"* | *"/net.imput.helium"*)
            _cs_probe_is_idle mole_pgrep_any -x "Helium" || rc=$?
            ;;
        *"/Opera"* | *"/com.operasoftware."*)
            _cs_probe_is_idle mole_pgrep_any -x "Opera" || rc=$?
            ;;
        *"/Orion"* | *"/com.kagi.kagimacOS"*)
            _cs_probe_is_idle mole_pgrep_any -x "Orion" || rc=$?
            ;;
        *"/Comet"* | *"/ai.perplexity.comet"*)
            _cs_probe_is_idle mole_pgrep_any -x "Comet" || rc=$?
            ;;
        *"/ChatGPT Atlas"* | *"/com.openai.atlas"*)
            _cs_probe_is_idle mole_pgrep_any -x "ChatGPT Atlas" || rc=$?
            ;;
    esac

    if [[ $rc -ge 128 ]]; then
        return "$rc"
    fi
    if [[ $rc -ne 0 ]]; then
        _CS_GUARD_REASON="running"
        return 1
    fi
    return 0
}

# Container-specific protection & running state guards.
_cs_guard_container_path() {
    local norm_path="$1"
    local rel="${norm_path#"$HOME_CLEAN/Library/Containers/"}"
    local bundle="${rel%%/*}"
    local rc=0

    # Refuse top-level container folder itself (only Data/ caches/logs/tmp leaves).
    case "$rel" in
        */Data/Library/Caches/* | */Data/tmp/* | */Data/Library/Logs/* | \
            */Data/Documents/Logs/* | */Data/Library/Application\ Support/*/Cache* | \
            */Data/Library/Application\ Support/*/Code\ Cache* | \
            */Data/Library/Application\ Support/*/GPUCache* | \
            */Data/Library/Application\ Support/*/Dawn*Cache* | \
            */Data/Library/Application\ Support/*/logs/* | \
            */Data/Library/Application\ Support/*/Logs/* | \
            */Data/Library/Application\ Support/*/Crashpad/completed/* | \
            */Data/Library/Application\ Support/*/tmp/* | \
            */Data/Library/Application\ Support/com.apple.wallpaper/*)
            ;;
        *)
            _CS_GUARD_REASON="unsupported"
            return 1
            ;;
    esac

    if declare -F is_critical_system_component > /dev/null 2>&1 &&
        is_critical_system_component "$bundle"; then
        _CS_GUARD_REASON="protected"
        return 1
    fi

    case "$bundle" in
        com.tencent.xinWeChat)
            _cs_probe_is_idle wechat_running || rc=$?
            ;;
        com.tencent.WeWorkMac)
            _cs_probe_is_idle wecom_running || rc=$?
            ;;
        com.electron.lark* | com.bytedance.feishu* | *feishu* | *lark*)
            _cs_probe_is_idle feishu_or_lark_running || rc=$?
            ;;
        cn.futu.Niuniu* | *futu*)
            _cs_probe_is_idle futu_running || rc=$?
            ;;
        com.utmapp.UTM)
            _cs_probe_is_idle _utm_process_state || rc=$?
            ;;
        com.baidu.netdisk* | com.baidu.Netdisk*)
            _cs_probe_is_idle _baidu_netdisk_code_cache_process_state || rc=$?
            ;;
        com.apple.mail)
            _cs_probe_is_idle _mail_process_state || rc=$?
            ;;
        com.microsoft.Word)
            _cs_probe_is_idle mole_pgrep_any -x "Microsoft Word" || rc=$?
            ;;
        com.microsoft.Excel)
            _cs_probe_is_idle mole_pgrep_any -x "Microsoft Excel" || rc=$?
            ;;
        com.microsoft.Powerpoint)
            _cs_probe_is_idle mole_pgrep_any -x "Microsoft PowerPoint" || rc=$?
            ;;
        com.microsoft.Outlook)
            _cs_probe_is_idle mole_pgrep_any -x "Microsoft Outlook" || rc=$?
            ;;
        com.kingsoft.wpsoffice*)
            _cs_probe_is_idle mole_pgrep_any -x "wpsoffice" || rc=$?
            ;;
    esac

    if [[ $rc -ge 128 ]]; then
        return "$rc"
    fi
    if [[ $rc -ne 0 ]]; then
        _CS_GUARD_REASON="running"
        return 1
    fi
    return 0
}

# Cloud & Office running-state guards.
_cs_guard_cloud_office_path() {
    local norm_path="$1"
    local rc=0

    case "$norm_path" in
        "$HOME_CLEAN/Library/Containers/"*)
            _cs_guard_container_path "$norm_path" || return $?
            ;;
        "$HOME_CLEAN/Library/Caches/"* | "$HOME_CLEAN/Library/Logs/"* | \
            "$HOME_CLEAN/Library/Application Support/"* | "$HOME_CLEAN/.dropbox"*)
            ;;
        *)
            _CS_GUARD_REASON="unsupported"
            return 1
            ;;
    esac

    case "$norm_path" in
        *Dropbox* | *dropbox*)
            _cs_probe_is_idle _dropbox_process_state || rc=$?
            ;;
        *"Google/Drive"* | *com.google.drivefs*)
            _cs_probe_is_idle _google_drive_process_state || rc=$?
            ;;
        *OneDrive* | *com.microsoft.OneDrive*)
            _cs_probe_is_idle _onedrive_process_state || rc=$?
            ;;
        *BaiduNetdisk* | *com.baidu.netdisk* | *com.baidu.Netdisk*)
            _cs_probe_is_idle _baidu_netdisk_code_cache_process_state || rc=$?
            ;;
        *com.apple.mail*)
            _cs_probe_is_idle _mail_process_state || rc=$?
            ;;
        *Thunderbird* | *org.mozilla.thunderbird*)
            _cs_probe_is_idle mole_pgrep_any -x "thunderbird" || rc=$?
            ;;
        *wpsoffice* | *kingsoft*)
            _cs_probe_is_idle mole_pgrep_any -x "wpsoffice" || rc=$?
            ;;
        *"Microsoft Word"* | *com.microsoft.Word*)
            _cs_probe_is_idle mole_pgrep_any -x "Microsoft Word" || rc=$?
            ;;
        *"Microsoft Excel"* | *com.microsoft.Excel*)
            _cs_probe_is_idle mole_pgrep_any -x "Microsoft Excel" || rc=$?
            ;;
        *"Microsoft PowerPoint"* | *com.microsoft.Powerpoint*)
            _cs_probe_is_idle mole_pgrep_any -x "Microsoft PowerPoint" || rc=$?
            ;;
        *"Microsoft Outlook"* | *com.microsoft.Outlook*)
            _cs_probe_is_idle mole_pgrep_any -x "Microsoft Outlook" || rc=$?
            ;;
    esac

    if [[ $rc -ge 128 ]]; then
        return "$rc"
    fi
    if [[ $rc -ne 0 ]]; then
        _CS_GUARD_REASON="running"
        return 1
    fi
    return 0
}

# Developer tools guards: project caches (Git/nested-repo), Xcode/Simulator,
# Homebrew downloads & service logs, Clang/Instruments, toolchains, editors, obsolete extensions.
_cs_guard_developer_path() {
    local norm_path="$1"
    local rc=0

    # Non-$HOME user-owned Developer roots.
    if [[ -n "$BREW_LOG_ROOT" && "$norm_path" == "$BREW_LOG_ROOT"/* ]]; then
        _BREW_SERVICE_LOG_ROOT="$BREW_LOG_ROOT"
        _BREW_SERVICE_LOG_UID="$(id -u)"
        if ! declare -F brew_service_log_is_eligible > /dev/null 2>&1 ||
            ! brew_service_log_is_eligible "$norm_path"; then
            _CS_GUARD_REASON="unsupported"
            return 1
        fi
        local open_rc=0
        _mole_paths_have_open_handle "$norm_path" || open_rc=$?
        if [[ $open_rc -ge 128 ]]; then
            return "$open_rc"
        fi
        if [[ $open_rc -ne 1 ]]; then
            _CS_GUARD_REASON="running"
            return 1
        fi
        return 0
    fi

    if [[ ( -n "$DARWIN_CACHE_ROOT" && "$norm_path" == "$DARWIN_CACHE_ROOT"/* ) ||
        ( -n "$DARWIN_CACHE_PHYSICAL" && "$norm_path" == "$DARWIN_CACHE_PHYSICAL"/* ) ]]; then
        case "$norm_path" in
            "$DARWIN_CACHE_ROOT/clang"/* | "$DARWIN_CACHE_ROOT/org.llvm.clang"* | \
                "$DARWIN_CACHE_PHYSICAL/clang"/* | "$DARWIN_CACHE_PHYSICAL/org.llvm.clang"*)
                _cs_probe_is_idle clang_module_cache_process_state || rc=$?
                if [[ $rc -ge 128 ]]; then return "$rc"; fi
                if [[ $rc -ne 0 ]]; then
                    _CS_GUARD_REASON="running"
                    return 1
                fi
                return 0
                ;;
            *)
                _CS_GUARD_REASON="unsupported"
                return 1
                ;;
        esac
    fi

    if [[ ( ( -n "$DARWIN_TEMP_ROOT" && "$norm_path" == "$DARWIN_TEMP_ROOT"/* ) ||
        ( -n "$DARWIN_TEMP_PHYSICAL" && "$norm_path" == "$DARWIN_TEMP_PHYSICAL"/* ) ) &&
        "$norm_path" != "$HOME_CLEAN"/* && "$norm_path" != "$HOME_PHYSICAL"/* ]]; then
        case "$norm_path" in
            "$DARWIN_TEMP_ROOT"/instruments*.ktrace | "$DARWIN_TEMP_PHYSICAL"/instruments*.ktrace)
                _cs_probe_is_idle _instruments_running || rc=$?
                if [[ $rc -ge 128 ]]; then return "$rc"; fi
                if [[ $rc -ne 0 ]]; then
                    _CS_GUARD_REASON="running"
                    return 1
                fi
                return 0
                ;;
            *)
                _CS_GUARD_REASON="unsupported"
                return 1
                ;;
        esac
    fi

    # Everything else in Developer tools must be under $HOME.
    if [[ "$norm_path" != "$HOME_CLEAN"/* && "$norm_path" != "$HOME_PHYSICAL"/* ]]; then
        _CS_GUARD_REASON="unsupported"
        return 1
    fi

    # Project caches (.next/cache/*, __pycache__, .dart_tool, Flutter sibling build).
    case "$norm_path" in
        */.next/cache/* | */__pycache__ | */.dart_tool)
            local pguard_rc=0
            _project_cache_final_guard "$norm_path" || pguard_rc=$?
            if [[ $pguard_rc -ge 128 ]]; then return "$pguard_rc"; fi
            if [[ $pguard_rc -ne 0 ]]; then
                _CS_GUARD_REASON="protected"
                return 1
            fi
            return 0
            ;;
        */build)
            local sibling_dart="${norm_path%/*}/.dart_tool"
            if [[ -d "$sibling_dart" && ! -L "$sibling_dart" ]]; then
                local dguard_rc=0
                _project_cache_final_guard "$sibling_dart" || dguard_rc=$?
                if [[ $dguard_rc -ge 128 ]]; then return "$dguard_rc"; fi
                if [[ $dguard_rc -ne 0 ]]; then
                    _CS_GUARD_REASON="protected"
                    return 1
                fi
                local bguard_rc=0
                _project_cache_final_guard "$norm_path" || bguard_rc=$?
                if [[ $bguard_rc -ge 128 ]]; then return "$bguard_rc"; fi
                if [[ $bguard_rc -ne 0 ]]; then
                    _CS_GUARD_REASON="protected"
                    return 1
                fi
                return 0
            fi
            ;;
    esac

    # Obsolete editor extensions: verify still listed in sibling .obsolete manifest.
    case "$norm_path" in
        "$HOME_CLEAN"/.vscode/extensions/* | \
            "$HOME_CLEAN"/.vscode-insiders/extensions/* | \
            "$HOME_CLEAN"/.cursor/extensions/* | \
            "$HOME_CLEAN"/.windsurf/extensions/* | \
            "$HOME_CLEAN"/.antigravity/extensions/* | \
            "$HOME_CLEAN"/.kiro/extensions/* | \
            "$HOME_CLEAN"/.trae/extensions/* | \
            "$HOME_CLEAN"/.positron/extensions/* | \
            "$HOME_CLEAN"/.codebuddy/extensions/*)
            local ext_parent="${norm_path%/*}"
            local ext_name="${norm_path##*/}"
            local obsolete_file="$ext_parent/.obsolete"
            if [[ ! -f "$obsolete_file" || -L "$obsolete_file" ]]; then
                _CS_GUARD_REASON="changed"
                return 1
            fi
            if declare -F _mole_obsolete_extension_keys > /dev/null 2>&1; then
                local obs_keys="" obs_rc=0
                obs_keys="$(_mole_obsolete_extension_keys "$obsolete_file" 2> /dev/null)" || obs_rc=$?
                if [[ $obs_rc -ge 128 ]]; then return "$obs_rc"; fi
                if [[ $obs_rc -ne 0 || $'\n'"$obs_keys"$'\n' != *$'\n'"$ext_name"$'\n'* ]]; then
                    _CS_GUARD_REASON="changed"
                    return 1
                fi
            else
                _CS_GUARD_REASON="unsupported"
                return 1
            fi
            ;;
    esac

    # Xcode & CoreSimulator guards.
    case "$norm_path" in
        "$HOME_CLEAN/Library/Developer/Xcode/DerivedData"/* | \
            "$HOME_CLEAN/Library/Developer/Xcode/Products"/* | \
            "$HOME_CLEAN/Library/Developer/Xcode/UserData/IB Support"/* | \
            "$HOME_CLEAN/Library/Developer/Xcode/"*"DeviceSupport"/* | \
            "$HOME_CLEAN/Library/Caches/com.apple.dt.Xcode"*)
            _cs_probe_is_idle _xcode_cleanup_process_state || rc=$?
            if [[ $rc -ge 128 ]]; then return "$rc"; fi
            if [[ $rc -ne 0 ]]; then
                _CS_GUARD_REASON="running"
                return 1
            fi
            if [[ "$norm_path" == "$HOME_CLEAN/Library/Developer/Xcode/"*"DeviceSupport"/* ]]; then
                rc=0
                _cs_probe_is_idle _xcode_xctest_devices_process_running || rc=$?
                if [[ $rc -ge 128 ]]; then return "$rc"; fi
                if [[ $rc -ne 0 ]]; then
                    _CS_GUARD_REASON="running"
                    return 1
                fi
            fi
            if [[ "$norm_path" == "$HOME_CLEAN/Library/Caches"/* ]]; then
                _cs_guard_user_caches_path "$norm_path" || return $?
            fi
            return 0
            ;;
        "$HOME_CLEAN/Library/Developer/XCTestDevices"/*)
            _cs_probe_is_idle _xcode_xctest_devices_process_running || rc=$?
            if [[ $rc -ge 128 ]]; then return "$rc"; fi
            if [[ $rc -ne 0 ]]; then
                _CS_GUARD_REASON="running"
                return 1
            fi
            return 0
            ;;
        "$HOME_CLEAN/Library/Developer/CoreSimulator/Devices"/*/data/*)
            _cs_probe_is_idle _simulator_cleanup_process_state || rc=$?
            if [[ $rc -ge 128 ]]; then return "$rc"; fi
            if [[ $rc -ne 0 ]]; then
                _CS_GUARD_REASON="running"
                return 1
            fi
            # Device tmp children vs shut-down device leaves.
            case "$norm_path" in
                "$HOME_CLEAN/Library/Developer/CoreSimulator/Devices"/*/data/tmp/*)
                    return 0
                    ;;
                *)
                    local leaf_rc=0
                    _simulator_device_leaf_is_eligible "$norm_path" || leaf_rc=$?
                    if [[ $leaf_rc -ge 128 ]]; then return "$leaf_rc"; fi
                    if [[ $leaf_rc -ne 0 ]]; then
                        _CS_GUARD_REASON="running"
                        return 1
                    fi
                    return 0
                    ;;
            esac
            ;;
        "$HOME_CLEAN/Library/Developer/CoreSimulator/Caches"/* | \
            "$HOME_CLEAN/Library/Developer/CoreSimulator/Profiles/Runtimes"/*/Caches/* | \
            "$HOME_CLEAN/Library/Logs/CoreSimulator"/*)
            _cs_probe_is_idle _simulator_cleanup_process_state || rc=$?
            if [[ $rc -ge 128 ]]; then return "$rc"; fi
            if [[ $rc -ne 0 ]]; then
                _CS_GUARD_REASON="running"
                return 1
            fi
            return 0
            ;;
    esac

    # Toolchain & IDE running-state guards.
    case "$norm_path" in
        "$HOME_CLEAN/.cache/uv"* | "$HOME_CLEAN/Library/Caches/uv"*)
            _cs_probe_is_idle uv_process_state || rc=$?
            ;;
        "$HOME_CLEAN/.bun/install/cache"*)
            _cs_probe_is_idle bun_process_state || rc=$?
            ;;
        "$HOME_CLEAN/Library/Caches/typescript"* | "$HOME_CLEAN/Library/Caches/TypeScript"*)
            _cs_probe_is_idle typescript_cache_process_state || rc=$?
            ;;
        "$HOME_CLEAN/.gradle/caches"/*)
            _cs_probe_is_idle gradle_daemon_running || rc=$?
            ;;
        "$HOME_CLEAN/.cargo"/* | "$HOME_CLEAN/Library/Caches/sccache"*)
            _cs_probe_is_idle rust_build_process_state || rc=$?
            ;;
        "$HOME_CLEAN/.rustup/downloads"/* | "$HOME_CLEAN/.rustup/tmp"/*)
            _cs_probe_is_idle rustup_process_state || rc=$?
            ;;
        "$HOME_CLEAN/.dartServer"* | "$HOME_CLEAN/Library/Caches/com.google.dart"*)
            _cs_probe_is_idle dart_analysis_process_state || rc=$?
            ;;
        "$HOME_CLEAN/.nuget"/* | "$HOME_CLEAN/.local/share/NuGet"/*)
            _cs_probe_is_idle nuget_process_state || rc=$?
            ;;
        "$HOME_CLEAN/Library/Arduino15"/* | "$HOME_CLEAN/Library/Caches/arduino"*)
            _cs_probe_is_idle arduino_process_state || rc=$?
            ;;
        "$HOME_CLEAN/Library/Application Support/pyinstaller"*)
            _cs_probe_is_idle pyinstaller_build_process_state || rc=$?
            ;;
        "$HOME_CLEAN/Library/Application Support/Postman"/*)
            _cs_probe_is_idle postman_desktop_process_state || rc=$?
            ;;
        "$HOME_CLEAN/.codex"/*)
            _cs_probe_is_idle codex_desktop_process_state || rc=$?
            if [[ $rc -eq 0 ]]; then
                _cs_probe_is_idle codex_runtime_process_state || rc=$?
            fi
            ;;
        "$HOME_CLEAN/.gemini"/* | "$HOME_CLEAN/.antigravity"/* | \
            "$HOME_CLEAN/Library/Application Support/Antigravity"/* | \
            "$HOME_CLEAN/Library/Caches/com.google.antigravity"*)
            _cs_probe_is_idle antigravity_or_gemini_running || rc=$?
            ;;
        *t3code* | *T3Code*)
            _cs_probe_is_idle t3code_desktop_process_state || rc=$?
            ;;
        *chrome-devtools-mcp*)
            _cs_probe_is_idle chrome_devtools_mcp_running || rc=$?
            ;;
        *playwright-mcp* | *ms-playwright*)
            _cs_probe_is_idle _playwright_mcp_profile_state || rc=$?
            ;;
        *CodeBuddy* | "$HOME_CLEAN/.codebuddy"/*)
            _cs_probe_is_idle _codebuddy_shared_cache_running || rc=$?
            ;;
        "$HOME_CLEAN/.vscode"/* | "$HOME_CLEAN/Library/Application Support/Code"/*)
            _cs_probe_is_idle mole_pgrep_any -x "Code" -x "Code Helper" || rc=$?
            ;;
        "$HOME_CLEAN/.cursor"/* | "$HOME_CLEAN/Library/Application Support/Cursor"/*)
            _cs_probe_is_idle mole_pgrep_any -x "Cursor" -x "Cursor Helper" || rc=$?
            ;;
        "$HOME_CLEAN/Library/Logs/Zed"/* | "$HOME_CLEAN/Library/Caches/dev.zed.Zed"*)
            _cs_probe_is_idle mole_pgrep_any -x "zed" -x "Zed" || rc=$?
            ;;
        "$HOME_CLEAN/Library/Logs/Claude"/* | "$HOME_CLEAN/Library/Application Support/Claude"/*)
            _cs_probe_is_idle mole_pgrep_any -x "Claude" || rc=$?
            ;;
    esac

    if [[ $rc -ge 128 ]]; then
        return "$rc"
    fi
    if [[ $rc -ne 0 ]]; then
        _CS_GUARD_REASON="running"
        return 1
    fi

    # If path sits under ~/Library/Caches, also enforce user cache guards (excluding Homebrew/downloads).
    case "$norm_path" in
        "$HOME_CLEAN/Library/Caches/Homebrew/downloads"/*)
            ;;
        "$HOME_CLEAN/Library/Caches"/*)
            _cs_guard_user_caches_path "$norm_path" || return $?
            ;;
    esac

    return 0
}

# Apps & utilities / Virtualization / Application Support guards.
_cs_guard_gui_apps_path() {
    local norm_path="$1"
    local rc=0

    case "$norm_path" in
        "$HOME_CLEAN/Library/Containers/"*)
            _cs_guard_container_path "$norm_path" || return $?
            return 0
            ;;
        "$HOME_CLEAN/Library/Caches/"*)
            _cs_guard_user_caches_path "$norm_path" || return $?
            ;;
        "$HOME_CLEAN/Library/Logs/"* | "$HOME_CLEAN/Library/Application Support/"* | \
            "$HOME_CLEAN/Library/VirtualBox/"* | "$HOME_CLEAN/.lima/_cache/"* | \
            "$HOME_CLEAN/.vagrant.d/tmp/"* | "$HOME_CLEAN/.cache/"* | \
            "$HOME_CLEAN/Movies/JianyingPro/"* | "$HOME_CLEAN/Movies/CapCut/"*)
            ;;
        *)
            _CS_GUARD_REASON="unsupported"
            return 1
            ;;
    esac

    case "$norm_path" in
        *"/Adobe/"* | *"/com.adobe."*)
            _cs_probe_is_idle _adobe_app_running || rc=$?
            if [[ $rc -eq 0 ]]; then
                _cs_probe_is_idle _adobe_media_cache_running || rc=$?
            fi
            ;;
        *JianyingPro* | *CapCut*)
            _cs_probe_is_idle jianying_pro_is_running || rc=$?
            ;;
        *Autodesk* | *com.autodesk.*)
            _cs_probe_is_idle autodesk_cache_process_state || rc=$?
            ;;
        *WeChat* | *com.tencent.xinWeChat*)
            _cs_probe_is_idle wechat_running || rc=$?
            ;;
        *WeWork* | *WeCom*)
            _cs_probe_is_idle wecom_running || rc=$?
            ;;
        *LarkShell* | *LarkInternational* | *Feishu* | *Lark*)
            _cs_probe_is_idle feishu_or_lark_running || rc=$?
            ;;
        *Futu* | *Niuniu*)
            _cs_probe_is_idle futu_running || rc=$?
            ;;
        *NeatDownloadManager*)
            _cs_probe_is_idle mole_pgrep_any -x "NeatDownloadManager" || rc=$?
            ;;
        *VirtualBox*)
            _cs_probe_is_idle mole_pgrep_any -x "VirtualBox" -x "VirtualBoxVM" -x "VBoxHeadless" || rc=$?
            ;;
        *UTM* | *com.utmapp.UTM*)
            _cs_probe_is_idle _utm_process_state || rc=$?
            ;;
        *Discord*)
            _cs_probe_is_idle mole_pgrep_any -x "Discord" || rc=$?
            ;;
        *Slack*)
            _cs_probe_is_idle mole_pgrep_any -x "Slack" || rc=$?
            ;;
        *Notion*)
            _cs_probe_is_idle mole_pgrep_any -x "Notion" || rc=$?
            ;;
        *Obsidian*)
            _cs_probe_is_idle mole_pgrep_any -x "Obsidian" || rc=$?
            ;;
        *Figma*)
            _cs_probe_is_idle mole_pgrep_any -x "Figma" || rc=$?
            ;;
        *Spotify*)
            _cs_probe_is_idle mole_pgrep_any -x "Spotify" || rc=$?
            ;;
    esac

    if [[ $rc -ge 128 ]]; then
        return "$rc"
    fi
    if [[ $rc -ne 0 ]]; then
        _CS_GUARD_REASON="running"
        return 1
    fi

    # Update downloader leftovers: regular files only.
    case "$norm_path" in
        */LarkShell/update/update_downloading/* | \
            */LarkInternational/update/update_downloading/* | \
            */EgoUpdater/crx_cache/* | \
            */TabbitUpdater/crx_cache/*)
            if [[ ! -f "$norm_path" ]]; then
                _CS_GUARD_REASON="unsupported"
                return 1
            fi
            ;;
    esac

    return 0
}

# Master section + category eligibility verifier.
# Sets _CS_GUARD_REASON on refusal. Returns: 0 allowed, 1 refused, >=128 signal.
_cs_verify_category_and_guards() {
    local norm_path="$1"
    local section="$2"
    _CS_GUARD_REASON=""

    if _cs_check_hard_denials "$norm_path"; then
        _CS_GUARD_REASON="$_CS_DENY_REASON"
        return 1
    fi

    # Mode boundary: `user` mode ONLY allows User essentials.
    if [[ "$MODE" == "user" && "$section" != "User essentials" ]]; then
        _CS_GUARD_REASON="unsupported"
        return 1
    fi

    local uni_rc=0
    _cs_run_universal_guards "$norm_path" || uni_rc=$?
    if [[ $uni_rc -ne 0 ]]; then
        return "$uni_rc"
    fi

    # Verify Logs / DiagnosticReports root & parent identity snapshots for any log/report path.
    if ! _cs_verify_log_root_identity "$norm_path"; then
        return 1
    fi

    case "$section" in
        "User essentials")
            case "$norm_path" in
                "$HOME_CLEAN/Library/Caches"/*)
                    _cs_guard_user_caches_path "$norm_path" "user_essentials" || return $?
                    ;;
                "$HOME_CLEAN/Library/Logs"/*)
                    # DiagnosticReports root & Logs/mole already hard-denied above.
                    ;;
                "$HOME_CLEAN/Library/Saved Application State"/* | \
                    "$HOME_CLEAN/Library/IdentityCaches"/* | \
                    "$HOME_CLEAN/Library/Application Support/AddressBook/Sources"/*/Photos.cache | \
                    "$HOME_CLEAN/Library/Messages/StickerCache"/* | \
                    "$HOME_CLEAN/Library/Messages/Caches/Previews/Attachments"/* | \
                    "$HOME_CLEAN/Library/Messages/Caches/Previews/StickerCache"/*)
                    ;;
                "$HOME_CLEAN/Library/Application Support/CrashReporter"/*)
                    if [[ ! -f "$norm_path" ]]; then
                        _CS_GUARD_REASON="unsupported"
                        return 1
                    fi
                    ;;
                "$HOME_CLEAN/Downloads"/*.download | \
                    "$HOME_CLEAN/Downloads"/*.crdownload | \
                    "$HOME_CLEAN/Downloads"/*.part)
                    local dl_rc=0
                    _incomplete_download_delete_guard_allows "$norm_path" || dl_rc=$?
                    if [[ $dl_rc -ge 128 ]]; then return "$dl_rc"; fi
                    if [[ $dl_rc -eq 2 ]]; then
                        _CS_GUARD_REASON="changed"
                        return 1
                    elif [[ $dl_rc -ne 0 ]]; then
                        _CS_GUARD_REASON="running"
                        return 1
                    fi
                    ;;
                "$HOME_CLEAN"/*/.DS_Store | "$HOME_CLEAN/.DS_Store")
                    if [[ "$MODE" != "full" ]]; then
                        _CS_GUARD_REASON="unsupported"
                        return 1
                    fi
                    if [[ "${PROTECT_FINDER_METADATA:-false}" == "true" || "${PROTECT_DS_STORE:-false}" == "true" ]]; then
                        _CS_GUARD_REASON="protected"
                        return 1
                    fi
                    if [[ ! -f "$norm_path" ]]; then
                        _CS_GUARD_REASON="unsupported"
                        return 1
                    fi
                    ;;
                *)
                    _CS_GUARD_REASON="unsupported"
                    return 1
                    ;;
            esac
            ;;

        "App caches")
            case "$norm_path" in
                "$HOME_CLEAN/Library/Containers/"*)
                    _cs_guard_container_path "$norm_path" || return $?
                    ;;
                "$HOME_CLEAN/Library/Caches/"*)
                    _cs_guard_user_caches_path "$norm_path" || return $?
                    ;;
                "$HOME_CLEAN/Library/DiagnosticReports/"* | \
                    "$HOME_CLEAN/Library/Saved Application State/"* | \
                    "$HOME_CLEAN/Library/Logs/"*)
                    ;;
                *)
                    _CS_GUARD_REASON="unsupported"
                    return 1
                    ;;
            esac
            ;;

        "Browsers")
            _cs_guard_browser_path "$norm_path" || return $?
            ;;

        "Cloud & Office")
            _cs_guard_cloud_office_path "$norm_path" || return $?
            ;;

        "Developer tools")
            _cs_guard_developer_path "$norm_path" || return $?
            ;;

        "Apps & utilities" | "Virtualization")
            _cs_guard_gui_apps_path "$norm_path" || return $?
            ;;

        "Application Support")
            case "$norm_path" in
                "$HOME_CLEAN/Library/Application Support"/*)
                    _cs_guard_gui_apps_path "$norm_path" || return $?
                    # Active log files must not have an open handle.
                    if [[ -f "$norm_path" ]]; then
                        local log_open_rc=0
                        _mole_paths_have_open_handle "$norm_path" || log_open_rc=$?
                        if [[ $log_open_rc -ge 128 ]]; then return "$log_open_rc"; fi
                        if [[ $log_open_rc -ne 1 ]]; then
                            _CS_GUARD_REASON="running"
                            return 1
                        fi
                    fi
                    ;;
                *)
                    _CS_GUARD_REASON="unsupported"
                    return 1
                    ;;
            esac
            ;;

        "Apple Silicon updates")
            case "$norm_path" in
                "$HOME_CLEAN/Library/Caches/com.apple.rosetta.update" | \
                    "$HOME_CLEAN/Library/Caches/com.apple.rosetta.update"/* | \
                    "$HOME_CLEAN/Library/Caches/com.apple.amp.mediasevicesd" | \
                    "$HOME_CLEAN/Library/Caches/com.apple.amp.mediasevicesd"/*)
                    _cs_guard_user_caches_path "$norm_path" || return $?
                    ;;
                *)
                    _CS_GUARD_REASON="unsupported"
                    return 1
                    ;;
            esac
            ;;

        "Device backups & firmware")
            case "$norm_path" in
                "$HOME_CLEAN/Library/iTunes/"*" Software Updates/"*.ipsw)
                    if [[ ! -f "$norm_path" ]]; then
                        _CS_GUARD_REASON="unsupported"
                        return 1
                    fi
                    local ipsw_open_rc=0
                    _mole_paths_have_open_handle "$norm_path" || ipsw_open_rc=$?
                    if [[ $ipsw_open_rc -ge 128 ]]; then return "$ipsw_open_rc"; fi
                    if [[ $ipsw_open_rc -ne 1 ]]; then
                        _CS_GUARD_REASON="running"
                        return 1
                    fi
                    ;;
                *)
                    _CS_GUARD_REASON="unsupported"
                    return 1
                    ;;
            esac
            ;;

        # Explicitly excluded high-risk / privileged / hint-only sections:
        # System, App leftovers (orphaned app data / container stubs / system services),
        # Time Machine, Large files, Project artifacts, External volume, or unknown.
        *)
            _CS_GUARD_REASON="unsupported"
            return 1
            ;;
    esac

    return 0
}

# Classify why a requested path was absent from the fresh preview ledger.
_cs_classify_absent_from_ledger() {
    local norm_path="$1"
    local req_stamp="$2"
    local live_stamp="$3"

    if _cs_check_hard_denials "$norm_path"; then
        _CS_GUARD_REASON="$_CS_DENY_REASON"
        return 0
    fi
    if should_protect_path "$norm_path" 2> /dev/null ||
        is_path_whitelisted "$norm_path" 2> /dev/null ||
        holds_compiled_model_cache "$norm_path" 2> /dev/null; then
        _CS_GUARD_REASON="protected"
        return 0
    fi
    local live_rc=0
    _mole_should_refuse_live_user_cache_path "$norm_path" || live_rc=$?
    if [[ $live_rc -ge 128 ]]; then
        return "$live_rc"
    fi
    if [[ $live_rc -eq 0 || $live_rc -eq 2 ]]; then
        _CS_GUARD_REASON="running"
        return 0
    fi
    case "$norm_path" in
        "$HOME_CLEAN/Library/Application Support"/*)
            if declare -F app_support_path_held_by_singleton > /dev/null 2>&1 &&
                app_support_path_held_by_singleton "$norm_path"; then
                _CS_GUARD_REASON="running"
                return 0
            fi
            ;;
    esac
    if [[ -n "$live_stamp" && "$live_stamp" != "$req_stamp" ]]; then
        _CS_GUARD_REASON="changed"
        return 0
    fi
    _CS_GUARD_REASON="unsupported"
    return 0
}

# Check whether any fresh-ledger descendant of `parent_norm` was NOT selected.
_cs_has_unselected_ledger_child() {
    local parent_norm="$1"
    local k=0
    local total=${#ledger_norm_paths[@]}
    local child_norm=""
    while [[ $k -lt $total ]]; do
        child_norm="${ledger_norm_paths[$k]}"
        case "$child_norm" in
            "$parent_norm"/*)
                if ! _cs_is_requested_norm_path "$child_norm"; then
                    return 0
                fi
                ;;
        esac
        k=$((k + 1))
    done
    return 1
}

# Before trashing a directory `parent_norm` as a whole, ensure every selected
# fresh-ledger descendant under it also passes identity, containment, and guards.
# Sets _CS_CHILD_BLOCK_REASON and returns 1 if any selected descendant is blocked.
_CS_CHILD_BLOCK_REASON=""
_cs_verify_selected_ledger_children() {
    local parent_norm="$1"
    _CS_CHILD_BLOCK_REASON=""
    local k=0
    local total=${#ledger_norm_paths[@]}
    local child_norm=""
    while [[ $k -lt $total ]]; do
        child_norm="${ledger_norm_paths[$k]}"
        case "$child_norm" in
            "$parent_norm"/*)
                if ! _cs_find_request_index_by_norm "$child_norm"; then
                    _CS_CHILD_BLOCK_REASON="unselected_child"
                    return 1
                fi
                local ci="$_CS_FOUND_REQ_IDX"
                local c_stamp="${req_stamps[$ci]}"
                local c_key="${ledger_keys[$k]}"
                local c_sec="${ledger_sections[$k]}"

                if [[ ! -e "$child_norm" && ! -L "$child_norm" ]]; then
                    _CS_CHILD_BLOCK_REASON="changed"
                    return 1
                fi
                if [[ -L "$child_norm" ]]; then
                    _CS_CHILD_BLOCK_REASON="protected"
                    return 1
                fi
                if [[ ! -f "$child_norm" && ! -d "$child_norm" ]]; then
                    _CS_CHILD_BLOCK_REASON="unsupported"
                    return 1
                fi
                local contain_rc=0
                _cs_verify_physical_containment "$child_norm" || contain_rc=$?
                if [[ $contain_rc -eq 1 ]]; then
                    _CS_CHILD_BLOCK_REASON="protected"
                    return 1
                elif [[ $contain_rc -ne 0 ]]; then
                    _CS_CHILD_BLOCK_REASON="unsupported"
                    return 1
                fi
                if [[ ! -O "$child_norm" || ! -w "${child_norm%/*}" ]]; then
                    _CS_CHILD_BLOCK_REASON="permission"
                    return 1
                fi
                if [[ "$c_key" != inode:* ]]; then
                    _CS_CHILD_BLOCK_REASON="unsupported"
                    return 1
                fi
                if [[ "$c_key" != "inode:${c_stamp%:*}" ]]; then
                    _CS_CHILD_BLOCK_REASON="changed"
                    return 1
                fi
                local c_live="" c_live_rc=0
                c_live="$(mole_deletion_identity "$child_norm")" || c_live_rc=$?
                if [[ $c_live_rc -ge 128 ]]; then return "$c_live_rc"; fi
                if [[ $c_live_rc -ne 0 || "$c_live" != "$c_stamp" ]]; then
                    _CS_CHILD_BLOCK_REASON="changed"
                    return 1
                fi
                local c_guard_rc=0
                _cs_verify_category_and_guards "$child_norm" "$c_sec" || c_guard_rc=$?
                if [[ $c_guard_rc -ge 128 ]]; then return "$c_guard_rc"; fi
                if [[ $c_guard_rc -ne 0 ]]; then
                    _CS_CHILD_BLOCK_REASON="${_CS_GUARD_REASON:-protected}"
                    return 1
                fi
                ;;
        esac
        k=$((k + 1))
    done
    return 0
}

declare -a trashed_norm_paths=()
_cs_is_covered_by_trashed_ancestor() {
    local norm_path="$1"
    local total=${#trashed_norm_paths[@]}
    local idx=0
    local ancestor=""
    while [[ $idx -lt $total ]]; do
        ancestor="${trashed_norm_paths[$idx]}"
        case "$norm_path" in
            "$ancestor"/*)
                return 0
                ;;
        esac
        idx=$((idx + 1))
    done
    return 1
}

# ----------------------------------------------------------------------------
# Reload whitelist fresh & open a dedicated real `clean` log session
# ----------------------------------------------------------------------------
load_mole_whitelist "$MOLE_USER_HOME" || exit 1

files_cleaned=0
total_size_cleaned=0
export MOLE_CURRENT_COMMAND=clean
DRY_RUN=false
export MOLE_DRY_RUN=0
export MOLE_DELETE_MODE=trash
log_operation_session_start "clean"
_CS_SESSION_OPEN=1

# Build stable depth-sorted execution order (shallowest ancestors first so
# trashing a child never mutates a selected parent's mtime before parent checks).
declare -a exec_order=()
declare -a exec_depths=()
_req_total=${#req_paths[@]}
_i=0
while [[ $_i -lt $_req_total ]]; do
    if [[ "${req_is_dup[$_i]}" == "0" ]]; then
        _cs_path_depth "${req_norm_paths[$_i]}"
        _d="$_CS_PATH_DEPTH"
        _pos=${#exec_order[@]}
        while [[ $_pos -gt 0 && ${exec_depths[$((_pos - 1))]} -gt $_d ]]; do
            exec_order[$_pos]="${exec_order[$((_pos - 1))]}"
            exec_depths[$_pos]="${exec_depths[$((_pos - 1))]}"
            _pos=$((_pos - 1))
        done
        exec_order[$_pos]="$_i"
        exec_depths[$_pos]="$_d"
    fi
    _i=$((_i + 1))
done

# ----------------------------------------------------------------------------
# Evaluate and trash each confirmed request
# ----------------------------------------------------------------------------
_exec_total=${#exec_order[@]}
_ord=0
while [[ $_ord -lt $_exec_total ]]; do
    _idx="${exec_order[$_ord]}"
    _ord=$((_ord + 1))

    _raw_path="${req_paths[$_idx]}"
    _norm_path="${req_norm_paths[$_idx]}"
    _req_stamp="${req_stamps[$_idx]}"

    # 1. Already removed by a trashed ancestor in this run.
    if [[ ${#trashed_norm_paths[@]} -gt 0 ]] && _cs_is_covered_by_trashed_ancestor "$_norm_path"; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="covered"
        log_operation "clean" "SKIPPED" "$_norm_path" "covered by trashed ancestor"
        continue
    fi

    # 2. Existence, symlink exclusion, and regular-file/directory type check.
    if [[ ! -e "$_norm_path" && ! -L "$_norm_path" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="missing"
        log_operation "clean" "SKIPPED" "$_norm_path" "missing"
        continue
    fi
    if [[ -L "$_norm_path" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="protected"
        log_operation "clean" "SKIPPED" "$_norm_path" "symlink"
        continue
    fi
    if [[ ! -f "$_norm_path" && ! -d "$_norm_path" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="unsupported"
        log_operation "clean" "SKIPPED" "$_norm_path" "special file"
        continue
    fi

    # 3. Strict physical containment & no redirected/symlinked parent directories.
    _contain_rc=0
    _cs_verify_physical_containment "$_norm_path" || _contain_rc=$?
    if [[ $_contain_rc -eq 1 ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="protected"
        log_operation "clean" "SKIPPED" "$_norm_path" "redirected parent"
        continue
    elif [[ $_contain_rc -ne 0 ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="unsupported"
        log_operation "clean" "SKIPPED" "$_norm_path" "outside allowed roots"
        continue
    fi

    # 4. Ownership and writable parent directory (no sudo).
    if [[ ! -O "$_norm_path" || ! -w "${_norm_path%/*}" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="permission"
        log_operation "clean" "SKIPPED" "$_norm_path" "permission"
        continue
    fi

    # 5. Snapshot live identity stamp and bind parent + target identity.
    _live_stamp=""
    _live_rc=0
    _live_stamp="$(mole_deletion_identity "$_norm_path")" || _live_rc=$?
    if [[ $_live_rc -ge 128 ]]; then
        exit "$_live_rc"
    fi
    if [[ $_live_rc -ne 0 || -z "$_live_stamp" ]]; then
        if [[ ! -e "$_norm_path" && ! -L "$_norm_path" ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="missing"
            log_operation "clean" "SKIPPED" "$_norm_path" "missing"
        else
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="permission"
            log_operation "clean" "SKIPPED" "$_norm_path" "stat failed"
        fi
        continue
    fi
    _snap_parent=""
    _snap_parent_id=""
    _snap_target_id=""
    if ! _mole_snapshot_path_identity "$_norm_path"; then
        if [[ ! -e "$_norm_path" && ! -L "$_norm_path" ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="missing"
            log_operation "clean" "SKIPPED" "$_norm_path" "missing"
        else
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="changed"
            log_operation "clean" "SKIPPED" "$_norm_path" "parent snapshot failed"
        fi
        continue
    fi
    _snap_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
    _snap_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
    _snap_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
    if [[ "$_snap_target_id" != "${_live_stamp%:*}" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="changed"
        log_operation "clean" "SKIPPED" "$_norm_path" "identity changed during snapshot"
        continue
    fi

    # 6. Must appear in the fresh preview ledger (forbids arbitrary path deletion).
    if ! _cs_find_ledger_index "$_norm_path"; then
        _abs_rc=0
        _cs_classify_absent_from_ledger "$_norm_path" "$_req_stamp" "$_live_stamp" || _abs_rc=$?
        if [[ $_abs_rc -ge 128 ]]; then
            exit "$_abs_rc"
        fi
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="${_CS_GUARD_REASON:-unsupported}"
        log_operation "clean" "SKIPPED" "$_norm_path" "absent from fresh ledger (${req_reasons[$_idx]})"
        continue
    fi

    _lidx="$_CS_LEDGER_IDX"
    _lkey="${ledger_keys[$_lidx]}"
    _lkb="${ledger_kbs[$_lidx]}"
    _lsec="${ledger_sections[$_lidx]}"

    # 7. Exact identity verification against both fresh ledger inode and requested stamp.
    if [[ "$_lkey" != inode:* ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="unsupported"
        log_operation "clean" "SKIPPED" "$_norm_path" "non-inode ledger identity"
        continue
    fi
    if [[ "$_lkey" != "inode:${_req_stamp%:*}" || "$_live_stamp" != "$_req_stamp" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="changed"
        log_operation "clean" "SKIPPED" "$_norm_path" "identity changed"
        continue
    fi

    # 8. Refuse a directory if any fresh-ledger descendant was left unselected,
    #    or if any selected ledger descendant fails its own verification.
    if [[ -d "$_norm_path" ]]; then
        if _cs_has_unselected_ledger_child "$_norm_path"; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="unselected_child"
            log_operation "clean" "SKIPPED" "$_norm_path" "unselected child in ledger"
            continue
        fi
        _child_rc=0
        _cs_verify_selected_ledger_children "$_norm_path" || _child_rc=$?
        if [[ $_child_rc -ge 128 ]]; then
            exit "$_child_rc"
        fi
        if [[ $_child_rc -ne 0 ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="${_CS_CHILD_BLOCK_REASON:-protected}"
            log_operation "clean" "SKIPPED" "$_norm_path" "selected child blocked (${req_reasons[$_idx]})"
            continue
        fi
    fi

    # 9. Category eligibility, upstream protection, whitelist, running-state & dedicated guards.
    _cat_rc=0
    _cs_verify_category_and_guards "$_norm_path" "$_lsec" || _cat_rc=$?
    if [[ $_cat_rc -ge 128 ]]; then
        exit "$_cat_rc"
    fi
    if [[ $_cat_rc -ne 0 ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="${_CS_GUARD_REASON:-protected}"
        log_operation "clean" "SKIPPED" "$_norm_path" "${req_reasons[$_idx]}"
        continue
    fi

    # 10. Wait for an unused MOLE_TEST_TRASH_DIR slot (test mode only), then
    #     re-verify containment, log/DiagnosticReports roots, parent+target
    #     identity, final sink guards, and stamp immediately before Trash move.
    _slot_rc=0
    _wait_test_trash_slot "$_norm_path" || _slot_rc=$?
    if [[ $_slot_rc -ge 128 ]]; then
        exit "$_slot_rc"
    fi

    if [[ ! -e "$_norm_path" && ! -L "$_norm_path" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="missing"
        log_operation "clean" "SKIPPED" "$_norm_path" "missing before delete"
        continue
    fi

    _recheck_contain_rc=0
    _cs_verify_physical_containment "$_norm_path" || _recheck_contain_rc=$?
    if [[ $_recheck_contain_rc -ne 0 || -L "$_norm_path" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="protected"
        log_operation "clean" "SKIPPED" "$_norm_path" "path changed before delete"
        continue
    fi

    if ! _cs_verify_log_root_identity "$_norm_path"; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="${_CS_GUARD_REASON:-changed}"
        log_operation "clean" "SKIPPED" "$_norm_path" "log root identity changed before delete (${req_reasons[$_idx]})"
        continue
    fi

    if [[ $_CS_WAITED_TRASH_SLOT -eq 1 ]]; then
        if declare -F _mole_reset_process_snapshot > /dev/null 2>&1; then
            _mole_reset_process_snapshot
        fi
        _recheck_cat_rc=0
        _cs_verify_category_and_guards "$_norm_path" "$_lsec" || _recheck_cat_rc=$?
        if [[ $_recheck_cat_rc -ge 128 ]]; then
            exit "$_recheck_cat_rc"
        fi
        if [[ $_recheck_cat_rc -ne 0 ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="${_CS_GUARD_REASON:-protected}"
            log_operation "clean" "SKIPPED" "$_norm_path" "guard denied before delete (${req_reasons[$_idx]})"
            continue
        fi
    else
        case "$_norm_path" in
            "$HOME_CLEAN/Library/Caches/Homebrew/downloads"/*) ;;
            "$HOME_CLEAN/Library/Caches"/*)
                _final_cache_rc=0
                _user_cache_final_guard "$_norm_path" || _final_cache_rc=$?
                if [[ $_final_cache_rc -ge 128 ]]; then
                    exit "$_final_cache_rc"
                fi
                if [[ $_final_cache_rc -ne 0 ]]; then
                    req_statuses[$_idx]="skipped"
                    req_reasons[$_idx]="protected"
                    log_operation "clean" "SKIPPED" "$_norm_path" "user cache final guard denied"
                    continue
                fi
                ;;
        esac
    fi

    if ! _mole_path_matches_identity "$_norm_path" "$_snap_parent" "$_snap_parent_id" "$_snap_target_id"; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="changed"
        log_operation "clean" "SKIPPED" "$_norm_path" "parent or target identity changed before delete"
        continue
    fi

    _final_stamp=""
    _final_rc=0
    _final_stamp="$(mole_deletion_identity "$_norm_path")" || _final_rc=$?
    if [[ $_final_rc -ge 128 ]]; then
        exit "$_final_rc"
    fi
    if [[ $_final_rc -ne 0 || "$_final_stamp" != "$_req_stamp" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="changed"
        log_operation "clean" "SKIPPED" "$_norm_path" "identity changed before delete"
        continue
    fi

    # 11. Trash via upstream mole_delete (strictly Trash-only, non-sudo, no rm fallback).
    _JING_CONFIRMED_TRASH_PATH=""
    _del_rc=0
    MOLE_DRY_RUN=0 MOLE_DELETE_MODE=trash mole_delete "$_norm_path" false "$_req_stamp" || _del_rc=$?
    if [[ $_del_rc -ge 128 ]]; then
        exit "$_del_rc"
    fi

    if [[ $_del_rc -eq 0 && "$_JING_CONFIRMED_TRASH_PATH" == "$_norm_path" && ! -e "$_norm_path" && ! -L "$_norm_path" ]]; then
        req_statuses[$_idx]="trashed"
        req_reasons[$_idx]="ok"
        trashed_norm_paths+=("$_norm_path")
        files_cleaned=$((files_cleaned + 1))
        if [[ "$_lkb" =~ ^[0-9]+$ ]]; then
            total_size_cleaned=$((total_size_cleaned + _lkb))
        fi
    elif [[ $_del_rc -eq ${MOLE_ERR_PRIVACY_DENIED:-14} ]]; then
        req_statuses[$_idx]="failed"
        req_reasons[$_idx]="permission"
    elif [[ $_del_rc -eq ${MOLE_ERR_MUTABLE_PARENT:-15} ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="protected"
    else
        # Distinguish post-check race (changed/missing) from actual Trash failure.
        if [[ ! -e "$_norm_path" && ! -L "$_norm_path" ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="missing"
            log_operation "clean" "SKIPPED" "$_norm_path" "missing during trash"
        else
            _post_stamp=""
            _post_stamp="$(mole_deletion_identity "$_norm_path" 2> /dev/null || true)"
            if [[ -n "$_post_stamp" && "$_post_stamp" != "$_req_stamp" ]]; then
                req_statuses[$_idx]="skipped"
                req_reasons[$_idx]="changed"
                log_operation "clean" "SKIPPED" "$_norm_path" "identity changed during trash"
            else
                req_statuses[$_idx]="failed"
                req_reasons[$_idx]="trash_failed"
                log_operation "clean" "FAILED" "$_norm_path" "trash_failed (exit $_del_rc)"
            fi
        fi
    fi
done

log_operation_session_end "clean" "$files_cleaned" "$total_size_cleaned"
_CS_SESSION_OPEN=0

# Emit fixed 3-field NUL-terminated receipts on fd 3 in original stdin order.
_emit=0
while [[ $_emit -lt $_req_total ]]; do
    printf '%s\0%s\0%s\0' "${req_paths[$_emit]}" "${req_statuses[$_emit]}" "${req_reasons[$_emit]}" >&3
    _emit=$((_emit + 1))
done

exit 0
