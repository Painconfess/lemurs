"""Instruction-only recovery keeps historical integrity and publication gates separate."""
import copy
import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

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


# Final reviewers may abbreviate guidance IDs, but only to an 8+ digit prefix of the exact ID.
guidance_id = '1dc0065cec2d299e6a62f61211e5519ddc840292690f6bf1e716ef87880462f7'
assert d.guidance_disposed(guidance_id, f'{guidance_id} incorporated')
assert d.guidance_disposed(guidance_id, 'local guidance 1dc0065c…, 9c30887b… incorporated')
assert not d.guidance_disposed(guidance_id, 'local guidance 1dc0065… incorporated')
assert not d.guidance_disposed(guidance_id, 'local guidance 9c30887b… incorporated')
assert not d.guidance_disposed(guidance_id, 'local guidance 1dc0065d… incorporated')

with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary).resolve()
    subprocess.run(['git', 'init', '-q', '-b', 'master', str(root)], check=True)
    for key, value in [('user.name', 'Test'), ('user.email', 'test@example.invalid'), ('commit.gpgsign', 'false')]:
        d.git(root, 'config', key, value)
    plan = root / '.lemurs/plans/feature'
    plan.mkdir(parents=True)
    (root / '.gitignore').write_text('/.lemurs/\n')
    (root / 'source.txt').write_text('unchanged\n')
    for name in ('instructions.md', 'knowledge.md'):
        d.atomic(root, f'.lemurs/{name}', b'Original guidance.\n')
    (plan / 'plan.md').write_text('''---
lemurs: 5
name: feature
status: completed
created: 2026-09-28T00:00:00Z
updated: 2026-09-28T00:00:00Z
---
# Feature

## Goal
Keep the feature readable.

## Acceptance Criteria
- Works.

## Scope
- Includes: This feature.
- Excludes: Everything else.

## Decisions
- Preserve behavior.

## Review Commits

#### C001 Feature
- Tasks: T001
- Verify: test -f source.txt

## Tasks

### T001 [done] Feature
- TDD: exception
- Change: Feature.
''')
    (plan / 'history').mkdir(exist_ok=True)
    (plan / 'history/activation.md').write_text((plan / 'plan.md').read_text().replace('status: completed', 'status: active').replace('[done]', '[pending]'))
    d.git(root, 'add', '-A')
    d.git(root, 'commit', '-qm', 'baseline')
    head = d.git(root, 'rev-parse', 'HEAD')
    state = {'format': 1, 'checkout': str(root), 'repository': 'owner/repo', 'stage': 'author-review',
             'base': 'master', 'start': head, 'author': 'author', 'active_role': 'draft',
             'prs': {'draft': {'number': 1, 'headRefOid': head}}, 'branches': {'draft': 'master'},
             'groups': d.groups(root, plan / 'plan.md'), 'commits': [], 'feedback': {}, 'rounds': [], 'pending': None}
    d.store_delivery(root, plan, state)

    def review(selected=plan, outcomes=('approve', 'approve')):
        snapshot = d.approval_begin(root, selected, 'final', 'goal', '')
        for reviewer, outcome in zip(d.REVIEWERS, outcomes):
            report = selected / (uuid.uuid4().hex + '.md')
            report.write_text(f'# {reviewer.title()} final review\n- Plan: `{selected.name}`\n- Target: `goal`\n\n'
                              f'## Outcome\n\n{outcome}\n\n## Feedback\n\nFollow current guidance\n\n'
                              '## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
            d.approval_record(root, selected, reviewer, str(report), snapshot, '')
        if outcomes == ('approve', 'approve'):
            return d.approval_seal(root, selected, '')

    d.accept_delivery(root, plan, review(), '')
    _, state = d.delivery_state(root, plan)
    state['stage'] = 'author-review'
    d.store_delivery(root, plan, state)
    original = copy.deepcopy(state)
    instructions = root / '.lemurs/instructions.md'
    knowledge = root / '.lemurs/knowledge.md'
    knowledge.write_text('New knowledge only.\n')
    assert d.guidance_begin(root, plan) == 'current'
    assert d.delivery_state(root, plan)[1] == original
    instructions.write_text('New instructions.\n')
    # Plain status is read-only even on another branch, without provider calls.
    d.check_ci = lambda *args: 'passed'
    before = {p: (p.read_bytes(), p.stat().st_mtime_ns) for p in (root / '.lemurs').rglob('*') if p.is_file()}
    with contextlib.redirect_stdout(io.StringIO()) as output:
        d.delivery_status(root, plan)
    assert '.lemurs/instructions.md changed; revalidation required' in output.getvalue()
    assert before == {p: (p.read_bytes(), p.stat().st_mtime_ns) for p in before}
    rejected(lambda: d.assert_accepted(root, state), 'instructions.md changed')
    rejected(lambda: d.publish_pr(root, plan, 'draft'), 'instructions.md changed')
    # All other acceptance inputs must still match before recovery can start.
    (root / 'source.txt').write_text('tampered')
    rejected(lambda: d.guidance_begin(root, plan), 'working tree changes')
    d.git(root, 'restore', 'source.txt')
    d.git(root, 'commit', '--allow-empty', '-qm', 'unexpected head')
    rejected(lambda: d.guidance_begin(root, plan), 'HEAD changed')
    d.git(root, 'reset', '--hard', head)  # Disposable fixture only.
    for path, diagnostic in [(plan / 'plan.md', 'requirements'),
                             (Path(d.load(root, state['accepted']['approval'])['reports']['julien']['path']), 'review evidence')]:
        data = path.read_bytes()
        path.write_bytes(data + b'changed\n')
        rejected(lambda: d.guidance_begin(root, plan), diagnostic)
        path.write_bytes(data)
    tdd = d.tdd_state(root, plan)
    tdd['tasks']['T001'] = {'kind': 'exception', 'start': 'changed'}
    d.save(root, plan / 'tdd.json', tdd)
    rejected(lambda: d.guidance_begin(root, plan), 'requirements')
    (plan / 'tdd.json').unlink()
    import coordination
    check = coordination.check
    coordination.check = lambda *args: {'new': 'prerequisites'}
    changed = copy.deepcopy(state)
    changed['accepted']['prerequisites'] = 'previous'
    rejected(lambda: d.accepted_status(root, changed), 'prerequisites')
    coordination.check = check
    assert d.guidance_begin(root, plan) == 'review:feature'
    assert d.guidance_attempt(root, plan, '1') == 1
    review(outcomes=('approve', 'retry'))
    assert d.approval_report(root, plan, 'julien')
    review(outcomes=('approve', 'escalate'))
    cancelled = d.load(root, plan / 'approval.json')
    report = Path(cancelled['reports']['clover']['path'])
    report.write_text(report.read_text().replace('Checked', 'Provider status: 130.'))
    d.approval_record(root, plan, 'clover', str(report), cancelled['snapshot'], '')
    assert d.guidance_begin(root, plan) == 'review:feature'
    assert d.delivery_state(root, plan)[1]['guidance_revalidation']['attempts'] == 1
    instructions.write_text('Changed again.\n')
    rejected(lambda: d.guidance_attempt(root, plan, '1'), 'inputs changed')
    assert d.guidance_begin(root, plan) == 'review:feature'
    assert d.guidance_attempt(root, plan, '1') == 2
    d.approval_begin(root, plan, 'final', 'goal', '')
    assert not d.approval_report(root, plan, 'julien')
    rejected(lambda: d.guidance_attempt(root, plan, '1'), 'retry limit')
    # Preserve prepared content/checks but invalidate its old history approval.
    _, state = d.delivery_state(root, plan)
    state['preparation'] = {'head': head, 'complete': True, 'verified': ['retained check'],
                            'review': {'path': 'old history report', 'hash': 'old'}}
    state['stage'] = 'draft-preparation'
    d.store_delivery(root, plan, state)
    d.guidance_accept(root, plan, review(), '')
    _, renewed = d.delivery_state(root, plan)
    assert renewed['stage'] == 'draft-preparation' and renewed['preparation']['verified'] == ['retained check']
    assert renewed['preparation']['review'] is None and renewed['preparation']['review_history']
    assert renewed['acceptance_history'][-1] == original['accepted']
    assert renewed['accepted']['head'] == head and renewed['format'] == 1
    d.assert_accepted(root, renewed)
    assert d.guidance_begin(root, plan) == 'current'
    # Retain a pending proposal and its decisions when guidance needs corrections.
    renewed.update(stage='author-review', preparation=None)
    d.store_delivery(root, plan, renewed)
    d.gh_json = lambda *args: {'headRefOid': head, 'state': 'OPEN', 'baseRefName': 'master'}
    entry = {'id': 'comment:1', 'hash': 'comment hash', 'body': 'Pending feedback', 'author': 'author'}
    d.feedback = lambda *args: [entry]
    old_child = root / '.lemurs/plans' / d.feedback_begin(root, plan)
    candidate = old_child / 'feedback-candidate'
    (candidate / 'summary.md').write_text('User decision: preserve compatibility.')
    saved_candidate = (candidate / 'revision.md').read_bytes()
    d.feedback_meeting(root, old_child, 'start')
    (candidate / 'classification.json').write_text(d.canonical({'actionable': ['comment:1'], 'ignored': [], 'lessons': []}))
    (candidate / 'result.txt').write_text('LEMURS_CORRECTIONS: proposed\nLEMURS_DETAILS: preserve compatibility\n')
    (candidate / 'summary.md').write_text('User decision: preserve compatibility.')
    d.feedback_meeting(root, old_child, 'save')
    d.feedback_meeting_ready(root, old_child)
    instructions.write_text('Refresh a pending meeting.\n')
    assert d.guidance_begin(root, plan) == 'review:feature'
    d.guidance_accept(root, plan, review(), '')
    assert d.feedback_meeting(root, old_child, 'status') == 'ready'
    assert 'preserve compatibility' in d.feedback_meeting_context(root, old_child)
    def approve_no_changes():
        directory = Path(d.pr_review(root, plan, 'begin'))
        entries = json.loads((directory / 'inputs.json').read_text())['feedback']
        candidate = directory / 'candidate'
        d.save(root, candidate / 'classification.json', {'actionable': [], 'ignored': [e['id'] for e in entries], 'lessons': []})
        d.save(root, candidate / 'result.json', {'outcome': 'none', 'approval': 'Reviewed all findings'})
        (candidate / 'summary.md').write_text('Reviewed all findings')
        assert d.pr_review(root, plan, 'save') == 'approved'
        return entries

    assert approve_no_changes() == [entry]
    instructions.write_text('Requires reviewed corrections.\n')
    assert d.guidance_begin(root, plan) == 'review:feature'
    review(outcomes=('approve', 'replan'))
    child = root / '.lemurs/plans' / d.guidance_findings(root, plan)
    assert d.guidance_findings(root, plan) == child.name
    assert not child.exists()
    rejected(lambda: d.pr_review(root, plan, 'consume'), 'approval is stale')
    entries = approve_no_changes()
    assert entry in entries and any(e['id'].startswith('guidance:') and 'preserve compatibility' in e['body'] for e in entries)
    child = root / '.lemurs/plans' / d.pr_review(root, plan, 'consume')
    _, state = d.delivery_state(root, plan)
    assert len(state['rounds']) == 3 and state['rounds'][0]['status'] == 'superseded'
    assert (candidate / 'revision.md').read_bytes() == saved_candidate
    assert 'preserve compatibility' in (child / 'feedback.json').read_text()
    assert 'comment:1' in (child / 'feedback.json').read_text()
    d.assert_feedback_baseline(root, state)
    rejected(lambda: d.assert_accepted(root, state), 'instructions.md changed')
    unbound = copy.deepcopy(state)
    unbound['guidance_revalidation']['round'] = 'unrelated'
    rejected(lambda: d.assert_feedback_baseline(root, unbound), 'renew guidance')
    assert d.guidance_begin(root, plan) == 'correction'
    assert d.guidance_attempt(root, child, '0', 'planning') == 1
    rejected(lambda: d.guidance_attempt(root, child, '0', 'planning'), 'retry limit')
    # Planning's no-op is not approval: current-guidance final review is mandatory.
    ids = [item['id'] for item in state['rounds'][-1]['feedback']]
    d.save(root, child / 'classification.json', {'format': 1, 'actionable': [], 'ignored': ids, 'lessons': []})
    report = child / 'planning.md'
    report.write_text('# Julien feedback review\n\n## Outcome\n\napprove\n\n## Feedback\n\nNo action\n\n## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
    d.feedback_approve(root, child, str(report), 'none')
    assert d.guidance_begin(root, plan) == 'review:feature'
    rejected(lambda: d.publish_pr(root, plan, 'draft'), 'instructions.md changed')
    d.guidance_accept(root, plan, review(), '')
    d.assert_accepted(root, d.delivery_state(root, plan)[1])
    # Format-1 approvals predating retained knowledge snapshots use their recorded hashes.
    _, legacy = d.delivery_state(root, plan)
    sealed = d.load(root, legacy['accepted']['approval'])
    sealed.pop('knowledge')
    path = plan / 'history/approvals/legacy.json'
    d.save(root, path, sealed)
    legacy['accepted']['approval'] = str(path)
    d.store_delivery(root, plan, legacy)
    instructions.write_text('Legacy instructions update.\n')
    assert d.guidance_begin(root, plan) == 'review:feature'
    d.guidance_accept(root, plan, review(), '')
    assert d.delivery_state(root, plan)[1]['format'] == 1
    # Losing the response after complete reviews must not exhaust a zero-retry run.
    instructions.write_text('Another reviewed rule.\n')
    assert d.guidance_begin(root, plan) == 'review:feature'
    assert d.guidance_attempt(root, plan, '0') == 1
    approval = review()
    assert d.guidance_attempt(root, plan, '0') == 1
    d.guidance_accept(root, plan, approval, '')
    # Finish an already approved activation after instructions change; do not
    # replace activated tasks or let that historical planning approval publish.
    instructions.write_text('Correction activation.\n')
    d.guidance_begin(root, plan)
    review(outcomes=('replan', 'approve'))
    child = root / '.lemurs/plans' / d.guidance_findings(root, plan)
    d.feedback_materialize(root, plan)
    _, state = d.delivery_state(root, plan)
    ids = [item['id'] for item in state['rounds'][-1]['feedback']]
    candidate = child / 'feedback-candidate/revision.md'
    candidate.write_text(candidate.read_text().replace('Describe this group’s requested fixes', 'Apply current instructions') + '\n- Feedback: ' + ' '.join(ids) + '\n')
    d.save(root, child / 'classification.json', {'format': 1, 'actionable': ids, 'ignored': [], 'lessons': []})
    report = child / 'planning.md'
    report.write_text('# Julien feedback review\n\n## Outcome\n\napprove\n\n## Feedback\n\nIn scope\n\n## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
    atomic = d.atomic
    def interrupt(root, path, data, **kwargs):
        atomic(root, path, data, **kwargs)
        if path == child / 'history/activation.md':
            raise OSError('interrupted activation')
    d.atomic = interrupt
    try:
        d.feedback_approve(root, child, str(report), 'proposed')
    except OSError:
        pass
    else:
        raise AssertionError('activation did not interrupt')
    finally:
        d.atomic = atomic
    instructions.write_text('Updated during activation.\n')
    assert d.guidance_begin(root, plan) == 'correction'
    d.feedback_materialize(root, plan)
    assert d.delivery_state(root, plan)[1]['rounds'][-1]['status'] == 'active'
    assert d.guidance_begin(root, plan) == 'correction'
    rejected(lambda: d.publish_pr(root, child, 'draft'), 'instructions.md changed')
    # An accepted but unpublished correction extends its existing plan instead
    # of creating a competing round or overwriting any completed task.
    text = (child / 'plan.md').read_text().replace('status: active', 'status: completed').replace('[pending]', '[done]')
    (child / 'plan.md').write_text(text)
    d.accept_delivery(root, child, review(child), '')
    instructions.write_text('New requirements before correction publication.\n')
    assert d.guidance_begin(root, plan) == 'review:' + child.name
    review(child, ('approve', 'replan'))
    assert d.guidance_findings(root, child) == 'revision:' + child.name
    assert d.guidance_begin(root, plan) == 'revision:' + child.name
    _, state = d.delivery_state(root, plan)
    assert state['rounds'][-1]['plan'] == child.name and state['rounds'][-1]['status'] == 'active'
    assert (child / 'plan.md').read_text() == text
    findings = state['guidance_revalidation']['findings']
    assert 'Follow current guidance' in d.read(root, findings['path']).decode()
    # Decisions bind new approvals without changing historical review context.
    for resolution, outcome in [('exceptions', 'approve'), ('rules', 'replan'), ('mixed', 'replan')]:
        instructions.write_text('Decision revision: ' + resolution)
        assert d.guidance_begin(root, plan) == 'review:' + child.name
        d.guidance_attempt(root, child, '2')
        review(child, ('approve', 'escalate'))
        assert d.guidance_begin(root, plan) == 'decision:' + child.name
        blocked = copy.deepcopy(d.delivery_state(root, plan)[1])
        for _ in range(3):
            assert d.guidance_begin(root, plan) == 'decision:' + child.name
            rejected(lambda: d.guidance_attempt(root, child, '2'), 'user decision')
        assert d.delivery_state(root, plan)[1] == blocked
        # Retained review bytes and instruction revision cannot drift.
        report = Path(blocked['guidance_revalidation']['escalation']['reports']['clover']['path'])
        data = report.read_bytes()
        report.write_bytes(data + b'changed')
        rejected(lambda: d.guidance_begin(root, plan), 'findings evidence changed')
        report.write_bytes(data)
        data = instructions.read_bytes()
        instructions.write_bytes(data + b'changed')
        rejected(lambda: d.guidance_begin(root, plan), 'decision inputs changed')
        instructions.write_bytes(data)
        candidate = Path(d.guidance_decision(root, child, 'start'))
        (candidate / 'decision.md').write_text('Unanswered question')
        (candidate / 'result.txt').write_text('unresolved')
        assert d.guidance_decision(root, child, 'save') == 'unresolved'
        rejected(lambda: d.guidance_decision(root, child, 'approve'), 'unresolved')
        candidate = Path(d.guidance_decision(root, child, 'start'))
        (candidate / 'decision.md').write_text('Authorized ' + resolution + ' for source.txt; no questions.')
        (candidate / 'result.txt').write_text('resolved')
        assert d.guidance_decision(root, child, 'save') == 'resolved'
        assert 'Unanswered question' in d.guidance_decision(root, child, 'context')
        d.guidance_decision(root, child, 'approve')
        assert not (child / 'approval.json').exists()
        d.accepted_status(root, d.delivery_state(root, plan)[1])
        assert 'Authorized ' + resolution in d.decision_context(root, child)
        if resolution == 'exceptions':
            # A second escalation cannot reuse the earlier resolution.
            review(child, ('escalate', 'approve'))
            assert d.guidance_begin(root, plan) == 'decision:' + child.name
            assert d.guidance_decision(root, child, 'status') == 'unresolved'
            candidate = Path(d.guidance_decision(root, child, 'start'))
            (candidate / 'decision.md').write_text('Explicit additional exception for source.txt.')
            (candidate / 'result.txt').write_text('resolved')
            d.guidance_decision(root, child, 'save')
            d.guidance_decision(root, child, 'approve')
        approval = review(child, ('approve', outcome))
        if outcome == 'approve':
            d.guidance_accept(root, child, approval, '')
            assert d.load(root, approval)['decisions']
            assert d.guidance_begin(root, plan) == 'current'
        else:
            assert d.guidance_findings(root, child) == 'revision:' + child.name
        assert (child / 'plan.md').read_text() == text
        assert len(d.delivery_state(root, plan)[1]['rounds']) == len(blocked['rounds'])
print('guidance revalidation historical integrity, retry budgets, preparation, proposals and no-op gates passed')
