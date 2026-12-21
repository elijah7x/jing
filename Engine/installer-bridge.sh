#!/bin/bash
# Source at global scope so Bash 3.2 keeps Mole's readonly and declared arrays.
if [[ -z ${_JING_INSTALLER_LIB_LOADED:-} ]]; then
    _jing_installer_body=$(/usr/bin/awk '
        BEGIN {
            n = split("_installer_zip_escape_basename _installer_resolve_cmd_path is_installer_zip handle_candidate_file installer_scan_errors_are_permission_only scan_installers_in_path scan_all_installers get_source_display installer_display_text format_installer_display collect_installers installer_file_stat installer_file_size_bytes", names, " ")
            for (i = 1; i <= n; i++) wanted[names[i] "() {"] = i
        }
        $0 == "readonly INSTALLER_SCAN_MAX_DEPTH_DEFAULT=2" { depth++; print; next }
        $0 == "readonly INSTALLER_SCAN_PATHS=(" { paths++; block = ")"; print; next }
        $0 == "if command -v zipinfo > /dev/null 2>&1; then" { zip++; block = "fi"; print; next }
        $0 in wanted {
            if (block || wanted[$0] != ++functions) exit 1
            block = "}"
            print
            next
        }
        block {
            if ($0 == block) { block = ""; ends++ }
            else if (/^[^[:space:]#]/ && !/^elif command -v unzip /) exit 1
            print
            next
        }
        /^readonly (MAX_ZIP_ENTRIES|INSTALLER_EXIT_INCOMPLETE|INSTALLER_EXIT_SCAN_FAILED)=[0-9]+$/ ||
        /^(INSTALLER_SCAN_FAILURE_PATH|_INSTALLER_ZIP_LIST_ARG_REPLY|_INSTALLER_CMD_PATH_REPLY)=""$/ ||
        /^ZIP_LIST_CMD=\(\)$/ ||
        /^declare -a (INSTALLER_PATHS|INSTALLER_SIZES|INSTALLER_SOURCES|DISPLAY_NAMES)=\(\)$/ {
            if (seen[$0]++) exit 1
            config++
            print
        }
        END {
            if (depth != 1 || paths != 1 || zip != 1 || config != 11 ||
                functions != n || ends != n + 2 || block) exit 1
        }
    ' "${BASH_SOURCE[0]%/*}/../Vendor/Mole/bin/installer.sh") || return 1
    eval "$_jing_installer_body" || return 1
    unset _jing_installer_body
    _JING_INSTALLER_LIB_LOADED=1
fi

_jing_installer_allowed() {
    local p="$1" rc=0
    [[ "$p" == /* && "$p" != *[[:cntrl:]]* && -f "$p" && ! -L "$p" ]] || return 1
    is_path_whitelisted "$p" || rc=$?
    [[ $rc == 1 ]]
}

_jing_record_installer_guard() {
    local norm_path="$1" meta_file="$2"
    printf '%s\0' "$norm_path" _jing_installer_final_guard >> "$meta_file"
}

jing_prioritize_review_sections_in_ledger() {
    [[ -n "${CLEAN_PREVIEW_LEDGER_FILE:-}" && -s "$CLEAN_PREVIEW_LEDGER_FILE" && ! -L "$CLEAN_PREVIEW_LEDGER_FILE" ]] || return 0
    local tmp perl_bin="${MO_TIMEOUT_PERL_BIN:-}"
    tmp=$(create_temp_file) || return 1
    if [[ -z "$perl_bin" || ! -x "$perl_bin" ]]; then
        perl_bin=$(command -v perl 2> /dev/null || true)
    fi
    if [[ -n "$perl_bin" && -x "$perl_bin" ]]; then
        # shellcheck disable=SC2016
        "$perl_bin" -e '
            use strict;
            use warnings;
            binmode STDIN;
            binmode STDOUT;
            local $/ = "\0";
            my (@priority, @normal);
            RECORD: while (defined(my $identity = <STDIN>)) {
                my @record = ($identity);
                for (1 .. 5) {
                    my $field = <STDIN>;
                    last RECORD unless defined $field;
                    push @record, $field;
                }
                my $section = $record[4];
                chomp $section;
                if ($section eq "Installers" || $section eq "Project purge") {
                    push @priority, \@record;
                } else {
                    push @normal, \@record;
                }
            }
            for my $rec (@priority, @normal) {
                print @$rec;
            }
        ' < "$CLEAN_PREVIEW_LEDGER_FILE" > "$tmp" || { rm -f -- "$tmp"; return 1; }
    else
        local normal_tmp identity size_kb count size_known section path
        normal_tmp=$(create_temp_file) || { rm -f -- "$tmp"; return 1; }
        while IFS= read -r -d '' identity &&
            IFS= read -r -d '' size_kb &&
            IFS= read -r -d '' count &&
            IFS= read -r -d '' size_known &&
            IFS= read -r -d '' section &&
            IFS= read -r -d '' path; do
            if [[ "$section" == "Installers" || "$section" == "Project purge" ]]; then
                printf '%s\0%s\0%s\0%s\0%s\0%s\0' \
                    "$identity" "$size_kb" "$count" "$size_known" "$section" "$path" >> "$tmp" || { rm -f -- "$tmp" "$normal_tmp"; return 1; }
            else
                printf '%s\0%s\0%s\0%s\0%s\0%s\0' \
                    "$identity" "$size_kb" "$count" "$size_known" "$section" "$path" >> "$normal_tmp" || { rm -f -- "$tmp" "$normal_tmp"; return 1; }
            fi
        done < "$CLEAN_PREVIEW_LEDGER_FILE"
        cat "$normal_tmp" >> "$tmp" || { rm -f -- "$tmp" "$normal_tmp"; return 1; }
        rm -f -- "$normal_tmp"
    fi
    cat "$tmp" > "$CLEAN_PREVIEW_LEDGER_FILE" || { rm -f -- "$tmp"; return 1; }
    rm -f -- "$tmp"
}

jing_emit_installer_targets_to_ledger() {
    # Dynamic scope restores the previous section even on an early return.
    local CURRENT_SECTION='Installers'
    local meta_file="${1:-}" rc=0 p bytes kb known
    collect_installers > /dev/null || rc=$?
    case "$rc" in
        0) ;;
        1) return 0 ;;
        *)
            printf 'installer-bridge: installer scan failed (exit %s, path=%s)\n' \
                "$rc" "${INSTALLER_SCAN_FAILURE_PATH:-unknown}" >&2
            return "$rc"
            ;;
    esac
    for p in ${INSTALLER_PATHS[@]+"${INSTALLER_PATHS[@]}"}; do
        _jing_installer_allowed "$p" || continue
        if [[ -n "$meta_file" ]]; then
            _cs_normalize_path "$p" || return 1
            _jing_record_installer_guard "$_CS_NORM_PATH" "$meta_file" || return 1
        fi
        kb=0 known=false
        if bytes=$(/usr/bin/stat -f '%z' "$p" 2> /dev/null) && [[ "$bytes" =~ ^[0-9]+$ ]]; then
            kb=$(( (bytes + 1023) / 1024 ))
            known=true
        fi
        append_dry_run_cleanup_target "$p" "$kb" 1 "$known" || return $?
    done
}

_jing_installer_final_guard() {
    local target="$1" path guard expected_bytes="${_CS_ACTIVE_EXPECTED_SIZE:-}" bytes
    [[ -f "${INSTALLER_META_FILE:-}" && ! -L "$INSTALLER_META_FILE" ]] || return 1
    [[ "$expected_bytes" =~ ^[0-9]+$ ]] || return 1
    while IFS= read -r -d '' path && IFS= read -r -d '' guard; do
        [[ "$path" == "$target" ]] || continue
        [[ "$guard" == _jing_installer_final_guard ]] || return 1
        _jing_installer_allowed "$target" || return 1
        bytes=$(/usr/bin/stat -f '%z' "$target" 2> /dev/null) || return 1
        [[ "$bytes" == "$expected_bytes" ]] || return 1
        return 0
    done < "$INSTALLER_META_FILE"
    return 1
}
