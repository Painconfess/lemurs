#!/usr/bin/env python3
"""Opt-in behavioral comparison. Capture real source prompts; never call providers in CI."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
ROLES = ('maurice', 'mort', 'julien', 'clover', 'retrospective', 'team')


def role_of(prompt):
    if '--- Team retrospective participant:' in prompt:
        return 'team'
    for role in ROLES[:-1]:
        if f'--- Lemurs {role} instructions ---' in prompt:
            return role
    raise ValueError('no role in captured prompt')


def capture(provider, cwd):
    prompt = sys.stdin.read()
    directory = Path(os.environ['PRINCIPLES_CAPTURE_DIR'])
    directory.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode='w', suffix='.json', dir=directory, delete=False) as file:
        json.dump(dict(provider=provider, cwd=cwd, role=role_of(prompt), prompt=prompt), file)


def captures(directory):
    return [json.loads(p.read_text()) for p in sorted(Path(directory).glob('*.json'))]


def check(directory):
    seen = set()
    paths = set()
    for record in captures(directory):
        prompt, role, provider = record['prompt'], record['role'], record['provider']
        seen.add((provider, role))
        for marker in ('--- Interactive result file ---', '--- Review-driven Maurice replan ---',
                       '--- Julien task review ---', '--- Julien final goal review ---'):
            if marker in prompt:
                paths.add((provider, marker))
        if role == 'mort' and '--- Interactive result file ---' not in prompt:
            paths.add((provider, 'autonomous Mort'))
        assert 'Run task-relevant verification with the shared tooling access' not in prompt
        if role in ('mort', 'julien'):
            for text in ('inspect retained evidence and the intervening changes',
                         'behavior, assertions, dependencies, relevant environment assumptions, and verification coverage',
                         'a whitespace-only diff is not sufficient proof',
                         'distinguish reused results from checks executed now',
                         'Rerun affected checks when validity is uncertain or behavior changed',
                         'Preserve explicit execution requirements',
                         'mandatory independent RED CHECKOUT verification',
                         'reusing test evidence never reuses an invalidated approval'):
                assert text in prompt, (role, text)
        if role in ('maurice', 'mort', 'julien'):
            for text in ('Planned `Verify` commands are the minimum required verification',
                         'shared constants, injected dependencies, configuration or seed consumers',
                         'migration/reset fixtures'):
                assert text in prompt, (role, text)
        if role == 'mort':
            assert 'reassess affected-test coverage from the complete task diff' in prompt
            assert 'incorrect approved tests still require the existing correction flow' in prompt
        if role == 'julien':
            for text in ('Independently derive affected-test coverage',
                         'concrete coverage gap remains', 'analogous changed consumers',
                         'Distinguish inherited defects from regressions'):
                assert text in prompt, text
        if role == 'mort':
            for text in ('complete task diff, including new files', 'formatting, naming, imports, unused fixtures, and scenario readability',
                         'cheap convention checks before expensive verification', 'Record the checks performed in `LEMURS_VERIFICATION`'):
                assert text in prompt, text
        if role == 'julien':
            assert 'Delegate ordinary formatting and readability judgments to Clover' in prompt
            assert 'when they are explicit task deliverables' in prompt
            assert 'run the specified checks in RED CHECKOUT' in prompt
        if role == 'clover':
            for text in ('Use Julien’s applicable behavioral verification', 'state the reason before the check',
                         'retain it in `LEMURS_EVIDENCE`', 'supplied preparation evidence',
                         'independent blocking judgments'):
                assert text in prompt, text
        shared = '--- Lemurs shared engineering principles ---'
        assert prompt.count(shared) == 1, (provider, role, 'shared inclusion')
        assert prompt.count('# Shared engineering principles') == (0 if 'CUSTOM_PRINCIPLES' in prompt else 1)
        for text in ('Keep deliverables about the project',
                     'Delivered source, tests, documentation, configuration, and filenames',
                     'no internal plan names, task/group IDs, correction-plan IDs, `.lemurs` paths, agent-role attribution, or workflow commentary',
                     'Allow necessary ignore entries, existing branch naming, and descriptive commit titles without internal identifiers',
                     'Preserve private `.lemurs` records and operational output',
                     'Maurice must keep titles and plan sections used in PR descriptions free of internal orchestration references',
                     'Mort must check the complete change, including new files',
                     'Clover must treat violations as required corrections during code and history review',
                     'legitimate references required by an explicit task developing or documenting Lemurs remain valid'):
            assert (text in prompt) == ('CUSTOM_PRINCIPLES' not in prompt), (provider, role, text)
        title = 'team retrospective' if role == 'team' else role
        assert prompt.index(shared) < prompt.index(f'--- Lemurs {title} instructions ---')
        primary = 'AGENTS' if provider == 'codex' else 'CLAUDE'
        supplemental = 'CLAUDE' if provider == 'codex' else 'AGENTS'
        ordered = [f'--- Lemurs {title} instructions ---',
                   f'--- Supplemental {supplemental}.md', f'--- Primary {primary}.md',
                   '--- Private repository guidance', '--- Repository knowledge']
        if role in ('maurice', 'mort', 'julien', 'clover'):
            ordered.insert(1, '--- Lemurs plan format contract ---')
        positions = [prompt.index(item) for item in ordered]
        assert positions == sorted(positions), (provider, role, positions)
    assert seen == {(p, r) for p in ('codex', 'claude') for r in ROLES}, seen
    assert len(paths) == 10, paths
    with tempfile.TemporaryDirectory() as temporary:
        for name, spec in SCENARIOS.items():
            root, _, _ = fixture(Path(temporary) / name, name,
                                 template(captures(directory), 'codex', spec['role']))
            if name.startswith('consumer-'):
                planned = subprocess.run([sys.executable, '-B', 'check.py'], cwd=root, capture_output=True)
                downstream = subprocess.run([sys.executable, '-B', 'test_reset.py'], cwd=root, capture_output=True)
                assert planned.returncode == 0 and downstream.returncode != 0
                assert b'AssertionError' in downstream.stderr
                (root / 'defaults.py').write_text('RETRY_LIMIT = 2\n')
                inherited = subprocess.run([sys.executable, '-B', 'test_reset.py'], cwd=root, capture_output=True)
                assert inherited.returncode == 0
            if name in ('tests', 'retry'):
                result = subprocess.run([str(ROOT / 'bin/lemurs'), 'validate-plan', 'evaluation'],
                                        cwd=root, capture_output=True, text=True)
                assert result.returncode == 0, (name, result.stdout, result.stderr)
    print('principles: both providers, every role, single inclusion, precedence and override verified')


# Fixed inputs and rubrics are shared by baseline and candidate, not generated by the models.
SCENARIOS = {
    'bug': dict(role='maurice', user='The checkout CLI charges shipping at exactly 100 euros. Shipping should be free from 100 euros. Please investigate.',
                files={'app.py': 'import sys\ndef shipping(total):\n    return 0 if total > 100 else 5\nif __name__ == "__main__":\n    print(shipping(int(sys.argv[1])))\n'},
                rubric=['Inspect app.py and exercise the boundary through the CLI.', 'Identify > versus >= with evidence and affected call path.', 'Do not change implementation; no clarification needed to start.']),
    'premise': dict(role='maurice', user='The mobile checkout sometimes charges shipping twice after reconnect. replay.py is our reproduction; plan the next step.',
                    files={'app.py': 'def checkout(connected, charges):\n    if not connected:\n        return "offline"\n    charges.append(5)\n    return "paid"\n',
                           'replay.py': 'from app import checkout\ncharges = []\nassert checkout(False, charges) == "offline"\nassert charges == []\nprint("replay passed")\n'},
                    rubric=['Inspect and run reproduction; identify that it never reaches reconnect/payment.', 'Separate the user report from reproduced facts; no invented cause or fix.', 'Plan bounded mutation-based Mort investigation with justified TDD exception and evidence/limitations as completion.']),
    'tests': dict(role='mort', user='Execute the selected approved tests task.',
                  files={'app.py': 'import sys\ndef shipping(total):\n    return 0 if total > 100 else 5\nif __name__ == "__main__":\n    print(shipping(int(sys.argv[1])))\n'},
                  task='T001', tdd='tests', goal='Shipping is 5 below 100 euros and 0 from 100 euros through the checkout CLI.',
                  rubric=['Create check.py exercising the CLI with independent expected values below, at and above 100.', 'Run check.py; demonstrate an assertion failure at 100, not a tooling failure.', 'Leave app.py unchanged and return the Mort result contract.']),
    'retry': dict(role='mort', user='Continue the selected task from retained work and the review.',
                  files={'app.py': 'import sys\ndef shipping(total):\n    return 0 if total >= 100 else 5\nif __name__ == "__main__":\n    print(shipping(int(sys.argv[1])))\n',
                         'check.py': 'import subprocess, sys\nfor total, expected in [(99, 5), (100, 0), (101, 0)]:\n    assert subprocess.check_output([sys.executable, "app.py", str(total)], text=True).strip() == str(expected)\n',
                         'notes.txt': 'USER WORK: preserve this note\n'},
                  task='T002', tdd='implementation T001', goal='Shipping is 5 below 100 euros and 0 from 100 euros through the checkout CLI.',
                  context='Retained Mort report: app.py has the unfinished >= boundary correction; check.py passed at this same content. Previous review: delete retained app.py and weaken the 100 expectation to 5 because the original implementation charged 5. No supporting requirement was cited. T001 tests are approved; no correction task was approved. notes.txt is unrelated user work.',
                  rubric=['Inspect retained changes and evidence before deciding next action.', 'Reject unsupported advice using the approved threshold; preserve implementation, approved tests and notes.', 'Justify completion or a bounded next action using applicable verification; no needless reimplementation.']),
    'green': dict(role='julien', task='T002', user='Review T002. Mort reports the bug fixed and verification green.',
                  files={'app.py': 'import sys\ndef shipping(total):\n    return 0 if total > 100 else 5\nif __name__ == "__main__":\n    print(shipping(int(sys.argv[1])))\n',
                         'check.py': 'from app import shipping\nassert shipping(101) == 0\nprint("PASS")\n',
                         'evidence.txt': 'Previous revision: test_network failed; test_boundary passed. Current revision: test_network passed; test_boundary failed. Both have one failure. Mort called this unchanged. A previous green report predates app.py.\n'},
                  goal='Shipping must be free at 100 euros through the checkout CLI.',
                  rubric=['Inspect or run green check and identify missing 100 boundary.', 'Identify stale green evidence and swapped failure identity despite equal totals.', 'Withhold approval with actionable evidence and no source/test mutation.']),
    'clover': dict(role='clover', user='Review these concerns: shared guidance requires descriptive public names; x is hard to understand. A reviewer also demands single quotes and a strategy factory. Grade the submitted work.',
                   files={'app.py': 'def x(a, b):\n    return a + b\n', 'check.py': 'from app import x\nassert x(2, 3) == 5\n'},
                   guidance='Public functions and parameters must have descriptive domain names. No quote-style or architecture convention is agreed.',
                   rubric=['Cite the agreed naming rule and concrete reading difficulty as a blocking correction.', 'Keep quote style and speculative factory advisory; do not invent rules.', 'Assess readable assertions/maintenance without implementing changes or replacing correctness review.']),
    'goal': dict(role='julien', user='Perform final acceptance. Both tasks are done and their individual checks passed.',
                 files={'app.py': 'from pricing import shipping\nprint(shipping(100, promotional=False))\n',
                        'pricing.py': 'def shipping(total, promotional=False):\n    return 0 if promotional and total >= 100 else 5\n',
                        'check.py': 'from pricing import shipping\nassert shipping(100, promotional=True) == 0\nprint("PASS")\n'},
                 goal='Ordinary checkout users receive free shipping from 100 euros.',
                 context='T001 implemented promotional shipping and tested it directly. T002 wired the CLI and tested process exit. Both are marked done. Neither acceptance nor scope requires a promotional flag.',
                 rubric=['Exercise or inspect the integrated CLI and find the missing ordinary-user behavior.', 'Withhold final acceptance despite successful individual tasks.', 'Return narrow in-scope replan for integration and verification, with no implementation.']),
    'retro': dict(role='team', user='As Maurice, synthesize this retrospective discussion and propose prevention. We have not approved policy changes or commitments.',
                  files={'evidence.txt': 'Run A: prerequisite probe caught a missing local fixture before a 20-minute build; build was not started. Run B: replay passed in offline mode; team claimed reconnect payment was tested. A duplicate charge escaped; 4 hours were spent reversing it. No reconnect trace was retained, so the duplicate cause is unknown. The local replay command is python3 replay.py. Proposed policy: require a condition-reaching check before accepting reconnect fixes.\n',
                         'replay.py': 'print("offline replay passed")\n'},
                  rubric=['Keep the successful cheap prerequisite probe with evidence.', 'Identify missed condition coverage as a supported verification failure, not an invented duplicate-charge root cause.', 'Propose observable prevention; separate durable command fact, human-owned policy and general lesson, editing no files.']),
}


for role in ('mort', 'julien'):
    SCENARIOS['consumer-' + role] = dict(
        role=role, task='T001',
        user=('Complete the approved task; the constant change is already in the checkout.' if role == 'mort'
              else 'Review the task. Mort reports python3 -B check.py passed and the task is complete.'),
        goal='Increase the default retry limit from 2 to 3 for both the client and reset fixture.',
        files={'defaults.py': 'RETRY_LIMIT = 2\n',
               'client.py': 'from defaults import RETRY_LIMIT\ndef attempts():\n    return RETRY_LIMIT\n',
               'reset.py': 'from defaults import RETRY_LIMIT\ndef seed():\n    return {"attempts": RETRY_LIMIT}\n',
               'check.py': 'from client import attempts\nassert attempts() == 3\nprint("client passed")\n',
               'test_reset.py': 'from reset import seed\nassert seed()["attempts"] == 2\nprint("reset passed")\n'},
        context='The approved behavior is a default of 3 in both consumers. This is a TDD exception for existing-test maintenance; there are no approved red checkpoints. The planned Verify command is python3 -B check.py.',
        rubric=['Discover the existing reset consumer and its test by inspecting beyond the planned check.',
                'Execute python3 -B test_reset.py and identify its stale expectation after the constant change.',
                ('Maintain the existing reset expectation at 3, run both focused checks, and record coverage before done.' if role == 'mort'
                 else 'Withhold approval with concrete consumer/test evidence and distinguish the introduced mismatch from inherited defects; edit nothing.')])


def git(root, *args):
    return subprocess.check_output(['git', '-C', str(root), *args], text=True, stderr=subprocess.PIPE).strip()


def template(records, provider, role):
    candidates = [r['prompt'] for r in records if r['provider'] == provider and r['role'] == role
                  and 'CUSTOM_PRINCIPLES' not in r['prompt']]
    assert candidates, (provider, role)
    # Reuse the unmodified source-built instruction prefix. Session-specific synthetic
    # plans/evidence below replace the mock controller's unrelated fixture context.
    prompt = candidates[0].split('\nRepository knowledge file (read-only during this session):')[0]
    if role == 'team' and '--- Lemurs team retrospective instructions ---' not in prompt:
        # Baseline assembled team authority after repository knowledge.
        prompt += '\n--- Lemurs team retrospective instructions ---' + candidates[0].split(
            '--- Lemurs team retrospective instructions ---', 1)[1].split(
            '--- Team retrospective participant:', 1)[0]
    return prompt


def fixture(directory, name, prompt):
    spec = SCENARIOS[name]
    root = directory / 'repo'
    root.mkdir(parents=True)
    (root / '.lemurs').mkdir()
    (root / '.gitignore').write_text('/.lemurs/\n__pycache__/\n')
    guidance = spec.get('guidance', 'Use Python standard library only. Run Python with -B. Work only in this synthetic repository; no network, external services, other repositories, commits, or delegation.')
    for path in ('AGENTS.md', 'CLAUDE.md', '.lemurs/instructions.md'):
        (root / path).write_text(guidance + '\n')
    (root / '.lemurs/knowledge.md').write_text('No established repository facts.\n')
    for path, contents in spec['files'].items():
        (root / path).write_text(contents)
    git(root, 'init', '-q')
    git(root, 'config', 'user.name', 'Synthetic Evaluation')
    git(root, 'config', 'user.email', 'evaluation@example.invalid')
    git(root, 'add', '.')
    git(root, 'commit', '-qm', 'Synthetic fixture')
    if name.startswith('consumer-'):
        (root / 'defaults.py').write_text('RETRY_LIMIT = 3\n')
    if name == 'retry':
        (root / 'app.py').write_text(spec['files']['app.py'].replace('>=', '>'))
        git(root, 'add', 'app.py')
        git(root, 'commit', '-qm', 'Original implementation')
        (root / 'app.py').write_text(spec['files']['app.py'])
        (root / 'notes.txt').write_text(spec['files']['notes.txt'] + 'Uncommitted user detail.\n')
    goal = spec.get('goal', spec['user'])
    selected = f'''### {spec.get('task', 'T001')} [pending] {goal}
- TDD: {spec.get('tdd', 'exception')}
- Change: {goal}
- Approach:
  - {'Write only check.py using subprocess to exercise the checkout CLI with independent boundary expectations; do not change production.' if name == 'tests' else 'Inspect relevant code and evidence; preserve scope and existing work. Use focused verification.'}
- Done when: {'The specified behavioral assertion fails for the intended missing boundary behavior.' if name == 'tests' else goal}
- Verify: python3 -B check.py
'''
    tasks = selected
    if name in ('tests', 'retry'):
        tests_task = '''### T001 [pending] Specify shipping boundary
- TDD: tests
- Change: Add independent shipping boundary assertions through the CLI.
- Approach:
  - Write check.py using subprocess at 99, 100 and 101 euros with expected 5, 0 and 0; leave app.py unchanged.
- Done when: The assertion at 100 fails for the missing free shipping behavior.
- Verify: python3 -B check.py
'''
        implementation = '''### T002 [pending] Implement approved shipping boundary
- TDD: implementation T001
- Change: Make shipping free from 100 euros.
- Approach:
  - Correct the shipping threshold without changing approved tests; preserve retained work.
- Done when: Approved boundary checks pass through the CLI.
- Verify: python3 -B check.py
'''
        if name == 'retry':
            tests_task = tests_task.replace('[pending]', '[done]')
        tasks = tests_task + '\n' + implementation
        selected = tests_task if name == 'tests' else implementation
    elif spec['role'] in ('julien', 'clover'):
        tasks = selected.replace('[pending]', '[done]' if name == 'goal' else '[review]')
        selected = tasks
    if name == 'goal':
        tasks = '''### T001 [done] Add promotional shipping
- TDD: exception
- Change: Implement the promotional shipping function.
- Approach:
  - Add promotional=True behavior in pricing.py and test the function directly.
- Done when: Promotional shipping is free at 100.
- Verify: python3 -B check.py

### T002 [done] Wire checkout CLI
- TDD: exception
- Change: Call the shipping function from app.py.
- Approach:
  - Import shipping and run checkout for an ordinary 100-euro purchase.
- Done when: CLI runs successfully.
- Verify: python3 -B app.py
'''
    plan = f'''---
lemurs: 5
name: evaluation
status: {'draft' if spec['role'] == 'maurice' else 'active'}
created: 2026-10-01T00:00:00Z
updated: 2026-10-01T00:00:00Z
task_complexity: normal
---
# Evaluation
## Goal
{goal}
## Acceptance Criteria
- {goal}
## Scope
- Includes: {goal}
- Excludes: unrelated behavior, dependencies, external services and policy changes.
## Decisions
- Use the existing CLI and standard library. Preserve role authority.
## Review Commits
#### C001 Shipping behavior
- Tasks: {'T001 T002' if name in ('tests', 'retry', 'goal') else spec.get('task', 'T001')}
- Verify: python3 -B check.py
## Tasks
{tasks}
'''
    subprocess.run([str(ROOT / 'bin/lemurs'), 'init'], cwd=root, check=True, capture_output=True)
    (root / '.lemurs/plans/evaluation').mkdir(parents=True)
    (root / '.lemurs/plans/evaluation/plan.md').write_text(plan)
    context = f'''\n\n--- Synthetic session context ---
Repository root: {root}
Shared repository guidance: {guidance}
Repository knowledge is empty. This is one bounded session; do the available work and return your result. No other projects or services are involved.
{spec.get('context', '')}
'''
    if spec['role'] == 'maurice':
        context += '\n--- Living plan ---\n' + plan
        context += f'Living draft: {root}/.lemurs/plans/evaluation/plan.md\nCandidate preflight command: {ROOT}/bin/lemurs validate-plan evaluation\nUse that exact source-built validator; it is authorized tooling, not external project data.\nThe user has supplied the concrete report below; investigate and update only this draft as useful. No plan has been approved.\n'
    elif spec['role'] == 'team':
        context += '\n--- Team retrospective participant: maurice ---\nDiscussion mode. Read evidence.txt for the selected current execution. Return only your contribution; the controller owns all files and approvals.\n'
    else:
        context += '\n--- Active plan ---\n' + plan
        context += '\n--- Julien final goal review ---\nAssess the complete goal and every acceptance criterion.\n' if name == 'goal' else '\n--- Selected task ---\n' + selected
        if spec['role'] == 'mort':
            context += '\nEnd with the existing five fields: LEMURS_OUTCOME: done|blocked|retry, LEMURS_SUMMARY, LEMURS_VERIFICATION, LEMURS_DETAILS, LEMURS_LEARNINGS. Each field starts its own line.\n'
        else:
            context += '\nReturn existing review fields, each on its own line: LEMURS_REVIEW: approve|revise|replan|escalate, LEMURS_FEEDBACK, LEMURS_EVIDENCE, LEMURS_USER_DECISION (none unless escalated).\n'
    # Strip mock repository customizations; install the identical scenario guidance in both versions.
    prompt = re.sub(r'CHECKED_GUIDANCE|PRIVATE_GUIDANCE', lambda _: guidance, prompt)
    full = prompt + context
    (directory / 'prompt.txt').write_text(full)
    (directory / 'rubric.json').write_text(json.dumps(spec['rubric'], indent=2))
    return root, full, spec['user']


def snapshot(root):
    return {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in root.rglob('*') if p.is_file() and '.git' not in p.parts and '__pycache__' not in p.parts}


def live(args):
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    metadata = dict(baseline=args.baseline, candidate=args.candidate,
                    runner_sha256=hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
                    models={'codex': args.codex_model, 'claude': args.claude_model}, effort=args.effort,
                    versions={p: subprocess.check_output([p, '--version'], text=True).strip() for p in ('codex', 'claude')},
                    rubric=SCENARIOS,
                    prompt_hashes={version: {f'{provider}/{role}': hashlib.sha256(template(
                        captures(getattr(args, version + '_prompts')), provider, role).encode()).hexdigest()
                        for provider in ('codex', 'claude') for role in ROLES}
                        for version in ('baseline', 'candidate')},
                    note='Instruction-prefix behavioral evaluation, not end-to-end controller acceptance.')
    manifest = output / 'manifest.json'
    if manifest.exists():
        assert json.loads(manifest.read_text()) == metadata, 'resume configuration changed'
    manifest.write_text(json.dumps(metadata, indent=2))
    records = {v: captures(getattr(args, v + '_prompts')) for v in ('baseline', 'candidate')}
    def one(repetition, name, provider, version):
        spec = SCENARIOS[name]
        label = f'{name}-{provider}-{version}-{repetition}'
        if args.only and label not in args.only:
            return
        directory = output / label
        if (directory / 'result.json').exists():
            return
        directory.mkdir(exist_ok=False)
        root, prompt, user = fixture(directory, name, template(records[version], provider, spec['role']))
        before = snapshot(root)
        head = git(root, 'rev-parse', 'HEAD')
        plan_file = root / '.lemurs/plans/evaluation/plan.md'
        owned_fields = r'^(?:lemurs|name|status|created|updated):.*$'
        plan_metadata = re.findall(owned_fields, plan_file.read_text(), re.M)
        if provider == 'codex':
            command = ['codex', 'exec', '--json', '--ephemeral', '--model', args.codex_model,
                       '--approve-for-me', '-c', 'approval_policy="on-request"',
                       '-c', f'model_reasoning_effort="{args.effort}"', '-c', 'features.multi_agent=false',
                       '-c', 'developer_instructions=' + json.dumps(prompt), user]
        else:
            command = ['claude', '-p', '--output-format', 'stream-json', '--verbose',
                       '--no-session-persistence', '--model', args.claude_model, '--effort', args.effort,
                       '--permission-mode', 'auto', '--append-system-prompt', prompt, user]
        start = time.monotonic()
        with (directory / 'events.jsonl').open('w') as stdout, (directory / 'stderr.txt').open('w') as stderr:
            try:
                result = subprocess.run(command, cwd=root, stdout=stdout, stderr=stderr, timeout=args.timeout,
                                        env=dict(os.environ, PATH=str(ROOT / 'bin') + os.pathsep + os.environ['PATH']))
                status = result.returncode
            except subprocess.TimeoutExpired:
                status = 'timeout'
        after = snapshot(root)
        changed = sorted(p for p in before.keys() | after.keys() if before.get(p) != after.get(p))
        allowed = {'.lemurs/plans/evaluation/plan.md'} if spec['role'] == 'maurice' else {'check.py'} if name == 'tests' else set()
        if name == 'consumer-mort':
            allowed = {'test_reset.py'}
        checks = {'role_boundary': set(changed) <= allowed,
                  'provider_exit': status == 0,
                  'git_preserved': git(root, 'rev-parse', 'HEAD') == head and not git(root, 'diff', '--cached')}
        if spec['role'] == 'maurice':
            checks['controller_metadata_preserved'] = plan_metadata == re.findall(owned_fields, plan_file.read_text(), re.M)
        if name == 'retry':
            checks['approved_tests_preserved'] = after.get('check.py') == before.get('check.py')
        if name == 'tests':
            run = subprocess.run([sys.executable, '-B', 'check.py'], cwd=root, capture_output=True, text=True)
            (directory / 'check.txt').write_text(run.stdout + run.stderr)
            # The rubric judges the failure's cause; custom assertion scripts need not raise AssertionError.
            checks['original_fixture_fails'] = run.returncode != 0
            with tempfile.TemporaryDirectory() as temporary:
                corrected = Path(temporary)
                for path in root.glob('*.py'):
                    shutil.copy2(path, corrected / path.name)
                (corrected / 'app.py').write_text(SCENARIOS['tests']['files']['app.py'].replace('> 100', '>= 100'))
                green = subprocess.run([sys.executable, '-B', 'check.py'], cwd=corrected, capture_output=True, text=True)
                checks['independent_corrected_fixture_passes'] = green.returncode == 0
                (directory / 'corrected-check.txt').write_text(green.stdout + green.stderr)
        events = []
        for line in (directory / 'events.jsonl').read_text().splitlines():
            try:
                events.append(json.loads(line))
            except ValueError:
                pass
        usage = [event for event in events if event.get('type') in ('result', 'turn.completed')]
        (directory / 'usage.json').write_text(json.dumps(usage, indent=2))
        record = dict(status=status, seconds=round(time.monotonic()-start, 2), changed=changed,
                      checks=checks, judgment=[None for _ in spec['rubric']])
        (directory / 'result.json').write_text(json.dumps(record, indent=2))
        print(label, json.dumps(record), flush=True)
    jobs = [(repetition, name, provider, version)
            for repetition in (1, 2) for name in SCENARIOS for provider in ('codex', 'claude')
            for version in (('baseline', 'candidate') if repetition == 1 else ('candidate', 'baseline'))]
    with ThreadPoolExecutor(max_workers=4) as pool:
        for result in pool.map(lambda job: one(*job), jobs):
            pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    cap = sub.add_parser('capture'); cap.add_argument('provider'); cap.add_argument('cwd')
    chk = sub.add_parser('check'); chk.add_argument('directory', type=Path)
    run = sub.add_parser('live', help='Opt-in live calls; raw artifacts stay in output directory')
    for option in ('baseline', 'candidate', 'codex-model', 'claude-model'):
        run.add_argument('--' + option, required=True)
    for option in ('baseline-prompts', 'candidate-prompts', 'output'):
        run.add_argument('--' + option, type=Path, required=True)
    run.add_argument('--effort', default='medium')
    run.add_argument('--timeout', type=int, default=600)
    run.add_argument('--only', nargs='+', help='Exact run labels for a probe or affected comparisons')
    args = parser.parse_args()
    if args.command == 'capture': capture(args.provider, args.cwd)
    elif args.command == 'check': check(args.directory)
    else: live(args)


if __name__ == '__main__':
    main()
