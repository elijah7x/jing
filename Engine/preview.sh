#!/bin/bash
# The upstream scripts are libraries when sourced. Never feed their terminal
# output to a parser. fd 3 is reserved for complete, NUL-terminated records.
set -euo pipefail
[[ $EUID -ne 0 && $HOME == /* && $HOME != / ]] || exit 77
exec 3>&1 1>&2
export MOLE_DRY_RUN=1 MOLE_DELETE_MODE=trash HOMEBREW_NO_AUTO_UPDATE=1
mole_root="$(cd "$(dirname "$0")/../Vendor/Mole" && pwd)"
case "${1:-}" in
clean)
    source "$mole_root/bin/clean.sh"
    # Do not replace an existing CLI preview, adopt sudo or run permission probes.
    adopt_sudo_session() { return 1; }
    check_tcc_permissions() { :; }
    start_legacy_analyzer_cache_sweep() { :; }
    CLEAN_PREVIEW_FINAL_FILE=$(create_temp_file)
    start_cleanup
    case "${2:-user}" in
        user)
            # User essentials also includes emptying Trash and Mail downloads.
            # Those are separate, non-default review surfaces in Jing.
            clean_trash() { :; }
            _clean_recent_items() { :; }
            _clean_mail_downloads() { :; }
            start_section "User essentials"
            rc=0
            clean_user_essentials || rc=$?
            end_section
            [[ $rc -eq 0 && ${MOLE_CLEAN_CANCEL_STATUS:-0} -eq 0 ]] || exit 1
            ;;
        full)
            rc=0
            perform_cleanup || rc=$?
            [[ $rc -eq 0 ]] || exit "$rc"
            ;;
        *) exit 64 ;;
    esac
    [[ -f "$CLEAN_PREVIEW_LEDGER_FILE" ]] || exit 1
    if [[ ${3:-} == --apply && $2 == user ]]; then
        source "$mole_root/../../Engine/review.sh"
        jing_review
    else
        emit_deduplicated_dry_run_ledger >&3
    fi
    ;;
uninstall)
    source "$mole_root/bin/uninstall.sh"
    export MOLE_CURRENT_COMMAND=uninstall
    MOLE_UNINSTALL_WITH_DATA=0
    app=$2
    [[ $app == /*.app && -d "$app" && ! -L "$app" && $app != *'|'* && $app != *[[:cntrl:]]* ]] || exit 64
    label=${app##*/}
    label=${label%.app}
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
        printf '%s\0' app "$app" "$bid" blocked manualRemoval unknown >&3
        exit 0
    fi
    # Column order is locked to Vendor/Mole/REVISION, lib/uninstall/batch.sh.
    IFS='|' read -r name target effective kb encoded _ _ admin brew token _ systems _ sibling inode original _ plist _ <<< "${app_details[0]}"
    [[ $target == "$app" && $original == "$bid" ]] || exit 65
    _batch_selected_app_plan_matches "$app" "$inode" "$plist" || exit 65
    status=immediate
    [[ $sibling == none ]] || status=sharedDataKept
    [[ $brew != true ]] || status=homebrew
    [[ $admin != true ]] || status=adminRequired
    [[ ${#running_apps[@]} -eq 0 ]] || status=running
    printf '%s\0' app "$app" "$bid" recommended "$status" "$kb" >&3
    for column in related system; do
        code=$encoded
        [[ $column != system ]] || code=$systems
        [[ -n $code ]] || continue
        rows=$(decode_file_list "$code" "$name")
        while IFS= read -r file; do
            [[ -n $file ]] || continue
            policy=review reason=personalData
            case "$file" in
                "$HOME/Library/Caches/"*) kind=cache ;;
                "$HOME/Library/Logs/"*) kind=log ;;
                "$HOME/Library/Preferences/"*) kind=settings ;;
                "$HOME/Library/"*Containers/*) kind=container ;;
                "$HOME/Library/Application Support/"*) kind=data ;;
                *) kind=other ;;
            esac
            if [[ $column == system || $file != "$HOME/"* ]]; then
                kind=helper policy=blocked reason=system
            elif [[ $sibling != none || $file == "$HOME/Library/Group Containers/"* ]]; then
                policy=blocked reason=shared
            elif _uninstall_disposable_leftover "$file"; then
                policy=recommended reason=disposable
            fi
            amount=unknown
            if ! mole_sizing_would_ask_for_app_data "$file"; then
                amount=$(get_path_size_kb "$file") || amount=unknown
            fi
            printf '%s\0' "$kind" "$file" "$bid" "$policy" "$reason" "$amount" >&3
        done <<< "$rows"
    done
    ;;
*) exit 64 ;;
esac
