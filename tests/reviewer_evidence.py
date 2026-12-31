"""Check live mock-provider handoffs and controller iteration scoping."""
import json
from pathlib import Path
import re
import subprocess
import sys


if len(sys.argv) == 1:
    prompt = sys.stdin.read()
    marker = '--- Julien review for this snapshot ---'
    if '--- Clover compact history review ---' in prompt:
        assert marker not in prompt
        assert '--- Current approved delivery contract ---' in prompt
        assert '--- Complete feature diff:' in prompt
        assert '--- Retained verification evidence ---' in prompt
        assert 'LEMURS_PR_GOAL:' in prompt
        import shlex
        command = prompt.split('Inspect exact range: ')[1].splitlines()[0]
        subprocess.run(shlex.split(command), check=True, stdout=subprocess.DEVNULL)
        index = json.JSONDecoder().raw_decode(prompt.split('--- Retained verification evidence ---\n')[1])[0]
        assert index and all(Path(item['evidence']).is_file() for item in index)
    else:
        assert prompt.count(marker) == 1
        current = prompt.split(marker)[1].split('--- Prior review feedback ---')[0]
        source = Path(re.search(r'^Source: (.+)$', current, re.M)[1])
        snapshot = re.search(r'^Snapshot: (.+)$', current, re.M)[1]
        state = json.loads((source.parent.parent / 'approval.json').read_text())
        assert state['snapshot'] == snapshot
        assert state['reports']['julien']['path'] == str(source)
        report = source.read_text().rstrip()
        assert report in current
        assert f'- Reviewed snapshot: `{snapshot}`' in report
        assert f'- Target: `{state["target"]}`' in report
        assert f'## Outcome\n\n{state["reports"]["julien"]["outcome"]}' in report
        assert prompt.count(report) == 1, 'current report duplicated in historical evidence'
        assert 'without determining Clover\'s independent verdict' in current
else:
    source = Path(sys.argv[2]).read_text()
    def function(name):
        return re.search(rf'^{name}\(\) \{{\n.*?^\}}', source, re.M | re.S)[0]

    # Exercise the real gate with a readiness change between reviewers, then a new task.
    script = function('run_code_reviews') + r'''
set -eu
TASK_ID=T001 mort_plan=example COORDINATION_EVIDENCE=old plan_dir=unused
reviewer_agent=mock reviewer_model_display=mock reviewer_effort_display=mock
TASK_TITLE=Example review_status=0 calls=0
coordination_boundary() { :; }
role_definition() { ROLE_NAME=$1; }
run_lifecycle() { :; }
reset_automatic_commit_result() { :; }
die() { echo "$*" >&2; exit 1; }
delivery() {
  case "$1" in
    approval-begin) echo "$TASK_ID-$COORDINATION_EVIDENCE" ;;
    approval-knowledge|tdd-review|tdd-red-path|approval-report|approval-record) : ;;
    approval-seal) echo sealed ;;
    approval-reviewers) echo julien clover ;;
    *) exit 1 ;;
  esac
}
write_review_report() { LAST_REVIEW_REPORT="$TASK_ID-$COORDINATION_EVIDENCE-$REVIEWER_ID"; }
run_reviewer_review() {
  calls=$((calls + 1))
  if [ "$REVIEWER_ID" = julien ]; then
    [ -z "$CURRENT_JULIEN_REPORT" ] || die 'previous iteration or task leaked'
  else
    [ "$CURRENT_JULIEN_REPORT" = "$TASK_ID-$COORDINATION_EVIDENCE-julien" ] || die 'wrong current report'
    COORDINATION_EVIDENCE=new
  fi
  REVIEW_RESULT=approve REVIEW_FEEDBACK=ok REVIEW_EVIDENCE=check REVIEW_USER_DECISION=none
}
run_code_reviews task
[ "$calls" = 4 ]
TASK_ID=T002
run_code_reviews task
[ "$calls" = 6 ]
[ -z "${CURRENT_JULIEN_REPORT:-}" ]
'''
    # A boundary change must return to the gate before building a stale Clover prompt.
    script += function('review_coordination_boundary') + '\n' + function('run_reviewer_review') + r'''
select_reviewer_runtime() { :; }
reset_compactions() { :; }
build_base_prompt() { die 'stale evidence reached prompt construction'; }
CURRENT_JULIEN_REPORT=old-report gate_coordination=old REVIEWER_NAME=Clover
run_reviewer_review task
[ "$review_status" = 0 ]
'''
    subprocess.run(['bash', '-c', script], check=True)
    print('reviewer evidence restart and task scoping passed')
