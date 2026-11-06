"""External storage, historical migration resolution, and repository traversal isolation."""
import os
import subprocess
from pathlib import Path
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d


def rejected(call, text):
    try:
        call()
    except d.Invalid as error:
        assert text in str(error), error
    else:
        raise AssertionError('unsafe operation accepted')


with tempfile.TemporaryDirectory() as temporary:
    base = Path(temporary).resolve()
    root = base / 'project'
    root.mkdir()
    os.environ['XDG_STATE_HOME'] = str(base / 'state')
    d.git(root, 'init', '-q')
    d.git(root, 'config', 'user.name', 'Test')
    d.git(root, 'config', 'user.email', 'test@example.invalid')
    (root / '.gitignore').write_text('.lemurs/\nignored\n')
    (root / 'Fixture.java').write_text('original\n')
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'fixture')
    plan = root / '.lemurs/plans/example'
    plan.mkdir(parents=True)
    # Create actual legacy TDD evidence, including an immutable approval.
    (plan / 'plan.md').write_text('lemurs: 5\n## Review Commits\n#### C001 Tests\n- Tasks: T001 T002\n- Verify: true\n## Tasks\n'
        '### T001 [pending] Tests\n- TDD: tests\n### T002 [pending] Implement\n- TDD: implementation T001\n')
    original_new = d.new_worktree
    d.new_worktree = lambda root, plan, role: root / d.LEGACY / plan.name / f'{role}-{d.uuid.uuid4().hex}'
    d.tdd_enter(root, plan, 'T001')
    (root / 'check.txt').write_text('test')
    # Setup now validates the shared resolver, so omit setup only for the legacy fixture.
    original_setup = d.worktree_setup
    d.worktree_setup = lambda *args: None
    d.tdd_review(root, plan, 'T001')
    d.worktree_setup = original_setup
    d.new_worktree = original_new
    red = Path(d.tdd_state(root, plan)['tasks']['T001']['red']['path'])
    for name in ('instructions.md', 'knowledge.md'):
        (root / '.lemurs' / name).write_text('guidance\n')
    original_path = d.worktree_path
    d.worktree_path = lambda root, path, *args, **kwargs: Path(path)
    snapshot = d.approval_begin(root, plan, 'task', 'T001', '')
    for reviewer in d.REVIEWERS:
        report = plan / f'{reviewer}.md'
        report.write_text(f'# {reviewer.title()} task review\n- Plan: `example`\n- Target: `T001`\n\n'
                          '## Outcome\n\napprove\n\n## Feedback\n\nVerified\n\n'
                          '## Evidence\n\nReviewed red verification: check failed as intended\n\n'
                          '## User Decision\n\nnone\n')
        d.approval_record(root, plan, reviewer, str(report), snapshot, '')
    approval_path = d.approval_seal(root, plan, '')
    approval = {'path': approval_path, 'hash': d.digest(d.read(root, approval_path))}
    d.worktree_path = original_path
    sealed = Path(approval_path).read_bytes()
    record = d.tdd_state(root, plan)['tasks']['T001']
    record['approval'] = approval
    d.tdd_approved(root, record)
    legacy = root / d.LEGACY / plan.name / ('draft-' + 'a' * 32)
    d.git(root, 'worktree', 'add', '--detach', str(legacy), 'HEAD')
    clean_legacy = legacy.parent / ('colleague-' + 'b' * 32)
    d.git(root, 'worktree', 'add', '--detach', str(clean_legacy), 'HEAD')
    (legacy / 'Fixture.java').write_text('staged\n')
    d.git(legacy, 'add', 'Fixture.java')
    (legacy / 'Fixture.java').write_text('unstaged\n')
    (legacy / 'untracked').write_bytes(b'keep\x00this')
    (legacy / 'ignored').write_text('keep ignored')
    before = (d.run(legacy, 'git', 'diff', '--cached', '--binary'), d.run(legacy, 'git', 'diff', '--binary'))
    rejected(lambda: d.worktrees_ready(root), 'earlier supporting Lemurs release')
    rejected(lambda: d.worktree_path(root, legacy), 'earlier supporting Lemurs release')
    assert not (root / d.STORAGE).exists(), 'readiness check wrote storage pin'
    # Retained migration metadata and Git registrations from a supporting release.
    storage = d.worktree_storage(root, pin=True)
    storage['pending'] = [str(legacy.relative_to(root / d.LEGACY))]
    d.save(root, d.STORAGE, storage)
    rejected(lambda: d.worktrees_ready(root), 'incomplete migration')
    for old in (red, legacy, clean_legacy):
        relative = str(old.relative_to(root / d.LEGACY))
        storage['migrations'][relative] = d.worktree_owner(root, old)
        destination = Path(storage['path']) / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        d.git(root, 'worktree', 'move', str(old), str(destination))
    storage['pending'] = []
    d.save(root, d.STORAGE, storage)
    legacy.parent.rmdir()
    (root / d.LEGACY).rmdir()
    pinned = storage['path']
    os.environ['XDG_STATE_HOME'] = str(base / 'changed-state')
    assert d.worktree_storage(root)['path'] == pinned
    d.worktrees_ready(root)
    migrated = d.worktree_path(root, legacy, plan)
    assert before == (d.run(migrated, 'git', 'diff', '--cached', '--binary'), d.run(migrated, 'git', 'diff', '--binary'))
    assert (migrated / 'untracked').read_bytes() == b'keep\x00this'
    assert (migrated / 'ignored').read_text() == 'keep ignored'
    d.git(root, 'worktree', 'remove', str(d.worktree_path(root, clean_legacy)))
    d.tdd_evidence(root, plan)
    assert d.tdd_read(root, approval) == sealed
    assert d.approval_check(root, plan, '') == snapshot
    d.tdd_approved(root, record)
    assert d.tdd_state(root, plan)['tasks']['T001']['red']['path'] == str(red)
    external_red = d.worktree_path(root, red, plan)
    fresh = d.new_worktree(root, plan, 'colleague')
    d.git(root, 'worktree', 'add', '--detach', str(fresh), 'HEAD')
    # Reproduce the incident's recursive fixture edit; only the active checkout is reachable.
    for fixture in root.rglob('*.java'):
        fixture.write_text('bulk edit\n')
    assert (root / 'Fixture.java').read_text() == 'bulk edit\n'
    assert (external_red / 'Fixture.java').read_text() == 'original\n'
    assert (fresh / 'Fixture.java').read_text() == 'original\n'
    assert (migrated / 'Fixture.java').read_text() == 'unstaged\n'
    # Foreign Git registrations, symlinks, and paths outside this checkout's store fail closed.
    rejected(lambda: d.worktree_path(root, base / 'other'), 'invalid retained')
    link = d.new_worktree(root, plan, 'red')
    link.symlink_to(external_red, target_is_directory=True)
    rejected(lambda: d.worktree_path(root, link), 'symbolic')
    link.unlink()
    wrong = base / 'foreign'
    wrong.mkdir()
    d.git(wrong, 'init', '-q')
    (migrated / '.git').write_text('gitdir: ' + str(wrong / '.git') + '\n')
    rejected(lambda: d.worktree_path(root, legacy), 'another repository')
    d.git(root, 'worktree', 'repair', str(migrated))
    # Cleanup resolves legacy evidence without rewriting sealed approvals.
    (plan / 'plan.md').write_text('status: completed\n' + (plan / 'plan.md').read_text())
    d.save(root, plan / 'delivery.json', {'format': 1, 'checkout': str(root),
           'repository': 'test/repo', 'prs': {'draft': {'number': 1}}, 'rounds': []})
    d.gh_json = lambda *args: {'state': 'MERGED', 'mergedAt': '2026-01-01'}
    for lock in ('.lemurs/.lock', '.lemurs/.knowledge.lock'):
        (root / lock).mkdir()
        (root / lock / 'pid').write_text(str(os.getpid()))
    d.cleanup_worktrees(root, plan.name, True, str(os.getpid()))
    assert not external_red.exists() and migrated.exists()
    d.tdd_evidence(root, plan)
    assert Path(approval_path).read_bytes() == sealed
    # A fresh checkout must reject XDG storage beneath any Git checkout.
    (root / d.STORAGE).unlink()
    os.environ['XDG_STATE_HOME'] = str(wrong / 'state')
    rejected(lambda: d.worktree_storage(root), 'inside a Git checkout')
print('external worktree migration, ownership, sealed evidence and bulk edit isolation passed')
