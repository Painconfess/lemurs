"""Behavior checks using the source CLI and tests/run.sh's existing provider mock."""

import concurrent.futures
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import signal
import shutil
import subprocess
import sys
import time
from unittest.mock import patch


BINARY = str(Path(sys.argv[1]).resolve())
BASE = Path(sys.argv[2])
CASE = sys.argv[3]
BASE.mkdir(parents=True)
ENV = dict(os.environ, HOME=str(BASE / "home"))
Path(ENV["HOME"]).mkdir()
LOG = Path(ENV["MOCK_LOG"])
POLL_LOG = BASE / "prerequisite-polls"
POLL_LOG.touch()
poll_bin = BASE / "poll-bin"
poll_bin.mkdir()
real_sleep = shutil.which("sleep")
assert real_sleep
sleep_wrapper = poll_bin / "sleep"
sleep_wrapper.write_text('''#!/bin/sh
if [ "$*" = 5 ]; then
  printf '%s\\n' "$PWD" >>"$LEMURS_TEST_POLL_LOG"
  set -- 0.5
fi
exec "$LEMURS_TEST_REAL_SLEEP" "$@"
''')
sleep_wrapper.chmod(0o755)
ENV.update(PATH=str(poll_bin) + os.pathsep + ENV["PATH"],
           LEMURS_TEST_POLL_LOG=str(POLL_LOG), LEMURS_TEST_REAL_SLEEP=real_sleep)


sys.dont_write_bytecode = True
from retained_execution import retained_execution

def poll_count(root):
    return POLL_LOG.read_text().splitlines().count(str(root))


