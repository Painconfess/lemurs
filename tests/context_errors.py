"""Structured context rejections stay separate from review output and reset per session."""
import json
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
claude = {'type': 'assistant', 'error': 'invalid_request', 'message': {'content': [{'type': 'text', 'text': 'Prompt is too long: 250000 tokens'}]}}
codex = {'type': 'turn.failed', 'error': {'code': 'context_length_exceeded', 'message': 'Input exceeds context window'}}
size = {'type': 'turn.failed', 'error': {'code': 'input_too_large', 'message': 'Request too large'}}
fixtures = [(claude, True), (codex, True), (size, True),
            ({'type': 'error', 'code': 'input_too_large', 'message': 'Too large'}, True),
            ({'type': 'assistant', 'message': json.dumps(size)}, False),
            ({'type': 'item.completed', 'item': {'type': 'command_execution', 'aggregated_output': json.dumps(size)}}, False),
            ({'type': 'error', 'code': 'context_length_exceeded', 'message': 'Too large'}, True),
            ({'type': 'tool_result', 'content': json.dumps(claude)}, False),
            ({'type': 'assistant', 'message': json.dumps(codex)}, False),
            ({'type': 'item.completed', 'item': {'type': 'command_execution', 'aggregated_output': json.dumps(codex)}}, False),
            ({'type': 'error', 'message': 'Temporary server error'}, False)]
source = (root / 'bin/lemurs').read_text()
normalize = re.search(r'^normalize_autonomous_session\(\) \{\n.*?^\}', source, re.M | re.S)[0]
with tempfile.TemporaryDirectory() as temporary:
    directory = Path(temporary)
    for event, rejected in fixtures:
        raw = json.dumps(event) + '\n'
        decoded = subprocess.check_output(['awk', '-f', str(root / 'lib/jsonl-decode.awk')], input=raw, text=True)
        assert ('context_limit\t' in decoded) == rejected, decoded
        if rejected:
            assert 'provider_error\t' in decoded and 'final\t' not in decoded
    (directory / 'raw').write_text(json.dumps(claude) + '\n')
    (directory / 'decoded').write_text(subprocess.check_output(['awk', '-f', str(root / 'lib/jsonl-decode.awk'), str(directory / 'raw')], text=True))
    (directory / 'empty').touch()
    subprocess.run(['bash', '-c', normalize + r'''
set -eu
epoch_iso() { echo timestamp; }
normalize_autonomous_session claude raw decoded output empty 1 2 0
[ "$SESSION_CONTEXT_LIMIT" = 'Prompt is too long: 250000 tokens' ]
[ "$SESSION_PROVIDER_ERROR" = "$SESSION_CONTEXT_LIMIT" ]
[ ! -s output ]
printf 'final\tLEMURS_REVIEW: approve\n' > decoded
normalize_autonomous_session claude empty decoded output empty 2 3 0
[ -z "$SESSION_CONTEXT_LIMIT" ] && [ -z "$SESSION_PROVIDER_ERROR" ]
[ "$SESSION_FINAL_RESPONSE" = 'LEMURS_REVIEW: approve' ]
printf '%s\n' 'ERROR: input_too_large: Your input exceeds the context window of this model.' 'Request id: complete-diagnostic' > stderr
normalize_autonomous_session codex empty decoded output stderr 2 3 1
[ "$SESSION_CONTEXT_LIMIT" = "$(cat stderr)" ]
[ "$SESSION_PROVIDER_ERROR" = "$SESSION_CONTEXT_LIMIT" ]
normalize_autonomous_session codex empty decoded output stderr 2 3 0
[ -z "$SESSION_CONTEXT_LIMIT" ] && [ -z "$SESSION_PROVIDER_ERROR" ]
'''], cwd=directory, check=True)
print('structured context errors and session reset passed')
