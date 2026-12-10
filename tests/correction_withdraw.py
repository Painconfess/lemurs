"""pr --withdraw retires an activated correction that has not committed anything (docs/delivery.md)."""
from pathlib import Path
import json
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
        raise AssertionError('expected rejection: ' + message)


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary) / 'repo'
    root.mkdir()
    subprocess.run(['git', 'init', '-q', '-b', 'master', str(root)], check=True)
    for key, value in [('user.name', 'Test'), ('user.email', 'test@example.invalid'), ('commit.gpgsign', 'false')]:
        d.git(root, 'config', key, value)
    (root / '.gitignore').write_text('/.lemurs/\n')
    (root / 'source').write_text('original\n')
    d.git(root, 'add', '-A')
    d.git(root, 'commit', '-qm', 'baseline')
    start = d.git(root, 'rev-parse', 'HEAD')
    d.git(root, 'switch', '-qc', 'lemurs/feature-work')
    (root / 'feature').write_text('accepted\n')
    d.git(root, 'add', '-A')
    d.git(root, 'commit', '-qm', 'feature')
    feature = d.git(root, 'rev-parse', 'HEAD')
    parent = root / '.lemurs/plans/feature'
    child = root / '.lemurs/plans/feature-fix-001'
    parent.mkdir(parents=True)
    child.mkdir(parents=True)
    (parent / 'plan.md').write_text('lemurs: 5\nstatus: completed\n')
    (child / 'plan.md').write_text('lemurs: 5\nstatus: active\n### T001 [blocked] Needs the advanced base\n')
    (child / 'delivery-link.json').write_text(json.dumps({'format': 1, 'parent': 'feature'}))
    round = {'number': 1, 'plan': child.name, 'feedback': [], 'status': 'active', 'role': 'work',
             'internal': False, 'revision': True, 'previous_stage': 'draft-preparation', 'created': 'now'}
    state = {'format': 1, 'checkout': str(root), 'start': start, 'base': 'master', 'prs': {}, 'started': True,
             'branches': {'work': 'lemurs/feature-work'}, 'correction_head': feature,
             'accepted': {'head': feature, 'tree': d.git(root, 'rev-parse', 'HEAD^{tree}'), 'plan': 'feature'},
             'commits': [{'plan': 'feature', 'task': 'T001', 'head': feature}],
             'rounds': [round], 'stage': 'corrections', 'pending': None}
    d.store_delivery(root, parent, state)

    # An activated correction that has not committed is withdrawn like one still being planned.
    assert d.correction_withdraw(root, parent, 'check') == child.name
    before = d.git(root, 'rev-parse', 'HEAD')
    record = json.loads(d.correction_withdraw(root, parent, 'apply', 1, 'user', '', 'Needs the advanced base'))
    assert record['outcome'] == 'withdrawn' and record['correction'] == child.name, record
    assert record['next_command'] == 'lemurs mort feature', record
    after = d.delivery_state(root, parent)[1]
    assert after['rounds'][-1]['status'] == 'superseded' and after['rounds'][-1]['withdrawn']['reason'] == 'Needs the advanced base'
    assert after['stage'] == 'draft-preparation', after['stage']
    assert d.git(root, 'rev-parse', 'HEAD') == before, 'withdrawal changed source'
    rejected(lambda: d.correction_withdraw(root, parent, 'check'), 'no correction is being planned')

    # Work the correction committed, recorded or not, is never thrown away by a withdrawal.
    round['status'] = 'active'
    state['commits'].append({'plan': child.name, 'task': 'T001', 'head': feature})
    d.store_delivery(root, parent, state)
    rejected(lambda: d.correction_withdraw(root, parent, 'check'), 'committed work')
    state['commits'].pop()
    d.store_delivery(root, parent, state)
    (root / 'source').write_text('unrecorded\n')
    d.git(root, 'commit', '-qam', 'unrecorded')
    rejected(lambda: d.correction_withdraw(root, parent, 'check'), 'unrecorded commits')
print('correction withdraw ok')
