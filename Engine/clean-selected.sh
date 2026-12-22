#!/bin/bash
# Selective cleanup executor for Jing (Bash 3.2 compatible).
# Interface: /bin/bash Engine/clean-selected.sh user|full|system
#   stdin:  continuous NUL-terminated pairs: path\0stamp\0 (BSD stat -f%d:%i:%m or %d:%i:%m:%z)
#   stdout: reserved on fd 3 for NUL-terminated triples: path\0status\0reason\0
#           status in {deleted, skipped, failed}
#   stderr: all diagnostic and upstream log output
# user|full never uses sudo; system mode requires EUID=0 and JING_USER_HOME.
# Delegates deletion policy and permanent removal to upstream Mole.
set -euo pipefail

export LC_ALL=C
export LANG=C

if [[ $# -ne 1 ]]; then
    echo "Usage: clean-selected.sh user|full|system" >&2
    exit 64
fi
MODE="$1"
case "$MODE" in
    user | full | system) ;;
    *)
        echo "clean-selected: invalid mode: $MODE (expected user, full, or system)" >&2
        exit 64
        ;;
esac

if [[ "$MODE" == "system" ]]; then
    _cs_home_re_dotdot='(^|/)\.\.?(/|$)'
    [[ $EUID -eq 0 && ${JING_USER_HOME:-} == /* && $JING_USER_HOME != / &&
        "$JING_USER_HOME" != *[[:cntrl:]]* && ! "$JING_USER_HOME" =~ $_cs_home_re_dotdot &&
        -d "$JING_USER_HOME" && ! -L "$JING_USER_HOME" ]] || exit 77
    export HOME="${JING_USER_HOME%/}"
    [[ -n "$HOME" && "$HOME" != / ]] || exit 77
else
    [[ $EUID -ne 0 && ${HOME:-} == /* && $HOME != / && -d "$HOME" && ! -L "$HOME" ]] || exit 77
fi

# Reserve fd 3 exclusively for NUL-delimited receipt records; send all else to stderr.
exec 3>&1 1>&2

# ----------------------------------------------------------------------------
# Pure Bash 3.2 helpers
# ----------------------------------------------------------------------------
_CS_NORM_PATH=""
_cs_normalize_path() {
    local p="$1" double="//" single="/"
    while [[ "$p" == *//* ]]; do
        p="${p//$double/$single}"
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
_cs_re_uuid='^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$'
_cs_re_ident='^[A-Za-z_][A-Za-z0-9_]*$'

_cs_is_simulator_device_root() {
    local p="$1"
    local root="${HOME%/}/Library/Developer/CoreSimulator/Devices/"
    [[ "$p" == "$root"* ]] || return 1
    local tail="${p#"$root"}"
    [[ "$tail" != */* && "$tail" =~ $_cs_re_uuid ]]
}

_cs_append_unique_word() {
    local cur="$1"
    local word="$2"
    [[ -n "$word" && "$word" =~ $_cs_re_ident ]] || {
        printf '%s' "$cur"
        return 0
    }
    case " $cur " in
        *" $word "*) printf '%s' "$cur" ;;
        *) printf '%s' "${cur:+$cur }$word" ;;
    esac
}

_cs_section_is_excluded() {
    if [[ "$MODE" == "system" ]]; then
        [[ "$1" == "System" ]] && return 1
        return 0
    fi
    case "$1" in
        "System" | "Time Machine" | "Large files" | "Project artifacts")
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# ----------------------------------------------------------------------------
# Strict stdin protocol parser: continuous path\0stamp\0 pairs
# ----------------------------------------------------------------------------
declare -a req_paths=()
declare -a req_norm_paths=()
declare -a req_stamps=()
declare -a req_sizes=()
declare -a req_statuses=()
declare -a req_reasons=()
declare -a req_is_dup=()
declare -a req_ledger_idx=()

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

_CS_FOUND_REQ_IDX=-1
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
_cs_re_stamp='^[0-9]+:[0-9]+:-?[0-9]+(:[0-9]+)?$'

