"""Draft transitions preserve source identity, ownership and recoverable checkpoints."""
import os
from pathlib import Path
import subprocess
import time
import sys
import tempfile
import uuid
from unittest.mock import patch

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d
from artifacts import capture


def rejected(call, text):
    try:
        call()
    except (d.Invalid, OSError) as error:
        assert text in str(error), error
    else:
        raise AssertionError('accepted: ' + text)


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary).resolve() / 'repo'
    root.mkdir()
    os.environ['XDG_STATE_HOME'] = str(root.parent / 'storage')
    d.git(root, 'init', '-q', '-b', 'master')
    d.git(root, 'config', 'user.name', 'Test')
    d.git(root, 'config', 'user.email', 'test@example.invalid')
    (root / '.gitignore').write_text('/.lemurs/\nignored\n')
    for name in ('space name', 'line\nname', 'tab\tname', 'executable', 'binary'):
        (root / name).write_bytes(b'\x00\xff\noriginal')
    (root / 'executable').chmod(0o755)
    (root / 'symlink').symlink_to('space name')
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'original')
    old = d.git(root, 'rev-parse', 'HEAD')
    expected = d.source_content(root)
    with patch.object(d, 'run', wraps=d.run) as calls:
        assert d.source_content(root, old) == expected
        assert len(calls.call_args_list) == 2
    real_run = d.run
    def missing(where, *args, **kwargs):
        if args[:2] == ('git', 'cat-file'):
            return b'0 missing\n'
        return real_run(where, *args, **kwargs)
    with patch.object(d, 'run', side_effect=missing):
        rejected(lambda: d.source_content(root, old), 'missing or invalid')
    (root / 'binary').write_bytes(b'new\x00bytes')
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'latest')
    new = d.git(root, 'rev-parse', 'HEAD')
    plan = root / '.lemurs/plans/draft'
    plan.mkdir(parents=True)
    content = 'status: draft\nFindings, decisions, tasks and history preserved\n'
    (plan / 'plan.md').write_text(content)
    state = dict(format=1, checkout=str(root), repository='owner/repo', remote='origin', base='master',
                 start=old, author='owner', stage='planning', branches={'work': 'selected'},
                 prs={}, groups=[], commits=[], feedback={}, rounds=[], pending=None, accepted=None)
    d.store_delivery(root, plan, state)
    d.save(root, plan / 'history/target.json', state)
    owner, token = str(os.getpid()), uuid.uuid4().hex
    lock = root / '.lemurs/.locks/plans/draft'
    d.atomic(root, lock / 'pid', owner.encode())
    d.save(root, lock / 'planning-session.json', dict(format=1, pid=int(owner), token=token))
    view = Path(d.meeting_source(root, plan, 'begin'))
    files = [str(plan / name) for name in ('delivery.json', 'history/target.json', 'meeting-source.json')]
    integrity = d.meeting_integrity(root, plan, *files)
    (root / 'binary').write_text('user unstaged')
    (root / 'space name').write_text('user staged')
    d.git(root, 'add', 'space name')
    before, index = d.revision_source(root), (root / '.git/index').read_bytes()
    hook = root / '.git/hooks/post-checkout'
    hook.write_text('#!/bin/sh\ntouch ' + str(root / 'hook-fired') + '\n')
    hook.chmod(0o755)
    def refresh():
        return d.draft_refresh(root, plan, owner, token)
    with patch.object(d, 'api', return_value={}), patch.object(d, 'refresh_base', return_value=(old, new)):
        rejected(lambda: d.draft_refresh(root, plan, owner, uuid.uuid4().hex), 'ownership mismatch')
        for key, value in (('started', True), ('stage', 'implementation'), ('pending', {'operation': 'push'}),
                           ('accepted', {'approval': 'yes'}), ('prs', {'draft': 1}), ('rounds', [1])):
            d.store_delivery(root, plan, dict(state, **{key: value}))
            rejected(refresh, 'unstarted planning')
        d.store_delivery(root, plan, state)
        (plan / 'plan.md').write_text('status: active\n')
        rejected(refresh, 'draft status')
        (plan / 'plan.md').write_text(content)
        (view / 'binary').write_text('unexpected')
        rejected(refresh, 'view changed')
        (view / 'binary').write_bytes(b'\x00\xff\noriginal')
        (view / 'ignored').write_text('collision')
        rejected(refresh, 'unexpected files')
        (view / 'ignored').unlink()
        # Interrupt after checkout, before either durable checkpoint is advanced.
        with patch.object(d, 'store_delivery', side_effect=KeyboardInterrupt):
            try:
                refresh()
            except KeyboardInterrupt:
                pass
            else:
                raise AssertionError('no interruption')
        rejected(lambda: d.meeting_source(root, plan, 'audit'), 'interrupted draft refresh')
        rejected(lambda: d.meeting_integrity(root, plan, *files), 'blocks approval')
        assert new in refresh()
        assert d.meeting_integrity(root, plan, *files) == integrity
        d.meeting_source(root, plan, 'audit')
        with patch.object(d, 'refresh_base', return_value=(new, new)):
            assert 'Unchanged' in refresh()
        assert len(d.refresh_records(root, plan)) == 1
        # A second authorized transition is reversible for integrity checking too.
        with patch.object(d, 'refresh_base', return_value=(new, old)):
            refresh()
        assert d.meeting_integrity(root, plan, *files) == integrity
        damaged = d.load(root, plan / 'delivery.json')
        damaged['branches']['work'] = 'tampered'
        d.store_delivery(root, plan, damaged)
        rejected(lambda: d.meeting_integrity(root, plan, *files), 'protected draft refresh')
    assert (plan / 'plan.md').read_text() == content
    assert d.load(root, plan / 'history/target.json') == state
    assert d.revision_source(root) == before and (root / '.git/index').read_bytes() == index
    assert not (root / 'hook-fired').exists()
    assert view == Path(d.load(root, plan / 'meeting-source.json')['path'])
    other = root / '.lemurs/plans/other'
    other.mkdir()
    (other / 'secret').write_text('excluded peer')
    excluded = str(root / '.lemurs/.locks')
    first = capture(root, plan, Path('/none'), [excluded])
    (other / 'secret').write_text('peer update')
    assert capture(root, plan, Path('/none'), [excluded]) == first
    (plan / 'plan.md').write_text('protected change')
    assert capture(root, plan, Path('/none'), [excluded]) != first
    d.meeting_source(root, plan, 'finish')
    # Reopening completes each remaining durable checkpoint, without fetching another base.
    (plan / 'plan.md').write_text(content)
    for checkpoint in ('delivery', 'meeting', 'complete'):
        d.store_delivery(root, plan, state)
        (plan / 'draft-refresh.json').unlink()
        view = Path(d.meeting_source(root, plan, 'begin'))
        original_save = d.save
        def interrupted_save(where, path, value):
            if ((checkpoint == 'delivery' and Path(path).name == 'delivery.json') or
                (checkpoint == 'meeting' and Path(path).name == 'meeting-source.json') or
                (checkpoint == 'complete' and Path(path).name == 'draft-refresh.json' and
                 value['records'][-1]['status'] == 'complete')):
                raise KeyboardInterrupt
            original_save(where, path, value)
        with patch.object(d, 'api', return_value={}), patch.object(d, 'refresh_base', return_value=(old, new)):
            with patch.object(d, 'save', side_effect=interrupted_save):
                try:
                    refresh()
                except KeyboardInterrupt:
                    pass
                else:
                    raise AssertionError('checkpoint not interrupted')
            # A fresh live planning identity may resume only the recorded transition.
            token = uuid.uuid4().hex
            d.save(root, lock / 'planning-session.json', dict(format=1, pid=int(owner), token=token))
            recovered = d.target(root, plan, '')
            assert recovered['start'] == new
            d.meeting_source(root, plan, 'audit')
            d.meeting_source(root, plan, 'finish')
