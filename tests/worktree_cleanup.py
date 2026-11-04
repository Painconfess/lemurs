"""Real Git cleanup: preservation, receipts, evidence, retries, and merged gating."""
import os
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
    root = base / 'repo'
    root.mkdir()
    os.environ['XDG_STATE_HOME'] = str(base / 'state')
    d.git(root, 'init', '-q')
    d.git(root, 'config', 'user.name', 'Test')
    d.git(root, 'config', 'user.email', 'test@example.invalid')
    (root / '.gitignore').write_text('.lemurs/\nignored/\n')
    (root / 'source').write_text('original\n')
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'fixture')
    plan = root / '.lemurs/plans/example'
    plan.mkdir(parents=True)
    (plan / 'plan.md').write_text('lemurs: 5\nstatus: completed\n')
    state = dict(format=1, checkout=str(root), repository='test/repo', prs={'draft': {'number': 1}}, rounds=[])
    d.save(root, plan / 'delivery.json', state)
    original_gh = d.gh_json
    remote = dict(state='MERGED', mergedAt='2026-01-01')
    d.gh_json = lambda *args: remote
    owner = str(os.getpid())
    for lock in ('.lemurs/.lock', '.lemurs/.knowledge.lock'):
        (root / lock).mkdir()
        (root / lock / 'pid').write_text(owner)

    def create(role='draft'):
        path = d.new_worktree(root, plan, role)
        d.git(root, 'worktree', 'add', '--detach', str(path), 'HEAD')
        return path

    def apply(deleting=False, force=False):
        d.cleanup_worktrees(root, plan.name, True, owner, deleting, force)

    path = create()
    (path / 'ignored').mkdir()
    (path / 'ignored/build').write_bytes(b'build' * 100)
    index = Path(d.git(path, 'rev-parse', '--path-format=absolute', '--git-path', 'index'))
    index_before = index.read_bytes()
    before = d.planning_tree(root, plan.name)
    d.cleanup_worktrees(root, plan.name)
    assert path.exists() and d.planning_tree(root, plan.name) == before
    assert not (root / '.lemurs/worktree-cleanups').exists()
    assert index.read_bytes() == index_before
    for status in ('OPEN', 'CLOSED'):
        remote['state'] = status
        apply()
        assert path.exists()
    remote['state'] = 'MERGED'
    def offline(*args):
        raise d.Invalid('GitHub unavailable')
    d.gh_json = offline
    apply()
    assert path.exists()
    d.gh_json = lambda *args: remote
    state['pending'] = {'operation': 'publish'}
    d.save(root, plan / 'delivery.json', state)
    apply()
    assert path.exists()
    state['pending'] = None
    state['rounds'] = [{'status': 'active', 'plan': 'correction'}]
    d.save(root, plan / 'delivery.json', state)
    apply()
    assert path.exists()
    state['rounds'] = []
    d.save(root, plan / 'delivery.json', state)
    (path / 'unexpected').write_text('keep')
    rejected(lambda: apply(True), 'deletion blocked')
    assert path.exists()
    (path / 'unexpected').unlink()
    d.git(root, 'worktree', 'lock', str(path))
    rejected(lambda: apply(True), 'deletion blocked')
    d.git(root, 'worktree', 'unlock', str(path))
    lock = root / '.lemurs/.locks/plans/other'
    lock.mkdir(parents=True)
    (lock / 'pid').write_text(owner)
    d.cleanup_idle(root, owner, 'example')  # Deleting session also owns its ancestor locks.
    (lock / 'pid').write_text(str(os.getppid()))
    rejected(lambda: d.cleanup_idle(root, owner, 'example'), 'another plan session')
    (lock / 'pid').write_text(owner)
    rejected(apply, 'another plan session')
    (lock / 'pid').unlink()
    lock.rmdir()
    apply()
    assert not path.exists()
    d.cleanup_removed(root, path)
    apply()

    # Staged test evidence survives cleanup, including archived records.
    (plan / 'plan.md').write_text('lemurs: 5\nstatus: completed\n## Review Commits\n#### C001 Tests\n- Tasks: T001 T002\n- Verify: true\n## Tasks\n'
        '### T001 [pending] Tests\n- TDD: tests\n### T002 [pending] Implement\n- TDD: implementation T001\n')
    for name in ('instructions.md', 'knowledge.md'):
        (root / '.lemurs' / name).write_text('guidance\n')
    d.tdd_enter(root, plan, 'T001')
    (root / 'test.txt').write_text('test\n')
    d.tdd_review(root, plan, 'T001')
    red = Path(d.tdd_state(root, plan)['tasks']['T001']['red']['path'])
    approval = d.approval_begin(root, plan, 'task', 'T001', '')
    for reviewer in d.REVIEWERS:
        report = plan / f'{reviewer}.md'
        report.write_text(f'# {reviewer.title()} task review\n- Plan: `example`\n- Target: `T001`\n\n'
                         '## Outcome\n\napprove\n\n## Feedback\n\nVerified\n\n'
                         '## Evidence\n\nReviewed red verification: failed as intended\n\n## User Decision\n\nnone\n')
        d.approval_record(root, plan, reviewer, str(report), approval, '')
    sealed = Path(d.approval_seal(root, plan, ''))
    sealed_bytes = sealed.read_bytes()
    (red / 'source').write_text('unexpected change\n')
    rejected(lambda: apply(True), 'deletion blocked')
    (red / 'source').write_text('original\n')
    apply()
    assert not red.exists() and sealed.read_bytes() == sealed_bytes
    d.tdd_evidence(root, plan)
    rejected(lambda: d.worktree_path(root, red, plan), 'missing linked worktree' if str(red) in d.worktree_registrations(root) else 'unregistered worktree')
    receipt = d.cleanup_receipt(root, red)
    data = receipt.read_bytes()
    receipt.unlink()
    rejected(lambda: d.tdd_evidence(root, plan), 'without cleanup receipt')
    receipt.write_bytes(data)
    archived = plan / 'executions/1'
    archived.mkdir(parents=True)
    (archived / 'tdd.json').write_bytes((plan / 'tdd.json').read_bytes())
    (plan / 'tdd.json').unlink()
    apply()

    # Failure after preflight keeps history and pending receipt; retry completes.
    pending = create()
    original_git = d.git
    def fail_remove(root, *args):
        if args[:2] == ('worktree', 'remove'):
            raise d.Invalid('injected removal failure')
        return original_git(root, *args)
    d.git = fail_remove
    rejected(lambda: apply(True), 'history retained')
    assert pending.exists() and (plan / 'plan.md').exists()
    d.git = original_git
    # Simulate interruption between successful Git removal and receipt completion.
    d.git(root, 'worktree', 'remove', str(pending))
    apply(True)
    d.cleanup_removed(root, pending)
    # Correction plans inherit the parent's selected PR; colleague takes precedence.
    child = root / '.lemurs/plans/correction'
    child.mkdir()
    (child / 'plan.md').write_text('lemurs: 5\nstatus: completed\n')
    d.save(root, child / 'delivery-link.json', {'format': 1, 'parent': plan.name})
    state['prs']['colleague'] = {'number': 2}
    d.save(root, plan / 'delivery.json', state)
    def colleague(*args):
        assert args[4] == '2', args
        return remote
    d.gh_json = colleague
    d.cleanup_delivery(root, child)
    state['rounds'] = [{'plan': child.name, 'status': 'active'}]
    d.save(root, plan / 'delivery.json', state)
    rejected(lambda: d.cleanup_worktrees(root, child.name, True, owner, True), 'deletion blocked')
    state['rounds'] = []
    d.save(root, plan / 'delivery.json', state)
    (child / 'plan.md').write_text('lemurs: 5\nstatus: active\n')
    path = create()
    rejected(lambda: apply(True), 'deletion blocked')
    assert path.exists()
    (child / 'plan.md').write_text('lemurs: 5\nstatus: completed\n')
    apply(True)
    # Submodules, metadata symlinks, and hidden index changes are never forced.
    path = create()
    d.git(path, 'update-index', '--add', '--cacheinfo', '160000,' + d.git(root, 'rev-parse', 'HEAD') + ',module')
    rejected(lambda: apply(True), 'deletion blocked')
    d.git(path, 'update-index', '--force-remove', 'module')
    metadata = (path / '.git').read_bytes()
    external = base / 'git-pointer'
    external.write_bytes(metadata)
    (path / '.git').unlink()
    (path / '.git').symlink_to(external)
    rejected(lambda: apply(True), 'deletion blocked')
    (path / '.git').unlink()
    (path / '.git').write_bytes(metadata)
    d.git(path, 'update-index', '--assume-unchanged', 'source')
    rejected(lambda: apply(True), 'deletion blocked')
    d.git(path, 'update-index', '--no-assume-unchanged', 'source')
    apply(True)
    # The deletion guard also protects plans without worktrees, in preview and apply.
    refs = d.git(root, 'show-ref')
    for status in ('OPEN', 'CLOSED', 'MERGED'):
        remote.update(state=status, mergedAt=None)
        for apply_now in (False, True):
            rejected(lambda: d.cleanup_worktrees(root, plan.name, apply_now, owner, True), 'deletion blocked')
        rejected(lambda: d.deletion_delivery(root, plan), '--force')
    remote.update(state='MERGED', mergedAt='2026-01-01')
    d.deletion_delivery(root, child)
    archive_delivery = archived / 'delivery.json'
    d.save(root, archive_delivery, dict(state, prs={'draft': {'number': 3}}))
    def archived_open(*args):
        assert args[2:4] == ('pr', 'view')
        return dict(state='OPEN', mergedAt=None) if args[4] == '3' else remote
    d.gh_json = archived_open
    rejected(lambda: d.deletion_delivery(root, plan), '#3')
    archive_delivery.unlink()
    d.save(root, archived / 'delivery-link.json', {'format': 1, 'parent': plan.name})
    remote['state'] = 'OPEN'
    rejected(lambda: d.deletion_delivery(root, archived), '#2')
    (archived / 'delivery-link.json').unlink()
    remote['state'] = 'MERGED'
    d.gh_json = offline
    rejected(lambda: d.deletion_delivery(root, plan), 'GitHub unavailable')
    d.deletion_delivery(root, plan, True)
    no_pr = root / '.lemurs/plans/no-pr'
    no_pr.mkdir()
    (no_pr / 'plan.md').write_text('lemurs: 5\nstatus: completed\n')
    d.deletion_delivery(root, no_pr)
    d.save(root, no_pr / 'delivery.json', dict(state, prs={}))
    d.deletion_delivery(root, no_pr)
    # Force cannot bypass dependencies, even without worktrees.
    (child / 'plan.md').write_text('lemurs: 5\nstatus: active\n')
    rejected(lambda: apply(True, True), 'deletion blocked')
    (child / 'plan.md').write_text('lemurs: 5\nstatus: completed\n')
    assert d.git(root, 'show-ref') == refs
    # Explicit abandonment does not need GitHub.
    path = create()
    d.gh_json = offline
    apply(True, True)
    assert not path.exists()
    # Foreign/unregistered storage entries block the whole deletion preflight.
    path = create()
    foreign = path.parent / ('draft-' + 'a' * 32)
    foreign.mkdir()
    rejected(lambda: apply(True, True), 'deletion blocked')
    assert path.exists()
    foreign.rmdir()
    # Detached commits must be reachable from a retained ref.
    (path / 'source').write_text('new commit\n')
    d.git(path, 'commit', '-am', 'unretained')
    rejected(lambda: apply(True, True), 'deletion blocked')
    d.git(root, 'branch', 'retained', d.git(path, 'rev-parse', 'HEAD'))
    apply(True, True)
    assert not path.exists()
    # Object-only planning fetches leave tracking refs stale until confirmed deletion.
    plan = no_pr
    upstream = base / 'origin.git'
    d.git(base, 'init', '--bare', '-q', str(upstream))
    d.git(root, 'remote', 'add', 'origin', str(upstream))
    initial = d.git(root, 'rev-parse', 'HEAD')
    d.git(root, 'push', 'origin', 'HEAD:refs/heads/main')
    writer = base / 'writer'
    d.git(base, 'clone', '-q', '--branch', 'main', str(upstream), str(writer))
    d.git(writer, 'config', 'user.name', 'Test')
    d.git(writer, 'config', 'user.email', 'test@example.invalid')

    def publish(text):
        (writer / 'source').write_text(text)
        d.git(writer, 'commit', '-am', text)
        d.git(writer, 'push', 'origin', 'HEAD:main')
        return d.git(writer, 'rev-parse', 'HEAD')

    def detached(head):
        path = create()
        d.git(path, 'checkout', '--detach', head)
        return path

    target = publish('remote target')
    advanced = publish('remote advanced')
    d.git(root, 'fetch', '--no-tags', '--refmap=', 'origin', advanced)
    assert d.git(root, 'rev-parse', 'origin/main') == initial
    paths = [detached(target), detached(advanced)]
    fetch_head = (root / '.git/FETCH_HEAD').read_bytes()
    # Hostile configured mappings and pruning must not affect other namespaces.
    d.git(root, 'config', '--add', 'remote.origin.fetch', '+refs/heads/*:refs/heads/imported/*')
    d.git(root, 'config', 'fetch.prune', 'true')
    d.git(root, 'config', 'fetch.pruneTags', 'true')
    d.git(root, 'tag', 'local-tag', initial)
    d.git(root, 'update-ref', 'refs/remotes/origin/deleted', initial)
    d.git(writer, 'tag', 'remote-tag')
    d.git(writer, 'push', 'origin', '--tags')
    protected = d.git(root, 'for-each-ref', 'refs/heads', 'refs/tags')
    fetches = []
    def track_git(directory, *args):
        if args[0] == 'fetch':
            d.cleanup_idle(root, owner, plan.name)
            fetches.append(args)
        return original_git(directory, *args)
    d.git = track_git
    rejected(lambda: d.cleanup_worktrees(root, plan.name, deleting=True), 'deletion blocked')
    d.cleanup_worktrees(root, plan.name)
    assert not fetches and all(p.exists() for p in paths)
    # Private confirmed preflight refreshes but does not remove or write receipts.
    d.cleanup_worktrees(root, plan.name, owner=owner, deleting=True, preflight=True)
    assert len(fetches) == 1 and all(p.exists() for p in paths)
    assert d.git(root, 'rev-parse', 'origin/main') == advanced
    assert d.git(root, 'for-each-ref', 'refs/heads', 'refs/tags') == protected
    assert d.git(root, 'rev-parse', 'origin/deleted') == initial
    assert (root / '.git/FETCH_HEAD').read_bytes() == fetch_head
    apply(True)
    assert len(fetches) == 1 and all(not p.exists() for p in paths)
    # An ancestor remains retained when origin advances beyond it.
    path = detached(target)
    apply(True)
    assert not path.exists() and len(fetches) == 1

    path = create()
    (path / 'source').write_text('unpublished')
    d.git(path, 'commit', '-am', 'unpublished')
    unpublished = d.git(path, 'rev-parse', 'HEAD')
    other = create()
    for origin_url in (str(base / 'offline.git'), str(upstream)):
        d.git(root, 'remote', 'set-url', 'origin', origin_url)
        before = d.planning_tree(root, plan.name)
        count = len(fetches)
        rejected(lambda: apply(True, True), 'deletion blocked')
        assert len(fetches) == count + 1
        assert path.exists() and other.exists() and d.planning_tree(root, plan.name) == before
    d.git(root, 'remote', 'remove', 'origin')
    rejected(lambda: apply(True, True), 'origin refresh failed')
    assert path.exists() and other.exists()
    d.git(root, 'branch', 'unpublished-retained', unpublished)
    apply(True, True)

    # A refresh can invalidate an earlier worktree's sole retaining tracking ref.
    d.git(root, 'remote', 'add', 'origin', str(upstream))
    paths = sorted([detached(unpublished), detached(target)])
    d.git(paths[0], 'checkout', '--detach', unpublished)
    d.git(paths[1], 'checkout', '--detach', target)
    d.git(root, 'branch', '-D', 'unpublished-retained')
    d.git(root, 'update-ref', 'refs/remotes/origin/main', unpublished)
    count = len(fetches)
    rejected(lambda: apply(True, True), 'deletion blocked')
    assert len(fetches) == count + 1 and all(p.exists() for p in paths)
    d.git = original_git
    d.gh_json = original_gh
print('worktree cleanup checks passed')
