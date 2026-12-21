#!/bin/bash
# Sourced only for full cleanup. Keep Mole's project rules and identity checks.
# Load upstream project.sh at top-level (NOT inside a function!) because Bash 3.2
# treats `readonly` / `declare` inside a function as function-local.
if [[ -z "${_JING_PURGE_LIB_LOADED:-}" ]]; then
    _jing_purge_bridge_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    _jing_purge_mole_root="${MOLE_ROOT:-${mole_root:-$_jing_purge_bridge_dir/../Vendor/Mole}}"
    PROJECT_LIB_DIR="$_jing_purge_mole_root/lib/clean"
    # eval sees this bridge as BASH_SOURCE. Supply the module directory just
    # before the upstream prologue resolves it. Suppress only the eager load.
    _jing_purge_body=$(/usr/bin/awk '
        /^PROJECT_LIB_DIR=/ { print "_mole_dir=\"$PROJECT_LIB_DIR\"" }
        $0 == "load_purge_config" { skipped++; next }
        { print }
        END { if (skipped != 1) exit 1 }
    ' "$PROJECT_LIB_DIR/project.sh") || return 1
    eval "$_jing_purge_body" || return 1
    unset _jing_purge_body _jing_purge_bridge_dir _jing_purge_mole_root
    save_discovered_paths() { return 0; }
    _JING_PURGE_LIB_LOADED=1
fi

jing_source_mole_purge_lib() {
    local _PURGE_DISCOVERY_SILENT=1
    load_purge_config || return 1
}

_jing_purge_allowed() {
    local p="$1" scratch="${1%/*}" rc=0
    [[ "$p" == /* && "$p" != *[[:cntrl:]]* && -d "$p" && ! -L "$p" ]] || return 1
    # Skip cloud-synced targets by default: upstream mo purge requires an explicit
    # cross-device warning confirmation before deleting inside synced folders.
    if declare -F mole_purge_is_cloud_synced_path >/dev/null && mole_purge_is_cloud_synced_path "$p"; then
        return 1
    fi
    if declare -F should_protect_path >/dev/null && should_protect_path "$p"; then
        return 1
    fi
    is_path_whitelisted "$p" || rc=$?
    [[ $rc == 1 ]] || return 1
    if declare -F is_swiftpm_build_output_artifact >/dev/null && is_swiftpm_build_output_artifact "$p"; then
        is_path_whitelisted "$scratch" && return 1
        if [[ ${scratch##*/} == index-build ]]; then
            is_path_whitelisted "${scratch%/*}" && return 1
        fi
    fi
    return 0
}

JING_PURGE_ACTIVE_ROOTS=()

