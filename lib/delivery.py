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


def approval_invalidate(root, plan):
    path = safe(root, plan / 'approval.json')
    if path.exists():
        value = load(root, path)
        atomic(root, plan / 'history/approvals' / f'{uuid.uuid4().hex}.json',
               (canonical(value) + '\n').encode(), immutable=True)
        path.unlink()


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


def gh(root, state, *args):
    return run(root, "gh", *args, "--repo", state["repository"])


def gh_json(root, state, *args):
    return json.loads(gh(root, state, *args))


def start_delivery(root, plan):
    parent, state = delivery_state(root, plan)
    role = state.get('active_role', 'work')
    branch = state['branches'][role]
    current = git(root, 'branch', '--show-current')
    if not state.get('started'):
        require(not git(root, 'status', '--porcelain'), 'new delivery requires a clean working tree')
        require(state['stage'] == 'implementation', 'delivery is not approved for implementation')
        state['pending'] = {'operation': 'start', 'branch': branch}
        store_delivery(root, parent, state)
        exists = subprocess.run(['git', 'show-ref', '--verify', '--quiet', f'refs/heads/{branch}'], cwd=root).returncode == 0
        if exists:
            require(git(root, 'rev-parse', branch) == state['start'], 'unexpected delivery work branch content')
            git(root, 'switch', branch)
        else:
            git(root, 'switch', '-c', branch, state['start'])
        require(subprocess.run(['git', 'check-ignore', '-q', '.lemurs/plans/' + parent.name + '/plan.md'], cwd=root).returncode == 0, 'the recorded base must ignore .lemurs; configure local Git excludes before resuming')
        state.update(started=True, pending=None)
        store_delivery(root, parent, state)
    else:
        require(current == branch, f'delivery expects active branch {branch}; inspect checkout before resuming')
    return state


def task_commit(root, plan, task, approval):
    parent, state = delivery_state(root, plan)
    outline = groups(root, plan / 'plan.md')
    group = next(g['id'] for g in outline if task in g['tasks'])
    require(group in {g['id'] for g in state['groups']}, 'correction refers to an unknown review group')
    head = git(root, 'rev-parse', 'HEAD')
    previous = state['commits'][-1]['head'] if state['commits'] else state['start']
    existing = [c for c in state['commits'] if c['plan'] == plan.name and c['task'] == task]
    if existing:
        require(existing[-1]['head'] == head, 'completed task commit changed unexpectedly')
        return
    # Draft compaction changes commit ancestry; corrections begin at the recorded accepted head.
    if parent != plan:
        previous = state.get('correction_head', state['accepted']['head'])
    require(git(root, 'rev-list', '--count', f'{previous}..{head}') in ('0', '1'), 'unexpected commits appeared during task execution')
    state['commits'].append({'plan': plan.name, 'task': task, 'group': group, 'head': head,
                             'empty': previous == head, 'approval': approval})
    if parent != plan:
        state['correction_head'] = head
    store_delivery(root, parent, state)


def accept_delivery(root, plan, approval, evidence):
    parent, state = delivery_state(root, plan)
    require(not git(root, 'status', '--porcelain'), 'accepted delivery must be committed and clean')
    sealed = load(root, approval)
    require(sealed['snapshot'] == snapshot(root, plan, evidence) and sealed['kind'] == 'final', 'final approval does not match accepted content')
    state['accepted'] = {'plan': plan.name, 'prerequisites': evidence, 'head': git(root, 'rev-parse', 'HEAD'), 'tree': git(root, 'rev-parse', 'HEAD^{tree}'), 'approval': approval,
                         'guidance': {f: digest(read(root, f'.lemurs/{f}')) for f in ('instructions.md', 'knowledge.md')}}
    state['stage'] = 'corrections' if parent != plan else 'draft-preparation'
    store_delivery(root, parent, state)


