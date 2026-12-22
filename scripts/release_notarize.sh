#!/usr/bin/env bash
# Local Release signing, ULMO DMG packaging, Apple notarization, stapling,
# and optional install script for Jing (arm64, Developer ID Application,
# Hardened Runtime, secure TSA timestamp).
#
# Artifacts are written strictly outside the Git repository root under:
#   <artifacts_root>/jing/<ver>-<build>/       (DerivedData, DMG staging, dSYMs, notary receipt/log)
#   <artifacts_root>/Jing-<ver>-<build>.dmg
# Default <artifacts_root>: <repo_parent>/local-packages
#
# Never runs git commit, git tag, git push, or gh release, and never force-quits
# or launches Jing.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage:
  scripts/release_notarize.sh [options]

Options:
  --check-only             Run preflight checks (tools, clean tree, project.yml, entitlements,
                           artifact root) and exit 0 without building.
  --skip-notarize          Build, sign, and create/sign the ULMO DMG locally without calling
                           notarytool, stapler, or spctl.
  --no-wait                Submit the signed app archive for notarization without waiting,
                           save the submission receipt, and print follow-up commands (the
                           DMG is not created yet).
  --allow-dirty            Bypass the clean Git working tree check.
  --install                After notarization and stapling succeed, back up any existing
                           /Applications/Jing.app and atomically install the notarized+stapled
                           Jing.app (refuses if Jing is running; never force-quits or launches).
  --release-version <ver>  Override JING_RELEASE_VERSION (X.Y.Z, X.Y.Z-preview.N, or X.Y.Z-beta.N,
                           where X.Y.Z is MARKETING_VERSION).
  --notary-profile <name>  Override NOTARY_PROFILE keychain profile for xcrun notarytool
                           (default: Notarize).
  --team-id <team>         Override JING_TEAM_ID Apple Developer Team ID
                           (default: 5WF7HRPLRX).
  -h, --help               Show this help message.

Environment variables:
  NOTARY_PROFILE           Keychain profile name for xcrun notarytool (default: Notarize).
  JING_RELEASE_VERSION     Release version override when --release-version is not passed.
  JING_TEAM_ID             Apple Developer Team ID (default: 5WF7HRPLRX).
  JING_SIGNING_IDENTITY    Optional explicit Developer ID Application SHA-1 or full name.
                           Otherwise auto-resolves the single valid identity for the team.
  JING_ALLOW_DIRTY         Set to 1 to bypass the clean Git working tree check (default: 0).
  JING_ARTIFACTS_ROOT      Optional absolute path strictly outside the Git repo root
                           (default: <repo_parent>/local-packages).
EOF
}

check_only=0
skip_notarize=0
wait_for_notarization=1
allow_dirty=0
do_install=0
cli_notary_profile=""
cli_team_id=""
cli_release_version=""

if [[ "${JING_ALLOW_DIRTY:-0}" == "1" ]]; then
    allow_dirty=1
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check-only)
            check_only=1
            shift
            ;;
        --skip-notarize)
            skip_notarize=1
            shift
            ;;
        --no-wait)
            wait_for_notarization=0
            shift
            ;;
        --allow-dirty)
            allow_dirty=1
            shift
            ;;
        --install)
            do_install=1
            shift
            ;;
        --release-version)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "ERROR: --release-version requires a non-empty value." >&2
                usage >&2
                exit 2
            fi
            cli_release_version="$2"
            shift 2
            ;;
        --release-version=*)
            cli_release_version="${1#--release-version=}"
            if [[ -z "$cli_release_version" ]]; then
                echo "ERROR: --release-version requires a non-empty value." >&2
                usage >&2
                exit 2
            fi
            shift
            ;;
        --notary-profile)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "ERROR: --notary-profile requires a non-empty value." >&2
                usage >&2
                exit 2
            fi
            cli_notary_profile="$2"
            shift 2
            ;;
        --notary-profile=*)
            cli_notary_profile="${1#--notary-profile=}"
            if [[ -z "$cli_notary_profile" ]]; then
                echo "ERROR: --notary-profile requires a non-empty value." >&2
                usage >&2
                exit 2
            fi
            shift
            ;;
        --team-id)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "ERROR: --team-id requires a non-empty value." >&2
                usage >&2
                exit 2
            fi
            cli_team_id="$2"
            shift 2
            ;;
        --team-id=*)
            cli_team_id="${1#--team-id=}"
            if [[ -z "$cli_team_id" ]]; then
                echo "ERROR: --team-id requires a non-empty value." >&2
                usage >&2
                exit 2
            fi
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ "$skip_notarize" -eq 1 && "$wait_for_notarization" -eq 0 ]]; then
    echo "ERROR: --skip-notarize and --no-wait cannot be combined." >&2
    exit 2
