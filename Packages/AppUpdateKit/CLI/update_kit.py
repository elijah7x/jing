#!/usr/bin/env python3
"""AppUpdateKit CLI: unified versioning, changelog, feed, sync, and status tool.

Python 3.9+ standard-library-only CLI (compatible with macOS /usr/bin/python3 3.9.6).

Subcommands:
    bump        Read or bump marketing version (strict 3-part X.Y.Z) and
                monotonic positive integer build numbers across JSON-configured
                targets (XcodeGen project.yml + optional synced Swift CLI files).
    changelog   Validate bilingual CHANGELOG.md sections (--check) or extract
                promoted Markdown release notes (--section).
    make-feed   Stateless DMG-to-JSON generator for schema_version 1 flat
                updates.json feeds (Stable releases only).
    sync        Populate <project>/Packages/AppUpdateKit from a base Git tag
                with a path-free lock.json integrity manifest.
    check-feed  Anonymously fetch and validate live updates.json feeds
                (flat-v1, tivano-v1, beread-v1), rejecting HTTP 200 HTML pages.
    status      Inspect project directories for locked tag, local copy
                integrity, and live update-feed availability.
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import re
import shutil
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Set, Tuple

# ---------------------------------------------------------------------------
# Constants & validation patterns
# ---------------------------------------------------------------------------

SEMVER_CORE_RE = re.compile(
    r"\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\Z"
)
RELEASE_VERSION_RE = re.compile(
    r"\A(?P<major>0|[1-9][0-9]*)\.(?P<minor>0|[1-9][0-9]*)\.(?P<patch>0|[1-9][0-9]*)"
    r"(?:-(?P<channel>beta|preview)\.(?P<number>[1-9][0-9]*))?\Z"
)
SEMVER_GENERAL_RE = re.compile(
    r"\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
    r"(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\Z"
)
POSITIVE_INT_RE = re.compile(r"\A[1-9][0-9]*\Z")
MIN_SYSTEM_VERSION_RE = re.compile(
    r"\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*))?\Z"
)
RELEASE_TAG_RE = re.compile(
    r"\Av((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))"
    r"(?:-(beta|preview)\.([1-9][0-9]*))?\Z"
)
SHA256_HEX_RE = re.compile(r"\A[0-9a-f]{64}\Z")
ISO_UTC_RE = re.compile(
    r"\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})\Z"
)

CLI_VERSION_LINE_RE = re.compile(
    r'\A(?P<prefix>[ \t]*static[ \t]+let[ \t]+version[ \t]*=[ \t]*")'
    r'(?P<value>[^"]*)'
    r'(?P<suffix>"[ \t]*(?://.*)?)\Z'
)
GENERIC_RELEASE_KEY_RE = re.compile(
    r"\A[ \t]*(?P<key>[A-Z][A-Z0-9_]*_RELEASE_VERSION)[ \t]*:"
)

BUMP_ACTIONS = frozenset({"patch", "minor", "major", "build"})
EXPECTED_RELEASE_SETTING = "$(MARKETING_VERSION)"

DEFAULT_ALLOWED_DOWNLOAD_HOSTS = frozenset(
    {
        "elijah.ac.cn",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    }
)

# Changelog patterns (matching Markode & Token Taken)
SECTION_HEADER_RE = re.compile(r"^##\s+\[([^\]]+)\](?:\s*-\s*.*|\s*)$")
ANY_H2_RE = re.compile(r"^##(?:\s|$)")
PROMOTABLE_HEADING_RE = re.compile(r"^(#{3,})(\s+.*)$")
FENCE_RE = re.compile(r"^(`{3,}|~{3,})")

LANGUAGE_CATEGORIES = {
    "English": frozenset({"New features", "Refinements", "Bug fixes"}),
    "简体中文": frozenset({"新功能", "优化改进", "问题修复"}),
}

# Sync manifest specification
LOCK_FILENAME = "lock.json"
LOCK_SCHEMA_VERSION = 1
DEFAULT_SYNC_DEST = "Packages/AppUpdateKit"
SYNC_EXACT_FILES = frozenset(
    {
        "Package.swift",
        "LICENSE",
        "README.md",
        "CLI/update_kit.py",
    }
)
SYNC_REQUIRED_EXACT = frozenset(
    {
        "Package.swift",
        "LICENSE",
        "CLI/update_kit.py",
    }
)
SYNC_PREFIX_DIRS = ("Sources/", "TestVectors/")
SYNC_REQUIRED_PREFIXES = ("Sources/", "TestVectors/")

# Feed check constants
FEED_SCHEMAS = ("flat-v1", "tivano-v1", "beread-v1")
DEFAULT_FEED_TIMEOUT = 10.0
MAX_FEED_BYTES = 5 * 1024 * 1024  # 5 MiB
LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})

CONFIG_FILENAMES = ("update-kit.json", ".update-kit.json")


# ---------------------------------------------------------------------------
# Version & URL validation helpers
# ---------------------------------------------------------------------------


def is_valid_stable_version(version: str) -> bool:
    """Return True iff version is strict 3-part Stable SemVer X.Y.Z."""
    return isinstance(version, str) and bool(SEMVER_CORE_RE.fullmatch(version))


def parse_semver_core(version: str) -> Tuple[int, int, int]:
    """Parse strict 3-part X.Y.Z into (major, minor, patch)."""
    if not is_valid_stable_version(version):
        raise ValueError("Invalid strict 3-part SemVer core: %r" % (version,))
    parts = version.split(".")
    return (int(parts[0]), int(parts[1]), int(parts[2]))


def parse_release_version(version: str) -> Optional[Dict[str, Any]]:
    """Parse a strict release version (Stable X.Y.Z, Preview, or Beta).

    Rejects leading zeros, `v` prefixes, 2-part or 4-part versions, build
    metadata, and non-(beta|preview) prerelease tags.
    """
    if not isinstance(version, str):
        return None
    match = RELEASE_VERSION_RE.fullmatch(version)
    if not match:
        return None
    channel = match.group("channel") or "stable"
    number_str = match.group("number")
    return {
        "major": int(match.group("major")),
        "minor": int(match.group("minor")),
        "patch": int(match.group("patch")),
        "channel": channel,
        "prerelease_number": int(number_str) if number_str is not None else None,
        "is_prerelease": channel != "stable",
    }


def is_valid_positive_int(value: str) -> bool:
    """Return True iff value is a positive integer string without leading zeros."""
    return isinstance(value, str) and bool(POSITIVE_INT_RE.fullmatch(value))


def is_valid_strict_release(version: str, build: str) -> bool:
    """Return True iff (version, build) satisfies strict release rules."""
    return parse_release_version(version) is not None and is_valid_positive_int(build)


def is_valid_min_system_version(value: str) -> bool:
    """Return True iff value is a 2-or-3-part version without leading zeros."""
    return isinstance(value, str) and bool(MIN_SYSTEM_VERSION_RE.fullmatch(value))


def validate_clean_https_url(
    url: str,
    allowed_hosts: Optional[Iterable[str]] = None,
    label: str = "URL",
) -> Tuple[Optional[str], Optional[str]]:
    """Validate a clean HTTPS URL on default port 443 with optional host allowlist.

    Returns (normalized_host, error_message).
    """
    if not isinstance(url, str) or not url.strip():
        return None, "%s must be a non-empty string" % label
    parsed = urllib.parse.urlparse(url.strip())
    host = (parsed.hostname or "").lower()
    try:
        port = parsed.port
    except ValueError:
        port = -1
    if (
        parsed.scheme.lower() != "https"
        or not host
        or parsed.username is not None
        or parsed.password is not None
        or port not in (None, 443)
        or parsed.query
        or parsed.fragment
    ):
        return (
            None,
            "%s must be a clean https URL on default port 443: %s" % (label, url),
        )
    if allowed_hosts is not None:
        normalized_allowed = frozenset(h.strip().lower() for h in allowed_hosts if h.strip())
        if host not in normalized_allowed:
            allowed_str = ", ".join(sorted(normalized_allowed))
            return (
                None,
                "%s host '%s' is not in allowed download hosts (%s): %s"
                % (label, host, allowed_str, url),
            )
    return host, None


# ---------------------------------------------------------------------------
# File & crypto helpers
# ---------------------------------------------------------------------------


def split_line_ending(raw_line: str) -> Tuple[str, str]:
    if raw_line.endswith("\r\n"):
        return raw_line[:-2], "\r\n"
    if raw_line.endswith("\n"):
        return raw_line[:-1], "\n"
    return raw_line, ""


def read_text_preserve_eol(path: Path) -> str:
    with path.open("r", encoding="utf-8", newline="") as handle:
        return handle.read()


def atomic_write_text(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    mode = stat.S_IMODE(path.stat().st_mode) if path.exists() else None
    tmp_path: Optional[Path] = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            newline="",
            dir=str(path.parent),
            prefix=".%s." % path.name,
            suffix=".tmp",
            delete=False,
        ) as handle:
            tmp_path = Path(handle.name)
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
        if mode is not None:
            os.chmod(tmp_path, mode)
        os.replace(tmp_path, path)
    except Exception:
        if tmp_path is not None:
            try:
                tmp_path.unlink()
            except OSError:
                pass
        raise


def sha256_and_size(path: Path) -> Tuple[str, int]:
    digest = hashlib.sha256()
    size = 0
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
            size += len(chunk)
    return digest.hexdigest().lower(), size


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest().lower()


# ---------------------------------------------------------------------------
# Config helpers (JSON only, stdlib only)
# ---------------------------------------------------------------------------


def discover_config_path(root: Path, explicit_config: Optional[str]) -> Optional[Path]:
    if explicit_config is not None:
        return Path(explicit_config)
    for name in CONFIG_FILENAMES:
        candidate = root / name
        if candidate.is_file():
            return candidate
    return None


def load_json_config(config_path: Path) -> Dict[str, Any]:
    if not config_path.is_file():
        raise ValueError("config file not found: %s" % config_path)
    try:
        data = json.loads(config_path.read_text(encoding="utf-8"))
    except ValueError as exc:
        raise ValueError("invalid JSON in config %s: %s" % (config_path, exc)) from exc
    if not isinstance(data, dict):
        raise ValueError("config root must be a JSON object: %s" % config_path)
    schema_version = data.get("schema_version")
    if schema_version is not None and (type(schema_version) is not int or schema_version != 1):
        raise ValueError(
            "unsupported config schema_version %r in %s (expected 1)"
            % (schema_version, config_path)
        )
    return data


# ---------------------------------------------------------------------------
# Subcommand 1: bump
# ---------------------------------------------------------------------------


def yaml_setting_pattern(key: str) -> re.Pattern:
    return re.compile(
        r"\A(?P<prefix>[ \t]*"
        + re.escape(key)
        + r"[ \t]*:[ \t]*)(?:"
        + r'"(?P<dval>[^"]*)"'
        + r"|'(?P<sval>[^']*)'"
        + r"|(?P<uval>[^#\"']*?)"
        + r")(?P<suffix>[ \t]*(?:#.*)?)\Z"
    )


def extract_yaml_setting(text: str, key: str, source_name: str) -> str:
    pattern = yaml_setting_pattern(key)
    matches: List[str] = []
    for raw_line in text.splitlines():
        match = pattern.match(raw_line)
        if match:
            value = match.group("dval")
            if value is None:
                value = match.group("sval")
            if value is None:
                value = match.group("uval")
            matches.append(value)
    if len(matches) == 0:
        raise ValueError("Could not find %s in %s" % (key, source_name))
    if len(matches) > 1:
        raise ValueError("Found multiple %s entries in %s" % (key, source_name))
    return matches[0]


def replace_yaml_setting(text: str, key: str, new_value: str, source_name: str) -> str:
    pattern = yaml_setting_pattern(key)
    updated_lines: List[str] = []
    count = 0
    for raw_line in text.splitlines(keepends=True):
        body, eol = split_line_ending(raw_line)
        match = pattern.match(body)
        if match:
            count += 1
            if match.group("dval") is not None:
                quote = '"'
            elif match.group("sval") is not None:
                quote = "'"
            else:
                quote = ""
            updated_lines.append(
                "%s%s%s%s%s%s"
                % (
                    match.group("prefix"),
                    quote,
                    new_value,
                    quote,
                    match.group("suffix"),
                    eol,
                )
            )
        else:
            updated_lines.append(raw_line)
    if count == 0:
        raise ValueError("Could not find %s in %s" % (key, source_name))
    if count > 1:
        raise ValueError("Found multiple %s entries in %s" % (key, source_name))
    return "".join(updated_lines)


def detect_release_version_keys(text: str) -> List[str]:
    """Find distinct <APP>_RELEASE_VERSION keys appearing in a project.yml."""
    seen: List[str] = []
    for raw_line in text.splitlines():
        match = GENERIC_RELEASE_KEY_RE.match(raw_line)
        if match:
            key = match.group("key")
            if key not in seen:
                seen.append(key)
    return seen


def compile_swift_version_pattern(entry: Any) -> Tuple[str, re.Pattern]:
    if isinstance(entry, str):
        return entry, CLI_VERSION_LINE_RE
    if isinstance(entry, dict):
        path = entry.get("path")
        if not isinstance(path, str) or not path.strip():
            raise ValueError("swift_version_files entry requires a non-empty 'path'")
        raw_regex = entry.get("regex")
        if raw_regex is None:
            return path, CLI_VERSION_LINE_RE
        if not isinstance(raw_regex, str):
            raise ValueError("swift_version_files 'regex' must be a string")
        compiled = re.compile(raw_regex)
        for group_name in ("prefix", "value", "suffix"):
            if group_name not in compiled.groupindex:
                raise ValueError(
                    "swift_version_files regex must define named group '%s'"
                    % group_name
                )
        return path, compiled
    raise ValueError("swift_version_files entries must be strings or objects")


def extract_cli_version(
    text: str, source_name: str, pattern: re.Pattern = CLI_VERSION_LINE_RE
) -> str:
    matches: List[str] = []
    for raw_line in text.splitlines():
        match = pattern.match(raw_line)
        if match:
            matches.append(match.group("value"))
    if len(matches) == 0:
        raise ValueError("Could not find CLI version in %s" % source_name)
    if len(matches) > 1:
        raise ValueError("Found multiple CLI version entries in %s" % source_name)
    return matches[0]


def replace_cli_version(
    text: str,
    new_version: str,
    source_name: str,
    pattern: re.Pattern = CLI_VERSION_LINE_RE,
) -> str:
    updated_lines: List[str] = []
    count = 0
    for raw_line in text.splitlines(keepends=True):
        body, eol = split_line_ending(raw_line)
        match = pattern.match(body)
        if match:
            count += 1
            updated_lines.append(
                "%s%s%s%s"
                % (match.group("prefix"), new_version, match.group("suffix"), eol)
            )
        else:
            updated_lines.append(raw_line)
    if count == 0:
        raise ValueError("Could not find CLI version in %s" % source_name)
    if count > 1:
        raise ValueError("Found multiple CLI version entries in %s" % source_name)
    return "".join(updated_lines)


def inspect_git_release_tags(
    root: Path, project_rel: str
) -> Tuple[Optional[Tuple[Tuple[int, int, int], str]], Optional[Tuple[int, str]]]:
    """Return (highest_stable, highest_build) across valid v* release tags.

    highest_stable is (semver_tuple, tag_name) or None.
    highest_build is (build_int, tag_name) or None.
    Non-conforming/legacy tags (e.g. v0.1.0-b10-core) are ignored.
    """
    tag_proc = subprocess.run(
        ["git", "-C", str(root), "tag", "--list"],
        capture_output=True,
        text=True,
    )
    if tag_proc.returncode != 0:
        detail = tag_proc.stderr.strip() or "unknown git error"
        raise RuntimeError("git tag --list failed: %s" % detail)

    project_git_path = Path(project_rel).as_posix()
    highest_stable: Optional[Tuple[Tuple[int, int, int], str]] = None
    highest_build: Optional[Tuple[int, str]] = None

    for raw_tag in tag_proc.stdout.splitlines():
        tag = raw_tag.strip()
        if not tag:
            continue
        match = RELEASE_TAG_RE.fullmatch(tag)
        if not match:
            continue

        core_tuple = parse_semver_core(match.group(1))
        channel = match.group(2)
        if channel is None:
            if highest_stable is None or core_tuple > highest_stable[0]:
                highest_stable = (core_tuple, tag)

        show_proc = subprocess.run(
            ["git", "-C", str(root), "show", "%s:%s" % (tag, project_git_path)],
            capture_output=True,
            text=True,
        )
        if show_proc.returncode != 0:
            stderr = show_proc.stderr.strip()
            if (
                "does not exist" in stderr
                or "exists on disk, but not in" in stderr
            ):
                continue
            raise RuntimeError(
                "git show %s:%s failed: %s"
                % (tag, project_git_path, stderr or "unknown git error")
            )

        try:
            tag_build_str = extract_yaml_setting(
                show_proc.stdout,
                "CURRENT_PROJECT_VERSION",
                "%s:%s" % (tag, project_git_path),
            )
        except ValueError:
            continue

        if re.fullmatch(r"\A[0-9]+\Z", tag_build_str):
            tag_build = int(tag_build_str)
            if highest_build is None or tag_build > highest_build[0]:
                highest_build = (tag_build, tag)

    return highest_stable, highest_build


def code_changed_since_version_set(
    root: Path, project_rel: str, version_files: Sequence[str]
) -> List[str]:
    """List app files changed (committed or not) since MARKETING_VERSION last changed.

    Docs, CI, release scripts and generated project files do not count.
    """

    def git(*argv: str) -> str:
        proc = subprocess.run(
            ["git", "-C", str(root)] + list(argv), capture_output=True, text=True
        )
        if proc.returncode != 0:
            raise RuntimeError(
                "git %s failed: %s" % (argv[0], proc.stderr.strip() or "unknown git error")
            )
        return proc.stdout

    has_head = subprocess.run(
        ["git", "-C", str(root), "rev-parse", "--verify", "--quiet", "HEAD"],
        capture_output=True,
    )
    if has_head.returncode != 0:
        return []
    commit = git(
        "log", "-1", "--format=%H", "-G^[[:space:]]*MARKETING_VERSION[[:space:]]*:",
        "--", project_rel,
    ).strip()
    if not commit:
        return []
    ignored = [
        "*.md", "docs", "scripts", ".github", ".gitignore", "LICENSE", "update-kit.json",
        "*.xcodeproj/*", "Packages/AppUpdateKit/CLI", "Packages/AppUpdateKit/lock.json",
        project_rel,
    ]
    pathspecs = [":(exclude)%s" % item for item in ignored + list(version_files)]
    out = git("diff", "--name-only", "--relative", commit, "--", ".", *pathspecs)
    return [line for line in out.splitlines() if line]


def resolve_bump_target(
    config: Optional[Dict[str, Any]],
    target_name: Optional[str],
    cli_project_yml: Optional[str] = None,
    cli_release_key: Optional[str] = None,
    cli_swift_files: Optional[Sequence[str]] = None,
) -> Dict[str, Any]:
    """Resolve bump target configuration from JSON config and CLI flags."""
    if config is not None and isinstance(config.get("targets"), dict) and config["targets"]:
        targets = config["targets"]
        default_target = config.get("default_target")
        if not isinstance(default_target, str) or default_target not in targets:
            default_target = "macos" if "macos" in targets else next(iter(targets.keys()))
        chosen_name = target_name if target_name is not None else default_target
        if chosen_name not in targets:
            valid = ", ".join(sorted(targets.keys()))
            raise KeyError(
                "unknown target '%s' (configured targets: %s)" % (chosen_name, valid)
            )
        raw_target = targets[chosen_name]
        if not isinstance(raw_target, dict):
            raise ValueError("target '%s' configuration must be an object" % chosen_name)

        project_rel = cli_project_yml or raw_target.get("project_yml") or raw_target.get("project_file")
        if not isinstance(project_rel, str) or not project_rel.strip():
            raise ValueError("target '%s' requires 'project_yml'" % chosen_name)

        label = raw_target.get("label") or chosen_name
        release_key = cli_release_key if cli_release_key is not None else raw_target.get("release_version_key")
        expected_release = raw_target.get("expected_release_version", EXPECTED_RELEASE_SETTING)
        git_tag_check = raw_target.get("git_tag_check")
        if git_tag_check is None:
            git_tag_check = chosen_name == default_target
        else:
            git_tag_check = bool(git_tag_check)

        swift_entries: List[Any] = []
        if raw_target.get("cli_version_file"):
            swift_entries.append(raw_target["cli_version_file"])
        if raw_target.get("swift_version_files"):
            raw_list = raw_target["swift_version_files"]
            if not isinstance(raw_list, list):
                raise ValueError("target '%s' swift_version_files must be a list" % chosen_name)
            swift_entries.extend(raw_list)
        if cli_swift_files:
            swift_entries.extend(cli_swift_files)

        return {
            "name": chosen_name,
            "label": str(label),
            "project_yml": project_rel.strip(),
            "release_version_key": release_key,
            "expected_release_version": str(expected_release),
            "git_tag_check": git_tag_check,
            "swift_version_files": [compile_swift_version_pattern(e) for e in swift_entries],
        }

    # Fallback when no JSON config targets are provided
    chosen_name = target_name or "macos"
    if cli_project_yml:
        project_rel = cli_project_yml
        git_tag_check = chosen_name == "macos"
    elif chosen_name == "ios":
        project_rel = "ios/project.yml"
        git_tag_check = False
    elif chosen_name == "macos":
        project_rel = "project.yml"
        git_tag_check = True
    else:
        raise KeyError(
            "unknown target '%s' (pass --config with targets or use macos/ios)"
            % chosen_name
        )

    label = (
        config.get("name")
        if config is not None and isinstance(config.get("name"), str) and target_name is None
        else chosen_name
    )
    swift_entries_default: List[Any] = list(cli_swift_files or [])
    return {
        "name": chosen_name,
        "label": str(label),
        "project_yml": project_rel,
        "release_version_key": cli_release_key,
        "expected_release_version": EXPECTED_RELEASE_SETTING,
        "git_tag_check": git_tag_check,
        "swift_version_files": [compile_swift_version_pattern(e) for e in swift_entries_default],
    }


def cmd_bump(args: argparse.Namespace) -> int:
    action = args.action

    if args.show:
        if action is not None or args.build is not None or args.dry_run:
            print(
                "error: --show cannot be combined with an action, --build, or --dry-run",
                file=sys.stderr,
            )
            return 2
    else:
        if action is None:
            print(
                "error: specify --show or an action (patch, minor, major, build, or X.Y.Z)",
                file=sys.stderr,
            )
            return 2
        if action not in BUMP_ACTIONS and not is_valid_stable_version(action):
            print(
                "error: action must be patch, minor, major, build, or strict 3-part "
                "SemVer X.Y.Z without leading zeros: %s" % action,
                file=sys.stderr,
            )
            return 2
        if args.build is not None and not is_valid_positive_int(args.build):
            print(
                "error: --build must be a positive integer without leading zeros: %s"
                % args.build,
                file=sys.stderr,
            )
            return 2

    root = Path(args.root).resolve()
    config: Optional[Dict[str, Any]] = None
    config_path = discover_config_path(root, args.config)
    if config_path is not None:
        try:
            config = load_json_config(config_path)
        except ValueError as exc:
            print("error: %s" % exc, file=sys.stderr)
            return 1

    try:
        target = resolve_bump_target(
            config=config,
            target_name=args.target,
            cli_project_yml=args.project_yml,
            cli_release_key=args.release_version_key,
            cli_swift_files=args.swift_version_file,
        )
    except KeyError as exc:
        print("error: %s" % exc.args[0], file=sys.stderr)
        return 2
    except ValueError as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1

    project_rel = target["project_yml"]
    project_path = root / project_rel
    if not project_path.is_file():
        print(
            "error: %s not found at %s" % (project_rel, project_path),
            file=sys.stderr,
        )
        return 1

    project_text = read_text_preserve_eol(project_path)
    try:
        current_version = extract_yaml_setting(
            project_text, "MARKETING_VERSION", project_rel
        )
        current_build_str = extract_yaml_setting(
            project_text, "CURRENT_PROJECT_VERSION", project_rel
        )
    except ValueError as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1

    # Validate <APP>_RELEASE_VERSION preservation
    release_keys_to_check: List[str] = []
    if target["release_version_key"]:
        release_keys_to_check.append(target["release_version_key"])
    else:
        release_keys_to_check.extend(detect_release_version_keys(project_text))

    release_values: List[Tuple[str, str]] = []
    expected_release = target["expected_release_version"]
    for rel_key in release_keys_to_check:
        try:
            rel_val = extract_yaml_setting(project_text, rel_key, project_rel)
        except ValueError as exc:
            print("error: %s" % exc, file=sys.stderr)
            return 1
        if rel_val != expected_release:
            print(
                "error: %s in %s must remain %s (got %s); pass prerelease versions at "
                "release time rather than hardcoding them in %s"
                % (rel_key, project_rel, expected_release, rel_val, project_rel),
                file=sys.stderr,
            )
            return 1
        release_values.append((rel_key, rel_val))

    if not is_valid_stable_version(current_version):
        print(
            "error: MARKETING_VERSION in %s must be strict 3-part SemVer X.Y.Z "
            "without leading zeros: %s" % (project_rel, current_version),
            file=sys.stderr,
        )
        return 1

    if not is_valid_positive_int(current_build_str):
        print(
            "error: CURRENT_PROJECT_VERSION in %s must be a positive integer "
            "without leading zeros: %s" % (project_rel, current_build_str),
            file=sys.stderr,
        )
        return 1

    # Read and verify synchronized Swift CLI version files
    swift_files_state: List[Tuple[str, Path, re.Pattern, str]] = []
    for swift_rel, swift_pattern in target["swift_version_files"]:
        swift_path = root / swift_rel
        if not swift_path.is_file():
            print(
                "error: %s not found at %s" % (swift_rel, swift_path),
                file=sys.stderr,
            )
            return 1
        swift_text = read_text_preserve_eol(swift_path)
        try:
            swift_ver = extract_cli_version(swift_text, swift_rel, swift_pattern)
        except ValueError as exc:
            print("error: %s" % exc, file=sys.stderr)
            return 1
        if swift_ver != current_version:
            print(
                "error: %s version (%s) differs from MARKETING_VERSION (%s)"
                % (swift_rel, swift_ver, current_version),
                file=sys.stderr,
            )
            return 1
        swift_files_state.append((swift_rel, swift_path, swift_pattern, swift_text))

    if args.show:
        print("MARKETING_VERSION: %s" % current_version)
        for rel_key, rel_val in release_values:
            print("%s: %s" % (rel_key, rel_val))
        print("CURRENT_PROJECT_VERSION: %s" % current_build_str)
        for swift_rel, _, _, _ in swift_files_state:
            print("CLI_VERSION (%s): %s" % (swift_rel, current_version))
        return 0

    cur_tuple = parse_semver_core(current_version)
    cur_build = int(current_build_str)

    if action == "patch":
        next_tuple = (cur_tuple[0], cur_tuple[1], cur_tuple[2] + 1)
    elif action == "minor":
        next_tuple = (cur_tuple[0], cur_tuple[1] + 1, 0)
    elif action == "major":
        next_tuple = (cur_tuple[0] + 1, 0, 0)
    elif action == "build":
        next_tuple = cur_tuple
    else:
        next_tuple = parse_semver_core(action)
        if next_tuple <= cur_tuple:
            print(
                "error: explicit version %s must be strictly greater than "
                "current version %s" % (action, current_version),
                file=sys.stderr,
            )
            return 1

    next_version = "%d.%d.%d" % next_tuple

    if args.build is not None:
        next_build = int(args.build)
        if next_build <= cur_build:
            print(
                "error: --build (%d) must be strictly greater than current build (%d)"
                % (next_build, cur_build),
                file=sys.stderr,
            )
            return 1
    else:
        next_build = cur_build + 1

    if (
        target["git_tag_check"]
        and not args.skip_git_tag_check
        and (root / ".git").exists()
    ):
        try:
            highest_stable, highest_build = inspect_git_release_tags(root, project_rel)
        except RuntimeError as exc:
            print("error: %s" % exc, file=sys.stderr)
            return 1

        if (
            action == "build"
            and highest_stable is not None
            and next_tuple <= highest_stable[0]
        ):
            print(
                "error: version %s is not above released tag %s; a build-only bump "
                "cannot ship it again. Use 'bump patch' (README 2.5)."
                % (next_version, highest_stable[1]),
                file=sys.stderr,
            )
            return 1

        if action == "build" and not args.prerelease:
            try:
                changed = code_changed_since_version_set(
                    root, project_rel, [item[0] for item in swift_files_state]
                )
            except RuntimeError as exc:
                print("error: %s" % exc, file=sys.stderr)
                return 1
            if changed:
                print(
                    "error: code changed since version %s was set (%s%s); use 'bump patch'. "
                    "'bump build' only repackages unchanged code, or the next "
                    "-preview.N / -beta.N with --prerelease (README 2.5)."
                    % (
                        current_version,
                        ", ".join(changed[:3]),
                        ", ..." if len(changed) > 3 else "",
                    ),
                    file=sys.stderr,
                )
                return 1

        if highest_stable is not None and next_tuple <= highest_stable[0]:
            print(
                "error: next version %s must be strictly greater than highest "
                "existing stable tag %s" % (next_version, highest_stable[1]),
                file=sys.stderr,
            )
            return 1

        if highest_build is not None and next_build <= highest_build[0]:
            print(
                "error: next build %d must be strictly greater than highest "
                "existing release tag build %d (%s)"
                % (next_build, highest_build[0], highest_build[1]),
                file=sys.stderr,
            )
            return 1

    try:
        updated_project = replace_yaml_setting(
            project_text, "MARKETING_VERSION", next_version, project_rel
        )
        updated_project = replace_yaml_setting(
            updated_project, "CURRENT_PROJECT_VERSION", str(next_build), project_rel
        )
        updated_swift_files: List[Tuple[Path, str, str]] = []
        for swift_rel, swift_path, swift_pattern, swift_text in swift_files_state:
            new_swift_text = replace_cli_version(
                swift_text, next_version, swift_rel, swift_pattern
            )
            updated_swift_files.append((swift_path, swift_text, new_swift_text))
    except ValueError as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1

    if not args.dry_run:
        atomic_write_text(project_path, updated_project)
        for swift_path, old_swift_text, new_swift_text in updated_swift_files:
            if new_swift_text != old_swift_text:
                atomic_write_text(swift_path, new_swift_text)

    prefix = "[dry-run] " if args.dry_run else ""
    print(
        "%s%s: %s (%d) -> %s (%d)"
        % (prefix, target["label"], current_version, cur_build, next_version, next_build)
    )
    return 0


# ---------------------------------------------------------------------------
# Subcommand 2: changelog
# ---------------------------------------------------------------------------


def extract_raw_section(text: str, version: str) -> Optional[List[str]]:
    """Return raw lines inside ## [<version>] or None if the section is missing."""
    lines = text.splitlines()
    collecting = False
    collected: List[str] = []
    in_fence = False
    fence_char = ""
    fence_len = 0

    for line in lines:
        stripped = line.lstrip()
        fence_match = FENCE_RE.match(stripped)
        if fence_match:
            marker = fence_match.group(1)
            if not in_fence:
                in_fence = True
                fence_char = marker[0]
                fence_len = len(marker)
            elif marker[0] == fence_char and len(marker) >= fence_len:
                in_fence = False
                fence_char = ""
                fence_len = 0

        if not in_fence:
            if not collecting:
                match = SECTION_HEADER_RE.match(line)
                if match and match.group(1).strip() == version:
                    collecting = True
                continue
            if ANY_H2_RE.match(line):
                break

        if collecting:
            collected.append(line)

    if not collecting:
        return None
    return collected