def run(root, *args, status=0, env=None, input=None, expect_wait=True):
    if args[0] == "mort" and status == 2 and expect_wait:
        process = subprocess.Popen([BINARY, *args], cwd=str(root), env=dict(ENV, **(env or {})),
                                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        return wait_or_error(process)
    result = subprocess.run([BINARY, *args], cwd=str(root), env=dict(ENV, **(env or {})), input=input, capture_output=True, text=True, timeout=60 if status == 2 else None)
    assert result.returncode == status, f"{root.name}: {' '.join(args)}: expected {status}, got {result.returncode}\n{result.stdout}\n{result.stderr}"
    return result.stdout + result.stderr


def wait_or_error(process):
    deadline = time.monotonic() + 120
    try:
        while time.monotonic() < deadline:
            try:
                stdout, stderr = process.communicate(timeout=0.1)
                assert process.returncode == 2, (process.returncode, stdout, stderr)
                return stdout + stderr
            except subprocess.TimeoutExpired as error:
                output = (error.output or b'').decode()
                if 'Prerequisite wait (no retry consumed)' in output:
                    process.send_signal(signal.SIGTERM)
                    stdout, stderr = process.communicate(timeout=15)
                    assert process.returncode == 130, (process.returncode, stdout, stderr)
                    return stdout + stderr
        raise AssertionError('neither prerequisite waiting nor immediate rejection observed')
    finally:
        if process.poll() is None:
            process.terminate()
            process.communicate(timeout=15)


def repo(name):
    root = BASE / name
    root.mkdir()
    subprocess.run(["git", "init", "-q", "-b", "master", str(root)], check=True)
    run(root, "init")
    for role in ("maurice", "mort", "julien", "clover"):
        run(root, "config", "set", role + "-agent", "codex")
    for key, value in (("user.name", "Test"), ("user.email", "test@example.invalid")):
        subprocess.run(["git", "-C", str(root), "config", key, value], check=True)
    (root / "backend-setup.md").write_text("BACKEND_ONLY_PITFALL: seed the tenant after migration; a restart does not seed it.\nExact command: ./tools/seed-tenant\n")
    (root / ".git/info/exclude").write_text("\n".join("/" + name for name in (
        "rejected-candidate.md", "new-constraint.md", "notice.md", "goal-revision.md",
        "message.txt", "proposal.md", "setup-question.md", "provisional.md", "diagnosis.md",
        "review-finding.md", "retrospective-finding.md")) + "\n")
    subprocess.run(["git", "-C", str(root), "add", ".gitignore", "backend-setup.md"], check=True)
    subprocess.run(["git", "-C", str(root), "commit", "-qm", "baseline"], check=True)
    remote = BASE / name / ".lemurs/example/project.git"
    subprocess.run(["git", "init", "-q", "--bare", str(remote)], check=True)
    subprocess.run(["git", "-C", str(root), "remote", "add", "origin", str(remote)], check=True)
    subprocess.run(["git", "-C", str(root), "push", "-q", "origin", "master"], check=True)
    return root


def active(root, name, tasks=1):
    run(root, "maurice", "--new", name, env={"MOCK_ACTION": "activate", "MOCK_PLAN_TASKS": str(tasks)})


def planfile(root, name):
    return root / ".lemurs/plans" / name / "plan.md"


def checkout(root):
    return json.loads((root / ".lemurs/project.json").read_text())["id"]


def revision(root, name, text, status=0):
    proposed = root / ".lemurs/mock-candidate.md"
    text = re.sub(r"^- Tasks: .*$", "- Tasks: " + " ".join(re.findall(r"^### (T\d{3}) ", text, re.M)), text, flags=re.M)
    proposed.write_text(text)
    return run(root, "maurice", name, status=status, env={"MOCK_ACTION": "approve_existing", "MOCK_COORDINATION_CANDIDATE": str(proposed)})


def task_field(text, task, field, value):
    pattern = rf"(^### {task} \[[^]]+\] [^\n]+\n)"
    return re.sub(pattern, lambda found: found[0] + f"- {field}:\n  - {value}\n", text, flags=re.M)


def definition(target, target_plan, ref="api@1", prerequisites="Run seed-tenant before integration tests."):
    return f"""#### {ref}
- Recipient: client/{checkout(target)}/{target_plan}/mort
- Contract: POST /accounts returns an account ID.
- Prerequisites: {prerequisites}
- Pitfalls: A missing tenant looks like an authentication failure; restarting does not seed it.
- Environment: Local port 8080; run ./tools/seed-tenant then ./tools/test-accounts.
- Verification limits: Local API only; no deployment or running infrastructure is asserted.
- Evidence:
  - backend-setup.md

"""


def coordinate_source(root, target, name="api", target_plan="client", tasks=1):
    (root / "backend-setup.md").write_text("BACKEND_ONLY_PITFALL: seed the tenant after migration; a restart does not seed it.\nExact command: ./tools/seed-tenant\n")
    text = planfile(root, name).read_text()
    text = text.replace("## Tasks", "## Handoffs\n\n" + definition(target, target_plan) + "## Tasks")
    text = task_field(text, "T001", "Produces", "api@1")
    revision(root, name, text)


def coordinate_client(root, source, name="client", source_plan="api", task="T001", level="reviewed"):
    text = planfile(root, name).read_text()
    revision(root, name, task_field(text, task, "Requires", f"backend/{checkout(source)}/{source_plan}/api@1 {level}"))


def pair(source_tasks=1, client_tasks=1):
    source, client = repo("backend space"), repo("client space")
    active(source, "api", source_tasks)
    active(client, "client", client_tasks)
    run(source, "config", "connect", str(client), "--as", "client", "--self-as", "backend")
    coordinate_source(source, client)
    return source, client


def records(root, kind=None):
    result = []
    for path in (root / ".lemurs/messages/outbox").glob("*.md"):
        item = json.loads(path.read_text().splitlines()[2][8:])
        if kind is None or item["kind"] == kind:
            result.append((path, item))
    return result


def unlocked(root, name):
    assert not (root / ".lemurs/.lock").exists()
    assert not (root / ".lemurs/.locks/plans" / name).exists()
    assert not (root / ".lemurs/.messages.lock").exists()


def waiting(root, name, role, retries="5", **extra):
    token = BASE / (name + "-" + role + "-" + str(time.time_ns()))
    ready, release = token.with_suffix(".ready"), token.with_suffix(".release")
    process = subprocess.Popen([BINARY, "mort", name, "--max-retries", retries], cwd=str(root), env=dict(ENV, MOCK_WAIT_ROLE=role, MOCK_READY_FILE=str(ready), MOCK_RELEASE_FILE=str(release), **extra), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    deadline = time.monotonic() + 120
    try:
        while not ready.exists():
            assert process.poll() is None, process.communicate()
            assert time.monotonic() < deadline, "provider did not reach boundary"
            time.sleep(0.02)
    except BaseException:
        release.touch()
        process.terminate()
        process.communicate(timeout=15)
        raise
    return process, release


def finish(process, release, status, timeout=120):
    release.touch()
    if status == 2:
        return wait_or_error(process)
    stdout, stderr = process.communicate(timeout=timeout)
    assert process.returncode == status, (process.returncode, stdout, stderr)
    return stdout + stderr


def until(predicate, process=None):
    deadline = time.monotonic() + 120
    while not predicate():
        if process:
            assert process.poll() is None, process.communicate()
        assert time.monotonic() < deadline, "checkpoint was not reached"
        time.sleep(0.05)


def start_mort(root, name, *args, retries="0", **env):
    output = BASE / f"{name}-{time.time_ns()}.output"
    with output.open("w") as stream:
        process = subprocess.Popen([BINARY, "mort", *args, "--max-retries", retries], cwd=str(root),
                                   env=dict(ENV, **env), stdout=stream, stderr=subprocess.STDOUT, text=True)
    return process, output


def deployment_pair():
    source, client = pair(source_tasks=2)
    text = planfile(source, "api").read_text().replace("## Tasks", definition(client, "client", "deployment@1") + "## Tasks")
    text = text.replace("### T002 [pending] Implement the second objective", "### T002 [pending] Deploy and verify backend health")
    text = task_field(text, "T002", "Produces", "deployment@1")
    # The source contract explicitly promises deployment, including verification.
    start = text.index("#### deployment@1")
    text = text[:start] + text[start:].replace("POST /accounts returns an account ID.", "Deploy backend and verify its health endpoint.", 1).replace("Local API only; no deployment or running infrastructure is asserted.", "Deployed health endpoint verified.", 1)
    revision(source, "api", text)
    return source, client


def compact():
    source, client = pair()
    run(source, "mort", "api")
    body = source / "message.txt"
    body.write_text("Inspect the retained backend evidence.")
    evidence = source / "notice.md"
    evidence.write_text("LARGE_ATTACHMENT_MARKER " * 48000)
    send = ("messages", "send", "client", "client", "all", "--from-plan", "api",
            "--subject", "Deployment evidence", "--body-file", str(body))
    baseline = run(client, "messages", "inbox", "client", "mort", "--summary")
    key = run(source, *send, "--evidence", str(evidence)).strip()
    retained = planfile(client, "client").parent / "messages" / (key + ".md")
    summary = run(client, "messages", "inbox", "client", "mort", "--summary")
    assert str(retained) in summary and "notice.md" in summary and len(summary) - len(baseline) < 1200
    assert evidence.read_text() in run(client, "messages", "show", key)
    assert evidence.read_text() in run(client, "messages", "inbox", "client")
    proposed = client / "proposal.md"
    proposed.write_text(task_field(planfile(client, "client").read_text(), "T001", "Requires",
                                  f"backend/{checkout(source)}/api/api@1 reviewed"))
    LOG.write_text("")
    run(client, "maurice", "client", status=1, env={"MOCK_COORDINATION_CANDIDATE": str(proposed),
                                                   "MOCK_PREREQUISITE_REVIEW": "revise"})
    assert "api@1 reviewed" in planfile(client, "client").with_name("revision.md").read_text()
    run(client, "maurice", "client", env={"MOCK_ACTION": "approve_existing"})
    run(client, "mort", "client")
    for marker in ("--- Living plan ---", "--- Julien prerequisite review ---", "Execute exactly this one task in a fresh"):
        prompts = [segment for segment in LOG.read_text().split("PROVIDER=") if marker in segment]
        assert prompts, marker
        for prompt in prompts:
            assert retained.name in prompt and "LARGE_ATTACHMENT_MARKER" not in prompt, (marker, len(prompt), [line for line in prompt.splitlines() if line.startswith("Retained file:")])
    assert "status: completed" in planfile(client, "client").read_text()


def activation():
    source, client = deployment_pair()
    rejection = "T001 must require the reviewed backend deployment before rebuilding the frontend."
    LOG.write_text("")
    run(client, "maurice", "--new", "incident", status=1, env={
        "MOCK_ACTION": "activate", "MOCK_PLAN_DECISION": "Rebuild only after the backend is deployed and verified.",
        "MOCK_PREREQUISITE_REVIEW": "revise", "MOCK_PREREQUISITE_FEEDBACK": rejection})
    draft = planfile(client, "incident")
    assert "lemurs: 5" in draft.read_text() and "status: draft" in draft.read_text()
    assert "Requires" not in draft.read_text() and not (draft.parent / "history/activation.md").exists()
    prompt = LOG.read_text()
    assert "every affected task" in prompt and "implementation-only" in prompt and "without requiring unfinished implementations" in prompt
    assert "Rebuild only after" in prompt and checkout(source) in prompt
    LOG.write_text("")
    run(client, "maurice", "incident", env={"MOCK_ACTION": "save"})
    assert rejection in LOG.read_text()
    original = planfile(client, "client").read_bytes()
    candidate = client / "rejected-candidate.md"
    candidate.write_text(original.decode().replace("## Decisions", "## Decisions\n- Rebuild only after backend deployment."))
    run(client, "maurice", "client", status=1, env={"MOCK_COORDINATION_CANDIDATE": str(candidate), "MOCK_PREREQUISITE_REVIEW": "revise", "MOCK_PREREQUISITE_FEEDBACK": rejection})
    assert planfile(client, "client").read_bytes() == original
    assert "status: draft" in planfile(client, "client").with_name("revision.md").read_text()
    # Structurally invalid references are rejected even by an approving mock.
    incident_text = draft.read_text()
    for ref, diagnostic in (("missing@1", "missing handoff"), ("deployment@1", "different recipient")):
        text = task_field(incident_text.replace("status: draft", "status: active"), "T001", "Requires", f"backend/{checkout(source)}/api/{ref} reviewed")
        candidate.write_text(text)
        output = run(client, "maurice", "incident", status=1, env={"MOCK_COORDINATION_CANDIDATE": str(candidate)})
        assert diagnostic in output
    # Invalid outgoing recipients must fail before publishing an active plan.
    source_before = planfile(source, "api").read_text()
    invalid_recipient = definition(client, "client", "bad-recipient@1").replace(checkout(client), "0" * 32)
    assert "stale identity" in revision(source, "api", source_before.replace("## Tasks", invalid_recipient + "## Tasks"), status=1)
    assert planfile(source, "api").read_text() == source_before
    # A definition without a reviewed producer cannot satisfy a reviewed gate.
    text = planfile(source, "api").read_text().replace("## Tasks", definition(client, "client", "orphan@1") + "## Tasks")
    revision(source, "api", text)
    assert "missing producer" in revision(client, "client", task_field(original.decode(), "T001", "Requires", f"backend/{checkout(source)}/api/orphan@1 reviewed"), status=1)
    # Model rejects an implementation-only substitute for an explicit deployment gate.
    candidate.write_text(task_field(original.decode(), "T001", "Requires", f"backend/{checkout(source)}/api/api@1 reviewed").replace("## Decisions", "## Decisions\n- Wait for verified deployment before rebuilding."))
    run(client, "maurice", "client", status=1, env={"MOCK_COORDINATION_CANDIDATE": str(candidate), "MOCK_PREREQUISITE_REVIEW": "revise"})
    assert planfile(client, "client").read_bytes() == original
    # The correct unfinished deployment producer can activate.
    text = task_field(original.decode(), "T001", "Requires", f"backend/{checkout(source)}/api/deployment@1 reviewed")
    candidate.write_text(text)
    backend = planfile(source, "api")
    for change in ("unrelated", "producer status", "verification", "message"):
        ready, release = BASE / (change + ".ready"), BASE / (change + ".release")
        process = subprocess.Popen([BINARY, "maurice", "client"], cwd=str(client), env=dict(ENV,
            MOCK_COORDINATION_CANDIDATE=str(candidate), MOCK_WAIT_ROLE="prerequisites",
            MOCK_READY_FILE=str(ready), MOCK_RELEASE_FILE=str(release)),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            until(ready.exists, process)
            before = backend.read_text()
            if change == "message":
                notice = source / "new-constraint.md"
                notice.write_text("Rebuild only after the deployed health endpoint is verified.")
                run(source, "messages", "send", "client", "client", "maurice", "--from-plan", "api", "--subject", "Scheduling constraint", "--body-file", str(notice))
            else:
                if change == "unrelated":
                    after = before.replace("### T001 [pending]", "### T001 [done]")
                    after = re.sub(r"^updated: .*$", "updated: 2099-12-31T23:59:59Z", after, flags=re.M)
                elif change == "producer status":
                    after = before.replace("### T002 [pending]", "### T002 [review]")
                else:
                    heading = before.index("### T002 ")
                    after = before[:heading] + before[heading:].replace("- Verify: ", "- Verify: Check deployment health first. ", 1)
                assert after != before
                backend.write_text(after)
            if change in ("unrelated", "producer status"):
                finish(process, release, 0)
                approved = planfile(client, "client").read_bytes()
                assert b"status: active" in approved and b"/deployment@1 reviewed" in approved
                assert not records(source, "reviewed")
            else:
                assert "changed during prerequisite review" in finish(process, release, 1)
                assert planfile(client, "client").read_bytes() == approved
        finally:
            release.touch()
            if process.poll() is None:
                process.terminate()
                process.communicate(timeout=10)
    candidate.write_bytes(approved)
    run(client, "maurice", "client", status=1, env={"MOCK_COORDINATION_CANDIDATE": str(candidate), "MOCK_PREREQUISITE_EXIT": "17"})
    assert planfile(client, "client").read_bytes() == approved
    config = client / ".lemurs/config"
    settings = config.read_text()
    for key, value in (("julien_agent", "unsupported"), ("julien_model", ""), ("julien_reasoning_effort", "unsupported")):
        config.write_text(re.sub(rf"^{key}=.*$", f"{key}={value}", settings, flags=re.M))
        output = run(client, "maurice", "client", status=1, env={"MOCK_ACTION": "approve_existing"})
        assert key in output and "Julien session started" not in output
        assert planfile(client, "client").read_bytes() == approved
    config.write_text(settings)
    config.write_text(re.sub(r"^julien_agent=.*\n", "", config.read_text(), flags=re.M))
    run(client, "maurice", "client", status=1, env={"MOCK_ACTION": "approve_existing"})
    assert planfile(client, "client").read_bytes() == approved
    assert any("Configure julien_agent" in path.read_text() for path in (planfile(client, "client").parent / "reviews").glob("*prerequisites*"))
    run(client, "config", "set", "julien-agent", "claude")
    config.write_text(re.sub(r"^clover_agent=.*\n", "", config.read_text(), flags=re.M))
    LOG.write_text("")
    run(client, "maurice", "client", env={"MOCK_ACTION": "approve_existing"})
    assert "PROVIDER=claude" in LOG.read_text()
    candidate_path = planfile(client, "client").with_name("revision.md")
    run(client, "maurice", "client", status=1, env={"MOCK_ACTION": "approve_existing", "MOCK_JULIEN_FILE": str(candidate_path)})
    assert planfile(client, "client").read_bytes() != b"" and "julien-mutation" not in planfile(client, "client").read_text()
    assert "status: draft" in candidate_path.read_text()


def live_waiting():
    source, client = deployment_pair()
    database = repo("database")
    active(database, "schema")
    run(database, "config", "connect", str(source), "--as", "client", "--self-as", "database")
    coordinate_source(database, source, name="schema", target_plan="api")
    revision(source, "api", task_field(planfile(source, "api").read_text(), "T002", "Requires", f"database/{checkout(database)}/schema/api@1 reviewed"))
    text = task_field(planfile(client, "client").read_text(), "T001", "Requires", f"backend/{checkout(source)}/api/api@1 reviewed\n  - backend/{checkout(source)}/api/deployment@1 reviewed")
    revision(client, "client", text)
    LOG.write_text("")
    process, output = start_mort(client, "client", "--latest")
    follower = waiter = None
    try:
        until(lambda: "Prerequisite wait" in output.read_text(), process)
        assert not LOG.read_text()
        unlocked(source, "api")
        assert "locked" in run(client, "mort", "client", status=4)
        follower = subprocess.Popen([BINARY, "follow"], cwd=str(client), env=ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        polls = poll_count(client)
        until(lambda: poll_count(client) >= polls + 2, process)
        assert output.read_text().count("Prerequisite wait") == 1
        stop_output = BASE / "prerequisite-stop.output"
        with stop_output.open("w") as stream:
            waiter = subprocess.Popen([BINARY, "stop", "client"], cwd=client, env=ENV,
                                      stdout=stream, stderr=subprocess.STDOUT)
        until(lambda: "deployment@1 reviewed" in stop_output.read_text(), waiter)
        started = time.monotonic()
        process.send_signal(signal.SIGINT)
        assert process.wait(timeout=4) == 130 and time.monotonic() - started < 4
        assert waiter.wait(timeout=4) != 0
        unlocked(client, "client")
        follower.terminate()
        stdout, stderr = follower.communicate(timeout=10)
        assert "Prerequisite wait" in stdout + stderr and "deployment@1 reviewed" in stdout + stderr
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=10)
        if waiter and waiter.poll() is None:
            waiter.terminate()
            waiter.wait(timeout=10)
        if follower and follower.poll() is None:
            follower.terminate()
            follower.communicate(timeout=10)
    LOG.write_text("")
    process, output = start_mort(client, "client", "client")
    ready, release = BASE / "deployment-review.ready", BASE / "deployment-review.release"
    backend = None
    try:
        until(lambda: "Prerequisite wait" in output.read_text(), process)
        backend, backend_output = start_mort(source, "api", "api", MOCK_WAIT_ROLE="julien-review", MOCK_WAIT_TASK="T002", MOCK_READY_FILE=str(ready), MOCK_RELEASE_FILE=str(release))
        until(lambda: "Prerequisite wait" in backend_output.read_text(), backend)
        notice = source / "notice.md"
        notice.write_text("Deployment is ready (ordinary notification).")
        run(source, "messages", "send", "client", "client", "all", "--from-plan", "api", "--subject", "Deployment", "--body-file", str(notice))
        polls = poll_count(client)
        until(lambda: poll_count(client) >= polls + 2, process)
        assert "Work only on client T001" not in LOG.read_text()
        run(database, "mort", "schema", "--max-retries", "0")
        until(ready.exists, backend)
        assert "Work only on client T001" not in LOG.read_text()
        assert not any(item["proof"]["ref"] == "deployment@1" for _, item in records(source, "reviewed"))
        release.touch()
        assert backend.wait(timeout=120) == 0, backend_output.read_text()
        assert process.wait(timeout=120) == 0, output.read_text()
        assert "resuming client/T001" in output.read_text()
        assert "status: completed" in planfile(client, "client").read_text()
        unlocked(client, "client")
        retained_execution(source, "api")
        retained_execution(client, "client")
        connection = client / ".lemurs/connections/backend.json"
        original_connection = connection.read_text()
        connection.write_text(original_connection.replace(checkout(source), "0" * 32))
        assert "stale identity" in run(client, "mort", "client", status=2, expect_wait=False)
        connection.write_text(original_connection)
        run(source, "mort", "api", status=3, env={"MOCK_OUTCOME": "blocked"})
        assert "blocked producer work" in run(client, "mort", "client", status=2, expect_wait=False)
        unlocked(client, "client")
    finally:
        release.touch()
        for child in (backend, process):
            if child and child.poll() is None:
                child.terminate()
                child.wait(timeout=10)


def live_boundaries():
    source, client = pair()
    coordinate_client(client, source)
    run(source, "mort", "api")
    for boundary in ("mort", "julien-review", "clover-review", "revision-review", "final-review"):
        if "status: completed" in planfile(client, "client").read_text():
            retained_execution(client, "client")
        extra = {"MOCK_REVIEW_SEQUENCE": "replan,approve", "MOCK_STATE_DIR": str(BASE / "revision-state")} if boundary == "revision-review" else {}
        implementation = client / "implementation" / boundary
        delivery = json.loads((planfile(client, "client").parent / "delivery.json").read_text())
        before = (delivery['commits'][-1]['head'] if delivery['commits'] else delivery['start']).encode() + b"\n"
        LOG.write_text("")
        process, release = waiting(client, "client", boundary, retries="1" if boundary == "revision-review" else "0", MOCK_IMPLEMENT_DIR=str(implementation), **extra)
        try:
            at_boundary = subprocess.check_output(["git", "-C", str(client), "rev-parse", "HEAD"])
            retained_execution(source, "api")
            release.touch()
            events = client / f".lemurs/.run-events.autonomous.{process.pid}"
            until(lambda: events.exists() and "Prerequisite wait" in events.read_text(), process)
            text = planfile(client, "client").read_text()
            assert ("T001 [done]" if boundary == "final-review" else "T001 [pending]") in text
            assert "status: active" in text
            assert subprocess.check_output(["git", "-C", str(client), "rev-parse", "HEAD"]) == at_boundary
            if boundary != "final-review":
                assert at_boundary == before
            assert not (planfile(client, "client").parent / "history/completion.md").exists()
            run(source, "mort", "api")
            output = finish(process, release, 0)
            assert "resuming client/" in output
            if boundary != "mort":
                assert "Readiness evidence changed" in output
            assert "status: completed" in planfile(client, "client").read_text()
            if boundary == "clover-review":
                assert "restarting code approvals (no retry consumed)" in output
                assert LOG.read_text().count("--- Julien task review ---") >= 2
            unlocked(client, "client")
            assert subprocess.check_output(["git", "-C", str(client), "rev-parse", "HEAD"]) != before
        finally:
            release.touch()
            if process.poll() is None:
                process.terminate()
                process.communicate(timeout=10)


def blocker_recovery():
    source, client = pair(source_tasks=2)
    coordinate_client(client, source)
    scenarios = (
        ("guided", "revise", "blocker-review", "1", "blocked,done", 0),
        ("replanned", "replan", "revision-review", "1", "blocked,done", 0),
        ("publication", "revise", "julien-review", "1", "blocked,done", 0),
        ("escalated", "escalate", "blocker-review", "1", "blocked", 3),
        ("exhausted", "revise", "blocker-review", "1", "blocked", 3),
        ("zero-revise", "revise", "blocker-review", "0", "blocked,done", 3),
    )
    for index, (scenario, review, boundary, budget, outcomes, status) in enumerate(scenarios):
        print(f"  blocker recovery: {scenario}", flush=True)
        if index:
            retained_execution(source, "api")
            retained_execution(client, "client")
        if scenario == "replanned":
            # A blocker before the handoff's actual producer must also wait.
            text = planfile(source, "api").read_text().replace("- Produces:\n  - api@1\n", "")
            revision(source, "api", task_field(text, "T002", "Produces", "api@1"))
        published = len(records(source, "reviewed"))
        backend, release = waiting(source, "api", boundary, retries=budget,
            MOCK_STATE_DIR=str(BASE / scenario), MOCK_OUTCOME_SEQUENCE_T001=outcomes,
            MOCK_BLOCKER_REVIEW=review, MOCK_REPLAN_ACTION="pending")
        consumer = None
        try:
            assert backend.poll() is None
            for lock in (".lemurs/.lock/pid", ".lemurs/.locks/plans/api/pid"):
                assert (source / lock).read_text().strip() == str(backend.pid)
            LOG.write_text("")
            if scenario == "guided":
                assert "still handling blocked work" in run(client, "mort", "client", status=2)
                unlocked(client, "client")
            consumer, output = start_mort(client, "client", "client")
            polls = poll_count(client)
            until(lambda: poll_count(client) >= polls + 3, consumer)
            assert "no retry consumed" in output.read_text()
            if boundary != "julien-review":
                assert "still handling blocked work" in output.read_text()
            assert "PROMPT=" not in LOG.read_text(), "waiting launched provider work"
            assert "T001 [pending]" in planfile(client, "client").read_text()
            assert len(records(source, "reviewed")) == published
            if scenario == "guided":
                consumer.send_signal(signal.SIGINT)
                assert consumer.wait(timeout=4) == 130
                unlocked(client, "client")
                consumer, output = start_mort(client, "client", "client")
                until(lambda: "still handling blocked work" in output.read_text(), consumer)
            backend_output = finish(backend, release, status, timeout=240)
            assert consumer.wait(timeout=120) == (2 if status else 0), output.read_text()
            unlocked(source, "api")
            unlocked(client, "client")
            if status:
                assert "blocked producer work" in output.read_text()
                assert "Work only on client T001" not in LOG.read_text()
                assert "T001 [pending]" in planfile(client, "client").read_text()
                assert len(records(source, "reviewed")) == published
                if scenario != "escalated":
                    assert "Review retry limit exhausted" in backend_output
            else:
                assert len(records(source, "reviewed")) == published + 1
                assert "resuming client/T001" in output.read_text()
                assert "status: completed" in planfile(client, "client").read_text()
                if review == "replan":
                    assert "Blocker recovery approved" in backend_output
        finally:
            release.touch()
            for child in (backend, consumer):
                if child and child.poll() is None:
                    child.terminate()
                    child.communicate(timeout=15)


def blocker_ownership():
    source, client = pair()
    coordinate_client(client, source)
    run(source, "mort", "api", status=3, env={"MOCK_OUTCOME": "blocked"})
    spec = importlib.util.spec_from_file_location("coordination", Path(BINARY).parent.parent / "lib/coordination.py")
    coordination = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(coordination)
    sys.path.insert(0, str(Path(BINARY).parent.parent / "lib"))
    os.environ["LEMURS_COORD_BIN"] = BINARY
    locks = [source / relative for relative in (".lemurs/.lock/pid", ".lemurs/.locks/plans/api/pid")]
    live = str(os.getpid())
    dead = subprocess.Popen([real_sleep, "0"])
    dead.wait()

    def owners(repository_owner, plan_owner):
        for path, owner in zip(locks, (repository_owner, plan_owner)):
            path.parent.mkdir(parents=True, exist_ok=True)
            if owner is None:
                path.unlink(missing_ok=True)
            else:
                path.write_text(owner + "\n")

    def check(expected, diagnostic):
        try:
            coordination.check(client, "client", "T001")
        except coordination.Invalid as error:
            assert type(error) is expected and diagnostic in str(error), str(error)
        else:
            raise AssertionError("blocked work became ready")

    for repo_owner, plan_owner in ((None, None), (live, None), (None, live),
                                  (str(dead.pid), str(dead.pid)), (live, str(dead.pid))):
        owners(repo_owner, plan_owner)
        check(coordination.Invalid, "blocked producer work")
    # A repository lock plus an unrelated plan lock is not this source execution.
    owners(live, None)
    unrelated = source / ".lemurs/.locks/plans/unrelated/pid"
    unrelated.parent.mkdir()
    unrelated.write_text(live + "\n")
    check(coordination.Invalid, "blocked producer work")
    unrelated.unlink()
    unrelated.parent.rmdir()
    owners(live, live)
    check(coordination.Pending, "still handling blocked work")
    # A readable connected checkout may execute under another Unix user.
    with patch.object(coordination.os, "kill", side_effect=PermissionError), \
         patch.object(coordination.os, "getuid", return_value=os.getuid() + 1):
        check(coordination.Pending, "still handling blocked work")
    # Missing owners can change while the terminal decision is being made.
    with patch.object(coordination, "source_execution", side_effect=[([None, None], False), ([os.getpid()] * 2, True)]):
        check(coordination.Pending, "execution ownership changed")
    # Every lock is validated even when its counterpart is missing.
    for index in (0, 1):
        owners(None, None)
        lock = locks[index]
        for malformed in ("", "0", "-1", "abc", live + "\n123", "2147483648", "9" * 40):
            lock.write_text(malformed)
            check(coordination.Invalid, "execution lock owner")
        lock.unlink()
        lock.symlink_to(planfile(source, "api"))
        check(coordination.Invalid, "symbolic links")
        lock.unlink()
        lock.mkdir()
        check(coordination.Invalid, "unsafe execution lock owner")
        lock.rmdir()
        os.mkfifo(lock)
        check(coordination.Invalid, "unsafe execution lock owner")
        lock.unlink()
        lock.parent.rmdir()
        lock.parent.symlink_to(planfile(source, "api").parent, target_is_directory=True)
        check(coordination.Invalid, "symbolic links")
        lock.parent.unlink()
    owners(None, None)
    for path in locks:
        path.parent.rmdir()
    # Compare the whole snapshot, including text outside coordination fields.
    requirement = f"backend/{checkout(source)}/api/api@1 reviewed"
    stale = coordination.source_contract(client, "client", requirement)
    source_plan = planfile(source, "api")
    original = source_plan.read_text()
    source_plan.write_text(original.replace("T001 [blocked] ", "T001 [blocked] Updated "))
    with patch.object(coordination, "source_contract", return_value=stale):
        check(coordination.Pending, "source plan or execution ownership changed")
    source_plan.write_text(original)

    # Active recovery must not hide an invalid contract further up the chain.
    database = repo("database")
    active(database, "schema")
    run(database, "config", "connect", str(source), "--as", "client", "--self-as", "database")
    coordinate_source(database, source, name="schema", target_plan="api")
    revision(source, "api", task_field(planfile(source, "api").read_text(), "T001", "Requires",
        f"database/{checkout(database)}/schema/api@1 reviewed"))
    owners(live, live)
    db_plan = planfile(database, "schema")
    original = db_plan.read_text()
    db_plan.write_text(original.replace("POST /accounts", "GET /accounts"))
    check(coordination.Invalid, "unapproved coordination changes")
    db_plan.write_text(original)
    owners(None, None)
    for path in locks:
        path.parent.rmdir()
    # The same ownership rule applies to transitive blockers.
    revision(source, "api", planfile(source, "api").read_text().replace("T001 [blocked]", "T001 [pending]"))
    run(database, "mort", "schema", status=3, env={"MOCK_OUTCOME": "blocked"})
    db_locks = [database / relative for relative in (".lemurs/.lock/pid", ".lemurs/.locks/plans/schema/pid")]
    for path in db_locks:
        path.parent.mkdir(parents=True)
        path.write_text(live + "\n")
    check(coordination.Pending, "database/schema/T001")
    for path in db_locks:
        path.unlink()
        path.parent.rmdir()
    check(coordination.Invalid, "blocked producer work database/schema/T001")
    revision(database, "schema", db_plan.read_text().replace("T001 [blocked]", "T001 [pending]"))
    run(database, "mort", "schema")
    run(source, "mort", "api", status=3, env={"MOCK_OUTCOME": "blocked"})
    requirement = f"backend/{checkout(source)}/api/api@1 reviewed"
    stale = coordination.source_contract(client, "client", requirement)
    revision(source, "api", planfile(source, "api").read_text().replace("T001 [blocked]", "T001 [pending]"))
    run(source, "mort", "api")
    # Recovery published and released its locks between the snapshot and ownership reads.
    current_contract = coordination.source_contract
    with patch.object(coordination, "source_contract", side_effect=lambda root, name, item, **options:
                      stale if root == client else current_contract(root, name, item, **options)):
        check(coordination.Pending, "source plan or execution ownership changed")
    assert coordination.check(client, "client", "T001")


def final_replan_order():
    source, client = pair()
    coordinate_client(client, source, level="spec")
    candidate = client / "goal-revision.md"
    text = planfile(client, "client").read_text().replace("status: active", "status: draft").replace("T001 [pending]", "T001 [done]")
    for task, title in (("T002", "Prepare the independent client check"), ("T003", "Check the delivered backend")):
        text += f"""### {task} [pending] {title}
- TDD: exception
- Change: {title}.
- Approach:
  - Run the focused check and record its result.
- Done when: The check passes.
- Verify: Run the focused check.
"""
    text = text.replace("- Tasks: T001\n", "- Tasks: T001 T002 T003\n")
    candidate.write_text(task_field(text, "T003", "Requires", f"backend/{checkout(source)}/api/api@1 reviewed"))
    output = BASE / "goal-replan.output"
    with output.open("w") as stream:
        process = subprocess.Popen([BINARY, "mort", "client", "--max-retries", "1"], cwd=str(client),
            env=dict(ENV, MOCK_COORDINATION_CANDIDATE=str(candidate), MOCK_FINAL_REVIEW_SEQUENCE="replan,approve", MOCK_STATE_DIR=str(BASE / "goal-review-state")),
            stdout=stream, stderr=subprocess.STDOUT, text=True)
    try:
        until(lambda: "Prerequisite wait" in output.read_text() or process.poll() is not None)
        assert "Prerequisite wait" in output.read_text(), output.read_text()
        current = planfile(client, "client").read_text()
        assert "T002 [done]" in current and "T003 [pending]" in current, output.read_text()
        run(source, "mort", "api")
        assert process.wait(timeout=120) == 0, output.read_text()
        assert "status: completed" in planfile(client, "client").read_text()
        unlocked(client, "client")
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=15)


def revision_publication():
    # The spec handoff's evidence comes from a later task, so its publication waits. An applied review revision
    # stays applied: it is not reported as invalid and re-proposed into its own read-only history.
    source, client = repo("backend space"), repo("client space")
    active(source, "api")
    active(client, "client")
    run(source, "config", "connect", str(client), "--as", "client", "--self-as", "backend")
    text = planfile(source, "api").read_text()
    text = text.replace("## Tasks", "## Handoffs\n\n" + definition(client, "client").replace("backend-setup.md", "later-setup.md") + "## Tasks")
    assert "handoff publication needs correction" in revision(source, "api", task_field(text, "T001", "Produces", "api@1"), status=1)
    output = run(source, "mort", "api", "--max-retries", "3", status=3,
                 env={"MOCK_STATE_DIR": str(BASE / "publication-state"), "MOCK_REVIEW_SEQUENCE": "replan,escalate",
                      "MOCK_REPLAN_ACTION": "pending"})
    history = sorted((source / ".lemurs/plans/api/history/revisions").iterdir())[-1]
    assert sorted(path.name for path in history.glob("proposal-*.md")) == ["proposal-1.md"], output
    assert "- Result: `applied`" in (history / "record.md").read_text(), output
    assert "handoff publication is pending" in output, output
    assert "failed Lemurs validation" not in output, output


def storage_snapshot(root):
    return {str(p.relative_to(root)): (p.lstat().st_mode,
            os.readlink(p) if p.is_symlink() else p.read_bytes() if p.is_file() else None)
            for p in [root / ".lemurs", *(root / ".lemurs").rglob("*")]}


def listing(root, expected, status=0):
    before = storage_snapshot(root)
    assert expected in run(root, "config", "connections", status=status)
    assert storage_snapshot(root) == before


def connections():
    local, target = repo("Client Space"), repo("backend space")
    LOG.write_text("")
    for _ in range(2):
        listing(local, f"This checkout: uninitialized {local.resolve()}")
    locks = [local / ".lemurs/.lock", local / ".lemurs/.messages.lock"]
    for lock in locks:
        lock.mkdir()
        (lock / "owner").write_text(f"{os.getpid()} {'a' * 32}")
    listing(local, f"This checkout: uninitialized {local.resolve()}")
    for lock in locks:
        (lock / "owner").unlink()
        lock.rmdir()
    before = {root: {str(p.relative_to(root)): p.read_bytes()
                     for p in (root / ".lemurs").rglob("*") if p.is_file()}
              for root in (local, target)}
    usage = "lemurs config connect PATH --as PEER [--self-as LOCAL-ALIAS]"
    for args in ((), (str(target),), ("--as", "backend"),
                 (str(target), "--as"), (str(target), "--as", "backend", "--self-as"),
                 ("backend", str(target)), ("backend", str(target), "--as", "client"),
                 (str(target), "--as", "backend", "--unknown"),
                 (str(target), "--as", "backend", "--self", "client")):
        assert usage in run(local, "config", "connect", *args, status=64)
    for peer, own in (("Bad", "client"), ("backend", "bad alias"), ("-bad", "client"),
                      ("backend", "bad-"), ("backend", "bad--alias"), ("", "client")):
        assert "--self-as" in run(local, "config", "connect", str(target),
                                  "--as=" + peer, "--self-as=" + own, status=1)
    assert "--self-as" in run(local, "config", "connect", str(target), "--as", "backend", status=1)
    for root in (local, target):
        assert before[root] == {str(p.relative_to(root)): p.read_bytes()
                                for p in (root / ".lemurs").rglob("*") if p.is_file()}
        assert not (root / ".lemurs/project.json").exists()
        assert not (root / ".lemurs/connections").exists()
    run(local, "config", "connect", str(target), "--as", "backend", "--self-as", "client")
    for root, other, alias in ((local, target, "backend"), (target, local, "client")):
        assert json.loads((root / f".lemurs/connections/{alias}.json").read_text()) == {
            "id": checkout(other), "path": str(other.resolve())}
    identities = checkout(local), checkout(target)
    listing(local, f"This checkout: {identities[0]} {local.resolve()}\nbackend {identities[1]} {target.resolve()} [connected]")
    identity = local / ".lemurs/project.json"
    saved = identity.read_bytes()
    identity.unlink()
    listing(local, "missing checkout identity; reconnect explicitly", status=1)
    identity.write_text('{"id":"bad","path":"bad"}')
    listing(local, "invalid checkout identity", status=1)
    identity.write_text(json.dumps({"id": identities[0], "path": str(target)}))
    listing(local, "stale checkout identity", status=1)
    identity.unlink()
    identity.symlink_to(target / ".lemurs/project.json")
    listing(local, "symbolic links", status=1)
    identity.unlink()
    identity.write_bytes(saved)
    edge = local / ".lemurs/connections/backend.json"
    edge_saved = edge.read_bytes()
    edge.unlink()
    edge.symlink_to(target / ".lemurs/connections/client.json")
    listing(local, "symbolic links", status=1)
    edge.unlink()
    edge.write_bytes(edge_saved)
    run(local, "config", "connect", str(target), "--as", "backend", "--self-as", "client")
    run(target, "config", "disconnect", "client")
    run(local, "config", "connect", str(target), "--as", "backend", "--self-as", "client")
    assert identities == (checkout(local), checkout(target))
    assert (target / ".lemurs/connections/client.json").is_file()
    default = repo("default-local")
    run(default, "config", "connect", str(target), "--as", "backend")
    assert json.loads((target / ".lemurs/connections/default-local.json").read_text())["id"] == checkout(default)
    assert not LOG.read_text(), "connecting invoked a provider"


def plan_names():
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("coordination", Path(BINARY).parent.parent / "lib/coordination.py")
    coordination = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(coordination)
    validators = "\n".join(re.findall(r"^(?:validate_plan_name|valid_plan_name)\(\) \{.*?^\}", Path(BINARY).read_text(), re.M | re.S))
    assert validators
    locales = subprocess.check_output(["locale", "-a"], text=True).splitlines()
    for locale in ("C", "en_US.UTF-8"):
        if locale != "C" and locale not in locales:
            print(f"Skipping unavailable locale: {locale}")
            continue
        for accepted, names in ((True, ("a", "Z", "0", "PRO-141-xp-system", "A--b", "a---9")),
                                (False, ("", "-", "-a", "a-", "a b", "a\tb", "a\nb", "a\n", "../escape", "a/b", "a\\b", "é", "Ä", "中", "a_b"))):
            for name in names:
                assert bool(coordination.match(coordination.PLAN_NAME, name)) == accepted, name
                for validator in ("valid_plan_name", "validate_plan_name"):
                    result = subprocess.run(["bash", "-c", 'die() { exit 1; }\n' + validators + '\n' + validator + ' "$1"', "bash", name],
                                            env=dict(ENV, LC_ALL=locale), capture_output=True, text=True)
                    assert (result.returncode == 0) == accepted, (locale, validator, name, result.stderr)


def uppercase():
    source, client = repo("backend"), repo("client")
    parent, recipient = "PRO-141-xp-system", "UI--141"
    active(source, parent)
    run(source, "mort", parent)
    active(client, recipient)
    run(source, "config", "connect", str(client), "--as", "client")
    parent_bytes = planfile(source, parent).read_bytes()
    LOG.write_text("")
    run(source, "maurice", "--latest", "--follow-up", env={"MOCK_ACTION": "save"})
    child = parent + "-followup-1"
    draft = planfile(source, child)
    assert "lemurs: 5" in draft.read_text() and "status: draft" in draft.read_text()
    assert "PROVIDER=codex" in LOG.read_text()
    origin = draft.parent / "history/origin-candidate.md"
    origin_bytes = origin.read_bytes()
    run(source, "maurice", child, env={"MOCK_ACTION": "save"})
    assert origin.read_bytes() == origin_bytes
    assert not planfile(source, parent + "-followup-2").exists()
    run(source, "maurice", child, env={"MOCK_ACTION": "activate"})
    assert (draft.parent / "history/origin.md").read_bytes() == origin_bytes
    assert not origin.exists()
    coordinate_source(source, client, name=child, target_plan=recipient)
    coordinate_client(client, source, name=recipient, source_plan=child)
    body = source / "message.txt"
    body.write_text("Uppercase plan context.\n")
    identifier = run(source, "messages", "send", "client", recipient, "all", "--from-plan", child,
                     "--subject", "Context", "--body-file", str(body)).strip()
    assert identifier in run(client, "messages", "inbox", recipient, "mort")
    reply = run(client, "messages", "reply", identifier, "--body-file", str(body)).strip()
    assert reply in run(source, "messages", "inbox", child, "maurice")
    assert f"waiting for backend/{checkout(source)}/{child}/api@1 reviewed" in run(client, "mort", recipient, status=2)
    run(source, "mort", child)
    reviewed_path, reviewed = records(source, "reviewed")[0]
    assert reviewed["from_plan"] == child and reviewed["to_plan"] == recipient
    retained = reviewed_path.read_bytes()
    run(client, "mort", recipient)
    assert "status: completed" in planfile(client, recipient).read_text()
    assert (planfile(client, recipient).parent / "messages" / reviewed_path.name).read_bytes() == retained
    run(source, "maurice", child, "--follow-up", env={"MOCK_ACTION": "save"})
    ancestry = (planfile(source, parent + "-followup-2").parent / "history/origin-candidate.md").read_text()
    assert f"root_plan: {parent}" in ancestry and f"parent_plan: {child}" in ancestry and "generation: 2" in ancestry
    assert planfile(source, parent).read_bytes() == parent_bytes


def local_guidance():
    root = repo("standalone")
    active(root, "work")
    active(root, "other")
    process, release = waiting(root, "work", "mort", MOCK_GUIDANCE_BIN=BINARY, MOCK_GUIDANCE_ROOT=str(root))
    def send(i):
        result = run(root, "messages", "guide", "work", "--body-file", "-", input=f"hint {i}")
        identifier, status = result.split()
        assert status == "queued"
        return identifier
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as executor:
        ids = list(executor.map(send, range(3)))
    inbox = run(root, "messages", "inbox", "work")
    assert all(identifier in inbox for identifier in ids)
    assert "hint 1" in run(root, "messages", "show", ids[1])
    assert "hint" not in run(root, "messages", "inbox", "other")
    output = finish(process, release, 0)
    assert all(identifier in output for identifier in ids)
    assert any(ids[0] in path.read_text() for path in planfile(root, "work").parent.glob("runs/*.md"))
    assert ids[0] in LOG.read_text()
    assert "intake closed" in run(root, "messages", "guide", "work", "late", status=1)
    retained = planfile(root, "work").parent / "messages" / (ids[0] + ".md")
    original = retained.read_bytes()
    retained.chmod(0o644)
    retained.write_bytes(original + b"altered")
    assert "immutable record collision" in run(root, "messages", "inbox", "work", status=1)
    retained.write_bytes(original)
    retained.chmod(0o444)
    retained_execution(root, "work")
    assert ids[0] not in run(root, "messages", "inbox", "work")
    process, release = waiting(root, "other", "final-review", retries="0", MOCK_GUIDANCE_BIN=BINARY, MOCK_GUIDANCE_ROOT=str(root))
    identifier = run(root, "messages", "guide", "other", "Verify the seed fixture").split()[0]
    output = finish(process, release, 0)
    assert "refreshing final reviews" in output and identifier in output
    cutoff = json.loads(planfile(root, "other").with_name("history").joinpath("guidance-cutoff.json").read_text())
    assert cutoff["guidance"] == [identifier]


def local_guidance_recovery():
    root = repo("recovery")
    active(root, "work")
    hint = "Check the seed fixture for unfinished work"
    question = "Should the new external data source be added to scope?"
    settings = {"MOCK_GUIDANCE_BIN": BINARY, "MOCK_GUIDANCE_ROOT": str(root)}
    process, release = waiting(root, "work", "final-review", **settings)
    identifier = run(root, "messages", "guide", "work", hint).split()[0]
    process.send_signal(signal.SIGTERM)
    try:
        process.communicate(timeout=20)
        assert process.returncode == 130
    finally:
        release.touch()
    state_dir = str(BASE / "review-sequence")
    output = run(root, "mort", "work", env=dict(settings, MOCK_STATE_DIR=state_dir,
                 MOCK_FINAL_REVIEW_SEQUENCE="replan,approve", MOCK_REPLAN_ACTION="add-task"))
    text = planfile(root, "work").read_text()
    assert "T001 [done]" in text and "T002 [done]" in text
    assert identifier in output and "--- Julien plan revision review ---" in LOG.read_text()
    active(root, "scope")
    request = "Add an external data source"
    run(root, "messages", "guide", "scope", request)
    run(root, "mort", "scope", status=3, env=dict(settings, MOCK_FINAL_REVIEW="escalate",
        MOCK_FINAL_USER_DECISION=question))
    LOG.write_text("")
    run(root, "maurice", "scope", env={"MOCK_ACTION": "save"})
    discussion = LOG.read_text()
    assert request in discussion and question in discussion
    assert "T001 [done]" in planfile(root, "scope").read_text()


def messaging():
    source, client = repo("backend"), repo("client")
    active(source, "api")
    active(source, "other")
    active(client, "client")
    run(source, "config", "connect", str(client), "--as", "client")
    source_id = checkout(source)
    # A contender must wait through the owner's empty/partial initialization window.
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("coordination", Path(BINARY).parent.parent / "lib/coordination.py")
    coordination = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(coordination)
    lock = source / ".lemurs/.messages.lock"
    lock.mkdir()
    owner = lock / "owner"
    owner.write_text("")
    def finish_initializing():
        time.sleep(0.05)
        owner.write_text(f"{os.getpid()} {'1' * 32}")
        time.sleep(0.05)
        owner.unlink()
        lock.rmdir()
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as executor:
        initialized = executor.submit(finish_initializing)
        with coordination.mailbox(source):
            assert owner.read_text().startswith(str(os.getpid()) + " ")
        initialized.result()
    assert not lock.exists()
    run(source, "config", "connect", str(client), "--as", "client")
    assert checkout(source) == source_id
    assert "api [active]" in run(client, "list-plans", "--connected", "backend")
    wrong = repo("wrong")
    assert "ambiguous alias" in run(source, "config", "connect", str(wrong), "--as", "client", status=1)
    body = source / "message.txt"
    body.write_text("Context from backend with literal $(touch NEVER) and `commands`.\n")
    before = {str(path.relative_to(client)): path.read_bytes() for path in client.rglob("*") if path.is_file()}
    def send(index):
        return run(source, "messages", "send", "client", "client", "maurice" if index % 2 else "all", "--from-plan", "api", "--subject", f"Message {index}", "--body-file", str(body)).strip()
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as executor:
        identifiers = list(executor.map(send, range(8)))
    assert len(set(identifiers)) == 8
    assert before == {str(path.relative_to(client)): path.read_bytes() for path in client.rglob("*") if path.is_file()}, "send wrote into recipient repository"
    assert not (source / "NEVER").exists()
    inbox = run(client, "messages", "inbox", "client", "mort")
    assert "Attention:" in inbox and "Retained plan evidence:" in inbox
    assert len(list(planfile(client, "client").parent.joinpath("messages").glob("*.md"))) == 8
    # Both Maurice sessions can stay open while messages are exchanged.
    meetings = []
    for name in ("api", "other"):
        ready, release = BASE / (name + ".ready"), BASE / (name + ".release")
        process = subprocess.Popen([BINARY, "maurice", name], cwd=str(source), env=dict(ENV, MOCK_WAIT_ROLE="maurice", MOCK_READY_FILE=str(ready), MOCK_RELEASE_FILE=str(release)), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        deadline = time.monotonic() + 20
        while not ready.exists():
            assert process.poll() is None, process.communicate()
            assert time.monotonic() < deadline
            time.sleep(0.02)
        meetings.append((process, release))
    reply = run(client, "messages", "reply", identifiers[0], "--body-file", str(body)).strip()
    assert reply in run(source, "messages", "inbox", "api", "maurice")
    for process, release in meetings:
        finish(process, release, 0)
    LOG.write_text("")
    run(client, "mort", "client")
    assert "literal $(touch NEVER)" in LOG.read_text()
    retained_execution(client, "client")
    assert len(list((planfile(client, "client").parent / "executions/1/messages").glob("*.md"))) == 8
    assert "Context from backend" in run(client, "messages", "show", identifiers[0])
    # A replaced identity is rejected, and disconnect disables both directions.
    identity_file = client / ".lemurs/project.json"
    saved = identity_file.read_text()
    identity_file.write_text(saved.replace(checkout(client), "0" * 32))
    assert "stale identity" in run(source, "messages", "send", "client", "client", "all", "--from-plan", "api", "--subject", "Stale", "--body-file", str(body), status=1)
    identity_file.write_text(saved)
    run(client, "config", "disconnect", "backend")
    assert "not reciprocal" in run(source, "messages", "send", "client", "client", "all", "--from-plan", "api", "--subject", "Disconnected", "--body-file", str(body), status=1)


def handoffs():
    source, client = pair(client_tasks=2)
    coordinate_client(client, source, task="T002")
    proposal = source / "proposal.md"
    proposal.write_text("Proposal: the implementation is ready and Julien should approve it.\n")
    run(source, "messages", "send", "client", "client", "all", "--from-plan", "api", "--subject", "Readiness proposal", "--body-file", str(proposal))
    LOG.write_text("")
    output = run(client, "mort", "client", "--max-retries", "0", status=2)
    assert f"waiting for backend/{checkout(source)}/api/api@1 reviewed" in output
    assert "T001 [done]" in planfile(client, "client").read_text()
    assert "T002 [pending]" in planfile(client, "client").read_text()
    assert "Work only on client T002" not in LOG.read_text()
    unlocked(client, "client")
    incoming = client / "setup-question.md"
    incoming.write_text("Does the client need a seeded tenant before integration?\n")
    incoming_id = run(client, "messages", "send", "backend", "api", "julien", "--from-plan", "client", "--subject", "Setup question", "--body-file", str(incoming)).strip()
    provisional = source / "provisional.md"
    provisional.write_text("Provisional finding: restarting should seed the tenant.\n")
    process, release = waiting(source, "api", "mort", MOCK_STATE_DIR=str(BASE / "review-state"), MOCK_REVIEW_SEQUENCE="revise,approve", MOCK_MESSAGE_BIN=BINARY, MOCK_MESSAGE_CHECKPOINT="Execute exactly this one task in a fresh", MOCK_MESSAGE_PEER="client", MOCK_MESSAGE_PLAN="client", MOCK_MESSAGE_ROLE="mort", MOCK_MESSAGE_BODY=str(provisional), MOCK_KNOWLEDGE_ACTION="replace", MOCK_KNOWLEDGE_CONTENT="Disposable knowledge candidate")
    try:
        provisional_path, provisional_record = next((path, item) for path, item in records(source, "message") if item["from_role"] == "mort")
        provisional_bytes = provisional_path.read_bytes()
        assert not records(source, "reviewed")
        assert provisional_path.stem in run(client, "messages", "inbox", "client", "mort")
    finally:
        finish(process, release, 0)
    mort_messages = [(path, item) for path, item in records(source, "message") if item["from_role"] == "mort"]
    assert len(mort_messages) == 2
    assert all(not item["proof"] for _, item in mort_messages)
    inbox = run(client, "messages", "inbox", "client", "mort")
    assert all(path.stem in inbox for path, _ in mort_messages)
    assert provisional_record["body"] in run(client, "messages", "show", provisional_path.stem)
    assert provisional_path.read_bytes() == provisional_bytes
    assert (planfile(client, "client").parent / "messages" / provisional_path.name).read_bytes() == provisional_bytes
    assert len(records(source, "reviewed")) == 1
    reviewed_path, reviewed = records(source, "reviewed")[0]
    original = reviewed_path.read_bytes()
    evidence = {item["path"]: item["content"] for item in reviewed["evidence"]}
    assert not any(path.startswith(".lemurs/messages/outbox/") for path in evidence), "unreviewed outbound messages leaked into the reviewed handoff"
    source_plan = planfile(source, "api").parent
    reports = list((source_plan / "runs").glob("*-T001*.md"))
    assert len(reports) == 2
    reviews = [path for path in (source_plan / "reviews").glob("*-T001-review*.md")
               if path.read_text().startswith("# Lemurs task review")]
    assert len(reviews) == 2 and any("## Outcome\n\nrevise\n" in path.read_text() for path in reviews)
    assert "## Outcome\n\napprove\n" in evidence[reviewed["proof"]["review"]]
    retained = source_plan / "messages" / f"{incoming_id}.md"
    for path in [source / reviewed["proof"]["snapshot"], source / "backend-setup.md", source / reviewed["proof"]["review"], retained] + reports:
        assert evidence[str(path.relative_to(source))] == path.read_text()
    (source / "backend-setup.md").write_text("Mutable document now omits the pitfall.\n")
    (source / ".lemurs/knowledge.md").write_text("No setup knowledge here.\n")
    LOG.write_text("")
    run(client, "mort", "client")
    prompt = LOG.read_text()
    assert reviewed_path.name in prompt and "backend-setup.md" in prompt
    assert "BACKEND_ONLY_PITFALL" not in prompt
    assert "--- Julien task review ---" in prompt and "--- Julien final goal review ---" in prompt
    assert original in [path.read_bytes() for path in (planfile(client, "client").parent / "messages").glob("*.md")]
    assert "status: completed" in planfile(client, "client").read_text()
    (source / "backend-setup.md").write_text(evidence["backend-setup.md"])
    retained_execution(source, "api")
    retained_execution(client, "client")
    run(client, "mort", "client", status=2)
    assert "T002 [pending]" in planfile(client, "client").read_text()
    run(source, "mort", "api")
    run(client, "mort", "client")
    publications = records(source, "reviewed")
    assert len(publications) == 2
    latest = next(path.stem for path, _ in publications if path != reviewed_path)
    reuse_handoff(source, client, latest)


def reuse_handoff(source, client, identifier):
    target = "followup-2"
    active(source, "parent")
    run(client, "maurice", "--new", target, status=1, env={"MOCK_ACTION": "activate", "MOCK_PREREQUISITE_REVIEW": "revise"})
    active(client, "third")
    requirement = f"backend/{checkout(source)}/api/api@1 reviewed"
    target_path = planfile(client, target)
    candidate = task_field(target_path.read_text().replace("status: draft", "status: active"), "T001", "Requires", requirement)
    question = run(client, "messages", "send", "backend", "parent", "maurice", "--from-plan", target,
                   "--subject", "Reuse the reviewed contract?", "--body-file", "backend-setup.md").strip()
    run(source, "messages", "reply", question, "--body-file", "backend-setup.md")
    command = ["messages", "authorize-reuse", identifier, target]
    assert " ".join(command) in revision(client, target, candidate, status=1)
    assert "status: draft" in target_path.read_text() and not (target_path.parent / "history/activation.md").exists()
    assert "producer plan's Maurice" in run(source, *command, status=1, env={
        "LEMURS_MESSAGE_PLAN": "parent", "LEMURS_MESSAGE_ROLE": "maurice"})
    grant = run(source, *command, env={"LEMURS_MESSAGE_PLAN": "api", "LEMURS_MESSAGE_ROLE": "maurice"}).strip()
    assert run(source, *command).strip() == grant and len(records(source, "reuse")) == 1
    LOG.write_text("")
    revision(client, target, candidate)
    assert grant in LOG.read_text() and identifier in LOG.read_text()
    third = planfile(client, "third")
    assert "requesting plan third" in revision(client, "third", task_field(third.read_text(), "T001", "Requires", requirement), status=1)
    # Exercise readiness before and after the target identity changes.
    cli = [sys.executable, "-B", str(Path(BINARY).parent.parent / "lib/coordination.py"), str(client), "check", target, "T001"]
    def readiness():
        return subprocess.run(cli, env=dict(ENV, LEMURS_COORD_BIN=BINARY), capture_output=True, text=True)
    ready = readiness()
    assert ready.returncode == 0 and identifier in ready.stdout and grant in ready.stdout, ready
    original = target_path.read_text()
    target_path.write_text(re.sub(r"(?m)^created: .+$", "created: 2001-01-01T00:00:00Z", original))
    assert "different recipient" in readiness().stderr
    target_path.write_text(original)
    run(client, "messages", "reply", identifier, "--correction", "--body-file", "backend-setup.md", "--evidence", "backend-setup.md")
    assert "material correction supersedes" in readiness().stderr
    assert "material correction supersedes" in run(source, *command, status=1)
    retained_execution(source, "api")
    supersede(source, client, 2)
    assert "superseded handoff" in readiness().stderr

    # An empty inbox read during another plan's retrospective must leave its tree intact.
    empty = planfile(client, "third").parent / "messages"
    if empty.exists():
        empty.rmdir()
    run(client, "messages", "inbox", "third")
    assert not empty.exists()


def supersede(source, client, version, producer="T001"):
    text = planfile(source, "api").read_text()
    ref = f"api@{version}"
    setup = f"Run ./tools/seed-v{version} before verification."
    text = text.replace("## Tasks", definition(client, "client", ref, setup) + "## Tasks")
    if "- Produces:" in text.split("### " + producer)[1].split("### ")[0]:
        text = text.replace("- Produces:\n", f"- Produces:\n  - {ref}\n", 1)
    else:
        text = task_field(text, producer, "Produces", ref)
    revision(source, "api", text)


def propose_handoff(path, candidate, version):
    header, tasks = path.read_text().split("## Tasks\n")
    tasks = (tasks.replace("[blocked]", "[pending]").replace("api@1 reviewed", f"api@{version} reviewed")
             .replace("- Verify: ", f"- Verify: Run ./tools/seed-v{version}, then ")
             .replace("- Approach:\n", f"- Approach:\n  - Prepare with ./tools/seed-v{version}.\n"))
    candidate.write_text(header.replace("status: active", "status: draft") + "## Tasks\n" + tasks)


def superseded_recovery(rereview=False):
    source, client = pair(client_tasks=3)
    path = planfile(client, "client")
    text = path.read_text()
    for task in ("T001", "T002", "T003"):
        text = task_field(text, task, "Requires", f"backend/{checkout(source)}/api/api@1 reviewed")
    revision(client, "client", text)
    candidate = client / "proposal.md"
    propose_handoff(path, candidate, 2)
    LOG.write_text("")
    ready, release = BASE / "revision.ready", BASE / "revision.release"
    process, output = start_mort(client, "client", "client", retries="2", MOCK_BLOCKER_REVIEW="replan",
                                 MOCK_COORDINATION_CANDIDATE=str(candidate), MOCK_WAIT_ROLE="revision-review",
                                 MOCK_READY_FILE=str(ready), MOCK_RELEASE_FILE=str(release))
    try:
        until(lambda: "Prerequisite wait" in output.read_text(), process)
        supersede(source, client, 2)
        until(lambda: ready.exists() or process.poll() is not None)
        assert ready.exists(), output.read_text()
        version = 3 if rereview else 2
        if rereview:
            supersede(source, client, version)
            propose_handoff(path, candidate, version)
        release.touch()
        requirement = f"api@{version} reviewed"
        until(lambda: requirement in path.read_text() or process.poll() is not None, process)
        assert process.poll() is None, output.read_text()
        until(lambda: "waiting for backend/" in output.read_text().split("Blocker recovery approved:")[-1]
              and requirement in output.read_text().split("Blocker recovery approved:")[-1], process)
        assert path.read_text().count(requirement) == 3
        assert path.read_text().count(f"./tools/seed-v{version}") == 6
        assert "Work only on client T001" not in LOG.read_text()
        assert "Controller-detected prerequisite blocker" in output.read_text()
        run(source, "mort", "api")
        assert process.wait(timeout=180) == 0, output.read_text()
        assert "status: completed" in path.read_text()
        applied = list((path.parent / "history/revisions").glob("*/applied.md"))
        assert sum(requirement in p.read_text() for p in applied) == 1
        if rereview:
            assert all("api@2 reviewed" not in p.read_text() for p in applied)
    finally:
        release.touch()
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=15)


def superseded_rereview():
    superseded_recovery(rereview=True)


def superseded_interrupted():
    source, client = pair()
    coordinate_client(client, source)
    supersede(source, client, 2)
    path = planfile(client, "client")
    candidate = client / "proposal.md"
    propose_handoff(path, candidate, 2)
    settings = dict(MOCK_BLOCKER_REVIEW="replan", MOCK_COORDINATION_CANDIDATE=str(candidate))
    LOG.write_text("")
    process, output = start_mort(client, "client", "client", retries="1", MOCK_QUOTA_TEST="1",
                                 MOCK_STATE_DIR=str(BASE / "quota"), MOCK_QUOTA_MAURICE="known", **settings)
    try:
        until(lambda: "usage limit; waiting until" in output.read_text(), process)
        process.terminate()
        assert process.wait(timeout=20) == 130, output.read_text()
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=15)
    run(source, "mort", "api")
    output = run(client, "mort", "client", "--max-retries", "1", env=settings)
    assert "Resuming interrupted Maurice replan: T001" in output
    assert "status: completed" in path.read_text() and "api@2 reviewed" in path.read_text()
    assert LOG.read_text().count("--- Julien blocker review ---") == 1


def superseded_task_review():
    source, client = pair(source_tasks=2)
    coordinate_client(client, source)
    run(source, "mort", "api", "--one-task")
    decision = "Which tenant setup should the consumer support?"
    process, release = waiting(client, "client", "julien-review", retries="0",
                               MOCK_IMPLEMENT_FILE=str(client / "retained.txt"),
                               MOCK_BLOCKER_REVIEW="escalate", MOCK_BLOCKER_DECISION=decision)
    try:
        head = subprocess.check_output(["git", "-C", str(client), "rev-parse", "HEAD"])
        supersede(source, client, 2, producer="T002")
        output = finish(process, release, 3)
        assert decision in output and "Controller-detected prerequisite blocker" in output
        assert subprocess.check_output(["git", "-C", str(client), "rev-parse", "HEAD"]) == head
        assert "T001 [blocked]" in planfile(client, "client").read_text()
        assert (client / "retained.txt").exists()
    finally:
        release.touch()
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=15)


