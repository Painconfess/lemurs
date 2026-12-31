"""Snapshot approval persistence, invalidation, and evidence integrity."""
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d


def rejected(call):
    try:
        call()
    except d.Invalid:
        return
    raise AssertionError('unsafe approval accepted')


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    subprocess.run(['git', 'init', '-q', str(root)], check=True)
    (root / '.gitignore').write_text('/.lemurs/\n')
    plan = root / '.lemurs/plans/example'
    plan.mkdir(parents=True)
    source = root / 'source.bin'
    source.write_bytes(b'\x00\xffbinary')
    for name in ('instructions.md', 'knowledge.md'):
        (root / '.lemurs' / name).write_text('agreed guidance\n')
    planfile = plan / 'plan.md'
    planfile.write_text('lemurs: 5\nstatus: active\nupdated: now\n## Review Commits\n#### C001 Feature\n- Tasks: T001\n- Verify: test -f .gitignore\n## Tasks\n### T001 [review] Feature\n- TDD: exception\n- Verify: exact check\n')
    def commit():
        subprocess.run(['git', '-C', str(root), 'add', '-A'], check=True)
        subprocess.run(['git', '-C', str(root), '-c', 'user.name=Test', '-c',
                        'user.email=test@example.invalid', 'commit', '-qm', 'snapshot'], check=True)
    commit()
    source.rename(root / 'renamed.bin')
    before_commit = d.snapshot(root, plan, 'ready')
    commit()
    assert d.snapshot(root, plan, 'ready') == before_commit
    source = root / 'renamed.bin'
    snapshot = d.approval_begin(root, plan, 'task', 'T001', 'ready')
    knowledge = root / '.lemurs/knowledge.md'
    context = d.load(root, plan / 'approval.json')['knowledge']
    for reviewer in d.REVIEWERS:
        knowledge.write_text('published during ' + reviewer)
        report = plan / f'{reviewer}.md'
        report.write_text(f'# {reviewer.title()} task review\n- Plan: `example`\n- Target: `T001`\n\n'
                          '## Outcome\n\napprove\n\n## Feedback\n\nLooks correct\n\n'
                          '## Evidence\n\nFocused check\n\n## User Decision\n\nnone\n')
        d.approval_record(root, plan, reviewer, str(report), snapshot, 'ready')
        if reviewer == 'julien':
            rejected(lambda: d.approval_check(root, plan, 'ready'))
            # Reopening the record simulates an interrupted controller between reviewers.
            assert d.approval_begin(root, plan, 'task', 'T001', 'ready') == snapshot
            assert d.approval_report(root, plan, reviewer) == str(report)
    assert d.approval_check(root, plan, 'ready') == snapshot
    sealed = d.approval_seal(root, plan, 'ready')
    aggregate = f'- Plan: `example`\n- Approval set: `{sealed}`\n- Reviewed snapshot: `{snapshot}`\n'
    assert len(d.validate_set_report(root, aggregate, 'T001')) == 3
    rejected(lambda: d.validate_set_report(root, aggregate, 'T002'))
    # Completion metadata is not a new requirement; source/guidance/prerequisites are.
    planfile.write_text(planfile.read_text().replace('[review]', '[done]').replace('updated: now', 'updated: later'))
    assert d.approval_check(root, plan, 'ready') == snapshot
    rejected(lambda: d.approval_check(root, plan, 'different prerequisite'))
    for path in (source, planfile, root / '.lemurs/instructions.md', Path(context['path'])):
        before = path.read_bytes()
        mode = path.stat().st_mode & 0o777
        path.chmod(0o600)
        path.write_bytes(before + b'changed')
        path.chmod(mode)
        rejected(lambda: d.approval_check(root, plan, 'ready'))
        path.chmod(0o600)
        path.write_bytes(before)
        path.chmod(mode)
    value = d.load(root, plan / 'approval.json')
    value['required'] = ['julien']
    d.save(root, plan / 'approval.json', value)
    rejected(lambda: d.approval_check(root, plan, 'ready'))
    # clover_reviews=final leaves a task to Julien alone; final approval still needs both.
    config = root / '.lemurs/config'
    config_before = config.read_text() if config.exists() else ''
    config.write_text(config_before + 'clover_reviews=final\n')
    assert d.required_reviewers(root, 'task') == ['julien'] and d.required_reviewers(root, 'final') == d.REVIEWERS
    assert d.approval_check(root, plan, 'ready') == snapshot
    value['kind'] = 'final'
    d.save(root, plan / 'approval.json', value)
    rejected(lambda: d.approval_check(root, plan, 'ready'))
    value['kind'] = 'task'
    d.save(root, plan / 'approval.json', value)
    config.write_text(config_before)
    rejected(lambda: d.approval_check(root, plan, 'ready'))
    d.approval_begin(root, plan, 'task', 'T001', 'ready')
    assert not d.approval_report(root, plan, 'julien')
    assert list((plan / 'history/approvals').glob('*.json'))
    assert d.load(root, plan / 'approval.json')['knowledge']['hash'] == d.digest(knowledge.read_bytes())
    # Legacy unfinished records are adopted only while their original inputs match.
    d.approval_record(root, plan, 'julien', str(plan / 'julien.md'), d.load(root, plan / 'approval.json')['snapshot'], 'ready')
    value = d.load(root, plan / 'approval.json')
    value.pop('knowledge')
    d.save(root, plan / 'approval.json', value)
    assert d.approval_begin(root, plan, 'task', 'T001', 'ready') == value['snapshot']
    assert d.approval_report(root, plan, 'julien') == str(plan / 'julien.md')
    value = d.load(root, plan / 'approval.json')
    value.pop('knowledge')
    d.save(root, plan / 'approval.json', value)
    knowledge.write_text('new legacy context')
    assert d.approval_begin(root, plan, 'task', 'T001', 'ready') != value['snapshot']
    assert not d.load(root, plan / 'approval.json')['reports']
    # A resumed handoff must not expose a stale Julien report as current evidence.
    for changed in (source, root / '.lemurs/instructions.md', None):
        current = d.approval_begin(root, plan, 'task', 'T001', 'ready')
        d.approval_record(root, plan, 'julien', str(plan / 'julien.md'), current, 'ready')
        if changed:
            before = changed.read_bytes()
            changed.write_bytes(before + b'changed')
        evidence = 'changed prerequisite' if changed is None else 'ready'
        assert d.approval_begin(root, plan, 'task', 'T001', evidence) != current
        assert not d.approval_report(root, plan, 'julien')
        if changed:
            changed.write_bytes(before)
    # Final review survives publication before acceptance and repeated updates afterwards.
    final = d.approval_begin(root, plan, 'final', 'goal', '')
    for reviewer in d.REVIEWERS:
        report = plan / f'final-{reviewer}.md'
        report.write_text((plan / f'{reviewer}.md').read_text().replace('task review', 'final review').replace('`T001`', '`goal`'))
        d.approval_record(root, plan, reviewer, str(report), final, '')
    sealed = d.approval_seal(root, plan, '')
    sealed_bytes = Path(sealed).read_bytes()
    knowledge.write_text('published before acceptance')
    d.save(root, plan / 'delivery.json', {'format': 1, 'checkout': str(root)})
    d.accept_delivery(root, plan, sealed, '')
    state = d.load(root, plan / 'delivery.json')
    for number in range(3):
        knowledge.write_text(f'publication {number}')
        d.assert_accepted(root, state)
    assert Path(sealed).read_bytes() == sealed_bytes
    for path in (source, planfile, root / '.lemurs/instructions.md', plan / 'final-julien.md'):
        before = path.read_bytes()
        mode = path.stat().st_mode & 0o777
        path.chmod(0o600)
        path.write_bytes(before + b'changed')
        path.chmod(mode)
        rejected(lambda: d.assert_accepted(root, state))
        path.chmod(0o600)
        path.write_bytes(before)
        path.chmod(mode)
    # A pre-upgrade acceptance has only its historical hash, never rewritten evidence.
    legacy = d.load(root, sealed)
    legacy.pop('knowledge')
    legacy_path = plan / 'history/approvals/legacy.json'
    d.save(root, legacy_path, legacy)
    state['accepted']['approval'] = str(legacy_path)
    legacy_bytes = legacy_path.read_bytes()
    d.assert_accepted(root, state)
    assert legacy_path.read_bytes() == legacy_bytes
    state['accepted']['guidance']['knowledge.md'] = d.digest(knowledge.read_bytes())
    rejected(lambda: d.assert_accepted(root, state))
    value = d.load(root, plan / 'approval.json')
    context = Path(value['knowledge']['path'])
    context.chmod(0o644)
    rejected(lambda: d.approval_begin(root, plan, 'final', 'goal', ''))
    context.chmod(0o444)
    outside = dict(value, knowledge={'path': str(knowledge), 'hash': d.digest(knowledge.read_bytes())})
    rejected(lambda: d.approval_knowledge(root, plan, outside))
    value['format'] = 999
    d.save(root, plan / 'approval.json', value)
    before = (plan / 'approval.json').read_bytes()
    rejected(lambda: d.approval_begin(root, plan, 'task', 'T001', 'ready'))
    assert (plan / 'approval.json').read_bytes() == before
print('snapshot approval checks passed')
