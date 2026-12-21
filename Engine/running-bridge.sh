#!/bin/bash
# Observe actual tri-state probes during dry runs. Never call a cleaner or
# append a cleanup target here. The execution pass consumes only the raw vetoes.
_jing_running_capture() {
    local double="//" single="/"
    local section="$1" app="$2" p parent physical lower
    shift 2
    mole_ascii_lowercase lower "$app"
    case "$lower" in
        *feishu*|*lark*) app=飞书; section=Communication ;;
        *wechat*) app=微信; section=Communication ;;
        *wecom*|*weworkmac*) app=企业微信; section=Communication ;;
        slack|*.slack*) app=Slack; section=Communication ;;
        discord|*.discord*) app=Discord; section=Communication ;;
        teams|*microsoft*teams*) app=Teams; section=Communication ;;
        ardia|com.ardia.browser) app=Ardia; section='App caches' ;;
        company.thebrowser.browser|arc) app=Arc ;;
        company.thebrowser.dia|dia) app=Dia ;;
        *.dove|dove) app=Dove ;;
        *.zed|zed) app=Zed ;;
        *chrome*) app=Chrome ;;
        *edge*) app=Edge ;;
        *brave*) app=Brave ;;
        *firefox*) app=Firefox ;;
        *browseros*) app=BrowserOS ;;
        *vscode*|*visual*studio*code*) app='VS Code' ;;
        *nowledge*mem*) app='Nowledge Mem' ;;
        *browserclaw*) app=BrowserClaw ;;
        *cursor*) app=Cursor ;;
        *obsidian*) app=Obsidian ;;
        *notion*) app=Notion ;;
        *figma*) app=Figma ;;
        *simulator*) app=Simulator ;;
        *xcode*) app=Xcode ;;
        *claude*) app=Claude ;;
        *codex*) app=Codex ;;
        *) app=${app##*.} ;;
    esac
    [[ -n "$app" && "$section$app" != *[[:cntrl:]]* ]] || return 0
    # Mole passes shell-expanded arguments, followed by a non-path label.
    # Never re-expand a literal filename containing shell metacharacters.
    for p in "$@"; do
        while [[ "$p" == *//* ]]; do p="${p//$double/$single}"; done
        p=${p%/}
        [[ "$p" == /* && "$p" != *[[:cntrl:]]* && -r "$p" && ! -L "$p" ]] || continue
        parent=${p%/*}
        physical=$(cd -P "$parent" 2>/dev/null && pwd -P) || continue
        [[ "$physical" == "$parent" && -w "$parent" ]] || continue
        is_path_whitelisted "$p" && continue
        should_protect_path "$p" && continue
        holds_compiled_model_cache "$p" && continue
        _mole_user_sink_refuses_on_ownership "$p" && continue
        printf '%s\0%s\0%s\0' "$section" "$app" "$p" >> "$JING_RUNNING_RAW_FILE" || return 1
    done
    return 0
}

_jing_observe_probe() {
    local result=0 i
    "$_jing_probe" || result=$?
    [[ $result == 0 ]] || return "$result"
    # The upstream callers have already selected physical profiles and roots.
    if [[ ${_jing_scope:-} == browsers && ${#_jing_browser_targets[@]} -gt 0 ]]; then
        case "$_jing_probe" in
            is_google_chrome_running|is_chromium_running|is_brave_browser_running)
                _jing_running_capture "${CURRENT_SECTION:-Browsers}" "${busy_reason% started}" "${_jing_browser_targets[@]}" ;;
        esac
    elif [[ ${_jing_scope:-} == feishu && $_jing_probe == feishu_or_lark_running ]]; then
        if [[ ${#cache_paths[@]} -gt 0 ]]; then
            _jing_running_capture Communication 飞书 "${cache_paths[@]}"
        fi
    elif [[ ${_jing_scope:-} == messaging ]]; then
        for ((i=0; i<${#root_pairs[@]}; i+=2)); do
            _jing_running_capture Communication "$family" "${root_pairs[i]}"
        done
    elif [[ ${_jing_scope:-} == guarded && $_jing_probe == "$_jing_owner_probe" ]]; then
        if [[ ${#_jing_targets[@]} -gt 0 ]]; then
            _jing_running_capture "${CURRENT_SECTION:-App caches}" "$_jing_family" "${_jing_targets[@]}"
        fi
    fi
    return 0
}

jing_install_running_hooks() {
    local fn def
    JING_RUNNING_RAW_FILE="${1:-}"
    if [[ -z "$JING_RUNNING_RAW_FILE" ]]; then
        JING_RUNNING_RAW_FILE=$(create_temp_file) || return 1
    fi
    for fn in clean_browsers mole_cleanup_targets_exist is_google_chrome_running app_support_dir_in_use \
        mole_clean_process_guard clean_feishu_service_worker_caches _clean_messaging_container_roots \
        _user_safe_clean_process_guarded _dev_safe_clean_process_guarded \
        _mole_should_refuse_live_user_cache_path _mole_user_cache_owner_process_state _user_cache_root_held_by_singleton; do
        def=$(declare -f "$fn") || return 1
        eval "_jing_orig_$def" || return 1
    done
    # Some browsers stop before the guarded cleaner. Retain the exact
    # expanded batch Mole just checked, only within clean_browsers.
    clean_browsers() {
        local _jing_scope=browsers
        local -a _jing_browser_targets=()
        _jing_orig_clean_browsers "$@"
    }
    mole_cleanup_targets_exist() {
        if [[ ${_jing_scope:-} == browsers ]]; then
            _jing_browser_targets=()
            case "${1:-}" in
                "$HOME/Library/Caches/Google/Chrome/"*|"$HOME/Library/Application Support/Google/Chrome/"*|                "$HOME/Library/Caches/Chromium/"*|"$HOME/Library/Caches/BraveSoftware/Brave-Browser/"*)
                    _jing_browser_targets=("$@") ;;
                "$HOME/Library/Caches/Firefox/"*|"$HOME/Library/Application Support/Firefox/Profiles/"*)
                    if [[ ${firefox_state:-2} == 0 ]]; then
                        _jing_running_capture "${CURRENT_SECTION:-Browsers}" Firefox "$@"
                    fi ;;
            esac
        fi
        _jing_orig_mole_cleanup_targets_exist "$@"
    }
    is_google_chrome_running() {
        _jing_orig_is_google_chrome_running "$@" || return $?
        if [[ ${_jing_scope:-} == browsers && ${chrome_support_has_targets:-false} == true ]]; then
            _jing_running_capture "${CURRENT_SECTION:-Browsers}" Chrome "${_jing_browser_targets[@]}"
        fi
        return 0
    }
    mole_clean_process_guard() {
        local _jing_probe="$1"
        shift
        _jing_orig_mole_clean_process_guard _jing_observe_probe "$@"
    }
    clean_feishu_service_worker_caches() {
        local _jing_scope=feishu
        _jing_orig_clean_feishu_service_worker_caches "$@"
    }
    _clean_messaging_container_roots() {
        local _jing_scope=messaging
        _jing_orig__clean_messaging_container_roots "$@"
    }
    # Includes mole_safe_clean_app_cache and _clean_ardia_browser_caches,
    # both of which delegate their eligible leaves to the dev guard.
    _dev_safe_clean_process_guarded() {
        local _jing_scope=guarded _jing_owner_probe="$1" _jing_family="$2"
        local -a _jing_targets=("${@:4}")
        _jing_orig__dev_safe_clean_process_guarded "$@"
    }
    _user_safe_clean_process_guarded() {
        local _jing_scope=guarded _jing_owner_probe="$1" _jing_family="$2"
        local -a _jing_targets=("${@:4}")
        _jing_orig__user_safe_clean_process_guarded "$@"
    }
    _mole_should_refuse_live_user_cache_path() {
        local _jing_cache_path="$1"
        _jing_orig__mole_should_refuse_live_user_cache_path "$@"
    }
    _mole_user_cache_owner_process_state() {
        _jing_orig__mole_user_cache_owner_process_state "$@" || return $?
        if [[ -n ${_jing_cache_path:-} ]]; then
            _jing_running_capture "${CURRENT_SECTION:-App caches}" "$1" "$_jing_cache_path"
        fi
        return 0
    }
    _user_cache_root_held_by_singleton() {
        local _jing_singleton_root="$1"
        _jing_orig__user_cache_root_held_by_singleton "$@"
    }
    app_support_dir_in_use() {
        _jing_orig_app_support_dir_in_use "$@" || return $?
        # Mole also refuses unreadable locks and unknown process state.
        # Only a lock naming a confirmed live PID supplies display evidence.
        local link pid
        if [[ -n ${_jing_singleton_root:-} && -L "$1/SingletonLock" ]]; then
            link=$(readlink "$1/SingletonLock" 2>/dev/null) || return 0
            pid=${link##*-}
            if [[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 0 ]] &&
                { kill -0 "$pid" 2>/dev/null || ps -p "$pid" >/dev/null 2>&1; }; then
                _jing_running_capture "${CURRENT_SECTION:-App caches}" "${_jing_singleton_root##*/}" "$_jing_singleton_root"
            fi
        fi
        return 0
    }
}

jing_emit_running_locked_records() {
    local double="//" single="/"
    local key kb count known section p covered app paths depth id ancestor
    local seen=$'\n' emitted=$'\n' ids=$'\n'
    while IFS= read -r -d '' key && IFS= read -r -d '' kb && IFS= read -r -d '' count &&
        IFS= read -r -d '' known && IFS= read -r -d '' section && IFS= read -r -d '' p &&
        IFS= read -r -d '' covered; do
        while [[ "$p" == *//* ]]; do p="${p//$double/$single}"; done
        seen+="${p%/}"$'\n'
        ids+="$key"$'\n'
    done < "$1"
    paths=$(create_temp_file) || return 1
    while IFS= read -r -d '' section && IFS= read -r -d '' app && IFS= read -r -d '' p; do
        [[ "$p" == /* && "$p$app$section" != *[[:cntrl:]]* ]] || continue
        while [[ "$p" == *//* ]]; do p="${p//$double/$single}"; done
        p=${p%/}
        [[ "$seen" != *$'\n'"$p"$'\n'* ]] || continue
        seen+="$p"$'\n'
        depth=${p//[^\/]/}
        printf '%d\t%s\t%s\t%s\n' "${#depth}" "$p" "$section" "$app"
    done < "$JING_RUNNING_RAW_FILE" | LC_ALL=C sort -n > "$paths" || return 1
    while IFS=$'\t' read -r depth p section app; do
        [[ -e "$p" && ! -L "$p" ]] || continue
        is_path_whitelisted "$p" && continue
        mole_path_identity "$p" id
        [[ "$id" == inode:* && "$ids" != *$'\n'"$id"$'\n'* ]] || continue
        ids+="$id"$'\n'
        ancestor=${p%/*}
        covered=""
        while [[ -n "$ancestor" ]]; do
            if [[ "$emitted" == *$'\n'"$ancestor"$'\n'* ]]; then covered="$ancestor"; fi
            ancestor=${ancestor%/*}
        done
        emitted+="$p"$'\n'
        kb=$(get_path_size_kb "$p") || kb=""
        known=true
        if [[ ! "$kb" =~ ^[0-9]+$ ]]; then kb=0; known=false; fi
        printf '%s\0' "running:$app" "$kb" 1 "$known" "$section" "$p" "$covered"
    done < "$paths"
}
