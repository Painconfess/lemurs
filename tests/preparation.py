"""Native replay, exact content, retained failures, regrouping, and push recovery."""
import copy
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d

d.delivery_base = lambda root, plan: d.delivery_state(root, plan)[1]['start']

d.gh_json = lambda root, state, *args: {'state': 'OPEN', 'baseRefName': state.get('base', 'master')}


def rejected(call, diagnostic):
    try:
        call()
    except d.Invalid as error:
        assert diagnostic in str(error), error
        return
    raise AssertionError('unsafe preparation accepted')



def summary_report(plan, goal='Make data available.', limitations='none'):
    report = plan / 'history-summary.md'
    report.write_text('# Clover history review\n\n## Outcome\n\napprove\n\n## Feedback\n\nOK\n\n## Evidence\n\nChecked\n\n## User Decision\n\nnone\n\n'
                      f'LEMURS_PR_GOAL: {goal}\nLEMURS_PR_SOLUTION: Add data and finish the file.\n'
                      'LEMURS_PR_VALIDATION: Planned file checks passed.\n'
                      f'LEMURS_PR_LIMITATIONS: {limitations}\n')
    return str(report)

with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary) / 'project'
    root.mkdir()
    subprocess.run(['git', 'init', '-q', '-b', 'master', str(root)], check=True)
    for key, value in [('user.name', 'Test'), ('user.email', 'test@example.invalid'), ('commit.gpgsign', 'false')]:
        d.git(root, 'config', key, value)
    (root / '.gitignore').write_text('/.lemurs/\n')
    plan = root / '.lemurs/plans/example'
    plan.mkdir(parents=True)
    (plan / 'plan.md').write_text('lemurs: 5\n# Example\n\n## Goal\nReadable commits\n## Review Commits\n#### C001 Data\n- Tasks: T001\n- Verify: test -f payload.bin\n#### C002 Finish\n- Tasks: T002 T003\n- Verify: test -f renamed.txt\n## Tasks\n' + ''.join(f'### T00{i} [done] Fixture\n- TDD: exception\n' for i in range(1, 4)))
    for name in ('instructions.md', 'knowledge.md'):
        (root / '.lemurs' / name).write_text('shared guidance\n')

    def commit(title):
        d.git(root, 'add', '-A')
        d.git(root, 'commit', '-qm', title)
        return d.git(root, 'rev-parse', 'HEAD')

    start = commit('baseline')
    d.git(root, 'switch', '-c', 'execution')
    (root / 'original.txt').write_text('first\n')
    (root / 'large-feature.txt').write_text('BULK-FEATURE-DIFF\n' * 50000)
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
    original = {'format': 1, 'checkout': str(root), 'repository': 'example/project', 'base': 'master', 'stage': 'draft-preparation',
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
    report = summary_report(plan, limitations='Requires a local checkout.')
    d.preparation_review(root, plan, report)
    state = d.delivery_state(root, plan)[1]
    d.describe_pr(root, plan, state)
    assert '## Limitations\n\nRequires a local checkout.' in (plan / 'pr-description.md').read_text()
    assert d.prepare_history(root, plan, 'draft') == str(directory)
    assert d.delivery_state(root, plan)[1]['preparation']['review'] == state['preparation']['review']
    changed = copy.deepcopy(state)
    changed['preparation']['head'] = first
    rejected(lambda: d.describe_pr(root, plan, changed), 'prepared head changed')
    changed = copy.deepcopy(state)
    changed['preparation']['review']['contract_hash'] = 'old'
    rejected(lambda: d.describe_pr(root, plan, changed), 'current contract')
    d.store_delivery(root, plan, changed)
    d.prepare_history(root, plan, 'draft')
    assert d.delivery_state(root, plan)[1]['preparation']['review'] is None
    d.preparation_review(root, plan, report)
    state = d.delivery_state(root, plan)[1]
    state['prs'] = {'colleague': {'url': 'https://example.invalid/2'}}
    d.describe_pr(root, plan, state)
    d.describe_pr(root, plan, state)
    assert (plan / 'pr-description.md').read_text().count('Related colleague PR:') == 1
    Path(report).write_text(Path(report).read_text().split('LEMURS_PR_GOAL:')[0])
    rejected(lambda: d.preparation_review(root, plan, report), 'LEMURS_PR_GOAL')
    rejected(lambda: d.describe_pr(root, plan, state), 'history approval was modified')
    # Old retained reports require a new review, while preserving preparation checks.
    state['preparation']['review'] = {'path': report, 'hash': d.digest(d.read(root, report))}
    state.pop('prs')
    d.store_delivery(root, plan, state)
    d.prepare_history(root, plan, 'draft')
    assert d.delivery_state(root, plan)[1]['preparation']['review'] is None
    rejected(lambda: d.validate_pr_summary(['', 'solution', 'checks', 'none']), 'nonempty')
    rejected(lambda: d.validate_pr_summary(['word ' * 149, 'solution', 'checks', 'limit']), '150 words')
    d.validate_pr_summary(['word ' * 148, 'solution', 'checks', 'none'])
    context = d.preparation_context(root, plan)
    assert 'Current approved delivery contract' in context and 'Complete feature diff:' in context
    assert start in context and '+final' not in context and 'Retained verification evidence' in context
    import json, shlex
    index = json.loads(context.split('--- Retained verification evidence ---\n')[1])
    assert len(index) == len({item['evidence'] for item in index})
    assert all(item['scope'] == 'current' for item in index)
    evidence = Path(index[0]['evidence'])
    original_evidence = evidence.read_bytes()
    evidence.chmod(0o644)
    evidence.write_text('BULK-VERIFICATION\n' * 100000)
    before = (plan / 'delivery.json').read_bytes()
    compact = d.preparation_context(root, plan)
    assert len(compact) < 20000 and 'BULK-VERIFICATION' not in compact
    assert 'BULK-FEATURE-DIFF' not in compact
    assert evidence.stat().st_size == 1800000
    assert (plan / 'delivery.json').read_bytes() == before
    command = compact.split('Inspect exact range: ')[1].splitlines()[0]
    assert '+final' in subprocess.check_output(shlex.split(command), text=True)
    evidence.write_bytes(original_evidence)
    evidence.unlink()
    rejected(lambda: d.preparation_context(root, plan), 'missing source')
    evidence.write_bytes(original_evidence)
    value = reset()
    value['publication_base'] = {'role': 'draft', 'head': first, 'source_head': first}
    d.store_delivery(root, plan, value)
    resumed = Path(d.prepare_history(root, plan, 'draft'))
    d.git(resumed, 'merge-base', '--is-ancestor', first, 'HEAD')
    assert d.git(resumed, 'rev-parse', 'HEAD^{tree}') == d.git(root, 'rev-parse', third + '^{tree}')
    assert (directory / 'payload.bin').read_bytes() == b'\0\xff\x00\x01'

    # Empty groups still verify, including physical changes that cancel out.
    d.git(root, 'switch', '--detach', third)
    (root / 'temporary.txt').write_text('test -f renamed.txt\n')
    added = commit('temporary addition')
    (root / 'temporary.txt').unlink()
    removed = commit('temporary removal')
    d.git(root, 'switch', '--detach', third)
    # A later approved group deletes a test checked at its earlier logical commit.
    historical = copy.deepcopy(original)
    historical['groups'] += [
        {'id': 'C004', 'title': 'Add historical test', 'tasks': [], 'verify': 'bash temporary.txt'},
        {'id': 'C005', 'title': 'Remove historical test', 'tasks': [], 'verify': 'test ! -f temporary.txt'}]
    historical['commits'] += [
        {'plan': 'example', 'task': task, 'group': group, 'head': head, 'empty': False}
        for task, group, head in [('T004', 'C004', added), ('T005', 'C005', removed)]]
    d.store_delivery(root, plan, historical)
    history = Path(d.prepare_history(root, plan, 'draft'))
    assert not (history / 'temporary.txt').exists()
    assert d.git(history, 'show', 'HEAD^:temporary.txt') == 'test -f renamed.txt'
    assert len(d.delivery_state(root, plan)[1]['preparation']['verified']) == 4
    mixed = copy.deepcopy(original)
    mixed['groups'].insert(0, {'id': 'C003', 'title': 'Already satisfied', 'tasks': [], 'verify': 'test ! -f temporary.txt'})
    mixed['groups'].append({'id': 'C004', 'title': 'Cancel temporary changes', 'tasks': [], 'verify': 'test ! -f temporary.txt'})
    mixed['commits'] += [{'plan': 'example', 'task': 'T004', 'group': 'C004', 'head': sha, 'empty': False} for sha in (added, removed)]
    for role in ('draft', 'colleague'):
        d.store_delivery(root, plan, copy.deepcopy(mixed))
        directory = Path(d.prepare_history(root, plan, role))
        state = d.delivery_state(root, plan)[1]
        verified = state['preparation']['verified']
        assert [item['empty'] for item in verified] == [True, False, False, True]
        assert all(Path(item['evidence']).read_text().startswith('$ ') for item in verified)
        assert d.git(directory, 'rev-list', '--count', start + '..HEAD') == '2'
        assert d.git(directory, 'rev-parse', 'HEAD^{tree}') == original['accepted']['tree']
        d.preparation_review(root, plan, summary_report(plan))
        state = d.delivery_state(root, plan)[1]
        d.describe_pr(root, plan, state)
        body = (plan / 'pr-description.md').read_text()
        assert '## Goal\n\nMake data available.' in body
        assert '## Solution' in body and '## Validation' in body
        assert '## Limitations' not in body and 'reading order' not in body
        assert 'Already satisfied' not in body and 'Cancel temporary changes' not in body
    mixed['groups'][0]['verify'] = 'false'
    d.store_delivery(root, plan, mixed)
    rejected(lambda: d.prepare_history(root, plan, 'draft'), 'intermediate verification failed')
    d.git(root, 'switch', 'execution')

    value = reset()
    value['groups'][0]['verify'] = 'false'
    d.store_delivery(root, plan, value)
    rejected(lambda: d.prepare_history(root, plan, 'draft'), 'intermediate verification failed')
    _, failed = d.delivery_state(root, plan)
    retained = Path(failed['preparation']['path'])
    assert retained.exists() and failed['pending']['operation'] == 'compact'
    rejected(lambda: d.preparation_review(root, plan, summary_report(plan)), 'all preparation checks must pass')
    failure = failed['preparation']['failure']
    assert failure['command'] == 'false' and failure['exit_status'] == 1
    # A failed check runs once more before regrouping; the evidence keeps both results.
    retried = Path(failure['evidence']).read_text()
    assert retried.count('$ false\n') == 2 and 'rerunning it once' in retried and 'Rerun failed (exit status 1)' in retried, retried
    assert d.load(root, plan / 'delivery.json')['preparation']['failure'] == failure
    candidate = Path(d.grouping_candidate(root, plan))
    unchanged = candidate.read_text()
    rejected(lambda: d.apply_grouping(root, plan), 'group membership or order')
    candidate.write_text(unchanged.replace('Add the data', 'A clearer data title'))
    rejected(lambda: d.apply_grouping(root, plan), 'group membership or order')
    assert d.delivery_state(root, plan)[1] == failed
    # Older incomplete records have no failure metadata and remain resumable.
    failed['preparation'].pop('failure')
    failed['groups'] = original['groups']
    failed.pop('verification_contributions')
    d.store_delivery(root, plan, failed)
    recovered = Path(d.prepare_history(root, plan, 'draft'))
    assert recovered != retained and retained.exists()
    assert d.git(recovered, 'rev-parse', 'HEAD^{tree}') == original['accepted']['tree']
    assert 'failure' not in d.delivery_state(root, plan)[1]['preparations'][-1]

    # Successful preparation still permits history-review title adjustments.
    candidate = Path(d.grouping_candidate(root, plan))
    candidate.write_text(candidate.read_text().replace('Add the data', 'A clearer data title'))
    d.apply_grouping(root, plan)
    renamed = Path(d.prepare_history(root, plan, 'draft'))
    assert d.git(renamed, 'log', '--reverse', '--format=%s', start + '..HEAD').splitlines()[0] == 'A clearer data title'
    assert d.git(renamed, 'rev-parse', 'HEAD^{tree}') == original['accepted']['tree']

    # A check that fails once and passes on its rerun neither blocks preparation nor asks for regrouping.
    value = reset()
    marker = Path(temporary) / 'flaky-once'
    value['groups'][0]['verify'] = f'test -e {marker} || {{ : >{marker}; exit 3; }}'
    d.store_delivery(root, plan, value)
    flaky = Path(d.prepare_history(root, plan, 'draft'))
    assert d.git(flaky, 'rev-parse', 'HEAD^{tree}') == original['accepted']['tree']
    flaky_state = d.delivery_state(root, plan)[1]['preparation']
    assert flaky_state['complete'] and 'failure' not in flaky_state
    flaky_log = Path(flaky_state['verified'][0]['evidence']).read_text()
    assert 'failed (exit status 3); rerunning it once' in flaky_log and 'Rerun passed' in flaky_log, flaky_log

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

    # Reordering source IDs inside an already combined commit does not change replay.
    _, combined = d.delivery_state(root, plan)
    combined['preparation']['complete'] = False
    d.store_delivery(root, plan, combined)
    candidate = Path(d.grouping_candidate(root, plan))
    candidate.write_text(d.canonical([{'title': 'Another title', 'sources': ['C002', 'C001']}]))
    rejected(lambda: d.apply_grouping(root, plan), 'group membership or order')

    # Setup observes each staged group snapshot, including empty groups and fresh retries.
    script = root / '.lemurs/setup.sh'
    config = root / '.lemurs/config'
    config.write_text('worktree_setup=.lemurs/setup.sh\n')
    # Ignored worktree output is cleaned between groups, so setup logs to the source checkout.
    script.write_text('git write-tree >>"$LEMURS_SOURCE_ROOT/.lemurs/snapshots"\n')
    for role in ('draft', 'colleague'):
        value = reset()
        value['groups'].insert(0, {'id': 'C003', 'title': 'Empty', 'tasks': [], 'verify': 'true'})
        value['blocker'] = 'Missing tool'
        value['blocker_phase'] = 'environment'
        d.store_delivery(root, plan, value)
        (root / '.lemurs/snapshots').unlink(missing_ok=True)
        directory = Path(d.prepare_history(root, plan, role))
        snapshots = (root / '.lemurs/snapshots').read_text().splitlines()
        assert len(snapshots) == 3 and len(set(snapshots)) == 3
        assert snapshots[-1] == value['accepted']['tree']
        assert 'blocker' not in d.delivery_state(root, plan)[1]
    reset()
    script.write_text('echo unavailable >&2\nexit 28\n')
    rejected(lambda: d.prepare_history(root, plan, 'draft'), 'exit status 28')
    failed = d.delivery_state(root, plan)[1]['preparation']
    assert failed['failure']['phase'] == 'setup' and not failed['verified']
    script.write_text('mkdir -p .lemurs\ntouch .lemurs/dependency\n')
    directory = Path(d.prepare_history(root, plan, 'draft'))
    assert str(directory) != failed['path'] and Path(failed['path']).exists()
    assert Path(failed['failure']['evidence']).exists()
    assert (directory / '.lemurs/dependency').is_file()
    config.unlink()

    # Ignored build output of one group's checks never reaches the next group's checks.
    (root / '.git/info/exclude').write_text('/build/\n')
    value = reset()
    value['groups'][0]['verify'] = 'mkdir -p build && touch build/stale.class'
    value['groups'][1]['verify'] = 'test ! -e build/stale.class && test -z "$(git status --porcelain --ignored)"'
    d.store_delivery(root, plan, value)
    directory = Path(d.prepare_history(root, plan, 'draft'))
    assert d.git(directory, 'rev-parse', 'HEAD^{tree}') == original['accepted']['tree']
    (root / '.git/info/exclude').write_text('')

    # Setup-declared paths (worktree_setup_keep) survive between groups, so setup can reuse them;
    # other ignored output is still cleaned.
    (root / '.git/info/exclude').write_text('/build/\n/node_modules/\n')
    config.write_text('worktree_setup=.lemurs/setup.sh\nworktree_setup_keep=node_modules\n')
    script.write_text('if test -e node_modules/.installed; then echo reused; else mkdir -p node_modules && touch node_modules/.installed && echo installed; fi >>"$LEMURS_SOURCE_ROOT/.lemurs/installs"\n')
    (root / '.lemurs/installs').unlink(missing_ok=True)
    value = reset()
    value['groups'][0]['verify'] = 'mkdir -p build && touch build/stale.class'
    value['groups'][1]['verify'] = 'test ! -e build/stale.class && test -e node_modules/.installed'
    d.store_delivery(root, plan, value)
    directory = Path(d.prepare_history(root, plan, 'draft'))
    assert (root / '.lemurs/installs').read_text().splitlines() == ['installed', 'reused']
    # A path outside the worktree, or the whole worktree, is refused.
    for keep in ('../outside', '/abs', '.', 'a/../..', ''):
        config.write_text(f'worktree_setup=.lemurs/setup.sh\nworktree_setup_keep={keep}\n')
        reset()
        rejected(lambda: d.prepare_history(root, plan, 'draft'), 'worktree_setup_keep')
    config.unlink()
    (root / '.git/info/exclude').write_text('')

    # Each check sees the current committed group, not only its staged changes.
    value = reset()
    value['groups'][0]['verify'] = f'git cat-file -e "$(git merge-tree --write-tree HEAD {start}):payload.bin" && git cat-file -e HEAD:payload.bin && test "$(git rev-parse HEAD^{{tree}})" = "$(git write-tree)" && test -z "$(git status --porcelain)"'
    d.store_delivery(root, plan, value)
    d.prepare_history(root, plan, 'draft')
    for command in ('git commit --allow-empty -qm tamper', 'git update-index --assume-unchanged payload.bin', 'touch unexpected'):
        value = reset()
        value['groups'][0]['verify'] = command
        d.store_delivery(root, plan, value)
        rejected(lambda: d.prepare_history(root, plan, 'draft'), 'verification changed HEAD, index, or source')
        failed = d.delivery_state(root, plan)[1]['preparation']
        assert not failed['complete'] and not failed['verified'] and failed['failure']
        assert d.git(Path(failed['path']), 'rev-parse', 'HEAD') != start
    hook = root / '.git/hooks/post-commit'
    for body in ('echo altered >>payload.bin', 'git update-index --assume-unchanged payload.bin', 'git update-ref HEAD HEAD^'):
        reset()
        hook.write_text('#!/bin/sh\n' + body + '\n')
        hook.chmod(0o755)
        rejected(lambda: d.prepare_history(root, plan, 'draft'), 'commit hook changed intended snapshot')
        failed = d.delivery_state(root, plan)[1]['preparation']
        assert not failed['verified'] and not failed['complete']
    hook.unlink()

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
    # Schema-5 feedback appends green logical commits without replacing published ancestry.
    d.run = real_run
    value = reset()
    child = root / '.lemurs/plans/example-fix-001'
    child.mkdir()
    d.save(root, child / 'delivery-link.json', {'format': 1, 'parent': plan.name})
    for name in ('feedback.json', 'classification.json'):
        d.save(root, child / name, {'format': 1})
    (child / 'plan.md').write_text('lemurs: 5\nstatus: completed\n## Review Commits\n'
        '#### C002 Finish the rename\n- Tasks: T001 T002\n- Verify: test "$(cat renamed.txt)" = final\n'
        '## Tasks\n### T001 [done] Rename\n- TDD: exception\n'
        '### T002 [done] Finish\n- TDD: exception\n')
    snap = d.approval_begin(root, child, 'final', 'goal', '')
    for reviewer in d.REVIEWERS:
        report = child / f'{reviewer}.md'
        report.write_text(f'# {reviewer.title()} final review\n- Plan: `{child.name}`\n- Target: `goal`\n\n'
            '## Outcome\n\napprove\n\n## Feedback\n\nOK\n\n## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
        d.approval_record(root, child, reviewer, str(report), snap, '')
    value['accepted'].update(plan=child.name, approval=d.approval_seal(root, child, ''))
    value['prs'] = {'draft': {'number': 1, 'headRefOid': first}}
    value['branches'] = {'draft': 'execution'}
    value['rounds'] = [{'plan': child.name, 'role': 'draft', 'status': 'active'}]
    for item in value['commits'][1:]:
        item['plan'] = child.name
    value['commits'].append(dict(value['commits'][-1]))  # Replay a physical commit only once.
    value['verification_contributions'] = {plan.name: {'groups': value['groups'], 'source': 'fixture'},
                                          child.name: {'groups': d.groups(root, child / 'plan.md'), 'source': 'fixture'}}
    d.store_delivery(root, plan, value)
    prepared = Path(d.prepare_history(root, child, 'draft'))
    compact_head = d.git(prepared, 'rev-parse', 'HEAD')
    assert d.git(prepared, 'rev-list', '--count', first + '..HEAD') == '1'
    assert d.git(prepared, 'log', '-1', '--format=%s') == 'Finish the rename'
    assert d.git(prepared, 'rev-parse', 'HEAD^') == first
    prepared_state = d.delivery_state(root, plan)[1]
    assert prepared_state['verification_contributions'][plan.name]['groups'] == original['groups']
    assert prepared_state['groups'][1]['titles'] == ['Rename and finish', 'Finish the rename']
    assert d.git(prepared, 'rev-parse', 'HEAD^{tree}') == value['accepted']['tree']
    history = child / 'history-review.md'
    history.write_text('# Clover history review\n\n## Outcome\n\napprove\n\n## Feedback\n\nOK\n\n'
                       '## Evidence\n\nChecked\n\n## User Decision\n\nnone\n'
                       'LEMURS_PR_GOAL: Make data available.\nLEMURS_PR_SOLUTION: Add the complete feature.\n'
                       'LEMURS_PR_VALIDATION: File checks passed.\nLEMURS_PR_LIMITATIONS: none\n')
    d.preparation_review(root, child, str(history))
    store = d.store_delivery
    def lost_compact(root, plan, state):
        if state['accepted']['head'] == compact_head and state['pending'] is None:
            raise OSError('lost compaction checkpoint')
        store(root, plan, state)
    d.store_delivery = lost_compact
    try:
        d.compact_correction(root, child, 'draft')
    except OSError:
        pass
    else:
        raise AssertionError('missing compaction interruption')
    d.store_delivery = store
    assert d.git(root, 'rev-parse', 'HEAD') == compact_head
    assert d.prepare_history(root, child, 'draft') == str(prepared)
    d.compact_correction(root, child, 'draft')
    assert d.git(root, 'rev-parse', f'refs/lemurs/delivery/{plan.name}/{child.name}') == third
    assert d.delivery_state(root, child)[1]['accepted']['head'] == compact_head
    assert d.git(root, 'rev-list', '--count', first + '..HEAD') == '1'
    # A pushed correction may be visible through Git before the PR catches up.
    checkpoint = d.delivery_state(root, child)[1]
    checkpoint['remote'] = str(remote)
    d.git(root, 'push', 'origin', compact_head + ':refs/heads/execution')
    added = d.git(root, 'commit-tree', compact_head + '^{tree}', '-p', compact_head, '-m', 'Follow-up')
    for accepted in (compact_head, added):
        resumed = copy.deepcopy(checkpoint)
        resumed['accepted']['head'] = accepted
        observations = iter((first, compact_head))
        d.gh_json = lambda *args: {'state': 'OPEN', 'headRefOid': next(observations)}
        d.recover_correction_base(root, plan, child, resumed, 'draft')
        assert resumed['publication_base'] == {'role': 'draft', 'head': compact_head, 'source_head': third}
        assert resumed['prs']['draft']['headRefOid'] == compact_head
        assert (resumed['preparation'] is None) == (accepted == added)
        assert d.git(root, 'rev-parse', f'refs/lemurs/delivery/{plan.name}/{child.name}') == third
    d.git(root, 'push', 'origin', added + ':refs/heads/execution')
    rejected(lambda: d.recover_correction_base(root, plan, child, checkpoint, 'draft'), 'unexpected remote')
    d.git(remote, 'update-ref', 'refs/heads/execution', compact_head, added)
    d.store_delivery(root, plan, checkpoint)
    d.gh_json = lambda *args: {'state': 'OPEN', 'baseRefName': 'master'}
    # An empty correction retains the published head and consumes its feedback.
    value = d.delivery_state(root, child)[1]
    value['preparation'] = None
    d.git(root, 'update-ref', '-d', f'refs/lemurs/delivery/{plan.name}/{child.name}')
    value['prs']['draft'] = {'headRefOid': compact_head, 'number': 1, 'url': 'https://example.invalid/pr/1'}
    value['commits'] = [item for item in value['commits'] if item['plan'] != child.name]
    value['rounds'] = [{'plan': child.name, 'role': 'draft', 'status': 'active',
                        'feedback': [{'id': 'comment', 'hash': 'processed'}]}]
    value['feedback'] = {}
    d.store_delivery(root, plan, value)
    prepared = Path(d.prepare_history(root, child, 'draft'))
    assert d.git(prepared, 'rev-parse', 'HEAD') == compact_head
    d.preparation_review(root, child, str(history))
    d.compact_correction(root, child, 'draft')
    value = d.delivery_state(root, child)[1]
    value['remote'] = str(remote)
    d.store_delivery(root, plan, value)
    d.git(root, 'push', 'origin', compact_head + ':refs/heads/execution')
    def no_push(root, *args, **kwargs):
        assert args[:2] != ('git', 'push'), 'empty correction attempted a push'
        return real_run(root, *args, **kwargs)
    d.run = no_push
    d.gh_json = lambda *args: {'state': 'OPEN', 'baseRefName': 'master', 'headRefOid': compact_head}
    edits = []
    d.gh = lambda root, state, *args: edits.append(args)
    d.compatibility_begin(root, child, '3')
    d.finish_correction(root, child)
    assert len(edits) == 1 and edits[0][:2] == ('pr', 'edit')
    assert 'Make data available.' in (plan / 'pr-description.md').read_text()
    d.compatibility_begin(root, child, '3')
    d.finish_correction(root, child)
    assert len(edits) == 1
    state = d.delivery_state(root, child)[1]
    assert state['rounds'][-1]['status'] == 'completed'
    assert state['feedback'] == {'comment': 'processed'}
    assert state['prs']['draft']['headRefOid'] == compact_head
    assert state['preparations'][-1]['verified'][0]['empty']
print('native preparation, reviewed TDD append-only corrections, and recovery checks passed')
