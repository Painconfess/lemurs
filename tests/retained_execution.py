"""Build historical execution state directly, without a removed CLI command."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import uuid


def retained_execution(root, name):
    plan = Path(root) / '.lemurs/plans' / name
    archives = plan / 'executions'
    archives.mkdir(exist_ok=True)
    number = max((int(p.name) for p in archives.iterdir()), default=0) + 1
    archive = archives / str(number)
    archive.mkdir()
    for entry in plan.iterdir():
        if entry != archives:
            shutil.move(str(entry), archive / entry.name)
    text = (archive / 'plan.md').read_text()
    text = re.sub(r'^status: .*$', 'status: active', text, count=1, flags=re.M)
    text = re.sub(r'^(### T\d{3}) \[(?:done|review|blocked)\]', r'\1 [pending]', text, flags=re.M)
    (plan / 'plan.md').write_text(text)
    (plan / 'runs').mkdir()
    (plan / 'history').mkdir()
    for name in ('origin.md', 'planning-guidance.json'):
        source = archive / 'history' / name
        if source.exists():
            shutil.copy2(source, plan / 'history' / name)
    for source in (archive / 'history').glob('*instructions*'):
        if source.is_file():
            shutil.copy2(source, plan / 'history' / source.name)
    (plan / 'history/activation.md').write_text(text)
    state = json.loads((archive / 'delivery.json').read_text())
    fresh = {key: state[key] for key in ('format', 'checkout', 'repository', 'remote', 'base', 'start', 'author')}
    stem = f'lemurs/{plan.name}-{uuid.uuid4().hex[:12]}'
    fresh.update(stage='implementation', branches={role: stem + '-' + role for role in ('work', 'draft', 'colleague')},
                 groups=state['groups'], prs={}, commits=[], feedback={}, rounds=[], pending=None, accepted=None)
    for target in ('delivery.json', 'history/target.json'):
        (plan / target).write_text(json.dumps(fresh) + '\n')
    # Historical restarts published the new specification, but no reviewed proof.
    project = Path(__file__).resolve().parents[1]
    subprocess.run([sys.executable, '-B', str(project / 'lib/coordination.py'), str(root), 'publish', plan.name],
                   env=dict(os.environ, LEMURS_COORD_BIN=str(project / 'bin/lemurs')), check=True)
    return archive


if __name__ == '__main__':
    retained_execution(Path.cwd(), sys.argv[1])
