"""Provider double exercising actual red checks and an approved dirty correction."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

prompt = os.environ['TDD_PROMPT']
mode = os.environ.get('MOCK_TDD', 'correction')
result = ''
if '--- Review-driven Maurice replan ---' in prompt:
    path = Path(re.search(r'^Edit this file directly: (.+)$', prompt, re.M)[1])
    text = path.read_text().replace('T002 [blocked]', 'T002 [pending]')
    if '### T003' not in text:
        text = text.replace('- Tasks: T001 T002', '- Tasks: T001 T003 T002')
        text = text.replace('### T002', '''### T003 [pending] Correct the approved expectation
- TDD: correction T002
- Change: Correct the expectation to the approved behavior.
- Approach:
  - Change the assertion while retaining unfinished production work.
- Done when: The assertion fails against original production answer zero.
- Verify: python3 -B check.py

### T002''')
    path.write_text(text)
    result = 'LEMURS_REPLAN: proposed\nLEMURS_SUMMARY: Correct approved test through separate task\nLEMURS_DETAILS: none'
elif re.search(r'--- (Julien|Clover) .*review ---', prompt):
    outcome, extra = 'approve', ''
    if '--- Julien blocker review ---' in prompt:
        outcome = 'replan'
    if '--- Julien task review ---' in prompt and 'RED CHECKOUT:' in prompt:
        directory = re.search(r'^RED CHECKOUT: (.+)$', prompt, re.M)[1]
        roots = [sys.argv[i + 1] for i, arg in enumerate(sys.argv[:-1]) if arg == '--add-dir']
        assert roots == [directory], roots
        if mode == 'tamper':
            Path(directory, 'source.py').write_text('answer = 100\n')
        command = subprocess.run(['python3', '-B', 'check.py'], cwd=directory, capture_output=True, text=True)
        assert Path(directory, 'source.py').read_text() == 'answer = 0\n' or mode == 'tamper'
        if mode != 'missing-red' and command.returncode == 1 and 'AssertionError' in command.stderr:
            extra = '\nLEMURS_RED: verified'
        evidence = f'{directory}: python3 -B check.py exit {command.returncode}; assertion failed because original answer is zero'
    elif '--- Julien task review ---' in prompt and mode.startswith('combined'):
        assert 'red checkpoint' in prompt
        if mode == 'combined':
            extra = '\nLEMURS_RED: verified'
        evidence = 'Red checkpoint: python3 -B check.py exit 1 (AssertionError) before source.py changed; exit 0 after'
    else:
        evidence = 'Reviewed supplied evidence and readable assertions'
    if '--- Clover task review ---' in prompt and mode == 'disagree':
        outcome = 'revise'
    if '--- Clover task review ---' in prompt and mode == 'cancel':
        raise SystemExit(130)
    result = f'LEMURS_REVIEW: {outcome}\nLEMURS_FEEDBACK: {outcome} selected work\nLEMURS_EVIDENCE: {evidence}\nLEMURS_USER_DECISION: none{extra}'
    if mode.startswith('png-') and '--- Julien task review ---' in prompt:
        tool = {'type': 'tool_use', 'name': 'Bash', 'input': {'command': r"printf '\x89PNG'" + '\n' + result}}
        print(json.dumps({'type': 'assistant', 'message': {'content': [tool]}}))
        if mode == 'png-incomplete':
            result = re.sub(r'^LEMURS_EVIDENCE: .*\n', '', result, flags=re.M)
    if '--- Clover compact history review ---' in prompt:
        result += ('\nLEMURS_PR_GOAL: Return the approved answer.\n'
                   'LEMURS_PR_SOLUTION: Correct the answer and retain behavioral coverage.\n'
                   'LEMURS_PR_VALIDATION: python3 -B check.py passed during preparation.\n'
                   'LEMURS_PR_LIMITATIONS: none')
else:
    task = re.search(r'--- Selected task ---\n### (T\d{3})', prompt)[1]
    outcome = 'done'
    if mode.startswith('combined'):
        Path('check.py').write_text('from source import answer\nassert answer == 1\n')
        Path('source.py').write_text('answer = 1\n')
    elif task == 'T001':
        contents = 'from source import answer\nassert answer == 1\n'
        if mode == 'unexpected-pass':
            contents = 'from source import answer\nassert answer == 0\n'
        elif mode == 'unrelated-failure':
            contents = 'raise RuntimeError("tooling prerequisite missing")\n'
        Path('check.py').write_text(contents)
    elif task == 'T003':
        assert Path('source.py').read_text() == 'answer = 2\n'
        Path('check.py').write_text('from source import answer\nassert answer == 2\n')
    elif task == 'T002':
        Path('source.py').write_text('answer = 2\n')
        if 'assert answer == 2' not in Path('check.py').read_text():
            Path('check.py').write_text('from source import answer\nassert answer == 99\n')
            outcome = 'blocked'
    if mode == 'malformed':
        result = 'malformed provider response'
    else:
        result = f'LEMURS_OUTCOME: {outcome}\nLEMURS_SUMMARY: selected task only\nLEMURS_VERIFICATION: python3 -B check.py\nLEMURS_DETAILS: approved expectation needs correction\nLEMURS_LEARNINGS: none'
print(json.dumps({'type': 'result', 'status': 'success', 'result': result}))