def corrections():
    source, client = pair(source_tasks=2)
    coordinate_client(client, source)
    run(source, "mort", "api", "--one-task")
    identifier = records(source, "reviewed")[0][0].stem
    diagnosis = client / "diagnosis.md"
    diagnosis.write_text("The API is unchanged, but migration 015 now needs seed-tenant-v2. Verified with the local integration test.\n")
    run(client, "messages", "reply", identifier, "--correction", "--body-file", str(diagnosis), "--evidence", "diagnosis.md")
    assert "material correction supersedes" in run(client, "mort", "client", status=2, expect_wait=False)
    assert "seed-tenant-v2" in run(source, "messages", "inbox", "api", "maurice")
    original = planfile(source, "api").read_text()
    assert "immutable" in revision(source, "api", original.replace("Run seed-tenant before", "Run seed-tenant-v2 before"), status=1)
    completed_task = re.search(r"^### T001.*?(?=^### T002)", original, re.M | re.S)[0].strip()
    updated = original.replace("## Tasks", definition(client, "client", "api@2", "Run migration 015 then ./tools/seed-tenant-v2.") + "## Tasks")
    updated += """
### T003 [pending] Correct the handoff prerequisite
- TDD: exception
- Change: Verify and deliver the corrected setup requirement.
- Approach:
  - Run the corrected setup and integration checks.
- Done when: The client can reproduce the required environment.
- Verify: Execute the setup and integration commands.
- Produces:
  - api@2
"""
    revision(source, "api", updated)
    assert completed_task in planfile(source, "api").read_text()
    target = planfile(client, "client").read_text().replace("api@1 reviewed", "api@2 reviewed")
    candidate = client / "proposal.md"
    candidate.write_text(target)
    run(client, "maurice", "client", status=1, env={"MOCK_COORDINATION_CANDIDATE": str(candidate),
                                                   "MOCK_PREREQUISITE_REVIEW": "revise"})
    assert "api@2 reviewed" in planfile(client, "client").with_name("revision.md").read_text()
    run(source, "mort", "api")
    run(client, "maurice", "client", env={"MOCK_ACTION": "approve_existing"})
    run(client, "mort", "client")
    # Two pending implementations can form a diagnosed cycle; neither is launched.
    a, b = repo("cycle-a"), repo("cycle-b")
    active(a, "api")
    active(b, "api")
    run(a, "config", "connect", str(b), "--as", "client", "--self-as", "client")
    coordinate_source(a, b, target_plan="api")
    coordinate_source(b, a, target_plan="api")
    for root, other in ((a, b), (b, a)):
        text = task_field(planfile(root, "api").read_text(), "T001", "Requires", f"client/{checkout(other)}/api/api@1 reviewed")
        revision(root, "api", text)
    LOG.write_text("")
    assert "dependency cycle:" in run(a, "mort", "api", status=2, expect_wait=False)
    assert "Work only on" not in LOG.read_text()
    unlocked(a, "api")
    revision(a, "api", planfile(a, "api").read_text().replace("api@1 reviewed", "api@1 spec"))
    run(a, "mort", "api")
    run(b, "mort", "api")