def assert_accepted(root, state):
    require(state['accepted'], 'final internal approval is missing')
    require(not git(root, 'status', '--porcelain'), 'unexplained working tree changes block delivery')
    require(git(root, 'rev-parse', 'HEAD') == state['accepted']['head'], 'source HEAD changed since internal approval')
    require(git(root, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'accepted tree does not match source HEAD')
    accepted = state['accepted']
    sealed = load(root, accepted['approval'])
    evidence = accepted['prerequisites']
    if evidence:
        from coordination import check
        evidence = canonical(check(root, accepted['plan'], 'all'))
    reviewed_plan = safe(root, f".lemurs/plans/{accepted['plan']}")
    require(sealed['snapshot'] == snapshot(root, reviewed_plan, evidence), 'reviewed requirements, guidance, or prerequisites changed')
    require(sealed['required'] == REVIEWERS and sealed['kind'] == 'final' and sealed['plan'] == accepted['plan'], 'final approval identity mismatch')
    for reviewer in REVIEWERS:
        report = sealed['reports'][reviewer]
        require(report['outcome'] == 'approve' and digest(read(root, report['path'])) == report['hash'], 'accepted review evidence changed')
    for name, expected in state['accepted']['guidance'].items():
        require(digest(read(root, f'.lemurs/{name}')) == expected, 'guidance changed; fresh code approval required')


def prepare_history(root, plan, role):
    parent, state = delivery_state(root, plan)
    assert_accepted(root, state)
    require(role in ('draft', 'colleague'), 'invalid delivery destination')
    previous = state.get('preparation')
    if previous and previous.get('complete'):
        require(previous['role'] == role, 'another preparation is pending')
        directory = Path(previous['path'])
        require(git(directory, 'rev-parse', 'HEAD') == previous['head'] and not git(directory, 'status', '--porcelain'), 'prepared history changed')
        return str(directory)
    if previous:
        # Retain failed worktrees; restart native replay from immutable task commits.
        state.setdefault('preparations', []).append(previous)
    directory = safe(root, f'.lemurs/.delivery-worktrees/{parent.name}/{role}-{uuid.uuid4().hex}')
    prep = {'role': role, 'path': str(directory), 'head': state['start'], 'verified': [], 'review': None, 'complete': False}
    state['preparation'] = prep
    state['pending'] = {'operation': 'compact', 'role': role, 'path': str(directory)}
    store_delivery(root, parent, state)
    directory.parent.mkdir(parents=True, exist_ok=True)
    git(root, 'worktree', 'add', '--detach', str(directory), state['start'])
    outline = state.get('grouping') or [{'title': g['title'], 'sources': [g['id']]} for g in state['groups']]
    for index, group in enumerate(outline):
        group_id = f'C{index + 1:03d}'
        commits = [c for c in state['commits'] if c['group'] in group['sources'] and not c['empty']]
        for commit in commits:
            git(directory, 'cherry-pick', '--no-commit', commit['head'])
        expected_tree = git(directory, 'write-tree')
        evidence = parent / 'preparation' / f'{directory.name}-{group_id}.log'
        output = b''
        for original in state['groups']:
            if original['id'] not in group['sources']:
                continue
            checked = subprocess.run(['bash', '-lc', original['verify']], cwd=directory, capture_output=True)
            output += ('$ ' + original['verify'] + '\n').encode() + checked.stdout + checked.stderr
            if checked.returncode:
                atomic(root, evidence, output, immutable=True)
                raise Invalid(f'intermediate verification failed; retained {directory}, evidence {evidence}')
        atomic(root, evidence, output, immutable=True)
        require(git(directory, 'write-tree') == expected_tree and not git(directory, 'diff', '--name-only') and not git(directory, 'ls-files', '--others', '--exclude-standard'), 'verification changed source content')
        git(directory, 'commit', '--allow-empty', '-m', group['title'])
        require(git(directory, 'rev-parse', 'HEAD^{tree}') == expected_tree, 'commit hook changed verified content')
        prep['head'] = git(directory, 'rev-parse', 'HEAD')
        prep['verified'].append({'group': group_id, 'title': group['title'], 'head': prep['head'], 'evidence': str(evidence), 'hash': digest(read(root, evidence))})
        store_delivery(root, parent, state)
    require(git(directory, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'compaction changed accepted content; publication blocked')
    prep['complete'] = True
    state['pending'] = None
    store_delivery(root, parent, state)
    return str(directory)


def preparation_review(root, plan, report):
    parent, state = delivery_state(root, plan)
    prep = state['preparation']
    require(report_fields(root, report)[0] == 'approve', 'Clover must approve compact history')
    require(read(root, report).decode().startswith('# Clover history review\n'), 'history review identity mismatch')
    require(git(Path(prep['path']), 'rev-parse', 'HEAD') == prep['head'], 'compact head changed during review')
    require(git(Path(prep['path']), 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'compact content changed during review')
    require(not git(Path(prep['path']), 'status', '--porcelain'), 'compact source changed during review')
    prep['review'] = {'path': report, 'hash': digest(read(root, report))}
    store_delivery(root, parent, state)


def push_head(root, parent, state, branch, head):
    require(git(root, 'remote', 'get-url', 'origin') == state['remote'], 'origin changed since planning')
    state['pending'] = {'operation': 'push', 'branch': branch, 'head': head}
    store_delivery(root, parent, state)
    remote = run(root, 'git', 'ls-remote', '--heads', 'origin', f'refs/heads/{branch}').decode().split()
    if not remote or remote[0] != head:
        git(root, 'push', 'origin', f'{head}:refs/heads/{branch}')
    remote = run(root, 'git', 'ls-remote', '--heads', 'origin', f'refs/heads/{branch}').decode().split()
    require(remote and remote[0] == head, 'remote branch did not retain intended head')
    state['pending'] = None
    store_delivery(root, parent, state)


def publish_pr(root, plan, role):
    parent, state = delivery_state(root, plan)
    assert_accepted(root, state)
    prep = state['preparation']
    require(prep['role'] == role and prep['review'], 'compact history approval is missing')
    require(digest(read(root, prep['review']['path'])) == prep['review']['hash'], 'history approval was modified')
    directory, head = Path(prep['path']), prep['head']
    require(git(directory, 'rev-parse', 'HEAD') == head and not git(directory, 'status', '--porcelain'), 'prepared history changed')
    require(git(directory, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'prepared tree mismatch')
    branch = state['branches'][role]
    exists = subprocess.run(['git', 'show-ref', '--verify', '--quiet', f'refs/heads/{branch}'], cwd=root).returncode == 0
    if exists:
        require(git(root, 'rev-parse', branch) == head, 'delivery branch already points to another snapshot')
    else:
        git(root, 'branch', branch, head)
    push_head(root, parent, state, branch, head)
    state['pending'] = {'operation': 'create-pr', 'role': role, 'branch': branch, 'head': head}
    store_delivery(root, parent, state)
    matches = gh_json(root, state, 'pr', 'list', '--state', 'all', '--base', state['base'], '--head', branch,
                      '--json', 'number,url,headRefOid,state,isDraft', '--limit', '100')
    require(len(matches) <= 1, 'multiple PRs for the delivery branch; inspect before resuming')
    if not matches:
        title = re.search(r'^# (.+)$', read(root, parent / 'plan.md').decode(), re.M)[1]
        describe_pr(root, parent, state)
        body = read(root, parent / 'pr-description.md')
        require(body.strip(), 'compact PR description is missing')
        gh(root, state, 'pr', 'create', '--draft', '--base', state['base'], '--head', branch,
           '--title', title, '--body-file', str(parent / 'pr-description.md'))
        matches = gh_json(root, state, 'pr', 'list', '--state', 'all', '--base', state['base'], '--head', branch,
                          '--json', 'number,url,headRefOid,state,isDraft', '--limit', '100')
    require(len(matches) == 1 and matches[0]['headRefOid'] == head and matches[0]['state'] == 'OPEN', 'PR does not match intended open snapshot')
    state['prs'][role] = matches[0]
    state['pending'] = None
    state['stage'] = 'author-review' if role == 'draft' else 'colleague-preparation'
    store_delivery(root, parent, state)
    return matches[0]['url']


def activate_published_branch(root, plan, role):
    parent, state = delivery_state(root, plan)
    prep = state['preparation']
    require(role in state['prs'] and prep['role'] == role, 'published preparation is missing')
    directory = Path(prep['path'])
    require(git(root, 'rev-parse', 'HEAD') in (state['accepted']['head'], prep['head']), 'source HEAD changed before branch activation')
    require(not git(root, 'status', '--porcelain'), 'working tree changed before branch activation')
    # Remove only a clean controller-owned worktree; never reset either published branch.
    if directory.exists():
        require(git(directory, 'rev-parse', 'HEAD') == prep['head'] and not git(directory, 'status', '--porcelain'), 'prepared worktree changed')
        git(root, 'worktree', 'remove', str(directory))
    git(root, 'switch', state['branches'][role])
    require(git(root, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'published source mismatch')
    state['accepted']['head'] = prep['head']
    state['active_role'] = role
    state.setdefault('preparations', []).append(prep)
    state['preparation'] = None
    store_delivery(root, parent, state)



def describe_pr(root, plan, state):
    text = read(root, plan / 'plan.md').decode()
    def section(name):
        found = re.search(rf'^## {name}\n(.*?)(?=^## |\Z)', text, re.M | re.S)
        return found[1].strip() if found else ''
    order = '\n'.join(f"{i + 1}. {item['title']}" for i, item in enumerate(state['preparation']['verified']))
    checks = '\n'.join(f"- `{item['verify']}`" for item in state['groups'])
    body = section('Goal') + '\n\n' + section('Acceptance Criteria')
    body += '\n\nCommit reading order:\n\n' + order
    body += '\n\nValidation (passed at the corresponding intermediate commits):\n\n' + checks
    body += '\n\nThe final tree matches the internally accepted implementation. CI results are reported separately by GitHub.'
    if section('Limitations'):
        body += '\n\nLimitations:\n\n' + section('Limitations')
    atomic(root, plan / 'pr-description.md', (body + '\n').encode())


def grouping_candidate(root, plan):
    parent, state = delivery_state(root, plan)
    outline = state.get('grouping') or [{'title': g['title'], 'sources': [g['id']]} for g in state['groups']]
    path = parent / 'grouping-candidate.json'
    atomic(root, path, (canonical(outline) + '\n').encode())
    return str(path)


def apply_grouping(root, plan):
    parent, state = delivery_state(root, plan)
    proposed = json.loads(read(root, parent / 'grouping-candidate.json'))
    require(isinstance(proposed, list) and proposed, 'grouping must be a nonempty list')
    sources = []
    for item in proposed:
        require(set(item) == {'title', 'sources'} and isinstance(item['title'], str) and item['title'].strip() and '\n' not in item['title'], 'invalid logical commit title')
        require(isinstance(item['sources'], list) and item['sources'], 'logical commits must include planned groups')
        sources += item['sources']
    require(sorted(sources) == sorted(g['id'] for g in state['groups']), 'grouping must preserve every planned group and its verification exactly once')
    if state.get('preparation'):
        state.setdefault('preparations', []).append(state['preparation'])
    atomic(root, parent / 'history/groupings' / f'{uuid.uuid4().hex}.json', (canonical(proposed) + '\n').encode(), immutable=True)
    state.update(grouping=proposed, preparation=None)
    store_delivery(root, parent, state)


def preparation_context(root, plan):
    parent, state = delivery_state(root, plan)
    return canonical({'accepted': state['accepted'], 'preparation': state.get('preparation'), 'groups': state['groups'], 'grouping': state.get('grouping')})


def main():
    root = Path(sys.argv[1]).resolve()
    command, name, *args = sys.argv[2:]
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name), "invalid plan name")
    plan = safe(root, f".lemurs/plans/{name}")
    if command == "target":
        value = target(root, plan, *args)
        print(f"{value['repository']} {value['base']} at {value['start']}")
    elif command == "groups":
        groups(root, args[0])
    elif command == "activate":
        activate_delivery(root, plan, *args)
    elif command == "status":
        delivery_status(root, plan)
    elif command == "start":
        start_delivery(root, plan)
    elif command == "task-commit":
        task_commit(root, plan, *args)
    elif command == "accept":
        accept_delivery(root, plan, *args)
    elif command == "prepare":
        print(prepare_history(root, plan, *args))
    elif command == "preparation-review":
        preparation_review(root, plan, *args)
    elif command == "publish":
        print(publish_pr(root, plan, *args))
    elif command == "activate-branch":
        activate_published_branch(root, plan, *args)
    elif command == "grouping-candidate":
        print(grouping_candidate(root, plan))
    elif command == "grouping-apply":
        apply_grouping(root, plan)
    elif command == "preparation-context":
        print(preparation_context(root, plan))
    elif command == "field":
        _, value = delivery_state(root, plan)
        for key in args:
            value = value.get(key) if isinstance(value, dict) else None
        print(value if isinstance(value, str) else canonical(value))
    elif command == "snapshot":
        print(snapshot(root, plan, args[0]))
    elif command == "approval-begin":
        print(approval_begin(root, plan, *args))
    elif command == "approval-invalidate":
        approval_invalidate(root, plan)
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
