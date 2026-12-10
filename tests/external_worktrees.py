"""External storage, lossless/resumable migration, and repository traversal isolation."""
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
    rejected(lambda: d.worktrees_ready(root), 'migrate-worktrees')
    binary = Path(__file__).resolve().parents[1] / 'bin/lemurs'
    preview = subprocess.run([str(binary), 'migrate-worktrees'], cwd=root, capture_output=True, text=True)
    assert preview.returncode == 0 and str(legacy) in preview.stdout, preview
    assert not (root / d.STORAGE).exists(), 'preview wrote storage pin'
    assert legacy.exists() and red.exists()
    destination = Path(d.worktree_storage(root)['path']) / legacy.relative_to(root / d.LEGACY)
    destination.mkdir(parents=True)
    rejected(lambda: d.migrate_worktrees(root), 'blocked')
    destination.rmdir()
    assert not (root / d.STORAGE).exists()
    d.git(root, 'worktree', 'lock', str(legacy))
    rejected(lambda: d.migrate_worktrees(root), 'blocked')
    d.git(root, 'worktree', 'unlock', str(legacy))
    d.git(legacy, 'update-index', '--add', '--cacheinfo', '160000,' + d.git(root, 'rev-parse', 'HEAD') + ',module')
    rejected(lambda: d.migrate_worktrees(root), 'blocked')
    d.git(legacy, 'update-index', '--force-remove', 'module')
    metadata = Path(d.worktree_owner(root, legacy)) / 'gitdir'
    backlink = metadata.read_bytes()
    metadata.write_text(str(root / 'wrong/.git'))
    rejected(lambda: d.migrate_worktrees(root), 'blocked')
    metadata.write_bytes(backlink)
    rogue = legacy.parent / 'unregistered'
    rogue.mkdir()
    rejected(lambda: d.migrate_worktrees(root), 'blocked')
    rogue.rmdir()
    for lock in ('.lemurs/.lock', '.lemurs/.knowledge.lock'):
        (root / lock).mkdir()
        (root / lock / 'pid').write_text(str(os.getpid()))
    planning = root / '.lemurs/.locks/plans/busy'
    planning.mkdir(parents=True)
    (planning / 'pid').write_text(str(os.getpid()))
    rejected(lambda: d.migrate_worktrees(root, True, str(os.getpid())), 'idle planning')
    (planning / 'pid').unlink()
    planning.rmdir()
    # Interrupt after Git has moved one checkout, before the controller records completion.
    original_git = d.git
    def interrupted(root, *args):
        result = original_git(root, *args)
        if args[:2] == ('worktree', 'move'):
            raise d.Invalid('simulated interruption')
        return result
    d.git = interrupted
    rejected(lambda: d.migrate_worktrees(root, True, str(os.getpid())), 'simulated interruption')
    d.git = original_git
    pinned = d.worktree_storage(root)['path']
    os.environ['XDG_STATE_HOME'] = str(base / 'changed-state')
    assert d.worktree_storage(root)['path'] == pinned
    rejected(lambda: d.worktrees_ready(root), 'incomplete migration')
    for lock in ('.lemurs/.lock', '.lemurs/.knowledge.lock'):
        (root / lock / 'pid').unlink()
        (root / lock).rmdir()
    applied = subprocess.run([str(binary), 'migrate-worktrees', '--yes'], cwd=root, capture_output=True, text=True)
    assert applied.returncode == 0, applied
    assert not (root / '.lemurs/.lock').exists()
    assert not (root / '.lemurs/.knowledge.lock').exists()
    d.worktrees_ready(root)
    migrated = d.worktree_path(root, legacy, plan)
    assert migrated == destination and not (root / d.LEGACY).exists()
    assert before == (d.run(migrated, 'git', 'diff', '--cached', '--binary'), d.run(migrated, 'git', 'diff', '--binary'))
    assert (migrated / 'untracked').read_bytes() == b'keep\x00this'
    assert (migrated / 'ignored').read_text() == 'keep ignored'
    # A later interrupted batch must not require previously cleaned-up worktrees.
    d.git(root, 'worktree', 'remove', str(d.worktree_path(root, clean_legacy)))
    late_legacy = legacy.parent / ('colleague-' + 'c' * 32)
    d.git(root, 'worktree', 'add', '--detach', str(late_legacy), 'HEAD')
    for lock in ('.lemurs/.lock', '.lemurs/.knowledge.lock'):
        (root / lock).mkdir()
        (root / lock / 'pid').write_text(str(os.getpid()))
    d.git = interrupted
    rejected(lambda: d.migrate_worktrees(root, True, str(os.getpid())), 'simulated interruption')
    d.git = original_git
    assert d.worktree_storage(root)['pending'] == [str(late_legacy.relative_to(root / d.LEGACY))]
    d.migrate_worktrees(root, True, str(os.getpid()))
    d.worktrees_ready(root)
    for lock in ('.lemurs/.lock', '.lemurs/.knowledge.lock'):
        (root / lock / 'pid').unlink()
        (root / lock).rmdir()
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
    original_git(root, 'worktree', 'repair', str(migrated))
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