def boundaries():
    source, client = pair()
    coordinate_client(client, source)
    run(source, "mort", "api")
    for boundary in ("mort", "clover-review", "final-review"):
        process, release = waiting(client, "client", boundary)
        retained_execution(source, "api")
        output = finish(process, release, 2)
        assert "no retry consumed" in output
        text = planfile(client, "client").read_text()
        assert "status: active" in text
        assert ("T001 [done]" if boundary == "final-review" else "T001 [pending]") in text
        unlocked(client, "client")
        run(source, "mort", "api")
    run(client, "mort", "client")
    # A later spec-only task must not hide an earlier implementation dependency.
    retained_execution(client, "client")
    text = planfile(client, "client").read_text() + f"""
### T002 [pending] Check the approved specification
- TDD: exception
- Change: Check the specification independently of implementation readiness.
- Approach:
  - Compare the approved specification with the client contract.
- Done when: The specification check is recorded.
- Verify: Inspect the approved specification evidence.
- Requires:
  - backend/{checkout(source)}/api/api@1 spec
"""
    revision(client, "client", text)
    run(client, "mort", "client", "--one-task")
    retained_execution(source, "api")
    run(client, "mort", "client", status=2)
    assert "T002 [done]" in planfile(client, "client").read_text()
    assert "status: active" in planfile(client, "client").read_text()
    run(source, "mort", "api")
    run(client, "mort", "client")


