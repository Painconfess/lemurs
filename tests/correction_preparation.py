"""Correction ownership, carried dependency order, scoped grouping, and stale recovery."""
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
    else:
        raise AssertionError('unsafe recovery accepted')


def document(outline):
    return ('lemurs: 5\nstatus: completed\n## Review Commits\n' + ''.join(
        f"#### {g['id']} {g['title']}\n- Tasks: {' '.join(g['tasks'])}\n- Verify: {g['verify']}\n" for g in outline) +
        '## Tasks\n' + ''.join(f'### {task} [done] Work\n- TDD: exception\n' for g in outline for task in g['tasks']))


def group(identity, command):
    return {'id': identity, 'title': identity + ' correction', 'tasks': ['T001'], 'verify': command}


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    subprocess.run(['git', 'init', '-q', '-b', 'master', str(root)], check=True)
    for key, value in [('user.name', 'Test'), ('user.email', 'test@example.invalid'), ('commit.gpgsign', 'false')]:
        d.git(root, 'config', key, value)
    parent = root / '.lemurs/plans/feature'
    parent.mkdir(parents=True)
    (root / '.gitignore').write_text('/.lemurs/\n')
    for name in ('instructions.md', 'knowledge.md'):
        (root / '.lemurs' / name).write_text('guidance\n')

    # Legacy ownership requires approved evidence, never a pending/abandoned candidate.
    first = root / '.lemurs/plans/feature-fix-001'
    second = root / '.lemurs/plans/feature-fix-002'
    current = root / '.lemurs/plans/feature-fix-003'
    legacy = {'groups': [dict(group('C001', 'parent'), checks=['parent', 'withdrawn', 'other', 'replacement'])],
              'commits': [], 'rounds': [{'plan': p.name, 'status': 'active'} for p in (first, second)]}
    outlines = {parent.name: [group('C001', 'parent')], first.name: [group('C001', 'withdrawn')],
                second.name: [group('C001', 'other')]}
    for path in (parent, first, second):
        (path / 'history').mkdir(parents=True, exist_ok=True)
        (path / 'history/activation.md').write_text(document(outlines[path.name]))
    revision = first / 'history/revisions/20261029T120000Z'
    revision.mkdir(parents=True)
    (revision / 'before.md').write_text(document(outlines[first.name]))
    revised = [group('C001', 'replacement')]
    (revision / 'applied.md').write_text(document(revised))
    (revision / 'record.md').write_text('- Outcome: `approve`\n- Result: `applied`\n')
    # Task-list-only automated revisions still form part of the predecessor chain.
    task_outline = copy.deepcopy(outlines[parent.name])
    task_outline[0]['tasks'].append('T002')
    latest_outline = copy.deepcopy(task_outline)
    latest_outline[0]['tasks'].append('T003')
    # Create out of order; numeric suffixes must sort chronologically.
    for suffix, previous, applied, record in (
        ('10', task_outline, latest_outline, '- Outcome: `applied`\n'),
        ('2', outlines[parent.name], task_outline, '- Outcome: `approve`\n- Result: `applied`\n'),
    ):
        history = parent / f'history/revisions/20261029T120000Z-{suffix}'
        history.mkdir(parents=True)
        (history / 'before.md').write_text(document(previous))
        (history / 'applied.md').write_text(document(applied))
        (history / 'record.md').write_text(record)
    for index, record in enumerate((
        '- Outcome: `reject`\n- Result: `applied`\n',
        '- Outcome: `abandoned`\n',
        '- Outcome: `proposed`\n',
        '- Outcome: `approve`\n',
        '- Result: `applied`\n',
        'quoted - Outcome: `applied`\n',
        '- Outcome: `applied` trailing\n',
        '- Outcome: `approve` trailing\n- Result: `applied`\n',
        '- Outcome: `approve`\n- Result: `applied` trailing\n',
    )):
        ignored = first / f'history/revisions/20261029T120001Z-{index}'
        ignored.mkdir()
        (ignored / 'before.md').write_text(document(revised))
        (ignored / 'applied.md').write_text(document([group('C001', 'unapproved')]))
        (ignored / 'record.md').write_text(record)
    before = copy.deepcopy(legacy)
    recovered = d.verification_contributions(root, parent, legacy)
    assert legacy == before  # Diagnostic reads do not migrate saved state.
    assert recovered[first.name]['groups'] == revised
    assert recovered[first.name]['source'] == str(revision / 'applied.md')
    assert recovered[parent.name] == {'groups': latest_outline, 'source': str(
        parent / 'history/revisions/20261029T120000Z-10/applied.md')}
    assert d.verification_contributions(root, parent, {'verification_contributions': recovered}) is recovered
    d.reconcile_verification(root, parent, legacy)
    assert legacy['groups'][0]['checks'] == ['parent', 'replacement', 'other']
    d.reconcile_verification(root, parent, legacy, first, [group('C001', 'new')])
    assert legacy['groups'][0]['checks'] == ['parent', 'new', 'other']
    # An approved correction may replace, explicitly, the checks earlier plans gave its group; later ones still add.
    opt_in = document([group('C001', 'split')]).replace('- Verify: split\n', '- Verify: split\n- Replace earlier checks: yes\n')
    (second / 'candidate.md').write_text(opt_in)
    replacing = d.groups(root, second / 'candidate.md')
    assert replacing == [dict(group('C001', 'split'), replace=True)], replacing
    assert d.groups(root, second / 'history/activation.md') == [group('C001', 'other')]  # Absent field: unchanged shape.
    replaced = copy.deepcopy(legacy)
    d.reconcile_verification(root, parent, replaced, second, replacing)
    assert replaced['groups'][0]['checks'] == ['split'], replaced['groups']
    later = copy.deepcopy(replaced)
    later['verification_contributions']['feature-fix-004'] = {'groups': [group('C001', 'later')], 'source': 'fixture'}
    d.reconcile_verification(root, parent, later)
    assert later['groups'][0]['checks'] == ['split', 'later'], later['groups']
    for value in ('no', 'yes please'):
        (second / 'candidate.md').write_text(opt_in.replace(': yes\n', f': {value}\n'))
        rejected(lambda: d.groups(root, second / 'candidate.md'), 'Replace earlier checks')
    (second / 'candidate.md').write_text(opt_in.replace('- Replace earlier checks: yes\n', '- Replace earlier checks: yes\n' * 2))
    rejected(lambda: d.groups(root, second / 'candidate.md'), 'Replace earlier checks')
    (second / 'candidate.md').unlink()
    (revision / 'record.md').write_text('- Outcome: `abandoned`\n')
    rejected(lambda: d.verification_contributions(root, parent, before), 'cannot account')
    (revision / 'record.md').write_text('- Outcome: `approve`\n- Result: `applied`\n')
    (revision / 'before.md').write_text(document([group('C001', 'missing predecessor')]))
    rejected(lambda: d.verification_contributions(root, parent, before), 'missing or ambiguous')
    (revision / 'before.md').write_text(document(outlines[first.name]))
    for name, outline in (('before.md', outlines[first.name]), ('applied.md', revised)):
        (revision / name).unlink()
        rejected(lambda: d.verification_contributions(root, parent, before), 'requires applied revision evidence')
        (revision / name).write_text(document(outline))
    unexplained = copy.deepcopy(before)
    unexplained['groups'][0]['checks'].append('unexplained')
    rejected(lambda: d.verification_contributions(root, parent, unexplained), 'cannot account')
    (second / 'history/activation.md').unlink()
    rejected(lambda: d.verification_contributions(root, parent, before), 'activation evidence')

    def commit(title):
        d.git(root, 'add', '-A')
        d.git(root, 'commit', '-qm', title)
        return d.git(root, 'rev-parse', 'HEAD')

    base = commit('published feature')
    (root / 'fixture').write_text('shared fixture\n')
    fixture = commit('supply shared fixture')
    (root / 'assertion').write_text('depends on fixture\n')
    assertion = commit('assert shared fixture')
    (root / 'finish').write_text('done\n')
    final = commit('finish correction')
    outlines = {parent.name: [group('C001', 'test -f assertion'), group('C002', 'test -f fixture'), group('C003', 'test -f finish')],
                first.name: [group('C002', 'test -f fixture')],
                second.name: [group('C001', 'test -f fixture && test -f assertion')],
                current.name: [group('C003', 'test -f finish')]}
    for path in (parent, first, second, current):
        path.mkdir(exist_ok=True)
        # The full-delivery outline has distinct task IDs.
        for index, item in enumerate(outlines[path.name]):
            item['tasks'] = [f'T{index + 1:03d}']
        (path / 'plan.md').write_text(document(outlines[path.name]))
        if path != parent:
            d.save(root, path / 'delivery-link.json', {'format': 1, 'parent': parent.name})
    for name in ('feedback.json', 'classification.json'):
        d.save(root, current / name, {'format': 1})
    d.store_delivery(root, parent, {'format': 1, 'checkout': str(root)})
    snap = d.approval_begin(root, current, 'final', 'goal', '')
    for reviewer in d.REVIEWERS:
        report = current / f'{reviewer}.md'
        report.write_text(f'# {reviewer.title()} final review\n- Plan: `{current.name}`\n- Target: `goal`\n\n'
            '## Outcome\n\napprove\n\n## Feedback\n\nOK\n\n## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
        d.approval_record(root, current, reviewer, str(report), snap, '')
    state = {'format': 1, 'checkout': str(root), 'base': 'master', 'start': base, 'stage': 'corrections', 'active_role': 'draft',
             'prs': {'draft': {'headRefOid': base, 'number': 1}}, 'pending': None,
             'groups': outlines[parent.name],
             'verification_contributions': {name: {'groups': outline, 'source': 'approved fixture'} for name, outline in outlines.items()},
             'rounds': [{'plan': first.name, 'status': 'superseded'}, {'plan': second.name, 'status': 'superseded'},
                        {'plan': current.name, 'status': 'active', 'role': 'draft', 'feedback': [], 'carried': [first.name, second.name]}],
             'commits': [{'plan': path.name, 'task': 'T001', 'group': identity, 'head': head, 'empty': False}
                         for path, identity, head in [(first, 'C002', fixture), (second, 'C001', assertion), (current, 'C003', final)]],
             'accepted': {'plan': current.name, 'head': final, 'tree': d.git(root, 'rev-parse', 'HEAD^{tree}'),
                          'approval': d.approval_seal(root, current, ''), 'prerequisites': '',
                          'guidance': {name: d.digest(d.read(root, '.lemurs/' + name)) for name in ('instructions.md', 'knowledge.md')}}}
    state['grouping'] = [{'title': 'Whole delivery', 'sources': ['C001', 'C002', 'C003']}]
    state['commits'].append(dict(state['commits'][1]))
    d.gh_json = lambda *args: {'state': 'OPEN', 'baseRefName': 'master'}
    d.store_delivery(root, parent, state)
    prepared = Path(d.prepare_history(root, current, 'draft'))
    assert [g['sources'] for g in d.preparation_specification(root, parent, current, state)['outline']] == [['C002'], ['C001'], ['C003']]
    assert d.git(prepared, 'rev-list', '--count', base + '..HEAD') == '3'
    candidate = Path(d.grouping_candidate(root, current))
    for sources in (['C001', 'C001', 'C003'], ['C001', 'C002'], ['C001', 'C002', 'C003', 'C004']):
        candidate.write_text(d.canonical([{'title': 'Invalid', 'sources': sources}]))
        rejected(lambda: d.apply_grouping(root, current), 'exactly once')
    candidate.write_text(d.canonical([{'title': 'Shared fixture and assertions', 'sources': ['C003', 'C001', 'C002']}]))
    d.apply_grouping(root, current)
    combined = Path(d.prepare_history(root, current, 'draft'))
    assert d.git(combined, 'rev-list', '--count', base + '..HEAD') == '1'
    assert d.git(combined, 'rev-parse', 'HEAD^') == base
    assert d.git(combined, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree']
    saved = d.delivery_state(root, parent)[1]
    assert d.preparation_specification(root, parent, parent, saved)['outline'] == state['grouping']
    context = d.preparation_context(root, current)
    assert f"{saved['start']}..{saved['preparation']['head']}" in context
    assert '"scope":"current"' in context and '"scope":"historical"' in context
    assert current.name in context

    saved['preparation']['complete'] = False
    d.store_delivery(root, parent, saved)
    candidate.write_text(d.canonical([{'title': 'Title only', 'sources': ['C001', 'C002', 'C003']}]))
    rejected(lambda: d.apply_grouping(root, current), 'group membership or order')
    saved['preparation']['complete'] = True
    saved['preparation'].pop('specification')
    d.store_delivery(root, parent, saved)
    rebuilt = Path(d.prepare_history(root, current, 'draft'))
    assert rebuilt != combined and combined.exists()
    assert all(Path(v['evidence']).exists() for v in saved['preparation']['verified'])
    saved = d.delivery_state(root, parent)[1]
    saved['verification_contributions'][current.name]['groups'][0]['verify'] = 'test -s finish'
    d.store_delivery(root, parent, saved)
    refreshed = Path(d.prepare_history(root, current, 'draft'))
    assert refreshed != rebuilt and rebuilt.exists()
    saved = d.delivery_state(root, parent)[1]
    saved['prs']['draft']['headRefOid'] = saved['preparation']['head']
    saved['preparation']['specification']['checks']['C003'] = ['obsolete']
    d.store_delivery(root, parent, saved)
    rejected(lambda: d.prepare_history(root, current, 'draft'), 'published or pending publication')
    saved['preparation'].pop('specification')
    saved['pending'] = {'operation': 'push'}
    d.store_delivery(root, parent, saved)
    assert Path(d.prepare_history(root, current, 'draft')) == refreshed
    rejected(lambda: d.apply_grouping(root, current), 'published or pending publication')
    rejected(lambda: d.grouping_candidate(root, current), 'published or pending publication')
    # Reviewed recovery carries all unpublished rounds once and is resumable.
    saved['prs']['draft']['headRefOid'] = base
    saved['pending'] = {'operation': 'compact'}
    d.store_delivery(root, parent, saved)
    issue = parent / 'issue.md'
    issue.write_text('Concrete defect requiring reviewed implementation')
    name = d.preparation_issue(root, current, str(issue), '3')
    recovered = d.delivery_state(root, parent)[1]
    assert recovered['rounds'][-2]['status'] == 'superseded'
    assert recovered['rounds'][-1]['carried'] == [first.name, second.name, current.name]
    assert recovered['rounds'][-1]['status'] == 'planning'
    assert d.feedback_begin(root, parent, {'id': 'retry'}, materialize=False) == name
    # A successful push can precede the local PR checkpoint, including in legacy records.
    remote = root / '.lemurs/published.git'
    subprocess.run(['git', 'init', '-q', '--bare', str(remote)], check=True)
    d.git(root, 'remote', 'add', 'origin', str(remote))
    d.git(root, 'push', 'origin', saved['preparation']['head'] + ':refs/heads/draft')
    saved.update(remote=str(remote), branches={'draft': 'draft'}, pending=None)
    d.store_delivery(root, parent, saved)
    assert Path(d.prepare_history(root, current, 'draft')) == refreshed
    rejected(lambda: d.grouping_candidate(root, current), 'published or pending publication')
    rejected(lambda: d.preparation_issue(root, current, str(issue), '3'), 'published or pending publication')
print('correction preparation ownership, grouping, ordering, and recovery checks passed')
