#!/usr/bin/env python3
"""Extract and validate bilingual release-note sections from Jing's CHANGELOG.md.

Thin wrapper delegating to Packages/AppUpdateKit/CLI/update_kit.py `changelog`.

Usage:
    python3 scripts/build_changelog.py --section 0.1.0
    python3 scripts/build_changelog.py --section 0.2.0-preview.1
    python3 scripts/build_changelog.py --section 0.2.0-beta.1
    python3 scripts/build_changelog.py --check 0.1.0
"""

import importlib.util
import sys
from pathlib import Path

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parent.parent
CLI_PATH = REPO_ROOT / "Packages" / "AppUpdateKit" / "CLI" / "update_kit.py"
DEFAULT_CONFIG = REPO_ROOT / "update-kit.json"


def _has_flag(argv, flag):
    prefix = flag + "="
    return any(arg == flag or arg.startswith(prefix) for arg in argv)


def _load_cli():
    if not CLI_PATH.is_file():
        print("error: AppUpdateKit CLI not found: %s" % CLI_PATH, file=sys.stderr)
        return None
    spec = importlib.util.spec_from_file_location("app_update_kit_cli", str(CLI_PATH))
    if spec is None or spec.loader is None:
        print("error: could not load AppUpdateKit CLI: %s" % CLI_PATH, file=sys.stderr)
        return None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def main(argv):
    cli = _load_cli()
    if cli is None:
        return 1

    forwarded = list(argv)
    defaults = []
    if not any(arg in ("-h", "--help") for arg in forwarded):
        if not _has_flag(forwarded, "--root"):
            defaults.extend(["--root", str(REPO_ROOT)])
        if not _has_flag(forwarded, "--config") and DEFAULT_CONFIG.is_file():
            defaults.extend(["--config", str(DEFAULT_CONFIG)])

    return cli.main(["changelog"] + defaults + forwarded)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
