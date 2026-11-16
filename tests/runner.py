"""Exercise the real runner with cheap stand-ins, never the full suite."""
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

from schedule import assign

original = Path(sys.argv[1]).resolve()
source = original.read_text()
registration = re.compile(r'^run_test "([^"]+)" .+$', re.M)
names = registration.findall(source)
assert names and len(names) == len(set(names))
env = {key: value for key, value in os.environ.items()
       if not key.startswith(('TEST_', 'LEMURS_TEST_', 'RUNNER_'))}
estimates = json.loads(original.with_name('durations.json').read_text())
assert assign(['a', 'b', 'c', 'd'], 2, {'a': 10, 'b': 6, 'c': 4, 'd': 2}) == {
    'a': 0, 'b': 1, 'c': 1, 'd': 0}
assert assign(['unknown', 'a', 'b'], 2, {'a': 10, 'b': 2}) == {'a': 0, 'unknown': 1, 'b': 1}
assert assign(['b', 'a'], 2, {}) == assign(['a', 'b'], 2, {})

with tempfile.TemporaryDirectory(prefix='lemurs-runner-') as directory:
    root = Path(directory)
    tests = root / 'tests'
    tests.mkdir()
    runner = tests / 'run.sh'
    for filename in ('schedule.py', 'durations.json'):
        shutil.copyfile(original.with_name(filename), tests / filename)
    standins = registration.sub(r'run_test "\1" test "\1" != "${RUNNER_FAIL_NAME:-}"', source)
    runner.write_text(standins)
    report = root / 'report.json'
    env['TEST_TIMING_REPORT'] = str(report)

    def check(expected, settings=None, failed=0):
        result = subprocess.run(['bash', str(runner)], env=dict(env, **(settings or {})),
                                capture_output=True, text=True, timeout=30)
        assert result.returncode == bool(failed), result.stdout + result.stderr
        actual = re.findall(r'^(?:\[worker \d+\] )?test: (.*)$', result.stdout, re.M)
        assert sorted(actual) == sorted(expected), (actual, expected)
        records = json.loads(report.read_text())
        assert sorted(row['name'] for row in records) == sorted(expected)
        assert sum(row['outcome'] == 'failed' for row in records) == failed
        assert all(row['seconds'] >= 0 for row in records)
        if int((settings or {}).get('TEST_JOBS', '1')) == 1:
            assert actual == expected
            assert result.stdout.endswith(f'\n{len(expected) - failed} passed; {failed} failed\n')
        return actual

    check(names)
    check(names, {'TEST_JOBS': '4'})
    check(names, {'TEST_JOBS': '4', 'RUNNER_FAIL_NAME': names[0]}, 1)
    check(names, {'TEST_SHARD_INDEX': '0', 'TEST_SHARD_COUNT': '1'})
    owners = assign(names, 20, estimates)
    selected = []
    for index in range(20):
        settings = {'TEST_SHARD_INDEX': str(index), 'TEST_SHARD_COUNT': '20', 'TEST_JOBS': '1'}
        owned = [name for name in names if owners[name] == index]
        selected.extend(check(owned, settings))
        check([name for name in owned if 'Mort' in name], dict(settings, TEST_FILTER='Mort'))
    assert sorted(selected) == sorted(names)
    for jobs in ('1', '4'):
        check([name for name in names if 'Mort' in name], {'TEST_FILTER': 'Mort', 'TEST_JOBS': jobs})
        check([], {'TEST_FILTER': 'no such group', 'TEST_JOBS': jobs})
    check(names, {'RUNNER_FAIL_NAME': names[0]}, 1)
    check([], {'TEST_SHARD_INDEX': str(2**63 - 2), 'TEST_SHARD_COUNT': str(2**63 - 1)})
    invalid = [{key: value} for key in ('TEST_JOBS', 'TEST_SHARD_INDEX', 'TEST_SHARD_COUNT')
               for value in ('', '-1', '+1', '1.5', 'abc', '1+1', ' 1', '01', '08', str(2**63), '9' * 100)]
    invalid += [{'TEST_JOBS': '0'}, {'TEST_SHARD_COUNT': '0'}, {'TEST_SHARD_INDEX': '1'},
                {'TEST_SHARD_INDEX': '20', 'TEST_SHARD_COUNT': '20'},
                {'TEST_JOBS': '4', 'TEST_SHARD_INDEX': '0'},
                {'TEST_JOBS': '4', 'TEST_SHARD_COUNT': '1'}]
    marker = root / 'setup-attempted'
    mktemp = root / 'mktemp'
    mktemp.write_text('#!/bin/sh\ntouch "$SETUP_MARKER"\nexit 99\n')
    mktemp.chmod(0o755)
    for settings in invalid:
        result = subprocess.run(['bash', str(runner)], capture_output=True, text=True, timeout=10,
                                env=dict(env, PATH=str(root) + os.pathsep + env['PATH'],
                                         SETUP_MARKER=str(marker), **settings))
        assert result.returncode == 1 and 'TEST_' in result.stderr, (settings, result)
        assert not marker.exists()

    samples = root / 'samples.json'
    samples.write_text(json.dumps([dict(name=names[0], seconds=2, outcome='passed'),
                                   dict(name=names[0], seconds=4, outcome='passed'),
                                   dict(name=names[0], seconds=99, outcome='failed')]))
    subprocess.run([sys.executable, str(tests / 'schedule.py'), 'refresh', str(samples)], check=True)
    refreshed = json.loads((tests / 'durations.json').read_text())
    assert refreshed[names[0]] == 3
    (tests / 'durations.json').write_text(json.dumps(estimates))

    # Four stand-ins overlap only when explicitly requested; each gets private state.
    prefix = source[:source.index('\nrun_test "')]
    probe = root / 'probe.py'
    probe.write_text('''import json, os, pathlib, subprocess, sys, time
root = pathlib.Path(os.environ['RUNNER_PROBES'])
identity = sys.argv[1]
child = subprocess.Popen(['sleep', '60'], start_new_session=True) if os.environ.get('RUNNER_CANCEL') else None
row = dict(start=time.monotonic(), pid=os.getpid(), child=child.pid if child else None,
           home=os.environ['HOME'], tmp=os.environ['TMPDIR'], state=os.environ['XDG_STATE_HOME'])
(root / identity).write_text(json.dumps(row))
if child: child.wait()
else: time.sleep(0.3)
row['end'] = time.monotonic()
(root / identity).write_text(json.dumps(row))
''')
    runner.write_text(prefix + '\n' + '\n'.join(
        f'run_test "probe {i}" python3 "{probe}" {i}' for i in range(4)) + '\n[ "$FAIL_COUNT" -eq 0 ]\n')
    probes = root / 'probes'
    probes.mkdir()
    for jobs in ('1', '4'):
        subprocess.run(['bash', str(runner)], env=dict(env, TEST_JOBS=jobs, RUNNER_PROBES=str(probes)),
                       check=True, stdout=subprocess.DEVNULL, timeout=20)
        rows = [json.loads((probes / str(i)).read_text()) for i in range(4)]
        if jobs == '1':
            assert all(rows[i]['end'] <= rows[i+1]['start'] for i in range(3))
        else:
            assert max(row['start'] for row in rows) < min(row['end'] for row in rows)
            for key in ('home', 'tmp', 'state'):
                assert len({row[key] for row in rows}) == 4
        for path in probes.iterdir():
            path.unlink()
    for sig in (signal.SIGINT, signal.SIGTERM):
        child = subprocess.Popen(['bash', str(runner)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 env=dict(env, TEST_JOBS='4', RUNNER_PROBES=str(probes), RUNNER_CANCEL='1'))
        try:
            deadline = time.monotonic() + 10
            while len(list(probes.iterdir())) < 4 and time.monotonic() < deadline:
                time.sleep(0.05)
            assert len(list(probes.iterdir())) == 4
            rows = [json.loads(path.read_text()) for path in probes.iterdir()]
            child.send_signal(sig)
            output = child.communicate(timeout=10)[0]
            assert child.returncode == 128 + sig, output
            records = json.loads(report.read_text())
            assert len(records) == 4 and all(row['outcome'] == 'interrupted' for row in records), records
            for row in rows:
                assert not Path(row['tmp']).exists(), row
                for pid in (row['pid'], row['child']):
                    result = subprocess.run(['ps', '-p', str(pid), '-o', 'stat='], capture_output=True, text=True)
                    assert not result.stdout.strip() or result.stdout.strip().startswith('Z'), (pid, result.stdout)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
        for path in probes.iterdir():
            path.unlink()

print(f'Verified sequential/parallel execution, balancing, isolation and cancellation for {len(names)} groups')
