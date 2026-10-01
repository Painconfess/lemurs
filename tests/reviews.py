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
    for reviewer in d.REVIEWERS:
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
    for path in (source, planfile, root / '.lemurs/instructions.md', root / '.lemurs/knowledge.md'):
        before = path.read_bytes()
        path.write_bytes(before + b'changed')
        rejected(lambda: d.approval_check(root, plan, 'ready'))
        path.write_bytes(before)
    value = d.load(root, plan / 'approval.json')
    value['required'] = ['julien']
    d.save(root, plan / 'approval.json', value)
    rejected(lambda: d.approval_check(root, plan, 'ready'))
    d.approval_begin(root, plan, 'task', 'T001', 'ready')
    assert not d.approval_report(root, plan, 'julien')
    assert list((plan / 'history/approvals').glob('*.json'))
    value['format'] = 999
    d.save(root, plan / 'approval.json', value)
    before = (plan / 'approval.json').read_bytes()
    rejected(lambda: d.approval_begin(root, plan, 'task', 'T001', 'ready'))
    assert (plan / 'approval.json').read_bytes() == before
print('snapshot approval checks passed')