def strip_outer_blank_lines(lines: Sequence[str]) -> List[str]:
    start = 0
    end = len(lines)
    while start < end and lines[start].strip() == "":
        start += 1
    while end > start and lines[end - 1].strip() == "":
        end -= 1
    return list(lines[start:end])


def promote_headings(lines: Sequence[str]) -> List[str]:
    """Promote ### and deeper ATX headings by one level outside fenced code blocks."""
    promoted: List[str] = []
    in_fence = False
    fence_char = ""
    fence_len = 0

    for line in lines:
        stripped = line.lstrip()
        fence_match = FENCE_RE.match(stripped)
        if fence_match:
            marker = fence_match.group(1)
            if not in_fence:
                in_fence = True
                fence_char = marker[0]
                fence_len = len(marker)
            elif marker[0] == fence_char and len(marker) >= fence_len:
                in_fence = False
                fence_char = ""
                fence_len = 0
            promoted.append(line)
            continue

        if not in_fence:
            heading_match = PROMOTABLE_HEADING_RE.match(line)
            if heading_match:
                hashes, rest = heading_match.groups()
                promoted.append(hashes[1:] + rest)
                continue

        promoted.append(line)

    return promoted


def validate_section(lines: Sequence[str], version: str) -> List[str]:
    """Return a list of validation errors for the raw lines of ## [<version>]."""
    errors: List[str] = []
    trimmed = strip_outer_blank_lines(lines)
    if not trimmed:
        return ["section [%s] is empty" % version]

    current_lang: Optional[str] = None
    current_category: Optional[str] = None
    seen_langs: Set[str] = set()
    lang_categories: Dict[str, List[str]] = {}
    lang_bullets: Dict[str, int] = {}
    category_bullets: Dict[Tuple[str, str], int] = {}

    in_fence = False
    fence_char = ""
    fence_len = 0

    for line in trimmed:
        stripped = line.strip()
        if not stripped:
            continue

        fence_match = FENCE_RE.match(line.lstrip())
        if fence_match:
            marker = fence_match.group(1)
            if not in_fence:
                in_fence = True
                fence_char = marker[0]
                fence_len = len(marker)
            elif marker[0] == fence_char and len(marker) >= fence_len:
                in_fence = False
                fence_char = ""
                fence_len = 0
            continue

        if in_fence:
            continue

        if line.startswith("### ") and not line.startswith("####"):
            lang = line[4:].strip()
            if lang not in LANGUAGE_CATEGORIES:
                errors.append(
                    "section [%s]: unexpected language heading '### %s'" % (version, lang)
                )
                current_lang = None
                current_category = None
                continue
            if lang in seen_langs:
                errors.append(
                    "section [%s]: duplicate language heading '### %s'" % (version, lang)
                )
            seen_langs.add(lang)
            current_lang = lang
            current_category = None
            lang_categories.setdefault(lang, [])
            lang_bullets.setdefault(lang, 0)
            continue

        if line.startswith("#### ") and not line.startswith("#####"):
            category = line[5:].strip()
            if current_lang is None:
                errors.append(
                    "section [%s]: category heading '#### %s' appears outside a language section"
                    % (version, category)
                )
                continue
            allowed = LANGUAGE_CATEGORIES[current_lang]
            if category not in allowed:
                errors.append(
                    "section [%s]: invalid category '#### %s' under %s (expected one of: %s)"
                    % (version, category, current_lang, ", ".join(sorted(allowed)))
                )
                current_category = None
                continue
            if category in lang_categories[current_lang]:
                errors.append(
                    "section [%s]: duplicate category '#### %s' under %s"
                    % (version, category, current_lang)
                )
            else:
                lang_categories[current_lang].append(category)
            current_category = category
            category_bullets.setdefault((current_lang, category), 0)
            continue

        if re.match(r"^-\s+\S", stripped):
            if current_lang is None:
                errors.append(
                    "section [%s]: bullet appears outside a language section" % version
                )
            elif current_category is None:
                errors.append(
                    "section [%s]: bullet appears under %s without a category heading"
                    % (version, current_lang)
                )
            else:
                lang_bullets[current_lang] += 1
                category_bullets[(current_lang, current_category)] += 1

    for lang in ("English", "简体中文"):
        if lang not in seen_langs:
            errors.append("section [%s]: missing '### %s' section" % (version, lang))
            continue
        categories = lang_categories.get(lang, [])
        if not categories:
            errors.append(
                "section [%s]: '### %s' must contain at least one valid category heading"
                % (version, lang)
            )
        if lang_bullets.get(lang, 0) == 0:
            errors.append(
                "section [%s]: '### %s' must contain at least one bullet item"
                % (version, lang)
            )
        for category in categories:
            if category_bullets.get((lang, category), 0) == 0:
                errors.append(
                    "section [%s]: category '#### %s' under %s has no bullet items"
                    % (version, category, lang)
                )

    return errors


