"""Completed task separators may change; content, state and TDD ownership may not."""
from pathlib import Path
import re
import subprocess
import tempfile

PROJECT = Path(__file__).resolve().parents[1]
source = (PROJECT / 'bin/lemurs').read_text()
functions = '\n'.join(re.search(r'^' + name + r'\(\) \{\n.*?^\}', source, re.M | re.S)[0]
                      for name in ('normalized_task_section', 'validate_revision_safety'))
with tempfile.TemporaryDirectory() as directory:
    root = Path(directory).resolve()
    plan = root / '.lemurs/plans/example'
    plan.mkdir(parents=True)
    before, after = plan / 'plan.md', plan / 'revision.md'
    original = '''---
lemurs: 5
name: example
status: active
---
## Review Commits
#### C001 Behavior
- Tasks: T001 T002
- Verify: true
## Tasks
### T001 [done] Tests
- TDD: tests
- Verify: true

### T002 [done] Implementation
- TDD: implementation T001
- Verify: true
'''
    before.write_text(original)
    appended = original.replace('- Tasks: T001 T002', '- Tasks: T001 T002 T003') + '\n \t\n### T003 [pending] Extra\n- TDD: exception\n- Verify: true\n'
    script = functions + '\nROOT=$1\nLIB=$2\nwarn() { echo "$*" >&2; }\ncoordination() { python3 -B "$LIB" "$ROOT" "$@"; }\nvalidate_revision_safety "$3" "$4"\n'
    def run(text):
        after.write_text(text)
        return subprocess.run(['bash', '-c', script, 'test', str(root), str(PROJECT / 'lib/coordination.py'), str(before), str(after)], capture_output=True, text=True)
    result = run(appended)
    assert result.returncode == 0, result.stderr
    for text in (appended.replace('- Verify: true\n\n###', '- Verify: false\n\n###'),
                 appended.replace('T002 [done]', 'T002 [pending]'),
                 appended.replace('implementation T001', 'exception'),
                 appended.replace('T001 T002 T003', 'T001 T002\n- Verify: true\n#### C002 Extra\n- Tasks: T003').replace('C001 Behavior', 'C003 Behavior'),
                 appended.replace('T002 [done] Implementation', 'T002 [done] Changed title')):
        result = run(text)
        assert result.returncode != 0, text
        assert 'Traceback' not in result.stderr, result.stderr
        assert 'immutable' in result.stderr or 'completed task' in result.stderr or 'exactly one implementation' in result.stderr, result.stderr
print('completed task separators, content, state, TDD groups and CLI errors passed')
