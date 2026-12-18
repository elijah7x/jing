"""Exercise the two GUI entry points with synthetic data and a private Trash."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ENGINE = Path(__file__).resolve().parents[1] / 'Engine'
BID = 'org.jing.SelectionFixture'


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

    def invoke(self, args, payload, *, may_reject=False):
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
            self.assertIn(status, ('trashed', 'skipped', 'failed'))
            self.assertTrue(reason)
            if status != 'trashed':
                print(Path(path).name, status, reason, flush=True)
            rows[Path(path)] = status
        return rows

    def refused(self, args, payload, path):
        result = self.invoke(args, payload, may_reject=True)
        if result:
            self.assertIn(result[path], ('skipped', 'failed'))
        self.assertTrue(path.exists())
        self.assertFalse(list(self.trash.iterdir()))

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
                         b''.join(os.fsencode(p) + b'\0trashed\0ok\0' for p in [loose, self.logs]))
        self.assertTrue(self.cache.exists() and self.pref.exists())
        self.assertFalse(loose.exists() or self.logs.exists())
        self.assertEqual(len(list(self.trash.iterdir())), 2)

    def test_clean_selection(self):
        self.assertEqual(self.invoke(self.clean, encode(self.cache)), {self.cache: 'trashed'})
        self.assertFalse(self.cache.exists())
        self.assertEqual([p.read_text() for p in self.trash.rglob('payload')], ['cache'])
        self.assertEqual((self.logs / 'report').read_text(), 'report')
        self.assertEqual(self.pref.read_text(), 'settings')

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
        self.assertEqual(self.invoke(self.clean, payload), {self.cache: 'trashed', self.logs: 'skipped'})
        self.assertEqual((self.logs / 'report').read_text(), 'report')
        self.assertEqual(len(list(self.trash.iterdir())), 1)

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

    def test_uninstall_second_copy(self):
        sibling = self.app.parent / 'Other Copy.app/Contents'
        sibling.mkdir(parents=True)
        (sibling / 'Info.plist').write_bytes(self.info.read_bytes())
        self.refused(self.uninstall, encode(self.cache), self.cache)

    def test_uninstall_replaced_plist(self):
        payload = encode(self.app)
        old = self.home / 'prior.plist'
        self.info.rename(old)
        self.info.write_bytes(old.read_bytes())
        self.refused(self.uninstall, payload, self.app)
        self.assertTrue(self.info.is_file())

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
