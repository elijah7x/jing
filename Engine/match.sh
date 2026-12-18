# Override only the CLI's fuzzy name matcher. Keep the upstream inventory,
# review, live sibling checks and execution phases together.
match_apps_by_name() {
    local wanted row path hit
    selected_apps=()
    for wanted in "$@"; do
        hit=""
        for row in "${apps_data[@]}"; do
            IFS='|' read -r _ path _ <<< "$row"
            [[ $path == "$wanted" ]] || continue
            hit=$row
            break
        done
        if [[ -z $hit || -L $wanted ]] || mole_identity_in_list "$hit" "${selected_apps[@]+"${selected_apps[@]}"}"; then
            echo 'Missing, repeated or ineligible app. Run jing uninstall --list again.' >&2
            selected_apps=()
            return 0
        fi
        selected_apps+=("$hit")
    done
}
