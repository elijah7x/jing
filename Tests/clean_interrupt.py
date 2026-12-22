"""Selected clean regressions with an isolated HOME and synthetic targets."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from selected import ENGINE, encode, stamp


@unittest.skipIf(os.geteuid() == 0, 'requires non-root user')
class CleanInterrupt(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='jing-interrupt-')
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.engine = self.home / 'Resources/Engine'
        shutil.copytree(ENGINE, self.engine)
        shutil.copytree(ENGINE.parent / 'Vendor', self.engine.parent / 'Vendor')
        for name in ('MockTrash', 'tmp', '.config/mole', 'Library/Caches', 'Downloads'):
            (self.home / name).mkdir(parents=True)
        self.env = dict(HOME=str(self.home), TMPDIR=str(self.home / 'tmp'),
                        PATH='/usr/bin:/bin:/usr/sbin:/sbin', TERM='dumb',
                        MOLE_TEST_NO_AUTH='1', MOLE_TEST_TRASH_DIR=str(self.home / 'MockTrash'))

    def instrument(self, original, replacement):
        script = self.engine / 'clean-selected.sh'
        body = script.read_text()
        self.assertEqual(body.count(original), 1)
        script.write_text(body.replace(original, replacement))

    def invoke(self, *args, payload=b''):
        result = subprocess.run(['/bin/bash', self.engine / args[0], *args[1:]],
                                cwd=self.home, env=self.env, input=payload,
                                capture_output=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stderr[-1000:])
        return result.stdout

    def test_interrupt_during_first_confirmation(self):
        paths = [self.home / 'Library/Caches' / f'Jing Loose Cache {i}' for i in range(3)]
        for path in paths:
            path.mkdir()
            (path / 'payload').write_text('sample')
        # Signal the executor inside mole_delete, before it can return to the loop.
        hook = '    _jing_orig_log_operation "$@"'
        self.instrument(hook, hook + '\n    if [[ "${2:-}" == REMOVED ]]; then kill -TERM "$$"; fi')
        output = self.invoke('clean-selected.sh', 'user', payload=encode(*paths))
        self.assertEqual(output, os.fsencode(paths[0]) + b'\0deleted\0ok\0' +
                         b''.join(os.fsencode(p) + b'\0failed\0interrupted\0' for p in paths[1:]))
        self.assertFalse(paths[0].exists())
        for path in paths[1:]:
            self.assertEqual((path / 'payload').read_text(), 'sample')

    def test_finder_metadata(self):
        path = self.home / 'Downloads/.DS_Store'
        path.write_bytes(b'fixture')
        # Both kinds of Finder metadata are protected until the user opts out.
        (self.home / '.config/mole/whitelist').write_text('# mole_whitelist_format=2\n')
        fields = self.invoke('preview.sh', 'clean', 'user').split(b'\0')
        self.assertIn(os.fsencode(path), fields[5::7])
        self.assertEqual(self.invoke('clean-selected.sh', 'user', payload=encode(path)),
                         os.fsencode(path) + b'\0deleted\0ok\0')
        self.assertFalse(path.exists())

    def test_review_bridges(self):
        # Avoid unrelated machine-wide scans. Leave both real bridge producers,
        # priority, membership, final guards and removal in the execution path.
        self.instrument('            perform_cleanup || _p_rc=$?', '            :')
        # Keep /Users/Shared outside the installer fixture.
        emit = 'jing_emit_installer_targets_to_ledger "$INSTALLER_META_FILE"'
        self.instrument(emit, 'scan_all_installers() { scan_installers_in_path "$HOME/Downloads" "$1"; }\n'
                              '                    ' + emit)
        project = self.home / 'Projects/Fixture'
        artifact = project / 'dist'
        artifact.mkdir(parents=True)
        (project / 'package.json').write_text('{}')
        (artifact / 'output.bin').write_bytes(os.urandom(2 * 1024 * 1024))
        (self.home / '.config/mole/purge_paths').write_text(str(project.parent) + '\n')
        installer = self.home / 'Downloads/Fixture.DMG'
        installer.write_bytes(b'installer')
        identity = f'{stamp(installer)}:{installer.stat().st_size}'
        payload = encode(artifact) + os.fsencode(installer) + b'\0' + identity.encode() + b'\0'
        self.assertEqual(self.invoke('clean-selected.sh', 'full', payload=payload),
                         b''.join(os.fsencode(p) + b'\0deleted\0ok\0' for p in (artifact, installer)))
        self.assertFalse(artifact.exists() or installer.exists())


if __name__ == '__main__':
    unittest.main()
