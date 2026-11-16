#!/usr/bin/env python3
"""Offline GitHub boundary backed by real temporary Git remotes."""
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import unquote

args = sys.argv[1:]
path = Path(os.environ['HOME']) / 'mock-github.json'
state = json.loads(path.read_text()) if path.exists() else {'prs': [], 'feedback': {}}


def option(name, default=None):
    return args[args.index(name) + 1] if name in args else default


def head(branch):
    text = subprocess.check_output(['git', 'ls-remote', '--heads', 'origin', 'refs/heads/' + branch], text=True)
    if not text.strip():
        raise SystemExit('missing target branch')
    return text.split()[0]


def save():
    path.write_text(json.dumps(state))


if args[:2] == ['repo', 'view']:
    result = {'nameWithOwner': 'example/project', 'viewerPermission': 'WRITE'}
elif args == ['api', 'user']:
    result = {'login': 'author'}
elif args[:1] == ['api'] and '/branches/' in args[1]:
    result = {'commit': {'sha': head(unquote(args[1].split('/branches/')[1]))}}
elif args[:1] == ['api'] and '/collaborators/' in args[1]:
    assert '--include' in args and '--silent' in args
    username = unquote(args[1].split('/collaborators/')[1])
    known = {item['login'] for page in state['feedback'].get('collaborators?affiliation=all', []) for item in page}
    print('HTTP/2.0 204 No Content' if username in known else 'HTTP/2.0 404 Not Found')
    raise SystemExit(0 if username in known else 1)
elif args[:1] == ['api'] and '--paginate' in args:
    assert '--slurp' in args
    endpoint = args[1].removeprefix('repos/example/project/')
    result = state['feedback'].get(endpoint, [[], []])
elif args[:2] == ['pr', 'list']:
    result = [pr for pr in state['prs'] if pr['headRefName'] == option('--head') and (not option('--base') or pr['baseRefName'] == option('--base'))]
elif args[:2] == ['pr', 'create']:
    assert '--draft' in args and option('--repo') == 'example/project'
    number = len(state['prs']) + 1
    result = {'number': number, 'url': f'https://github.com/example/project/pull/{number}',
              'headRefName': option('--head'), 'baseRefName': option('--base'), 'headRefOid': head(option('--head')),
              'isDraft': True, 'state': 'OPEN', 'body': Path(option('--body-file')).read_text(), 'statusCheckRollup': []}
    if os.environ.get('MOCK_GH_CI_FAILURE') == '1':
        result['statusCheckRollup'] = [{'name': 'focused', 'status': 'COMPLETED', 'conclusion': 'FAILURE'}]
    elif os.environ.get('MOCK_GH_CI_SUCCESS') == '1':
        result['statusCheckRollup'] = [{'name': 'focused', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}]
    state['prs'].append(result)
    save()
    if os.environ.get('MOCK_GH_LOST_CREATE') == '1':
        raise SystemExit('lost create response after server accepted PR')
elif args[:2] == ['pr', 'view']:
    result = next(pr for pr in state['prs'] if str(pr['number']) == args[2])
    result['headRefOid'] = head(result['headRefName'])
    if 'statusCheckRollup' in option('--json', '') and result['number'] == 2:
        sequence = state.get('ci_sequence', [])
        if sequence:
            result.update(sequence.pop(0))
        if 'ci_after' in state:
            elapsed = int(Path(os.environ['QUOTA_CLOCK']).read_text()) - 1800000000
            result['statusCheckRollup'] = state['ci_after']['checks'] if elapsed >= state['ci_after']['seconds'] else []
        save()
elif args[:2] in (['pr', 'edit'], ['pr', 'ready'], ['pr', 'close'], ['pr', 'reopen']):
    result = next(pr for pr in state['prs'] if str(pr['number']) == args[2])
    if args[1] == 'edit':
        result['body'] = Path(option('--body-file')).read_text()
    elif args[1] == 'ready':
        result['isDraft'] = '--undo' in args
        result.update(state.get('on_ready', {}))
    elif args[1] == 'reopen':
        result['state'] = 'OPEN'
    else:
        result['state'] = 'CLOSED'
    save()
    if os.environ.get('MOCK_GH_LOST_CLOSE') == '1' and args[1] == 'close':
        raise SystemExit('lost close response after server closed author draft')
else:
    raise SystemExit('unexpected gh operation: ' + repr(args))
print(json.dumps(result))