print('batched snapshots, draft refresh, ownership, recovery, tampering and artifact exclusions passed')

# Slow preparation stays quiet; interruption stops its child.
script = "import sys; sys.path.insert(0, sys.argv[1]); import delivery as d; from pathlib import Path; sys.stdout.buffer.write(d.run(Path('.'), sys.executable, '-c', 'import time; time.sleep(5.2); print(123)'))"
env = dict(os.environ, LEMURS_PREPARING='1')
result = subprocess.run([sys.executable, '-B', '-c', script, str(Path(d.__file__).parent)], env=env,
                        capture_output=True, text=True, timeout=15)
assert result.returncode == 0 and result.stdout == '123\n', result
assert result.stderr == '', result.stderr
failed = script.replace('time.sleep(5.2); print(123)', 'import sys; print(456, file=sys.stderr); sys.exit(23)')
result = subprocess.run([sys.executable, '-B', '-c', failed, str(Path(d.__file__).parent)], env=env,
                        capture_output=True, text=True, timeout=15)
assert result.returncode != 0 and result.stdout == '' and 'failed: 456' in result.stderr, result
assert 'Preparing:' not in result.stderr and 'Prepared:' not in result.stderr
with tempfile.TemporaryDirectory() as temporary:
    pidfile = Path(temporary) / 'child'
    script = ("import sys, signal; sys.path.insert(0, sys.argv[1]); import delivery as d; from pathlib import Path; "
              "signal.signal(signal.SIGTERM, lambda *a: (_ for _ in ()).throw(KeyboardInterrupt())); "
              "d.run(Path('.'), sys.executable, '-c', sys.argv[2])")
    child = "import os,time; from pathlib import Path; Path(" + repr(str(pidfile)) + ").write_text(str(os.getpid())); time.sleep(30)"
    process = subprocess.Popen([sys.executable, '-B', '-c', script, str(Path(d.__file__).parent), child],
                               env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    deadline = time.monotonic() + 10
    while not pidfile.exists() and time.monotonic() < deadline:
        time.sleep(0.02)
    assert pidfile.exists()
    process.terminate()
    out, err = process.communicate(timeout=10)
    assert out == '' and process.returncode != 0
    try:
        os.kill(int(pidfile.read_text()), 0)
    except ProcessLookupError:
        pass
    else:
        raise AssertionError('preparation child survived interruption')
print('quiet preparation, clean stdout, failure reporting and interruption cleanup passed')
