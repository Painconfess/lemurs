"""Ownership transitions must not hide writes made outside a planning session."""
import json
import os
from pathlib import Path
import sys
import tempfile
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d


def rejected(call, message):
    try:
        call()
    except (d.Invalid, OSError, ValueError, KeyError) as error:
        assert message in str(error), error
    else:
        raise AssertionError('accepted: ' + message)


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    owner = str(os.getpid())
    for lock in ('.lock', '.knowledge.lock', '.locks/plans/selected', '.locks/plans/peer'):
        d.atomic(root, f'.lemurs/{lock}/pid', owner.encode())
    d.atomic(root, '.lemurs/plans/selected/plan.md', b'completed')
    d.atomic(root, '.lemurs/plans/peer/plan.md', b'draft')
    peer = root / '.lemurs/plans/peer/plan.md'
    token = uuid.uuid4().hex

    def audit(operation):
        d.retrospective_planning(root, 'selected', operation, owner, token)

    def session(operation, identity):
        d.planning_session(root, 'peer', operation, owner, identity)

    # Already running, completed, then reopened: each ownership gap has its own baseline.
    first, second = uuid.uuid4().hex, uuid.uuid4().hex
    session('start', first)
    audit('begin')
    peer.write_text('first edit')
    audit('audit')
    session('finish', first)
    audit('audit')
    session('start', second)
    peer.write_text('second edit')
    session('finish', second)
    audit('audit')
    audit('cleanup')

    # Both before acquisition and after release must fail, even if a later session overwrites them.
    for phase in ('before', 'after'):
        audit('begin')
        if phase == 'after':
            session('start', first)
            peer.write_text('owned edit')
            session('finish', first)
        peer.write_text('unowned edit')
        session('start', second)
        peer.write_text('later legitimate edit')
        session('finish', second)
        rejected(lambda: audit('audit'), '.lemurs/plans/peer/plan.md')
        evidence = d.load(root, d.retrospective_audit('selected'))
        assert evidence['violations'][0]['before'] != evidence['violations'][0]['after']
        audit('cleanup')

    # Selected plans never get an exemption, and unauthorized new plans are visible.
    for path in ('selected/plan.md', 'unauthorized-followup/plan.md'):
        audit('begin')
        d.atomic(root, '.lemurs/plans/' + path, b'unexpected')
        rejected(lambda: audit('audit'), path)
        audit('cleanup')

    lock = root / '.lemurs/.locks/plans/peer/planning-session.json'
    for damage in ('missing', 'malformed', 'version', 'token', 'pid', 'abandoned'):
        session('start', first)
        audit('begin')
        identity = json.loads(lock.read_text())
        if damage == 'missing':
            lock.unlink()
        elif damage == 'malformed':
            lock.write_text('bad json')
        else:
            if damage == 'version':
                identity['format'] = 99
            elif damage == 'token':
                identity['token'] = second
            elif damage == 'pid':
                identity['pid'] = -1
            else:
                identity['pid'] = 2147483647
                (lock.parent / 'pid').write_text(str(identity['pid']))
            lock.write_text(json.dumps(identity))
        rejected(lambda: audit('audit'), 'peer needs recovery')
        audit('cleanup')
        lock.unlink(missing_ok=True)
        (lock.parent / 'pid').write_text(owner)

    # Invalid records present before startup also cannot authorize exclusions.
    lock.write_text('{"format":99}')
    audit('begin')
    peer.write_text('write under incompatible owner')
    rejected(lambda: audit('audit'), 'peer needs recovery')
    audit('cleanup')
    lock.unlink()

    # A record on the retrospective's own plan never exempts its data.
    d.planning_session(root, 'selected', 'start', owner, first)
    audit('begin')
    d.atomic(root, '.lemurs/plans/selected/plan.md', b'selected mutation')
    rejected(lambda: audit('audit'), 'selected/plan.md')
    audit('cleanup')
    d.planning_session(root, 'selected', 'finish', owner, first)

    # An abandoned session cannot be laundered by replacing its lock with a fresh session.
    session('start', first)
    audit('begin')
    lock.unlink()
    session('start', second)
    session('finish', second)
    rejected(lambda: audit('audit'), 'abandoned planning session for peer')
    rejected(lambda: d.retrospective_planning(root, 'selected', 'cleanup', owner, second), 'identity changed')
    assert (root / d.retrospective_audit('selected')).exists()
    audit('cleanup')

    # Preparing controller-owned selected artifacts must not erase peer violations.
    audit('begin')
    peer.write_text('unowned write during source preparation')
    d.retrospective_planning(root, 'selected', 'ready', owner, token)
    rejected(lambda: audit('audit'), '.lemurs/plans/peer/plan.md')
    audit('cleanup')

    # Older binaries have no ownership record: their changes get no exemption.
    audit('begin')
    peer.write_text('old binary write')
    rejected(lambda: audit('audit'), '.lemurs/plans/peer/plan.md')
    audit('cleanup')
print('planning ownership transitions passed')
