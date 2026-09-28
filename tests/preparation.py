"""Native replay, exact content, retained failures, regrouping, and push recovery."""
import copy
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d


def rejected(call, diagnostic):
    try:
        call()
    except d.Invalid as error:
        assert diagnostic in str(error), error
        return
    raise AssertionError('unsafe preparation accepted')


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary) / 'project'
    root.mkdir()
    subprocess.run(['git', 'init', '-q', '-b', 'master', str(root)], check=True)
    for key, value in [('user.name', 'Test'), ('user.email', 'test@example.invalid'), ('commit.gpgsign', 'false')]:
        d.git(root, 'config', key, value)
    (root / '.gitignore').write_text('/.lemurs/\n')
    plan = root / '.lemurs/plans/example'
    plan.mkdir(parents=True)
    (plan / 'plan.md').write_text('# Example\n\n## Goal\nReadable commits\n')
    for name in ('instructions.md', 'knowledge.md'):
        (root / '.lemurs' / name).write_text('shared guidance\n')

    def commit(title):
        d.git(root, 'add', '-A')
        d.git(root, 'commit', '-qm', title)
        return d.git(root, 'rev-parse', 'HEAD')

    start = commit('baseline')
    d.git(root, 'switch', '-c', 'execution')
    (root / 'original.txt').write_text('first\n')
    (root / 'payload.bin').write_bytes(b'\0\xff\x00\x01')
    first = commit('task one')
    (root / 'original.txt').rename(root / 'renamed.txt')
    second = commit('task two')
    (root / 'renamed.txt').write_text('final\n')
    third = commit('task three')
    review_snapshot = d.approval_begin(root, plan, 'final', 'goal', '')
    for reviewer in d.REVIEWERS:
        report = plan / f'{reviewer}.md'
        report.write_text(f'# {reviewer.title()} final review\n- Plan: `example`\n- Target: `goal`\n\n'
                          '## Outcome\n\napprove\n\n## Feedback\n\nAccepted\n\n'
                          '## Evidence\n\nCheck passed\n\n## User Decision\n\nnone\n')
        d.approval_record(root, plan, reviewer, str(report), review_snapshot, '')
    approval = d.approval_seal(root, plan, '')
    original = {'format': 1, 'checkout': str(root), 'repository': 'example/project', 'stage': 'draft-preparation',
                'start': start, 'groups': [{'id': 'C001', 'title': 'Add the data', 'tasks': ['T001'], 'verify': 'test -f payload.bin'},
                                         {'id': 'C002', 'title': 'Rename and finish', 'tasks': ['T002', 'T003'], 'verify': 'test "$(cat renamed.txt)" = final'}],
                'commits': [{'plan': 'example', 'task': f'T00{i+1}', 'group': 'C001' if i == 0 else 'C002', 'head': sha, 'empty': False}
                            for i, sha in enumerate((first, second, third))],
                'accepted': {'plan': 'example', 'prerequisites': '', 'approval': approval, 'head': third, 'tree': d.git(root, 'rev-parse', 'HEAD^{tree}'),
                             'guidance': {name: d.digest(d.read(root, '.lemurs/' + name)) for name in ('instructions.md', 'knowledge.md')}},
                'pending': None}

    def reset():
        value = copy.deepcopy(original)
        d.store_delivery(root, plan, value)
        return value

    reset()
    directory = Path(d.prepare_history(root, plan, 'draft'))
    assert d.git(directory, 'rev-parse', 'HEAD^{tree}') == original['accepted']['tree']
    assert d.git(directory, 'rev-list', '--count', start + '..HEAD') == '2'
    assert d.git(root, 'rev-parse', 'HEAD') == third
    assert d.prepare_history(root, plan, 'draft') == str(directory)
    assert (directory / 'payload.bin').read_bytes() == b'\0\xff\x00\x01'

    value = reset()
    value['groups'][0]['verify'] = 'false'
    d.store_delivery(root, plan, value)
    rejected(lambda: d.prepare_history(root, plan, 'draft'), 'intermediate verification failed')
    _, failed = d.delivery_state(root, plan)
    retained = Path(failed['preparation']['path'])
    assert retained.exists() and failed['pending']['operation'] == 'compact'
    failed['groups'] = original['groups']
    d.store_delivery(root, plan, failed)
    recovered = Path(d.prepare_history(root, plan, 'draft'))
    assert recovered != retained and retained.exists()
    assert d.git(recovered, 'rev-parse', 'HEAD^{tree}') == original['accepted']['tree']

    value = reset()
    value['commits'].pop()
    value['groups'][1]['verify'] = 'test -f renamed.txt'
    d.store_delivery(root, plan, value)
    rejected(lambda: d.prepare_history(root, plan, 'draft'), 'compaction changed accepted content')

    value = reset()
    value['groups'].reverse()
    d.store_delivery(root, plan, value)
    rejected(lambda: d.prepare_history(root, plan, 'draft'), 'git failed')
    candidate = Path(d.grouping_candidate(root, plan))
    candidate.write_text(d.canonical([{'title': 'Add and finish the dependent data change', 'sources': ['C001', 'C002']}]))
    d.apply_grouping(root, plan)
    recovered = Path(d.prepare_history(root, plan, 'draft'))
    assert d.git(recovered, 'rev-list', '--count', start + '..HEAD') == '1'
    assert d.git(recovered, 'rev-parse', 'HEAD^{tree}') == original['accepted']['tree']

    value = reset()
    remote = Path(temporary) / 'remote.git'
    subprocess.run(['git', 'init', '-q', '--bare', str(remote)], check=True)
    d.git(root, 'remote', 'add', 'origin', str(remote))
    value['remote'] = str(remote)
    real_run, pushes = d.run, []
    def lost_push(root, *args, **kwargs):
        output = real_run(root, *args, **kwargs)
        if args[:2] == ('git', 'push'):
            pushes.append(args)
            if len(pushes) == 1:
                raise d.Invalid('lost push response')
        return output
    d.run = lost_push
    rejected(lambda: d.push_head(root, plan, value, 'draft', third), 'lost push response')
    d.push_head(root, plan, value, 'draft', third)
    assert len(pushes) == 1
    assert d.load(root, plan / 'delivery.json')['pending'] is None
print('native preparation and push recovery checks passed')
