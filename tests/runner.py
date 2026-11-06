"""Exercise the real shell runner with cheap stand-ins for every test group."""

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


source = Path(sys.argv[1]).read_text()
registration = re.compile(r'^run_test "([^"]+)" .+$', re.M)
names = registration.findall(source)
assert names and len(names) == len(set(names))
# Keep setup, selection, execution and summary intact; avoid recursive/full runs.
source = registration.sub(
    r'run_test "\1" test "\1" != "${RUNNER_FAIL_NAME:-}"', source
)
env = {key: value for key, value in os.environ.items()
       if key not in ("TEST_FILTER", "TEST_SHARD_INDEX", "TEST_SHARD_COUNT", "RUNNER_FAIL_NAME")}

with tempfile.TemporaryDirectory(prefix="lemurs-runner-") as directory:
    root = Path(directory)
    runner = root / "run.sh"
    runner.write_text(source)

    def check(expected, settings=None, failed=0):
        result = subprocess.run(
            ["bash", str(runner)], env=dict(env, **(settings or {})),
            capture_output=True, text=True, timeout=10,
        )
        assert result.returncode == bool(failed), result.stdout + result.stderr
        actual = re.findall(r"^test: (.*)$", result.stdout, re.M)
        assert actual == expected, (actual, expected)
        assert result.stdout.endswith(
            f"\n{len(expected) - failed} passed; {failed} failed\n"
        ), result.stdout
        return actual

    check(names)
    check(names, {"TEST_SHARD_INDEX": "0", "TEST_SHARD_COUNT": "1"})
    check(names[::20], {"TEST_SHARD_COUNT": "20"})
    check(names, {"TEST_SHARD_INDEX": "0"})
    selected = []
    for index in range(20):
        settings = {"TEST_SHARD_INDEX": str(index), "TEST_SHARD_COUNT": "20"}
        owned = names[index::20]
        selected.extend(check(owned, settings))
        check([name for name in owned if "Mort" in name],
              dict(settings, TEST_FILTER="Mort"))
        check(owned, dict(settings, RUNNER_FAIL_NAME=owned[0]), failed=1)
        check(owned, dict(settings, RUNNER_FAIL_NAME=names[(index + 1) % 20]))
    assert sorted(selected) == sorted(names)  # Exhaustive and non-overlapping.
    check([name for name in names if "Mort" in name], {"TEST_FILTER": "Mort"})
    check([], {"TEST_FILTER": "no such test group"})
    check([], {"TEST_SHARD_INDEX": str(len(names)), "TEST_SHARD_COUNT": str(len(names) + 1)})

    # Invalid settings must fail before setup even attempts to create its temp dir.
    marker = root / "setup-attempted"
    mktemp = root / "mktemp"
    mktemp.write_text('#!/bin/sh\ntouch "$SETUP_MARKER"\nexit 99\n')
    mktemp.chmod(0o755)
    invalid = [
        {key: value}
        for key in ("TEST_SHARD_INDEX", "TEST_SHARD_COUNT")
        for value in ("", "-1", "+1", "1.5", "abc", "1+1", " 1", "01", "08",
                      "9223372036854775808", "18446744073709551616", "9" * 100)
    ]
    invalid += [
        {"TEST_SHARD_COUNT": "0"},
        {"TEST_SHARD_INDEX": "1"},
        {"TEST_SHARD_INDEX": "20", "TEST_SHARD_COUNT": "20"},
        {"TEST_SHARD_INDEX": "21", "TEST_SHARD_COUNT": "20"},
    ]
    for settings in invalid:
        result = subprocess.run(
            ["bash", str(runner)],
            env=dict(env, PATH=str(root) + os.pathsep + env["PATH"],
                     SETUP_MARKER=str(marker), **settings),
            capture_output=True, text=True, timeout=10,
        )
        assert result.returncode == 1, (settings, result.stdout, result.stderr)
        assert "TEST_SHARD" in result.stderr, (settings, result.stderr)
        assert not marker.exists(), settings

print(f"Verified runner assignment and accounting for {len(names)} groups across 20 shards")