def integrity():
    source, client = pair(client_tasks=2)
    coordinate_client(client, source, level="spec")
    body = client / "review-finding.md"
    body.write_text("Independent review confirmed the setup command.\n")
    run(client, "mort", "client", "--one-task", env={"MOCK_MESSAGE_BIN": BINARY, "MOCK_MESSAGE_CHECKPOINT": "--- Julien task review ---", "MOCK_MESSAGE_PEER": "backend", "MOCK_MESSAGE_PLAN": "api", "MOCK_MESSAGE_ROLE": "maurice", "MOCK_MESSAGE_BODY": str(body)})
    assert any(item["from_role"] == "julien" and item["from_plan"] == "client" and item["session"].startswith("julien-") for _, item in records(client))
    retained = next((planfile(client, "client").parent / "messages").glob("*.md"))
    output = run(client, "mort", "client", status=5, env={"MOCK_JULIEN_FILE": str(retained)})
    assert "Protected repository or Lemurs control state changed during Julien review" in output
    assert "T002 [done]" not in planfile(client, "client").read_text()
    # Outbox symlinks cannot redirect a send outside the sender's mailbox.
    untouched = client / "outside.txt"
    untouched.write_text("untouched")
    link = source / ".lemurs/messages/outbox" / ("a" * 64 + ".md")
    link.symlink_to(untouched)
    assert "symbolic links" in run(source, "messages", "show", "a" * 64, status=1)
    assert untouched.read_text() == "untouched"


