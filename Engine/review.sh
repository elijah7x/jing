# Called with the effective id and embedded-id cache local to jing_preview_uninstall_app.
jing_review_personal_data() {
    local file=$1 id=$2 app=$3 leaf own rc=0
    policy=review reason=personalData
    [[ "$id" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9_-]+)+$ ]] || return 0
    if ! _uninstall_own_identifier_data "$file" "$id" "$embedded"; then
        [[ $embedded_loaded == false && -d "$app" ]] || return 0
        mole_ascii_lowercase leaf "${file##*/}"
        mole_ascii_lowercase own "$id"
        [[ "$leaf" == "$own."?* ]] || return 0
        embedded_loaded=true
        embedded=$(_mole_uninstall_embedded_bundle_ids "$app" "$id" 2>/dev/null) || rc=$?
        if mole_rc_signal "$rc"; then return "$rc"; fi
        [[ $rc -eq 0 ]] || embedded=""
        _uninstall_own_identifier_data "$file" "$id" "$embedded" || return 0
    fi
    if ! _uninstall_data_preselect_holdback "$file"; then policy=recommended; fi
}

# Sourced only after a successful user scan. Paths never come from user input.
# Use Mole's Trash sink rather than the permanent sink used by mo clean.
jing_allowed() {
    local path=$1
    [[ -O "$path" && ! -L "$path" && ( -f "$path" || -d "$path" ) ]] || return 1
    [[ "$path" != *[[:cntrl:]]* && ! -L "$HOME/Library" ]] || return 1
    case "${path%/*}" in
        "$HOME/Library/Caches")
            [[ ! -L "$HOME/Library/Caches" ]] || return 1
            _user_cache_delete_guard "$path" || return 1
            _user_cache_final_guard "$path" || return 1 ;;
        "$HOME/Library/Logs"|"$HOME/Library/Logs/DiagnosticReports")
            [[ ! -L "$HOME/Library/Logs" && ! -L "${path%/*}" && "$path" != "$HOME/Library/Logs/mole" ]] || return 1 ;;
        *) return 1 ;;
    esac
    # Reuse whitelist, live owner, SQLite, download and compiled-model guards.
    local _MOLE_DRY_RUN_TARGET_PREVALIDATED=false
    record_dry_run_cleanup_target "$path" 0 1 false || return 1
}

jing_review() {
    [[ -t 0 && -t 3 && "$DRY_RUN" == true ]] || return 77
    local ledger key kb count known section path covered stamp answer n expected
    local -a paths=() identities=() chosen=()
    ledger=$(create_temp_file) || return 1
    emit_deduplicated_dry_run_ledger > "$ledger" || return 1
    while IFS= read -r -d '' key && IFS= read -r -d '' kb &&
        IFS= read -r -d '' count && IFS= read -r -d '' known &&
        IFS= read -r -d '' section && IFS= read -r -d '' path && IFS= read -r -d '' covered; do
        [[ -z "$covered" && $key == inode:* ]] || continue
        jing_allowed "$path" || continue
        stamp=$(mole_deletion_identity "$path") || continue
        [[ "inode:${stamp%:*}" == "$key" ]] || continue
        paths+=("$path")
        identities+=("$stamp")
        [[ $known == true ]] || kb="?"
        printf '[%s] %s KiB  %s\n' "${#paths[@]}" "$kb" "$path"
    done < "$ledger"
    if [[ ${#paths[@]} -eq 0 ]]; then echo 'No eligible items.'; return 0; fi
    printf '移到废纸篓的编号（空格分隔，回车取消） '
    IFS= read -r answer || return 1
    [[ -n $answer ]] || return 0
    [[ "$answer" =~ ^[0-9\ ]+$ ]] || return 64
    local seen=" "
    for n in $answer; do
        [[ "$n" =~ ^[1-9][0-9]{0,7}$ && $n -le ${#paths[@]} ]] || return 64
        [[ $seen != *" $n "* ]] || continue
        seen+="$n "
        chosen+=("$((n-1))")
        printf '  %s\n' "${paths[n-1]}"
    done
    [[ ${#chosen[@]} -gt 0 ]] || return 0
    printf '确认将以上 %s 项移到废纸篓，输入 TRASH 继续 ' "${#chosen[@]}"
    IFS= read -r answer || return 1
    [[ "$answer" == TRASH ]] || return 0
    load_mole_whitelist "$HOME" || return 1
    log_operation_session_end clean "$files_cleaned" "$total_size_cleaned"
    MOLE_DRY_RUN=0 log_operation_session_start clean
    files_cleaned=0
    total_size_cleaned=0
    local failed=0 moved=0
    for n in "${chosen[@]}"; do
        path=${paths[n]}
        expected=${identities[n]}
        local _JING_CONFIRMED_TRASH_PATH=""
        if jing_allowed "$path" && [[ $(mole_deletion_identity "$path") == "$expected" ]] &&
            MOLE_DRY_RUN=0 MOLE_DELETE_MODE=trash mole_delete "$path" false "$expected" &&
            [[ "$_JING_CONFIRMED_TRASH_PATH" == "$path" && ! -e "$path" && ! -L "$path" ]]; then
            printf '已移入废纸篓  %s\n' "$path"
            moved=$((moved + 1))
            files_cleaned=$moved
        else
            log_operation clean SKIPPED "$path" "guard denied or trash failed"
            printf '未移动，请重新检查文件状态和权限  %s\n' "$path" >&2
            failed=$((failed + 1))
        fi
    done
    printf '已移动 %d 项，未移动 %d 项\n' "$moved" "$failed"
    [[ $failed -eq 0 ]]
}
