"""Completion remains active across interrupted evidence publication."""
from pathlib import Path
import os
import re
import select
import subprocess
import tempfile

source = (Path(__file__).resolve().parents[1] / 'bin/lemurs').read_text()
functions = '\n'.join(re.search(r'^' + name + r'\(\) \{\n.*?^\}', source, re.M | re.S)[0]
                      for name in ('complete_plan_after_review', 'write_completion_checkpoint', 'rewrite_metadata'))
with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    plan = root / 'plan'
    plan.mkdir()
    document = plan / 'plan.md'
    document.write_text('---\nstatus: active\nupdated: 2026-01-01T00:00:00Z\n---\n')
    subprocess.run(['git', 'init', '-q', str(root)], check=True)
    ready, release = root / 'ready', root / 'release'
    os.mkfifo(ready)
    os.mkfifo(release)
    script = functions + '''
ROOT=$1
COORDINATION_EVIDENCE=""
utc_iso() { printf '2026-10-30T00:00:00Z'; }
delivery() {
  [ "$1" = completion-source ] || return 0
  printf 'ready\\n' >"$ROOT/ready"
  read -r proceed <"$ROOT/release"
  [ "$proceed" = continue ] || return 1
  printf '{}\\n' >"$ROOT/plan/history/completion-source.json"
}
validate_current_plan_contract() {
  test -f "$1/history/completion.md" && test -f "$1/history/completion-source.json"
}
complete_plan_after_review "$ROOT/plan" example ""
'''
    for interrupt in (True, False):
        reader = os.open(ready, os.O_RDWR | os.O_NONBLOCK)
        process = subprocess.Popen(['bash', '-c', script, 'completion-test', str(root)])
        try:
            assert select.select([reader], [], [], 10)[0], 'completion did not reach publication barrier'
            assert os.read(reader, 100) == b'ready\n'
            assert 'status: active' in document.read_text()
            assert not (plan / 'history/completion.md').exists()
            with release.open('w') as pipe:
                pipe.write('stop\n' if interrupt else 'continue\n')
            assert process.wait(timeout=10) == int(interrupt)
        finally:
            os.close(reader)
            if process.poll() is None:
                process.kill()
                process.wait(timeout=10)
    # Resume an interruption after the checkpoint, before the status rename.
    document.write_text(document.read_text().replace('status: completed', 'status: active'))
    interrupted = script.replace('complete_plan_after_review "$ROOT/plan" example ""',
                                 'rewrite_metadata() { return 1; }\ncomplete_plan_after_review "$ROOT/plan" example ""')
    assert subprocess.run(['bash', '-c', interrupted, 'completion-test', str(root)]).returncode == 1
    assert 'status: active' in document.read_text()
    subprocess.run(['bash', '-c', script, 'completion-test', str(root)], check=True)
    assert 'status: completed' in document.read_text()
    assert (plan / 'history/completion-source.json').exists()
    assert (plan / 'history/completion.md').exists()
print('completion publication barrier and interrupted resume passed')