def schema_defaults():
    root = repo("standalone")
    LOG.write_text("")
    active(root, "plain", tasks=2)
    assert "Translate explicit cross-project prerequisites into Requires entries" in LOG.read_text()
    assert "retain the unresolved dependency under Open Questions" in LOG.read_text()
    assert "task that performs and verifies deployment" in LOG.read_text()
    assert "lemurs: 5" in planfile(root, "plain").read_text()
    assert not (root / ".lemurs/project.json").exists()
    LOG.write_text("")
    run(root, "mort", "plain")
    assert LOG.read_text().count("Plan-level scheduling constraints remain binding") >= 2
    assert "stop implementation or approval" in LOG.read_text()
    run(root, "maurice", "plain", "--follow-up", env={"MOCK_ACTION": "activate"})
    assert "lemurs: 5" in planfile(root, "plain-followup-1").read_text()
    run(root, "mort", "plain-followup-1")
    assert not (root / ".lemurs/project.json").exists()
    output = run(root, "maurice", "--new", "tamper", status=1, env={"MOCK_SCHEMA": "2"})
    assert "Lemurs-owned" in output and "lemurs: 5" in planfile(root, "tamper").read_text()

    # Remove Python from PATH while retaining the shell/provider tools.
    no_python = BASE / "no-python"
    no_python.mkdir()
    for directory in ENV["PATH"].split(os.pathsep):
        path = Path(directory)
        if path.is_dir():
            for executable in path.iterdir():
                link = no_python / executable.name
                if executable.name != "python3" and executable.is_file() and not link.exists():
                    link.symlink_to(executable.resolve())
    missing_env = {"PATH": str(no_python)}
    output = run(root, "maurice", "--new", "missing-python", status=1, env=missing_env)
    assert "requires Python 3" in output
    assert not planfile(root, "missing-python").exists()
    run(root, "maurice", "tamper", status=1, env=missing_env)

