"""Focused terminal rendering checks, including follower pipes and final replay."""
import errno
import locale
import os
from pathlib import Path
import pty
import select
import subprocess
import signal
import re
import sys
import time
import tempfile

source = Path(os.environ['LEMURS']).read_text().rsplit('\nmain "$@"', 1)[0]
messages = [
    'Plan: colors',
    'Mort attempt 1/2 for task 1/1: T001 - Test',
    'Mort outcome: done',
    'Julien review outcome: revise',
    'Clover review outcome: escalate',
    'Maurice replan outcome: blocked',
    'Mort session finished: status success, elapsed 2s, input 12 345',
    'Run summary: completed in 2s; sessions: 1',
    'Prerequisite wait (no retry consumed): backend blocked: /plain/path',
    'Prerequisites ready; resuming colors/T001: backend blocked',
    'Mort (codex) usage limit; waiting until tomorrow to resume.',
    'Report: /plain/path',
    'Mort outcome: unknown',
    'Automatic commit: failed during verification; task remains pending',
    'Waiting for CI (pending; 42s elapsed) on the exact colleague PR head: /plain/path',
    'Julien feedback: blocked appears in ordinary explanation',
]
for role in ['Mort', 'Julien', 'Clover', 'Maurice']:
    messages.extend([
        f'{role} session started: claude (model: example, reasoning effort: medium)',
        f'{role} session finished: status success, elapsed 2s, input 12 345',
    ])
stamped = [re.sub(r'^(Mort|Julien|Clover|Maurice) session (started|finished):',
                  r'\1 session \2 [14:08:47]:', message) for message in messages]
