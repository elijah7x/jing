"""Regression checks for selective clean/uninstall and --trash-remnants.

Every test runs against a temporary HOME, a synthetic app bundle and a mock
Trash. The mock Trash doubles as the isolated ~/.Trash so trash-remnant and
restore/reinstall flows never touch the invoking user's data.
"""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ENGINE = Path(__file__).resolve().parents[1] / 'Engine'
BID = 'org.jing.SelectionRegression'


def stamp(path):
    s = path.lstat()
    return f'{s.st_dev}:{s.st_ino}:{s.st_mtime_ns // 1000000000}'


def encode(*paths):
    return b''.join(os.fsencode(path) + b'\0' + stamp(Path(path)).encode() + b'\0' for path in paths)


class SelectionRegression(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='jing-regression-')
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.trash = self.home / '.Trash'
        self.app = self.home / 'Applications/Testing Jing.app'
        self.info = self.app / 'Contents/Info.plist'
        self.cache = self.home / 'Library/Caches' / BID
        self.logs = self.home / 'Library/Logs' / BID
        self.pref = self.home / 'Library/Preferences' / (BID + '.plist')
        for directory in [self.trash, self.cache, self.logs, self.pref.parent, self.home / 'tmp']:
            directory.mkdir(parents=True)
        self.write_app(self.app)
        self.pref.write_text('settings')
        (self.cache / 'payload').write_text('cache')
        (self.logs / 'report').write_text('report')
        self.env = dict(
            HOME=str(self.home),
            TMPDIR=str(self.home / 'tmp'),
            PATH='/usr/bin:/bin:/usr/sbin:/sbin',
            TERM='dumb',
            MOLE_TEST_NO_AUTH='1',
            MOLE_TEST_TRASH_DIR=str(self.trash),
        )
        self.uninstall = ['uninstall-selected.sh', str(self.app), BID, stamp(self.app), stamp(self.info)]
        self.clean = ['clean-selected.sh', 'user']

    def write_app(self, path, bid=BID, name='Testing Jing'):
        contents = path / 'Contents'
        contents.mkdir(parents=True, exist_ok=True)
        plist = dict(
            CFBundleIdentifier=bid,
            CFBundleName=name,
            CFBundleExecutable=name,
            CFBundlePackageType='APPL',
        )
        (contents / 'Info.plist').write_bytes(plistlib.dumps(plist))

    def run_script(self, script, args=(), payload=b'', *, env=None):
        return subprocess.run(
            ['/bin/bash', str(script), *map(str, args)],
            input=payload,
            capture_output=True,
            timeout=120,
            env=env or self.env,
            cwd=self.home,
        )

    def parse_receipts(self, stdout):
        if not stdout:
            return []
        fields = stdout.decode().split('\0')
        self.assertEqual(fields.pop(), '')
        self.assertEqual(len(fields) % 3, 0)
        rows = []
        for i in range(0, len(fields), 3):
            path, status, reason = fields[i:i + 3]
            self.assertIn(status, ('trashed', 'skipped', 'failed'))
            self.assertTrue(reason)
            rows.append((Path(path), status, reason))
        return rows

    def invoke(self, args, payload=b'', *, protocol_error=False, env=None, engine=ENGINE):
        result = self.run_script(engine / args[0], args[1:], payload, env=env)
        rows = self.parse_receipts(result.stdout)
        # A crashed worker or missing receipt must never count as a safe refusal.
        if protocol_error:
            self.assertEqual(result.returncode, 64, result.stderr[-600:])
            self.assertEqual(result.stdout, b'')
            return {}
        self.assertEqual(result.returncode, 0, result.stderr[-600:])
        expected = [Path(os.fsdecode(p)) for p in payload.split(b'\0')[:-1:2]]
        self.assertEqual([row[0] for row in rows], expected, result.stderr[-600:])
        self.assertEqual(len(expected), len(set(expected)))
        return {path: status for path, status, reason in rows}

    def assert_refused(self, args, payload, preserved, *, protocol_error=False, env=None, engine=ENGINE):
        rows = self.invoke(args, payload, protocol_error=protocol_error, env=env, engine=engine)
        for path in preserved:
            self.assertNotEqual(rows.get(path), 'trashed', f'{path} was trashed')
            self.assertTrue(path.exists() or path.is_symlink(), f'{path} disappeared')
        return rows

    def move_app_to_trash(self):
        trashed = self.trash / self.app.name
        self.app.rename(trashed)
        self.assertFalse(trashed.is_symlink())
        return trashed

    def trash_remnant_args(self, trashed_app):
        return [
            'uninstall-selected.sh', str(trashed_app), BID,
            stamp(trashed_app), stamp(trashed_app / 'Contents/Info.plist'),
            '--trash-remnants',
        ]

    # ------------------------------------------------------------------
    # Cleanup regressions
    # ------------------------------------------------------------------

    def test_clean_same_name_trash_conflict(self):
        blocker = self.trash / self.cache.name
        blocker.mkdir()
        (blocker / 'marker').write_text('preexisting')
        rows = self.invoke(self.clean, encode(self.cache))
        self.assertEqual(rows, {self.cache: 'trashed'})
        self.assertEqual((blocker / 'marker').read_text(), 'preexisting')
        self.assertFalse(self.cache.exists())
        self.assertEqual([p.read_text() for p in self.trash.rglob('payload')], ['cache'])
        self.assertGreaterEqual(len(list(self.trash.iterdir())), 2)

    def test_clean_two_selected_items_with_same_basename(self):
        rows = self.invoke(self.clean, encode(self.cache, self.logs))
        self.assertEqual(rows, {self.cache: 'trashed', self.logs: 'trashed'})
        self.assertFalse(self.cache.exists() or self.logs.exists())
        # Moving the second folder into the first one would pass a recursive search.
        moved = list(self.trash.iterdir())
        self.assertEqual(len(moved), 2)
        self.assertEqual({p.name: p.read_text() for folder in moved for p in folder.iterdir()},
                         {'payload': 'cache', 'report': 'report'})

    def test_clean_log_parent_replaced(self):
        payload = encode(self.logs)
        original = self.logs.parent
        archived = self.home / 'EarlierLogs'
        original.rename(archived)
        original.mkdir()
        replacement = original / self.logs.name
        replacement.mkdir()
        (replacement / 'report').write_text('replacement')
        rows = self.assert_refused(self.clean, payload, [replacement])
        self.assertEqual((archived / self.logs.name / 'report').read_text(), 'report')
        self.assertEqual((replacement / 'report').read_text(), 'replacement')
        self.assertNotEqual(rows.get(self.logs), 'trashed')
        self.assertFalse(list(self.trash.iterdir()))

    def test_clean_log_parent_symlinked(self):
        payload = encode(self.logs)
        parent = self.logs.parent
        real = self.home / 'RealLogs'
        parent.rename(real)
        parent.symlink_to(real, target_is_directory=True)
        self.assert_refused(self.clean, payload, [self.logs])
        self.assertEqual((real / self.logs.name / 'report').read_text(), 'report')
        self.assertTrue(parent.is_symlink())
        self.assertFalse(list(self.trash.iterdir()))

    def test_clean_identity_changed(self):
        payload = encode(self.cache)
        previous = self.home / 'previous-cache'
        self.cache.rename(previous)
        self.cache.mkdir()
        (self.cache / 'payload').write_text('replacement')
        rows = self.assert_refused(self.clean, payload, [self.cache])
        self.assertNotEqual(rows.get(self.cache), 'trashed')
        self.assertEqual((self.cache / 'payload').read_text(), 'replacement')
        self.assertEqual((previous / 'payload').read_text(), 'cache')
        self.assertFalse(list(self.trash.iterdir()))

    def test_clean_duplicate_submission(self):
        result = self.run_script(ENGINE / 'clean-selected.sh', ['user'], encode(self.cache, self.cache))
        self.assertEqual(result.returncode, 0, result.stderr[-600:])
        rows = self.parse_receipts(result.stdout)
        self.assertEqual([(path, status) for path, status, reason in rows],
                         [(self.cache, 'trashed'), (self.cache, 'skipped')])
        self.assertEqual(rows[1][2], 'duplicate')
        self.assertFalse(self.cache.exists())
        self.assertEqual([p.read_text() for p in self.trash.rglob('payload')], ['cache'])

    @unittest.skipUnless(Path('/usr/bin/sandbox-exec').exists(), 'requires macOS sandbox-exec')
    def test_nested_unselected_child_protected(self):
        resources = self.home / 'Resources'
        for component in ['Engine', 'Vendor']:
            shutil.copytree(ENGINE.parent / component, resources / component)
        profile = f"""(version 1)
        (allow default)
        (deny network*)
        (deny file-write* (subpath "/Users") (subpath "/private/var/folders")
                          (subpath "/Applications") (subpath "/Volumes"))
        (deny file-read-data (subpath "/Users") (subpath "/Volumes"))
        (allow file-read* file-write* (subpath "{self.home}"))"""
        yarn = self.home / 'Library/Caches/Yarn'
        child = yarn / 'v6'
        child.mkdir(parents=True)
        (child / 'entry').write_text('keep nested')
        result = subprocess.run(
            ['/usr/bin/sandbox-exec', '-p', profile, '/bin/bash',
             str(resources / 'Engine/clean-selected.sh'), 'full'],
            input=encode(yarn),
            capture_output=True,
            timeout=120,
            env=self.env,
            cwd=self.home,
        )
        self.assertEqual(result.returncode, 0, result.stderr[-600:])
        rows = self.parse_receipts(result.stdout)
        self.assertEqual(len(rows), 1)
        path, status, reason = rows[0]
        self.assertEqual(path, yarn)
        self.assertEqual(status, 'skipped')
        self.assertEqual(reason, 'unselected_child')
        self.assertEqual((child / 'entry').read_text(), 'keep nested')
        self.assertTrue(yarn.is_dir())
        self.assertFalse(list(self.trash.iterdir()))

    # ------------------------------------------------------------------
    # Uninstall regressions
    # ------------------------------------------------------------------

    def test_uninstall_same_name_trash_conflict(self):
        blocker = self.trash / self.app.name
        blocker.mkdir()
        (blocker / 'marker').write_text('preexisting')
        rows = self.invoke(self.uninstall, encode(self.app))
        self.assertEqual(rows, {self.app: 'trashed'})
        self.assertEqual((blocker / 'marker').read_text(), 'preexisting')
        self.assertFalse(self.app.exists())
        self.assertEqual(len(list(self.trash.rglob('Info.plist'))), 1)
        self.assertGreaterEqual(len(list(self.trash.iterdir())), 2)

    def test_uninstall_duplicate_submission(self):
        result = self.run_script(ENGINE / 'uninstall-selected.sh', self.uninstall[1:],
                                 encode(self.cache, self.cache))
        self.assertEqual(result.returncode, 64, result.stderr[-600:])
        self.assertEqual(result.stdout, b'')
        self.assertTrue(self.app.exists() and self.info.is_file())
        self.assertEqual((self.cache / 'payload').read_text(), 'cache')
        self.assertFalse(list(self.trash.iterdir()))

    def test_uninstall_identity_changed(self):
        payload = encode(self.app, self.cache)
        previous = self.home / 'previous.app'
        self.app.rename(previous)
        self.write_app(self.app)
        rows = self.assert_refused(self.uninstall, payload, [self.app, self.cache])
        self.assertNotEqual(rows.get(self.app), 'trashed')
        self.assertTrue(self.info.is_file())
        self.assertEqual((self.cache / 'payload').read_text(), 'cache')
        self.assertTrue((previous / 'Contents/Info.plist').is_file())
        self.assertFalse(list(self.trash.iterdir()))

    def test_uninstall_app_failure_keeps_associated_data(self):
        payload = encode(self.app, self.cache, self.logs)
        os.chmod(self.app.parent, 0o555)
        self.addCleanup(os.chmod, self.app.parent, 0o755)
        rows = self.assert_refused(self.uninstall, payload, [self.app, self.cache, self.logs])
        self.assertNotEqual(rows.get(self.app), 'trashed')
        self.assertTrue(self.info.is_file())
        self.assertEqual((self.cache / 'payload').read_text(), 'cache')
        self.assertEqual((self.logs / 'report').read_text(), 'report')
        self.assertFalse(list(self.trash.iterdir()))

    def test_uninstall_data_only_keeps_app(self):
        rows = self.invoke(self.uninstall, encode(self.cache, self.logs))
        self.assertEqual(rows, {self.cache: 'trashed', self.logs: 'trashed'})
        self.assertTrue(self.app.is_dir() and self.info.is_file())
        self.assertFalse(self.cache.exists() or self.logs.exists())
        self.assertEqual(self.pref.read_text(), 'settings')
        self.assertEqual(len(list(self.trash.rglob('Info.plist'))), 0)
        self.assertEqual(len(list(self.trash.rglob('payload'))), 1)
        self.assertEqual(len(list(self.trash.rglob('report'))), 1)

    def test_uninstall_multiple_copies_protect_data(self):
        sibling = self.home / 'Applications/Other Copy.app'
        self.write_app(sibling)
        rows = self.assert_refused(self.uninstall, encode(self.cache), [self.cache])
        self.assertNotEqual(rows.get(self.cache), 'trashed')
        self.assertEqual((self.cache / 'payload').read_text(), 'cache')
        self.assertTrue(self.info.is_file())
        self.assertTrue((sibling / 'Contents/Info.plist').is_file())
        self.assertFalse(list(self.trash.iterdir()))

    # ------------------------------------------------------------------
    # --trash-remnants regressions
    # ------------------------------------------------------------------

    def test_uninstall_trash_remnants_keeps_bundle(self):
        trashed = self.move_app_to_trash()
        args = self.trash_remnant_args(trashed)
        rows = self.invoke(args, encode(self.cache))
        self.assertEqual(rows, {self.cache: 'trashed'})
        self.assertTrue(trashed.is_dir())
        self.assertTrue((trashed / 'Contents/Info.plist').is_file())
        self.assertFalse(self.app.exists())
        self.assertFalse(self.cache.exists())
        self.assertEqual([p.read_text() for p in self.trash.rglob('payload')], ['cache'])
        self.assertEqual(len(list(self.trash.rglob('Info.plist'))), 1)
        self.assertEqual(self.pref.read_text(), 'settings')
        self.assertEqual((self.logs / 'report').read_text(), 'report')

    def test_uninstall_trash_remnants_never_trashes_selected_bundle(self):
        trashed = self.move_app_to_trash()
        args = self.trash_remnant_args(trashed)
        rows = self.assert_refused(args, encode(trashed, self.cache), [trashed])
        self.assertNotEqual(rows.get(trashed), 'trashed')
        self.assertTrue((trashed / 'Contents/Info.plist').is_file())
        self.assertEqual(len(list(self.trash.rglob('Info.plist'))), 1)
        self.assertFalse(self.app.exists())

    def test_uninstall_trash_remnants_restore(self):
        trashed = self.move_app_to_trash()
        args = self.trash_remnant_args(trashed)
        payload = encode(self.cache)
        trashed.rename(self.app)
        self.assertFalse(trashed.exists())
        rows = self.assert_refused(args, payload, [self.app, self.cache])
        self.assertNotEqual(rows.get(self.cache), 'trashed')
        self.assertTrue(self.info.is_file())
        self.assertEqual((self.cache / 'payload').read_text(), 'cache')
        self.assertFalse(list(self.trash.iterdir()))

    def test_uninstall_trash_remnants_reinstall(self):
        trashed = self.move_app_to_trash()
        args = self.trash_remnant_args(trashed)
        payload = encode(self.cache)
        self.write_app(self.app)
        rows = self.assert_refused(args, payload, [trashed, self.app, self.cache])
        self.assertNotEqual(rows.get(self.cache), 'trashed')
        self.assertEqual((self.cache / 'payload').read_text(), 'cache')
        self.assertTrue((trashed / 'Contents/Info.plist').is_file())
        self.assertTrue((self.app / 'Contents/Info.plist').is_file())
        self.assertEqual(set(self.trash.iterdir()), {trashed})

    def test_uninstall_trash_remnants_shared_data(self):
        trashed = self.move_app_to_trash()
        args = self.trash_remnant_args(trashed)
        shared = self.home / 'Library/Group Containers' / ('group.' + BID)
        shared.mkdir(parents=True)
        (shared / 'shared.db').write_text('shared')
        rows = self.invoke(args, encode(shared, self.cache))
        self.assertEqual(rows, {shared: 'skipped', self.cache: 'trashed'})
        self.assertEqual((shared / 'shared.db').read_text(), 'shared')
        self.assertFalse(self.cache.exists())
        self.assertTrue((trashed / 'Contents/Info.plist').is_file())
        self.assertEqual([p.read_text() for p in self.trash.rglob('payload')], ['cache'])

    def test_uninstall_trash_remnants_rejects_non_trash_target(self):
        args = ['uninstall-selected.sh', str(self.app), BID, stamp(self.app), stamp(self.info),
                '--trash-remnants']
        rows = self.assert_refused(args, encode(self.cache), [self.app, self.cache])
        self.assertNotEqual(rows.get(self.cache), 'trashed')
        self.assertTrue(self.info.is_file())
        self.assertEqual((self.cache / 'payload').read_text(), 'cache')
        self.assertFalse(list(self.trash.iterdir()))

    def test_uninstall_trash_remnants_rejects_traversal_target(self):
        forged = self.trash / '..' / 'Applications' / self.app.name
        args = ['uninstall-selected.sh', str(forged), BID, stamp(self.app), stamp(self.info),
                '--trash-remnants']
        rows = self.assert_refused(args, encode(self.cache), [self.app, self.cache], protocol_error=True)
        self.assertNotEqual(rows.get(self.cache), 'trashed')
        self.assertTrue(self.info.is_file())
        self.assertEqual((self.cache / 'payload').read_text(), 'cache')
        self.assertFalse(list(self.trash.iterdir()))

    def test_uninstall_trash_remnants_rejects_symlink_target(self):
        real = self.home / 'RealApps' / self.app.name
        real.parent.mkdir()
        self.app.rename(real)
        link = self.trash / 'Forged.app'
        link.symlink_to(real, target_is_directory=True)
        args = ['uninstall-selected.sh', str(link), BID,
                stamp(link), stamp(link / 'Contents/Info.plist'), '--trash-remnants']
        rows = self.assert_refused(args, encode(self.cache), [link, self.cache])
        self.assertNotEqual(rows.get(self.cache), 'trashed')
        self.assertTrue(link.is_symlink())
        self.assertTrue((real / 'Contents/Info.plist').is_file())
        self.assertEqual((self.cache / 'payload').read_text(), 'cache')

    def test_uninstall_trash_remnants_rejects_forged_selection(self):
        trashed = self.move_app_to_trash()
        args = self.trash_remnant_args(trashed)
        secret = self.home / 'private/notes.txt'
        secret.parent.mkdir()
        secret.write_text('secret')
        rows = self.assert_refused(args, encode(secret), [secret, trashed])
        self.assertNotEqual(rows.get(secret), 'trashed')
        self.assertEqual(secret.read_text(), 'secret')
        self.assertTrue((trashed / 'Contents/Info.plist').is_file())
        self.assertEqual(set(self.trash.iterdir()), {trashed})

    def test_uninstall_rejects_unknown_fifth_argument(self):
        args = self.uninstall + ['--trash-remnant']
        rows = self.assert_refused(args, encode(self.cache), [self.app, self.cache], protocol_error=True)
        self.assertNotEqual(rows.get(self.cache), 'trashed')
        self.assertTrue(self.info.is_file())
        self.assertEqual((self.cache / 'payload').read_text(), 'cache')
        self.assertFalse(list(self.trash.iterdir()))


if __name__ == '__main__':
    unittest.main(verbosity=2)