# Use upstream Mole targets, prune dirs, and project indicators for home probes and scans.
# BSD stat exposes st_flags, which Perl's portable lstat tuple omits.
_jing_purge_walk() {
    local targets_list="" prunes_list="" markers_list="" item
    for item in "${PURGE_TARGETS[@]+"${PURGE_TARGETS[@]}"}"; do
        targets_list+="${targets_list:+$'\x1f'}$item"
    done
    for item in "${PURGE_WALK_PRUNE_DIRS[@]+"${PURGE_WALK_PRUNE_DIRS[@]}"}"; do
        prunes_list+="${prunes_list:+$'\x1f'}$item"
    done
    for item in "${MOLE_PURGE_PROJECT_INDICATORS[@]+"${MOLE_PURGE_PROJECT_INDICATORS[@]}"}" \
        "${MOLE_PURGE_MONOREPO_INDICATORS[@]+"${MOLE_PURGE_MONOREPO_INDICATORS[@]}"}" \
        Podfile Pipfile setup.py setup.cfg tox.ini noxfile.py build.gradle.kts \
        settings.gradle settings.gradle.kts lakefile.lean lakefile.toml; do
        markers_list+="${markers_list:+$'\x1f'}$item"
    done
    JING_WALK_TARGETS="$targets_list" \
        JING_WALK_PRUNES="$prunes_list" \
        JING_WALK_MARKERS="$markers_list" \
        /usr/bin/perl - "$@" <<'PERL'
use strict;
use warnings;
my ($mode, $deadline, $start, @roots) = @ARGV;
exit($mode eq 'xcode' ? 1 : 0) if time >= $deadline;
$SIG{ALRM} = sub { exit($mode eq 'xcode' ? 1 : 0) };
my $remaining = $deadline - time;
alarm($remaining > 0 ? $remaining : 1);
my %target = map { $_ => 1 } grep { length } split /\x1f/, ($ENV{JING_WALK_TARGETS} // '');
my %prune  = map { $_ => 1 } grep { length } split /\x1f/, ($ENV{JING_WALK_PRUNES}  // '');
my %marker = map { $_ => 1 } grep { length } split /\x1f/, ($ENV{JING_WALK_MARKERS} // '');
my %xcode = map { $_ => 1 } qw(Build Index.noindex Index Logs ModuleCache.noindex
    CompilationCache.noindex SDKStatCaches.noindex SymbolCache.noindex
    SDKExplicitPrecompiledModules SourcePackages info.plist);

sub local_paths {
    my @out;
    while (@_) {
        my @batch = splice @_, 0, 96;
        open my $stat, '-|', '/usr/bin/stat', '-f', '%f', @batch or next;
        my @flags = <$stat>;
        close $stat or next;
        next unless @flags == @batch;
        for my $p (@batch) {
            my $f = shift @flags;
            push @out, $p if $f =~ /^\d+$/ && !($f & 0x40000000);
        }
    }
    return @out;
}

sub relocated {
    my ($dir, $names) = @_;
    return unless $names->{Build} && $names->{'info.plist'};
    return if grep { !$xcode{$_} } keys %$names;
    my $file = "$dir/info.plist";
    return unless !-l "$dir/Build" && -d _ && !-l $file && -f _ && -s _ <= 65535;
    return unless local_paths("$dir/Build", $file) == 2;
    open my $plist, '-|', '/usr/bin/plutil', '-extract', 'WorkspacePath', 'raw', $file or return;
    my $workspace = do { local $/; <$plist> };
    close $plist or return;
    return defined $workspace && $workspace =~ m{^/.*\.(?:xcodeproj|xcworkspace)$};
}

sub xcode_only {
    my ($dir) = @_;
    opendir my $dh, $dir or return;
    my %names = map { $_ => 1 } grep { $_ ne '.' && $_ ne '..' } readdir $dh;
    closedir $dh or return;
    return relocated($dir, \%names);
}

sub walk {
    my ($dir, $depth) = @_;
    exit($mode eq 'xcode' ? 1 : 0) if time >= $deadline;
    return if $dir =~ m{/Library/Developer/Xcode/DerivedData(?:/|$)};
    opendir my $dh, $dir or return;
    my %names = map { $_ => 1 } grep { $_ ne '.' && $_ ne '..' } readdir $dh;
    closedir $dh or return;
    my $project = grep { $marker{$_} || /\.(?:csproj|fsproj|vbproj|sln)$/i } keys %names;
    return 1 if $mode eq 'probe' && $project;
    if ($mode eq 'scan' && $depth && relocated($dir, \%names)) {
        print "$depth\t$dir\n";
        return;
    }
    return if $depth >= ($mode eq 'probe' ? 2 : 6);
    my @children;
    for my $name (keys %names) {
        next if $name =~ /[[:cntrl:]]/;
        if ($mode eq 'home') {
            next if $target{$name} || $prune{$name};
            next if $name =~ /^(?:Library|Applications|Movies|Music|Pictures|Public)$/;
            next if $name =~ /^(?:dropbox|onedrive|google drive|(?:my drive|box|box sync|mega|megasync|nutstore|nutstore files|坚果云|我的坚果云)$)/i;
        }
        next if $prune{$name};
        next if !$target{$name} && $name =~ /^\./ && $name ne '.lake';
        my $p = "$dir/$name";
        push @children, $p if !-l $p && -d _;
    }
    for my $p (local_paths(@children)) {
        if ($mode eq 'home') { print "$p\n"; next }
        my ($name) = $p =~ m{([^/]+)$};
        if ($target{$name}) {
            return 1 if $mode eq 'probe';
            next if $p =~ m{/Library/Developer/Xcode/DerivedData(?:/|$)};
            my $is_venv = ($name eq 'venv' || $name eq '.venv') && -f "$p/pyvenv.cfg";
            my $is_lake_build = $name eq 'build' && $dir =~ m{/\.lake$};
            if ($project || $name eq 'node_modules' || $is_venv || $is_lake_build
                || ($name eq 'DerivedData' && xcode_only($p))) {
                print scalar($depth + 1), "\t$p\n";
                next;
            }
            next unless $name eq 'build' || $name eq 'bin' || $name eq 'vendor';
        }
        return 1 if walk($p, $depth + 1);
    }
    return;
}

for my $root (local_paths(@roots)) {
    exit(xcode_only($root) ? 0 : 1) if $mode eq 'xcode';
    print "$root\n" if walk($root, $start) && $mode eq 'probe';
}
exit 1 if $mode eq 'xcode';
PERL
}

_jing_purge_discover_roots() {
    local root physical name home_list probes deadline=${1:-$(($(get_epoch_seconds) + 15))}
    local -a roots=("${PURGE_SEARCH_PATHS[@]+"${PURGE_SEARCH_PATHS[@]}"}") inspect=() seen=()
    JING_PURGE_ACTIVE_ROOTS=()
    for name in www dev Projects GitHub Code Workspace Repos Development Developer \
        .codex/worktrees .claude/worktrees .t3/worktrees; do
        root="$HOME/$name"
        [[ -d "$root" && ! -L "$root" ]] && roots+=("$root")
    done
    home_list=$(_jing_purge_walk home "$deadline" 0 "$HOME") || return 1
    while IFS= read -r root; do
        [[ -n "$root" ]] && _jing_purge_allowed "$root" && inspect+=("$root")
    done <<< "$home_list"
    probes=$(_jing_purge_walk probe "$deadline" 0 "${inspect[@]+"${inspect[@]}"}") || return 1
    while IFS= read -r root; do
        [[ -z "$root" ]] || roots+=("$root")
    done <<< "$probes"
    for root in "${roots[@]+"${roots[@]}"}"; do
        root=${root%/}
        _jing_purge_allowed "$root" || continue
        physical=$(cd -P "$root" && /bin/pwd -P) || continue
        _jing_purge_allowed "$physical" || continue
        for name in "${seen[@]+"${seen[@]}"}"; do
            [[ "$physical" != "$name" ]] || continue 2
        done
        seen+=("$physical")
        JING_PURGE_ACTIVE_ROOTS+=("$physical")
    done
}

_jing_purge_node_old() {
    /usr/bin/perl - "$1" <<'PERL'
use strict;
use warnings;
my $dir = shift;
my $cutoff = time - 7776000;
my $found = 0;
for my $name (qw(.package-lock.json .modules.yaml .yarn-integrity .yarn-state.yml)) {
    my @s = lstat "$dir/$name";
    if (!@s) { next if $!{ENOENT}; exit 1 }
    next unless -f _;
    exit 1 if $s[9] >= $cutoff;
    $found = 1;
}
exit 1 unless $found;
for my $name (qw(index HEAD logs/HEAD)) {
    my @s = stat "$dir/../.git/$name";
    if (!@s) { next if $!{ENOENT} || $!{ENOTDIR}; exit 1 }
    exit 1 if $s[9] >= $cutoff;
}
PERL
}

_jing_purge_managed_git() {
    local hit="$1"
    [[ ! -L "$hit" ]] || return 1
    # Only ignore 0-byte regular .git markers; never delete SwiftPM/Cargo checkout repositories.
    [[ -f "$hit" && ! -s "$hit" ]]
}

_jing_purge_artifact_safety_guard() (
    local target="$1" hit repo rel i manifest
    _jing_hits=$(create_temp_file) || exit 1
    trap 'rm -f -- "${_jing_hits:-}"' EXIT
    _jing_purge_allowed "$target" || exit 1
    [[ "$target" != */Library/Developer/Xcode/DerivedData &&
        "$target" != */Library/Developer/Xcode/DerivedData/* ]] || exit 1
    for manifest in Cargo.toml go.mod pom.xml build.gradle build.gradle.kts Package.swift pyproject.toml; do
        [[ ! -L "$target/$manifest" && ! -f "$target/$manifest" ]] || exit 1
    done
    if [[ "${target##*/}" == node_modules ]]; then
        _jing_purge_node_old "$target" || exit 1
    fi
    run_with_timeout 3 /usr/bin/find "$target" \
        \( -name .git -prune -print0 \) -o \( -name '*-keypair.json' -print0 \) > "$_jing_hits" || exit 1
    while IFS= read -r -d '' hit; do
        [[ "$hit" == */.git ]] && _jing_purge_managed_git "$hit" || exit 1
    done < "$_jing_hits"

    repo="${target%/*}"
    for ((i=0; i<128; i++)); do
        if [[ -e "$repo/.git" || -L "$repo/.git" ]]; then
            rel=${target#"$repo"/}
            repo=${repo:-/}
            unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_LITERAL_PATHSPECS \
                GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS
            export GIT_OPTIONAL_LOCKS=0
            run_with_timeout 3 /usr/bin/git -c core.fsmonitor=false --git-dir="$repo/.git" \
                --work-tree="$repo" -C "$repo" ls-files -z -- ":(top,literal,icase)$rel" > "$_jing_hits" || exit 1
            [[ ! -s "$_jing_hits" ]] || exit 1
            break
        fi
        [[ -n "$repo" ]] || break
        repo="${repo%/*}"
    done
    exit 0
)

# Decompose SwiftPM packaged scratch dirs and .lake/build via upstream rules,
# apply both upstream protection (LaunchAgent, running project, node_modules edits,
# authored content) and safety guards, and resume rejected build/bin/vendor branches.
_jing_purge_collect() {
    local depth p root cand expanded prot_rc kept_any base
    _jing_purge_walk scan "$deadline" "$@" > "$_jing_work/level-$1" || return 1
    while IFS=$'\t' read -r depth p; do
        root=""
        for cand in "${JING_PURGE_ACTIVE_ROOTS[@]+"${JING_PURGE_ACTIVE_ROOTS[@]}"}"; do
            if [[ "$p" == "$cand/"* ]]; then
                root="$cand"
                break
            fi
        done
        [[ -n "$root" ]] || continue
        expanded=$(emit_purge_candidate_or_swiftpm_outputs "$p" "$root" "$deadline" 2> /dev/null) || continue
        kept_any=0
        while IFS= read -r cand; do
            [[ -n "$cand" ]] || continue
            if ! _jing_purge_artifact_safety_guard "$cand"; then
                continue
            fi
            prot_rc=0
            is_protected_purge_artifact "$cand" "$deadline" || prot_rc=$?
            [[ $prot_rc -le 128 ]] || return "$prot_rc"
            if [[ $prot_rc == 1 ]]; then
                printf '%s\n' "$cand" >> "$_jing_work/eligible" || return 1
                kept_any=1
            fi
        done <<< "$expanded"
        base="${p##*/}"
        if [[ $kept_any -eq 0 && ($base == build || $base == bin || $base == vendor) && $depth -lt 6 ]]; then
            _jing_purge_collect "$depth" "$p" || return 1
        fi
    done < "$_jing_work/level-$1"
}

_jing_purge_scan() (
    _jing_work=$(create_temp_dir) || exit 1
    trap 'rm -rf -- "${_jing_work:-}"' EXIT
    : > "$_jing_work/eligible" || exit 1
    _jing_purge_collect 0 "${JING_PURGE_ACTIVE_ROOTS[@]+"${JING_PURGE_ACTIVE_ROOTS[@]}"}" || exit 1
    filter_nested_artifacts < "$_jing_work/eligible" > "$1"
)

jing_discover_purge_artifacts() {
    local deadline=$(($(get_epoch_seconds) + 15))
    _jing_purge_discover_roots "$deadline" || return 1
    _jing_purge_scan "$1"
}

_jing_purge_snapshot() {
    _mole_snapshot_path_identity "$1" || return 1
    snapshot+=("$_MOLE_PATH_SNAPSHOT_PARENT" "$_MOLE_PATH_SNAPSHOT_PARENT_ID" "$_MOLE_PATH_SNAPSHOT_TARGET_ID")
}

_jing_record_purge_guard() {
    local p="$1" root physical
    local -a snapshot=()
    [[ ${#JING_PURGE_ACTIVE_ROOTS[@]} -gt 0 ]] || _jing_purge_discover_roots || return 1
    for root in "${JING_PURGE_ACTIVE_ROOTS[@]+"${JING_PURGE_ACTIVE_ROOTS[@]}"}"; do
        [[ "$p" == "$root/"* ]] || continue
        snapshot=("$root")
        _jing_purge_snapshot "$root" || continue
        physical=$(cd -P "$root" && /bin/pwd -P) || continue
        snapshot+=("$physical")
        _jing_purge_snapshot "$physical" || continue
        _jing_purge_snapshot "$p" || continue
        [[ "$_MOLE_PATH_SNAPSHOT_PARENT" == "$physical" ||
            "$_MOLE_PATH_SNAPSHOT_PARENT" == "$physical/"* ]] || continue
        printf '%s\0' "$p" _jing_purge_final_guard "${snapshot[@]}" >> "$2" || return 1
        return 0
    done
    return 1
}

jing_emit_purge_targets_to_ledger() {
    local items p kb known CURRENT_SECTION='Project purge'
    items=$(create_temp_file) || return 1
    jing_discover_purge_artifacts "$items" || return 1
    while IFS= read -r p; do
        [[ -d "$p" && ! -L "$p" ]] || continue
        kb=$(get_path_size_kb "$p") || kb=""
        known=true
        if [[ ! "$kb" =~ ^[0-9]+$ ]]; then
            kb=0
            known=false
        elif [[ "$kb" -lt 1024 ]]; then
            continue
        fi
        if [[ -n ${1:-} ]]; then
            _cs_normalize_path "$p"
            p="$_CS_NORM_PATH"
            _jing_record_purge_guard "$p" "$1" || continue
        fi
        append_dry_run_cleanup_target "$p" "$kb" 1 "$known" || return 1
    done < "$items"
}

_jing_purge_final_guard() {
    local target="$1" path_key guard field value rc=0 root
    local -a snapshot=()
    [[ -n ${PURGE_META_FILE:-} && -f "$PURGE_META_FILE" && ! -L "$PURGE_META_FILE" ]] || return 1
    [[ ${#JING_PURGE_ACTIVE_ROOTS[@]} -gt 0 ]] || _jing_purge_discover_roots || return 1
    while IFS= read -r -d '' path_key; do
        IFS= read -r -d '' guard && [[ "$guard" == _jing_purge_final_guard ]] || return 1
        snapshot=()
        for ((field=0; field<11; field++)); do
            IFS= read -r -d '' value && [[ -n "$value" ]] || return 1
            snapshot+=("$value")
        done
        [[ "$path_key" == "$target" ]] || continue
        for root in "${JING_PURGE_ACTIVE_ROOTS[@]+"${JING_PURGE_ACTIVE_ROOTS[@]}"}"; do
            [[ "$root" == "${snapshot[0]}" && "$target" == "$root/"* ]] || continue
            _jing_purge_allowed "$target" || return 1
            _jing_purge_artifact_safety_guard "$target" || return 1
            rc=0
            is_protected_purge_artifact "$target" || rc=$?
            [[ $rc -le 128 ]] || return "$rc"
            [[ $rc == 1 ]] || return 1
            _mole_path_matches_identity "${snapshot[@]:0:4}" || return 1
            _mole_path_matches_identity "${snapshot[@]:4:4}" || return 1
            _mole_path_matches_identity "$target" "${snapshot[@]:8:3}" || return 1
            return 0
        done
        return 1
    done < "$PURGE_META_FILE"
    return 1
}
