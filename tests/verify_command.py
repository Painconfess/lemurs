"""Completed exits survive cleanup permission errors; incomplete checks do not."""
from pathlib import Path
import signal
import sys
import tempfile
from unittest.mock import Mock, patch

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d


with tempfile.TemporaryDirectory() as temporary:
    directory = Path(temporary)
    evidence = directory / 'verify.log'
    for status in (0, 23):
        for denied in (signal.SIGTERM, signal.SIGKILL):
            process = Mock(pid=12345)
            process.wait.return_value = status
            events = []

            def killpg(pid, sig):
                assert pid == process.pid
                events.append(sig)
                if sig == denied:
                    raise PermissionError('injected denial')

            with evidence.open('wb') as log, patch.object(d.subprocess, 'Popen', return_value=process), \
                    patch.object(d.os, 'killpg', side_effect=killpg), patch.object(d, 'progress', side_effect=events.append):
                assert d.verify_command(directory, f'exit {status}', log, evidence) == status
            warning = evidence.read_text().splitlines()[-1]
            assert all(value in warning for value in ('Warning:', '12345', 'injected denial', f'retained exit status {status}'))
            assert events[-2] == warning
            assert f'{"passed" if status == 0 else "failed"} (exit status {status})' in events[-1]
            assert [event for event in events if isinstance(event, int)] == (
                [signal.SIGTERM] if denied == signal.SIGTERM else [signal.SIGTERM, signal.SIGKILL])

    process = Mock(pid=12345)
    process.wait.return_value = 0
    with evidence.open('wb') as log, patch.object(d.subprocess, 'Popen', return_value=process), \
            patch.object(d.os, 'killpg', side_effect=ProcessLookupError), patch.object(d, 'progress'):
        assert d.verify_command(directory, 'true', log, evidence) == 0

    for error, wait_result in ((PermissionError('denied before exit'), KeyboardInterrupt()),
                               (RuntimeError('unexpected cleanup error'), 0)):
        process.wait.side_effect = [wait_result]
        with evidence.open('wb') as log, patch.object(d.subprocess, 'Popen', return_value=process), \
                patch.object(d.os, 'killpg', side_effect=error), patch.object(d, 'progress') as progress:
            try:
                d.verify_command(directory, 'true', log, evidence)
            except type(error) as caught:
                assert caught is error
            else:
                raise AssertionError('cleanup error was suppressed')
            assert not any('passed' in call.args[0] for call in progress.call_args_list)
            assert 'retained exit status' not in evidence.read_text()

print('verification cleanup preserves captured exits and propagates uncaptured or unexpected errors')
