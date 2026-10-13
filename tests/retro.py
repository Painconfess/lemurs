"""Focused state-contract checks, alongside the shell mock-provider integration tests."""
import copy
import hashlib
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
assert call('enqueue', legacy, input='new request', check=False).returncode != 0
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
discussion = (legacy_dir / 'discussion.md').read_text()
assert 'Saved pre-Clover contribution' in discussion
assert 'clover new reply' in discussion and 'Direct Clover reply' in discussion
assert 'Saved pre-Clover contribution' not in context

# Retained multi-megabyte evidence, Git diffs, and discussion never enter the prompt.
state = json.loads((legacy_dir / 'state.json').read_text())
payloads = {name: (name + '_RETAINED\n') * 100000 for name in
            ['evidence', 'diff', 'staged', 'discussion', 'commitment']}
snapshot = legacy_dir / 'evidence/alpha/runs/large.md'
snapshot.parent.mkdir(parents=True, exist_ok=True)
snapshot.write_text(payloads['evidence'])
snapshot.chmod(0o444)
state['manifest']['alpha/runs/large.md'] = hashlib.sha256(snapshot.read_bytes()).hexdigest()
state['git'].update(diff=payloads['diff'], staged=payloads['staged'])
state['resumed_git'] = copy.deepcopy(state['git'])
state['turns'].append({'role': 'user', 'text': payloads['discussion']})
state['commitments'][0]['action'] = payloads['commitment']
retro.save(legacy_dir, state)
retained = {p: p.read_bytes() for p in legacy_dir.rglob('*') if p.is_file()}
context = call('context', legacy).stdout
assert len(context) < 4096
assert all(name + '_RETAINED' not in context for name in payloads)
assert all(name not in context for name in state['manifest'])
fields = dict(line.split(': ', 1) for line in context.splitlines())
assert set(fields) == {'Meeting ID', 'Response mode', 'Meeting state',
                       'Saved discussion', 'Evidence directory'}
assert fields['Meeting ID'] == legacy and fields['Response mode'] == 'discussion'
assert Path(fields['Meeting state']).is_absolute()
assert json.loads(Path(fields['Meeting state']).read_text()) == state
assert Path(fields['Saved discussion']).is_absolute()
assert payloads['discussion'] in Path(fields['Saved discussion']).read_text()
evidence = Path(fields['Evidence directory'])
assert evidence.is_absolute() and evidence.is_dir()
for name, digest in state['manifest'].items():
    assert hashlib.sha256((evidence / name).read_bytes()).hexdigest() == digest
assert all(p.read_bytes() == content for p, content in retained.items())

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
