"""Format-1 checkpoint additions preserve all retained work and fail closed."""
import copy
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
    raise AssertionError('unsafe revision inputs accepted')


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary).resolve()
    subprocess.run(['git', 'init', '-q', '-b', 'work', str(root)], check=True)
    d.git(root, 'config', 'user.name', 'Test')
    d.git(root, 'config', 'user.email', 'test@example.invalid')
    (root / '.gitignore').write_text('/.lemurs/\n/ignored\n')
    (root / 'tracked').write_text('original')
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'baseline')
    head = d.git(root, 'rev-parse', 'HEAD')
    plan = root / '.lemurs/plans/example'
    plan.mkdir(parents=True)
    (plan / 'plan.md').write_text('lemurs: 5\n### T001 [done] Done\n### T002 [pending] Waiting\n')
    for name in ('instructions.md', 'knowledge.md'):
        (root / '.lemurs' / name).write_text('guidance')
    state = {'format': 1, 'checkout': str(root), 'stage': 'implementation', 'started': True,
             'start': head, 'branches': {'work': 'work'}, 'commits': [{'head': head}], 'pending': None}
    d.store_delivery(root, plan, state)
    d.work_checkpoint(root, plan, 'begin')
    (root / 'unfinished').write_text('retained Mort work')
    (root / 'tracked').write_text('retained tracked Mort work')
    d.work_checkpoint(root, plan, 'finish')
    _, baseline = d.delivery_state(root, plan)
    d.start_delivery(root, plan)
    history = plan / 'history/revisions/meeting'
    history.mkdir(parents=True)
    (history / 'record.md').write_text('- Source: `interactive-maurice`\n')
    (root / 'mockup').write_bytes(b'new prerequisite')
    (root / 'ignored').write_text('ignored prerequisite')
    entry = {'path': 'mockup', 'mode': 'file', 'sha256': d.digest(b'new prerequisite')}
    candidate = {'format': 1, 'revision': 'meeting', 'files': [entry]}
    def save(value=candidate):
        d.save(root, plan / 'revision-inputs.json', value)
    save()
    rejected(lambda: d.start_delivery(root, plan))
    evidence = d.revision_inputs(root, plan, 'meeting')
    assert d.delivery_state(root, plan)[1] == baseline  # preflight is read-only
    for changes in ({'path': '../mockup'}, {'path': '/mockup'}, {'path': './mockup'},
                    {'path': 'tracked'}, {'path': 'ignored'}, {'mode': 'executable'}, {'sha256': 'stale'}):
        altered = copy.deepcopy(candidate)
        altered['files'][0].update(changes)
        save(altered)
        rejected(lambda: d.revision_inputs(root, plan, 'meeting'))
    save(dict(candidate, files=[entry, entry]))
    rejected(lambda: d.revision_inputs(root, plan))
    save()
    rejected(lambda: d.revision_inputs(root, plan, 'another-meeting'))
    for path in ('extra', 'tracked'):
        file = root / path
        old = file.read_bytes() if file.exists() else None
        file.write_text('unapproved')
        assert d.revision_inputs(root, plan) == evidence
        if old is None:
            file.unlink()
        else:
            file.write_bytes(old)
    (root / 'unfinished').unlink()
    assert d.revision_inputs(root, plan) == evidence
    (root / 'unfinished').write_text('retained Mort work')
    (root / 'mockup').unlink()
    (root / 'mockup').symlink_to(root / 'tracked')
    rejected(lambda: d.revision_inputs(root, plan))
    (root / 'mockup').unlink()
    (root / 'mockup').write_bytes(b'new prerequisite')
    (root / 'mockup').chmod(0o755)
    rejected(lambda: d.revision_inputs(root, plan))
    (root / 'mockup').chmod(0o644)
    d.git(root, 'add', 'mockup')
    rejected(lambda: d.revision_inputs(root, plan))
    d.git(root, 'reset', '-q', 'HEAD', '--', 'mockup')
    d.git(root, 'switch', '-qc', 'unexpected')
    assert d.revision_inputs(root, plan)['source']['branch'] == 'work'
    d.git(root, 'switch', '-q', 'work')
    d.git(root, 'commit', '--allow-empty', '-qm', 'unexpected')
    rejected(lambda: d.revision_inputs(root, plan))
    d.git(root, 'reset', '--soft', head)
    for stage in ('planning', 'corrections', 'author-review'):
        altered = copy.deepcopy(baseline)
        altered['stage'] = stage
        d.store_delivery(root, plan, altered)
        rejected(lambda: d.revision_inputs(root, plan))
    d.store_delivery(root, plan, baseline)
    (history / 'record.md').write_text('- Source: `review-replan`\n')
    rejected(lambda: d.revision_inputs(root, plan))
    (history / 'record.md').write_text('- Source: `interactive-maurice`\n')
    d.approval_begin(root, plan, 'task', 'T002', '')
    d.revision_inputs_prepare(root, plan, 'meeting')
    rejected(lambda: d.start_delivery(root, plan))
    rejected(lambda: d.revision_inputs_finish(root, plan, 'meeting'))
    (history / 'applied.md').write_bytes((plan / 'plan.md').read_bytes())
    (history / 'record.md').write_text('- Source: `interactive-maurice`\n- Finished: now\n- Outcome: `applied`\n')
    (root / 'mockup').write_bytes(b'changed during application')
    rejected(lambda: d.revision_inputs_finish(root, plan, 'meeting'))
    assert d.delivery_state(root, plan)[1]['working'] == baseline['working']
    (root / 'mockup').write_bytes(b'new prerequisite')
    d.revision_inputs_finish(root, plan, 'meeting')
    assert not (plan / 'approval.json').exists()
    assert list((plan / 'history/approvals').glob('*.json'))
    assert d.load(root, history / 'inputs.json') == evidence
    assert d.delivery_state(root, plan)[1]['format'] == 1
    assert (root / 'unfinished').read_text() == 'retained Mort work'
    (root / 'mockup').write_bytes(b'conflicting destination')
    rejected(lambda: d.start_delivery(root, plan))
    assert (root / 'mockup').read_bytes() == b'conflicting destination'
    (root / 'mockup').unlink()
    d.start_delivery(root, plan)
    assert (root / 'mockup').read_bytes() == b'new prerequisite'
    rejected(lambda: d.revision_inputs_finish(root, plan, 'meeting'))
    rejected(lambda: d.revision_inputs_prepare(root, plan, 'meeting'))
    # A recorded controller commit may follow the content checkpoint.
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'controller task commit')
    _, state = d.delivery_state(root, plan)
    state['commits'].append({'head': d.git(root, 'rev-parse', 'HEAD')})
    d.store_delivery(root, plan, state)
    history = plan / 'history/revisions/next-meeting'
    history.mkdir()
    (history / 'record.md').write_text('- Source: `interactive-maurice`\n')
    (root / 'next-input').write_text('another prerequisite')
    candidate = {'format': 1, 'revision': 'next-meeting', 'files': [
        {'path': 'next-input', 'mode': 'file', 'sha256': d.digest(b'another prerequisite')}]}
    save(candidate)
    d.revision_inputs_prepare(root, plan, 'next-meeting')
    previous_working = state['working']
    rejected(lambda: d.start_delivery(root, plan))
    # An interrupted application cannot replay its identity in a fresh meeting.
    rejected(lambda: d.revision_inputs_prepare(root, plan, 'fresh-meeting'))
    assert d.delivery_state(root, plan)[1]['working'] == previous_working
    history = plan / 'history/revisions/fresh-meeting'
    history.mkdir()
    (history / 'record.md').write_text('- Source: `interactive-maurice`\n')
    candidate['revision'] = 'fresh-meeting'
    save(candidate)
    d.revision_inputs_prepare(root, plan, 'fresh-meeting')
    (history / 'applied.md').write_bytes((plan / 'plan.md').read_bytes())
    (history / 'record.md').write_text('- Source: `interactive-maurice`\n- Finished: now\n- Outcome: `applied`\n')
    d.revision_inputs_finish(root, plan, 'fresh-meeting')
    d.start_delivery(root, plan)
    assert d.delivery_state(root, plan)[1]['working']['head'] == state['commits'][-1]['head']
print('revision input checkpoint guards passed')
