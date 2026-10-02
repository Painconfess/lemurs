#!/usr/bin/env python3
"""Controller-owned team retrospective state. Python standard library only."""
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import uuid


ROLES = ['mort', 'julien', 'clover', 'maurice']


def require(condition, message):
    if not condition:
        raise ValueError(message)


def safe(path):
    for part in [path, *path.parents]:
        require(not part.is_symlink(), f'symlink is not allowed: {part}')
    return path


def read(path):
    return json.loads(safe(path).read_text())


def write(path, value):
    safe(path)
    temp = path.with_suffix('.tmp')
    safe(temp).write_text(json.dumps(value, indent=2) + '\n')
    os.replace(temp, path)


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def git(root):
    def run(*args):
        return subprocess.run(['git', '-C', str(root), *args], capture_output=True,
                              text=True, check=False).stdout.strip()
    return {'head': run('rev-parse', '--verify', 'HEAD') or 'unavailable',
            'worktree': run('status', '--short', '--untracked-files=all') or 'clean',
            'diff': run('diff', '--no-ext-diff', '--binary'),
            'staged': run('diff', '--no-ext-diff', '--cached', '--binary')}


def latest(base):
    completed = []
    for path in sorted(base.glob('*/state.json')):
        state = read(path)
        if state['status'] == 'completed':
            completed.append(state)
    return max(completed, key=lambda s: s['completed']) if completed else None


def refresh(state, base):
    previous = latest(base)
    source = previous['id'] if previous else None
    if state.get('commitment_source') != source:
        state['proposal'] = None
        state['commitment_source'] = source
    state['commitments'] = previous['proposal']['commitments'] if previous else []


def snapshot(root, directory, plans):
    manifest = {}
    for plan in plans:
        source = safe(root / '.lemurs/plans' / plan)
        paths = [source / 'plan.md']
        for name in ['revision.md', 'retrospective.md']:
            if (source / name).exists():
                paths.append(source / name)
        for name in ['history', 'runs', 'reviews', 'retrospectives']:
            folder = safe(source / name)
            if folder.exists():
                paths.extend(sorted(folder.rglob('*.md')))
        for path in paths:
            content = safe(path).read_bytes()
            relative = path.relative_to(root / '.lemurs/plans')
            target = directory / 'evidence' / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(content)
            target.chmod(0o444)
            manifest[str(relative)] = hashlib.sha256(content).hexdigest()
    return manifest


def strings(value, label):
    require(isinstance(value, list) and all(isinstance(x, str) and x.strip() for x in value),
            f'{label} must be a list of nonempty strings')


def text_fields(value, fields):
    require(isinstance(value, dict), 'expected an object')
    for key in fields:
        require(isinstance(value.get(key), str) and value[key].strip(), f'missing {key}')


def validate(proposal, state):
    require(isinstance(proposal, dict), 'report must be a JSON object')
    strings(proposal.get('successes'), 'successes')
    strings(proposal.get('uncertainties'), 'uncertainties')
    findings = proposal.get('findings')
    actions = proposal.get('commitments')
    require(isinstance(findings, list) and isinstance(actions, list), 'findings and commitments must be arrays')
    ids = set()
    for finding in findings:
        text_fields(finding, ['id', 'incident', 'impact', 'root_causes', 'prevention'])
        require(finding['id'] not in ids, 'duplicate finding ID')
        ids.add(finding['id'])
        strings(finding.get('causal_chain'), 'causal_chain')
        strings(finding.get('missing_evidence'), 'missing_evidence')
        require(finding['causal_chain'] or finding['missing_evidence'],
                'incident needs a causal chain or explicit investigation gaps')
        evidence = finding.get('evidence')
        require(isinstance(evidence, list) and evidence, 'finding requires classified evidence')
        for item in evidence:
            text_fields(item, ['kind', 'detail'])
            require(item['kind'] in ['repository', 'user-report', 'hypothesis'], 'invalid evidence kind')
            if item['kind'] == 'repository':
                require(item['detail'] in state['manifest'], 'repository evidence must name a snapshot file')
    old = {a['id']: a for a in state['commitments']}
    seen = set()
    for action in actions:
        text_fields(action, ['id', 'owner', 'action', 'success_check', 'finding', 'status'])
        aid = action['id']
        require(aid not in seen, 'duplicate commitment ID')
        seen.add(aid)
        require(action['status'] in ['open', 'done', 'dropped'], 'invalid commitment status')
        if aid not in old:
            require(re.fullmatch(re.escape(state['id']) + r'-A[1-9][0-9]*', aid), 'new commitment ID must be MEETING-ID-A1 etc.')
            require(action['finding'] in ids, 'new commitment requires a related finding')
        else:
            for key in ['owner', 'action', 'success_check', 'finding']:
                require(action[key] == old[aid][key], f'cannot rewrite carried commitment {aid}: {key}')
        if action['status'] == 'done':
            text_fields(action, ['evidence'])
        if action['status'] == 'dropped':
            text_fields(action, ['reason'])
        action.setdefault('target', 'before the next team retro')
        text_fields(action, ['target'])
    require(set(old) <= seen, 'carry forward every prior commitment, including done and dropped')
    return proposal


