#!/bin/bash
# The upstream scripts are libraries when sourced. Never feed their terminal
# output to a parser. fd 3 is reserved for complete, NUL-terminated records.
# Library callers run this in their own subshell to contain Mole's globals,
# receipt discovery override and exit statuses.
jing_preview_uninstall_app() {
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
    if [[ ${JING_PREVIEW_SKIP_SIZES:-0} == 1 ]]; then
        get_path_size_kb() { printf '0\n'; }
    fi
    if [[ ${JING_PREVIEW_SKIP_SYSTEM:-0} == 1 ]]; then
        find_app_system_files() { return 0; }
    fi
    source "$(dirname "${BASH_SOURCE[0]}")/review.sh" || exit $?
    local embedded="" embedded_loaded=false
    MOLE_UNINSTALL_WITH_DATA=own
    app=$1
    [[ $app == /*.[aA][pP][pP] && -d "$app" && $app != *'|'* && $app != *[[:cntrl:]]* ]] || exit 64
    label=${app##*/}
    label=${label%.[aA][pP][pP]}
    bid=$(uninstall_resolve_eligible_bundle_id "$app" "") || { echo 'Protected or ineligible app' >&2; exit 77; }
    [[ $bid =~ ^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+$ ]] || { echo 'Missing or unsafe bundle identifier' >&2; exit 65; }
    selected_apps=("0|$app|$label|$bid|0|0|0")
    apps_data=("${selected_apps[@]}")
    running_apps=() sudo_apps=() brew_cask_apps=() blocked_apps=()
    manual_removal_apps=() leftover_notes=() app_details=()
    total_estimated_size=0
    _batch_scan_stage="" _batch_scan_app_name=""
    rc=0
    _batch_scan_app_details || rc=$?
    [[ $rc -eq 0 ]] || { echo "Scan failed during $_batch_scan_stage" >&2; exit "$rc"; }
    if [[ ${#app_details[@]} -ne 1 ]]; then
        block_reason=manualRemoval
        [[ ${#blocked_apps[@]} -eq 0 ]] || block_reason=officialUninstaller
        printf '%s\0' app "$app" "$bid" blocked "$block_reason" unknown >&3
        exit 0
    fi
    # Column order is locked to Vendor/Mole/REVISION, lib/uninstall/batch.sh.
    IFS='|' read -r name target effective kb encoded _ _ admin brew token _ systems _ sibling inode original _ plist _ <<< "${app_details[0]}"
    [[ $target == "$app" && $original == "$bid" ]] || exit 65
    _batch_selected_app_plan_matches "$app" "$inode" "$plist" || exit 65
    cask_is_single_app=false
    if [[ $brew == true && -n $token ]]; then
        target_lower=""
        mole_ascii_lowercase target_lower "$(basename "$app")"
        cask_shared_rc=1
        receipt_apps=""
        if declare -f brew_cask_token_app_names > /dev/null 2>&1 &&
            receipt_apps=$(brew_cask_token_app_names "$token" 2> /dev/null 3>&-) && [[ -n "$receipt_apps" ]]; then
            while IFS= read -r cask_app_line; do
                [[ -n "$cask_app_line" ]] || continue
                cand_lower=""
                mole_ascii_lowercase cand_lower "$cask_app_line"
                if [[ "$cand_lower" != "$target_lower" ]]; then
                    cask_shared_rc=0
                    break
                fi
            done <<< "$receipt_apps"
        elif declare -f _mole_brew_cask_info > /dev/null 2>&1; then
            cask_info="" cask_info_rc=0
            cask_info=$(_mole_brew_cask_info "$token" 2> /dev/null 3>&-) || cask_info_rc=$?
            if mole_rc_timeout_or_signal "$cask_info_rc"; then
                exit "$cask_info_rc"
            elif [[ $cask_info_rc -ne 0 ]]; then
                cask_shared_rc=2
            else
                in_apps=false parsed_app_count=0
                re_tagged='^(.*\.[aA][pP][pP])[[:space:]]+\([aA][pP][pP]\)$'
                re_bare='^(.*\.[aA][pP][pP])$'
                while IFS= read -r cask_app_line; do
                    if [[ "$cask_app_line" == "==> "* ]]; then
                        case "$cask_app_line" in
                            "==> Apps"* | "==> Artifacts"*) in_apps=true ;;
                            *) in_apps=false ;;
                        esac
                        continue
                    fi
                    trimmed="${cask_app_line#"${cask_app_line%%[![:space:]]*}"}"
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
                    cand_lower=""
                    mole_ascii_lowercase cand_lower "$cand"
                    if [[ "$cand_lower" != "$target_lower" ]]; then
                        cask_shared_rc=0
                        break
                    fi
                done <<< "$cask_info"
                [[ $parsed_app_count -gt 0 ]] || cask_shared_rc=2
            fi
        else
            cask_shared_rc=2
        fi
        [[ $cask_shared_rc -eq 1 ]] && cask_is_single_app=true
    fi
    # Execution-only side channel. Never add fields to the preview stream.
    if [[ -n "${JING_PREVIEW_CASK_META_FILE:-}" ]]; then
        cask_state=none
        if [[ "$brew" == true && -n "$token" ]]; then
            case "$cask_shared_rc" in
                0) cask_state=shared ;;
                1) cask_state=single ;;
                *) cask_state=unverifiable ;;
            esac
        fi
        printf '%s|%s\n' "$cask_state" "$token" > "$JING_PREVIEW_CASK_META_FILE" || exit 1
    fi
    status=immediate
    [[ $sibling == none ]] || status=sharedDataKept
    [[ $admin != true ]] || status=adminRequired
    [[ $cask_is_single_app != true ]] || status=homebrew
    [[ ${#running_apps[@]} -eq 0 ]] || status=running
    printf '%s\0' app "$app" "$bid" recommended "$status" "$kb" >&3
    for column in related system; do
        code=$encoded
        [[ $column != system ]] || code=$systems
        [[ -n $code ]] || continue
        rows=$(decode_file_list "$code" "$name") || exit $?
        while IFS= read -r file; do
            [[ -n $file ]] || continue
            policy=recommended reason=personalData
            case "$file" in
                "$HOME/Library/Caches/"*) kind=cache ;;
                "$HOME/Library/Logs/"*) kind=log ;;
                "$HOME/Library/Preferences/"*) kind=settings ;;
                "$HOME/Library/"*Containers/*) kind=container ;;
                "$HOME/Library/Application Support/"*) kind=data ;;
                *) kind=other ;;
            esac
            # Mole also discovers per-user Darwin caches outside HOME.
            if [[ $column == system || ( $file != "$HOME/"* &&
                ! ${file%/*} =~ ^(/private)?/var/folders/[^/]+/[^/]+/[CT]$ ) ]]; then
                kind=helper
                if [[ $sibling != none ]]; then
                    policy=blocked reason=shared
                else
                    policy=review reason=adminRequired
                fi
            elif [[ $sibling != none ]]; then
                policy=blocked reason=shared
            elif _uninstall_disposable_leftover "$file"; then
                policy=recommended reason=disposable
            else
                jing_review_personal_data "$file" "$effective" "$app" || exit $?
            fi
            amount=unknown
            if [[ ${JING_PREVIEW_SKIP_SIZES:-0} != 1 ]] && ! mole_sizing_would_ask_for_app_data "$file"; then
                amount=$(get_path_size_kb "$file") || amount=unknown
            fi
            printf '%s\0' "$kind" "$file" "$bid" "$policy" "$reason" "$amount" >&3
        done <<< "$rows"
    done
}

if [[ "${JING_PREVIEW_LIBRARY_ONLY:-0}" == 1 && "${BASH_SOURCE[0]}" != "$0" ]]; then
    [[ $EUID -ne 0 && ${HOME:-} == /* && $HOME != / ]] || return 77
    if ! declare -F _batch_scan_app_details >/dev/null; then
        mole_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../Vendor/Mole" && pwd)" || return 1
        export MOLE_DELETE_MODE=trash MOLE_CURRENT_COMMAND=uninstall HOMEBREW_NO_AUTO_UPDATE=1
        source "$mole_root/bin/uninstall.sh" || return $?
    fi
    return 0
fi

set -euo pipefail
if [[ "${1:-}" == clean && "${2:-}" == system ]]; then
    _re_dotdot='(^|/)\.\.?(/|$)'
    [[ $EUID -eq 0 && ${JING_USER_HOME:-} == /* && $JING_USER_HOME != / &&
        "$JING_USER_HOME" != *[[:cntrl:]]* && ! "$JING_USER_HOME" =~ $_re_dotdot &&
        -d "$JING_USER_HOME" && ! -L "$JING_USER_HOME" ]] || exit 77
    export HOME="${JING_USER_HOME%/}"
    [[ -n "$HOME" && "$HOME" != / ]] || exit 77
else
    [[ $EUID -ne 0 && ${HOME:-} == /* && $HOME != / ]] || exit 77
fi
exec 3>&1 1>&2
export MOLE_DRY_RUN=1 HOMEBREW_NO_AUTO_UPDATE=1
mole_root="$(cd "$(dirname "$0")/../Vendor/Mole" && pwd)"
case "${1:-}" in
clean)
    if [[ "${2:-user}" == system ]]; then
        [[ $EUID -eq 0 ]] || exit 77
        source "$mole_root/../../Engine/privileged.sh"
        _jing_mole_bin_dir="$mole_root/bin"
        _jing_mole_src_body="$(/usr/bin/awk '
            NR <= 15 && $0 == "if [[ \"$EUID\" -eq 0 ]]; then" { skip_euid = 1; next }
            skip_euid && $0 == "fi" { skip_euid = 0; next }
            skip_euid { next }
            $0 == "SCRIPT_DIR=\"$(cd \"$_mole_dir\" && pwd)\"" { print "SCRIPT_DIR=\"$_jing_mole_bin_dir\""; next }
            $0 == "if [[ \"${BASH_SOURCE[0]}\" == \"$0\" ]]; then" { skip_main = 1; next }
            skip_main && $0 == "fi" { skip_main = 0; next }
            skip_main { next }
            { print }
        ' "$mole_root/bin/clean.sh")"
        eval "$_jing_mole_src_body"
        unset _jing_mole_src_body _jing_mole_bin_dir
        jing_privileged_overrides
        trap 'declare -F cleanup_temp_files > /dev/null 2>&1 && cleanup_temp_files 2> /dev/null || true' EXIT
        SYSTEM_CLEAN=true
        DRY_RUN=true
        export MOLE_DRY_RUN=1
        adopt_sudo_session() { return 0; }
        check_tcc_permissions() { :; }
        start_legacy_analyzer_cache_sweep() { :; }
        MOLE_USER_HOME="$HOME"
        load_mole_whitelist "$HOME" || exit 1
        CLEAN_PREVIEW_FINAL_FILE=$(create_temp_file)
        start_cleanup
        start_section "System"
        rc=0
        clean_deep_system || rc=$?
        end_section
        [[ $rc -eq 0 && ${MOLE_CLEAN_CANCEL_STATUS:-0} -eq 0 ]] || exit 1
    else
        source "$mole_root/bin/clean.sh"
        # Do not replace an existing CLI preview, adopt sudo or run permission probes.
        adopt_sudo_session() { return 1; }
        check_tcc_permissions() { :; }
        start_legacy_analyzer_cache_sweep() { :; }
        CLEAN_PREVIEW_FINAL_FILE=$(create_temp_file)
        start_cleanup
        case "${2:-user}" in
            user)
                start_section "User essentials"
                rc=0
                clean_user_essentials || rc=$?
                if [[ $rc -eq 0 && ${MOLE_CLEAN_CANCEL_STATUS:-0} -eq 0 ]]; then
                    clean_finder_metadata || rc=$?
                fi
                end_section
                [[ $rc -eq 0 && ${MOLE_CLEAN_CANCEL_STATUS:-0} -eq 0 ]] || exit 1
                ;;
            full)
                source "$mole_root/../../Engine/running-bridge.sh"
                jing_install_running_hooks
                rc=0
                perform_cleanup || rc=$?
                [[ $rc -eq 0 ]] || exit "$rc"
                source "$mole_root/../../Engine/purge-bridge.sh"
                jing_source_mole_purge_lib "$mole_root"
                jing_emit_purge_targets_to_ledger ""
                source "$mole_root/../../Engine/installer-bridge.sh"
                jing_emit_installer_targets_to_ledger "" || exit "$?"
                jing_prioritize_review_sections_in_ledger || exit "$?"
                ;;
            *) exit 64 ;;
        esac
    fi
    [[ -f "$CLEAN_PREVIEW_LEDGER_FILE" ]] || exit 1
    if [[ ${3:-} == --apply && $2 == user ]]; then
        source "$mole_root/../../Engine/review.sh"
        jing_review
    elif [[ ${2:-} == full ]]; then
        jing_clean_records=$(create_temp_file)
        emit_deduplicated_dry_run_ledger > "$jing_clean_records"
        cat "$jing_clean_records" >&3
        jing_emit_running_locked_records "$jing_clean_records" >&3
    else
        emit_deduplicated_dry_run_ledger >&3
    fi
    ;;
uninstall)
    export MOLE_DELETE_MODE=trash MOLE_CURRENT_COMMAND=uninstall
    source "$mole_root/bin/uninstall.sh"
    jing_preview_uninstall_app "$2"
    ;;
*) exit 64 ;;
esac