def cmd_changelog(args: argparse.Namespace) -> int:
    root = Path(args.root).resolve()
    changelog_path: Optional[Path] = None
    if args.changelog is not None:
        changelog_path = Path(args.changelog)
    else:
        config_path = discover_config_path(root, args.config)
        if config_path is not None:
            try:
                config = load_json_config(config_path)
            except ValueError as exc:
                print("error: %s" % exc, file=sys.stderr)
                return 1
            cfg_changelog = config.get("changelog")
            if isinstance(cfg_changelog, str) and cfg_changelog.strip():
                changelog_path = root / cfg_changelog.strip()
        if changelog_path is None:
            changelog_path = root / "CHANGELOG.md"

    if not changelog_path.is_file():
        print("error: changelog not found: %s" % changelog_path, file=sys.stderr)
        return 1

    text = changelog_path.read_text(encoding="utf-8")

    if args.section is not None:
        version = args.section.strip()
        raw = extract_raw_section(text, version)
        if raw is None:
            print(
                "error: section [%s] not found in %s" % (version, changelog_path.name),
                file=sys.stderr,
            )
            return 1
        trimmed = strip_outer_blank_lines(raw)
        if not trimmed:
            print(
                "error: section [%s] is empty in %s" % (version, changelog_path.name),
                file=sys.stderr,
            )
            return 1
        promoted = promote_headings(trimmed)
        rendered = "\n".join(promoted)
        if args.output is not None:
            atomic_write_text(Path(args.output), rendered + "\n")
        else:
            print(rendered)
        return 0

    version = args.check.strip()
    raw = extract_raw_section(text, version)
    if raw is None:
        print(
            "error: section [%s] not found in %s" % (version, changelog_path.name),
            file=sys.stderr,
        )
        return 1

    errors = validate_section(raw, version)
    if errors:
        for err in errors:
            print("error: %s" % err, file=sys.stderr)
        return 1
    return 0