def render(state):
    p = state['proposal']
    lines = [f"# Team retrospective: {state['id']}", '',
             f"Plans: {', '.join(state['plans'])}", f"Evidence HEAD: {state['git']['head']}",
             f"Commitments carried from: {state['commitment_source'] or 'none'}", '', '## What went well']
    lines.extend('- ' + s for s in p['successes'])
    lines += ['', '## Incidents and Five Whys']
    for f in p['findings']:
        lines += ['', f"### {f['id']}: {f['incident']}", f"Impact: {f['impact']}", '', 'Evidence:']
        for e in f['evidence']:
            detail = e['detail']
            if e['kind'] == 'repository':
                detail = f'[{detail}](evidence/{detail})'
            lines.append(f"- {e['kind']}: {detail}")
        lines += ['', 'Causal chain:'] + [f'{i}. {s}' for i, s in enumerate(f['causal_chain'], 1)]
        lines += [f"Root causes / contributing factors: {f['root_causes']}", f"Prevention: {f['prevention']}",
                  'Missing evidence / investigation:'] + ['- ' + s for s in f['missing_evidence']]
    lines += ['', '## Uncertainty and disagreement'] + ['- ' + s for s in p['uncertainties']]
    lines += ['', '## Prevention commitments (priority order)']
    for a in p['commitments']:
        lines += ['', f"### {a['id']} [{a['status']}]", *[f'{k}: {a[k]}' for k in
                  ['owner', 'action', 'success_check', 'finding', 'target', 'evidence', 'reason'] if k in a]]
    return '\n'.join(lines) + '\n'


def save(directory, state):
    write(directory / 'state.json', state)
    safe(directory / 'discussion.md').write_text('\n\n'.join(
        f"## {t['role']}\n\n{t['text']}" for t in state['turns']) + '\n')