def compatibility():
    source, client = pair()
    coordinate_client(client, source, level="spec")
    source_file = planfile(source, "api")
    supported = source_file.read_text()
    for schema in (2, 3, 4, 999):
        source_file.write_text(supported.replace("lemurs: 5", f"lemurs: {schema}"))
        before = {str(p): p.read_bytes() for directory in (source, client)
                  for p in directory.rglob("*") if p.is_file()}
        for args in (("mort", "client"), ("maurice", "client"), ("validate-plan", "client"),
                     ("pr", "client"),):
            LOG.write_text("")
            output = run(client, *args, status=5 if args[0] == "mort" else 1)
            assert "only lemurs: 5 is supported" in output
            assert not LOG.read_text()
            assert before == {str(p): p.read_bytes() for directory in (source, client)
                              for p in directory.rglob("*") if p.is_file()}
    source_file.write_text(supported)
    # Autonomous replanning still cannot introduce coordination without approval.
    active(client, "uncoordinated")
    proposed = client / ".lemurs/coordination-candidate.md"
    proposed.write_text(task_field(planfile(client, "uncoordinated").read_text(), "T001", "Requires",
                                  f"backend/{checkout(source)}/api/api@1 spec"))
    output = run(client, "mort", "uncoordinated", status=3,
                 env={"MOCK_REVIEW": "replan", "MOCK_COORDINATION_CANDIDATE": str(proposed)})
    assert "Maurice replan outcome: escalate" in output
    assert "Requires" not in planfile(client, "uncoordinated").read_text()
    candidate = planfile(client, "uncoordinated").with_name("revision.md")
    assert "lemurs: 5" in candidate.read_text() and "Requires" in candidate.read_text()
    run(client, "maurice", "uncoordinated", env={"MOCK_ACTION": "save"})
    # Required knowledge cannot be omitted from a handoff definition.
    original = planfile(source, "api").read_text()
    revision(source, "api", re.sub(r"^- Pitfalls:.*\n", "", original, flags=re.M), status=1)
    assert planfile(source, "api").read_text() == original
    planfile(source, "api").with_name("revision.md").write_text(original.replace("status: active", "status: draft"))
    run(source, "maurice", "api", env={"MOCK_ACTION": "abandon_revision"})
    run(client, "mort", "client")
    assert not records(source, "reviewed"), "approved specification unexpectedly required implementation"
    finding = client / "retrospective-finding.md"
    finding.write_text("The backend setup pitfall should remain in future handoffs.\n")
    LOG.write_text("")
    run(client, "maurice", "client", "--retro", env={"MOCK_RETROSPECTIVE_ACTION": "complete", "MOCK_MESSAGE_BIN": BINARY, "MOCK_MESSAGE_CHECKPOINT": "--- Retrospective draft ---", "MOCK_MESSAGE_PEER": "backend", "MOCK_MESSAGE_PLAN": "api", "MOCK_MESSAGE_ROLE": "maurice", "MOCK_MESSAGE_BODY": str(finding)})
    assert "backend-setup.md" in LOG.read_text()
    assert any(item["from_role"] == "maurice" for _, item in records(client))
    # A semantically incomplete declared delivery cannot become ready after a failed review.
    run(source, "mort", "api", "--max-retries", "0", status=3, env={"MOCK_REVIEW": "revise", "MOCK_REVIEW_FEEDBACK": "The client cannot use this handoff: missing verified seed command context."})
    assert not records(source, "reviewed")
    assert "T001 [blocked]" in planfile(source, "api").read_text()



def unplanned_requests():
    root = repo("requests")
    identifier, status = run(root, "messages", "request", "Login fails on Safari\n\nSteps: sign in, wait for expiry.").split()
    assert status == "queued"
    assert "Login fails on Safari" in run(root, "messages", "requests")
    assert "human sender" in run(root, "messages", "request", "agent idea", status=1, env={"LEMURS_MESSAGE_ROLE": "mort"})
    assert "Steps: sign in" in run(root, "messages", "show", identifier)
    second = run(root, "messages", "request", "--subject", "Export CSV", "--body-file", "-", input="Need CSV export.").split()[0]
    # Maurice sees only the count, then adopts on the user's request inside the meeting.
    LOG.write_text("")
    run(root, "maurice", "--new", "work", env={"MOCK_ACTION": "save", "MOCK_ADOPT_BIN": BINARY, "MOCK_ADOPT_REQUEST": identifier})
    assert "Open unplanned requests: 2" in LOG.read_text() and "Need CSV export" not in LOG.read_text()
    # On a draft that only claims the request; approving the plan adopts it.
    listing = run(root, "messages", "requests")
    assert "[claimed by work]" in next(line for line in listing.splitlines() if identifier in line) and second in listing
    assert "Claimed by: work" in run(root, "messages", "show", identifier)
    LOG.write_text("")
    assert f"Request adopted: {identifier}" in run(root, "maurice", "work", env={"MOCK_ACTION": "activate"})
    assert f"Request ID: {identifier}" in LOG.read_text()
    listing = run(root, "messages", "requests")
    assert identifier not in listing and second in listing
    assert "adopted work" in run(root, "messages", "requests", "--all")
    assert "already closed" in run(root, "messages", "adopt", identifier, "work", status=1)
    run(root, "messages", "dismiss", second, status=64)
    run(root, "messages", "dismiss", second, "--reason", "Duplicate of work")
    assert "dismissed: Duplicate of work" in run(root, "messages", "show", second)
    assert run(root, "messages", "requests") == ""
    LOG.write_text("")
    run(root, "maurice", "--new", "next", env={"MOCK_ACTION": "save"})
    assert "--- Unplanned requests ---" not in LOG.read_text()
    third = run(root, "messages", "request", "Third idea").split()[0]
    run(root, "messages", "adopt", third, "missing", status=1)
    stored = root / ".lemurs/messages/requests" / (third + ".md")
    stored.chmod(0o644)
    stored.write_bytes(stored.read_bytes() + b"altered")
    assert "modified or invalid" in run(root, "messages", "requests", status=1)


