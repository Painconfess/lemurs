"""Setup boundary integrity, literal configuration, TDD reuse and recovery eligibility."""
import copy
import os
import signal
import time
from pathlib import Path
import subprocess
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
        raise AssertionError('unsafe setup accepted')


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary).resolve() / 'source'
    root.mkdir()
    subprocess.run(['git', 'init', '-q', str(root)], check=True)
    for key, value in [('user.name', 'Test'), ('user.email', 'test@example.invalid')]:
        d.git(root, 'config', key, value)
    (root / '.gitignore').write_text('/.lemurs/\n/cache/\n')
    (root / 'source.txt').write_text('original')
    d.git(root, 'add', '-A')
    d.git(root, 'commit', '-qm', 'base')
    plan = root / '.lemurs/plans/example'
    plan.mkdir(parents=True)
    script = root / '.lemurs/setup $(touch nope).sh'
    script.write_text('test -f "$LEMURS_SOURCE_ROOT/source.txt" || exit 31\nmkdir -p cache\nprintf ready >cache/dependency\n')
    config = root / '.lemurs/config'
    config.write_text('worktree_setup=' + str(script.relative_to(root)) + '\n')
    directory = root / '.lemurs/.delivery-worktrees/example/test'
    d.git(root, 'worktree', 'add', '--detach', str(directory), 'HEAD')
    for _ in range(2):
        d.worktree_setup(root, plan, directory)
        assert (directory / 'cache/dependency').read_text() == 'ready'
        assert not d.git(root, 'status', '--porcelain')
        assert not d.git(directory, 'status', '--porcelain')
    assert not (root / 'nope').exists()
    record = d.load(root, plan / 'worktree-setup.json')
    assert record['script_hash'] == d.digest(script.read_bytes()) and record['exit_status'] == 0
    assert 'Setup' not in d.TDD_EVIDENCE_FIELDS
    assert d.setup_script(root, 'none') is None
    for value in ('', '/tmp/script', '../script', '.lemurs/../source.txt', 'bad\npath', 'missing'):
        rejected(lambda: d.setup_script(root, value), '')
    link = root / '.lemurs/link'
    link.symlink_to(script)
    rejected(lambda: d.setup_script(root, '.lemurs/link'), 'symbolic')
    link.unlink()
    link.symlink_to(root / '.lemurs', target_is_directory=True)
    rejected(lambda: d.setup_script(root, '.lemurs/link/' + script.name), 'symbolic')
    link.unlink()

    original = script.read_text()
    # Both checkouts are protected; leave rejected changes for inspection, never reset them.
    for target in (root, directory):
        for body in ('printf changed >source.txt', 'touch unignored', 'git add source.txt', 'git update-ref HEAD HEAD~1'):
            if body == 'git add source.txt':
                (target / 'source.txt').write_text('unstaged before setup')
            elif body == 'git update-ref HEAD HEAD~1':
                d.git(target, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '--allow-empty', '-qm', 'second')
            script.write_text('cd ' + d.shlex.quote(str(target)) + '\n' + body + '\n')
            rejected(lambda: d.worktree_setup(root, plan, directory), 'changed HEAD, index, or source')
            assert d.load(root, plan / 'worktree-setup.json')['error']
            if body == 'touch unignored':
                (target / 'unignored').unlink()
            (target / 'source.txt').write_text('original')
            d.git(target, 'add', 'source.txt')
    script.write_text('echo missing dependencies >&2\nexit 27\n')
    rejected(lambda: d.worktree_setup(root, plan, directory), 'exit status 27')
    record = d.load(root, plan / 'worktree-setup.json')
    assert record['exit_status'] == 27
    assert 'missing dependencies' in Path(record['evidence']).read_text()
    assert not Path(record['evidence']).stat().st_mode & 0o222

    # New and reused red checkouts get setup without changing their TDD identity.
    script.write_text(original)
    (plan / 'plan.md').write_text('lemurs: 5\n## Review Commits\n#### C001 Tests\n- Tasks: T001 T002\n- Verify: true\n## Tasks\n'
        '### T001 [pending] Tests\n- TDD: tests\n### T002 [pending] Implement\n- TDD: implementation T001\n')
    d.tdd_enter(root, plan, 'T001')
    (root / 'test.txt').write_text('assert behavior')
    d.tdd_review(root, plan, 'T001')
    before = d.tdd_state(root, plan)
    red = Path(before['tasks']['T001']['red']['path'])
    assert (red / 'cache/dependency').read_text() == 'ready'
    evidence = d.tdd_evidence(root, plan)
    script.write_text('exit 29\n')
    rejected(lambda: d.tdd_review(root, plan, 'T001'), 'exit status 29')
    assert d.tdd_state(root, plan) == before and d.tdd_evidence(root, plan) == evidence
    script.write_text(original)
    (red / 'cache/dependency').unlink()
    d.tdd_review(root, plan, 'T001')
    assert (red / 'cache/dependency').exists() and d.tdd_state(root, plan) == before

    # Cancellation seals setup diagnostics and terminates the command's descendants.
    pidfile = root / '.lemurs/setup.pid'
    script.write_text('sleep 300 &\necho $! >"$LEMURS_SOURCE_ROOT/.lemurs/setup.pid"\nwait\n')
    output = root / '.lemurs/cancel.log'
    with output.open('w') as stream:
        process = subprocess.Popen([sys.executable, '-B', str(Path(d.__file__)), str(root), 'tdd-review', 'example', 'T001'],
                                   stdout=stream, stderr=stream)
        try:
            deadline = time.monotonic() + 10
            while not pidfile.exists() and process.poll() is None and time.monotonic() < deadline:
                time.sleep(.05)
            assert pidfile.exists(), output.read_text()
            process.send_signal(signal.SIGTERM)
            assert process.wait(timeout=10) == 130, output.read_text()
            child_pid = int(pidfile.read_text())
            try:
                os.kill(child_pid, 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError('setup descendant survived cancellation')
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
    assert d.load(root, plan / 'worktree-setup.json')['exit_status'] == 130
    assert d.tdd_state(root, plan) == before
    script.write_text(original)
    d.tdd_review(root, plan, 'T001')
    assert 'error' not in d.load(root, plan / 'worktree-setup.json')

    state = {'format': 1, 'checkout': str(root), 'stage': 'author-review', 'rounds': [], 'pending': None, 'preparation': None}
    for stage, expected in [('author-review', False), ('colleague-review', False), ('no-changes', False),
                            ('draft-preparation', True), ('colleague-preparation', True), ('corrections', True)]:
        state['stage'] = stage
        d.store_delivery(root, plan, state)
        assert d.mort_recovery(root, plan) == expected
    state['stage'] = 'author-review'
    for field in ('pending', 'preparation'):
        value = copy.deepcopy(state)
        value[field] = {'operation': 'create-pr'}
        d.store_delivery(root, plan, value)
        assert d.mort_recovery(root, plan)
    child = plan.parent / 'example-fix-001'
    child.mkdir()
    d.save(root, child / 'delivery-link.json', {'format': 1, 'parent': 'example'})
    state['rounds'] = [{'plan': child.name, 'status': 'active'}]
    d.store_delivery(root, plan, state)
    assert d.mort_recovery(root, child) and d.mort_recovery(root, plan)
    state['rounds'][0]['status'] = 'completed'
    d.store_delivery(root, plan, state)
    assert not d.mort_recovery(root, child) and not d.mort_recovery(root, plan)
print('worktree setup integrity, TDD reuse and delivery eligibility passed')