def main():
    root = Path(sys.argv[1])
    command, *args = sys.argv[2:]
    base = safe(root / '.lemurs/retrospectives')
    if command == 'list':
        for path in sorted(base.glob('*/state.json')):
            s = read(path)
            print(s['id'], s['status'], ', '.join(s['plans']))
        return
    if command == 'create':
        require(args and len(set(args)) == len(args), 'select unique plans')
        ident = datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%SZ-') + uuid.uuid4().hex[:8]
        directory = safe(base / ident)
        directory.mkdir(parents=True)
        state = {'id': ident, 'status': 'draft', 'created': now(), 'plans': args,
                 'git': git(root), 'turns': [], 'pending': ROLES[:], 'mode': 'discussion',
                 'proposal': None, 'commitment_source': None}
        state['manifest'] = snapshot(root, directory, args)
        refresh(state, base)
        save(directory, state)
        print(ident)
        return
    ident, *args = args
    require(re.fullmatch(r'[0-9]{8}T[0-9]{6}Z-[a-f0-9]{8}', ident), 'invalid meeting ID')
    directory = safe(base / ident)
    state = read(directory / 'state.json')
    if command == 'plans':
        print('\n'.join(state['plans']))
        return
    require(state['status'] == 'draft', 'completed retrospectives are immutable')
    if command == 'resume':
        refresh(state, base)
        state['resumed_git'] = git(root)
        drift = state['resumed_git'] != state['git']
        for path, digest in state['manifest'].items():
            require(hashlib.sha256(safe(directory / 'evidence' / path).read_bytes()).hexdigest() == digest,
                    'retained evidence snapshot changed')
            current = safe(root / '.lemurs/plans' / path)
            drift |= not current.is_file() or hashlib.sha256(current.read_bytes()).hexdigest() != digest
        print('Original evidence snapshot retained. Later repository drift: ' + ('yes' if drift else 'no'))
    elif command == 'next':
        if state['pending']:
            print(state['pending'][0])
        return
    elif command == 'context':
        print('Meeting ID:', ident)
        print('Original evidence Git state:', json.dumps(state['git']))
        print('Resume Git state (later drift):', json.dumps(state.get('resumed_git')))
        print('Current approved commitments:', json.dumps(state['commitments']))
        print('Evidence boundary: only the following selected current-execution snapshots.')
        for path in state['manifest']:
            print(f'\n--- Snapshot: {path} ---\n' + safe(directory / 'evidence' / path).read_text())
        print('\n--- Saved discussion ---')
        for turn in state['turns']:
            print(f"\n{turn['role']}: {turn['text']}")
        print('\nResponse mode:', state['mode'])
        return
    elif command == 'enqueue':
        require(not state['pending'], 'unfinished turn: use /retry first')
        message = sys.stdin.read().strip()
        require(message, 'empty message')
        match = re.match(r'^@(mort|julien|clover|maurice|all)(?:\s|$)', message)
        target = match[1] if match else 'maurice'
        state['pending'] = ROLES[:] if target == 'all' else [target]
        state['turns'].append({'role': 'user', 'text': message})
        state['proposal'] = None
        state['mode'] = 'discussion'
    elif command == 'finish':
        require(not state['pending'], 'unfinished turn: use /retry first')
        refresh(state, base)
        state['proposal'] = None
        state['pending'] = ['maurice']
        state['mode'] = 'report'
    elif command == 'reply':
        role = args[0]
        require(state['pending'] and role == state['pending'][0], 'unexpected participant')
        reply = sys.stdin.read().strip()
        require(reply, 'empty reply')
        if state['mode'] == 'report':
            proposal = validate(json.loads(reply), state)
            state['proposal'] = proposal
            safe(directory / 'preview.md').write_text(render(state))
        state['turns'].append({'role': role, 'text': reply})
        state['pending'].pop(0)
        if state['mode'] == 'discussion':
            print(reply)
    elif command == 'proposal':
        if state['proposal']:
            print(safe(directory / 'preview.md').read_text(), end='')
        return
    elif command == 'reject':
        state['proposal'] = None
        state['mode'] = 'discussion'
        state['turns'].append({'role': 'user', 'text': 'Report preview rejected; continue discussion.'})
    elif command == 'approve':
        previous_source = state['commitment_source']
        refresh(state, base)
        if previous_source != state['commitment_source']:
            save(directory, state)
            raise ValueError('commitments changed; use /finish to regenerate the preview')
        require(state['proposal'] is not None and not state['pending'], 'no current report proposal')
        validate(state['proposal'], state)
        # The atomic state replacement is the publication point. Draft artifacts never carry actions.
        safe(directory / 'report.md').write_text(render(state))
        write(directory / 'actions.json', state['proposal']['commitments'])
        state['status'] = 'completed'
        state['completed'] = now()
    else:
        raise ValueError('unknown retrospective operation')
    save(directory, state)
    if state['status'] == 'completed':
        for path in directory.rglob('*'):
            if path.is_file():
                safe(path).chmod(0o444)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, KeyError, TypeError) as error:
        sys.exit(f'lemurs retro: {error}')
