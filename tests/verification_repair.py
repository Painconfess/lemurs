"""Explicit command repair preserves ownership, evidence, and recovery boundaries."""
import copy
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import delivery as d


def rejected(call, message):
    try:
        call()
    except d.Invalid as error:
        assert message in str(error), error
    else:
        raise AssertionError('expected rejection: ' + message)


def document(command):
    return ('lemurs: 5\nstatus: completed\n## Review Commits\n'
            '#### C001 Feature\n- Tasks: T001\n- Verify: ' + command + '\n'
            '## Tasks\n### T001 [done] Feature\n- TDD: exception\n')


command = 'printf "%s\\n" "$(printf harmless-output)"'
wrapped = '`' + command + '`'
assert d.unwrap_verification(wrapped) == command
assert d.unwrap_verification('` printf \'%s\\n\' "$(printf inner)" `') == ' printf \'%s\\n\' "$(printf inner)" '
for invalid in ('', '`', '``', '`  `', '```echo hi```', '``echo hi``', '`echo hi', 'echo hi`', 'echo hi', '`echo one` `echo two`', '`echo "`echo nested`"`'):
    rejected(lambda: d.unwrap_verification(invalid), 'exactly one')
assert subprocess.run(['bash', '-c', wrapped], capture_output=True).returncode == 127
assert subprocess.run(['bash', '-c', command], capture_output=True).returncode == 0

