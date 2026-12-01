"""Deterministic duration balancing and isolated local test workers (stdlib only)."""
import json
import os
from pathlib import Path
import re
import selectors
import signal
import statistics
import subprocess
import sys
import tempfile
import time

ESTIMATES = Path(__file__).with_name('durations.json')


def assign(names, count, durations):
    fallback = statistics.median(durations.values()) if durations else 1
    loads = [0.0] * min(count, max(1, len(names)))
    owners = {}
    for name in sorted(names, key=lambda name: (-durations.get(name, fallback), name)):
        shard = min(range(len(loads)), key=lambda index: (loads[index], index))
        owners[name] = shard
        loads[shard] += durations.get(name, fallback)
    return owners


def setting(name, default):
    value = os.environ.get(name, str(default))
    if not re.fullmatch(r'0|[1-9][0-9]*', value) or int(value) > 2**63 - 1:
        raise ValueError(f'{name} must be a non-negative decimal integer within the shell integer range')
    return int(value)


def run(runner):
    jobs = setting('TEST_JOBS', 1)
    count = setting('TEST_SHARD_COUNT', 1)
    index = setting('TEST_SHARD_INDEX', 0)
    if jobs < 1 or count < 1 or index >= count:
        raise ValueError('Require TEST_JOBS > 0, TEST_SHARD_COUNT > 0 and 0 <= TEST_SHARD_INDEX < TEST_SHARD_COUNT')
    if jobs > 1 and any(key in os.environ for key in ('TEST_SHARD_INDEX', 'TEST_SHARD_COUNT')):
        raise ValueError('TEST_SHARD selection cannot be combined with TEST_JOBS > 1')
    names = re.findall(r'^run_test "([^"]+)" .+$', runner.read_text(), re.M)
    owners = assign(names, count if jobs == 1 else jobs, json.loads(ESTIMATES.read_text()))
    jobs = min(jobs, max(1, len(names)))
    children = []
    interrupted = 0

    def stop(signum, frame):
        nonlocal interrupted
        interrupted = signum

    previous = {sig: signal.signal(sig, stop) for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
    report = Path(os.environ.get('TEST_TIMING_REPORT', 'test-timings.json')).resolve()
    records = []
    started = {}
    try:
        with tempfile.TemporaryDirectory(prefix='lemurs-workers-') as directory:
            root = Path(directory)
            streams = selectors.DefaultSelector()
            for worker in range(jobs):
                if interrupted:
                    break
                selected = [name for name in names if owners[name] == (index if jobs == 1 else worker)
                            and os.environ.get('TEST_FILTER', '') in name]
                home = root / str(worker)
                home.mkdir()
                selection = home / 'groups'
                selection.write_text('\n'.join(selected) + '\n')
                env = dict(os.environ, TEST_JOBS='1', LEMURS_TEST_SELECTION=str(selection),
                           LEMURS_TEST_TIMINGS=str(home / 'timings'), TMPDIR=str(home), HOME=str(home))
                child = subprocess.Popen(['bash', str(runner)], env=env, start_new_session=True,
                                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                children.append(child)
                streams.register(child.stdout, selectors.EVENT_READ, worker)
            finished_before_cancel = set()
            deadline = None
            descendants = set()
            buffers = {worker: b"" for worker in range(jobs)}
            while streams.get_map() or any(child.poll() is None for child in children) or descendants:
                if interrupted and deadline is None:
                    deadline = time.monotonic() + 5
                    # A signalled provider can return to its worker before the worker receives TERM.
                    for timing in root.glob('*/timings'):
                        finished_before_cancel.update(line.split('\t', 2)[-1] for line in timing.read_text().splitlines())
                    # Providers may start their own sessions, outside the worker group.
                    table = subprocess.check_output(['ps', '-axo', 'pid=,ppid='], text=True)
                    parents = {int(pid): int(parent) for pid, parent in
                               (line.split() for line in table.splitlines())}
                    descendants = {child.pid for child in children}
                    while True:
                        found = {pid for pid, parent in parents.items() if parent in descendants}
                        if found <= descendants:
                            break
                        descendants.update(found)
                    for pid in descendants:
                        try:
                            os.kill(pid, signal.SIGTERM)
                        except ProcessLookupError:
                            pass
                    for child in children:
                        try:
                            os.killpg(child.pid, signal.SIGTERM)
                        except ProcessLookupError:
                            pass
                if descendants:
                    statuses = subprocess.run(['ps', '-p', ','.join(map(str, descendants)),
                                               '-o', 'pid=,stat='], capture_output=True, text=True, check=False)
                    descendants = {int(pid) for pid, status in
                                   (line.split() for line in statuses.stdout.splitlines())
                                   if not status.startswith('Z')}
                if deadline is not None and time.monotonic() >= deadline:
                    for pid in descendants:
                        try:
                            os.kill(pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                    if descendants and time.monotonic() > deadline + 5:
                        raise RuntimeError(f'Worker children survived cancellation: {sorted(descendants)}')
                    for child in children:
                        try:
                            os.killpg(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                for key, _ in streams.select(0.1):
                    data = os.read(key.fileobj.fileno(), 65536)
                    buffers[key.data] += data
                    lines = buffers[key.data].split(b'\n')
                    buffers[key.data] = lines.pop()
                    if not data:
                        if buffers[key.data]:
                            lines.append(buffers[key.data])
                        streams.unregister(key.fileobj)
                        key.fileobj.close()
                    prefix = f'[worker {key.data + 1}] ' if jobs > 1 else ''
                    for line in lines:
                        text = line.decode(errors='replace')
                        if text.startswith('test: '):
                            started[text[6:]] = time.monotonic()
                        print(prefix + text, flush=True)
            for child in children:
                child.wait()
            streams.close()
            for timing in sorted(root.glob('*/timings')):
                for line in timing.read_text().splitlines():
                    elapsed, outcome, name = line.split('\t', 2)
                    if interrupted and name not in finished_before_cancel:
                        outcome = 'interrupted'
                    records.append(dict(name=name, seconds=int(elapsed), outcome=outcome))
            completed = {row['name'] for row in records}
            for name, start in started.items():
                if name not in completed:
                    records.append(dict(name=name, seconds=round(time.monotonic() - start, 3),
                                        outcome='interrupted' if interrupted else 'aborted'))
            report.write_text(json.dumps(records, indent=2) + '\n')
            if jobs > 1:
                print(f"Workers: {sum(child.returncode == 0 for child in children)} passed; "
                      f"{sum(child.returncode != 0 for child in children)} failed")
            return 128 + interrupted if interrupted else int(any(child.returncode for child in children))
    finally:
        for child in children:
            if child.poll() is None:
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                child.wait()
        for sig, handler in previous.items():
            signal.signal(sig, handler)


def main():
    if sys.argv[1] == 'refresh':
        durations = json.loads(ESTIMATES.read_text())
        samples = {}
        for filename in sys.argv[2:]:
            for record in json.loads(Path(filename).read_text()):
                if record['outcome'] == 'passed':
                    samples.setdefault(record['name'], []).append(record['seconds'])
        durations.update({name: round(statistics.median(values), 3) for name, values in samples.items()})
        ESTIMATES.write_text(json.dumps(durations, indent=2, sort_keys=True) + '\n')
        return 0
    return run(Path(sys.argv[1]).resolve())


if __name__ == '__main__':
    try:
        sys.exit(main())
    except ValueError as error:
        print(error, file=sys.stderr)
        sys.exit(1)
