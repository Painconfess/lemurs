"""Exercise live delivery through the source CLI, including its follower and cancellation."""
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

root, home = Path.cwd(), Path(os.environ['TEST_HOME'])
cli = sys.argv[1]
phase = 'Setup' if len(sys.argv) > 2 and sys.argv[2] == 'setup' else 'Verification'
env = dict(os.environ, HOME=str(home), MOCK_IMPLEMENT_FILE=str(root / 'feature.txt'))
state_path = root / '.lemurs/plans/feature/delivery.json'


def until(check, timeout=90):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if check():
            return
        time.sleep(0.1)
    raise AssertionError('timed out waiting for delivery progress')


def contents(path):
    return path.read_text() if path.exists() else ''


follow_path = home / 'delivery-follow.log'
process = None
with follow_path.open('w') as follow_log:
    follower = subprocess.Popen([cli, 'follow'], env=env, stdout=follow_log, stderr=follow_log)
    try:
        until(lambda: 'waiting for autonomous runs' in contents(follow_path))
        for cancelled in (True, False):
            output_path = home / ('cancelled.log' if cancelled else 'resumed.log')
            with output_path.open('w') as output:
                process = subprocess.Popen([cli, 'mort', 'feature'], env=env, stdout=output, stderr=output)
                until(lambda: (home / 'check.pid').exists() or process.poll() is not None)
                assert process.poll() is None, contents(output_path)
                until(lambda: 'live log:' in contents(follow_path))
                state = json.loads(state_path.read_text())
                prep = state['preparation']
                logs = list((state_path.parent / ('worktree-setup' if phase == 'Setup' else 'preparation')).glob(Path(prep['path']).name + '-*.log'))
                assert len(logs) == 1
                log = logs[0]
                until(lambda: 'stderr ready\n' in contents(log))
                assert 'stdout ready\nstderr ready\n' in contents(log)
                assert phase + ':' in contents(output_path)
                assert 'Run summary: completed' not in contents(output_path)
                assert 'Run summary: completed' not in contents(follow_path)
                assert (root / '.lemurs/.lock/pid').exists()
                if cancelled:
                    check_pid = int((home / 'check.pid').read_text())
                    process.send_signal(signal.SIGTERM)
                    assert process.wait(timeout=15) == 130
                    assert 'Run summary: cancelled' in contents(output_path)
                    state = json.loads(state_path.read_text())
                    assert state['preparation']['failure']['exit_status'] == 130
                    assert state['pending']['operation'] == 'compact'
                    assert state['stage'] == 'draft-preparation'
                    assert not log.stat().st_mode & 0o222
                    try:
                        os.kill(check_pid, 0)
                    except ProcessLookupError:
                        pass
                    else:
                        raise AssertionError('verification process survived cancellation')
                    (home / 'check.pid').unlink()
                    until(lambda: 'Run summary: cancelled' in contents(follow_path))
                else:
                    until(lambda: phase + ' running (' in contents(output_path))
                    until(lambda: phase + ' running (' in contents(follow_path))
                    heartbeat = re.search(phase + r' running \((\d+)s elapsed\)', contents(output_path))
                    assert heartbeat and int(heartbeat[1]) >= 30
                    assert 'Run summary: completed' not in contents(output_path)
                    (home / 'release-check').touch()
                    assert process.wait(timeout=90) == 0, contents(output_path)
                    text = contents(output_path)
                    transitions = [phase + ' passed', 'Reviewing prepared draft history', 'Publishing branch:', 'Author draft ready:', 'Run summary: completed']
                    positions = [text.index(item) for item in transitions]
                    assert positions == sorted(positions), text
                    summaries = re.findall(r'Run summary: completed in ([\d,]+)s; sessions: ([\d,]+);', text)
                    assert len(summaries) == 1 and int(summaries[0][0].replace(',', '')) >= 30, text
                    assert int(summaries[0][1].replace(',', '')) == text.count(' session finished ['), text
                    assert not log.stat().st_mode & 0o222
                    until(lambda: 'Run summary: completed' in contents(follow_path))
                    assert contents(follow_path).count('Run summary: completed') == 1
                assert not (root / '.lemurs/.lock').exists()
    finally:
        if process and process.poll() is None:
            (home / 'release-check').touch()
            process.terminate()
            process.wait(timeout=15)
        follower.terminate()
        follower.wait(timeout=10)
print('live logs, heartbeat, follower, cancellation, resume and final summary passed')