with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary).resolve()
    subprocess.run(['git', 'init', '-q', '-b', 'work', str(root)], check=True)
    for key, value in [('user.name', 'Test'), ('user.email', 'test@example.invalid'), ('commit.gpgsign', 'false')]:
        d.git(root, 'config', key, value)
    (root / '.gitignore').write_text('/.lemurs/\n')
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'base')
    base = d.git(root, 'rev-parse', 'HEAD')
    (root / 'feature').write_text('accepted\n')
    d.git(root, 'add', '.')
    d.git(root, 'commit', '-qm', 'feature')
    head = d.git(root, 'rev-parse', 'HEAD')
    parent = root / '.lemurs/plans/feature'
    (parent / 'history').mkdir(parents=True)
    (parent / 'plan.md').write_text(document(wrapped))
    (parent / 'history/activation.md').write_text(document(wrapped))
    for name in ('instructions.md', 'knowledge.md'):
        (root / '.lemurs' / name).write_text('guidance\n')
    d.store_delivery(root, parent, {'format': 1, 'checkout': str(root)})
    snap = d.approval_begin(root, parent, 'final', 'goal', '')
    for reviewer in d.REVIEWERS:
        report = parent / (reviewer + '.md')
        report.write_text(f'# {reviewer.title()} final review\n- Plan: `feature`\n- Target: `goal`\n\n'
                         '## Outcome\n\napprove\n\n## Feedback\n\nOK\n\n## Evidence\n\nChecked\n\n## User Decision\n\nnone\n')
        d.approval_record(root, parent, reviewer, str(report), snap, '')
    state = {'format': 1, 'checkout': str(root), 'base': 'master', 'start': base,
             'stage': 'draft-preparation', 'started': True, 'active_role': 'work',
             'branches': {'work': 'work', 'draft': 'draft'}, 'prs': {}, 'pending': None,
             'rounds': [], 'groups': d.groups(root, parent / 'plan.md'),
             'commits': [{'plan': parent.name, 'task': 'T001', 'group': 'C001', 'head': head, 'empty': False}],
             'accepted': {'plan': parent.name, 'head': head, 'tree': d.git(root, 'rev-parse', 'HEAD^{tree}'),
                          'approval': d.approval_seal(root, parent, ''), 'prerequisites': '',
                          'guidance': {name: d.digest(d.read(root, '.lemurs/' + name)) for name in ('instructions.md', 'knowledge.md')}}}
    d.store_delivery(root, parent, state)
    rejected(lambda: d.prepare_history(root, parent, 'draft'), 'verification')
    state = d.delivery_state(root, parent)[1]
    failed = copy.deepcopy(state['preparation'])
    logs = {str(p): p.read_bytes() for p in (parent / 'preparation').glob('*.log')}
    assert logs
    selector = 'feature:C001'
    def apply():
        token = d.repair_verification(root, parent, selector, 'token')
        return d.repair_verification(root, parent, selector, 'apply', token)
    def reset(value=state):
        d.store_delivery(root, parent, copy.deepcopy(value))
    # Preview/decline has no state writes; token binds the exact shown snapshot.
    before = (parent / 'delivery.json').read_bytes()
    preview = d.repair_verification(root, parent, selector, 'preview')
    assert 'Old:' in preview and 'New:' in preview
    token = d.repair_verification(root, parent, selector, 'token')
    assert (parent / 'delivery.json').read_bytes() == before
    changed = copy.deepcopy(state); changed['blocker'] = 'changed'
    reset(changed)
    rejected(lambda: d.repair_verification(root, parent, selector, 'apply', token), 'inputs changed')
    reset()
    for change, message in (({'prs': {'draft': {}}}, 'unpublished'),
                            ({'pending': {'operation': 'push'}}, 'publication'),
                            ({'pending': {'operation': 'create-pr'}}, 'publication'),
                            ({'pending': {'operation': 'revision-inputs'}}, 'pending operation')):
        reset(dict(state, **change)); rejected(apply, message)
    reset()
    rejected(lambda: d.repair_verification(root, parent, 'missing:C001', 'token'), 'missing verification owner')
    rejected(lambda: d.repair_verification(root, parent, 'feature:C002', 'token'), 'missing or ambiguous')
    duplicate = copy.deepcopy(state)
    duplicate['verification_contributions'] = {'feature': {'groups': state['groups'] * 2, 'source': 'fixture'}}
    reset(duplicate); rejected(apply, 'missing or ambiguous'); reset()
    (root / 'feature').write_text('dirty\n')
    rejected(apply, 'working tree changes')
    (root / 'feature').write_text('accepted\n')
    (root / '.lemurs/instructions.md').write_text('stale\n')
    rejected(apply, 'instructions.md changed')
    (root / '.lemurs/instructions.md').write_text('guidance\n')
    # Exercise the source controller's terminal, default-No, and actual lock guards.
    project = Path(__file__).resolve().parents[1]
    script = root / '.lemurs/repair-controller.sh'
    source = (project / 'bin/lemurs').read_text().rsplit('\nmain "$@"', 1)[0]
    script.write_text(source + '\nSCRIPT_DIR="$1/bin"\nshift\n'
                      'require_current_plan_contract() { :; }\n'
                      'trap release_lock EXIT\ncmd_pr "$@"\n')
    def controller(reply=None, *options):
        args = ['bash', str(script), str(project), 'feature', '--repair-verify', selector, *options]
        env = dict(os.environ, TERMINAL_PROMPT='Apply this verification repair and close the displayed unused recovery? [y/N]')
        if reply is not None:
            args = [sys.executable, str(project / 'tests/feedback-terminal.py'), reply, *args]
        return subprocess.run(args, cwd=root, env=env, capture_output=True, text=True, timeout=30)
    response = controller()
    assert response.returncode and 'requires a terminal' in response.stderr, response
    response = controller(None, '--fix')
    assert response.returncode and 'choose one pr action' in response.stderr, response
    before = (parent / 'delivery.json').read_bytes()
    response = controller('')
    assert response.returncode == 0 and 'declined' in response.stdout, response
    assert (parent / 'delivery.json').read_bytes() == before
    for lock in (root / '.lemurs/.lock', root / '.lemurs/.locks/plans/feature'):
        lock.mkdir(parents=True)
        (lock / 'pid').write_text(str(os.getpid()) + '\n')
        response = controller('yes')
        assert response.returncode and 'locked by another' in response.stdout, response
        (lock / 'pid').unlink(); lock.rmdir()
    response = controller('yes')
    assert response.returncode == 0 and 'Verification repaired' in response.stdout, response
    reset()
    # Legacy contribution reconstruction plus a second owner sharing C001.
    other = parent.with_name('other')
    (other / 'history').mkdir(parents=True)
    (other / 'history/activation.md').write_text(document('test -f feature'))
    state.pop('verification_contributions', None)
    state['rounds'] = [{'plan': 'other', 'status': 'completed'}]
    state['groups'][0]['checks'] = [wrapped, 'test -f feature']
    reset()
    apply()
    repaired = d.delivery_state(root, parent)[1]
    assert repaired['groups'][0]['checks'] == [command, 'test -f feature'], repaired
    assert repaired['preparations'][-1] == failed
    reference = repaired['verification_contributions']['feature']['repairs']['C001']
    record = d.verification_repair_record(root, reference)
    assert record['before'] == wrapped and record['after'] == command
    assert (parent / 'plan.md').read_text() == document(wrapped)
    assert (parent / 'history/activation.md').read_text() == document(wrapped)
    assert all(Path(p).read_bytes() == content for p, content in logs.items())
    rejected(apply, 'exactly one')
    tampered = copy.deepcopy(repaired)
    tampered['verification_contributions']['feature']['groups'][0]['verify'] = 'true'
    rejected(lambda: d.verification_contributions(root, parent, tampered), 'contribution changed')
    prepared = Path(d.prepare_history(root, parent, 'draft'))
    successful = d.delivery_state(root, parent)[1]['preparation']
    assert successful['complete'] and successful['specification']['checks']['C001'] == [command, 'test -f feature']
    assert successful['path'] != failed['path'] and d.git(prepared, 'rev-parse', 'HEAD^{tree}') == state['accepted']['tree']
    # A retained internal preparation child and revision session close without activation.
    reset()
    child = parent.with_name('feature-fix-001')
    child.mkdir()
    (child / 'plan.md').write_text(document(wrapped).replace('completed', 'draft'))
    (child / 'classification.json').write_text('{"retained": true}\n')
    d.save(root, child / 'delivery-link.json', {'format': 1, 'parent': parent.name})
    state['preparations'] = [state.pop('preparation')]
    state.update(stage='corrections', pending={'operation': 'feedback-plan', 'plan': child.name}, blocker='failed preparation')
    state['rounds'].append({'plan': child.name, 'status': 'planning', 'internal': True, 'role': 'work',
                            'feedback': [{'id': 'preparation:failure'}]})
    reset()
    session_dir = parent / 'history/revision-test'
    session_dir.mkdir()
    (session_dir / 'source.patch').write_text('retained source\n')
    session = {'format': 1, 'plan': child.name, 'directory': str(session_dir), 'source': d.selected_source(root, child),
               'contract_hash': d.digest(d.current_contract(root, parent))}
    d.save(root, parent / 'revision-session.json', session)
    for key, value in [('status', 'active'), ('internal', False)]:
        invalid = copy.deepcopy(state); invalid['rounds'][-1][key] = value
        reset(invalid); rejected(apply, 'unactivated')
    reset()
    lock = root / '.lemurs/.locks/plans' / child.name
    lock.mkdir(parents=True)
    (lock / 'pid').write_text(str(os.getpid()) + '\n')
    response = controller('yes')
    assert response.returncode and 'locked by another' in response.stdout, response
    (lock / 'pid').unlink(); lock.rmdir()
    token = d.repair_verification(root, parent, selector, 'token')
    (child / 'classification.json').write_text('{"retained": false}\n')
    rejected(lambda: d.repair_verification(root, parent, selector, 'apply', token), 'inputs changed')
    (child / 'classification.json').write_text('{"retained": true}\n')
    # Crash after the atomic replacement leaves an approved recoverable operation.
    finish = d.finish_verification_repair
    def crash(*args):
        raise RuntimeError('simulated interruption')
    d.finish_verification_repair = crash
    try:
        apply()
    except RuntimeError:
        pass
    else:
        raise AssertionError('missing interruption')
    d.finish_verification_repair = finish
    pending = d.delivery_state(root, parent)[1]
    assert pending['pending']['operation'] == 'repair-verify'
    rejected(lambda: d.delivery_open(root, parent), 'pending verification repair')
    locks = subprocess.run([sys.executable, '-B', str(project / 'lib/delivery.py'), str(root),
                            'repair-verify-locks', parent.name, selector], capture_output=True, text=True, check=True)
    assert child.name in locks.stdout.splitlines()
    # A second crash after resolving the session but before clearing pending is idempotent.
    store = d.store_delivery
    def crash_final(root, plan, value):
        if value.get('pending') is None:
            raise RuntimeError('interrupted final save')
        store(root, plan, value)
    d.store_delivery = crash_final
    try:
        apply()
    except RuntimeError:
        pass
    else:
        raise AssertionError('missing final interruption')
    d.store_delivery = store
    apply()
    closed = d.delivery_state(root, parent)[1]
    assert closed['stage'] == 'draft-preparation' and closed['pending'] is None and 'blocker' not in closed
    assert closed['rounds'][-1]['status'] == 'superseded'
    assert not (parent / 'revision-session.json').exists()
    assert not (child / 'history/activation.md').exists()
    assert (child / 'classification.json').read_text() == '{"retained": true}\n'
    assert d.load(root, session_dir / 'outcome.json')['action'] == 'repair-verify'
    d.delivery_open(root, parent)
    reference = closed['verification_contributions']['feature']['repairs']['C001']
    immutable = Path(reference['path'])
    original_record = immutable.read_bytes()
    immutable.chmod(0o600)
    immutable.write_bytes(original_record + b' ')
    rejected(lambda: d.verification_contributions(root, parent, closed), 'record changed')
    immutable.write_bytes(original_record)
    immutable.chmod(0o444)
    assert all(Path(p).read_bytes() == content for p, content in logs.items())

print('verification command repair checks passed')