fi
if [[ "$do_install" -eq 1 && "$skip_notarize" -eq 1 ]]; then
    echo "ERROR: --install cannot be used with --skip-notarize." >&2
    exit 2
fi
if [[ "$do_install" -eq 1 && "$wait_for_notarization" -eq 0 ]]; then
    echo "ERROR: --install cannot be used with --no-wait." >&2
    exit 2
fi
if [[ "$check_only" -eq 1 && "$wait_for_notarization" -eq 0 ]]; then
    echo "ERROR: --check-only cannot be combined with --no-wait." >&2
    exit 2
fi
if [[ "$check_only" -eq 1 && "$do_install" -eq 1 ]]; then
    echo "ERROR: --check-only cannot be combined with --install." >&2
    exit 2
fi

team_id="${cli_team_id:-${JING_TEAM_ID:-5WF7HRPLRX}}"
notary_profile="${cli_notary_profile:-${NOTARY_PROFILE:-Notarize}}"

if [[ -z "$team_id" ]]; then
    echo "ERROR: JING_TEAM_ID must not be empty." >&2
    exit 2
fi
if [[ "$skip_notarize" -eq 0 && -z "$notary_profile" ]]; then
    echo "ERROR: NOTARY_PROFILE must not be empty unless --skip-notarize is set." >&2
    exit 2
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$script_dir/.." && pwd -P)"
entitlements_path="$repo_root/Jing/Jing.entitlements"
dest_app="/Applications/Jing.app"

work_dir=""
staging_app=""
prev_app=""

