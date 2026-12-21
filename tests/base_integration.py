"""Retained base-breaking correction, merge checkpoints, approvals and replay."""
import copy
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d


def rejected(call, message):
    try:
        call()
    except d.Invalid as error:
        assert message in str(error), error
    else:
        raise AssertionError('expected rejection: ' + message)


def document(group, status='completed'):
    return (f'lemurs: 5\nstatus: {status}\ncreated: 2026-11-18\n'
            '## Goal\nUpgrade API\n## Acceptance Criteria\nCallers work\n## Scope\nAPI and callers\n'
            '## Decisions\nPreserve compatibility\n## Review Commits\n'
            f'#### {group} Upgrade callers\n- Tasks: T001\n- Verify: python3 check.py\n'
            f'## Tasks\n### T001 [{"done" if status == "completed" else "pending"}] Upgrade callers\n'
            '- TDD: exception\n')


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary) / 'repo'
    root.mkdir()
    subprocess.run(['git', 'init', '-q', '-b', 'master', str(root)], check=True)
    for key, value in [('user.name', 'Test'), ('user.email', 'test@example.invalid'), ('commit.gpgsign', 'false')]:
        d.git(root, 'config', key, value)
    parent = root / '.lemurs/plans/feature'
    parent.mkdir(parents=True)
    (parent / 'plan.md').write_text(document('C001'))
    (parent / 'history').mkdir()
    (parent / 'history/activation.md').write_text(document('C001'))
    (root / '.gitignore').write_text('/.lemurs/\n__pycache__/\n')
    for name in ('instructions.md', 'knowledge.md'):
        (root / '.lemurs' / name).write_text('Preserve scope.\n')
    (root / 'api.py').write_text('def old(): return 1\n')
    (root / 'check.py').write_text('import api\nassert api.old() == 1\n')

    def commit(title):
        d.git(root, 'add', '-A')
        d.git(root, 'commit', '-qm', title)
        return d.git(root, 'rev-parse', 'HEAD')

    pin = commit('baseline')
    d.git(root, 'switch', '-c', 'feature')
    (root / 'api.py').write_text('def new(): return 2\n')
    (root / 'check.py').write_text('import api, pathlib\nassert api.new() == 2\nfor p in pathlib.Path(".").glob("caller*.py"): exec(p.read_text())\n')
    feature = commit('upgrade API')
    original = {'plan': parent.name, 'task': 'T001', 'group': 'C001', 'head': feature, 'empty': False}
    state = {'format': 1, 'checkout': str(root), 'start': pin, 'base': 'master', 'prs': {},
             'accepted': {'head': feature, 'tree': d.git(root, 'rev-parse', 'HEAD^{tree}')},
             'rounds': [], 'commits': [original], 'stage': 'draft-preparation', 'started': True,
             'branches': {'work': 'feature', 'draft': 'draft', 'colleague': 'colleague'},
             'groups': d.groups(root, parent / 'plan.md'), 'pending': None, 'feedback': {}}
    d.store_delivery(root, parent, state)
    # Remote selection and final approval are covered by the CLI delivery regression.
    d.delivery_base = lambda root, plan: d.git(root, 'rev-parse', 'master')
    d.assert_accepted = lambda root, state: d.require(not d.git(root, 'status', '--porcelain') and
        d.git(root, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'accepted source changed')
    d.assert_feedback_baseline = d.assert_accepted
    d.git(root, 'switch', 'master')
    for i in range(14):
        (root / f'caller{i}.py').write_text('import api\nassert api.old() == 1\n')
        if i == 13:
            (root / 'api.py').write_text('def old(): return 1\n# base documentation\n')
        base = commit(f'base change {i + 1}')
    d.git(root, 'switch', 'feature')
    assert d.compatibility_begin(root, parent, '3') == 'conflict'
    failure = parent / 'base-failure.md'
    failure.write_text('# Julien base-failure review\n\n## Outcome\n\nreplan\n\n## Feedback\n\nRepair incoming callers\n\n## Evidence\n\nMerge conflict\n\n## User Decision\n\nnone\n')
    name = d.preparation_issue(root, parent, str(failure), '3')
    child = parent.with_name(name)
    d.feedback_materialize(root, parent)
    # Reproduce saved pre-upgrade shape: completed parent, blocked planning and retained proposal.
    state = d.delivery_state(root, parent)[1]
    # Approved PR corrections can reach planning before any compatibility failure is attached.
    saved = d.load(root, parent / 'delivery.json')
    pending = state['rounds'][-1]
    pending.pop('base_integration')
    pending['feedback'] = []
    directory = parent / 'history/pr-review'
    directory.mkdir(parents=True)
    (directory / 'result.json').write_text('{}')
    (directory / 'revision.md').write_text('Reconcile through the controller’s base-integration flow.')
    pending['pr_review'] = {'action': 'proposed', 'directory': str(directory)}
    pending['pr_review']['files'] = {str(p): d.digest(p.read_bytes()) for p in directory.iterdir()}
    state['compatibility'] = dict(saved['compatibility'], status='passed',
                                  inputs=dict(saved['compatibility']['inputs'], base=pin))
    d.store_delivery(root, parent, state)
    assert d.integration_recover(root, child) == 'check'
    assert d.compatibility_begin(root, child, '3') == 'conflict'
    d.integration_refresh(root, child, str(failure))
    assert d.integration_recover(root, child) == 'ready'
    assert d.integration_recover(root, child) == 'ready'
    assert len(d.delivery_state(root, child)[1]['rounds']) == 1
    state = saved
    d.store_delivery(root, parent, state)
    del state['rounds'][-1]['base_integration']
    legacy = state['rounds'][-1]['feedback'][0]
    legacy.pop('compatibility')
    legacy['hash'] = d.digest(d.canonical({k: v for k, v in legacy.items() if k != 'hash'}).encode())
    d.save(root, child / 'feedback.json', state['rounds'][-1]['feedback'])
    state['blocker'] = 'Historical prose is deliberately irrelevant'
    d.store_delivery(root, parent, state)
    candidate = child / 'feedback-candidate/revision.md'
    historical = candidate.read_bytes()
    assert d.integration_recover(root, parent) == 'ready'
    assert candidate.read_bytes() == historical
    state = d.delivery_state(root, parent)[1]
    record = state['rounds'][-1]['base_integration']
    assert record['feature'] == feature and record['base'] == base
    failure.write_text(failure.read_text() + 'tampered')
    rejected(lambda: d.integration_recover(root, parent), 'evidence changed')
    failure.write_text(failure.read_text().removesuffix('tampered'))
    # Movement refreshes structured evidence inside this same round.
    moved = d.run(root, 'git', 'commit-tree', d.git(root, 'rev-parse', 'master^{tree}'), '-p', base,
                  input=b'base moved\n').decode().strip()
    d.git(root, 'update-ref', 'refs/heads/master', moved, base)
    assert d.integration_recover(root, parent) == 'refresh'
    assert d.compatibility_begin(root, parent, '3') == 'conflict'
    d.integration_refresh(root, child, str(failure))
    base = moved
    assert len(d.delivery_state(root, parent)[1]['rounds']) == 1
    feedback_id = state['rounds'][-1]['feedback'][0]['id']
    candidate.write_text(document('C002', 'draft') + f'- Feedback: {feedback_id}\n')
    d.save(root, child / 'classification.json', {'format': 1, 'actionable': [feedback_id], 'ignored': [], 'lessons': []})
    # A pre-PR revision meeting approval also hands the merge to the controller.
    planning = d.delivery_state(root, parent)[1]
    draft = (child / 'plan.md').read_bytes()
    session = {'format': 1, 'plan': child.name, 'baseline': {'plan': child.name, 'delivery': copy.deepcopy(planning)}}
    d.save(root, parent / 'revision-session.json', session)
    (child / 'plan.md').write_text(candidate.read_text())
    d.activate_delivery(root, child, child / 'plan.md')
    met = d.delivery_state(root, parent)[1]['rounds'][-1]
    assert met['status'] == 'active' and met['base_integration']['phase'] == 'approved', met['base_integration']
    assert met['base_integration']['approved'] == d.integration_identity(met['base_integration'])
    assert (met['base_integration']['task'], met['base_integration']['group']) == ('T001', 'C002')
    (parent / 'revision-session.json').unlink()
    (child / 'plan.md').write_bytes(draft)
    d.store_delivery(root, parent, planning)
    review = child / 'planning-review.md'
    review.write_text('# Julien feedback review\n\n## Outcome\n\napprove\n\n## Feedback\n\nReviewed\n\n## Evidence\n\nInspected\n\n## User Decision\n\nnone\n')
    d.feedback_meeting_ready(root, child, 'proposed', 'Integrate reviewed base')
    d.feedback_approve(root, child, str(review), 'proposed')
    approved = d.delivery_state(root, parent)[1]
    env = dict(os.environ, GIT_INDEX_FILE=str(Path(temporary) / 'protected-index'))
    d.run(root, 'git', 'read-tree', base, env=env)
    blob = d.run(root, 'git', 'hash-object', '-w', '--stdin', input=b'overwritten guidance').decode().strip()
    d.run(root, 'git', 'update-index', '--add', '--cacheinfo', f'100644,{blob},.lemurs/instructions.md', env=env)
    protected_tree = d.run(root, 'git', 'write-tree', env=env).decode().strip()
    protected_base = d.run(root, 'git', 'commit-tree', protected_tree, '-p', base, input=b'protected records\n').decode().strip()
    unsafe = copy.deepcopy(approved)
    unsafe_record = unsafe['rounds'][-1]['base_integration']
    unsafe_record['base'] = unsafe_record['evidence']['inputs']['base'] = protected_base
    unsafe_record['approved'] = d.integration_identity(unsafe_record)
    d.store_delivery(root, parent, unsafe)
    rejected(lambda: d.integration_begin(root, child, 'T001'), 'protected Lemurs records')
    assert not d.git(root, 'status', '--porcelain') and not d.merge_head(root)
    d.store_delivery(root, parent, approved)
    d.integration_begin(root, child, 'T001')
    assert d.merge_head(root) == base
    interrupted = d.delivery_state(root, parent)[1]
    interrupted['rounds'][-1]['base_integration']['phase'] = 'merging'
    interrupted.pop('working')
    d.store_delivery(root, parent, interrupted)
    d.start_delivery(root, child)
    assert d.merge_head(root) == base
    assert d.git(root, 'ls-files', '--unmerged')
    checkpoint = d.capture_source(root, parent)
    assert checkpoint['index_tree'] is None and checkpoint['merge_head'] == base
    assert b' 1\tapi.py' in d.tdd_read(root, checkpoint['index_stages'])
    rejected(lambda: d.approval_begin(root, child, 'task', 'T001', ''), 'unresolved index')
    rejected(lambda: d.cleanup_index_tree(root), 'unfinished merge')
    rejected(lambda: d.selected_source(root, child), 'unfinished merge retained')
    d.tdd_enter(root, child, 'T001')
    d.work_checkpoint(root, child, 'begin')
    (root / 'api.py').write_text('def new(): return 2\n# base documentation\n')
    d.work_checkpoint(root, child, 'finish')
    # Partially resolved working file survives cancellation with unmerged index intact.
    partial = (root / 'api.py').read_bytes()
    d.start_delivery(root, child)
    d.integration_begin(root, child, 'T001')
    assert (root / 'api.py').read_bytes() == partial and d.git(root, 'ls-files', '--unmerged')
    merge_path = Path(d.git(root, 'rev-parse', '--path-format=absolute', '--git-path', 'MERGE_HEAD'))
    merge_path.write_text(pin + '\n')
    rejected(lambda: d.work_checkpoint(root, child, 'finish'), 'parents changed')
    merge_path.write_text(base + '\n')
    for path in root.glob('caller*.py'):
        path.write_text('import api\nassert api.new() == 2\n')
    d.git(root, 'add', '-A')
    d.work_checkpoint(root, child, 'finish')
    d.run(root, 'python3', 'check.py')

    def approve():
        snap = d.approval_begin(root, child, 'task', 'T001', '')
        for reviewer in d.REVIEWERS:
            path = child / f'{reviewer}.md'
            path.write_text(f'# {reviewer.title()} task review\n- Plan: `{child.name}`\n- Target: `T001`\n\n## Outcome\n\napprove\n\n## Feedback\n\nReviewed\n\n## Evidence\n\nInspected\n\n## User Decision\n\nnone\n')
            d.approval_record(root, child, reviewer, str(path), snap, '')
        return d.approval_seal(root, child, '')

    approval = approve()
    state = d.delivery_state(root, parent)[1]
    wrong = copy.deepcopy(state)
    wrong['rounds'][-1]['base_integration']['base'] = pin
    d.store_delivery(root, parent, wrong)
    rejected(lambda: d.approval_check(root, child, ''), 'evidence contradicts')
    d.store_delivery(root, parent, state)
    # Commit-hook mutation is caught; no completed integration is recorded.
    hook = root / '.git/hooks/pre-commit'
    hook.write_text('#!/bin/sh\necho altered >> caller0.py\ngit add caller0.py\n')
    hook.chmod(0o755)
    rejected(lambda: d.integration_commit(root, child, 'T001', 'Integrate base', ''), 'hook changed')
    bad = d.git(root, 'rev-parse', 'HEAD')
    rejected(lambda: d.integration_begin(root, child, 'T001'), 'wrong parents or content')
    # Reset only the synthetic fixture to retry the independently approved snapshot.
    hook.unlink()
    d.git(root, 'reset', '--hard', feature)
    d.git(root, 'read-tree', '--reset', '-u', state['working']['source']['tree'])
    merge_path.write_text(base + '\n')
    d.store_delivery(root, parent, state)
    approval = approve()
    assert d.integration_commit(root, child, 'T001', 'Integrate base', '')
    merged = d.git(root, 'rev-parse', 'HEAD')
    assert d.git(root, 'rev-list', '--parents', '-n', '1', merged).split() == [merged, feature, base]
    d.git(root, 'commit', '--allow-empty', '-qm', 'unrelated commit')
    rejected(lambda: d.integration_begin(root, child, 'T001'), 'wrong parents or content')
    d.git(root, 'reset', '--hard', merged)
    # Crash after Git commit and before controller recording must reuse the same commit.
    d.start_delivery(root, child)
    assert d.integration_commit(root, child, 'T001', 'Integrate base', '')
    assert d.git(root, 'rev-parse', 'HEAD') == merged
    d.task_commit(root, child, 'T001', approval)
    d.task_commit(root, child, 'T001', approval)
    state = d.delivery_state(root, parent)[1]
    assert len(state['commits']) == 2 and state['commits'][0] == original
    assert state['start'] == pin and (parent / 'plan.md').read_text() == document('C001')
    state['accepted'] = {'head': merged, 'tree': d.git(root, 'rev-parse', 'HEAD^{tree}')}
    d.store_delivery(root, parent, state)
    ordinary = copy.deepcopy(state)
    ordinary['rounds'].append({'plan': 'ordinary', 'status': 'planning', 'internal': True,
                              'feedback': state['rounds'][0]['feedback'] + [{'body': 'History defect', 'path': str(review)}]})
    d.store_delivery(root, parent, ordinary)
    assert d.integration_recover(root, parent) == '', 'carried integration was mistaken for new work'
    later = parent.with_name('ordinary')
    (later / 'feedback-candidate').mkdir(parents=True)
    (later / 'plan.md').write_text(document('C001', 'draft'))
    (later / 'feedback-candidate/revision.md').write_text(document('C001', 'draft'))
    d.save(root, later / 'delivery-link.json', {'format': 1, 'parent': parent.name})
    rejected(lambda: d.feedback_validate(root, later, {'actionable': [], 'ignored': [], 'lessons': []}),
             'reuse groups across an integration boundary')
    d.store_delivery(root, parent, state)
    # Even with integrated ancestry, commands require fresh selection and Julien approval.
    assert d.compatibility_begin(root, parent, '3') == 'selection'
    record = d.delivery_state(root, parent)[1]['compatibility']
    assert not record['ancestral']
    d.save(root, record['candidate'], {'commands': ['python3 check.py'], 'rationale': 'Exercise incoming callers', 'no_tests': ''})
    planner = parent / 'base-planner.md'
    planner.write_text('Run all incoming callers')
    checks = parent / 'base-checks.md'
    checks.write_text('# Julien base-checks review\n- Plan: `feature`\n\n## Outcome\n\napprove\n\n## Feedback\n\nReviewed\n\n## Evidence\n\nInspected\n\n## User Decision\n\nnone\n')
    d.compatibility_approve(root, parent, d.compatibility_selection(root, parent), str(planner), str(checks))
    d.compatibility_run(root, parent)
    state = d.delivery_state(root, parent)[1]
    repeated = copy.deepcopy(state)
    repeated['compatibility']['status'] = 'failed'
    repeated_entry = dict(state['rounds'][0]['feedback'][0], compatibility=state['compatibility']['inputs'])
    repeated_entry['hash'] = d.digest(d.canonical({k: v for k, v in repeated_entry.items() if k != 'hash'}).encode())
    repeated['rounds'].append({'plan': 'semantic-repair', 'status': 'planning', 'internal': True, 'feedback': [repeated_entry]})
    d.store_delivery(root, parent, repeated)
    assert d.integration_recover(root, parent) == '', 'already integrated base must use ordinary corrective work'
    d.store_delivery(root, parent, state)
    rejected(lambda: d.integration_boundaries(state, [{'title': 'fold', 'sources': ['C001', 'C002']}]), 'fixed history boundary')
    rejected(lambda: d.integration_boundaries(state, [{'title': 'merge', 'sources': ['C002']}, {'title': 'feature', 'sources': ['C001']}]), 'across integration')
    for role in ('draft', 'colleague'):
        directory = Path(d.prepare_history(root, parent, role))
        prepared = d.git(directory, 'rev-parse', 'HEAD')
        assert d.git(directory, 'rev-parse', 'HEAD^2') == base
        assert d.git(directory, 'rev-parse', 'HEAD^1^{tree}') == d.git(root, 'rev-parse', feature + '^{tree}')
        d.compatibility_barrier(root, parent, prepared)
        state = d.delivery_state(root, parent)[1]
        assert len(state['preparation']['verified']) == 2
        state.setdefault('preparations', []).append(state.pop('preparation'))
        state['pending'] = None
        d.store_delivery(root, parent, state)
    # Append corrections to an already published draft without rewriting that head.
    remote = Path(temporary) / 'remote.git'
    subprocess.run(['git', 'init', '-q', '--bare', str(remote)], check=True)
    d.git(root, 'remote', 'add', 'origin', str(remote))
    d.git(root, 'push', 'origin', feature + ':refs/heads/draft')
    state = d.delivery_state(root, parent)[1]
    d.gh_json = lambda *args: {'state': 'OPEN', 'baseRefName': 'master'}
    state.update(remote=str(remote), prs={'draft': {'number': 1, 'headRefOid': feature}})
    d.store_delivery(root, parent, state)
    directory = Path(d.prepare_history(root, child, 'draft'))
    appended = d.git(directory, 'rev-parse', 'HEAD')
    assert d.git(directory, 'rev-parse', 'HEAD^1') == feature
    assert d.git(directory, 'rev-parse', 'HEAD^2') == base
    d.compatibility_barrier(root, parent, appended)
    state = d.delivery_state(root, parent)[1]
    d.push_head(root, parent, state, 'draft', appended)
    assert d.git(root, 'ls-remote', 'origin', 'refs/heads/draft').split()[0] == appended
    # Already published ancestry stays a parent during subsequent full handoff replay.
    state = d.delivery_state(root, parent)[1]
    state['preparation'] = None
    state['publication_base'] = {'role': 'colleague', 'head': feature, 'source_head': feature}
    d.store_delivery(root, parent, state)
    directory = Path(d.prepare_history(root, parent, 'colleague'))
    assert d.git(directory, 'rev-parse', 'HEAD^1') == feature
    assert d.git(directory, 'rev-parse', 'HEAD^2') == base

    # An identical tree still needs a two-parent commit and cannot use "no changes".
    state = d.delivery_state(root, parent)[1]
    child = parent.with_name('feature-fix-002')
    child.mkdir()
    (child / 'plan.md').write_text(document('C003', 'active'))
    d.save(root, child / 'delivery-link.json', {'format': 1, 'parent': parent.name})
    d.save(root, child / 'feedback.json', [])
    d.save(root, child / 'classification.json', {'actionable': [], 'ignored': [], 'lessons': []})
    same_tree = d.run(root, 'git', 'commit-tree', state['accepted']['tree'], '-p', base,
                      input=b'base with same content\n').decode().strip()
    d.git(root, 'update-ref', 'refs/heads/master', same_tree, base)
    record = dict(feature=merged, base=same_tree, branch='feature', task='T001', group='C003',
                  evidence={'path': str(failure), 'hash': d.digest(failure.read_bytes()),
                            'inputs': d.compatibility_inputs(root, parent, state, same_tree)},
                  phase='approved', head=None)
    record['approved'] = d.integration_identity(record)
    state['rounds'].append({'plan': child.name, 'status': 'active', 'base_integration': record})
    state['groups'].append(d.groups(root, child / 'plan.md')[0])
    state['correction_head'] = merged
    state['pending'] = None
    d.store_delivery(root, parent, state)
    d.integration_begin(root, child, 'T001')
    assert d.git(root, 'write-tree') == state['accepted']['tree']
    d.tdd_enter(root, child, 'T001')
    approval = approve()
    assert d.integration_commit(root, child, 'T001', 'Preserve base ancestry', '')
    d.task_commit(root, child, 'T001', approval)
    state = d.delivery_state(root, parent)[1]
    assert not state['commits'][-1]['empty']
    assert d.git(root, 'rev-list', '--parents', '-n', '1', 'HEAD').split()[1:] == [merged, same_tree]
    state['accepted'] = {'head': d.git(root, 'rev-parse', 'HEAD'), 'tree': state['accepted']['tree']}
    state['preparation'] = None
    state.pop('publication_base', None)
    d.reconcile_verification(root, parent, state, child, d.groups(root, child / 'plan.md'))
    d.store_delivery(root, parent, state)
    directory = Path(d.prepare_history(root, parent, 'draft'))
    assert d.git(directory, 'rev-parse', 'HEAD^2') == same_tree
    assert d.git(directory, 'rev-parse', 'HEAD^{tree}') == d.git(directory, 'rev-parse', 'HEAD^1^{tree}')
print('retained base integration, conflict recovery, approvals, hooks, exact parents and history boundaries passed')
