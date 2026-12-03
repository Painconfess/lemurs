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

    # Approval is earned only after the reviewed candidate has been published and checked.
    owner = str(os.getpid())
    for defect in ('changed', 'publisher', 'interrupt', 'none'):
        reset()
        directory = meeting()
        d.atomic(root, '.lemurs/.knowledge.lock/pid', owner.encode())
        session = Path(d.guidance_session(root, plan, owner))
        session_hash = d.digest((session / 'session.json').read_bytes())
        approved = b'Approved wording.\n'
        candidate = session / 'candidate.md'
        candidate.write_bytes(approved)
        result = directory / 'candidate/result.json'
        result.write_text(json.dumps({**json.loads(result.read_text()), 'instructions_sha256': d.digest(approved)}))
        def finalize():
            return d.pr_review(root, plan, 'save', '0', str(session), session_hash, owner)
        if defect == 'changed':
            candidate.write_bytes(b'Other wording')
            rejected(finalize, 'candidate changed')
        elif defect == 'publisher':
            d.atomic(root, '.lemurs/.knowledge.lock/pid', b'other')
            rejected(finalize, 'publication lock')
        elif defect == 'interrupt':
            publish = d.instruction_proposal_publish
            def interrupted(*args):
                publish(*args)
                raise KeyboardInterrupt
            d.instruction_proposal_publish = interrupted
            try:
                finalize()
            except KeyboardInterrupt:
                pass
            finally:
                d.instruction_proposal_publish = publish
            assert (root / '.lemurs/instructions.md').read_bytes() == approved
        else:
            assert finalize() == 'approved'
            assert (root / '.lemurs/instructions.md').read_bytes() == approved
            comments.append(comment(12))
            d.pr_review(root, plan, 'guard')
            d.atomic(root, '.lemurs/instructions.md', b'Independent change')
            rejected(lambda: d.pr_review(root, plan, 'guard'), 'stale')
        if defect != 'none':
            rejected(lambda: d.pr_review(root, plan, 'consume'), 'unfinished')
            assert (directory / 'summary.md').exists()
        reopened = Path(d.pr_review(root, plan, 'begin'))
        assert (reopened / 'previous-summary.md').read_bytes() == (directory / 'summary.md').read_bytes()
    reset()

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

    # Reported recovery: three approved superseded rounds, a blocked draft and revision.
    reset()
    d.git(root, 'switch', 'master')
    state = copy.deepcopy(baseline)
    state.update(started=True, stage='corrections')
    owners = []
    contributions = {plan.name: {'groups': d.groups(root, plan / 'plan.md'), 'source': 'approved parent'}}
    for index, title in enumerate(('Supply fixture', 'Assert fixture', 'Finish correction'), 1):
        child = plan.with_name(f'feature-fix-{index:03d}')
        child.mkdir()
        owners.append(child.name)
        identity = 'C001' if index < 3 else 'C002'
        text = contract.replace('name: feature', 'name: ' + child.name).replace('#### C001 Feature', f'#### {identity} {title}')
        text = text.replace('test -f feature.txt', f'test -f correction-{index}')
        d.atomic(root, child / 'plan.md', text.encode())
        d.atomic(root, child / 'history/activation.md', text.encode())
        d.save(root, child / 'delivery-link.json', {'format': 1, 'parent': plan.name})
        d.save(root, child / 'feedback.json', [])
        d.save(root, child / 'classification.json', {'format': 1, 'actionable': [], 'ignored': [], 'lessons': []})
        (root / f'correction-{index}').write_text(title)
        d.git(root, 'add', f'correction-{index}')
        d.git(root, 'commit', '-qm', title)
        state['commits'].append({'plan': child.name, 'task': 'T001', 'group': identity,
                                 'head': d.git(root, 'rev-parse', 'HEAD'), 'empty': False})
        contributions[child.name] = {'groups': d.groups(root, child / 'plan.md'), 'source': 'approved correction'}
        state['rounds'].append({'number': index, 'plan': child.name, 'status': 'superseded', 'role': 'draft', 'feedback': []})
    state['commits'].append(dict(state['commits'][0]))  # Retained duplicate evidence must replay only once.
    state['verification_contributions'] = contributions
    d.store_delivery(root, plan, state)
    sealed = d.approval_begin(root, child, 'final', 'goal', '')
    for reviewer in d.REVIEWERS:
        report = child / (reviewer + '.md')
        report.write_text(f'# {reviewer.title()} final review\n- Plan: `{child.name}`\n- Target: `goal`\n\n'
                          '## Outcome\n\napprove\n\n## Feedback\n\nAccepted\n\n'
                          '## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
        d.approval_record(root, child, reviewer, str(report), sealed, '')
    state['accepted'] = {'plan': child.name, 'head': d.git(root, 'rev-parse', 'HEAD'),
                         'tree': d.git(root, 'rev-parse', 'HEAD^{tree}'), 'approval': d.approval_seal(root, child, ''),
                         'prerequisites': '', 'guidance': baseline['accepted']['guidance']}
    pending = plan.with_name('feature-fix-004')
    issue = {'id': 'preparation:history', 'body': 'Split the indivisible C001 group', 'author': 'Lemurs', 'hash': 'finding'}
    state['rounds'].append({'number': 4, 'plan': pending.name, 'status': 'planning', 'role': 'draft',
                            'feedback': [issue], 'carried': owners, 'created': '2026-11-06T00:00:00Z'})
    state['pending'] = {'operation': 'feedback-plan', 'plan': pending.name}
    state['blocker'] = 'Planning blocked on history'
    d.store_delivery(root, plan, state)
    d.feedback_materialize(root, plan)
    assert '#### C003 ' in (pending / 'plan.md').read_text()
    remote['isDraft'] = True
    d.revision_begin(root, pending)
    (pending / 'revision.md').write_text('Saved history-only discussion')
    session = d.load(root, plan / 'revision-session.json')
    original_draft = (pending / 'plan.md').read_bytes()
    state = d.delivery_state(root, plan)[1]
    diagnostic = copy.deepcopy(state)
    diagnostic['rounds'][-1]['preparation_only'] = True
    default = d.preparation_specification(root, plan, pending, diagnostic)
    assert default['outline'][0]['title'] == 'Supply fixture; Assert fixture'
    assert diagnostic['groups'][0]['title'] == 'Feature; Supply fixture; Assert fixture'
    correction_outline = [{'title': 'Supply and assert fixture', 'sources': ['C001']},
                          {'title': 'Finish correction', 'sources': ['C002']}]
    delivery_outline = [{'title': 'Feature with fixture assertions and completion', 'sources': ['C001', 'C002']}]

    def history_meeting(change=None):
        def edit(candidate):
            result = {'outcome': 'history', 'approval': 'I accept the combined history and both outlines',
                      'combine': True, 'correction': correction_outline, 'delivery': delivery_outline}
            if change:
                change(result, candidate)
            (candidate / 'result.json').write_text(json.dumps(result))
        return meeting('history', edit)

    for change, message in [
        (lambda r, c: r.update(correction=[{'title': 'Missing', 'sources': ['C001']}]), 'exactly once'),
        (lambda r, c: r.update(delivery=[{'title': 'Duplicate', 'sources': ['C001', 'C001', 'C002']}]), 'exactly once'),
        (lambda r, c: r.update(combine=False), 'explicit acceptance'),
        (lambda r, c: (c / 'classification.json').write_text(json.dumps({'actionable': [issue['id']], 'ignored': [], 'lessons': []})), 'proposed corrections'),
        (lambda r, c: (c / 'classification.json').write_text(json.dumps({'actionable': [], 'ignored': [issue['id']], 'lessons': ['new lesson']})), 'proposed corrections'),
        (lambda r, c: (c / 'contract.md').write_text((c / 'contract.md').read_text().replace('## Goal\nImplement feature.', '## Goal\nExpand feature.')), 'match the explicitly approved contract'),
    ]:
        d.store_delivery(root, plan, copy.deepcopy(state))
        history_meeting(change)
        rejected(lambda: d.pr_review(root, plan, 'save'), message)

    d.store_delivery(root, plan, copy.deepcopy(state))
    directory = history_meeting()
    d.pr_review(root, plan, 'save')
    approved = d.delivery_state(root, plan)[1]
    for mutate, message in [
        (lambda s: s.update(pending={'operation': 'push'}), 'recover interrupted publication'),
        (lambda s: s['commits'].pop(1), 'unexplained unpublished'),
    ]:
        changed = copy.deepcopy(approved); mutate(changed); d.store_delivery(root, plan, changed)
        rejected(lambda: d.pr_review(root, plan, 'consume'), message)
    d.store_delivery(root, plan, approved)
    remote['headRefOid'] = '0' * 40
    rejected(lambda: d.pr_review(root, plan, 'consume'), 'head differs')
    remote['headRefOid'] = head
    (root / 'correction-1').write_text('unexplained edit')
    rejected(lambda: d.pr_review(root, plan, 'consume'), 'unexplained working tree')
    (root / 'correction-1').write_text('Supply fixture')
    summary = directory / 'summary.md'
    original = summary.read_bytes(); summary.chmod(0o644); summary.write_text('tampered')
    rejected(lambda: d.pr_review(root, plan, 'consume'), 'evidence changed')
    summary.write_bytes(original)
    (pending / 'revision.md').write_text('Changed saved decision')
    rejected(lambda: d.pr_review(root, plan, 'consume'), 'stale')
    (pending / 'revision.md').write_text('Saved history-only discussion')
    assert d.pr_review(root, plan, 'consume') == pending.name
    assert 'Saved history-only discussion' in (pending / 'revision.md').read_text()
    assert d.load(root, plan / 'revision-session.json') == session
    report = pending / 'history-feedback.md'
    report.write_text(f'# Julien feedback review\n- Plan: `{pending.name}`\n- Target: `feedback`\n\n'
                      '## Outcome\n\nrevise\n\n## Feedback\n\nImplementation remains\n\n## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
    rejected(lambda: d.pr_review(root, plan, 'history-approve', str(report)), 'Julien feedback approval')
    report.write_text(report.read_text().replace('revise', 'approve'))
    # Crash after the durable transition, before revision resolution; retry never restores baseline.
    resolve = d.resolve_history_revision
    d.resolve_history_revision = lambda *args: (_ for _ in ()).throw(RuntimeError('interrupted'))
    try:
        d.pr_review(root, plan, 'history-approve', str(report))
    except RuntimeError:
        pass
    else:
        raise AssertionError('expected interruption')
    d.resolve_history_revision = resolve
    assert d.delivery_state(root, plan)[1]['pending']['operation'] == 'history-resolve'
    store = d.store_delivery
    def interrupted_resolution(root, parent, value):
        if value.get('pending') is None:
            raise RuntimeError('interrupted after revision unlink')
        store(root, parent, value)
    d.store_delivery = interrupted_resolution
    try:
        d.pr_review(root, plan, 'guard')
    except RuntimeError:
        pass
    else:
        raise AssertionError('expected resolution interruption')
    d.store_delivery = store
    d.pr_review(root, plan, 'guard')
    recovered = d.delivery_state(root, plan)[1]
    assert not (plan / 'revision-session.json').exists()
    assert recovered['rounds'][-1]['status'] == 'preparation-only'
    assert recovered['rounds'][-1]['carried'] == owners
    assert recovered['accepted'] == state['accepted'] and recovered['commits'] == state['commits']
    assert (pending / 'plan.md').read_bytes() == original_draft
    assert d.feedback_begin(root, plan) == pending.name
    assert d.pr_review(root, plan, 'consume') == ''
    assert d.load(root, Path(session['directory']) / 'outcome.json')['action'] == 'history'
    prepared = Path(d.prepare_history(root, pending, 'draft'))
    assert d.git(prepared, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree']
    assert d.git(prepared, 'rev-list', '--count', head + '..HEAD') == '2'
    assert d.git(prepared, 'log', '--format=%s', head + '..HEAD').splitlines() == ['Finish correction', 'Supply and assert fixture']
    saved = d.delivery_state(root, plan)[1]
    assert d.preparation_specification(root, plan, plan, saved)['outline'] == delivery_outline
    spec = d.preparation_specification(root, plan, pending, saved)
    assert spec['checks']['C001'] == ['test -f feature.txt', 'test -f correction-1', 'test -f correction-2']
    assert spec['checks']['C002'] == ['test -f correction-3']
    assert 'I accept the combined history' in d.preparation_context(root, pending)
    assert 'I accept the combined history' in d.preparation_context(root, plan)
    handoff = Path(d.prepare_history(root, plan, 'colleague'))
    assert d.git(handoff, 'log', '-1', '--format=%s') == delivery_outline[0]['title']
    assert d.git(handoff, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree']
    assert 'I accept the combined history' in d.preparation_context(root, plan)
    assert len(saved['rounds']) == 4 and (pending / 'plan.md').read_bytes() == original_draft
    evidence = directory / 'result.json'
    original = evidence.read_bytes(); evidence.chmod(0o644); evidence.write_text('{}')
    rejected(lambda: d.preparation_context(root, plan), 'history decision evidence changed')
    evidence.write_bytes(original)
    defect = pending / 'new-defect.md'
    defect.write_text('Clover found an actual implementation defect')
    next_round = d.preparation_issue(root, pending, str(defect), '3')
    changed = d.delivery_state(root, plan)[1]
    assert next_round == 'feature-fix-005' and changed['rounds'][-1]['status'] == 'planning'
    assert changed['rounds'][-1]['carried'] == owners  # The unused draft contributes no source or checks.
    assert (pending / 'plan.md').read_bytes() == original_draft

print('PR review state checks passed')
