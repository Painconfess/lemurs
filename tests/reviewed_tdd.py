"""Reviewed TDD contracts and dirty correction evidence; no provider judgment claim."""
import hashlib
from pathlib import Path
import re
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
    raise AssertionError('unsafe TDD operation accepted')


def task(number, kind, state='pending'):
    return f'''### {number} [{state}] Behavior
- TDD: {kind}
- Change: Observe behavior.
- Approach:
  - Verify behavior through the public interface.
- Done when: Assertion fails because behavior is missing.
- Verify: `python3 check.py`

'''


def document(tasks, mapping):
    return ('---\nlemurs: 5\nname: example\nstatus: active\n---\n\n'
            '## Review Commits\n\n#### C001 Behavior\n- Tasks: ' + mapping +
            '\n- Verify: python3 check.py\n\n## Tasks\n\n' + tasks)


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    subprocess.run(['git', 'init', '-q', str(root)], check=True)
    d.git(root, 'config', 'user.name', 'Test')
    d.git(root, 'config', 'user.email', 'test@example.invalid')
    plan = root / '.lemurs/plans/example'
    plan.mkdir(parents=True)
    for name in ('instructions.md', 'knowledge.md'):
        (root / '.lemurs' / name).write_text('guidance\n')
    (root / '.gitignore').write_text('/.lemurs/\n')
    (root / 'source.py').write_text('answer = 0\n')
    shared = root / 'widget.py'
    original_widget = ('class Widget:\n    declared = False\n\n'
                       '    def label(self):\n        return "widget"\n\n'
                       '    def value(self):\n        return 0\n')
    owner_widget = original_widget.replace('return 0', 'return 2')
    shared.write_text(original_widget)
    undone, partly_undone = root / 'undone_check.py', root / 'partly_undone_check.py'
    original_checks = ''.join(f'assert {number} == {number}\n' for number in range(20))
    for path in (undone, partly_undone):
        path.write_text(original_checks)
    d.git(root, 'add', '-A')
    d.git(root, 'commit', '-qm', 'base')
    base = d.git(root, 'rev-parse', 'HEAD')
    file = plan / 'plan.md'
    paired = task('T001', 'tests') + task('T002', 'implementation T001')
    file.write_text(document(paired, 'T001 T002'))
    assert d.tdd_tasks(root, file)['T002']['owner'] == 'T002'
    for invalid in (paired.replace('implementation T001', 'implementation T099'),
                    task('T001', 'tests'),
                    task('T002', 'implementation T001') + task('T001', 'tests'),
                    paired.replace('- TDD: tests\n', ''),
                    paired + task('T003', 'correction T001')):
        file.write_text(document(invalid, ' '.join(re.findall(r'^### (T\d+)', invalid, re.M))))
        rejected(lambda: d.tdd_tasks(root, file))
    # A combined task writes its tests and implementation together and stands alone, like an exception.
    file.write_text(document(task('T001', 'combined') + task('T002', 'exception'), 'T001 T002'))
    assert d.tdd_tasks(root, file)['T001']['kind'] == 'combined'
    for invalid in (task('T001', 'combined T002') + task('T002', 'exception'),
                    task('T001', 'tests') + task('T002', 'implementation T001') + task('T003', 'correction T002').replace('correction T002', 'combined T002')):
        file.write_text(document(invalid, ' '.join(re.findall(r'^### (T\d+)', invalid, re.M))))
        rejected(lambda: d.tdd_tasks(root, file))
    file.write_text(document(paired, 'T001 T002'))
    d.tdd_enter(root, plan, 'T001')
    rejected(lambda: d.tdd_enter(root, plan, 'T002'))
    def approve(task):
        snapshot = d.approval_begin(root, plan, 'task', task, '')
        for reviewer in d.REVIEWERS:
            report = plan / f'{task}-{reviewer}.md'
            report.write_text(f'# {reviewer.title()} task review\n- Plan: `example`\n- Target: `{task}`\n\n'
                              '## Outcome\n\napprove\n\n## Feedback\n\nVerified\n\n'
                              '## Evidence\n\nReviewed red verification: python3 -B check.py; assertion failed as intended\n\n'
                              '## User Decision\n\nnone\n')
            d.approval_record(root, plan, reviewer, str(report), snapshot, '')
        return d.approval_seal(root, plan, '')

    # The reviewed red checkpoint precedes production work.
    (root / 'check.py').write_text('from source import answer\nassert answer == 1\n')
    retained_check = root / 'retained_check.py'
    retained_check.write_text(original_checks)
    binary = b'\x00' + hashlib.shake_256(b'large TDD evidence').digest(d.LIMIT)
    (root / 'old-test.bin').write_bytes(binary)
    d.tdd_review(root, plan, 'T001')
    first = d.tdd_state(root, plan)['tasks']['T001']
    assert Path(first['patch']['path']).stat().st_size > d.LIMIT
    assert (Path(first['red']['path']) / 'old-test.bin').read_bytes() == binary
    d.tdd_review(root, plan, 'T001')
    assert d.tdd_state(root, plan)['tasks']['T001'] == first
    # Reviewer sandboxes make Git metadata read-only; checking retained evidence must not write there.
    red_index = Path(first['red']['path'])
    d.git(red_index, 'rm', '-q', '--cached', 'source.py')
    d.git(red_index, 'add', 'source.py')  # Same content without a cached tree.
    metadata = [root / '.git', *(p for p in (root / '.git').rglob('*') if p.is_dir())]
    for path in metadata:
        path.chmod(0o555)
    try:
        assert 'T001' in d.tdd_evidence(root, plan)
    finally:
        for path in metadata:
            path.chmod(0o755)
    approval = approve('T001')
    d.git(root, 'add', '-A')
    d.git(root, 'commit', '-qm', 'Reviewed red tests')
    tests_head = d.git(root, 'rev-parse', 'HEAD')
    d.tdd_complete(root, plan, 'T001', approval, tests_head)
    file.write_text(document(task('T001', 'tests', 'done') + task('T002', 'implementation T001'), 'T001 T002'))
    d.tdd_enter(root, plan, 'T002')
    (root / 'source.py').write_text('answer = 2\n')
    shared.write_text(owner_widget)
    for path in (undone, partly_undone):
        path.write_text(original_checks + 'assert "dropped"\n')
    (root / 'dropped_check.py').write_text('assert "dropped"\n')
    retained_check.write_text(original_checks + 'assert "retained owner test"\n')
    before_revision = file.read_text()
    file.write_text(document(task('T001', 'tests', 'done') + task('T003', 'correction T002') + task('T002', 'implementation T001'), 'T001 T003 T002'))
    (root / 'check.py').write_text('from source import answer\nassert answer == 99  # dirty implementation expectation\n')
    d.tdd_enter(root, plan, 'T003')
    d.git(root, 'add', 'source.py', 'widget.py')  # Preserve an already-staged production delta too.
    index = (root / '.git/index').read_bytes()
    refs = d.git(root, 'show-ref')
    (root / 'check.py').write_text('from source import answer\nassert answer == 2\n')
    (root / 'old-test.bin').unlink()
    (root / 'new-test.bin').write_bytes(binary[::-1])
    unusual = ':(glob)* test\nfile.bin'
    (root / unusual).write_bytes(b'\x00new binary test')
    (root / 'check.py').chmod(0o755)
    shared.write_text(owner_widget.replace('declared = False', 'declared = True'))
    # Removing the owner's uncommitted checks is already satisfied at the red baseline.
    corrected_checks = original_checks.replace('0 == 0', '0 == 0, "corrected"', 1)
    undone.write_text(original_checks)
    partly_undone.write_text(corrected_checks)
    (root / 'dropped_check.py').unlink()
    # The correction edits an approved test file whose other retained hunks stay with the owner.
    retained_check.write_text(corrected_checks + 'assert "retained owner test"\n')
    # Resume a saved pre-fix guard failure with the original entry and retry count.
    assert d.tdd_budget(root, plan, 'T002', 'charge', '5') == 1
    saved = d.tdd_state(root, plan)
    entry = saved['tasks']['T003']
    entry['patch'] = d.tdd_blob(root, plan, d.tdd_patch(root, entry['entry_tree'], d.source_tree(root)))
    entry['red_error'] = 'correction would incorporate retained production changes'
    d.save(root, plan / 'tdd.json', saved)
    d.tdd_review(root, plan, 'T003')
    state = d.tdd_state(root, plan)
    correction = state['tasks']['T003']
    d.tdd_review(root, plan, 'T003')
    assert d.tdd_state(root, plan) == state
    assert 'red_error' not in correction, correction['red_error']
    assert state['budgets'] == saved['budgets']
    assert correction['entry'] == entry['entry'] and correction['entry_tree'] == entry['entry_tree']
    # Reviewers diff the dirty checkout against HEAD; the context must separate the owner's retained work.
    context = d.tdd_context(root, plan, 'T003')
    assert 'Correction scope: ' in context, context
    scope = context.split('Correction scope: ', 1)[1]
    assert correction['entry']['path'] in scope and correction['patch']['path'] in scope, context
    assert "T002's retained unfinished implementation" in scope, context
    red = Path(correction['red']['path'])
    red_widget = original_widget.replace('declared = False', 'declared = True')
    assert (red / 'widget.py').read_text() == red_widget
    assert (red / 'undone_check.py').read_text() == original_checks
    assert (red / 'partly_undone_check.py').read_text() == corrected_checks
    assert not (red / 'dropped_check.py').exists()
    assert (red / 'retained_check.py').read_text() == corrected_checks
    assert shared.read_text() == owner_widget.replace('declared = False', 'declared = True')
    assert (red / 'check.py').read_text() == 'from source import answer\nassert answer == 2\n'
    assert (red / unusual).read_bytes() == b'\x00new binary test'
    assert (red / 'source.py').read_text() == 'answer = 0\n'
    assert (root / 'source.py').read_text() == 'answer = 2\n'
    assert (red / 'new-test.bin').read_bytes() == binary[::-1]
    assert not (red / 'old-test.bin').exists()
    assert (red / 'check.py').stat().st_mode & 0o111
    checked = subprocess.run(['python3', '-B', 'check.py'], cwd=red, capture_output=True)
    assert checked.returncode == 1 and b'AssertionError' in checked.stderr
    assert (root / '.git/index').read_bytes() == index
    assert d.git(root, 'show-ref') == refs
    assert d.git(root, 'rev-parse', 'HEAD') == tests_head
    patch = Path(correction['patch']['path'])
    content = patch.read_bytes()
    assert len(content) > d.LIMIT
    assert d.tdd_blob(root, plan, content) == correction['patch']
    rejected(lambda: d.atomic(root, patch, content + b'conflict', immutable=True, limit=None))
    assert patch.read_bytes() == content
    assert b'answer = 2' not in content.split(b'diff --git a/check.py')[0]
    patch.chmod(0o644)
    patch.write_bytes(content + b'tampered')
    rejected(lambda: d.tdd_evidence(root, plan))
    rejected(lambda: d.tdd_blob(root, plan, content))
    patch.write_bytes(content)
    (red / 'source.py').write_text('answer = 2\n')
    rejected(lambda: d.tdd_evidence(root, plan))
    rejected(lambda: d.tdd_review(root, plan, 'T003'))
    (red / 'source.py').write_text('answer = 0\n')
    approval = approve('T003')
    d.tdd_complete(root, plan, 'T003', approval)
    d.tdd_complete(root, plan, 'T003', approval)  # Interrupted completion is idempotent.
    assert d.git(root, 'rev-parse', 'HEAD') == tests_head
    assert (root / '.git/index').read_bytes() == index
    file.write_text(file.read_text().replace('T003 [pending]', 'T003 [done]'))
    original = plan / 'original.md'
    original.write_text(file.read_text())
    file.write_text(file.read_text().replace('implementation T001', 'exception'))
    rejected(lambda: d.tdd_revision(root, original, file))
    file.write_text(original.read_text())
    assert d.tdd_budget(root, plan, 'T003', 'get', '5') == 1
    assert d.tdd_budget(root, plan, 'T003', 'charge', '5') == 2
    assert d.tdd_budget(root, plan, 'T002', 'get', '10') == 2
    # Repeated corrections retain their own entry delta and share ownership.
    file.write_text(file.read_text().replace('T003 T002', 'T003 T004 T002').replace('### T002', task('T004', 'correction T002') + '### T002'))
    (root / 'check.py').write_text('from source import answer\nassert answer == 99\n')
    d.tdd_enter(root, plan, 'T004')
    (root / 'check.py').write_text('from source import answer\nassert answer == 2, "expected two"\n')
    d.tdd_review(root, plan, 'T004')
    retained = d.tdd_state(root, plan)
    assert Path(retained['tasks']['T004']['entry']['path']).stat().st_size > d.LIMIT
    replay = Path(retained['tasks']['T004']['red']['path'])
    assert (replay / 'widget.py').read_text() == red_widget
    assert (replay / 'new-test.bin').read_bytes() == binary[::-1]
    assert not (replay / 'old-test.bin').exists()
    # Resume the old size-limit failure with its patch, approvals and retries intact.
    retained['tasks']['T004'].pop('red')
    retained['tasks']['T004']['red_error'] = 'source exceeds 4194304 bytes'
    d.save(root, plan / 'tdd.json', retained)
    plan_before = file.read_bytes()
    stale_snapshot = d.approval_begin(root, plan, 'task', 'T004', '')
    d.tdd_review(root, plan, 'T004')
    assert d.approval_begin(root, plan, 'task', 'T004', '') != stale_snapshot
    assert d.load(root, plan / 'approval.json')['reports'] == {}
    recovered = d.tdd_state(root, plan)
    assert 'red_error' not in recovered['tasks']['T004']
    assert recovered['tasks']['T004'].get('red')
    recovered['tasks']['T004'].pop('red')
    retained['tasks']['T004'].pop('red_error')
    assert recovered == retained and file.read_bytes() == plan_before
    assert (root / '.git/index').read_bytes() == index
    assert (root / 'source.py').read_text() == 'answer = 2\n'
    (root / 'source.py').write_text('answer = 3\n')
    d.tdd_review(root, plan, 'T004')
    failed = d.tdd_state(root, plan)['tasks']['T004']
    assert failed.get('red_error') and not failed.get('red')
    assert 'source.py' in failed['red_error']
    assert b'+answer = 3' in Path(failed['patch']['path']).read_bytes()
    assert (root / 'source.py').read_text() == 'answer = 3\n'
    (root / 'source.py').write_text('answer = 2\n')
    d.tdd_review(root, plan, 'T004')
    approval = approve('T004')
    d.tdd_complete(root, plan, 'T004', approval)
    file.write_text(file.read_text().replace('T004 [pending]', 'T004 [done]'))
    d.tdd_enter(root, plan, 'T002')
    approval = approve('T002')
    d.git(root, 'add', '-A')
    d.git(root, 'commit', '-qm', 'Implement with reviewed corrections')
    head = d.git(root, 'rev-parse', 'HEAD')
    d.tdd_complete(root, plan, 'T002', approval, head)
    state = d.tdd_state(root, plan)
    assert state['tasks']['T002']['corrections'] == ['T003', 'T004']
    assert all(state['tasks'][key]['covered_by'] == head for key in ('T003', 'T004'))
    assert d.git(root, 'rev-list', '--count', f'{tests_head}..{head}') == '1'
    def session(operation):
        subprocess.run([sys.executable, '-B', str(Path(d.__file__)), str(root), 'tdd-session', 'example', 'T003', operation], check=True)
    session('begin')
    session('retry')  # Failure retained, crash before the ordinary retry charge.
    session('recover')
    assert d.tdd_budget(root, plan, 'T002', 'get', '5') == 3
    session('recover')
    assert d.tdd_budget(root, plan, 'T003', 'get', '10') == 3
    session('begin')
    session('finish')
    session('recover')
    assert d.tdd_budget(root, plan, 'T002', 'get', '5') == 3
    session('begin-mort')  # Interrupted task session shares the same owner.
    session('recover')
    assert d.tdd_budget(root, plan, 'T002', 'get', '5') == 4
    session('begin')
    session('retry')
    assert d.tdd_budget(root, plan, 'T002', 'charge', '5') == 5
    session('recover')
    assert d.tdd_budget(root, plan, 'T003', 'get', '10') == 5
    # Only patch callers opt out; metadata keeps its exact 4 MiB boundary.
    metadata = plan / 'metadata.json'
    for size in (d.LIMIT, d.LIMIT + 1):
        data = b'{}' + b' ' * (size - 2)
        metadata.write_bytes(data)
        record = {'path': str(metadata), 'hash': d.digest(data)}
        if size == d.LIMIT:
            assert d.tdd_read(root, record) == data
            d.atomic(root, metadata, data, immutable=True)
        else:
            rejected(lambda: d.tdd_read(root, record))
            rejected(lambda: d.atomic(root, metadata, data, immutable=True))
    link = plan / 'patch-link'
    link.symlink_to(patch)
    for unsafe in (link, plan / '..' / 'escape.patch', Path(temporary).parent / 'outside.patch', plan):
        record = {'path': str(unsafe), 'hash': d.digest(content)}
        rejected(lambda: d.tdd_read(root, record, limit=None))
        rejected(lambda: d.atomic(root, unsafe, content, immutable=True, limit=None))
    assert not list(plan.rglob('.publish-*'))
    # Immutable approvals pin the metadata as well as patch bytes.
    state['tasks']['T003']['start'] = base
    d.save(root, plan / 'tdd.json', state)
    rejected(lambda: d.tdd_evidence(root, plan))
print('reviewed TDD contracts, dirty corrections, evidence boundaries and recovery checks passed')
