"""Offline target selection and read-only delivery status through the actual beta CLI."""
import json
import os
import re
import shutil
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
    for role in ('maurice', 'mort', 'julien', 'clover'):
        run('config', 'set', role + '-agent', 'codex')
    git('add', '.gitignore')
    git('commit', '-qm', 'baseline')
    for branch in ('develop', 'main'):
        git('branch', branch)
    remote = base / 'example/project.git'
    remote.parent.mkdir()
    subprocess.run(['git', 'init', '-q', '--bare', str(remote)], check=True)
    git('remote', 'add', 'origin', str(remote))
    git('push', '-q', 'origin', 'master', 'main', 'develop')

    git('update-ref', '-d', 'refs/remotes/origin/master')
    subprocess.run(['git', '--git-dir', str(remote), 'update-ref', 'refs/tags/server-only', git('rev-parse', 'master')], check=True)

    def create(name, expected, *args):
        refs = git('show-ref')
        run('maurice', '--new', name, *args, extra={'MOCK_ACTION': 'activate'})
        assert git('show-ref') == refs, 'planning changed refs belonging to the shared checkout'
        plan = root / '.lemurs/plans' / name
        state = json.loads((plan / 'delivery.json').read_text())
        assert state['base'] == expected and state['stage'] == 'implementation'
        assert state['start'] == git('rev-parse', expected)
        assert 'lemurs: 5' in (plan / 'plan.md').read_text()
        assert state['groups'][0]['tasks'] == ['T001']
        return plan

    default = create('default', 'master')
    run('config', '--global', 'set', 'default-base', 'main')
    create('global', 'main')
    run('config', 'set', 'default-base', 'develop')
    create('project', 'develop')
    create('explicit', 'master', '--base', 'master')

    def updated(name, timestamp):
        path = root / '.lemurs/plans' / name / 'plan.md'
        path.write_text(re.sub(r'^updated: .*$', 'updated: ' + timestamp, path.read_text(), flags=re.M))

    updated('default', '2090-01-01T00:00:00Z')
    assert 'master at ' in run('pr', '--latest')
    updated('global', '2090-01-01T00:00:00Z')
    assert 'main at ' in run('pr', '--latest')  # Descending name breaks ties.
    run('maurice', '--new', 'draft', extra={'MOCK_ACTION': 'save'})
    updated('draft', '2091-01-01T00:00:00Z')
    assert 'Stage: planning' in run('pr', '--latest')
    output = run('pr', '--fix', '--latest', status=5)
    assert 'Mort requires an approved plan' in output, output
    output = run('pr', '--latest', '--handoff', status=5)
    assert 'Mort requires an approved plan' in output, output
    for name, schema in [('legacy-two', 2), ('legacy-three', 3), ('legacy-four', 4), ('unsupported', 999)]:
        path = root / '.lemurs/plans' / name
        shutil.copytree(root / '.lemurs/plans/draft', path)
        plan = path / 'plan.md'
        plan.write_text(plan.read_text().replace('lemurs: 5', f'lemurs: {schema}').replace('name: draft', 'name: ' + name))
        updated(name, '2099-01-01T00:00:00Z')
    assert 'Stage: planning' in run('pr', '--latest')
    for args, error, code in [(*case, 64) for case in [
        ([], 'usage:'),
        (['default', '--latest'], 'choose a plan or --latest'),
        (['--latest', 'default'], 'choose a plan or --latest'),
        (['--latest', '--latest'], 'duplicate --latest'),
        (['default', 'global'], 'choose one plan'),
        (['--latest', '--fix', '--handoff'], 'choose one pr action'),
        (['--latest', '--fix', '--fix'], 'choose one pr action'),
        (['--latest', '--interactive'], 'unknown pr option: --interactive'),
        (['--latest', '--handoff', '--interactive'], 'unknown pr option: --interactive'),
        (['--latest', '--fix', '--interactive', '--interactive'], 'unknown pr option: --interactive'),
        (['--latest', '--fix', '--interactive'], 'unknown pr option: --interactive'),
        (['--latest', '--review', '--fix'], 'choose one pr action'),
        (['--latest', '--review', '--handoff'], 'choose one pr action'),
        (['--latest', '--unknown'], 'unknown pr option'),
    ]] + [(['--latest', '--review'], '--review requires a terminal', 1)]:
        output = run('pr', *args, status=code)
        assert error in output, (args, output)
    assert '--latest' in run('pr', '--help')
    updated('default', '2098-01-01T00:00:00Z')
    lock = root / '.lemurs/.lock'
    lock.mkdir()
    (lock / 'pid').write_text(str(os.getpid()) + '\n')
    before = {p: (p.read_bytes(), p.stat().st_mtime_ns) for p in (root / '.lemurs').rglob('*') if p.is_file()}
    provider_log = Path(env['MOCK_LOG']).read_bytes()
    output = run('pr', 'default')
    assert 'example/project master at ' in output and 'Task: T001' in output
    assert run('pr', '--latest') == output
    assert before == {p: (p.read_bytes(), p.stat().st_mtime_ns) for p in (root / '.lemurs').rglob('*') if p.is_file()}
    assert Path(env['MOCK_LOG']).read_bytes() == provider_log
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
    assert 'unsupported delivery format' in run('pr', '--latest', status=1)
    assert path.read_bytes() == before
    updated('missing', '2099-12-31T00:00:00Z')
    assert 'missing/delivery.json' in run('pr', '--latest', status=1)
    for name in ('default', 'global', 'project', 'explicit', 'draft', 'missing'):
        shutil.rmtree(root / '.lemurs/plans' / name)
    output = run('pr', '--latest', status=1)
    assert 'no supported v3 plans found' in output, output
print('target and read-only status checks passed')
