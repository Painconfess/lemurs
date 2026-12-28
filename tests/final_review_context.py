"""Exercise source prompt construction with real Git and linked delivery state."""
import json
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
source = (ROOT / 'bin/lemurs').read_text()
evidence = re.search(r'^plan_review_evidence\(\) \{\n.*?^\}', source, re.M | re.S)[0]
boundary = re.search(r'^review_coordination_boundary\(\) \{\n.*?^\}', source, re.M | re.S)[0]
review = re.search(r'^run_reviewer_review\(\) \{\n.*?^\}', source, re.M | re.S)[0]

with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary).resolve() / "repo with spaces and 'quotes'"
    root.mkdir()
    def git(*args):
        return subprocess.check_output(['git', '-C', str(root), *args], text=True).strip()
    git('init', '-q')
    git('config', 'user.name', 'Test')
    git('config', 'user.email', 'test@example.invalid')
    git('config', 'commit.gpgsign', 'false')
    (root / '.gitignore').write_text('/.lemurs/\n')
    (root / 'consumer.txt').write_text('original consumer\n')
    git('add', '.')
    git('commit', '-qm', 'baseline')
    start = git('rev-parse', 'HEAD')
    (root / 'consumer.txt').write_text('earlier committed consumer\n')
    git('commit', '-qam', 'implementation')
    head = git('rev-parse', 'HEAD')
    parent = root / '.lemurs/plans/feature'
    child = root / '.lemurs/plans/correction'
    for plan in (parent, child):
        plan.mkdir(parents=True)
        (plan / 'plan.md').write_text('lemurs: 5\n')
    state = {'format': 1, 'checkout': str(root), 'start': start}
    (parent / 'delivery.json').write_text(json.dumps(state))
    (child / 'delivery-link.json').write_text(json.dumps({'format': 1, 'parent': 'feature'}))
    for plan in (parent, child):
        (plan / 'runs').mkdir()
        (plan / 'reviews').mkdir()
        (plan / 'runs/big report.md').write_text('RETAINED_BULK' * 60000)
        (plan / 'reviews/current.md').write_text('CURRENT_JULIEN_UNIQUE')
    (root / 'large.txt').write_text('DIFF_BULK' * 60000)
    git('add', 'large.txt')
    git('commit', '-qm', 'large change')
    head = git('rev-parse', 'HEAD')
    script = evidence + '\n' + boundary + '\n' + review + r'''
ROOT=$1 mort_plan=$2 REVIEWER_ID=$3 GUIDANCE_REVALIDATION=$4
library=$5
plan_dir="$ROOT/.lemurs/plans/$mort_plan" plan_file="$ROOT/.lemurs/plans/$mort_plan/plan.md"
REVIEWER_NAME=$REVIEWER_ID reviewer_agent=mock review_attempt=1 review_attempt_total=1
select_reviewer_runtime() { :; }
reset_compactions() { :; }
coordination_boundary() { COORDINATION_EVIDENCE=ready; }
build_base_prompt() { PROMPT=base; }
append_coordination_prompt() { :; }
if [ "$REVIEWER_ID" = clover ]; then CURRENT_JULIEN_REPORT="$plan_dir/reviews/current.md"; fi
gate_coordination=ready REVIEW_SNAPSHOT=snapshot
TASK_ID=T001 TASK_TITLE=task
task_section() { echo task; }
run_lifecycle() { :; }
tdd_session() { :; }
delivery() {
  case "$1" in integration-context|tdd-context) echo context ;; *) python3 -B "$library" "$ROOT" "$@" ;; esac
}
die() { echo "$*" >&2; exit 1; }
run_autonomous_role_agent() { printf 'PROVIDER_LAUNCHED\n%s\n' "$PROMPT"; rm "$ROLE_OUTPUT_FILE"; exit 0; }
prior="$plan_dir/runs/big report.md"
[ "$6" != task ] || prior=""
run_reviewer_review "$6" "$plan_file" "" "$prior"
'''
    def run(plan='feature', role='julien', guidance='0', kind='final'):
        return subprocess.run(['bash', '-c', script, 'test', str(root), plan, role, guidance,
                               str(ROOT / 'lib/delivery.py'), kind], capture_output=True, text=True)
    for plan in ('feature', 'correction'):
        for role in ('julien', 'clover'):
            for guidance in ('0', '1'):
                result = run(plan, role, guidance)
                assert result.returncode == 0, result.stderr
                prompt = result.stdout
                assert f'Delivery-start SHA: {start}' in prompt
                assert f'Current HEAD: {head}' in prompt
                assert 'DIFF_BULK' not in prompt and 'RETAINED_BULK' not in prompt
                assert str((parent if plan == 'feature' else child).relative_to(root) / 'runs/big report.md') in prompt
                commands = [line for line in prompt.splitlines() if line.startswith('git -C ')]
                inspected = ''.join(subprocess.check_output(['bash', '-c', command], text=True) for command in commands)
                assert '+earlier committed consumer' in inspected and 'DIFF_BULK' in inspected
                assert len(prompt) < 15000
                assert prompt.count('CURRENT_JULIEN_UNIQUE') == (role == 'clover')
                assert prompt.count('--- Complete delivery inspection against the pinned base ---') == 1
                if role == 'clover':
                    assert 'Review agreed conventions and concrete readability problems only' in prompt
    # Guidance-only reviews use the same path, including staged and unstaged work.
    (root / 'consumer.txt').write_text('staged consumer\n')
    git('add', 'consumer.txt')
    (root / 'consumer.txt').write_text('current consumer\n')
    (root / 'new-test.txt').write_text('untracked check\n')
    for kind in ('final', 'compatibility'):
        for role in ('julien', 'clover'):
            result = run(role=role, guidance='1', kind=kind)
            assert result.returncode == 0, result.stderr
            commands = [line for line in result.stdout.splitlines() if line.startswith('git -C ')]
            inspected = ''.join(subprocess.check_output(['bash', '-c', command], text=True) for command in commands)
            assert '+current consumer' in inspected and '+staged consumer' in inspected
            assert 'new-test.txt' in inspected
            assert '?? new-test.txt' in result.stdout
            assert result.stdout.count('--- Complete delivery inspection against the pinned base ---') == 1
    (root / 'large.txt').write_text('TASK_DIFF_BULK' * 90000)
    for role in ('julien', 'clover'):
        result = run(role=role, kind='task')
        assert result.returncode == 0, result.stderr
        prompt = result.stdout
        assert len(prompt) < 15000 and 'TASK_DIFF_BULK' not in prompt
        assert 'MM consumer.txt' in prompt and '?? new-test.txt' in prompt
        commands = [line for line in prompt.splitlines() if line.startswith('git -C ')]
        inspected = ''.join(subprocess.check_output(['bash', '-c', command], text=True) for command in commands)
        assert all(item in inspected for item in ('+staged consumer', '+current consumer', 'TASK_DIFF_BULK', 'new-test.txt'))
    # Blocker and other non-task reviews also point at a retained diff instead of embedding it.
    for kind in ('blocker', 'revision', 'base-failure'):
        result = run(kind=kind)
        assert result.returncode == 0, result.stderr
        prompt = result.stdout
        assert 'PROVIDER_LAUNCHED' in prompt and 'TASK_DIFF_BULK' not in prompt, kind
        assert 'MM consumer.txt' in prompt and '?? new-test.txt' in prompt, kind
        commands = [line for line in prompt.splitlines() if line.startswith('git -C ')]
        inspected = ''.join(subprocess.check_output(['bash', '-c', command], text=True) for command in commands)
        assert all(item in inspected for item in ('+staged consumer', '+current consumer', 'TASK_DIFF_BULK', 'new-test.txt')), kind
    inline = subprocess.check_output(['bash', '-c', evidence + '\nROOT=$1; plan_review_evidence "$2"',
                                      'test', str(root), str(parent)], text=True)
    assert 'RETAINED_BULK' in inline
    # Every review kind escalates size rejection without charging recovery; transient failures still retry.
    rejection = script.replace('run_autonomous_role_agent() {', 'unused_provider() {')
    rejection = rejection.replace('run_reviewer_review "$6" "$plan_file" "" "$prior"', r'''
TASK_ID=T001 TASK_TITLE=task
coordination() { echo ready; }
task_section() { echo task; }
delivery() { if [ "$1" = field ]; then git -C "$ROOT" rev-parse HEAD; else echo context; fi; }
parse_result_field() { return 1; }
tdd_session() { [ "$1" != retry ] || echo RECOVERY_CHARGED; }
run_autonomous_role_agent() { SESSION_CONTEXT_LIMIT=${REJECTION:-complete-size-diagnostic}; SESSION_PROVIDER_ERROR=$SESSION_CONTEXT_LIMIT; return 1; }
run_reviewer_review "$6" "$plan_file" "$plan_file"
printf '%s\n' "$REVIEW_RESULT" "$REVIEW_EVIDENCE" "$REVIEW_USER_DECISION"
''')
    for kind in ('base-checks', 'base-failure', 'compatibility', 'prerequisites', 'feedback',
                 'task', 'blocker', 'revision', 'history', 'final'):
        result = subprocess.run(['bash', '-c', rejection, 'test', str(root), 'feature', 'julien', '0',
                                 str(ROOT / 'lib/delivery.py'), kind], capture_output=True, text=True)
        assert result.returncode == 0, result.stderr
        assert 'escalate\ncomplete-size-diagnostic' in result.stdout, (kind, result.stdout)
        assert 'RECOVERY_CHARGED' not in result.stdout
    transient = rejection.replace('SESSION_CONTEXT_LIMIT=${REJECTION:-complete-size-diagnostic}', 'SESSION_CONTEXT_LIMIT=')
    result = subprocess.run(['bash', '-c', transient, 'test', str(root), 'feature', 'julien', '0',
                             str(ROOT / 'lib/delivery.py'), 'final'], capture_output=True, text=True)
    assert result.returncode == 0 and 'retry\n' in result.stdout and 'RECOVERY_CHARGED' in result.stdout
    # Missing state, invalid commit, and diff failure all stop before launch.
    for invalid in ({'format': 1, 'checkout': str(root), 'start': '0' * 40}, {'format': 1, 'checkout': str(root)}):
        (parent / 'delivery.json').write_text(json.dumps(invalid))
        result = run('correction')
        assert result.returncode != 0 and 'PROVIDER_LAUNCHED' not in result.stdout
    (parent / 'delivery.json').write_text(json.dumps(state))
    broken = script.replace('run_reviewer_review "$6"', '''git() { if [ "$3" = diff ]; then return 1; else command git "$@"; fi; }
run_reviewer_review "$6"''')
    result = subprocess.run(['bash', '-c', broken, 'test', str(root), 'feature', 'julien', '0',
                             str(ROOT / 'lib/delivery.py'), 'final'], capture_output=True, text=True)
    assert result.returncode != 0 and 'cannot read complete delivery review diff' in result.stderr
    assert 'PROVIDER_LAUNCHED' not in result.stdout
print('final-review committed, linked, current, guidance and fail-closed context passed')