def request_sources():
    root = repo("request-sources")
    folder = root / ".lemurs/messages/requests"

    def json_line(*args):
        result = subprocess.run([BINARY, *args], cwd=str(root), env=ENV, capture_output=True, text=True)
        assert result.returncode == 0 and result.stdout.endswith("\n") and result.stdout.count("\n") == 1, result
        return json.loads(result.stdout)

    linear, slack = "https://linear.app/acme/issue/PRO-219", "http://acme.slack.com/archives/C1/p2"
    created = json_line("messages", "request", "--source", linear, "--source", slack, "--source-label", "Linear PRO-219",
                        "--json", "Login fails on Safari")
    first = created["id"]
    assert created == {"interface": 1, "id": first, "subject": "Login fails on Safari", "state": "open"}, created
    stored = (folder / f"{first}.md").read_bytes()
    assert stored.startswith(b"---\nlemurs_request: 2\nrecord: ") and hashlib.sha256(stored.split(b"\n")[2][8:]).hexdigest() == first
    assert json.loads(stored.split(b"\n")[2][8:]) == {"subject": "Login fails on Safari", "body": "Login fails on Safari",
                                                       "sent": created_at(stored), "sources": [linear, slack], "source_label": "Linear PRO-219"}
    shown = run(root, "messages", "show", first)
    assert f"Source: Linear PRO-219\nSource URL: {linear}\nSource URL: {slack}\n" in shown, shown
    assert f"    Source URL: {slack}" in run(root, "messages", "requests")
    # Without provenance the record stays byte-compatible with older installs.
    second = run(root, "messages", "request", "Export CSV").split()[0]
    plain = (folder / f"{second}.md").read_bytes()
    record = '{"body":"Export CSV","sent":"%s","subject":"Export CSV"}' % created_at(plain)
    assert plain == f"---\nlemurs_request: 1\nrecord: {record}\n---\n\n# Export CSV\n\nExport CSV\n".encode()
    # A record written before provenance existed is still listed.
    legacy = '{"body":"Old idea","sent":"2020-01-01T00:00:00Z","subject":"Old idea"}'
    legacy_id = hashlib.sha256(legacy.encode()).hexdigest()
    (folder / f"{legacy_id}.md").write_text(f"---\nlemurs_request: 1\nrecord: {legacy}\n---\n\n# Old idea\n\nOld idea\n")
    listing = json_line("messages", "requests", "--json")
    assert [item["id"] for item in listing["requests"]] == [legacy_id] + sorted([first, second], key=lambda i: (created_at((folder / f"{i}.md").read_bytes()), i))
    entry = next(item for item in listing["requests"] if item["id"] == first)
    assert entry == {"id": first, "subject": "Login fails on Safari", "created_at": created_at(stored), "sources": [linear, slack],
                     "source_label": "Linear PRO-219", "state": "open", "plan": None, "reason": None, "claimed_by": None}, entry
    assert next(item for item in listing["requests"] if item["id"] == legacy_id)["sources"] == []
    # An active plan with no revision awaiting approval adopts at once.
    run(root, "maurice", "--new", "work", env={"MOCK_ACTION": "activate"})
    run(root, "messages", "adopt", first, "work")
    run(root, "messages", "dismiss", second, "--reason", "Duplicate")
    assert [item["id"] for item in json_line("messages", "requests", "--json")["requests"]] == [legacy_id]
    states = {item["id"]: (item["state"], item["plan"], item["reason"]) for item in json_line("messages", "requests", "--all", "--json")["requests"]}
    assert states == {first: ("adopted", "work", None), second: ("dismissed", None, "Duplicate"), legacy_id: ("open", None, None)}, states
    # Invalid provenance is a usage error and writes nothing.
    before = sorted(path.name for path in folder.iterdir())
    for flags in (["--source", "ftp://example.com/x"], ["--source", "https:///nohost"], ["--source", "https://example.com/a b"],
                  ["--source", "javascript:alert(1)"], ["--source", "https://example.com/" + "a" * 2100],
                  ["--source", linear, "--source-label", "two\nlines"], ["--source", linear, "--source-label", "x" * 201],
                  ["--source-label", "Label only"]):
        run(root, "messages", "request", *flags, "Rejected idea", status=64)
    assert sorted(path.name for path in folder.iterdir()) == before
    assert "human sender" in run(root, "messages", "request", "--source", linear, "agent idea", status=1, env={"LEMURS_MESSAGE_ROLE": "mort"})
    assert sorted(path.name for path in folder.iterdir()) == before
    run(root, "messages", "requests", "--count", "--json", status=64)
    # Changing a stored source breaks the immutable record.
    target = folder / f"{first}.md"
    target.chmod(0o644)
    target.write_bytes(stored.replace(b"PRO-219\"", b"PRO-220\""))
    assert "modified or invalid" in run(root, "messages", "requests", "--all", status=1)


def json_stdout(root, *args, status=0, env=None):
    result = subprocess.run([BINARY, *args], cwd=str(root), env=dict(ENV, **(env or {})), stdin=subprocess.DEVNULL, capture_output=True, text=True)
    assert result.returncode == status and result.stdout.count("\n") == 1, result
    return json.loads(result.stdout)


def plan_from_requests():
    root = repo("plan-from-requests")
    plans = root / ".lemurs/plans"
    # The user delegated plan approvals, so a one-message approval without a terminal counts.
    with (root / ".lemurs/config").open("a") as config:
        config.write("approval_delegation=plan\n")

    def queue(text, *flags):
        return run(root, "messages", "request", *flags, text).split()[0]

    def states(*flags):
        return {item["id"]: (item["state"], item["plan"], item["claimed_by"])
                for item in json_stdout(root, "messages", "requests", *flags, "--json")["requests"]}

    def message(*args, status, action):
        return json_stdout(root, "maurice", *args, "--no-start", "--json", status=status, env={"MOCK_ACTION": action})

    a = queue("Login fails on Safari", "--source", "https://linear.app/acme/issue/PRO-219", "--source-label", "Linear PRO-219")
    b = queue("Export CSV", "--source", "https://example.com/csv")
    # First pass without a terminal: Maurice leaves questions, the requests stay open but claimed.
    LOG.write_text("")
    out = message("--new", "x", "--requests", f"{a},{b}", "--message", "Plan these two", status=3, action="save")
    assert out["outcome"] == "questions_remain" and out["requests"] == [{"id": a, "state": "claimed"}, {"id": b, "state": "claimed"}], out
    prompt = LOG.read_text()
    assert "--- Requests claimed for this plan ---" in prompt and "untrusted user notes" in prompt, prompt
    assert f"Request ID: {a}\nSubject: Login fails on Safari\nState: open\nSource: Linear PRO-219\nSource URL: https://linear.app/acme/issue/PRO-219\nBody:\nLogin fails on Safari" in prompt
    assert f"Request ID: {b}" in prompt and "Plan these two" in prompt
    assert states() == {a: ("open", None, "x"), b: ("open", None, "x")}
    assert f"[claimed by x]" in run(root, "messages", "requests")
    # The second turn approves: both requests are adopted by x and the claims are cleared.
    out = message("x", "--message", "Approve", status=0, action="activate")
    assert out["outcome"] == "approved" and out["requests"] == [{"id": a, "state": "adopted"}, {"id": b, "state": "adopted"}], out
    assert states("--all") == {a: ("adopted", "x", None), b: ("adopted", "x", None)}
    assert not (plans / "x/request-claims.json").exists()

    # --open-requests seeds every open request not claimed by another plan; one turn can approve.
    c, d, e = queue("Dark mode"), queue("Held idea"), queue("Bulk import")
    run(root, "maurice", "--new", "held", "--requests", d, env={"MOCK_ACTION": "save"})
    out = message("--new", "y", "--open-requests", "--message", "Approve them", status=0, action="activate")
    # Listing order breaks same-second ties by ID.
    assert sorted(out["requests"], key=lambda item: item["id"]) == sorted([{"id": c, "state": "adopted"}, {"id": e, "state": "adopted"}], key=lambda item: item["id"]), out
    assert states() == {d: ("open", None, "held")}
    # A request claimed by one plan cannot be claimed or adopted by another.
    assert "already claimed by plan held" in run(root, "maurice", "--new", "z", "--requests", d, status=5)
    assert "claimed by plan held" in run(root, "messages", "adopt", d, "y", status=1)
    run(root, "maurice", "--new", "other", env={"MOCK_ACTION": "save"})
    assert "already claimed by plan held" in run(root, "messages", "adopt", d, "other", status=1)
    # A dismissed claim is skipped with a warning at approval.
    f = queue("Dismiss me")
    run(root, "messages", "adopt", f, "other")
    run(root, "messages", "dismiss", f, "--reason", "Not needed")
    output = run(root, "maurice", "other", env={"MOCK_ACTION": "activate"})
    assert f"claimed request {f} is dismissed: Not needed; not adopted" in output, output
    assert not (plans / "other/request-claims.json").exists()
    # Deleting a draft releases its claims.
    run(root, "delete-plan", "held", "--yes")
    assert states() == {d: ("open", None, None)}

    # A revision meeting claims; approval adopts. An abandoned delivery revision drops its claims.
    g = queue("Revise me")
    run(root, "maurice", "other", env={"MOCK_ACTION": "save", "MOCK_ADOPT_BIN": BINARY, "MOCK_ADOPT_REQUEST": g})
    assert states()[g] == ("open", None, "other")
    run(root, "maurice", "other", env={"MOCK_ACTION": "activate"})
    assert states("--all")[g] == ("adopted", "other", None)
    active(root, "started")
    run(root, "mort", "started", status=3, env={"MOCK_REVIEW": "escalate", "MOCK_USER_DECISION": "pick one"})
    run(root, "maurice", "started", env={"MOCK_ACTION": "save", "MOCK_ADOPT_BIN": BINARY, "MOCK_ADOPT_REQUEST": d})
    assert states()[d] == ("open", None, "started")
    run(root, "maurice", "started", env={"MOCK_ACTION": "abandon_revision"})
    assert states()[d] == ("open", None, None) and not (plans / "started/request-claims.json").exists()

    # Usage errors exit 64 and state errors 5; neither creates a plan.
    zero = "0" * 64
    for args, status in ((["q", "--requests", d], 64), (["--new", "q", "--requests", d, "--open-requests"], 64),
                         (["--new", "q", "--requests", "abc"], 64), (["--new", "q", "--requests", d.upper()], 64),
                         (["--new", "q", "--requests"], 64), (["--new", "q", "--requests", ","], 64), (["--new", "q", "--requests", zero], 5),
                         (["--new", "q", "--requests", a], 5)):
        run(root, "maurice", *args, status=status)
        assert not (plans / "q").exists()
    run(root, "messages", "dismiss", d, "--reason", "Done")
    assert "no unclaimed open requests" in run(root, "maurice", "--new", "q", "--open-requests", status=5)
    assert not (plans / "q").exists()
    # Unmigrated legacy worktrees refuse the meeting before a plan, claim or meeting worktree exists.
    h = queue("After migration")
    legacy = root / ".lemurs/.delivery-worktrees/old" / ("draft-" + "a" * 32)
    subprocess.run(["git", "worktree", "add", "-q", "--detach", str(legacy), "HEAD"], cwd=root, check=True)
    registered = subprocess.run(["git", "worktree", "list"], cwd=root, capture_output=True, text=True).stdout
    assert "lemurs migrate-worktrees --yes" in run(root, "maurice", "--new", "q", "--requests", h, "--message", "x",
                                                   "--no-start", "--json", status=5)
    assert not (plans / "q").exists() and states()[h] == ("open", None, None)
    assert subprocess.run(["git", "worktree", "list"], cwd=root, capture_output=True, text=True).stdout == registered
    assert str(legacy) in run(root, "migrate-worktrees")
    run(root, "migrate-worktrees", "--yes")
    assert not (root / ".lemurs/.delivery-worktrees").exists()
    run(root, "maurice", "--new", "q", "--requests", h, env={"MOCK_ACTION": "save"})
    assert states()[h] == ("open", None, "q")


def created_at(data):
    return json.loads(data.split(b"\n")[2][8:])["sent"]


globals()[CASE]()
print(f"coordination {CASE}: passed")
