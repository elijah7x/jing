"""Exercise the two GUI entry points with synthetic data and a private Trash."""
import os
from pathlib import Path
import plistlib
import shlex
import shutil
import subprocess
import tempfile
import unittest

ENGINE = Path(__file__).resolve().parents[1] / 'Engine'
# Parallel runs need separate ids: a running check matches command lines.
BID = 'org.jing.SelectionFixture' + os.environ.get('JING_TEST_SHARD', '')

BREW_STUB = """#!/bin/bash
printf '%s\\n' "$*" >> @LOG@
if [[ "${1:-}" == list && "${2:-}" == --cask ]]; then
    [[ ! -f @LISTING@ ]] || cat @LISTING@
    exit 0
fi
if [[ "${1:-}" == info && "${2:-}" == --cask ]]; then
    token="${3:-}"
    [[ -f @LISTING@ ]] && grep -qxF "$token" @LISTING@ || exit 1
    printf '==> %s: 1.0\\n' "$token"
    printf '  %s (app)\\n' @APP@
@EXTRA_INFO@
    exit 0
fi
if [[ "${1:-}" == uninstall ]]; then
@ACTION@
fi
exit 1
"""


def stamp(path):
    s = path.lstat()
    return f'{s.st_dev}:{s.st_ino}:{s.st_mtime_ns // 1000000000}'


def encode(*paths):
    return b''.join(os.fsencode(path) + b'\0' + stamp(path).encode() + b'\0' for path in paths)


