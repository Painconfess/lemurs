"""Focused state-contract checks, alongside the shell mock-provider integration tests."""
import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import sys

sys.dont_write_bytecode = True
helper, root, first, second = sys.argv[1:]
root = str(Path(root).resolve())
spec = importlib.util.spec_from_file_location('retro', helper)
retro = importlib.util.module_from_spec(spec)
spec.loader.exec_module(retro)
base = Path(root) / '.lemurs/retrospectives'
original = json.loads((base / first / 'state.json').read_text())
proposal = original['proposal']


def invalid(value, state=original):
    try:
        retro.validate(value, state)
    except ValueError:
        return
    raise AssertionError('invalid proposal accepted')


bad = copy.deepcopy(proposal)
bad['commitments'][0]['status'] = 'dropped'
invalid(bad)
bad['commitments'][0]['reason'] = 'Replaced by a verified existing check'
retro.validate(bad, original)
bad = copy.deepcopy(proposal)
bad['findings'][0]['evidence'] = [{'kind': 'repository', 'detail': '../executions/old.md'}]
invalid(bad)
bad = copy.deepcopy(proposal)
bad['commitments'].append(copy.deepcopy(bad['commitments'][0]))
invalid(bad)
current = json.loads((base / second / 'state.json').read_text())
bad = copy.deepcopy(current['proposal'])
bad['commitments'] = []
invalid(bad, current)
bad = copy.deepcopy(current['proposal'])
bad['commitments'][0]['action'] = 'Rewrite prior action'
invalid(bad, current)


def call(*args, check=True, input=None):
    return subprocess.run([sys.executable, helper, root, *args], capture_output=True,
                          text=True, check=check, input=input)


# Pre-Clover drafts retain their saved discussion and exact pending queue.
legacy = call('create', 'alpha').stdout.strip()
legacy_dir = base / legacy
state = json.loads((legacy_dir / 'state.json').read_text())
turns = [{'role': 'mort', 'text': 'Saved pre-Clover contribution'}]
state.update(turns=turns, pending=['julien', 'maurice'])
retro.save(legacy_dir, state)
call('resume', legacy)
resumed = json.loads((legacy_dir / 'state.json').read_text())
assert resumed['turns'] == turns and resumed['pending'] == ['julien', 'maurice']
for role in ['julien', 'maurice']:
    assert call('next', legacy).stdout.strip() == role
    call('reply', legacy, role, input=role + ' saved reply')
assert call('next', legacy).stdout == ''
assert 'clover' not in (legacy_dir / 'discussion.md').read_text()
call('enqueue', legacy, input='@all compare')
for role in ['mort', 'julien', 'clover', 'maurice']:
    assert call('next', legacy).stdout.strip() == role
    call('reply', legacy, role, input=role + ' new reply')
call('resume', legacy)
call('enqueue', legacy, input='@clover review friction')
assert call('next', legacy).stdout.strip() == 'clover'
call('reply', legacy, 'clover', input='Direct Clover reply')
assert call('next', legacy).stdout == ''
context = call('context', legacy).stdout
assert 'mort: Saved pre-Clover contribution' in context
assert 'clover: clover new reply' in context and 'clover: Direct Clover reply' in context

# Completed meetings remain untouched and reject new routing.
for command in [('resume',), ('enqueue',), ('reply', 'clover')]:
    assert call(command[0], first, *command[1:], input='@clover inspect', check=False).returncode != 0
assert json.loads((base / first / 'state.json').read_text()) == original


# A stale proposal cannot publish changes after a newer approved meeting.
draft = call('create', 'alpha').stdout.strip()
state_path = base / draft / 'state.json'
state = json.loads(state_path.read_text())
state['pending'] = []
state['commitment_source'] = first
state['proposal'] = proposal
state_path.write_text(json.dumps(state))
result = call('approve', draft, check=False)
assert result.returncode != 0 and 'regenerate' in result.stderr
assert json.loads(state_path.read_text())['proposal'] is None
assert not (base / draft / 'report.md').exists()
assert json.loads((base / first / 'state.json').read_text()) == original

# Safe path handling and immutable snapshot detection on resume.
assert call('resume', '../escape', check=False).returncode != 0
snapshot = next((base / draft / 'evidence').rglob('plan.md'))
snapshot.chmod(0o644)
snapshot.write_text('tampered')
assert call('resume', draft, check=False).returncode != 0
