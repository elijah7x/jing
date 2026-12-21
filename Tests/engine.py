"""Integration checks. Each run owns an empty HOME, a synthetic app and a mock Trash."""
import json
import os
from pathlib import Path
import pty
import plistlib
import select
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parents[1]
cli = Path(os.environ.get('JING_TEST_PLAN', root / 'Packages/JingCore/.build/debug/jing-plan'))
wrapper = root / 'bin/jing'
engine = root / 'Engine'

def run(*args, ok=True):
    p = subprocess.run(args, env=env, capture_output=True, timeout=90)
    if ok:
        assert p.returncode == 0, p.stderr[-800:]
        return json.loads(p.stdout)
    assert p.returncode, p.stdout[:80]

def review(answer, replace=False):
    # Exercise interactive selection in a private PTY, never the user's terminal.
    master, slave = pty.openpty()
    p = subprocess.Popen(['/bin/bash', engine / 'preview.sh', 'clean', 'user', '--apply'],
                         stdin=slave, stdout=slave, stderr=slave, env=env)
    os.close(slave)
    text = bytearray()
    def expect(token):
        end = time.monotonic() + 25
        while token.encode() not in text and time.monotonic() < end:
            if select.select([master], [], [], 0.2)[0]:
                try:
                    block = os.read(master, 4096)
                except OSError:
                    break
                if not block:
                    break
                text.extend(block)
        assert token.encode() in text, text.decode(errors='replace')[-1000:]
    try:
        expect('回车取消')
        assert '[1]' in text.decode() and str(cache) in text.decode()
        os.write(master, b'1\n')
        expect('TRASH')
        if replace:
            cache.rename(home / 'prior')
            cache.mkdir()
        os.write(master, answer + b'\n')
        status = p.wait(timeout=25)
        assert status == (1 if replace else 0), (status,text[-500:])
    finally:
        if p.poll() is None:
            p.kill()
            p.wait()
        os.close(master)

with tempfile.TemporaryDirectory(prefix='jing-fixture-') as tmp:
    home = Path(tmp).resolve()
    trash = home / 'MockTrash'
    bid = 'org.jing.Fixture'
    cache = home / 'Library/Caches' / bid
    logs = home / 'Library/Logs' / bid
    prefs = home / 'Library/Preferences' / (bid + '.plist')
    app = home / 'Applications/Testing Jing.app'
    preview = home / '.config/mole/clean-list.txt'
    for folder in [cache, logs, app/'Contents', prefs.parent, preview.parent, home/'tmp', trash]:
        folder.mkdir(parents=True)
    env = dict(HOME=str(home), TMPDIR=str(home/'tmp'), PATH='/usr/bin:/bin:/usr/sbin:/sbin',
               MOLE_TEST_NO_AUTH='1', MOLE_TEST_TRASH_DIR=str(trash), TERM='dumb')
    preview.write_text('unchanged')
    (cache/'payload').write_text('original')
    (logs/'log').write_text('log')
    prefs.write_text('keep')
    info = app / 'Contents/Info.plist'
    info.write_bytes(plistlib.dumps({'CFBundleIdentifier':bid,'CFBundlePackageType':'APPL'}))
    def clean():
        return {x['path'] for x in run(cli, engine, 'clean')['items']}
    assert clean() == {str(cache),str(logs)}
    whitelist = preview.with_name('whitelist')
    whitelist.write_text(str(cache)+'\n')
    assert clean() == {str(logs)}
    whitelist.unlink()
    plan = run(cli,engine,'uninstall', app)
    rows = {x['section']:x for x in plan['items']}
    assert (rows['settings']['policy']=='recommended'
            and rows['settings']['reason']=='personalData'
            and rows['app']['bundleID']==bid)
    assert rows['cache']['policy']=='recommended' and rows['log']['path']==str(logs)
    sibling = app.parent/'Second Copy.app/Contents'
    sibling.mkdir(parents=True)
    (sibling/'Info.plist').write_bytes(info.read_bytes())
    shared = run(cli, engine, 'uninstall', app)['items']
    assert len(shared)==1 and shared[0]['reason']=='sharedDataKept', shared
    run(wrapper,'clean','--apply',ok=False)
    run(wrapper,'uninstall','--apply','Testing Jing',ok=False)
    review(b'Cancel')
    assert not list(trash.iterdir()) and cache.exists()
    review(b'TRASH', replace=True)
    assert not list(trash.iterdir()) and cache.exists()
    (cache/'payload').write_text('sample')
    review(b'TRASH')
    assert not cache.exists() and (logs/'log').exists()
    assert len(list(trash.iterdir()))==1 and (next(trash.iterdir())/'payload').read_text()=='sample'
    assert prefs.read_text()=='keep' and preview.read_text()=='unchanged' and info.is_file()
    extra = cache.parent / (bid + '.permanent')
    extra.mkdir()
    (extra / 'payload').write_text('permanent')
    stat = extra.lstat()
    extra_stamp = f'{stat.st_dev}:{stat.st_ino}:{stat.st_mtime_ns // 1000000000}'
    p = subprocess.run(['/bin/bash', str(engine / 'clean-selected.sh'), 'user'],
                       input=os.fsencode(extra) + b'\0' + extra_stamp.encode() + b'\0',
                       capture_output=True, timeout=90, env=env)
    assert p.returncode == 0, p.stderr[-800:]
    assert p.stdout == os.fsencode(extra) + b'\0deleted\0ok\0', p.stdout
    assert not extra.exists() and len(list(trash.iterdir())) == 1
    history = run(wrapper, 'history')
    assert history['deletions']
    assert any(x['command']=='clean' and x['actions']['removed']==1 and x['items']==1
               for x in history['sessions']), history['sessions'][:2]
    assert not any(x['command']=='clean-dry-run' and x['actions']['removed'] for x in history['sessions'])
    print('PASS: Mole ledger, whitelist, app details, sibling, TTY refusal, cancel, replacement, selective mock Trash, history')
