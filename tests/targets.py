"""Offline target selection and read-only delivery status through the actual beta CLI."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

BINARY = str(Path(sys.argv[1]).resolve())

with tempfile.TemporaryDirectory() as temporary:
    base = Path(temporary)
    root = base / 'project'
    root.mkdir()
    home = base / 'home'
    home.mkdir()
    mocks = base / 'bin'
    mocks.mkdir()
    script = mocks / 'gh'
    script.write_text('''#!/usr/bin/env python3
import json, subprocess, sys
from urllib.parse import unquote
args = sys.argv[1:]
if args[:2] == ['repo', 'view']:
    print(json.dumps({'nameWithOwner': 'example/project', 'viewerPermission': 'WRITE'}))
elif args == ['api', 'user']:
    print(json.dumps({'login': 'author'}))
elif args[:1] == ['api'] and '/branches/' in args[1]:
    branch = unquote(args[1].split('/branches/')[1])
    result = subprocess.run(['git', 'rev-parse', '--verify', 'refs/heads/' + branch], capture_output=True, text=True)
    if result.returncode: sys.exit(1)
    print(json.dumps({'commit': {'sha': result.stdout.strip()}}))
else:
    raise SystemExit('unexpected gh operation: ' + repr(args))
''')
    script.chmod(0o755)
    env = dict(os.environ, HOME=str(home), PATH=str(mocks) + os.pathsep + os.environ['PATH'])

    def git(*args):
        return subprocess.check_output(['git', '-C', str(root), *args], stderr=subprocess.PIPE, text=True).strip()

    def run(*args, status=0, extra=None):
        result = subprocess.run([BINARY, *args], cwd=root, env=dict(env, **(extra or {})), capture_output=True, text=True)
        assert result.returncode == status, (args, result.stdout, result.stderr)
        return result.stdout + result.stderr

    git('init', '-q', '-b', 'master')
    git('config', 'user.name', 'Test')
    git('config', 'user.email', 'test@example.invalid')
    run('init')
    run('config', 'set', 'maurice-agent', 'codex')
    git('add', '.gitignore')
    git('commit', '-qm', 'baseline')
    for branch in ('develop', 'main'):
        git('branch', branch)
    remote = base / 'example/project.git'
    remote.parent.mkdir()
    subprocess.run(['git', 'init', '-q', '--bare', str(remote)], check=True)
    git('remote', 'add', 'origin', str(remote))
    git('push', '-q', 'origin', 'master', 'main', 'develop')

    def create(name, expected, *args):
        run('maurice', '--new', name, *args, extra={'MOCK_ACTION': 'activate'})
        plan = root / '.lemurs/plans' / name
        state = json.loads((plan / 'delivery.json').read_text())
        assert state['base'] == expected and state['stage'] == 'implementation'
        assert state['start'] == git('rev-parse', expected)
        assert 'lemurs: 4' in (plan / 'plan.md').read_text()
        assert state['groups'][0]['tasks'] == ['T001']
        return plan

    default = create('default', 'master')
    run('config', '--global', 'set', 'default-base', 'main')
    create('global', 'main')
    run('config', 'set', 'default-base', 'develop')
    create('project', 'develop')
    create('explicit', 'master', '--base', 'master')
    before = {p: (p.read_bytes(), p.stat().st_mtime_ns) for p in default.rglob('*') if p.is_file()}
    lock = root / '.lemurs/.lock'
    lock.mkdir()
    (lock / 'pid').write_text(str(os.getpid()) + '\n')
    output = run('pr', 'default')
    assert 'example/project master at ' in output and 'Task: T001' in output
    assert all(p.read_bytes() == data and p.stat().st_mtime_ns == stamp for p, (data, stamp) in before.items())
    (lock / 'pid').unlink()
    lock.rmdir()
    output = run('maurice', '--new', 'missing', '--base', 'does-not-exist', status=1)
    assert 'cannot select delivery target' in output
    path = default / 'delivery.json'
    state = json.loads(path.read_text())
    state['format'] = 999
    path.write_text(json.dumps(state))
    before = path.read_bytes()
    assert 'unsupported delivery format' in run('pr', 'default', status=1)
    assert path.read_bytes() == before
print('target and read-only status checks passed')