class Selection(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='jing-select-')
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.trash = self.home / 'MockTrash'
        self.app = self.home / 'Applications/Testing Jing.app'
        self.info = self.app / 'Contents/Info.plist'
        self.cache = self.home / 'Library/Caches' / BID
        self.logs = self.home / 'Library/Logs' / BID
        self.pref = self.home / 'Library/Preferences' / (BID + '.plist')
        self.rules = self.home / '.config/mole/whitelist'
        for d in [self.trash, self.info.parent, self.cache, self.logs, self.pref.parent,
                  self.rules.parent, self.home / 'tmp']:
            d.mkdir(parents=True)
        self.info.write_bytes(plistlib.dumps(dict(CFBundleIdentifier=BID, CFBundlePackageType='APPL')))
        self.pref.write_text('settings')
        (self.cache / 'payload').write_text('cache')
        (self.logs / 'report').write_text('report')
        self.env = dict(HOME=str(self.home), TMPDIR=str(self.home / 'tmp'),
                        PATH='/usr/bin:/bin:/usr/sbin:/sbin', TERM='dumb',
                        MOLE_TEST_NO_AUTH='1', MOLE_TEST_TRASH_DIR=str(self.trash))
        self.uninstall = ['uninstall-selected.sh', self.app, BID, stamp(self.app), stamp(self.info)]
        self.clean = ['clean-selected.sh', 'user']

    def invoke(self, args, payload, *, may_reject=False, detailed=False):
        result = subprocess.run(['/bin/bash', ENGINE / args[0], *args[1:]], input=payload,
                                capture_output=True, timeout=100, env=self.env)
        if not may_reject:
            self.assertEqual(result.returncode, 0, result.stderr[-600:])
        if not result.stdout:
            self.assertTrue(may_reject and result.returncode != 0, result.stderr[-600:])
            return {}
        fields = result.stdout.decode().split('\0')
        self.assertEqual(fields.pop(), '')
        self.assertEqual(len(fields) % 3, 0)
        rows = {}
        for i in range(0, len(fields), 3):
            path, status, reason = fields[i:i+3]
            self.assertNotIn(Path(path), rows)
            self.assertIn(status, ('trashed', 'uninstalled', 'deleted', 'skipped', 'failed'))
            self.assertTrue(reason)
            if status not in ('trashed', 'uninstalled', 'deleted'):
                print(Path(path).name, status, reason, flush=True)
            rows[Path(path)] = (status, reason) if detailed else status
        return rows

    def prepare_brew_cask(self, action, *, extra_info='', include_flag=True):
        cask_app = self.app.parent / 'JingFixture.app'
        self.app.rename(cask_app)
        self.app = cask_app
        self.info = self.app / 'Contents/Info.plist'
        self.uninstall = ['uninstall-selected.sh', self.app, BID, stamp(self.app), stamp(self.info)]
        if include_flag:
            self.uninstall.append('--homebrew')
        bin_dir = self.home / 'fakebin'
        bin_dir.mkdir()
        log = self.home / 'brew.log'
        listing = self.home / 'brew-list'
        listing.write_text('jingfixture\n')
        script = bin_dir / 'brew'
        script.write_text(BREW_STUB
                          .replace('@ACTION@', action)
                          .replace('@EXTRA_INFO@', extra_info)
                          .replace('@LOG@', shlex.quote(str(log)))
                          .replace('@LISTING@', shlex.quote(str(listing)))
                          .replace('@APP@', shlex.quote(str(self.app))))
        script.chmod(0o755)
        self.env['PATH'] = f'{bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin'
        return log

    def refused(self, args, payload, path):
        result = self.invoke(args, payload, may_reject=True)
        if result:
            self.assertIn(result[path], ('skipped', 'failed'))
        self.assertTrue(path.exists())
        self.assertFalse(list(self.trash.iterdir()))

    def preview_uninstall(self, app=None):
        result = subprocess.run(
            ['/bin/bash', ENGINE / 'preview.sh', 'uninstall', str(app or self.app)],
            capture_output=True, timeout=60, env=self.env,
        )
        self.assertEqual(result.returncode, 0, result.stderr.decode(errors='replace')[-600:])
        fields = result.stdout.decode().split('\0')
        self.assertEqual(fields.pop(), '')
        self.assertEqual(len(fields) % 6, 0)
        rows = {}
        for i in range(0, len(fields), 6):
            kind, path, bid, policy, reason, amount = fields[i:i+6]
            rows[Path(path)] = dict(kind=kind, bundle_id=bid, policy=policy,
                                    reason=reason, amount=amount)
        return rows

    @unittest.skipUnless(Path('/usr/bin/sandbox-exec').exists(), 'requires macOS sandbox-exec')
    def test_full_scope(self):
        # Limit the broader upstream scan to an isolated user directory.
        # Process inspection may be denied, so a reverse-DNS cache must be
        # preserved if its owner cannot be checked.
        resources = self.home / 'Resources'
        for component in ['Engine', 'Vendor']:
            shutil.copytree(ENGINE.parent / component, resources / component)
        loose = self.cache.parent / 'Jing Loose Cache'
        loose.mkdir()
        (loose / 'temporary').write_text('sample')
        profile = f"""(version 1)
        (allow default)
        (deny network*)
        (deny file-write* (subpath "/Users") (subpath "/private/var/folders")
                          (subpath "/Applications") (subpath "/Volumes"))
        (deny file-read-data (subpath "/Users") (subpath "/Volumes"))
        (allow file-read* file-write* (subpath "{self.home}"))"""
        def invoke(script, args, payload=b''):
            p = subprocess.run(['/usr/bin/sandbox-exec', '-p', profile, '/bin/bash',
                                resources / 'Engine' / script, *args], cwd=self.home, input=payload,
                               env=self.env, capture_output=True, timeout=120)
            self.assertEqual(p.returncode, 0, p.stderr[-400:])
            return p.stdout
        fields = invoke('preview.sh', ['clean', 'full']).split(b'\0')
        self.assertEqual(fields.pop(), b'')
        self.assertEqual(len(fields) % 7, 0)
        for item in (loose, self.logs):
            self.assertIn(os.fsencode(item), fields[5::7])
        self.assertFalse(list(self.trash.iterdir()))
        self.assertEqual(invoke('clean-selected.sh', ['full'], encode(loose, self.logs)),
                         b''.join(os.fsencode(p) + b'\0deleted\0ok\0' for p in [loose, self.logs]))
        self.assertTrue(self.cache.exists() and self.pref.exists())
        self.assertFalse(loose.exists() or self.logs.exists())
        self.assertFalse(list(self.trash.iterdir()))

    def test_clean_selection(self):
        self.assertEqual(self.invoke(self.clean, encode(self.cache)), {self.cache: 'deleted'})
        self.assertFalse(self.cache.exists())
        self.assertFalse(list(self.trash.iterdir()))
        self.assertEqual((self.logs / 'report').read_text(), 'report')
        self.assertEqual(self.pref.read_text(), 'settings')

    @unittest.skipIf(os.geteuid() == 0, 'requires non-root user')
    def test_clean_system_preview_requires_root(self):
        result = subprocess.run(['/bin/bash', ENGINE / 'preview.sh', 'clean', 'system'],
                                capture_output=True, timeout=60, env=self.env)
        self.assertEqual(result.returncode, 77, result.stderr[-600:])

    @unittest.skipIf(os.geteuid() == 0, 'requires non-root user')
    def test_clean_system_selected_requires_root(self):
        result = subprocess.run(['/bin/bash', ENGINE / 'clean-selected.sh', 'system'],
                                input=b'', capture_output=True, timeout=60, env=self.env)
        self.assertEqual(result.returncode, 77, result.stderr[-600:])

    @unittest.skipIf(os.geteuid() == 0, 'requires non-root user')
    def test_uninstall_privileged_requires_root(self):
        args = [*self.uninstall, '--privileged']
        result = subprocess.run(['/bin/bash', ENGINE / args[0], *args[1:]],
                                input=encode(self.cache), capture_output=True,
                                timeout=60, env=self.env)
        self.assertEqual(result.returncode, 77, result.stderr[-600:])

    def test_preview_personal_data_defaults(self):
        support = self.home / 'Library/Application Support' / BID
        support.mkdir(parents=True)
        (support / 'settings.json').write_text('{}')
        rows = self.preview_uninstall()
        for path, kind in [(self.pref, 'settings'), (support, 'data')]:
            with self.subTest(path=path):
                self.assertIn(path, rows)
                self.assertEqual(rows[path]['kind'], kind)
                self.assertEqual(rows[path]['bundle_id'], BID)
                self.assertEqual(rows[path]['policy'], 'recommended')
                self.assertEqual(rows[path]['reason'], 'personalData')

    def test_preview_personal_data_blocked_by_sibling_copy(self):
        support = self.home / 'Library/Application Support' / BID
        support.mkdir(parents=True)
        (support / 'settings.json').write_text('{}')
        sibling = self.app.parent / 'Other Copy.app/Contents'
        sibling.mkdir(parents=True)
        (sibling / 'Info.plist').write_bytes(self.info.read_bytes())
        rows = self.preview_uninstall()
        self.assertEqual(rows[self.app]['reason'], 'sharedDataKept')
        for path in [self.pref, support]:
            with self.subTest(path=path):
                if path in rows:
                    self.assertEqual(rows[path]['policy'], 'blocked')
                    self.assertEqual(rows[path]['reason'], 'shared')
        receipts = self.invoke(self.uninstall, encode(self.pref, support), detailed=True)
        self.assertEqual(receipts, {
            self.pref: ('skipped', 'shared'),
            support: ('skipped', 'shared'),
        })
        self.assertTrue(self.pref.is_file())
        self.assertTrue((support / 'settings.json').is_file())

    def test_clean_trash_direct_child_is_deleted(self):
        trash_root = self.home / '.Trash'
        trashed = trash_root / 'discarded-cache'
        trashed.mkdir(parents=True)
        (trashed / 'payload').write_text('discarded')
        rows = self.invoke(self.clean, encode(trashed), detailed=True)
        self.assertEqual(rows, {trashed: ('deleted', 'ok')})
        self.assertFalse(trashed.exists())
        self.assertTrue(trash_root.is_dir())
        self.assertFalse(list(self.trash.iterdir()))

    def test_clean_cache_path_with_app_segment(self):
        bundle_cache = self.cache.parent / 'Testing.app'
        bundle_cache.mkdir()
        (bundle_cache / 'payload').write_text('cache')
        rows = self.invoke(self.clean, encode(bundle_cache), detailed=True)
        self.assertEqual(rows, {bundle_cache: ('deleted', 'ok')})
        self.assertFalse(bundle_cache.exists())
        self.assertFalse(list(self.trash.iterdir()))

    def test_clean_forged_reuse_ledger_ignored(self):
        forged = self.home / 'private-ledger-forged'
        forged.write_text('keep')
        dev, ino, _ = stamp(forged).split(':')
        ledger = self.home / 'forged-ledger'
        ledger.write_bytes(b'\0'.join([
            f'inode:{dev}:{ino}'.encode(), b'1', b'1', b'true', b'User essentials',
            os.fsencode(forged), b'',
        ]) + b'\0')
        ledger.chmod(0o600)
        self.env['JING_REUSE_LEDGER'] = str(ledger)
        self.env['JING_REUSE_LEDGER_MODE'] = 'user'
        result = subprocess.run(['/bin/bash', ENGINE / 'clean-selected.sh', 'user'],
                                input=encode(forged), capture_output=True, timeout=100, env=self.env)
        self.assertEqual(result.returncode, 0, result.stderr[-600:])
        self.assertNotIn(b'reusing scan ledger', result.stderr)
        fields = result.stdout.decode().split('\0')
        self.assertEqual(len(fields), 4)
        self.assertEqual(fields[0], str(forged))
        self.assertEqual(fields[1], 'skipped')
        self.assertEqual(fields[2], 'unsupported')
        self.assertEqual(fields[3], '')
        self.assertEqual(forged.read_text(), 'keep')
        self.assertFalse(list(self.trash.iterdir()))

    def test_clean_readonly_parent_reports_admin_required(self):
        logs_root = self.logs.parent
        logs_root.chmod(0o555)
        self.addCleanup(lambda: logs_root.chmod(0o755))
        rows = self.invoke(self.clean, encode(self.logs), detailed=True)
        self.assertEqual(rows, {self.logs: ('skipped', 'adminRequired')})
        self.assertEqual((self.logs / 'report').read_text(), 'report')
        self.assertFalse(list(self.trash.iterdir()))

    def test_clean_replaced(self):
        payload = encode(self.cache)
        self.cache.rename(self.home / 'old')
        self.cache.mkdir()
        (self.cache / 'new').write_text('new')
        self.refused(self.clean, payload, self.cache)
        self.assertEqual((self.cache / 'new').read_text(), 'new')

    def test_clean_whitelist_changed(self):
        payload = encode(self.cache)
        self.rules.write_text(str(self.cache) + '\n')
        self.refused(self.clean, payload, self.cache)

    def test_mixed_clean_receipt(self):
        payload = encode(self.cache, self.logs)
        self.rules.write_text(str(self.logs) + '\n')
        self.assertEqual(self.invoke(self.clean, payload), {self.cache: 'deleted', self.logs: 'skipped'})
        self.assertFalse(self.cache.exists())
        self.assertEqual((self.logs / 'report').read_text(), 'report')
        self.assertFalse(list(self.trash.iterdir()))

    def test_clean_symlink_swap(self):
        payload = encode(self.cache)
        safe = self.home / 'untouched'
        self.cache.rename(safe)
        self.cache.symlink_to(safe, target_is_directory=True)
        self.refused(self.clean, payload, self.cache)
        self.assertEqual((safe / 'payload').read_text(), 'cache')

    def test_uninstall_app_and_cache(self):
        expected = {self.cache: 'trashed', self.app: 'trashed'}
        self.assertEqual(self.invoke(self.uninstall, encode(self.cache, self.app)), expected)
        self.assertFalse(self.cache.exists() or self.app.exists())
        self.assertEqual(len(list(self.trash.iterdir())), 2)
        self.assertEqual(self.pref.read_text(), 'settings')
        self.assertTrue(self.logs.exists())

    def test_uninstall_only_app(self):
        self.assertEqual(self.invoke(self.uninstall, encode(self.app)), {self.app: 'trashed'})
        self.assertFalse(self.app.exists())
        self.assertEqual(len(list(self.trash.rglob('Info.plist'))), 1)
        self.assertTrue(self.cache.exists())
        self.assertEqual(self.pref.read_text(), 'settings')

    def test_uninstall_only_data(self):
        self.assertEqual(self.invoke(self.uninstall, encode(self.cache)), {self.cache: 'trashed'})
        self.assertTrue(self.info.exists())
        self.assertFalse(self.cache.exists())
        self.assertTrue(self.logs.exists())
        self.assertEqual(self.pref.read_text(), 'settings')
        self.assertEqual(len(list(self.trash.rglob('payload'))), 1)

    def test_brew_cask_uninstall_success(self):
        log = self.prepare_brew_cask("""    rm -f -- @LISTING@
    rm -rf -- @APP@
    exit 0""")
        rows = self.invoke(self.uninstall, encode(self.cache, self.app), detailed=True)
        self.assertEqual(rows, {self.cache: ('trashed', 'ok'),
                                self.app: ('uninstalled', 'brewUninstalled')})
        self.assertFalse(self.app.exists() or self.info.exists() or self.cache.exists())
        self.assertEqual(len(list(self.trash.iterdir())), 1)
        self.assertEqual([p.read_text() for p in self.trash.rglob('payload')], ['cache'])
        self.assertEqual(self.pref.read_text(), 'settings')
        self.assertTrue(self.logs.exists())
        calls = [line.split() for line in log.read_text().splitlines()]
        uninstalls = [call for call in calls if call and call[0] == 'uninstall']
        self.assertTrue(uninstalls)
        for call in uninstalls:
            self.assertIn('--cask', call)
            self.assertNotIn('--zap', call)
            self.assertIn('jingfixture', call)

    def test_brew_cask_failure_keeps_installed_package(self):
        self.prepare_brew_cask("""    echo 'Error: brew uninstall failed' >&2
    exit 1""")
        rows = self.invoke(self.uninstall, encode(self.cache, self.app), detailed=True)
        self.assertEqual(rows, {self.cache: ('skipped', 'brewFailed'),
                                self.app: ('failed', 'brewFailed')})
        self.assertTrue(self.info.is_file() and self.cache.exists())
        self.assertFalse(list(self.trash.iterdir()))

    def test_brew_cask_requires_admin(self):
        self.prepare_brew_cask("""    echo 'sudo: a terminal is required to read the password'
    exit 1""")
        rows = self.invoke(self.uninstall, encode(self.cache, self.app), detailed=True)
        self.assertEqual(rows, {self.cache: ('skipped', 'brewNeedsAdmin'),
                                self.app: ('skipped', 'brewNeedsAdmin')})
        self.assertTrue(self.info.is_file() and self.cache.exists())
        self.assertFalse(list(self.trash.iterdir()))

    def test_brew_cask_untracked_fallback(self):
        self.prepare_brew_cask("""    rm -f -- @LISTING@
    echo 'Error: Cask has been uninstalled' >&2
    exit 1""")
        rows = self.invoke(self.uninstall, encode(self.cache, self.app), detailed=True)
        self.assertEqual(rows, {self.cache: ('trashed', 'ok'),
                                self.app: ('trashed', 'ok')})
        self.assertFalse(self.app.exists() or self.cache.exists())
        self.assertEqual(len(list(self.trash.iterdir())), 2)
        self.assertEqual([p.read_text() for p in self.trash.rglob('payload')], ['cache'])
        self.assertEqual(len(list(self.trash.rglob('Info.plist'))), 1)

    def test_brew_cask_timeout(self):
        self.prepare_brew_cask("    exit 124")
        rows = self.invoke(self.uninstall, encode(self.cache, self.app), detailed=True)
        self.assertEqual(rows, {self.cache: ('skipped', 'brewTimeout'),
                                self.app: ('failed', 'brewTimeout')})
        self.assertTrue(self.info.is_file() and self.cache.exists())
        self.assertFalse(list(self.trash.iterdir()))

    def test_brew_cask_without_flag_refuses_silent_switch(self):
        log = self.prepare_brew_cask("    exit 0", include_flag=False)
        rows = self.invoke(self.uninstall, encode(self.cache, self.app), detailed=True)
        self.assertEqual(rows, {self.cache: ('skipped', 'changed'),
                                self.app: ('skipped', 'changed')})
        self.assertTrue(self.info.is_file() and self.cache.exists())
        self.assertFalse(list(self.trash.iterdir()))
        calls = [line.split() for line in log.read_text().splitlines()]
        self.assertFalse([c for c in calls if c and c[0] == 'uninstall'])

    def test_brew_shared_multi_app_cask_never_runs_brew(self):
        log = self.prepare_brew_cask("    exit 0", extra_info="    printf '  Sibling.app (app)\\n'")
        # Preview must not mark a multi-app shared cask as homebrew.
        p = subprocess.run(['/bin/bash', ENGINE / 'preview.sh', 'uninstall', str(self.app)],
                           capture_output=True, timeout=60, env=self.env)
        self.assertEqual(p.returncode, 0, p.stderr[-400:])
        first = p.stdout.decode().split('\0')[:6]
        self.assertEqual(first[4], 'immediate')
        # Calling with --homebrew refuses to wipe a shared cask.
        rows = self.invoke(self.uninstall, encode(self.cache, self.app), detailed=True)
        self.assertEqual(rows, {self.cache: ('skipped', 'changed'),
                                self.app: ('skipped', 'changed')})
        # Calling without --homebrew trashes only this app safely without invoking brew uninstall.
        trash_args = self.uninstall[:-1]
        rows = self.invoke(trash_args, encode(self.cache, self.app), detailed=True)
        self.assertEqual(rows, {self.cache: ('trashed', 'ok'),
                                self.app: ('trashed', 'ok')})
        calls = [line.split() for line in log.read_text().splitlines()]
        self.assertFalse([c for c in calls if c and c[0] == 'uninstall'])

    def test_brew_cask_preview_keeps_homebrew_when_parent_readonly(self):
        self.prepare_brew_cask("    exit 0")
        apps_dir = self.app.parent
        apps_dir.chmod(0o555)
        self.addCleanup(lambda: apps_dir.chmod(0o755))
        p = subprocess.run(['/bin/bash', ENGINE / 'preview.sh', 'uninstall', str(self.app)],
                           capture_output=True, timeout=60, env=self.env)
        self.assertEqual(p.returncode, 0, p.stderr[-400:])
        first = p.stdout.decode().split('\0')[:6]
        self.assertEqual(first[0], 'app')
        self.assertEqual(first[4], 'homebrew')

    def test_uninstall_second_copy(self):
        sibling = self.app.parent / 'Other Copy.app/Contents'
        sibling.mkdir(parents=True)
        (sibling / 'Info.plist').write_bytes(self.info.read_bytes())
        self.refused(self.uninstall, encode(self.cache), self.cache)

    def test_uninstall_respects_shared_mole_whitelist_glob(self):
        self.rules.write_text('~/Library/Caches/org.jing.*\n')
        rows = self.invoke(self.uninstall, encode(self.cache), detailed=True)
        self.assertEqual(rows, {self.cache: ('skipped', 'protected')})
        self.assertTrue((self.cache / 'payload').is_file())
        self.assertFalse(list(self.trash.iterdir()))

    def test_trash_remnants_fail_closed_when_brew_info_unverifiable(self):
        trash_dir = self.home / '.Trash'
        trash_dir.mkdir()
        trashed_app = trash_dir / self.app.name
        self.app.rename(trashed_app)
        trashed_info = trashed_app / 'Contents/Info.plist'
        bin_dir = self.home / 'fakebin-unverifiable'
        bin_dir.mkdir()
        stub = bin_dir / 'brew'
        stub.write_text("#!/bin/bash\nif [[ \"$1\" == list && \"$2\" == --cask ]]; then\n  echo mystery\n  exit 0\nfi\nexit 1\n")
        stub.chmod(0o755)
        self.env['PATH'] = f'{bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin'
        args = ['uninstall-selected.sh', trashed_app, BID,
                stamp(trashed_app), stamp(trashed_info), '--trash-remnants']
        rows = self.invoke(args, encode(self.cache), detailed=True)
        self.assertEqual(rows, {self.cache: ('skipped', 'unsupported')})
        self.assertTrue((self.cache / 'payload').is_file())

    def test_uninstall_replaced_plist(self):
        payload = encode(self.app)
        old = self.home / 'prior.plist'
        self.info.rename(old)
        self.info.write_bytes(old.read_bytes())
        self.refused(self.uninstall, payload, self.app)
        self.assertTrue(self.info.is_file())

    def test_uninstall_uppercase_app_suffix(self):
        upper_app = self.home / 'Applications/Upper Fixture.APP'
        upper_info = upper_app / 'Contents/Info.plist'
        upper_info.parent.mkdir(parents=True)
        upper_info.write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'org.jing.UpperFixture',
            'CFBundleName': 'Upper Fixture',
        }))
        preview = subprocess.run(
            ['/bin/bash', ENGINE / 'preview.sh', 'uninstall', str(upper_app)],
            capture_output=True, timeout=60, env=self.env,
        )
        self.assertEqual(preview.returncode, 0, preview.stderr.decode(errors='replace')[-600:])
        fields = preview.stdout.decode().split('\0')
        self.assertEqual(fields[:3], ['app', str(upper_app), 'org.jing.UpperFixture'])
        args = ['uninstall-selected.sh', upper_app, 'org.jing.UpperFixture',
                stamp(upper_app), stamp(upper_info)]
        rows = self.invoke(args, encode(upper_app), detailed=True)
        self.assertEqual(rows, {upper_app: ('trashed', 'ok')})
        self.assertFalse(upper_app.exists())

    def test_clean_unavailable_simulator_routes_through_simctl(self):
        udid = '11111111-2222-3333-4444-555555555555'
        sim_dir = self.home / 'Library/Developer/CoreSimulator/Devices' / udid
        sim_dir.mkdir(parents=True)
        (sim_dir / 'device.plist').write_text('dummy')
        dev_dir = self.home / 'FakeXcode.app/Contents/Developer'
        dev_dir.mkdir(parents=True)
        bin_dir = self.home / 'fakebin-simctl'
        bin_dir.mkdir()
        log_file = self.home / 'simctl.log'
        # The host's own Xcode must not decide this test; the running guard has its own test.
        (bin_dir / 'pgrep').write_text('#!/bin/bash\nexit 1\n')
        (bin_dir / 'pgrep').chmod(0o755)
        (bin_dir / 'xcode-select').write_text(f'#!/bin/bash\necho "{dev_dir}"\n')
        (bin_dir / 'xcode-select').chmod(0o755)
        (bin_dir / 'xcrun').write_text(
            '#!/bin/bash\n'
            'if [[ "$1" == "--find" && "$2" == "simctl" ]]; then echo "/usr/bin/true"; exit 0; fi\n'
            'if [[ "$1" == "simctl" && "$2" == "list" && "$3" == "devices" && "$4" == "booted" ]]; then\n'
            '  echo \'{"devices":{}}\'; exit 0\n'
            'fi\n'
            'if [[ "$1" == "simctl" && "$2" == "list" && "$3" == "devices" && "$4" == "unavailable" ]]; then\n'
            f'  echo "    iPhone 15 ({udid}) (Shutdown) (unavailable, runtime profile not found)"; exit 0\n'
            'fi\n'
            'if [[ "$1" == "simctl" && "$2" == "delete" ]]; then\n'
            f'  echo "DELETE:$3" >> "{log_file}"\n'
            f'  if [[ "$3" == "{udid}" ]]; then rm -rf "{sim_dir}"; exit 0; fi\n'
            '  exit 1\n'
            'fi\n'
            'exit 0\n'
        )
        (bin_dir / 'xcrun').chmod(0o755)
        self.env['PATH'] = f'{bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin'
        self.env['DEVELOPER_DIR'] = str(dev_dir)
        rows = self.invoke(['clean-selected.sh', 'full'], encode(sim_dir), detailed=True)
        self.assertEqual(rows, {sim_dir: ('deleted', 'ok')})
        self.assertFalse(sim_dir.exists())
        self.assertEqual(log_file.read_text().strip(), f'DELETE:{udid}')

    def test_clean_derived_data_respects_xcode_guard_at_sink(self):
        dd_proj = self.home / 'Library/Developer/Xcode/DerivedData/Sample-abc'
        dd_proj.mkdir(parents=True)
        (dd_proj / 'build.db').write_text('cache')
        bin_dir = self.home / 'fakebin-xcode-race'
        bin_dir.mkdir()
        # Idle during preview (MOLE_DRY_RUN=1) so DerivedData enters the ledger;
        # Xcode starts before deletion (MOLE_DRY_RUN=0), so the deletion-boundary
        # guard must refuse permanent removal with skipped/running.
        (bin_dir / 'pgrep').write_text(
            '#!/bin/bash\n'
            'if [[ "$*" == *"Xcode"* && "${MOLE_DRY_RUN:-}" == "0" ]]; then\n'
            '  exit 0\n'
            'fi\n'
            'exit 1\n'
        )
        (bin_dir / 'pgrep').chmod(0o755)
        self.env['PATH'] = f'{bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin'
        rows = self.invoke(['clean-selected.sh', 'full'], encode(dd_proj), detailed=True)
        self.assertEqual(rows, {dd_proj: ('skipped', 'running')})
        self.assertTrue((dd_proj / 'build.db').is_file())

    def test_clean_project_cache_tracked_file_refused_at_sink(self):
        repo = self.home / 'Projects/demo'
        pycache = repo / '__pycache__'
        pycache.mkdir(parents=True)
        (pycache / 'mod.pyc').write_text('bytecode')
        subprocess.run(['/usr/bin/git', 'init', '-q', str(repo)], check=True, env=self.env)
        bin_dir = self.home / 'fakebin-git-race'
        bin_dir.mkdir()
        # Untracked during preview (MOLE_DRY_RUN=1), tracked at the Phase 3
        # deletion boundary (MOLE_DRY_RUN=0) without changing directory identity.
        (bin_dir / 'git').write_text(
            '#!/bin/bash\n'
            'if [[ "$*" == *"ls-files"* && "${MOLE_DRY_RUN:-}" == "0" ]]; then\n'
            '  echo "__pycache__/mod.pyc"\n'
            '  exit 0\n'
            'fi\n'
            'exec /usr/bin/git "$@"\n'
        )
        (bin_dir / 'git').chmod(0o755)
        self.env['PATH'] = f'{bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin'
        rows = self.invoke(['clean-selected.sh', 'full'], encode(pycache), detailed=True)
        self.assertEqual(rows, {pycache: ('skipped', 'protected')})
        self.assertTrue((pycache / 'mod.pyc').is_file())

    def test_out_of_scope(self):
        unrelated = self.home / 'private notes.txt'
        unrelated.write_text('keep')
        for args in [self.clean, self.uninstall]:
            with self.subTest(script=args[0]):
                self.refused(args, encode(unrelated), unrelated)
                self.assertEqual(unrelated.read_text(), 'keep')

    def test_truncated_input(self):
        for args in [self.clean, self.uninstall]:
            with self.subTest(script=args[0]):
                self.refused(args, encode(self.cache)[:-1], self.cache)


if __name__ == '__main__':
    unittest.main(verbosity=2)