# ---------------------------------------------------------------------------
# Subcommand 3: make-feed
# ---------------------------------------------------------------------------


def cmd_make_feed(args: argparse.Namespace) -> int:
    root = Path(args.root).resolve()
    config: Optional[Dict[str, Any]] = None
    config_path = discover_config_path(root, args.config)
    if config_path is not None:
        try:
            config = load_json_config(config_path)
        except ValueError as exc:
            print("error: %s" % exc, file=sys.stderr)
            return 1

    feed_cfg = config.get("feed") if isinstance(config, dict) and isinstance(config.get("feed"), dict) else {}

    # Resolve allowed download hosts ("*" disables hostname whitelist while keeping strict HTTPS/443 checks)
    allowed_hosts: Optional[Set[str]]
    if args.allowed_host:
        parsed_hosts: Set[str] = set()
        for raw_item in args.allowed_host:
            for part in raw_item.split(","):
                cleaned = part.strip().lower()
                if cleaned:
                    parsed_hosts.add(cleaned)
        allowed_hosts = None if "*" in parsed_hosts else parsed_hosts
    elif isinstance(feed_cfg.get("allowed_download_hosts"), list) and feed_cfg["allowed_download_hosts"]:
        cfg_hosts = {
            str(h).strip().lower()
            for h in feed_cfg["allowed_download_hosts"]
            if str(h).strip()
        }
        allowed_hosts = None if "*" in cfg_hosts else cfg_hosts
    else:
        allowed_hosts = set(DEFAULT_ALLOWED_DOWNLOAD_HOSTS)

    version = args.version.strip()
    build = args.build.strip()
    min_os_raw = args.minimum_system_version
    if min_os_raw is None:
        cfg_min_os = feed_cfg.get("minimum_system_version")
        min_os_raw = str(cfg_min_os) if cfg_min_os is not None else "15.0"
    minimum_system_version = min_os_raw.strip()

    if not is_valid_stable_version(version):
        print(
            "error: --version must be strict 3-part SemVer X.Y.Z without leading "
            "zeros or prerelease suffix (e.g. 1.2.3); updates.json serves Stable "
            "releases only while Preview and Beta ship via GitHub Prereleases: %s"
            % version,
            file=sys.stderr,
        )
        return 2

    if not is_valid_positive_int(build):
        print(
            "error: --build must be a positive integer without leading zeros (e.g. 2): %s"
            % build,
            file=sys.stderr,
        )
        return 2

    if not is_valid_min_system_version(minimum_system_version):
        print(
            "error: --minimum-system-version must be a 2-or-3-part version "
            "without leading zeros (e.g. 15.0 or 15.0.1): %s" % minimum_system_version,
            file=sys.stderr,
        )
        return 2

    base_url = args.base_url.strip()
    _, url_err = validate_clean_https_url(
        base_url, allowed_hosts=allowed_hosts, label="--base-url"
    )
    if url_err is not None:
        print("error: %s" % url_err, file=sys.stderr)
        return 2

    if args.published_at is not None:
        published_at = args.published_at.strip()
        if not ISO_UTC_RE.fullmatch(published_at):
            print(
                "error: --published-at must be an ISO-8601 UTC timestamp "
                "(e.g. 2026-12-07T08:00:00Z): %s" % published_at,
                file=sys.stderr,
            )
            return 2
    else:
        published_at = (
            datetime.now(timezone.utc)
            .replace(microsecond=0)
            .isoformat()
            .replace("+00:00", "Z")
        )

    dmg_path = Path(args.dmg)
    if not dmg_path.is_file():
        print("error: DMG not found: %s" % dmg_path, file=sys.stderr)
        return 1

    notes = ""
    if args.notes_file is not None:
        notes_path = Path(args.notes_file)
        if not notes_path.is_file():
            print("error: notes file not found: %s" % notes_path, file=sys.stderr)
            return 1
        notes = notes_path.read_text(encoding="utf-8")

    sha256, size = sha256_and_size(dmg_path)
    if size <= 0:
        print("error: DMG file is empty: %s" % dmg_path, file=sys.stderr)
        return 1

    download_url = base_url.rstrip("/") + "/" + dmg_path.name

    payload = {
        "schema_version": 1,
        "version": version,
        "build": build,
        "minimum_system_version": minimum_system_version,
        "download_url": download_url,
        "sha256": sha256,
        "size": size,
        "notes": notes,
        "published_at": published_at,
    }

    output_path = Path(args.output)
    atomic_write_text(
        output_path,
        json.dumps(payload, indent=2, ensure_ascii=False) + "\n",
    )
    print(output_path)
    return 0


# ---------------------------------------------------------------------------
# Subcommand 4: sync
# ---------------------------------------------------------------------------


def _is_safe_rel_posix_path(rel_path: str) -> bool:
    if not isinstance(rel_path, str) or not rel_path:
        return False
    if rel_path.startswith("/") or "\\" in rel_path:
        return False
    parts = rel_path.split("/")
    for part in parts:
        if part in ("", ".", ".."):
            return False
    return True


def _is_selected_sync_path(rel_path: str) -> bool:
    if rel_path in SYNC_EXACT_FILES:
        return True
    for prefix in SYNC_PREFIX_DIRS:
        if rel_path.startswith(prefix):
            return True
    return False


