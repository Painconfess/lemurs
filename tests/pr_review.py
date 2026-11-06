"""PR review approvals bind exact source, contract, guidance and captured feedback."""
import copy
import json
import os
from pathlib import Path
import subprocess
import shutil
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


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary).resolve() / 'repo'
    root.mkdir()
    os.environ['XDG_STATE_HOME'] = str(Path(temporary).resolve() / 'storage')
    subprocess.run(['git', 'init', '-qb', 'master', str(root)], check=True)
    d.git(root, 'config', 'user.name', 'Test')
    d.git(root, 'config', 'user.email', 'test@example.invalid')
    (root / '.gitignore').write_text('/.lemurs/\n/storage/\n')
    (root / 'feature.txt').write_text('complete implementation')
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'feature')
    head = d.git(root, 'rev-parse', 'HEAD')
    plan = root / '.lemurs/plans/feature'
    plan.mkdir(parents=True)
    contract = '''---
lemurs: 5
name: feature
status: completed
created: 2026-11-06T00:00:00Z
updated: 2026-11-06T00:00:00Z
---
# Feature

## Goal
Implement feature.

## Acceptance Criteria
- Feature works.

## Scope
- Feature only.

## Decisions
- Preserve history.

## Review Commits

#### C001 Feature
- Tasks: T001
- Verify: test -f feature.txt

## Tasks

### T001 [done] Feature
- Change: Implement feature.
- TDD: exception
'''
    d.atomic(root, plan / 'plan.md', contract.encode())
    d.atomic(root, '.lemurs/instructions.md', b'Private guidance\n')
    d.atomic(root, '.lemurs/knowledge.md', b'Known facts\n')
    state = {'format': 1, 'checkout': str(root), 'repository': 'owner/repo', 'stage': 'author-review',
             'base': 'master', 'start': head, 'author': 'author', 'active_role': 'draft',
             'prs': {'draft': {'number': 1, 'headRefOid': head}}, 'branches': {'draft': 'master'},
             'groups': d.groups(root, plan / 'plan.md'), 'commits': [], 'rounds': [], 'feedback': {}, 'pending': None}
    d.store_delivery(root, plan, state)
    sealed = d.approval_begin(root, plan, 'final', 'goal', '')
    for role in d.REVIEWERS:
        report = plan / (role + '.md')
        report.write_text(f'# {role.title()} final review\n- Plan: `feature`\n- Target: `goal`\n\n'
                          '## Outcome\n\napprove\n\n## Feedback\n\nAccepted\n\n'
                          '## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
        d.approval_record(root, plan, role, str(report), sealed, '')
    d.accept_delivery(root, plan, d.approval_seal(root, plan, ''), '')
    _, baseline = d.delivery_state(root, plan)
    baseline['stage'] = 'author-review'
    d.store_delivery(root, plan, baseline)
    remote = {'state': 'OPEN', 'baseRefName': 'master', 'headRefOid': head}
    d.gh_json = lambda *args: dict(remote)
    comments = []
    d.api = lambda root, state, endpoint, **kw: comments if endpoint.endswith('/comments') and endpoint.startswith('issues/') else []

    def reset():
        for child in plan.parent.glob('feature-fix-*'):
            shutil.rmtree(child)
        d.atomic(root, plan / 'plan.md', contract.encode())
        d.store_delivery(root, plan, copy.deepcopy(baseline))
        comments.clear()
        remote.update(state='OPEN', headRefOid=head)
        d.atomic(root, '.lemurs/instructions.md', b'Private guidance\n')

    def comment(number, body='Please clarify'):
        return {'id': number, 'body': body, 'user': {'login': 'author', 'type': 'User'}}

    def meeting(outcome='approved', edits=None):
        directory = Path(d.pr_review(root, plan, 'begin'))
        candidate = directory / 'candidate'
        (candidate / 'summary.md').write_text('Assessment: verified feature.txt. User approved clarification.\n')
        (candidate / 'result.json').write_text(json.dumps({'outcome': outcome, 'approval': 'Explicit user agreement'}))
        ids = [e['id'] for e in d.pr_review_inputs(root, plan)['feedback']]
        (candidate / 'classification.json').write_text(json.dumps({'actionable': ids if outcome == 'approved' else [],
                                                                 'ignored': [] if outcome == 'approved' else ids, 'lessons': []}))
        if ids:
            with (candidate / 'revision.md').open('a') as file:
                file.write('\n- Feedback: ' + ' '.join(ids) + '\n')
        if edits:
            edits(candidate)
        return directory

    # The caller's branch and dirty source cannot substitute for the recorded PR.
    d.git(root, 'switch', '-qc', 'other')
    (root / 'feature.txt').write_text('unrelated caller edits')
    directory = meeting('none')
    source = Path(d.meeting_source(root, plan, 'begin', 'pr-review'))
    assert (source / 'feature.txt').read_text() == 'complete implementation'
    assert d.pr_review(root, plan, 'save') == 'closed'
    assert not d.delivery_state(root, plan)[1]['rounds']
    d.meeting_source(root, plan, 'finish')
    assert d.git(root, 'branch', '--show-current') == 'other'
    assert (root / 'feature.txt').read_text() == 'unrelated caller edits'
    (root / 'feature.txt').write_text('complete implementation')

    for mutation, message in [
        (lambda: remote.update(headRefOid='0' * 40), 'head differs'),
        (lambda: remote.update(state='CLOSED'), 'open recorded PR'),
        (lambda: d.atomic(root, '.lemurs/instructions.md', b'Changed guidance'), 'stale'),
        (lambda: comments[0].update(body='Edited comment'), 'comments changed'),
        (lambda: comments.clear(), 'comments changed'),
        (lambda: (plan / 'plan.md').write_text(contract + '\nChanged contract'), 'reviewed requirements'),
    ]:
        reset(); comments.append(comment(10)); meeting(); d.pr_review(root, plan, 'save')
        mutation()
        rejected(lambda: d.pr_review(root, plan, 'consume'), message)
        assert not d.delivery_state(root, plan)[1]['rounds']

    reset(); meeting('unfinished'); assert d.pr_review(root, plan, 'save') == 'unfinished'
    rejected(lambda: d.pr_review(root, plan, 'guard'), 'pending PR review')
    rejected(lambda: d.pr_review(root, plan, 'handoff'), 'pending PR review')
    meeting('abandon'); assert d.pr_review(root, plan, 'save') == 'abandoned'
    d.pr_review(root, plan, 'guard')

    reset(); meeting(); rejected(lambda: d.pr_review(root, plan, 'save', '1'), 'provider failed')
    assert d.delivery_state(root, plan)[1]['pr_review']['status'] == 'unfinished'
    assert (Path(d.delivery_state(root, plan)[1]['pr_review']['directory']) / 'summary.md').exists()

    reset(); comments.append(comment(10)); meeting('none'); assert d.pr_review(root, plan, 'save') == 'approved'
    assert not d.delivery_state(root, plan)[1]['feedback']  # Julien has not classified it yet.
    rejected(lambda: d.pr_review(root, plan, 'handoff'), 'pending PR review')

    reset(); comments.append(comment(10)); directory = meeting(); d.pr_review(root, plan, 'save')
    comments.append(comment(11))
    child = plan.with_name(d.pr_review(root, plan, 'consume'))
    assert d.feedback_meeting(root, child, 'status') == 'ready'
    assert len(json.loads((child / 'feedback.json').read_text())) == 1
    assert d.classification(root, child, child / 'feedback-candidate/classification.json') == 'proposed'
    d.feedback_validate(root, child)
    changed = json.loads((child / 'feedback-candidate/classification.json').read_text())
    changed['ignored'], changed['actionable'] = changed['actionable'], []
    rejected(lambda: d.feedback_validate(root, child, changed), 'dispositions changed')
    assert d.pr_review(root, plan, 'consume') == ''  # consume once

    reset(); directory = meeting(edits=lambda c: (c / 'contract.md').write_text(contract.replace('[done]', '[pending]')))
    rejected(lambda: d.pr_review(root, plan, 'save'), 'completed tasks')

    reset(); directory = meeting()
    (directory / 'candidate/result.json').write_text('{"outcome":"approved","approval":""}')
    rejected(lambda: d.pr_review(root, plan, 'save'), 'explicit user decision')
    assert d.delivery_state(root, plan)[1]['pr_review']['status'] == 'unfinished'

    reset(); directory = meeting(); d.pr_review(root, plan, 'save')
    (directory / 'summary.md').chmod(0o644)
    (directory / 'summary.md').write_text('Changed historical approval')
    rejected(lambda: d.pr_review(root, plan, 'consume'), 'evidence changed')

    reset(); state = copy.deepcopy(baseline)
    state['pending'] = {'operation': 'push'}
    d.store_delivery(root, plan, state)
    rejected(lambda: d.pr_review(root, plan, 'begin'), 'recover interrupted publication')

    reset()
    instructions = root / 'review-instructions'
    instructions.mkdir()
    for name in ('principles.md', 'maurice.md', 'plan.md', 'pr-review.md'):
        (instructions / name).write_text('Captured role instructions')
    os.environ['LEMURS_INSTRUCTIONS_DIR'] = str(instructions)
    meeting(); d.pr_review(root, plan, 'save')
    (instructions / 'maurice.md').write_text('Changed governing instructions')
    rejected(lambda: d.pr_review(root, plan, 'consume'), 'stale')
    (instructions / 'pr-review.md').unlink()
    rejected(lambda: d.pr_review(root, plan, 'begin'), 'missing PR review instructions')
    del os.environ['LEMURS_INSTRUCTIONS_DIR']
    shutil.rmtree(instructions)

    # A paused guidance correction carries its findings and retry accounting into review.
    reset()
    state = copy.deepcopy(baseline)
    entry = {'id': 'guidance:retained', 'body': 'Resolve retained findings', 'author': 'Lemurs'}
    entry['hash'] = d.digest(d.canonical(entry).encode())
    state['rounds'] = [{'number': 1, 'plan': 'feature-fix-001', 'feedback': [entry], 'status': 'planning',
                        'role': 'draft', 'internal': True, 'guidance': 'retained', 'guidance_attempts': 3,
                        'created': '2026-11-06T00:00:00Z'}]
    state['guidance_revalidation'] = {'id': 'retained', 'status': 'correction', 'round': 'feature-fix-001'}
    d.store_delivery(root, plan, state)
    d.feedback_materialize(root, plan)
    meeting(); d.pr_review(root, plan, 'save'); name = d.pr_review(root, plan, 'consume')
    state = d.delivery_state(root, plan)[1]
    assert state['rounds'][-1]['guidance_attempts'] == 3
    assert state['rounds'][-1]['feedback'] == [entry]
    assert state['guidance_revalidation']['round'] == name

    # Post-handoff identity selects the colleague PR; linked plans resolve to the owner.
    reset(); baseline2 = copy.deepcopy(baseline)
    baseline2.update(active_role='colleague', stage='colleague-review')
    baseline2['prs']['colleague'] = {'number': 2, 'headRefOid': head}
    d.store_delivery(root, plan, baseline2)
    d.save(root, child / 'delivery-link.json', {'format': 1, 'parent': plan.name})
    assert d.pr_review_inputs(root, child)['number'] == 2
    assert d.pr_review_inputs(root, child)['source']['head'] == head

print('PR review state checks passed')
