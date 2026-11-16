"""Remote tracking and new tags are allowed; baseline refs stay protected."""
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary) / 'repo'
    subprocess.run(['git', 'init', '-q', '-b', 'work', str(root)], check=True)
    for key, value in [('user.name', 'Test'), ('user.email', 'test@example.invalid'), ('commit.gpgsign', 'false')]:
        d.git(root, 'config', key, value)
    (root / '.gitignore').write_text('/.lemurs/\n')
    (root / 'source').write_text('base\n')
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'base')
    start = d.git(root, 'rev-parse', 'HEAD')
    d.git(root, 'commit', '--allow-empty', '-qm', 'second')
    head = d.git(root, 'rev-parse', 'HEAD')
    bare = Path(temporary) / 'remote.git'
    subprocess.run(['git', 'init', '--bare', '-q', str(bare)], check=True)
    d.git(root, 'remote', 'add', 'origin', str(bare))
    plan = root / '.lemurs/plans/feature'
    plan.mkdir(parents=True)
    (plan / 'plan.md').write_text('lemurs: 5\n### T001 [pending] Feature\n')
    state = dict(format=1, checkout=str(root), started=True, branches={'work': 'work'},
                 start=head, commits=[], accepted=None)
    d.store_delivery(root, plan, state)
    d.save(root, plan / 'tdd.json', {'format': 1, 'inflight': {'role': 'mort'}})
    d.work_checkpoint(root, plan, 'begin')
    (root / 'source').write_text('staged\n')
    d.git(root, 'add', 'source')
    (root / 'source').write_text('unstaged\n')
    (root / 'untracked').write_text('precious\n')

    def source():
        return (d.git(root, 'diff'), d.git(root, 'diff', '--cached'),
                (root / 'untracked').read_bytes(), d.git(root, 'status', '--porcelain'))

    edits = source()
    # Push really updates origin/prod without moving a local ref.
    d.git(root, 'push', 'origin', f'{start}:refs/heads/prod')
    d.work_checkpoint(root, plan, 'finish')
    assert source() == edits
    for target in (head, None, start):
        d.work_checkpoint(root, plan, 'begin')
        saved = d.load(root, plan / 'delivery.json')['working']
        assert saved == {'head': head, 'refs': d.git(root, 'show-ref')}
        if target:
            d.git(root, 'push', 'origin', f'{target}:refs/heads/prod')
        else:
            d.git(root, 'push', 'origin', '--delete', 'prod')
        d.start_delivery(root, plan)
        assert source() == edits
        assert d.load(root, plan / 'delivery.json')['working']['refs'] == saved['refs']

    # Fetch both tag kinds after the old-format baseline, retaining partial work.
    for phase in ('finish', 'recover'):
        d.work_checkpoint(root, plan, 'begin')
        saved = d.load(root, plan / 'delivery.json')['working']
        for kind in ('lightweight', 'annotated'):
            tag = f'{phase}-{kind}'
            d.git(root, 'tag', *(['-a', '-m', tag] if kind == 'annotated' else []), tag)
            d.git(root, 'push', 'origin', 'refs/tags/' + tag)
            d.git(root, 'tag', '-d', tag)
        d.git(root, 'fetch', 'origin', '--tags')
        if phase == 'finish':
            d.work_checkpoint(root, plan, 'finish')
        else:
            d.start_delivery(root, plan)
        assert source() == edits
        assert d.load(root, plan / 'delivery.json')['working']['refs'] == saved['refs']

    def rejected(change, diagnostic, restore):
        d.work_checkpoint(root, plan, 'begin')
        baseline = (plan / 'delivery.json').read_bytes()
        change()
        d.git(root, 'tag', 'allowed-addition')
        for call in (lambda: d.work_checkpoint(root, plan, 'finish'), lambda: d.start_delivery(root, plan)):
            try:
                call()
            except d.Invalid as error:
                assert diagnostic in str(error) or 'expects active branch' in str(error), error
            else:
                raise AssertionError('accepted ' + diagnostic)
            assert (plan / 'delivery.json').read_bytes() == baseline
            assert source() == edits
        restore()
        d.git(root, 'tag', '-d', 'allowed-addition')

    for ref in ('refs/heads/other', 'refs/tags/v1', 'refs/stash', 'refs/lemurs/history', 'refs/remotes-other/prod'):
        for old, new in ((None, start), (start, head), (head, None)):
            if ref.startswith('refs/tags/') and old is None:
                continue
            if old:
                d.git(root, 'update-ref', ref, old)
            def change():
                d.git(root, 'update-ref', 'refs/remotes/origin/concurrent', head)
                d.git(root, 'update-ref', *(['-d', ref] if new is None else [ref, new]))
            rejected(change, ref, lambda: d.git(root, 'update-ref', '-d', ref))
    d.git(root, 'tag', '-a', '-m', 'original', 'baseline-annotated')
    rejected(lambda: d.git(root, 'tag', '-f', '-a', '-m', 'replacement', 'baseline-annotated'),
             'refs/tags/baseline-annotated', lambda: d.git(root, 'tag', '-d', 'baseline-annotated'))
    # A tag accepted above is protected by the next captured baseline.
    rejected(lambda: d.git(root, 'tag', '-d', 'finish-lightweight'),
             'refs/tags/finish-lightweight', lambda: d.git(root, 'tag', 'finish-lightweight'))
    before_path, after_path = Path(temporary) / 'before', Path(temporary) / 'after'
    before_path.write_text(d.git(root, 'show-ref'))
    after_path.write_text(before_path.read_text())
    command = [sys.executable, '-B', d.__file__, str(root), 'check-protected-refs', 'feature',
               str(before_path), str(after_path)]
    assert subprocess.run(command, capture_output=True).returncode == 0
    for path in (before_path, after_path):
        original = path.read_text()
        path.unlink()
        assert subprocess.run(command, capture_output=True).returncode != 0
        path.mkdir()
        assert subprocess.run(command, capture_output=True).returncode != 0
        path.rmdir()
        path.write_text(original)
    d.git(root, 'branch', 'same', head)
    rejected(lambda: d.git(root, 'switch', 'same'), 'branch mismatch', lambda: d.git(root, 'switch', 'work'))
    rejected(lambda: d.git(root, 'switch', '--detach', head), 'branch mismatch', lambda: d.git(root, 'switch', 'work'))
    # Move HEAD without consuming staged edits, as a commit by another process would.
    rejected(lambda: d.git(root, 'update-ref', 'refs/heads/work', start), 'HEAD mismatch',
             lambda: d.git(root, 'update-ref', 'refs/heads/work', head))
print('remote ref checkpoint protection and recovery passed')
