"""Give the mocked CLI a terminal; answer only its continuation prompt."""
import errno
import os
import pty
from pathlib import Path
import select
import signal
import sys
import termios
import time

reply, *command = sys.argv[1:]
prompt = os.environ.get('TERMINAL_PROMPT', 'Continue autonomously with review, implementation, and publishing corrections? [y/N]').encode()
if '--review' in command and 'TERMINAL_PROMPT' not in os.environ:
    prompt = 'PR review proposal saved. Start Julien’s validation with `lemurs pr feature --fix` now? [y/N]'.encode()
pid, fd = pty.fork()
if pid == 0:
    os.execvpe(command[0], command, os.environ)
output = bytearray()
answered = False
selection = os.environ.get('TERMINAL_PLAN')
queued = False
deadline = time.monotonic() + 180
while True:
    if time.monotonic() > deadline:
        os.kill(pid, signal.SIGKILL)
        raise RuntimeError('feedback terminal timed out')
    if not select.select([fd], [], [], 1)[0]:
        continue
    try:
        data = os.read(fd, 65536)
    except OSError as error:
        if error.errno == errno.EIO:
            break
        raise
    if not data:
        break
    output.extend(data)
    os.write(1, data)
    if selection and output.endswith(b'> '):
        os.write(fd, (selection + '\n').encode())
        selection = None
    if b'MOCK_FEEDBACK_INTERRUPT_READY' in data:
        os.write(fd, b'\x03')
    if not queued and os.environ.get('TERMINAL_QUEUED_ARROWS') and any(checkpoint in output for checkpoint in (
            b'Julien', b'Starting the meeting with Maurice', b'Maurice is planning submitted GitHub feedback')):
        os.write(fd, b'\x1b[B' * 3)
        queued = True
    if not answered and prompt in output:
        if os.environ.get('TERMINAL_CHECK_MAURICE_RELEASE'):
            assert not Path('.lemurs/.lock').exists()
            assert not any(Path('.lemurs/.locks/plans').iterdir())
            if '--review' in command:
                assert not Path('.lemurs/plans/feature/meeting-source.json').exists()
        if os.environ.get('TERMINAL_QUEUED_ARROWS'):
            assert queued, 'no review checkpoint for queued arrows'
            if reply == 'yes':
                reply = 'y'
        # Wait for readline so the terminal driver does not consume EOF first.
        if reply == 'eof':
            while termios.tcgetattr(fd)[3] & termios.ICANON and time.monotonic() < deadline:
                time.sleep(0.01)
        os.write(fd, b'\x04' if reply == 'eof' else (reply + '\n').encode())
        answered = True
_, status = os.waitpid(pid, 0)
os.close(fd)
sys.exit(os.waitstatus_to_exitcode(status))
