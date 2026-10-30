"""Refresh a pinned base through the source CLI against a real temporary remote."""
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys

cli = sys.argv[1]
root = Path.cwd()
plan = root / '.lemurs/plans/refresh'
env = dict(os.environ)


def run(*args, status=0, answer=None, extra=None):
    result = subprocess.run([cli, *args], env=dict(env, **(extra or {})), input=answer,
                            capture_output=True, text=True)
    assert result.returncode == status, (args, result.stdout, result.stderr)
    return result.stdout + result.stderr


def git(*args):
    return subprocess.check_output(['git', *args], text=True).strip()


def snapshot():
    return {str(p.relative_to(plan)): p.read_bytes() for p in plan.rglob('*') if p.is_file()}


def rejected(message, extra=None):
    before = snapshot()
    output = run('restart-plan', 'refresh', '--refresh-base', '--yes', status=1, extra=extra)
    assert message in output, output
    assert snapshot() == before
    assert not list((root / '.lemurs').glob('.restart-*'))


old = json.loads((plan / 'delivery.json').read_text())
# Make a real remote commit without moving checkout HEAD.
new = git('commit-tree', 'HEAD^{tree}', '-p', 'HEAD', '-m', 'Advanced remote base')
git('push', '-q', 'origin', new + ':refs/heads/master')
assert old['start'] != new
run('restart-plan', 'ordinary', '--yes')
ordinary = json.loads((root / '.lemurs/plans/ordinary/delivery.json').read_text())
assert ordinary['start'] == old['start'] and ordinary['stage'] == 'implementation'
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(cli).resolve().parents[1] / 'lib'))
import delivery as d
ordinary_plan = root / '.lemurs/plans/ordinary'
assert d.planning_guidance(root, ordinary_plan, 'check') == 'current'
instructions = root / '.lemurs/instructions.md'
original_instructions = instructions.read_bytes()
instructions.write_bytes(original_instructions + b'Changed guidance.\n')
assert d.planning_guidance(root, ordinary_plan, 'check') == 'review'
instructions.write_bytes(original_instructions)
record = d.load(root, ordinary_plan / 'history/planning-guidance.json')
snapshot_path = root / record['path']
original_snapshot = snapshot_path.read_bytes()
snapshot_path.chmod(0o644)
snapshot_path.write_bytes(b'corrupted')
try:
    d.planning_guidance(root, ordinary_plan, 'check')
except d.Invalid:
    pass
else:
    raise AssertionError('corrupted approved guidance accepted')
snapshot_path.write_bytes(original_snapshot)


untracked = root / 'saved-work.txt'
untracked.write_text('preserve work')
rejected('clean checkout')
untracked.unlink()
tracked = root / '.gitignore'
original = tracked.read_bytes()
tracked.write_bytes(original + b'\n# dirty\n')
rejected('clean checkout')
tracked.write_bytes(original)
for relative in ('.lemurs/.lock', '.lemurs/.locks/plans/refresh'):
    lock = root / relative
    lock.mkdir(parents=True, exist_ok=True)
    (lock / 'pid').write_text(str(os.getpid()) + '\n')
    rejected('locked')
    shutil.rmtree(lock)

remote = git('remote', 'get-url', 'origin')
git('remote', 'set-url', 'origin', remote + '.changed')
# The existing target validation may reject the unavailable remote first.
rejected('cannot refresh recorded delivery target')
git('remote', 'set-url', 'origin', remote)
state_path = plan / 'delivery.json'
original = state_path.read_bytes()
state = json.loads(original)
state['base'] = 'other'
state_path.write_text(json.dumps(state))
rejected('pinned target record changed')
state_path.write_bytes(original)

# Inject a fetch failure and an API/fetch race without changing plan data.
mocks = Path(os.environ['HOME']) / 'refresh-bin'
mocks.mkdir()
real_git = shutil.which('git')
wrapper = mocks / 'git'
wrapper.write_text('#!/bin/sh\nif [ "$1" = fetch ]; then exit 1; fi\nexec "' + real_git + '" "$@"\n')
wrapper.chmod(0o755)
rejected('cannot refresh recorded delivery target', {'PATH': str(mocks) + os.pathsep + env['PATH']})
wrapper.write_text('#!/bin/sh\nif [ "$1" = rev-parse ] && [ "$2" = FETCH_HEAD ]; then echo ' + old['start'] + '; exit; fi\nexec "' + real_git + '" "$@"\n')
rejected('target moved during planning', {'PATH': str(mocks) + os.pathsep + env['PATH']})

before = snapshot()
output = run('restart-plan', 'refresh', '--refresh-base', answer='n\n')
assert old['start'] in output and new in output and 'Plan kept' in output
assert snapshot() == before
(plan / 'executions').write_text('collision')
rejected('cannot create plan execution archive')
(plan / 'executions').unlink()
(plan / 'delivery-link.json').write_text('{"format":1,"parent":"ordinary"}')
rejected('restart a PR feedback plan through its parent delivery')
(plan / 'delivery-link.json').unlink()

(plan / 'revision.md').write_text('unapplied proposal')
(plan / 'tdd.json').write_text('{"old":"TDD evidence"}')
(plan / 'reviews').mkdir()
(plan / 'reviews/old.md').write_text('old approval')
# Ensure --latest selects this active plan.
path = plan / 'plan.md'
path.write_text(re.sub(r'^updated: .*$', 'updated: 2099-01-01T00:00:00Z', path.read_text(), flags=re.M))
before = snapshot()
output = run('restart-plan', '--latest', '--refresh-base', '--yes')
assert old['start'] in output and new in output
for relative, data in before.items():
    archive = plan / 'executions/1' / relative
    assert archive.read_bytes() == data
    assert not archive.stat().st_mode & 0o222
fresh = json.loads((plan / 'delivery.json').read_text())
assert fresh['start'] == new and fresh['stage'] == 'planning'
for key in ('repository', 'remote', 'base', 'author', 'checkout'):
    assert fresh[key] == old[key]
assert fresh['branches'] != old['branches']
assert fresh['groups'] == [] and fresh['accepted'] is None and fresh['commits'] == []
assert json.loads((plan / 'history/target.json').read_text()) == fresh
assert 'status: draft' in path.read_text() and 'T001 [pending]' in path.read_text()
for relative in ('history/activation.md', 'tdd.json', 'reviews', 'revision.md'):
    assert not (plan / relative).exists(), relative
history = next((plan / 'history/restarts').glob('*.md')).read_text()
assert old['start'] in history and new in history
assert git('rev-parse', 'HEAD') == old['start']
assert not git('status', '--porcelain', '--untracked-files=all')
run('mort', 'refresh', '--one-task', '--autonomous', status=1)
assert not (plan / 'tdd.json').exists()
run('maurice', 'refresh', extra={'MOCK_ACTION': 'activate'})
assert (plan / 'history/activation.md').exists()
run('mort', 'refresh', '--one-task', '--autonomous', extra={'MOCK_OUTCOME': 'done'})
assert git('merge-base', 'HEAD', new) == new
assert git('branch', '--show-current') == fresh['branches']['work']
assert 'old' not in json.loads((plan / 'tdd.json').read_text())
print('refresh base, approval gating, and failure safety passed')