def inspect_synced_copy(dest_dir: Path) -> Dict[str, Any]:
    """Inspect a synced Packages/AppUpdateKit directory against its lock.json.

    Returns a dict:
        {
            "status": "not-synced" | "clean" | "modified",
            "tag": Optional[str],
            "modified": List[str],
            "deleted": List[str],
            "added": List[str],
            "errors": List[str],
            "file_count": int,
        }
    """
    result: Dict[str, Any] = {
        "status": "not-synced",
        "tag": None,
        "modified": [],
        "deleted": [],
        "added": [],
        "errors": [],
        "file_count": 0,
    }

    if not dest_dir.exists() and not dest_dir.is_symlink():
        return result

    if dest_dir.is_symlink() or not dest_dir.is_dir():
        result["status"] = "modified"
        result["errors"].append("destination exists and is not a directory")
        return result

    top_entries = list(dest_dir.iterdir())
    if not top_entries:
        return result

    lock_path = dest_dir / LOCK_FILENAME
    if not lock_path.is_file() or lock_path.is_symlink():
        result["status"] = "modified"
        result["errors"].append(
            "existing directory is non-empty but missing valid %s" % LOCK_FILENAME
        )
        return result

    try:
        lock_data = json.loads(lock_path.read_text(encoding="utf-8"))
    except ValueError as exc:
        result["status"] = "modified"
        result["errors"].append("invalid JSON in %s: %s" % (LOCK_FILENAME, exc))
        return result

    if not isinstance(lock_data, dict):
        result["status"] = "modified"
        result["errors"].append("%s root must be a JSON object" % LOCK_FILENAME)
        return result

    schema_version = lock_data.get("schema_version")
    tag = lock_data.get("tag")
    lock_files = lock_data.get("files")
    if (
        type(schema_version) is not int
        or schema_version != LOCK_SCHEMA_VERSION
        or not isinstance(tag, str)
        or not tag.strip()
        or not isinstance(lock_files, dict)
    ):
        result["status"] = "modified"
        result["errors"].append(
            "%s has invalid schema_version, tag, or files map" % LOCK_FILENAME
        )
        return result

    result["tag"] = tag
    result["file_count"] = len(lock_files)

    for rel_path, expected_hash in lock_files.items():
        if not _is_safe_rel_posix_path(rel_path) or rel_path == LOCK_FILENAME:
            result["status"] = "modified"
            result["errors"].append("unsafe path in %s: %r" % (LOCK_FILENAME, rel_path))
            return result
        if not isinstance(expected_hash, str) or not SHA256_HEX_RE.fullmatch(expected_hash):
            result["status"] = "modified"
            result["errors"].append(
                "invalid sha256 in %s for %s" % (LOCK_FILENAME, rel_path)
            )
            return result

    # Walk actual files under dest_dir (detecting symlinks too)
    actual_files: Dict[str, Path] = {}
    for current_root, dirnames, filenames in os.walk(str(dest_dir), followlinks=False):
        cur_path = Path(current_root)
        # Check directory symlinks
        for dname in list(dirnames):
            dpath = cur_path / dname
            if dpath.is_symlink():
                rel = dpath.relative_to(dest_dir).as_posix()
                result["added"].append(rel)
                result["errors"].append("unexpected symlink directory: %s" % rel)
                dirnames.remove(dname)
        for fname in filenames:
            fpath = cur_path / fname
            rel = fpath.relative_to(dest_dir).as_posix()
            if rel == LOCK_FILENAME:
                continue
            if fpath.is_symlink():
                if rel in lock_files:
                    result["modified"].append(rel)
                else:
                    result["added"].append(rel)
                result["errors"].append("unexpected symlink file: %s" % rel)
                continue
            actual_files[rel] = fpath

    for rel_path in sorted(lock_files.keys()):
        if rel_path not in actual_files:
            if rel_path not in result["modified"]:
                result["deleted"].append(rel_path)
            continue
        actual_hash, _ = sha256_and_size(actual_files[rel_path])
        if actual_hash != lock_files[rel_path]:
            result["modified"].append(rel_path)

    for rel_path in sorted(actual_files.keys()):
        if rel_path not in lock_files:
            result["added"].append(rel_path)

    result["modified"] = sorted(set(result["modified"]))
    result["deleted"] = sorted(set(result["deleted"]))
    result["added"] = sorted(set(result["added"]))

    if result["modified"] or result["deleted"] or result["added"] or result["errors"]:
        result["status"] = "modified"
    else:
        result["status"] = "clean"

    return result


def _list_tag_sync_paths(repo: Path, tag: str) -> List[str]:
    """Verify tag exists in repo and return sorted selected relative paths."""
    verify_repo = subprocess.run(
        ["git", "-C", str(repo), "rev-parse", "--git-dir"],
        capture_output=True,
        text=True,
    )
    if verify_repo.returncode != 0:
        raise RuntimeError(
            "not a valid git repository: %s (%s)"
            % (repo, verify_repo.stderr.strip() or "unknown git error")
        )

    tag_ref = "refs/tags/%s" % tag
    verify_tag = subprocess.run(
        ["git", "-C", str(repo), "rev-parse", "--verify", "--quiet", "%s^{tree}" % tag_ref],
        capture_output=True,
        text=True,
    )
    if verify_tag.returncode != 0:
        raise RuntimeError("git tag '%s' not found in repository %s" % (tag, repo))

    ls_proc = subprocess.run(
        ["git", "-C", str(repo), "ls-tree", "-r", "-z", "--name-only", tag_ref],
        capture_output=True,
    )
    if ls_proc.returncode != 0:
        detail = ls_proc.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError("git ls-tree failed for tag '%s': %s" % (tag, detail))

    all_paths = [
        item.decode("utf-8")
        for item in ls_proc.stdout.split(b"\x00")
        if item
    ]
    selected = sorted(p for p in all_paths if _is_selected_sync_path(p))

    missing_required: List[str] = []
    selected_set = set(selected)
    for req_file in sorted(SYNC_REQUIRED_EXACT):
        if req_file not in selected_set:
            missing_required.append(req_file)
    for req_prefix in SYNC_REQUIRED_PREFIXES:
        if not any(p.startswith(req_prefix) for p in selected):
            missing_required.append(req_prefix)

    if missing_required:
        raise RuntimeError(
            "tag '%s' is missing required AppUpdateKit files: %s"
            % (tag, ", ".join(missing_required))
        )

    return selected


def _extract_tag_files_via_archive(
    repo: Path, tag: str, selected_paths: Sequence[str]
) -> Dict[str, Tuple[bytes, int]]:
    """Run git archive for selected_paths and return {rel_path: (content, mode)}."""
    tag_ref = "refs/tags/%s" % tag
    archive_proc = subprocess.run(
        [
            "git",
            "-C",
            str(repo),
            "archive",
            "--format=tar",
            tag_ref,
            "--",
            *selected_paths,
        ],
        capture_output=True,
    )
    if archive_proc.returncode != 0:
        detail = archive_proc.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError("git archive failed for tag '%s': %s" % (tag, detail))

    expected_set = set(selected_paths)
    extracted: Dict[str, Tuple[bytes, int]] = {}
    with tarfile.open(fileobj=io.BytesIO(archive_proc.stdout), mode="r:") as tf:
        for member in tf.getmembers():
            if member.isdir() or member.type == tarfile.XGLTYPE:
                continue
            if not member.isfile():
                raise RuntimeError(
                    "refusing non-regular file in git archive: %s" % member.name
                )
            rel_path = member.name[2:] if member.name.startswith("./") else member.name
            if not _is_safe_rel_posix_path(rel_path) or rel_path not in expected_set:
                raise RuntimeError(
                    "unexpected or unsafe path in git archive: %s" % member.name
                )
            stream = tf.extractfile(member)
            if stream is None:
                raise RuntimeError("could not read tar member: %s" % rel_path)
            content = stream.read()
            mode = 0o755 if (member.mode & 0o111) else 0o644
            extracted[rel_path] = (content, mode)

    missing = sorted(expected_set - set(extracted.keys()))
    if missing:
        raise RuntimeError(
            "git archive omitted expected files: %s" % ", ".join(missing)
        )
    return extracted


def _replace_directory_safely(stage_dir: Path, dest_dir: Path) -> None:
    """Replace dest_dir with stage_dir safely without leaving half-written state."""
    if not dest_dir.exists():
        os.rename(str(stage_dir), str(dest_dir))
        return

    backup_dir = Path(
        tempfile.mkdtemp(prefix=".AppUpdateKit.backup.", dir=str(dest_dir.parent))
    )
    backup_dir.rmdir()
    os.rename(str(dest_dir), str(backup_dir))
    try:
        os.rename(str(stage_dir), str(dest_dir))
    except Exception:
        try:
            os.rename(str(backup_dir), str(dest_dir))
        except OSError:
            pass
        raise
    shutil.rmtree(str(backup_dir), ignore_errors=True)


def cmd_sync(args: argparse.Namespace) -> int:
    tag = args.tag.strip()
    if not tag:
        print("error: --tag must be non-empty", file=sys.stderr)
        return 2

    repo = Path(args.repo).resolve()
    project_dir = Path(args.project).resolve()
    if not project_dir.is_dir():
        print("error: project directory not found: %s" % project_dir, file=sys.stderr)
        return 1

    config_path = discover_config_path(project_dir, args.config)
    config: Optional[Dict[str, Any]] = None
    if config_path is not None:
        try:
            config = load_json_config(config_path)
        except ValueError as exc:
            print("error: %s" % exc, file=sys.stderr)
            return 1

    if args.dest is not None:
        dest_dir = Path(args.dest)
        if not dest_dir.is_absolute():
            dest_dir = (project_dir / dest_dir).resolve()
    else:
        sync_cfg = config.get("sync") if isinstance(config, dict) and isinstance(config.get("sync"), dict) else {}
        rel_dest = sync_cfg.get("destination") or DEFAULT_SYNC_DEST
        dest_dir = (project_dir / str(rel_dest)).resolve()

    # Verify existing local copy integrity before touching anything
    integrity = inspect_synced_copy(dest_dir)
    if integrity["status"] == "modified":
        print(
            "error: refusing to overwrite modified AppUpdateKit copy at %s"
            % dest_dir,
            file=sys.stderr,
        )
        for err in integrity["errors"]:
            print("  detail: %s" % err, file=sys.stderr)
        for path in integrity["modified"]:
            print("  modified: %s" % path, file=sys.stderr)
        for path in integrity["deleted"]:
            print("  deleted: %s" % path, file=sys.stderr)
        for path in integrity["added"]:
            print("  added: %s" % path, file=sys.stderr)
        return 1

    try:
        selected_paths = _list_tag_sync_paths(repo, tag)
        extracted = _extract_tag_files_via_archive(repo, tag, selected_paths)
    except RuntimeError as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1

    # Build path-free lock.json (ONLY schema_version, tag, sorted relative-path -> sha256)
    file_hashes = {
        rel_path: sha256_bytes(extracted[rel_path][0])
        for rel_path in sorted(extracted.keys())
    }
    lock_payload = {
        "schema_version": LOCK_SCHEMA_VERSION,
        "tag": tag,
        "files": file_hashes,
    }
    lock_json_text = json.dumps(lock_payload, indent=2, ensure_ascii=False) + "\n"

    if args.dry_run:
        print(
            "[dry-run] Sync AppUpdateKit (%s, %d files) -> %s"
            % (tag, len(file_hashes), dest_dir)
        )
        return 0

    dest_dir.parent.mkdir(parents=True, exist_ok=True)
    stage_dir = Path(
        tempfile.mkdtemp(prefix=".AppUpdateKit.stage.", dir=str(dest_dir.parent))
    )
    try:
        for rel_path in sorted(extracted.keys()):
            content, mode = extracted[rel_path]
            out_path = stage_dir / rel_path
            out_path.parent.mkdir(parents=True, exist_ok=True)
            with out_path.open("wb") as handle:
                handle.write(content)
            os.chmod(out_path, mode)

        lock_out = stage_dir / LOCK_FILENAME
        lock_out.write_text(lock_json_text, encoding="utf-8")
        os.chmod(lock_out, 0o644)

        _replace_directory_safely(stage_dir, dest_dir)
    except Exception:
        shutil.rmtree(str(stage_dir), ignore_errors=True)
        raise

    print("Synced AppUpdateKit (%s, %d files) -> %s" % (tag, len(file_hashes), dest_dir))
    return 0


# ---------------------------------------------------------------------------
# Subcommand 5: check-feed
# ---------------------------------------------------------------------------


