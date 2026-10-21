"""Exercise source prompt construction with real Git and linked delivery state."""
import json
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
source = (ROOT / 'bin/lemurs').read_text()
review = re.search(r'^run_reviewer_review\(\) \{\n.*?^\}', source, re.M | re.S)[0]

with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary).resolve()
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
    script = review + r'''
ROOT=$1 mort_plan=$2 REVIEWER_ID=$3 GUIDANCE_REVALIDATION=$4
library=$5
plan_dir="$ROOT/.lemurs/plans/$mort_plan" plan_file="$ROOT/.lemurs/plans/$mort_plan/plan.md"
REVIEWER_NAME=$REVIEWER_ID reviewer_agent=mock review_attempt=1 review_attempt_total=1
select_reviewer_runtime() { :; }
reset_compactions() { :; }
coordination_boundary() { COORDINATION_EVIDENCE=ready; }
build_base_prompt() { PROMPT=base; }
append_coordination_prompt() { :; }
plan_review_evidence() { echo retained; }
run_lifecycle() { :; }
tdd_session() { :; }
delivery() { python3 -B "$library" "$ROOT" "$@"; }
die() { echo "$*" >&2; exit 1; }
run_autonomous_role_agent() { printf 'PROVIDER_LAUNCHED\n%s\n' "$PROMPT"; rm "$ROLE_OUTPUT_FILE"; exit 0; }
run_reviewer_review "$6"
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
                assert '+earlier committed consumer' in prompt
                assert prompt.count('--- Complete delivery diff against the pinned base ---') == 1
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
            assert '+current consumer' in result.stdout
            assert '?? new-test.txt' in result.stdout
            assert result.stdout.count('--- Complete delivery diff against the pinned base ---') == 1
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
