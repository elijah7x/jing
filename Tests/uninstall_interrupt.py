"""Interrupt selective uninstall at deterministic boundaries in a private HOME."""
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
# Parallel runs need separate ids: a running check matches command lines.
BID = 'org.jing.SelectionFixture' + os.environ.get('JING_TEST_SHARD', '')


def stamp(path):
    s = path.lstat()
    return f'{s.st_dev}:{s.st_ino}:{s.st_mtime_ns // 1000000000}'


class UninstallInterrupt(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='jing-interrupt-')
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.trash = self.home / 'MockTrash'
        self.app = self.home / 'Applications/Testing Jing.app'
        self.info = self.app / 'Contents/Info.plist'
        self.logs = self.home / 'Library/Logs' / BID
        self.cache = self.home / 'Library/Caches' / BID
        self.engine = self.home / 'Engine'
        for directory in (self.trash, self.info.parent, self.logs, self.cache,
                          self.engine, self.home / 'tmp', self.home / '.config/mole'):
            directory.mkdir(parents=True)
        self.info.write_bytes(plistlib.dumps(dict(CFBundleIdentifier=BID, CFBundlePackageType='APPL')))
        (self.logs / 'report').write_text('report')
        (self.cache / 'payload').write_text('cache')
        (self.home / 'Vendor').symlink_to(ROOT / 'Vendor')
        for name in ('preview.sh', 'review.sh'):
            (self.engine / name).symlink_to(ROOT / 'Engine' / name)
        self.env = dict(HOME=str(self.home), TMPDIR=str(self.home / 'tmp'),
                        PATH='/usr/bin:/bin:/usr/sbin:/sbin', TERM='dumb',
                        MOLE_TEST_NO_AUTH='1', MOLE_TEST_TRASH_DIR=str(self.trash))

    def interrupt(self, boundary, injection, moved):
        # Instrument only our private entry point. No polling race with /bin/mv,
        # and no test hooks in the privileged script or changes to Mole.
        script = self.engine / 'uninstall-selected.sh'
        source = (ROOT / 'Engine' / script.name).read_text()
        self.assertEqual(source.count(boundary), 1)
        script.write_text(source.replace(boundary, boundary + '\n' + injection))
        paths = (self.cache, self.app, self.logs)
        payload = b''.join(os.fsencode(p) + b'\0' + stamp(p).encode() + b'\0' for p in paths)
        result = subprocess.run(['/bin/bash', script, self.app, BID, stamp(self.app), stamp(self.info)],
                                input=payload, env=self.env, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr[-800:])
        # Byte equality checks original order, completeness and exactly one set.
        expected = b''.join(os.fsencode(p) + (b'\0trashed\0ok\0' if p in moved else
                                             b'\0failed\0interrupted\0') for p in paths)
        self.assertEqual(result.stdout, expected, result.stderr[-800:])
        self.assertEqual(len(list(self.trash.iterdir())), len(moved))
        self.assertEqual(len(list(self.trash.rglob('Info.plist'))), 1)
        for p in paths:
            self.assertEqual(p.exists(), p not in moved)
        self.assertEqual((self.cache / 'payload').read_text(), 'cache')

    def test_term_after_app_move(self):
        self.interrupt('mole_delete "$path" "$use_sudo" "$expected_stamp" "$expected_sha256" "$absent_path" || del_rc=$?',
                       '        kill -TERM "$$"', {self.app})
        self.assertEqual((self.logs / 'report').read_text(), 'report')

    def test_hup_between_batch_moves(self):
        # Shallow-first ordering moves Logs before Caches. Signal inside
        # Mole's second guard, before the batch returns its confirmed paths.
        self.interrupt('_jing_batch_verify_item_before_move() {',
                       '    if [[ ${#_MOLE_TRASH_BATCH_MOVED_PATHS[@]} -eq 1 ]]; then kill -HUP "$$"; fi',
                       {self.app, self.logs})
        self.assertEqual([p.read_text() for p in self.trash.rglob('report')], ['report'])


if __name__ == '__main__':
    unittest.main()