class _SafeRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Follow HTTP redirects only to allowed HTTP(S) schemes without auth/cookies."""

    def __init__(self, allow_http: bool = False) -> None:
        self._allow_http = allow_http

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        parsed = urllib.parse.urlparse(newurl)
        scheme = parsed.scheme.lower()
        host = (parsed.hostname or "").lower()
        if scheme == "https":
            pass
        elif scheme == "http" and (self._allow_http or host in LOOPBACK_HOSTS):
            pass
        else:
            raise urllib.error.URLError(
                "refusing redirect to disallowed URL scheme: %s" % newurl
            )
        new_req = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new_req is not None:
            new_req.remove_header("Authorization")
            new_req.remove_header("Cookie")
        return new_req


def _build_anonymous_opener(allow_http: bool = False) -> urllib.request.OpenerDirector:
    """Build an anonymous urllib opener with no cookie jar, auth, or file handlers."""
    opener = urllib.request.OpenerDirector()
    opener.add_handler(urllib.request.HTTPHandler())
    opener.add_handler(urllib.request.HTTPSHandler())
    opener.add_handler(_SafeRedirectHandler(allow_http=allow_http))
    opener.add_handler(urllib.request.HTTPErrorProcessor())
    opener.add_handler(urllib.request.HTTPDefaultErrorHandler())
    return opener


def _looks_like_html(body_text: str, content_type: str) -> bool:
    ct_lower = (content_type or "").lower()
    if "text/html" in ct_lower or "application/xhtml+xml" in ct_lower:
        return True
    stripped = body_text.lstrip("\ufeff \t\r\n").lower()
    return (
        stripped.startswith("<!doctype html")
        or stripped.startswith("<html")
        or stripped.startswith("<head")
        or stripped.startswith("<body")
    )


def validate_flat_v1_feed(
    payload: Any, allowed_hosts: Optional[Iterable[str]] = None
) -> Tuple[List[str], Optional[str]]:
    """Validate Token Taken / Markode schema_version: 1 flat updates.json."""
    errors: List[str] = []
    if not isinstance(payload, dict):
        return ["feed root must be a JSON object"], None

    schema_version = payload.get("schema_version")
    if type(schema_version) is not int or schema_version != 1:
        errors.append("schema_version must be integer 1 (got %r)" % (schema_version,))

    channel = payload.get("channel")
    if channel is not None and channel != "stable":
        errors.append("channel must be 'stable' when present (got %r)" % (channel,))

    version = payload.get("version")
    if not isinstance(version, str) or not is_valid_stable_version(version):
        errors.append(
            "version must be strict 3-part Stable X.Y.Z without leading zeros (got %r)"
            % (version,)
        )

    build = payload.get("build")
    if not isinstance(build, str) or not is_valid_positive_int(build):
        errors.append(
            "build must be a positive non-leading-zero integer string (got %r)"
            % (build,)
        )

    min_os = payload.get("minimum_system_version")
    if not isinstance(min_os, str) or not is_valid_min_system_version(min_os):
        errors.append(
            "minimum_system_version must be a 2-or-3-part version without leading zeros (got %r)"
            % (min_os,)
        )

    download_url = payload.get("download_url")
    _, url_err = validate_clean_https_url(
        download_url if isinstance(download_url, str) else "",
        allowed_hosts=allowed_hosts,
        label="download_url",
    )
    if url_err is not None:
        errors.append(url_err)

    sha256 = payload.get("sha256")
    if not isinstance(sha256, str) or not SHA256_HEX_RE.fullmatch(sha256):
        errors.append("sha256 must be a 64-character lowercase hex digest")

    size = payload.get("size")
    if type(size) is not int or size <= 0:
        errors.append("size must be a positive integer (got %r)" % (size,))

    notes = payload.get("notes")
    if not isinstance(notes, str):
        errors.append("notes must be a string")

    published_at = payload.get("published_at")
    if not isinstance(published_at, str) or not published_at.strip():
        errors.append("published_at must be a non-empty string")
    elif not ISO_UTC_RE.fullmatch(published_at.strip()):
        errors.append("published_at must be an ISO-8601 timestamp (got %r)" % (published_at,))

    return errors, (version if isinstance(version, str) and not errors else None)


def validate_beread_v1_feed(payload: Any) -> Tuple[List[str], Optional[str]]:
    """Validate BeRead schema_version: 1 updates.json (latest + releases + assets)."""
    errors: List[str] = []
    if not isinstance(payload, dict):
        return ["feed root must be a JSON object"], None

    schema_version = payload.get("schema_version")
    if type(schema_version) is not int or schema_version != 1:
        errors.append("schema_version must be integer 1 (got %r)" % (schema_version,))

    latest = payload.get("latest")
    latest_version: Optional[str] = None
    if not isinstance(latest, dict):
        errors.append("latest must be a JSON object")
    else:
        ver = latest.get("version")
        if not isinstance(ver, str) or not SEMVER_GENERAL_RE.fullmatch(ver):
            errors.append("latest.version must be a valid SemVer string (got %r)" % (ver,))
        else:
            latest_version = ver
        tag_name = latest.get("tag_name")
        if not isinstance(tag_name, str) or not tag_name.strip():
            errors.append("latest.tag_name must be a non-empty string")
        assets = latest.get("assets")
        if not isinstance(assets, list) or not assets:
            errors.append("latest.assets must be a non-empty list")
        else:
            for idx, asset in enumerate(assets):
                if not isinstance(asset, dict):
                    errors.append("latest.assets[%d] must be an object" % idx)
                    continue
                if not isinstance(asset.get("name"), str) or not asset["name"].strip():
                    errors.append("latest.assets[%d].name must be a non-empty string" % idx)
                dl = asset.get("download_url")
                if not isinstance(dl, str) or not dl.startswith("https://"):
                    errors.append("latest.assets[%d].download_url must use https://" % idx)
                asize = asset.get("size")
                if type(asize) is not int or asize <= 0:
                    errors.append("latest.assets[%d].size must be a positive integer" % idx)
                asha = asset.get("sha256")
                if not isinstance(asha, str) or not SHA256_HEX_RE.fullmatch(asha.lower()):
                    errors.append("latest.assets[%d].sha256 must be a 64-char hex digest" % idx)

    releases = payload.get("releases")
    if not isinstance(releases, list) or not releases:
        errors.append("releases must be a non-empty list")

    return errors, (latest_version if not errors else None)


def _validate_tivano_release_entry(entry: Any, prefix: str) -> Tuple[List[str], Optional[str]]:
    errors: List[str] = []
    if not isinstance(entry, dict):
        return ["%s must be a JSON object" % prefix], None

    ver = entry.get("version")
    if not isinstance(ver, str) or not SEMVER_GENERAL_RE.fullmatch(ver):
        errors.append("%s.version must be a valid SemVer string (got %r)" % (prefix, ver))

    build = entry.get("build")
    if build is not None:
        if type(build) is int:
            if build <= 0:
                errors.append("%s.build must be positive (got %r)" % (prefix, build))
        elif isinstance(build, str):
            if not is_valid_positive_int(build):
                errors.append(
                    "%s.build must be a positive non-leading-zero integer string (got %r)"
                    % (prefix, build)
                )
        else:
            errors.append("%s.build must be a positive integer or string" % prefix)

    dl = entry.get("download_url") or entry.get("url")
    platforms = entry.get("platforms")
    assets = entry.get("assets")

    if isinstance(dl, str) and dl.strip():
        _, url_err = validate_clean_https_url(dl, label="%s.download_url" % prefix)
        if url_err is not None:
            errors.append(url_err)
        sha = entry.get("sha256")
        if not isinstance(sha, str) or not SHA256_HEX_RE.fullmatch(sha.lower()):
            errors.append("%s.sha256 must be a 64-char hex digest" % prefix)
        size = entry.get("size")
        if size is not None and (type(size) is not int or size <= 0):
            errors.append("%s.size must be a positive integer" % prefix)
    elif isinstance(platforms, dict) and platforms:
        for plat_name, plat_entry in platforms.items():
            if not isinstance(plat_entry, dict):
                errors.append("%s.platforms.%s must be an object" % (prefix, plat_name))
                continue
            pdl = plat_entry.get("download_url") or plat_entry.get("url")
            if not isinstance(pdl, str) or not pdl.startswith("https://"):
                errors.append(
                    "%s.platforms.%s download_url must use https://" % (prefix, plat_name)
                )
            psha = plat_entry.get("sha256")
            if not isinstance(psha, str) or not SHA256_HEX_RE.fullmatch(psha.lower()):
                errors.append(
                    "%s.platforms.%s sha256 must be a 64-char hex digest"
                    % (prefix, plat_name)
                )
    elif isinstance(assets, list) and assets:
        for idx, asset in enumerate(assets):
            if not isinstance(asset, dict):
                errors.append("%s.assets[%d] must be an object" % (prefix, idx))
                continue
            adl = asset.get("download_url") or asset.get("url")
            if not isinstance(adl, str) or not adl.startswith("https://"):
                errors.append("%s.assets[%d].download_url must use https://" % (prefix, idx))
            asha = asset.get("sha256")
            if not isinstance(asha, str) or not SHA256_HEX_RE.fullmatch(asha.lower()):
                errors.append("%s.assets[%d].sha256 must be a 64-char hex digest" % (prefix, idx))
    else:
        errors.append(
            "%s must provide download_url/url with sha256, platforms, or assets" % prefix
        )

    return errors, (ver if isinstance(ver, str) and not errors else None)


def validate_tivano_v1_feed(payload: Any) -> Tuple[List[str], Optional[str]]:
    """Validate Tivano schema_version: 1 updates.json (GitHub-release-shaped releases[] or channels map)."""
    errors: List[str] = []
    if not isinstance(payload, dict):
        return ["feed root must be a JSON object"], None

    schema_version = payload.get("schema_version")
    if type(schema_version) is not int or schema_version != 1:
        errors.append("schema_version must be integer 1 (got %r)" % (schema_version,))

    releases = payload.get("releases")
    if isinstance(releases, list):
        if not releases:
            errors.append("releases must be a non-empty list")
            return errors, None
        primary_ver: Optional[str] = None
        for r_idx, rel in enumerate(releases):
            prefix = "releases[%d]" % r_idx
            if not isinstance(rel, dict):
                errors.append("%s must be a JSON object" % prefix)
                continue
            tag_name = rel.get("tag_name")
            if not isinstance(tag_name, str) or not tag_name.strip():
                errors.append("%s.tag_name must be a non-empty string" % prefix)
            else:
                ver_candidate = tag_name.strip()
                if ver_candidate[:1] in ("v", "V"):
                    ver_candidate = ver_candidate[1:]
                if not SEMVER_GENERAL_RE.fullmatch(ver_candidate):
                    errors.append(
                        "%s.tag_name must contain a valid SemVer string (got %r)"
                        % (prefix, tag_name)
                    )
                elif primary_ver is None:
                    primary_ver = ver_candidate
            assets = rel.get("assets")
            if not isinstance(assets, list) or not assets:
                errors.append("%s.assets must be a non-empty list" % prefix)
            else:
                for a_idx, asset in enumerate(assets):
                    aprefix = "%s.assets[%d]" % (prefix, a_idx)
                    if not isinstance(asset, dict):
                        errors.append("%s must be an object" % aprefix)
                        continue
                    if not isinstance(asset.get("name"), str) or not asset["name"].strip():
                        errors.append("%s.name must be a non-empty string" % aprefix)
                    adl = asset.get("browser_download_url")
                    if not isinstance(adl, str) or not adl.startswith("https://"):
                        errors.append("%s.browser_download_url must use https://" % aprefix)
                    asize = asset.get("size")
                    if type(asize) is not int or asize <= 0:
                        errors.append("%s.size must be a positive integer" % aprefix)
                    asha = asset.get("sha256")
                    if not isinstance(asha, str) or not SHA256_HEX_RE.fullmatch(asha.lower()):
                        errors.append("%s.sha256 must be a 64-char hex digest" % aprefix)
        return errors, (primary_ver if not errors else None)

    if isinstance(payload.get("channels"), dict):
        channels = payload["channels"]
        if not channels:
            errors.append("channels map must not be empty")
            return errors, None
        primary_ver = None
        for ch_name, ch_entry in channels.items():
            ch_errs, ch_ver = _validate_tivano_release_entry(ch_entry, "channels.%s" % ch_name)
            errors.extend(ch_errs)
            if ch_name == "stable" and ch_ver is not None:
                primary_ver = ch_ver
            elif primary_ver is None and ch_ver is not None:
                primary_ver = ch_ver
        return errors, (primary_ver if not errors else None)

    errors.append("feed must contain a 'releases' list")
    return errors, None


def validate_feed_payload(
    payload: Any,
    schema: str = "flat-v1",
    allowed_hosts: Optional[Iterable[str]] = None,
) -> Tuple[List[str], Optional[str]]:
    if schema == "flat-v1":
        return validate_flat_v1_feed(payload, allowed_hosts=allowed_hosts)
    if schema == "beread-v1":
        return validate_beread_v1_feed(payload)
    if schema == "tivano-v1":
        return validate_tivano_v1_feed(payload)
    return ["unsupported feed schema: %s" % schema], None


def check_feed_url(
    url: str,
    schema: str = "flat-v1",
    timeout: float = DEFAULT_FEED_TIMEOUT,
    allowed_hosts: Optional[Iterable[str]] = None,
    allow_http: bool = False,
) -> Dict[str, Any]:
    """Anonymously fetch a feed URL and validate HTTP 200 + JSON schema."""
    result: Dict[str, Any] = {
        "url": url,
        "schema": schema,
        "ok": False,
        "status_code": None,
        "content_type": None,
        "version": None,
        "error": None,
    }

    parsed = urllib.parse.urlparse(url.strip())
    scheme = parsed.scheme.lower()
    host = (parsed.hostname or "").lower()
    if scheme == "https" and host:
        pass
    elif scheme == "http" and host and (allow_http or host in LOOPBACK_HOSTS):
        pass
    else:
        result["error"] = "feed URL must use https:// (got %s)" % url
        return result

    opener = _build_anonymous_opener(allow_http=allow_http)
    req = urllib.request.Request(
        url.strip(),
        headers={
            "Accept": "application/json",
            "User-Agent": "AppUpdateKit-CLI/1.0",
            "Cache-Control": "no-cache",
        },
        method="GET",
    )

    try:
        with opener.open(req, timeout=timeout) as resp:
            status_code = getattr(resp, "status", None)
            if status_code is None:
                status_code = resp.getcode()
            result["status_code"] = status_code
            content_type = resp.headers.get("Content-Type", "")
            result["content_type"] = content_type

            if status_code != 200:
                result["error"] = "expected HTTP 200, got HTTP %s" % status_code
                return result

            raw_bytes = resp.read(MAX_FEED_BYTES + 1)
            if len(raw_bytes) > MAX_FEED_BYTES:
                result["error"] = "response exceeded %d byte safety limit" % MAX_FEED_BYTES
                return result
    except urllib.error.HTTPError as exc:
        result["status_code"] = exc.code
        result["content_type"] = exc.headers.get("Content-Type", "") if exc.headers else None
        result["error"] = "HTTP %s: %s" % (exc.code, exc.reason)
        return result
    except (urllib.error.URLError, socket.timeout, TimeoutError, OSError) as exc:
        reason = getattr(exc, "reason", exc)
        result["error"] = "network error: %s" % reason
        return result

    try:
        body_text = raw_bytes.decode("utf-8")
    except UnicodeDecodeError as exc:
        result["error"] = "response is not valid UTF-8: %s" % exc
        return result

    if _looks_like_html(body_text, result["content_type"] or ""):
        result["error"] = (
            "HTTP 200 returned HTML instead of JSON (content-type: %s; "
            "possible homepage fallback)" % (result["content_type"] or "unknown")
        )
        return result

    try:
        payload = json.loads(body_text)
    except ValueError as exc:
        result["error"] = "HTTP 200 body is not valid JSON: %s" % exc
        return result

    errors, version = validate_feed_payload(
        payload, schema=schema, allowed_hosts=allowed_hosts
    )
    if errors:
        result["error"] = "schema (%s) validation failed: %s" % (
            schema,
            "; ".join(errors),
        )
        return result

    result["ok"] = True
    result["version"] = version
    return result


def cmd_check_feed(args: argparse.Namespace) -> int:
    if args.timeout <= 0:
        print("error: --timeout must be positive", file=sys.stderr)
        return 2

    allowed_hosts: Optional[Set[str]] = None
    if args.allowed_host:
        allowed_hosts = set()
        for raw_item in args.allowed_host:
            for part in raw_item.split(","):
                cleaned = part.strip().lower()
                if cleaned:
                    allowed_hosts.add(cleaned)

    results: List[Dict[str, Any]] = []
    all_ok = True
    for url in args.urls:
        res = check_feed_url(
            url=url,
            schema=args.schema,
            timeout=args.timeout,
            allowed_hosts=allowed_hosts,
            allow_http=args.allow_http,
        )
        results.append(res)
        if not res["ok"]:
            all_ok = False

    if args.json:
        print(
            json.dumps(
                {
                    "schema_version": 1,
                    "ok": all_ok,
                    "results": results,
                },
                indent=2,
                ensure_ascii=False,
            )
        )
    else:
        for res in results:
            if res["ok"]:
                ver_info = " (v%s)" % res["version"] if res["version"] else ""
                print("OK   [%s] %s%s" % (res["schema"], res["url"], ver_info))
            else:
                print(
                    "FAIL [%s] %s: %s" % (res["schema"], res["url"], res["error"]),
                    file=sys.stderr,
                )

    return 0 if all_ok else 1


# ---------------------------------------------------------------------------
# Subcommand 6: status
# ---------------------------------------------------------------------------


def _resolve_status_projects(args: argparse.Namespace) -> List[Dict[str, Any]]:
    """Build the list of project descriptors for `status`."""
    entries: List[Dict[str, Any]] = []

    if args.config is not None:
        config_path = Path(args.config).resolve()
        config = load_json_config(config_path)
        config_dir = config_path.parent
        if isinstance(config.get("projects"), list):
            for raw in config["projects"]:
                if not isinstance(raw, dict):
                    raise ValueError("workspace config 'projects' entries must be objects")
                raw_path = raw.get("path")
                if not isinstance(raw_path, str) or not raw_path.strip():
                    raise ValueError("each project entry requires a non-empty 'path'")
                p = Path(raw_path)
                if not p.is_absolute():
                    p = (config_dir / p).resolve()
                feed_urls: List[str] = []
                if isinstance(raw.get("feed_url"), str) and raw["feed_url"].strip():
                    feed_urls.append(raw["feed_url"].strip())
                if isinstance(raw.get("feed_urls"), list):
                    for u in raw["feed_urls"]:
                        if isinstance(u, str) and u.strip() and u.strip() not in feed_urls:
                            feed_urls.append(u.strip())
                entries.append(
                    {
                        "name": str(raw.get("name") or p.name),
                        "path": p,
                        "sync_destination": str(
                            raw.get("sync_destination") or DEFAULT_SYNC_DEST
                        ),
                        "feed_urls": feed_urls,
                        "feed_schema": str(raw.get("feed_schema") or args.schema or "flat-v1"),
                    }
                )
            return entries

        # Single-project config file
        proj_dir = Path(args.root).resolve() if args.root is not None else config_dir
        entries.append(_descriptor_from_project_dir(proj_dir, config, args))
        return entries

    project_dirs: List[Path] = []
    if args.projects:
        project_dirs = [Path(p).resolve() for p in args.projects]
    else:
        project_dirs = [Path(args.root if args.root is not None else ".").resolve()]

    for proj_dir in project_dirs:
        local_cfg_path = discover_config_path(proj_dir, None)
        local_cfg = load_json_config(local_cfg_path) if local_cfg_path is not None else None
        entries.append(_descriptor_from_project_dir(proj_dir, local_cfg, args))

    return entries


def _descriptor_from_project_dir(
    proj_dir: Path, config: Optional[Dict[str, Any]], args: argparse.Namespace
) -> Dict[str, Any]:
    name = proj_dir.name
    sync_dest = DEFAULT_SYNC_DEST
    feed_urls: List[str] = []
    feed_schema = args.schema or "flat-v1"

    if isinstance(config, dict):
        if isinstance(config.get("name"), str) and config["name"].strip():
            name = config["name"].strip()
        sync_cfg = config.get("sync")
        if isinstance(sync_cfg, dict) and isinstance(sync_cfg.get("destination"), str):
            sync_dest = sync_cfg["destination"].strip() or DEFAULT_SYNC_DEST
        feed_cfg = config.get("feed")
        if isinstance(feed_cfg, dict):
            if isinstance(feed_cfg.get("schema"), str) and args.schema is None:
                feed_schema = feed_cfg["schema"].strip()
            if isinstance(feed_cfg.get("url"), str) and feed_cfg["url"].strip():
                feed_urls.append(feed_cfg["url"].strip())
            if isinstance(feed_cfg.get("urls"), list):
                for u in feed_cfg["urls"]:
                    if isinstance(u, str) and u.strip() and u.strip() not in feed_urls:
                        feed_urls.append(u.strip())

    if args.feed_url:
        feed_urls = [u.strip() for u in args.feed_url if u.strip()]

    return {
        "name": name,
        "path": proj_dir,
        "sync_destination": sync_dest,
        "feed_urls": feed_urls,
        "feed_schema": feed_schema,
    }


def inspect_project_status(
    entry: Dict[str, Any],
    timeout: float = DEFAULT_FEED_TIMEOUT,
    skip_feed: bool = False,
    allow_http: bool = False,
) -> Dict[str, Any]:
    proj_path: Path = entry["path"]
    dest_dir = proj_path / entry["sync_destination"]
    integrity = inspect_synced_copy(dest_dir)

    issues: List[str] = []
    for err in integrity["errors"]:
        issues.append(err)
    for rel in integrity["modified"]:
        issues.append("modified: %s" % rel)
    for rel in integrity["deleted"]:
        issues.append("deleted: %s" % rel)
    for rel in integrity["added"]:
        issues.append("added: %s" % rel)

    feed_urls: List[str] = entry["feed_urls"]
    feed_schema: str = entry["feed_schema"]
    feed_results: List[Dict[str, Any]] = []
    feed_version: Optional[str] = None

    if skip_feed:
        feed_status = "skipped"
    elif not feed_urls:
        feed_status = "unconfigured"
    else:
        ok_count = 0
        for url in feed_urls:
            res = check_feed_url(
                url=url,
                schema=feed_schema,
                timeout=timeout,
                allow_http=allow_http,
            )
            feed_results.append(res)
            if res["ok"]:
                ok_count += 1
                if feed_version is None and res["version"]:
                    feed_version = res["version"]
        if ok_count == len(feed_urls):
            feed_status = "ok"
        elif ok_count > 0:
            feed_status = "degraded"
        else:
            feed_status = "error"

    return {
        "name": entry["name"],
        "path": str(proj_path),
        "tag": integrity["tag"],
        "integrity": integrity["status"],
        "integrity_issues": issues,
        "feed_schema": feed_schema,
        "feed_status": feed_status,
        "feed_version": feed_version,
        "feeds": feed_results,
    }


def format_status_table(rows: Sequence[Dict[str, Any]]) -> str:
    headers = ("PROJECT", "TAG", "INTEGRITY", "FEED")
    rendered_rows: List[Tuple[str, str, str, str]] = []
    for item in rows:
        tag_cell = item["tag"] if item["tag"] else "-"
        integrity_cell = item["integrity"]
        feed_status = item["feed_status"]
        if feed_status == "ok":
            feed_cell = "ok (%s)" % item["feed_version"] if item["feed_version"] else "ok"
        elif feed_status == "degraded":
            ok_n = sum(1 for f in item["feeds"] if f["ok"])
            feed_cell = "degraded (%d/%d ok)" % (ok_n, len(item["feeds"]))
        elif feed_status == "error":
            first_err = item["feeds"][0]["error"] if item["feeds"] else "failed"
            feed_cell = "error (%s)" % first_err
        else:
            feed_cell = feed_status
        rendered_rows.append((item["name"], tag_cell, integrity_cell, feed_cell))

    widths = [len(h) for h in headers]
    for r in rendered_rows:
        for idx, cell in enumerate(r):
            if len(cell) > widths[idx]:
                widths[idx] = len(cell)

    fmt = "  ".join("%%-%ds" % w for w in widths)
    lines = [
        fmt % headers,
        "  ".join("-" * w for w in widths),
    ]
    for r in rendered_rows:
        lines.append((fmt % r).rstrip())
    return "\n".join(lines)


def cmd_status(args: argparse.Namespace) -> int:
    if args.timeout <= 0:
        print("error: --timeout must be positive", file=sys.stderr)
        return 2

    try:
        entries = _resolve_status_projects(args)
    except ValueError as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1

    for entry in entries:
        if not entry["path"].is_dir():
            print(
                "error: project directory not found: %s" % entry["path"],
                file=sys.stderr,
            )
            return 1

    results = [
        inspect_project_status(
            entry,
            timeout=args.timeout,
            skip_feed=args.skip_feed,
            allow_http=args.allow_http,
        )
        for entry in entries
    ]

    if args.json:
        print(
            json.dumps(
                {
                    "schema_version": 1,
                    "projects": results,
                },
                indent=2,
                ensure_ascii=False,
            )
        )
    else:
        print(format_status_table(results))

    if args.strict:
        for item in results:
            if item["integrity"] != "clean" or item["feed_status"] in ("error", "degraded"):
                return 1
    return 0


# ---------------------------------------------------------------------------
# Argument parser & CLI entrypoint
# ---------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="update_kit.py",
        description="AppUpdateKit release, versioning, feed, sync, and status CLI.",
    )
    subparsers = parser.add_subparsers(dest="command")

    # 1. bump
    bump_parser = subparsers.add_parser(
        "bump",
        help="Read or bump MARKETING_VERSION, CURRENT_PROJECT_VERSION, and synced Swift CLI constants.",
    )
    bump_parser.add_argument(
        "action",
        nargs="?",
        default=None,
        help="One of 'patch', 'minor', 'major', 'build', or an explicit strict X.Y.Z SemVer string.",
    )
    bump_parser.add_argument(
        "--target",
        default=None,
        help="Named target from JSON config (e.g. 'macos', 'ios').",
    )
    bump_parser.add_argument(
        "--build",
        default=None,
        help="Explicit positive integer build number override (no leading zeros).",
    )
    bump_parser.add_argument(
        "--show",
        action="store_true",
        help="Print current version and build settings without modifying files.",
    )
    bump_parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print planned version and build changes without modifying files.",
    )
    bump_parser.add_argument(
        "--root",
        default=".",
        help="Repository root directory (default: current directory).",
    )
    bump_parser.add_argument(
        "--config",
        default=None,
        help="Path to JSON config file (default: auto-discover update-kit.json in --root).",
    )
    bump_parser.add_argument(
        "--skip-git-tag-check",
        action="store_true",
        help="Skip Git v* release-tag SemVer, build monotonicity, and build-only checks.",
    )
    bump_parser.add_argument(
        "--prerelease",
        action="store_true",
        help="With 'build': the next -preview.N / -beta.N of the same target version.",
    )
    bump_parser.add_argument(
        "--project-yml",
        default=None,
        help="Optional override for relative project.yml path.",
    )
    bump_parser.add_argument(
        "--release-version-key",
        default=None,
        help="Optional required <APP>_RELEASE_VERSION setting key to enforce.",
    )
    bump_parser.add_argument(
        "--swift-version-file",
        action="append",
        default=None,
        help="Optional relative Swift file path whose `static let version` stays synced.",
    )
    bump_parser.set_defaults(func=cmd_bump)

    # 2. changelog
    changelog_parser = subparsers.add_parser(
        "changelog",
        help="Validate bilingual CHANGELOG.md sections or extract promoted release notes.",
    )
    cl_mode = changelog_parser.add_mutually_exclusive_group(required=True)
    cl_mode.add_argument(
        "--section",
        metavar="VERSION",
        help="Extract ## [VERSION], promote ###+ headings one level, and print to stdout.",
    )
    cl_mode.add_argument(
        "--check",
        metavar="VERSION",
        help="Validate that ## [VERSION] has valid non-empty English and 简体中文 sections.",
    )
    changelog_parser.add_argument(
        "--changelog",
        default=None,
        help="Path to CHANGELOG.md (default: configured changelog or <root>/CHANGELOG.md).",
    )
    changelog_parser.add_argument(
        "--output",
        default=None,
        help="Optional output file path for --section (default: stdout).",
    )
    changelog_parser.add_argument(
        "--root",
        default=".",
        help="Repository root directory (default: current directory).",
    )
    changelog_parser.add_argument(
        "--config",
        default=None,
        help="Optional path to JSON config file.",
    )
    changelog_parser.set_defaults(func=cmd_changelog)

    # 3. make-feed
    make_feed_parser = subparsers.add_parser(
        "make-feed",
        help="Generate a schema_version 1 flat updates.json feed for a Stable DMG.",
    )
    make_feed_parser.add_argument("--dmg", required=True, help="Path to the DMG file.")
    make_feed_parser.add_argument(
        "--version",
        required=True,
        help="Strict 3-part Stable SemVer X.Y.Z (no leading zeros or prerelease suffix).",
    )
    make_feed_parser.add_argument(
        "--build",
        required=True,
        help="Positive integer build number string (no leading zeros).",
    )
    make_feed_parser.add_argument(
        "--base-url",
        required=True,
        help="Clean HTTPS directory URL on default port 443 serving the DMG.",
    )
    make_feed_parser.add_argument(
        "--notes-file",
        default=None,
        help="Optional path to Markdown release notes.",
    )
    make_feed_parser.add_argument(
        "--minimum-system-version",
        default=None,
        help="Minimum supported macOS version (2-or-3-part without leading zeros; default: config or 15.0).",
    )
    make_feed_parser.add_argument(
        "--published-at",
        default=None,
        help="Optional ISO-8601 UTC timestamp (default: current UTC time).",
    )
    make_feed_parser.add_argument(
        "--allowed-host",
        action="append",
        default=None,
        help="Allowed download hostname (repeatable or comma-separated; overrides default allowlist).",
    )
    make_feed_parser.add_argument(
        "--output",
        required=True,
        help="Output JSON file path.",
    )
    make_feed_parser.add_argument(
        "--root",
        default=".",
        help="Repository root directory for optional config discovery.",
    )
    make_feed_parser.add_argument(
        "--config",
        default=None,
        help="Optional path to JSON config file.",
    )
    make_feed_parser.set_defaults(func=cmd_make_feed)

    # 4. sync
    sync_parser = subparsers.add_parser(
        "sync",
        help="Populate <project>/Packages/AppUpdateKit from a base Git tag with lock.json.",
    )
    sync_parser.add_argument(
        "--tag",
        required=True,
        help="Git tag in the base AppUpdateKit repository to sync from.",
    )
    sync_parser.add_argument(
        "--repo",
        required=True,
        help="Path to the local base AppUpdateKit Git repository.",
    )
    sync_parser.add_argument(
        "--project",
        "--root",
        dest="project",
        default=".",
        help="Target consumer project root directory (default: current directory).",
    )
    sync_parser.add_argument(
        "--dest",
        default=None,
        help="Optional destination directory override (default: <project>/Packages/AppUpdateKit).",
    )
    sync_parser.add_argument(
        "--config",
        default=None,
        help="Optional path to consumer project JSON config file.",
    )
    sync_parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Validate integrity and tag contents without modifying files.",
    )
    sync_parser.set_defaults(func=cmd_sync)

    # 5. check-feed
    check_feed_parser = subparsers.add_parser(
        "check-feed",
        help="Anonymously fetch and validate live updates.json feed URLs.",
    )
    check_feed_parser.add_argument(
        "urls",
        nargs="+",
        help="One or more updates.json URLs to fetch and validate.",
    )
    check_feed_parser.add_argument(
        "--schema",
        choices=FEED_SCHEMAS,
        default="flat-v1",
        help="Expected updates.json schema (default: flat-v1).",
    )
    check_feed_parser.add_argument(
        "--timeout",
        type=float,
        default=DEFAULT_FEED_TIMEOUT,
        help="Per-request HTTP timeout in seconds (default: 10.0).",
    )
    check_feed_parser.add_argument(
        "--allowed-host",
        action="append",
        default=None,
        help="Optional allowed download_url hostname(s) for flat-v1 validation.",
    )
    check_feed_parser.add_argument(
        "--allow-http",
        action="store_true",
        help="Allow non-loopback http:// feed URLs (loopback http:// is always allowed).",
    )
    check_feed_parser.add_argument(
        "--json",
        action="store_true",
        help="Emit machine-readable JSON output.",
    )
    check_feed_parser.set_defaults(func=cmd_check_feed)

    # 6. status
    status_parser = subparsers.add_parser(
        "status",
        help="Report locked base tag, local copy integrity, and live feed availability.",
    )
    status_parser.add_argument(
        "projects",
        nargs="*",
        help="Project directories to inspect (default: --root or workspace --config).",
    )
    status_parser.add_argument(
        "--root",
        default=None,
        help="Default project directory when no positional projects or workspace config are given.",
    )
    status_parser.add_argument(
        "--config",
        default=None,
        help="Path to a workspace JSON config (with 'projects') or single-project config.",
    )
    status_parser.add_argument(
        "--feed-url",
        action="append",
        default=None,
        help="Override feed URL(s) to check for inspected project(s).",
    )
    status_parser.add_argument(
        "--schema",
        choices=FEED_SCHEMAS,
        default=None,
        help="Override expected feed schema for inspected project(s).",
    )
    status_parser.add_argument(
        "--timeout",
        type=float,
        default=DEFAULT_FEED_TIMEOUT,
        help="Per-request HTTP timeout in seconds (default: 10.0).",
    )
    status_parser.add_argument(
        "--skip-feed",
        action="store_true",
        help="Skip live HTTP feed availability checks.",
    )
    status_parser.add_argument(
        "--allow-http",
        action="store_true",
        help="Allow non-loopback http:// feed URLs.",
    )
    status_parser.add_argument(
        "--json",
        action="store_true",
        help="Emit machine-readable JSON output.",
    )
    status_parser.add_argument(
        "--strict",
        action="store_true",
        help="Exit non-zero if any project is not clean or has a failing feed.",
    )
    status_parser.set_defaults(func=cmd_status)

    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if not getattr(args, "command", None):
        parser.print_help(sys.stderr)
        return 2
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
