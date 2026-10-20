"""Signal the controller while a provider child ignores TERM and writes source."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

cli = sys.argv[1]
home = Path(os.environ['TEST_HOME'])
ready, release = home / 'ready', home / 'release'
source = Path.cwd() / 'retained.txt'
env = dict(os.environ, HOME=str(home), MOCK_WAIT_ROLE='mort',
           MOCK_READY_FILE=str(ready), MOCK_RELEASE_FILE=str(release),
           MOCK_BACKGROUND_WRITER=str(source))
with (home / 'interrupted.log').open('w') as output:
    process = subprocess.Popen([cli, 'mort', 'feature'], env=env, stdout=output, stderr=output)
    try:
        deadline = time.monotonic() + 60
        while not ready.exists() or not source.exists():
            assert process.poll() is None, (home / 'interrupted.log').read_text()
            assert time.monotonic() < deadline, 'provider did not start'
            time.sleep(0.05)
        subprocess.run(['git', 'add', str(source)], check=True)
        staged = subprocess.check_output(['git', 'diff', '--cached', '--binary'])
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=15) != 0
        captured = source.read_bytes()
        time.sleep(0.3)
        assert source.read_bytes() == captured, 'execution child outlived controller'
        assert subprocess.check_output(['git', 'diff', '--cached', '--binary']) == staged
        assert not Path('.lemurs/.lock').exists()
        state = json.loads(Path('.lemurs/plans/feature/delivery.json').read_text())
        assert state['working'].get('content'), 'interrupted work was not checkpointed'
        meeting = subprocess.run([cli, 'maurice', 'feature'],
                                 env=dict(os.environ, HOME=str(home), MOCK_ACTION='save'),
                                 capture_output=True, text=True, timeout=60)
        assert meeting.returncode == 0, meeting.stdout + meeting.stderr
        assert 'Revision draft saved' in meeting.stdout
        assert source.read_bytes() == captured
        assert subprocess.check_output(['git', 'diff', '--cached', '--binary']) == staged
    finally:
        if process.poll() is None:
            process.send_signal(signal.SIGTERM)
            release.touch()
            process.wait(timeout=15)
print('execution children stopped; dirty checkpoint and staged changes survived Maurice')
