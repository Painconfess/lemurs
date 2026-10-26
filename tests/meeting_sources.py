"""Selected delivery snapshots survive unrelated checkout changes and overlapping readers."""
import copy
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d


def rejected(call, text):
    try:
        call()
    except d.Invalid as error:
        assert text in str(error), error
    else:
        raise AssertionError('accepted: ' + text)


with tempfile.TemporaryDirectory() as temporary:
    base = Path(temporary).resolve()
    root = base / 'repository'
    root.mkdir()
    os.environ['XDG_STATE_HOME'] = str(base / 'storage')
    subprocess.run(['git', 'init', '-q', '-b', 'xp', str(root)], check=True)
    d.git(root, 'config', 'user.name', 'Test')
    d.git(root, 'config', 'user.email', 'test@example.invalid')
    (root / '.gitignore').write_text('/.lemurs/\n/ignored-staged\n/ignored-cache\n/literal-secret\n')
    for name in ('source', 'deleted', 'binary', 'literal*'):
        (root / name).write_text('xp\n')
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'XP')
    head = d.git(root, 'rev-parse', 'HEAD')
    plan = root / '.lemurs/plans/xp'
    plan.mkdir(parents=True)
    (plan / 'plan.md').write_text('lemurs: 5\nXP contract\n')
    state = {'format': 1, 'checkout': str(root), 'start': head, 'started': True,
             'stage': 'implementation', 'branches': {'work': 'xp'}, 'commits': [], 'rounds': [], 'prs': {}}
    d.store_delivery(root, plan, state)
    d.work_checkpoint(root, plan, 'begin')
    (root / 'source').write_text('staged XP\n')
    (root / 'binary').write_bytes(b'\x00\xff\x01partial')
    d.git(root, 'add', 'source', 'binary')
    (root / 'ignored-staged').write_bytes(b'\x00staged ignored evidence')
    (root / 'ignored-cache').write_text('not source')
    (root / 'literal-secret').write_text('not source either')
    d.git(root, 'add', '-f', 'ignored-staged')
    (root / 'source').write_text('unstaged XP\n')
    (root / 'deleted').unlink()
    (root / 'untracked').write_text('retained XP\n')
    d.work_checkpoint(root, plan, 'finish')
    selected = d.selected_source(root, plan)
    # Move the caller to another delivery without losing the recorded reconstruction.
    d.git(root, 'stash', 'push', '-u')
    d.git(root, 'switch', '-c', 'cm')
    (root / 'source').write_text('CM\n')
    d.git(root, 'add', 'source')
    d.git(root, 'commit', '-qm', 'CM')
    other = root / '.lemurs/plans/cm'
    other.mkdir()
    (other / 'plan.md').write_text('lemurs: 5\nCM contract\n')
    cm = copy.deepcopy(state)
    cm.update(start=d.git(root, 'rev-parse', 'HEAD'), branches={'work': 'cm'})
    d.store_delivery(root, other, cm)
    d.work_checkpoint(root, other, 'begin')
    (root / 'source').write_text('dirty CM\n')
    d.git(root, 'add', 'source')
    (root / 'unrelated').write_text('unrelated\n')
    d.work_checkpoint(root, other, 'finish')
    before, index = d.revision_source(root), (root / '.git/index').read_bytes()
    d.revision_begin(root, plan)
    d.revision_begin(root, other)
    hook = root / '.git/hooks/post-checkout'
    hook.write_text('#!/bin/sh\ntouch ' + str(root / 'unexpected-hook-write') + '\n')
    hook.chmod(0o755)
    view = Path(d.meeting_source(root, plan, 'begin'))
    cm_view = Path(d.meeting_source(root, other, 'begin'))
    assert (view / 'source').read_text() == 'unstaged XP\n'
    assert d.git(view, 'show', ':source') == 'staged XP'
    assert (view / 'binary').read_bytes() == b'\x00\xff\x01partial'
    assert (view / 'ignored-staged').read_bytes() == b'\x00staged ignored evidence'
    assert not (view / 'ignored-cache').exists()
    assert not (view / 'literal-secret').exists()
    assert not (view / 'deleted').exists()
    assert (view / 'untracked').read_text() == 'retained XP\n'
    assert (cm_view / 'source').read_text() == 'dirty CM\n'
    assert not (root / 'unexpected-hook-write').exists()
    assert d.revision_source(root) == before and (root / '.git/index').read_bytes() == index
    d.git(root, 'update-ref', 'refs/remotes/origin/prod', head)
    (root / 'unrelated').write_text('later unrelated edit\n')
    for current in (plan, other):
        d.meeting_source(root, current, 'audit')
        d.revision_check(root, current)
    (view / 'source').write_text('tampered')
    rejected(lambda: d.meeting_source(root, plan, 'finish'), 'view changed')
    assert view.exists()
    (view / 'source').write_text('unstaged XP\n')
    d.git(root, 'update-ref', 'refs/heads/xp', cm['start'], head)
    rejected(lambda: d.revision_check(root, plan), 'unrecorded commits')
    d.git(root, 'update-ref', 'refs/heads/xp', head, cm['start'])
    (plan / 'plan.md').write_text('lemurs: 5\nchanged contract\n')
    rejected(lambda: d.revision_check(root, plan), 'contract changed')
    (plan / 'plan.md').write_text('lemurs: 5\nXP contract\n')
    for current in (plan, other):
        d.revision_finish(root, current, 'approve')
        d.meeting_source(root, current, 'finish')
    assert not view.exists() and not cm_view.exists()
    # Completion evidence remains pinned after later revisions and branch drift.
    d.save(root, plan / 'history/completion-source.json', {'format': 1, 'source': selected})
    d.git(root, 'update-ref', 'refs/heads/xp', cm['start'], head)
    view = Path(d.meeting_source(root, plan, 'begin', 'retrospective'))
    assert (view / 'source').read_text() == 'unstaged XP\n'
    d.meeting_source(root, plan, 'finish')
    d.git(root, 'update-ref', 'refs/heads/xp', head, cm['start'])
    d.git(root, 'stash', 'drop')
    d.git(root, 'prune', '--expire=now')
    assert d.selected_source(root, plan) == selected
    view = Path(d.meeting_source(root, plan, 'begin'))
    assert (view / 'binary').read_bytes() == b'\x00\xff\x01partial'
    d.meeting_source(root, plan, 'finish')
    damaged = d.delivery_state(root, plan)[1]
    damaged['working'].pop('source')
    d.store_delivery(root, plan, damaged)
    rejected(lambda: d.selected_source(root, plan), 'missing reconstructable partial-work evidence')
    # Every retrospective observes legitimate peer starts and finishes independently.
    owner = str(os.getpid())
    d.atomic(root, '.lemurs/.knowledge.lock/pid', owner.encode())
    tokens = {name: uuid.uuid4().hex for name in ('xp', 'cm', 'peer')}
    for name in tokens:
        d.atomic(root, f'.lemurs/.locks/plans/{name}/pid', owner.encode())
    for name in ('xp', 'cm'):
        d.planning_session(root, name, 'start', owner, tokens[name])
        d.retrospective_planning(root, name, 'begin', owner, tokens[name])
    assert len(list(d.retrospective_readers(root))) == 2
    d.planning_session(root, 'peer', 'start', owner, tokens['peer'])
    d.atomic(root, '.lemurs/plans/peer/plan.md', b'legitimate revision')
    d.planning_session(root, 'peer', 'finish', owner, tokens['peer'])
    for name in ('xp', 'cm'):
        d.retrospective_planning(root, name, 'audit', owner, tokens[name])
        d.retrospective_planning(root, name, 'cleanup', owner, tokens[name])
        d.planning_session(root, name, 'finish', owner, tokens[name])
    assert not list(d.retrospective_readers(root))
print('independent revisions, partial reconstruction, completion, drift, tampering and concurrent audits passed')