_cs_size_matches_expected() {
    local target="$1" expected="$2" live_size=""
    [[ -n "$expected" ]] || return 0
    [[ "$expected" =~ ^[0-9]+$ && -f "$target" && ! -L "$target" ]] || return 1
    live_size=$(/usr/bin/stat -f '%z' "$target" 2> /dev/null) || return 1
    [[ "$live_size" == "$expected" ]]
}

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

    # Validate path syntax (absolute, not root, no control chars/newlines, no . or .. components).
    if [[ -z "$_raw_path" || "$_raw_path" != /* || "$_raw_path" == "/" ||
        "$_raw_path" == *[[:cntrl:]]* || "$_raw_path" == *$'\n'* ||
        "$_raw_path" =~ $_cs_re_dotdot ]]; then
        echo "clean-selected: invalid path field in stdin" >&2
        exit 65
    fi

    # Validate BSD stat -f%d:%i:%m (or %d:%i:%m:%z for regular files) identity stamp.
    if [[ ! "$_raw_stamp" =~ $_cs_re_stamp ]]; then
        echo "clean-selected: invalid stamp field in stdin" >&2
        exit 65
    fi
    _s_dev="" _s_ino="" _s_mtime="" _s_size="" _s_extra=""
    IFS=':' read -r _s_dev _s_ino _s_mtime _s_size _s_extra <<< "$_raw_stamp"
    if [[ -n "$_s_extra" ]]; then
        echo "clean-selected: invalid stamp field in stdin" >&2
        exit 65
    fi
    _base_stamp="${_s_dev}:${_s_ino}:${_s_mtime}"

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
    req_stamps+=("$_base_stamp")
    req_sizes+=("$_s_size")
    req_is_dup+=("$_dup")
    req_ledger_idx+=("-1")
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
# Load upstream Mole libraries (non-sudo, permanent clean deletion)
# ----------------------------------------------------------------------------
ENGINE_DIR="$(cd "$(dirname "$0")" && pwd)"
PREVIEW_SCRIPT="$ENGINE_DIR/preview.sh"
MOLE_ROOT="$(cd "$ENGINE_DIR/../Vendor/Mole" && pwd)"

if [[ ! -f "$PREVIEW_SCRIPT" || -L "$PREVIEW_SCRIPT" ]]; then
    echo "clean-selected: adjacent preview.sh missing or symlinked" >&2
    exit 1
fi

export MOLE_DRY_RUN=0
export MOLE_DELETE_MODE=permanent
export MOLE_CURRENT_COMMAND=clean
export HOMEBREW_NO_AUTO_UPDATE=1

# shellcheck source=../Vendor/Mole/bin/clean.sh
if [[ "$MODE" == "system" ]]; then
    mole_root="$MOLE_ROOT"
    source "$ENGINE_DIR/privileged.sh"
    _jing_mole_bin_dir="$MOLE_ROOT/bin"
    _jing_mole_src_body="$(/usr/bin/awk '
        NR <= 15 && $0 == "if [[ \"$EUID\" -eq 0 ]]; then" { skip_euid = 1; next }
        skip_euid && $0 == "fi" { skip_euid = 0; next }
        skip_euid { next }
        $0 == "SCRIPT_DIR=\"$(cd \"$_mole_dir\" && pwd)\"" { print "SCRIPT_DIR=\"$_jing_mole_bin_dir\""; next }
        $0 == "if [[ \"${BASH_SOURCE[0]}\" == \"$0\" ]]; then" { skip_main = 1; next }
        skip_main && $0 == "fi" { skip_main = 0; next }
        skip_main { next }
        { print }
    ' "$MOLE_ROOT/bin/clean.sh")"
    eval "$_jing_mole_src_body"
    unset _jing_mole_src_body _jing_mole_bin_dir
    jing_privileged_overrides
    SYSTEM_CLEAN=true
    DRY_RUN=false
    export MOLE_DRY_RUN=0
    export MOLE_DELETE_MODE=permanent
    export MOLE_CURRENT_COMMAND=clean
    adopt_sudo_session() { return 0; }
    check_tcc_permissions() { :; }
    start_legacy_analyzer_cache_sweep() { :; }
    MOLE_USER_HOME="$HOME"
    load_mole_whitelist "$HOME" || exit 1
else
    source "$MOLE_ROOT/bin/clean.sh"

    SYSTEM_CLEAN=false
    DRY_RUN=false
    export MOLE_DRY_RUN=0
    export MOLE_DELETE_MODE=permanent
    export MOLE_CURRENT_COMMAND=clean
    adopt_sudo_session() { return 1; }
    check_tcc_permissions() { :; }
    start_legacy_analyzer_cache_sweep() { :; }

    load_mole_whitelist "$HOME" || exit 1
fi

# Zero-patch deterministic receipt wrapper around upstream log_operation.
_jing_orig_log_operation_def="$(declare -f log_operation)" || exit 1
[[ -n "$_jing_orig_log_operation_def" ]] || exit 1
eval "_jing_orig_${_jing_orig_log_operation_def}"
unset _jing_orig_log_operation_def

_JING_EXPECT_DELETE_PATH=""
_JING_CONFIRMED_ACTION=""
_JING_CONFIRMED_PATH=""
_JING_LAST_LOG_ACTION=""
_JING_LAST_LOG_DETAIL=""

log_operation() {
    if [[ -n "${_JING_EXPECT_DELETE_PATH:-}" && "${3:-}" == "$_JING_EXPECT_DELETE_PATH" ]]; then
        _JING_LAST_LOG_ACTION="${2:-}"
        _JING_LAST_LOG_DETAIL="${4:-}"
        if [[ "${2:-}" == "REMOVED" ]]; then
            _JING_CONFIRMED_ACTION="REMOVED" _JING_CONFIRMED_PATH="$3"
        fi
    fi
    _jing_orig_log_operation "$@"
}

# ----------------------------------------------------------------------------
# Obtain fresh deduplicated preview ledger + upstream guard bindings (never reuse caller ledgers)
# ----------------------------------------------------------------------------
unset JING_REUSE_LEDGER JING_REUSE_LEDGER_MODE

_cs_dia_process_state() {
    mole_pgrep_any -x "Dia"
}

_cs_record_guard_meta() {
    local raw_path="${1:-}"
    [[ -n "$raw_path" ]] || return 0
    _cs_normalize_path "$raw_path"
    local norm_p="$_CS_NORM_PATH"
    local action="" probes="" guards=""

    if _cs_is_simulator_device_root "$norm_p"; then
        action="simctl"
        probes=$(_cs_append_unique_word "$probes" "_simulator_cleanup_process_state")
    fi

    if [[ -n "${_MOLE_DEV_CACHE_PROCESS_PROBE:-}" ]]; then
        probes=$(_cs_append_unique_word "$probes" "$_MOLE_DEV_CACHE_PROCESS_PROBE")
    fi
    if [[ -n "${_MOLE_USER_PROCESS_GUARD_PROBE:-}" ]]; then
        probes=$(_cs_append_unique_word "$probes" "$_MOLE_USER_PROCESS_GUARD_PROBE")
    fi
    if [[ -n "${_MOLE_DEV_PROCESS_GUARD_PROBE:-}" ]]; then
        case "$_MOLE_DEV_PROCESS_GUARD_PROBE" in
            guarded_dev_cache_cleanup_state) ;;
            rust_cache_cleanup_state)
                probes=$(_cs_append_unique_word "$probes" "rust_build_process_state")
                ;;
            rustup_downloads_cleanup_state)
                probes=$(_cs_append_unique_word "$probes" "rustup_process_state")
                ;;
            postman_partition_cache_state)
                probes=$(_cs_append_unique_word "$probes" "postman_desktop_process_state")
                ;;
            *)
                probes=$(_cs_append_unique_word "$probes" "$_MOLE_DEV_PROCESS_GUARD_PROBE")
                ;;
        esac
    fi

    if [[ ${CURRENT_SECTION:-} == "Project purge" ]]; then
        guards=$(_cs_append_unique_word "$guards" "_jing_purge_final_guard")
    elif [[ ${CURRENT_SECTION:-} == "Installers" ]]; then
        guards=$(_cs_append_unique_word "$guards" "_jing_installer_final_guard")
    fi
    local g=""
    for g in "${delete_guard:-}" "${_MOLE_SAFE_REMOVE_FINAL_GUARD:-}"; do
        [[ -n "$g" ]] || continue
        case "$g" in
            _project_cache_final_guard)
                guards=$(_cs_append_unique_word "$guards" "_project_cache_final_guard")
                ;;
            _user_cache_final_guard | _user_cache_delete_guard)
                guards=$(_cs_append_unique_word "$guards" "_user_cache_final_guard")
                if [[ "$g" == _user_cache_delete_guard ]]; then
                    guards=$(_cs_append_unique_word "$guards" "_cs_singleton_guard")
                fi
                ;;
            _simulator_device_leaf_delete_guard_allows)
                guards=$(_cs_append_unique_word "$guards" "_simulator_device_leaf_delete_guard_allows")
                ;;
            _codex_marketplace_staging_delete_guard_allows)
                guards=$(_cs_append_unique_word "$guards" "_codex_marketplace_staging_delete_guard_allows")
                probes=$(_cs_append_unique_word "$probes" "codex_runtime_process_state")
                ;;
            _feishu_disk_cache_delete_guard_allows)
                guards=$(_cs_append_unique_word "$guards" "_feishu_disk_cache_delete_guard_allows")
                probes=$(_cs_append_unique_word "$probes" "feishu_or_lark_running")
                ;;
            _feishu_service_worker_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "feishu_or_lark_running")
                ;;
            _xcode_app_cache_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "_xcode_cleanup_process_state")
                ;;
            _simulator_app_cache_delete_guard_allows | _coresimulator_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "_simulator_cleanup_process_state")
                ;;
            _xcode_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "_xcode_xctest_devices_process_running")
                ;;
            _xctest_devices_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "_xctest_devices_activity_state")
                ;;
            _claude_desktop_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "claude_desktop_running")
                ;;
            _codex_desktop_cache_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "codex_desktop_process_state")
                ;;
            _codex_staging_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "codex_desktop_process_state")
                probes=$(_cs_append_unique_word "$probes" "codex_sparkle_updater_running")
                ;;
            _codex_runtime_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "codex_runtime_process_state")
                ;;
            _agent_browser_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "agent_browser_chrome_process_state")
                ;;
            _notion_service_worker_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "notion_running")
                ;;
            _wechat_container_delete_guard_allows | _wechat_container_process_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "wechat_running")
                ;;
            _wecom_container_delete_guard_allows | _wecom_container_process_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "wecom_running")
                ;;
            _autodesk_cache_delete_guard_allows | _autodesk_fusion_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "autodesk_cache_process_state")
                ;;
            _futu_update_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "futu_running")
                ;;
            _obsidian_service_worker_delete_guard_allows)
                probes=$(_cs_append_unique_word "$probes" "obsidian_running")
                ;;
            orphan_cleanup_candidate_still_eligible)
                case "$norm_p" in
                    */Claude/vm_bundles | */Claude/vm_bundles/*)
                        probes=$(_cs_append_unique_word "$probes" "claude_desktop_running")
                        ;;
                esac
                ;;
        esac
    done

    local fn=""
    for fn in "${FUNCNAME[@]}"; do
        case "$fn" in
            clean_xcode_derived_data)
                probes=$(_cs_append_unique_word "$probes" "_xcode_cleanup_process_state")
                ;;
            clean_project_cache_target | clean_python_bytecode_cache_group)
                guards=$(_cs_append_unique_word "$guards" "_project_cache_final_guard")
                ;;
            clean_jianying_pro_generated_caches)
                probes=$(_cs_append_unique_word "$probes" "jianying_pro_is_running")
                ;;
        esac
    done
    if [[ -n "${_dia_process_state:-}" ]]; then
        probes=$(_cs_append_unique_word "$probes" "_cs_dia_process_state")
    fi

    if [[ -n "$action" || -n "$probes" || -n "$guards" ]]; then
        printf '%s\0' "$norm_p" "$action" "$probes" "$guards" "${_MOLE_NAMED_APP_CACHE_PATTERN:-}" >> "$GUARD_META_FILE"
    fi
}

_CS_SESSION_OPEN=0
LEDGER_FILE=""
GUARD_META_FILE=""
PURGE_META_FILE=""
INSTALLER_META_FILE=""
BLOCKED_RUNNING_FILE=""
# Only rule out impossible bridge matches. A normal ledger hit alone is
# insufficient: review rows win inode dedup, and a child can veto its parent.
# Check at most one level, bounded per directory. Unknowns take both scans.
_cs_bridge_needs() {
    printf '%s\0' "${req_norm_paths[@]}" | /usr/bin/perl -e '
        use strict;
        use warnings;
        my %purge = map { lc($_) => 1 } @ARGV;
        my ($projects, $installers) = (0, 0);
        sub uncertain { print "11"; exit 0 }
        sub inspect_path {
            my ($path, $child) = @_;
            my @st = lstat $path or uncertain();
            # Mole follows symlinks for identity. A different hardlink name
            # can also win priority even when this name has no extension.
            uncertain() if -l _;
            if (-f _) {
                # Vendor/Mole/bin/installer.sh handle_candidate_file.
                $installers = 1 if $st[3] > 1 || $path =~ /\.(?:dmg|m?pkg|iso|xip|zip)\z/i;
                return;
            }
            uncertain() if !-d _ || $child;
            # Purge emits target dirs, SwiftPM outputs, Lake build dirs
            # and relocated Xcode dirs (which require a Build subdir).
            my ($name) = $path =~ m{([^/]+)\z};
            $projects = 1 if $purge{lc $name};
            opendir my $dh, $path or uncertain();
            my $remaining = 128;
            while (1) {
                $! = 0;
                my $entry = readdir $dh;
                uncertain() if !defined($entry) && $!;
                last unless defined $entry;
                next if $entry eq "." || $entry eq "..";
                uncertain() unless $remaining--;
                inspect_path("$path/$entry", 1);
            }
            closedir $dh or uncertain();
        }
        local $/ = "\0";
        while (defined(my $path = <STDIN>)) {
            chomp $path or uncertain();
            inspect_path($path, 0);
        }
        print "$projects$installers";
    ' "${MOLE_PURGE_TARGETS[@]}" "${MOLE_SWIFTPM_BUILD_OUTPUT_DIRS[@]}"
}

_CS_DELETING=0
_cs_emit_receipts() {
    local i path status reason
    for ((i=0; i<_req_total; i++)); do
        path="${req_norm_paths[$i]}"
        status="${req_statuses[$i]}"
        reason="${req_reasons[$i]}"
        if [[ -z "$status" || -z "$reason" ]]; then
            status=failed reason=interrupted
            if [[ "$_JING_CONFIRMED_ACTION" == REMOVED && "$_JING_CONFIRMED_PATH" == "$path" &&
                ! -e "$path" && ! -L "$path" ]]; then
                status=deleted reason=ok
            fi
        fi
        printf '%s\0%s\0%s\0' "${req_paths[$i]}" "$status" "$reason" >&3
    done
}

_cs_on_exit() {
    local exit_rc=$?
    trap '' INT TERM HUP
    set +eu
    if [[ $_CS_DELETING == 1 ]]; then
        _cs_emit_receipts
        exit_rc=0
    fi
    if [[ ${_CS_SESSION_OPEN:-0} -eq 1 ]]; then
        _CS_SESSION_OPEN=0
        log_operation_session_end "clean" "${files_cleaned:-0}" "${total_size_cleaned:-0}" 2> /dev/null || true
    fi
    if [[ -n "${LEDGER_FILE:-}" && -f "$LEDGER_FILE" && ! -L "$LEDGER_FILE" ]]; then
        rm -f -- "$LEDGER_FILE" 2> /dev/null || true
    fi
    if [[ -n "${GUARD_META_FILE:-}" && -f "$GUARD_META_FILE" && ! -L "$GUARD_META_FILE" ]]; then
        rm -f -- "$GUARD_META_FILE" 2> /dev/null || true
    fi
    local extra
    for extra in "$PURGE_META_FILE" "$INSTALLER_META_FILE" "$BLOCKED_RUNNING_FILE"; do
        [[ -z "$extra" ]] || rm -f -- "$extra" || true
    done
    # Preserve bin/clean.sh spinner, prefetch, temp and sudo cleanup.
    cleanup EXIT "$exit_rc" 2> /dev/null || true
    exit "$exit_rc"
}
trap '_cs_on_exit' EXIT

ensure_mole_temp_root
LEDGER_FILE="$(umask 077 && mktemp "$(mole_temp_path_template jing-ledger)")" || exit 1
GUARD_META_FILE="$(umask 077 && mktemp "$(mole_temp_path_template jing-guards)")" || exit 1
if [[ ! -f "$LEDGER_FILE" || -L "$LEDGER_FILE" || ! -O "$LEDGER_FILE" ||
    ! -f "$GUARD_META_FILE" || -L "$GUARD_META_FILE" || ! -O "$GUARD_META_FILE" ]]; then
    echo "clean-selected: failed to create private temporary ledger files" >&2
    exit 1
fi

if [[ "$MODE" == full ]]; then
    PURGE_META_FILE=$(umask 077 && mktemp "$(mole_temp_path_template jing-purge)") || exit 1
    INSTALLER_META_FILE=$(umask 077 && mktemp "$(mole_temp_path_template jing-installer)") || exit 1
    BLOCKED_RUNNING_FILE=$(umask 077 && mktemp "$(mole_temp_path_template jing-running)") || exit 1
fi
preview_rc=0
(
    set -euo pipefail
    exec 3>&-
    exec 4>"$LEDGER_FILE"
    MOLE_TEMP_FILES=()
    MOLE_TEMP_DIRS=()
    MOLE_TEMP_REGISTRY_FILE=""
    CLEAN_PREVIEW_LEDGER_FILE=""
    CLEAN_PREVIEW_FINAL_FILE=""
    trap 'cleanup_temp_files 2> /dev/null || true' EXIT

    export MOLE_DRY_RUN=1
    DRY_RUN=true
    if [[ "$MODE" == "system" ]]; then
        SYSTEM_CLEAN=true
    else
        SYSTEM_CLEAN=false
    fi
    CLEAN_PREVIEW_FINAL_FILE=$(create_temp_file)

    _jing_orig_append_def="$(declare -f append_dry_run_cleanup_target)" || exit 1
    [[ -n "$_jing_orig_append_def" ]] || exit 1
    eval "_jing_orig_${_jing_orig_append_def}"
    unset _jing_orig_append_def
    append_dry_run_cleanup_target() {
        _cs_record_guard_meta "${1:-}"
        _jing_orig_append_dry_run_cleanup_target "$@"
    }

    start_cleanup
    case "$MODE" in
        user)
            start_section "User essentials"
            _p_rc=0
            clean_user_essentials || _p_rc=$?
            if [[ $_p_rc -eq 0 && ${MOLE_CLEAN_CANCEL_STATUS:-0} -eq 0 ]]; then
                clean_finder_metadata || _p_rc=$?
            fi
            end_section
            [[ $_p_rc -eq 0 && ${MOLE_CLEAN_CANCEL_STATUS:-0} -eq 0 ]] || exit 1
            ;;
        full)
            source "$ENGINE_DIR/running-bridge.sh" || exit 1
            jing_install_running_hooks "$BLOCKED_RUNNING_FILE" || exit 1
            _p_rc=0
            perform_cleanup || _p_rc=$?
            [[ $_p_rc -eq 0 ]] || exit "$_p_rc"
            _needs=$(_cs_bridge_needs) || _needs=11
            [[ $_needs == [01][01] ]] || _needs=11
            if [[ $_needs == 1? ]]; then
                source "$ENGINE_DIR/purge-bridge.sh" || exit 1
                jing_source_mole_purge_lib "$MOLE_ROOT" || exit 1
                jing_emit_purge_targets_to_ledger "$PURGE_META_FILE" || exit 1
            fi
            if [[ $_needs != 00 ]]; then
                # The shared priority pass lives in installer-bridge.sh.
                source "$ENGINE_DIR/installer-bridge.sh" || exit 1
                if [[ $_needs == ?1 ]]; then
                    jing_emit_installer_targets_to_ledger "$INSTALLER_META_FILE" || exit "$?"
                fi
                jing_prioritize_review_sections_in_ledger || exit "$?"
            fi
            ;;
        system)
            start_section "System"
            _p_rc=0
            clean_deep_system || _p_rc=$?
            end_section
            [[ $_p_rc -eq 0 && ${MOLE_CLEAN_CANCEL_STATUS:-0} -eq 0 ]] || exit 1
            ;;
    esac
    [[ -f "$CLEAN_PREVIEW_LEDGER_FILE" ]] || exit 1
    emit_deduplicated_dry_run_ledger >&4
) < /dev/null || preview_rc=$?
if [[ $preview_rc -ne 0 ]]; then
    echo "clean-selected: fresh preview scan failed (exit $preview_rc)" >&2
    exit "$preview_rc"
fi

declare -a blocked_running=()
if [[ "$MODE" == full ]]; then
    if [[ -s "$PURGE_META_FILE" ]]; then
        source "$ENGINE_DIR/purge-bridge.sh"
        jing_source_mole_purge_lib "$MOLE_ROOT" || exit 1
    fi
    if [[ -s "$INSTALLER_META_FILE" ]]; then
        source "$ENGINE_DIR/installer-bridge.sh" || exit 1
    fi
    while IFS= read -r -d '' _section; do
        IFS= read -r -d '' _app && IFS= read -r -d '' _blocked || exit 1
        _cs_normalize_path "$_blocked"
        blocked_running+=("$_CS_NORM_PATH")
    done < "$BLOCKED_RUNNING_FILE"
fi

declare -a ledger_patterns=()
declare -a ledger_keys=()
declare -a ledger_kbs=()
declare -a ledger_counts=()
declare -a ledger_knowns=()
declare -a ledger_sections=()
declare -a ledger_paths=()
declare -a ledger_norm_paths=()
declare -a ledger_covered=()
declare -a ledger_actions=()
declare -a ledger_probes=()
declare -a ledger_guards=()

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
            echo "clean-selected: truncated record in preview ledger" >&2
            exit 1
        fi
    else
        if [[ -n "$_lk" ]]; then
            echo "clean-selected: malformed trailing bytes in preview ledger" >&2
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
    if _cs_is_simulator_device_root "$_lnorm"; then
        ledger_actions+=("simctl")
        ledger_probes+=("_simulator_cleanup_process_state")
    else
        ledger_actions+=("")
        ledger_probes+=("")
    fi
    ledger_patterns+=("")
    if [[ "$_lsec" == "Project purge" ]]; then
        ledger_guards+=("_jing_purge_final_guard")
    elif [[ "$_lsec" == "Installers" ]]; then
        ledger_guards+=("_jing_installer_final_guard")
    else
        ledger_guards+=("")
    fi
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

# Attach captured upstream process probes and deletion-boundary final guards to ledger entries.
while true; do
    _mp="" _ma="" _mprobes="" _mguards=""
    if IFS= read -r -d '' _mp; then
        if ! { IFS= read -r -d '' _ma &&
            IFS= read -r -d '' _mprobes &&
            IFS= read -r -d '' _mguards &&
            IFS= read -r -d '' _mpattern; }; then
            exit 1
        fi
    else
        break
    fi
    if _cs_find_ledger_index "$_mp"; then
        _mlidx="$_CS_LEDGER_IDX"
        if [[ -n "$_mpattern" ]]; then
            ledger_patterns[$_mlidx]="$_mpattern"
        fi
        if [[ "$_ma" == "simctl" ]]; then
            ledger_actions[$_mlidx]="simctl"
        fi
        for _w in $_mprobes; do
            ledger_probes[$_mlidx]="$(_cs_append_unique_word "${ledger_probes[$_mlidx]}" "$_w")"
        done
        for _w in $_mguards; do
            ledger_guards[$_mlidx]="$(_cs_append_unique_word "${ledger_guards[$_mlidx]}" "$_w")"
        done
    fi
done < "$GUARD_META_FILE"

_cs_is_protected_path() {
    local p="$1"
    if declare -F is_path_whitelisted > /dev/null 2>&1 && is_path_whitelisted "$p" 2> /dev/null; then
        return 0
    fi
    if declare -F _mole_is_user_trash_top_level_item > /dev/null 2>&1 &&
        _mole_is_user_trash_top_level_item "$p" 2> /dev/null; then
        return 1
    fi
    if declare -F should_protect_path > /dev/null 2>&1 && should_protect_path "$p" 2> /dev/null; then
        return 0
    fi
    return 1
}

declare -a deleted_norm_paths=()
_cs_is_covered_by_deleted_ancestor() {
    local norm_path="$1"
    local total=${#deleted_norm_paths[@]}
    local idx=0
    local ancestor=""
    while [[ $idx -lt $total ]]; do
        ancestor="${deleted_norm_paths[$idx]}"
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
# Open real clean session & build shallow-first execution order
# ----------------------------------------------------------------------------
files_cleaned=0
total_size_cleaned=0
DRY_RUN=false
export MOLE_DRY_RUN=0
export MOLE_DELETE_MODE=permanent
export MOLE_CURRENT_COMMAND=clean
log_operation_session_start "clean"
_CS_SESSION_OPEN=1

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
_exec_total=${#exec_order[@]}

# ----------------------------------------------------------------------------
# Phase 1: Per-item membership, ownership, identity, and upstream protection precheck
# ----------------------------------------------------------------------------
_ord=0
while [[ $_ord -lt $_exec_total ]]; do
    _idx="${exec_order[$_ord]}"
    _ord=$((_ord + 1))

    _norm_path="${req_norm_paths[$_idx]}"
    _req_stamp="${req_stamps[$_idx]}"
    _req_size="${req_sizes[$_idx]}"

    if [[ ! -e "$_norm_path" && ! -L "$_norm_path" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="missing"
        log_operation "clean" "SKIPPED" "$_norm_path" "missing"
        continue
    fi

    if ! _cs_find_ledger_index "$_norm_path"; then
        if declare -F is_path_whitelisted > /dev/null 2>&1 && is_path_whitelisted "$_norm_path" 2> /dev/null; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="protected"
            log_operation "clean" "SKIPPED" "$_norm_path" "whitelist"
        else
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="unsupported"
            log_operation "clean" "SKIPPED" "$_norm_path" "absent from preview ledger"
        fi
        continue
    fi

    _lidx="$_CS_LEDGER_IDX"
    req_ledger_idx[$_idx]="$_lidx"
    _lsec="${ledger_sections[$_lidx]}"
    if _cs_section_is_excluded "$_lsec"; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="unsupported"
        log_operation "clean" "SKIPPED" "$_norm_path" "excluded section: $_lsec"
        continue
    fi

    _parent_dir="${_norm_path%/*}"
    [[ -n "$_parent_dir" ]] || _parent_dir="/"
    if [[ "$MODE" == "system" ]]; then
        if _mole_privileged_path_has_mutable_ancestor "$_norm_path"; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="protected"
            log_operation "clean" "SKIPPED" "$_norm_path" "mutable parent"
            continue
        fi
    else
        if _mole_user_sink_refuses_on_ownership "$_norm_path" || [[ ! -w "$_parent_dir" ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="adminRequired"
            log_operation "clean" "SKIPPED" "$_norm_path" "adminRequired"
            continue
        fi
    fi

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
            req_reasons[$_idx]="changed"
            log_operation "clean" "SKIPPED" "$_norm_path" "identity unavailable"
        fi
        continue
    fi
    if [[ "$_live_stamp" != "$_req_stamp" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="changed"
        log_operation "clean" "SKIPPED" "$_norm_path" "identity changed"
        continue
    fi
    if [[ "$_lsec" == "Installers" && -z "$_req_size" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="changed"
        log_operation "clean" "SKIPPED" "$_norm_path" "installer size missing"
        continue
    fi
    if [[ -n "$_req_size" ]] && ! _cs_size_matches_expected "$_norm_path" "$_req_size"; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="changed"
        log_operation "clean" "SKIPPED" "$_norm_path" "size changed"
        continue
    fi

    if _cs_is_protected_path "$_norm_path"; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="protected"
        log_operation "clean" "SKIPPED" "$_norm_path" "protected"
        continue
    fi
done

# ----------------------------------------------------------------------------
# Phase 2: Unselected or rejected ledger descendant protection (skipped unselected_child)
# ----------------------------------------------------------------------------
for _blocked in "${blocked_running[@]+"${blocked_running[@]}"}"; do
    for ((_idx=0; _idx<_req_total; _idx++)); do
        [[ -z "${req_statuses[$_idx]}" ]] || continue
        _norm_path="${req_norm_paths[$_idx]}"
        case "$_blocked" in
            "$_norm_path") req_reasons[$_idx]=running ;;
            "$_norm_path"/*) req_reasons[$_idx]=unselected_child ;;
            *) continue ;;
        esac
        req_statuses[$_idx]=skipped
        log_operation clean SKIPPED "$_norm_path" "${req_reasons[$_idx]}"
    done
done
_ledger_total=${#ledger_norm_paths[@]}
_changed_pass=true
while [[ "$_changed_pass" == "true" ]]; do
    _changed_pass=false
    _ord=0
    while [[ $_ord -lt $_exec_total ]]; do
        _idx="${exec_order[$_ord]}"
        _ord=$((_ord + 1))

        [[ -z "${req_statuses[$_idx]}" ]] || continue
        _norm_path="${req_norm_paths[$_idx]}"
        [[ -d "$_norm_path" && ! -L "$_norm_path" ]] || continue

        _partial_blocked=false

        _k=0
        while [[ $_k -lt $_ledger_total ]]; do
            _child_norm="${ledger_norm_paths[$_k]}"
            case "$_child_norm" in
                "$_norm_path"/*)
                    if ! _cs_find_request_index_by_norm "$_child_norm"; then
                        _partial_blocked=true
                        break
                    fi
                    _ci="$_CS_FOUND_REQ_IDX"
                    if [[ -n "${req_statuses[$_ci]}" ]]; then
                        _partial_blocked=true
                        break
                    fi
                    if declare -F holds_compiled_model_cache > /dev/null 2>&1 &&
                        holds_compiled_model_cache "$_child_norm" 2> /dev/null; then
                        req_statuses[$_ci]="skipped"
                        req_reasons[$_ci]="running"
                        log_operation "clean" "SKIPPED" "$_child_norm" "compiled model cache"
                        _partial_blocked=true
                        break
                    fi
                    _MOLE_VALIDATION_REASON=""
                    _cval_rc=0
                    validate_path_for_deletion "$_child_norm" 2> /dev/null || _cval_rc=$?
                    if [[ $_cval_rc -ge 128 ]]; then
                        exit "$_cval_rc"
                    fi
                    if [[ $_cval_rc -eq 124 ]]; then
                        req_statuses[$_ci]="failed"
                        req_reasons[$_ci]="timeout"
                        log_operation "clean" "FAILED" "$_child_norm" "validation timed out"
                        _partial_blocked=true
                        break
                    fi
                    if [[ $_cval_rc -ne 0 ]]; then
                        case "${_MOLE_VALIDATION_REASON:-protected}" in
                            "live user cache" | "active or unknown SQLite database" | "active or unknown download")
                                req_statuses[$_ci]="skipped"
                                req_reasons[$_ci]="running"
                                ;;
                            *)
                                req_statuses[$_ci]="skipped"
                                req_reasons[$_ci]="protected"
                                ;;
                        esac
                        log_operation "clean" "SKIPPED" "$_child_norm" "${_MOLE_VALIDATION_REASON:-protected}"
                        _partial_blocked=true
                        break
                    fi
                    ;;
            esac
            _k=$((_k + 1))
        done

        if [[ "$_partial_blocked" != "true" ]]; then
            _j=0
            while [[ $_j -lt $_exec_total ]]; do
                _rj="${exec_order[$_j]}"
                _j=$((_j + 1))
                [[ $_rj -ne $_idx && -n "${req_statuses[$_rj]}" ]] || continue
                case "${req_norm_paths[$_rj]}" in
                    "$_norm_path"/*)
                        _partial_blocked=true
                        break
                        ;;
                esac
            done
        fi

        if [[ "$_partial_blocked" == "true" ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="unselected_child"
            log_operation "clean" "SKIPPED" "$_norm_path" "unselected or rejected descendant"
            _changed_pass=true
        fi
    done
done

# ----------------------------------------------------------------------------
# Phase 3: Execute deletion via upstream guards, simctl owner command, or mole_delete
# ----------------------------------------------------------------------------
_CS_ACTIVE_PROCESS_PROBES=""
_CS_ACTIVE_FINAL_GUARDS=""
_CS_ACTIVE_EXPECTED_SIZE=""
_CS_SINK_GUARD_REASON=""

_cs_singleton_guard() {
    local rc=0
    _user_cache_root_held_by_singleton "$1" || rc=$?
    if mole_rc_signal "$rc"; then return "$rc"; fi
    [[ $rc == 1 ]]
}

_cs_final_sink_guard() {
    local _MOLE_NAMED_APP_CACHE_PATTERN="${_CS_ACTIVE_PATTERN:-}"
    local target="$1"
    local probe_fn="" guard_fn="" p_rc=0 g_rc=0
    _CS_SINK_GUARD_REASON=""
    for probe_fn in ${_CS_ACTIVE_PROCESS_PROBES:-}; do
        [[ -n "$probe_fn" ]] || continue
        if ! declare -F "$probe_fn" > /dev/null 2>&1; then
            _CS_SINK_GUARD_REASON="running"
            return 1
        fi
        if [[ "$probe_fn" == _mole_named_app_cache_running && -z "$_MOLE_NAMED_APP_CACHE_PATTERN" ]]; then
            _CS_SINK_GUARD_REASON=running
            return 1
        fi
        p_rc=0
        "$probe_fn" || p_rc=$?
        if mole_rc_signal "$p_rc"; then
            return "$p_rc"
        fi
        if [[ $p_rc -ne 1 ]]; then
            _CS_SINK_GUARD_REASON="running"
            return 1
        fi
    done
    for guard_fn in ${_CS_ACTIVE_FINAL_GUARDS:-}; do
        [[ -n "$guard_fn" ]] || continue
        if ! declare -F "$guard_fn" > /dev/null 2>&1; then
            _CS_SINK_GUARD_REASON="protected"
            return 1
        fi
        g_rc=0
        "$guard_fn" "$target" || g_rc=$?
        if mole_rc_signal "$g_rc"; then
            return "$g_rc"
        fi
        if [[ $g_rc -ne 0 ]]; then
            case "$guard_fn" in
                _jing_installer_final_guard)
                    _CS_SINK_GUARD_REASON="changed"
                    ;;
                _project_cache_final_guard | _jing_purge_final_guard)
                    _CS_SINK_GUARD_REASON="protected"
                    ;;
                *)
                    _CS_SINK_GUARD_REASON="running"
                    ;;
            esac
            return 1
        fi
    done
    return 0
}

# EXIT is the sole writer, including normal completion. Before this point
# upstream failures retain their nonzero status and produce no receipts.
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
_CS_DELETING=1
_ord=0
while [[ $_ord -lt $_exec_total ]]; do
    _idx="${exec_order[$_ord]}"
    _ord=$((_ord + 1))

    [[ -z "${req_statuses[$_idx]}" ]] || continue

    _norm_path="${req_norm_paths[$_idx]}"
    _req_stamp="${req_stamps[$_idx]}"
    _req_size="${req_sizes[$_idx]}"
    _lidx="${req_ledger_idx[$_idx]}"
    _lsec="${ledger_sections[$_lidx]}"
    _lkb="${ledger_kbs[$_lidx]}"
    _laction="${ledger_actions[$_lidx]}"
    _lprobes="${ledger_probes[$_lidx]}"
    _lguards="${ledger_guards[$_lidx]}"

    if [[ ! -e "$_norm_path" && ! -L "$_norm_path" ]]; then
        # Selected descendant confirmed removed with its deleted parent.
        if [[ ${#deleted_norm_paths[@]} -gt 0 ]] && _cs_is_covered_by_deleted_ancestor "$_norm_path"; then
            req_statuses[$_idx]="deleted" req_reasons[$_idx]="covered"
            continue
        fi
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="missing"
        log_operation "clean" "SKIPPED" "$_norm_path" "missing"
        continue
    fi

    _parent_dir="${_norm_path%/*}"
    [[ -n "$_parent_dir" ]] || _parent_dir="/"
    if [[ "$MODE" == "system" ]]; then
        if _mole_privileged_path_has_mutable_ancestor "$_norm_path"; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="protected"
            log_operation "clean" "SKIPPED" "$_norm_path" "mutable parent"
            continue
        fi
    else
        if _mole_user_sink_refuses_on_ownership "$_norm_path" || [[ ! -w "$_parent_dir" ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="adminRequired"
            log_operation "clean" "SKIPPED" "$_norm_path" "adminRequired"
            continue
        fi
    fi

    _live_stamp=""
    _live_rc=0
    _live_stamp="$(mole_deletion_identity "$_norm_path")" || _live_rc=$?
    if mole_rc_signal "$_live_rc"; then
        exit "$_live_rc"
    fi
    if [[ $_live_rc -ne 0 || -z "$_live_stamp" ]]; then
        if [[ ! -e "$_norm_path" && ! -L "$_norm_path" ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="missing"
            log_operation "clean" "SKIPPED" "$_norm_path" "missing"
        else
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="changed"
            log_operation "clean" "SKIPPED" "$_norm_path" "identity unavailable"
        fi
        continue
    fi
    if [[ "$_live_stamp" != "$_req_stamp" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="changed"
        log_operation "clean" "SKIPPED" "$_norm_path" "identity changed"
        continue
    fi
    if [[ "$_lsec" == "Installers" && -z "$_req_size" ]]; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="changed"
        log_operation "clean" "SKIPPED" "$_norm_path" "installer size missing"
        continue
    fi
    if [[ -n "$_req_size" ]] && ! _cs_size_matches_expected "$_norm_path" "$_req_size"; then
        req_statuses[$_idx]="skipped"
        req_reasons[$_idx]="changed"
        log_operation "clean" "SKIPPED" "$_norm_path" "size changed"
        continue
    fi

    # Unavailable CoreSimulator device roots must go through simctl, never rm -rf.
    if [[ "$_laction" == "simctl" ]] || _cs_is_simulator_device_root "$_norm_path"; then
        _sim_udid="${_norm_path##*/}"
        _sim_state=0
        _simulator_cleanup_process_state || _sim_state=$?
        if mole_rc_signal "$_sim_state"; then
            exit "$_sim_state"
        fi
        if [[ $_sim_state -ne 1 ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="running"
            log_operation "clean" "SKIPPED" "$_norm_path" "simulator active or state unknown"
            continue
        fi
        if [[ "${_MOLE_SIMCTL_RESOLUTION_STATUS:-}" != "ready" ]]; then
            _sim_res_rc=0
            _resolve_simctl_developer_dir || _sim_res_rc=$?
            if mole_rc_signal "$_sim_res_rc"; then
                exit "$_sim_res_rc"
            fi
            if [[ $_sim_res_rc -ne 0 || "${_MOLE_SIMCTL_RESOLUTION_STATUS:-}" != "ready" ]]; then
                req_statuses[$_idx]="failed"
                req_reasons[$_idx]="delete_failed"
                log_operation "clean" "FAILED" "$_norm_path" "simctl unavailable"
                continue
            fi
        fi
        _sim_list_out=""
        _sim_list_rc=0
        _sim_list_out="$(_run_simctl "$MOLE_TIMEOUT_PKG_LIST_SEC" list devices unavailable 2> /dev/null)" || _sim_list_rc=$?
        if mole_rc_signal "$_sim_list_rc"; then
            exit "$_sim_list_rc"
        elif [[ $_sim_list_rc -eq 124 ]]; then
            req_statuses[$_idx]="failed"
            req_reasons[$_idx]="timeout"
            log_operation "clean" "FAILED" "$_norm_path" "simctl list timed out"
            continue
        elif [[ $_sim_list_rc -ne 0 ]]; then
            req_statuses[$_idx]="failed"
            req_reasons[$_idx]="delete_failed"
            log_operation "clean" "FAILED" "$_norm_path" "simctl list failed"
            continue
        fi
        if ! printf '%s\n' "$_sim_list_out" | command grep -F -q "($_sim_udid)" ||
            ! printf '%s\n' "$_sim_list_out" | command grep -F "($_sim_udid)" | command grep -q '(unavailable'; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="changed"
            log_operation "clean" "SKIPPED" "$_norm_path" "simulator no longer unavailable"
            continue
        fi
        _sim_live_stamp=""
        _sim_live_stamp="$(mole_deletion_identity "$_norm_path" 2> /dev/null || true)"
        if [[ "$_sim_live_stamp" != "$_req_stamp" ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="changed"
            log_operation "clean" "SKIPPED" "$_norm_path" "identity changed"
            continue
        fi
        _sim_del_rc=0
        _run_simctl "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" delete "$_sim_udid" > /dev/null 2>&1 || _sim_del_rc=$?
        if mole_rc_signal "$_sim_del_rc"; then
            exit "$_sim_del_rc"
        elif [[ $_sim_del_rc -eq 124 ]]; then
            req_statuses[$_idx]="failed"
            req_reasons[$_idx]="timeout"
            log_operation "clean" "FAILED" "$_norm_path" "simctl delete timed out"
        elif [[ $_sim_del_rc -eq 0 && ! -e "$_norm_path" && ! -L "$_norm_path" ]]; then
            _JING_CONFIRMED_ACTION=REMOVED _JING_CONFIRMED_PATH="$_norm_path"
            log_operation "clean" "REMOVED" "$_norm_path" "simctl delete $_sim_udid"
            req_statuses[$_idx]="deleted"
            req_reasons[$_idx]="ok"
            deleted_norm_paths+=("$_norm_path")
            files_cleaned=$((files_cleaned + 1))
            if [[ "$_lkb" =~ ^[0-9]+$ ]]; then
                total_size_cleaned=$((total_size_cleaned + _lkb))
            fi
        else
            req_statuses[$_idx]="failed"
            req_reasons[$_idx]="delete_failed"
            log_operation "clean" "FAILED" "$_norm_path" "simctl delete failed"
        fi
        continue
    fi

    _CS_ACTIVE_PATTERN="${ledger_patterns[$_lidx]}"
    _CS_ACTIVE_PROCESS_PROBES="$_lprobes"
    _CS_ACTIVE_FINAL_GUARDS="$_lguards"
    _CS_ACTIVE_EXPECTED_SIZE="$_req_size"
    _CS_SINK_GUARD_REASON=""

    # safe_remove_symlink does not invoke _MOLE_SAFE_REMOVE_FINAL_GUARD; check before unlinking links.
    if [[ -L "$_norm_path" && (-n "$_CS_ACTIVE_PROCESS_PROBES" || -n "$_CS_ACTIVE_FINAL_GUARDS") ]]; then
        _link_guard_rc=0
        _cs_final_sink_guard "$_norm_path" || _link_guard_rc=$?
        if mole_rc_signal "$_link_guard_rc"; then
            exit "$_link_guard_rc"
        fi
        if [[ $_link_guard_rc -ne 0 ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="${_CS_SINK_GUARD_REASON:-running}"
            log_operation "clean" "SKIPPED" "$_norm_path" "sink guard denied"
            _CS_ACTIVE_PROCESS_PROBES=""
            _CS_ACTIVE_FINAL_GUARDS=""
            _CS_ACTIVE_EXPECTED_SIZE=""
            continue
        fi
    fi

    _JING_EXPECT_DELETE_PATH="$_norm_path"
    _JING_CONFIRMED_ACTION=""
    _JING_CONFIRMED_PATH=""
    _JING_LAST_LOG_ACTION=""
    _JING_LAST_LOG_DETAIL=""
    _MOLE_VALIDATION_REASON=""
    _MOLE_SAFE_REMOVE_FINAL_GUARD=""
    if [[ -n "$_CS_ACTIVE_PROCESS_PROBES" || -n "$_CS_ACTIVE_FINAL_GUARDS" ]]; then
        _MOLE_SAFE_REMOVE_FINAL_GUARD="_cs_final_sink_guard"
    fi
    _del_rc=0
    _needs_sudo=false
    [[ "$MODE" != "system" ]] || _needs_sudo=true
    MOLE_DRY_RUN=0 MOLE_DELETE_MODE=permanent MOLE_CURRENT_COMMAND=clean \
        mole_delete "$_norm_path" "$_needs_sudo" "$_req_stamp" || _del_rc=$?
    _MOLE_SAFE_REMOVE_FINAL_GUARD=""
    _JING_EXPECT_DELETE_PATH=""
    _CS_ACTIVE_PROCESS_PROBES=""
    _CS_ACTIVE_FINAL_GUARDS=""
    _CS_ACTIVE_EXPECTED_SIZE=""

    if mole_rc_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"; then
        exit "$MOLE_CLEAN_CANCEL_STATUS"
    fi
    if mole_rc_signal "$_del_rc"; then
        exit "$_del_rc"
    elif [[ $_del_rc -eq 124 ]]; then
        # Mole keeps the first timeout and would refuse every later item.
        MOLE_CLEAN_CANCEL_STATUS=0
        req_statuses[$_idx]="failed"
        req_reasons[$_idx]="timeout"
    elif [[ $_del_rc -eq 0 ]]; then
        if [[ -e "$_norm_path" || -L "$_norm_path" ]]; then
            req_statuses[$_idx]="failed"
            req_reasons[$_idx]="delete_failed"
        elif [[ "$_JING_CONFIRMED_ACTION" == "REMOVED" && "$_JING_CONFIRMED_PATH" == "$_norm_path" ]]; then
            req_statuses[$_idx]="deleted"
            req_reasons[$_idx]="ok"
            deleted_norm_paths+=("$_norm_path")
            files_cleaned=$((files_cleaned + 1))
            if [[ "$_lkb" =~ ^[0-9]+$ ]]; then
                total_size_cleaned=$((total_size_cleaned + _lkb))
            fi
        else
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="missing"
        fi
    else
        if [[ ! -e "$_norm_path" && ! -L "$_norm_path" ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="missing"
        elif [[ -n "$_CS_SINK_GUARD_REASON" ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="$_CS_SINK_GUARD_REASON"
        elif [[ $_del_rc -eq $MOLE_ERR_MUTABLE_PARENT || $_del_rc -eq $MOLE_ERR_SIP_PROTECTED || $_del_rc -eq $MOLE_ERR_PROTECTED_PATH ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="protected"
        elif _cs_is_protected_path "$_norm_path" ||
            [[ "$_JING_LAST_LOG_ACTION" == "SKIPPED" &&
                ("$_JING_LAST_LOG_DETAIL" == "whitelist" || "$_JING_LAST_LOG_DETAIL" == "protected") ]]; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="protected"
        elif [[ "$MODE" != "system" ]] &&
            { _mole_user_sink_refuses_on_ownership "$_norm_path" || [[ ! -w "$_parent_dir" ]] ||
                [[ "$_JING_LAST_LOG_ACTION" == "SKIPPED" && "$_JING_LAST_LOG_DETAIL" == "owned by another user" ]]; }; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="adminRequired"
        elif [[ "$_JING_LAST_LOG_DETAIL" == "live user cache" ||
            "$_JING_LAST_LOG_DETAIL" == "compiled model cache" ||
            "$_JING_LAST_LOG_DETAIL" == "active or unknown SQLite database" ||
            "$_JING_LAST_LOG_DETAIL" == "active or unknown download" ||
            "${_MOLE_VALIDATION_REASON:-}" == "live user cache" ||
            "${_MOLE_VALIDATION_REASON:-}" == "active or unknown SQLite database" ||
            "${_MOLE_VALIDATION_REASON:-}" == "active or unknown download" ]] ||
            { declare -F holds_compiled_model_cache > /dev/null 2>&1 && holds_compiled_model_cache "$_norm_path" 2> /dev/null; }; then
            req_statuses[$_idx]="skipped"
            req_reasons[$_idx]="running"
        elif [[ "$_JING_LAST_LOG_ACTION" == "FAILED" ]]; then
            req_statuses[$_idx]="failed"
            req_reasons[$_idx]="delete_failed"
        else
            _live_cache_rc=1
            if declare -F _mole_should_refuse_live_user_cache_path > /dev/null 2>&1; then
                _live_cache_rc=0
                _mole_should_refuse_live_user_cache_path "$_norm_path" || _live_cache_rc=$?
                if mole_rc_signal "$_live_cache_rc"; then
                    exit "$_live_cache_rc"
                fi
            fi
            if [[ $_live_cache_rc -eq 0 || $_live_cache_rc -eq 2 ]]; then
                req_statuses[$_idx]="skipped"
                req_reasons[$_idx]="running"
            elif [[ "$_JING_LAST_LOG_ACTION" == "SKIPPED" && "$_JING_LAST_LOG_DETAIL" == "identity changed" ]]; then
                req_statuses[$_idx]="skipped"
                req_reasons[$_idx]="changed"
            else
                _post_stamp=""
                _post_stamp="$(mole_deletion_identity "$_norm_path" 2> /dev/null || true)"
                if [[ -n "$_post_stamp" && "$_post_stamp" != "$_req_stamp" ]]; then
                    req_statuses[$_idx]="skipped"
                    req_reasons[$_idx]="changed"
                elif [[ -n "$_req_size" ]] && ! _cs_size_matches_expected "$_norm_path" "$_req_size"; then
                    req_statuses[$_idx]="skipped"
                    req_reasons[$_idx]="changed"
                else
                    req_statuses[$_idx]="failed"
                    req_reasons[$_idx]="delete_failed"
                fi
            fi
        fi
    fi
done

exit 0
