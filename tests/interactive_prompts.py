"""Check file prompt delivery using the shell runner's provider mock."""

import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time


sys.dont_write_bytecode = True
from retained_execution import retained_execution

binary, repo, home = map(Path, sys.argv[1:])
log = Path(os.environ["MOCK_LOG"])
knowledge = repo / ".lemurs/knowledge.md"
knowledge.write_text('CONTEXT_START\n' + 'Complete evidence: "quotes", \\paths, café 🐒.\n' * 5000 + 'CONTEXT_END\n')
assert knowledge.stat().st_size > 131072
with (repo / ".git/info/exclude").open("a") as stream:
    stream.write("\n/.codex/\n")
env = dict(os.environ, HOME=str(home), MOCK_EXPECT_FILE_PROMPT=str(knowledge))


def run(*args, settings=None, status=0, input=None):
    result = subprocess.run([str(binary), *args], cwd=repo,
                            env=dict(env, **(settings or {})), input=input,
                            capture_output=True, text=True, timeout=60)
    assert result.returncode == status, (args, result.returncode, result.stdout, result.stderr)
    return result.stdout + result.stderr


def cleaned():
    files = [Path(line.split("=", 1)[1]) for line in log.read_text().splitlines()
             if line.startswith("PROMPT_FILE=")]
    assert all(not path.exists() for path in files), files
    assert not list(home.rglob("lemurs-interactive*"))
    assert not list(home.rglob("lemurs-prompt-inspection*"))
    assert not (repo / ".lemurs/.lock").exists()


def until(predicate, processes):
    deadline = time.monotonic() + 30
    while not predicate():
        assert all(process.poll() is None for process in processes)
        assert time.monotonic() < deadline, "interactive checkpoint not reached"
        time.sleep(0.02)


for provider in ("codex", "claude"):
    for role in ("maurice", "mort"):
        run("config", "set", role + "-agent", provider)
        config_home = home / (provider + " " + role + " config")
        config_home.mkdir()
        originals = {"config.toml": 'model = "existing-model"\n', "auth.json": '{"credential":"preserved"}\n'}
        for name, text in originals.items():
            (config_home / name).write_text(text)
        settings = dict(CODEX_HOME=str(config_home), TMPDIR=str(home), MOCK_INTERACTIVE_INPUT="terminal-kept")
        # Success and failure both read the entire prompt without consuming terminal input.
        for failure in (0, 7, 130):
            log.write_text("")
            if role == "maurice":
                run("maurice", "--new", f"{provider}-meeting-{failure}",
                    settings=dict(settings, MOCK_EXIT=str(failure)), status=failure,
                    input="terminal-kept\n")
            else:
                output = home / "mort-output"
                with output.open("w") as stream:
                    process = subprocess.Popen([str(binary), "mort", "large-context", "--interactive", "--max-retries", "0"],
                                               cwd=repo, env=dict(env, **settings, MOCK_EXIT=str(failure), MOCK_OUTCOME="blocked"),
                                               stdin=subprocess.PIPE, stdout=stream, stderr=subprocess.STDOUT, text=True)
                try:
                    process.stdin.write("terminal-kept\n")
                    process.stdin.flush()
                    until(lambda: "DONE=" in log.read_text(), [process])
                    if failure == 0:
                        time.sleep(0.1)
                        process.stdin.write("blocked\n")
                        process.stdin.flush()
                    process.stdin.close()
                    assert process.wait(timeout=30) == {0: 3, 7: 4, 130: 130}[failure], output.read_text()
                except AssertionError as error:
                    raise AssertionError((provider, role, failure, output.read_text(), log.read_text()[-2000:])) from error
                finally:
                    if process.poll() is None:
                        process.terminate()
                        process.wait(timeout=15)
                reports = list((repo / ".lemurs/plans/large-context/runs").glob("*.md"))
                if failure:
                    assert any(f"Provider exit status: {failure}." in report.read_text() for report in reports), [report.read_text() for report in reports]
                else:
                    assert reports
                retained_execution(repo, "large-context")
            assert "CONTEXT_END" in log.read_text()
            assert "TERMINAL_INPUT=terminal-kept" in log.read_text()
            cleaned()
            for name, text in originals.items():
                assert (config_home / name).read_text() == text

        # Handled interruption while a provider is still alive must remove its file.
        ready, release = home / "signal.ready", home / "signal.release"
        for path in (ready, release):
            path.unlink(missing_ok=True)
        args = ["maurice", "--new", provider + "-signal"] if role == "maurice" else ["mort", "large-context", "--interactive"]
        with (home / "signal-output").open("w") as stream:
            process = subprocess.Popen([str(binary), *args], cwd=repo,
                                       env=dict(env, CODEX_HOME=str(config_home), TMPDIR=str(home), MOCK_READY_FILE=str(ready), MOCK_RELEASE_FILE=str(release)),
                                       stdin=subprocess.DEVNULL, stdout=stream, stderr=subprocess.STDOUT)
        try:
            until(ready.exists, [process])
            process.send_signal(signal.SIGTERM)
            release.touch()
            assert process.wait(timeout=30) == 130, (home / "signal-output").read_text()
        finally:
            release.touch()
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=15)
        cleaned()
        if role == "mort":
            retained_execution(repo, "large-context")

