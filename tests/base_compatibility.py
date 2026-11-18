"""Exact-base isolated verification, approvals, movement, integrity and recovery."""
from pathlib import Path
import subprocess
import sys
import tempfile
from unittest.mock import patch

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
    root = Path(temporary) / 'repo'
    root.mkdir()
    subprocess.run(['git', 'init', '-q', '-b', 'master', str(root)], check=True)
    for key, value in [('user.name', 'Test'), ('user.email', 'test@example.invalid'), ('commit.gpgsign', 'false')]:
        d.git(root, 'config', key, value)
    plan = root / '.lemurs/plans/feature'
    plan.mkdir(parents=True)
    (plan / 'plan.md').write_text('lemurs: 5\nstatus: completed\n## Goal\nKeep the feature working\n## Review Commits\n#### C001 Feature\n- Tasks: T001\n- Verify: true\n## Tasks\n### T001 [done] Feature\n- TDD: exception\n')
    (root / '.lemurs/instructions.md').write_text('Preserve scope.\n')
    (root / '.gitignore').write_text('/.lemurs/\n')
    (root / 'source').write_text('original\n')

    def commit(title):
        d.git(root, 'add', '-A')
        d.git(root, 'commit', '-qm', title)
        return d.git(root, 'rev-parse', 'HEAD')

    start = commit('baseline')
    d.git(root, 'switch', '-c', 'feature')
    (root / 'feature').write_text('accepted\n')
    feature = commit('feature')
    state = {'format': 1, 'checkout': str(root), 'start': start, 'base': 'master', 'prs': {},
             'accepted': {'head': feature, 'tree': d.git(root, 'rev-parse', 'HEAD^{tree}')},
             'rounds': [], 'stage': 'draft-preparation'}
    d.store_delivery(root, plan, state)
    # Network and code approval are independently covered by CLI delivery tests.
    d.delivery_base = lambda root, plan: d.git(root, 'rev-parse', 'master')
    d.assert_accepted = lambda root, state: d.require(d.git(root, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'accepted tree changed')
    assert d.compatibility_begin(root, plan, '3') == 'passed'
    d.compatibility_barrier(root, plan, feature)
    assert not d.delivery_state(root, plan)[1]['compatibility'].get('path')
    d.git(root, 'switch', 'master')
    (root / 'base').write_text('advanced\n')
    base = commit('base advance')
    d.git(root, 'switch', 'feature')
    original = d.checkout_identity(root)
    assert d.compatibility_begin(root, plan, '3') == 'selection'
    record = d.delivery_state(root, plan)[1]['compatibility']
    directory = Path(record['path'])
    assert (directory / 'base').read_text() == 'advanced\n'
    assert (directory / 'feature').read_text() == 'accepted\n'
    assert d.git(directory, 'rev-parse', 'HEAD^2') == base
    assert d.checkout_identity(root) == original
    rejected(lambda: d.compatibility_run(root, plan), 'require approval')
    rejected(lambda: d.compatibility_selection(root, plan), 'rationale required')
    d.save(root, record['candidate'], [{'commands': ['true']}])
    rejected(lambda: d.compatibility_selection(root, plan), 'invalid compatibility selection fields')

    # Planning evidence is scoped to this attempt; newer results supersede escalation.
    planner = Path(record['candidate']).parent / 'planning-test.md'
    planner.write_text('LEMURS_BASE_CHECKS: escalate\nLEMURS_DETAILS: Resolve runbook conflict.\n')
    rejected(lambda: d.compatibility_planning_result(root, plan, 'escalate', 'Conflict', '0', str(plan / 'foreign.md')),
             'does not belong')
    d.compatibility_planning_result(root, plan, 'escalate', 'Resolve runbook conflict.', '0', str(planner))
    current = d.delivery_state(root, plan)[1]
    context = d.compatibility_escalation_context(root, plan, current)
    assert 'Resolve runbook conflict.' in context and 'lemurs maurice feature' in context
    baseline = {'plan': plan.name, 'planning_escalation': context}
    assert context in d.revision_escalation_context(root, baseline)
    planner.write_text(planner.read_text() + 'tampered')
    rejected(lambda: d.compatibility_escalation_context(root, plan, current), 'planning evidence changed')
    planner.write_text('LEMURS_BASE_CHECKS: escalate\nLEMURS_DETAILS: Resolve runbook conflict.\n')
    (root / '.lemurs/instructions.md').write_text('Changed compatibility inputs.\n')
    assert not d.compatibility_escalation_context(root, plan, current)
    assert context in d.revision_escalation_context(root, baseline), 'frozen context lost on reopening'
    assert d.compatibility_begin(root, plan, '3') == 'selection'
    assert d.delivery_state(root, plan)[1]['compatibilities'][-1]['planning_result']['outcome'] == 'escalate'
    rejected(lambda: d.compatibility_planning_result(root, plan, 'proposed', 'Checks', '0', str(planner)),
             'does not belong')
    record = d.delivery_state(root, plan)[1]['compatibility']
    directory = Path(record['path'])
    planner = Path(record['candidate']).parent / 'planning-next.md'
    planner.write_text('New escalation')
    d.compatibility_planning_result(root, plan, 'escalate', 'New conflict', '0', str(planner))
    proposed = planner.with_name('planning-proposed.md')
    proposed.write_text('Proposed commands')
    d.compatibility_planning_result(root, plan, 'proposed', 'Checks', '0', str(proposed))
    assert not d.compatibility_escalation_context(root, plan, d.delivery_state(root, plan)[1])
    assert planner.exists(), 'superseded report deleted'

    def approve(commands, no_tests=''):
        current = d.delivery_state(root, plan)[1]
        current['compatibility']['status'] = 'selection'
        d.store_delivery(root, plan, current)
        record = current['compatibility']
        d.save(root, record['candidate'], {'commands': commands, 'rationale': 'Exercise changed interaction.', 'no_tests': no_tests})
        selection = d.compatibility_selection(root, plan)
        planner = plan / 'planner.md'
        planner.write_text('Maurice selected focused commands.')
        report = plan / 'julien.md'
        report.write_text('# Julien base-checks review\n- Plan: `feature`\n\n## Outcome\n\napprove\n\n## Feedback\n\nReviewed\n\n## Evidence\n\nInspected merge\n\n## User Decision\n\nnone\n')
        d.compatibility_approve(root, plan, selection, str(planner), str(report))
        return report

    for status in (0, 23):
        approve([f'exit {status}'])
        with patch.object(d.os, 'killpg', side_effect=PermissionError('injected cleanup denial')):
            if status:
                rejected(lambda: d.compatibility_run(root, plan), 'exit status 23')
            else:
                d.compatibility_run(root, plan)
        retained = d.delivery_state(root, plan)[1]['compatibility']
        assert retained['status'] == ('failed' if status else 'passed')
        assert retained['commands_run'][-1]['exit_status'] == status
        result = retained['results'][0]
        assert result['exit_status'] == status
        evidence = Path(result['evidence'])
        assert f'retained exit status {status}' in evidence.read_text()
        assert evidence.stat().st_mode & 0o777 == 0o444
        assert d.digest(evidence.read_bytes()) == result['hash']
        if status:
            assert retained['failure']['exit_status'] == status

    # Altering the candidate after review selection cannot seal stale approval.
    approve(['true'])
    current = d.delivery_state(root, plan)[1]
    current['compatibility']['status'] = 'selection'
    d.store_delivery(root, plan, current)
    selection = d.compatibility_selection(root, plan)
    d.save(root, record['candidate'], {'commands': ['false'], 'rationale': 'Changed command', 'no_tests': ''})
    rejected(lambda: d.compatibility_approve(root, plan, selection, str(plan / 'planner.md'), str(plan / 'julien.md')), 'changed during review')
    report = approve(['test "$(git show HEAD:base)" = advanced && test "$(git show HEAD:feature)" = accepted'])
    report.write_text(report.read_text() + '\nchanged')
    rejected(lambda: d.compatibility_run(root, plan), 'evidence changed')
    approve(['test "$(git show HEAD:base)" = advanced && test "$(git show HEAD:feature)" = accepted'])
    d.compatibility_run(root, plan)
    assert d.compatibility_begin(root, plan, '3') == 'passed'
    d.compatibility_barrier(root, plan, feature)
    records = list(d.cleanup_records(root, plan))
    receipt = d.cleanup_check(root, plan, directory, records)
    assert receipt['head'] == record['head'] and receipt['tree'] == record['merged_tree']
    (directory / 'feature').write_text('unexpected edit')
    rejected(lambda: d.cleanup_check(root, plan, directory, records), 'unexpected source changes')
    (directory / 'feature').write_text('accepted\n')
    assert d.checkout_identity(root) == original
    # Rewritten logical history is safe only when its merge yields the same tree.
    candidate = d.run(root, 'git', 'commit-tree', state['accepted']['tree'], '-p', start, input=b'logical history\n').decode().strip()
    d.compatibility_barrier(root, plan, candidate)
    rejected(lambda: d.compatibility_barrier(root, plan, start), 'verified merged tree')
    approve(['exit 23'])
    rejected(lambda: d.compatibility_run(root, plan), 'exit status 23')
    failed = d.delivery_state(root, plan)[1]['compatibility']
    assert failed['status'] == 'failed' and failed['failure']['exit_status'] == 23
    assert Path(failed['results'][0]['evidence']).exists()
    rejected(lambda: d.compatibility_barrier(root, plan, feature), 'verification required')
    # Corrected accepted work requires a new record and fresh commands/review.
    (root / 'feature').write_text('corrected\n')
    feature = commit('correction')
    current = d.delivery_state(root, plan)[1]
    current['accepted'] = {'head': feature, 'tree': d.git(root, 'rev-parse', 'HEAD^{tree}')}
    d.store_delivery(root, plan, current)
    assert d.compatibility_begin(root, plan, '3') == 'selection'
    assert d.delivery_state(root, plan)[1]['compatibilities'][-1] == failed
    approve(['test "$(git show HEAD:feature)" = corrected'])
    d.compatibility_run(root, plan)
    # Setup identity and guidance changes cannot reuse passing evidence.
    (root / '.lemurs/instructions.md').write_text('New guidance.\n')
    rejected(lambda: d.compatibility_barrier(root, plan, feature), 'inputs changed')
    assert d.compatibility_begin(root, plan, '3') == 'selection'
    rejected(lambda: approve([]), 'explicit justification')
    approve([], 'Only documentation changed; merge inspection covers the interaction.')
    d.compatibility_run(root, plan)
    # Cancellation retains evidence and restarts in a fresh checkout.
    approve(['true'])
    real_verify = d.verify_command
    def interrupt(*args, **kwargs):
        raise KeyboardInterrupt()
    d.verify_command = interrupt
    try:
        d.compatibility_run(root, plan)
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError('cancellation lost')
    d.verify_command = real_verify
    assert d.delivery_state(root, plan)[1]['compatibility']['failure']['exit_status'] == 130
    # A check cannot change HEAD even when the source tree stays identical.
    approve(['git -c commit.gpgsign=false commit --allow-empty -qm tamper'])
    rejected(lambda: d.compatibility_run(root, plan), 'changed HEAD')
    assert d.git(root, 'rev-parse', 'HEAD') == feature
    # Base movement during execution invalidates results before publication.
    current = d.delivery_state(root, plan)[1]
    current['compatibility']['status'] = 'running'
    d.store_delivery(root, plan, current)
    assert d.compatibility_begin(root, plan, '3') == 'selection'
    moved = d.run(root, 'git', 'commit-tree', d.git(root, 'rev-parse', 'master^{tree}'), '-p', base, input=b'base moved\n').decode().strip()
    approve([f'git update-ref refs/heads/master {moved} {base}'])
    rejected(lambda: d.compatibility_run(root, plan), 'changed during verification')
    assert d.compatibility_begin(root, plan, '3') == 'selection'
    approve(['true'])
    d.compatibility_run(root, plan)
    # Conflicts remain isolated, with logs, without moving the original plan pin.
    d.git(root, 'switch', 'master')
    (root / 'feature').write_text('incompatible\n')
    conflict_base = commit('conflicting base')
    d.git(root, 'switch', 'feature')
    assert d.compatibility_begin(root, plan, '10') == 'conflict'
    final = d.delivery_state(root, plan)[1]
    assert final['start'] == start and d.git(root, 'rev-parse', 'HEAD') == feature
    assert 'CONFLICT' in Path(final['compatibility']['merge_log']).read_text()
    assert d.git(Path(final['compatibility']['path']), 'diff', '--name-only', '--diff-filter=U')
    # A lost push response must recover the exact published head even after base drift.
    remote = root / '.lemurs/remote.git'
    subprocess.run(['git', 'init', '-q', '--bare', str(remote)], check=True)
    d.git(root, 'remote', 'add', 'origin', str(remote))
    final.update(remote=str(remote), branches={'draft': 'draft'},
                 preparation={'complete': True, 'head': feature, 'role': 'draft'})
    d.store_delivery(root, plan, final)
    rejected(lambda: d.compatibility_barrier(root, plan, feature), 'verification required')
    d.git(root, 'push', 'origin', feature + ':refs/heads/draft')
    before = (plan / 'delivery.json').read_bytes()
    assert d.compatibility_begin(root, plan, '10') == 'passed'
    d.compatibility_barrier(root, plan, feature)
    assert (plan / 'delivery.json').read_bytes() == before
    rejected(lambda: d.compatibility_barrier(root, plan, start), 'verification required')
    assert d.git(root, 'ls-remote', 'origin', 'refs/heads/draft').split()[0] == feature
print('isolated compatibility, approvals, correction invalidation, cancellation, integrity and base drift passed')