cleanup() {
    local rc=$?
    if [[ -n "${prev_app:-}" && -e "$prev_app" && ! -e "$dest_app" && ! -L "$dest_app" ]]; then
        mv "$prev_app" "$dest_app" 2>/dev/null || true
    fi
    if [[ -n "${staging_app:-}" && -e "$staging_app" ]]; then
        rm -rf "$staging_app" 2>/dev/null || true
    fi
    if [[ -n "${work_dir:-}" && -d "$work_dir" ]]; then
        rm -rf "$work_dir"
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

require_tool() {
    local tool="$1"
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "ERROR: Required tool not found in PATH: $tool" >&2
        exit 1
    fi
}

check_jing_not_running() {
    if pgrep -f '/Jing.app/Contents/MacOS/Jing$' >/dev/null 2>&1; then
        echo "ERROR: Jing is currently running. Quit Jing before installing (this script never force-quits)." >&2
        exit 1
    fi
}

resolve_developer_id_identity() {
    local target_team="$1"
    local identities_output
    if ! identities_output="$(security find-identity -v -p codesigning 2>&1)"; then
        echo "ERROR: security find-identity failed:" >&2
        printf '%s\n' "$identities_output" >&2
        return 1
    fi

    python3 - "$target_team" "$identities_output" <<'PY'
import re
import sys

team_id = sys.argv[1]
output = sys.argv[2]
pattern = re.compile(
    r'^\s*\d+\)\s+([0-9A-Fa-f]{40})\s+"Developer ID Application:.*\('
    + re.escape(team_id)
    + r'\)"\s*$'
)
matches = {}
for line in output.splitlines():
    match = pattern.match(line)
    if match:
        sha1 = match.group(1).upper()
        matches.setdefault(sha1, line.strip())

if len(matches) == 0:
    sys.stderr.write(
        f"ERROR: No valid 'Developer ID Application' identity found for team {team_id}.\n"
    )
    sys.exit(1)
if len(matches) > 1:
    sys.stderr.write(
        f"ERROR: Multiple 'Developer ID Application' identities found for team {team_id}; "
        "set JING_SIGNING_IDENTITY explicitly:\n"
    )
    for line in matches.values():
        sys.stderr.write(f"  {line}\n")
    sys.exit(1)

print(next(iter(matches.keys())))
PY
}

read_json_field() {
    local json_path="$1"
    local field_name="$2"
    python3 - "$json_path" "$field_name" <<'PY'
import json
import sys

path, field = sys.argv[1], sys.argv[2]
try:
    with open(path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
    val = data.get(field, "")
    if isinstance(val, str):
        print(val)
except Exception:
    pass
PY
}

# Preflight (1): Required CLI tools.
required_tools=(git python3 xcodegen xcodebuild codesign security diskutil lipo shasum ditto)
if [[ "$skip_notarize" -eq 0 ]]; then
    required_tools+=(xcrun spctl)
fi
if [[ "$do_install" -eq 1 ]]; then
    required_tools+=(pgrep)
fi
for tool in "${required_tools[@]}"; do
    require_tool "$tool"
done
if [[ ! -x /usr/libexec/PlistBuddy ]]; then
    echo "ERROR: /usr/libexec/PlistBuddy not found or not executable." >&2
    exit 1
fi

# Preflight (2): Clean Git working tree unless explicitly allowed.
if [[ "$allow_dirty" -ne 1 ]]; then
    dirty_status="$(git -C "$repo_root" status --porcelain)"
    if [[ -n "$dirty_status" ]]; then
        echo "ERROR: Working tree is not clean; commit or stash changes before releasing (or pass --allow-dirty / set JING_ALLOW_DIRTY=1):" >&2
        printf '%s\n' "$dirty_status" >&2
        exit 1
    fi
fi

# Preflight (3): Parse and validate project.yml version and bundle metadata.
project_meta="$(python3 - "$repo_root/project.yml" "${cli_release_version:-${JING_RELEASE_VERSION:-}}" <<'PY'
import re
import sys
from pathlib import Path

project_path = Path(sys.argv[1])
release_override = sys.argv[2]
if not project_path.is_file():
    sys.stderr.write(f"ERROR: project.yml not found: {project_path}\n")
    sys.exit(1)

project_text = project_path.read_text(encoding="utf-8")

SEMVER_CORE_RE = re.compile(
    r"\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\Z"
)
POSITIVE_INT_RE = re.compile(r"\A[1-9][0-9]*\Z")
EXPECTED_BUNDLE_ID = "com.elijah7x.Jing"
EXPECTED_RELEASE_SETTING = "$(MARKETING_VERSION)"


def extract_yaml_setting(key):
    pattern = re.compile(
        r"\A[ \t]*"
        + re.escape(key)
        + r"[ \t]*:[ \t]*(?:"
        + r'"(?P<dval>[^"]*)"'
        + r"|'(?P<sval>[^']*)'"
        + r"|(?P<uval>[^#\"']*?)"
        + r")[ \t]*(?:#.*)?\Z"
    )
    matches = []
    for raw_line in project_text.splitlines():
        match = pattern.match(raw_line)
        if match:
            value = match.group("dval")
            if value is None:
                value = match.group("sval")
            if value is None:
                value = match.group("uval")
            matches.append(value.strip())
    if len(matches) == 0:
        sys.stderr.write(f"ERROR: Could not find {key} in project.yml\n")
        sys.exit(1)
    if len(matches) > 1:
        sys.stderr.write(f"ERROR: Found multiple {key} entries in project.yml\n")
        sys.exit(1)
    return matches[0]


bundle_id = extract_yaml_setting("PRODUCT_BUNDLE_IDENTIFIER")
version = extract_yaml_setting("MARKETING_VERSION")
project_release = extract_yaml_setting("JING_RELEASE_VERSION")
build = extract_yaml_setting("CURRENT_PROJECT_VERSION")

if bundle_id != EXPECTED_BUNDLE_ID:
    sys.stderr.write(
        f"ERROR: PRODUCT_BUNDLE_IDENTIFIER ({bundle_id!r}) does not match expected {EXPECTED_BUNDLE_ID!r}\n"
    )
    sys.exit(1)

if not SEMVER_CORE_RE.fullmatch(version):
    sys.stderr.write(
        f"ERROR: MARKETING_VERSION must be strict X.Y.Z without leading zeros: {version!r}\n"
    )
    sys.exit(1)

if not POSITIVE_INT_RE.fullmatch(build):
    sys.stderr.write(
        f"ERROR: CURRENT_PROJECT_VERSION must be a positive integer without leading zeros: {build!r}\n"
    )
    sys.exit(1)

if project_release != EXPECTED_RELEASE_SETTING:
    sys.stderr.write(
        f"ERROR: JING_RELEASE_VERSION in project.yml must remain {EXPECTED_RELEASE_SETTING!r} "
        f"(got {project_release!r}); pass --release-version at release time\n"
    )
    sys.exit(1)

release_version = release_override or version
if release_version != version and not re.fullmatch(
    re.escape(version) + r"-(?:preview|beta)\.[1-9][0-9]*", release_version
):
    sys.stderr.write(
        f"ERROR: Release version ({release_version}) must be '{version}', "
        f"'{version}-preview.<N>', or '{version}-beta.<N>' (N >= 1, no leading zero)\n"
    )
    sys.exit(1)

print(f"{bundle_id}\t{version}\t{release_version}\t{build}")
PY
)"
IFS=$'\t' read -r expected_bundle_id version release_version build_number <<< "$project_meta"

# Preflight (3a): Validate bilingual release notes. Local builds may still use [Unreleased].
changelog_target="$release_version"
if [[ "$skip_notarize" -eq 1 ]] && ! grep -qF "## [$release_version]" "$repo_root/CHANGELOG.md"; then
    changelog_target="Unreleased"
fi
(cd "$repo_root" && python3 scripts/build_changelog.py --check "$changelog_target")

# Preflight (3b): Validate HEAD version tag against the release version.
expected_tag="v${release_version}"
released_commit="$(git -C "$repo_root" rev-parse --verify --quiet "refs/tags/$expected_tag^{commit}" || true)"
if [[ -n "$released_commit" && "$released_commit" != "$(git -C "$repo_root" rev-parse HEAD)" ]]; then
    echo "ERROR: $expected_tag is already released from another commit; step the version with scripts/bump_version.py patch." >&2
    exit 1
fi
head_tags_raw="$(git -C "$repo_root" tag --points-at HEAD 2>/dev/null || true)"
has_any_tag=0
has_v_tag=0
while IFS= read -r tag; do
    if [[ -z "$tag" ]]; then
        continue
    fi
    has_any_tag=1
    if [[ "$tag" == v* ]]; then
        has_v_tag=1
        if [[ "$tag" != "$expected_tag" ]]; then
            echo "ERROR: HEAD tag '$tag' does not match expected '$expected_tag' (release version $release_version)." >&2
            exit 1
        fi
    fi
done <<< "$head_tags_raw"
if [[ "$has_any_tag" -eq 0 ]]; then
    echo "WARNING: HEAD has no Git tag (expected '$expected_tag' for a tagged release)." >&2
elif [[ "$has_v_tag" -eq 0 ]]; then
    echo "WARNING: HEAD has no 'v*' Git tag (expected '$expected_tag' for a tagged release)." >&2
fi

# Preflight (4): Verify Jing/Jing.entitlements exists.
if [[ ! -f "$entitlements_path" || ! -s "$entitlements_path" ]]; then
    echo "ERROR: Entitlements file missing or empty: $entitlements_path" >&2
    exit 1
fi

# Preflight (5): Resolve and validate artifacts root strictly outside the Git repo root.
git_toplevel="$(git -C "$repo_root" rev-parse --show-toplevel 2>/dev/null || true)"
checkout_root=""
if common_dir="$(git -C "$repo_root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
    common_dir="$(cd "$common_dir" && pwd -P)"
    checkout_root="$(dirname "$common_dir")"
    repo_parent="$(dirname "$checkout_root")"
else
    repo_parent="$(dirname "$repo_root")"
fi

if [[ -n "${JING_ARTIFACTS_ROOT:-}" ]]; then
    case "$JING_ARTIFACTS_ROOT" in
        /*) artifacts_root_raw="$JING_ARTIFACTS_ROOT" ;;
        *)
            echo "ERROR: JING_ARTIFACTS_ROOT must be an absolute path: $JING_ARTIFACTS_ROOT" >&2
            exit 1
            ;;
    esac
else
    artifacts_root_raw="$repo_parent/local-packages"
fi

artifacts_root="$(python3 - "$artifacts_root_raw" "$repo_root" "$git_toplevel" "$checkout_root" <<'PY'
import os
import sys

candidate = os.path.realpath(sys.argv[1])
forbidden_roots = [os.path.realpath(p) for p in sys.argv[2:] if p]

for forbidden in forbidden_roots:
    try:
        if os.path.commonpath([candidate, forbidden]) == forbidden:
            sys.stderr.write(
                f"ERROR: Artifact directory must be strictly outside the Git repository root "
                f"({forbidden}); got: {candidate}\n"
            )
            sys.exit(1)
    except ValueError:
        continue

print(candidate)
PY
)"

release_dir="$artifacts_root/jing/${release_version}-${build_number}"
derived_data="$release_dir/DerivedData"
stage="$release_dir/DMG"
dmg="$artifacts_root/Jing-${release_version}-${build_number}.dmg"
app_receipt_path="$release_dir/notary-app-receipt.json"
app_log_path="$release_dir/notary-app-log.json"
receipt_path="$release_dir/notary-dmg-receipt.json"
log_path="$release_dir/notary-dmg-log.json"

if [[ "$check_only" -eq 1 ]]; then
    echo "PASS: Jing release preflight succeeded"
    echo "  Bundle ID:       $expected_bundle_id"
    echo "  Version:         $release_version (build $build_number)"
    echo "  Team ID:         $team_id"
    if [[ "$skip_notarize" -eq 1 ]]; then
        echo "  Notarization:    skipped (--skip-notarize)"
    else
        echo "  Notary Profile:  $notary_profile"
    fi
    echo "  Allow Dirty:     $allow_dirty"
    echo "  Entitlements:    $entitlements_path"
    echo "  Artifacts Root:  $artifacts_root"
    echo "  Release Dir:     $release_dir"
    echo "  DMG Path:        $dmg"
    exit 0
fi

if [[ "$do_install" -eq 1 ]]; then
    check_jing_not_running
fi

if [[ -n "${JING_SIGNING_IDENTITY:-}" ]]; then
    identity="$JING_SIGNING_IDENTITY"
    echo "==> Using explicit signing identity from JING_SIGNING_IDENTITY"
else
    echo "==> Resolving Developer ID Application identity for team $team_id"
    identity="$(resolve_developer_id_identity "$team_id")"
    echo "Resolved Developer ID Application SHA-1: $identity"
fi

if [[ "$skip_notarize" -eq 0 ]]; then
    echo "==> Verifying notarytool keychain profile ($notary_profile)"
    if ! notary_preflight_out="$(xcrun notarytool history --keychain-profile "$notary_profile" 2>&1)"; then
        echo "ERROR: xcrun notarytool history failed for keychain profile '$notary_profile':" >&2
        printf '%s\n' "$notary_preflight_out" >&2
        exit 1
    fi
fi

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/jing-release.XXXXXX")"
mkdir -p "$release_dir"

echo "==> Generating Xcode project via xcodegen"
(cd "$repo_root" && xcodegen generate --quiet)

if [[ "$allow_dirty" -ne 1 ]]; then
    post_gen_dirty="$(git -C "$repo_root" status --porcelain --untracked-files=no)"
    if [[ -n "$post_gen_dirty" ]]; then
        echo "ERROR: Tracked files changed after 'xcodegen generate'; commit the regenerated project before releasing (or pass --allow-dirty / set JING_ALLOW_DIRTY=1):" >&2
        printf '%s\n' "$post_gen_dirty" >&2
        exit 1
    fi
fi

echo "==> Building Jing $release_version (build $build_number, arm64, Release, team $team_id)"
xcodebuild \
    -project "$repo_root/Jing.xcodeproj" \
    -scheme Jing \
    -configuration Release \
    -derivedDataPath "$derived_data" \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=NO \
    JING_RELEASE_VERSION="$release_version" \
    DEVELOPMENT_TEAM="$team_id" \
    CODE_SIGN_IDENTITY="$identity" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGNING_ALLOWED=YES \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    ENABLE_HARDENED_RUNTIME=YES \
    OTHER_CODE_SIGN_FLAGS="--timestamp" \
    DEBUG_INFORMATION_FORMAT=dwarf-with-dsym \
    build

app="$derived_data/Build/Products/Release/Jing.app"
main_executable="$app/Contents/MacOS/Jing"
if [[ ! -d "$app" || ! -f "$main_executable" ]]; then
    echo "ERROR: Missing release product: $app" >&2
    exit 1
fi

info_plist="$app/Contents/Info.plist"
actual_bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info_plist")"
actual_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info_plist")"
actual_release_version="$(/usr/libexec/PlistBuddy -c 'Print :JingReleaseVersion' "$info_plist")"
actual_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info_plist")"

if [[ "$actual_bundle_id" != "$expected_bundle_id" ]]; then
    echo "ERROR: $info_plist CFBundleIdentifier ($actual_bundle_id) differs from expected ($expected_bundle_id)." >&2
    exit 1
fi
if [[ "$actual_version" != "$version" ]]; then
    echo "ERROR: $info_plist CFBundleShortVersionString ($actual_version) differs from expected ($version)." >&2
    exit 1
fi
if [[ "$actual_release_version" != "$release_version" ]]; then
    echo "ERROR: $info_plist JingReleaseVersion ($actual_release_version) differs from expected ($release_version)." >&2
    exit 1
fi
if [[ "$actual_build" != "$build_number" ]]; then
    echo "ERROR: $info_plist CFBundleVersion ($actual_build) differs from expected ($build_number)." >&2
    exit 1
fi

archs="$(lipo -archs "$main_executable")"
if [[ "$archs" != "arm64" ]]; then
    echo "ERROR: $main_executable reports '$archs'; expected arm64 only." >&2
    exit 1
fi

# Preserve dSYM bundles for crash symbolication.
products="$derived_data/Build/Products/Release"
rm -rf "$release_dir/dSYMs"
mkdir -p "$release_dir/dSYMs"
dsym_count=0
for dsym in "$products"/*.dSYM; do
    if [[ -d "$dsym" ]]; then
        ditto "$dsym" "$release_dir/dSYMs/$(basename "$dsym")"
        dsym_count=$((dsym_count + 1))
    fi
done
if [[ "$dsym_count" -eq 0 ]]; then
    echo "ERROR: No .dSYM bundles found in $products." >&2
    exit 1
fi

echo "==> Re-signing and verifying Jing.app"
codesign --force --options runtime --timestamp --entitlements "$entitlements_path" --sign "$identity" "$app"
codesign --verify --deep --strict "$app"

sign_details="$(codesign -dv --verbose=4 "$app" 2>&1)"
grep -q '^Authority=Developer ID Application:' <<<"$sign_details" || {
    echo "ERROR: App is not signed with a Developer ID Application authority." >&2
    exit 1
}
grep -q "^TeamIdentifier=${team_id}$" <<<"$sign_details" || {
    echo "ERROR: App TeamIdentifier does not match $team_id." >&2
    exit 1
}
grep -q 'flags=.*runtime' <<<"$sign_details" || {
    echo "ERROR: Hardened runtime is not enabled on $app." >&2
    exit 1
}
grep -Eq '^Timestamp=.+' <<<"$sign_details" || {
    echo "ERROR: App is missing a secure TSA timestamp." >&2
    exit 1
}
if grep -q '^Timestamp=none$' <<<"$sign_details"; then
    echo "ERROR: App has Timestamp=none instead of a secure TSA timestamp." >&2
    exit 1
fi

entitlements_details="$(codesign -d --entitlements - "$app" 2>&1)"
if grep -q 'get-task-allow' <<<"$entitlements_details"; then
    echo "ERROR: App contains forbidden get-task-allow entitlement." >&2
    exit 1
fi

notarize_and_wait() {
    local target_file="$1"
    local out_receipt="$2"
    local out_log="$3"
    local label="$4"
    local err_file="$work_dir/notary-${label}-stderr.txt"
    local rc=0
    local sub_id=""
    local sub_status=""

    echo "==> Submitting $label for notarization (--wait, profile: $notary_profile)"
    set +e
    xcrun notarytool submit "$target_file" \
        --keychain-profile "$notary_profile" \
        --wait \
        --output-format json >"$out_receipt" 2>"$err_file"
    rc=$?
    set -e

    if [[ -s "$out_receipt" ]]; then
        sub_id="$(read_json_field "$out_receipt" "id")"
        sub_status="$(read_json_field "$out_receipt" "status")"
    fi

    if [[ "$rc" -ne 0 || "$sub_status" != "Accepted" ]]; then
        echo "ERROR: Notarization failed for $label (exit=$rc, status=${sub_status:-<unknown>}, id=${sub_id:-<none>})." >&2
        if [[ -s "$err_file" ]]; then
            cat "$err_file" >&2
        fi
        if [[ -s "$out_receipt" ]]; then
            echo "Receipt saved at: $out_receipt" >&2
            cat "$out_receipt" >&2
        fi
        if [[ -n "$sub_id" ]]; then
            echo "==> Fetching notarization log for $label submission $sub_id" >&2
            xcrun notarytool log "$sub_id" \
                --keychain-profile "$notary_profile" >"$out_log" 2>&1 || true
            if [[ -s "$out_log" ]]; then
                echo "Notary log saved at: $out_log" >&2
                cat "$out_log" >&2
            fi
        fi
        exit 1
    fi

    echo "Notarization Accepted ($label, id=$sub_id); receipt: $out_receipt"
}

package_and_sign_dmg() {
    echo "==> Staging and creating ULMO DMG"
    rm -rf "$stage"
    mkdir -p "$stage"
    ditto "$app" "$stage/Jing.app"
    if [[ -f "$repo_root/LICENSE" ]]; then
        cp "$repo_root/LICENSE" "$stage/LICENSE"
    fi
    ln -s /Applications "$stage/Applications"

    rm -f "$dmg"
    diskutil image create from --format ULMO --volumeName "Jing" "$stage" "$dmg"

    echo "==> Signing and verifying DMG"
    codesign --force --timestamp --sign "$identity" "$dmg"
    codesign --verify --strict "$dmg"
}

if [[ "$skip_notarize" -eq 1 ]]; then
    package_and_sign_dmg
    dmg_sha256="$(shasum -a 256 "$dmg" | awk '{print $1}')"
    echo ""
    echo "==> Local build complete (--skip-notarize): Jing $release_version (build $build_number)"
    echo "    Note: notarization and stapling were skipped. Do not distribute an unnotarized DMG."
    echo "    DMG:         $dmg"
    echo "    DMG SHA-256: $dmg_sha256"
    echo "    App:         $app"
    echo "    dSYMs:       $release_dir/dSYMs"
    exit 0
fi

if [[ "$wait_for_notarization" -eq 0 ]]; then
    app_zip="$release_dir/Jing-${release_version}-${build_number}-app-submit.zip"
    rm -f "$app_zip"
    ditto -c -k --keepParent "$app" "$app_zip"

    submit_err="$work_dir/notary-app-stderr.txt"
    echo "==> Submitting Jing.app archive for notarization (--no-wait, profile: $notary_profile)"
    set +e
    xcrun notarytool submit "$app_zip" \
        --keychain-profile "$notary_profile" \
        --no-wait \
        --output-format json >"$app_receipt_path" 2>"$submit_err"
    submit_rc=$?
    set -e

    submission_id=""
    if [[ -s "$app_receipt_path" ]]; then
        submission_id="$(read_json_field "$app_receipt_path" "id")"
    fi

    if [[ "$submit_rc" -ne 0 ]]; then
        echo "ERROR: App notarization submission failed (exit=$submit_rc)." >&2
        if [[ -s "$submit_err" ]]; then
            cat "$submit_err" >&2
        fi
        if [[ -s "$app_receipt_path" ]]; then
            echo "Receipt saved at: $app_receipt_path" >&2
            cat "$app_receipt_path" >&2
        fi
        exit 1
    fi

    display_id="${submission_id:-<submission-id>}"
    echo ""
    echo "==> App notarization submitted without waiting (id=$display_id)"
    echo "    Note: DMG was not created yet so the final DMG will contain a stapled Jing.app."
    echo "    App Archive: $app_zip"
    echo "    App Receipt: $app_receipt_path"
    echo "    App:         $app"
    echo "    dSYMs:       $release_dir/dSYMs"
    echo ""
    echo "Follow-up commands:"
    echo "  xcrun notarytool wait \"$display_id\" --keychain-profile \"$notary_profile\""
    echo "  xcrun notarytool log \"$display_id\" --keychain-profile \"$notary_profile\" > \"$app_log_path\""
    echo "  # After Accepted, staple Jing.app first, then package, notarize, and staple the DMG:"
    echo "  xcrun stapler staple \"$app\" && xcrun stapler validate \"$app\""
    echo "  spctl -a -vvv -t exec \"$app\""
    exit 0
fi

app_zip="$work_dir/Jing-${release_version}-${build_number}-app-submit.zip"
ditto -c -k --keepParent "$app" "$app_zip"
notarize_and_wait "$app_zip" "$app_receipt_path" "$app_log_path" "app"

echo "==> Stapling and verifying Jing.app before DMG packaging"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl -a -vvv -t exec "$app"

package_and_sign_dmg
notarize_and_wait "$dmg" "$receipt_path" "$log_path" "dmg"

echo "==> Stapling and validating DMG"
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature --ignore-cache --no-cache "$dmg"

dmg_sha256="$(shasum -a 256 "$dmg" | awk '{print $1}')"

if [[ "$do_install" -eq 1 ]]; then
    check_jing_not_running

    if [[ -d "$dest_app" ]]; then
        backup_dir="$artifacts_root/jing/install-backups/$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$backup_dir"
        echo "==> Backing up existing $dest_app -> $backup_dir/Jing.app"
        ditto "$dest_app" "$backup_dir/Jing.app"
    fi

    echo "==> Installing notarized+stapled Jing.app -> $dest_app"
    staging_app="/Applications/.Jing.app.installing.$$"
    prev_app="/Applications/.Jing.app.previous.$$"
    rm -rf "$staging_app" "$prev_app"
    ditto "$app" "$staging_app"

    if [[ -e "$dest_app" || -L "$dest_app" ]]; then
        mv "$dest_app" "$prev_app"
        if mv "$staging_app" "$dest_app"; then
            prev_app_done="$prev_app"
            prev_app=""
            rm -rf "$prev_app_done" || echo "WARNING: Failed to remove previous bundle $prev_app_done" >&2
        else
            echo "ERROR: Failed to move $staging_app to $dest_app; restoring previous bundle." >&2
            mv "$prev_app" "$dest_app" || true
            prev_app=""
            rm -rf "$staging_app" || true
            exit 1
        fi
    else
        mv "$staging_app" "$dest_app"
    fi
    touch "$dest_app"

    echo "==> Validating installed $dest_app"
    xcrun stapler validate "$dest_app"
    spctl -a -vvv -t exec "$dest_app"

    echo "==> Refreshing LaunchServices"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$dest_app" || true
fi

echo ""
echo "==> Release notarization complete: Jing $release_version (build $build_number)"
echo "    Notarized DMG:      $dmg"
echo "    DMG SHA-256:        $dmg_sha256"
echo "    Notarized App:      $app"
echo "    App Notary Receipt: $app_receipt_path"
echo "    DMG Notary Receipt: $receipt_path"
echo "    dSYMs:              $release_dir/dSYMs"
if [[ "$do_install" -eq 1 ]]; then
    echo "    Installed App:      $dest_app (not launched)"
fi