run("config", "set", "maurice-agent", "codex")
run("config", "set", "mort-agent", "codex")
for role in ("maurice", "mort"):
    args = ["maurice", "--new", "prep-" + role] if role == "maurice" else ["mort", "large-context", "--interactive"]
    for index, (settings, diagnostic) in enumerate((
        ({"MOCK_CODEX_VERSION": "0.133.9"}, "0.134.0 or later"),
        ({"MOCK_CODEX_VERSION": "unknown"}, "0.134.0 or later"),
        ({"MOCK_CODEX_INSPECTION": "unavailable"}, "cannot inspect Codex"),
        ({"MOCK_CODEX_INSPECTION": "invalid"}, "complete Lemurs prompt"),
        ({"MOCK_CODEX_INSPECTION": "user"}, "complete Lemurs prompt"),
        ({"MOCK_CODEX_INSPECTION": "truncated"}, "complete Lemurs prompt"),
        ({"CODEX_HOME": str(knowledge)}, "cannot create private Codex"),
    )):
        if role == "maurice":
            args = ["maurice", "--new", f"prep-maurice-{index}"]
        log.write_text("")
        output = run(*args, settings=settings, status=1 if role == "maurice" else 5, input="")
        assert diagnostic in output, (args, settings, output)
        assert "VISIBLE=" not in log.read_text()
        cleaned()
        if role == "mort":
            retained_execution(repo, "large-context")
    project_config = repo / ".codex/config.toml"
    project_config.parent.mkdir(exist_ok=True)
    project_config.write_text('developer_instructions = "project override"\n')
    try:
        if role == "maurice":
            args = ["maurice", "--new", "prep-project-override"]
        log.write_text("")
        output = run(*args, status=1 if role == "maurice" else 5, input="")
        assert "project configuration overrides" in output, (role, args, output)
        assert "VISIBLE=" not in log.read_text()
        cleaned()
        if role == "mort":
            retained_execution(repo, "large-context")
    finally:
        project_config.unlink()
        project_config.parent.rmdir()

# Fail Claude's prompt allocation specifically, after normal planning setup.
fail_bin = home / "fail-bin"
fail_bin.mkdir()
real_mktemp = subprocess.check_output(["sh", "-c", "command -v mktemp"], text=True).strip()
wrapper = fail_bin / "mktemp"
wrapper.write_text('#!/bin/sh\ncase "$*" in *lemurs-interactive.*) exit 1 ;; esac\nexec "' + real_mktemp + '" "$@"\n')
wrapper.chmod(0o755)
for role in ("maurice", "mort"):
    run("config", "set", role + "-agent", "claude")
    args = ["maurice", "--new", "claude-prep"] if role == "maurice" else ["mort", "large-context", "--interactive"]
    log.write_text("")
    assert "cannot create private Claude" in run(*args, settings={"PATH": str(fail_bin) + os.pathsep + env["PATH"]}, status=1 if role == "maurice" else 5, input="")
    assert "VISIBLE=" not in log.read_text()
    cleaned()

# Concurrent meetings use distinct profiles in the same existing configuration home.
run("config", "set", "maurice-agent", "codex")
config_home = home / "shared config"
config_home.mkdir()
processes, releases = [], []
try:
    for index in range(2):
        ready, release = home / f"concurrent-{index}.ready", home / f"concurrent-{index}.release"
        releases.append(release)
        with (home / f"concurrent-{index}.output").open("w") as stream:
            process = subprocess.Popen([str(binary), "maurice", "--new", f"concurrent-{index}"], cwd=repo,
                                       env=dict(env, CODEX_HOME=str(config_home), MOCK_WAIT_ROLE="maurice", MOCK_READY_FILE=str(ready), MOCK_RELEASE_FILE=str(release)),
                                       stdin=subprocess.DEVNULL, stdout=stream, stderr=subprocess.STDOUT)
        processes.append(process)
        until(ready.exists, processes)
    profiles = list(config_home.glob("lemurs-interactive-*.config.toml"))
    assert len(profiles) == 2
    for index, profile in enumerate(profiles):
        text = json.loads(profile.read_text().split(" = ", 1)[1])
        assert knowledge.read_text().rstrip("\n") in text
        assert profile.stat().st_mode & 0o777 == 0o600
    releases[0].touch()
    assert processes[0].wait(timeout=30) == 0
    assert len(list(config_home.glob("*.config.toml"))) == 1
    releases[1].touch()
    assert processes[1].wait(timeout=30) == 0
    cleaned()
finally:
    for release in releases:
        release.touch()
    for process in processes:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=15)

print("Verified large private prompts, terminal input, cleanup, config preservation and concurrent profiles")
