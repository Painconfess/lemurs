"""Checkout refuses work loss and preserves delivery validation and checkpoints."""
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d


def rejected(call, diagnostic):
    try:
        call()
    except d.Invalid as error:
        assert diagnostic in str(error), error
        return
    raise AssertionError('expected rejection: ' + diagnostic)


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary).resolve() / 'repo'
    subprocess.run(['git', 'init', '-q', '-b', 'master', str(root)], check=True)
    for key, value in [('user.name', 'Test'), ('user.email', 'test@example.invalid'), ('commit.gpgsign', 'false')]:
        d.git(root, 'config', key, value)
    (root / '.gitignore').write_text('/.lemurs/\n/ignored.txt\n')
    (root / 'source.txt').write_text('base\n')
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'baseline')
    start = d.git(root, 'rev-parse', 'HEAD')
    plan = root / '.lemurs/plans/feature'
    plan.mkdir(parents=True)
    (plan / 'plan.md').write_text('lemurs: 5\n### T001 [pending] Feature\n')
    state = dict(format=1, checkout=str(root), started=True, branches={'work': 'work'},
                 start=start, commits=[], accepted=None)
    d.store_delivery(root, plan, state)
    d.git(root, 'branch', 'work')
    baseline = (plan / 'delivery.json').read_bytes()
    for kind in ('staged', 'unstaged', 'untracked'):
        path = root / ('new.txt' if kind == 'untracked' else 'source.txt')
        path.write_text(kind)
        if kind == 'staged':
            d.git(root, 'add', 'source.txt')
        before = d.git(root, 'status', '--porcelain')
        rejected(lambda: d.select_branch(root, plan), 'cannot select delivery branch work: switching requires a clean')
        assert d.git(root, 'branch', '--show-current') == 'master'
        assert path.read_text() == kind and d.git(root, 'status', '--porcelain') == before
        if kind == 'untracked':
            path.unlink()
        else:
            d.git(root, 'restore', '--staged', '--worktree', 'source.txt')
    d.git(root, 'switch', 'work')
    (root / 'ignored.txt').write_text('tracked on target')
    d.git(root, 'add', '-f', 'ignored.txt')
    d.git(root, 'commit', '-qm', 'target collision')
    d.git(root, 'switch', 'master')
    (root / 'ignored.txt').write_text('precious ignored data')
    rejected(lambda: d.select_branch(root, plan), 'would be overwritten')
    assert (root / 'ignored.txt').read_text() == 'precious ignored data'
    (root / 'ignored.txt').unlink()
    occupied = Path(temporary) / 'occupied'
    d.git(root, 'worktree', 'add', str(occupied), 'work')
    rejected(lambda: d.select_branch(root, plan), 'already')
    assert d.git(root, 'branch', '--show-current') == 'master'
    d.git(root, 'worktree', 'remove', str(occupied))
    d.git(root, 'branch', '-m', 'work', 'renamed')
    rejected(lambda: d.select_branch(root, plan), 'cannot select delivery branch work: git failed:')
    d.git(root, 'branch', '-m', 'renamed', 'work')
    d.select_branch(root, plan)
    rejected(lambda: d.start_delivery(root, plan), 'unexplained committed source changes')
    assert d.git(root, 'branch', '--show-current') == 'work'
    assert (plan / 'delivery.json').read_bytes() == baseline
    # Reset only this disposable fixture to exercise retained unfinished work.
    d.git(root, 'reset', '--hard', start)
    d.work_checkpoint(root, plan, 'begin')
    (root / 'source.txt').write_text('retained work')
    d.work_checkpoint(root, plan, 'finish')
    baseline = (plan / 'delivery.json').read_bytes()
    d.select_branch(root, plan)
    d.start_delivery(root, plan)
    assert (plan / 'delivery.json').read_bytes() == baseline
    (root / 'unrelated.txt').write_text('unrelated')
    d.select_branch(root, plan)
    rejected(lambda: d.start_delivery(root, plan), 'unexplained source changes')
    (root / 'unrelated.txt').unlink()
    d.git(root, 'restore', 'source.txt')
    # Unstarted deliveries still defer branch creation to start_delivery.
    state['started'] = False
    state['branches']['work'] = 'new-work'
    d.store_delivery(root, plan, state)
    d.select_branch(root, plan)
    assert d.git(root, 'branch', '--show-current') == 'work'
print('automatic checkout safety checks passed')