fixture = '''
CLOCK=14:08:47
date() {
  if [ "$1" = '+%H:%M:%S' ]; then printf '%s\\n' "$CLOCK"; else command date "$@"; fi
}
RUN_EVENT_FILE="$TEST_EVENTS"
while IFS= read -r message; do run_lifecycle "$message"; done <"$TEST_MESSAGES"
run_event_emit transcript 'Mort outcome: blocked is provider narration'
warn 'blocked warning /plain/path'
'''
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    (root / 'messages').write_text('\n'.join(messages) + '\n')
    script = root / 'fixture.sh'
    script.write_text(source + '\n' + fixture)

    def run(stdout_tty=True, stderr_tty=True, extra=None, body=fixture, status=0):
        script.write_text(source + '\n' + body + '\nRUN_EVENT_FILE=\"\"\n')
        env = dict(os.environ, TERM='xterm-256color', NO_COLOR='', LC_ALL='C',
                   TEST_EVENTS=str(root / 'events'), TEST_MESSAGES=str(root / 'messages'))
        for key, value in (extra or {}).items():
            if value is None:
                env.pop(key, None)
            else:
                env[key] = value
        (root / 'events').write_text('')
        masters, slaves = zip(pty.openpty(), pty.openpty())
        try:
            proc = subprocess.Popen(['bash', str(script)], env=env, start_new_session=True,
                                    stdout=slaves[0] if stdout_tty else subprocess.PIPE,
                                    stderr=slaves[1] if stderr_tty else subprocess.PIPE)
            fds = [masters[0] if stdout_tty else proc.stdout.fileno(),
                   masters[1] if stderr_tty else proc.stderr.fileno()]
            buffers = [bytearray(), bytearray()]
            active = list(fds)
            deadline = time.monotonic() + 20
            while active:
                if time.monotonic() > deadline:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()
                    raise AssertionError(f'terminal fixture timed out: {buffers}')
                ready = select.select(active, [], [], 0.1)[0]
                if not ready and proc.poll() is not None:
                    break
                for fd in ready:
                    try:
                        data = os.read(fd, 65536)
                    except OSError as error:
                        if error.errno != errno.EIO:
                            raise
                        data = b''
                    if data:
                        buffers[fds.index(fd)].extend(data)
                    else:
                        active.remove(fd)
            proc.wait(timeout=2)
            result = [data.decode().replace('\r\n', '\n') for data in buffers]
            assert proc.returncode == status, result
            assert '\x1b' not in (root / 'events').read_text()
            return result
        finally:
            for fd in (*masters, *slaves):
                os.close(fd)

    colored, warning = run()
    esc = '\x1b['
    assert esc + '1mPlan: colors' in colored, repr(colored)
    for role, code in [('Mort', 36), ('Julien', 34), ('Clover', 35), ('Maurice', 1)]:
        assert f'{esc}{code}m{role}{esc}0m' in colored
        for event in ['started', 'finished']:
            assert f'{esc}{code}m{role}{esc}0m session {event} {esc}90m[14:08:47]{esc}0m: ' in colored
    assert (root / 'events').read_text().splitlines()[:-1] == [
        'lifecycle\t' + message for message in stamped]
    for value, code in [('done', 32), ('revise', 33), ('escalate', 31), ('blocked', 31), ('success', 32), ('completed', 32)]:
        assert f'{esc}{code}m{value}{esc}0m' in colored
    assert f'{esc}33mPrerequisite wait (no retry consumed){esc}0m: backend blocked: /plain/path' in colored
    assert f'{esc}32mPrerequisites ready{esc}0m; resuming colors/T001: backend blocked' in colored
    assert 'elapsed 2s, input 12 345\n' in colored
    assert 'Report: /plain/path\n' in colored
    assert ' outcome: unknown\n' in colored
    assert f'Automatic commit: {esc}31mfailed{esc}0m during verification; task remains pending' in colored
    assert f'{esc}33mWaiting for CI{esc}0m (pending; 42s elapsed)' in colored
    assert 'feedback: blocked appears in ordinary explanation\n' in colored
    assert f'{esc}33mlemurs: warning:{esc}0m blocked warning /plain/path' in warning
    unset_out, _ = run(extra={'NO_COLOR': None})
    assert unset_out == colored
    for extra in [{'TERM': None}, {'TERM': ''}, {'TERM': 'dumb'}, {'NO_COLOR': '1'}]:
        out, err = run(extra=extra)
        assert esc not in out + err
        assert out == '\n'.join(stamped) + '\n'
    out, err = run(False, True)
    assert esc not in out and esc in err
    out, err = run(True, False)
    assert esc in out and esc not in err
    out, err = run(False, False)
    assert esc not in out + err
    assert out == '\n'.join(stamped) + '\n'
    # Both the piped live renderer and redirected final snapshot retain styling.
    replay = fixture + '''
CLOCK=23:59:59
printf 'REPLAY\\n'
render_run_events 1 <"$RUN_EVENT_FILE" | cat
printf 'CAPTURE\\n'
FOLLOW_TEMP_DIR=$(mktemp -d)
tail() {
  if [ "$1" = -n ]; then head -n 3 "$4"; else command tail "$@"; fi
}
follow_owner_active() { kill -0 "$FOLLOW_TAIL_PID" 2>/dev/null; }
follow_capture "$RUN_EVENT_FILE" "$$" 1
'''
    out, _ = run(body=replay)
    direct, rest = out.split('REPLAY\n')
    streamed, captured = rest.split('CAPTURE\n')
    assert direct == colored
    assert streamed == captured == colored + 'Mort outcome: blocked is provider narration\n'
    for locale_name in ['en_US.UTF-8', 'fi_FI.UTF-8']:
        previous_locale = locale.setlocale(locale.LC_ALL)
        try:
            locale.setlocale(locale.LC_ALL, locale_name)
        except locale.Error:
            print(f'SKIP: {locale_name} is unavailable')
            continue
        finally:
            locale.setlocale(locale.LC_ALL, previous_locale)
        out, _ = run(body=replay, extra={'LC_ALL': locale_name})
        direct, rest = out.split('REPLAY\n')
        streamed, captured = rest.split('CAPTURE\n')
        assert direct == colored, (locale_name, repr(direct))
        assert streamed == captured == colored + 'Mort outcome: blocked is provider narration\n', locale_name
        out, _ = run(False, False, extra={'LC_ALL': locale_name})
        assert out == '\n'.join(stamped) + '\n', locale_name
        print(f'Timestamp colors, replay, and plain output passed: {locale_name}')
    out, _ = run(body=fixture + '\nrender_run_events 0 <"$RUN_EVENT_FILE"\n')
    assert out == colored * 2

    (root / 'history').mkdir()
    out, _ = run(False, False, body='''
plan_dir=${TEST_EVENTS%/*}
RUN_EVENT_FILE=$TEST_EVENTS
analysis_event 'The second review found the same unchecked path.'
analysis_event 'Knowledge: unchanged. Human decision needed: Yes'
analysis_event 'Wording: Verify both paths.'
run_event_emit transcript 'provider narration'
render_run_events 0 <"$RUN_EVENT_FILE"
render_run_events 0 <"$plan_dir/history/analysis.events"
''')
    assert out.splitlines() == ['The second review found the same unchecked path.',
                                'Knowledge: unchanged. Human decision needed: Yes',
                                'Wording: Verify both paths.'] * 3
    out, _ = run(False, False, body=fixture + '''
CLOCK=14:09:36
run_lifecycle 'Julien session finished: status 0, elapsed 49s'
''')
    assert out.endswith('Julien session finished [14:09:36]: status 0, elapsed 49s\n')
    assert 'Julien session started [14:08:47]:' in out
    legacy = 'Julien session finished: status success, elapsed 2s'
    out, _ = run(body='printf "lifecycle\\t%s\\n" "$TEST_LEGACY" | render_run_events 0',
                 extra={'TEST_LEGACY': legacy})
    assert re.sub(r'\x1b\[[0-9;]*m', '', out) == legacy + '\n'
    assert f'{esc}32msuccess{esc}0m' in out
    assert '[14:' not in out and esc + '90m' not in out
    out, err = run(body='die "failed /plain/path"', status=1)
    assert err == f'{esc}31mlemurs:{esc}0m failed /plain/path\n'
print('Terminal colors, plain fallbacks, stored events, recovery waits, and replay passed')
