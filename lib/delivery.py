"""Durable schema-5 review and delivery operations; provider execution stays in Bash."""
from datetime import datetime, timezone
import difflib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import shlex
import subprocess
import sys
import tempfile
import time
import uuid
from urllib.parse import quote

from coordination import local_guidance, mailbox, requests, LIMIT, Invalid, atomic, canonical, read, require, safe
import events as plan_events

FORMAT = 1
REVIEWERS = ["julien", "clover"]
TASK_ONLY_REVIEWERS = ["julien"]
TDD_EVIDENCE_FIELDS = ("kind", "owner", "group", "start", "entry_tree", "entry", "tests", "prior", "patch", "red", "red_error")


def run(root, *args, **kwargs):
    if not os.environ.get('LEMURS_PREPARING'):
        result = subprocess.run(args, cwd=root, capture_output=True, **kwargs)
    else:
        data = kwargs.pop('input', None)
        with subprocess.Popen(args, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              stdin=subprocess.PIPE if data is not None else None, start_new_session=True, **kwargs) as process:
            try:
                out, err = process.communicate(input=data)
            except BaseException:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.communicate()
                raise
        result = subprocess.CompletedProcess(args, process.returncode, out, err)
    require(result.returncode == 0, f"{args[0]} failed: {result.stderr.decode(errors='replace').strip()}")
    return result.stdout


def git(root, *args):
    return run(root, "git", *args).decode().strip()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def design_section(text):
    sections = re.findall(r'^## Design[ \t]*\n(.*?)(?=^## |\Z)', text, re.M | re.S)
    require(len(sections) <= 1, 'duplicate Design section')
    return sections[0].strip() if sections else ''


def design_reference(text):
    section = design_section(text)
    fields = re.findall(r'^- Artifacts:(.*)$', text, re.M)
    if not fields:
        return None
    require(len(fields) == 1 and '- Artifacts:' in section and
            re.fullmatch(r' [0-9a-f]{64}', fields[0]), 'invalid Design Artifacts reference')
    return fields[0].strip()


def design_manifest(root, directory, *, retained=False):
    directory = safe(root, directory)
    require(directory.is_dir(), f'missing design bundle: {directory}')
    manifest = {}
    def visit(path):
        safe(root, path)
        if path.is_dir():
            for child in sorted(path.iterdir()):
                visit(child)
        else:
            require(path.is_file(), f'unsupported design artifact: {path}')
            if retained:
                require(path.stat().st_mode & 0o777 == 0o444, f'design snapshot permissions changed: {path}')
            manifest[path.relative_to(directory).as_posix()] = digest(read(root, path, limit=None))
    visit(directory)
    require(manifest, 'empty design bundle')
    return dict(sorted(manifest.items()))


def design_bundle(root, plan, text, *, candidate=False):
    reference = design_reference(text)
    if not reference:
        return None
    owners = [plan]
    if safe(root, plan / 'delivery-link.json').exists():
        owners.append(delivery_state(root, plan)[0])
    for owner in owners:
        directory = safe(root, owner / 'design/snapshots' / reference)
        if (directory / 'manifest.json').exists():
            require((directory / 'manifest.json').stat().st_mode & 0o777 == 0o444, 'design manifest permissions changed')
            require({p.name for p in directory.iterdir()} == {'files', 'manifest.json'}, 'unexpected design snapshot entries')
            manifest = design_manifest(root, directory / 'files', retained=True)
            require(read(root, directory / 'manifest.json', limit=None) == (canonical(manifest) + '\n').encode(),
                    'design snapshot manifest changed')
            require(digest(canonical(manifest).encode()) == reference, 'design snapshot bytes changed')
            return directory / 'files', manifest
    require(candidate, 'missing approved design snapshot')
    directory = plan / 'design/candidate'
    manifest = design_manifest(root, directory)
    require(digest(canonical(manifest).encode()) == reference, 'design candidate bytes changed; fingerprint and approve again')
    return directory, manifest


def design_freeze(root, plan, text):
    bundle = design_bundle(root, plan, text, candidate=True)
    if not bundle:
        return
    source, manifest = bundle
    reference = design_reference(text)
    destination = safe(root, plan / 'design/snapshots' / reference)
    if source != plan / 'design/candidate':
        return
    design_publish(root, source, manifest, destination)
    design_bundle(root, plan, text)


def design_publish(root, source, manifest, destination):
    destination = safe(root, destination)
    encoded = (canonical(manifest) + '\n').encode()
    if destination.exists():
        require(design_manifest(root, destination / 'files', retained=True) == manifest and
                read(root, destination / 'manifest.json', limit=None) == encoded, 'design snapshot collision')
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    # Rename a complete bundle; a killed writer leaves only an unreferenced staging directory.
    with tempfile.TemporaryDirectory(prefix='.publish-design-', dir=destination.parent) as temporary:
        staged = Path(temporary) / 'bundle'
        for name in manifest:
            data = read(root, source / name, limit=None)
            require(digest(data) == manifest[name], 'design candidate changed during publication')
            atomic(root, staged / 'files' / name, data, immutable=True, limit=None)
        require(design_manifest(root, source) == manifest, 'design candidate changed during publication')
        require(design_manifest(root, staged / 'files', retained=True) == manifest, 'incomplete design snapshot')
        atomic(root, staged / 'manifest.json', encoded, immutable=True, limit=None)
        os.rename(staged, destination)


def design_context(root, plan, path=None):
    text = read(root, path or plan / 'plan.md').decode()
    if path is None and safe(root, plan / 'delivery.json').exists():
        state = load(root, plan / 'delivery.json')
        if state.get('contract'):
            text = current_contract(root, plan).decode()
    bundle = design_bundle(root, plan, text, candidate=path is not None)
    section = design_section(text)
    result = '\nApproved Design requirements:\n' + section if section else ''
    if bundle:
        directory, manifest = bundle
        result += '\nApproved design artifacts (private reference; disposable prototype code):\n' + str(directory)
        result += '\n' + '\n'.join(f'- {name} ({hashed})' for name, hashed in manifest.items())
    if safe(root, plan / 'delivery-link.json').exists():
        parent, _ = delivery_state(root, plan)
        contract = current_contract(root, parent).decode()
        result += '\nParent approved Design requirements:\n' + design_section(contract)
        bundle = design_bundle(root, parent, contract)
        if bundle:
            directory, manifest = bundle
            result += '\n' + str(directory) + '\n' + '\n'.join(f'- {name} ({hashed})' for name, hashed in manifest.items())
    return result


def load(root, path):
    value = json.loads(read(root, path))
    require(isinstance(value, dict) and value.get("format") == FORMAT,
            "unsupported delivery format; use a compatible Lemurs version (no state was migrated)")
    return value


def save(root, path, value):
    atomic(root, path, (canonical(value) + "\n").encode())


def execution_evidence(root, plan, *, include_combined):
    paths = []
    for pattern in ('reviews/*.md', 'runs/*.md', 'history/revisions/*/record.md',
                    'history/activation.md', 'history/completion.md', 'plan.md'):
        for path in sorted(plan.glob(pattern)):
            safe(root, path)
            if path.parent.name == 'reviews':
                with path.open() as report:
                    heading = report.readline().rstrip('\n')
                if not heading.startswith(('# Julien ', '# Clover ')) and not (
                        include_combined and heading in ('# Lemurs task review', '# Lemurs final review')):
                    continue
            paths.append(path.relative_to(plan).as_posix())
    return paths


def analysis_lines(result, paths):
    def line(value):
        return isinstance(value, str) and value.strip() and all(c.isprintable() for c in value)
    require(isinstance(result, dict) and line(result.get('summary')), 'missing analysis summary')
    lines = [result['summary']]
    for field in ('findings', 'proposals'):
        require(isinstance(result.get(field), list), 'missing ' + field)
        for item in result[field]:
            keys = ('finding', 'resolution', 'uncertainty') if field == 'findings' else ('wording', 'gap')
            require(isinstance(item, dict) and all(line(item.get(k)) for k in keys),
                    'incomplete analysis ' + field)
            evidence = item.get('evidence')
            label = ('finding' if field == 'findings' else 'proposal') + ' ' + repr(item[keys[0]])
            require(isinstance(evidence, list), f'{label} requires an evidence list')
            require(evidence, f'{label} has an empty evidence list')
            for path in evidence:
                require(path in paths, f'{label} cites unknown evidence path {path!r}')
            for k in keys:
                lines.append(k.capitalize() + ': ' + item[k])
            lines.append('Evidence: ' + ', '.join(evidence))
    return lines


def analysis_publication(root, staged, report, candidate, baseline):
    value = json.loads(read(root, staged, limit=None))
    journal_path = root / '.lemurs/.knowledge-publications'
    journal = read(root, journal_path, limit=None)
    offset = value['journal_offset']
    source = str(report.relative_to(root))
    proposed = value['candidate'].encode()
    after = run(root, 'git', 'hash-object', '--stdin', input=proposed).decode().strip()
    record = f"{value['baseline']}\t{after}\t{source}\n".encode()
    published = record in journal[offset:].splitlines(keepends=True)
    for pending in journal_path.parent.glob('.knowledge-publication-pending.*'):
        if read(root, pending) != record:
            continue
        current = git(root, 'hash-object', '--', '.lemurs/knowledge.md')
        require(published or current in (value['baseline'], after), 'interrupted knowledge publication conflicts with current facts')
        if current == after and not published:
            atomic(root, journal_path, journal + record)
            published = True
        safe(root, pending).unlink()
    if published:
        print('published')
    elif after == value['baseline']:
        print('unchanged')
    elif baseline != value['baseline']:
        print('discarded after concurrent knowledge change')
    else:
        atomic(root, candidate, value['candidate'].encode())
        print('publish')


def completion_analysis(root, plan, operation, *args):
    history = plan / 'history'
    staged = history / 'completion-analysis.json'
    report = history / 'completion-analysis.md'
    if operation in ('evidence', 'recurrence-evidence'):
        print('Execution evidence under ' + str(plan) + ':')
        print('\n'.join(execution_evidence(root, plan, include_combined=operation == 'evidence')))
        if (plan / 'history/completion.md').exists():
            print('Inspect checkpoint files with git show TREE:path, using tree ' + completion_source(root, plan)['tree'])
        return
    if operation in ('stage', 'publication'):
        candidate = safe(root, args[1] if operation == 'stage' else args[0])
        require(candidate.parent == root / '.lemurs' and candidate.name.startswith('.knowledge-candidate.')
                and candidate.is_file(), 'invalid analysis knowledge candidate')
    if operation == 'stage':
        baseline, _, offset = args
        response = sys.stdin.read()
        lines = response.strip().split('\n')
        if lines[0] == '```json' and lines[-1] == '```':
            response = '\n'.join(lines[1:-1])
        result = json.loads(response)
        lines = analysis_lines(result, execution_evidence(root, plan, include_combined=True))
        previous = Path(baseline).read_bytes()
        proposed = read(root, candidate, limit=None).decode()
        changes = [line for line in difflib.unified_diff(previous.decode().splitlines(), proposed.splitlines(), n=0)
                   if line.startswith(('+', '-'))][2:]
        baseline = run(root, 'git', 'hash-object', '--stdin', input=previous).decode().strip()
        save(root, staged, dict(format=FORMAT, lines=lines, proposals=bool(result['proposals']),
                                baseline=baseline, candidate=proposed, changes=changes, journal_offset=int(offset)))
    elif operation == 'publication':
        analysis_publication(root, staged, report, candidate, args[1])
    elif operation == 'finish':
        value = json.loads(read(root, staged, limit=None))
        decision = 'Yes' if value['proposals'] else 'No'
        lines = value['lines']
        if args[0].startswith('published'):
            lines.extend('Knowledge change: ' + change for change in value['changes'])
        lines.append('Knowledge: ' + args[0] + '. Human decision needed: ' + decision)
        atomic(root, report, ('\n'.join(lines) + '\n').encode(), immutable=True)
        safe(root, staged).unlink()
    else:
        raise Invalid('unknown analysis operation')


def retrospective_audit(name):
    return f'.lemurs/.locks/plans/{name}/planning-audit.json'


def retrospective_readers(root):
    for path in safe(root, '.lemurs/.locks/plans').glob('*/planning-audit.json'):
        audit = planning_audit_load(root, path)
        try:
            os.kill(audit['pid'], 0)
        except ProcessLookupError:
            continue
        yield path, audit


def planning_identity(root, name):
    directory = safe(root, f'.lemurs/.locks/plans/{name}')
    value = load(root, directory / 'planning-session.json')
    require(type(value.get('pid')) is int and value['pid'] > 0 and
            isinstance(value.get('token'), str) and re.fullmatch(r'[0-9a-f]{32}', value['token']),
            f'invalid planning owner for {name}; reopen the planning session')
    require(read(root, directory / 'pid').decode().strip() == str(value['pid']),
            f'planning lock owner mismatch for {name}; reopen the planning session')
    os.kill(value['pid'], 0)
    return value


def planning_tree(root, name, excluded=()):
    directory = root / '.lemurs/plans' / name
    result = {}

    def visit(path):
        relative = str(path.relative_to(root))
        if any(relative == item or relative.startswith(item + '/') for item in excluded):
            return
        info = path.lstat()
        if path.is_symlink():
            result[relative] = ['link', info.st_mode, os.readlink(path)]
        elif path.is_dir():
            result[relative] = ['directory']
            for child in sorted(path.iterdir()):
                visit(child)
        else:
            require(path.is_file(), f'unsupported plan data: {relative}')
            result[relative] = ['file', info.st_mode, digest(path.read_bytes())]

    if directory.exists() or directory.is_symlink():
        visit(directory)
    return result


def planning_audit_load(root, path):
    value = load(root, path)
    require(value.get('selected') == Path(path).parent.name and
            type(value.get('pid')) is int and value['pid'] > 0 and
            isinstance(value.get('token'), str) and re.fullmatch(r'[0-9a-f]{32}', value['token']) and
            all(isinstance(value.get(k), dict) for k in ('baseline', 'owners')) and
            all(isinstance(value.get(k), list) for k in ('errors', 'excluded', 'sessions')),
            'malformed retrospective planning audit; retain the report and reopen')
    require(read(root, Path(path).parent / 'pid').decode().strip() == str(value['pid']),
            'retrospective audit owner mismatch')
    return value


def planning_changes(before, after):
    return sorted(path for path in before.keys() | after.keys() if before.get(path) != after.get(path))


def planning_session(root, name, operation, owner, token):
    require(read(root, '.lemurs/.knowledge.lock/pid').decode().strip() == owner,
            'planning ownership requires publication lock')
    directory = safe(root, f'.lemurs/.locks/plans/{name}')
    path = directory / 'planning-session.json'
    identity = {'format': FORMAT, 'pid': int(owner), 'token': token}
    if operation == 'start' and path.exists():
        require(planning_identity(root, name) == identity, f'planning session changed: {name}')
        return
    if operation == 'finish':
        require(planning_identity(root, name) == identity, f'planning session changed: {name}')
    else:
        require(read(root, directory / 'pid').decode().strip() == owner, 'planning lock is not owned')
    for audit_path, audit in retrospective_readers(root):
        if name != audit['selected']:
            current = planning_tree(root, name)
            previous = audit['owners'].get(name)
            if operation == 'start':
                if previous:
                    audit['errors'].append(f'abandoned planning session for {name}: {previous}')
                changes = planning_changes(audit['baseline'].get(name, {}), current)
                audit['errors'].extend(changes)
                if changes:
                    audit.setdefault('violations', []).append({'plan': name, 'before': audit['baseline'].get(name, {}), 'after': current})
                audit['owners'][name] = identity
                audit['sessions'].append({'plan': name, **identity})
            elif previous == identity:
                audit['baseline'][name] = current
                del audit['owners'][name]
            else:
                audit['errors'].append(f'unregistered planning completion for {name}: {identity}')
            save(root, audit_path, audit)
    if operation == 'start':
        save(root, path, identity)
    else:
        path.unlink()


def retrospective_planning(root, name, operation, owner, token, *excluded):
    require(read(root, '.lemurs/.knowledge.lock/pid').decode().strip() == owner,
            'retrospective audit requires publication lock')
    audit_path = retrospective_audit(name)
    require(read(root, f'.lemurs/.locks/plans/{name}/pid').decode().strip() == owner,
            'retrospective audit requires plan ownership')
    if operation == 'begin':
        require(not safe(root, audit_path).exists(), 'retrospective audit already exists')
        audit = {'format': FORMAT, 'pid': int(owner), 'token': token, 'selected': name,
                 'baseline': {}, 'owners': {}, 'sessions': [], 'errors': [],
                 'excluded': [str(safe(root, p).relative_to(root)) for p in excluded if p]}
        locks = safe(root, '.lemurs/.locks/plans')
        for lock in sorted(locks.iterdir()):
            if lock.name == name or not (lock / 'planning-session.json').exists():
                continue
            try:
                identity = planning_identity(root, lock.name)
                audit['owners'][lock.name] = identity
                audit['sessions'].append({'plan': lock.name, **identity})
            except (Invalid, OSError, ValueError, KeyError) as error:
                audit['errors'].append(f'planning session {lock.name} needs recovery: {error}')
        for plan in sorted(safe(root, '.lemurs/plans').iterdir()):
            if plan.name not in audit['owners']:
                audit['baseline'][plan.name] = planning_tree(root, plan.name, audit['excluded'])
        save(root, audit_path, audit)
        return
    audit = planning_audit_load(root, audit_path)
    require(audit['pid'] == int(owner) and audit['token'] == token and audit['selected'] == name,
            'retrospective audit identity changed; retained for recovery')
    if operation == 'ready':
        audit['excluded'] = [str(safe(root, p).relative_to(root)) for p in excluded if p]
        audit['baseline'][name] = planning_tree(root, name, audit['excluded'])
        save(root, audit_path, audit)
        return
    if operation == 'cleanup':
        safe(root, audit_path).unlink()
        return
    current = {}
    errors = list(audit['errors'])
    for peer, identity in audit['owners'].items():
        try:
            require(peer != name and planning_identity(root, peer) == identity,
                    f'planning session identity changed: {peer}')
        except (Invalid, OSError, ValueError, KeyError) as error:
            errors.append(f'planning session {peer} needs recovery: {error}')
    names = set(audit['baseline']) | {p.name for p in safe(root, '.lemurs/plans').iterdir()}
    for peer in sorted(names - audit['owners'].keys()):
        current[peer] = planning_tree(root, peer, audit['excluded'])
        errors.extend(planning_changes(audit['baseline'].get(peer, {}), current[peer]))
    audit['after'] = current
    audit['errors'] = errors
    save(root, audit_path, audit)
    require(not errors, 'Unexpected plan-data changes detected:\n' + '\n'.join(errors))


STORAGE = '.lemurs/worktree-storage.json'
LEGACY = '.lemurs/.delivery-worktrees'


def worktree_storage(root, pin=False):
    path = safe(root, STORAGE)
    if path.exists():
        value = load(root, path)
        require(value.get('checkout') == str(root), 'worktree storage belongs to another checkout')
    else:
        base = Path(os.environ.get('XDG_STATE_HOME') or Path.home() / '.local/state')
        require(base.is_absolute(), 'XDG_STATE_HOME must be absolute')
        directory = (base / 'lemurs/worktrees' / digest(os.fsencode(root))).resolve()
        value = {'format': FORMAT, 'checkout': str(root), 'path': str(directory), 'migrations': {}}
    directory = Path(value['path'])
    require(directory.is_absolute() and directory == directory.resolve(), 'worktree storage must be canonical and absolute')
    for ancestor in (directory, *directory.parents):
        require(not (ancestor / '.git').exists() and not (ancestor / '.git').is_symlink(),
                f'worktree storage is inside a Git checkout: {ancestor}')
    if pin and not path.exists():
        atomic(root, path, (canonical(value) + '\n').encode(), immutable=True)
    return value


def worktree_registrations(root):
    records = {}
    for block in run(root, 'git', 'worktree', 'list', '--porcelain', '-z').split(b'\0\0'):
        fields = dict(item.decode().partition(' ')[::2] for item in block.split(b'\0') if item)
        if 'worktree' in fields:
            records[fields['worktree']] = fields
    return records


def worktree_owner(root, directory):
    require(str(directory) in worktree_registrations(root), f'unregistered worktree: {directory}')
    require(directory.is_dir() and (directory / '.git').is_file(), f'missing linked worktree: {directory}')
    common = Path(git(directory, 'rev-parse', '--path-format=absolute', '--git-common-dir')).resolve()
    require(common == Path(git(root, 'rev-parse', '--path-format=absolute', '--git-common-dir')).resolve(),
            f'worktree belongs to another repository: {directory}')
    metadata = Path(git(directory, 'rev-parse', '--absolute-git-dir'))
    require(Path((metadata / 'gitdir').read_text().strip()) == directory / '.git',
            f'inconsistent worktree metadata: {directory}')
    return str(metadata)


def worktree_path(root, path, plan=None, create=False, missing=False):
    """Resolve only retained worktrees; ordinary control files still use safe()."""
    storage = worktree_storage(root)
    base = Path(storage['path'])
    path = Path(path)
    if not path.is_absolute():
        path = root / path
    legacy = root / LEGACY
    if path.is_relative_to(legacy):
        relative = str(safe(root, path).relative_to(legacy))
        require(relative in storage['migrations'], 'legacy worktrees require: lemurs migrate-worktrees --yes')
        path = base / relative
    else:
        relative = str(path.relative_to(base)) if path.is_relative_to(base) else ''
    parts = Path(relative).parts
    require(len(parts) == 2 and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', parts[0]) and
            re.fullmatch(r'(red|draft|colleague|meeting|compatibility)-[a-f0-9]{32}', parts[1]), f'invalid retained worktree: {path}')
    require(plan is None or parts[0] == plan.name, 'worktree is outside its retained plan')
    safe(base, path)
    if create:
        require(not path.exists() and str(path) not in worktree_registrations(root), f'worktree collision: {path}')
    elif not (missing and not path.exists() and str(path) not in worktree_registrations(root)):
        owner = worktree_owner(root, path)
        if relative in storage['migrations']:
            require(owner == storage['migrations'][relative], 'migrated worktree ownership changed')
    return path


def new_worktree(root, plan, role):
    base = Path(worktree_storage(root, pin=True)['path'])
    return worktree_path(root, base / plan.name / f'{role}-{uuid.uuid4().hex}', plan, create=True)


def worktrees_ready(root):
    legacy = safe(root, LEGACY)
    storage = worktree_storage(root)
    require(not storage.get('pending') and not (legacy.exists() and any(legacy.iterdir())) and
            not any(Path(p).is_relative_to(legacy) for p in worktree_registrations(root)),
            'legacy worktrees or incomplete migration; run: lemurs migrate-worktrees --yes')


def migrate_worktrees(root, apply=False, owner=None):
    # No tagged release shipped this command before 3.1.0 removed it, so it stays for repositories from 3.0.
    if apply:
        cleanup_idle(root, owner)
    storage = worktree_storage(root)
    base, legacy = Path(storage['path']), safe(root, LEGACY)
    registrations = worktree_registrations(root)
    sources = {Path(p) for p in registrations if Path(p).is_relative_to(legacy)}
    if legacy.exists():
        for plan in legacy.iterdir():
            safe(root, plan)
            require(plan.is_dir(), f'unregistered legacy entry: {plan}')
            sources.update(plan.iterdir())
    moves, blockers = [], []
    for source in sorted(sources):
        destination = base / source.relative_to(legacy)
        print(f'{source} -> {destination}')
        try:
            safe(root, source)
            relative = str(source.relative_to(legacy))
            worktree_path(root, destination, create=True)
            metadata = worktree_owner(root, source)
            require(relative not in storage['migrations'] or storage['migrations'][relative] == metadata,
                    'migration ownership changed')
            record = registrations[str(source)]
            require('locked' not in record and 'prunable' not in record, f'locked or stale worktree: {source}')
            require(not any(line.startswith(b'160000 ') for line in run(source, 'git', 'ls-files', '--stage').splitlines()) and
                    not (Path(metadata) / 'modules').exists(), f'submodule worktree cannot move: {source}')
            moves.append((source, destination, metadata))
        except (Invalid, OSError) as error:
            blockers.append(str(error))
    for relative in storage['migrations']:
        if legacy / relative not in sources:
            try:
                worktree_path(root, base / relative, missing=relative not in storage.get('pending', []))
            except (Invalid, OSError) as error:
                blockers.append(str(error))
    for blocker in blockers:
        print(f'BLOCKED: {blocker}')
    require(not blockers, 'migration blocked; no worktrees moved')
    if not apply:
        print('Preview only; apply with: lemurs migrate-worktrees --yes')
        return
    storage['migrations'].update({str(src.relative_to(legacy)): metadata for src, _, metadata in moves})
    storage['pending'] = sorted(set(storage.get('pending', [])) |
                                {str(src.relative_to(legacy)) for src, _, _ in moves})
    save(root, STORAGE, storage)
    for source, destination, _ in moves:
        destination.parent.mkdir(parents=True, exist_ok=True)
        git(root, 'worktree', 'move', str(source), str(destination))
        worktree_path(root, destination)
    if legacy.exists():
        for directory in legacy.iterdir():
            directory.rmdir()
        legacy.rmdir()
    storage['pending'] = []
    save(root, STORAGE, storage)
    print('Worktree migration complete.')


def cleanup_idle(root, owner, selected=None):
    for lock in ('.lemurs/.lock/pid', '.lemurs/.knowledge.lock/pid'):
        require(read(root, lock).decode().strip() == owner, 'cleanup requires execution and planning locks')
    for lock in safe(root, '.lemurs/.locks/plans').glob('*/pid'):
        pid = read(root, lock).decode().strip()
        require(pid.isdigit(), 'invalid plan lock owner')
        if pid == owner and selected is not None:
            continue
        try:
            os.kill(int(pid), 0)
        except ProcessLookupError:
            continue
        raise Invalid('another plan session is active; cleanup requires idle planning')


def cleanup_receipt(root, directory):
    return safe(root, '.lemurs/worktree-cleanups/' + digest(os.fsencode(directory)) + '.json')


def cleanup_save(root, receipt, value):
    save(root, receipt, value)
    descriptor = os.open(receipt.parent, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def cleanup_removed(root, directory, red=None):
    receipt = cleanup_receipt(root, directory)
    require(receipt.exists(), f'missing worktree without cleanup receipt; recovery required: {directory}')
    value = load(root, receipt)
    require(value.get('checkout') == str(root) and value.get('path') == str(directory) and
            value.get('removed') is True and (red is None or value.get('red') == red),
            f'cleanup receipt is incomplete or evidence changed: {directory}')
    require(not directory.exists() and str(directory) not in worktree_registrations(root),
            f'cleaned worktree reappeared: {directory}')


def cleanup_records(root, plan):
    """Include archived executions and sealed approvals, without modifying their bytes."""
    def records(value):
        if isinstance(value, dict):
            if isinstance(value.get('red'), dict):
                yield value
            if value.get('inputs') and value.get('path') and value.get('merged_tree') and 'ancestral' in value:
                yield {'compatibility': value}
            for child in value.values():
                yield from records(child)
        elif isinstance(value, list):
            for child in value:
                yield from records(child)
    for path in sorted(plan.rglob('*.json')):
        yield from records(json.loads(read(root, path)))


def cleanup_delivery(root, plan):
    require(re.search(r'^status: completed$', read(root, plan / 'plan.md').decode(), re.M), 'plan is not completed')
    parent, state = delivery_state(root, plan)
    require(re.search(r'^status: completed$', read(root, parent / 'plan.md').decode(), re.M), 'parent plan is not completed')
    require(not state.get('pending') and not state.get('preparation'), 'publication recovery or preparation is pending')
    require(all(r['status'] in ('completed', 'noop', 'superseded') for r in state.get('rounds', [])),
            'unfinished corrections require worktrees')
    pr = state.get('prs', {}).get('colleague') or state.get('prs', {}).get('draft')
    require(pr, 'no delivery PR to verify')
    remote = gh_json(root, state, 'pr', 'view', str(pr['number']), '--json', 'state,mergedAt')
    require(remote.get('state') == 'MERGED' and remote.get('mergedAt'), 'delivery PR has not merged')


def deletion_delivery(root, plan, force=False):
    if force:
        return
    try:
        executions = {path.parent for name in ('delivery.json', 'delivery-link.json')
                      for path in plan.rglob(name)}
        for execution in sorted(executions):
            _, state = delivery_state(root, execution)
            pr = state.get('prs', {}).get('colleague') or state.get('prs', {}).get('draft')
            if pr:
                remote = gh_json(root, state, 'pr', 'view', str(pr['number']), '--json', 'state,mergedAt')
                require(remote.get('state') == 'MERGED' and remote.get('mergedAt'),
                        f"delivery PR #{pr['number']} has not merged ({remote.get('state', 'unknown')})")
    except (Invalid, OSError, ValueError, KeyError, TypeError) as error:
        raise Invalid(f"cannot verify merged delivery: {error}; to abandon this plan, run: "
                      f"lemurs delete-plan {shlex.quote(plan.name)} --force") from error


def record_merge(root, plan, operation):
    """pr PLAN --merged: record the merge GitHub reports and retire the corrections it left undeliverable."""
    parent, state = delivery_state(root, plan)
    retired = [r for r in state['rounds'] if r['status'] not in ('completed', 'noop', 'superseded')]
    if operation == 'locks':
        return '\n'.join([parent.name] + [r['plan'] for r in retired])
    require(operation == 'apply', 'unknown merge operation')
    role = 'colleague' if 'colleague' in state['prs'] else 'draft'
    pr = state['prs'].get(role)
    require(pr, 'no delivery PR to verify')
    if not state.get('merged'):
        remote = gh_json(root, state, 'pr', 'view', str(pr['number']), '--json', 'state,mergedAt')
        require(remote.get('state') == 'MERGED' and remote.get('mergedAt'),
                f"delivery PR #{pr['number']} has not merged ({remote.get('state', 'unknown')})")
        state['merged'] = {'role': role, 'number': pr['number'], 'at': remote['mergedAt']}
    now = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    # ponytail: a revision meeting paused on a retired correction stays as recorded; abandon it here if one ever occurs.
    for round in retired:
        round.update(status='superseded', retired={'reason': 'delivery merged', 'at': now, 'from': round['status']})
    if retired:
        # As when a review abandons a correction: its pending operation and blocker go with it.
        state['pending'] = None
        state.pop('blocker', None)
        state.pop('blocker_phase', None)
        state['stage'] = 'author-review' if role == 'draft' else 'colleague-review'
    store_delivery(root, parent, state)
    return '\n'.join([f"Delivery merged: {pr.get('url')} ({state['merged']['at']})"] +
                     [f"Retired correction: {r['plan']}" for r in retired])


def cleanup_index_tree(directory):
    require(not merge_head(directory), 'unfinished merge evidence must be retained')
    with tempfile.TemporaryDirectory() as temporary:
        index = Path(temporary) / 'index'
        index.write_bytes(Path(git(directory, 'rev-parse', '--path-format=absolute', '--git-path', 'index')).read_bytes())
        # Reviewer sandboxes cannot write Git metadata: lock and rebuild trees only in temporary storage.
        objects = git(directory, 'rev-parse', '--path-format=absolute', '--git-path', 'objects')
        return run(directory, 'git', 'write-tree', env=dict(
            os.environ, GIT_INDEX_FILE=str(index), GIT_OBJECT_DIRECTORY=temporary,
            GIT_ALTERNATE_OBJECT_DIRECTORIES=json.dumps(objects, ensure_ascii=False))).decode().strip()


class UnretainedCommit(Invalid):
    pass


def cleanup_check(root, plan, directory, records):
    directory = worktree_path(root, directory, plan, missing=True)
    receipt = cleanup_receipt(root, directory)
    previous = load(root, receipt) if receipt.exists() else None
    red = None
    compatibility = None
    for record in records:
        if 'compatibility' in record:
            candidate = record['compatibility']
            if worktree_path(root, candidate['path'], plan, missing=True) == directory:
                require(compatibility is None or compatibility == candidate, 'conflicting compatibility evidence')
                compatibility = candidate
                if candidate.get('review'):
                    compatibility_evidence(root, candidate)
            continue
        candidate = record['red']
        if worktree_path(root, candidate['path'], plan, missing=True) != directory:
            continue
        require(record.get('entry') and record.get('patch'), 'red verification lacks retained patches')
        for key in ('entry', 'patch'):
            tdd_read(root, record[key], limit=None)
        for prior in record.get('prior', []):
            approval = json.loads(tdd_read(root, prior))
            for task in approval.get('tdd', {}).values():
                if task.get('patch'):
                    tdd_read(root, task['patch'], limit=None)
        if record.get('approval'):
            tdd_approved(root, record)
        require(red is None or red == candidate, 'conflicting retained red evidence')
        red = candidate
    if not directory.exists():
        if previous and not previous.get('removed'):
            require(previous.get('checkout') == str(root) and previous.get('path') == str(directory) and
                    str(directory) not in worktree_registrations(root) and previous.get('red') == red,
                    'interrupted cleanup needs recovery')
            return {**previous, 'removed': True}
        cleanup_removed(root, directory, red)
        return previous
    require(not (directory / '.git').is_symlink(), 'symlinked worktree metadata')
    metadata = worktree_owner(root, directory)
    registration = worktree_registrations(root)[str(directory)]
    require('locked' not in registration and 'prunable' not in registration, 'locked or stale worktree')
    require(not any(line.startswith(b'160000 ') for line in run(directory, 'git', 'ls-files', '--stage').splitlines()) and
            not (Path(metadata) / 'modules').exists(), 'submodule worktree')
    require(not run(directory, 'git', 'ls-files', '--others', '--exclude-standard', '-z'), 'unexpected untracked files')
    require(not any(line[:1].islower() or line.startswith(b'S ') for line in
                    run(directory, 'git', 'ls-files', '-v').splitlines()), 'hidden index changes require recovery')
    head = git(directory, 'rev-parse', 'HEAD')
    if not git(root, 'for-each-ref', '--format=%(refname)', '--contains=' + head, 'refs/heads', 'refs/remotes', 'refs/tags', 'refs/lemurs/compatibility'):
        raise UnretainedCommit(f'worktree commit {head} is not retained by surviving Git refs')
    tree = cleanup_index_tree(directory)
    if directory.name.startswith('compatibility-'):
        require(compatibility and head == compatibility['head'] and tree == compatibility['merged_tree'],
                'compatibility worktree changed or has unresolved merge conflicts')
    if red is not None:
        require(head == red['head'] and tree == red['tree'] and
                digest(canonical(source_content(directory)).encode()) == red['content'],
                'red verification checkout was modified')
    require(red is not None or not directory.name.startswith('red-'), 'unverifiable red verification attempt')
    require(red is not None or not run(directory, 'git', 'status', '--porcelain', env=dict(os.environ, GIT_OPTIONAL_LOCKS='0')), 'unexpected source changes')
    value = {'format': FORMAT, 'checkout': str(root), 'path': str(directory), 'owner': metadata,
             'head': head, 'tree': tree, 'red': red, 'removed': False}
    require(previous is None or previous == value, 'cleanup receipt conflicts with current worktree')
    return value


def cleanup_worktrees(root, name=None, apply=False, owner=None, deleting=False, force=False,
                      preflight=False, refresh=True):
    worktrees_ready(root)
    if apply or preflight:
        cleanup_idle(root, owner, name if deleting else None)
    base = Path(worktree_storage(root)['path'])
    plans = safe(root, '.lemurs/plans')
    selected = [safe(root, plans / name)] if name else sorted(plans.iterdir())
    if name is None:
        names = {p.name for p in selected}
        if base.exists():
            names.update(p.name for p in base.iterdir())
        names.update(Path(p).relative_to(base).parts[0] for p in worktree_registrations(root)
                     if Path(p).is_relative_to(base) and Path(p) != base)
        selected = [plans / item for item in sorted(names)]
    registrations = worktree_registrations(root)
    removable, blockers = [], []
    unretained = None
    for plan in selected:
        try:
            safe(root, plan)
            require((plan / 'plan.md').is_file(), 'plan records are missing; recovery required')
            if deleting:
                deletion_delivery(root, plan, force)
            records = list(cleanup_records(root, plan))
            directories = {Path(p) for p in registrations if Path(p).parent == base / plan.name}
            storage = safe(base, base / plan.name)
            if storage.exists():
                directories.update(storage.iterdir())
            delivery_file = safe(root, plan / 'delivery.json')
            if delivery_file.exists():
                preparation = load(root, delivery_file).get('preparation')
                if preparation:
                    directories.add(worktree_path(root, preparation['path'], plan, missing=True))
            meeting_file = safe(root, plan / 'meeting-source.json')
            if meeting_file.exists():
                directories.add(worktree_path(root, load(root, meeting_file)['path'], plan, missing=True))
            # Red evidence must never silently bless a checkout that disappeared.
            directories.update(worktree_path(root, (r.get('red') or r['compatibility'])['path'], plan, missing=True) for r in records)
            for receipt in safe(root, '.lemurs/worktree-cleanups').glob('*.json'):
                value = load(root, receipt)
                path = Path(value['path'])
                if path.parent == base / plan.name:
                    directories.add(path)
            if not deleting:
                cleanup_delivery(root, plan)
            for peer in plans.iterdir():
                if peer == plan or not (peer / 'plan.md').exists():
                    continue
                peer_delivery = safe(root, peer / 'delivery.json')
                peer_state = load(root, peer_delivery) if peer_delivery.exists() else {}
                if (re.search(r'^status: completed$', read(root, peer / 'plan.md').decode(), re.M) and
                        not peer_state.get('pending') and not peer_state.get('preparation') and
                        all(r['status'] in ('completed', 'noop', 'superseded') for r in peer_state.get('rounds', []))):
                    continue
                require(not any(r.get('plan') == plan.name for r in peer_state.get('rounds', [])),
                        f'live delivery requires correction plan: {peer.name}')
                link = safe(root, peer / 'delivery-link.json')
                require(not link.exists() or load(root, link).get('parent') != plan.name,
                        f'live correction plan requires delivery: {peer.name}')
                for file in peer.rglob('*.json'):
                    data = read(root, file).decode()
                    require(not any(str(p) in data or str(Path(LEGACY) / plan.name / p.name) in data for p in directories),
                            f'worktree required by live plan: {peer.name}')
            for directory in sorted(directories):
                try:
                    value = cleanup_check(root, plan, directory, records)
                    size = sum(p.lstat().st_size for p in directory.rglob('*') if not p.is_symlink() and p.is_file()) if directory.exists() else 0
                    print(f"{'REMOVED' if value['removed'] else 'REMOVE'} {directory} (~{size} bytes)")
                    removable.append((plan, directory, records, value))
                except (Invalid, OSError, ValueError, KeyError) as error:
                    if isinstance(error, UnretainedCommit):
                        unretained = error
                    blockers.append(str(error))
                    print(f'KEEP {directory}: {error}')
        except (Invalid, OSError, ValueError, KeyError) as error:
            blockers.append(str(error))
            print(f'KEEP {plan.name}: {error}')
    if unretained and deleting and (apply or preflight) and refresh:
        cleanup_idle(root, owner, name)
        try:
            git(root, 'remote', 'get-url', 'origin')
            git(root, 'fetch', '--no-tags', '--no-prune', '--no-prune-tags',
                '--no-recurse-submodules', '--no-write-fetch-head', '--refmap=',
                'origin', '+refs/heads/*:refs/remotes/origin/*')
        except (Invalid, OSError) as error:
            raise Invalid(f'{unretained}; origin refresh failed: {error}; '
                          'deletion blocked; no worktrees removed; plan history retained') from error
        print('Origin refreshed; restarting deletion preflight.')
        return cleanup_worktrees(root, name, apply, owner, deleting, force, preflight, False)
    require(not deleting or not blockers, 'deletion blocked; no worktrees removed; plan history retained')
    if not apply:
        print('Preview only; ignored files in removed worktrees will be permanently lost.')
        return
    removed = 0
    try:
        for plan, directory, records, expected in removable:
            cleanup_idle(root, owner, name if deleting else None)
            if not deleting:
                cleanup_delivery(root, plan)
            value = cleanup_check(root, plan, directory, records)
            require(value == expected, 'worktree changed after preflight')
            receipt = cleanup_receipt(root, directory)
            cleanup_save(root, receipt, value)
            if not value['removed']:
                # Force is limited to verified staged tests and disposable ignored files.
                force = value['red'] is not None or bool(run(directory, 'git', 'ls-files', '--others', '--ignored', '--exclude-standard', '-z'))
                git(root, 'worktree', 'remove', *(['--force'] if force else []), str(directory))
                value['removed'] = True
                cleanup_save(root, receipt, value)
                removed += 1
            print(f'Cleaned: {directory}')
    except (Invalid, OSError) as error:
        raise Invalid(f'cleanup stopped after {removed} removals; plan history retained; retry safely: {error}') from error


def source_content(root, head=None):
    """Read-only source identity, independent of commit boundaries."""
    if head is not None:
        entries, objects = [], []
        for item in run(root, 'git', 'ls-tree', '-rz', head).split(b'\0'):
            if not item:
                continue
            metadata, name = item.split(b'\t', 1)
            mode, kind, oid = metadata.decode().split()
            require(kind == 'blob', 'source snapshots do not support submodule contents')
            entries.append([os.fsdecode(name), {'120000': 'link', '100755': 'executable'}.get(mode, 'file')])
            objects.append(oid)
        blobs = run(root, 'git', 'cat-file', '--batch', input=''.join(oid + '\n' for oid in objects).encode())
        offset = 0
        for entry, oid in zip(entries, objects):
            end = blobs.find(b'\n', offset)
            header = blobs[offset:end].split()
            require(end >= offset and len(header) == 3 and header[:2] == [oid.encode(), b'blob'],
                    f'missing or invalid source object: {oid}')
            size = int(header[2])
            offset = end + 1
            require(size >= 0 and blobs[offset + size:offset + size + 1] == b'\n', 'truncated source object')
            entry.append(digest(blobs[offset:offset + size]))
            offset += size + 1
        require(offset == len(blobs), 'unexpected source object data')
        return sorted(entries, key=lambda entry: os.fsencode(entry[0]))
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
    return contents


def snapshot(root, plan, evidence, knowledge_hash=None, instructions_hash=None, decisions=None, source_head=None):
    contents = source_content(root, source_head)
    text = read(root, plan / "plan.md").decode()
    text = re.sub(r"^(status|updated):.*$", "", text, flags=re.M)
    text = re.sub(r"^(### T\d{3}) \[(pending|review|done|blocked)\]", r"\1", text, flags=re.M)
    guidance = [(name, instructions_hash if name == "instructions.md" and instructions_hash is not None
                 else knowledge_hash if name == "knowledge.md" and knowledge_hash is not None
                 else digest(read(root, f".lemurs/{name}")))
                for name in ("instructions.md", "knowledge.md")]
    correction = []
    if safe(root, plan / 'delivery-link.json').exists():
        parent, delivery = delivery_state(root, plan)
        record = integration_record(delivery, plan)
        if record:
            integration_evidence(root, record)
        correction = ([integration_identity(record)] if record else []) + [current_contract(root, parent).decode(),
                      read(root, plan / 'feedback.json').decode(), read(root, plan / 'classification.json').decode(),
                      read(root, plan / 'lessons.json').decode() if safe(root, plan / 'lessons.json').exists() else '']
    decisions = decision_evidence(root, plan) if decisions is None else decisions
    validate_decisions(root, decisions)
    values = [contents, text, guidance, evidence]
    bundle = design_bundle(root, plan, text)
    if bundle:
        values.append(bundle[1])
    if safe(root, plan / 'delivery.json').exists() or safe(root, plan / 'delivery-link.json').exists():
        _, delivery = delivery_state(root, plan)
        if delivery.get('contract'):
            contract = current_contract(root, plan)
            values.append(digest(contract))
            parent, _ = delivery_state(root, plan)
            contract_design = design_bundle(root, parent, contract.decode())
            if contract_design:
                values.append(contract_design[1])
    if decisions:
        values.append(decisions)
    values.append(tdd_evidence(root, plan))
    return digest(canonical(values + ([correction] if correction else [])).encode())


def validate_decisions(root, decisions):
    for item in decisions:
        path = safe(root, item['path'])
        require(digest(read(root, path)) == item['hash'] and path.stat().st_mode & 0o777 == 0o444,
                'guidance decision evidence changed')


def decision_evidence(root, plan):
    if not (plan / 'delivery.json').exists() and not (plan / 'delivery-link.json').exists():
        return []
    _, state = delivery_state(root, plan)
    decisions = state.get('guidance_decisions', [])
    validate_decisions(root, decisions)
    target = digest(read(root, '.lemurs/instructions.md'))
    return [item for item in decisions if item['target'] == target]


def decision_context(root, plan):
    return '\n'.join('--- Approved delivery guidance decision ---\n'
                     'Apply only explicitly named exceptions for this delivery and instruction revision. '
                     'Preserve permissions, approved goal, scope, and acceptance criteria; all other rules still apply.\n' + read(root, item['path']).decode()
                     for item in decision_evidence(root, plan))


def approval_knowledge(root, plan, value):
    context = value.get('knowledge')
    if context is None:
        return None
    path = safe(root, context['path'])
    require(path.parent == plan / 'history/approvals', 'knowledge snapshot is outside approval history')
    require(digest(read(root, path)) == context['hash'] and path.stat().st_mode & 0o777 == 0o444,
            'approval knowledge snapshot was modified')
    return context['hash']


def required_reviewers(root, kind):
    """clover_reviews=final leaves task approvals to Julien; final approval always needs both."""
    config = safe(root, '.lemurs/config')
    final_only = config.exists() and re.findall(r'^clover_reviews=(.*)$', config.read_text(), re.M)[-1:] == ['final']
    return TASK_ONLY_REVIEWERS if kind == 'task' and final_only else REVIEWERS


def approval_reviewers(value, root=None):
    """Sealed sets keep the reviewers of their time; the live set must match the current setting."""
    required = value['required']
    require(required == REVIEWERS or (value['kind'] == 'task' and required == TASK_ONLY_REVIEWERS),
            'unexpected reviewer set')
    require(root is None or required == required_reviewers(root, value['kind']), 'reviewer set changed')
    return required


def approval_begin(root, plan, kind, target, evidence):
    require(not git(root, "ls-files", "--unmerged"), "unresolved index cannot receive code approval")
    path = plan / "approval.json"
    knowledge = read(root, '.lemurs/knowledge.md')
    knowledge_hash = digest(knowledge)
    current = {"format": FORMAT, "plan": plan.name,
               "kind": kind, "target": target, "required": required_reviewers(root, kind), "reports": {},
               "decisions": decision_evidence(root, plan)}
    if kind == "final":
        with mailbox(root):
            current["guidance"] = [path.stem for path, _ in local_guidance(root, plan.name)]
    if safe(root, path).exists():
        previous = load(root, path)
        previous_hash = approval_knowledge(root, plan, previous) or knowledge_hash
        if (all(previous.get(key) == current[key] for key in ("plan", "kind", "target", "required")) and
                previous.get("decisions", []) == current["decisions"] and
                previous.get("guidance", []) == current.get("guidance", []) and
                previous['snapshot'] == snapshot(root, plan, evidence, previous_hash)):
            current = previous
        else:
            atomic(root, plan / "history" / "approvals" / f"{uuid.uuid4().hex}.json",
                   (canonical(previous) + "\n").encode(), immutable=True)
    if 'knowledge' not in current:
        retained = plan / 'history/approvals' / f'knowledge-{knowledge_hash}.md'
        atomic(root, retained, knowledge, immutable=True)
        current['knowledge'] = {'path': str(retained), 'hash': knowledge_hash}
        current['snapshot'] = snapshot(root, plan, evidence, knowledge_hash)
        current['tdd'] = tdd_evidence(root, plan)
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


def guidance_disposed(identifier, feedback):
    """Reviewers may abbreviate a guidance ID to a prefix of at least 8 hex digits."""
    return any(identifier.startswith(token) for token in re.findall(r'[0-9a-f]{8,}', feedback))


def approval_record(root, plan, reviewer, report, expected, evidence):
    value = load(root, plan / "approval.json")
    require(reviewer in approval_reviewers(value, root), "unexpected reviewer set")
    require(value["snapshot"] == expected == snapshot(root, plan, evidence, approval_knowledge(root, plan, value)),
            "reviewed content or guidance changed; fresh approvals required")
    fields = report_fields(root, report)
    text = read(root, report).decode()
    require(text.startswith(f"# {reviewer.title()} {value['kind']} review\n"), "review identity mismatch")
    require(f"- Plan: `{plan.name}`" in text, "review plan mismatch")
    require(f"- Target: `{value['target']}`" in text, "review target mismatch")
    if reviewer == 'julien' and fields[0] == 'approve' and value['kind'] == 'task':
        task = tdd_tasks(root, plan / 'plan.md').get(value['target'], {})
        if task.get('kind') in ('tests', 'correction'):
            require(tdd_state(root, plan)['tasks'][value['target']].get('red') and
                    fields[2].startswith('Reviewed red verification: '), 'meaningful red verification is required')
        if task.get('kind') == 'combined':
            require(fields[2].startswith('Reviewed red checkpoint: '), 'a reviewed red checkpoint is required')
    if value["kind"] == "final" and fields[0] == "approve":
        for identifier in value.get("guidance", []):
            require(guidance_disposed(identifier, fields[1]), f"final review feedback needs a disposition for local guidance {identifier}")
    value["reports"][reviewer] = {"path": str(report), "hash": digest(text.encode()), "outcome": fields[0]}
    save(root, plan / "approval.json", value)


def approval_report(root, plan, reviewer):
    value = load(root, plan / "approval.json")
    approval_reviewers(value, root)
    report = value["reports"].get(reviewer)
    if report and report["outcome"] == "approve":
        require(digest(read(root, report["path"])) == report["hash"], "retained review was modified")
        return report["path"]
    return ""


def approval_check(root, plan, evidence):
    value = load(root, plan / "approval.json")
    require(value["snapshot"] == snapshot(root, plan, evidence, approval_knowledge(root, plan, value)), "approval snapshot changed")
    require(all(approval_report(root, plan, r) for r in approval_reviewers(value, root)),
            "complete approval set required")
    return value["snapshot"]


def approval_seal(root, plan, evidence):
    approval_check(root, plan, evidence)
    data = read(root, plan / "approval.json")
    value = json.loads(data)
    if value["kind"] == "final":
        with mailbox(root):
            if value.get("guidance", []) != [path.stem for path, _ in local_guidance(root, plan.name)]:
                return "refresh"
            cutoff = plan / "history/guidance-cutoff.json"
            if not safe(root, cutoff).exists():
                atomic(root, cutoff, data, immutable=True)
    path = plan / "history" / "approvals" / f"{digest(data)}.json"
    atomic(root, path, data, immutable=True)
    return str(path)


def validate_set_report(root, text, target):
    match = re.search(r"^- Approval set: `([^`]+)`$", text, re.M)
    require(match, "schema-5 completion requires complete approval evidence")
    value = load(root, match[1])
    require(safe(root, match[1]).parent == root / f".lemurs/plans/{value['plan']}/history/approvals", "approval is outside plan history")
    require(f"- Plan: `{value['plan']}`" in text, "approval plan mismatch")
    require(value["target"] == target and value["kind"] == "task", "approval identity mismatch")
    require(f"- Reviewed snapshot: `{value['snapshot']}`" in text, "approval snapshot mismatch")
    approval_knowledge(root, root / f".lemurs/plans/{value['plan']}", value)
    validate_decisions(root, value.get('decisions', []))
    paths = [match[1]]
    for reviewer in approval_reviewers(value):
        report = value["reports"][reviewer]
        require(report["outcome"] == "approve" and digest(read(root, report["path"])) == report["hash"],
                "reviewer approval missing or modified")
        require(read(root, report["path"]).decode().startswith(f"# {reviewer.title()} task review\n"),
                "reviewer identity mismatch")
        paths.append(report["path"])
    return paths






def tdd_tasks(root, path):
    text = read(root, path).decode()
    require(re.search(r'^lemurs: 5$', text, re.M), 'only lemurs: 5 is supported; ongoing work needs a new plan')
    outline = groups(root, path)
    mapping = {task: g['id'] for g in outline for task in g['tasks']}
    headings = list(re.finditer(r'^### (T\d{3}) \[(pending|review|done|blocked)\] .+$', text, re.M))
    tasks = {}
    for index, heading in enumerate(headings):
        body = text[heading.end():headings[index + 1].start() if index + 1 < len(headings) else len(text)]
        body = re.split(r'^## ', body, maxsplit=1, flags=re.M)[0]
        fields = re.findall(r'^- TDD: (tests|exception|combined|implementation T\d{3}|correction T\d{3})$', body, re.M)
        require(len(fields) == 1 and len(re.findall(r'^- TDD:', body, re.M)) == 1, f'{heading[1]} requires one valid TDD field')
        kind, _, ref = fields[0].partition(' ')
        tasks[heading[1]] = dict(kind=kind, ref=ref, owner=ref if kind == 'correction' else heading[1],
                                 state=heading[2], group=mapping[heading[1]], body=re.sub(r'(\n[ \t]*)+\Z', '', body))
    order = list(tasks)
    for task, item in tasks.items():
        kind, ref = item['kind'], item['ref']
        if kind == 'tests':
            owners = [key for key, value in tasks.items() if value['kind'] == 'implementation' and value['ref'] == task]
            require(len(owners) == 1, f'{task} needs exactly one implementation')
        if kind == 'implementation':
            require(ref in tasks and tasks[ref]['kind'] == 'tests', f'{task} references missing tests')
            first, last = order.index(ref), order.index(task)
            require(first < last, 'tests must precede implementation')
            require(all(tasks[key]['kind'] == 'correction' and tasks[key]['ref'] == task for key in order[first + 1:last]), 'keep tests, corrections, and implementation together')
            require(tasks[ref]['group'] == item['group'], 'pair must share a review commit')
            if item['state'] in ('review', 'done'):
                require(tasks[ref]['state'] == 'done', 'implementation cannot precede approved tests')
        if kind == 'correction':
            require(ref in tasks and tasks[ref]['kind'] == 'implementation', 'correction requires an implementation owner')
            require(order.index(tasks[ref]['ref']) < order.index(task) < order.index(ref), 'correction must immediately precede its implementation')
            require(tasks[ref]['group'] == item['group'], 'correction must share owner group')
            require(tasks[tasks[ref]['ref']]['state'] == 'done' or all(t['state'] == 'pending' for t in tasks.values()), 'correction requires approved tests')
            require(item['state'] == 'done' or tasks[ref]['state'] == 'pending', 'correction requires its implementation to remain pending')
            require(not re.search(r'^- Produces:', item['body'], re.M), 'corrections cannot release implementation handoffs')
    return tasks


def tdd_revision(root, before, after):
    original, proposed = tdd_tasks(root, before), tdd_tasks(root, after)
    for task, item in original.items():
        if item['state'] == 'done':
            require(task in proposed and proposed[task] == item, 'completed TDD tasks and groups are immutable')
            if item['kind'] in ('tests', 'correction'):
                owner = item['ref'] if item['kind'] == 'correction' else next(k for k, v in original.items() if v['kind'] == 'implementation' and v['ref'] == task)
                require(owner in proposed and proposed[owner]['kind'] == 'implementation' and
                        proposed[owner]['ref'] == original[owner]['ref'] and proposed[owner]['group'] == item['group'],
                        'completed test evidence cannot be detached from implementation')
    # tdd_enter rejects a started task whose ownership changed; reject it before approval instead.
    for task, record in tdd_state(root, Path(before).parent)['tasks'].items():
        if task in original and original[task]['state'] != 'done':
            item = proposed.get(task, {})
            ref = record['owner'] if record['kind'] == 'correction' else record.get('tests', {}).get('task', '')
            require(all(item.get(key) == record[key] for key in ('kind', 'owner', 'group')),
                    f"{task} already started as TDD {record['kind']} {ref}".rstrip()
                    + f" in {record['group']}; keep its TDD field and Review Commits group")


def tdd_state(root, plan):
    path = safe(root, plan / 'tdd.json')
    return load(root, path) if path.exists() else {'format': FORMAT, 'tasks': {}, 'budgets': {}}


def source_tree(root):
    # A private index captures tracked deletions, modes, binaries, and untracked files.
    with tempfile.TemporaryDirectory(dir=git(root, 'rev-parse', '--absolute-git-dir')) as directory:
        env = dict(os.environ, GIT_INDEX_FILE=str(Path(directory) / 'index'))
        run(root, 'git', 'read-tree', 'HEAD', env=env)
        run(root, 'git', 'add', '-A', env=env)
        # Preserve explicitly staged ignored additions without including unrelated ignored files.
        tracked = [p for p in run(root, 'git', 'ls-files', '-z', '--cached').split(b'\0')
                   if p and os.path.lexists(root / os.fsdecode(p))]
        if tracked:
            run(root, 'git', 'add', '-f', '--pathspec-from-file=-', '--pathspec-file-nul',
                input=b'\0'.join(tracked) + b'\0', env=dict(env, GIT_LITERAL_PATHSPECS='1'))
        return run(root, 'git', 'write-tree', env=env).decode().strip()


def tdd_blob(root, plan, data):
    path = plan / 'tdd-evidence' / (digest(data) + '.patch')
    atomic(root, path, data, immutable=True, limit=None)
    return {'path': str(path), 'hash': digest(data)}


def tdd_read(root, record, *, limit=LIMIT):
    data = read(root, record['path'], limit=limit)
    require(digest(data) == record['hash'], 'TDD evidence was modified')
    return data


def tdd_patch(root, before, after, paths=None):
    return run(root, 'git', '--literal-pathspecs', 'diff', '--binary', '--full-index', '--no-renames',
               '--no-ext-diff', '--no-textconv', before, after, '--', *(paths or []))


def tdd_paths(root, before, after):
    return {os.fsdecode(path) for path in run(root, 'git', 'diff', '--name-only', '-z', '--no-renames',
                                             before, after, '--').split(b'\0') if path}


def tdd_merge(root, ours, base, theirs, path):
    """Merge one text file three-way, taking theirs where both sides changed; None when Git cannot."""
    try:
        blobs = [git(root, 'rev-parse', '--verify', '-q', f'{tree}:{path}') for tree in (ours, base, theirs)]
        mode = run(root, 'git', '--literal-pathspecs', 'ls-tree', '-z', theirs, '--', path).split(b' ', 1)[0].decode()
        return mode, git(root, 'merge-file', '--object-id', '--theirs', *blobs)
    except Invalid:
        return None


def tdd_approved(root, record):
    value = json.loads(tdd_read(root, record['approval']))
    approval_knowledge(root, root / f".lemurs/plans/{value['plan']}", value)
    require(value['kind'] == 'task', 'TDD checkpoint requires a task approval')
    require(value.get('tdd', {}).get(value['target']) == {key: record[key] for key in TDD_EVIDENCE_FIELDS if key in record}, 'approved TDD evidence changed')
    for reviewer in approval_reviewers(value):
        report = value['reports'].get(reviewer, {})
        require(report.get('outcome') == 'approve', 'TDD checkpoint lacks approval')
        tdd_read(root, report)
    return value


def tdd_enter(root, plan, task):
    tasks = tdd_tasks(root, plan / 'plan.md')
    state = tdd_state(root, plan)
    item = tasks[task]
    if item['kind'] == 'implementation':
        tests = state['tasks'].get(item['ref'], {})
        require(tasks[item['ref']]['state'] == 'done' and tests.get('head'), 'implementation requires a committed reviewed tests checkpoint')
        tdd_approved(root, tests)
    if item['kind'] == 'correction':
        owner = state['tasks'].get(item['owner'], {})
        if not owner and safe(root, plan / 'history/restarts').exists():
            tdd_enter(root, plan, item['owner'])
            state = tdd_state(root, plan)
            owner = state['tasks'][item['owner']]
        require(owner.get('start') and not owner.get('head'), 'correction requires a started unfinished implementation')
    if task in state['tasks']:
        require(all(state['tasks'][task][key] == item[key] for key in ('kind', 'owner', 'group')), 'started TDD task ownership is immutable')
    if task not in state['tasks']:
        start, tree = git(root, 'rev-parse', 'HEAD'), source_tree(root)
        state['tasks'][task] = {'kind': item['kind'], 'owner': item['owner'], 'group': item['group'],
                                'start': start, 'entry_tree': tree,
                                'entry': tdd_blob(root, plan, tdd_patch(root, start, tree))}
        if item['kind'] in ('implementation', 'correction'):
            tests_id = item['ref'] if item['kind'] == 'implementation' else tasks[item['owner']]['ref']
            tests = state['tasks'][tests_id]
            state['tasks'][task]['tests'] = {'task': tests_id, 'head': tests['head'], 'approval': tests['approval']}
        save(root, plan / 'tdd.json', state)


def tdd_review(root, plan, task):
    tasks = tdd_tasks(root, plan / 'plan.md')
    state = tdd_state(root, plan)
    item, record = tasks[task], state['tasks'][task]
    if item['kind'] not in ('tests', 'correction'):
        return
    if record.get('red'):
        tdd_evidence(root, plan)
    # Rebuild the entry tree from its retained patch, even after Git prunes dangling objects.
    with tempfile.TemporaryDirectory(dir=git(root, 'rev-parse', '--absolute-git-dir')) as directory:
        env = dict(os.environ, GIT_INDEX_FILE=str(Path(directory) / 'index'))
        run(root, 'git', 'read-tree', record['start'], env=env)
        entry = tdd_read(root, record['entry'], limit=None)
        if entry:
            run(root, 'git', 'apply', '--cached', '--binary', '-', env=env, input=entry)
        require(run(root, 'git', 'write-tree', env=env).decode().strip() == record['entry_tree'], 'TDD entry evidence changed')
    current = source_tree(root)
    patch = tdd_blob(root, plan, tdd_patch(root, record['entry_tree'], current))
    if item['kind'] == 'tests' and record.get('patch') == patch and record.get('red'):
        tdd_evidence(root, plan)
        worktree_setup(root, plan, worktree_path(root, record['red']['path'], plan))
        return
    if record.get('approval'):
        tdd_evidence(root, plan)
        return
    if item['kind'] == 'correction':
        owner = state['tasks'][item['owner']]
        baseline = owner['start']
        prior = [state['tasks'][key] for key in tasks if key != task and tasks[key]['kind'] == 'correction' and tasks[key]['owner'] == item['owner'] and tasks[key]['state'] == 'done']
    else:
        baseline, prior = record['start'], []
    record['prior'] = [correction['approval'] for correction in prior]
    directory = new_worktree(root, plan, 'red')
    directory.parent.mkdir(parents=True, exist_ok=True)
    merged = {}
    try:
        git(root, 'worktree', 'add', '--detach', str(directory), baseline)
        for correction in prior:
            tdd_approved(root, correction)
            data = tdd_read(root, correction['patch'], limit=None)
            if data:
                run(directory, 'git', 'apply', '--index', '--binary', '-', input=data)
        if item['kind'] == 'correction':
            red_tree = git(directory, 'write-tree')
            # A path the correction returns to its red baseline content needs no change there.
            touched = tdd_paths(root, record['entry_tree'], current) & tdd_paths(root, red_tree, current)
            tests = state['tasks'][tasks[item['owner']]['ref']]
            tdd_approved(root, tests)
            approved_paths = set()
            for approved in [tests, *prior]:
                data = tdd_read(root, approved['patch'], limit=None)
                names = run(root, 'git', 'apply', '--numstat', '-z', '-', input=data) if data else b''
                approved_paths.update(os.fsdecode(row.split(b'\t', 2)[2]) for row in names.split(b'\0') if row)
            inherited = tdd_paths(root, red_tree, record['entry_tree'])
            shared = (touched & inherited) - approved_paths
            overlay = touched - shared
            # An approved test the owner also changed keeps the correction's edits, not the owner's other hunks.
            merged = {path: value for path in sorted(overlay & inherited)
                      if (value := tdd_merge(root, red_tree, record['entry_tree'], current, path))}
            overlay -= set(merged)
            data = tdd_patch(root, record['entry_tree'], current, sorted(shared)) if shared else b''
            if overlay:
                data += tdd_patch(root, red_tree, current, sorted(overlay))
            patch = tdd_blob(root, plan, data)
        else:
            data = tdd_read(root, patch, limit=None)
        if data:
            # Three-way: a hunk may also remove retained lines the red baseline never had.
            run(directory, 'git', 'apply', '--3way', '--index', '--binary', '-', input=data)
        for path, (mode, blob) in merged.items():
            git(directory, 'update-index', '--cacheinfo', f'{mode},{blob},{path}')
            git(directory, 'checkout-index', '-f', '--', path)
        result_tree = git(directory, 'write-tree')
        if item['kind'] == 'correction':
            patch = tdd_blob(root, plan, tdd_patch(root, red_tree, result_tree))
            if record.get('patch') == patch and record.get('red'):
                tdd_evidence(root, plan)
                git(root, 'worktree', 'remove', '--force', str(directory))
                worktree_setup(root, plan, worktree_path(root, record['red']['path'], plan))
                return
        record['patch'] = patch
        record['red'] = {'path': str(directory), 'head': baseline, 'tree': result_tree,
                         'content': digest(canonical(source_content(directory)).encode())}
        record.pop('red_error', None)
    except Invalid as error:
        record['patch'] = patch
        record.pop('red', None)
        record['red_error'] = f'{directory}: {error}'
    save(root, plan / 'tdd.json', state)
    if record.get('red'):
        worktree_setup(root, plan, directory)


def tdd_evidence(root, plan):
    state = tdd_state(root, plan)
    evidence = {}
    for task, record in state['tasks'].items():
        for key in ('entry', 'patch'):
            if key in record:
                tdd_read(root, record[key], limit=None)
        for prior in record.get('prior', []):
            tdd_read(root, prior)
        if record.get('tests'):
            tdd_read(root, record['tests']['approval'])
        if record.get('approval'):
            tdd_approved(root, record)
        red = record.get('red')
        if red:
            directory = worktree_path(root, red['path'], plan, missing=True)
            if not directory.exists():
                cleanup_removed(root, directory, red)
                evidence[task] = {key: record[key] for key in TDD_EVIDENCE_FIELDS if key in record}
                continue
            require(git(directory, 'rev-parse', 'HEAD') == red['head'] and cleanup_index_tree(directory) == red['tree'] and digest(canonical(source_content(directory)).encode()) == red['content'], 'red verification checkout was modified')
        evidence[task] = {key: record[key] for key in TDD_EVIDENCE_FIELDS if key in record}
    return evidence


def tdd_remaining(state, owner):
    pending = owner in state.get('pending_recovery', {}) or state.get('inflight', {}).get('owner') == owner
    return max(0, state.get('limits', {}).get(owner, 5) - state['budgets'].get(owner, 0) - int(pending))


def tdd_context(root, plan, task):
    tasks = tdd_tasks(root, plan / 'plan.md')
    state = tdd_state(root, plan)
    tdd_evidence(root, plan)
    item = tasks[task]
    owner = item['owner']
    record = state['tasks'].get(task, {})
    scope = ''
    if item['kind'] == 'correction' and record:
        # The checkout diff against HEAD also holds the owner's retained work; name the correction's own change.
        scope = ('\nCorrection scope: the changes present when ' + task + ' started (entry patch ' + record['entry']['path'] +
                 ') are ' + owner + "'s retained unfinished implementation. They stay in place and are reviewed with " +
                 owner + ', not as part of ' + task + '. ' + task + "'s own change is only " +
                 ('the correction patch ' + record['patch']['path'] + ', applied in RED CHECKOUT.' if record.get('patch')
                  else 'what it changes on top of that entry state.'))
    return ('Reviewed TDD: ' + canonical(item) + scope + '\nRecovery owner: ' + owner +
            '\nConsumed recovery allowance: ' + str(state['budgets'].get(owner, 0)) +
            '\nRemaining recovery allowance: ' + str(tdd_remaining(state, owner)) +
            '\nRetained behavior and correction evidence (read the patches and approval reports):\n' +
            canonical(state['tasks']) + '\n' +
            ('RED CHECKOUT: ' + str(worktree_path(root, record['red']['path'], plan)) if record.get('red') else record.get('red_error', 'No red checkout prepared yet.')))


def tdd_complete(root, plan, task, approval, head=''):
    tasks = tdd_tasks(root, plan / 'plan.md')
    state = tdd_state(root, plan)
    record = state['tasks'][task]
    sealed = load(root, approval)
    require(sealed['target'] == task and sealed['plan'] == plan.name, 'wrong TDD approval owner')
    retained = {'path': approval, 'hash': digest(read(root, approval))}
    if record.get('approval'):
        require(record['approval'] == retained and record.get('head', '') == head, 'completed TDD approval is immutable')
        return
    record['approval'] = retained
    tdd_approved(root, record)
    if tasks[task]['kind'] == 'correction':
        require(not head, 'correction commit must be deferred')
        record['deferred'] = tasks[task]['owner']
    else:
        require(head, 'reviewed task needs a commit checkpoint')
        record['head'] = head
        record['corrections'] = []
        for key, correction in state['tasks'].items():
            if correction.get('deferred') == task:
                require(tasks[key]['state'] == 'done', 'unfinished correction cannot join implementation commit')
                correction['covered_by'] = head
                record['corrections'].append(key)
    save(root, plan / 'tdd.json', state)


def tdd_budget(root, plan, task, operation, maximum):
    tasks = tdd_tasks(root, plan / 'plan.md')
    owner = tasks[task]['owner'] if task in tasks else 'goal'
    state = tdd_state(root, plan)
    count = state['budgets'].get(owner, 0)
    if operation == 'charge':
        count += 1
        state['budgets'][owner] = count
        state.setdefault('pending_recovery', {}).pop(owner, None)
    elif operation != 'get':
        raise Invalid('unknown recovery operation')
    state.setdefault('limits', {})[owner] = int(maximum)
    save(root, plan / 'tdd.json', state)
    return count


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
        require(re.search(r"^lemurs: 5$", read(root, plan / "plan.md").decode(), re.M),
                "only lemurs: 5 is supported; ongoing work needs a new plan")
    state = load(root, plan / "delivery.json")
    require(state["checkout"] == str(root), "delivery belongs to another checkout; checkout migration is unsupported")
    return plan, state


def store_delivery(root, plan, state):
    save(root, plan / "delivery.json", state)


def current_contract(root, plan):
    parent, state = delivery_state(root, plan)
    record = state.get('contract')
    if not record:
        data = read(root, parent / 'plan.md')
        design_bundle(root, parent, data.decode())
        return data
    data = read(root, record['path'])
    require(digest(data) == record['hash'], 'approved delivery contract changed')
    design_bundle(root, parent, data.decode())
    return data


def delivery_open(root, plan, *, revision=False):
    parent, state = delivery_state(root, plan)
    for role, pr in state.get('prs', {}).items():
        value = gh_json(root, state, 'pr', 'view', str(pr['number']), '--json', 'state,baseRefName')
        require(value['baseRefName'] == state['base'], 'delivery PR base changed; inspect before resuming')
        require(value['state'] != 'MERGED',
                f"delivery {role} PR was merged; retained work is preserved; use maurice {parent.name} --follow-up")
    require((state.get('pending') or {}).get('operation') != 'repair-verify',
            'pending verification repair; rerun pr --repair-verify before resuming')
    if not revision:
        require(not safe(root, parent / 'revision-session.json').exists(),
                f'pending delivery revision; reopen Maurice: lemurs maurice {parent.name}')
    return parent, state


def revision_route(root, plan):
    parent, state = delivery_open(root, plan, revision=True)
    require(state['stage'] != 'no-changes', 'delivery is complete; use --follow-up')
    session = safe(root, parent / 'revision-session.json')
    if session.exists():
        return load(root, session)['plan']
    unfinished = [r for r in state['rounds'] if r['status'] not in ('completed', 'noop', 'superseded')]
    return unfinished[-1]['plan'] if unfinished else parent.name


def revision_lock_target(root, plan):
    name = revision_route(root, plan)
    selected = safe(root, f'.lemurs/plans/{name}')
    if not (selected / 'plan.md').exists() or not re.search(r'^status: completed$', read(root, selected / 'plan.md').decode(), re.M):
        return name
    parent, state = delivery_state(root, selected)
    return next_correction(root, parent, state)[1].name


def next_correction(root, parent, state):
    """The next unused correction number and plan: an abandoned revision keeps its draft directory as evidence."""
    number = len(state['rounds']) + 1
    while safe(root, f'.lemurs/plans/{parent.name}-fix-{number:03d}').exists():
        number += 1
    return number, safe(root, f'.lemurs/plans/{parent.name}-fix-{number:03d}')


def revision_resolve(root, plan):
    parent, state = delivery_open(root, plan, revision=True)
    if state['rounds'] and state['rounds'][-1]['status'] == 'activating':
        feedback_materialize(root, parent)
        parent, state = delivery_state(root, parent)
    pending = state.get('pending') or {}
    if pending.get('operation') == 'push':
        role = next((role for role, branch in state['branches'].items() if branch == pending['branch']), None)
        if role in state['prs']:
            pr = state['prs'][role]
            remote = gh_json(root, state, 'pr', 'view', str(pr['number']), '--json', 'headRefOid,state')
            require(remote['state'] != 'MERGED', 'delivery PR was merged; use --follow-up')
            require(remote['headRefOid'] in (pr['headRefOid'], pending['head']), 'interrupted push has an unexpected remote head')
            if remote['headRefOid'] == pending['head']:
                git(root, 'merge-base', '--is-ancestor', pr['headRefOid'], pending['head'])
                pr['headRefOid'] = pending['head']
                if (state.get('publication_base') or {}).get('role') == role:
                    state.pop('publication_base')
                latest = state['rounds'][-1] if state['rounds'] else None
                if latest and latest['status'] == 'active' and latest['plan'] == state['accepted']['plan']:
                    child = safe(root, f".lemurs/plans/{latest['plan']}")
                    require(re.search(r'^status: completed$', read(root, child / 'plan.md').decode(), re.M),
                            'published correction plan is unfinished')
                    latest['published_head'] = pending['head']
                state['pending'] = None
                store_delivery(root, parent, state)
    if pending.get('operation') == 'create-pr':
        role = pending['role']
        matches = gh_json(root, state, 'pr', 'list', '--state', 'all', '--base', state['base'],
                          '--head', pending['branch'], '--json', 'number,url,headRefOid,state,isDraft', '--limit', '100')
        require(len(matches) <= 1, 'ambiguous interrupted PR creation')
        if matches:
            require(matches[0]['headRefOid'] == pending['head'], 'interrupted PR head changed')
            state['prs'][role] = matches[0]
            if (state.get('publication_base') or {}).get('role') == role:
                state.pop('publication_base')
            store_delivery(root, parent, state)
            delivery_open(root, parent, revision=True)
    if pending.get('operation') in ('push', 'create-pr'):
        role = next((role for role, branch in state['branches'].items() if branch == pending['branch']), None)
        if role in ('draft', 'colleague') and role not in state['prs']:
            prep = state.get('preparation') or {}
            require(prep.get('complete') and prep['head'] == pending['head'], 'interrupted publication evidence changed')
            state['publication_base'] = {'role': role, 'head': pending['head'], 'source_head': prep['source_head']}
            store_delivery(root, parent, state)
    role = 'colleague' if 'colleague' in state['prs'] else 'draft'
    if role in state['prs'] and state.get('active_role', 'work') != role:
        head = state['prs'][role]['headRefOid']
        require(git(root, 'rev-parse', head + '^{tree}') != state['accepted']['tree'],
                'publication recovery requires branch activation; candidate retained; resume Mort on the recorded delivery before reopening Maurice')
        preparations = state.get('preparations', []) + ([state['preparation']] if state.get('preparation') else [])
        prepared = next((p for p in reversed(preparations) if p['role'] == role and p['head'] == head), None)
        require(prepared, 'published branch baseline is missing; retained work was preserved')
        state['publication_base'] = {'role': role, 'head': head, 'source_head': prepared['source_head']}
        store_delivery(root, parent, state)
    session_path = safe(root, parent / 'revision-session.json')
    if session_path.exists() and state['rounds']:
        latest = state['rounds'][-1]
        if latest.get('revision') and latest['status'] == 'planning':
            session = load(root, session_path)
            session['plan'] = latest['plan']
            save(root, session_path, session)
    name = revision_route(root, plan)
    selected = safe(root, f'.lemurs/plans/{name}')
    if not safe(root, selected / 'plan.md').exists():
        require(state['rounds'] and state['rounds'][-1]['plan'] == name and state['rounds'][-1].get('revision'),
                'revision plan is missing')
        feedback_materialize(root, parent)
    if not re.search(r'^status: completed$', read(root, selected / 'plan.md').decode(), re.M):
        if selected != parent and state['rounds'][-1]['status'] == 'planning':
            feedback_materialize(root, parent)
            if not safe(root, selected / 'classification.json').exists():
                save(root, selected / 'classification.json', {'format': FORMAT, 'actionable': [], 'ignored': [], 'lessons': []})
        return name
    parent, state = delivery_state(root, selected)
    if not safe(root, parent / 'revision-session.json').exists():
        revision_begin(root, selected)
    child = safe(root, f'.lemurs/plans/{revision_lock_target(root, selected)}')
    number = int(child.name.rsplit('-', 1)[1])
    created = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    role = state.get('active_role', 'work')
    round = {'number': number, 'plan': child.name, 'feedback': [], 'status': 'planning',
             'role': role, 'internal': False, 'revision': True, 'previous_stage': state['stage'], 'created': created}
    if selected != parent and state['rounds'][-1]['status'] not in ('completed', 'noop', 'superseded'):
        previous = state['rounds'][-1]
        if previous.get('published_head') != (state['prs'].get(role) or {}).get('headRefOid') or not previous.get('published_head'):
            round['carried'] = previous.get('carried', []) + [selected.name]
        round['feedback'] = previous['feedback']
        previous['status'] = 'superseded'
    state['rounds'].append(round)
    state['stage'] = 'corrections'
    store_delivery(root, parent, state)
    session = load(root, parent / 'revision-session.json')
    session['plan'] = child.name
    save(root, parent / 'revision-session.json', session)
    feedback_materialize(root, parent)
    text = read(root, child / 'plan.md').decode().replace('Address submitted review feedback', 'Implement the approved delivery revision')
    text = text.replace('Address actionable feedback within the original approved scope.', 'Discuss and implement the remaining work approved in this meeting.')
    atomic(root, child / 'plan.md', text.encode())
    save(root, child / 'classification.json', {'format': FORMAT, 'actionable': [], 'ignored': [], 'lessons': []})
    return child.name


def revision_source(root):
    return {'head': git(root, 'rev-parse', 'HEAD'),
            'branch': git(root, 'branch', '--show-current'),
            'content': digest(canonical(source_content(root)).encode()),
            'index': digest(run(root, 'git', 'diff', '--cached', '--binary')),
            **({'merge_head': merge_head(root)} if merge_head(root) else {})}


def capture_source(root, plan):
    check_control_files(root)
    before = revision_source(root)
    tree = source_tree(root)
    unresolved = bool(git(root, 'ls-files', '--unmerged'))
    index_tree = None if unresolved else git(root, 'write-tree')
    require(before == revision_source(root), 'source changed during checkpoint capture')
    return {**before, 'execution': plan.name, 'tree': tree, 'index_tree': index_tree,
            'patch': tdd_blob(root, plan, tdd_patch(root, before['head'], tree)),
            'index_patch': tdd_blob(root, plan, tdd_patch(root, before['head'], index_tree)) if index_tree else None,
            'index_stages': tdd_blob(root, plan, run(root, 'git', 'ls-files', '--stage', '-z'))}


def committed_content(root, head):
    return digest(canonical(source_content(root, head)).encode())


def restore_source_trees(root, source):
    for tree, patch in (('tree', 'patch'), ('index_tree', 'index_patch')):
        if not source.get(patch):
            continue
        data = tdd_read(root, source[patch], limit=None)
        if subprocess.run(['git', 'cat-file', '-e', source[tree]], cwd=root, capture_output=True).returncode == 0:
            continue
        with tempfile.TemporaryDirectory(dir=git(root, 'rev-parse', '--absolute-git-dir')) as directory:
            env = dict(os.environ, GIT_INDEX_FILE=str(Path(directory) / 'index'))
            run(root, 'git', 'read-tree', source['head'], env=env)
            if data:
                run(root, 'git', 'apply', '--cached', '--binary', '-', input=data, env=env)
            require(run(root, 'git', 'write-tree', env=env).decode().strip() == source[tree],
                    'retained source patch does not reconstruct its recorded tree')


def selected_source(root, plan):
    parent, state = delivery_state(root, plan)
    head = state['start']
    branch = None
    if state.get('started'):
        branch = state['branches'][state.get('active_role', 'work')]
        head = (state.get('accepted') or {}).get('head', head)
        if state['commits'] and state.get('active_role', 'work') == 'work':
            head = state['commits'][-1]['head']
        if state.get('rounds') and state['rounds'][-1]['status'] == 'active':
            head = state.get('correction_head', head)
        require(git(root, 'rev-parse', 'refs/heads/' + branch) == head,
                'selected delivery branch changed; unrecorded commits require execution recovery')
    source = {'head': head, 'tree': git(root, 'rev-parse', head + '^{tree}'), 'branch': branch,
              'delivery': parent.name, 'execution': plan.name}
    working = state.get('working', {})
    if state.get('started') and working.get('head') == head:
        retained = working.get('source')
        require(retained is not None or working.get('content') == committed_content(root, head),
                'missing reconstructable partial-work evidence; preserve the candidate and resume Mort on its recorded branch')
        if retained:
            require(retained['head'] == head, 'retained source checkpoint changed')
            require(retained.get('index_tree'), 'unfinished merge retained; resume Mort to resolve it before revision recovery')
            restore_source_trees(root, retained)
            source.update({k: retained[k] for k in ('tree', 'index_tree', 'patch', 'index_patch')})
    return source


def completion_source(root, plan):
    path = plan / 'history/completion-source.json'
    if path.exists():
        source = load(root, path)['source']
        restore_source_trees(root, source)
        return source
    text = read(root, plan / 'history/completion.md').decode()
    head = re.search(r'^- Git HEAD: `([0-9a-f]{40,64})`$', text, re.M)
    require(head and '- Worktree: `clean`' in text,
            'completion source evidence is unavailable; preserve the report and recover the completion checkpoint')
    return {'head': head[1], 'tree': git(root, 'rev-parse', head[1] + '^{tree}'), 'execution': plan.name}


def meeting_source_value(root, plan, kind):
    if kind == 'pr-review':
        return pr_review_inputs(root, plan)['source']
    return completion_source(root, plan) if kind == 'retrospective' else selected_source(root, plan)


def refresh_records(root, plan):
    path = safe(root, plan / 'draft-refresh.json')
    return load(root, path)['records'] if path.exists() else []


def refresh_states(root, plan, record):
    before = record['before']
    require(record['old'] == before['start'] and record['new'] != record['old'], 'invalid draft refresh pins')
    require(before['stage'] == 'planning' and not any(before.get(k) for k in
            ('started', 'commits', 'rounds', 'prs', 'pending', 'accepted',
             'working', 'preparation', 'pending_recovery', 'inflight', 'guidance_recovery')), 'invalid draft refresh stage')
    after = dict(before, start=record['new'])
    meeting = record['meeting']
    require(meeting['kind'] == 'planning' and meeting['source'] == {
        'head': record['old'], 'tree': git(root, 'rev-parse', record['old'] + '^{tree}'),
        'branch': None, 'delivery': plan.name, 'execution': plan.name}, 'invalid refresh source baseline')
    def expected(head):
        return {'head': head, 'branch': '', 'content': committed_content(root, head), 'index': digest(b'')}
    require(meeting['expected'] == expected(record['old']), 'invalid refresh worktree baseline')
    updated = dict(meeting, source=dict(meeting['source'], head=record['new'],
                   tree=git(root, 'rev-parse', record['new'] + '^{tree}')), expected=expected(record['new']))
    return before, after, meeting, updated


def refresh_target(root, plan, state):
    baseline = load(root, plan / 'history/target.json')
    head = baseline['start']
    for record in refresh_records(root, plan):
        require(record['status'] == 'complete', 'interrupted draft refresh; reopen Maurice to recover')
        before, after, _, _ = refresh_states(root, plan, record)
        require(before == dict(baseline, start=head), 'draft refresh target history changed')
        head = after['start']
    require(all(state[key] == (head if key == 'start' else baseline[key])
                for key in ('repository', 'remote', 'base', 'start', 'author')), 'pinned target record changed')


def design_snapshot_tree(root, plan):
    directory = safe(root, plan / 'design/snapshots')
    result = {}
    def visit(path):
        safe(root, path)
        if path.is_dir():
            result[str(path)] = ['directory']
            for child in sorted(path.iterdir()):
                visit(child)
        else:
            result[str(path)] = [path.stat().st_mode, digest(read(root, path, limit=None))]
    if directory.exists():
        visit(directory)
    return result


def meeting_integrity(root, plan, *files):
    values = {str(Path(path)): read(root, path) for path in files}
    designs = design_snapshot_tree(root, plan)
    if safe(root, plan / 'delivery-link.json').exists():
        designs.update(design_snapshot_tree(root, delivery_state(root, plan)[0]))
    values['design-snapshots'] = canonical(designs).encode()
    records = refresh_records(root, plan)
    for record in reversed(records):
        require(record['status'] == 'complete', 'interrupted draft refresh blocks approval')
        before, after, meeting, updated = refresh_states(root, plan, record)
        # Older meetings have a different source view and are outside this session's baseline.
        path = str(plan / 'meeting-source.json')
        if path not in values or json.loads(values[path])['path'] != meeting['path']:
            continue
        require(record['owner'] == planning_identity(root, plan.name), 'draft refresh session identity changed')
        for path, old, new in ((plan / 'delivery.json', before, after),
                               (plan / 'meeting-source.json', meeting, updated)):
            key = str(path)
            require(values.get(key) == (canonical(new) + '\n').encode(), 'protected draft refresh state changed')
            values[key] = (canonical(old) + '\n').encode()
    return '\n'.join(digest(value) for value in values.values())


def draft_refresh(root, plan, owner, token, recover=False):
    require(planning_identity(root, plan.name) == {'format': FORMAT, 'pid': int(owner), 'token': token},
            'draft refresh planning ownership mismatch')
    require(not safe(root, plan / 'delivery-link.json').exists() and
            not safe(root, plan / 'revision-session.json').exists() and
            not safe(root, plan / 'history/activation.md').exists(), 'draft refresh requires an unactivated draft')
    require(re.search(r'^status: draft$', read(root, plan / 'plan.md').decode(), re.M),
            'draft refresh requires draft status')
    records = refresh_records(root, plan)
    pending = records and records[-1]['status'] == 'pending'
    if not pending:
        require(not recover, 'no interrupted draft refresh')
        state = target(root, plan, '')
        require(state['stage'] == 'planning' and not any(state.get(k) for k in
                ('started', 'commits', 'rounds', 'prs', 'pending', 'accepted',
                 'working', 'preparation', 'pending_recovery', 'inflight', 'guidance_recovery')), 'draft refresh requires unstarted planning')
        meeting_source(root, plan, 'audit')
        old, new = refresh_base(root, plan)
        if old == new:
            return f'Unchanged authoritative pin: {new}'
        record = {'old': old, 'new': new, 'before': state,
                  'meeting': load(root, plan / 'meeting-source.json'),
                  'owner': planning_identity(root, plan.name), 'status': 'pending'}
        records.append(record)
    record = records[-1]
    require(not pending or recover or record['owner'] == planning_identity(root, plan.name),
            'interrupted draft refresh ownership mismatch; reopen Maurice')
    baseline = load(root, plan / 'history/target.json')
    previous = baseline['start']
    for transition in records:
        require(transition['before'] == dict(baseline, start=previous), 'draft refresh target history changed')
        previous = transition['new']
    before, after, meeting, updated = refresh_states(root, plan, record)
    directory = worktree_path(root, meeting['path'], plan)
    require(worktree_owner(root, directory) == meeting['owner'], 'draft refresh source ownership changed')
    require(load(root, plan / 'delivery.json') in (before, after) and
            load(root, plan / 'meeting-source.json') in (meeting, updated), 'draft refresh checkpoints changed')
    actual = revision_source(directory)
    require(actual in (meeting['expected'], updated['expected']), 'draft refresh source view changed')
    require(not run(directory, 'git', 'ls-files', '--others', '-z'), 'draft refresh has unexpected files or collisions')
    save(root, plan / 'draft-refresh.json', {'format': FORMAT, 'records': records})
    if actual != updated['expected']:
        git(directory, '-c', 'core.hooksPath=/dev/null', 'checkout', '--detach', '--no-overwrite-ignore', record['new'])
    require(revision_source(directory) == updated['expected'], 'draft refresh checkout differs from recorded target')
    store_delivery(root, plan, after)
    save(root, plan / 'meeting-source.json', updated)
    record['status'] = 'complete'
    save(root, plan / 'draft-refresh.json', {'format': FORMAT, 'records': records})
    return (f"Authoritative pin: {record['new']} (supersedes {record['old']}). Reread changed code and guidance, "
            'revise affected tasks, and obtain explicit complete-plan approval.\n' +
            git(root, 'diff', '--stat', record['old'], record['new']) + '\n' +
            git(root, 'log', '--oneline', record['old'] + '..' + record['new']))


def meeting_source(root, plan, operation, kind='planning'):
    path = plan / 'meeting-source.json'
    records = refresh_records(root, plan)
    if records and records[-1]['status'] == 'pending':
        require(operation == 'begin', 'interrupted draft refresh blocks approval; reopen Maurice')
        identity = planning_identity(root, plan.name)
        draft_refresh(root, plan, str(identity['pid']), identity['token'], recover=True)
        meeting_source(root, plan, 'finish')
    if operation == 'begin':
        source = meeting_source_value(root, plan, kind)
        directory = new_worktree(root, plan, 'meeting')
        git(root, '-c', 'core.hooksPath=/dev/null', 'worktree', 'add', '--detach', str(directory), source['head'])
        if source.get('patch'):
            patch = tdd_read(root, source['patch'], limit=None)
            if patch:
                run(directory, 'git', 'apply', '--binary', '-', input=patch)
            patch = tdd_read(root, source['index_patch'], limit=None)
            if patch:
                run(directory, 'git', 'apply', '--cached', '--binary', '-', input=patch)
        require(source_tree(directory) == source['tree'], 'reconstructed source tree differs from checkpoint')
        value = {'format': FORMAT, 'kind': kind, 'source': source, 'path': str(directory),
                 'owner': worktree_owner(root, directory), 'expected': revision_source(directory)}
        save(root, path, value)
        save(root, plan / 'history' / (directory.name + '.json'), value)
        config = safe(root, '.lemurs/config')
        if config.exists() and re.search(r'^worktree_setup=(?!none$).+', config.read_text(), re.M):
            print('Meeting source inspection is available; worktree_setup is deferred to exclusive execution because it may access the controller checkout.', file=sys.stderr)
        return str(directory)
    value = load(root, path)
    directory = worktree_path(root, value['path'], plan)
    require(worktree_owner(root, directory) == value['owner'] and revision_source(directory) == value['expected'],
            'meeting source view changed; retained for diagnosis: ' + str(directory))
    source = meeting_source_value(root, plan, value['kind'])
    require(source == value['source'], 'selected meeting source changed; reopen Maurice for renewed review')
    if operation == 'finish':
        # Only an audited, controller-owned view may discard its reconstructed patch.
        git(root, 'worktree', 'remove', '--force', str(directory))
        path.unlink()
    return str(directory)


def revision_escalation_context(root, baseline):
    plan = safe(root, f".lemurs/plans/{baseline['plan']}")
    context = baseline.get('planning_escalation', '')
    latest = None
    # Include later non-escalating reviews so resolved decisions are not revived.
    for report in sorted((plan / 'reviews').glob('*.md'),
                         key=lambda p: re.sub(r'-review(?:-(\d+))?\.md$', lambda m: f'-review-{int(m[1] or 0):010d}.md', p.name)):
        body = read(root, report).decode()
        if (re.match(r'^# Julien base-(checks|failure) review\n', body) and
                f"- Plan: `{plan.name}`" in body.splitlines()):
            latest = report, body
    if not latest or report_fields(root, latest[0])[0] != 'escalate':
        return context
    return context + (f"\n\n--- Inherited base escalation ---\nReport: {latest[0]}\n" + latest[1] +
            "\nThis unresolved decision supplies the continuation's purpose, even when its tasks are placeholders. "
            "Resolve it with the user and update the designated candidate through normal explicit approval.")


def revision_begin(root, plan):
    """Freeze the recorded delivery checkpoint without touching the caller checkout."""
    parent, state = delivery_open(root, plan, revision=True)
    path = parent / 'revision-session.json'
    previous = load(root, path) if path.exists() else None
    require(not previous or previous['plan'] == plan.name, 'another delivery revision is pending')
    source = selected_source(root, plan)
    started = state.get('started', False)
    tree = source['tree']
    directory = parent / 'history' / ('delivery-revision-' + uuid.uuid4().hex)
    decision = safe(root, plan / 'revision-decision.txt')
    if decision.exists():
        atomic(root, directory / 'previous-decision.txt', read(root, decision), immutable=True)
        decision.unlink()
    atomic(root, directory / 'source.patch', run(root, 'git', 'diff', '--binary', state['start'], tree), immutable=True, limit=None)
    atomic(root, directory / 'index.patch', tdd_read(root, source['index_patch'], limit=None) if source.get('index_patch') else b'', immutable=True, limit=None)
    atomic(root, directory / 'contract.md', current_contract(root, parent), immutable=True)
    if previous:
        baseline = previous['baseline']
    else:
        before = read(root, plan / 'plan.md')
        atomic(root, directory / 'before.md', before, immutable=True)
        baseline = {'plan': plan.name, 'path': str(directory / 'before.md'),
                    'hash': digest(before), 'delivery': state,
                    'planning_escalation': compatibility_escalation_context(root, parent, state)}
    value = {'format': FORMAT, 'plan': plan.name, 'source': source, 'tree': tree,
             'directory': str(directory), 'baseline': baseline,
             'contract_hash': digest(current_contract(root, parent))}
    save(root, path, value)
    save(root, directory / 'session.json', value)
    for pr in state['prs'].values():
        remote = gh_json(root, state, 'pr', 'view', str(pr['number']), '--json', 'state,isDraft')
        if remote['state'] == 'OPEN' and not remote['isDraft']:
            gh(root, state, 'pr', 'ready', str(pr['number']), '--undo')
    return (f"Original pin: {state['start']}\nFrozen current source tree: {tree}\n"
            f"Delivery HEAD: {source['head'] if started else state['start']}\nRetained partial-work evidence: {directory / 'source.patch'}\n"
            f"Retained staged changes: {directory / 'index.patch'}\n"
            f"Current approved contract: {directory / 'contract.md'}\n"
            "Use git show TREE:path and git ls-tree TREE for this revision. Discuss the complete goal, "
            "revised scope, acceptance criteria, and remaining work. Preserve completed task history. "
            "Unexpected edits are evidence, not authorization to include them in execution. "
            "To abandon this proposal, write abandon to " + str(plan / 'revision-decision.txt') + "." +
            revision_escalation_context(root, baseline))


def revision_check(root, plan, *, applied=False):
    parent, state = delivery_open(root, plan, revision=True)
    value = load(root, parent / 'revision-session.json')
    require(value['plan'] == plan.name and value['source'] == selected_source(root, plan),
            'revision source changed; reopen Maurice and obtain fresh approval')
    require((applied and parent == plan and not state.get('contract')) or value['contract_hash'] == digest(current_contract(root, parent)),
            'revision contract changed; renewed approval required')
    return parent, state, value


def revision_contract(root, parent, state, plan, directory, data):
    bundle = design_bundle(root, plan, data.decode())
    if bundle and parent != plan:
        source, manifest = bundle
        destination = parent / 'design/snapshots' / design_reference(data.decode())
        if source != destination / 'files':
            design_publish(root, source, manifest, destination)
    contract = Path(directory) / 'approved.md'
    atomic(root, contract, data, immutable=True)
    state['contract'] = {'path': str(contract), 'hash': digest(data)}
    state.pop('author_approval', None)
    state.pop('ci', None)
    if state.get('preparation'):
        state.setdefault('preparations', []).append(state.pop('preparation'))
    approval_invalidate(root, plan)


def revision_finish(root, plan, action):
    parent, state, value = revision_check(root, plan, applied=action == 'approve')
    require(action in ('approve', 'abandon'), 'invalid revision decision')
    if action == 'approve':
        revision_contract(root, parent, state, plan, value['directory'], read(root, plan / 'plan.md'))
        if state.get('pending'):
            save(root, Path(value['directory']) / 'interrupted-operation.json',
                 {'format': FORMAT, 'pending': state['pending']})
            state['pending'] = None
    else:
        baseline = value['baseline']
        before = read(root, baseline['path'])
        require(digest(before) == baseline['hash'], 'previous execution contract changed')
        proposal = plan / 'revision.md' if safe(root, plan / 'revision.md').exists() else plan / 'plan.md'
        atomic(root, Path(value['directory']) / 'abandoned.md', read(root, proposal), immutable=True)
        if baseline['plan'] != plan.name:
            text = read(root, plan / 'plan.md').decode()
            atomic(root, plan / 'plan.md', re.sub(r'^status: .*$', 'status: draft', text, flags=re.M).encode())
        atomic(root, safe(root, f".lemurs/plans/{baseline['plan']}/plan.md"), before)
        state = baseline['delivery']
    save(root, Path(value['directory']) / 'outcome.json', {'format': FORMAT, 'action': action})
    store_delivery(root, parent, state)
    (parent / 'revision-session.json').unlink()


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
        replace = re.findall(r"^- Replace earlier checks: (.+)$", body, re.M)
        require(replace in ([], ["yes"]), f"{heading[1]} allows at most one - Replace earlier checks: yes")
        if replace:
            result[-1]["replace"] = True
    task_ids = re.findall(r"^### (T\d{3}) \[", text, re.M)
    require(result and len({g['id'] for g in result}) == len(result), "review group IDs must be unique")
    require(seen == set(task_ids) and sum(len(g['tasks']) for g in result) == len(task_ids), "map every task exactly once to a review commit")
    return result


def latest_base(root, state):
    branch = api(root, state, f"branches/{quote(state['base'], safe='')}")
    start = branch["commit"]["sha"]
    # Planning fetches objects without changing refs audited by another execution.
    git(root, "fetch", "--no-tags", "--refmap=", "origin", f"refs/heads/{state['base']}")
    require(git(root, "rev-parse", "FETCH_HEAD") == start, "target moved during planning; retry target selection")
    return start


def refresh_base(root, plan):
    require(not safe(root, plan / 'delivery-link.json').exists(), 'refresh a PR feedback base through its parent delivery')
    state = target(root, plan, '')
    require(git(root, 'remote', 'get-url', 'origin') == state['remote'], 'recorded target remote differs from origin')
    info = json.loads(run(root, 'gh', 'repo', 'view', '--json', 'nameWithOwner,viewerPermission'))
    require(info['nameWithOwner'].lower() == state['repository'].lower(), 'recorded target repository differs from GitHub repository')
    require(info['viewerPermission'] in ('WRITE', 'MAINTAIN', 'ADMIN'), 'delivery requires push permission on the target repository')
    return state['start'], latest_base(root, state)


def target(root, plan, base):
    path = plan / "delivery.json"
    if safe(root, plan / "delivery-link.json").exists() or safe(root, path).exists():
        plan, state = delivery_state(root, plan)
        records = refresh_records(root, plan)
        if records and records[-1]["status"] == "pending":
            identity = planning_identity(root, plan.name)
            draft_refresh(root, plan, str(identity["pid"]), identity["token"], recover=True)
            plan, state = delivery_state(root, plan)
        refresh_target(root, plan, state)
        require(not base or base == state["base"], "approved target is pinned; create a new plan to change it")
        api(root, state, f"branches/{quote(state['base'], safe='')}")
        return state
    pinned = safe(root, plan / 'history/target.json')
    if pinned.exists():
        require(not refresh_records(root, plan), 'refreshed delivery record is missing; preserve refresh evidence for recovery')
        state = load(root, pinned)
        require(state['checkout'] == str(root) and (not base or base == state['base']), 'pinned planning target differs from requested target')
        api(root, state, f"branches/{quote(state['base'], safe='')}")
        store_delivery(root, plan, state)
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
    start = latest_base(root, state)
    author = json.loads(run(root, "gh", "api", "user"))["login"]
    token = uuid.uuid4().hex[:12]
    stem = f"lemurs/{plan.name}-{token}"
    state.update(start=start, author=author, stage="planning", branches={"work": stem + "-work", "draft": stem + "-draft", "colleague": stem + "-colleague"},
                 prs={}, groups=[], commits=[], feedback={}, rounds=[], pending=None, accepted=None)
    atomic(root, plan / "history/target.json", (canonical(state) + "\n").encode(), immutable=True)
    store_delivery(root, plan, state)
    return state


def unwrap_verification(command):
    require(isinstance(command, str) and len(command) > 2 and command.startswith('`') and command.endswith('`') and
            command.count('`') == 2 and command[1:-1].strip(),
            'verification repair requires exactly one enclosing backtick pair and a nonempty command')
    return command[1:-1]


def verification_repair_record(root, reference):
    data = read(root, reference['path'])
    require(digest(data) == reference['hash'] and safe(root, reference['path']).stat().st_mode & 0o777 == 0o444,
            'verification repair record changed')
    record = json.loads(data)
    require(record['approval']['token'] == digest(canonical(record['inputs']).encode()) and
            record['source_fingerprint'] == digest(canonical(record['inputs']['source']).encode()) and
            record['contribution_fingerprint'] == digest(canonical(record['inputs']['contributions']).encode()) and
            unwrap_verification(record['before']) == record['after'], 'invalid verification repair approval')
    return record


def verification_repair_inputs(root, parent, state, selector):
    require(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*:C\d{3}', selector), 'use OWNER:C001')
    owner, identity = selector.split(':')
    require(not state['prs'] and not state.get('publication_base') and state.get('active_role', 'work') == 'work',
            'verification repair requires an unpublished delivery')
    require(state['stage'] in ('draft-preparation', 'corrections'), 'verification repair requires accepted preparation')
    require_unpublished_preparation(root, state)
    assert_accepted(root, state)
    require(not state.get('guidance_revalidation') or state['guidance_revalidation']['status'] == 'complete',
            'unrelated guidance recovery is pending')
    require(not state.get('pr_review') and not state.get('history_decision'), 'unrelated review recovery is pending')
    require(not state.get('blocker_phase'), 'unrelated environment recovery is pending')
    unfinished = [r for r in state['rounds'] if r['status'] not in ('completed', 'noop', 'superseded')]
    require(len(unfinished) <= 1, 'unrelated recovery rounds are pending')
    recovery = unfinished[0] if unfinished else None
    pending = state.get('pending')
    if recovery:
        child = safe(root, parent.with_name(recovery['plan']))
        require(recovery == state['rounds'][-1] and recovery['status'] == 'planning' and recovery.get('internal') and
                recovery['role'] == 'work' and not recovery.get('carried') and not recovery.get('guidance') and
                recovery['feedback'] and all(f['id'].startswith('preparation:') for f in recovery['feedback']) and
                not (child / 'history/activation.md').exists() and
                not any(c['plan'] == child.name for c in state['commits']),
                'only an unactivated preparation recovery can be closed')
        require(pending in (None, {'operation': 'feedback-plan', 'plan': child.name}), 'unrelated pending operation')
    else:
        require(not pending or (pending.get('operation') == 'compact' and pending.get('role') == 'draft' and
                pending.get('path') == (state.get('preparation') or {}).get('path')), 'unrelated pending operation')
    session_path = parent / 'revision-session.json'
    session = load(root, session_path) if session_path.exists() else None
    if session:
        require(recovery and session['plan'] == recovery['plan'] and
                session['source'] == selected_source(root, parent.with_name(session['plan'])) and
                session['contract_hash'] == digest(current_contract(root, parent)), 'stale or unrelated revision session')
    contributions = verification_contributions(root, parent, state)
    require(owner in contributions, 'missing verification owner')
    matches = [g for g in contributions[owner]['groups'] if g['id'] == identity]
    require(len(matches) == 1, 'missing or ambiguous verification group')
    before = matches[0]['verify']
    after = unwrap_verification(before)
    files = {}
    for name in dict.fromkeys([parent.name, owner] + ([recovery['plan']] if recovery else [])):
        directory = safe(root, parent.with_name(name))
        for pattern in ('plan.md', 'revision.md', 'classification.json', 'feedback-candidate/*', 'history/activation.md', 'history/revisions/**/*'):
            for path in directory.glob(pattern):
                if path.is_file():
                    files[str(path)] = digest(read(root, path))
    if session:
        require(not safe(root, Path(session['directory']) / 'outcome.json').exists(), 'revision session already resolved')
        for path in safe(root, session['directory']).rglob('*'):
            if path.is_file():
                files[str(path)] = digest(read(root, path))
    return {'state': state, 'source': selected_source(root, parent), 'contributions': contributions,
            'files': files, 'session': session, 'recovery': recovery, 'owner': owner, 'group': identity,
            'before': before, 'after': after}


def finish_verification_repair(root, parent, state):
    pending = state.get('pending') or {}
    require(pending.get('operation') == 'repair-verify', 'no verification repair is pending')
    record = verification_repair_record(root, pending['record'])
    expected = json.loads(canonical(record['result']))
    expected['verification_contributions'][record['owner']].setdefault('repairs', {})[record['group']] = pending['record']
    expected['pending'] = pending
    require(state == expected, 'pending verification repair state changed')
    assert_accepted(root, state)
    require(selected_source(root, parent) == record['inputs']['source'], 'verification repair source changed')
    for path, expected in record['inputs']['files'].items():
        require(digest(read(root, path)) == expected, 'verification repair inputs changed')
    session = record['inputs']['session']
    if session:
        path = parent / 'revision-session.json'
        require(not path.exists() or load(root, path) == session, 'pending revision session changed')
        atomic(root, Path(session['directory']) / 'outcome.json',
               (canonical({'format': FORMAT, 'action': 'repair-verify', 'record': pending['record']}) + '\n').encode(), immutable=True)
        if path.exists():
            path.unlink()
    state['pending'] = None
    store_delivery(root, parent, state)


def repair_verification(root, plan, selector, operation, approval_token=''):
    parent, state = delivery_state(root, plan)
    pending = state.get('pending') or {}
    if pending.get('operation') == 'repair-verify':
        record = verification_repair_record(root, pending['record'])
        require(selector == record['owner'] + ':' + record['group'], 'another verification repair is pending')
        if operation == 'apply':
            finish_verification_repair(root, parent, state)
            return 'Verification repair recovered; run Mort to prepare and verify again.'
        require(operation in ('preview', 'token'), 'invalid verification repair operation')
        return (f"Previously approved repair awaiting recovery: {selector}\n"
                f"Old: {json.dumps(record['before'])}\nNew: {json.dumps(record['after'])}\n"
                f"Close recovery: {(record['inputs']['recovery'] or {}).get('plan', 'none')}" if operation == 'preview' else
                digest(canonical(record['inputs']).encode()))
    inputs = verification_repair_inputs(root, parent, state, selector)
    token = digest(canonical(inputs).encode())
    if operation == 'token':
        return token
    if operation == 'preview':
        return (f"Repair {selector}\nOld: {json.dumps(inputs['before'])}\nNew: {json.dumps(inputs['after'])}\n"
                f"Close recovery: {inputs['recovery']['plan'] if inputs['recovery'] else 'none'}\n"
                'Retain failure evidence; invalidate prepared verification and downstream approval. No commands will run.')
    require(operation == 'apply' and approval_token == token, 'verification repair inputs changed; preview and approve again')
    result = json.loads(canonical(state))
    result['verification_contributions'] = json.loads(canonical(inputs['contributions']))
    contribution = result['verification_contributions'][inputs['owner']]
    for group in contribution['groups']:
        if group['id'] == inputs['group']:
            group['verify'] = inputs['after']
    if inputs['recovery']:
        result['rounds'][-1]['status'] = 'superseded'
    result.update(stage='draft-preparation', pending=None)
    for key in ('blocker', 'blocker_phase', 'author_approval', 'ci'):
        result.pop(key, None)
    if result.get('preparation'):
        result.setdefault('preparations', []).append(result.pop('preparation'))
    reconcile_verification(root, parent, result)
    record = {**{k: inputs[k] for k in ('owner', 'group', 'before', 'after')}, 'format': FORMAT,
              'inputs': inputs, 'source_fingerprint': digest(canonical(inputs['source']).encode()),
              'contribution_fingerprint': digest(canonical(inputs['contributions']).encode()),
              'approval': {'token': token, 'decision': 'explicit terminal confirmation'}, 'result': result}
    path = parent / 'history/verification-repairs' / (uuid.uuid4().hex + '.json')
    data = (canonical(record) + '\n').encode()
    atomic(root, path, data, immutable=True)
    reference = {'path': str(path), 'hash': digest(data)}
    # Persist the replacement and its recovery intent together, after immutable evidence exists.
    contribution.setdefault('repairs', {})[inputs['group']] = reference
    result['pending'] = {'operation': 'repair-verify', 'record': reference}
    store_delivery(root, parent, result)
    finish_verification_repair(root, parent, result)
    return 'Verification repaired; run Mort to prepare and verify again.'


def verification_contributions(root, parent, state):
    if 'verification_contributions' in state:
        for owner, contribution in state['verification_contributions'].items():
            for identity, reference in contribution.get('repairs', {}).items():
                record = verification_repair_record(root, reference)
                expected = record['result']['verification_contributions'][owner]['groups']
                require(record['owner'] == owner and record['group'] == identity and
                        [g for g in contribution['groups'] if g['id'] == identity] ==
                        [g for g in expected if g['id'] == identity], 'repaired verification contribution changed')
        return state['verification_contributions']
    owners = list(dict.fromkeys([parent.name] + [r['plan'] for r in state.get('rounds', [])
        if (r['status'] in ('active', 'completed', 'activating') and not r.get('preparation_only')) or
        (r['status'] == 'superseded' and safe(root, f".lemurs/plans/{r['plan']}/history/activation.md").exists())] +
        [c['plan'] for c in state['commits']]))
    contributions, evidence = {}, set()
    for owner in owners:
        directory = safe(root, f'.lemurs/plans/{owner}')
        activation = directory / 'history/activation.md'
        if not activation.exists():
            require(owners == [parent.name] and not any('checks' in g for g in state['groups']),
                    f'verification ownership recovery requires activation evidence for {owner}')
            outline, source = state['groups'], 'delivery record (single plan)'
        else:
            outline, source = groups(root, activation), str(activation)
        evidence.update((g['id'], g['verify']) for g in outline)
        revisions = []
        for record in directory.glob('history/revisions/*/record.md'):
            lines = read(root, record).decode().splitlines()
            if ('- Outcome: `applied`' in lines or
                    ('- Outcome: `approve`' in lines and '- Result: `applied`' in lines)):
                revisions.append(record.parent)
        # Generated revision IDs sort chronologically, including same-second counters.
        revisions.sort(key=lambda path: [int(x) if x.isdigit() else x for x in re.split(r'(\d+)', path.name)])
        for revision in revisions:
            require(all(safe(root, revision / name).is_file() for name in ('before.md', 'applied.md')),
                    f'verification ownership recovery requires applied revision evidence for {owner}')
            require(groups(root, revision / 'before.md') == outline,
                    f'verification ownership recovery has missing or ambiguous revision evidence for {owner}')
            outline, source = groups(root, revision / 'applied.md'), str(revision / 'applied.md')
            evidence.update((g['id'], g['verify']) for g in outline)
        contributions[owner] = {'groups': outline, 'source': source}
    retained = {(g['id'], command) for g in state['groups'] for command in g.get('checks', [g['verify']])}
    require(retained <= evidence, 'verification ownership recovery cannot account for retained checks; restore approved history')
    return contributions


def reconcile_verification(root, parent, state, plan=None, outline=None):
    contributions = verification_contributions(root, parent, state)
    if plan is not None:
        contributions[plan.name] = {'groups': outline, 'source': 'approved plan activation/revision'}
    state['verification_contributions'] = contributions
    effective = []
    for contribution in contributions.values():
        for group in contribution['groups']:
            existing = next((g for g in effective if g['id'] == group['id']), None)
            if existing is None:
                existing = dict(group, checks=[], titles=[])
                effective.append(existing)
            if group['title'] not in existing['titles']:
                existing['titles'].append(group['title'])
            existing['title'] = '; '.join(existing['titles'])
            if group.get('replace'):
                # An approved plan may explicitly supersede the checks earlier plans gave this group.
                existing['checks'] = [group['verify']]
            elif group['verify'] not in existing['checks']:
                existing['checks'].append(group['verify'])
    state['groups'] = effective


def integration_boundaries(state, outline):
    order = [g['id'] for g in state['groups']]
    selected = {source for group in outline for source in group['sources']}
    for round in state.get('rounds', []):
        record = round.get('base_integration')
        if not record or record.get('group') not in selected:
            continue
        boundary = record['group']
        position = order.index(boundary)
        before, after = set(order[:position]), set(order[position + 1:])
        passed = False
        for group in outline:
            if boundary in group['sources']:
                require(group['sources'] == [boundary], 'integration group is a fixed history boundary')
                passed = True
            else:
                require(set(group['sources']) <= (after if passed else before),
                        'grouping cannot move work across integration boundary')


def preparation_specification(root, parent, plan, state):
    decision = history_decision(root, state)
    if decision and state['rounds'][-1]['status'] == 'preparation-only':
        recovery = decision['inputs']['recovery']
        require(state['accepted']['tree'] == decision['inputs']['source']['tree'] and
                digest(current_contract(root, parent)) == decision['inputs']['contract'] and
                all(Path(path).is_file() and digest(Path(path).read_bytes()) == expected for path, expected in decision['inputs']['guidance'].items()),
                'history recovery snapshot, contract, or guidance changed')
        require([c for c in state['commits'] if c['plan'] in recovery['owners']] == recovery['commits'] and
                verification_contributions(root, parent, state) == recovery['contributions'], 'history recovery contributions changed')
    reconcile_verification(root, parent, state)
    for round in state.get('rounds', []):
        record = round.get('base_integration')
        if record and record.get('group'):
            require(all(c['plan'] == round['plan'] and c['task'] == record['task']
                        for c in state['commits'] if c['group'] == record['group']),
                    'integration group cannot contain other tasks')
    incremental = parent != plan and bool(tdd_tasks(root, plan / 'plan.md'))
    plans = []
    selected = state['groups']
    if incremental:
        round = state['rounds'][-1]
        plans = list(dict.fromkeys(round.get('carried', []) + ([] if round.get('preparation_only') else [plan.name])))
        selected, seen = [], set()
        for name in plans:
            require(name in state['verification_contributions'], f'verification ownership recovery is missing {name}')
            for group in state['verification_contributions'][name]['groups']:
                if group['id'] not in seen:
                    selected.append(dict(group, titles=[]))
                    seen.add(group['id'])
                combined = next(g for g in selected if g['id'] == group['id'])
                if group['title'] not in combined['titles']:
                    combined['titles'].append(group['title'])
                combined['title'] = '; '.join(combined['titles'])
    scope = plans or 'delivery'
    outline = [{'title': g['title'], 'sources': [g['id']]} for g in selected]
    grouping_scope = state.get('grouping_scope', 'delivery')
    grouping = state.get('grouping')
    if scope == 'delivery' and grouping_scope != scope:
        grouping, grouping_scope = state.get('delivery_grouping'), 'delivery'
    if (grouping and grouping_scope == scope and
            sorted(source for g in grouping for source in g['sources']) == sorted(g['id'] for g in selected)):
        outline = grouping
    integration_boundaries(state, outline)
    checks = {g['id']: g.get('checks', [g['verify']]) for g in state['groups'] if g['id'] in {g['id'] for g in selected}}
    return {'verification': 'committed-snapshot-v1', 'scope': scope, 'outline': outline, 'checks': checks, 'tree': (state.get('accepted') or {}).get('tree')}


def replan_contract(root, parent, state, plan, candidate):
    """Repin a contract taken from this plan; an unpinned contract already follows plan.md."""
    if not state.get('contract') or safe(root, parent / 'revision-session.json').exists():
        return  # revision_finish repins an interactive revision after checking its baseline.
    # A PR review's contract covers the whole delivery, so a correction's replan must not replace it.
    if re.search(r'^name: (.+)$', current_contract(root, parent).decode(), re.M)[1] == plan.name:
        revision_contract(root, parent, state, plan, parent / 'history' / ('delivery-revision-' + uuid.uuid4().hex),
                          read(root, candidate))


def activate_delivery(root, plan, candidate):
    design_freeze(root, plan, read(root, candidate).decode())
    parent, state = delivery_state(root, plan)
    if refresh_records(root, parent):
        refresh_target(root, parent, state)
    outline = groups(root, candidate)
    tdd_revision(root, plan / "plan.md", candidate)
    if parent != plan:
        completed = {c['task']: c['group'] for c in state['commits'] if c['plan'] == plan.name}
        proposed = {task: g['id'] for g in outline for task in g['tasks']}
        require(all(proposed.get(t) == group for t, group in completed.items()), 'completed correction grouping is immutable')
        reconcile_verification(root, parent, state, plan, outline)
        if safe(root, parent / 'revision-session.json').exists() and state['rounds'][-1]['status'] == 'planning':
            baseline = load(root, parent / 'revision-session.json')['baseline']
            prior = baseline['delivery']
            expected = (prior.get('accepted') or {}).get('head') or (prior['commits'][-1]['head'] if prior['commits'] else prior['start'])
            if prior['rounds'] and prior['rounds'][-1]['plan'] == baseline['plan'] and prior['rounds'][-1]['status'] == 'active':
                expected = prior.get('correction_head', expected)
            require(selected_source(root, plan)['head'] == expected, 'unexplained committed source changes; revision cannot authorize unrecorded commits')
            state['rounds'][-1]['revision'] = True
            state['correction_head'] = expected
            # A meeting approval stands in for the planning review, so it ties the merge the same way.
            record = state['rounds'][-1].get('base_integration')
            if record and record['phase'] == 'planning':
                require(delivery_base(root, parent) == record['base'], 'base advanced before integration approval; refresh compatibility')
                integration_evidence(root, record)
                integration_approve(record, outline)
        if state['rounds'][-1].get('revision'):
            state['rounds'][-1]['status'] = 'active'
        replan_contract(root, parent, state, plan, candidate)
        store_delivery(root, parent, state)
        return
    target(root, plan, state['base'])
    if state["stage"] == "planning":
        state.update(stage="implementation")
    else:
        # Completed task mappings stay pinned; new in-scope tasks may extend the outline.
        completed = {c['task'] for c in state['commits'] if c['plan'] == plan.name}
        old = {task: g['id'] for g in groups(root, plan / 'plan.md') for task in g['tasks']}
        new = {task: g['id'] for g in outline for task in g['tasks']}
        require(all(old[t] == new.get(t) for t in completed), "completed task grouping is immutable")
    reconcile_verification(root, parent, state, plan, outline)
    replan_contract(root, parent, state, plan, candidate)
    store_delivery(root, plan, state)




def mort_recovery(root, plan):
    parent, state = delivery_state(root, plan)
    if state['stage'] == 'no-changes':
        return False
    rounds = state.get('rounds', [])
    unfinished = [item for item in rounds if item['status'] not in ('completed', 'noop', 'superseded')]
    if parent != plan:
        return any(item['plan'] == plan.name for item in unfinished)
    return bool(unfinished or state.get('pending') or state.get('preparation') or
                state['stage'] in ('draft-preparation', 'colleague-preparation', 'corrections'))


STATUS_ACTIONS = {'planning': 'approve the plan with Maurice', 'implementation': 'run mort', 'draft-preparation': 'rerun mort',
                  'author-review': 'review the draft; pr --fix or pr --handoff', 'corrections': 'pr --fix to resume',
                  'colleague-preparation': 'pr --handoff to resume', 'colleague-review': 'colleague review; pr --fix; manual merge',
                  'no-changes': 'No changes to publish.'}
PR_STATES = {'OPEN': 'open', 'MERGED': 'merged', 'CLOSED': 'closed'}
ALREADY_BLOCKED = 'The first unfinished task is already blocked.'
LOCK_HOLDERS = {'mort': 'mort', 'pr --fix': 'pr-fix', 'pr --handoff': 'pr-handoff'}


def tdd_summary(retained):
    tasks, budgets = retained.get('tasks', {}), retained.get('budgets', {})
    if not tasks and not budgets:
        return 'none'
    kinds = [record.get('kind') for record in tasks.values()]
    counts = ', '.join(f'{kinds.count(kind)} {label}' for kind, label in
                       (('tests', 'test'), ('implementation', 'implementation'), ('correction', 'correction'),
                        ('combined', 'combined'), ('exception', 'exception'))
                       if kind in kinds)
    text = f"{len(tasks)} task{'' if len(tasks) == 1 else 's'}" + (f' ({counts})' if counts else '')
    limits = retained.get('limits', {})
    used = [f"{owner} {count}" + (f"/{limits[owner]}" if owner in limits else '')
            for owner, count in sorted(budgets.items()) if count]
    if used:
        text += '; retries used ' + ', '.join(used)
    if retained.get('inflight'):
        text += f"; in flight: {retained['inflight'].get('owner')} {retained['inflight'].get('role')}"
    return text


def status_events(root, name):
    path = plan_events.log_path(root, name)
    return [value for _, value in plan_events.events(path.read_bytes())] if path.exists() else []


def pid_alive(pid):
    try:
        os.kill(pid, 0)
    except (ProcessLookupError, OverflowError):
        return False
    except PermissionError:
        pass  # Alive, owned by another user.
    return True


def status_lock(root, names):
    """The first existing plan lock among names: (directory, pid)."""
    for name in dict.fromkeys(names):
        directory = safe(root, f'.lemurs/.locks/plans/{name}')
        pid_file = directory / 'pid'
        if pid_file.is_file() and not pid_file.is_symlink():
            text = pid_file.read_text(errors='replace').strip()
            if text.isdigit() and int(text) > 0:
                return directory, int(text)
    return None, None


def status_run_and_locks(root, names, log):
    directory, pid = status_lock(root, names)
    alive = bool(pid) and pid_alive(pid)
    started = next((e for e in reversed(log) if e.get('type') == 'run_started'), None)
    run = None
    if log or pid:
        run = {'pid': pid, 'alive': alive, 'started_at': started.get('at') if started else None,
               'last_event_at': log[-1].get('at') if log else None, 'last_event_seq': log[-1]['seq'] if log else None}
    holder = 'none'
    if alive:
        session = directory / 'planning-session.json'
        owned = next((e for e in reversed(log) if e.get('type') == 'run_started' and
                      (e.get('data') or {}).get('pid') == pid), None)
        try:
            planning = session.is_file() and json.loads(session.read_text()).get('pid') == pid
        except (OSError, ValueError, AttributeError):
            planning = False
        if planning:
            holder = 'maurice-meeting'
        elif owned:
            holder = LOCK_HOLDERS.get(owned['data'].get('command'), 'other')
        else:
            holder = 'other'
    return run, {'holder': holder, 'pid': pid if alive else None}


def status_blocker(state, plan, task, tasks, log):
    escalations = [e for e in log if e.get('type') == 'escalation' and isinstance(e.get('data'), dict)]
    if task and task['state'] == 'blocked':
        owned = [e for e in escalations if e.get('plan') == plan.name and e['data'].get('task') == task['id']]
        preferred = [e for e in owned if not str(e['data'].get('decision', '')).startswith(ALREADY_BLOCKED)] or owned
        if preferred:
            return {'kind': 'escalation', 'task': task['id'], 'decision': preferred[-1]['data'].get('decision')}
        return {'kind': 'blocked', 'task': task['id'], 'decision': state.get('blocker') or 'task blocked'}
    # A goal-level escalation is current while the latest run ended escalated, or has not ended yet.
    latest = max((e['seq'] for e in log if e.get('type') == 'run_started'), default=0)
    current = [e for e in log if e['seq'] > latest]
    ended = next((e for e in reversed(current) if e.get('type') == 'run_ended'), None)
    unfinished = {task_id for task_id, task_state, _ in tasks if task_state != 'blocked'}
    if ended is None or (ended.get('data') or {}).get('outcome') == 'escalated':
        found = [e for e in current if e.get('type') == 'escalation' and isinstance(e.get('data'), dict) and
                 e['data'].get('task') not in unfinished]
        if found:
            return {'kind': 'escalation', 'task': found[-1]['data'].get('task'), 'decision': found[-1]['data'].get('decision')}
    if state.get('blocker'):
        return {'kind': 'environment' if state.get('blocker_phase') == 'environment' else 'delivery',
                'task': None, 'decision': state['blocker']}
    if state.get('pending'):
        return {'kind': 'pending-operation', 'task': None, 'decision': f"interrupted {state['pending'].get('operation')} operation"}
    return None


def checks_class(detail, failed):
    if failed:
        return 'failing' if detail.startswith('CI failed:') else 'unknown'
    return {'pending': 'pending', 'passed': 'passing'}.get(detail, 'unknown')


def frontmatter_field(text, key):
    found = re.search(r'\A---\n(?:(?!---\n).*\n)*?' + key + r':[ \t]*(\S+)[ \t]*\n', text)
    return found[1] if found else None


def status_record(root, plan, interface=None):
    """One read-only status record; prose status and pr --json both render it."""
    require((plan / 'plan.md').is_file(), f'plan not found: {plan.name}')
    record = {'interface': int(interface) if interface else None, 'plan': plan.name, 'active_plan': plan.name}
    if not safe(root, plan / 'delivery-link.json').exists() and not safe(root, plan / 'delivery.json').exists():
        text = read(root, plan / 'plan.md').decode()
        tasks = re.findall(r'^### (T\d{3}) \[(pending|review|done|blocked)\] (.+)$', text, re.M)
        log = status_events(root, plan.name)
        run, locks = status_run_and_locks(root, [plan.name], log)
        record.update(status=frontmatter_field(text, 'status'), stage='planning', task=None, target=None, pr=None,
                      compatibility=None, guidance={'instructions_changed': False, 'revalidation': None},
                      tdd=tdd_state(root, plan), recorded_blocker=None, pending=None, blocker=None, failure=None,
                      pr_review=None, preparation_only=False, obsolete_corrections=[],
                      next_action={'token': 'planning', 'text': STATUS_ACTIONS['planning']}, run=run, locks=locks)
        return status_fields(root, record)
    parent, state = delivery_state(root, plan)
    plan = parent
    role = 'colleague' if 'colleague' in state['prs'] else 'draft'
    pr = None
    if role in state['prs']:
        failed, known, merged_at = False, 'unknown', None
        try:
            # A recorded merge is final; otherwise this is the one GitHub read plain status makes.
            remote = {'state': 'MERGED', 'mergedAt': state['merged']['at']} if state.get('merged') else pr_view(root, state, role)
            known, merged_at = PR_STATES[remote['state']], remote.get('mergedAt') or None
            detail = (check_ci(root, state, role, remote) if known == 'open' else
                      f"not verified: PR {'merged' if known == 'merged' else 'closed without merging'}")
        except (Invalid, OSError, ValueError, KeyError, TypeError) as error:
            detail, failed = str(error), True
        value = state['prs'][role]
        pr = {'role': role, 'url': value.get('url'), 'number': value.get('number'), 'draft': role == 'draft',
              'state': known, 'merged_at': merged_at, 'checks': checks_class(detail, failed), 'checks_detail': detail}
    # A merge ends delivery: nothing more can reach the PR, so no task or blocker of an unfinished correction is current.
    merged = bool(pr) and pr['state'] == 'merged'
    unfinished = [r['plan'] for r in state['rounds'] if r['status'] not in ('completed', 'noop', 'superseded')]
    if not merged and state['rounds'] and state['rounds'][-1]['status'] not in ('completed', 'noop', 'superseded'):
        child = safe(root, f".lemurs/plans/{state['rounds'][-1]['plan']}")
        if (child / 'plan.md').exists():
            plan = child
    text = read(root, plan / 'plan.md').decode()
    tasks = re.findall(r'^### (T\d{3}) \[(pending|review|done|blocked)\] (.+)$', text, re.M)
    preparation_only = bool(state['rounds'] and state['rounds'][-1].get('preparation_only'))
    active = None if preparation_only or merged else next((i for i, t in enumerate(tasks) if t[1] in ('pending', 'review', 'blocked')), None)
    log = status_events(root, parent.name)
    task = None
    if active is not None:
        task_id, task_state, title = tasks[active]
        attempt = next((e['data'] for e in reversed(log) if e.get('type') == 'attempt_started' and e.get('plan') == plan.name and
                        isinstance(e.get('data'), dict) and e['data'].get('task') == task_id), {})
        task = {'id': task_id, 'title': title, 'state': task_state, 'index': active + 1, 'total': len(tasks),
                'attempt': attempt.get('attempt'), 'max_attempts': attempt.get('max_attempts')}
    compatibility = None
    if state.get('compatibility'):
        value = state['compatibility']
        result = value.get('planning_result') or {}
        compatibility = {'status': value['status'], 'base': value['inputs']['base'],
                         'escalation': result.get('details') if result.get('outcome') == 'escalate' and value['status'] == 'selection' else None}
    failure = (state.get('compatibility') or {}).get('failure') or (state.get('preparation') or {}).get('failure')
    setup_record = safe(root, plan / 'worktree-setup.json')
    if not failure and setup_record.exists():
        setup_result = load(root, setup_record)
        if setup_result.get('error'):
            failure = setup_result
    if failure:
        failure = {'phase': failure.get('phase', 'verification'), 'command': failure['command'],
                   'exit_status': failure['exit_status'], 'evidence': failure['evidence'], 'recovery': f'lemurs mort {plan.name}'}
    run, locks = status_run_and_locks(root, [parent.name, plan.name], log)
    record.update(
        active_plan=plan.name, status=frontmatter_field(read(root, parent / 'plan.md').decode(), 'status'),
        stage='merged' if merged else state['stage'], task=task, obsolete_corrections=unfinished if merged else [],
        target={'repository': state['repository'], 'base': state['base'], 'start': state['start']}, pr=pr, compatibility=compatibility,
        guidance={'instructions_changed': bool(state.get('accepted')) and
                  digest(read(root, '.lemurs/instructions.md')) != state['accepted']['guidance']['instructions.md'],
                  'revalidation': (state.get('guidance_revalidation') or {}).get('status')},
        tdd=tdd_state(root, plan), recorded_blocker=state.get('blocker') or None, pending=state.get('pending') or None,
        blocker=None if merged else status_blocker(state, plan, task, tasks, log), failure=failure,
        pr_review={'status': state['pr_review']['status'], 'directory': state['pr_review']['directory']} if state.get('pr_review') else None,
        preparation_only=preparation_only, next_action=status_next(root, parent, state, merged), run=run, locks=locks)
    return status_fields(root, record)


STATUS_FIELDS = ('interface', 'plan', 'active_plan', 'status', 'stage', 'task', 'blocker', 'next_action', 'pr', 'run', 'locks',
                 'open_requests', 'target', 'compatibility', 'guidance', 'failure', 'pr_review', 'preparation_only',
                 'recorded_blocker', 'pending', 'tdd', 'obsolete_corrections')


def status_fields(root, record):
    try:
        record['open_requests'] = len(requests(root))
    except (Invalid, OSError, ValueError, KeyError):
        record['open_requests'] = None
    return {key: record[key] for key in STATUS_FIELDS}


def status_next(root, parent, state, merged=False):
    if merged:
        if state.get('merged'):
            return {'token': 'merged', 'text': f'merged; new work: lemurs maurice {parent.name} --follow-up'}
        return {'token': 'record-merge', 'text': f'lemurs pr {parent.name} --merged'}
    if safe(root, parent / 'revision-session.json').exists():
        if (state.get('pr_review') or {}).get('action') == 'history' and state['pr_review']['status'] == 'approved':
            return {'token': 'approved-history-recovery', 'text': f'approved history recovery; lemurs pr {parent.name} --fix'}
        return {'token': 'revision-paused', 'text': f'revision paused; lemurs maurice {parent.name}'}
    if state['stage'] == 'corrections':
        round = state['rounds'][-1]
        if state.get('blocker_phase') == 'environment':
            return {'token': 'environment-blocker', 'text': 'repair the recorded integrity/environment blocker, then resume --fix'}
        if round.get('base_integration') or (round.get('internal') and state.get('compatibility') and
                any(e['body'].startswith('# Julien base-failure review\n') for e in round['feedback'])):
            return {'token': 'base-integration', 'text': f'resumable base integration; lemurs pr {parent.name} --fix'}
        if round['status'] == 'planning' and state.get('blocker'):
            return {'token': 'pending-planning-decision', 'text': f'pending planning decision; lemurs pr {parent.name} --review'}
        return {'token': 'corrections-fix', 'text': f'lemurs pr {parent.name} --fix'}
    return {'token': state['stage'], 'text': STATUS_ACTIONS[state['stage']]}


def delivery_status(root, plan):
    record = status_record(root, plan)
    task = record['task']
    if record['preparation_only']:
        print('Correction: preparation only; unused draft tasks retained')
    print(f"Stage: {record['stage']}\nTask: {task['id'] + ' ' + task['title'] if task else 'none'}")
    target = record['target']
    print(f"Target: {target['repository']} {target['base']} at {target['start']}")
    pr = record['pr']
    print(f"PR: {pr['url'] if pr and pr['url'] is not None else 'not created'}")
    if pr and pr['state'] in ('merged', 'closed'):
        print('PR state: ' + (f"merged {pr['merged_at']}" if pr['state'] == 'merged' else 'closed without merging'))
    print(f"Checks: {pr['checks_detail'] if pr else 'not verified'}")
    for name in record['obsolete_corrections']:
        print(f'Obsolete correction: {name} (the delivery merged first)')
    if record['compatibility']:
        print(f"Base compatibility: {record['compatibility']['status']} at {record['compatibility']['base']}")
        # The retained escalation report needs a fresh base (a fetch), so only prose shows it.
        parent, state = delivery_state(root, safe(root, f".lemurs/plans/{record['plan']}"))
        print(compatibility_escalation_context(root, parent, state), end='')
    if record['guidance']['instructions_changed']:
        print('Guidance: .lemurs/instructions.md changed; revalidation required on the next delivery action')
    print('Reviewed TDD: ' + tdd_summary(record['tdd']))
    print(f"Blocker: {record['recorded_blocker'] or record['pending'] or ('task blocked' if task and task['state'] == 'blocked' else 'none recorded')}")
    failure = record['failure']
    if failure:
        print(f"Failed phase: {failure['phase']}\nCommand: {failure['command']}\nExit status: {failure['exit_status']}\nEvidence: {failure['evidence']}")
        if failure['phase'] == 'setup':
            print('Repair worktree_setup for fresh worktrees; repairing only a retained directory does not fix retries.')
        print(f"Recovery: {failure['recovery']}")
    if record['guidance']['revalidation'] == 'awaiting-decision':
        print(f"Guidance: awaiting-decision; lemurs pr {record['plan']} --review")
    if record['pr_review']:
        print(f"PR review: {record['pr_review']['status']}; evidence: {record['pr_review']['directory']}")
    print(f"Next: {record['next_action']['text']}")


def meeting_result(root, plan, path, candidate):
    """Maurice's meeting result file, normalized (docs/planning.md). An unusable file leaves result empty."""
    value = {}
    try:
        value = json.loads(read(root, path))
        require(isinstance(value, dict) and value.get('result') in ('approved', 'approval', 'question', 'nothing'),
                'invalid meeting result')
        require(value['result'] != 'approved' or isinstance(value.get('approval'), str) and value['approval'].strip(),
                'an approved meeting result quotes the approval')
    except (Invalid, OSError, ValueError):
        value = {}
    section = re.search(r'^## Open Questions[ \t]*\n(.*?)(?=^## |\Z)', Path(candidate).read_text(errors='replace'), re.M | re.S)
    # Top-level list items only; nested bullets are details of the question above.
    questions = re.findall(r'^(?:[-*+]|\d+[.)])[ \t]+(.+?)[ \t]*$', section.group(1), re.M) if section else []
    result = value.get('result', '')
    if questions and result != 'approved':
        result = 'question'
    if not questions and isinstance(value.get('questions'), list):
        questions = [q.strip() for q in value['questions'] if isinstance(q, str) and q.strip()]
    # A question result names its questions; anything else is no result.
    return {'result': result if result != 'question' or questions else '', 'questions': questions,
            'approval': value.get('approval', '') if result == 'approved' else ''}


def scopes(delegation):
    """The approval_delegation setting as a list of scopes; none is empty."""
    return [] if delegation in ('', 'none') else delegation.split(',')


def message_record(plan, interface, outcome, reason, next_command, adopted='', meeting='', message='', waiting='',
                   authority='', delegation=''):
    """maurice --message --json: one outcome object (docs/schemas/meeting.schema.json)."""
    claims = plan / 'request-claims.json'
    requests = [{'id': item, 'state': 'adopted'} for item in adopted.split()]
    requests += [{'id': item, 'state': 'claimed'} for item in (json.loads(claims.read_text()) if claims.is_file() else [])]
    questions = []
    if outcome == 'questions_remain':
        questions = json.loads(meeting)['questions'] if waiting == 'question' else [f'Approve the complete plan: {plan.name}']
    return {'interface': int(interface), 'plan': plan.name, 'outcome': outcome, 'questions': questions,
            'reason': reason or None, 'next_command': next_command or None, 'requests': requests,
            'message': message.strip() or None, 'waiting_for': waiting if outcome == 'questions_remain' else 'nothing',
            'authority': authority or None if outcome == 'approved' else None, 'delegation': scopes(delegation)}


def correction_withdraw(root, plan, operation, interface=None, authority='', delegation='', reason=''):
    """pr PLAN --withdraw: retire the correction that is still being planned (docs/delivery.md)."""
    parent, state = delivery_state(root, plan)
    session = safe(root, parent / 'revision-session.json')
    pending = load(root, session) if session.exists() else None
    # A revision meeting of this correction is abandoned with it; judge the state it started from.
    effective = pending['baseline']['delivery'] if pending else state
    round = effective['rounds'][-1] if effective['rounds'] else {}
    require(effective['stage'] == 'corrections' and round.get('status') in ('planning', 'active'),
            'no correction is being planned; nothing to withdraw')
    if round['status'] == 'active':
        # An activated correction that committed nothing leaves no source to keep (a blocked first task).
        require(not any(c['plan'] == round['plan'] for c in effective['commits']),
                f"the correction has committed work; revise it with lemurs maurice {round['plan']}")
        selected_source(root, parent)  # refuses unrecorded commits on the delivery branch
    require(not pending or pending['plan'] == round['plan'],
            f'a delivery revision is pending; finish it with lemurs maurice {parent.name}')
    require(not any(round.get(key) for key in ('internal', 'carried', 'guidance', 'base_integration')),
            f'this correction answers a Lemurs finding, not a review; decide it with lemurs pr {parent.name} --review')
    if operation == 'check':
        return round['plan']
    require(operation == 'apply', 'unknown withdrawal operation')
    record = {'interface': int(interface), 'plan': parent.name, 'outcome': 'withdrawn', 'correction': round['plan'],
              'authority': authority or None, 'delegation': scopes(delegation), 'reason': reason, 'next_command': None}
    if not authority:
        record['outcome'] = 'needs_authority'
        return json.dumps(record, ensure_ascii=False)
    if pending:
        revision_finish(root, safe(root, f".lemurs/plans/{round['plan']}"), 'abandon')
        parent, state = delivery_state(root, plan)
        round = state['rounds'][-1]
    round.update(status='superseded', withdrawn={'at': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
                                                 'authority': authority, 'reason': reason})
    state['pending'] = None
    state.pop('blocker', None)
    state['stage'] = {'work': 'draft-preparation', 'draft': 'author-review', 'colleague': 'colleague-review'}[round['role']]
    store_delivery(root, parent, state)
    # Comments the correction answered are open again; without any, the draft can be handed off.
    if round['feedback']:
        record['next_command'] = f'lemurs pr {parent.name} --review'
    elif state['stage'] == 'author-review':
        record['next_command'] = f'lemurs pr {parent.name} --handoff'
    elif state['stage'] == 'draft-preparation':
        record['next_command'] = f'lemurs mort {parent.name}'
    return json.dumps(record, ensure_ascii=False)


def plans_json(root, interface, rows):
    """list-plans --json: rows are NAME<TAB>STATUS lines in prose order."""
    plans = []
    for line in rows.splitlines():
        name, _, status = line.partition('\t')
        if not name:
            continue
        require(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', name), 'invalid plan name')
        directory = safe(root, f'.lemurs/plans/{name}')
        stage = None
        try:
            source = directory
            link = safe(root, directory / 'delivery-link.json')
            if link.exists():
                source = safe(root, f".lemurs/plans/{json.loads(link.read_text())['parent']}")
            path = safe(root, source / 'delivery.json')
            state = json.loads(path.read_text()) if path.exists() else {'stage': 'planning' if status != 'unsupported' else None}
            stage = state['stage']
            # The listing never asks GitHub: merged is the merge that pr PLAN --merged recorded.
            if state.get('merged'):
                stage = 'merged'
        except (Invalid, OSError, ValueError, KeyError, TypeError):
            stage = None
        text = (directory / 'plan.md').read_text(errors='replace')
        updated = frontmatter_field(text, 'updated')
        if not updated:
            try:
                log = status_events(root, name)
            except (Invalid, OSError, ValueError):
                log = []
            updated = log[-1].get('at') if log else datetime.fromtimestamp(
                (directory / 'plan.md').stat().st_mtime, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        plans.append({'plan': name, 'status': status, 'updated_at': updated, 'stage': stage})
    return {'interface': int(interface), 'plans': plans}


def gh(root, state, *args):
    return run(root, "gh", *args, "--repo", state["repository"])


def gh_json(root, state, *args):
    return json.loads(gh(root, state, *args))


def check_control_files(root, head='HEAD'):
    require(not git(root, 'ls-files', '--', '.lemurs') and
            not git(root, 'ls-tree', head, '--', '.lemurs'),
            'tracked or staged .lemurs control files block delivery')


def ensure_control_exclude(root):
    exclude = Path(git(root, 'rev-parse', '--path-format=absolute', '--git-path', 'info/exclude'))
    exclude.parent.mkdir(parents=True, exist_ok=True)
    with exclude.open('a+b') as stream:
        stream.seek(0)
        rules = stream.read()
        if b'/.lemurs/' not in rules.splitlines():
            stream.write((b'\n' if rules and not rules.endswith(b'\n') else b'') + b'/.lemurs/\n')


def verify_control_exclude(root):
    check_control_files(root)
    require(subprocess.run(['git', 'check-ignore', '-q', '--', '.lemurs/'], cwd=root).returncode == 0,
            'delivery branch must ignore the root .lemurs directory')


def recover_control_checkpoint(root, parent, state, expected):
    working = state.get('working', {})
    old = working.get('source')
    if not old or not old.get('tree'):
        return
    if subprocess.run(['git', 'cat-file', '-e', old['tree']], cwd=root, capture_output=True).returncode:
        restore_source_trees(root, old)
    if not git(root, 'ls-tree', old['tree'], '--', '.lemurs'):
        return
    restore_source_trees(root, old)
    entries = source_content(root, old['tree'])
    require(digest(canonical(entries).encode()) == old['content'] == working['content'],
            'legacy checkpoint content digest mismatch')
    require(old['head'] == working['head'] == expected and not old.get('merge_head') and
            old['execution'] == parent.name, 'legacy checkpoint identity mismatch')
    check_protected_refs(working['refs'], git(root, 'show-ref'), state)
    application = [entry for entry in entries if not entry[0].startswith('.lemurs/')]
    require(len(application) < len(entries), 'legacy checkpoint has invalid control directory')
    corrected = capture_source(root, parent)
    require(corrected['content'] == digest(canonical(application).encode()) and
            not corrected.get('merge_head') and
            all(old[key] == corrected[key] for key in ('branch', 'head', 'index', 'index_tree')) and
            tdd_read(root, old['index_stages'], limit=None) == tdd_read(root, corrected['index_stages'], limit=None),
            'legacy checkpoint application files or Git state changed')
    original = canonical(working).encode()
    atomic(root, parent / 'history' / ('legacy-checkpoint-' + digest(original) + '.json'), original, immutable=True)
    working.update(source=corrected, content=corrected['content'])
    store_delivery(root, parent, state)


def select_branch(root, plan):
    _, state = delivery_state(root, plan)
    if not state.get('started'):
        return
    branch = state['branches'][state.get('active_role', 'work')]
    ensure_control_exclude(root)
    if git(root, 'branch', '--show-current') == branch:
        return
    try:
        git(root, 'show-ref', '--verify', f'refs/heads/{branch}')
        check_control_files(root, branch)
        require(not git(root, 'status', '--porcelain', '--untracked-files=all'),
                'switching requires a clean index and working tree, including untracked files')
        git(root, 'switch', '--no-guess', '--no-overwrite-ignore', branch)
    except Invalid as error:
        raise Invalid(f'cannot select delivery branch {branch}: {error}') from error
    print(f'Switched to delivery branch {branch}')


def start_delivery(root, plan):
    design_bundle(root, plan, read(root, plan / "plan.md").decode())
    current_contract(root, plan)
    parent, state = delivery_open(root, plan)
    require((state.get('pending') or {}).get('operation') != 'revision-inputs',
            'interrupted revision input application; reopen Maurice for fresh approval and inspect retained revision evidence')
    role = state.get('active_role', 'work')
    branch = state['branches'][role]
    current = git(root, 'branch', '--show-current')
    ensure_control_exclude(root)
    if not state.get('started'):
        check_control_files(root, state['start'])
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
        verify_control_exclude(root)
        state.update(started=True, pending=None)
        store_delivery(root, parent, state)
    else:
        require(current == branch, f'delivery expects active branch {branch}; inspect checkout before resuming')
        verify_control_exclude(root)
        expected = state.get('correction_head', state['accepted']['head']) if parent != plan else (state['commits'][-1]['head'] if state['commits'] else state['start'])
        recover_control_checkpoint(root, parent, state, expected)
        record = integration_record(state, plan)
        if record and record['phase'] in ('merging', 'resolving', 'committing'):
            integration_begin(root, plan, record['task'])
            _, state = delivery_state(root, plan)
        inflight = {}
        if safe(root, plan / 'tdd.json').exists():
            inflight = tdd_state(root, plan).get('inflight', {})
        if inflight.get('role') == 'mort':
            work_checkpoint(root, plan, 'finish')
            _, state = delivery_state(root, plan)
        state = apply_revision_inputs(root, parent, state)
        retained = state.get('working', {})
        head = git(root, 'rev-parse', 'HEAD')
        if head != expected:
            require(retained.get('head') == expected and retained.get('content') == digest(canonical(source_content(root)).encode()) and git(root, 'rev-parse', 'HEAD^') == expected, 'unexplained committed source changes block execution')
        if retained.get('source', {}).get('merge_head') and head == retained['head']:
            require(revision_source(root) == {k: retained['source'][k] for k in revision_source(root)} and
                    run(root, 'git', 'ls-files', '--stage', '-z') == tdd_read(root, retained['source']['index_stages'], limit=None),
                    'retained merge checkpoint changed')
        if git(root, 'status', '--porcelain'):
            require(retained.get('head') == git(root, 'rev-parse', 'HEAD') and retained.get('content') == digest(canonical(source_content(root)).encode()), 'unexplained source changes block execution; for newly supplied prerequisite files reopen Maurice and explicitly approve revision inputs; preserve other changes for inspection')
    return state


def revision_inputs(root, plan, revision=None, *, applied=False):
    """Validate selected additions against the unchanged format-1 checkpoint."""
    candidate = load(root, plan / 'revision-inputs.json')
    identity = candidate.get('revision')
    require(isinstance(identity, str) and re.fullmatch(r'[A-Za-z0-9_-]+', identity), 'invalid revision input identity')
    require(revision is None or identity == revision, 'stale revision inputs; obtain fresh meeting approval')
    history = plan / 'history/revisions' / identity
    record = read(root, history / 'record.md').decode()
    require('- Source: `interactive-maurice`' in record and
            (('- Outcome: `applied`' in record) if applied else '- Finished:' not in record),
            'revision inputs require the current interactive meeting')
    parent, state = delivery_state(root, plan)
    require(parent == plan and state['stage'] == 'implementation' and state.get('started'),
            'revision inputs require a started implementation delivery')
    require(re.search(r'^lemurs: 5$', read(root, plan / 'plan.md').decode(), re.M), 'revision inputs require schema 5')
    expected = state['commits'][-1]['head'] if state['commits'] else state['start']
    source = selected_source(root, plan)
    require(source['head'] == expected, 'revision inputs require the recorded checkpoint HEAD')
    pending = state.get('pending')
    require(not pending or pending.get('operation') == 'revision-inputs', 'delivery operation is pending')
    entries = candidate.get('files')
    require(isinstance(entries, list) and entries, 'revision inputs require explicitly selected files')
    untracked = {os.fsdecode(p) for p in run(root, 'git', 'ls-files', '-z', '--others', '--exclude-standard').split(b'\0') if p}
    selected = set()
    for entry in entries:
        require(isinstance(entry, dict), 'invalid revision input entry')
        path = entry.get('path')
        require(isinstance(path, str) and path and not Path(path).is_absolute() and
                str(Path(path)) == path and path not in selected, 'duplicate or unsafe revision input path')
        file = safe(root, path)
        require(file.is_file() and path in untracked and not path.startswith(('.git/', '.lemurs/')),
                'revision inputs must be new non-ignored untracked regular files')
        require(('executable' if file.stat().st_mode & 0o111 else 'file') == entry.get('mode') and
                digest(file.read_bytes()) == entry.get('sha256'), 'revision input contents or mode changed')
        require(all(not git(root, 'ls-tree', tree, '--', path) for tree in
                    {source['head'], source['tree'], source.get('index_tree', source['head'])}),
                'revision input conflicts with selected delivery source')
        selected.add(path)
    return {'format': FORMAT, 'revision': identity, 'files': entries, 'head': expected,
            'source': source}


def revision_inputs_prepare(root, plan, revision):
    evidence = revision_inputs(root, plan, revision)
    parent, state = delivery_state(root, plan)
    # shortcut: one queued input approval; use a journal if multiple approvals before execution are needed.
    require(not state.get('approved_inputs'), 'previous approved inputs await Mort; resume execution before approving more additions')
    history = plan / 'history/revisions' / revision
    atomic(root, history / 'inputs.json', (canonical(evidence) + '\n').encode(), immutable=True)
    for entry in evidence['files']:
        atomic(root, history / 'inputs' / entry['path'], read(root, entry['path'], limit=None), immutable=True, limit=None)
    state['pending'] = {'operation': 'revision-inputs', 'revision': revision}
    store_delivery(root, parent, state)


def revision_inputs_finish(root, plan, revision):
    history = plan / 'history/revisions' / revision
    frozen = load(root, history / 'inputs.json')
    # The archive is complete before checkpoint publication. Never replay an old approval.
    require(read(root, history / 'applied.md') == read(root, plan / 'plan.md'), 'applied revision changed')
    require('- Outcome: `applied`' in read(root, history / 'record.md').decode(), 'revision was not archived as applied')
    parent, state = delivery_state(root, plan)
    require(state.get('pending') == {'operation': 'revision-inputs', 'revision': revision}, 'revision input application is not pending')
    require(revision_inputs(root, plan, revision, applied=True) == frozen,
            'source changed during revision application; fresh approval required')
    approval_invalidate(root, plan)
    state['approved_inputs'] = {'history': str(history), 'evidence': frozen}
    state['pending'] = None
    store_delivery(root, parent, state)


def apply_revision_inputs(root, parent, state):
    approved = state.get('approved_inputs')
    if not approved:
        return state
    evidence = approved['evidence']
    require(git(root, 'rev-parse', 'HEAD') == evidence['head'], 'approved input checkpoint changed')
    selected = {entry['path'] for entry in evidence['files']}
    contents = [entry for entry in source_content(root) if entry[0] not in selected]
    require(digest(canonical(contents).encode()) == state['working']['content'],
            'unexplained source changes beyond approved revision inputs')
    retained = []
    for entry in evidence['files']:
        destination = safe(root, entry['path'])
        require(all(not ancestor.exists() or ancestor.is_dir() for ancestor in destination.parents if ancestor.is_relative_to(root)),
                'conflicting approved input parent: ' + entry['path'])
        data = read(root, Path(approved['history']) / 'inputs' / entry['path'], limit=None)
        require(digest(data) == entry['sha256'], 'approved input evidence changed')
        require(not git(root, 'ls-files', '--', entry['path']), 'approved input destination is tracked')
        require(not destination.exists() or (destination.is_file() and destination.read_bytes() == data and
                bool(destination.stat().st_mode & 0o111) == (entry['mode'] == 'executable')),
                'conflicting approved input destination: ' + entry['path'])
        retained.append((destination, data, entry['mode']))
    for destination, data, mode in retained:
        if not destination.exists():
            atomic(root, destination, data, immutable=True, limit=None)
            destination.chmod(0o755 if mode == 'executable' else 0o644)
    state['working']['head'] = git(root, 'rev-parse', 'HEAD')
    state['working']['refs'] = git(root, 'show-ref')
    state['working']['source'] = capture_source(root, parent)
    state['working']['content'] = state['working']['source']['content']
    state.pop('approved_inputs')
    store_delivery(root, parent, state)
    return state


def protected_refs(refs):
    return {ref: head for head, ref in (line.split() for line in refs.splitlines())
            if not ref.startswith('refs/remotes/')}


def check_protected_refs(before, after, state):
    before, after = protected_refs(before), protected_refs(after)
    branches = {'refs/heads/' + branch for branch in state['branches'].values()}
    branches.add('refs/heads/' + state.get('base', ''))
    changed = sorted(ref for ref in before.keys() | after.keys()
                     if before.get(ref) != after.get(ref)
                     and (not ref.startswith('refs/heads/') or ref in branches)
                     and not (ref.startswith('refs/tags/') and ref not in before))
    require(not changed, 'checkpoint protected refs changed: ' + ', '.join(changed))


def integration_record(state, plan):
    return next((r['base_integration'] for r in state.get('rounds', [])
                 if r['plan'] == plan.name and r.get('base_integration')), None)


def integration_identity(record):
    return {k: record[k] for k in ('feature', 'base', 'branch', 'evidence', 'task', 'group')}


def integration_evidence(root, record):
    evidence = record['evidence']
    require(record['feature'] == evidence['inputs']['feature'] and record['base'] == evidence['inputs']['base'],
            'base integration evidence contradicts approved parents')
    require(digest(read(root, evidence['path'])) == evidence['hash'], 'base integration failure evidence changed')
    require(report_fields(root, evidence['path'])[0] == 'replan' and
            read(root, evidence['path']).decode().startswith('# Julien base-failure review\n'),
            'base integration requires reviewed compatibility failure')


def reviewed_integration(root, round):
    review = round.get('pr_review') or {}
    if review.get('action') != 'proposed':
        return False
    directory = Path(review['directory'])
    for name in ('result.json', 'revision.md'):
        path = directory / name
        require(digest(read(root, path)) == review['files'].get(str(path)), 'retained PR review evidence changed')
    result = json.loads(read(root, directory / 'result.json'))
    if 'base_integration' in result:
        return result['base_integration'] is True
    # Earlier approved proposals named the controller flow in the task text.
    return 'base-integration flow' in read(root, directory / 'revision.md').decode().lower()


def integration_recover(root, plan):
    parent, state = delivery_state(root, plan)
    if not state.get('rounds'):
        return ''
    round = state['rounds'][-1]
    if round['status'] != 'planning':
        return ''
    record = round.get('base_integration')
    if record:
        integration_evidence(root, record)
        require(record['feature'] == state['accepted']['head'], 'base integration source changed')
        return 'refresh' if delivery_base(root, parent) != record['base'] else 'ready'
    compatibility = state.get('compatibility')
    if (round.get('base_refreshed') and round['base_refreshed'] == (compatibility or {}).get('inputs') and
            round['base_refreshed'] == compatibility_inputs(root, parent, state, delivery_base(root, parent))):
        return ''
    # Earlier entries may belong to carried, already integrated corrections.
    entries = [e for e in round['feedback'][-1:] if round.get('internal') and e.get('path') and
               e['body'].startswith('# Julien base-failure review\n')]
    if compatibility:
        matched = [e for e in entries if e.get('compatibility') == compatibility['inputs']]
        retained = [e for e in entries if 'compatibility' not in e]
        require(not entries or matched or retained, 'retained compatibility report identity contradicts current inputs')
        entries = matched or retained
    if not entries:
        if reviewed_integration(root, round):
            current = compatibility_inputs(root, parent, state, delivery_base(root, parent))
            if current != round.get('base_refreshed'):
                return 'check'
        return ''
    require(compatibility and compatibility['status'] in ('conflict', 'failed'),
            'missing structured compatibility failure for retained correction')
    require(len(entries) == 1, 'contradictory retained base failure evidence')
    entry = entries[0]
    body = read(root, entry['path'])
    require(body.decode() == entry['body'] and entry['id'] == 'preparation:' + digest(body) and
            entry['hash'] == digest(canonical({k: v for k, v in entry.items() if k != 'hash'}).encode()),
            'retained base failure evidence changed')
    inputs = compatibility['inputs']
    require(inputs == compatibility_inputs(root, parent, state, inputs['base']),
            'retained compatibility inputs contradict current source or contract')
    assert_feedback_baseline(root, state)
    ancestor = subprocess.run(['git', 'merge-base', '--is-ancestor', inputs['base'], inputs['feature']], cwd=root).returncode
    require(ancestor in (0, 1), 'cannot determine integration base ancestry')
    if ancestor == 0:
        return ''  # Correct the integrated source without attempting a duplicate merge.
    require(not any(c['plan'] == round['plan'] for c in state['commits']),
            'cannot attach base integration after correction commits')
    record = dict(feature=inputs['feature'], base=inputs['base'],
                  branch=state['branches'][state.get('active_role', 'work')],
                  evidence={'path': entry['path'], 'hash': digest(body), 'inputs': inputs},
                  task=None, group=None, phase='planning', head=None)
    integration_evidence(root, record)
    round['base_integration'] = record
    store_delivery(root, parent, state)
    return 'refresh' if delivery_base(root, parent) != record['base'] else 'ready'


def integration_refresh(root, plan, report=None):
    parent, state = delivery_state(root, plan)
    round = state['rounds'][-1]
    old = round.get('base_integration')
    require(round['status'] == 'planning' and (old and old['phase'] == 'planning' or not old and reviewed_integration(root, round)),
            'only unactivated base integration can refresh its base')
    assert_feedback_baseline(root, state)
    if old:
        integration_evidence(root, old)
    current = state['compatibility']
    require(current['inputs'] == compatibility_inputs(root, parent, state, delivery_base(root, parent)),
            'refreshed compatibility inputs changed')
    if report:
        evidence = {'path': report, 'hash': digest(read(root, report)), 'inputs': current['inputs']}
        initial = old or dict(feature=current['inputs']['feature'], branch=state['branches'][round['role']],
                              task=None, group=None, phase='planning', head=None)
        record = dict(initial, base=current['inputs']['base'], evidence=evidence)
        record.pop('proposal', None)
        integration_evidence(root, record)
        require(current['status'] in ('failed', 'conflict'), 'base refresh requires compatibility failure')
    else:
        require(current['status'] == 'passed', 'base refresh still requires reviewed findings')
        record = None
    if old:
        round.setdefault('base_integration_history', []).append(old)
    if record:
        round['base_integration'] = record
    else:
        round.pop('base_integration', None)
    round['base_refreshed'] = current['inputs']
    state.pop('blocker', None)
    store_delivery(root, parent, state)


def integration_approve(record, outline):
    """Hand the reviewed merge to the controller as the first task of the approved plan."""
    record.update(task=outline[0]['tasks'][0], group=outline[0]['id'], phase='approved')
    record['approved'] = integration_identity(record)


def integration_context(root, plan):
    parent, state = delivery_state(root, plan)
    record = integration_record(state, plan)
    if not record:
        round = next((r for r in state['rounds'] if r['plan'] == plan.name), {})
        checked = round.get('base_refreshed')
        if checked and (state.get('compatibility') or {}).get('status') == 'passed':
            return f"Compatibility passed for feature {checked['feature']} against base {checked['base']}. No merge repair is pending."
        return ''
    integration_evidence(root, record)
    return (f"Original immutable plan pin: {state['start']}\nBase integration: {canonical(record)}\n"
            'Execution starts at the recorded feature head and integrates the exact base above. '
            'Make integration the first task, alone in a new dedicated group, using TDD: exception '
            'for merge resolution and mechanical compatibility repair. Later behavioral work uses normal TDD. '
            'The controller starts and commits the merge; Mort resolves and stages conflicts and repairs incoming callers. '
            'Never abort the merge, commit, change parents or switch branches. '
            'Review incoming base changes separately from feature changes and conflict resolutions.\n'
            f"Incoming base: git diff {state['start']} {record['base']} --\n"
            f"Feature before integration: git diff {state['start']} {record['feature']} --\n"
            + (f"Conflict resolutions: git show --remerge-diff {record['head']} --\n" if record.get('head') else ''))


def merge_head(root):
    path = Path(git(root, 'rev-parse', '--path-format=absolute', '--git-path', 'MERGE_HEAD'))
    return path.read_text().strip() if path.exists() else ''


def integration_begin(root, plan, task):
    parent, state = delivery_state(root, plan)
    record = integration_record(state, plan)
    if not record or record['task'] != task or record['phase'] == 'completed':
        return
    integration_evidence(root, record)
    require(not git(root, 'diff', '--name-only', record['feature'], record['base'], '--', '.lemurs'),
            'integration base changes protected Lemurs records')
    require(record.get('approved') == integration_identity(record), 'base integration planning approval changed')
    require(git(root, 'branch', '--show-current') == record['branch'], 'base integration branch changed')
    head = git(root, 'rev-parse', 'HEAD')
    if record['phase'] == 'committing' and head != record['feature']:
        require(git(root, 'rev-list', '--parents', '-n', '1', head).split() ==
                [head, record['feature'], record['base']] and
                git(root, 'rev-parse', 'HEAD^{tree}') == record['tree'] and
                not git(root, 'status', '--porcelain') and not merge_head(root),
                'unrecorded integration commit has wrong parents or content')
        return
    require(head == record['feature'], 'base integration feature head changed')
    if merge_head(root):
        require(record['phase'] in ('merging', 'resolving', 'committing') and merge_head(root) == record['base'],
                'base integration merge parents changed')
        if record['phase'] == 'merging':
            record['phase'] = 'resolving'
            state['working'] = {'head': head, 'refs': git(root, 'show-ref'), 'source': capture_source(root, parent)}
            state['working']['content'] = state['working']['source']['content']
            store_delivery(root, parent, state)
        return
    require(record['phase'] in ('approved', 'merging'), 'retained base integration merge state is missing')
    require(not git(root, 'status', '--porcelain'), 'base integration requires its recorded clean feature source')
    record['phase'] = 'merging'
    store_delivery(root, parent, state)
    result = subprocess.run(['git', 'merge', '--no-commit', '--no-ff', record['base']], cwd=root,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    require(merge_head(root) == record['base'], 'base integration did not retain expected merge: ' + result.stdout.decode())
    record['phase'] = 'resolving'
    state['working'] = {'head': head, 'refs': git(root, 'show-ref'), 'source': capture_source(root, parent)}
    state['working']['content'] = state['working']['source']['content']
    store_delivery(root, parent, state)


def integration_commit(root, plan, task, title, evidence):
    verify_control_exclude(root)
    parent, state = delivery_state(root, plan)
    record = integration_record(state, plan)
    if not record or record['task'] != task:
        return False
    integration_begin(root, plan, task)
    require(not git(root, 'ls-files', '--unmerged'), 'resolve and stage all integration conflicts before code approval')
    approval_check(root, plan, evidence)
    if git(root, 'rev-parse', 'HEAD') == record['feature']:
        git(root, 'add', '-A')
        record.update(phase='committing', tree=git(root, 'write-tree'))
        state['working'] = {'head': record['feature'], 'refs': git(root, 'show-ref'), 'source': capture_source(root, parent)}
        state['working']['content'] = state['working']['source']['content']
        store_delivery(root, parent, state)
        control = [planning_tree(root, owner.name) for owner in (parent, plan)]
        before = source_content(root)
        index = run(root, 'git', 'ls-files', '--stage', '-v', '-z')
        git(root, 'commit', '-m', title)
        head = git(root, 'rev-parse', 'HEAD')
        before_refs = '\n'.join(head + ' ' + ref if ref == 'refs/heads/' + record['branch'] else oid + ' ' + ref
                                for oid, ref in (line.split() for line in state['working']['refs'].splitlines()))
        check_protected_refs(before_refs, git(root, 'show-ref'), state)
        require([planning_tree(root, owner.name) for owner in (parent, plan)] == control and
                source_content(root) == before and run(root, 'git', 'ls-files', '--stage', '-v', '-z') == index,
                'integration commit hook changed intended snapshot')
    integration_begin(root, plan, task)
    approval_check(root, plan, evidence)
    return True


def work_checkpoint(root, plan, phase):
    parent, state = delivery_state(root, plan)
    head, refs = git(root, 'rev-parse', 'HEAD'), git(root, 'show-ref')
    branch = state['branches'][state.get('active_role', 'work')]
    current = git(root, 'branch', '--show-current')
    require(current == branch, f'checkpoint branch mismatch: expected {branch}, found {current or "detached HEAD"}')
    record = integration_record(state, plan)
    if record and record['phase'] in ('merging', 'resolving', 'committing'):
        require(head == record['feature'] and merge_head(root) == record['base'], 'base integration merge parents changed')
    else:
        require(not merge_head(root), 'unexpected merge during ordinary task')
    if phase == 'begin':
        state['working'] = {'head': head, 'refs': refs}
    else:
        require(state['working']['head'] == head,
                f"checkpoint HEAD mismatch: expected {state['working']['head']}, found {head}")
        check_protected_refs(state['working']['refs'], refs, state)
        state['working']['source'] = capture_source(root, parent)
        state['working']['content'] = state['working']['source']['content']
    store_delivery(root, parent, state)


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
        tdd_complete(root, plan, task, existing[-1]['approval'], head)
        return
    # Draft compaction changes commit ancestry; corrections begin at the recorded accepted head.
    if parent != plan:
        previous = state.get('correction_head', state['accepted']['head'])
    record = integration_record(state, plan)
    if record and record['task'] == task:
        require(record['phase'] == 'committing' and
                git(root, 'rev-list', '--parents', '-n', '1', head).split() == [head, record['feature'], record['base']] and
                git(root, 'rev-parse', 'HEAD^{tree}') == record['tree'], 'integration commit parents or tree changed')
        record.update(phase='completed', head=head)
    else:
        require(head == previous or git(root, 'rev-list', '--parents', '-n', '1', head).split() == [head, previous],
                'unexpected commits appeared during task execution')
    state['commits'].append({'plan': plan.name, 'task': task, 'group': group, 'head': head,
                             'empty': previous == head, 'approval': approval})
    state['commits'][-1]['corrections'] = [key for key, record in tdd_state(root, plan)['tasks'].items() if record.get('deferred') == task]
    if parent != plan:
        state['correction_head'] = head
    state['working'] = {'head': head, 'refs': git(root, 'show-ref'), 'source': capture_source(root, parent)}
    state['working']['content'] = state['working']['source']['content']
    store_delivery(root, parent, state)
    tdd_complete(root, plan, task, approval, head)


def accept_delivery(root, plan, approval, evidence):
    parent, state = delivery_state(root, plan)
    require(not git(root, 'status', '--porcelain'), 'accepted delivery must be committed and clean')
    tasks = tdd_tasks(root, plan / 'plan.md')
    retained = tdd_state(root, plan)['tasks']
    for task, item in tasks.items():
        if item['kind'] == 'correction':
            correction, owner = retained.get(task, {}), retained.get(item['owner'], {})
            require(item['state'] == 'done' and correction.get('approval') and owner.get('head') and correction.get('covered_by') == owner['head'], 'unresolved deferred corrections prevent publication')
    sealed = load(root, approval)
    knowledge_hash = approval_knowledge(root, plan, sealed) or digest(read(root, '.lemurs/knowledge.md'))
    require(sealed['snapshot'] == snapshot(root, plan, evidence, knowledge_hash) and sealed['kind'] == 'final', 'final approval does not match accepted content')
    accepted = {'plan': plan.name, 'prerequisites': evidence, 'head': git(root, 'rev-parse', 'HEAD'), 'tree': git(root, 'rev-parse', 'HEAD^{tree}'), 'approval': approval,
                'guidance': {'instructions.md': digest(read(root, '.lemurs/instructions.md')), 'knowledge.md': knowledge_hash}}
    if state.get('accepted') and state['accepted'] != accepted:
        state.setdefault('acceptance_history', []).append(state['accepted'])
    state['accepted'] = accepted
    if state.get('guidance_revalidation'):
        state['guidance_revalidation'].update(status='complete', approval=approval)
    state['stage'] = 'corrections' if parent != plan else 'draft-preparation'
    store_delivery(root, parent, state)


def accepted_status(root, state, source_head=None):
    require(state['accepted'], 'final internal approval is missing')
    if source_head is None:
        require(not git(root, '--no-optional-locks', 'status', '--porcelain'), 'unexplained working tree changes block delivery')
        require(git(root, 'rev-parse', 'HEAD') == state['accepted']['head'], 'source HEAD changed since internal approval')
        require(git(root, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'accepted tree does not match source HEAD')
    accepted = state['accepted']
    sealed = load(root, accepted['approval'])
    evidence = accepted['prerequisites']
    if evidence:
        from coordination import check
        evidence = canonical(check(root, accepted['plan'], 'all'))
    reviewed_plan = safe(root, f".lemurs/plans/{accepted['plan']}")
    knowledge_hash = approval_knowledge(root, reviewed_plan, sealed) or accepted['guidance']['knowledge.md']
    require(knowledge_hash == accepted['guidance']['knowledge.md'], 'accepted knowledge context changed')
    require(sealed['snapshot'] == snapshot(root, reviewed_plan, evidence, knowledge_hash, accepted['guidance']['instructions.md'], sealed.get('decisions', []), source_head), 'reviewed requirements, guidance, or prerequisites changed')
    require(sealed['required'] == REVIEWERS and sealed['kind'] == 'final' and sealed['plan'] == accepted['plan'], 'final approval identity mismatch')
    for reviewer in REVIEWERS:
        report = sealed['reports'][reviewer]
        require(report['outcome'] == 'approve' and digest(read(root, report['path'])) == report['hash'], 'accepted review evidence changed')
    target = digest(read(root, '.lemurs/instructions.md'))
    return {'status': 'current' if target == accepted['guidance']['instructions.md'] else 'instructions-changed',
            'target': target, 'plan': accepted['plan']}


def assert_accepted(root, state):
    require(accepted_status(root, state)['status'] == 'current',
            '.lemurs/instructions.md changed; fresh code approval required')


def assert_feedback_baseline(root, state):
    status = accepted_status(root, state)
    if status['status'] == 'current':
        return
    recovery = state.get('guidance_revalidation') or {}
    round = state['rounds'][-1]
    require(recovery.get('previous') == state['accepted'] and recovery.get('target') == status['target'] and
            recovery.get('round') == round['plan'] and round.get('guidance') == recovery.get('id'),
            '.lemurs/instructions.md changed; renew guidance review before correction planning')


def guidance_begin(root, plan):
    parent, state = delivery_state(root, plan)
    # Activated corrections already run both final reviewers under current guidance.
    if state['rounds'] and state['rounds'][-1]['status'] in ('active', 'activating'):
        child = state['rounds'][-1]['plan']
        if state['accepted']['plan'] != child or not re.search(r'^status: completed$', read(root, f'.lemurs/plans/{child}/plan.md').decode(), re.M):
            return 'correction'
    status = accepted_status(root, state)
    previous = state.get('guidance_revalidation')
    if previous and previous['status'] == 'awaiting-decision':
        reviewed = safe(root, f".lemurs/plans/{state['accepted']['plan']}")
        guidance_decision(root, reviewed, 'status')
        return 'decision:' + reviewed.name
    if status['status'] == 'current':
        return 'current'
    reviewed = safe(root, f".lemurs/plans/{status['plan']}")
    if (previous and previous['status'] == 'reviewing' and previous['target'] == status['target'] and
            previous['previous'] == state['accepted'] and (reviewed / 'approval.json').exists()):
        approval = load(root, reviewed / 'approval.json')
        reports = approval.get('reports', {})
        if (approval['kind'] == 'final' and approval['plan'] == reviewed.name and
                set(reports) == set(REVIEWERS) and
                all(r['outcome'] in ('approve', 'revise', 'replan', 'escalate') for r in reports.values()) and
                any(r['outcome'] == 'escalate' for r in reports.values())):
            require(approval['snapshot'] == snapshot(root, reviewed, state['accepted']['prerequisites'],
                    approval_knowledge(root, reviewed, approval)), 'guidance findings inputs changed')
            for report in reports.values():
                require(digest(read(root, report['path'])) == report['hash'], 'guidance findings evidence changed')
            # Older controllers record cancellation as escalation too. It is a
            # resumable provider interruption, not a guidance decision.
            if any(report_fields(root, report['path'])[2] == 'Provider status: 130.'
                   for report in reports.values()):
                return 'review:' + reviewed.name
            if previous.get('meeting'):
                previous.setdefault('meetings', []).append(previous.pop('meeting'))
            previous.update(status='awaiting-decision', escalation=approval)
            store_delivery(root, parent, state)
            return 'decision:' + reviewed.name
    if previous and previous['status'] == 'revision' and previous['target'] == status['target']:
        require(previous['previous'] == state['accepted'] and digest(read(root, previous['findings']['path'])) == previous['findings']['hash'],
                'guidance revision evidence changed')
        return 'revision:' + status['plan']
    if previous and previous['status'] == 'correction' and previous['target'] == status['target']:
        assert_feedback_baseline(root, state)
        return 'correction'
    if not previous or previous['previous'] != state['accepted'] or previous['target'] != status['target']:
        if previous:
            state.setdefault('guidance_history', []).append(previous)
        state['guidance_revalidation'] = {
            'id': uuid.uuid4().hex, 'previous': state['accepted'], 'target': status['target'],
            'status': 'reviewing', 'attempts': previous['attempts'] if previous and previous['status'] != 'complete' else 0}
        store_delivery(root, parent, state)
    return 'review:' + status['plan']


def guidance_decision(root, plan, operation):
    parent, state = delivery_state(root, plan)
    recovery = state['guidance_revalidation']
    source_head = None
    source = safe(root, parent / 'meeting-source.json')
    if source.exists() and load(root, source)['kind'] == 'pr-review':
        source_head = load(root, source)['source']['head']
    require(recovery['status'] == 'awaiting-decision', 'no pending guidance decision')
    require(recovery['previous'] == state['accepted'] and
            accepted_status(root, state, source_head)['target'] == recovery['target'], 'guidance decision inputs changed')
    approval = recovery['escalation']
    require(approval['snapshot'] == snapshot(root, plan, state['accepted']['prerequisites'],
            approval_knowledge(root, plan, approval), decisions=approval.get('decisions', []), source_head=source_head),
            'guidance findings inputs changed')
    for report in approval['reports'].values():
        require(digest(read(root, report['path'])) == report['hash'], 'guidance findings evidence changed')
    meeting = recovery.get('meeting', {})
    validate_decisions(root, meeting.get('files', []))
    if operation == 'context':
        return '\n'.join(read(root, r['path']).decode() for r in approval['reports'].values()) + '\n' + \
            '\n'.join(read(root, r['path']).decode() for r in meeting.get('files', []))
    if operation == 'status':
        return meeting.get('status', 'unresolved')
    if operation == 'start':
        if meeting.get('candidate') and meeting.get('status') == 'unresolved':
            retained = plan / 'history' / ('decision-interrupted-' + uuid.uuid4().hex)
            for name in ('decision.md', 'result.txt'):
                path = safe(root, Path(meeting['candidate']) / name)
                if path.exists():
                    data = read(root, path)
                    atomic(root, retained / name, data, immutable=True)
                    meeting.setdefault('files', []).append({'path': str(retained / name),
                                                           'hash': digest(data), 'target': recovery['target']})
        candidate = safe(root, plan / 'guidance-candidate' / uuid.uuid4().hex)
        candidate.mkdir(parents=True)
        recovery['meeting'] = {'status': 'unresolved', 'candidate': str(candidate),
                               'files': meeting.get('files', [])}
        store_delivery(root, parent, state)
        return str(candidate)
    if operation == 'save':
        candidate = Path(meeting['candidate'])
        retained = plan / 'history' / ('decision-' + uuid.uuid4().hex)
        files = []
        for name in ('decision.md', 'result.txt'):
            data = read(root, candidate / name)
            atomic(root, retained / name, data, immutable=True)
            files.append({'path': str(retained / name), 'hash': digest(data), 'target': recovery['target']})
        meeting['files'].extend(files)
        store_delivery(root, parent, state)
        result = read(root, candidate / 'result.txt').decode().strip()
        require(result in ('resolved', 'unresolved') and read(root, candidate / 'decision.md').strip(),
                'invalid guidance decision result')
        meeting['status'] = result
        store_delivery(root, parent, state)
        return result
    require(operation == 'approve' and meeting.get('status') == 'resolved', 'guidance decision is unresolved')
    state.setdefault('guidance_decisions', []).extend(meeting['files'][-2:])
    recovery.update(status='reviewing', attempts=0)
    recovery.pop('escalation', None)
    approval_invalidate(root, plan)
    store_delivery(root, parent, state)
    return 'approved'


def guidance_attempt(root, plan, maximum, phase='review'):
    parent, state = delivery_state(root, plan)
    recovery = state['guidance_revalidation']
    require(recovery['status'] != 'awaiting-decision', 'guidance requires a user decision; use pr --review')
    require(phase in ('review', 'planning'), 'invalid guidance recovery phase')
    counter, key = recovery, 'attempts'
    if phase == 'planning':
        assert_feedback_baseline(root, state)
        counter, key = state['rounds'][-1], 'guidance_attempts'
        require(counter['plan'] == plan.name and counter.get('guidance'), 'unexpected guidance planning round')
    else:
        require(accepted_status(root, state)['target'] == recovery['target'] and recovery['previous'] == state['accepted'],
                'guidance recovery inputs changed; rerun delivery')
        if safe(root, plan / 'approval.json').exists():
            value = load(root, plan / 'approval.json')
            if (value['kind'] == 'final' and value['plan'] == plan.name and
                    value['snapshot'] == snapshot(root, plan, state['accepted']['prerequisites'], approval_knowledge(root, plan, value)) and
                    all(approval_report(root, plan, reviewer) for reviewer in REVIEWERS)):
                return max(1, recovery['attempts'])
    require(counter.get(key, 0) <= int(maximum), 'guidance revalidation retry limit exhausted; inspect retained reviews or increase --max-retries')
    counter[key] = counter.get(key, 0) + 1
    store_delivery(root, parent, state)
    return counter[key]


def guidance_accept(root, plan, approval, evidence):
    parent, state = delivery_state(root, plan)
    status = accepted_status(root, state)
    recovery = state['guidance_revalidation']
    require(recovery['previous'] == state['accepted'] and recovery['target'] == status['target'] and plan.name == status['plan'],
            'guidance recovery inputs changed; fresh review required')
    sealed = load(root, approval)
    knowledge = approval_knowledge(root, plan, sealed) or digest(read(root, '.lemurs/knowledge.md'))
    refreshed = dict(state['accepted'], approval=approval, prerequisites=evidence,
                     guidance={'instructions.md': status['target'], 'knowledge.md': knowledge})
    assert_accepted(root, dict(state, accepted=refreshed))
    # A pending meeting remains the same proposal; retain its old binding before
    # updating only the instruction input which these reviews have renewed.
    if state['rounds'] and state['rounds'][-1]['status'] == 'planning':
        round = state['rounds'][-1]
        meeting = round.get('meeting')
        if meeting:
            child = safe(root, f".lemurs/plans/{round['plan']}")
            feedback_meeting_context(root, child)
            for path, expected in meeting['inputs'].items():
                if Path(path) == root / '.lemurs/instructions.md':
                    require(expected == state['accepted']['guidance']['instructions.md'], 'pending meeting instructions changed')
                else:
                    require(digest(read(root, path)) == expected, 'pending meeting inputs changed')
            retained = child / 'history' / f"guidance-{recovery['id']}-meeting.json"
            data = (canonical(meeting) + '\n').encode()
            atomic(root, retained, data, immutable=True)
            meeting['history'][str(retained)] = digest(data)
            meeting['inputs'][str(root / '.lemurs/instructions.md')] = status['target']
    state.setdefault('acceptance_history', []).append(state['accepted'])
    state['accepted'] = refreshed
    recovery.update(status='complete', approval=approval)
    if state.get('preparation') and state['preparation'].get('review'):
        prep = state['preparation']
        prep.setdefault('review_history', []).append(prep['review'])
        prep['review'] = None
    state.pop('blocker', None)
    store_delivery(root, parent, state)


def guidance_findings(root, plan):
    parent, state = delivery_state(root, plan)
    recovery = state['guidance_revalidation']
    require(plan.name == state['accepted']['plan'] and accepted_status(root, state)['target'] == recovery['target'] and recovery['previous'] == state['accepted'],
            'guidance recovery inputs changed; rerun delivery')
    approval = load(root, plan / 'approval.json')
    require(approval['snapshot'] == snapshot(root, plan, state['accepted']['prerequisites'], approval_knowledge(root, plan, approval)),
            'guidance findings inputs changed')
    reports = []
    for reviewer in REVIEWERS:
        report = approval['reports'][reviewer]
        require(report['outcome'] in ('approve', 'revise', 'replan'), 'guidance findings require completed reviews without escalation')
        require(digest(read(root, report['path'])) == report['hash'], 'guidance findings evidence changed')
        reports.append(f"--- {report['path']} ---\n" + read(root, report['path']).decode())
    require(any(approval['reports'][r]['outcome'] in ('revise', 'replan') for r in REVIEWERS), 'no corrective guidance findings')
    body = '.lemurs/instructions.md changed. Reassess within the original approved scope.\n' + '\n'.join(reports)
    entry = {'id': 'guidance:' + recovery['id'], 'body': body, 'author': 'Lemurs'}
    entry['hash'] = digest(canonical(entry).encode())
    if state['rounds'] and state['rounds'][-1]['status'] == 'active' and state['rounds'][-1]['plan'] == plan.name:
        # This correction is code-approved but not published. Extend its existing
        # plan through reviewed replanning; its completed tasks remain immutable.
        path = plan / 'history' / f"guidance-{recovery['id']}.md"
        atomic(root, path, body.encode(), immutable=True)
        recovery.update(status='revision', round=plan.name, findings={'path': str(path), 'hash': digest(body.encode())})
        state['rounds'][-1].setdefault('guidance_revisions', []).append(recovery['id'])
        if state.get('preparation'):
            state.setdefault('preparations', []).append(state['preparation'])
            state['preparation'] = None
        store_delivery(root, parent, state)
        return 'revision:' + plan.name
    return feedback_begin(root, parent, entry, materialize=False, guidance=recovery['id'])


def progress(message):
    # A separate inherited descriptor keeps command-substitution results clean.
    descriptor = os.environ.get('LEMURS_PROGRESS_FD')
    if descriptor:
        os.write(int(descriptor), (message + '\n').encode())
    events = os.environ.get('LEMURS_RUN_EVENT_FILE')
    if events:
        with open(events, 'a') as stream:
            stream.write(''.join('lifecycle\t' + line + '\n' for line in message.splitlines()))


def setup_script(root, value):
    if value == 'none':
        return None
    require(value and not Path(value).is_absolute() and not any(c in value for c in '\n\r'),
            'worktree_setup must be a repository-relative readable Bash script or none')
    path = safe(root, value)
    require(path.is_file() and os.access(path, os.R_OK), f'worktree_setup is not a readable script: {value}')
    return path


def checkout_identity(directory):
    return (git(directory, 'rev-parse', 'HEAD'),
            Path(git(directory, 'rev-parse', '--path-format=absolute', '--git-path', 'HEAD')).read_bytes(),
            run(directory, 'git', 'ls-files', '--stage', '-v', '-z'), source_content(directory))


def setup_kept_paths(root):
    """Ignored paths the worktree setup owns (worktree_setup_keep); git clean between groups spares them."""
    config = safe(root, '.lemurs/config')
    settings = dict(line.partition('=')[::2] for line in config.read_text().splitlines()) if config.exists() else {}
    if settings.get('worktree_setup', 'none') == 'none':
        return []
    return kept_paths(settings.get('worktree_setup_keep', 'none'))


def kept_paths(value):
    if value == 'none':
        return []
    paths = value.split(',')
    for path in paths:
        parts = Path(path).parts
        require(path and not Path(path).is_absolute() and '..' not in parts and parts not in ((), ('.',)) and
                not re.search(r'[*?\[\\!#\n]|\s$', path),
                f'worktree_setup_keep must name repository-relative paths inside the worktree: {path!r}')
    return ['/'.join(Path(path).parts) for path in paths]


def worktree_setup(root, plan, directory, diagnostic=None):
    directory = worktree_path(root, directory, plan if directory.name.startswith('red-') else None)
    config = safe(root, '.lemurs/config')
    value = 'none'
    if config.exists():
        for line in config.read_text().splitlines():
            key, separator, setting = line.partition('=')
            if separator and key == 'worktree_setup':
                value = setting
    if value == 'none':
        if safe(root, plan / 'worktree-setup.json').exists():
            save(root, plan / 'worktree-setup.json', {'format': FORMAT, 'script': 'none', 'exit_status': 0})
        return
    evidence = plan / 'worktree-setup' / f'{directory.name}-{uuid.uuid4().hex}.log'
    safe(root, evidence).parent.mkdir(parents=True, exist_ok=True)
    record = diagnostic if diagnostic is not None else {}
    record.update(phase='setup', script=value, command='bash ' + shlex.quote(value),
                  exit_status=1, evidence=str(evidence), worktree=str(directory))
    try:
        with evidence.open('xb') as log:
            try:
                script = setup_script(root, value)
                record.update(command='bash ' + shlex.quote(str(script)), script_hash=digest(script.read_bytes()))
                before = [checkout_identity(checkout) for checkout in (root, directory)]
                record['exit_status'] = 130
                record['exit_status'] = verify_command(directory, record['command'], log, evidence,
                    argv=['bash', str(script)], env=dict(os.environ, LEMURS_SOURCE_ROOT=str(root)), phase='Setup')
                require(before == [checkout_identity(checkout) for checkout in (root, directory)],
                        'worktree setup changed HEAD, index, or source content in a checkout')
                require(record['exit_status'] == 0, f"worktree setup failed (exit status {record['exit_status']})")
            except (Invalid, OSError) as error:
                if isinstance(error, OSError):
                    record['exit_status'] = 1
                record['error'] = str(error)
                log.write((str(error) + '\n').encode())
                raise Invalid(f'{error}; retained {directory}; evidence {evidence}; repair setup for fresh worktrees, then run lemurs mort {plan.name}')
            except KeyboardInterrupt:
                record['error'] = 'setup cancelled'
                raise
    finally:
        save(root, evidence.with_suffix('.json'), {'format': FORMAT, **record})
        save(root, plan / 'worktree-setup.json', {'format': FORMAT, **record})
        evidence.chmod(0o444)


def verify_command(directory, command, log, evidence, *, argv=None, env=None, phase="Verification"):
    log.write(('$ ' + command + '\n').encode())
    log.flush()
    progress(f'{phase}: {command}; live log: {evidence}')
    started = time.monotonic()
    process = subprocess.Popen(argv if argv is not None else ['bash', '-c', command], cwd=directory, env=env,
                               stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
    status = None
    try:
        while True:
            try:
                status = process.wait(timeout=30)
                break
            except subprocess.TimeoutExpired:
                progress(f'{phase} running ({int(time.monotonic() - started)}s elapsed): {command}; live log: {evidence}')
    finally:
        # Stop the whole check, including descendants, before sealing its evidence.
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(process.pid, sig)
            except ProcessLookupError:
                break
            except PermissionError as error:
                if status is None:
                    raise
                warning = f'Warning: cleanup of process group {process.pid} failed: {error}; retained exit status {status}'
                log.write((warning + '\n').encode())
                log.flush()
                progress(warning)
                break
            if sig == signal.SIGTERM:
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    pass
        process.wait()
    progress(f'{phase} {"passed" if status == 0 else "failed"} (exit status {status}): {command}')
    return status


def delivery_base(root, plan):
    parent, state = delivery_state(root, plan)
    _, head = refresh_base(root, parent)
    return head


def compatibility_inputs(root, parent, state, base):
    config = safe(root, '.lemurs/config')
    setup = 'none'
    if config.exists():
        for line in config.read_text().splitlines():
            if line.startswith('worktree_setup='):
                setup = line.partition('=')[2]
    script = setup_script(root, setup)
    return {'base': base, 'feature': state['accepted']['head'], 'tree': state['accepted']['tree'],
            'contract': digest(current_contract(root, parent)),
            'guidance': digest(read(root, '.lemurs/instructions.md')),
            'setup': [setup, digest(script.read_bytes()) if script else None]}


def prepared_head_published(root, state, head):
    prep = state.get('preparation') or {}
    if not prep.get('complete') or prep['head'] != head:
        return False
    branch = state.get('branches', {}).get(prep['role'])
    if not branch or not state.get('remote'):
        return False
    require(git(root, 'remote', 'get-url', 'origin') == state['remote'], 'origin changed since planning')
    remote = run(root, 'git', 'ls-remote', '--heads', 'origin', f'refs/heads/{branch}').decode().split()
    return bool(remote and remote[0] == head)


def correction_compatibility(state, plan):
    return any(r['plan'] == plan.name and r['status'] == 'planning' for r in state['rounds'])


def compatibility_begin(root, plan, maximum):
    parent, state = delivery_open(root, plan)
    if (state.get('pending') or {}).get('operation') == 'correction-compact':
        compact_correction(root, plan, state['preparation']['role'])
        parent, state = delivery_state(root, plan)
    if correction_compatibility(state, plan):
        assert_feedback_baseline(root, state)
    else:
        assert_accepted(root, state)
    base = delivery_base(root, plan)
    prep = state.get('preparation') or {}
    if not correction_compatibility(state, plan) and prepared_head_published(root, state, prep.get('head')):
        return 'passed'  # Recover an existing remote head; this does not authorize a new push.
    inputs = compatibility_inputs(root, parent, state, base)
    previous = state.get('compatibility')
    if (previous and previous['inputs'] == inputs and
            previous['status'] in ('passed', 'selection', 'approved', 'failed', 'conflict') and
            previous.get('failure', {}).get('phase') != 'setup' and
            previous.get('failure', {}).get('exit_status') != 130 and
            not (previous['status'] == 'failed' and state.get('blocker_phase') == 'environment')):
        if previous['status'] == 'passed' and not previous['ancestral']:
            compatibility_evidence(root, previous)
        return previous['status']
    if previous:
        state.setdefault('compatibilities', []).append(previous)
    ancestor = subprocess.run(['git', 'merge-base', '--is-ancestor', base, inputs['feature']], cwd=root).returncode
    require(ancestor in (0, 1), 'cannot determine base ancestry')
    ancestor = ancestor if not any(r.get('base_integration') for r in state.get('rounds', [])) else 1
    record = {'inputs': inputs, 'status': 'passed' if ancestor == 0 else 'merging', 'results': [],
              'merged_tree': inputs['tree'] if ancestor == 0 else None, 'ancestral': ancestor == 0}
    state['compatibility'] = record
    if ancestor == 0:
        store_delivery(root, parent, state)
        return 'passed'
    # Use the existing persistent goal recovery budget for repeated base movement.
    if previous and previous['inputs']['base'] != base:
        require(tdd_budget(root, plan, 'goal', 'charge', maximum) <= int(maximum),
                'base movement retry budget exhausted; a user decision is required')
    directory = new_worktree(root, parent, 'compatibility')
    record['path'] = str(directory)
    evidence = parent / 'compatibility' / directory.name
    evidence.mkdir(parents=True)
    record['candidate'] = str(evidence / 'commands.json')
    store_delivery(root, parent, state)
    directory.parent.mkdir(parents=True, exist_ok=True)
    git(root, 'worktree', 'add', '--detach', str(directory), inputs['feature'])
    result = subprocess.run(['git', 'merge', '--no-commit', '--no-ff', base], cwd=directory,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    atomic(root, evidence / 'merge.log', result.stdout, immutable=True)
    record['merge_log'] = str(evidence / 'merge.log')
    if result.returncode:
        record['status'] = 'conflict'
    else:
        tree = git(directory, 'write-tree')
        head = run(directory, 'git', 'commit-tree', tree, '-p', inputs['feature'], '-p', base,
                   input=b'Isolated base compatibility verification\n').decode().strip()
        git(directory, 'reset', '--hard', head)
        git(root, 'update-ref', f'refs/lemurs/compatibility/{parent.name}/{directory.name}', head)
        record.update(status='selection', head=head, merged_tree=tree)
    save(root, record['candidate'], {'commands': [], 'rationale': '', 'no_tests': ''})
    store_delivery(root, parent, state)
    return record['status']


def compatibility_context(root, plan):
    parent, state = delivery_state(root, plan)
    return canonical({'compatibility': state.get('compatibility'), 'contract': current_contract(root, parent).decode(),
                      'verification_context': 'Compatibility commands run on the merged snapshot. Group checks run on their prepared logical commits, according to the approved grouping and correction scope. A test’s approved deletion in a later group does not alone invalidate its earlier check. Real incompatibilities, including runbook/convention conflicts, still require review.'})


def compatibility_planning_result(root, plan, outcome, details, provider_status, report):
    parent, state = delivery_state(root, plan)
    record = state['compatibility']
    require(record['status'] == 'selection', 'compatibility selection is not pending')
    require(outcome in ('proposed', 'escalate', 'failed', 'cancelled'), 'invalid compatibility planning outcome')
    require(provider_status.isdigit(), 'invalid compatibility provider status')
    path = safe(root, report)
    require(path.parent == Path(record['candidate']).parent and
            re.fullmatch(r'planning-[A-Za-z0-9-]+\.md', path.name),
            'planning report does not belong to compatibility attempt')
    record['planning_result'] = {'outcome': outcome, 'details': details, 'provider_status': int(provider_status),
                                 'path': str(path), 'hash': digest(read(root, path, limit=None))}
    store_delivery(root, parent, state)


def compatibility_planning_failure(root, plan):
    """Julien judged Maurice's selection escalation correctable: retain it as a reviewed compatibility failure,
    so the correction integrates the exact base like a failed check would (docs/delivery.md)."""
    parent, state = delivery_state(root, plan)
    record = state['compatibility']
    result = record.get('planning_result') or {}
    require(record['status'] == 'selection' and result.get('outcome') == 'escalate',
            'no compatibility planning escalation to correct')
    require(record['inputs'] == compatibility_inputs(root, parent, state, record['inputs']['base']),
            'compatibility inputs changed; select checks again')
    require(digest(read(root, result['path'], limit=None)) == result['hash'], 'compatibility planning evidence changed')
    record.update(status='failed', failure={'phase': 'planning', 'command': '', 'exit_status': 0,
                                            'evidence': result['path'], 'error': result['details']})
    store_delivery(root, parent, state)


def base_prior_review(root, plan):
    """The newest retained base-checks review of this delivery, when it asked for a revised selection.
    A fresh process (a rerun after escalation) otherwise starts check selection without it."""
    parent, _ = delivery_state(root, plan)
    plans = [parent, *parent.parent.glob(f'{parent.name}-fix-[0-9][0-9][0-9]')]
    reports = sorted((r for d in plans for r in (d / 'reviews').glob('*-base-checks-review*.md')), key=lambda r: r.name)
    if not reports or report_fields(root, reports[-1])[0] != 'revise':
        return ''
    return f'{reports[-1]}\n{report_fields(root, reports[-1])[1]}'


def compatibility_escalation_context(root, parent, state):
    record = state.get('compatibility') or {}
    result = record.get('planning_result') or {}
    if result.get('outcome') != 'escalate' or record.get('status') != 'selection':
        return ''
    if record['inputs'] != compatibility_inputs(root, parent, state, delivery_base(root, parent)):
        return ''
    body = read(root, result['path'], limit=None)
    require(digest(body) == result['hash'], 'compatibility planning evidence changed')
    return (f"\n--- Retained Maurice base compatibility escalation ---\n{result['details']}\n"
            f"Report: {result['path']}\nRecovery: lemurs maurice {parent.name}\n" + body.decode() +
            '\nResolve this decision through normal explicit revision approval.\n')


def compatibility_selection(root, plan):
    parent, state = delivery_state(root, plan)
    record = state['compatibility']
    require(record['status'] == 'selection', 'compatibility selection is not pending')
    require(record['inputs'] == compatibility_inputs(root, parent, state, record['inputs']['base']),
            'compatibility inputs changed; select checks again')
    if correction_compatibility(state, plan):
        assert_feedback_baseline(root, state)
    else:
        assert_accepted(root, state)
    directory = worktree_path(root, record['path'], parent)
    require(git(directory, 'rev-parse', 'HEAD') == record['head'] and not git(directory, 'status', '--porcelain'),
            'compatibility planning changed merged snapshot')
    candidate = json.loads(read(root, record['candidate']))
    require(isinstance(candidate, dict) and set(candidate) == {'commands', 'rationale', 'no_tests'},
            'invalid compatibility selection fields')
    require(isinstance(candidate['commands'], list) and all(isinstance(c, str) and c.strip() for c in candidate['commands']),
            'compatibility commands must be nonempty strings')
    require(isinstance(candidate['rationale'], str) and candidate['rationale'].strip(), 'compatibility rationale required')
    require(isinstance(candidate['no_tests'], str) and (candidate['commands'] or candidate['no_tests'].strip()),
            'no-test compatibility requires explicit justification')
    return digest(canonical([record['inputs'], record['merged_tree'], candidate]).encode())


def compatibility_approve(root, plan, expected, planner, report):
    parent, state = delivery_state(root, plan)
    record = state['compatibility']
    require(compatibility_selection(root, plan) == expected, 'compatibility selection changed during review')
    require(report_fields(root, report)[0] == 'approve', 'compatibility checks require Julien approval')
    body = read(root, report).decode()
    require(body.startswith('# Julien base-checks review\n') and f'- Plan: `{plan.name}`' in body,
            'compatibility review identity mismatch')
    record.update(status='approved', selection=json.loads(read(root, record['candidate'])), selection_hash=expected,
                  planner={'path': planner, 'hash': digest(read(root, planner))},
                  review={'path': report, 'hash': digest(read(root, report))})
    store_delivery(root, parent, state)


def compatibility_evidence(root, record):
    for item in [record['planner'], record['review']] + record['results']:
        require(digest(read(root, item.get('path') or item['evidence'], limit=None)) == item['hash'],
                'compatibility evidence changed')
    require(record['selection_hash'] == digest(canonical([record['inputs'], record['merged_tree'], record['selection']]).encode()),
            'compatibility approval changed')


def compatibility_run(root, plan):
    parent, state = delivery_state(root, plan)
    record = state['compatibility']
    require(record['status'] == 'approved', 'compatibility checks require approval')
    compatibility_evidence(root, record)
    require(record['inputs'] == compatibility_inputs(root, parent, state, delivery_base(root, plan)),
            'base or compatibility inputs changed; resume to select checks again')
    directory = worktree_path(root, record['path'], parent)
    require(git(directory, 'rev-parse', 'HEAD') == record['head'] and not git(directory, 'status', '--porcelain'),
            'compatibility worktree changed')
    evidence = Path(record['candidate']).parent / (uuid.uuid4().hex + '.log')
    command, status, diagnostic = '', 130, {}
    record.update(status='running', results=[])
    store_delivery(root, parent, state)
    before = [checkout_identity(checkout) for checkout in (root, directory)]
    try:
        with evidence.open('xb') as log:
            worktree_setup(root, plan, directory, diagnostic)
            diagnostic = {}
            for command in record['selection']['commands']:
                status = 130
                status = verify_command(directory, command, log, evidence, phase='Compatibility')
                record.setdefault('commands_run', []).append({'command': command, 'exit_status': status})
                require(before == [checkout_identity(checkout) for checkout in (root, directory)],
                        'compatibility verification changed HEAD, index, or source content')
                require(status == 0, f'compatibility verification failed (exit status {status}): {command}')
            require(record['inputs'] == compatibility_inputs(root, parent, state, delivery_base(root, plan)),
                    'base or compatibility inputs changed during verification; resume delivery')
        status = 0
        record['status'] = 'passed'
    except (Invalid, OSError, KeyboardInterrupt) as error:
        record.update(status='failed', failure=diagnostic or {'command': command, 'exit_status': status,
                      'evidence': str(evidence), 'error': str(error)})
        raise
    finally:
        if evidence.exists():
            evidence.chmod(0o444)
            record['results'].append({'evidence': str(evidence), 'hash': digest(read(root, evidence, limit=None)),
                                      'command': command, 'exit_status': status})
        store_delivery(root, parent, state)


def compatibility_barrier(root, plan, candidate):
    parent, state = delivery_state(root, plan)
    record = state.get('compatibility')
    base = delivery_base(root, plan)
    if prepared_head_published(root, state, candidate):
        return
    require(record and record['status'] == 'passed', 'base compatibility verification required; resume delivery')
    current = compatibility_inputs(root, parent, state, base)
    # Compaction may replace the accepted head while preserving its approved content.
    require(all(current[k] == record['inputs'][k] for k in current if k != 'feature'),
            'base or compatibility inputs changed; resume delivery')
    if not record['ancestral']:
        compatibility_evidence(root, record)
    merge = subprocess.run(['git', 'merge-tree', '--write-tree', candidate, base], cwd=root,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    require(merge.returncode == 0 and merge.stdout.splitlines()[0] == record['merged_tree'],
            'prepared candidate does not produce the verified merged tree; resume compatibility review')


def preparation_publication_started(root, state):
    prep = state.get('preparation') or {}
    if (state.get('pending') or {}).get('operation') in ('push', 'create-pr'):
        return True
    if not prep.get('complete') or prep['head'] == prep['base']:
        return False
    if prep['head'] in {p.get('headRefOid') for p in state.get('prs', {}).values()}:
        return True
    branch = state.get('branches', {}).get(prep['role'])
    if branch and state.get('remote'):
        require(git(root, 'remote', 'get-url', 'origin') == state['remote'], 'origin changed since planning')
        remote = run(root, 'git', 'ls-remote', '--heads', 'origin', f'refs/heads/{branch}').decode().split()
        if remote and remote[0] == prep['head']:
            return True
        baseline = state.get('prs', {}).get(prep['role'], {}).get('headRefOid')
        publication_base = state.get('publication_base') or {}
        if publication_base.get('role') == prep['role']:
            baseline = publication_base['head']
        require(not remote or remote[0] == baseline, 'publication branch changed; recover publication before preparing history')
    return False


def require_unpublished_preparation(root, state):
    require(not preparation_publication_started(root, state),
            'published or pending publication history requires recovery before preparation can change')


def confirm_correction_pr(root, state, role, head):
    number = state['prs'][role]['number']
    for delay in (0, 1, 2, 4):
        if delay:
            time.sleep(delay)
        pr = gh_json(root, state, 'pr', 'view', str(number), '--json', 'headRefOid,state')
        if pr['state'] != 'OPEN':
            break
        if pr['headRefOid'] == head:
            return
    raise Invalid(f"PR #{number} is {pr['state']} at {pr['headRefOid']}; expected OPEN at {head}")


def recover_correction_base(root, parent, plan, state, role):
    ref = f'refs/lemurs/delivery/{parent.name}/{plan.name}'
    retained = subprocess.run(['git', 'rev-parse', '--verify', ref], cwd=root, capture_output=True)
    if retained.returncode or not state.get('remote'):
        return
    raw = retained.stdout.decode().strip()
    require(git(root, 'remote', 'get-url', 'origin') == state['remote'], 'origin changed since planning')
    branch = state['branches'][role]
    remote = run(root, 'git', 'ls-remote', '--heads', 'origin', f'refs/heads/{branch}').decode().split()
    baseline = state['prs'][role]['headRefOid']
    if remote and remote[0] == baseline:
        return
    pending = state.get('pending') or {}
    if (remote and pending.get('operation') == 'push' and pending['branch'] == branch
            and pending['head'] == remote[0] == state['accepted']['head']):
        confirm_correction_pr(root, state, role, remote[0])
        state['prs'][role]['headRefOid'] = remote[0]
        state['pending'] = None
        store_delivery(root, parent, state)
        return
    for prep in reversed(state.get('preparations', []) + [state.get('preparation') or {}]):
        review = prep.get('review') or {}
        if (remote and prep.get('role') == role and prep.get('complete') and prep['base'] == baseline
                and prep['head'] == remote[0] == review.get('head') and prep['source_head'] == raw):
            head = prep['head']
            require(digest(read(root, review['path'])) == review['hash'], 'history approval was modified')
            git(root, 'merge-base', '--is-ancestor', baseline, head)
            git(root, 'merge-base', '--is-ancestor', head, state['accepted']['head'])
            confirm_correction_pr(root, state, role, head)
            state['prs'][role]['headRefOid'] = head
            state['publication_base'] = {'role': role, 'head': head, 'source_head': raw}
            if prep is state.get('preparation') and state['accepted']['head'] != head:
                state.setdefault('preparations', []).append(prep)
                state['preparation'] = None
            store_delivery(root, parent, state)
            return
    raise Invalid('unexpected remote correction head; retained history preserved')


def prepare_history(root, plan, role):
    parent, state = delivery_open(root, plan)
    if (state.get('pending') or {}).get('operation') == 'correction-compact':
        compact_correction(root, plan, role)
        parent, state = delivery_state(root, plan)
    assert_accepted(root, state)
    incremental = parent != plan and bool(tdd_tasks(root, plan / 'plan.md'))
    if incremental:
        recover_correction_base(root, parent, plan, state, role)
    base = state['prs'][role]['headRefOid'] if incremental else state['start']
    publication_base = state.get('publication_base')
    if publication_base and publication_base['role'] == role:
        base = publication_base['head']
    require(role in ('draft', 'colleague'), 'invalid delivery destination')
    progress(f'Preparing logical {role} commits.')
    reconcile_verification(root, parent, state)
    specification = preparation_specification(root, parent, plan, state)
    previous = state.get('preparation')
    if previous and previous.get('specification') != specification:
        publication = preparation_publication_started(root, state)
        # Legacy publication resumes its already approved history; never replay a pushed head.
        if (publication and previous.get('complete') and
                ('specification' not in previous or
                 {k: v for k, v in previous['specification'].items() if k != 'verification'} ==
                 {k: v for k, v in specification.items() if k != 'verification'})):
            require(git(root, 'rev-parse', previous['head'] + '^{tree}') == state['accepted']['tree'],
                    'published preparation content differs from accepted content; recover publication first')
        else:
            require(not publication, 'published or pending publication history requires recovery before preparation can change')
            state.setdefault('preparations', []).append(previous)
            state['preparation'] = previous = None
    store_delivery(root, parent, state)
    if previous and previous.get('complete'):
        require(previous['role'] == role, 'another preparation is pending')
        directory = worktree_path(root, previous['path'], parent)
        require(git(directory, 'rev-parse', 'HEAD') == previous['head'] and not git(directory, 'status', '--porcelain'), 'prepared history changed')
        if previous.get('review'):
            try:
                prepared_pr_summary(root, parent, state)
            except Invalid:
                previous.setdefault('review_history', []).append(previous['review'])
                previous['review'] = None
                store_delivery(root, parent, state)
        progress(f'Resuming prepared {role} history: {directory}')
        return str(directory)
    if previous:
        # Retain failed worktrees; restart native replay from immutable task commits.
        state.setdefault('preparations', []).append(previous)
    kept = setup_kept_paths(root)
    directory = new_worktree(root, parent, role)
    prep = {'role': role, 'path': str(directory), 'head': base, 'base': base, 'source_head': state['accepted']['head'], 'verified': [], 'review': None, 'complete': False, 'specification': specification}
    state['preparation'] = prep
    state['pending'] = {'operation': 'compact', 'role': role, 'path': str(directory)}
    store_delivery(root, parent, state)
    directory.parent.mkdir(parents=True, exist_ok=True)
    git(root, 'worktree', 'add', '--detach', str(directory), base)
    plans = specification['scope'] if incremental else []
    outline = specification['outline']
    seen = set()
    for index, group in enumerate(outline):
        group_id = f'C{index + 1:03d}'
        progress(f'Preparing group {index + 1}/{len(outline)}: {group["title"]}')
        commits = [c for c in state['commits'] if c['group'] in group['sources'] and not c['empty'] and (not incremental or c['plan'] in plans)]
        if publication_base and publication_base['role'] == role:
            published = set(git(root, 'rev-list', publication_base['source_head']).splitlines())
            commits = [c for c in commits if c['head'] not in published]
        integration = None
        for commit in commits:
            if commit['head'] in seen:
                continue
            seen.add(commit['head'])
            record = integration_record(state, Path(commit['plan']))
            if record and record['task'] == commit['task']:
                integration_evidence(root, record)
                require(len(commits) == 1 and record['phase'] == 'completed' and
                        record.get('approved') == integration_identity(record) and
                        git(root, 'rev-parse', commit['head'] + '^{tree}') == record['tree'] and
                        record['head'] == commit['head'] and
                        git(root, 'rev-list', '--parents', '-n', '1', commit['head']).split() ==
                        [commit['head'], record['feature'], record['base']], 'integration history identity changed')
                require(git(directory, 'write-tree') == git(root, 'rev-parse', record['feature'] + '^{tree}'),
                        'prepared feature tree differs at integration boundary')
                integration = record
                subprocess.run(['git', 'merge', '--no-commit', '--no-ff', record['base']],
                                        cwd=directory, capture_output=True)
                require(merge_head(directory) == record['base'], 'prepared integration parents changed')
                git(directory, 'read-tree', '--reset', '-u', record['tree'])
            else:
                git(directory, 'cherry-pick', '--no-commit', commit['head'])
        expected_tree = git(directory, 'write-tree')
        evidence = parent / 'preparation' / f'{directory.name}-{group_id}.log'
        safe(root, evidence).parent.mkdir(parents=True, exist_ok=True)
        command, status = '', 130
        setup_diagnostic = {}
        log = open(safe(root, evidence), 'xb')
        try:
            with log:
                source_before_commit = checkout_identity(root)
                prior_head = git(directory, 'rev-parse', 'HEAD')
                expected_source = source_content(directory)
                expected_index = run(directory, 'git', 'ls-files', '--stage', '-v', '-z')
                empty = integration is None and expected_tree == git(directory, 'rev-parse', 'HEAD^{tree}')
                if not empty:
                    git(directory, 'commit', '-m', group['title'])
                prep['head'] = git(directory, 'rev-parse', 'HEAD')
                store_delivery(root, parent, state)
                require(source_before_commit == checkout_identity(root) and
                        (prep['head'] == prior_head if empty else
                         git(directory, 'rev-list', '--parents', '-n', '1', 'HEAD').split() == [prep['head'], prior_head] + ([integration['base']] if integration else [])) and
                        run(directory, 'git', 'ls-files', '--stage', '-v', '-z') == expected_index and
                        git(directory, 'rev-parse', 'HEAD^{tree}') == expected_tree and
                        git(directory, 'write-tree') == expected_tree and
                        source_content(directory) == expected_source and
                        not git(directory, 'status', '--porcelain'), 'commit hook changed intended snapshot')
                # Each group's checks start like a fresh worktree: ignored build output of earlier groups
                # (stale classes, renamed migrations) can fail or falsely pass them. Setup restores dependencies;
                # paths it declares in worktree_setup_keep (such as node_modules) stay for it to reuse.
                git(directory, 'clean', '-fdXq', *(f'--exclude=!/{path}' for path in kept))
                before = [checkout_identity(checkout) for checkout in (root, directory)]
                worktree_setup(root, plan, directory, setup_diagnostic)
                setup_diagnostic = {}
                commands = dict.fromkeys(command for source in group['sources'] for command in specification['checks'][source])
                def check(command):
                    status = verify_command(directory, command, log, evidence)
                    require(before == [checkout_identity(checkout) for checkout in (root, directory)],
                            'verification changed HEAD, index, or source content')
                    return status

                def note(text):
                    log.write((text + '\n').encode())
                    log.flush()
                    progress(text)

                for command in commands:
                    status = 130
                    status = check(command)
                    if status:
                        # A flaky check should not cost a Mort regroup: rerun it once, keeping both results.
                        first_status, status = status, 130
                        note(f'Check failed (exit status {first_status}); rerunning it once before regrouping: {command}')
                        status = check(command)
                        note(f'Rerun passed; the first run failed (exit status {first_status}): {command}' if status == 0 else
                             f'Rerun failed (exit status {status}); the first run failed (exit status {first_status}): {command}')
                    if status:
                        raise Invalid(f'intermediate verification failed twice (exit status {first_status}, then {status}): {command}; retained {directory}, evidence {evidence}')
        except (Invalid, OSError, KeyboardInterrupt):
            evidence.chmod(0o444)
            prep['failure'] = setup_diagnostic or {'command': command, 'exit_status': status, 'evidence': str(evidence)}
            store_delivery(root, parent, state)
            raise
        finally:
            if evidence.exists():
                evidence.chmod(0o444)
        prep['verified'].append({'group': group_id, 'title': group['title'], 'head': prep['head'], 'empty': empty, 'evidence': str(evidence), 'hash': digest(read(root, evidence))})
        store_delivery(root, parent, state)
    require(git(directory, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'compaction changed accepted content; publication blocked')
    prep['complete'] = True
    if state.get('blocker_phase') == 'environment':
        state.pop('blocker', None)
        state.pop('blocker_phase', None)
    state['pending'] = None
    store_delivery(root, parent, state)
    return str(directory)


def preparation_review(root, plan, report):
    parent, state = delivery_state(root, plan)
    prep = state['preparation']
    require(prep['complete'], 'all preparation checks must pass before history approval')
    require(report_fields(root, report)[0] == 'approve', 'Clover must approve compact history')
    require(read(root, report).decode().startswith('# Clover history review\n'), 'history review identity mismatch')
    directory = worktree_path(root, prep['path'], parent)
    require(git(directory, 'rev-parse', 'HEAD') == prep['head'], 'compact head changed during review')
    require(git(directory, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'compact content changed during review')
    require(not git(directory, 'status', '--porcelain'), 'compact source changed during review')
    report_pr_summary(root, report)
    prep['review'] = {'path': report, 'hash': digest(read(root, report)),
                      'head': prep['head'], 'contract_hash': digest(current_contract(root, parent))}
    store_delivery(root, parent, state)


def push_head(root, parent, state, branch, head, *, correction_base=None):
    delivery_open(root, parent)
    require(git(root, 'remote', 'get-url', 'origin') == state['remote'], 'origin changed since planning')
    state['pending'] = {'operation': 'push', 'branch': branch, 'head': head}
    store_delivery(root, parent, state)
    progress(f'Publishing branch: {branch}')
    remote = run(root, 'git', 'ls-remote', '--heads', 'origin', f'refs/heads/{branch}').decode().split()
    if correction_base is not None:
        require(remote and remote[0] in (correction_base, head), 'unexpected remote correction head; retained history preserved')
    if not remote or remote[0] != head:
        git(root, 'push', 'origin', f'{head}:refs/heads/{branch}')
    remote = run(root, 'git', 'ls-remote', '--heads', 'origin', f'refs/heads/{branch}').decode().split()
    require(remote and remote[0] == head, 'remote branch did not retain intended head')
    if correction_base is None:
        state['pending'] = None
        store_delivery(root, parent, state)


def publish_pr(root, plan, role):
    parent, state = delivery_open(root, plan)
    assert_accepted(root, state)
    if role in state['prs'] and not state.get('preparation'):
        require(state['prs'][role]['headRefOid'] == state['accepted']['head'], 'published PR differs from accepted revision')
        compatibility_barrier(root, plan, state['accepted']['head'])
        return state['prs'][role]['url']
    prep = state['preparation']
    require(prep['complete'] and prep['role'] == role and prep['review'], 'verified compact history approval is missing')
    require(digest(read(root, prep['review']['path'])) == prep['review']['hash'], 'history approval was modified')
    directory, head = worktree_path(root, prep['path'], parent), prep['head']
    require(git(directory, 'rev-parse', 'HEAD') == head and not git(directory, 'status', '--porcelain'), 'prepared history changed')
    require(git(directory, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'prepared tree mismatch')
    if head == prep['base']:
        state.update(stage='no-changes', pending=None)
        store_delivery(root, parent, state)
        return 'No changes to publish.'
    compatibility_barrier(root, plan, head)
    describe_pr(root, parent, state)
    branch = state['branches'][role]
    exists = subprocess.run(['git', 'show-ref', '--verify', '--quiet', f'refs/heads/{branch}'], cwd=root).returncode == 0
    if exists:
        previous = git(root, 'rev-parse', branch)
        if previous != head and (state.get('publication_base') or {}).get('head') == previous:
            git(root, 'merge-base', '--is-ancestor', previous, head)
            git(root, 'update-ref', f'refs/heads/{branch}', head, previous)
        else:
            require(previous == head, 'delivery branch already points to another snapshot')
    else:
        git(root, 'branch', branch, head)
    push_head(root, parent, state, branch, head)
    state['pending'] = {'operation': 'create-pr', 'role': role, 'branch': branch, 'head': head}
    store_delivery(root, parent, state)
    progress(f'Publishing {role} pull request.')
    matches = gh_json(root, state, 'pr', 'list', '--state', 'all', '--base', state['base'], '--head', branch,
                      '--json', 'number,url,headRefOid,state,isDraft', '--limit', '100')
    require(len(matches) <= 1, 'multiple PRs for the delivery branch; inspect before resuming')
    if not matches:
        title = re.search(r'^# (.+)$', read(root, parent / 'plan.md').decode(), re.M)[1]
        body = read(root, parent / 'pr-description.md')
        require(body.strip(), 'compact PR description is missing')
        gh(root, state, 'pr', 'create', '--draft', '--base', state['base'], '--head', branch,
           '--title', title, '--body-file', str(parent / 'pr-description.md'))
        matches = gh_json(root, state, 'pr', 'list', '--state', 'all', '--base', state['base'], '--head', branch,
                          '--json', 'number,url,headRefOid,state,isDraft', '--limit', '100')
    require(len(matches) == 1 and matches[0]['headRefOid'] == head and matches[0]['state'] == 'OPEN', 'PR does not match intended open snapshot')
    gh(root, state, 'pr', 'edit', str(matches[0]['number']), '--body-file', str(parent / 'pr-description.md'))
    state['prs'][role] = matches[0]
    state.pop('publication_base', None)
    state['pending'] = None
    state['stage'] = 'author-review' if role == 'draft' else 'colleague-preparation'
    store_delivery(root, parent, state)
    return matches[0]['url']


def activate_published_branch(root, plan, role):
    parent, state = delivery_state(root, plan)
    if not state.get('preparation'):
        require(state.get('active_role') == role, 'published branch activation is missing')
        assert_accepted(root, state)
        return
    prep = state['preparation']
    require(role in state['prs'] and prep['role'] == role, 'published preparation is missing')
    directory = worktree_path(root, prep['path'], parent, missing=True)
    require(git(root, 'rev-parse', 'HEAD') in (state['accepted']['head'], prep['head']), 'source HEAD changed before branch activation')
    require(not git(root, 'status', '--porcelain'), 'working tree changed before branch activation')
    # Remove only a clean controller-owned worktree; never reset either published branch.
    if directory.exists():
        require(git(directory, 'rev-parse', 'HEAD') == prep['head'] and not git(directory, 'status', '--porcelain'), 'prepared worktree changed')
        git(root, 'worktree', 'remove', str(directory))
    git(root, 'switch', state['branches'][role])
    require(git(root, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'published source mismatch')
    state['accepted']['head'] = prep['head']
    state['working'] = {'head': prep['head'], 'refs': git(root, 'show-ref'), 'source': capture_source(root, parent)}
    state['working']['content'] = state['working']['source']['content']
    state['active_role'] = role
    state.setdefault('preparations', []).append(prep)
    state['preparation'] = None
    store_delivery(root, parent, state)



PR_FIELDS = ('GOAL', 'SOLUTION', 'VALIDATION', 'LIMITATIONS')


def validate_pr_summary(values):
    require(len(values) == 4 and all(value.strip() and '\n' not in value for value in values),
            'PR summary requires four nonempty single-line fields')
    require(all(value.strip().lower() != 'none' for value in values[:3]), 'PR summary requires goal, solution and validation')
    counts = [0 if value == 'none' else len(value.split()) for value in values]
    require(sum(counts) <= 150, f'PR summary exceeds 150 words: {sum(counts)} ('
            + ', '.join(f'{field.lower()} {count}' for field, count in zip(PR_FIELDS, counts)) + ')')
    return dict(zip(PR_FIELDS, values))


def report_pr_summary(root, report):
    text = read(root, report).decode()
    values = []
    for field in PR_FIELDS:
        matches = re.findall(rf'^LEMURS_PR_{field}: ([^\n]*)$', text, re.M)
        require(len(matches) == 1, f'PR summary requires one LEMURS_PR_{field}')
        values.append(matches[0])
    return validate_pr_summary(values)


def prepared_pr_summary(root, plan, state):
    prep = state.get('preparation') or {}
    review = prep.get('review') or {}
    require(review.get('contract_hash') == digest(current_contract(root, plan)), 'PR summary needs history review for the current contract')
    require(review.get('head') == prep.get('head'), 'PR summary prepared head changed')
    require(digest(read(root, review['path'])) == review['hash'], 'history approval was modified')
    return report_pr_summary(root, review['path'])


def describe_pr(root, plan, state):
    summary = prepared_pr_summary(root, plan, state)
    body = '\n\n'.join(f"## {field.title()}\n\n{summary[field]}" for field in PR_FIELDS
                       if field != 'LIMITATIONS' or summary[field] != 'none')
    role = state['preparation']['role']
    other = 'colleague' if role == 'draft' else 'draft'
    if other in state.get('prs', {}):
        body += f"\n\nRelated {'author draft' if other == 'draft' else 'colleague PR'}: {state['prs'][other]['url']}"
    atomic(root, plan / 'pr-description.md', (body + '\n').encode())


def grouping_candidate(root, plan):
    parent, state = delivery_state(root, plan)
    require_unpublished_preparation(root, state)
    outline = preparation_specification(root, parent, plan, state)['outline']
    path = parent / 'grouping-candidate.json'
    atomic(root, path, (canonical(outline) + '\n').encode())
    return str(path)


def validate_outline(proposed, sources):
    require(isinstance(proposed, list) and proposed, 'grouping must be a nonempty list')
    actual = []
    for item in proposed:
        require(isinstance(item, dict) and set(item) == {'title', 'sources'} and
                isinstance(item['title'], str) and item['title'].strip() and not any(c in item['title'] for c in '\r\n'),
                'invalid logical commit title')
        require(isinstance(item['sources'], list) and item['sources'] and all(isinstance(s, str) for s in item['sources']),
                'logical commits must include planned groups')
        actual += item['sources']
    require(sorted(actual) == sorted(sources), 'grouping must preserve every planned group and its verification exactly once')


def apply_grouping(root, plan):
    parent, state = delivery_state(root, plan)
    require_unpublished_preparation(root, state)
    proposed = json.loads(read(root, parent / 'grouping-candidate.json'))
    specification = preparation_specification(root, parent, plan, state)
    validate_outline(proposed, specification['checks'])
    integration_boundaries(state, proposed)
    if not (state.get('preparation') or {}).get('complete'):
        current = specification['outline']
        require([sorted(g['sources']) for g in proposed] != [sorted(g['sources']) for g in current],
                'failed preparation requires a change to group membership or order; title-only or unchanged grouping cannot repair it')
    if state.get('preparation'):
        state.setdefault('preparations', []).append(state['preparation'])
    atomic(root, parent / 'history/groupings' / f'{uuid.uuid4().hex}.json', (canonical(proposed) + '\n').encode(), immutable=True)
    if specification['scope'] != 'delivery' and state.get('grouping_scope', 'delivery') == 'delivery':
        state['delivery_grouping'] = state.get('grouping')
    state.update(grouping=proposed, grouping_scope=specification['scope'], preparation=None)
    store_delivery(root, parent, state)


def preparation_context(root, plan):
    parent, state = delivery_state(root, plan)
    if state.get('preparation'):
        state['preparation']['path'] = str(worktree_path(root, state['preparation']['path'], parent, missing=True))
    prep = state.get('preparation')
    specification = preparation_specification(root, parent, plan, state)
    context = canonical({'accepted': state['accepted'], 'preparation': prep, 'groups': state['groups'], 'specification': specification,
                         'verification_contributions': verification_contributions(root, parent, state),
                         'history_decision': history_decision(root, state),
                         'compatibility': state.get('compatibility'),
                         'base_integrations': [r['base_integration'] for r in state.get('rounds', []) if r.get('base_integration')]})
    if not prep or not prep.get('complete'):
        return context
    retained = {}
    for scope, prepared in [('historical', item) for item in state.get('preparations', [])] + [('current', prep)]:
        for item in prepared.get('verified', []):
            path = safe(root, item['evidence'])
            require(path.is_file(), f'missing source: {path}')
            retained[str(path)] = dict(item, evidence=str(path), scope=scope)
    comparison = shlex.join(['git', '-C', str(root), 'diff', '--no-ext-diff', '--no-textconv',
                             state['start'], prep['head'], '--'])
    integrations = '\n'.join(integration_context(root, parent.with_name(r['plan']))
                             for r in state.get('rounds', []) if r.get('base_integration'))
    return (context + '\n' + integrations + '\n--- Current approved delivery contract ---\n' + current_contract(root, parent).decode()
            + f"\n--- Complete feature diff: {state['start']}..{prep['head']} ---\n"
            + f'Repository: {root}\nInspect exact range: {comparison}\n'
            + '\n--- Retained verification evidence ---\n' + canonical(list(retained.values())))



def is_collaborator(root, state, username):
    # Unlike listing organization collaborators, this endpoint only requires push access.
    endpoint = f"repos/{state['repository']}/collaborators/{quote(username, safe='')}"
    result = subprocess.run(['gh', 'api', endpoint, '--include', '--silent'], cwd=root, capture_output=True)
    codes = re.findall(rb'^HTTP/\S+\s+(\d{3})\b', result.stdout, re.M)
    if codes and codes[-1] == b'404':
        return False
    require(result.returncode == 0 and codes and codes[-1] == b'204',
            f"cannot verify collaborator {username}: {result.stderr.decode(errors='replace').strip() or 'unexpected GitHub response'}")
    return True


def feedback(root, plan):
    parent, state = delivery_state(root, plan)
    role = state.get('active_role', 'draft')
    require(role in state['prs'], 'there is no published PR to review')
    number = state['prs'][role]['number']
    collaborators = {}
    entries, submitted = [], set()
    for kind, endpoint in [('review', f'pulls/{number}/reviews'), ('inline', f'pulls/{number}/comments'), ('comment', f'issues/{number}/comments')]:
        for item in api(root, state, endpoint, paginate=True):
            if kind == 'review' and item.get('submitted_at'):
                submitted.add(item['id'])
            if kind == 'inline' and item.get('pull_request_review_id') not in submitted:
                continue
            user = item.get('user') or {}
            if user.get('type') == 'Bot' or not user.get('login') or (kind == 'review' and not item.get('submitted_at')):
                continue
            if user['login'] != state['author']:
                if role != 'colleague':
                    continue
                if user['login'] not in collaborators:
                    collaborators[user['login']] = is_collaborator(root, state, user['login'])
                if not collaborators[user['login']]:
                    continue
            entry = {'id': f'{number}:{kind}:{item["id"]}', 'body': item.get('body') or '', 'author': user['login'],
                     'url': item.get('html_url'), 'path': item.get('path'), 'line': item.get('line'), 'commit': item.get('commit_id'), 'state': item.get('state')}
            entry['hash'] = digest(canonical([entry['id'], entry['author'], entry['body']]).encode())
            if entry['body'].strip() and state['feedback'].get(entry['id']) != entry['hash']:
                entries.append(entry)
    return entries


def pr_review_inputs(root, plan):
    parent, state = delivery_open(root, plan, revision=True)
    require(state['stage'] in ('author-review', 'colleague-review', 'corrections'),
            'PR review requires a published delivery; resume interrupted implementation or publication first')
    require(not state.get('pending') or state['pending']['operation'] == 'feedback-plan',
            'recover interrupted publication before PR review')
    require(all(r['status'] in ('planning', 'completed', 'noop', 'superseded', 'preparation-only') or
                (r['status'] == 'active' and re.search(r'^status: completed$',
                 read(root, parent.with_name(r['plan']) / 'plan.md').decode(), re.M)) for r in state['rounds']),
            'resume activated corrections before PR review')
    role = state.get('active_role')
    require(role in ('draft', 'colleague') and role in state['prs'], 'PR review requires an existing delivery PR')
    pr = state['prs'][role]
    remote = gh_json(root, state, 'pr', 'view', str(pr['number']), '--json', 'headRefOid,state,baseRefName')
    require(remote['state'] == 'OPEN' and remote['baseRefName'] == state['base'], 'PR review requires the open recorded PR')
    published = remote['headRefOid']
    require(published == pr['headRefOid'],
            'review PR head differs from recorded source; recover delivery before review')
    head = state['accepted']['head']
    require_unpublished_preparation(root, state)
    recovery = None
    if head != published:
        git(root, 'merge-base', '--is-ancestor', published, head)
        require(git(root, 'rev-parse', 'refs/heads/' + state['branches'][role]) == head,
                'accepted local branch changed; recover delivery before review')
        if git(root, 'branch', '--show-current') == state['branches'][role]:
            require(not git(root, 'status', '--porcelain'), 'unexplained working tree changes block history recovery')
        round = state['rounds'][-1] if state['rounds'] else {}
        require(round.get('status') in ('planning', 'active', 'preparation-only'), 'unpublished corrections need a recorded recovery round')
        owners = list(dict.fromkeys(round.get('carried', []) + ([round['plan']] if round['status'] == 'active' else [])))
        commits = [c for c in state['commits'] if c['plan'] in owners]
        require(set(git(root, 'rev-list', published + '..' + head).splitlines()) ==
                {c['head'] for c in commits if not c['empty']}, 'unexplained unpublished correction commits')
        require(owners and state['accepted']['plan'] in owners, 'accepted corrections are not carried by the pending round')
        recovery = {'plan': round['plan'], 'owners': owners, 'commits': commits,
                    'accepted': state['accepted'], 'contributions': verification_contributions(root, parent, state),
                    'blocker': state.get('blocker'), 'preparation': state.get('preparation')}
        child = parent.with_name(round['plan'])
        paths = [child / 'plan.md', child / 'feedback.json']
        paths += list((child / 'feedback-candidate').glob('*'))
        paths += list((child / 'history/revisions').rglob('*'))
        recovery['evidence'] = {str(p): digest(read(root, p)) for p in paths if p.is_file()}
    session = safe(root, parent / 'revision-session.json')
    if session.exists():
        require(recovery, 'pending delivery revision requires unpublished approved corrections for PR review')
        value = load(root, session)
        require(value['plan'] == recovery['plan'] and value['source'] == selected_source(root, parent.with_name(value['plan'])) and
                value['tree'] == state['accepted']['tree'] and value['contract_hash'] == digest(current_contract(root, parent)),
                'pending revision source or contract changed')
        require(digest(read(root, value['baseline']['path'])) == value['baseline']['hash'], 'revision baseline changed')
        paths = [session, Path(value['baseline']['path'])]
        child = parent.with_name(value['plan'])
        paths += [p for p in Path(value['directory']).rglob('*') if p.is_file()]
        paths += [p for p in (child / 'revision.md', child / 'revision-decision.txt', child / 'plan.md') if p.exists()]
        recovery['revision'] = {'session': value, 'files': {str(p): digest(read(root, p)) for p in paths}}
    tree = git(root, 'rev-parse', head + '^{tree}')
    require(tree == state['accepted']['tree'], 'recorded PR source tree differs from accepted implementation')
    accepted_status(root, state, head)
    guidance = {str(path): digest(read(root, path)) for path in
                [root / '.lemurs/instructions.md', root / '.lemurs/config'] if path.exists()}
    instructions = Path(os.environ.get('LEMURS_INSTRUCTIONS_DIR') or Path(__file__).resolve().parent.parent / 'instructions').resolve()
    for name in ('principles.md', 'maurice.md', 'plan.md', 'pr-review.md'):
        require((instructions / name).is_file(), f'missing PR review instructions: {instructions / name}')
    for path in sorted(instructions.glob('*.md')):
        guidance[str(path)] = digest(path.read_bytes())
    entries = feedback(root, parent)
    for round in state['rounds']:
        if round['status'] == 'planning':
            entries.extend(e for e in round['feedback'] if e['id'].startswith(('guidance:', 'preparation:')))
    return {'source': {'head': head, 'tree': tree, 'execution': parent.name},
            'published': published, 'recovery': recovery,
            'repository': state['repository'], 'base': state['base'], 'start': state['start'],
            'number': pr['number'], 'role': role,
            'contract': digest(current_contract(root, parent)), 'guidance': guidance,
            'feedback': entries, 'decisions': decision_evidence(root, parent)}


def pr_review_check(root, parent, review):
    now = pr_review_inputs(root, parent)
    before = review['inputs']
    directory = Path(review['directory'])
    require(json.loads(read(root, directory / 'inputs.json')) == before and
            digest(read(root, directory / 'baseline.md')) == before['contract'],
            'retained PR review inputs changed; preserve evidence for investigation')
    guidance = dict(before['guidance'])
    if 'approved_instructions' in review:
        guidance[str(root / '.lemurs/instructions.md')] = review['approved_instructions']
    require(now['guidance'] == guidance and all(now[k] == before[k] for k in before if k not in ('guidance', 'feedback')),
            'PR review approval is stale (head, contract, or guidance); reopen with --review')
    comments = {e['id']: e['hash'] for e in now['feedback']}
    require(all(comments.get(e['id']) == e['hash'] for e in before['feedback']),
            'included PR comments changed; reopen with --review')
    for path, expected in review.get('files', {}).items():
        require(digest(read(root, path)) == expected, 'retained PR review evidence changed; preserve it for investigation')


def history_decision(root, state):
    review = state.get('history_decision')
    if not review:
        return None
    directory = Path(review['directory'])
    require(json.loads(read(root, directory / 'inputs.json')) == review['inputs'], 'history decision inputs changed')
    require(digest(read(root, directory / 'baseline.md')) == review['inputs']['contract'], 'history decision contract changed')
    for path, expected in review['files'].items():
        require(digest(read(root, path)) == expected, 'history decision evidence changed')
    report = review['confirmation']
    require(digest(read(root, report['path'])) == report['hash'], 'history feedback approval changed')
    return {'inputs': review['inputs'], 'decision': json.loads(read(root, directory / 'result.json')),
            'summary': read(root, directory / 'summary.md').decode(), 'confirmation': report}


def resolve_history_revision(root, parent, state):
    if (state.get('pending') or {}).get('operation') != 'history-resolve':
        return
    history_decision(root, state)
    revision = state['history_decision']['inputs']['recovery'].get('revision')
    if revision:
        session = parent / 'revision-session.json'
        if session.exists():
            require(load(root, session) == revision['session'], 'pending history revision changed')
        value = revision['session']
        for path, expected in revision['files'].items():
            if Path(path) != session:
                require(digest(read(root, path)) == expected, 'pending history revision evidence changed')
        atomic(root, Path(value['directory']) / 'outcome.json',
               (canonical({'format': FORMAT, 'action': 'history', 'review': state['history_decision']['directory']}) + '\n').encode(), immutable=True)
        if session.exists():
            session.unlink()
    state['pending'] = None
    store_delivery(root, parent, state)


def pr_review(root, plan, operation, provider_status='0', session=None, session_hash=None, owner=None):
    parent, state = delivery_state(root, plan)
    if operation in ('guard', 'consume'):
        resolve_history_revision(root, parent, state)
    review = state.get('pr_review')
    if operation == 'checkout':
        return digest(canonical(source_content(root)).encode())
    if operation in ('guard', 'handoff'):
        if review and review['status'] not in ('closed', 'abandoned', 'consumed'):
            require(operation != 'handoff' and review['status'] == 'approved', 'pending PR review; execute approved changes with --fix or approve/abandon with --review')
            pr_review_check(root, parent, review)
        return ''
    if operation == 'begin':
        inputs = pr_review_inputs(root, parent)
        directory = parent / 'history' / ('pr-review-' + uuid.uuid4().hex)
        candidate = directory / 'candidate'
        child = next_correction(root, parent, state)[1]
        created = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        atomic(root, directory / 'baseline.md', current_contract(root, parent), immutable=True)
        atomic(root, directory / 'inputs.json', (canonical(inputs) + '\n').encode(), immutable=True)
        files = {}
        recovery = inputs.get('recovery') or {}
        for path, expected in {**recovery.get('evidence', {}), **recovery.get('revision', {}).get('files', {})}.items():
            data = read(root, path)
            require(digest(data) == expected, 'history recovery evidence changed during capture')
            retained = directory / 'recovery-inputs' / Path(path).relative_to(root)
            atomic(root, retained, data, immutable=True)
            files[str(retained)] = expected
        atomic(root, candidate / 'revision.md', correction_template(root, parent, child, state, created))
        atomic(root, candidate / 'contract.md', current_contract(root, parent))
        atomic(root, candidate / 'classification.json', b'{"actionable":[],"ignored":[],"lessons":[]}\n')
        if review:
            for path, expected in review.get('files', {}).items():
                require(digest(read(root, path)) == expected, 'retained PR review evidence changed; investigate before reopening')
            for name in ('revision.md', 'contract.md', 'classification.json', 'summary.md', 'result.json'):
                previous = safe(root, Path(review['directory']) / 'candidate' / name)
                if previous.exists():
                    atomic(root, directory / ('previous-' + name), read(root, previous), immutable=True)
            atomic(root, directory / 'previous.json', (canonical(review) + '\n').encode(), immutable=True)
        # Existing unresolved feedback and guidance decisions remain evidence for this meeting.
        for round in state['rounds']:
            if round['status'] == 'planning':
                previous = safe(root, f".lemurs/plans/{round['plan']}")
                context = feedback_meeting_context(root, previous, round)
                for name in ('revision.md', 'summary.md', 'result.txt', 'classification.json'):
                    path = previous / 'feedback-candidate' / name
                    if safe(root, path).exists():
                        context += f'\n--- Retained {path} ---\n' + read(root, path).decode()
                atomic(root, directory / 'feedback-context.md', context.encode(), immutable=True)
        review = {'status': 'unfinished', 'directory': str(directory), 'inputs': inputs,
                  'plan': child.name, 'created': created, 'files': files}
        state['pr_review'] = review
        store_delivery(root, parent, state)
        return str(directory)
    if not review and operation == 'consume':
        return ''
    require(review, 'no retained PR review')
    directory = Path(review['directory'])
    candidate = directory / 'candidate'
    if operation == 'save':
        require(review['status'] == 'unfinished', 'reopen with --review before saving another proposal')
        if session:
            review['instruction_candidate'] = str(Path(session) / 'candidate.md')
        files = dict(review.get('files', {}))
        for name in ('revision.md', 'contract.md', 'classification.json', 'summary.md', 'result.json'):
            path = candidate / name
            if safe(root, path).exists():
                data = read(root, path)
                atomic(root, directory / name, data, immutable=True)
                files[str(directory / name)] = digest(data)
        review['files'] = files
        review['provider_status'] = provider_status
        store_delivery(root, parent, state)
        pr_review_check(root, parent, review)
        require(provider_status == '0', 'PR review provider failed; discussion retained; reopen with --review')
        result = json.loads(read(root, directory / 'result.json'))
        outcome = result.get('outcome')
        require(outcome in ('approved', 'none', 'history', 'unfinished', 'abandon'), 'invalid PR review outcome')
        require(read(root, directory / 'summary.md').strip(), 'PR review requires assessment, evidence, and decisions')
        if outcome in ('approved', 'none', 'history'):
            before = current_contract(root, parent).decode()
            after = read(root, directory / 'contract.md').decode()
            pattern = r'^## (Goal|Scope|Acceptance Criteria|Decisions)\n.*?(?=^## |\Z)'
            require(re.sub(pattern, '', before, flags=re.M | re.S) == re.sub(pattern, '', after, flags=re.M | re.S),
                    'PR review cannot rewrite completed tasks or contract metadata')
            value = json.loads(read(root, directory / 'classification.json'))
            require(set(value) == {'actionable', 'ignored', 'lessons'} and all(isinstance(v, list) for v in value.values()),
                    'invalid PR review classification')
            ids = [e['id'] for e in review['inputs']['feedback']]
            require(sorted(value['actionable'] + value['ignored']) == sorted(ids), 'classify each captured comment exactly once')
            proposed = read(root, directory / 'revision.md').decode()
            require(design_section(proposed) == design_section(after), 'correction proposal must preserve approved Design')
            design_bundle(root, parent, proposed)
            for key, expected in [('name', review['plan']), ('status', 'draft'), ('created', review['created'])]:
                require(re.findall(rf'^{key}: (.+)$', proposed, re.M) == [expected], 'PR review changed correction metadata')
            for section in ('Goal', 'Acceptance Criteria', 'Scope'):
                pattern = rf'^## {section}\n(.*?)(?=^## |\Z)'
                contract_section = re.search(pattern, after, re.M | re.S)
                proposal_section = re.search(pattern, proposed, re.M | re.S)
                require(contract_section and proposal_section and contract_section[1].strip() == proposal_section[1].strip(),
                        'correction proposal must match the explicitly approved contract')
            if outcome == 'approved':
                tasks = tdd_tasks(root, directory / 'revision.md')
                require(tasks and all(t['state'] == 'pending' for t in tasks.values()), 'corrective tasks must start pending')
                covered = set(' '.join(link for t in tasks.values() for link in re.findall(r'^- Feedback: (.+)$', t['body'], re.M)).split())
                require(set(value['actionable']) <= covered <= set(ids), 'link every actionable comment to a corrective task')
            require(isinstance(result.get('approval'), str) and result['approval'].strip(), 'missing explicit user decision')
            require(not re.search(r'^## Open Questions\s*$', read(root, directory / 'revision.md').decode(), re.M),
                    'unresolved consequential questions require --review')
        if outcome in ('none', 'history'):
            require(read(root, directory / 'contract.md') == current_contract(root, parent), 'no-change review cannot revise the contract')
            value = json.loads(read(root, directory / 'classification.json'))
            require(not value['actionable'] and not value['lessons'], 'no-change review contains proposed corrections')
        if outcome == 'history':
            recovery = review['inputs']['recovery']
            require(recovery, 'history recovery requires recorded unpublished corrections')
            contributions = recovery['contributions']
            correction_sources = {g['id'] for name in recovery['owners'] for g in contributions[name]['groups']}
            delivery_sources = {g['id'] for owner in contributions.values() for g in owner['groups']}
            validate_outline(result.get('correction'), correction_sources)
            validate_outline(result.get('delivery'), delivery_sources)
            require(result.get('combine') is True, 'history recovery needs explicit acceptance of combined history')
        elif review['inputs']['recovery'] and outcome in ('approved', 'none'):
            raise Invalid('unpublished corrections require history recovery; unresolved implementation must use the existing correction or revision commands')
        if session and outcome in ('approved', 'none', 'history'):
            private = str(root / '.lemurs/instructions.md')
            original = review['inputs']['guidance'][private]
            approved = result.get('instructions_sha256', original)
            require(digest(read(root, Path(session) / 'candidate.md', limit=None)) == approved,
                    'instruction candidate changed after approval')
            if approved != original:
                instruction_proposal_publish(root, session, session_hash, owner, approved)
                review['approved_instructions'] = approved
            pr_review_check(root, parent, review)
        if not review['inputs']['recovery'] and (outcome == 'abandon' or (outcome == 'none' and not review['inputs']['feedback'])):
            for round in state['rounds']:
                if round['status'] == 'planning':
                    round['status'] = 'superseded'
            recovery = state.get('guidance_revalidation')
            if recovery and recovery['status'] == 'correction':
                recovery['status'] = 'reviewing'
                approval_invalidate(root, parent.with_name(state['accepted']['plan']))
            state['pending'] = None
            state['stage'] = 'author-review' if review['inputs']['role'] == 'draft' else 'colleague-review'
        review['action'] = 'history' if outcome == 'history' else 'proposed' if outcome == 'approved' else 'none'
        review['status'] = {'history': 'approved', 'abandon': 'abandoned', 'none': 'approved' if review['inputs']['feedback'] else 'closed'}.get(outcome, outcome)
        store_delivery(root, parent, state)
        return review['status']
    require(operation in ('consume', 'history-context', 'history-approve'), 'unknown PR review operation')
    if review['status'] in ('closed', 'abandoned', 'consumed'):
        return ''
    require(review['status'] == 'approved', 'unfinished PR review; reopen with --review')
    pr_review_check(root, parent, review)
    if review['action'] == 'history':
        recovery = review['inputs']['recovery']
        if operation == 'consume':
            return recovery['plan']
        if operation == 'history-context':
            return f'Read retained inputs and source evidence: {directory}/inputs.json\n' + '\n'.join(read(root, directory / name).decode() for name in
                ('summary.md', 'classification.json', 'result.json'))
        report = read(root, provider_status)
        require(report.startswith(b'# Julien feedback review\n') and report_fields(root, provider_status)[0] == 'approve' and
                f'- Plan: `{recovery["plan"]}`' in report.decode() and '- Target: `feedback`' in report.decode(),
                'history recovery requires Julien feedback approval')
        retained = directory / 'feedback-approval.md'
        atomic(root, retained, report, immutable=True)
        review['confirmation'] = {'path': str(retained), 'hash': digest(report)}
        result = json.loads(read(root, directory / 'result.json'))
        round = state['rounds'][-1]
        require(round['plan'] == recovery['plan'], 'history recovery round changed')
        round.update(status='preparation-only', preparation_only=True, carried=recovery['owners'])
        if state.get('preparation'):
            state.setdefault('preparations', []).append(state['preparation'])
        review['status'] = 'consumed'
        state.update(history_decision=review, grouping=result['correction'], grouping_scope=recovery['owners'],
                     delivery_grouping=result['delivery'], preparation=None, stage='corrections',
                     pending={'operation': 'history-resolve'})
        state.pop('blocker', None)
        store_delivery(root, parent, state)
        resolve_history_revision(root, parent, state)
        return recovery['plan']
    require(operation == 'consume', 'history decision is missing')
    previous = next((r for r in reversed(state['rounds']) if r['status'] == 'planning'), {})
    for round in state['rounds']:
        if round['status'] == 'planning':
            round['status'] = 'superseded'
    round = {'number': int(review['plan'].rsplit('-', 1)[1]), 'plan': review['plan'], 'feedback': review['inputs']['feedback'],
             'status': 'planning', 'role': review['inputs']['role'], 'internal': False,
             'created': review['created'], 'pr_review': review}
    for key in ('guidance', 'guidance_attempts', 'carried', 'internal'):
        if key in previous:
            round[key] = previous[key]
    if round.get('guidance'):
        state['guidance_revalidation']['round'] = round['plan']
    state['rounds'].append(round)
    state.update(stage='corrections', pending={'operation': 'feedback-plan', 'plan': round['plan']})
    review['status'] = 'consumed'
    store_delivery(root, parent, state)
    feedback_materialize(root, parent)
    return round['plan']


def pr_review_authorize(root, plan, user, delegation):
    """Headless review: Maurice's outcome applies only on an authority that covers it (docs/delivery.md)."""
    parent, state = delivery_state(root, plan)
    review = state['pr_review']
    path = Path(review['directory']) / 'candidate/result.json'
    result = json.loads(read(root, path))
    findings = result.get('findings') if isinstance(result, dict) else None
    require(isinstance(findings, list) and all(
        isinstance(f, dict) and set(f) == {'kind', 'title', 'evidence'} and f['kind'] in ('clear', 'decision') and
        all(isinstance(f[key], str) and f[key].strip() for key in ('title', 'evidence')) for f in findings),
        'a review by message lists findings as {kind: clear|decision, title, evidence}')
    outcome = result.get('outcome')
    # Nothing found and nothing submitted leaves nothing to decide; every other conclusion is a decision.
    scope = {'approved': 'correction', 'abandon': 'no-change', 'history': 'meeting',
             'none': 'no-change' if findings or review['inputs']['feedback'] else None}.get(outcome)
    authority = None
    if scope and scope != 'meeting':
        authority = 'user' if user == '1' else f'delegation:{scope}' if scope in scopes(delegation) else None
    reason = None
    if scope and not authority:
        reason = ('history recovery needs a review meeting at a terminal' if scope == 'meeting' else
                  f"this decision needs the user at a terminal or approval_delegation '{scope}'")
        result.update(requested=outcome, outcome='unfinished')
    elif outcome == 'none' and not scope and not str(result.get('approval') or '').strip():
        result['approval'] = 'No findings and no submitted comments: nothing to decide.'
    if authority:
        result['authority'] = authority
    atomic(root, path, (json.dumps(result, ensure_ascii=False) + '\n').encode())
    return json.dumps({'requested': outcome, 'scope': scope if authority else None, 'authority': authority,
                       'reason': reason, 'findings': findings}, ensure_ascii=False)


def pr_review_record(root, plan, interface, status, authorization, message, delegation):
    """pr PLAN --review --message --json: one result object (docs/schemas/review.schema.json)."""
    parent, state = delivery_state(root, plan)
    review = state['pr_review']
    decided = json.loads(authorization)
    proposed = review.get('action') == 'proposed' or decided['requested'] == 'approved'
    outcome = {'closed': 'no_change', 'abandoned': 'abandoned', 'unfinished': 'unfinished'}.get(
        status, 'correction_approved' if review.get('action') == 'proposed' else 'no_change')
    next_command = None
    if status == 'approved':
        next_command = f'lemurs pr {parent.name} --fix'
    elif status in ('closed', 'abandoned') and state['stage'] == 'author-review':
        next_command = f'lemurs pr {parent.name} --handoff'
    waiting = 'nothing' if status != 'unfinished' else 'approval' if decided['reason'] else 'decision'
    return {'interface': int(interface), 'plan': parent.name, 'outcome': outcome, 'findings': decided['findings'],
            'correction': {'plan': review['plan'], 'proposal': str(Path(review['directory']) / 'revision.md')} if proposed else None,
            'message': message.strip() or None, 'waiting_for': waiting, 'authority': decided['authority'],
            'delegation': scopes(delegation), 'reason': decided['reason'], 'next_command': next_command,
            'review': review['directory']}


def feedback_begin(root, plan, internal=None, materialize=True, guidance=None):
    parent, state = delivery_open(root, plan)
    recover_handoff = not internal and state['stage'] == 'colleague-preparation'
    require(state['stage'] in ('author-review', 'colleague-review', 'corrections') or recover_handoff or (internal and state['stage'] in ('draft-preparation', 'colleague-preparation')), 'feedback is available during human review or failed preparation only')
    if recover_handoff:
        require(state.get('active_role') == 'draft' and not state['prs'].get('colleague'),
                'colleague publication has started; recover handoff before correcting it')
        require(not state.get('pending'), 'recover pending operations before correcting handoff')
        require(all(r['status'] in ('completed', 'noop', 'superseded') for r in state['rounds']),
                'finish existing corrections before recovering handoff')
        assert_accepted(root, state)
        require_unpublished_preparation(root, state)
        matches = gh_json(root, state, 'pr', 'list', '--state', 'all', '--head', state['branches']['colleague'],
                          '--json', 'number', '--limit', '100')
        require(not matches, 'colleague PR already exists; recover handoff before correcting it')
    carried = []
    carried_plans = []
    if internal and not guidance and state['rounds'] and state['rounds'][-1]['status'] in ('active', 'preparation-only'):
        previous = state['rounds'][-1]
        child = safe(root, f".lemurs/plans/{previous['plan']}")
        require(previous.get('preparation_only') or re.search(r'^status: completed$', read(root, child / 'plan.md').decode(), re.M),
                'finish correction implementation before preparation recovery')
        require(not previous.get('published_head') and not state.get('pending'), 'recover pending publication before corrective planning')
        carried_plans = list(dict.fromkeys(previous.get('carried', []) + ([] if previous.get('preparation_only') else [previous['plan']])))
        carried = previous['feedback']
        previous['status'] = 'superseded'
    if guidance:
        recovery = state['guidance_revalidation']
        require(recovery['id'] == guidance and recovery['previous'] == state['accepted'] and
                recovery['target'] == accepted_status(root, state)['target'], 'guidance recovery identity changed')
        if state['rounds'] and state['rounds'][-1]['status'] not in ('completed', 'noop', 'superseded'):
            previous = state['rounds'][-1]
            if previous.get('guidance') == guidance:
                return previous['plan']
            require(previous['status'] == 'planning', 'activated corrections must resume before guidance recovery')
            child = safe(root, f".lemurs/plans/{previous['plan']}")
            context = feedback_meeting_context(root, child)
            for name in ('revision.md', 'summary.md', 'result.txt', 'classification.json'):
                path = child / 'feedback-candidate' / name
                if path.exists():
                    data = read(root, path)
                    retained = child / 'history' / f'guidance-{guidance}' / name
                    atomic(root, retained, data, immutable=True)
                    context += f'\n--- Retained proposal: {retained} ---\n' + data.decode()
            internal['body'] += '\nPreserve these prior decisions and unprocessed feedback:\n' + context
            internal['hash'] = digest(canonical({k: v for k, v in internal.items() if k != 'hash'}).encode())
            carried = previous['feedback']
            previous['status'] = 'superseded'
    if not guidance and state['rounds'] and state['rounds'][-1]['status'] == 'planning' and not state['rounds'][-1].get('internal') and not state['rounds'][-1].get('pr_review'):
        latest = feedback(root, parent)
        previous = state['rounds'][-1]['feedback']
        if sorted((x['id'], x['hash']) for x in latest) != sorted((x['id'], x['hash']) for x in previous):
            # No implementation exists yet; retain the paused proposal and plan fresh input.
            state['rounds'][-1]['status'] = 'superseded'
            state.pop('blocker', None)
            state['stage'] = 'author-review' if state['active_role'] == 'draft' else 'colleague-review'
            store_delivery(root, parent, state)
    if state['rounds'] and state['rounds'][-1]['status'] not in ('completed', 'noop', 'superseded'):
        round = state['rounds'][-1]
    else:
        if not guidance:
            assert_accepted(root, state)
        role = state.get('active_role', 'work')
        if internal:
            entries = carried + [internal]
        else:
            pr = gh_json(root, state, 'pr', 'view', str(state['prs'][role]['number']), '--json', 'headRefOid,state,baseRefName')
            require(pr['baseRefName'] == state['base'], 'delivery PR base changed; inspect before correcting it')
            require(pr['state'] == 'OPEN' and pr['headRefOid'] == state['accepted']['head'], 'review PR changed; inspect before correcting it')
            entries = feedback(root, parent)
        if not entries:
            return ''
        number, child = next_correction(root, parent, state)
        round = {'number': number, 'plan': child.name, 'feedback': entries,
                 'status': 'planning', 'role': role, 'internal': bool(internal), 'created': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')}
        if carried_plans:
            round['carried'] = carried_plans
        state['rounds'].append(round)
        if recover_handoff:
            state.pop('author_approval', None)
            state.pop('ci', None)
            for key, history in (('preparation', 'preparations'), ('compatibility', 'compatibilities')):
                if state.get(key):
                    state.setdefault(history, []).append(state[key])
                    state[key] = None
        if guidance:
            round['guidance'] = guidance
            state['guidance_revalidation'].update(status='correction', round=round['plan'])
            if state.get('preparation'):
                state.setdefault('preparations', []).append(state['preparation'])
                state['preparation'] = None
        state.pop('blocker', None)
        state.update(stage='corrections', pending={'operation': 'feedback-plan', 'plan': round['plan']})
        store_delivery(root, parent, state)
    integration_recover(root, parent)
    if materialize:
        feedback_materialize(root, parent)
    return round['plan']


def correction_template(root, parent, child, state, created):
    original = current_contract(root, parent).decode()
    sections = []
    for section in ('Goal', 'Acceptance Criteria', 'Scope', 'Decisions'):
        found = re.search(rf'^## {section}\n(.*?)(?=^## |\Z)', original, re.M | re.S)
        require(found, f'original plan is missing {section}')
        sections.append(f'## {section}\n' + found[1].strip())
    if design_section(original):
        sections.append('## Design\n' + design_section(original))
    used = {g['id'] for g in state['groups']}
    used.update(g['id'] for owner in state.get('verification_contributions', {}).values() for g in owner['groups'])
    identity = next(f'C{i:03d}' for i in range(1, 1000) if f'C{i:03d}' not in used)
    group = dict(state['groups'][0], id=identity)
    schema = re.search(r"^lemurs: (5)$", original, re.M)[1]
    text = f"---\nlemurs: {schema}\nname: {child.name}\nstatus: draft\ncreated: {created}\nupdated: {created}\n---\n\n# Corrections for {parent.name}\n\n"
    text += '\n\n'.join(sections)
    text += f"\n\n## Review Commits\n\n#### {group['id']} Describe this group’s requested fixes\n- Tasks: T001\n- Verify: {group['verify']}\n\n## Tasks\n\n"
    text += '### T001 [pending] Address submitted review feedback\n- Change: Address actionable feedback within the original approved scope.\n- Approach:\n  - Inspect the submitted feedback and preserve original acceptance and completed tasks.\n- Done when: Actionable feedback is corrected and both reviewers approve.\n- Verify: Run relevant focused checks.\n'
    text += '- TDD: exception\n'
    return text.encode()


def feedback_materialize(root, parent):
    parent, state = delivery_state(root, parent)
    round = state['rounds'][-1]
    if round['status'] == 'preparation-only':
        history_decision(root, state)
        return round['plan']
    require(round['status'] in ('planning', 'activating', 'active'), 'no unfinished correction round')
    child = safe(root, f".lemurs/plans/{round['plan']}")
    if child.exists() and not safe(root, child / 'delivery-link.json').exists():
        require(not any(child.iterdir()), 'correction directory belongs to other work; no files were overwritten')
    child.mkdir(parents=True, exist_ok=True)
    link = {'format': FORMAT, 'parent': parent.name}
    atomic(root, child / 'delivery-link.json', (canonical(link) + '\n').encode(), immutable=True)
    atomic(root, child / 'feedback.json', (canonical(round['feedback']) + '\n').encode(), immutable=True)
    if not (child / 'plan.md').exists():
        atomic(root, child / 'plan.md', correction_template(root, parent, child, state, round['created']))
    if round['status'] == 'activating':
        require(round['candidate_hash'] == digest(read(root, child / 'feedback-candidate/revision.md')) and round['classification_hash'] == digest(read(root, child / 'classification.json')) and round['review_hash'] == digest(read(root, round['review'])), 'approved correction inputs changed during recovery')
        feedback_approve(root, child, round['review'], 'proposed')
    if round['status'] == 'active' and re.search(r'^status: draft$', read(root, child / 'plan.md').decode(), re.M):
        atomic(root, child / 'plan.md', read(root, child / 'history/activation.md'))
    (child / 'feedback-candidate').mkdir(exist_ok=True)
    if not (child / 'feedback-candidate/revision.md').exists():
        atomic(root, child / 'feedback-candidate/revision.md', read(root, child / 'plan.md'))
    if round.get('pr_review') and not round.get('review_materialized'):
        review = round['pr_review']
        directory = Path(review['directory'])
        for name in ('revision.md', 'classification.json', 'summary.md'):
            atomic(root, child / 'feedback-candidate' / name, read(root, directory / name))
        atomic(root, child / 'feedback-candidate/result.txt',
               f"LEMURS_CORRECTIONS: {review['action']}\nLEMURS_DETAILS: Explicitly approved PR review proposal\n".encode())
        round['review_materialized'] = True
        store_delivery(root, parent, state)
    return child.name


def feedback_meeting_check(root, plan, meeting, *, revising=False):
    recorded = {**meeting['inputs'], **meeting.get('history', {}), **meeting.get('files', {})}
    candidate = plan / 'feedback-candidate'
    editable = {str(candidate / name) for name in ('revision.md', 'classification.json')}
    changed = []
    for path, expected in recorded.items():
        try:
            matches = digest(read(root, path)) == expected
        except (Invalid, OSError):
            matches = False
        if not matches:
            changed.append(path)
    if not any(not revising or path not in editable for path in changed):
        return
    lines = ['interactive proposal evidence changed; drafts retained. Changed paths (including unsealed edits that block reopening):']
    lines.extend(f'  {path} (expected SHA-256 {recorded[path]})' for path in changed)
    restores = []
    for path in changed:
        trusted = None
        try:
            destination = safe(root, path)
            restorable = not destination.exists() or destination.is_file()
        except Invalid:
            restorable = False
        if restorable and Path(path).parent == candidate:
            for source, expected in recorded.items():
                if (plan / 'history') in Path(source).parents and expected == recorded[path]:
                    try:
                        if digest(read(root, source)) == expected:
                            trusted = source
                            break
                    except (Invalid, OSError):
                        pass
        if trusted is None:
            lines.append(f'No verified retained copy for {path}; manual investigation required.')
        else:
            lines.append(f'Verified retained copy: {trusted} (SHA-256 {recorded[path]})')
            restores.append((path, trusted))
    if len(restores) == len(changed):
        parent, _ = delivery_state(root, plan)
        lines.append('Back up the candidate, then restore these recorded bytes before reopening:')
        commands = ['backup=$(mktemp -d)',
                    'cp -R ' + shlex.quote(str(candidate)) + ' "$backup/feedback-candidate"']
        commands.extend('cp ' + shlex.quote(source) + ' ' + shlex.quote(path) for path, source in restores)
        lines.append(' && '.join(commands))
        lines.append('cd ' + shlex.quote(str(root)) + ' && lemurs pr ' + shlex.quote(parent.name) + ' --review')
        lines.append('Keep the backup; discuss any corrections in the new proposal, not the historical meeting notes.')
    raise Invalid('\n'.join(lines))


def feedback_meeting(root, plan, operation, knowledge=None):
    parent, state = delivery_state(root, plan)
    round = state['rounds'][-1]
    require(round['plan'] == plan.name and round['status'] == 'planning',
            'corrections already activated; plain --fix resumes implementation')
    meeting = round.get('meeting')
    if not meeting and operation == 'status':
        if round.get('pr_review'):
            pr_review_check(root, parent, round['pr_review'])
            return 'ready'
        return 'absent'
    if meeting:
        feedback_meeting_check(root, plan, meeting)
    assert_feedback_baseline(root, state)
    candidate = plan / 'feedback-candidate'
    if operation == 'status':
        return meeting['status'] if meeting else 'absent'
    if operation == 'start':
        inputs = [parent / 'plan.md', plan / 'plan.md', plan / 'feedback.json',
                  root / '.lemurs/instructions.md']
        evidence = plan / 'history' / ('meeting-' + uuid.uuid4().hex)
        if knowledge is not None:
            require(safe(root, knowledge).parent == plan / 'history', 'meeting knowledge is outside plan history')
        atomic(root, evidence / 'knowledge.md', read(root, knowledge or '.lemurs/knowledge.md'), immutable=True)
        inputs.append(evidence / 'knowledge.md')
        atomic(root, evidence / 'before.md', read(root, candidate / 'revision.md'), immutable=True)
        history = dict(meeting.get('history', {})) if meeting else {}
        if meeting:
            history.update({p: h for p, h in {**meeting['inputs'], **meeting.get('files', {})}.items() if Path(p).parent == Path(meeting['evidence'])})
        # Preserve unfinished session notes too, including sessions interrupted
        # before the controller could seal their result.
        for name in ('summary.md', 'result.txt', 'classification.json'):
            path = candidate / name
            if safe(root, path).exists():
                before = evidence / ('before-' + name)
                atomic(root, before, read(root, path), immutable=True)
                history[str(before)] = digest(read(root, before))
        history[str(evidence / 'before.md')] = digest(read(root, evidence / 'before.md'))
        round['meeting'] = {'status': 'unresolved', 'evidence': str(evidence), 'history': history,
                            'inputs': {str(p): digest(read(root, p)) for p in inputs}}
        store_delivery(root, parent, state)
        return str(evidence)
    require(operation == 'save' and meeting, 'missing interactive feedback meeting')
    evidence = Path(meeting['evidence'])
    files = {}
    for name in ('revision.md', 'classification.json', 'result.txt', 'summary.md'):
        path = candidate / name
        if safe(root, path).exists():
            data = read(root, path)
            atomic(root, evidence / name, data, immutable=True)
            files[str(evidence / name)] = digest(data)
            files[str(path)] = digest(data)
    # Seal even invalid output before parsing. It can only be replaced by a new meeting.
    meeting['files'] = files
    store_delivery(root, parent, state)
    result = read(root, evidence / 'result.txt').decode()
    match = re.fullmatch(r'LEMURS_CORRECTIONS: (proposed|none|escalate)\nLEMURS_DETAILS: ([^\x00-\x1f\x7f]+)\n?', result)
    require(match and match[2].strip(), 'invalid interactive correction result')
    require(read(root, evidence / 'summary.md').strip(), 'missing meeting summary and decisions')
    return match[1]


def feedback_meeting_ready(root, plan, action=None, details=None):
    parent, state = delivery_state(root, plan)
    record = integration_record(state, plan)
    if record:
        record['proposal'] = {'identity': integration_identity(record),
                              'candidate': digest(read(root, plan / 'feedback-candidate/revision.md')),
                              'classification': digest(read(root, plan / 'classification.json'))}
        store_delivery(root, parent, state)
    meeting = state['rounds'][-1].get('meeting')
    if not meeting:
        review = state['rounds'][-1].get('pr_review')
        if review:
            pr_review_check(root, parent, review)
            require(read(root, plan / 'feedback-candidate/summary.md') == read(root, Path(review['directory']) / 'summary.md'),
                    'retained PR review summary changed; reopen with --review')
        return
    feedback_meeting_check(root, plan, meeting, revising=True)
    assert_feedback_baseline(root, state)
    candidate = plan / 'feedback-candidate'
    if action is not None:
        require(action in ('proposed', 'none') and details and '\n' not in details, 'invalid correction outcome')
        atomic(root, candidate / 'result.txt', f'LEMURS_CORRECTIONS: {action}\nLEMURS_DETAILS: {details}\n'.encode())
    evidence = plan / 'history' / ('proposal-' + uuid.uuid4().hex)
    for name in ('revision.md', 'classification.json', 'result.txt'):
        path = candidate / name
        data = read(root, path)
        if digest(data) != meeting['files'].get(str(path)):
            atomic(root, evidence / name, data, immutable=True)
            meeting['history'][str(evidence / name)] = digest(data)
            meeting['files'][str(path)] = digest(data)
    meeting['status'] = 'ready'
    store_delivery(root, parent, state)


def feedback_meeting_context(root, plan, round=None):
    if round is None:
        _, state = delivery_state(root, plan)
        round = state['rounds'][-1]
    meeting = round.get('meeting')
    if not meeting:
        review = round.get('pr_review')
        if review:
            return (f"Retained approved proposal and dispositions: {review['directory']}/revision.md and "
                    f"{review['directory']}/classification.json. Read these before planning corrections; preserve the approved intent.\n" +
                    'Explicitly approved PR review intent (consequential changes require --review):\n' +
                    read(root, Path(review['directory']) / 'summary.md').decode() +
                    '\nExplicitly approved contract proposal:\n' + read(root, Path(review['directory']) / 'contract.md').decode())
        return ''
    # Only controller-retained snapshots are supplied to later autonomous roles.
    context = [f"Latest feedback meeting: {meeting['evidence']}. Its summary records the latest user decisions."]
    for path, expected in {**meeting.get('history', {}), **meeting.get('files', {})}.items():
        if Path(path).parent != plan / 'feedback-candidate':
            data = read(root, path)
            require(digest(data) == expected, 'interactive proposal evidence changed; inspect retained evidence')
            context.append(f'--- Retained feedback meeting evidence: {path} ---\n' + data.decode())
    return '\n'.join(context)



def classification_value(root, plan, path):
    parent, state = delivery_state(root, plan)
    round = state['rounds'][-1]
    require(round['plan'] == plan.name and round['status'] == 'planning', 'unexpected correction round')
    value = json.loads(read(root, path))
    require(isinstance(value, dict) and set(value) == {'actionable', 'ignored', 'lessons'}, 'invalid feedback classification')
    ids = {item['id'] for item in round['feedback']}
    require(isinstance(value['actionable'], list) and isinstance(value['ignored'], list) and isinstance(value['lessons'], list), 'classification fields must be lists')
    classified = value['actionable'] + value['ignored']
    require(all(isinstance(item, str) for item in classified) and len(classified) == len(ids) and set(classified) == ids, 'classify every submitted comment exactly once')
    for lesson in value['lessons']:
        require(isinstance(lesson, dict) and set(lesson) == {'kind', 'text', 'sources', 'evidence'}, 'invalid lesson fields')
        require(lesson['kind'] in ('convention', 'verification', 'fact') and isinstance(lesson['text'], str) and lesson['text'].strip(), 'invalid lesson')
        require(isinstance(lesson['sources'], list) and lesson['sources'] and all(isinstance(item, str) for item in lesson['sources']) and set(lesson['sources']) <= ids and isinstance(lesson['evidence'], str) and lesson['evidence'].strip(), 'lessons need source comments and evidence')
    return value


def classification(root, plan, path):
    value = classification_value(root, plan, path)
    save(root, plan / 'classification.json', {'format': FORMAT, **value})
    _, state = delivery_state(root, plan)
    review = state['rounds'][-1].get('pr_review')
    return 'proposed' if value['actionable'] or value['lessons'] or (review and review['action'] == 'proposed') else 'none'


def feedback_validate(root, plan, value=None):
    parent, state = delivery_state(root, plan)
    round = state['rounds'][-1]
    if value is None:
        value = load(root, plan / 'classification.json')
    if round.get('pr_review'):
        approved = json.loads(read(root, Path(round['pr_review']['directory']) / 'classification.json'))
        require(all(set(value[key]) == set(approved[key]) for key in ('actionable', 'ignored')),
                'approved PR comment dispositions changed; reopen with --review')
    candidate = plan / 'feedback-candidate/revision.md'
    outline = groups(root, candidate)
    text = read(root, candidate).decode()
    require(re.search(r'^lemurs: (.+)$', text, re.M)[1] == re.search(r'^lemurs: (.+)$', read(root, parent / 'plan.md').decode(), re.M)[1], 'feedback must preserve parent schema')
    tasks = tdd_tasks(root, candidate)
    order = [g['id'] for g in state['groups']]
    boundaries = {r['base_integration']['group'] for r in state['rounds']
                  if r.get('base_integration', {}).get('phase') == 'completed'}
    last = max((i for i, group in enumerate(order) if group in boundaries), default=-1)
    require(not {g['id'] for g in outline}.intersection(order[:last + 1]),
            'corrections cannot reuse groups across an integration boundary')
    record = round.get('base_integration')
    if record:
        first = next(iter(tasks))
        require(outline[0]['tasks'] == [first] and tasks[first]['kind'] == 'exception' and
                outline[0]['id'] not in {g['id'] for g in state['groups']},
                'base integration must be the first exception task alone in a new dedicated group')
    require(not re.search(r'^## Open Questions\s*$', text, re.M), 'unresolved Open Questions require another feedback meeting')
    covered = [link for task in tasks.values() for link in re.findall(r'^- Feedback: (.+)$', task['body'], re.M)]
    covered = set(' '.join(covered).split())
    require(set(value['actionable']) <= covered <= {item['id'] for item in round['feedback']}, 'each actionable comment must be linked to a corrective task')
    before = read(root, plan / 'plan.md').decode()
    if round.get('pr_review'):
        before = read(root, Path(round['pr_review']['directory']) / 'contract.md').decode()
    require(design_section(before) == design_section(text), 'corrections cannot alter approved Design; use interactive plan revision')
    design_bundle(root, plan, text)
    for section in ('Goal', 'Acceptance Criteria', 'Scope'):
        pattern = rf'^## {section}\n(.*?)(?=^## |\Z)'
        original = re.search(pattern, before, re.M | re.S)
        proposed = re.search(pattern, text, re.M | re.S)
        require(original and proposed and original[1].strip() == proposed[1].strip(), 'corrections cannot alter the approved goal, scope, or acceptance')
    require(not re.search(r'^### T\d{3} \[(done|review|blocked)\]', text, re.M), 'corrective tasks must start pending')
    return outline, text


def feedback_approve(root, plan, report, action):
    parent, state = delivery_state(root, plan)
    round = state['rounds'][-1]
    if round['status'] == 'planning':
        assert_feedback_baseline(root, state)
        if round.get('pr_review'):
            pr_review_check(root, parent, round['pr_review'])
    require(round['plan'] == plan.name and report_fields(root, report)[0] == 'approve', 'feedback planning is not approved')
    require(read(root, report).decode().startswith('# Julien feedback review\n'), 'feedback review identity mismatch')
    value = load(root, plan / 'classification.json')
    require((action == 'none') == (not value['actionable'] and not value['lessons'] and not (round.get('pr_review') and round['pr_review']['action'] == 'proposed')), 'classification outcome mismatch')
    state.pop('blocker', None)
    round['classification'] = str(plan / 'classification.json')
    round['review'] = report
    if action == 'none':
        require(not round.get('base_integration'), 'reviewed base integration requires a corrective task')
        require(not value['lessons'], 'lessons require a reviewed correction round')
        for entry in round['feedback']:
            state['feedback'][entry['id']] = entry['hash']
        round['status'] = 'noop'
        if round.get('guidance'):
            state['guidance_revalidation']['status'] = 'reviewing'
            approval_invalidate(root, safe(root, f".lemurs/plans/{state['accepted']['plan']}"))
        state['stage'] = {'work': 'draft-preparation', 'draft': 'author-review', 'colleague': 'colleague-review'}[round['role']]
    else:
        candidate = plan / 'feedback-candidate/revision.md'
        outline, text = feedback_validate(root, plan)
        if round.get('pr_review'):
            review = round['pr_review']
            contract = read(root, Path(review['directory']) / 'contract.md')
            if contract != current_contract(root, parent):
                revision_contract(root, parent, state, plan, review['directory'], contract)
        record = round.get('base_integration')
        if record:
            require(delivery_base(root, parent) == record['base'], 'base advanced before integration approval; refresh compatibility')
            integration_evidence(root, record)
            require((round['status'] == 'activating' and record.get('approved') == integration_identity(record)) or
                    record.get('proposal') == {'identity': integration_identity(record),
                    'candidate': digest(read(root, candidate)),
                    'classification': digest(read(root, plan / 'classification.json'))},
                    'base integration proposal changed since planning review')
            integration_approve(record, outline)
        round.update(status='activating', candidate_hash=digest(read(root, candidate)), classification_hash=digest(read(root, plan / 'classification.json')), review_hash=digest(read(root, report)))
        store_delivery(root, parent, state)
        lessons_prepare(root, plan)
        active = re.sub(r'^status: draft$', 'status: active', text, flags=re.M)
        atomic(root, plan / 'history/activation.md', active.encode(), immutable=True)
        reconcile_verification(root, parent, state, plan, outline)
        round['status'] = 'active'
        state['correction_head'] = state['accepted']['head']
    state['pending'] = None
    store_delivery(root, parent, state)
    if action != 'none':
        atomic(root, plan / 'plan.md', read(root, plan / 'history/activation.md'))


def compact_correction(root, plan, role):
    """Replace only unpublished correction commits with verified append-only history."""
    parent, state = delivery_state(root, plan)
    prep = state['preparation']
    tdd_tasks(root, plan / 'plan.md')
    require(parent != plan and role in ('draft', 'colleague'), 'only feedback can compact unpublished corrections')
    require(prep['role'] == role and prep['complete'] and prep['review'], 'correction history needs verification and Clover approval')
    require(digest(read(root, prep['review']['path'])) == prep['review']['hash'], 'correction history approval changed')
    directory, head, raw = worktree_path(root, prep['path'], parent), prep['head'], prep['source_head']
    require(git(directory, 'rev-parse', 'HEAD') == head and not git(directory, 'status', '--porcelain'), 'prepared correction history changed')
    require(git(directory, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree'], 'prepared correction content changed')
    git(root, 'merge-base', '--is-ancestor', prep['base'], head)
    branch = state['branches'][role]
    require(git(root, 'branch', '--show-current') == branch and not git(root, 'status', '--porcelain'), 'correction source branch changed')
    current = git(root, 'rev-parse', 'HEAD')
    require(current in (raw, head), 'unexplained correction commits appeared')
    baseline = state.get('publication_base') or {}
    if baseline.get('role') == role and current == raw and prep['base'] != baseline['head']:
        git(root, 'merge-base', '--is-ancestor', baseline['head'], raw)
        def reviewed_series(tip):
            span = prep['base'] + '..' + tip
            require(not git(root, 'rev-list', '--merges', span), 'recovered correction requires linear history')
            return run(root, 'git', 'log', '--reverse', '--format=%T%x00%B%x00', span)
        require(reviewed_series(raw) == reviewed_series(head), 'recovered correction differs from approved history')
        return
    if current == raw:
        assert_accepted(root, state)
        # Keep physical reviewed commits available for later replay and retained evidence.
        ref = f'refs/lemurs/delivery/{parent.name}/{plan.name}'
        baseline = state.get('publication_base') or {}
        if baseline.get('role') == role and baseline['source_head'] != raw:
            git(root, 'merge-base', '--is-ancestor', baseline['head'], raw)
            git(root, 'merge-base', '--is-ancestor', baseline['head'], head)
            ref += '-' + raw
        existing = subprocess.run(['git', 'rev-parse', '--verify', ref], cwd=root, capture_output=True)
        if existing.returncode == 0:
            require(existing.stdout.decode().strip() == raw, 'retained correction history changed')
        else:
            git(root, 'update-ref', ref, raw, '0' * len(raw))
        state['pending'] = {'operation': 'correction-compact', 'plan': plan.name, 'role': role}
        store_delivery(root, parent, state)
        git(root, 'update-ref', f'refs/heads/{branch}', head, raw)
    else:
        require(state['accepted']['head'] == head or (state.get('pending') or {}).get('operation') == 'correction-compact', 'unrecorded correction history change')
    state['accepted']['head'] = head
    state['correction_head'] = head
    state['working'] = {'head': head, 'refs': git(root, 'show-ref'), 'source': capture_source(root, parent)}
    state['working']['content'] = state['working']['source']['content']
    state['pending'] = None
    assert_accepted(root, state)
    store_delivery(root, parent, state)


def finish_correction(root, plan):
    tdd_tasks(root, plan / 'plan.md')
    parent, state = delivery_open(root, plan)
    assert_accepted(root, state)
    round = state['rounds'][-1]
    require(round['plan'] == plan.name and round['status'] in ('active', 'preparation-only', 'completed'), 'unexpected completed correction plan')
    require(round.get('preparation_only') or re.search(r'^status: completed$', read(root, plan / 'plan.md').decode(), re.M), 'correction implementation is unfinished')
    if round.get('preparation_only'):
        history_decision(root, state)
    role, head = round['role'], state['accepted']['head']
    if round['status'] == 'completed':
        return state['prs'][role]['url'] if role != 'work' else 'Internal preparation corrections accepted'
    if role != 'work':
        compatibility_barrier(root, plan, head)
        if round.get('revision'):
            remote = gh_json(root, state, 'pr', 'view', str(state['prs'][role]['number']), '--json', 'state')
            if remote['state'] == 'CLOSED':
                gh(root, state, 'pr', 'reopen', str(state['prs'][role]['number']))
        push_head(root, parent, state, state['branches'][role], head, correction_base=state['prs'][role]['headRefOid'])
        confirm_correction_pr(root, state, role, head)
        state.pop('publication_base', None)
        state['prs'][role]['headRefOid'] = head
        describe_pr(root, parent, state)
        gh(root, state, 'pr', 'edit', str(state['prs'][role]['number']),
           '--body-file', str(parent / 'pr-description.md'))
    if not round.get('revision'):
        for entry in round['feedback']:
            state['feedback'][entry['id']] = entry['hash']
    round.update(status='completed', head=head, approval=state['accepted']['approval'])
    if state.get('preparation'):
        state.setdefault('preparations', []).append(state['preparation'])
        state['preparation'] = None
    state.update(stage={'work': 'draft-preparation', 'draft': 'author-review', 'colleague': 'colleague-review'}[role], pending=None)
    if round.get('internal') or round.get('guidance_revisions'):
        state.pop('author_approval', None)
    store_delivery(root, parent, state)
    return state['prs'][role]['url'] if role != 'work' else 'Internal preparation corrections accepted'


def preparation_issue(root, plan, report, budget):
    parent, state = delivery_state(root, plan)
    require_unpublished_preparation(root, state)
    require(sum(bool(r.get('internal')) for r in state['rounds']) < int(budget), 'preparation correction retry limit exhausted; a user decision is required')
    require((state.get('pending') or {}).get('operation') in (None, 'compact'),
            'recover pending publication before corrective planning')
    state['pending'] = None
    body = read(root, report).decode()
    entry = {'id': 'preparation:' + digest(body.encode()), 'body': body, 'author': 'Lemurs', 'path': str(report)}
    if body.startswith('# Julien base-failure review\n'):
        require(state.get('compatibility'), 'missing structured compatibility failure')
        entry['compatibility'] = state['compatibility']['inputs']
    entry['hash'] = digest(canonical(entry).encode())
    if state.get('preparation'):
        state.setdefault('preparations', []).append(state['preparation'])
    state['preparation'] = None
    store_delivery(root, parent, state)
    return feedback_begin(root, parent, entry, materialize=False)


def author_approve(root, plan):
    parent, state = delivery_open(root, plan)
    pr_review(root, parent, 'handoff')
    require(state['stage'] in ('author-review', 'colleague-preparation', 'colleague-review'), 'handoff requires finished author corrections')
    assert_accepted(root, state)
    # Once the colleague PR exists, --fix refuses until the handoff finishes (feedback_begin), so later
    # comments on the author draft must not block the resume; feedback goes to the colleague PR.
    if state.get('active_role') == 'colleague' or not state['prs'].get('colleague'):
        require(not feedback(root, parent), 'new submitted feedback requires classification with pr --fix before handoff')
    if state.get('active_role') == 'colleague':
        require(state['prs']['colleague']['headRefOid'] == state['accepted']['head'], 'colleague PR differs from reviewed revision')
        state['author_approval'] = dict(state['accepted'])
        state['stage'] = 'colleague-preparation'
        store_delivery(root, parent, state)
        return
    current = gh_json(root, state, 'pr', 'view', str(state['prs']['draft']['number']), '--json', 'state,headRefOid')
    require(current['headRefOid'] == state['accepted']['head'] and current['state'] in ('OPEN', 'CLOSED'), 'author draft no longer matches the reviewed snapshot')
    if not state.get('author_approval'):
        require(current['state'] == 'OPEN', 'author draft is closed before handoff approval')
        state['author_approval'] = dict(state['accepted'])
    require(state['author_approval']['head'] == state['accepted']['head'], 'source changed after handoff approval')
    state['stage'] = 'colleague-preparation'
    store_delivery(root, parent, state)


def guidance_publication_barrier(root, owner):
    # The Bash controller holds .knowledge.lock; new plan sessions use that same short barrier.
    lock = safe(root, '.lemurs/.knowledge.lock/pid')
    require(read(root, lock).decode().strip() == owner, 'guidance publication requires the controller lock')
    for pid_file in safe(root, '.lemurs/.locks/plans').glob('*/pid'):
        pid = read(root, pid_file).decode().strip()
        require(pid.isdigit(), 'invalid plan lock owner')
        if pid != owner:
            try:
                os.kill(int(pid), 0)
            except ProcessLookupError:
                continue
            except PermissionError:
                pass
            marker_path = pid_file.parent / 'concurrent-publication.json'
            if safe(root, marker_path).exists():
                marker = load(root, marker_path)
                require(marker['owner'] == pid, 'invalid concurrent planning owner')
                guidance_session_check(root, marker['session'], marker['hash'])
                continue
            raise Invalid('another plan session is active; resume guidance publication after it finishes')


def guidance_session(root, plan, owner):
    """Capture prompt inputs before advertising publication-safe cleanup."""
    require(read(root, '.lemurs/.knowledge.lock/pid', limit=None).decode().strip() == owner, 'guidance snapshot requires publication lock')
    directory = plan / 'history' / ('guidance-session-' + uuid.uuid4().hex)
    files = {}
    for name in ('instructions.md', 'knowledge.md'):
        data = read(root, f'.lemurs/{name}', limit=None)
        atomic(root, directory / name, data, immutable=True, limit=None)
        files[name] = digest(data)
    journal = root / '.lemurs/.instructions-publications'
    if not safe(root, journal).exists():
        atomic(root, journal, b'', limit=None)
    data = read(root, journal, limit=None)
    atomic(root, directory / 'journal', data, immutable=True, limit=None)
    files['journal'] = digest(data)
    knowledge_journal = safe(root, '.lemurs/.knowledge-publications')
    if not knowledge_journal.exists():
        atomic(root, knowledge_journal, b'', limit=None)
    data = read(root, knowledge_journal, limit=None)
    atomic(root, directory / 'knowledge-journal', data, immutable=True, limit=None)
    files['knowledge-journal'] = digest(data)
    atomic(root, directory / 'candidate.md', read(root, directory / 'instructions.md', limit=None), limit=None)
    value = {'format': FORMAT, 'owner': owner, 'files': files,
             'mode': safe(root, '.lemurs/instructions.md').stat().st_mode & 0o777}
    atomic(root, directory / 'session.json', (canonical(value) + '\n').encode(), immutable=True, limit=None)
    guidance_session_current(root, directory, digest(read(root, directory / 'session.json', limit=None)))
    marker = {'format': FORMAT, 'owner': owner, 'session': str(directory),
              'hash': digest(read(root, directory / 'session.json', limit=None))}
    for pid_file in safe(root, '.lemurs/.locks/plans').glob('*/pid'):
        if read(root, pid_file).decode().strip() == owner:
            save(root, pid_file.parent / 'concurrent-publication.json', marker)
    return str(directory)


def guidance_session_check(root, directory, expected):
    directory = safe(root, directory)
    require((directory / 'session.json').stat().st_mode & 0o777 == 0o444 and digest(read(root, directory / 'session.json', limit=None)) == expected, 'guidance session snapshot modified')
    value = load(root, directory / 'session.json')
    for name, hashed in value['files'].items():
        require(safe(root, directory / name).stat().st_mode & 0o777 == 0o444 and digest(read(root, directory / name, limit=None)) == hashed, 'guidance session snapshot modified')
    return value


def guidance_session_current(root, directory, expected):
    directory = safe(root, directory)
    guidance_session_check(root, directory, expected)
    require(safe(root, '.lemurs/.instructions-publications').stat().st_mode & 0o777 == 0o600, 'instructions publication journal permissions changed')
    journal = read(root, '.lemurs/.instructions-publications', limit=None)
    prefix = read(root, directory / 'journal', limit=None)
    require(journal.startswith(prefix), 'instructions publication journal changed')
    require(not journal or journal.endswith(b'\n'), 'malformed instructions publication journal')
    require(not list((root / '.lemurs').glob('.instructions-publication-pending.*')), 'incomplete instructions publication')
    current = read(root, directory / 'instructions.md', limit=None)
    for index, line in enumerate(journal.splitlines(keepends=True)):
        fields = line.decode().rstrip('\n').split('\t')
        require(len(fields) == 3 and all(re.fullmatch(r'[a-f0-9]{40,64}', h) for h in fields[:2]), 'malformed instructions publication journal')
        before, after, source = fields
        require(source.startswith('.lemurs/plans/') and source.endswith('/guidance-publication.json'), 'invalid instructions publication source')
        if index < len(prefix.splitlines()):
            continue
        record = load(root, source)
        require(record['status'] == 'complete', 'incomplete instructions publication')
        source_plan = safe(root, source).parent
        if record.get('kind') == 'instruction-proposal':
            old, new = read(root, source_plan / 'instructions.md', limit=None), read(root, source_plan / 'published.md', limit=None)
            require(record['before'] == digest(old) and record['after'] == digest(new), 'instruction proposal evidence modified')
        else:
            lessons = read(root, source_plan / 'lessons.json', limit=None)
            require(record['lessons'] == digest(lessons) and record['approval_hash'] == digest(read(root, record['approval'], limit=None)), 'guidance publication evidence modified')
            item = json.loads(lessons)['files']['instructions.md']
            old, new = item['before'].encode(), item['after'].encode()
            require(record['files']['instructions.md'] == {'before': digest(old), 'after': digest(new)}, 'guidance publication hashes changed')
        hashes = [run(root, 'git', 'hash-object', '--stdin', input=b).decode().strip() for b in (old, new)]
        require(hashes == [before, after], 'instructions publication evidence mismatch')
        if index >= len(prefix.splitlines()):
            require(current == old, 'instructions publication chain conflict')
            current = new
    return current


def guidance_session_audit(root, directory, expected):
    current = guidance_session_current(root, directory, expected)
    path = safe(root, '.lemurs/instructions.md')
    mode = load(root, Path(directory) / 'session.json')['mode'] if current == read(root, Path(directory) / 'instructions.md', limit=None) else 0o600
    if not path.exists() or read(root, path, limit=None) != current or path.stat().st_mode & 0o777 != mode:
        atomic(root, path, current, limit=None)
        path.chmod(mode)
        raise Invalid('unauthorized private instructions change restored; planning draft retained')


def instruction_proposal_publish(root, directory, expected, owner, approved=None):
    require(read(root, '.lemurs/.knowledge.lock/pid', limit=None).decode().strip() == owner,
            'instruction proposal requires publication lock')
    execution = safe(root, '.lemurs/.lock/pid')
    if safe(root, '.lemurs/.lock').exists():
        pid = read(root, execution).decode().strip()
        require(pid.isdigit(), 'invalid execution owner')
        if pid != owner:
            try:
                os.kill(int(pid), 0)
            except ProcessLookupError:
                pass
            else:
                raise Invalid('instruction proposal requires idle execution')
    directory = safe(root, directory)
    guidance_session_audit(root, directory, expected)
    before, after = read(root, directory / 'instructions.md', limit=None), read(root, directory / 'candidate.md', limit=None)
    require(approved is None or digest(after) == approved, 'instruction candidate changed after approval')
    require(read(root, '.lemurs/instructions.md', limit=None) == before, 'instructions baseline changed; reopen Maurice to review retained proposal')
    if before == after:
        return
    guidance_publication_barrier(root, owner)
    atomic(root, directory / 'published.md', after, immutable=True, limit=None)
    record = {'format': FORMAT, 'kind': 'instruction-proposal', 'status': 'pending', 'before': digest(before), 'after': digest(after)}
    publication = directory / 'guidance-publication.json'
    save(root, publication, record)
    hashes = [run(root, 'git', 'hash-object', '--stdin', input=b).decode().strip() for b in (before, after)]
    line = ('\t'.join(hashes + [str(publication.relative_to(root))]) + '\n').encode()
    pending = '.lemurs/.instructions-publication-pending.proposal'
    atomic(root, pending, line, limit=None)
    atomic(root, '.lemurs/instructions.md', after, limit=None)
    journal = '.lemurs/.instructions-publications'
    atomic(root, journal, read(root, journal, limit=None) + line, limit=None)
    record['status'] = 'complete'
    save(root, publication, record)
    safe(root, pending).unlink()


def planning_guidance(root, plan, operation, *args):
    parent, state = delivery_state(root, plan)
    if parent != plan or state.get('started'):
        return 'current'
    path = plan / 'history/planning-guidance.json'
    if operation == 'approve':
        directory, expected = args
        guidance_session_check(root, directory, expected)
        data = read(root, Path(directory) / 'instructions.md', limit=None)
        retained = plan / 'history' / ('approved-instructions-' + digest(data) + '.md')
        atomic(root, retained, data, immutable=True, limit=None)
        save(root, path, {'format': FORMAT, 'path': str(retained), 'hash': digest(data)})
        review = safe(root, plan / 'history/planning-compatibility.json')
        if review.exists():
            review.unlink()
        return 'current'
    current = digest(read(root, '.lemurs/instructions.md', limit=None))
    approved = load(root, path) if safe(root, path).exists() else None
    if approved:
        require(digest(read(root, approved['path'], limit=None)) == approved['hash'], 'approved instructions snapshot modified')
    key = {'plan': digest(read(root, plan / 'plan.md', limit=None)), 'start': state['start'], 'instructions': current}
    review_path = plan / 'history/planning-compatibility.json'
    review = load(root, review_path) if safe(root, review_path).exists() else None
    if operation == 'check':
        if review and review['key'] == key:
            require(digest(read(root, review['report'], limit=None)) == review['hash'], 'compatibility review evidence modified')
            return 'current' if review['outcome'] == 'approve' else 'review' if review['outcome'] == 'retry' else 'rejected'
        return 'current' if approved and approved['hash'] == current else 'review'
    require(operation == 'record', 'invalid planning guidance operation')
    report, expected = args
    require(canonical(key) == expected, 'compatibility review inputs changed')
    require(f'- Plan: `{plan.name}`' in read(root, report, limit=None).decode(), 'compatibility review plan mismatch')
    outcome = report_fields(root, report)[0]
    save(root, review_path, {'format': FORMAT, 'key': key, 'report': report, 'hash': digest(read(root, report, limit=None)), 'outcome': outcome})
    return outcome


def lessons_refresh(root, plan, maximum):
    path = plan / 'lessons.json'
    if not safe(root, path).exists() or safe(root, plan / 'guidance-publication.json').exists():
        return 'current'
    value = load(root, path)
    stale = [(name, item) for name, item in value['files'].items()
             if item['before'] != item['after'] and read(root, f'.lemurs/{name}').decode() != item['before']]
    if not stale:
        return 'current'
    # Only recorded winners can rebase proposals; human edits still need a decision.
    for name, item in stale:
        journal = '.lemurs/.' + ('knowledge' if name == 'knowledge.md' else 'instructions') + '-publications'
        journal_bytes = read(root, journal)
        require(not journal_bytes or journal_bytes.endswith(b'\n'), 'malformed guidance publication journal')
        require(not list((root / '.lemurs').glob('.' + name[:-3] + '-publication-pending.*')), 'incomplete guidance publication')
        lines = journal_bytes.decode().splitlines()
        old = run(root, 'git', 'hash-object', '--stdin', input=item['before'].encode()).decode().strip()
        current = git(root, 'hash-object', '--no-filters', f'.lemurs/{name}')
        for line in lines:
            fields = line.split('\t')
            require(len(fields) == 3 and all(re.fullmatch(r'[a-f0-9]{40,64}', h) for h in fields[:2]) and fields[2].startswith('.lemurs/plans/'), 'malformed guidance publication journal')
            if fields[0] == old:
                source = safe(root, fields[2])
                require(fields[2].startswith('.lemurs/plans/') and source.is_file(), 'missing guidance publication evidence')
                if source.name == 'guidance-publication.json':
                    record = load(root, source)
                    require(record['status'] == 'complete', 'incomplete guidance publication')
                    if record.get('kind') == 'instruction-proposal':
                        before, after = read(root, source.parent / 'instructions.md'), read(root, source.parent / 'published.md')
                        require(record['before'] == digest(before) and record['after'] == digest(after), 'instruction proposal evidence modified')
                    else:
                        proposal = read(root, source.parent / 'lessons.json')
                        require(record['lessons'] == digest(proposal) and record['approval_hash'] == digest(read(root, record['approval'])), 'guidance publication evidence modified')
                        published = json.loads(proposal)['files'][name]
                        before, after = published['before'].encode(), published['after'].encode()
                    require([run(root, 'git', 'hash-object', '--stdin', input=b).decode().strip() for b in (before, after)] == fields[:2], 'guidance publication evidence mismatch')
                old = fields[1]
        require(old == current, 'unrecorded guidance changes require reconciliation')
    require(tdd_budget(root, plan, 'goal', 'get', maximum) < int(maximum), 'recovery allowance exhausted for stale lessons')
    tdd_budget(root, plan, 'goal', 'charge', maximum)
    retained = plan / 'history' / ('stale-lessons-' + uuid.uuid4().hex + '.json')
    atomic(root, retained, read(root, path), immutable=True)
    path.unlink()
    approval_invalidate(root, plan)
    lessons_prepare(root, plan)
    return 'refreshed'


def lessons_prepare(root, plan):
    path = plan / 'lessons.json'
    if safe(root, path).exists():
        return
    lessons = load(root, plan / 'classification.json')['lessons']
    files = {}
    for name in ('instructions.md', 'knowledge.md'):
        before = read(root, f'.lemurs/{name}').decode()
        selected = [lesson for lesson in lessons if (lesson['kind'] == 'fact') == (name == 'knowledge.md')]
        after = before
        for lesson in selected:
            # Exact paragraph deduplication; reviewers resolve semantic conflicts.
            addition = lesson['text'].strip()
            if lesson['kind'] == 'fact':
                addition += '\nEvidence: ' + lesson['evidence'].strip()
            if addition not in [part.strip() for part in after.split('\n\n')]:
                after = after.rstrip() + '\n\n' + addition + '\n'
        files[name] = {'before': before, 'after': after, 'lessons': selected}
    atomic(root, path, (canonical({'format': FORMAT, 'files': files}) + '\n').encode(), immutable=True)


def lessons_context(root, plan):
    # The proposal stores two full copies of each guidance file; prompts get the exact edit instead.
    path = safe(root, plan / 'lessons.json')
    if not path.exists():
        return ''
    lines = [f'Full proposal with exact before and after bytes (read-only): {path}']
    for name, item in load(root, path)['files'].items():
        if item['before'] == item['after']:
            lines.append(f'{name}: unchanged; no proposed lessons.')
            continue
        lines.append(f'{name}: proposed lessons:')
        lines.extend(canonical(lesson) for lesson in item['lessons'])
        lines.append(f'{name}: exact proposed edit (unified diff):')
        lines.extend(line.rstrip('\n') for line in difflib.unified_diff(
            item['before'].splitlines(True), item['after'].splitlines(True), f'before/{name}', f'after/{name}'))
    return '\n'.join(lines)


def lessons_publish(root, plan, approval, evidence, owner, maximum=None):
    path = safe(root, plan / 'lessons.json')
    if not path.exists():
        return False
    publication = plan / 'guidance-publication.json'
    if maximum is not None and lessons_refresh(root, plan, maximum) == 'refreshed':
        return 'refreshed'
    lessons = load(root, path)
    if safe(root, publication).exists():
        record = load(root, publication)
        require(record['lessons'] == digest(read(root, path)) and record['approval_hash'] == digest(read(root, record['approval'])), 'guidance publication inputs or evidence changed')
        if record['status'] == 'complete':
            return False
    if any(item['before'] != item['after'] for item in lessons['files'].values()):
        guidance_publication_barrier(root, owner)
    if not safe(root, publication).exists():
        require(approval_check(root, plan, evidence), 'guidance needs both code reviewers')
        require(read(root, approval) == read(root, plan / 'approval.json'), 'guidance approval evidence mismatch')
        for name, item in lessons['files'].items():
            if item['before'] == item['after']:
                continue
            require(read(root, f'.lemurs/{name}').decode() == item['before'], 'guidance changed concurrently; proposed lessons require reconciliation and fresh review')
        record = {'format': FORMAT, 'status': 'pending', 'lessons': digest(read(root, path)), 'approval': approval, 'approval_hash': digest(read(root, approval)), 'files': {}}
        for name, item in lessons['files'].items():
            if item['before'] != item['after']:
                record['files'][name] = {'before': digest(item['before'].encode()), 'after': digest(item['after'].encode())}
        save(root, publication, record)
    # Preflight both files before modifying either; recovery accepts only the recorded before or after bytes.
    for name, hashes in record['files'].items():
        require(digest(read(root, f'.lemurs/{name}')) in hashes.values(), 'human guidance edits conflict with pending publication; retained before/after evidence requires reconciliation')
    source = str(publication.relative_to(root))
    for name, hashes in record['files'].items():
        item = lessons['files'][name]
        journal = root / '.lemurs' / ('.knowledge-publications' if name == 'knowledge.md' else '.instructions-publications')
        if not safe(root, journal).exists():
            atomic(root, journal, b'')
        before = run(root, 'git', 'hash-object', '--stdin', input=item['before'].encode()).decode().strip()
        after = run(root, 'git', 'hash-object', '--stdin', input=item['after'].encode()).decode().strip()
        line = f'{before}\t{after}\t{source}\n'.encode()
        pending = root / '.lemurs' / ('.knowledge-publication-pending.lessons' if name == 'knowledge.md' else '.instructions-publication-pending.lessons')
        atomic(root, pending, line)
        if digest(read(root, f'.lemurs/{name}')) == hashes['before']:
            atomic(root, f'.lemurs/{name}', item['after'].encode())
        existing = read(root, journal)
        if line not in existing.splitlines(keepends=True):
            atomic(root, journal, existing + line)
        safe(root, pending).unlink()
    record['status'] = 'complete'
    save(root, publication, record)
    return bool(record['files'])



def pr_view(root, state, role):
    return gh_json(root, state, 'pr', 'view', str(state['prs'][role]['number']), '--json', 'headRefOid,statusCheckRollup,state,mergedAt')


def check_ci(root, state, role, value=None):
    pr = state['prs'][role]
    value = value or pr_view(root, state, role)
    require(value['headRefOid'] == pr['headRefOid'] and value['state'] == 'OPEN', 'PR head or state changed during CI verification')
    checks = value['statusCheckRollup']
    if not checks:
        config = safe(root, '.lemurs/config')
        if config.exists() and re.findall(r'^pr_checks=(.*)$', config.read_text(), re.M)[-1:] == ['none']:
            return 'not required: no CI checks reported and pr_checks is none'
        return 'absent: no CI checks reported for this exact head'
    pending = False
    for check in checks:
        status = check.get('status', check.get('state', '')).upper()
        if status in ('QUEUED', 'IN_PROGRESS', 'PENDING', 'WAITING', 'REQUESTED'):
            pending = True
            continue
        conclusion = check.get('conclusion', check.get('state', '')).upper()
        require(conclusion in ('SUCCESS', 'NEUTRAL', 'SKIPPED'), f"CI failed: {check.get('name', check.get('context'))}: {conclusion}")
    return 'pending' if pending else 'passed'


def handoff_finish(root, plan):
    parent, state = delivery_open(root, plan)
    assert_accepted(root, state)

    def observe_ci():
        try:
            outcome = check_ci(root, state, 'colleague')
        except Invalid as error:
            state['ci'] = {'head': state['prs']['colleague']['headRefOid'], 'result': str(error)}
            store_delivery(root, parent, state)
            raise
        state['ci'] = {'head': state['prs']['colleague']['headRefOid'], 'result': outcome}
        store_delivery(root, parent, state)
        return outcome

    outcome = observe_ci()
    if outcome == 'pending':
        return outcome
    state['pending'] = {'operation': 'handoff', 'author': state['prs']['draft']['number'], 'colleague': state['prs']['colleague']['number']}
    store_delivery(root, parent, state)
    for role, other in [('draft', 'colleague'), ('colleague', 'draft')]:
        pr = state['prs'][role]
        value = gh_json(root, state, 'pr', 'view', str(pr['number']), '--json', 'body,headRefOid,isDraft,state')
        require(value['headRefOid'] == pr['headRefOid'], 'PR head changed during handoff')
        require(value['state'] == 'OPEN' or (role == 'draft' and value['state'] == 'CLOSED'), 'unexpected PR state during handoff')
        link = f"Related {'author draft' if other == 'draft' else 'colleague PR'}: {state['prs'][other]['url']}"
        if link not in value['body']:
            path = parent / f'{role}-linked-description.md'
            atomic(root, path, (value['body'].rstrip() + '\n\n' + link + '\n').encode())
            gh(root, state, 'pr', 'edit', str(pr['number']), '--body-file', str(path))
        if role == 'colleague' and value['isDraft']:
            gh(root, state, 'pr', 'ready', str(pr['number']))
    outcome = observe_ci()
    if outcome != 'passed' and not outcome.startswith('not required:'):
        return outcome
    colleague = gh_json(root, state, 'pr', 'view', str(state['prs']['colleague']['number']), '--json', 'isDraft,state,headRefOid')
    require(not colleague['isDraft'] and colleague['state'] == 'OPEN' and colleague['headRefOid'] == state['prs']['colleague']['headRefOid'], 'colleague PR is not ready at its verified head')
    draft = gh_json(root, state, 'pr', 'view', str(state['prs']['draft']['number']), '--json', 'state,headRefOid')
    require(draft['headRefOid'] == state['prs']['draft']['headRefOid'], 'author draft head changed')
    if draft['state'] == 'OPEN':
        gh(root, state, 'pr', 'close', str(state['prs']['draft']['number']))
    else:
        require(draft['state'] == 'CLOSED', 'author draft was merged unexpectedly')
    state.update(stage='colleague-review', pending=None)
    store_delivery(root, parent, state)
    return outcome




def stop_checkpoint(root, plan, boundary):
    if not git(root, 'status', '--porcelain', '--untracked-files=all'):
        return 'checkpoint', ''
    require(boundary != 'one', 'Checkout is still dirty after --one-task.')
    records = tdd_state(root, plan)['tasks'].values()
    require(boundary == 'next' and any(r.get('deferred') and not r.get('covered_by') for r in records),
            'Unexpected dirty checkout at task boundary.')
    working = delivery_state(root, plan)[1]['working']['source']
    require(all(working.get(k) == v for k, v in revision_source(root).items()),
            'Checkout changed since deferred correction approval.')
    return 'tasks', 'Waiting for the implementation owner to commit deferred correction edits.'


def wait_for_stop(handle, pid):
    previous = ''
    while True:
        try:
            os.kill(pid, 0)
            exited = False
        except ProcessLookupError:
            exited = True
        fcntl.flock(handle, fcntl.LOCK_SH)
        handle.seek(0)
        state = json.loads(handle.readline())
        fcntl.flock(handle, fcntl.LOCK_UN)
        message = state.get('message', '')
        require(state['phase'] not in ('closed', 'failed'), message)
        if message and message != previous:
            print(message, flush=True)
        previous = message
        if exited:
            require(state['phase'] == 'released', 'Mort exited without confirming a clean handoff')
            return
        time.sleep(.15)


def mort_stop(root, plan, action, *args):
    lock = safe(root, '.lemurs/.lock')
    path = safe(root, lock / 'mort-stop')
    if action == 'start':
        pending = safe(root, lock / 'mort-stop-start')
        with pending.open('x') as handle:
            json.dump(dict(plan=plan.name, pid=int(args[0]), phase='tasks', requested=False), handle)
        pending.rename(path)
        return
    if action == 'wait':
        require(path.exists(), 'no active Mort run supports stop in this checkout')
    # Waiters and Mort keep this inode open across unlink and subsequent invocations.
    with (os.fdopen(7, 'r+') if action == 'finish' else path.open('r+')) as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        state = json.loads(handle.readline())
        require(state['plan'] == plan.name, f"Mort is running plan {state['plan']}")
        if action == 'finish':
            require(state['phase'] == 'checkpoint', 'missing Mort checkpoint')
            state['phase'] = 'released'
        elif action == 'wait':
            require(state['phase'] not in ('closed', 'failed'), state.get('message', 'Mort run ended'))
            locks = [lock, safe(root, '.lemurs/.locks/plans') / plan.name]
            require(all((item / 'pid').read_text().strip() == str(state['pid']) for item in locks),
                    'Mort no longer owns the checkout')
            os.kill(state['pid'], 0)
            state['requested'] = True
        elif action == 'closed' or (action == 'boundary' and args[0] != 'next' and not state['requested']):
            state['phase'] = 'closed'
            state['message'] = ('The --one-task run is finishing.' if args == ('one',)
                                else 'The last task boundary has passed.')
        elif action == 'status':
            state['message'] = args[0]
        elif action == 'boundary':
            if not state['requested'] or state['phase'] != 'tasks':
                return
            try:
                phase, message = stop_checkpoint(root, plan, args[0])
            except (Invalid, OSError) as error:
                phase, message = 'failed', str(error)
            state.update(phase=phase, message=message)
        handle.seek(0)
        handle.write(canonical(state) + '\n')
        handle.flush()
        handle.truncate()
        fcntl.flock(handle, fcntl.LOCK_UN)
        if action == 'boundary' and state['phase'] == 'checkpoint':
            print('stop')
        if action == 'boundary' and args[0] != 'one':
            require(state['phase'] != 'failed', state.get('message', 'failed handoff'))
        if action == 'wait':
            print(f"Stop requested for {plan.name}. Waiting for a clean task checkpoint.", flush=True)
            wait_for_stop(handle, state['pid'])


def main():
    root = Path(sys.argv[1]).resolve()
    if sys.argv[2:3] == ['plans-json']:
        print(json.dumps(plans_json(root, sys.argv[3], sys.stdin.read()), ensure_ascii=False))
        return
    command, name, *args = sys.argv[2:]
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name), "invalid plan name")
    plan = safe(root, f".lemurs/plans/{name}")
    if command == 'mort-stop':
        mort_stop(root, plan, *args)
    elif command == 'completion-analysis':
        completion_analysis(root, plan, *args)
    elif command == 'design-prepare':
        safe(root, plan / 'design/candidate').mkdir(parents=True, exist_ok=True)
    elif command == 'design-fingerprint':
        manifest = design_manifest(root, plan / 'design/candidate')
        print(canonical(manifest))
        print('- Artifacts: ' + digest(canonical(manifest).encode()))
    elif command == 'design-check':
        design_bundle(root, plan, read(root, args[0]).decode(), candidate=True)
    elif command == 'design-context':
        print(design_context(root, plan, *args))
    elif command == 'lessons-context':
        print(lessons_context(root, plan))
    elif command == 'design-revision':
        require(design_section(read(root, args[0]).decode()) == design_section(read(root, args[1]).decode()),
                'autonomous Design changes require interactive approval')
    elif command == 'delivery-base':
        print(delivery_base(root, plan))
    elif command == 'base-begin':
        print(compatibility_begin(root, plan, *args))
    elif command == 'base-prior-review':
        print(base_prior_review(root, plan))
    elif command == 'base-context':
        print(compatibility_context(root, plan))
    elif command == 'base-planning-result':
        compatibility_planning_result(root, plan, *args)
    elif command == 'base-planning-failure':
        compatibility_planning_failure(root, plan)
    elif command == 'base-selection':
        print(compatibility_selection(root, plan))
    elif command == 'base-approve':
        compatibility_approve(root, plan, *args)
    elif command == 'base-run':
        compatibility_run(root, plan)
    elif command == 'base-barrier':
        compatibility_barrier(root, plan, *args)
    elif command == 'protected-refs':
        print('\n'.join(f'{head} {ref}' for ref, head in sorted(protected_refs(git(root, 'show-ref')).items())))
    elif command == 'check-protected-refs':
        before, after = args
        _, state = delivery_state(root, plan)
        check_protected_refs(Path(before).read_text(), Path(after).read_text(), state)
    elif command == 'planning-session':
        planning_session(root, name, *args)
    elif command == 'retrospective-planning':
        retrospective_planning(root, name, *args)
    elif command == 'execution-readers':
        require(not list(retrospective_readers(root)), 'retrospective readers are active; retry execution after they finish')
    elif command == 'draft-refresh':
        print(draft_refresh(root, plan, *args))
    elif command == 'meeting-integrity':
        print(meeting_integrity(root, plan, *args))
    elif command == 'meeting-source':
        print(meeting_source(root, plan, *args))
    elif command == 'completion-drift':
        _, state = delivery_state(root, plan)
        branch = state['branches'][state.get('active_role', 'work')]
        print(f"Recorded delivery branch: {branch}\nCurrent branch commit: {git(root, 'rev-parse', 'refs/heads/' + branch)}")
    elif command == 'completion-source':
        atomic(root, plan / 'history/completion-source.json',
               (canonical({'format': FORMAT, 'source': capture_source(root, plan)}) + '\n').encode(), immutable=True)
    elif command == 'worktrees-ready':
        worktrees_ready(root)
    elif command == 'worktree-path':
        print(worktree_path(root, args[0]))
    elif command == 'migrate-worktrees':
        migrate_worktrees(root, bool(args), args[0] if args else None)
    elif command == 'cleanup-worktrees':
        selected, *owners = args
        cleanup_worktrees(root, name if selected == '1' else None, bool(owners), owners[0] if owners else None)
    elif command in ('delete-worktrees', 'delete-worktrees-preflight'):
        force, *owners = args
        preflight = command == 'delete-worktrees-preflight'
        cleanup_worktrees(root, name, bool(owners) and not preflight, owners[0] if owners else None,
                          True, force == '1', preflight)
    elif command == 'revision-route':
        print(revision_route(root, plan))
    elif command == 'revision-lock-target':
        print(revision_lock_target(root, plan))
    elif command == 'revision-resolve':
        print(revision_resolve(root, plan))
    elif command == 'revision-begin':
        print(revision_begin(root, plan))
    elif command == 'revision-check':
        revision_check(root, plan)
    elif command == 'revision-finish':
        revision_finish(root, plan, *args)
    elif command == 'delivery-open':
        delivery_open(root, plan)
    elif command == 'contract':
        print(current_contract(root, plan).decode())
    elif command == 'guidance-session':
        print(guidance_session(root, plan, *args))
    elif command == 'guidance-audit':
        guidance_session_audit(root, *args)
    elif command == 'instruction-proposal-publish':
        instruction_proposal_publish(root, *args)
    elif command == 'planning-guidance':
        print(planning_guidance(root, plan, *args))
    elif command == 'planning-guidance-key':
        _, state = delivery_state(root, plan)
        print(canonical({'plan': digest(read(root, plan / 'plan.md')), 'start': state['start'], 'instructions': digest(read(root, '.lemurs/instructions.md'))}))

    elif command == "setup-validate":
        setup_script(root, args[0])
    elif command == "setup-keep-validate":
        kept_paths(args[0])
    elif command == "mort-eligible":
        sys.exit(0 if mort_recovery(root, plan) else 1)
    elif command == "tdd-validate":
        tdd_tasks(root, args[0])
    elif command == "tdd-enter":
        tdd_enter(root, plan, *args)
    elif command == "tdd-review":
        tdd_review(root, plan, *args)
    elif command == "tdd-red-check":
        tdd_evidence(root, plan)
        require(tdd_state(root, plan)['tasks'][args[0]].get('red'), 'red checkout unavailable')
    elif command == "tdd-red-path":
        red = tdd_state(root, plan)['tasks'][args[0]].get('red')
        print(worktree_path(root, red['path'], plan) if red else '')
    elif command == "tdd-context":
        print(tdd_context(root, plan, *args))
    elif command == "tdd-summary":
        retained = tdd_state(root, plan)
        item = retained['tasks'].get(args[0], {})
        # Targets that are not plan tasks (goal, base-checks, ...) charge the goal budget, as in tdd_budget.
        owner = item.get('owner') or (args[0] if re.fullmatch(r'T\d{3}', args[0]) else 'goal')
        print(f"- TDD recovery owner: `{owner}`; remaining: {tdd_remaining(retained, owner)}")
        print('- TDD evidence: ' + canonical(item))
    elif command == "tdd-owner":
        state = tdd_state(root, plan)
        item = tdd_tasks(root, plan / 'plan.md')[args[0]]
        print(f"owner {item['owner']}; deferred {state['tasks'][args[0]].get('deferred', 'none')}")
    elif command == "tdd-complete":
        tdd_complete(root, plan, *args)
    elif command == "tdd-budget":
        print(tdd_budget(root, plan, *args))
    elif command == "tdd-session":
        task, operation = args
        state = tdd_state(root, plan)
        tasks = tdd_tasks(root, plan / 'plan.md')
        owner = tasks[task]['owner'] if task in tasks else 'goal'
        if operation in ('begin', 'begin-mort'):
            require(not state.get('inflight'), 'previous session requires recovery')
            state['inflight'] = {'owner': owner, 'role': 'mort' if operation == 'begin-mort' else 'review'}
        elif operation == 'recover':
            interrupted = state.pop('inflight', None)
            owners = set(state.pop('pending_recovery', {}))
            if interrupted:
                owners.add(interrupted['owner'])
            for interrupted_owner in owners:
                state['budgets'][interrupted_owner] = state['budgets'].get(interrupted_owner, 0) + 1
        elif operation in ('finish', 'retry'):
            state.pop('inflight', None)
            if operation == 'retry':
                state.setdefault('pending_recovery', {})[owner] = True
        else:
            raise Invalid('unknown TDD session operation')
        save(root, plan / 'tdd.json', state)
    elif command == "repair-verify":
        print(repair_verification(root, plan, *args))
    elif command == "repair-verify-locks":
        parent, state = delivery_state(root, plan)
        require(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*:C\d{3}', args[0]), 'use OWNER:C001')
        names = [parent.name, args[0].split(':')[0]] + [r['plan'] for r in state['rounds'] if r['status'] == 'planning']
        pending = state.get('pending') or {}
        if pending.get('operation') == 'repair-verify':
            record = verification_repair_record(root, pending['record'])
            if record['inputs']['recovery']:
                names.append(record['inputs']['recovery']['plan'])
        for name in dict.fromkeys(names):
            require(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', name), 'invalid repair plan')
            print(name)
    elif command == "revision-inputs":
        revision_inputs(root, plan, *args)
    elif command == "revision-inputs-prepare":
        revision_inputs_prepare(root, plan, *args)
    elif command == "revision-inputs-finish":
        revision_inputs_finish(root, plan, *args)
    elif command == "blocker":
        parent, state = delivery_state(root, plan)
        state['blocker'] = args[0]
        if len(args) > 1:
            state['blocker_phase'] = args[1]
        else:
            state.pop('blocker_phase', None)
        store_delivery(root, parent, state)
    elif command == "preparation-issue":
        print(preparation_issue(root, plan, *args))
    elif command == "work-checkpoint":
        work_checkpoint(root, plan, *args)
    elif command == "author-approve":
        author_approve(root, plan)
    elif command == "handoff-finish":
        print(handoff_finish(root, plan))
    elif command == "lessons-refresh":
        print(lessons_refresh(root, plan, *args))
    elif command == "lessons-publish":
        result = lessons_publish(root, plan, *args)
        print('refreshed' if result == 'refreshed' else 'changed' if result else 'unchanged')
    elif command == "lessons-recover":
        path = safe(root, plan / 'guidance-publication.json')
        if path.exists() and load(root, path)['status'] == 'pending':
            print('changed' if lessons_publish(root, plan, load(root, path)['approval'], '', args[0]) else 'unchanged')
    elif command == "feedback-begin":
        print(feedback_begin(root, plan, materialize=False))
    elif command == "feedback-materialize":
        feedback_materialize(root, plan)
    elif command == "pr-review":
        print(pr_review(root, plan, *args))
    elif command == "feedback-meeting":
        print(feedback_meeting(root, plan, *args))
    elif command == "feedback-meeting-ready":
        feedback_meeting_ready(root, plan, *args)
    elif command == "feedback-meeting-context":
        print(feedback_meeting_context(root, plan))
    elif command == "feedback-classify":
        print(classification(root, plan, *args))
    elif command == "feedback-preflight":
        _, state = delivery_state(root, plan)
        meeting = state['rounds'][-1].get('meeting')
        if meeting:
            feedback_meeting_check(root, plan, meeting, revising=True)
        assert_feedback_baseline(root, state)
        value = classification_value(root, plan, plan / 'feedback-candidate/classification.json')
        feedback_validate(root, plan, value)
    elif command == "feedback-validate":
        feedback_validate(root, plan)
    elif command == "feedback-approve":
        feedback_approve(root, plan, *args)
    elif command == "correction-field":
        _, state = delivery_state(root, plan)
        require(state["rounds"][-1]["plan"] == plan.name, "unexpected correction round")
        print(state["rounds"][-1].get(args[0], ''))
    elif command == "correction-compact":
        compact_correction(root, plan, *args)
    elif command == "correction-finish":
        print(finish_correction(root, plan))
    elif command == "parent":
        print(delivery_state(root, plan)[0].name)
    elif command == "record-merge":
        print(record_merge(root, plan, *args))
    elif command == "target":
        value = target(root, plan, *args)
        print(f"{value['repository']} {value['base']} at {value['start']}")
    elif command == "groups":
        groups(root, args[0])
    elif command == "activate":
        activate_delivery(root, plan, *args)
    elif command == "status":
        delivery_status(root, plan)
    elif command == "meeting-result":
        value = meeting_result(root, plan, *args)
        print(value['result'] + '\n' + json.dumps(value, ensure_ascii=False))
    elif command == "message-json":
        print(json.dumps(message_record(plan, *args), ensure_ascii=False))
    elif command == "correction-withdraw":
        print(correction_withdraw(root, plan, *args))
    elif command == "pr-review-authorize":
        print(pr_review_authorize(root, plan, *args))
    elif command == "pr-review-json":
        print(json.dumps(pr_review_record(root, plan, *args), ensure_ascii=False))
    elif command == "status-json":
        print(json.dumps(status_record(root, plan, *args), ensure_ascii=False))
    elif command == "start":
        start_delivery(root, plan)
    elif command == "select-branch":
        select_branch(root, plan)
    elif command == "integration-refresh":
        integration_refresh(root, plan, *args)
    elif command == "integration-context":
        print(integration_context(root, plan))
    elif command == "integration-recover":
        print(integration_recover(root, plan))
    elif command == "integration-begin":
        integration_begin(root, plan, *args)
    elif command == "integration-commit":
        print('committed' if integration_commit(root, plan, *args) else '')
    elif command == "task-commit":
        task_commit(root, plan, *args)
    elif command == "accept":
        accept_delivery(root, plan, *args)
    elif command == "decision-context":
        print(decision_context(root, plan))
    elif command == "guidance-decision":
        print(guidance_decision(root, plan, *args))
    elif command == "guidance-begin":
        print(guidance_begin(root, plan))
    elif command == "guidance-attempt":
        print(guidance_attempt(root, plan, *args))
    elif command == "guidance-accept":
        guidance_accept(root, plan, *args)
    elif command == "guidance-findings":
        print(guidance_findings(root, plan))
    elif command == "prepare":
        print(prepare_history(root, plan, *args))
    elif command == "pr-summary-check":
        validate_pr_summary(args)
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
    elif command == "approval-knowledge":
        value = load(root, plan / 'approval.json')
        require(approval_knowledge(root, plan, value), 'approval knowledge snapshot is missing')
        print(value['knowledge']['path'])
    elif command == "approval-invalidate":
        approval_invalidate(root, plan)
    elif command == "approval-record":
        approval_record(root, plan, *args)
    elif command == "approval-reviewers":
        print(' '.join(approval_reviewers(load(root, plan / 'approval.json'), root)))
    elif command == "approval-report":
        print(approval_report(root, plan, *args))
    elif command == "approval-seal":
        print(approval_seal(root, plan, *args))
    elif command == "approval-check":
        print(approval_check(root, plan, *args))
    else:
        raise Invalid(f"unknown delivery operation: {command}")


if __name__ == "__main__":
    def interrupted(signum, frame):
        for interrupted_signal in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(interrupted_signal, signal.SIG_IGN)
        raise KeyboardInterrupt

    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, interrupted)
    try:
        main()
    except KeyboardInterrupt:
        progress('Delivery cancelled; preparation and verification evidence retained.')
        sys.exit(130)
    except (Invalid, OSError, ValueError, KeyError) as error:
        print(f"lemurs: delivery: {error}", file=sys.stderr)
        sys.exit(1)
