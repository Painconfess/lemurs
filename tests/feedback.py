"""Feedback provenance, immutable corrective plans, and recoverable guidance publication."""
import copy
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d

d.gh_json = lambda root, state, *args: {'state': 'OPEN', 'baseRefName': state.get('base', 'master')}


def rejected(call, text):
    try:
        call()
    except d.Invalid as error:
        assert text in str(error), error
        return
    raise AssertionError('expected rejection: ' + text)


with tempfile.TemporaryDirectory(prefix='feedback recovery ') as temporary:
    root = Path(temporary).resolve()
    subprocess.run(['git', 'init', '-q', '-b', 'master', str(root)], check=True)
    for key, value in [('user.name', 'Test'), ('user.email', 'test@example.invalid')]:
        d.git(root, 'config', key, value)
    plan = root / '.lemurs/plans/feature'
    plan.mkdir(parents=True)
    (root / '.gitignore').write_text('/.lemurs/\n')
    for name in ('instructions.md', 'knowledge.md'):
        d.atomic(root, f'.lemurs/{name}', b'Existing guidance.\n')
    original = '''---
lemurs: 5
name: feature
status: completed
task_complexity: low
created: 2026-09-28T00:00:00Z
updated: 2026-09-28T00:00:00Z
---
# Feature

## Goal
Keep the feature readable.

## Acceptance Criteria
- Works.

## Scope
- Includes: Only this feature.
- Excludes: Other features.

## Decisions
- Stay in scope.

## Review Commits

#### C001 Feature
- Tasks: T001
- Verify: test -f .gitignore

## Tasks

### T001 [done] Feature
- TDD: exception
- Change: Feature.
'''
    (plan / 'plan.md').write_text(original)
    d.atomic(root, plan / 'history/activation.md', original.encode(), immutable=True)
    d.git(root, 'add', '.gitignore')
    d.git(root, 'commit', '-qm', 'baseline')
    head = d.git(root, 'rev-parse', 'HEAD')
    state = {'format': 1, 'checkout': str(root), 'repository': 'owner/repo', 'stage': 'author-review',
             'base': 'master', 'start': head, 'author': 'author', 'active_role': 'draft',
             'prs': {'draft': {'number': 1, 'headRefOid': head}, 'colleague': {'number': 2, 'headRefOid': head}},
             'groups': d.groups(root, plan / 'plan.md'), 'commits': [], 'feedback': {}, 'rounds': [], 'pending': None}
    d.store_delivery(root, plan, state)
    guard = copy.deepcopy(state)
    guard.update(started=True, active_role='work', branches={'work': 'master'}, accepted=None)
    d.store_delivery(root, plan, guard)
    d.work_checkpoint(root, plan, 'begin')
    (root / 'implementation.txt').write_text('retained provider work')
    d.work_checkpoint(root, plan, 'finish')
    d.start_delivery(root, plan)
    (root / 'unrelated.txt').write_text('unrelated user edit')
    rejected(lambda: d.start_delivery(root, plan), 'unexplained source changes')
    (root / 'unrelated.txt').unlink()
    d.git(root, 'add', 'implementation.txt')
    d.git(root, 'commit', '-qm', 'simulate interrupted controller commit')
    d.start_delivery(root, plan)
    (root / 'implementation.txt').write_text('unexplained later edit')
    d.git(root, 'commit', '-qam', 'unexplained external commit')
    rejected(lambda: d.start_delivery(root, plan), 'unexplained committed source changes')
    # Restore only this disposable test fixture, never a user's checkout.
    d.git(root, 'reset', '--hard', head)
    d.store_delivery(root, plan, state)

    def approve(selected):
        snapshot = d.approval_begin(root, selected, 'final', 'goal', '')
        for reviewer in d.REVIEWERS:
            report = selected / f'{reviewer}.md'
            report.write_text(f'# {reviewer.title()} final review\n- Plan: `{selected.name}`\n- Target: `goal`\n\n'
                              '## Outcome\n\napprove\n\n## Feedback\n\nAccepted\n\n'
                              '## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
            d.approval_record(root, selected, reviewer, str(report), snapshot, '')
        return d.approval_seal(root, selected, '')

    approval = approve(plan)
    d.accept_delivery(root, plan, approval, '')
    _, state = d.delivery_state(root, plan)
    state['stage'] = 'author-review'
    d.store_delivery(root, plan, state)
    calls = []
    def comment(id, user='author', **fields):
        return {'id': id, 'body': 'Feedback ' + str(id), 'user': {'login': user, 'type': 'User'}, **fields}
    pages = {'pulls/1/reviews': [[comment(1, submitted_at='now')], [comment(2)]],
             'pulls/1/comments': [[comment(3, pull_request_review_id=1), comment(4, pull_request_review_id=2)]],
             'issues/1/comments': [[comment(5, 'stranger')], [comment(6), {'id': 7, 'body': 'Bot feedback', 'user': {'login': 'bot', 'type': 'Bot'}}]],
             'collaborators?affiliation=all': [[], [{'login': 'colleague'}]],
             'pulls/2/reviews': [[comment(8, 'colleague', submitted_at='now')]],
             'pulls/2/comments': [[]], 'issues/2/comments': [[comment(9, 'stranger'), comment(10, 'author')]]}
    def api(root, state, endpoint, paginate=False):
        assert paginate
        calls.append(endpoint)
        return [entry for page in pages[endpoint] for entry in page]
    d.api = api
    original_run = d.subprocess.run
    try:
        for status, expected in [('204', True), ('404', False)]:
            d.subprocess.run = lambda *args, **kwargs: SimpleNamespace(returncode=0 if status == '204' else 1, stdout=('HTTP/2.0 ' + status + '\r\n').encode(), stderr=b'')
            assert d.is_collaborator(root, state, 'colleague') is expected
        for response in (b'HTTP/2.0 403 Forbidden\r\n', b''):
            d.subprocess.run = lambda *args, **kwargs: SimpleNamespace(returncode=1, stdout=response, stderr=b'permission or transport failure')
            rejected(lambda: d.is_collaborator(root, state, 'colleague'), 'cannot verify collaborator')
    finally:
        d.subprocess.run = original_run
    d.is_collaborator = lambda root, state, username: username == 'colleague'
    d.gh_json = lambda *args: {'state': 'OPEN', 'baseRefName': 'master', 'headRefOid': head}
    entries = d.feedback(root, plan)
    assert {x['id'] for x in entries} == {'1:review:1', '1:inline:3', '1:comment:6'}
    assert len(calls) == 3
    if 'handoff-recovery' in sys.argv:
        state['prs'].pop('colleague')
        state.update(stage='colleague-preparation', branches={'colleague': 'colleague'},
                     author_approval=copy.deepcopy(state['accepted']), ci={'result': 'pending'},
                     compatibility={'status': 'selection', 'path': 'retained-worktree'})
        remote = root / '.lemurs/remote.git'
        subprocess.run(['git', 'init', '-q', '--bare', str(remote)], check=True)
        d.git(root, 'remote', 'add', 'origin', str(remote))
        state['remote'] = str(remote)
        prepared = d.run(root, 'git', 'commit-tree', state['accepted']['tree'], '-p', head,
                         input=b'Prepared colleague history\n').decode().strip()
        state['preparation'] = {'role': 'colleague', 'complete': True, 'base': head, 'head': prepared}
        current_pr = {'state': 'OPEN', 'baseRefName': 'master', 'headRefOid': head}
        colleague_prs = []
        d.gh_json = lambda root, state, *args: copy.deepcopy(colleague_prs if args[1] == 'list' else current_pr)

        def unchanged_rejection(value, message):
            d.store_delivery(root, plan, value)
            before = (plan / 'delivery.json').read_bytes()
            rejected(lambda: d.feedback_begin(root, plan), message)
            assert (plan / 'delivery.json').read_bytes() == before

        for key, value, message in [('headRefOid', 'changed', 'review PR changed'),
                                    ('baseRefName', 'other', 'base changed'),
                                    ('state', 'CLOSED', 'review PR changed'),
                                    ('state', 'MERGED', 'was merged')]:
            original_value = current_pr[key]
            current_pr[key] = value
            unchanged_rejection(state, message)
            current_pr[key] = original_value
        for operation in ('push', 'create-pr', 'compact', 'feedback-plan'):
            bad = copy.deepcopy(state)
            bad['pending'] = {'operation': operation}
            unchanged_rejection(bad, 'pending operations')
        for status in ('planning', 'activating', 'active', 'preparation-only'):
            bad = copy.deepcopy(state)
            bad['rounds'] = [{'status': status}]
            unchanged_rejection(bad, 'finish existing corrections')
        bad = copy.deepcopy(state)
        bad['prs']['colleague'] = {'number': 2}
        unchanged_rejection(bad, 'publication has started')
        bad = copy.deepcopy(state)
        bad['active_role'] = 'colleague'
        unchanged_rejection(bad, 'publication has started')
        colleague_prs.append({'number': 2})
        unchanged_rejection(state, 'colleague PR already exists')
        colleague_prs.clear()
        (root / 'unrelated.txt').write_text('Keep this edit')
        unchanged_rejection(state, 'working tree changes')
        (root / 'unrelated.txt').unlink()
        d.git(root, 'push', '-q', 'origin', prepared + ':refs/heads/colleague')
        unchanged_rejection(state, 'published or pending publication')
        d.git(root, 'push', '-q', 'origin', ':refs/heads/colleague')

        no_feedback = copy.deepcopy(state)
        no_feedback['feedback'] = {x['id']: x['hash'] for x in entries}
        d.store_delivery(root, plan, no_feedback)
        before = (plan / 'delivery.json').read_bytes()
        assert d.feedback_begin(root, plan) == ''
        assert (plan / 'delivery.json').read_bytes() == before
        for retained in (False, True):
            baseline = copy.deepcopy(state)
            if not retained:
                baseline.pop('preparation')
            d.store_delivery(root, plan, baseline)
            child_name = d.feedback_begin(root, plan, materialize=False)
            recovered = d.delivery_state(root, plan)[1]
            assert recovered['stage'] == 'corrections'
            assert recovered['pending'] == {'operation': 'feedback-plan', 'plan': child_name}
            assert not recovered.get('author_approval') and not recovered.get('ci')
            assert not recovered.get('preparation') and not recovered.get('compatibility')
            assert recovered['compatibilities'][-1] == baseline['compatibility']
            if retained:
                assert recovered['preparations'][-1] == baseline['preparation']
            for key in ('accepted', 'commits', 'feedback', 'groups'):
                assert recovered[key] == baseline[key]
            assert (plan / 'plan.md').read_text() == original
            assert d.feedback_begin(root, plan, materialize=False) == child_name
            assert len(d.delivery_state(root, plan)[1]['rounds']) == 1
        child = root / '.lemurs/plans' / d.feedback_begin(root, plan)
        candidate = child / 'feedback-candidate/classification.json'
        d.save(root, candidate, {'actionable': [], 'ignored': [x['id'] for x in entries], 'lessons': []})
        assert d.classification(root, child, candidate) == 'none'
        report = child / 'review.md'
        report.write_text('# Julien feedback review\n\n## Outcome\n\napprove\n\n## Feedback\n\nNo action\n\n## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
        d.feedback_approve(root, child, str(report), 'none')
        recovered = d.delivery_state(root, plan)[1]
        assert recovered['stage'] == 'author-review' and recovered['rounds'][-1]['status'] == 'noop'
        assert not (child / 'history/activation.md').exists()
        print('handoff recovery boundaries, retained preparation, no-op and retry passed')
        sys.exit(0)
    state['feedback'] = {x['id']: x['hash'] for x in entries}
    d.store_delivery(root, plan, state)
    pages['pulls/1/comments'][0][0]['line'] = None
    assert not d.feedback(root, plan)
    pages['issues/1/comments'][1][0]['body'] = 'Edited feedback'
    assert [x['id'] for x in d.feedback(root, plan)] == ['1:comment:6']
    state['active_role'] = 'colleague'
    d.store_delivery(root, plan, state)
    assert {x['id'] for x in d.feedback(root, plan)} == {'2:review:8', '2:comment:10'}
    state['active_role'] = 'draft'
    d.store_delivery(root, plan, state)
    collision = root / '.lemurs/plans/feature-fix-001'
    collision.mkdir()
    (collision / 'plan.md').write_text('Unrelated existing plan')
    # An existing plan of that name (an abandoned revision draft, unrelated work) is kept; the round takes the next name.
    child = root / '.lemurs/plans' / d.feedback_begin(root, plan)
    assert child.name == 'feature-fix-002' and (collision / 'plan.md').read_text() == 'Unrelated existing plan'
    assert [(r['number'], r['plan']) for r in d.delivery_state(root, plan)[1]['rounds']] == [(2, child.name)]
    assert 'task_complexity:' not in (child / 'plan.md').read_text()
    assert 'lemurs: 5' in (child / 'plan.md').read_text()
    assert d.groups(root, child / 'plan.md')[0]['title'] == 'Describe this group’s requested fixes'
    assert d.feedback_begin(root, plan) == child.name
    d.feedback_meeting(root, child, 'start')
    old_child = child
    pages['issues/1/comments'][1][0]['body'] = 'Clarification after a paused planning decision'
    child = root / '.lemurs/plans' / d.feedback_begin(root, plan)
    assert child != old_child and d.delivery_state(root, plan)[1]['rounds'][0]['status'] == 'superseded'
    assert (old_child / 'feedback.json').is_file()
    candidate = child / 'feedback-candidate/classification.json'
    proposal = {'actionable': ['1:comment:6'], 'ignored': [], 'lessons': []}
    d.atomic(root, candidate, d.canonical(proposal).encode())
    assert d.classification(root, child, candidate) == 'proposed'
    rejected(lambda: d.classification(root, child, child / 'feedback.json'), 'invalid feedback classification')
    revision = child / 'feedback-candidate/revision.md'
    revision.write_text(revision.read_text().replace('Describe this group’s requested fixes', 'Clarify feature behavior') + '\n- Feedback: 1:comment:6\n')
    if '--preflight' in sys.argv:
        binary = Path(__file__).resolve().parents[1] / 'bin/lemurs'
        subprocess.run([str(binary), 'init'], cwd=root, check=True, capture_output=True)
        valid = revision.read_text()
        sibling = child / 'revision.md'
        sibling.write_text(valid)
        classification_text = candidate.read_text()

        def snapshot():
            return {str(p.relative_to(root)): (p.lstat().st_mode, p.lstat().st_mtime_ns, p.readlink().as_posix() if p.is_symlink() else p.read_bytes() if p.is_file() else None)
                    for p in root.rglob('*')}

        def preflight(ok=True, selectors=('--feedback',), diagnostic=''):
            before = snapshot()
            log = Path(os.environ['MOCK_LOG'])
            activity = log.read_bytes() if log.exists() else b''
            result = subprocess.run([str(binary), 'validate-plan', child.name, *selectors], cwd=root, capture_output=True, text=True)
            assert (result.returncode == 0) == ok, result.stdout + result.stderr
            assert diagnostic in result.stdout + result.stderr, result.stderr
            assert snapshot() == before, 'preflight changed repository state'
            assert (log.read_bytes() if log.exists() else b'') == activity, 'preflight launched a provider'

        preflight()
        for selectors in [('--feedback', '--feedback'), ('--feedback', '--revision'), ('--revision', '--feedback')]:
            preflight(False, selectors, 'cannot be combined or repeated')
        for bad in [dict(proposal, actionable=[]), dict(proposal, ignored=proposal['actionable']),
                    dict(proposal, actionable=[{}]), dict(proposal, lessons=[None]),
                    dict(proposal, lessons=[dict(kind='fact', text='Fact', sources=['unknown'], evidence='file')])]:
            candidate.write_text(d.canonical(bad))
            preflight(False)
        for good in [dict(proposal, actionable=[], ignored=proposal['actionable']),
                     dict(proposal, lessons=[dict(kind='fact', text='Verified fact', sources=proposal['actionable'], evidence='feature.py')])]:
            candidate.write_text(d.canonical(good))
            preflight()
        candidate.unlink()
        preflight(False, diagnostic='missing source')
        candidate.write_text(classification_text)
        for changed in [valid.replace('- Feedback: 1:comment:6', ''),
                        valid.replace('- Feedback: 1:comment:6', '') + '\n## Notes\n- Feedback: 1:comment:6\n',
                        valid + '\n## Open Questions\n- Which behavior?\n',
                        valid.replace('lemurs: 5', 'lemurs: 4'),
                        re.sub(r'^created: .+$', 'created: 2000-01-01T00:00:00Z', valid, flags=re.M),
                        valid.replace('status: draft', 'status: active'),
                        valid.replace('- Tasks: T001', '- Tasks: T002'),
                        valid.replace('- TDD: exception', '- TDD: implementation T002')]:
            revision.write_text(changed)
            preflight(False)
        for section in ('Goal', 'Acceptance Criteria', 'Scope'):
            revision.write_text(valid.replace('## ' + section + '\n', '## ' + section + '\nChanged.\n'))
            preflight(False, diagnostic='cannot alter')
        for task_state in ('done', 'review', 'blocked', 'unknown'):
            revision.write_text(valid.replace('[pending]', '[' + task_state + ']'))
            preflight(False)
        revision.write_text(valid)
        revision.unlink()
        preflight(False, diagnostic='missing candidate')
        revision.symlink_to(sibling)
        preflight(False, diagnostic='symlinked')
        revision.unlink()
        revision.write_text(valid)
        candidate.unlink()
        candidate.symlink_to(child / 'classification.json')
        preflight(False, diagnostic='symbolic links')
        candidate.unlink()
        candidate.write_text(classification_text)
        directory = revision.parent
        moved = child / 'saved-candidate'
        directory.rename(moved)
        directory.symlink_to(moved, target_is_directory=True)
        preflight(False, diagnostic='symlinked')
        directory.unlink()
        moved.rename(directory)
        preflight()
        evidence = Path(d.feedback_meeting(root, child, 'start'))
        summary = directory / 'summary.md'
        result_file = directory / 'result.txt'
        summary.write_text('Historical decisions.\n')
        result_file.write_text('LEMURS_CORRECTIONS: proposed\nLEMURS_DETAILS: agreed\n')
        preflight()  # A new meeting can create unsealed notes and results.
        d.feedback_meeting(root, child, 'save')
        d.feedback_meeting_ready(root, child)
        revision.write_text(valid + '\nRevised proposal.\n')
        candidate.write_text(d.canonical(dict(proposal, lessons=[])) + '\n')
        preflight()
        for protected in (summary, result_file, evidence / 'before.md', evidence / 'revision.md', child / 'feedback.json', plan / 'plan.md', root / '.lemurs/instructions.md'):
            original_bytes = protected.read_bytes()
            d.atomic(root, protected, original_bytes + b'changed\n')
            preflight(False, diagnostic=str(protected))
            rejected(lambda: d.feedback_meeting_ready(root, child), str(protected))
            d.atomic(root, protected, original_bytes)
        summary_bytes = summary.read_bytes()
        summary.unlink()
        summary.symlink_to(evidence / 'summary.md')
        preflight(False, diagnostic=str(summary))
        try:
            d.feedback_meeting(root, child, 'start')
        except d.Invalid as error:
            assert '\ncp ' not in str(error), 'must not restore through a symlink'
        else:
            raise AssertionError('symlink accepted')
        summary.unlink()
        summary.write_bytes(summary_bytes)
        # Seal multiple revisions so recovery must find the latest matching snapshot.
        d.feedback_meeting_ready(root, child, 'proposed', 'first revision')
        revision.write_text(valid + '\nSecond revision.\n')
        d.feedback_meeting_ready(root, child, 'proposed', 'second revision')
        recorded_revision = revision.read_bytes()
        revision.write_text(valid + '\nUnsealed revision worth keeping.\n')
        summary.write_text('Incorrect autonomous rewrite.\n')
        try:
            d.feedback_meeting_check(root, child, d.delivery_state(root, child)[1]['rounds'][-1]['meeting'], revising=True)
        except d.Invalid as error:
            diagnostic = str(error)
        else:
            raise AssertionError('protected edit accepted')
        assert str(revision) in diagnostic and str(summary) in diagnostic
        assert 'proposal-' in diagnostic and d.digest(recorded_revision) in diagnostic
        assert 'lemurs pr feature --review' in diagnostic
        for operation in ('status', 'start'):
            rejected(lambda: d.feedback_meeting(root, child, operation), str(summary))
        # Execute exactly the documented backup and restore commands.
        commands = [line for line in diagnostic.splitlines() if line.startswith(('backup=', 'cp '))]
        unsealed = revision.read_bytes()
        failed_backup = subprocess.run(['bash', '-c', 'mktemp() { return 1; };\n' + '\n'.join(commands)])
        assert failed_backup.returncode != 0 and revision.read_bytes() == unsealed
        subprocess.run(['bash', '-ec', '\n'.join(commands)], check=True, env={**os.environ, 'TMPDIR': str(root / '.lemurs')})
        assert revision.read_bytes() == recorded_revision
        assert summary.read_text() == 'Historical decisions.\n'
        # A corrupt latest snapshot must never be recommended, nor an older revision.
        meeting = d.delivery_state(root, child)[1]['rounds'][-1]['meeting']
        latest = next(Path(path) for path, expected in meeting['history'].items()
                      if expected == d.digest(recorded_revision))
        latest_bytes = latest.read_bytes()
        d.atomic(root, latest, b'corrupted retained copy')
        revision.write_text('unsealed')
        try:
            d.feedback_meeting(root, child, 'start')
        except d.Invalid as error:
            assert 'No verified retained copy' in str(error)
            assert '\ncp ' not in str(error) and ' --review' not in str(error)
        else:
            raise AssertionError('corrupt snapshot accepted')
        d.atomic(root, latest, latest_bytes)
        revision.write_bytes(recorded_revision)
        d.feedback_meeting(root, child, 'start')
        preflight()
        print('feedback candidate preflight is exact, read-only, and delivery-aware')
        sys.exit(0)
    meeting_candidate = child / 'feedback-candidate'
    assert d.feedback_meeting(root, child, 'status') == 'absent'
    evidence = Path(d.feedback_meeting(root, child, 'start'))
    assert d.feedback_meeting(root, child, 'status') == 'unresolved'
    opening_knowledge = d.read(root, '.lemurs/knowledge.md')
    d.atomic(root, '.lemurs/knowledge.md', b'New knowledge published during the meeting.\n')
    assert d.feedback_meeting(root, child, 'status') == 'unresolved'
    assert d.read(root, evidence / 'knowledge.md') == opening_knowledge
    d.atomic(root, '.lemurs/knowledge.md', opening_knowledge)
    (meeting_candidate / 'summary.md').write_text('User chose the existing scope.\n')
    result_file = meeting_candidate / 'result.txt'
    result_file.write_text('LEMURS_CORRECTIONS: proposed\nLEMURS_DETAILS: agreed\n')
    assert d.feedback_meeting(root, child, 'save') == 'proposed'
    d.feedback_meeting_ready(root, child)
    assert d.feedback_meeting(root, child, 'status') == 'ready'
    assert 'User chose the existing scope.' in d.feedback_meeting_context(root, child)
    before = revision.read_text()
    revision.write_text(before + '\nTampered proposal\n')
    rejected(lambda: d.feedback_meeting(root, child, 'status'), 'evidence changed')
    rejected(lambda: d.feedback_meeting(root, child, 'start'), 'evidence changed')
    revision.write_text(before)
    (root / 'unrelated.txt').write_text('new source')
    rejected(lambda: d.feedback_meeting(root, child, 'status'), 'working tree changes')
    (root / 'unrelated.txt').unlink()
    d.git(root, 'commit', '--allow-empty', '-qm', 'external source snapshot')
    rejected(lambda: d.feedback_meeting(root, child, 'status'), 'HEAD changed')
    d.git(root, 'reset', '--hard', head)
    d.feedback_meeting(root, child, 'start')
    assert 'User chose the existing scope.' in d.feedback_meeting_context(root, child)
    result_file.write_text('LEMURS_CORRECTIONS: proposed\nLEMURS_DETAILS: agreed\nextra output\n')
    rejected(lambda: d.feedback_meeting(root, child, 'save'), 'invalid interactive correction result')
    assert d.feedback_meeting(root, child, 'status') == 'unresolved'
    d.feedback_meeting(root, child, 'start')
    result_file.unlink()
    result_file.symlink_to(evidence / 'result.txt')
    rejected(lambda: d.feedback_meeting(root, child, 'save'), 'symbolic links')
    result_file.unlink()
    result_file.write_text('LEMURS_CORRECTIONS: proposed\nLEMURS_DETAILS: agreed\n')
    d.feedback_meeting(root, child, 'start')
    d.feedback_meeting(root, child, 'save')
    d.feedback_meeting_ready(root, child)
    revision.write_text(revision.read_text().replace('Inspect the submitted feedback', 'Honor the agreed decisions and inspect the submitted feedback'))
    d.feedback_meeting_ready(root, child, 'proposed', 'revised after Julien review')
    assert d.feedback_meeting(root, child, 'status') == 'ready'
    context = d.feedback_meeting_context(root, child)
    assert 'User chose the existing scope.' in context and 'Honor the agreed decisions' in context
    report = child / 'planning.md'
    report.write_text('# Julien feedback review\n\n## Outcome\n\napprove\n\n## Feedback\n\nOK\n\n## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
    saved = revision.read_text()
    revision.write_text(saved.replace('## Scope\n', '## Scope\nScope expansion.\n'))
    rejected(lambda: d.feedback_approve(root, child, str(report), 'proposed'), 'cannot alter')
    revision.write_text(saved)
    proposal['lessons'] = [{'kind': 'convention', 'text': 'Use descriptive public names.', 'sources': ['1:comment:6'], 'evidence': 'feature API'},
                           {'kind': 'fact', 'text': 'The feature lives at feature.py.', 'sources': ['1:comment:6'], 'evidence': 'feature.py'}]
    d.atomic(root, candidate, d.canonical(proposal).encode())
    d.classification(root, child, candidate)
    original_atomic = d.atomic
    def lost_activation(root, path, data, **kwargs):
        original_atomic(root, path, data, **kwargs)
        if path == child / 'history/activation.md':
            raise OSError('lost activation response')
    d.atomic = lost_activation
    try:
        d.feedback_approve(root, child, str(report), 'proposed')
    except OSError:
        pass
    else:
        raise AssertionError('missing activation interruption')
    d.atomic = original_atomic
    assert d.delivery_state(root, plan)[1]['rounds'][-1]['status'] == 'activating'
    rejected(lambda: d.pr_review_inputs(root, plan), 'resume activated corrections')
    assert d.feedback_begin(root, plan) == child.name
    assert d.delivery_state(root, plan)[1]['rounds'][-1]['status'] == 'active'
    assert (plan / 'plan.md').read_text() == original
    assert d.groups(root, child / 'plan.md')[0]['title'] == 'Clarify feature behavior'
    assert d.groups(root, child / 'plan.md')[0]['id'] == 'C002'
    assert d.delivery_state(root, plan)[1]['groups'][0]['title'] == 'Feature'
    # Prompts show proposed lessons as exact edits, not two full copies of each guidance file.
    context = d.lessons_context(root, child)
    assert str(child / 'lessons.json') in context and '"before"' not in context, context
    assert '+Use descriptive public names.' in context and '+The feature lives at feature.py.' in context, context
    assert '+Evidence: feature.py' in context and '"kind":"convention"' in context, context
    approval = approve(child)
    owner = str(os.getpid())
    d.atomic(root, '.lemurs/.knowledge.lock/pid', (owner + '\n').encode())
    (root / '.lemurs/.locks/plans').mkdir(parents=True)
    d.atomic(root, '.lemurs/.locks/plans/another/pid', (str(os.getppid()) + '\n').encode())
    rejected(lambda: d.lessons_publish(root, child, approval, '', owner), 'another plan session')
    noop = root / '.lemurs/plans/noop'
    d.atomic(root, noop / 'plan.md', original.replace('name: feature', 'name: noop').encode())
    d.store_delivery(root, noop, copy.deepcopy(state))
    d.save(root, noop / 'classification.json', {'format': 1, 'lessons': []})
    d.lessons_prepare(root, noop)
    context = d.lessons_context(root, noop)
    assert 'Existing guidance.' not in context and context.count('unchanged; no proposed lessons') == 2, context
    noop_approval = approve(noop)
    assert not d.lessons_publish(root, noop, noop_approval, '', owner)
    assert d.load(root, noop / 'guidance-publication.json')['files'] == {}

    meeting_plan = root / '.lemurs/plans/another'
    d.atomic(root, '.lemurs/.knowledge.lock/pid', (str(os.getppid()) + '\n').encode())
    d.atomic(root, '.lemurs/.locks/plans/ancestor/pid', (str(os.getppid()) + '\n').encode())
    session = Path(d.guidance_session(root, meeting_plan, str(os.getppid())))
    assert d.load(root, '.lemurs/.locks/plans/ancestor/concurrent-publication.json')['session'] == str(session)
    session_hash = d.digest(d.read(root, session / 'session.json'))
    d.atomic(root, '.lemurs/.knowledge.lock/pid', (owner + '\n').encode())
    # Approved planning keeps its original guidance and source pin.
    d.atomic(root, meeting_plan / 'plan.md', original.encode())
    meeting_state = copy.deepcopy(state)
    meeting_state.pop('started', None)
    d.store_delivery(root, meeting_plan, meeting_state)
    assert d.planning_guidance(root, meeting_plan, 'check') == 'review'  # old approvals
    d.planning_guidance(root, meeting_plan, 'approve', str(session), session_hash)
    assert d.planning_guidance(root, meeting_plan, 'check') == 'current'

    before = d.read(root, '.lemurs/instructions.md')
    d.atomic(root, '.lemurs/instructions.md', b'Human edit.\n')
    rejected(lambda: d.lessons_publish(root, child, approval, '', owner), 'snapshot changed')
    d.atomic(root, '.lemurs/instructions.md', before)
    real_atomic = d.atomic
    def interrupted(root, path, data, **kwargs):
        real_atomic(root, path, data, **kwargs)
        if str(path).endswith('.lemurs/instructions.md'):
            raise OSError('lost publication response')
    d.atomic = interrupted
    try:
        d.lessons_publish(root, child, approval, '', owner)
    except OSError:
        pass
    else:
        raise AssertionError('missing injected interruption')
    d.atomic = real_atomic
    assert d.load(root, child / 'guidance-publication.json')['status'] == 'pending'
    rejected(lambda: d.guidance_session_audit(root, session, session_hash), 'incomplete instructions publication')
    assert d.lessons_publish(root, child, approval, '', owner)
    assert not d.lessons_publish(root, child, approval, '', owner)
    d.guidance_session_audit(root, session, session_hash)
    winner = d.read(root, '.lemurs/instructions.md')
    d.atomic(root, '.lemurs/instructions.md', b'unauthorized')
    rejected(lambda: d.guidance_session_audit(root, session, session_hash), 'unauthorized private instructions')
    assert d.read(root, '.lemurs/instructions.md') == winner
    assert d.planning_guidance(root, meeting_plan, 'check') == 'review'
    key = d.canonical({'plan': d.digest(d.read(root, meeting_plan / 'plan.md')), 'start': meeting_state['start'], 'instructions': d.digest(winner)})
    compatibility_report = meeting_plan / 'compatibility.md'
    d.atomic(root, compatibility_report, b'# Julien compatibility review\n- Plan: `another`\n\n## Outcome\n\napprove\n\n## Feedback\n\nCompatible\n\n## Evidence\n\nPinned tree\n\n## User Decision\n\nnone\n')
    d.planning_guidance(root, meeting_plan, 'record', str(compatibility_report), key)
    assert d.planning_guidance(root, meeting_plan, 'check') == 'current'
    d.atomic(root, '.lemurs/knowledge.md', b'knowledge-only change')
    assert d.planning_guidance(root, meeting_plan, 'check') == 'current'
    # Completed publication recovery bypasses even an older, unmarked live session.
    (root / '.lemurs/.locks/plans/another/concurrent-publication.json').unlink()
    assert not d.lessons_publish(root, child, approval, '', owner)
    (root / '.lemurs/.locks/plans/another/pid').unlink()
    (root / '.lemurs/.locks/plans/ancestor/pid').unlink()
    journal = d.read(root, '.lemurs/.instructions-publications')
    d.atomic(root, '.lemurs/.instructions-publications', journal + b'malformed')
    rejected(lambda: d.guidance_session_audit(root, session, session_hash), 'malformed instructions publication')
    assert d.read(root, '.lemurs/instructions.md') == winner
    d.atomic(root, '.lemurs/.instructions-publications', journal)
    (session / 'instructions.md').chmod(0o600)
    rejected(lambda: d.guidance_session_audit(root, session, session_hash), 'snapshot modified')
    (session / 'instructions.md').chmod(0o444)
    d.atomic(root, session / 'instructions.md', b'tampered')
    rejected(lambda: d.guidance_session_audit(root, session, session_hash), 'snapshot modified')
    assert d.read(root, '.lemurs/instructions.md') == winner

    assert d.read(root, '.lemurs/instructions.md').count(b'Use descriptive public names.') == 1
    assert (root / '.lemurs/instructions.md').stat().st_mode & 0o777 == 0o600
    assert d.read(root, '.lemurs/.knowledge-publications').count(b'guidance-publication.json') == 1
    stale = root / '.lemurs/plans/stale'
    d.atomic(root, stale / 'plan.md', original.replace('name: feature', 'name: stale').encode())
    d.store_delivery(root, stale, copy.deepcopy(state))
    d.save(root, stale / 'classification.json', {'format': 1, 'lessons': [
        {'kind': 'fact', 'text': 'Durable new fact', 'sources': ['comment'], 'evidence': '.gitignore'}]})
    d.lessons_prepare(root, stale)
    old_lessons = d.read(root, stale / 'lessons.json')
    old_knowledge = d.read(root, '.lemurs/knowledge.md')
    new_knowledge = old_knowledge + b'\nConcurrent verified fact.\n'
    hashes = [d.run(root, 'git', 'hash-object', '--stdin', input=b).decode().strip() for b in (old_knowledge, new_knowledge)]
    d.atomic(root, '.lemurs/knowledge.md', new_knowledge)
    journal_path = '.lemurs/.knowledge-publications'
    d.atomic(root, journal_path, d.read(root, journal_path) + ('\t'.join(hashes + ['.lemurs/plans/another/plan.md']) + '\n').encode())
    assert d.lessons_refresh(root, stale, '1') == 'refreshed'
    assert any(p.read_bytes() == old_lessons for p in (stale / 'history').glob('stale-lessons-*.json'))
    rebuilt = d.load(root, stale / 'lessons.json')['files']['knowledge.md']
    assert rebuilt['before'] == new_knowledge.decode() and 'Durable new fact' in rebuilt['after']
    assert d.tdd_budget(root, stale, 'goal', 'get', '1') == 1
    assert d.lessons_refresh(root, stale, '1') == 'current'
    d.atomic(root, '.lemurs/knowledge.md', b'unrecorded edit')
    rejected(lambda: d.lessons_refresh(root, stale, '1'), 'unrecorded guidance')
    d.atomic(root, '.lemurs/knowledge.md', new_knowledge)
    rejected(lambda: d.approval_check(root, child, ''), 'snapshot changed')
    approve(child)
    d.approval_check(root, child, '')
    approval = d.approval_seal(root, child, '')
    d.accept_delivery(root, child, approval, '')
    _, state = d.delivery_state(root, plan)
    state['stage'] = 'colleague-preparation'
    for role in ('draft', 'colleague'):
        state['prs'][role]['url'] = 'https://example.invalid/' + role
    d.store_delivery(root, plan, state)
    prs = {str(pr['number']): {**pr, 'baseRefName': 'master', 'state': 'OPEN', 'isDraft': True, 'body': 'Compact description', 'statusCheckRollup': []} for pr in state['prs'].values()}
    d.gh_json = lambda root, state, *args: copy.deepcopy(prs[args[2]])
    calls = []
    lose_close = True
    def gh(root, state, *args):
        global lose_close
        calls.append(args)
        pr = prs[args[2]]
        if args[1] == 'edit':
            pr['body'] = Path(args[4]).read_text()
        elif args[1] == 'ready':
            pr['isDraft'] = False
        elif args[1] == 'close':
            pr['state'] = 'CLOSED'
            if lose_close:
                lose_close = False
                raise d.Invalid('lost close response')
        else:
            raise AssertionError('unexpected or merge operation: ' + str(args))
    d.gh = gh
    assert d.check_ci(root, state, 'colleague').startswith('absent:')
    prs['2']['headRefOid'] = 'wrong'
    rejected(lambda: d.handoff_finish(root, plan), 'head or state changed')
    prs['2']['headRefOid'] = head
    prs['2']['statusCheckRollup'] = [{'name': 'test', 'status': 'IN_PROGRESS', 'conclusion': ''}]
    assert d.handoff_finish(root, plan) == 'pending'
    assert not calls and prs['1']['state'] == 'OPEN'
    prs['2']['statusCheckRollup'][0].update(status='COMPLETED', conclusion='FAILURE')
    rejected(lambda: d.handoff_finish(root, plan), 'CI failed')
    assert not calls and prs['1']['state'] == 'OPEN'
    prs['2']['statusCheckRollup'][0]['conclusion'] = 'SUCCESS'
    rejected(lambda: d.handoff_finish(root, plan), 'lost close response')
    assert not prs['2']['isDraft'] and prs['1']['state'] == 'CLOSED'
    assert d.handoff_finish(root, plan) == 'passed'
    assert sum(args[1] == 'close' for args in calls) == 1
    assert d.delivery_state(root, plan)[1]['stage'] == 'colleague-review'
    _, state = d.delivery_state(root, plan)
    state['active_role'] = 'colleague'
    state['rounds'][-1]['status'] = 'completed'
    d.store_delivery(root, plan, state)
    noop = root / '.lemurs/plans' / d.feedback_begin(root, plan)
    ids = [item['id'] for item in d.feedback(root, plan)]
    candidate = noop / 'feedback-candidate/classification.json'
    d.atomic(root, candidate, d.canonical({'actionable': [], 'ignored': ids, 'lessons': []}).encode())
    assert d.classification(root, noop, candidate) == 'none'
    report = noop / 'review.md'
    report.write_text('# Julien feedback review\n\n## Outcome\n\napprove\n\n## Feedback\n\nNo action\n\n## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
    d.feedback_approve(root, noop, str(report), 'none')
    assert not d.feedback(root, plan)
    assert d.delivery_state(root, plan)[1]['rounds'][-1]['status'] == 'noop'
print('handoff exact-head CI and lost close recovery checks passed')
print('feedback provenance and guidance recovery checks passed')
