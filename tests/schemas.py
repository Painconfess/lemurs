"""Unsupported plans, revisions, and ancestry fail before providers or mutation."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

binary, directory = sys.argv[1:]
root = Path(directory)
plan = root / '.lemurs/plans/current'
original = (plan / 'plan.md').read_text()
log = Path(os.environ['MOCK_LOG'])


def snapshot():
    paths = [root / '.lemurs', root / '.git']
    return [(str(p.relative_to(root)), p.stat().st_mode,
             hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else None)
            for directory in paths for p in sorted(directory.rglob('*'))]


def run(*args, reject=False):
    before = snapshot()
    log.write_text('')
    result = subprocess.run([binary, *args], cwd=root, capture_output=True, text=True)
    output = result.stdout + result.stderr
    assert bool(result.returncode) == reject, (args, output)
    assert snapshot() == before, (args, 'mutated persistent state')
    assert not log.read_text(), (args, 'launched provider')
    return output


# Missing lazy knowledge must not be created by rejection.
(root / '.lemurs/knowledge.md').unlink()
for schema in (2, 3, 4, 999):
    (plan / 'plan.md').write_text(original.replace('lemurs: 5', f'lemurs: {schema}'))
    for args in [('validate-plan', 'current'), ('maurice', 'current'),
                 ('maurice', 'current', '--retro'), ('maurice', 'current', '--follow-up'),
                 ('mort', 'current'), ('mort', 'current', '--interactive'),
                 ('pr', 'current'), ('pr', 'current', '--fix'), ('pr', 'current', '--handoff'),
                 ('restart-plan', 'current', '--yes'), ('retro', 'current')]:
        output = run(*args, reject=True)
        assert 'only lemurs: 5 is supported' in output, (args, output)
    assert 'current [unsupported]' in run('list-plans')
    assert 'current' not in run('list-plans', '--status', 'active')
    for command in ('mort', 'maurice', 'pr', 'restart-plan'):
        run(command, '--latest', reject=True)
    (plan / 'plan.md').write_text(original)
    (plan / 'revision.md').write_text(original.replace('lemurs: 5', f'lemurs: {schema}').replace('status: active', 'status: draft'))
    for args in [('validate-plan', 'current', '--revision'), ('maurice', 'current')]:
        assert 'only lemurs: 5 is supported' in run(*args, reject=True)
    (plan / 'revision.md').unlink()
    # A supported child cannot rely on an unsupported ancestor.
    parent = root / '.lemurs/plans/parent'
    parent.mkdir(exist_ok=True)
    (parent / 'plan.md').write_text(original.replace('name: current', 'name: parent').replace('status: active', 'status: completed').replace('lemurs: 5', f'lemurs: {schema}'))
    origin = plan / 'history/origin.md'
    origin.write_text('---\nlemurs: 1\nroot_plan: parent\nparent_plan: parent\ngeneration: 1\nsource_retrospective: none\ncreated: 2026-07-17T10:00:00Z\n---\n')
    for args in [('validate-plan', 'current'), ('maurice', 'current'), ('mort', 'current'), ('pr', 'current'), ('restart-plan', 'current', '--yes')]:
        run(*args, reject=True)
    origin.unlink()
    link = plan / 'delivery-link.json'
    link.write_text(json.dumps({'format': 1, 'parent': 'parent'}))
    for args in [('validate-plan', 'current'), ('mort', 'current'), ('maurice', 'current'),
                 ('pr', 'current'), ('retro', 'current')]:
        output = run(*args, reject=True)
        assert 'only lemurs: 5 is supported' in output, (args, output)
    assert 'current [unsupported]' in run('list-plans')
    run('mort', '--latest', reject=True)
    link.unlink()
    (parent / 'plan.md').unlink()
    parent.rmdir()

run('mort', 'current', '--no-commit', reject=True)
(plan / 'plan.md').write_text(original.replace('lemurs: 5', 'lemurs: 4'))
result = subprocess.run([binary, 'delete-plan', 'current', '--yes'], cwd=root, capture_output=True, text=True)
assert result.returncode == 0 and not plan.exists(), result.stderr
print('unsupported schema matrix passed')
