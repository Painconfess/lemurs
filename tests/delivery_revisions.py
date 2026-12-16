"""Revision snapshots retain dirty work and reject stale or merged contracts."""
import copy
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
        return
    raise AssertionError('expected rejection: ' + message)


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory).resolve()
    subprocess.run(['git', 'init', '-q', '-b', 'work', str(root)], check=True)
    d.git(root, 'config', 'user.name', 'Test')
    d.git(root, 'config', 'user.email', 'test@example.invalid')
    (root / '.gitignore').write_text('/.lemurs/\n')
    (root / 'source').write_text('original\n')
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'original')
    head = d.git(root, 'rev-parse', 'HEAD')
    plan = root / '.lemurs/plans/feature'
    plan.mkdir(parents=True)
    original = '''---
lemurs: 5
name: feature
status: active
created: 2026-10-20T00:00:00Z
updated: 2026-10-20T00:00:00Z
---
# Feature

## Goal
Original requirement.

## Acceptance Criteria
- Original behavior.

## Scope
- This feature.

## Decisions
- Use focused tests.

## Review Commits

#### C001 Feature
- Tasks: T001
- Verify: git diff --check

## Tasks

### T001 [pending] Implement feature
- Change: Implement the feature.
- Approach:
  - Inspect and verify the feature.
- Done when: The feature works.
- Verify: git diff --check
- TDD: exception
'''
    (plan / 'plan.md').write_text(original)
    # Only the latest base review for the frozen baseline can supply a decision.
    reviews = plan / 'reviews'
    reviews.mkdir()
    def base_report(name, kind, outcome='escalate', owner=plan.name):
        report = reviews / name
        report.write_text(f'# Julien {kind} review\n\n- Plan: `{owner}`\n\n'
                          f'## Outcome\n\n{outcome}\n\n## Feedback\n\nRetained feedback\n\n'
                          '## Evidence\n\nExact evidence path\n\n## User Decision\n\nExact decision?\n')
        return report
    baseline = {'plan': plan.name}
    cli = (Path(__file__).resolve().parents[1] / 'bin/lemurs').read_text()
    reader = 'maurice_escalation_evidence() {' + cli.split('maurice_escalation_evidence() {', 1)[1].split('\n}', 1)[0] + '\n}'
    def read_escalation(report):
        return subprocess.run(['bash', '-c', reader + '\nwarn() { echo "$*" >&2; }\nROOT=$1\nmaurice_escalation_evidence "$2"',
                               'test', str(root), str(report)], text=True, capture_output=True)
    for kind in ('base-checks', 'base-failure'):
        report = base_report('20261117-' + kind + '-review.md', kind)
        context = d.revision_escalation_context(root, baseline)
        assert all(value in context for value in (str(report), 'Retained feedback', 'Exact evidence path', 'Exact decision?'))
        evidence = read_escalation(report)
        assert evidence.returncode == 0 and 'Exact decision?' in evidence.stdout, evidence.stderr
        unrelated = base_report('20990101-review.md', kind, owner='unrelated')
        assert d.revision_escalation_context(root, baseline) == context
        resolved = base_report('20261118-review.md', kind, outcome='approve')
        assert d.revision_escalation_context(root, baseline) == ''
        for path in (report, unrelated, resolved):
            path.unlink()
    invalid = base_report('invalid.md', 'task')
    assert read_escalation(invalid).returncode != 0, 'task reports still require Mort evidence'
    invalid.unlink()
    # A later approval settles only the same reviewer, kind, and target.
    finder = 'latest_review_escalation() {' + cli.split('latest_review_escalation() {', 1)[1].split('\n}', 1)[0] + '\n}'
    finder += '\nreview_report_outcome() {' + cli.split('review_report_outcome() {', 1)[1].split('\n}', 1)[0] + '\n}'
    def latest_escalation(*entries):
        for number, (kind, target, outcome) in enumerate(entries):
            (reviews / f'2026111{number}-review.md').write_text(
                f'# {kind} review\n\n- Plan: `{plan.name}`\n- Target: `{target}` — Title {number}\n\n'
                f'## Outcome\n\n{outcome}\n')
        found = subprocess.run(['bash', '-uc', finder + '\nlatest_review_escalation "$1" && basename "$LATEST_REVIEW_ESCALATION"',
                                'test', str(plan)], text=True, capture_output=True)
        assert not found.stderr, found.stderr
        for path in reviews.iterdir():
            path.unlink()
        return int(found.stdout[7]) if found.returncode == 0 else None
    escalated = ('Julien feedback', 'feedback', 'escalate')
    settled = ('Julien feedback', 'feedback', 'approve')
    open_task = ('Julien task', 'T001', 'escalate')
    assert latest_escalation() is None
    assert latest_escalation(escalated, settled) is None
    assert latest_escalation(escalated) == 0
    assert latest_escalation(settled, escalated) == 1
    assert latest_escalation(open_task, escalated, settled) == 0
    for other in (('Clover task', 'T001', 'approve'), ('Julien task', 'T002', 'approve'),
                  ('Julien revision', 'T001', 'approve'), ('Julien task', 'T001', 'revise')):
        assert latest_escalation(open_task, other) == 0, other
    # Numeric report suffixes must not resurrect escalation after review 10.
    base_report('20261117-base-checks-review-9.md', 'base-checks')
    base_report('20261117-base-checks-review-10.md', 'base-checks', outcome='approve')
    assert d.revision_escalation_context(root, baseline) == ''
    for path in reviews.iterdir():
        path.unlink()
    state = {'format': 1, 'checkout': str(root), 'repository': 'example/project', 'base': 'master',
             'start': head, 'started': True, 'stage': 'implementation', 'active_role': 'work',
             'branches': {'work': 'work'}, 'rounds': [], 'commits': [], 'pending': None,
             'prs': {}, 'groups': d.groups(root, plan / 'plan.md')}
    d.store_delivery(root, plan, state)
    d.work_checkpoint(root, plan, 'begin')
    (root / 'source').write_text('staged\n')
    d.git(root, 'add', 'source')
    (root / 'source').write_text('unstaged\n')
    (root / 'new-file').write_text('retained\n')
    d.work_checkpoint(root, plan, 'finish')
    inherited = base_report('20261117-base-failure-review.md', 'base-failure')
    index = (root / '.git/index').read_bytes()
    source = d.revision_source(root)
    for phase in ('implementation', 'corrections', 'draft-preparation', 'colleague-preparation', 'author-review', 'colleague-review'):
        state = d.delivery_state(root, plan)[1]
        state['stage'] = phase
        d.store_delivery(root, plan, state)
        context = d.revision_begin(root, plan)
        value = d.load(root, plan / 'revision-session.json')
        assert 'Exact decision?' in context and str(inherited) in context
        assert 'Frozen current source tree:' in context
        assert d.git(root, 'show', value['tree'] + ':source') == 'unstaged'
        assert d.git(root, 'show', value['tree'] + ':new-file') == 'retained'
        assert (root / '.git/index').read_bytes() == index
        assert d.revision_source(root) == source
        rejected(lambda: d.start_delivery(root, plan), 'pending delivery revision')
        d.revision_finish(root, plan, 'abandon')
        assert d.current_contract(root, plan).decode() == original
    state = d.delivery_state(root, plan)[1]
    inherited.unlink()
    state['pending'] = {'operation': 'compact', 'role': 'draft'}
    state['preparation'] = {'path': 'retained preparation evidence'}
    d.store_delivery(root, plan, state)
    d.revision_begin(root, plan)
    (root / 'source').write_text('new concurrent edit\n')
    d.revision_check(root, plan)  # Unrecorded checkout edits are not the selected source.
    assert (root / 'source').read_text() == 'new concurrent edit\n'
    d.revision_begin(root, plan)
    revised = original.replace('Original requirement.', 'Revised requirement.')
    (plan / 'plan.md').write_text(revised)
    d.revision_finish(root, plan, 'approve')
    assert d.current_contract(root, plan).decode() == revised
    state = d.delivery_state(root, plan)[1]
    assert state['pending'] is None and not state.get('preparation')
    assert state['preparations'][-1]['path'] == 'retained preparation evidence'
    assert (root / '.git/index').read_bytes() == index
    # A reviewed replan during the run refreshes a contract pinned by an earlier interactive revision.
    replanned = revised.replace('Use focused tests.', 'Lock the rank first.').replace(
        '- Verify: git diff --check\n\n## Tasks', '- Verify: git diff --check\n\n#### C002 Retry\n- Tasks: T002\n'
        '- Verify: git diff --check\n\n## Tasks') + '''
### T002 [pending] Retry
- Change: Retry once.
- Approach:
  - Inspect and verify the retry.
- Done when: The retry works.
- Verify: git diff --check
- TDD: exception
'''
    before = copy.deepcopy(d.delivery_state(root, plan)[1])
    original_target, d.target = d.target, lambda *args: None
    (plan / 'revision.md').write_text(replanned)
    d.activate_delivery(root, plan, plan / 'revision.md')
    assert [g['id'] for g in d.delivery_state(root, plan)[1]['groups']] == ['C001', 'C002']
    assert d.current_contract(root, plan).decode() == replanned, 'replan left the earlier contract pinned'
    # A correction's replan keeps the whole-delivery contract.
    state = d.delivery_state(root, plan)[1]
    pinned = copy.deepcopy(state)
    d.replan_contract(root, plan, state, plan.with_name('feature-fix-001'), plan / 'revision.md')
    assert state == pinned
    # An interactive revision repins in revision_finish, after checking the contract it started from.
    d.store_delivery(root, plan, before)
    d.revision_begin(root, plan)
    d.activate_delivery(root, plan, plan / 'revision.md')
    assert d.current_contract(root, plan).decode() == revised
    d.revision_finish(root, plan, 'abandon')
    d.store_delivery(root, plan, before)
    (plan / 'revision.md').unlink()
    d.target = original_target
    # Approval never adopts unexplained work into the execution checkpoint.
    rejected(lambda: d.start_delivery(root, plan), 'unexplained source changes')
    state = d.delivery_state(root, plan)[1]
    state['prs'] = {'draft': {'number': 1, 'url': 'draft'}, 'colleague': {'number': 2, 'url': 'colleague'}}
    d.store_delivery(root, plan, state)
    remote = {1: {'state': 'CLOSED', 'baseRefName': 'master', 'isDraft': True},
              2: {'state': 'OPEN', 'baseRefName': 'master', 'isDraft': False}}
    calls = []
    d.gh_json = lambda root, state, *args: copy.deepcopy(remote[int(args[2])])
    d.gh = lambda root, state, *args: calls.append(args)
    d.revision_begin(root, plan)
    assert calls == [('pr', 'ready', '2', '--undo')]
    for role, number in (('draft', 1), ('colleague', 2)):
        old = remote[number]['state']
        remote[number]['state'] = 'MERGED'
        rejected(lambda: d.revision_route(root, plan), 'was merged')
        rejected(lambda: d.revision_finish(root, plan, 'approve'), 'was merged')
        rejected(lambda: d.publish_pr(root, plan, role), 'was merged')
        remote[number]['state'] = old
    d.revision_finish(root, plan, 'abandon')
    # Recover a lost colleague-PR response without providers or stale preparation.
    state = d.delivery_state(root, plan)[1]
    for branch in ('draft', 'colleague'):
        d.git(root, 'branch', branch, head)
    state.update(active_role='work', branches={'work': 'work', 'draft': 'draft', 'colleague': 'colleague'},
                 accepted={'head': head, 'tree': d.git(root, 'rev-parse', head + '^{tree}')},
                 pending={'operation': 'create-pr', 'role': 'colleague', 'branch': 'colleague', 'head': head})
    state['prs'] = {'draft': {'number': 1, 'headRefOid': head, 'url': 'draft'}}
    d.store_delivery(root, plan, state)
    retained = d.revision_source(root)
    colleague = {'number': 2, 'headRefOid': head, 'url': 'colleague', 'state': 'OPEN', 'isDraft': True}
    d.gh_json = lambda root, state, *args: [colleague] if args[1] == 'list' else copy.deepcopy(remote[int(args[2])])
    rejected(lambda: d.revision_resolve(root, plan), 'publication recovery requires branch activation')
    assert d.revision_source(root) == retained
    recovered = d.delivery_state(root, plan)[1]
    assert recovered['prs']['colleague'] == colleague and recovered['active_role'] == 'work'
    recovered['active_role'] = 'colleague'
    recovered['pending'] = None
    d.store_delivery(root, plan, recovered)
    assert recovered['pending'] is None
    assert d.revision_source(root)['content'] == retained['content']
    assert (root / '.git/index').read_bytes() == index
    # Later feedback inherits the explicitly approved revision, not the original plan.
    recovered['rounds'] = [{'plan': 'feature-fix-001', 'status': 'planning', 'feedback': [],
                            'created': '2026-10-20T00:00:00Z'}]
    d.store_delivery(root, plan, recovered)
    child = root / '.lemurs/plans' / d.feedback_materialize(root, plan)
    assert 'Revised requirement.' in (child / 'plan.md').read_text()
    candidate = child / 'feedback-candidate/revision.md'
    d.feedback_validate(root, child, {'actionable': []})
    candidate.write_text(candidate.read_text().replace('Revised requirement.', 'Original requirement.'))
    rejected(lambda: d.feedback_validate(root, child, {'actionable': []}), 'cannot alter the approved goal')
    rejected(lambda: d.describe_pr(root, plan, recovered), 'current contract')
    # New retained source must be appended to an already-published colleague head.
    d.git(root, 'switch', 'work')
    d.git(root, 'add', '-A')
    d.git(root, 'commit', '-qm', 'retained reviewed correction')
    current = d.git(root, 'rev-parse', 'HEAD')
    recovered.update(active_role='work', rounds=[], accepted={'head': current, 'tree': d.git(root, 'rev-parse', 'HEAD^{tree}')},
                     preparations=[{'role': 'colleague', 'head': head, 'source_head': head}])
    recovered['commits'] = [{'plan': plan.name, 'task': 'T001', 'head': current, 'group': 'C001', 'empty': False}]
    d.store_delivery(root, plan, recovered)
    assert d.revision_resolve(root, plan) == plan.name
    assert d.git(root, 'rev-parse', 'HEAD') == current
    assert d.delivery_state(root, plan)[1]['publication_base'] == {'role': 'colleague', 'head': head, 'source_head': head}
    # Unrecorded selected-branch commits are rejected before provider launch.
    (plan / 'plan.md').write_text(revised.replace('status: active', 'status: completed').replace('[pending]', '[done]'))
    continuation = root / '.lemurs/plans' / d.revision_resolve(root, plan)
    (root / 'unrecorded').write_text('external commit')
    d.git(root, 'add', 'unrecorded')
    d.git(root, 'commit', '-qm', 'unrecorded external work')
    unrecorded = d.git(root, 'rev-parse', 'HEAD')
    rejected(lambda: d.revision_begin(root, continuation), 'unrecorded commits')
    d.git(root, 'update-ref', 'refs/heads/work', current, unrecorded)
    d.revision_begin(root, continuation)
    assert d.git(root, 'rev-parse', 'HEAD') == current
    d.revision_finish(root, continuation, 'abandon')
    # A push may reach GitHub before its response reaches the controller.
    d.git(root, 'branch', '-f', 'colleague', unrecorded)
    d.git(root, 'switch', 'colleague')
    (continuation / 'plan.md').write_text((continuation / 'plan.md').read_text().replace('status: draft', 'status: completed').replace('[pending]', '[done]'))
    lost = d.delivery_state(root, plan)[1]
    lost['prs'] = {'colleague': colleague}
    lost.update(active_role='colleague', accepted={'plan': continuation.name, 'head': unrecorded},
                pending={'operation': 'push', 'branch': 'colleague', 'head': unrecorded},
                rounds=[{'plan': continuation.name, 'status': 'active', 'feedback': [], 'role': 'colleague'}])
    d.store_delivery(root, plan, lost)
    remote[2]['headRefOid'] = unrecorded
    replacement = d.revision_resolve(root, plan)
    final = d.delivery_state(root, plan)[1]
    assert replacement != continuation.name
    assert final['prs']['colleague']['headRefOid'] == unrecorded
    assert not final.get('publication_base')
    assert final['rounds'][-2]['published_head'] == unrecorded
    assert not final['rounds'][-1].get('carried'), 'already-published corrections would be replayed'
    assert d.git(root, 'rev-parse', 'HEAD') == unrecorded
    print('dirty phase snapshots, index preservation, pause, stale approval, contract and merge guards passed')
