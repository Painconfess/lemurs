"""Private design bundles: byte identity, recoverable publication and retained contexts."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile
from unittest.mock import patch

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d
import artifacts


def rejected(call, message):
    try:
        call()
    except d.Invalid as error:
        assert message in str(error), error
        return
    raise AssertionError('expected rejection: ' + message)


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary).resolve()
    plan = root / '.lemurs/plans/ui'
    candidate = plan / 'design/candidate'
    candidate.mkdir(parents=True)
    d.git(root, 'init', '-q')
    (root / '.gitignore').write_text('/.lemurs/\n')
    for name in ('instructions.md', 'knowledge.md'):
        (root / '.lemurs' / name).write_text('')
    (plan / 'plan.md').write_text('## Goal\nExample\n')
    assert d.design_bundle(root, plan, '## Goal\nExample\n') is None
    assert d.design_bundle(root, plan, '## Design\n- Layout: two columns\n') is None
    assert d.design_context(root, plan) == ''
    candidate.rmdir()
    candidate.symlink_to(root, target_is_directory=True)
    prepare = subprocess.run([sys.executable, '-B', str(Path(d.__file__)), str(root), 'design-prepare', 'ui'], capture_output=True, text=True)
    assert prepare.returncode and 'symbolic links' in prepare.stderr
    candidate.unlink()
    candidate.mkdir()
    original_values = [d.source_content(root), (plan / 'plan.md').read_text(),
                       [(name, d.digest(b'')) for name in ('instructions.md', 'knowledge.md')], '', {}]
    assert d.snapshot(root, plan, '') == d.digest(d.canonical(original_values).encode())
    rejected(lambda: d.design_manifest(root, candidate), 'empty')
    (candidate / 'index.html').write_text('<button>Sample interaction</button>')
    (candidate / 'mockup with spaces.png').write_bytes(b'\x89PNG\x00\xff' + b'x' * (d.LIMIT + 1))
    (candidate / 'assets').mkdir()
    (candidate / 'assets/app.js').write_text('document.querySelector("button").onclick = () => alert("sample");')
    manifest = d.design_manifest(root, candidate)
    reference = d.digest(d.canonical(manifest).encode())
    text = f'lemurs: 5\n## Design\n- Artifacts: {reference}\n- Entry: index.html\n- Verify: inspect at 400 and 1200 pixels\n'
    (plan / 'plan.md').write_text(text)
    assert d.design_bundle(root, plan, text, candidate=True)[1] == manifest
    # Preflight and fingerprinting are read-only, including across draft reopening.
    before = d.planning_tree(root, plan.name)
    for _ in range(2):
        output = subprocess.check_output([sys.executable, '-B', str(Path(d.__file__)), str(root), 'design-fingerprint', 'ui'], text=True)
        assert '- Artifacts: ' + reference in output
        d.design_bundle(root, plan, text, candidate=True)
    assert d.planning_tree(root, plan.name) == before
    for malformed in ('../escape', 'A' * 64, reference + ' extra'):
        rejected(lambda: d.design_bundle(root, plan, text.replace(reference, malformed), candidate=True), 'invalid')
    rejected(lambda: d.design_reference(text + '\n- Artifacts: ' + reference), 'invalid')
    rejected(lambda: d.design_reference('## Goal\n- Artifacts: ' + reference), 'invalid')
    (candidate / 'index.html').write_text('changed')
    rejected(lambda: d.design_bundle(root, plan, text, candidate=True), 'bytes changed')
    (candidate / 'index.html').unlink()
    rejected(lambda: d.design_bundle(root, plan, text, candidate=True), 'bytes changed')
    (candidate / 'index.html').write_text('<button>Sample interaction</button>')
    for name, create in [('link', lambda p: p.symlink_to(candidate / 'index.html')),
                         ('fifo', os.mkfifo)]:
        path = candidate / name
        create(path)
        rejected(lambda: d.design_manifest(root, candidate), 'symbolic' if name == 'link' else 'unsupported')
        path.unlink()
    rejected(lambda: d.design_manifest(root, candidate / '../candidate'), 'unsafe path')
    # Interrupted publication exposes no complete bundle and is retryable.
    atomic = d.atomic
    def interrupt(root, path, *args, **kwargs):
        if Path(path).name == 'manifest.json':
            raise KeyboardInterrupt()
        return atomic(root, path, *args, **kwargs)
    with patch.object(d, 'atomic', interrupt):
        try:
            d.design_freeze(root, plan, text)
        except KeyboardInterrupt:
            pass
        else:
            raise AssertionError('publication should interrupt')
    rejected(lambda: d.design_bundle(root, plan, text), 'missing approved')
    assert (plan / 'plan.md').read_text() == text
    d.design_freeze(root, plan, text)
    d.design_freeze(root, plan, text)
    retained, frozen = d.design_bundle(root, plan, text)
    assert frozen == manifest
    assert str(retained) in d.design_context(root, plan)
    assert 'mockup with spaces.png' in d.design_context(root, plan)
    fingerprint = d.snapshot(root, plan, '')
    snapshot_tree = d.design_snapshot_tree(root, plan)
    (candidate / 'index.html').write_text('later candidate')
    assert d.design_snapshot_tree(root, plan) == snapshot_tree
    assert d.snapshot(root, plan, '') == fingerprint
    assert d.design_bundle(root, plan, text)[1] == manifest
    # Revisions retain the old reference; new candidate bytes get another snapshot.
    revised_reference = d.digest(d.canonical(d.design_manifest(root, candidate)).encode())
    revised = text.replace(reference, revised_reference)
    d.design_freeze(root, plan, revised)
    assert d.design_bundle(root, plan, text)[1] == manifest
    assert d.design_bundle(root, plan, revised)[0] != retained
    # Controller review audits permit other-plan candidates, but protect selected snapshots.
    other = root / '.lemurs/plans/other/design/candidate'
    other.mkdir(parents=True)
    audit = artifacts.capture(root, plan, plan, [])
    (other / 'mockup.png').write_bytes(b'other draft')
    assert artifacts.capture(root, plan, plan, []) == audit
    damaged = retained / 'index.html'
    damaged.chmod(0o600)
    rejected(lambda: d.design_bundle(root, plan, text), 'permissions changed')
    damaged.write_text('tampered')
    damaged.chmod(0o444)
    assert artifacts.capture(root, plan, plan, []) != audit
    rejected(lambda: d.design_bundle(root, plan, text), 'manifest changed')
    rejected(lambda: d.snapshot(root, plan, ''), 'manifest changed')
    rejected(lambda: d.start_delivery(root, plan), 'manifest changed')
    damaged.unlink()
    rejected(lambda: d.design_bundle(root, plan, text), 'manifest changed')
    atomic(root, damaged, b'<button>Sample interaction</button>', immutable=True)
    # Linked corrections resolve the parent's retained bundle, not their own candidate.
    child = plan.with_name('ui-fix-001')
    child.mkdir()
    (child / 'plan.md').write_text(text)
    d.save(root, child / 'delivery-link.json', {'format': 1, 'parent': plan.name})
    d.save(root, plan / 'delivery.json', {'format': 1, 'stage': 'implementation', 'checkout': str(root)})
    assert d.design_bundle(root, child, text)[0] == retained
    assert str(retained) in d.design_context(root, child)
    protected = d.meeting_integrity(root, child)
    damaged.chmod(0o600)
    assert d.meeting_integrity(root, child) != protected
    damaged.chmod(0o444)
    # A child revision retains the new bundle with the owning delivery contract.
    child_candidate = child / 'design/candidate'
    child_candidate.mkdir(parents=True)
    (child_candidate / 'new.html').write_text('new approved design')
    child_reference = d.digest(d.canonical(d.design_manifest(root, child_candidate)).encode())
    child_text = text.replace(reference, child_reference)
    d.design_freeze(root, child, child_text)
    state = d.delivery_state(root, plan)[1]
    state['commits'] = [{'task': 'T001', 'plan': plan.name, 'head': 'retained'}]
    history = plan / 'history/revisions/new'
    d.revision_contract(root, plan, state, child, history, child_text.encode())
    d.store_delivery(root, plan, state)
    assert state['commits'] == [{'task': 'T001', 'plan': plan.name, 'head': 'retained'}]
    assert child_reference in d.design_context(root, plan)
    assert d.design_bundle(root, plan, text)[0] == retained
    assert d.current_contract(root, plan) == child_text.encode()
    # Autonomous requirements changes are rejected even without artifact changes.
    (plan / 'revision.md').write_text(text.replace('1200', '1400'))
    command = [sys.executable, '-B', str(Path(d.__file__)), str(root), 'design-revision', 'ui',
               str(plan / 'plan.md'), str(plan / 'revision.md')]
    result = subprocess.run(command, capture_output=True, text=True)
    assert result.returncode and 'interactive approval' in result.stderr
print('UI design storage, integrity, recovery and context passed')
