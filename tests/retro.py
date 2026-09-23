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


def call(*args, check=True):
    return subprocess.run([sys.executable, helper, root, *args], capture_output=True,
                          text=True, check=check)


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
