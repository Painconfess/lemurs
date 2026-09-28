"""Durable schema-4 review and delivery operations; provider execution stays in Bash."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import uuid
from urllib.parse import quote

from coordination import Invalid, atomic, canonical, read, require, safe

FORMAT = 1
REVIEWERS = ["julien", "clover"]


def run(root, *args, **kwargs):
    result = subprocess.run(args, cwd=root, capture_output=True, **kwargs)
    require(result.returncode == 0, f"{args[0]} failed: {result.stderr.decode(errors='replace').strip()}")
    return result.stdout


def git(root, *args):
    return run(root, "git", *args).decode().strip()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def load(root, path):
    value = json.loads(read(root, path))
    require(isinstance(value, dict) and value.get("format") == FORMAT,
            "unsupported delivery format; use a compatible beta (no state was migrated)")
    return value


def save(root, path, value):
    atomic(root, path, (canonical(value) + "\n").encode())


def snapshot(root, plan, evidence):
    """Read-only content identity, independent of task status and commit boundaries."""
    paths = set(run(root, "git", "ls-files", "-z", "--cached", "--others", "--exclude-standard").split(b"\0"))
    contents = []
    for raw in sorted(paths - {b""}):
        path = root / os.fsdecode(raw)
        if path.is_symlink():
            content, mode = os.fsencode(os.readlink(path)), "link"
        elif path.is_file():
            content, mode = path.read_bytes(), "executable" if path.stat().st_mode & 0o111 else "file"
        else:
            require(not path.exists(), f"unsupported source entry: {path}")
            continue
        contents.append([os.fsdecode(raw), mode, digest(content)])
    text = read(root, plan / "plan.md").decode()
    text = re.sub(r"^(status|updated):.*$", "", text, flags=re.M)
    text = re.sub(r"^(### T\d{3}) \[(pending|review|done|blocked)\]", r"\1", text, flags=re.M)
    guidance = [(name, digest(read(root, f".lemurs/{name}")))
                for name in ("instructions.md", "knowledge.md")]
    return digest(canonical([contents, text, guidance, evidence]).encode())


def approval_begin(root, plan, kind, target, evidence):
    path = plan / "approval.json"
    current = {"format": FORMAT, "plan": plan.name, "snapshot": snapshot(root, plan, evidence),
               "kind": kind, "target": target, "required": REVIEWERS, "reports": {}}
    if safe(root, path).exists():
        previous = load(root, path)
        if all(previous.get(key) == current[key] for key in ("plan", "snapshot", "kind", "target", "required")):
            current = previous
        else:
            atomic(root, plan / "history" / "approvals" / f"{uuid.uuid4().hex}.json",
                   (canonical(previous) + "\n").encode(), immutable=True)
    save(root, path, current)
    return current["snapshot"]


def report_fields(root, report):
    text = read(root, report).decode()
    fields = []
    for section in ("Outcome", "Feedback", "Evidence", "User Decision"):
        found = re.search(rf"^## {section}\n\s*\n([^\n]+)", text, re.M)
        require(found, f"missing review field: {section}")
        fields.append(found[1])
    return fields


def approval_record(root, plan, reviewer, report, expected, evidence):
    value = load(root, plan / "approval.json")
    require(reviewer in value["required"] == REVIEWERS, "unexpected reviewer set")
    require(value["snapshot"] == expected == snapshot(root, plan, evidence),
            "reviewed content or guidance changed; fresh approvals required")
    fields = report_fields(root, report)
    text = read(root, report).decode()
    require(text.startswith(f"# {reviewer.title()} {value['kind']} review\n"), "review identity mismatch")
    require(f"- Plan: `{plan.name}`" in text, "review plan mismatch")
    require(f"- Target: `{value['target']}`" in text, "review target mismatch")
    value["reports"][reviewer] = {"path": str(report), "hash": digest(text.encode()), "outcome": fields[0]}
    save(root, plan / "approval.json", value)


def approval_report(root, plan, reviewer):
    value = load(root, plan / "approval.json")
    require(value["required"] == REVIEWERS, "reviewer set changed")
    report = value["reports"].get(reviewer)
    if report and report["outcome"] == "approve":
        require(digest(read(root, report["path"])) == report["hash"], "retained review was modified")
        return report["path"]
    return ""


def approval_check(root, plan, evidence):
    value = load(root, plan / "approval.json")
    require(value["snapshot"] == snapshot(root, plan, evidence), "approval snapshot changed")
    require(value["required"] == REVIEWERS and all(approval_report(root, plan, r) for r in REVIEWERS),
            "complete approval set required")
    return value["snapshot"]


def approval_seal(root, plan, evidence):
    approval_check(root, plan, evidence)
    data = read(root, plan / "approval.json")
    path = plan / "history" / "approvals" / f"{digest(data)}.json"
    atomic(root, path, data, immutable=True)
    return str(path)


def validate_set_report(root, text, target):
    match = re.search(r"^- Approval set: `([^`]+)`$", text, re.M)
    require(match, "schema-4 completion requires complete approval evidence")
    value = load(root, match[1])
    require(safe(root, match[1]).parent == root / f".lemurs/plans/{value['plan']}/history/approvals", "approval is outside plan history")
    require(f"- Plan: `{value['plan']}`" in text, "approval plan mismatch")
    require(value["required"] == REVIEWERS and value["target"] == target and value["kind"] == "task",
            "approval identity mismatch")
    require(f"- Reviewed snapshot: `{value['snapshot']}`" in text, "approval snapshot mismatch")
    paths = [match[1]]
    for reviewer in REVIEWERS:
        report = value["reports"][reviewer]
        require(report["outcome"] == "approve" and digest(read(root, report["path"])) == report["hash"],
                "reviewer approval missing or modified")
        require(read(root, report["path"]).decode().startswith(f"# {reviewer.title()} task review\n"),
                "reviewer identity mismatch")
        paths.append(report["path"])
    return paths






def api(root, state, endpoint, paginate=False):
    args = ["gh", "api", f"repos/{state['repository']}/{endpoint}"]
    if paginate:
        args += ["--paginate", "--slurp"]
    value = json.loads(run(root, *args))
    return [item for page in value for item in page] if paginate else value


def delivery_state(root, plan):
    link = plan / "delivery-link.json"
    if safe(root, link).exists():
        parent = load(root, link)["parent"]
        require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", parent), "invalid parent delivery")
        plan = safe(root, f".lemurs/plans/{parent}")
    state = load(root, plan / "delivery.json")
    require(state["checkout"] == str(root), "delivery belongs to another checkout; beta checkout migration is unsupported")
    return plan, state


def store_delivery(root, plan, state):
    save(root, plan / "delivery.json", state)


def groups(root, path):
    text = read(root, path).decode()
    sections = re.findall(r"^## Review Commits\n(.*?)(?=^## |\Z)", text, re.M | re.S)
    require(len(sections) == 1, "approved plans require one Review Commits section")
    headers = list(re.finditer(r"^#### (C\d{3}) (.+)$", sections[0], re.M))
    result, seen = [], set()
    for index, heading in enumerate(headers):
        end = headers[index + 1].start() if index + 1 < len(headers) else len(sections[0])
        body = sections[0][heading.end():end]
        fields = {}
        for key in ("Tasks", "Verify"):
            values = re.findall(rf"^- {key}: (.+)$", body, re.M)
            require(len(values) == 1, f"{heading[1]} requires one inline {key} field")
            fields[key] = values[0]
        tasks = fields['Tasks'].split()
        require(tasks and all(re.fullmatch(r"T\d{3}", task) and task not in seen for task in tasks), "review tasks must be mapped once")
        seen.update(tasks)
        result.append({"id": heading[1], "title": heading[2], "tasks": tasks, "verify": fields["Verify"]})
    task_ids = re.findall(r"^### (T\d{3}) \[", text, re.M)
    require(result and len({g['id'] for g in result}) == len(result), "review group IDs must be unique")
    require(seen == set(task_ids) and sum(len(g['tasks']) for g in result) == len(task_ids), "map every task exactly once to a review commit")
    return result


def target(root, plan, base):
    path = plan / "delivery.json"
    if safe(root, path).exists():
        _, state = delivery_state(root, plan)
        baseline = load(root, plan / "history/target.json")
        require(all(state[key] == baseline[key] for key in ("repository", "remote", "base", "start", "author")), "pinned target record changed")
        require(not base or base == state["base"], "approved target is pinned; create a new plan to change it")
        api(root, state, f"branches/{quote(state['base'], safe='')}")
        return state
    require(re.search(r"^status: draft$", read(root, plan / "plan.md").decode(), re.M), "missing delivery record for approved plan")
    require(not git(root, "check-ref-format", "--branch", base).startswith("-"), "invalid target branch")
    remote = git(root, "remote", "get-url", "origin")
    repository_info = json.loads(run(root, "gh", "repo", "view", "--json", "nameWithOwner,viewerPermission"))
    repository = repository_info["nameWithOwner"]
    origin_path = re.search(r"[:/]([^/:]+/[^/]+?)(?:\.git)?$", remote)
    require(origin_path and origin_path[1].lower() == repository.lower(), "GitHub target must match origin; fork automation is unsupported")
    require(repository_info["viewerPermission"] in ("WRITE", "MAINTAIN", "ADMIN"), "delivery requires push permission on the target repository")
    state = {"format": FORMAT, "checkout": str(root), "repository": repository, "remote": git(root, "remote", "get-url", "origin"), "base": base}
    branch = api(root, state, f"branches/{quote(base, safe='')}")
    start = branch["commit"]["sha"]
    git(root, "fetch", "origin", f"refs/heads/{base}")
    require(git(root, "rev-parse", "FETCH_HEAD") == start, "target moved during planning; retry target selection")
    author = json.loads(run(root, "gh", "api", "user"))["login"]
    token = uuid.uuid4().hex[:12]
    stem = f"lemurs/{plan.name}-{token}"
    state.update(start=start, author=author, stage="planning", branches={"work": stem + "-work", "draft": stem + "-draft", "colleague": stem + "-colleague"},
                 prs={}, groups=[], commits=[], feedback={}, rounds=[], pending=None, accepted=None)
    atomic(root, plan / "history/target.json", (canonical(state) + "\n").encode(), immutable=True)
    store_delivery(root, plan, state)
    return state


def activate_delivery(root, plan, candidate):
    state = target(root, plan, load(root, plan / "delivery.json")["base"])
    outline = groups(root, candidate)
    if state["stage"] == "planning":
        state.update(stage="implementation", groups=outline)
    else:
        # Completed task mappings stay pinned; new in-scope tasks may extend the outline.
        completed = {c['task'] for c in state['commits'] if c['plan'] == plan.name}
        old = {task: g['id'] for g in state['groups'] for task in g['tasks']}
        new = {task: g['id'] for g in outline for task in g['tasks']}
        require(all(old[t] == new.get(t) for t in completed), "completed task grouping is immutable")
        state['groups'] = outline
    store_delivery(root, plan, state)




def delivery_status(root, plan):
    parent, state = delivery_state(root, plan)
    text = read(root, plan / 'plan.md').decode()
    active = re.search(r'^### (T\d{3}) \[(pending|review|blocked)\] (.+)$', text, re.M)
    role = 'colleague' if 'colleague' in state['prs'] else 'draft'
    print(f"Stage: {state['stage']}\nTask: {active[1] + ' ' + active[3] if active else 'none'}")
    print(f"Target: {state['repository']} {state['base']} at {state['start']}")
    print(f"PR: {state['prs'].get(role, {}).get('url', 'not created')}")
    print(f"Checks: {state.get('ci', {}).get('result', 'not verified')}")
    print(f"Blocker: {state.get('pending') or ('task blocked' if active and active[2] == 'blocked' else 'none recorded')}")
    actions = {'planning': 'approve the plan with Maurice', 'implementation': 'run mort', 'draft-preparation': 'rerun mort',
               'author-review': 'review the draft; pr --fix or pr --handoff', 'corrections': 'pr --fix to resume',
               'colleague-preparation': 'pr --handoff to resume', 'colleague-review': 'colleague review; pr --fix; manual merge'}
    print(f"Next: {actions[state['stage']]}")


def main():
    root = Path(sys.argv[1]).resolve()
    command, name, *args = sys.argv[2:]
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name), "invalid plan name")
    plan = safe(root, f".lemurs/plans/{name}")
    if command == "target":
        value = target(root, plan, *args)
        print(f"{value['repository']} {value['base']} at {value['start']}")
    elif command == "activate":
        activate_delivery(root, plan, *args)
    elif command == "status":
        delivery_status(root, plan)
    elif command == "snapshot":
        print(snapshot(root, plan, args[0]))
    elif command == "approval-begin":
        print(approval_begin(root, plan, *args))
    elif command == "approval-record":
        approval_record(root, plan, *args)
    elif command == "approval-report":
        print(approval_report(root, plan, *args))
    elif command == "approval-seal":
        print(approval_seal(root, plan, *args))
    elif command == "approval-check":
        print(approval_check(root, plan, *args))
    else:
        raise Invalid(f"unknown delivery operation: {command}")


if __name__ == "__main__":
    try:
        main()
    except (Invalid, OSError, ValueError, KeyError) as error:
        print(f"lemurs: delivery: {error}", file=sys.stderr)
        sys.exit(1)
