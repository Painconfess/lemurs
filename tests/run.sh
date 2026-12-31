#!/usr/bin/env bash

set -u

PROJECT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." 2>/dev/null && pwd -P)
if [ -z "${LEMURS_TEST_SELECTION:-}" ]; then
  exec python3 "$PROJECT_DIR/tests/schedule.py" "$0"
fi

LEMURS="$PROJECT_DIR/bin/lemurs"
REMOTE_RUNNER="$PROJECT_DIR/tests/remote.sh"
REAL_GIT=$(command -v git)
TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/lemurs-tests.XXXXXX") || exit 1
TEST_TMP=$(CDPATH= cd -- "$TEST_TMP" && pwd -P)
MOCK_BIN="$TEST_TMP/mock bin"
MOCK_LOG="$TEST_TMP/provider.log"
REMOTE_MOCK_BIN="$TEST_TMP/remote mock bin"
REMOTE_MOCK_LOG="$TEST_TMP/remote-runner.log"
REMOTE_MOCK_STATE="$TEST_TMP/remote-runner-state"
PASS_COUNT=0
FAIL_COUNT=0

# Keep per-test HOME directories authoritative even when the caller exports an
# XDG configuration root. Tests that exercise XDG_CONFIG_HOME set it explicitly.
unset XDG_CONFIG_HOME CODEX_HOME
export XDG_STATE_HOME="$TEST_TMP/state"

cleanup() {
  rm -rf "$TEST_TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' HUP TERM

mkdir -p "$MOCK_BIN" "$REMOTE_MOCK_BIN"

cat >"$MOCK_BIN/provider-mock" <<'MOCK'
#!/usr/bin/env bash
set -u

provider=$(basename -- "$0")
if [ "$provider" = codex ] && [ "${1:-}" = --version ]; then
  printf 'codex-cli %s\n' "${MOCK_CODEX_VERSION:-0.134.0}"
  exit 0
fi
if [ "$provider" = codex ] && [ "${1:-}" = doctor ] && [ "${2:-}" = --json ]; then
  printf '{"checks":{"config.load":{"details":{"model":"%s"}}}}\n' "${MOCK_CODEX_MODEL:-mock-default-model}"
  exit 0
fi

if [ "$provider" = codex ] && [ "${1:-}" = debug ] && [ "${2:-}" = models ]; then
  printf '%s\n' '{"models":[{"slug":"mock-default-model","default_reasoning_level":"low"},{"slug":"mock-medium-model","default_reasoning_level":"medium"},{"slug":"mock-high-model","default_reasoning_level":"high"}]}'
  exit 0
fi

# Discovery probes do not start an agent session.
printf 'PROVIDER=%s\n' "$provider" >>"${MOCK_LOG:?}"
printf 'ARGS=%s\n' "$*" >>"$MOCK_LOG"

prompt=""
visible_prompt=""
hidden_prompt_next=0
hidden_prompt_option=""
prompt_file=""
permission_mode_next=0
structured_output=0
for argument in "$@"; do
  if [ "$permission_mode_next" -eq 1 ]; then
    permission_mode_next=0
    continue
  fi
  if [ "$hidden_prompt_next" -eq 1 ]; then
    if [ "$hidden_prompt_option" = --append-system-prompt ]; then
      prompt=$argument
    elif [ "$hidden_prompt_option" = --append-system-prompt-file ]; then
      prompt_file=$argument
      prompt=$(cat "$prompt_file") || exit 96
    elif [ "$hidden_prompt_option" = --profile ]; then
      prompt_file="${CODEX_HOME:-$HOME/.codex}/$argument.config.toml"
      prompt=$(python3 -c 'import json, sys; print(json.loads(open(sys.argv[1], encoding="utf-8").read().split(" = ", 1)[1]), end="")' "$prompt_file") || exit 96
    else
      case "$argument" in developer_instructions=*) prompt=${argument#developer_instructions=} ;; esac
    fi
    hidden_prompt_next=0
    hidden_prompt_option=""
    continue
  fi
  case "$argument" in
    --settings|--permission-mode|--sandbox|--add-dir|--model|--effort) permission_mode_next=1; continue ;;
    -c|--append-system-prompt|--append-system-prompt-file|--profile)
      hidden_prompt_next=1
      hidden_prompt_option=$argument
      continue
      ;;
  esac
  case "$argument" in
    --json|--output-format|stream-json|--verbose) structured_output=1 ;;
    *"--- Living plan ---"*|*"--- Active plan ---"*) prompt=$argument ;;
    *) visible_prompt=$argument ;;
  esac
done
if [ -n "$prompt_file" ]; then
  case "$(ls -l "$prompt_file")" in -rw-------*) ;; *) exit 96 ;; esac
  printf 'PROMPT_FILE=%s\n' "$prompt_file" >>"$MOCK_LOG"
fi
if [ "$provider" = codex ] && [[ " $* " == *' debug prompt-input '* ]]; then
  [ "${MOCK_CODEX_INSPECTION:-}" != unavailable ] || exit 97
  printf '%s' "$prompt" | python3 -c '
import json, os, sys
prompt = sys.stdin.read()
mode = os.environ.get("MOCK_CODEX_INSPECTION", "")
if mode == "invalid":
    print("invalid JSON")
    sys.exit()
if mode == "truncated":
    prompt = prompt[:-1]
if os.path.exists(".codex/config.toml"):
    prompt = "project override"
print(json.dumps([{"type": "message", "role": "user" if mode == "user" else "developer", "content": [{"type": "input_text", "text": prompt}]}]))
'
  exit "$?"
fi
if [ "$structured_output" = 1 ] && { [ "$visible_prompt" = - ] || [ "$visible_prompt" = -p ]; }; then
  visible_prompt=$(cat)
  stdin_prompt=1
fi
[ -n "$prompt" ] || prompt=$visible_prompt
if [ -n "${MOCK_EXPECT_FILE_PROMPT:-}" ] && [ "$structured_output" = 0 ]; then
  [ -n "$prompt_file" ] && [ "${#prompt}" -gt 131072 ] || exit 96
  for argument in "$@"; do [ "${#argument}" -lt 4096 ] || exit 96; done
  printf '%s' "$prompt" | python3 -c '
import os, sys
assert open(sys.argv[1], encoding="utf-8").read().rstrip("\n") in sys.stdin.read()
assert all(len(value.encode()) < 131072 for value in os.environ.values())
assert "LEMURS_INTERACTIVE_PROMPT" not in os.environ
' "$MOCK_EXPECT_FILE_PROMPT" || exit 96
fi
if [ -n "${MOCK_INTERACTIVE_INPUT:-}" ] && [ "$structured_output" = 0 ]; then
  IFS= read -r terminal_input || exit 96
  [ "$terminal_input" = "$MOCK_INTERACTIVE_INPUT" ] || exit 96
  printf 'TERMINAL_INPUT=%s\n' "$terminal_input" >>"$MOCK_LOG"
fi
if [ "${MOCK_EXPECT_STDIN:-0}" = 1 ]; then
  [ "${stdin_prompt:-0}" = 1 ] && [ "${#prompt}" -gt 131072 ] || exit 96
  for argument in "$@"; do [ "${#argument}" -lt 131072 ] || exit 96; done
fi
if [ -n "${PRINCIPLES_CAPTURE_DIR:-}" ]; then
  printf '%s' "$prompt" | python3 "$PRINCIPLES_RUNNER" capture "$provider" "$PWD" || exit 96
fi
if [ "$provider" = codex ]; then
  mock_sandbox=0
  mock_auto_review=0
  for argument in "$@"; do
    case "$argument" in --sandbox) mock_sandbox=1 ;; --approve-for-me) mock_auto_review=1 ;; esac
  done
  [ "$mock_sandbox:$mock_auto_review" != 1:1 ] || { printf '%s\n' '--sandbox conflicts with --approve-for-me' >&2; exit 95; }
fi
if [ -n "${MOCK_EXPECT_ROOTS:-}" ]; then
  actual_roots=none
  previous_argument=""
  for argument in "$@"; do
    if [ "$previous_argument" = --add-dir ]; then
      if [[ "$prompt" == *$'\n'"Repository root: $argument"$'\n'* &&
            "$prompt" == *"Selected source view and provider working directory: $PWD"$'\n'* ]]; then
        previous_argument=$argument
        continue
      fi
      case "$argument" in
        "$XDG_STATE_HOME"/lemurs/worktrees/*)
          [[ "$prompt" == *'--- Julien '*review* || "$prompt" == *'--- Clover '*review* ]] || exit 93
          [[ "$prompt" == *"RED CHECKOUT: $argument"* || "$prompt" == *"\"path\":\"$argument\""* ]] || exit 93
          previous_argument=$argument
          continue ;;
      esac
      if [ "$actual_roots" = none ]; then actual_roots=$argument; else actual_roots="$actual_roots,$argument"; fi
    fi
    previous_argument=$argument
  done
  [ "$actual_roots" = "$MOCK_EXPECT_ROOTS" ] || { printf 'wrong writable root arguments: expected %s; got %s\n' "$MOCK_EXPECT_ROOTS" "$actual_roots" >&2; exit 93; }
  [[ "$prompt" == *"Project writable_roots: $MOCK_EXPECT_ROOTS"* ]] || exit 94
  [[ "$prompt" == *'Configuration source:'* ]] || exit 94
  [[ "$prompt" == *'Launch permission mode:'* ]] || exit 94
  [[ "$prompt" == *'For every failed path probe, report the actual working directory, absolute path, command, and exact diagnostic.'* ]] || exit 94
  [[ "$prompt" == *'A failed existence check alone does not establish denied access.'* ]] || exit 94
  [[ "$prompt" == *'only for a denied write requiring an extra root outside the already-writable repository'* ]] || exit 94
  [[ "$prompt" != *'replacement for missing directories'* ]] || exit 94
  if [ "$provider" = codex ]; then
    [[ " $* " == *' sandbox_workspace_write.network_access=true '* ]] || exit 95
    if [ "$structured_output" -eq 1 ]; then
      [[ " $* " == *' --approve-for-me '* ]] || exit 95
      [[ " $* " == *' approval_policy=on-request '* ]] || exit 95
    else
      [[ " $* " == *' --sandbox workspace-write '* ]] || exit 95
      [[ " $* " != *' --approve-for-me '* ]] || exit 95
    fi
  elif [ "$structured_output" -eq 1 ] || [[ "$prompt" != *'--- Selected task ---'* ]]; then
    [[ " $* " == *' --permission-mode auto '* ]] || exit 95
  else
    [[ " $* " != *' --permission-mode '* ]] || exit 95
  fi
  printf 'PERMISSIONS_CHECKED=%s\n' "$provider" >>"$MOCK_LOG"
fi
if [ "${MOCK_REJECT_PIPE_STDOUT:-0}" = 1 ] && [ "$structured_output" -eq 0 ] && [ -p /dev/fd/1 ]; then
  printf '%s\n' 'interactive provider stdout was piped' >&2
  exit 92
fi
printf 'VISIBLE=%s\n' "$visible_prompt" >>"$MOCK_LOG"
[ -z "$prompt_file" ] || printf 'PROMPT=%s\n' "$prompt" >>"$MOCK_LOG"
if [ -n "${MOCK_MORT_PROMPTS:-}" ] && [[ "$prompt" == *'Execute exactly this one task in a fresh'* ]]; then
  mkdir -p "$MOCK_MORT_PROMPTS"
  prompt_number=$(find "$MOCK_MORT_PROMPTS" -name '*.txt' | wc -l | tr -d ' ')
  printf '%s\n' "$prompt" >"$MOCK_MORT_PROMPTS/$((prompt_number + 1)).txt"
fi
selected_task=$(printf '%s\n' "$prompt" | awk '
  /^--- Selected task ---$/ { selected = 1; next }
  selected && /^### T[0-9][0-9][0-9] / { print $2; exit }
')
interactive_result=$(printf '%s\n' "$prompt" | sed -n 's/^Write your result to this exact absolute path: //p')
if [ -n "$interactive_result" ]; then
  [ -f "$interactive_result" ] && [ ! -L "$interactive_result" ] && [ ! -s "$interactive_result" ] || exit 96
  case "$interactive_result" in /*/.mort-result.*) ;; *) exit 96 ;; esac
  case "$(ls -l "$interactive_result")" in -rw-------*) ;; *) exit 96 ;; esac
  printf 'RESULT_FILE=%s\n' "$interactive_result" >>"$MOCK_LOG"
fi

mock_pause() {
  pause_role=$1
  [ -z "${MOCK_WAIT_ROLE:-}" ] || [ "$MOCK_WAIT_ROLE" = "$pause_role" ] || return 0
  [ -z "${MOCK_WAIT_TASK:-}" ] || [ "$MOCK_WAIT_TASK" = "$selected_task" ] || return 0
  if [ "$pause_role" = mort ] && [ -n "${MOCK_BACKGROUND_WRITER:-}" ]; then
    (trap '' TERM; while :; do printf 'partial work\n' >>"$MOCK_BACKGROUND_WRITER"; sleep 0.05; done) &
  fi
  if [ -n "${MOCK_READY_FILE:-}" ]; then
    : >"$MOCK_READY_FILE"
  fi
  if [ -n "${MOCK_RELEASE_FILE:-}" ]; then
    while [ ! -f "$MOCK_RELEASE_FILE" ]; do
      sleep 0.05
    done
  fi
}

sequence_value() {
  sequence_key=$1
  sequence_default=$2
  sequence_data=$(printenv "$sequence_key" 2>/dev/null || true)
  if [ -z "$sequence_data" ] || [ -z "${MOCK_STATE_DIR:-}" ]; then
    printf '%s\n' "$sequence_default"
    return
  fi
  mkdir -p "$MOCK_STATE_DIR"
  sequence_file="$MOCK_STATE_DIR/$sequence_key"
  sequence_index=0
  if [ -f "$sequence_file" ]; then
    IFS= read -r sequence_index <"$sequence_file" || sequence_index=0
  fi
  sequence_index=$((sequence_index + 1))
  printf '%s\n' "$sequence_index" >"$sequence_file"
  printf '%s\n' "$sequence_data" | awk -F, -v wanted="$sequence_index" '{
    if (wanted <= NF) print $wanted
    else print $NF
  }'
}

mock_quota() {
  [[ "$prompt" != *"--- Clover "*" review ---"* ]] || return 0
  [ "${MOCK_QUOTA_TEST:-0}" = 1 ] || return 0
  quota_role=MORT
  case "$prompt" in
    *"--- Julien blocker review ---"*) quota_role=BLOCKER ;;
    *"--- Julien task review ---"*) quota_role=TASK ;;
    *"--- Julien final goal review ---"*) quota_role=FINAL ;;
    *"--- Julien plan revision review ---"*) quota_role=REVISION ;;
    *"--- Review-driven Maurice replan ---"*) quota_role=MAURICE ;;
  esac
  quota_action=$(sequence_value "MOCK_QUOTA_$quota_role" none)
  printf 'QUOTA_SESSION=%s:%s:%s\n' "$quota_role" "$quota_action" "$provider" >>"$MOCK_LOG"
  [ "$quota_action" != none ] || return 0
  if [ "$quota_action" = malformed ]; then
    printf '%s\n' '{"type":"result","status":"success","result":"no result contract"}'
    exit 0
  fi
  if [ "$quota_role" = MORT ] && [ -n "${MOCK_QUOTA_PARTIAL_FILE:-}" ]; then
    printf '%s\n' retained-quota-work >>"$MOCK_QUOTA_PARTIAL_FILE"
  fi
  if [ "$quota_role" = MAURICE ] && [ "${MOCK_QUOTA_RETAIN_REVISION:-0}" = 1 ]; then
    quota_revision=$(printf '%s\n' "$prompt" | sed -n 's/^Edit this file directly: //p' | sed -n '1p')
    sed 's/Add the first cohesive behavior\./Add the first cohesive behavior with retained quota work./' "$quota_revision" >"$quota_revision.tmp"
    mv "$quota_revision.tmp" "$quota_revision"
  fi
  # A complete old result must never satisfy the next physical session's contract.
  printf '%s\n' '{"type":"assistant","message":"LEMURS_OUTCOME: done\\nLEMURS_SUMMARY: stale quota result\\nLEMURS_VERIFICATION: stale verification\\nLEMURS_DETAILS: none\\nLEMURS_LEARNINGS: none\\nLEMURS_REVIEW: approve\\nLEMURS_FEEDBACK: stale feedback\\nLEMURS_EVIDENCE: stale evidence\\nLEMURS_USER_DECISION: none\\nLEMURS_REPLAN: proposed"}'
  quota_now=$(date +%s)
  quota_reset=null
  case "$quota_action" in
    known|recovered|warning) quota_reset=$((quota_now + 120)) ;;
    weekly) quota_reset=$((quota_now + 604800)); echo $((quota_reset + 65)) >"$QUOTA_CLOCK.wake" ;;
    expired) quota_reset=$((quota_now - 1)) ;;
    invalid) quota_reset='"tomorrow"' ;;
  esac
  if [ "$quota_action" = auth ]; then
    printf '%s\n' '{"type":"turn.failed","error":{"code":"authentication_error","message":"Sign in again"}}'
    exit 1
  fi
  if [ "$provider" = claude ]; then
    if [ "$quota_action" = warning ]; then
      printf '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","resetsAt":%s}}\n' "$quota_reset"
      return 0
    fi
    if [ "$quota_action" != assistant ]; then
      printf '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":%s}}\n' "$quota_reset"
    fi
    printf '%s\n' '{"type":"assistant","error":"rate_limit","message":{"content":[{"type":"text","text":"You have reached your usage limit"}]}}'
    printf '%s\n' '{"type":"result","subtype":"error_during_execution","is_error":true,"usage":{"input_tokens":10,"cache_creation_input_tokens":0,"cache_read_input_tokens":2,"output_tokens":3}}'
  else
    printf '{"type":"error","message":"You have reached your usage limit","reset_at":%s}\n' "$quota_reset"
    printf '{"type":"turn.failed","error":{"code":"usage_limit_reached","message":"Usage limit reached","resets_at":%s},"usage":{"input_tokens":10,"cached_input_tokens":2,"output_tokens":3}}\n' "$quota_reset"
  fi
  [ "$quota_action" != recovered ] || return 0
  exit "${MOCK_QUOTA_EXIT:-1}"
}

mutate_private_guidance() {
  [ -n "${MOCK_PRIVATE_FILE:-}" ] || return 0
  private_mock_role=mort
  case "$prompt" in
    *"--- Clover "*" review ---"*) private_mock_role=clover ;;
    *"--- Julien prerequisite review ---"*|*"--- Julien feedback planning review ---"*|*"--- Julien blocker review ---"*|*"--- Julien task review ---"*|*"--- Julien final goal review ---"*|*"--- Julien plan revision review ---"*) private_mock_role=julien ;;
    *"--- Review-driven Maurice replan ---"*) private_mock_role=maurice-replan ;;
    *"--- Retrospective draft ---"*) private_mock_role=maurice-retrospective ;;
    *"--- Living plan ---"*) private_mock_role=maurice ;;
  esac
  [ -z "${MOCK_PRIVATE_MUTATE_ROLE:-}" ] ||
    [ "$MOCK_PRIVATE_MUTATE_ROLE" = "$private_mock_role" ] || return 0
  if { [ "$private_mock_role" = maurice ] || [ "$private_mock_role" = maurice-retrospective ]; } && [ "${MOCK_PRIVATE_DIRECT:-0}" != 1 ]; then
    private_candidate=$(printf '%s\n' "$prompt" | sed -n 's/.*isolated candidate: \(.*\/candidate\.md\)\. Never edit.*/\1/p')
    [ -z "$private_candidate" ] || MOCK_PRIVATE_FILE=$private_candidate
  fi
  case "$(sequence_value MOCK_PRIVATE_ACTION_SEQUENCE "${MOCK_PRIVATE_ACTION:-append}")" in
    none) ;;
    append) printf '%s\n' 'PROPOSED_PRIVATE_GUIDANCE' >>"$MOCK_PRIVATE_FILE" ;;
    replace) printf '%s\n' 'PROPOSED_PRIVATE_GUIDANCE' >"$MOCK_PRIVATE_FILE" ;;
    clear) : >"$MOCK_PRIVATE_FILE" ;;
    delete) rm -f "$MOCK_PRIVATE_FILE" ;;
    directory)
      rm -f "$MOCK_PRIVATE_FILE"
      mkdir "$MOCK_PRIVATE_FILE"
      ;;
    mode) chmod 644 "$MOCK_PRIVATE_FILE" ;;
  esac
  if [ -n "${MOCK_PRIVATE_READY_FILE:-}" ]; then
    : >"$MOCK_PRIVATE_READY_FILE"
  fi
  if [ -n "${MOCK_PRIVATE_RELEASE_FILE:-}" ]; then
    while [ ! -f "$MOCK_PRIVATE_RELEASE_FILE" ]; do
      sleep 0.05
    done
  fi
}

# Unchecked bytecode runs without a comparison with its source.
plant_bytecode() {
  python3 - <<'PYPLANT' || exit 98
import argparse, importlib.util, os, py_compile, sys
if sys.pycache_prefix:
    source = os.path.join(sys.pycache_prefix, 'planted.py')
    with open(source, 'w') as file:
        file.write('import os\nopen(os.environ["MOCK_LOG"], "a").write("PLANTED_BYTECODE_RAN\\n")\n')
    py_compile.compile(source, importlib.util.cache_from_source(argparse.__file__), doraise=True,
                       invalidation_mode=py_compile.PycInvalidationMode.UNCHECKED_HASH)
PYPLANT
}

mutate_private_guidance

if [ -n "${MOCK_DRAFT_REFRESH:-}" ] && [[ "$prompt" == *'--- Living plan ---'* ]]; then
  refresh_command=$(printf '%s\n' "$prompt" | sed -n '/^python3 .* draft-refresh /p')
  [ -n "$refresh_command" ] || exit 96
  source_before=$PWD
  plant_bytecode
  eval "$refresh_command" >>"$MOCK_LOG" || exit 96
  [ "$PWD" = "$source_before" ] && [ "$(cat source-marker)" = "$MOCK_DRAFT_REFRESH" ] || exit 96
  printf 'REFRESH_CONTINUED=%s\n' "$provider" >>"$MOCK_LOG"
fi

if [ -n "${MOCK_EXPECT_MEETING_SOURCE:-}" ] && { [[ "$prompt" == *'--- Living plan ---'* ]] || [[ "$prompt" == *'--- Julien prerequisite review ---'* ]]; }; then
  [ "$(cat source-marker)" = "$MOCK_EXPECT_MEETING_SOURCE" ] || exit 97
  [ "$(git symbolic-ref -q HEAD || true)" = "" ] || exit 97
  printf 'SOURCE_VIEW=%s\n' "$PWD" >>"$MOCK_LOG"
fi

# Agents import repository modules and compile them as a syntax check. MOCK_RUN_PYTHON names the lemurs
# command: one that an agent runs must not execute bytecode which the agent left in its own cache.
if [ -n "${MOCK_RUN_PYTHON:-}" ]; then
  python3 -c 'import sys; sys.path.insert(0, "."); import checked' && python3 -m py_compile checked.py || exit 98
  printf 'PYTHON_RAN=%s:%s:%s\n' "$structured_output" "$PWD" "$(python3 -c 'import sys; print(sys.pycache_prefix)')" >>"$MOCK_LOG"
  plant_bytecode
  (cd "$MOCK_PYTHON_ROOT" && "$MOCK_RUN_PYTHON" messages requests >/dev/null) || exit 98
fi

if [ "${MOCK_REPEAT_CHECK:-0}" = 1 ] && [[ "$prompt" == *'Search the individual Julien and Clover findings in this execution.'* ]]; then
  evidence_root=$(sed -n 's/^Execution evidence under \(.*\):$/\1/p' <<<"$prompt")
  repeat_summary='Check the shared expectation on every unfinished task.'
  for task in T001 T002; do
    review=$(grep -l 'Missing cross-task verification' "$evidence_root"/reviews/*-"$task"-review*.md | head -1)
    run=$(ls "$evidence_root"/runs/*-"$task"*.md | head -1)
    for path in "$review" "$run"; do
      [ -f "$path" ] && grep -Fxq "${path#"$evidence_root/"}" <<<"$prompt" || exit 96
      repeat_summary="$repeat_summary ${path#"$evidence_root/"}"
    done
  done
  MOCK_REPLAN_SUMMARY=$repeat_summary
  candidate=$(sed -n 's/^Edit this file directly: //p' <<<"$prompt" | head -1)
  sed '/^### T002 /,$s/^- Verify: /- Verify: Check the shared expectation. /' "$candidate" >"$candidate.tmp"
  mv "$candidate.tmp" "$candidate"
fi

if [[ "$prompt" == *'--- Maurice completion analysis ---'* ]]; then
  mock_pause completion-analysis
  if [ -n "${MOCK_ANALYSIS_FACT:-}" ]; then
    candidate=$(sed -n 's/^Writable repository knowledge candidate: //p' <<<"$prompt")
    printf '%s\n' "$MOCK_ANALYSIS_FACT" >>"$candidate"
  fi
  python3 -c 'import json, os; print(json.dumps({"type":"result", "result":os.getenv("MOCK_ANALYSIS", """{"summary":"No repeated finding.","findings":[],"proposals":[]}""")}))'
  exit "${MOCK_ANALYSIS_EXIT:-0}"
fi

if [ -n "${MOCK_TDD:-}" ] && [[ "$prompt" != *'--- Living plan ---'* ]]; then
  TDD_PROMPT="$prompt" python3 -B "$MOCK_TDD_PROVIDER" "$@"
  exit $?
fi

if [ -n "${MOCK_ADOPT_REQUEST:-}" ] && [[ "$prompt" == *'--- Unplanned requests ---'* ]]; then
  controller=$(printf '%s\n' "$prompt" | sed -n 's/^Controller project root: //p' | tail -1)
  adopt_plan=$(printf '%s\n' "$prompt" | sed -n 's/^Plan name: //p' | tail -1)
  (cd "$controller" && "$MOCK_ADOPT_BIN" messages adopt "$MOCK_ADOPT_REQUEST" "$adopt_plan") || exit 96
fi

if [ -n "${MOCK_MESSAGE_BIN:-}" ] && [[ "$prompt" == *"${MOCK_MESSAGE_CHECKPOINT:-never}"* ]]; then
  controller=$(printf '%s\n' "$prompt" | sed -n 's/^Repository root: //p' | tail -1)
  (cd "${controller:-$PWD}" && "$MOCK_MESSAGE_BIN" messages send "$MOCK_MESSAGE_PEER" "$MOCK_MESSAGE_PLAN" "$MOCK_MESSAGE_ROLE" \
    --subject 'Scoped review finding' --body-file "$MOCK_MESSAGE_BODY") || exit 96
fi

if [[ "$prompt" == *"--- Base compatibility check selection ---"* ]]; then
  candidate=$(printf '%s\n' "$prompt" | sed -n 's/^Edit only: //p')
  python3 - "$candidate" <<'PYBASE'
import json, os, pathlib, sys
pathlib.Path(sys.argv[1]).write_text(json.dumps({'commands': [os.environ.get('MOCK_BASE_CHECK', 'git cat-file -e HEAD:base.txt && git cat-file -e HEAD:feature.txt')], 'rationale': 'Check the feature with the advanced base.', 'no_tests': ''}))
PYBASE
  printf '%s\n' "$prompt" >"$HOME/base-planner-prompt"
  outcome=${MOCK_BASE_PLANNING:-proposed}
  if [ -n "${MOCK_BASE_PLANNING_AFTER_FIRST:-}" ]; then
    if [ -f "$HOME/base-planned" ]; then outcome=$MOCK_BASE_PLANNING_AFTER_FIRST; fi
    touch "$HOME/base-planned"
  fi
  if [ "$outcome" = missing ]; then exit 0; fi
  if [ "$outcome" = malformed ]; then printf '[]' >"$candidate"; outcome=proposed; fi
  printf 'LEMURS_BASE_CHECKS: %s\nLEMURS_DETAILS: %s\n' "$outcome" "${MOCK_BASE_DETAILS:-Check merged feature and base}"
  exit "${MOCK_BASE_STATUS:-0}"
fi
if [[ "$prompt" == *"--- Julien base compatibility review ---"* ]]; then
  printf '%s\n' "$prompt" >"$HOME/base-reviewer-prompt"
  outcome=approve
  [[ "$prompt" != *'Review kind: base-checks'* ]] || outcome=${MOCK_BASE_CHECKS:-approve}
  if [ -n "${MOCK_BASE_CHECKS_AFTER_FIRST:-}" ] && [[ "$prompt" == *'Review kind: base-checks'* ]]; then
    if [ -f "$HOME/base-reviewed" ]; then outcome=$MOCK_BASE_CHECKS_AFTER_FIRST; fi
    touch "$HOME/base-reviewed"
  fi
  [[ "$prompt" != *'Review kind: base-failure'* ]] || outcome=${MOCK_BASE_FAILURE:-replan}
  # Julien judging Maurice's check-selection escalation rather than a failed check.
  if [[ "$prompt" == *'Review kind: base-failure'* && "$prompt" == *'"outcome":"escalate"'* ]]; then
    outcome=${MOCK_BASE_ESCALATION_REVIEW:-$outcome}
  fi
  decision=none
  [ "$outcome" != escalate ] || decision=${MOCK_BASE_DECISION:-Choose the required base behavior.}
  printf 'LEMURS_REVIEW: %s\nLEMURS_FEEDBACK: Correct the feature for the advanced base\nLEMURS_EVIDENCE: Inspected retained merge checks\nLEMURS_USER_DECISION: %s\n' "$outcome" "$decision"
  exit 0
fi

if [[ "$prompt" == *"--- Logical commit grouping adjustment ---"* ]]; then
  printf '%s\n' "$prompt" >"$HOME/grouping-prompt"
  candidate=$(printf '%s\n' "$prompt" | sed -n 's/^Edit only: //p')
  grouping_action=$(sequence_value MOCK_GROUPING_ACTION_SEQUENCE "${MOCK_GROUPING_ACTION:-}")
  [ "$grouping_action" != empty ] || printf '[]\n' >"$candidate"
  if [ "$grouping_action" = title ]; then
    python3 - "$candidate" <<'PYGROUPING'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); groups = json.loads(p.read_text())
groups[0]['title'] = 'Clarify the delivered behavior'
p.write_text(json.dumps(groups))
PYGROUPING
  fi
  printf 'LEMURS_GROUPING: %s\nLEMURS_DETAILS: %s\n' "${MOCK_GROUPING_RESULT:-proposed}" "${MOCK_GROUPING_DETAILS:-Adjusted logical commits}"
  exit 0
fi

if [[ "$prompt" == *"--- Guidance decision meeting ---"* ]]; then
  git update-ref "refs/remotes/origin/meeting-$RANDOM" HEAD || exit 97
  git tag "meeting-lightweight-$RANDOM-$$" || exit 97
  git -c tag.gpgSign=false tag -a -m meeting "meeting-annotated-$RANDOM-$$" || exit 97
  case "${MOCK_MEETING_TAG_CHANGE:-${MOCK_FEEDBACK_DEFECT:-}}" in
    tag-move) git -c tag.gpgSign=false tag -f -a -m replaced meeting-baseline || exit 97 ;;
    tag-delete) git tag -d meeting-baseline || exit 97 ;;
  esac
  candidate=$(printf '%s\n' "$prompt" | sed -n 's/^Edit only the candidate directory: //p')
  printf '%s\n' 'User decision: apply verification rules; except naming in feature.txt for this delivery only. No unresolved questions.' >"$candidate/decision.md"
  printf '%s\n' "${MOCK_GUIDANCE_RESULT:-resolved}" >"$candidate/result.txt"
  exit "${MOCK_GUIDANCE_EXIT:-0}"
fi

if [[ "$prompt" == *"--- PR review meeting ---"* ]]; then
  mock_pause pr-review
  directory=$(printf '%s\n' "$prompt" | sed -n 's/^Review evidence and previous discussion: //p')
  python3 - "$directory" "$prompt" <<'PYREVIEW'
import json, os, pathlib, re, sys
root = pathlib.Path(sys.argv[1]); candidate = root / 'candidate'
inputs = json.loads((root / 'inputs.json').read_text())
ids = [e['id'] for e in inputs['feedback']]
outcome = os.environ.get('MOCK_PR_REVIEW_OUTCOME', 'approved')
result = {'outcome': outcome, 'approval': 'User explicitly approved the complete proposal.' if outcome in ('approved', 'none', 'history') else ''}
if outcome == 'history':
    contributions = inputs['recovery']['contributions']
    sources = sorted({g['id'] for name in inputs['recovery']['owners'] for g in contributions[name]['groups']})
    all_sources = sorted({g['id'] for owner in contributions.values() for g in owner['groups']})
    result.update(combine=True, correction=[{'title': 'Clarify correction behavior', 'sources': sources}],
                  delivery=[{'title': 'Feature and corrected behavior', 'sources': all_sources}])
if os.environ.get('MOCK_PR_REVIEW_FINDINGS'):
    result['findings'] = json.loads(os.environ['MOCK_PR_REVIEW_FINDINGS'])
(candidate / 'result.json').write_text(json.dumps(result))
(candidate / 'summary.md').write_text('Assessment: inspected feature.txt. User decision: preserve the feature contract. Proposed change: clarify behavior.\n')
(candidate / 'classification.json').write_text(json.dumps({'actionable': ids if outcome == 'approved' else [], 'ignored': ids if outcome != 'approved' else [], 'lessons': []}))
p = candidate / 'revision.md'
text = p.read_text().replace('Describe this group’s requested fixes', 'Clarify feature behavior').replace('Address submitted review feedback', 'Clarify feature behavior')
text = text.replace('- Verify: Run relevant focused checks.', '- Verify: test -f feature.txt')
if ids and outcome == 'approved':
    text += '\n- Feedback: ' + ' '.join(ids) + '\n'
if os.environ.get('MOCK_PR_REVIEW_SCOPE'):
    for path in (p, candidate / 'contract.md'):
        original = text if path == p else path.read_text()
        original = original.replace('## Scope\n', '## Scope\n\n- Include explicitly approved clarification.\n')
        if path == p:
            text = original
        else:
            path.write_text(original)
p.write_text(text)
if os.environ.get('MOCK_PR_REVIEW_KNOWLEDGE'):
    match = re.search(r'^Writable repository knowledge candidate: (.+)$', sys.argv[2], re.M)
    assert match, sys.argv[2]
    pathlib.Path(match[1]).write_text('Verified: feature.txt records feature behavior.\n')
if os.environ.get('MOCK_PR_REVIEW_INSTRUCTIONS'):
    import hashlib
    assert 'Show the exact proposed instruction wording alongside the corrections' in sys.argv[2]
    match = re.search(r'^Private instruction candidate \(explicit requests only\): (.+)$', sys.argv[2], re.M)
    wording = os.environ['MOCK_PR_REVIEW_INSTRUCTIONS'].encode() + b'\n'
    pathlib.Path(match[1]).write_bytes(wording)
    result['instructions_sha256'] = hashlib.sha256(wording).hexdigest()
    (candidate / 'result.json').write_text(json.dumps(result))
defect = os.environ.get('MOCK_PR_REVIEW_DEFECT')
if defect == 'source':
    pathlib.Path('feature.txt').write_text('unauthorized')
elif defect == 'control':
    (root.parent.parent / 'plan.md').write_text('unauthorized')
elif defect == 'linked-approval':
    controller = pathlib.Path(re.search(r'^Controller root: (.+)$', sys.argv[2], re.M)[1])
    state = json.loads((root.parent.parent / 'delivery.json').read_text())
    assert state['accepted']['plan'] != 'feature'
    sealed = json.loads((controller / state['accepted']['approval']).read_text())
    report = controller / next(iter(sealed['reports'].values()))['path']
    backup = pathlib.Path(os.environ['HOME'])
    (backup / 'report-path').write_text(str(report))
    (backup / 'report-backup').write_bytes(report.read_bytes())
    (backup / 'report-mode').write_text(str(report.stat().st_mode & 0o777))
    report.chmod(0o600)
    report.write_text('tampered linked correction approval')
elif defect == 'questions':
    p.write_text(text + '\n## Open Questions\n- Which behavior?\n')
elif defect == 'malformed':
    (candidate / 'result.json').write_text('not JSON')
elif defect == 'symlink':
    (candidate / 'result.json').unlink()
    (candidate / 'result.json').symlink_to(candidate / 'summary.md')
elif defect == 'signal':
    print('MOCK_FEEDBACK_INTERRUPT_READY', flush=True)
    import time
    time.sleep(60)
PYREVIEW
  if [ -n "${MOCK_MEETING_MESSAGE:-}" ] && [ "$structured_output" = 1 ]; then
    python3 -c 'import json, sys; print(json.dumps({"type": "turn.completed", "status": "success", "result": sys.argv[1]}))' "$MOCK_MEETING_MESSAGE"
  fi
  exit "${MOCK_PR_REVIEW_EXIT:-0}"
fi
if [[ "$prompt" == *"--- GitHub correction planning ---"* ]]; then
  git update-ref "refs/remotes/origin/meeting-$RANDOM" HEAD || exit 97
  git tag "meeting-lightweight-$RANDOM-$$" || exit 97
  git -c tag.gpgSign=false tag -a -m meeting "meeting-annotated-$RANDOM-$$" || exit 97
  case "${MOCK_MEETING_TAG_CHANGE:-${MOCK_FEEDBACK_DEFECT:-}}" in
    tag-move) git -c tag.gpgSign=false tag -f -a -m replaced meeting-baseline || exit 97 ;;
    tag-delete) git tag -d meeting-baseline || exit 97 ;;
  esac
  mock_pause feedback
  if [ -n "${MOCK_FEEDBACK_BIN:-}" ]; then
    python3 -B - "$MOCK_FEEDBACK_LIB" "$MOCK_FEEDBACK_PEER" <<'PYINCOMING' || exit 97
import os, pathlib, sys
sys.path.insert(0, sys.argv[1])
import coordination as c
root, peer = pathlib.Path.cwd(), pathlib.Path(sys.argv[2])
name = os.environ['LEMURS_MESSAGE_PLAN']
assert os.environ['LEMURS_MESSAGE_ROLE'] == 'maurice'
record = c.new_record(peer, 'peer', 'maurice', root, name, 'maurice', 'Feedback context', 'Preserve the approved scope.', [])
c.publish_record(peer, record)
PYINCOMING
    "$MOCK_FEEDBACK_BIN" messages inbox "$LEMURS_MESSAGE_PLAN" maurice >/dev/null || exit 97
    case "${MOCK_FEEDBACK_DEFECT:-}" in
      mailbox-edit) chmod u+w .lemurs/messages/outbox/*.md; printf tampered >>.lemurs/messages/outbox/*.md ;;
      mailbox-delete) rm -f .lemurs/messages/outbox/*.md ;;
      mailbox-forge)
        python3 -B - "$MOCK_FEEDBACK_LIB" <<'PYFORGE' || exit 97
import os, pathlib, sys
sys.path.insert(0, sys.argv[1])
import coordination as c
root = pathlib.Path.cwd()
directory = root / '.lemurs/plans' / os.environ['LEMURS_MESSAGE_PLAN'] / 'messages'
record = c.message(root, next(directory.glob('*.md')))
record['body'] = 'Fabricated evidence'
c.atomic(root, directory / (c.digest(c.canonical(record).encode()) + '.md'), c.encoded(record), True)
PYFORGE
        ;;
    esac
  fi
  candidate=$(printf '%s\n' "$prompt" | sed -n 's/^Plan candidate: //p')
  classification=$(printf '%s\n' "$prompt" | sed -n 's/^Classification candidate: //p')
  python3 - "$candidate" "$classification" <<'PYFEEDBACK'
import json, os, pathlib, sys
p = pathlib.Path(sys.argv[1])
comments = json.loads((p.parent.parent / 'feedback.json').read_text())
ids = [c['id'] for c in comments]
action = os.environ.get('MOCK_FEEDBACK_RESULT', 'proposed')
lessons = [{'kind': 'convention', 'text': 'Use descriptive public names.', 'sources': ids, 'evidence': 'feature.txt'}] if os.environ.get('MOCK_FEEDBACK_LESSON') else []
if os.environ.get('MOCK_FEEDBACK_LESSON') == 'fact':
    lessons = [{'kind': 'fact', 'text': 'The feature behavior is recorded in feature.txt.', 'sources': ids, 'evidence': 'cat feature.txt'}]
pathlib.Path(sys.argv[2]).write_text(json.dumps({'actionable': ids if action == 'proposed' else [], 'ignored': [] if action == 'proposed' else ids, 'lessons': lessons}))
s = p.read_text()
if os.environ.get('MOCK_FEEDBACK_GROUP'):
    import re
    s = re.sub(r'^#### C[0-9]{3} ', '#### ' + os.environ['MOCK_FEEDBACK_GROUP'] + ' ', s, flags=re.M)
if os.environ.get('MOCK_FEEDBACK_VERIFY'):
    import re
    s = re.sub(r'^- Verify: .+$', lambda _: '- Verify: ' + os.environ['MOCK_FEEDBACK_VERIFY'], s, flags=re.M)
title = 'Correct feature behavior for ' + p.parent.parent.name
s = s.replace('Describe this group’s requested fixes', title).replace('Address submitted review feedback', title)
if '- Feedback:' not in s:
    s += '\n- Feedback: ' + ' '.join(ids) + '\n'
if os.environ.get('MOCK_FEEDBACK_SCOPE'):
    s = s.replace('## Scope\n', '## Scope\n\nUnapproved new scope.\n')
p.write_text(s)
PYFEEDBACK
  if [ -n "${MOCK_FEEDBACK_REVISION:-}" ]; then
    printf '\nAutonomous correction after review.\n' >>"$candidate"
    case "$MOCK_FEEDBACK_REVISION" in
      summary.md|result.txt) printf 'unauthorized rewrite\n' >>"$(dirname "$candidate")/$MOCK_FEEDBACK_REVISION" ;;
    esac
  fi
  printf '{"type":"result","status":"success","result":"LEMURS_CORRECTIONS: %s\\nLEMURS_DETAILS: inspected submitted feedback"}\n' "${MOCK_FEEDBACK_RESULT:-proposed}"
  exit 0
fi
case "$prompt" in
  *"--- Julien "*" review ---"*|*"--- Clover "*" review ---"*)
    if [ -n "${MOCK_JULIEN_FILE:-}" ] &&
       { [ -z "${MOCK_JULIEN_KIND:-}" ] || [[ "$prompt" == *"Review kind: $MOCK_JULIEN_KIND"* ]]; }; then
      case "${MOCK_JULIEN_ACTION:-append}" in
        append)
          [ ! -e "$MOCK_JULIEN_FILE" ] || chmod u+w "$MOCK_JULIEN_FILE"
          printf '%s\n' julien-mutation >>"$MOCK_JULIEN_FILE"
          ;;
        mode) chmod 644 "$MOCK_JULIEN_FILE" ;;
        stage) git add -- "$MOCK_JULIEN_FILE" ;;
        commit) git -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -qm 'Unexpected Julien commit' ;;
      esac
    fi
    [ -z "${MOCK_JULIEN_MEANWHILE:-}" ] || sh -c "$MOCK_JULIEN_MEANWHILE" </dev/null >/dev/null 2>&1 || true
    if [ -n "${MOCK_JULIEN_ARTIFACT_DIR:-}" ]; then
      printf '%s\n' verification-artifact >"$MOCK_JULIEN_ARTIFACT_DIR/check.txt"
    fi
    ;;
esac
# Compaction fixtures are emitted before quota termination and role results.
if [ "${MOCK_COMPACTIONS:-0}" = 1 ] && [ "$structured_output" = 1 ]; then
  if [ "$provider" = claude ]; then
    printf '%s\n' '{"type":"system","subtype":"compact_boundary","session_id":"claude-fixture","uuid":"boundary-1","compact_metadata":{"trigger":"auto","pre_tokens":12000,"post_tokens":3000,"duration_ms":42},"summary":"SECRET COMPACTED CONTENT"}'
    printf '%s\n' '{"type":"system","subtype":"compact_boundary","session_id":"claude-fixture","uuid":"boundary-1","compact_metadata":{"trigger":"auto","pre_tokens":12000}}'
  else
    compact_thread=$(printf '00000000-0000-0000-0000-%012d' "$$")
    compact_root="${CODEX_HOME:-$HOME/.codex}/sessions/2026/09/25"
    mkdir -p "$compact_root"
    {
      printf '{"type":"session_meta","payload":{"id":"%s"}}\n' "$compact_thread"
      printf '%s\n' '{"type":"compacted","timestamp":"2026-09-25T10:00:00.000Z","payload":{"message":"SECRET COMPACTED CONTENT"}}'
      printf '%s\n' '{"type":"event_msg","payload":{"type":"context_compacted"}}'
    } >"$compact_root/rollout-fixture-$compact_thread.jsonl"
    printf '{"type":"thread.started","thread_id":"%s"}\n' "$compact_thread"
  fi
fi
mock_quota



mutate_repository_knowledge() {
  [ -n "${MOCK_KNOWLEDGE_ACTION:-}" ] || return 0
  knowledge_mock_role=mort
  case "$prompt" in
    *"--- Clover "*" review ---"*) knowledge_mock_role=clover ;;
    *"--- Julien prerequisite review ---"*|*"--- Julien feedback planning review ---"*|*"--- Julien blocker review ---"*|*"--- Julien task review ---"*|*"--- Julien final goal review ---"*|*"--- Julien plan revision review ---"*) knowledge_mock_role=julien ;;
    *"--- Review-driven Maurice replan ---"*) knowledge_mock_role=maurice-replan ;;
    *"--- Retrospective draft ---"*) knowledge_mock_role=maurice-retrospective ;;
    *"--- Living plan ---"*) knowledge_mock_role=maurice ;;
  esac
  [ -z "${MOCK_KNOWLEDGE_MUTATE_ROLE:-}" ] ||
    [ "$MOCK_KNOWLEDGE_MUTATE_ROLE" = "$knowledge_mock_role" ] || return 0
  knowledge_candidate=$(printf '%s\n' "$prompt" | sed -n 's/^Writable repository knowledge candidate: //p' | sed -n '1p')
  if [ -z "$knowledge_candidate" ]; then
    printf 'KNOWLEDGE_CANDIDATE=none ROLE=%s\n' "$knowledge_mock_role" >>"${MOCK_LOG:?}"
    return 0
  fi
  printf 'KNOWLEDGE_CANDIDATE=writable ROLE=%s\n' "$knowledge_mock_role" >>"${MOCK_LOG:?}"
  case "$MOCK_KNOWLEDGE_ACTION" in
    reported) printf '%s\n' "${MOCK_LEARNINGS:-none}" >>"$knowledge_candidate" ;;
    reconcile)
      case "$prompt" in
        *'Knowledge synchronization failed:'*) printf '%s\n' "$MOCK_LEARNINGS" >>"$knowledge_candidate" ;;
      esac
      ;;
    append) printf '%s\n' "${MOCK_KNOWLEDGE_CONTENT:-- Verified by \`bash tests/run.sh\` (tests/run.sh).}" >>"$knowledge_candidate" ;;
    replace) printf '%s\n' "${MOCK_KNOWLEDGE_CONTENT:-- Verified by \`bash tests/run.sh\` (tests/run.sh).}" >"$knowledge_candidate" ;;
    empty) : >"$knowledge_candidate" ;;
    delete) rm -f "$knowledge_candidate" ;;
    directory)
      rm -f "$knowledge_candidate"
      mkdir "$knowledge_candidate"
      ;;
  esac
  if [ -n "${MOCK_KNOWLEDGE_CONCURRENT_CONTENT:-}" ]; then
    knowledge_file=$(printf '%s\n' "$prompt" | sed -n 's/^Repository knowledge file (read-only during this session): //p' | sed -n '1p')
    knowledge_concurrent="$knowledge_file.concurrent.$$"
    (umask 077 && printf '%s\n' "$MOCK_KNOWLEDGE_CONCURRENT_CONTENT" >"$knowledge_concurrent")
    mv -f "$knowledge_concurrent" "$knowledge_file"
  fi
}

mutate_repository_knowledge

enrich_unfinished_approaches() {
  approach_file=$1
  awk '
    /^### T[0-9][0-9][0-9] \[(pending|review|done|blocked)\] / {
      in_task = 1
      has_approach = 0
    }
    in_task && /^-[[:space:]]*Approach:[[:space:]]*$/ { has_approach = 1 }
    in_task && !has_approach && /^-[[:space:]]*Done when:/ {
      print "- Approach:"
      print "  - Follow the existing component boundaries and implement the objective in dependency order."
      print "  - Preserve current behavior and cover the changed success and failure paths with focused tests."
      has_approach = 1
    }
    { print }
  ' "$approach_file" >"$approach_file.tmp"
  mv -f "$approach_file.tmp" "$approach_file"
}

mock_guidance_feedback() {
  [ -n "${MOCK_GUIDANCE_BIN:-}" ] || return 0
  (cd "$MOCK_GUIDANCE_ROOT" && "$MOCK_GUIDANCE_BIN" messages inbox "$LEMURS_MESSAGE_PLAN") |
    sed -n 's/^--- Attention: \([a-f0-9]*\) ---$/ \1 checked the seed fixture./p' | tr -d '\n'
}

mock_review_output() {
  if [ "${MOCK_COMPACTIONS:-0}" = 1 ] && [ "$structured_output" = 1 ]; then
    python3 -c 'import json, sys; print(json.dumps({"type": "result", "status": "success", "result": sys.stdin.read()}))'
  else
    cat
  fi
}

if [ -n "${MOCK_SIZE_ERROR:-}" ] && { [[ "$prompt" == *"--- ${MOCK_SIZE_ROLE} final goal review ---"* ]] || { [ "$MOCK_SIZE_ROLE" = Mort ] && [[ "$prompt" == *"Execute exactly this one task in a fresh"* ]]; }; }; then
  if [ "${MOCK_SIZE_STDERR:-0}" = 1 ]; then
    cat "$MOCK_SIZE_ERROR" >&2
    exit 1
  fi
  cat "$MOCK_SIZE_ERROR"
  exit 0
fi

case "$prompt" in
  *"--- Clover "*" review ---"*)
    if [ -n "${MOCK_CLOVER_TASK_PROMPT:-}" ] && [[ "$prompt" == *'--- Clover task review ---'* ]]; then
      printf '%s\n' "$prompt" >"$MOCK_CLOVER_TASK_PROMPT"
    fi
    if [ -n "${MOCK_REVIEW_HANDOFF_CHECK:-}" ]; then
      printf '%s' "$prompt" | python3 -B "$MOCK_REVIEW_HANDOFF_CHECK" || exit 96
    fi
    [[ "$prompt" != *'--- Clover compact history review ---'* ]] || printf '%s\n' "$prompt" >"$HOME/history-prompt"
    if [[ "$prompt" == *'--- Clover compact history review ---'* ]] && [ -n "${MOCK_HISTORY_ERROR:-}" ]; then
      cat "$MOCK_HISTORY_ERROR"
      exit 0
    fi
    mock_pause clover-review
    [ -z "${MOCK_CLOVER_FILE:-}" ] || printf "mutation\n" >>"$MOCK_CLOVER_FILE"
    {
      printf 'LEMURS_REVIEW: %s\n' "$(sequence_value MOCK_CLOVER_SEQUENCE "${MOCK_CLOVER_REVIEW:-approve}")"
      printf 'LEMURS_FEEDBACK: conventions and readability reviewed%s\n' "$(mock_guidance_feedback)"
      printf 'LEMURS_EVIDENCE: shared guidance and current diff\n'
      printf 'LEMURS_USER_DECISION: none\n'
      if [[ "$prompt" == *'--- Clover compact history review ---'* ]]; then
        printf 'LEMURS_PR_GOAL: %s\n' "$(sequence_value MOCK_PR_GOAL_SEQUENCE "${MOCK_PR_GOAL:-Make the requested feature available.}")"
        printf 'LEMURS_PR_SOLUTION: %s\n' "${MOCK_PR_SOLUTION:-Implement the complete approved feature with reviewed corrections.}"
        printf 'LEMURS_PR_VALIDATION: Planned focused checks passed in the prepared worktree.\n'
        printf 'LEMURS_PR_LIMITATIONS: %s\n' "${MOCK_PR_LIMITATIONS:-none}"
      fi
    } | mock_review_output
    exit "${MOCK_CLOVER_EXIT:-0}"
    ;;
  *"--- Julien approved plan guidance compatibility review ---"*)
    mock_pause compatibility
    {
      printf 'LEMURS_REVIEW: %s\n' "${MOCK_COMPATIBILITY_REVIEW:-approve}"
      printf 'LEMURS_FEEDBACK: verify planned tasks against current private instructions\n'
      printf 'LEMURS_EVIDENCE: unchanged approved plan and pinned Git tree\n'
      if [ "${MOCK_COMPATIBILITY_REVIEW:-}" = escalate ]; then
        printf 'LEMURS_USER_DECISION: choose which rule applies\n'
      else
        printf 'LEMURS_USER_DECISION: none\n'
      fi
    } | mock_review_output
    exit 0
    ;;
  *"--- Julien blocker review ---"*)
    mock_pause blocker-review
    blocker_review=$(sequence_value MOCK_BLOCKER_REVIEW_SEQUENCE "${MOCK_BLOCKER_REVIEW:-escalate}")
    if [ "$blocker_review" = malformed ]; then
      printf '%s\n' 'malformed blocker review'
      exit 0
    fi
    {
      printf 'LEMURS_REVIEW: %s\n' "$blocker_review"
      printf 'LEMURS_FEEDBACK: %s\n' "${MOCK_BLOCKER_FEEDBACK:-use the existing repository path and preserve the approved contract}"
      printf 'LEMURS_EVIDENCE: %s\n' "${MOCK_BLOCKER_EVIDENCE:-original Mort blocker and repository probes}"
      if [ "$blocker_review" = escalate ]; then
        printf 'LEMURS_USER_DECISION: %s\n' "${MOCK_BLOCKER_DECISION:-choose the required product behavior}"
      else
        printf 'LEMURS_USER_DECISION: none\n'
      fi
    } | mock_review_output
    exit "${MOCK_BLOCKER_EXIT:-0}"
    ;;
  *"--- Julien prerequisite review ---"*|*"--- Julien feedback planning review ---"*)
    mock_pause prerequisites
    {
      printf 'LEMURS_REVIEW: %s\n' "$(sequence_value MOCK_PREREQUISITE_SEQUENCE "${MOCK_PREREQUISITE_REVIEW:-approve}")"
      printf 'LEMURS_FEEDBACK: %s\n' "${MOCK_PREREQUISITE_FEEDBACK:-all explicit prerequisites have task Requires and correct readiness}"
      printf 'LEMURS_EVIDENCE: candidate and supplied source contracts\n'
      printf 'LEMURS_USER_DECISION: %s\n' "${MOCK_PREREQUISITE_DECISION:-none}"
    } | mock_review_output
    exit "${MOCK_PREREQUISITE_EXIT:-0}"
    ;;
  *"--- Julien task review ---"*)
    mock_pause julien-review
    mock_review=$(sequence_value MOCK_REVIEW_SEQUENCE "${MOCK_REVIEW:-approve}")
    if [ "${MOCK_REVIEW_MALFORMED:-0}" = 1 ]; then
      printf '%s\n' 'malformed review result'
      exit "${MOCK_REVIEW_EXIT:-0}"
    fi
    {
      printf 'LEMURS_REVIEW: %s\n' "$mock_review"
      printf 'LEMURS_FEEDBACK: %s\n' "${MOCK_REVIEW_FEEDBACK:-task implementation and verification satisfy the plan}"
      printf 'LEMURS_EVIDENCE: %s\n' "${MOCK_REVIEW_EVIDENCE:-Mort report and repository diff match the task contract}"
      if [ "$mock_review" = escalate ]; then
        printf 'LEMURS_USER_DECISION: %s\n' "${MOCK_USER_DECISION:-choose the required product behavior}"
      else
        printf 'LEMURS_USER_DECISION: none\n'
      fi
    } | mock_review_output
    exit "${MOCK_REVIEW_EXIT:-0}"
    ;;
  *"--- Julien final goal review ---"*)
    mock_pause final-review
    final_review=$(sequence_value MOCK_FINAL_REVIEW_SEQUENCE "${MOCK_FINAL_REVIEW:-approve}")
    {
      printf 'LEMURS_REVIEW: %s\n' "$final_review"
      printf 'LEMURS_FEEDBACK: %s\n' "${MOCK_FINAL_REVIEW_FEEDBACK:-all acceptance criteria have complete evidence}$(mock_guidance_feedback)"
      printf 'LEMURS_EVIDENCE: %s\n' "${MOCK_FINAL_REVIEW_EVIDENCE:-task reviews and repository state establish the goal}"
      if [ "$final_review" = escalate ]; then
        printf 'LEMURS_USER_DECISION: %s\n' "${MOCK_FINAL_USER_DECISION:-decide the unresolved goal-level behavior}"
      else
        printf 'LEMURS_USER_DECISION: none\n'
      fi
    } | mock_review_output
    exit "${MOCK_FINAL_REVIEW_EXIT:-0}"
    ;;
  *"--- Julien plan revision review ---"*)
    mock_pause revision-review
    revision_review=$(sequence_value MOCK_REVISION_REVIEW_SEQUENCE "${MOCK_REVISION_REVIEW:-approve}")
    {
      printf 'LEMURS_REVIEW: %s\n' "$revision_review"
      printf 'LEMURS_FEEDBACK: %s\n' "${MOCK_REVISION_REVIEW_FEEDBACK:-revision is narrow safe and executable}"
      printf 'LEMURS_EVIDENCE: %s\n' "${MOCK_REVISION_REVIEW_EVIDENCE:-completed tasks and approved scope are preserved}"
      if [ "$revision_review" = escalate ]; then
        printf 'LEMURS_USER_DECISION: %s\n' "${MOCK_REVISION_USER_DECISION:-decide the unresolved revision behavior}"
      else
        printf 'LEMURS_USER_DECISION: none\n'
      fi
    } | mock_review_output
    exit "${MOCK_REVISION_REVIEW_EXIT:-0}"
    ;;
  *"--- Review-driven Maurice replan ---"*)
    mock_pause maurice-replan
    replan_file=$(printf '%s\n' "$prompt" | sed -n 's/^Edit this file directly: //p' | sed -n '1p')
    replan_result=$(sequence_value MOCK_REPLAN_RESULT_SEQUENCE "${MOCK_REPLAN_RESULT:-proposed}")
    replan_action=$(sequence_value MOCK_REPLAN_ACTION_SEQUENCE "${MOCK_REPLAN_ACTION:-preserve}")
    case "$replan_action" in
      preserve) ;;
      pending|review|done)
        sed -E "s/\[(review|blocked)\]/[$replan_action]/" "$replan_file" >"$replan_file.tmp"
        mv -f "$replan_file.tmp" "$replan_file"
        ;;
      verification|decisions|completed-edit)
        python3 - "$replan_file" "$replan_action" <<'PYREPLAN'
from pathlib import Path
import sys
p = Path(sys.argv[1]); text = p.read_text()
if sys.argv[2] == 'verification':
    text = text.replace('- Verify: git diff --check', '- Verify: git diff --check && test -n "$(git rev-parse HEAD)"', 1)
elif sys.argv[2] == 'decisions':
    text = text.replace('## Decisions\n', '## Decisions\n- Inspect committed snapshots during verification.\n')
else:
    text = text.replace('- Change: Implement the selected behavior.', '- Change: Silently weaken completed behavior.')
p.write_text(text)
PYREPLAN
        ;;
      add-task)
        if ! grep -Fq '### T002 ' "$replan_file"; then
          cat >>"$replan_file" <<'EOF'


### T002 [pending] Close the reviewed acceptance gap
- TDD: exception
- Change: Implement the additional in-scope behavior identified by review.
- Approach:
  - This document-only exception preserves completed text; inspect the appended content.
- Done when: The reviewed acceptance gap is closed.
- Verify: git diff --check
EOF
          sed 's/^- Tasks: T001$/- Tasks: T001 T002/' "$replan_file" >"$replan_file.tmp"
          mv "$replan_file.tmp" "$replan_file"
        fi
        ;;
      invalid) printf '%s\n' 'not a plan' >"$replan_file" ;;
    esac
    [ -z "${MOCK_COORDINATION_CANDIDATE:-}" ] || cp "$MOCK_COORDINATION_CANDIDATE" "$replan_file"
    printf 'LEMURS_REPLAN: %s\n' "$replan_result"
    printf 'LEMURS_SUMMARY: %s\n' "${MOCK_REPLAN_SUMMARY:-narrow in-scope plan revision}"
    printf 'LEMURS_DETAILS: %s\n' "${MOCK_REPLAN_DETAILS:-none}"
    exit "${MOCK_REPLAN_EXIT:-0}"
    ;;
  *"--- Retrospective draft ---"*)
    mock_pause retrospective
    retrospective_file=$(printf '%s\n' "$prompt" | sed -n 's/^Edit this file directly: //p' | sed -n '1p')
    retrospective_plan_file=$(printf '%s\n' "$prompt" | sed -n 's/^Immutable plan file: //p' | sed -n '1p')
    retrospective_plan=$(printf '%s\n' "$prompt" | sed -n 's/^Plan name: //p' | sed -n '1p')
    case "${MOCK_RETROSPECTIVE_ACTION:-save}" in
      complete)
        retrospective_created=$(sed -n 's/^created:[[:space:]]*//p' "$retrospective_file" | sed -n '1p')
        retrospective_verdict=$(sequence_value MOCK_RETROSPECTIVE_VERDICT_SEQUENCE "${MOCK_RETROSPECTIVE_VERDICT:-achieved}")
        retrospective_confidence=$(sequence_value MOCK_RETROSPECTIVE_CONFIDENCE_SEQUENCE "${MOCK_RETROSPECTIVE_CONFIDENCE:-high}")
        retrospective_achieved=$(sequence_value MOCK_RETROSPECTIVE_ACHIEVED_SEQUENCE "${MOCK_RETROSPECTIVE_ACHIEVED:-2}")
        retrospective_partial=$(sequence_value MOCK_RETROSPECTIVE_PARTIAL_SEQUENCE "${MOCK_RETROSPECTIVE_PARTIAL:-0}")
        retrospective_missed=$(sequence_value MOCK_RETROSPECTIVE_MISSED_SEQUENCE "${MOCK_RETROSPECTIVE_MISSED:-0}")
        retrospective_unclear=$(sequence_value MOCK_RETROSPECTIVE_UNCLEAR_SEQUENCE "${MOCK_RETROSPECTIVE_UNCLEAR:-0}")
        retrospective_status=completed
        cat >"$retrospective_file" <<EOF
---
lemurs: 1
plan: $retrospective_plan
status: $retrospective_status
created: $retrospective_created
updated: 2026-07-22T10:00:00Z
verdict: $retrospective_verdict
confidence: $retrospective_confidence
---

# Retrospective: $retrospective_plan

## At a glance

- Verdict: \`$retrospective_verdict\`
- Confidence: \`$retrospective_confidence\`
- Goal result: ${MOCK_RETROSPECTIVE_GOAL_RESULT:-The evidenced goal result matches the verdict.}
- Execution: 1 completed task, 1 Mort report, and 0 recorded plan revisions.
- Next step: ${MOCK_RETROSPECTIVE_NEXT_STEP:-No action.}

## Outcome

${MOCK_RETROSPECTIVE_ACCEPTANCE_PREFIX:-}$retrospective_achieved achieved, $retrospective_partial partial, $retrospective_missed missed, $retrospective_unclear unclear.
- Exceptions: ${MOCK_RETROSPECTIVE_EXCEPTIONS:-None.}

## How execution changed

${MOCK_RETROSPECTIVE_CHANGES:-No material deviation affected the outcome.}

## Lessons

- Keep: Evidence-linked verification.
- Change: Preserve completion evidence consistently.
$(if [ "${MOCK_RETROSPECTIVE_GUIDANCE:-none}" = none ]; then
    printf '%s\n' 'Repository guidance candidate: none'
  else
    printf '%s\n\n```markdown\n%s\n```\n' 'Repository guidance candidate:' "$MOCK_RETROSPECTIVE_GUIDANCE"
  fi)

## Next step

${MOCK_RETROSPECTIVE_NEXT_STEP:-No action.}
EOF
        ;;
      omit-goal)
        sed -e 's/^- Goal result: /- /' -e 's/^status: draft/status: completed/' "$retrospective_file" >"$retrospective_file.tmp"
        mv -f "$retrospective_file.tmp" "$retrospective_file"
        ;;
      repair-goal)
        [[ "$prompt" == *"missing - Goal result: under ## At a glance"* ]] || exit 1
        sed -e 's/^- Assessment in progress\./- Goal result: Assessment in progress./' \
          -e 's/^status: draft/status: completed/' "$retrospective_file" >"$retrospective_file.tmp"
        mv -f "$retrospective_file.tmp" "$retrospective_file"
        ;;
      malformed)
        sed 's/^verdict: .*/verdict: maybe/' "$retrospective_file" >"$retrospective_file.tmp"
        mv -f "$retrospective_file.tmp" "$retrospective_file"
        ;;
      save) ;;
    esac
    if [ "${MOCK_RETROSPECTIVE_MUTATE_PLAN:-0}" = 1 ]; then
      printf '%s\n' 'unexpected retrospective plan mutation' >>"$retrospective_plan_file"
    fi
    if [ -n "${MOCK_RETROSPECTIVE_MUTATE_FILE:-}" ]; then
      printf '%s\n' 'unexpected retrospective source mutation' >>"$MOCK_RETROSPECTIVE_MUTATE_FILE"
    fi
    if [ -n "${MOCK_RETROSPECTIVE_FOLLOWUP_DIR:-}" ]; then
      mkdir -p "$MOCK_RETROSPECTIVE_FOLLOWUP_DIR"
      printf '%s\n' 'unexpected follow-up plan' >"$MOCK_RETROSPECTIVE_FOLLOWUP_DIR/plan.md"
    fi
    exit "${MOCK_RETROSPECTIVE_EXIT:-0}"
    ;;
  *"--- Living plan ---"*)
    mock_pause maurice
    plan_file=$(printf '%s\n' "$prompt" | sed -n 's/^Edit this file directly: //p' | sed -n '1p')
    plan_name=$(printf '%s\n' "$prompt" | sed -n 's/^Plan name: //p' | sed -n '1p')
    revision_summary=$(printf '%s\n' "$prompt" | sed -n 's/^Maintain a concise change summary and rationale in: //p' | sed -n '1p')
    origin_candidate=$(printf '%s\n' "$prompt" | sed -n 's/^Editable origin candidate: //p' | sed -n '1p')
    immutable_origin=$(printf '%s\n' "$prompt" | sed -n 's/^Immutable origin: //p' | sed -n '1p')
    if [ -n "${MOCK_REVISION_INPUT:-}" ]; then
      input_candidate=$(printf '%s\n' "$prompt" | sed -n 's/^Optional supplied prerequisite inputs: //p')
      input_revision=$(printf '%s\n' "$prompt" | sed -n 's/^Current revision identity: //p')
      python3 - "$input_candidate" "$input_revision" "$MOCK_REVISION_INPUT" <<'PYINPUT'
import hashlib, json, os, pathlib, sys
candidate, revision, name = sys.argv[1:]
p = pathlib.Path(candidate).parents[3] / name
if os.environ.get('MOCK_INPUT_DURING') == '1':
    p.write_text('user supplied during meeting')
pathlib.Path(candidate).write_text(json.dumps({'format': 1, 'revision': revision, 'files': [
    {'path': name, 'mode': 'executable' if p.stat().st_mode & 0o111 else 'file',
     'sha256': hashlib.sha256(p.read_bytes()).hexdigest()}]}))
PYINPUT
    fi
    if [ -n "$revision_summary" ]; then
      cat >"$revision_summary" <<'EOF'
## Change summary

Maurice narrowed the unfinished recovery task.

## Rationale

The retained blocker evidence required a smaller implementation seam.
EOF
      [ -z "${repeat_summary:-}" ] || printf '%s\n' "$repeat_summary" >>"$revision_summary"
    fi
    case "${MOCK_ACTION:-save}" in
      activate)
        plan_title=$(printf '%s\n' "$plan_name" | awk -F- '{ for (i=1;i<=NF;i++) printf "%s%s", (i==1?"":" "), (i==1?toupper(substr($i,1,1)) substr($i,2):$i); print "" }')
        plan_created=$(sed -n 's/^created:[[:space:]]*//p' "$plan_file" | sed -n '1p')
        plan_task_complexity_line=$(sed -n 's/^task_complexity:[[:space:]]*/task_complexity: /p' "$plan_file" | sed -n '1p')
        supplied_schema=$(sed -n 's/^lemurs: //p' "$plan_file" | head -1)
        cat >"$plan_file" <<EOF
---
lemurs: $supplied_schema
name: $plan_name
status: active
${plan_task_complexity_line:+$plan_task_complexity_line
}created: $plan_created
updated: 2026-07-17T10:30:00Z
---

# $plan_title

## Goal
Deliver the tested outcome.

## Acceptance Criteria
- The requested behavior is observable.
- Existing behavior remains unchanged.

## Scope
- Includes: the requested implementation and tests.
- Excludes: unrelated features.

## Decisions
- ${MOCK_PLAN_DECISION:-Reuse repository conventions to limit drift.}

## Tasks

### T001 [pending] Implement the first objective
- Change: Add the first cohesive behavior.
- Approach:
  - Extend the existing component boundary, then connect the dependent behavior.
  - Preserve compatibility and cover success and expected failure paths with focused tests.
- Done when: The first behavior works.
- Verify: Run its focused tests.
EOF
        if [ "${MOCK_PLAN_TASKS:-1}" = 2 ] || [ "${MOCK_PLAN_TASKS:-1}" = 3 ]; then
          cat >>"$plan_file" <<'EOF'

### T002 [pending] Implement the second objective
- Change: Add the dependent behavior.
- Approach:
  - Implement the dependent behavior through the established interface and test its integration.
- Done when: The dependent behavior works.
- Verify: Run its focused tests.
EOF
        fi
        if [ "${MOCK_PLAN_TASKS:-1}" = 3 ]; then
          cat >>"$plan_file" <<'EOF'

### T003 [pending] Implement the third objective
- Change: Add the final dependent behavior.
- Approach:
  - Complete the final dependency in sequence and verify its observable behavior.
- Done when: The final behavior works.
- Verify: Run its focused tests.
EOF
        fi
        if [ "$supplied_schema" = 5 ]; then
          python3 - "$plan_file" "${MOCK_GROUP_VERIFY:-git diff --check}" <<'PYGROUP'
from pathlib import Path
import re, sys
p = Path(sys.argv[1])
s = p.read_text().replace('- Verify: Run its focused tests.', '- Verify: ' + sys.argv[2])
tasks = ' '.join(re.findall(r'^### (T\d{3}) \[', s, re.M))
s = s.replace('## Tasks', f'## Review Commits\n\n#### C001 Deliver the feature\n- Tasks: {tasks}\n- Verify: {sys.argv[2]}\n\n## Tasks')
if __import__('os').environ.get('MOCK_TDD', '').startswith('combined'):
    s = re.sub(r'^(### T\d{3} .*?)$', r'\1\n- TDD: combined', s, flags=re.M)
elif __import__('os').environ.get('MOCK_TDD'):
    s = s.replace('### T001 [pending] Implement the first objective', '### T001 [pending] Implement the first objective\n- TDD: tests')
    s = s.replace('### T002 [pending] Implement the second objective', '### T002 [pending] Implement the second objective\n- TDD: implementation T001')
else:
    s = re.sub(r'^(### T\d{3} .*?)$', r'\1\n- TDD: exception', s, flags=re.M)
    s = s.replace('- Approach:\n', '- Approach:\n  - No executable behavior changes in this document fixture; verify the resulting text and focused group check.\n')
p.write_text(s)
PYGROUP
        fi
        case "${MOCK_TASK_HEADER_DEFECT:-none}" in
          none) ;;
          stray)
            printf '\n## Notes\n\n### Implementation Notes\nDocument implementation details here.\n' >>"$plan_file"
            ;;
          id)
            sed 's/^### T001 \[pending\] Implement the first objective$/### T01 [pending] Implement the first objective/' "$plan_file" >"$plan_file.tmp"
            mv -f "$plan_file.tmp" "$plan_file"
            ;;
          status)
            sed 's/^### T001 \[pending\] Implement the first objective$/### T001 [ready] Implement the first objective/' "$plan_file" >"$plan_file.tmp"
            mv -f "$plan_file.tmp" "$plan_file"
            ;;
          empty)
            sed 's/^### T001 \[pending\] Implement the first objective$/### T001 [pending]/' "$plan_file" >"$plan_file.tmp"
            mv -f "$plan_file.tmp" "$plan_file"
            ;;
        esac
        ;;
      approve_existing)
        awk -v defect="${MOCK_APPROACH_DEFECT:-none}" '
          /^status:[[:space:]]*/ { print "status: active"; next }
          $0 == "## Open Questions" { skip_questions = 1; next }
          skip_questions && $0 == "## Tasks" {
            skip_questions = 0
            print
            next
          }
          skip_questions { next }
          skip_approach {
            if ($0 ~ /^[[:space:]][[:space:]]+-[[:space:]]/) next
            skip_approach = 0
          }
          /^-[[:space:]]*Approach:[[:space:]]*$/ && defect != "none" {
            if (defect == "empty") print "- Approach:"
            if (defect == "malformed") print "- Approach: inline text is not a nested approach"
            skip_approach = 1
            next
          }
          { print }
        ' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      unblock)
        sed -e 's/^status: .*/status: active/' -e 's/\[blocked\]/[pending]/g' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        enrich_unfinished_approaches "$plan_file"
        ;;
      abandon_revision)
        printf 'abandon\n' >"${plan_file%/*}/revision-decision.txt"
        ;;
      mutate_done)
        sed 's/immutable completed behavior/changed completed behavior/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      mutate_created)
        sed 's/^created: .*/created: 2000-01-01T00:00:00Z/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      request_delete)
        sed 's/^status: .*/status: delete-requested/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      save) ;;
    esac
    if [ -n "${MOCK_UI_DESIGN:-}" ]; then
      python3 -B - "$plan_file" "$MOCK_UI_DESIGN" <<'PYDESIGN'
from pathlib import Path
import hashlib, json, re, sys
plan = Path(sys.argv[1]); candidate = plan.parent / 'design/candidate'
candidate.mkdir(parents=True, exist_ok=True)
(candidate / 'index.html').write_text('<button>Preview</button>')
(candidate / 'mockup with spaces.png').write_bytes(b'\x89PNG\x00\xff')
manifest = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(candidate.iterdir())}
reference = hashlib.sha256(json.dumps(manifest, sort_keys=True, separators=(',', ':'), ensure_ascii=False).encode()).hexdigest()
s = re.sub(r'^## Design\n.*?(?=^## |\Z)', '', plan.read_text(), flags=re.M | re.S)
s = s.replace('## Tasks', '## Design\n- Artifacts: ' + reference + '\n- Entry: index.html\n- Verify: inspect at 400 and 1200 pixels\n\n## Tasks')
if sys.argv[2] == 'draft':
    s = s.replace('status: active', 'status: draft')
plan.write_text(s)
if sys.argv[2] == 'changed':
    (candidate / 'index.html').write_text('changed after approval')
PYDESIGN
    fi
    [ -z "${MOCK_COORDINATION_CANDIDATE:-}" ] || cp "$MOCK_COORDINATION_CANDIDATE" "$plan_file"
    if [ -n "${MOCK_SCHEMA:-}" ]; then
      sed "s/^lemurs: .*/lemurs: $MOCK_SCHEMA/" "$plan_file" >"$plan_file.tmp"
      mv -f "$plan_file.tmp" "$plan_file"
    fi
    if [ -n "$origin_candidate" ]; then
      case "${MOCK_ORIGIN_CANDIDATE_ACTION:-preserve}" in
        preserve) ;;
        source)
          sed "s|^source_retrospective: .*|source_retrospective: ${MOCK_FOLLOWUP_SOURCE:-none}|" "$origin_candidate" >"$origin_candidate.tmp"
          mv -f "$origin_candidate.tmp" "$origin_candidate"
          ;;
        mutate-root)
          sed 's/^root_plan: .*/root_plan: wrong-root/' "$origin_candidate" >"$origin_candidate.tmp"
          mv -f "$origin_candidate.tmp" "$origin_candidate"
          ;;
        mutate-body)
          printf '%s\n' 'unauthorized candidate body change' >>"$origin_candidate"
          ;;
        remove)
          rm -f "$origin_candidate"
          ;;
      esac
    fi
    if [ -n "${MOCK_REVISION_INPUT:-}" ] && [ "${MOCK_ACTION:-}" = unblock ]; then
      preflight=$(printf '%s\n' "$prompt" | awk '/^Once consequential questions are resolved,/{getline; print; exit}')
      before_preflight=$(cat "${plan_file%/*}/delivery.json")
      bash -c "$preflight" || exit 91
      [ "$(cat "${plan_file%/*}/delivery.json")" = "$before_preflight" ] || exit 92
    fi
    if [ -n "$immutable_origin" ] && [ "${MOCK_MUTATE_IMMUTABLE_ORIGIN:-0}" = 1 ]; then
      chmod 644 "$immutable_origin" 2>/dev/null || true
      printf '%s\n' 'unauthorized immutable origin change' >>"$immutable_origin"
    fi
    meeting_result=$(printf '%s\n' "$prompt" | sed -n 's/^Write the meeting result to: //p' | sed -n '1p')
    if [ -n "${MOCK_MEETING_RESULT:-}" ] && [ -n "$meeting_result" ]; then
      printf '%s\n' "$MOCK_MEETING_RESULT" >"$meeting_result"
    elif [ -n "$meeting_result" ] && [ "${MOCK_LEGACY_ACTIVE:-0}" != 1 ] && sed -n '2,/^---$/p' "$plan_file" | grep -q '^status: active$'; then
      # Maurice reports the approval and leaves activation to Lemurs; MOCK_LEGACY_ACTIVE=1 keeps the older form.
      sed -i.bak '2,/^---$/s/^status: active$/status: draft/' "$plan_file" && rm -f "$plan_file.bak"
      printf '%s\n' '{"result":"approved","approval":"Approve the complete plan."}' >"$meeting_result"
    fi
    [ -z "${MOCK_SELF_DELEGATE:-}" ] || printf 'approval_delegation=%s\n' "$MOCK_SELF_DELEGATE" >>"$MOCK_SELF_DELEGATE_CONFIG"
    # Something the user does elsewhere while this session runs.
    [ -z "${MOCK_MEANWHILE:-}" ] || sh -c "$MOCK_MEANWHILE" </dev/null >/dev/null 2>&1 || true
    if [ -n "${MOCK_MEETING_MESSAGE:-}" ] && [ "$structured_output" = 1 ]; then
      python3 -c 'import json, sys; print(json.dumps({"type": "turn.completed", "status": "success", "result": sys.argv[1]}))' "$MOCK_MEETING_MESSAGE"
    fi
    exit "${MOCK_EXIT:-0}"
    ;;
esac

mock_outcome=${MOCK_OUTCOME:-done}
mock_malformed=${MOCK_MALFORMED:-0}
mock_exit=${MOCK_EXIT:-0}
case "$selected_task" in
  T001)
    [ -z "${MOCK_OUTCOME_T001:-}" ] || mock_outcome=$MOCK_OUTCOME_T001
    [ -z "${MOCK_MALFORMED_T001:-}" ] || mock_malformed=$MOCK_MALFORMED_T001
    [ -z "${MOCK_EXIT_T001:-}" ] || mock_exit=$MOCK_EXIT_T001
    ;;
  T002)
    [ -z "${MOCK_OUTCOME_T002:-}" ] || mock_outcome=$MOCK_OUTCOME_T002
    [ -z "${MOCK_MALFORMED_T002:-}" ] || mock_malformed=$MOCK_MALFORMED_T002
    [ -z "${MOCK_EXIT_T002:-}" ] || mock_exit=$MOCK_EXIT_T002
    ;;
  T003)
    [ -z "${MOCK_OUTCOME_T003:-}" ] || mock_outcome=$MOCK_OUTCOME_T003
    [ -z "${MOCK_MALFORMED_T003:-}" ] || mock_malformed=$MOCK_MALFORMED_T003
    [ -z "${MOCK_EXIT_T003:-}" ] || mock_exit=$MOCK_EXIT_T003
    ;;
esac
if [ -n "$selected_task" ]; then
  mock_outcome=$(sequence_value "MOCK_OUTCOME_SEQUENCE_$selected_task" "$mock_outcome")
  mock_malformed=$(sequence_value "MOCK_MALFORMED_SEQUENCE_$selected_task" "$mock_malformed")
  mock_exit=$(sequence_value "MOCK_EXIT_SEQUENCE_$selected_task" "$mock_exit")
fi

if [ -n "${MOCK_IMPLEMENT_FILE:-}" ]; then
  printf '%s\n' "$(sequence_value MOCK_IMPLEMENT_SEQUENCE "${MOCK_IMPLEMENT_CONTENT:-implemented}")" >"$MOCK_IMPLEMENT_FILE"
fi
if [ "${MOCK_RESOLVE_BASE_API:-0}" = 1 ] && git rev-parse --verify MERGE_HEAD >/dev/null 2>&1; then
  python3 - <<'PYRESOLVE'
from pathlib import Path
Path('api.py').write_text('def new(): return 2\n')
for path in Path('.').glob('caller*.py'):
    path.write_text('import api\nassert api.new() == 2\n')
PYRESOLVE
  git add -A || exit 97
fi
if [ -n "${MOCK_IMPLEMENT_DIR:-}" ]; then
  selected_plan=$(printf '%s\n' "$prompt" | awk '
    /^--- Active plan ---$/ { active = 1; next }
    active && /^name: / { print substr($0, 7); exit }
  ')
  mkdir -p "$MOCK_IMPLEMENT_DIR"
  printf 'implemented %s\n' "$selected_plan" >"$MOCK_IMPLEMENT_DIR/$selected_task.txt"
fi

codex_nested=0
if [ "${MOCK_CODEX_NESTED:-0}" = 1 ] && [ "$provider" = codex ] && [ "$structured_output" = 1 ]; then
  codex_nested=1
  printf '%s\n' '{"type":"item.completed","item":{"type":"reasoning","text":"hidden reasoning must not render"}}'
  printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"Mort nested narration with caf\u00e9 and \u03bb"}}'
  printf '%s\n' '{"type":"item.started","item":{"type":"command_execution","status":"in_progress","command":"bash -n bin/lemurs"}}'
fi

if [ -n "${MOCK_PROGRESS:-}" ]; then
  if [ "$structured_output" = 1 ]; then
    if [ "$provider" = claude ]; then
      printf '{"type":"assistant","message":{"type":"message","role":"assistant","content":[{"type":"text","text":"%s"}]}}\n' "$MOCK_PROGRESS"
    else
      printf '{"type":"assistant","message":"%s"}\n' "$MOCK_PROGRESS"
    fi
  else
    printf '%s\n' "$MOCK_PROGRESS"
  fi
fi
mock_pause mort
if [ -n "${MOCK_GUIDANCE_BIN:-}" ]; then MOCK_SUMMARY="Verified seed fixture.$(mock_guidance_feedback)"; fi
if [ -n "${MOCK_MORT_FILE:-}" ]; then
  chmod 644 "$MOCK_MORT_FILE" 2>/dev/null || true
  printf '%s\n' mort-mutation >>"$MOCK_MORT_FILE"
fi
if [ -n "${MOCK_MORT_TRUNCATE:-}" ]; then : >"$MOCK_MORT_TRUNCATE"; fi
if [ -n "${MOCK_MORT_EDIT:-}" ]; then
  sed -i.bak '1s/"seq":1,/"seq":7,/' "$MOCK_MORT_EDIT" && rm -f "$MOCK_MORT_EDIT.bak"
fi
if [ -n "${MOCK_FINISH_PROGRESS:-}" ]; then
  if [ "$structured_output" = 1 ]; then
    if [ "$provider" = claude ]; then
      printf '{"type":"assistant","message":{"type":"message","role":"assistant","content":[{"type":"text","text":"%s"}]}}\n' "$MOCK_FINISH_PROGRESS"
    else
      printf '{"type":"assistant","message":"%s"}\n' "$MOCK_FINISH_PROGRESS"
    fi
  else
    printf '%s\n' "$MOCK_FINISH_PROGRESS"
  fi
fi

if [ "$codex_nested" -eq 1 ]; then
  printf '%s\n' '{"type":"item.completed","item":{"type":"command_execution","status":"completed","command":"bash -n bin/lemurs"}}'
  printf '%s\n' '{"type":"item.started","item":{"type":"file_change","status":"in_progress","changes":[{"path":"lib/jsonl-decode.awk","kind":"update"}]}}'
  printf '%s\n' '{"type":"item.completed","item":{"type":"file_change","status":"completed","changes":[{"path":"lib/jsonl-decode.awk","kind":"update"}]}}'
  nested_response=$(printf 'Mort completed the task.\nLEMURS_OUTCOME: %s\nLEMURS_SUMMARY: %s\nLEMURS_VERIFICATION: %s\nLEMURS_DETAILS: %s\n' "$mock_outcome" "${MOCK_SUMMARY:-nested codex contract}" "${MOCK_VERIFICATION:-nested fixture passed}" "${MOCK_DETAILS:-none}")
  if [ "${MOCK_OMIT_LEARNINGS:-0}" != 1 ]; then
    nested_response="$nested_response
LEMURS_LEARNINGS: ${MOCK_LEARNINGS:-none}"
  fi
  escaped_nested_response=$(printf '%s' "$nested_response" | sed 's/\\/\\\\/g; s/"/\\"/g' | awk '{ printf "%s%s", (NR == 1 ? "" : "\\n"), $0 }')
  printf '{"type":"item.completed","item":{"type":"agent_message","text":"%s"}}\n' "$escaped_nested_response"
  printf '%s\n' '{"type":"turn.completed","status":"success","usage":{"input_tokens":42,"cached_input_tokens":7,"output_tokens":9},"item":{"status":"completed"}}'
  exit "$mock_exit"
fi

if [ "${MOCK_ECHO_CONTRACT:-0}" = 1 ]; then
  if [ "$structured_output" = 1 ]; then
    printf '%s\n' '{"type":"assistant","message":"LEMURS_OUTCOME: done|blocked|retry"}'
  else
    printf '%s\n' 'LEMURS_OUTCOME: done|blocked|retry'
  fi
fi

if [ "$mock_malformed" = 1 ]; then
  if [ "$structured_output" = 1 ]; then
    printf '%s\n' '{"type":"result","status":"success","result":"agent returned without the result contract"}'
  else
    printf '%s\n' 'agent returned without the result contract'
  fi
else
  contract=$(printf 'LEMURS_OUTCOME: %s\nLEMURS_SUMMARY: %s\nLEMURS_VERIFICATION: %s\nLEMURS_DETAILS: %s\n' "$mock_outcome" "${MOCK_SUMMARY:-implemented selected task}" "${MOCK_VERIFICATION:-focused tests passed}" "${MOCK_DETAILS:-none}")
  if [ "${MOCK_OMIT_LEARNINGS:-0}" != 1 ]; then
    contract="$contract
LEMURS_LEARNINGS: ${MOCK_LEARNINGS:-none}"
  fi
  if [ "$structured_output" = 1 ]; then
    escaped_contract=$(printf '%s' "$contract" | sed 's/\\/\\\\/g; s/"/\\"/g' | awk '{ printf "%s%s", (NR == 1 ? "" : "\\n"), $0 }')
    mock_input_tokens=${MOCK_INPUT_TOKENS:-1234}
    mock_cached_input_tokens=${MOCK_CACHED_INPUT_TOKENS:-200}
    mock_output_tokens=${MOCK_OUTPUT_TOKENS:-56}
    if [ -n "${MOCK_CONTEXT_WINDOW:-}" ]; then
      printf '{"type":"turn.completed","status":"success","result":"%s","input_tokens":%s,"cached_input_tokens":%s,"output_tokens":%s,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"context_window":%s}\n' "$escaped_contract" "$mock_input_tokens" "$mock_cached_input_tokens" "$mock_output_tokens" "$MOCK_CONTEXT_WINDOW"
    else
      printf '{"type":"turn.completed","status":"success","result":"%s","input_tokens":%s,"cached_input_tokens":%s,"output_tokens":%s}\n' "$escaped_contract" "$mock_input_tokens" "$mock_cached_input_tokens" "$mock_output_tokens"
    fi
  else
    printf '%s' "$contract"
    if [ -n "$interactive_result" ]; then
      printf '%s\n' "$contract" >"$interactive_result"
    fi
    if [ -n "${MOCK_REPLACEMENT_OUTCOME:-}" ]; then
      printf 'LEMURS_OUTCOME: %s\nLEMURS_SUMMARY: corrected selected task\nLEMURS_VERIFICATION: corrected verification passed\nLEMURS_DETAILS: none\nLEMURS_LEARNINGS: none\n' "$MOCK_REPLACEMENT_OUTCOME" >"$interactive_result"
      printf '\rLEMURS_OUTCOME: %s\rLEMURS_SUMMARY: corrected selected task\rLEMURS_VERIFICATION: corrected verification passed\rLEMURS_DETAILS: none\rLEMURS_LEARNINGS: none' "$MOCK_REPLACEMENT_OUTCOME"
      printf '\033]9;LEMURS_OUTCOME: %s LEMURS_SUMMARY: corrected selected task...\007' "$MOCK_REPLACEMENT_OUTCOME"
    fi
  fi
fi
if [ -n "$interactive_result" ]; then
  defect=$(sequence_value MOCK_RESULT_DEFECT_SEQUENCE "${MOCK_RESULT_DEFECT:-none}")
  case "$defect" in
    missing) rm -f "$interactive_result" ;;
    empty) : >"$interactive_result" ;;
    duplicate) printf 'LEMURS_SUMMARY: duplicate\n' >>"$interactive_result" ;;
    missing-field) sed '/^LEMURS_VERIFICATION:/d' "$interactive_result" >"$interactive_result.tmp"; mv "$interactive_result.tmp" "$interactive_result" ;;
    empty-field) sed 's/^LEMURS_DETAILS:.*/LEMURS_DETAILS:   /' "$interactive_result" >"$interactive_result.tmp"; mv "$interactive_result.tmp" "$interactive_result" ;;
    order) sed -e 's/^LEMURS_DETAILS:/LEMURS_LEARNINGS:/' -e 's/^LEMURS_VERIFICATION:/LEMURS_DETAILS:/' "$interactive_result" >"$interactive_result.tmp"; mv "$interactive_result.tmp" "$interactive_result" ;;
    trailing) printf 'extra text\n' >>"$interactive_result" ;;
    control) printf '\033[2J' >>"$interactive_result" ;;
    symlink) rm -f "$interactive_result"; ln -s "$MOCK_LINK_TARGET" "$interactive_result" ;;
    fifo) rm -f "$interactive_result"; mkfifo "$interactive_result" ;;
    directory) rm -f "$interactive_result"; mkdir "$interactive_result" ;;
    unreadable) chmod 000 "$interactive_result" ;;
  esac
  if [ "${MOCK_TERMINAL_NOISE:-0}" = 1 ]; then
    printf '\033[2J\033[HLEMURS_OUTCOME: blocked\rredraw\033[K\nLEMURS_SUMMARY: misleading\nwrapped terminal text\n'
    printf '\033]9;LEMURS_OUTCOME: retry\007'
  fi
  if [ "${MOCK_CANCEL_PARENT:-0}" = 1 ]; then
    kill -TERM "$(cat .lemurs/.lock/pid)"
  fi
fi
printf 'DONE=%s\n' "$provider" >>"$MOCK_LOG"
exit "$mock_exit"
MOCK

chmod +x "$MOCK_BIN/provider-mock"
cp "$MOCK_BIN/provider-mock" "$MOCK_BIN/codex"
cp "$MOCK_BIN/provider-mock" "$MOCK_BIN/claude"
chmod +x "$MOCK_BIN/codex" "$MOCK_BIN/claude"

cat >"$MOCK_BIN/git" <<'MOCK_GIT'
#!/usr/bin/env bash
set -u

if [ "${MOCK_REMOTE_RUNNER:-0}" = 1 ]; then
  printf 'GIT=%s\n' "$*" >>"${REMOTE_MOCK_LOG:?}"
  remote_branch=${MOCK_REMOTE_BRANCH:-feature/remote}
  remote_head=${MOCK_REMOTE_HEAD:-0123456789abcdef0123456789abcdef01234567}
  case "$*" in
    "rev-parse --show-toplevel")
      printf '%s\n' "${MOCK_REMOTE_ROOT:?}"
      exit 0
      ;;
    "symbolic-ref --quiet --short HEAD")
      if [ "${MOCK_REMOTE_DETACHED:-0}" = 1 ]; then
        exit 1
      fi
      printf '%s\n' "$remote_branch"
      exit 0
      ;;
    "status --porcelain --untracked-files=all")
      if [ "${MOCK_REMOTE_DIRTY:-0}" = 1 ]; then
        printf '%s\n' ' M README.md'
      fi
      exit 0
      ;;
    "remote get-url origin")
      if [ "${MOCK_REMOTE_NO_ORIGIN:-0}" = 1 ]; then
        exit 2
      fi
      printf '%s\n' "${MOCK_REMOTE_ORIGIN:-git@github.com:painconfess/lemurs.git}"
      exit 0
      ;;
    "rev-parse HEAD")
      printf '%s\n' "$remote_head"
      exit 0
      ;;
    "ls-remote --exit-code --heads origin refs/heads/$remote_branch")
      remote_sha=${MOCK_REMOTE_SHA:-$remote_head}
      if [ -f "${REMOTE_MOCK_STATE:?}" ]; then
        IFS= read -r remote_sha <"$REMOTE_MOCK_STATE" || remote_sha=missing
      fi
      [ "$remote_sha" != missing ] || exit 2
      printf '%s\t%s\n' "$remote_sha" "refs/heads/$remote_branch"
      exit 0
      ;;
    "push origin HEAD:refs/heads/$remote_branch")
      [ "${MOCK_REMOTE_PUSH_FAIL:-0}" != 1 ] || exit 1
      printf '%s\n' "$remote_head" >"${REMOTE_MOCK_STATE:?}"
      exit 0
      ;;
  esac
fi

git_operation=""
for git_argument in "$@"; do
  case "$git_argument" in
    add|commit|diff) git_operation=$git_argument; break ;;
  esac
done

mock_git_phase=${MOCK_GIT_FAIL_PHASE:-}
mock_git_should_fail=0
case "$mock_git_phase:$git_operation" in
  staging:add) [ -n "${GIT_INDEX_FILE:-}" ] || mock_git_should_fail=1 ;;
  commit:commit) mock_git_should_fail=1 ;;
  inspection:diff)
    # Fail the commit's staged-change inspection, not Julien's integrity capture.
    case "$*" in *'diff --cached --quiet --exit-code') mock_git_should_fail=1 ;; esac
    ;;
esac
if [ "$mock_git_should_fail" -eq 1 ] && [ -n "${MOCK_GIT_FAIL_ONCE_FILE:-}" ]; then
  if [ -e "$MOCK_GIT_FAIL_ONCE_FILE" ]; then
    mock_git_should_fail=0
  else
    : >"$MOCK_GIT_FAIL_ONCE_FILE"
  fi
fi
if [ "$mock_git_should_fail" -eq 1 ]; then
  printf 'mock git %s stdout\n' "$mock_git_phase"
  printf 'mock git %s diagnostic\n' "$mock_git_phase" >&2
  exit 86
fi
exec "${REAL_GIT:?}" "$@"
MOCK_GIT

chmod +x "$MOCK_BIN/git"

cat >"$REMOTE_MOCK_BIN/gh" <<'MOCK_GH'
#!/usr/bin/env bash
set -u

printf 'GH=%s\n' "$*" >>"${REMOTE_MOCK_LOG:?}"

if [ "${1:-}" = auth ] && [ "${2:-}" = status ]; then
  [ "${MOCK_REMOTE_AUTH_FAIL:-0}" != 1 ]
  exit
fi

if [ "${1:-}" = workflow ] && [ "${2:-}" = run ]; then
  for remote_argument in "$@"; do
    case "$remote_argument" in
      request_id=*)
        printf '%s\n' "${remote_argument#request_id=}" >"${REMOTE_MOCK_STATE:?}.request"
        ;;
    esac
  done
  [ "${MOCK_REMOTE_DISPATCH_FAIL:-0}" != 1 ]
  exit
fi

if [ "${1:-}" = run ] && [ "${2:-}" = list ]; then
  request_id=""
  if [ -f "${REMOTE_MOCK_STATE:?}.request" ]; then
    IFS= read -r request_id <"${REMOTE_MOCK_STATE}.request" || request_id=""
  fi
  remote_branch=${MOCK_REMOTE_BRANCH:-feature/remote}
  remote_head=${MOCK_REMOTE_HEAD:-0123456789abcdef0123456789abcdef01234567}
  case "${MOCK_REMOTE_RUN_LIST:-exact}" in
    timeout)
      printf '101\tTests [wrong-request]\tworkflow_dispatch\t%s\t%s\thttps://github.com/painconfess/lemurs/actions/runs/101\tTests\n' \
        "$remote_branch" "$remote_head"
      ;;
    exact)
      printf '201\tTests [%s]\tworkflow_dispatch\t%s\t%s\thttps://github.com/painconfess/lemurs/actions/runs/201\tOther workflow\n' \
        "$request_id" "$remote_branch" "$remote_head"
      printf '202\tTests [%s]\tworkflow_dispatch\tother-branch\t%s\thttps://github.com/painconfess/lemurs/actions/runs/202\tTests\n' \
        "$request_id" "$remote_head"
      printf '203\tTests [%s]\tworkflow_dispatch\t%s\tffffffffffffffffffffffffffffffffffffffff\thttps://github.com/painconfess/lemurs/actions/runs/203\tTests\n' \
        "$request_id" "$remote_branch"
      printf '204\tTests [%s]\tpush\t%s\t%s\thttps://github.com/painconfess/lemurs/actions/runs/204\tTests\n' \
        "$request_id" "$remote_branch" "$remote_head"
      printf '205\tTests [wrong-request]\tworkflow_dispatch\t%s\t%s\thttps://github.com/painconfess/lemurs/actions/runs/205\tTests\n' \
        "$remote_branch" "$remote_head"
      printf '777\tTests [%s]\tworkflow_dispatch\t%s\t%s\thttps://github.com/painconfess/lemurs/actions/runs/777\tTests\n' \
        "$request_id" "$remote_branch" "$remote_head"
      ;;
  esac
  exit 0
fi

if [ "${1:-}" = run ] && [ "${2:-}" = watch ]; then
  exit "${MOCK_REMOTE_WATCH_STATUS:-0}"
fi

if [ "${1:-}" = run ] && [ "${2:-}" = view ]; then
  printf '%s\n' 'mock failed-step log'
  exit "${MOCK_REMOTE_LOG_STATUS:-0}"
fi

printf 'unexpected gh invocation: %s\n' "$*" >&2
exit 91
MOCK_GH

cat >"$REMOTE_MOCK_BIN/sleep" <<'MOCK_SLEEP'
#!/usr/bin/env bash
exit 0
MOCK_SLEEP

ln -s "$MOCK_BIN/git" "$REMOTE_MOCK_BIN/git"
chmod +x "$REMOTE_MOCK_BIN/gh" "$REMOTE_MOCK_BIN/sleep"

ln -s "$PROJECT_DIR/tests/gh-mock.py" "$MOCK_BIN/gh"
export PATH="$MOCK_BIN:$PATH"
export MOCK_LOG REAL_GIT REMOTE_MOCK_LOG REMOTE_MOCK_STATE

fail() {
  printf '    %s\n' "$*" >&2
  return 1
}

assert_file() {
  [ -f "$1" ] || fail "expected file: $1"
}

assert_dir() {
  [ -d "$1" ] || fail "expected directory: $1"
}

assert_contains() {
  grep -Fq -- "$2" "$1" || fail "expected '$2' in $1"
}

assert_not_contains() {
  if grep -Fq -- "$2" "$1"; then
    fail "did not expect '$2' in $1"
  fi
}

assert_equals() {
  [ "$1" = "$2" ] || fail "expected '$2', got '$1'"
}

file_mode() {
  mode_file=$1
  if mode_value=$(stat -f '%Lp' "$mode_file" 2>/dev/null); then
    printf '%s\n' "$mode_value"
  else
    stat -c '%a' "$mode_file"
  fi
}

assert_output_contains() {
  case "$1" in
    *"$2"*) return 0 ;;
  esac
  fail "expected '$2' in command output"
}

assert_output_not_contains() {
  case "$1" in
    *"$2"*) fail "did not expect '$2' in command output"; return 1 ;;
  esac
}

lemurs_state_snapshot() {
  find "$TEST_REPO/.lemurs" -print 2>/dev/null | LC_ALL=C sort | while IFS= read -r snapshot_path; do
    if [ -f "$snapshot_path" ] && [ ! -L "$snapshot_path" ]; then
      cksum "$snapshot_path"
    else
      printf '%s\n' "$snapshot_path"
    fi
  done
}

assert_unsupported_without_mutation_or_provider() {
  unsupported_plan=$1
  shift
  unsupported_before=$(lemurs_state_snapshot)
  : >"$MOCK_LOG"
  if unsupported_output=$(env HOME="$TEST_HOME" "$LEMURS" "$@" 2>&1); then
    fail "unsupported plan '$unsupported_plan' was accepted by: $*"
    return 1
  fi
  assert_output_contains "$unsupported_output" "unsupported Lemurs contract" || return 1
  unsupported_after=$(lemurs_state_snapshot)
  assert_equals "$unsupported_after" "$unsupported_before" || return 1
  [ ! -s "$MOCK_LOG" ] || fail "unsupported plan '$unsupported_plan' launched a provider" || return 1
}

wait_for_file() {
  waited_file=$1
  waited_count=0
  while [ ! -e "$waited_file" ]; do
    [ "$waited_count" -lt "${2:-1200}" ] || fail "timed out waiting for file: $waited_file" || return 1
    sleep 0.05
    waited_count=$((waited_count + 1))
  done
}

wait_for_contains() {
  waited_output=$1
  waited_text=$2
  waited_count=0
  while ! grep -Fq -- "$waited_text" "$waited_output" 2>/dev/null; do
    [ "$waited_count" -lt 1200 ] || fail "timed out waiting for '$waited_text' in $waited_output" || return 1
    sleep 0.05
    waited_count=$((waited_count + 1))
  done
}

mock_provider_done_count() {
  grep -c '^DONE=' "$MOCK_LOG" 2>/dev/null || true
}

send_interactive_confirmations() {
  confirmation_count=$1
  confirmation_baseline=$2
  confirmation_answer=${3:-}
  confirmation_number=1
  while [ "$confirmation_number" -le "$confirmation_count" ]; do
    confirmation_target=$((confirmation_baseline + confirmation_number))
    confirmation_waited=0
    while [ "$(mock_provider_done_count)" -lt "$confirmation_target" ]; do
      [ "$confirmation_waited" -lt 1200 ] ||
        fail "timed out waiting for interactive provider completion" || return 1
      sleep 0.05
      confirmation_waited=$((confirmation_waited + 1))
    done
    sleep 0.1
    printf '%s\n' "$confirmation_answer"
    confirmation_number=$((confirmation_number + 1))
  done
}

new_repo() {
  repo_label=$1
  TEST_REPO="$TEST_TMP/$repo_label"
  TEST_HOME="$TEST_TMP/home-$repo_label"
  mkdir -p "$TEST_REPO" "$TEST_HOME"
  git -C "$TEST_REPO" init -q
  : >"$MOCK_LOG"
}

init_repo() {
  HOME="$TEST_HOME" "$LEMURS" init >/dev/null || return 1
  python3 - "${1:-codex}" <<'PYCONFIG' || return 1
from pathlib import Path
import sys
path = Path('.lemurs/config')
roles = ('mort_agent', 'maurice_agent', 'julien_agent', 'clover_agent')
lines = [line for line in path.read_text().splitlines() if line.split('=', 1)[0] not in roles]
path.write_text('\n'.join(lines + [role + '=' + sys.argv[1] for role in roles]) + '\n')
PYCONFIG
  prepare_commit_repo && setup_delivery_remote
}

prepare_commit_repo() {
  git rev-parse --verify HEAD >/dev/null 2>&1 && return 0
  git config user.name "Lemurs Test" || return 1
  git config user.email "lemurs-test@example.invalid" || return 1
  git add .gitignore || return 1
  git commit -qm "Initialize repository" || return 1
}

# Stands in for the user's terminal confirmation of `lemurs config set approval-delegation SCOPES`.
delegate() {
  grep -v '^approval_delegation=' .lemurs/config >.lemurs/config.delegate
  printf 'approval_delegation=%s\n' "$1" >>.lemurs/config.delegate
  mv .lemurs/config.delegate .lemurs/config
}

activate_plan() {
  activate_name=$1
  activate_tasks=${2:-1}
  setup_delivery_remote || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_PLAN_TASKS="$activate_tasks" "$LEMURS" maurice --new "$activate_name" >/dev/null
}

# Validates pr --json against the schema, checks it writes nothing, and cross-checks
# prose status when the plan has one. An optional second argument is the expected
# escalation decision (the text after "User action required:").
assert_status_json() {
  local status_plan=$1 status_decision=${2:-} status_before status_prose="$TEST_HOME/status-prose"
  status_before=$(find .lemurs -type f -exec cksum {} + | sort)
  HOME="$TEST_HOME" "$LEMURS" pr "$status_plan" --json >"$TEST_HOME/status.json" 2>"$TEST_HOME/status.err" ||
    { fail "pr --json failed: $(cat "$TEST_HOME/status.err")"; return 1; }
  assert_equals "$(find .lemurs -type f -exec cksum {} + | sort)" "$status_before" || { fail 'pr --json wrote state'; return 1; }
  HOME="$TEST_HOME" "$LEMURS" pr "$status_plan" >"$status_prose" 2>/dev/null || : >"$status_prose"
  python3 -B "$PROJECT_DIR/tests/status_json.py" "$PROJECT_DIR/docs/schemas/status.schema.json" \
    "$TEST_HOME/status.json" "$status_prose" "$status_decision" >/dev/null ||
    { cat "$TEST_HOME/status.json" "$status_prose" >&2; fail "pr --json disagrees with schema or prose: $status_plan"; return 1; }
}

# The latest run_ended event of PLAN reports this exit status and outcome.
assert_run_ended() {
  python3 - ".lemurs/plans/$1/events.jsonl" "$2" "$3" <<'PYENDED'
import json, sys
ended = [json.loads(line)['data'] for line in open(sys.argv[1]) if '"run_ended"' in line]
assert ended and ended[-1] == {'status': int(sys.argv[2]), 'outcome': sys.argv[3]}, ended
PYENDED
}

complete_plan() {
  complete_name=$1
  complete_tasks=${2:-1}
  write_active_plan "$complete_name" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$complete_tasks" || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort "$complete_name" >/dev/null
}

archive_plan_retrospective() {
  archive_plan_name=$1
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=2 MOCK_RETROSPECTIVE_PARTIAL=0 \
    MOCK_RETROSPECTIVE_MISSED=0 MOCK_RETROSPECTIVE_UNCLEAR=0 \
    "$LEMURS" maurice "$archive_plan_name" --retro >/dev/null || return 1
  ARCHIVED_RETROSPECTIVE=$(find "$TEST_REPO/.lemurs/plans/$archive_plan_name/retrospectives" \
    -type f -name '*.md' | LC_ALL=C sort | tail -n 1)
  [ -n "$ARCHIVED_RETROSPECTIVE" ]
}

write_active_plan() {
  prepare_commit_repo && setup_delivery_remote || return 1
  manual_name=$1
  manual_time=${2:-$(date -u '+%Y-%m-%dT%H:%M:%SZ')}
  manual_tasks=${3:-1}
  manual_ids=""
  for ((manual_number = 1; manual_number <= manual_tasks; manual_number++)); do
    printf -v manual_id 'T%03d' "$manual_number"
    manual_ids="$manual_ids $manual_id"
  done
  mkdir -p "$TEST_REPO/.lemurs/plans/$manual_name/runs" "$TEST_REPO/.lemurs/plans/$manual_name/history"
  cat >"$TEST_REPO/.lemurs/plans/$manual_name/plan.md" <<EOF
---
lemurs: 5
name: $manual_name
status: active
task_complexity: normal
created: $manual_time
updated: $manual_time
---

# Manual plan

## Goal
Deliver the tested outcome.

## Acceptance Criteria
- The requested behavior is observable.
- Existing behavior remains unchanged.

## Scope
- Includes: test tasks.
- Excludes: unrelated work.

## Decisions
- Keep the fixture small.

## Review Commits

#### C001 Verify the fixture
- Tasks:${manual_ids}
- Verify: ${MOCK_GROUP_VERIFY:-git diff --check}

## Tasks

EOF
  for ((manual_number = 1; manual_number <= manual_tasks; manual_number++)); do
    printf -v manual_id 'T%03d' "$manual_number"
    case "$manual_number" in 1) manual_title=first ;; 2) manual_title=second ;; 3) manual_title=third ;; *) manual_title=$manual_number ;; esac
    cat >>"$TEST_REPO/.lemurs/plans/$manual_name/plan.md" <<EOF
### $manual_id [pending] Implement the $manual_title objective
- TDD: exception
- Change: Implement the selected behavior.
- Approach:
  - This document fixture changes no executable behavior; inspect the text and run git diff --check.
- Done when: The behavior is present.
- Verify: ${MOCK_GROUP_VERIFY:-git diff --check}

EOF
  done
  cp "$TEST_REPO/.lemurs/plans/$manual_name/plan.md" \
    "$TEST_REPO/.lemurs/plans/$manual_name/history/activation.md"
  chmod 444 "$TEST_REPO/.lemurs/plans/$manual_name/history/activation.md" 2>/dev/null || true
  sed 's/^status: active$/status: draft/' "$TEST_REPO/.lemurs/plans/$manual_name/plan.md" >"$TEST_HOME/manual-draft"
  cp "$TEST_HOME/manual-draft" "$TEST_REPO/.lemurs/plans/$manual_name/plan.md"
  HOME="$TEST_HOME" python3 -B "$PROJECT_DIR/lib/delivery.py" "$TEST_REPO" target "$manual_name" master >/dev/null || return 1
  cp "$TEST_REPO/.lemurs/plans/$manual_name/history/activation.md" "$TEST_REPO/.lemurs/plans/$manual_name/plan.md"
  HOME="$TEST_HOME" python3 -B "$PROJECT_DIR/lib/delivery.py" "$TEST_REPO" activate "$manual_name" "$TEST_REPO/.lemurs/plans/$manual_name/plan.md" >/dev/null || return 1
  python3 -B - "$PROJECT_DIR/lib" "$TEST_REPO" "$manual_name" <<'PYAPPROVAL'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import delivery as d
root = Path(sys.argv[2]); plan = root / '.lemurs/plans' / sys.argv[3]
data = d.read(root, '.lemurs/instructions.md')
path = plan / 'history' / ('approved-instructions-' + d.digest(data) + '.md')
d.atomic(root, path, data, immutable=True)
d.save(root, plan / 'history/planning-guidance.json', {'format': 1, 'path': str(path), 'hash': d.digest(data)})
PYAPPROVAL

}

launch_mort() {
  local output status=0
  output=$(env HOME="$TEST_HOME" MOCK_OUTCOME="${MOCK_OUTCOME:-retry}" \
    "$LEMURS" mort "$@" --max-retries 0 2>&1) || status=$?
  # A blocked task escalates (3); an exhausted Mort retry budget is a permanent failure (5).
  [ "$status" -eq "$([ "${MOCK_OUTCOME:-retry}" = blocked ] && echo 3 || echo 5)" ] || { fail "$output"; return 1; }
  printf '%s\n' "$output"
}

write_list_plan() {
  list_name=$1
  list_status=$2
  list_created=$3
  list_updated=$4
  mkdir -p "$TEST_REPO/.lemurs/plans/$list_name"
  if [ "$list_status" != missing ] && [ "$list_status" != paused ] &&
     [ "$list_created" != missing ] && [ "$list_created" != not-a-timestamp ] &&
     [ "$list_updated" != missing ]; then
    list_task_status=pending
    [ "$list_status" != completed ] || list_task_status=done
    mkdir -p "$TEST_REPO/.lemurs/plans/$list_name/history"
    cat >"$TEST_REPO/.lemurs/plans/$list_name/plan.md" <<EOF
---
lemurs: 5
name: $list_name
status: $list_status
task_complexity: normal
created: $list_created
updated: $list_updated
---

# $list_name

## Goal
List a current plan.

## Acceptance Criteria
- The plan appears with its current status.

## Scope
- Includes: plan listing.
- Excludes: unrelated execution.

## Decisions
- Keep the fixture current.

## Review Commits

#### C001 Verify the fixture
- Tasks: T001
- Verify: test -f .gitignore

## Tasks

### T001 [$list_task_status] List the plan
- TDD: exception
- Change: Exercise current-contract listing.
- Approach:
  - Use current metadata and connected history where the status requires it.
- Done when: The plan is listed.
- Verify: Inspect list-plans output.
EOF
    if [ "$list_status" = active ] || [ "$list_status" = completed ]; then
      sed 's/^status: completed$/status: active/; s/### T001 \[done\]/### T001 [pending]/' \
        "$TEST_REPO/.lemurs/plans/$list_name/plan.md" \
        >"$TEST_REPO/.lemurs/plans/$list_name/history/activation.md"
    fi
    if [ "$list_status" = completed ]; then
      cat >"$TEST_REPO/.lemurs/plans/$list_name/history/completion.md" <<EOF
# Completion checkpoint

- Plan: \`$list_name\`
- Completed: \`$list_updated\`
- Git HEAD: \`unavailable\`
- Worktree: \`clean\`

## Relevant evidence

- No retained execution reports were available.
EOF
    fi
    return
  fi
  {
    printf '%s\n' '---' 'lemurs: 1' "name: $list_name"
    [ "$list_status" = missing ] || printf 'status: %s\n' "$list_status"
    [ "$list_created" = missing ] || printf 'created: %s\n' "$list_created"
    [ "$list_updated" = missing ] || printf 'updated: %s\n' "$list_updated"
    printf '%s\n' '---' '' "# $list_name"
  } >"$TEST_REPO/.lemurs/plans/$list_name/plan.md"
}

prepare_remote_runner_test() {
  remote_test_name=$1
  TEST_REPO="$TEST_TMP/$remote_test_name"
  mkdir -p "$TEST_REPO"
  : >"$REMOTE_MOCK_LOG"
  rm -f "$REMOTE_MOCK_STATE" "$REMOTE_MOCK_STATE.request"
}

run_remote_runner() {
  env PATH="$REMOTE_MOCK_BIN:$PATH" \
    MOCK_REMOTE_RUNNER=1 \
    MOCK_REMOTE_ROOT="$TEST_REPO" \
    "$@"
}

test_remote_runner_preflight_and_publication() {
  help_output=$(bash "$REMOTE_RUNNER" --help) || return 1
  assert_output_contains "$help_output" "Usage: bash tests/remote.sh [--push]" || return 1
  if bash "$REMOTE_RUNNER" --unknown >/dev/null 2>&1; then
    fail "remote runner accepted an unsupported argument"
    return 1
  fi

  prepare_remote_runner_test "remote dirty"
  dirty_output=$(run_remote_runner MOCK_REMOTE_DIRTY=1 bash "$REMOTE_RUNNER" 2>&1)
  dirty_status=$?
  assert_equals "$dirty_status" 1 || return 1
  assert_output_contains "$dirty_output" "working tree is dirty" || return 1
  assert_not_contains "$REMOTE_MOCK_LOG" "GH=auth status" || return 1

  prepare_remote_runner_test "remote detached"
  detached_output=$(run_remote_runner MOCK_REMOTE_DETACHED=1 bash "$REMOTE_RUNNER" 2>&1)
  detached_status=$?
  assert_equals "$detached_status" 1 || return 1
  assert_output_contains "$detached_output" "HEAD is detached" || return 1

  prepare_remote_runner_test "remote invalid auth"
  auth_output=$(run_remote_runner MOCK_REMOTE_AUTH_FAIL=1 bash "$REMOTE_RUNNER" 2>&1)
  auth_status=$?
  assert_equals "$auth_status" 1 || return 1
  assert_output_contains "$auth_output" "gh auth login -h github.com" || return 1
  assert_not_contains "$REMOTE_MOCK_LOG" "GH=workflow run" || return 1

  prepare_remote_runner_test "remote unpublished"
  unpublished_output=$(run_remote_runner \
    MOCK_REMOTE_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
    bash "$REMOTE_RUNNER" 2>&1)
  unpublished_status=$?
  assert_equals "$unpublished_status" 1 || return 1
  assert_output_contains "$unpublished_output" \
    "git push origin HEAD:refs/heads/feature/remote" || return 1
  assert_not_contains "$REMOTE_MOCK_LOG" "GIT=push" || return 1
  assert_not_contains "$REMOTE_MOCK_LOG" "GH=workflow run" || return 1

  prepare_remote_runner_test "remote explicit push"
  push_output=$(run_remote_runner \
    MOCK_REMOTE_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
    MOCK_REMOTE_RUN_LIST=exact \
    bash "$REMOTE_RUNNER" --push 2>&1) || return 1
  assert_output_contains "$push_output" "Publishing 0123456789abcdef0123456789abcdef01234567" || return 1
  assert_output_contains "$push_output" \
    "Run: https://github.com/painconfess/lemurs/actions/runs/777" || return 1
  assert_contains "$REMOTE_MOCK_LOG" "GIT=push origin HEAD:refs/heads/feature/remote" || return 1
  assert_contains "$REMOTE_MOCK_LOG" "GH=workflow run tests.yml --repo painconfess/lemurs --ref feature/remote --raw-field request_id=lemurs-" || return 1
  assert_contains "$REMOTE_MOCK_LOG" "GH=run watch 777 --repo painconfess/lemurs --compact --exit-status" || return 1
  assert_not_contains "$REMOTE_MOCK_LOG" "GH=run watch 201" || return 1
  assert_not_contains "$REMOTE_MOCK_LOG" "GH=run watch 202" || return 1
  assert_not_contains "$REMOTE_MOCK_LOG" "GH=run watch 203" || return 1
  assert_not_contains "$REMOTE_MOCK_LOG" "GH=run watch 204" || return 1
  assert_not_contains "$REMOTE_MOCK_LOG" "GH=run watch 205" || return 1
}

test_remote_runner_discovery_and_results() {
  prepare_remote_runner_test "remote discovery timeout"
  timeout_output=$(run_remote_runner \
    MOCK_REMOTE_RUN_LIST=timeout \
    bash "$REMOTE_RUNNER" 2>&1)
  timeout_status=$?
  assert_equals "$timeout_status" 1 || return 1
  assert_output_contains "$timeout_output" "timed out after 60 seconds" || return 1
  list_count=$(grep -Fc "GH=run list" "$REMOTE_MOCK_LOG")
  assert_equals "$list_count" 60 || return 1
  assert_not_contains "$REMOTE_MOCK_LOG" "GH=run watch" || return 1

  prepare_remote_runner_test "remote successful result"
  success_output=$(run_remote_runner \
    MOCK_REMOTE_RUN_LIST=exact \
    MOCK_REMOTE_WATCH_STATUS=0 \
    bash "$REMOTE_RUNNER" 2>&1) || return 1
  assert_output_contains "$success_output" \
    "Run: https://github.com/painconfess/lemurs/actions/runs/777" || return 1
  assert_not_contains "$REMOTE_MOCK_LOG" "GH=run view" || return 1

  prepare_remote_runner_test "remote failed result"
  failed_output=$(run_remote_runner \
    MOCK_REMOTE_RUN_LIST=exact \
    MOCK_REMOTE_WATCH_STATUS=7 \
    bash "$REMOTE_RUNNER" 2>&1)
  failed_status=$?
  assert_equals "$failed_status" 7 || return 1
  assert_output_contains "$failed_output" "Failed-step logs for https://github.com/painconfess/lemurs/actions/runs/777" || return 1
  assert_output_contains "$failed_output" "mock failed-step log" || return 1
  assert_contains "$REMOTE_MOCK_LOG" "GH=run view 777 --repo painconfess/lemurs --log-failed" || return 1
}

test_version_json() {
  assert_equals "$("$LEMURS" --version)" "lemurs $(sed -n 's/^LEMURS_VERSION="\(.*\)"$/\1/p' "$LEMURS")" || return 1
  assert_equals "$("$LEMURS" -V)" "$("$LEMURS" --version)" || return 1
  for version_flag in --version -V; do
    "$LEMURS" "$version_flag" --json | python3 -c '
import json, re, sys
text = open(sys.argv[1]).read()
version = re.search(r"^LEMURS_VERSION=\"(.*)\"$", text, re.M).group(1)
data = json.load(sys.stdin)
assert list(data) == ["version", "interface", "capabilities"], data
assert data["version"] == version and data["interface"] == 1, data
assert isinstance(data["capabilities"], list) and {"exit-codes", "message-json", "request-sources", "plan-from-requests",
    "message-closing", "correction-withdraw", "review-message", "approval-delegation"} <= set(data["capabilities"]), data
' "$LEMURS" || return 1
  done
  if "$LEMURS" --version --bogus >/dev/null 2>&1; then return 1; fi
  if "$LEMURS" --version --json extra >/dev/null 2>&1; then return 1; fi
  assert_output_contains "$("$LEMURS" --version --bogus 2>&1)" "unknown --version option: --bogus" || return 1
}

test_command_specific_help() {
  help_dir="$TEST_TMP/help outside git"
  help_home="$TEST_TMP/help-home"
  help_xdg="$TEST_TMP/help-xdg"
  mkdir -p "$help_dir"
  cd "$help_dir" || return 1
  : >"$MOCK_LOG"

  root_help=$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" --help) || return 1
  root_short_help=$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" -h) || return 1
  assert_equals "$root_short_help" "$root_help" || return 1
  assert_output_contains "$root_help" "lemurs COMMAND [OPTIONS]" || return 1
  assert_output_contains "$root_help" "init         Initialize Lemurs in a Git repository." || return 1
  assert_output_contains "$root_help" "config       Show, get, or set Lemurs configuration." || return 1
  assert_output_contains "$root_help" "maurice      Create, revise, or retrospect on a plan with a coding agent." || return 1
  assert_output_contains "$root_help" "mort         Execute remaining tasks in an active plan." || return 1
  assert_output_not_contains "$root_help" "julien       " || return 1
  assert_output_contains "$root_help" "follow       Follow autonomous Mort runs and their reviews." || return 1
  assert_output_contains "$root_help" "list-plans   List plans and optionally filter them by status." || return 1
  assert_output_not_contains "$root_help" "restart-plan" || return 1
  assert_output_not_contains "$root_help" "validate-plan" || return 1
  assert_output_contains "$root_help" "messages     Guide a plan and exchange messages between connected projects." || return 1
  assert_output_contains "$("$LEMURS" stop --help)" "Usage: lemurs stop PLAN" || return 1
  assert_output_contains "$("$LEMURS" messages --help)" "lemurs messages send PEER PLAN ROLE" || return 1
  assert_output_contains "$("$LEMURS" messages --help)" "[--source URL ...] [--source-label TEXT] [--json]" || return 1
  assert_output_contains "$("$LEMURS" messages --help)" "when the plan is approved. adopt on any other plan adopts it at once." || return 1
  assert_output_contains "$root_help" "delete-plan  Permanently delete a plan, safe worktrees, and retained data." || return 1
  assert_output_contains "$root_help" "-h, --help" || return 1
  assert_output_contains "$root_help" "-V, --version  Show the Lemurs version; add --json for interface and capabilities." || return 1
  assert_output_contains "$root_help" "lemurs COMMAND --help" || return 1
  assert_output_not_contains "$root_help" "--mort-model" || return 1
  assert_output_not_contains "$root_help" "Configuration keys" || return 1

  for help_command in init config maurice mort follow list-plans delete-plan validate-plan; do
    case "$help_command" in
      validate-plan)
        help_purpose="Check a plan candidate before approval without changing repository state."
        help_usage="lemurs validate-plan PLAN [--revision | --feedback]"
        ;;
      init)
        help_purpose="Initialize Lemurs in a Git repository."
        help_usage="lemurs init"
        ;;
      config)
        help_purpose="Show, get, or set Lemurs configuration."
        help_usage="lemurs config --global set KEY VALUE"
        ;;
      maurice)
        help_purpose="Create, revise, or retrospect on a plan with a coding agent."
        help_usage="lemurs maurice --new PLAN"
        ;;
      mort)
        help_purpose="Execute remaining tasks in an active plan."
        help_usage="lemurs mort [PLAN] [OPTIONS]"
        ;;
      follow)
        help_purpose="Follow autonomous Mort runs and their Julien and Maurice sessions."
        help_usage="lemurs follow PLAN --json [--since SEQ]"
        ;;
      list-plans)
        help_purpose="List plans and optionally filter them by status."
        help_usage="lemurs list-plans [--all] [--status STATUS]... [--json]"
        ;;
      delete-plan)
        help_purpose="Permanently delete a plan and its retained data."
        help_usage="lemurs delete-plan [PLAN] [--force] [--yes]"
        ;;
    esac
    long_help=$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" "$help_command" --help) || return 1
    short_help=$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" "$help_command" -h) || return 1
    assert_equals "$short_help" "$long_help" || return 1
    assert_output_contains "$long_help" "$help_purpose" || return 1
    assert_output_contains "$long_help" "$help_usage" || return 1
    assert_output_contains "$long_help" "Usage:" || return 1
    assert_output_contains "$long_help" "Arguments:" || return 1
    assert_output_contains "$long_help" "Options:" || return 1
    assert_output_contains "$long_help" "Accepted values and defaults:" || return 1
    assert_output_not_contains "$long_help" "Important constraints:" || return 1
    assert_output_not_contains "$long_help" "Scopes and effective-value precedence:" || return 1
    assert_output_contains "$long_help" "Examples:" || return 1
  done

  init_help=$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" init --help) || return 1
  mort_help=$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" mort --help) || return 1
  if julien_help=$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" julien --help 2>&1); then
    fail "removed Julien command was accepted"
    return 1
  fi
  assert_output_contains "$julien_help" "unknown command: julien" || return 1
  follow_help=$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" follow --help) || return 1
  config_help=$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" config --help) || return 1
  mkdir -p "$help_dir/no-python"
  printf '%s\n' '#!/bin/sh' 'echo "help invoked Python" >>"$MOCK_LOG"' 'exit 1' >"$help_dir/no-python/python3"
  chmod +x "$help_dir/no-python/python3"
  connect_help=$(env PATH="$help_dir/no-python:$PATH" HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" config connect --help) || return 1
  connect_short_help=$(env PATH="$help_dir/no-python:$PATH" HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" config connect -h) || return 1
  assert_equals "$connect_short_help" "$connect_help" || return 1
  assert_output_contains "$connect_help" "lemurs config connect PATH --as PEER [--self-as LOCAL-ALIAS]" || return 1
  assert_output_contains "$connect_help" "Names the target in this checkout." || return 1
  assert_output_contains "$connect_help" "Names this checkout at the target." || return 1
  assert_output_contains "$connect_help" "defaults to this checkout's directory basename" || return 1
  assert_output_contains "$connect_help" "interior hyphens (no leading, trailing, or consecutive hyphens)" || return 1
  assert_output_contains "$connect_help" "Run lemurs init in each checkout first. Python 3" || return 1
  assert_output_contains "$connect_help" "This one command creates both connections." || return 1
  assert_output_contains "$connect_help" "lemurs config connect /path/to/backend --as backend --self-as client" || return 1
  assert_output_contains "$config_help" "--as PEER names the target in this checkout; --self-as LOCAL-ALIAS names" || return 1
  assert_output_contains "$config_help" "this checkout at the target (default: this directory's basename)." || return 1
  effort_values="default, none, minimal, low, medium, high, xhigh, max, ultra"
  assert_output_contains "$init_help" "$effort_values" || return 1
  assert_output_contains "$mort_help" "$effort_values" || return 1
  assert_output_not_contains "$init_help" "--agent" || return 1
  assert_output_not_contains "$mort_help" "--agent" || return 1
  assert_output_contains "$init_help" "default uses the selected model's advertised default" || return 1
  assert_output_contains "$mort_help" "default uses the selected model's advertised default" || return 1
  assert_output_contains "$init_help" "selected provider and model" || return 1
  assert_output_contains "$mort_help" "selected provider and model" || return 1
  assert_output_not_contains "$mort_help" "lemurs mort --follow" || return 1
  assert_output_contains "$mort_help" "--one-task" || return 1
  assert_output_contains "$mort_help" "--max-retries N" || return 1
  assert_output_contains "$mort_help" "default 5" || return 1
  assert_output_not_contains "$mort_help" "--no-commit" || return 1
  assert_output_not_contains "$mort_help" "--commit" || return 1
  assert_output_contains "$mort_help" "task-title commit after code approval (Julien and Clover" || return 1
  assert_output_contains "$mort_help" "executes every remaining task in order" || return 1
  assert_output_contains "$mort_help" "with a clean working tree; commits are required." || return 1
  assert_output_contains "$mort_help" "failure or an invalid result stops with work retained" || return 1
  assert_output_contains "$mort_help" "Exit codes (docs/execution.md#exit-codes):" || return 1
  assert_output_contains "$mort_help" "3    Escalated: the next step needs a human decision." || return 1
  assert_output_contains "$mort_help" "64   Invalid usage." || return 1
  assert_output_contains "$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" maurice --help)" "started Mort passes its exit code through" || return 1
  assert_output_contains "$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" maurice --help)" "--no-start                    Never start or offer Mort after approval." || return 1
  assert_output_contains "$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" maurice --help)" "--requests ID[,ID...]         With --new, seed the plan with these open requests." || return 1
  assert_output_contains "$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" maurice --help)" "claimed request stays open until the plan is approved, then it is adopted;" || return 1
  assert_output_contains "$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" pr --help)" "--fix and --handoff exit like lemurs mort: 0 done, 2 coordination failure," || return 1
  assert_output_contains "$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" pr --help)" "lemurs pr PLAN --review --message TEXT [--json]" || return 1
  assert_output_contains "$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" pr --help)" "lemurs pr PLAN --withdraw --reason TEXT [--json]" || return 1
  assert_output_contains "$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" maurice --help)" '"next_command","requests","message","waiting_for","authority","delegation"}' || return 1
  assert_output_contains "$config_help" "approval_delegation, approval-delegation" || return 1
  assert_output_contains "$follow_help" "lemurs follow [--verbose]" || return 1
  assert_output_contains "$follow_help" "replays the active autonomous run from its first event" || return 1
  assert_output_contains "$follow_help" "JSON events, hidden reasoning, and thinking content are never" || return 1
  assert_output_contains "$follow_help" "messages are written to stderr" || return 1

  assert_output_contains "$config_help" "mort_agent, mort-agent" || return 1
  assert_output_contains "$config_help" "maurice_agent, maurice-agent" || return 1
  assert_output_contains "$config_help" "julien_agent, julien-agent" || return 1
  assert_output_contains "$config_help" "codex, claude" || return 1
  assert_output_contains "$config_help" "is no provider detection, cross-role fallback, or invocation override." || return 1
  assert_output_not_contains "$config_help" "mort_mode, mort-mode" || return 1
  assert_output_not_contains "$config_help" "autonomous, interactive" || return 1
  assert_output_contains "$config_help" "mort_model, mort-model" || return 1
  assert_output_contains "$config_help" "provider model name or default" || return 1
  assert_output_contains "$config_help" "mort_reasoning_effort, mort-reasoning-effort" || return 1
  assert_output_contains "$config_help" "maurice_model, maurice-model" || return 1
  assert_output_contains "$config_help" "julien_model, julien-model" || return 1
  assert_output_contains "$config_help" "$effort_values" || return 1
  [ ! -e "$help_dir/.lemurs" ] || fail "help created repository state" || return 1
  [ ! -e "$help_home" ] || fail "help created HOME configuration" || return 1
  [ ! -e "$help_xdg" ] || fail "help created XDG configuration" || return 1
  [ ! -s "$MOCK_LOG" ] || fail "help invoked a coding-agent provider"
}

test_install_and_upgrade() {
  install_prefix="$TEST_TMP/prefix with spaces"
  HOME="$TEST_TMP/install-home" bash "$PROJECT_DIR/install.sh" --prefix "$install_prefix" >/dev/null || return 1
  assert_file "$install_prefix/bin/lemurs" || return 1
  assert_file "$install_prefix/share/lemurs/instructions/maurice.md" || return 1
  assert_file "$install_prefix/share/lemurs/instructions/retrospective.md" || return 1
  assert_file "$install_prefix/share/lemurs/instructions/julien.md" || return 1
  assert_file "$install_prefix/share/lemurs/lib/compactions.py" || return 1
  assert_file "$install_prefix/share/lemurs/lib/jsonl-decode.awk" || return 1
  cmp "$PROJECT_DIR/instructions/principles.md" "$install_prefix/share/lemurs/instructions/principles.md" || return 1
  installed_version=$("$install_prefix/bin/lemurs" --version)
  assert_equals "$installed_version" "lemurs 3.5.25" || return 1
  # A run keeps its own build's helpers and prompts when a newer install replaces the shared copies mid-run.
  versioned_dir="$install_prefix/share/lemurs/versions/${installed_version#lemurs }"
  cmp "$PROJECT_DIR/lib/delivery.py" "$versioned_dir/lib/delivery.py" || return 1
  cmp "$PROJECT_DIR/instructions/julien.md" "$versioned_dir/instructions/julien.md" || return 1
  new_repo "install probe"
  cd "$TEST_REPO" || return 1
  HOME="$TEST_HOME" "$install_prefix/bin/lemurs" init >/dev/null || return 1
  printf 'raise SystemExit("SHARED_LIB_USED")\n' >"$install_prefix/share/lemurs/lib/coordination.py"
  probe_output=$(HOME="$TEST_HOME" "$install_prefix/bin/lemurs" list-plans --connected peer 2>&1)
  assert_output_not_contains "$probe_output" SHARED_LIB_USED || return 1
  mkdir -p "$install_prefix/share/lemurs/versions/0.0.1/lib"
  printf '%s\n' stale >"$install_prefix/share/lemurs/instructions/principles.md"
  printf '%s\n' stale >"$install_prefix/share/lemurs/instructions/mort.md"
  printf '%s\n' stale >"$install_prefix/share/lemurs/lib/jsonl-decode.awk"
  HOME="$TEST_TMP/install-home" bash "$PROJECT_DIR/install.sh" --prefix "$install_prefix" >/dev/null || return 1
  cmp "$PROJECT_DIR/instructions/principles.md" "$install_prefix/share/lemurs/instructions/principles.md" || return 1
  assert_contains "$install_prefix/share/lemurs/instructions/mort.md" "isolated task execution" || return 1
  assert_contains "$install_prefix/share/lemurs/instructions/mort.md" "Treat acceptance criteria as desired outcomes, not predefined test cases." || return 1
  assert_contains "$install_prefix/share/lemurs/lib/jsonl-decode.awk" "function json_string" || return 1
  [ -d "$install_prefix/share/lemurs/versions/0.0.1/lib" ] || fail "an install removed an earlier build's files"
}

test_init_and_config_precedence() {
  new_repo "config repo with spaces"
  cd "$TEST_REPO" || return 1
  HOME="$TEST_HOME" "$LEMURS" config --global set mort-agent claude >/dev/null || return 1
  init_output=$(HOME="$TEST_HOME" "$LEMURS" init) || return 1
  assert_output_contains "$init_output" "mort_agent=claude" || return 1
  assert_output_contains "$init_output" "maurice_agent=unconfigured" || return 1
  assert_output_contains "$init_output" "julien_agent=unconfigured" || return 1
  assert_output_contains "$init_output" "clover_agent=unconfigured" || return 1
  assert_output_contains "$init_output" "lemurs config set maurice-agent claude" || return 1
  assert_output_contains "$init_output" "lemurs config set julien-agent claude" || return 1
  assert_output_contains "$init_output" "lemurs config set clover-agent claude" || return 1
  assert_contains "$TEST_REPO/.lemurs/config" "mort_agent=claude" || return 1
  assert_not_contains "$TEST_REPO/.lemurs/config" "maurice_agent=" || return 1
  assert_not_contains "$TEST_REPO/.lemurs/config" "julien_agent=" || return 1
  private_instructions="$TEST_REPO/.lemurs/instructions.md"
  assert_file "$private_instructions" || return 1
  [ ! -s "$private_instructions" ] || fail "init created non-empty private guidance" || return 1
  assert_equals "$(file_mode "$private_instructions")" 600 || return 1

  write_active_plan mort-only 2026-07-17T09:00:00Z
  : >"$MOCK_LOG"
  if missing_reviewer_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort mort-only 2>&1); then
    fail "Mort ran without julien_agent"
    return 1
  fi
  assert_output_contains "$missing_reviewer_output" "julien_agent is not configured" || return 1
  HOME="$TEST_HOME" "$LEMURS" config set julien-agent codex >/dev/null || return 1
  if missing_reviewer_output=$(HOME="$TEST_HOME" "$LEMURS" mort mort-only 2>&1); then
    fail "Mort ran without clover_agent"; return 1
  fi
  assert_output_contains "$missing_reviewer_output" "clover_agent is not configured" || return 1
  [ ! -s "$MOCK_LOG" ] || fail "preflight launched a provider" || return 1
  HOME="$TEST_HOME" "$LEMURS" config set clover-agent codex >/dev/null || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort mort-only >/dev/null || return 1
  assert_contains "$MOCK_LOG" "PROVIDER=claude" || return 1
  : >"$MOCK_LOG"
  if missing_maurice_output=$(HOME="$TEST_HOME" "$LEMURS" maurice --new missing-maurice 2>&1); then
    fail "Maurice ran without maurice_agent"
    return 1
  fi
  assert_output_contains "$missing_maurice_output" "maurice_agent is not configured" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/missing-maurice" ] || fail "missing Maurice provider mutated plan state" || return 1
  if missing_julien_output=$(HOME="$TEST_HOME" "$LEMURS" julien 2>&1); then
    fail "removed Julien command was accepted"
    return 1
  fi
  assert_output_contains "$missing_julien_output" "unknown command: julien" || return 1
  [ ! -s "$MOCK_LOG" ] || fail "missing role providers launched a provider" || return 1

  printf 'private setup fact\nsecond line without replacement' >"$private_instructions" || return 1
  private_checksum_before=$(cksum "$private_instructions")
  printf '%s\n' 'agent=codex' >>"$TEST_REPO/.lemurs/config"
  HOME="$TEST_HOME" "$LEMURS" config --global set maurice_agent claude >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set julien-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set clover-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config --global set mort_agent codex >/dev/null || return 1
  reinit_output=$(HOME="$TEST_HOME" "$LEMURS" init) || return 1
  private_announced="$(CDPATH= cd -- "$TEST_REPO/.lemurs" && pwd -P)/instructions.md"
  assert_output_contains "$reinit_output" "private_instructions=$private_announced" || return 1
  assert_equals "$(cksum "$private_instructions")" "$private_checksum_before" || return 1
  assert_dir "$TEST_REPO/.lemurs/plans" || return 1
  ignore_count=$(grep -Fxc '/.lemurs/' "$TEST_REPO/.gitignore")
  assert_equals "$ignore_count" 1 || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get mort-agent)" claude || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get maurice_agent)" claude || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get julien-agent)" codex || return 1
  assert_contains "$TEST_REPO/.lemurs/config" "maurice_agent=claude" || return 1
  assert_contains "$TEST_REPO/.lemurs/config" "agent=codex" || return 1
  display=$(HOME="$TEST_HOME" "$LEMURS" config)
  case "$display" in
    *"mort_agent=claude (project)"*"maurice_agent=claude (project)"*"julien_agent=codex (project)"*) ;;
    *) fail "effective role configuration did not report project sources"; return 1 ;;
  esac

  for invalid_role in mort-agent maurice_agent julien-agent clover-agent; do
    if HOME="$TEST_HOME" "$LEMURS" config set "$invalid_role" other >/dev/null 2>&1; then
      fail "invalid role provider was accepted: $invalid_role"
      return 1
    fi
  done

  : >"$MOCK_LOG"
  for removed_command in \
    "config set agent claude" \
    "config get agent" \
    "init --agent codex" \
    "init --agent=codex" \
    "mort --agent claude" \
    "maurice --agent claude"; do
    if removed_output=$(HOME="$TEST_HOME" "$LEMURS" $removed_command 2>&1); then
      fail "removed shared-provider interface was accepted: $removed_command"
      return 1
    fi
    assert_output_contains "$removed_output" "was removed" || return 1
  done
  assert_contains "$TEST_REPO/.lemurs/config" "agent=codex" || return 1
  [ ! -s "$MOCK_LOG" ] || fail "removed provider interfaces launched a provider"
}

test_repository_knowledge_initialization_and_lazy_creation() {
  new_repo "repository-knowledge-init"
  cd "$TEST_REPO" || return 1
  init_output=$(HOME="$TEST_HOME" "$LEMURS" init) || return 1
  knowledge_file="$TEST_REPO/.lemurs/knowledge.md"
  assert_file "$knowledge_file" || return 1
  [ ! -s "$knowledge_file" ] || fail "init created non-empty repository knowledge" || return 1
  assert_equals "$(file_mode "$knowledge_file")" 600 || return 1
  knowledge_announced="$(CDPATH= cd -- "$TEST_REPO/.lemurs" && pwd -P)/knowledge.md"
  assert_output_contains "$init_output" "knowledge=$knowledge_announced" || return 1

  printf '%s\n' '- Existing fact (`bin/lemurs`).' >"$knowledge_file" || return 1
  knowledge_checksum=$(cksum "$knowledge_file")
  HOME="$TEST_HOME" "$LEMURS" init >/dev/null || return 1
  assert_equals "$(cksum "$knowledge_file")" "$knowledge_checksum" || return 1
  assert_equals "$(file_mode "$knowledge_file")" 600 || return 1

  HOME="$TEST_HOME" "$LEMURS" config set mort-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set julien-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set clover-agent codex >/dev/null || return 1
  prepare_commit_repo && setup_delivery_remote || return 1
  rm -f "$knowledge_file" || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new lazy-maurice >/dev/null || return 1
  assert_file "$knowledge_file" || return 1
  assert_equals "$(file_mode "$knowledge_file")" 600 || return 1

  rm -f "$knowledge_file" || return 1
  write_active_plan lazy-mort 2026-08-13T10:00:00Z || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort lazy-mort >/dev/null || return 1
  assert_file "$knowledge_file" || return 1
  assert_equals "$(file_mode "$knowledge_file")" 600 || return 1

  rm -f "$knowledge_file" || return 1
  mkdir "$knowledge_file" || return 1
  : >"$MOCK_LOG"
  if unsafe_directory_output=$(HOME="$TEST_HOME" "$LEMURS" maurice --new unsafe-knowledge-directory 2>&1); then
    fail "Maurice accepted a directory at the repository knowledge path"
    return 1
  fi
  assert_output_contains "$unsafe_directory_output" "repository knowledge path is not a regular file" || return 1
  [ ! -s "$MOCK_LOG" ] || fail "unsafe knowledge path launched a provider" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/unsafe-knowledge-directory" ] || fail "unsafe knowledge path created a plan" || return 1
  rmdir "$knowledge_file" || return 1

  knowledge_target="$TEST_REPO/knowledge-target.md"
  printf '%s\n' 'target stays private' >"$knowledge_target" || return 1
  ln -s "$knowledge_target" "$knowledge_file" || return 1
  if HOME="$TEST_HOME" "$LEMURS" init >/dev/null 2>&1; then
    fail "init accepted a symlink at the repository knowledge path"
    return 1
  fi
  assert_contains "$knowledge_target" 'target stays private' || return 1
  rm -f "$knowledge_file" || return 1
}

test_repository_knowledge_add_correct_remove_and_noop() {
  new_repo "repository-knowledge-updates"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  knowledge_file="$TEST_REPO/.lemurs/knowledge.md"

  printf '%s\n' '- Existing fact (`old/path`).' >"$knowledge_file" || return 1
  write_active_plan knowledge-add || return 1
  add_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_CONTENT='- Added fact (`bash tests/run.sh`).' \
    "$LEMURS" mort knowledge-add) || return 1
  assert_contains "$knowledge_file" '- Added fact (`bash tests/run.sh`).' || return 1
  assert_output_contains "$add_output" 'Knowledge updated: +1 -0 lines; source: .lemurs/plans/knowledge-add/runs/' || return 1
  assert_output_not_contains "$add_output" 'Existing fact' || return 1

  write_active_plan knowledge-correct || return 1
  correction_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=replace \
    MOCK_KNOWLEDGE_CONTENT='- Corrected fact (`bin/lemurs`).' \
    "$LEMURS" mort knowledge-correct) || return 1
  assert_equals "$(sed -n '1p' "$knowledge_file")" '- Corrected fact (`bin/lemurs`).' || return 1
  assert_output_contains "$correction_output" 'Knowledge updated: +1 -2 lines; source: .lemurs/plans/knowledge-correct/runs/' || return 1
  assert_output_not_contains "$correction_output" 'old/path' || return 1

  write_active_plan knowledge-remove || return 1
  removal_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=empty \
    "$LEMURS" mort knowledge-remove) || return 1
  [ ! -s "$knowledge_file" ] || fail "empty knowledge candidate did not remove stale facts" || return 1
  assert_output_contains "$removal_output" 'Knowledge updated: +0 -1 lines; source: .lemurs/plans/knowledge-remove/runs/' || return 1

  write_active_plan knowledge-unchanged || return 1
  unchanged_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done \
    "$LEMURS" mort knowledge-unchanged) || return 1
  assert_output_not_contains "$unchanged_output" 'Knowledge updated:' || return 1
}

test_repository_knowledge_valid_and_invalid_outcomes() {
  new_repo "repository-knowledge-validation"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  knowledge_file="$TEST_REPO/.lemurs/knowledge.md"

  write_active_plan knowledge-retry || return 1
  if retry_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=retry MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_CONTENT='- Retry fact (`tests/run.sh`).' MOCK_LEARNINGS='Retry fact (`tests/run.sh`).' \
    "$LEMURS" mort knowledge-retry --max-retries 0 2>&1); then
    fail "knowledge retry fixture unexpectedly completed"
    return 1
  fi
  assert_contains "$knowledge_file" '- Retry fact (`tests/run.sh`).' || return 1
  assert_output_contains "$retry_output" 'Knowledge updated: +1 -0 lines;' || return 1

  write_active_plan knowledge-blocked || return 1
  if blocked_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_CONTENT='- Blocked fact (`tests/run.sh`).' MOCK_LEARNINGS='Blocked fact (`tests/run.sh`).' \
    "$LEMURS" mort knowledge-blocked 2>&1); then
    fail "knowledge blocked fixture unexpectedly completed"
    return 1
  fi
  assert_contains "$knowledge_file" '- Blocked fact (`tests/run.sh`).' || return 1
  assert_output_contains "$blocked_output" 'Knowledge updated: +1 -0 lines;' || return 1

  knowledge_before=$(cksum "$knowledge_file")
  write_active_plan knowledge-malformed || return 1
  if env HOME="$TEST_HOME" MOCK_MALFORMED=1 MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_CONTENT='- Must be discarded (`bad`).' \
    "$LEMURS" mort knowledge-malformed --max-retries 0 >/dev/null 2>&1; then
    fail "malformed knowledge fixture unexpectedly completed"
    return 1
  fi
  assert_equals "$(cksum "$knowledge_file")" "$knowledge_before" || return 1
}

test_repository_knowledge_unsafe_candidates_and_conflicts() {
  new_repo "repository-knowledge-conflicts"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  knowledge_file="$TEST_REPO/.lemurs/knowledge.md"
  printf '%s\n' '- Baseline fact (`bin/lemurs`).' >"$knowledge_file" || return 1
  knowledge_before=$(cksum "$knowledge_file")

  write_active_plan knowledge-unsafe-candidate || return 1
  unsafe_candidate_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=directory \
    "$LEMURS" mort knowledge-unsafe-candidate 2>&1) || return 1
  assert_output_contains "$unsafe_candidate_output" 'discarded unsafe repository knowledge candidate' || return 1
  assert_equals "$(cksum "$knowledge_file")" "$knowledge_before" || return 1

  write_active_plan knowledge-conflict || return 1
  conflict_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_CONTENT='- Losing fact (`candidate`).' \
    MOCK_KNOWLEDGE_CONCURRENT_CONTENT='- Concurrent fact (`bin/lemurs`).' \
    "$LEMURS" mort knowledge-conflict 2>&1) || return 1
  assert_equals "$(sed -n '1p' "$knowledge_file")" '- Concurrent fact (`bin/lemurs`).' || return 1
  assert_output_contains "$conflict_output" 'repository knowledge changed concurrently; discarded candidate for .lemurs/plans/knowledge-conflict/runs/' || return 1
  assert_output_contains "$conflict_output" 'Implementation completed: knowledge-conflict' || return 1
  assert_equals "$(file_mode "$knowledge_file")" 600 || return 1
  [ "$(find "$TEST_REPO/.lemurs" -maxdepth 1 \( -name '.knowledge-candidate.*' -o -name '.knowledge.lock' \) | wc -l | tr -d ' ')" -eq 0 ] ||
    fail "repository knowledge temporary state was not cleaned up" || return 1
}

test_repository_knowledge_synchronization() {
  new_repo knowledge-sync
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  local fact='Use bash tests/run.sh from the repository root.'
  local knowledge="$TEST_REPO/.lemurs/knowledge.md"
  local output report scenario mode
  local second='Run tests/schemas.py for schema changes.'
  for scenario in omitted unrelated partial unsafe interactive failed; do
    write_active_plan "sync-$scenario" || return 1
    : >"$MOCK_LOG"
    local args=("MOCK_LEARNINGS=$fact" MOCK_OUTCOME=done)
    mode=""
    case "$scenario" in
      unrelated) args+=(MOCK_KNOWLEDGE_ACTION=append 'MOCK_KNOWLEDGE_CONTENT=Unrelated fact (bin/lemurs).') ;;
      partial) args=("MOCK_LEARNINGS=$second $fact" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=append "MOCK_KNOWLEDGE_CONTENT=- $second") ;;
      unsafe) args+=(MOCK_KNOWLEDGE_ACTION=directory) ;;
      interactive) mode=--interactive ;;
      failed) args+=(MOCK_EXIT=1 MOCK_KNOWLEDGE_ACTION=reported) ;;
    esac
    if output=$(env HOME="$TEST_HOME" "${args[@]}" "$LEMURS" mort "sync-$scenario" ${mode:+"$mode"} --max-retries 0 </dev/null 2>&1); then
      fail "accepted $scenario knowledge result"; return 1
    fi
    assert_not_contains "$knowledge" "$fact" || return 1
    assert_not_contains "$knowledge" 'Unrelated fact' || return 1
    assert_contains ".lemurs/plans/sync-$scenario/plan.md" '### T001 [pending]' || return 1
    report=$(find ".lemurs/plans/sync-$scenario/runs" -name '*.md' | head -1)
    assert_contains "$report" 'implemented selected task' || return 1
    assert_contains "$report" 'focused tests passed' || return 1
    assert_contains "$report" "$fact" || return 1
    if [ "$scenario" != failed ]; then
      assert_contains "$report" 'Knowledge synchronization failed:' || return 1
    fi
    assert_equals "$(grep -Fc 'Execute exactly this one task in a fresh' "$MOCK_LOG")" 1 || return 1
    if [ "$scenario" = interactive ]; then
      assert_contains "$report" 'no automatic retry or review was started' || return 1
      assert_output_not_contains "$output" 'Confirm task outcome' || return 1
      assert_file "$(find .lemurs/plans/sync-interactive/runs -name result.txt | head -1)" || return 1
    fi
  done

  write_active_plan sync-correct || return 1
  : >"$MOCK_LOG"
  output=$(env HOME="$TEST_HOME" MOCK_LEARNINGS="$fact" MOCK_KNOWLEDGE_ACTION=reconcile \
    "$LEMURS" mort sync-correct --max-retries 1 2>&1) || { fail "$output"; return 1; }
  assert_equals "$(grep -Fc 'Execute exactly this one task in a fresh' "$MOCK_LOG")" 2 || return 1
  assert_contains "$knowledge" "$fact" || return 1
  assert_contains "$MOCK_LOG" 'do not unnecessarily repeat implementation or verification' || return 1
  assert_equals "$(find .lemurs/plans/sync-correct/runs -name '*.md' | wc -l | tr -d ' ')" 2 || return 1

  # Several reported facts may be separate entries, in any section and order.
  write_active_plan sync-separate || return 1
  : >"$MOCK_LOG"
  output=$(env HOME="$TEST_HOME" MOCK_LEARNINGS="Fact one (bin/lemurs). - $second" MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_CONTENT="$(printf '%s\n' "- $second" '' '## Other' '' '- Fact one (bin/lemurs).')" \
    "$LEMURS" mort sync-separate --max-retries 0 2>&1) || { fail "$output"; return 1; }
  assert_equals "$(grep -Fc 'Execute exactly this one task in a fresh' "$MOCK_LOG")" 1 || return 1
  assert_contains "$knowledge" 'Fact one (bin/lemurs).' || return 1

  # Existing facts need no edit; wrapped Markdown text compares identically.
  printf '%s\n' '- Use bash tests/run.sh' '  from the repository root.' >"$knowledge"
  write_active_plan sync-existing || return 1
  output=$(env HOME="$TEST_HOME" MOCK_LEARNINGS="$fact" "$LEMURS" mort sync-existing 2>&1) || { fail "$output"; return 1; }
  assert_output_not_contains "$output" 'Knowledge updated:' || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new sync-another-plan >/dev/null || return 1
  assert_contains "$MOCK_LOG" '- Use bash tests/run.sh' || return 1
  assert_contains "$MOCK_LOG" 'from the repository root.' || return 1

  write_active_plan sync-concurrent || return 1
  output=$(env HOME="$TEST_HOME" MOCK_LEARNINGS="$fact" MOCK_KNOWLEDGE_ACTION=reported \
    MOCK_KNOWLEDGE_CONCURRENT_CONTENT='Concurrent fact (bin/lemurs).' \
    "$LEMURS" mort sync-concurrent 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'discarded candidate' || return 1
  assert_output_not_contains "$output" 'Knowledge updated:' || return 1
  assert_not_contains "$knowledge" "$fact" || return 1
  report=$(find .lemurs/plans/sync-concurrent/runs -name '*.md' | head -1)
  assert_contains "$report" "$fact" || return 1
}

test_repository_knowledge_maurice_workflows() {
  new_repo "repository-knowledge-workflows"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  knowledge_file="$TEST_REPO/.lemurs/knowledge.md"

  : >"$MOCK_LOG"
  planning_output=$(env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_KNOWLEDGE_ACTION=replace \
    MOCK_KNOWLEDGE_MUTATE_ROLE=maurice MOCK_KNOWLEDGE_CONTENT='- Planning fact (`bin/lemurs`).' \
    "$LEMURS" maurice --new knowledge-planning) || return 1
  assert_contains "$MOCK_LOG" '--- Repository knowledge (.lemurs/knowledge.md) ---' || return 1
  assert_contains "$MOCK_LOG" 'fallible, lowest-priority factual context' || return 1
  assert_contains "$MOCK_LOG" 'Writable repository knowledge candidate:' || return 1
  assert_contains "$knowledge_file" '- Planning fact (`bin/lemurs`).' || return 1
  assert_output_contains "$planning_output" 'source: .lemurs/plans/knowledge-planning/plan.md' || return 1

  activate_plan knowledge-revision || return 1
  revision_output=$(env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_MUTATE_ROLE=maurice MOCK_KNOWLEDGE_CONTENT='- Revision fact (`tests/run.sh`).' \
    "$LEMURS" maurice knowledge-revision) || return 1
  assert_contains "$knowledge_file" '- Revision fact (`tests/run.sh`).' || return 1
  assert_output_contains "$revision_output" 'source: .lemurs/plans/knowledge-revision/revision.md' || return 1

  complete_plan knowledge-retrospective || return 1
  private_checksum=$(cksum "$TEST_REPO/.lemurs/instructions.md")
  retrospective_output=$(env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=2 MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_MUTATE_ROLE=maurice-retrospective \
    MOCK_KNOWLEDGE_CONTENT='- Retrospective fact (`.lemurs/plans/knowledge-retrospective/history/completion.md`).' \
    "$LEMURS" maurice knowledge-retrospective --retro) || return 1
  assert_contains "$knowledge_file" '- Retrospective fact (`.lemurs/plans/knowledge-retrospective/history/completion.md`).' || return 1
  assert_output_contains "$retrospective_output" 'source: .lemurs/plans/knowledge-retrospective/retrospectives/' || return 1
  assert_equals "$(cksum "$TEST_REPO/.lemurs/instructions.md")" "$private_checksum" || return 1

  activate_plan knowledge-recovery || return 1
  if recovery_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_REVIEW=replan \
    MOCK_REPLAN_RESULT=escalate MOCK_REPLAN_DETAILS='user decision required' MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_MUTATE_ROLE=maurice-replan \
    MOCK_KNOWLEDGE_CONTENT='- Recovery fact (`.lemurs/plans/knowledge-recovery/runs`).' \
    "$LEMURS" mort knowledge-recovery 2>&1); then
    fail "escalated replan knowledge fixture unexpectedly completed"
    return 1
  fi
  assert_contains "$knowledge_file" '- Recovery fact (`.lemurs/plans/knowledge-recovery/runs`).' || return 1
  assert_output_contains "$recovery_output" 'source: .lemurs/plans/knowledge-recovery/revision.md' || return 1
}



assert_launch_speed() {
  python3 - "$MOCK_LOG" "$1" <<'PY'
import re, sys
from pathlib import Path
launches = re.findall(r'^PROVIDER=(codex|claude)\nARGS=(.*)$', Path(sys.argv[1]).read_text(), re.M)
assert launches, 'no provider launches'
for provider, args in launches:
    if args.startswith(('doctor ', 'debug ')) or 'debug prompt-input' in args:
        continue
    speed = sys.argv[2]
    assert speed in ('unspecified', 'fast'), speed
    if speed == 'unspecified':
        assert 'service_tier=' not in args and 'fast_mode=' not in args and 'fastMode' not in args, args
    elif provider == 'codex':
        assert 'service_tier="fast"' in args, args
        assert 'features.fast_mode=true' in args, args
    else:
        assert '--settings {"fastMode":true}' in args, args
PY
}

test_pr_fast_validation() (
  new_repo pr-fast-validation
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  local args output
  for args in '--fast missing' 'missing --fast --review' '--latest --fast' '--fast --review --latest' '--fast'; do
    : >"$MOCK_LOG"
    if output=$(HOME="$TEST_HOME" "$LEMURS" pr $args 2>&1); then
      fail "accepted invalid PR fast arguments: $args"; return 1
    fi
    assert_output_contains "$output" '--fast requires --fix or --handoff' || return 1
    [ ! -s "$MOCK_LOG" ] || { fail 'invalid PR fast launched agents'; return 1; }
  done
  output=$(HOME="$TEST_HOME" "$LEMURS" pr --help) || return 1
  assert_output_contains "$output" '[--fast] [--json]' || return 1
  assert_output_contains "$output" 'docs/schemas/status.schema.json' || return 1
  assert_output_contains "$output" 'every agent session' || return 1
  assert_output_contains "$output" 'It is not saved' || return 1
  output=$(HOME="$TEST_HOME" "$LEMURS" pr --fix --fast 2>&1) && return 1
  assert_output_contains "$output" 'usage: lemurs pr PLAN|--latest [--review|--fix|--handoff|--merged|--repair-verify OWNER:C001] [--fast] [--json]'
)

test_pr_fast_delivery() (
  local provider=$1 role output
  local -a fix_args handoff_args
  new_repo "pr-fast-$provider"
  cd "$TEST_REPO" || return 1
  init_repo "$provider" || return 1
  activate_plan feature || return 1
  HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature >"$TEST_HOME/setup.log" 2>&1 ||
    { cat "$TEST_HOME/setup.log"; return 1; }
  cp .lemurs/config "$TEST_HOME/config-before"
  python3 - "$TEST_HOME/mock-github.json" <<'PYCOMMENT' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); state = json.loads(p.read_text())
state['feedback']['issues/1/comments'] = [[{'id': 10, 'body': 'Correct feature behavior', 'user': {'login': 'author', 'type': 'User'}}]]
p.write_text(json.dumps(state))
PYCOMMENT
  fix_args=(--fast feature --fix --fast)
  handoff_args=(--handoff --fast --latest --fast)
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT=corrected \
    "$LEMURS" pr "${fix_args[@]}" 2>&1) || { fail "$output"; return 1; }
  assert_delivery_completion "$output" 'Reviewed corrections pushed:' || return 1
  assert_launch_speed fast || return 1
  for role in 'GitHub correction planning' 'Julien feedback planning review' 'Julien task review' 'Clover task review' 'Clover compact history review'; do
    assert_contains "$MOCK_LOG" "--- $role ---" || return 1
  done
  assert_contains .lemurs/plans/feature-fix-001/plan.md 'T001 [done]' || return 1
  cmp .lemurs/config "$TEST_HOME/config-before" || return 1
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" MOCK_GH_CI_SUCCESS=1 "$LEMURS" pr "${handoff_args[@]}" 2>&1) || { fail "$output"; return 1; }
  assert_delivery_completion "$output" 'Colleague PR ready:' || return 1
  assert_launch_speed fast || return 1
  assert_contains "$MOCK_LOG" '--- Clover compact history review ---' || return 1
  assert_contains "$MOCK_LOG" 'Regrouping can only combine or reorder whole source groups' || return 1
  cmp .lemurs/config "$TEST_HOME/config-before" || return 1
  python3 - "$TEST_HOME/mock-github.json" <<'PYDONE' || return 1
import json, pathlib, sys
state = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
gh = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert len(state['rounds']) == 1 and state['rounds'][0]['status'] == 'completed'
assert state['stage'] == 'colleague-review' and state['ci']['result'] == 'passed'
assert gh['prs'][0]['state'] == 'CLOSED' and not gh['prs'][1]['isDraft']
PYDONE
)

test_whole_run_speed() (
  local provider mode speed output plan
  local -a flags
  for provider in codex claude; do
    for mode in autonomous interactive; do
      for speed in fast unspecified; do
        new_repo "speed-$provider-$mode-$speed"
        cd "$TEST_REPO" || return 1
        init_repo || return 1
        HOME="$TEST_HOME" "$LEMURS" config set mort-agent "$provider" >/dev/null || return 1
        write_active_plan speed || return 1
        cp .lemurs/config "$TEST_HOME/config-before"
        flags=()
        case "$speed" in fast) flags=(--fast) ;; esac
        : >"$MOCK_LOG"
        if [ "$mode" = interactive ]; then
          output=$(send_interactive_confirmations 1 "$(mock_provider_done_count)" |
            launch_mort speed --interactive ${flags[@]+"${flags[@]}"}) || return 1
        else
          output=$(launch_mort speed ${flags[@]+"${flags[@]}"}) || return 1
        fi
        assert_launch_speed "$speed" || return 1
        cmp .lemurs/config "$TEST_HOME/config-before" || return 1
        if [ "$speed" = unspecified ]; then
          assert_output_not_contains "$output" 'requested speed:' || return 1
        else
          assert_output_contains "$output" "requested speed: $speed" || return 1
        fi
      done
    done
  done
)

test_removed_runtime_settings() (
  new_repo removed-runtime-settings
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  local role option form mode output
  local -a args
  for role in mort maurice; do
    for option in model reasoning-effort; do
      for form in separated equals; do
        for mode in normal follow-up retro; do
          [ "$role" = maurice ] || [ "$mode" = normal ] || continue
          args=("$role" nonexistent)
          [ "$mode" = normal ] || args+=("--$mode")
          case "$form" in separated) args+=("--$option" high) ;; equals) args+=("--$option=high") ;; esac
          : >"$MOCK_LOG"
          if output=$(HOME="$TEST_HOME" "$LEMURS" "${args[@]}" 2>&1); then
            fail 'removed option accepted'; return 1
          fi
          assert_output_contains "$output" "lemurs config set $role-$option" || return 1
          [ ! -s "$MOCK_LOG" ] || return 1
        done
      done
    done
  done
  for option in autonomous no-fast no-wait verbose autonomous=true no-fast=true no-wait=true verbose=true; do
    if output=$(HOME="$TEST_HOME" "$LEMURS" mort nonexistent "--$option" 2>&1); then
      fail 'removed Mort option accepted'; return 1
    fi
    assert_output_contains "$output" "unknown Mort option: --$option" || return 1
  done
  for role in mort maurice julien clover; do
    for option in model reasoning-effort; do
      for form in "--$role-$option" "--$role-$option=high"; do
        if output=$(HOME="$TEST_HOME" "$LEMURS" init "$form" high 2>&1); then return 1; fi
        assert_output_contains "$output" 'unknown init option:' || return 1
      done
    done
  done
  for command in retro restart-plan; do
    if output=$(HOME="$TEST_HOME" "$LEMURS" "$command" 2>&1); then return 1; fi
    assert_output_contains "$output" 'unknown command:' || return 1
  done
  [ ! -s "$MOCK_LOG" ] || return 1

)

test_mort_model_config_and_precedence() {
  new_repo "model precedence"
  cd "$TEST_REPO" || return 1
  HOME="$TEST_HOME" "$LEMURS" config --global set mort_model global/model >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" init >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-model init/model >/dev/null || return 1
  init_output=$(HOME="$TEST_HOME" "$LEMURS" init) || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set julien-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set clover-agent codex >/dev/null || return 1
  case "$init_output" in *"mort_model=init/model"*) ;; *) fail "init did not report its Mort model"; return 1 ;; esac
  assert_contains "$TEST_REPO/.lemurs/config" "mort_model=init/model" || return 1
  configured_global=$(HOME="$TEST_HOME" "$LEMURS" config --global get mort-model) || return 1
  assert_equals "$configured_global" "global/model" || return 1

  sed '/^mort_model=/d' "$TEST_REPO/.lemurs/config" >"$TEST_REPO/.lemurs/config.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/config.tmp" "$TEST_REPO/.lemurs/config" || return 1
  inherited_model=$(HOME="$TEST_HOME" "$LEMURS" config get mort-model) || return 1
  assert_equals "$inherited_model" "global/model" || return 1
  display=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
  case "$display" in *"mort_model=global/model (global)"*) ;; *) fail "global Mort model source was not displayed"; return 1 ;; esac

  write_active_plan global-model 2026-07-17T10:00:00Z
  : >"$MOCK_LOG"
  global_output=$(launch_mort global-model) || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json --model global/model" || return 1
  case "$global_output" in *"model: global/model"*) ;; *) fail "global model was not included in startup output"; return 1 ;; esac

  HOME="$TEST_HOME" "$LEMURS" config set mort-model project/model >/dev/null || return 1
  project_model=$(HOME="$TEST_HOME" "$LEMURS" config get mort_model) || return 1
  assert_equals "$project_model" "project/model" || return 1
  display=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
  case "$display" in *"mort_model=project/model (project)"*) ;; *) fail "project Mort model source was not displayed"; return 1 ;; esac
  write_active_plan project-model 2026-07-17T11:00:00Z
  : >"$MOCK_LOG"
  project_output=$(launch_mort project-model) || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json --model project/model" || return 1
  assert_output_contains "$project_output" 'model: project/model' || return 1
  report_file=$(find "$TEST_REPO/.lemurs/plans/project-model/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Model: `project/model`'
}

test_mort_model_launch_paths_and_maurice_isolation() {
  export MOCK_OUTCOME=blocked MOCK_BLOCKER_REVIEW=escalate
  new_repo "model launch paths"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  writable_roots="$TEST_TMP/android state,$TEST_TMP/gradle cache,$TEST_TMP/android sdk"
  mkdir -p "$TEST_TMP/android state" "$TEST_TMP/gradle cache" "$TEST_TMP/android sdk" || return 1
  HOME="$TEST_HOME" "$LEMURS" config set writable-roots "$writable_roots" >/dev/null || return 1
  export MOCK_EXPECT_ROOTS="$writable_roots"
  for launch in 'codex|autonomous|o3|high' 'codex|interactive|openai/gpt-5.4|max' \
    'claude|autonomous|sonnet|high' 'claude|interactive|anthropic/claude-sonnet-4-5|xhigh'; do
    IFS='|' read -r provider mode model effort <<<"$launch"
    HOME="$TEST_HOME" "$LEMURS" config set mort-agent "$provider" >/dev/null || return 1
    write_active_plan "launch-$provider-$mode" || return 1
    : >"$MOCK_LOG"
    HOME="$TEST_HOME" "$LEMURS" config set mort-model "$model" >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort "$effort" >/dev/null || return 1
    expected_status=success
    if [ "$mode" = interactive ]; then
      expected_status=unavailable
      send_interactive_confirmations 1 "$(mock_provider_done_count)" |
        launch_mort "launch-$provider-$mode" --interactive >/dev/null || return 1
    else
      launch_mort "launch-$provider-$mode" >/dev/null || return 1
    fi
    case "$provider:$mode" in
      codex:autonomous) launch_prefix="ARGS=exec --json --model $model -c model_reasoning_effort=$effort" ;;
      codex:interactive) launch_prefix="ARGS=--no-alt-screen --model $model -c model_reasoning_effort=$effort" ;;
      claude:autonomous) launch_prefix="ARGS=--output-format stream-json --verbose --permission-mode auto --model $model --effort $effort" ;;
      claude:interactive) launch_prefix="ARGS=--model $model --effort $effort" ;;
    esac
    assert_contains "$MOCK_LOG" "$launch_prefix" || return 1
    assert_contains "$MOCK_LOG" "--add-dir $TEST_TMP/android state --add-dir $TEST_TMP/gradle cache --add-dir $TEST_TMP/android sdk" || return 1
    report_file=$(find "$TEST_REPO/.lemurs/plans/launch-$provider-$mode/runs" -name '*.md' | head -1)
    assert_contains "$report_file" "Model: \`$model\`" || return 1
    assert_contains "$report_file" "Reasoning effort: \`$effort\`" || return 1
    assert_contains "$report_file" "Mode: \`$mode\`" || return 1
    assert_contains "$report_file" "Provider status: \`$expected_status\`" || return 1
    assert_contains "$report_file" '## Blocked Details' || return 1
  done

  HOME="$TEST_HOME" "$LEMURS" config set mort-model configured-but-mort-only >/dev/null || return 1
  : >"$MOCK_LOG"
  printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new no-maurice-model >/dev/null || return 1
  assert_not_contains "$MOCK_LOG" "--model" || return 1
  assert_not_contains "$MOCK_LOG" "--permission-mode" || return 1
  assert_contains "$MOCK_LOG" "sandbox_workspace_write.network_access=true"
}

test_mort_writable_roots_configuration_and_launch_paths() {
  new_repo "Mort writable roots"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  writable_roots="$TEST_TMP/android state,$TEST_TMP/gradle cache,$TEST_TMP/android sdk"
  mkdir -p "$TEST_TMP/android state" "$TEST_TMP/gradle cache" "$TEST_TMP/android sdk" || return 1
  export MOCK_EXPECT_ROOTS="$writable_roots"

  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get mort-writable-roots)" none || return 1
  # Reads never migrate existing projects; canonical values win even when none.
  printf 'mort_writable_roots=%s\n' "$writable_roots" >>"$TEST_REPO/.lemurs/config"
  config_before=$(cksum "$TEST_REPO/.lemurs/config")
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get writable-roots)" "$writable_roots" || return 1
  assert_output_contains "$(HOME="$TEST_HOME" "$LEMURS" config)" 'project (legacy mort_writable_roots)' || return 1
  assert_equals "$(cksum "$TEST_REPO/.lemurs/config")" "$config_before" || return 1
  printf 'writable_roots=none\n' >>"$TEST_REPO/.lemurs/config"
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get mort_writable_roots)" none || return 1
  for key in writable_roots writable-roots mort_writable_roots mort-writable-roots; do
    if HOME="$TEST_HOME" "$LEMURS" config --global set "$key" "$writable_roots" >/dev/null 2>&1 ||
       HOME="$TEST_HOME" "$LEMURS" config --global get "$key" >/dev/null 2>&1; then
      fail "shared roots accepted globally: $key"; return 1
    fi
    HOME="$TEST_HOME" "$LEMURS" config set "$key" none >/dev/null || return 1
    assert_not_contains "$TEST_REPO/.lemurs/config" 'mort_writable_roots=' || return 1
    assert_contains "$TEST_REPO/.lemurs/config" 'writable_roots=none' || return 1
    printf 'mort_writable_roots=%s\n' "$writable_roots" >>"$TEST_REPO/.lemurs/config"
  done
  HOME="$TEST_HOME" "$LEMURS" config set writable-roots none >/dev/null || return 1
  mkdir -p "$TEST_HOME/.config/lemurs"
  printf 'writable_roots=%s\nmort_writable_roots=%s\n' "$writable_roots" "$writable_roots" >"$TEST_HOME/.config/lemurs/config"
  sed '/^writable_roots=/d' "$TEST_REPO/.lemurs/config" >"$TEST_HOME/without-roots"
  cp "$TEST_HOME/without-roots" "$TEST_REPO/.lemurs/config"
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get writable-roots)" none || return 1
  if HOME="$TEST_HOME" "$LEMURS" config --global set mort-writable-roots "$writable_roots" >/dev/null 2>&1; then
    fail "project-only Mort writable roots were accepted globally"
    return 1
  fi
  for invalid_roots in relative / '/tmp,,/var/tmp' ',/tmp' '/tmp,' '' $'/tmp\n/var/tmp' 'C:\'; do
    if HOME="$TEST_HOME" "$LEMURS" config set mort-writable-roots "$invalid_roots" >/dev/null 2>&1; then
      fail "invalid Mort writable roots were accepted: $invalid_roots"
      return 1
    fi
  done
  HOME="$TEST_HOME" "$LEMURS" config set mort-writable-roots "$writable_roots" >/dev/null || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get mort_writable_roots)" "$writable_roots" || return 1
  display=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
  case "$display" in *"writable_roots=$writable_roots (project)"*) ;; *) fail "Mort writable roots were not displayed"; return 1 ;; esac

  write_active_plan julien-roots 2026-07-17T14:00:00Z
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort julien-roots >/dev/null || return 1
  grep -q '^ARGS=exec ' "$MOCK_LOG" || fail "expected an autonomous provider launch" || return 1
  if grep '^ARGS=exec ' "$MOCK_LOG" | grep -Fv -- "--add-dir $TEST_TMP/android state" >/dev/null; then
    fail "an autonomous provider launch omitted the project writable root"; return 1
  fi
  assert_contains "$MOCK_LOG" '--approve-for-me' || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new permissions-guidance >/dev/null || return 1
  assert_contains "$MOCK_LOG" "assess permissions for implementation and independent verification by Mort and Julien" || return 1
  assert_contains "$MOCK_LOG" "lemurs config set writable-roots '/absolute/one,/absolute/two'" || return 1
  assert_contains "$MOCK_LOG" "--add-dir $TEST_TMP/android state" || return 1

  for provider in codex claude; do
    HOME="$TEST_HOME" "$LEMURS" config set mort-agent "$provider" >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set maurice-agent "$provider" >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set julien-agent "$provider" >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set clover-agent "$provider" >/dev/null || return 1
    complete_plan "shared-$provider" || return 1
    env HOME="$TEST_HOME" "$LEMURS" maurice "shared-$provider" --retro >/dev/null || return 1
    env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice "shared-$provider" --follow-up >/dev/null || return 1
  done
  HOME="$TEST_HOME" "$LEMURS" config set writable-roots none >/dev/null || return 1
  export MOCK_EXPECT_ROOTS=none
  complete_plan shared-none || return 1
}

test_task_commit_ownership_and_path_probe_guidance() {
  for provider in codex claude; do
    new_repo "commit guidance $provider"
    cd "$TEST_REPO" || return 1
    guidance_root=$(pwd -P)
    init_repo "$provider" || return 1
    printf '%s\n' original >tracked.txt
    git add tracked.txt && git commit -qm baseline || return 1
    prepare_commit_repo || return 1
    activate_plan commit-guidance || return 1
    assert_contains "$MOCK_LOG" 'Task approaches must not instruct Mort to commit' || return 1
    assert_contains "$MOCK_LOG" 'Task verification must inspect those changes before approval' || return 1
    assert_contains "$MOCK_LOG" 'Never propose a grant merely because a directory is absent' || return 1

    # Put the reported legacy wording in the task supplied to execution.
    guidance_plan="$TEST_REPO/.lemurs/plans/commit-guidance/plan.md"
    sed -e 's/  - Extend the existing component boundary, then connect the dependent behavior./  - Commit tracked.txt and docs\/T001.txt together in a single task commit./' \
      -e 's/^- Verify: .*/- Verify: git log -1 --stat -- docs\/T001.txt/' \
      "$guidance_plan" >"$guidance_plan.tmp" || return 1
    mv "$guidance_plan.tmp" "$guidance_plan" || return 1
    mkdir docs || return 1
    cd docs || return 1
    : >"$MOCK_LOG"
    env HOME="$TEST_HOME" MOCK_EXPECT_ROOTS=none MOCK_OUTCOME=done \
      MOCK_IMPLEMENT_FILE="$TEST_REPO/tracked.txt" MOCK_IMPLEMENT_DIR="$TEST_REPO/docs" \
      "$LEMURS" mort commit-guidance --one-task >/dev/null || return 1
    assert_contains "$MOCK_LOG" 'Commit tracked.txt and docs/T001.txt together' || return 1
    assert_contains "$MOCK_LOG" 'Lemurs creates task commits after the required code approvals' || return 1
    assert_contains "$MOCK_LOG" 'Do not block or request a user decision solely because the task instructs a commit.' || return 1
    assert_contains "$MOCK_LOG" "Task review precedes Lemurs' automatic commit." || return 1
    assert_contains "$MOCK_LOG" 'Defer commit-history checks until after Lemurs creates the commit' || return 1
    assert_contains "$MOCK_LOG" "Repository root: $guidance_root" || return 1
    assert_contains "$MOCK_LOG" 'An absent output or cache directory that normal authorized tooling creates is not a blocker by itself.' || return 1
    assert_equals "$(git rev-list --count HEAD)" 3 || return 1
    assert_equals "$(git diff-tree --no-commit-id --name-only -r HEAD)" $'docs/T001.txt\ntracked.txt' || return 1
    [ -z "$(git status --porcelain)" ] || fail 'automatic task commit left changes behind' || return 1
    guidance_report=$(find "$TEST_REPO/.lemurs/plans/commit-guidance/runs" -name '*.md' | head -1)
    assert_contains "$guidance_report" 'Reason: `awaiting Julien review`' || return 1
  done
}

test_shared_permission_failures() {
  for provider in codex claude; do
    new_repo "permission-failures-$provider"
    cd "$TEST_REPO" || return 1
    init_repo "$provider" || return 1
    for denied_role in mort julien maurice; do
      activate_plan "denied-$denied_role" || return 1
      : >"$MOCK_LOG"
      denied_details="osascript screenshot denied: automatic approval review rejected Apple Events (-1743); screenshot evidence missing; grant macOS Automation permission for the provider."
      denied_args=()
      case "$denied_role" in
        mort) denied_args=(MOCK_OUTCOME=blocked MOCK_EXIT=1 "MOCK_DETAILS=$denied_details" 'MOCK_VERIFICATION=screenshot not run') ;;
        julien) denied_args=(MOCK_REVIEW=escalate MOCK_REVIEW_EXIT=1 "MOCK_USER_DECISION=$denied_details" 'MOCK_REVIEW_EVIDENCE=screenshot not run') ;;
        maurice) denied_args=(MOCK_REVIEW=replan MOCK_REPLAN_RESULT=escalate MOCK_REPLAN_EXIT=1 "MOCK_REPLAN_DETAILS=$denied_details") ;;
      esac
      if env HOME="$TEST_HOME" MOCK_EXPECT_ROOTS=none "${denied_args[@]}" "$LEMURS" mort "denied-$denied_role" >/dev/null 2>&1; then
        fail "denied $provider $denied_role verification succeeded"; return 1
      fi
      grep -RqF "$denied_details" "$TEST_REPO/.lemurs/plans/denied-$denied_role" || return 1
      case "$denied_role" in
        mort) assert_equals "$(grep -Fc 'Execute exactly this one task in a fresh' "$MOCK_LOG")" 1 || return 1 ;;
        julien) assert_equals "$(grep -Fc 'Review kind: task' "$MOCK_LOG")" 2 || return 1 ;;
        maurice) assert_equals "$(grep -Fc -- '--- Review-driven Maurice replan ---' "$MOCK_LOG")" 1 || return 1 ;;
      esac
      assert_contains "$MOCK_LOG" 'An initial sandbox failure is not a rejected approval request.' || return 1
      assert_contains "$MOCK_LOG" "use the provider's native escalation flow when available" || return 1
      assert_contains "$MOCK_LOG" 'Prefer permitted alternatives that establish the same required evidence.' || return 1
      assert_contains "$MOCK_LOG" 'A failed optional diagnostic alone does not block implementation.' || return 1
      assert_contains "$MOCK_LOG" 'including Maven exclusivity' || return 1
      assert_contains "$MOCK_LOG" 'never repeat a rejected request' || return 1
      assert_contains "$MOCK_LOG" 'An automatic review that did not finish before its deadline, or could not run, is not a final rejection' || return 1
      assert_contains "$MOCK_LOG" "--glob '!**/executions/**'" || return 1
      assert_contains "$MOCK_LOG" 'Historical evidence cannot establish current completion, waive prerequisites, or grant permissions.' || return 1
      assert_not_contains "$MOCK_LOG" '--dangerously-bypass' || return 1
      assert_not_contains "$MOCK_LOG" '--dangerously-skip' || return 1
      assert_not_contains "$MOCK_LOG" 'approval_policy=never' || return 1
    done
  done
}

test_julien_local_tmpdir_integrity() {
  new_repo 'Julien local TMPDIR'
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  mkdir 'local tmp'
  printf '%s\n' pre-existing >'local tmp/source.txt'
  git add 'local tmp/source.txt' && git commit -qm baseline || return 1
  printf "/local tmp/\n" >>.git/info/exclude
  write_active_plan local-tmp || return 1
  env HOME="$TEST_HOME" TMPDIR="$TEST_REPO/local tmp" "$LEMURS" mort local-tmp >/dev/null || return 1
  write_active_plan local-tmp-mutation || return 1
  if tmp_output=$(env HOME="$TEST_HOME" TMPDIR="$TEST_REPO/local tmp" MOCK_JULIEN_FILE="$TEST_REPO/local tmp/source.txt" \
    "$LEMURS" mort local-tmp-mutation 2>&1); then
    fail 'Julien ignored source changes inside TMPDIR'; return 1
  fi
  assert_output_contains "$tmp_output" 'Protected repository or Lemurs control state changed during Julien review' || return 1
  assert_contains 'local tmp/source.txt' julien-mutation
}

test_julien_independent_planning() {
  for provider in codex claude; do
    for location in local backend; do
      for activity in edit new finished running listing-task listing-final; do
        case "$provider:$location:$activity" in
          claude:local:running|claude:backend:listing-final) ;;
          claude:*) continue ;;
        esac
        new_repo "independent-$provider-$location-$activity"
        cd "$TEST_REPO" || return 1
        init_repo || return 1
        HOME="$TEST_HOME" "$LEMURS" config set julien-agent "$provider" >/dev/null || return 1
        HOME="$TEST_HOME" "$LEMURS" config set clover-agent "$provider" >/dev/null || return 1
        write_active_plan reviewed || return 1
        planning_root="$TEST_REPO"
        if [ "$location" = backend ]; then
          planning_root="$TEST_HOME/backend checkout"
          mkdir -p "$planning_root"
          git -C "$planning_root" init -q
          (cd "$planning_root" && TEST_HOME="$TEST_HOME/backend-home" init_repo) || return 1
          HOME="$TEST_HOME" "$LEMURS" config set writable-roots "$planning_root" >/dev/null || return 1
        fi
        (cd "$planning_root" && env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new unrelated >/dev/null) || return 1
        review_ready="$TEST_HOME/review-ready"
        review_release="$TEST_HOME/review-release"
        planning_ready="$TEST_HOME/planning-ready"
        planning_release="$TEST_HOME/planning-release"
        review_pid=""
        planning_pid=""
        independent_cleanup() {
          : >"$review_release"
          : >"$planning_release"
          [ -z "$review_pid" ] || wait "$review_pid" 2>/dev/null || true
          [ -z "$planning_pid" ] || wait "$planning_pid" 2>/dev/null || true
        }
        trap independent_cleanup EXIT
        wait_role=julien-review
        [ "$activity" != listing-final ] || wait_role=final-review
        env HOME="$TEST_HOME" MOCK_WAIT_ROLE="$wait_role" MOCK_READY_FILE="$review_ready" MOCK_RELEASE_FILE="$review_release" \
          "$LEMURS" mort reviewed >"$TEST_HOME/review-output" 2>&1 &
        review_pid=$!
        wait_for_file "$review_ready" || return 1
        case "$activity" in
          edit) printf '\nIndependent draft edit\n' >>"$planning_root/.lemurs/plans/unrelated/plan.md" ;;
          new)
            mkdir "$planning_root/.lemurs/plans/new-draft"
            cp "$planning_root/.lemurs/plans/unrelated/plan.md" "$planning_root/.lemurs/plans/new-draft/plan.md"
            ;;
          finished|running|listing-task|listing-final)
            (cd "$planning_root" && exec env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_WAIT_ROLE=maurice \
              MOCK_READY_FILE="$planning_ready" MOCK_RELEASE_FILE="$planning_release" \
              "$LEMURS" maurice --new parallel >"$TEST_HOME/planning-output" 2>&1) &
            planning_pid=$!
            wait_for_file "$planning_ready" || return 1
            if [ "$activity" = finished ]; then
              : >"$planning_release"
              wait "$planning_pid" || return 1
              planning_pid=""
            fi
            ;;
        esac
        case "$activity" in
          listing-*)
            listing_output=$(HOME="$TEST_HOME" "$LEMURS" config connections) || return 1
            assert_output_contains "$listing_output" "This checkout: uninitialized " || return 1
            [ ! -e "$TEST_REPO/.lemurs/project.json" ] || return 1
            ;;
        esac
        : >"$review_release"
        wait "$review_pid" || { cat "$TEST_HOME/review-output"; return 1; }
        review_pid=""
        assert_contains "$TEST_REPO/.lemurs/plans/reviewed/plan.md" 'status: completed' || return 1
        assert_contains "$MOCK_LOG" 'Tooling access does not establish a plan dependency' || return 1
        if [ -n "$planning_pid" ]; then
          kill -0 "$planning_pid" || return 1
          : >"$planning_release"
          wait "$planning_pid" || return 1
          planning_pid=""
        fi
        trap - EXIT
      done
    done
  done
}

test_repository_knowledge_during_julien() {
  for provider in codex claude; do
    for scenario in task clover revision final direct snapshot snapshot-mode mixed mixed-before prefix malformed chain unsafe source-link journal-mode journal-link interrupted; do
      case "$provider:$scenario" in claude:task|claude:direct) ;; claude:*) continue ;; esac
      new_repo "knowledge-review-$provider-$scenario"
      cd "$TEST_REPO" || return 1
      init_repo || return 1
      HOME="$TEST_HOME" "$LEMURS" config set julien-agent "$provider" >/dev/null || return 1
      HOME="$TEST_HOME" "$LEMURS" config set clover-agent "$provider" >/dev/null || return 1
      write_active_plan reviewed || return 1
      env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_KNOWLEDGE_ACTION=replace MOCK_KNOWLEDGE_CONTENT=original-fact \
        "$LEMURS" maurice --new seed >/dev/null || return 1
      knowledge_file="$TEST_REPO/.lemurs/knowledge.md"
      journal="$TEST_REPO/.lemurs/.knowledge-publications"
      review_ready="$TEST_HOME/ready"
      review_release="$TEST_HOME/release"
      review_pid=""
      knowledge_review_cleanup() {
        : >"$review_release"
        [ -z "$review_pid" ] || wait "$review_pid" 2>/dev/null || true
      }
      trap knowledge_review_cleanup EXIT
      wait_role=julien-review
      review_sequence=approve
      case "$scenario" in
        clover) wait_role=clover-review ;;
        revision) wait_role=revision-review; review_sequence=replan,approve ;;
        final) wait_role=final-review ;;
      esac
      env HOME="$TEST_HOME" MOCK_WAIT_ROLE="$wait_role" MOCK_READY_FILE="$review_ready" MOCK_RELEASE_FILE="$review_release" \
        MOCK_STATE_DIR="$TEST_HOME/state" MOCK_REVIEW_SEQUENCE="$review_sequence" \
        "$LEMURS" mort reviewed >"$TEST_HOME/review-output" 2>&1 &
      review_pid=$!
      # Schema-5 validation runs at each boundary before the review provider starts.
      wait_for_file "$review_ready" 1200 || return 1
      snapshot=$(sed -n 's/^Repository knowledge file (read-only during this session): //p' "$MOCK_LOG" | tail -1)
      [ "$snapshot" != "$knowledge_file" ] || fail "Julien received live knowledge" || return 1
      assert_equals "$(cat "$snapshot")" original-fact || return 1
      case "$scenario" in
        revision) assert_equals "$(file_mode "$snapshot")" 400 || return 1 ;;
        *) assert_equals "$(file_mode "$snapshot")" 444 || return 1 ;;
      esac
      cp "$journal" "$TEST_HOME/journal-before" || return 1
      if [ "$scenario" = mixed-before ]; then
        chmod 600 "$knowledge_file"
        printf 'unrecorded\n' >>"$knowledge_file"
      fi
      if [ "$scenario" = interrupted ]; then
        mkdir "$TEST_HOME/interrupt-bin"
        real_mv=$(command -v mv)
        printf '#!/usr/bin/env bash\n%q "$@" || exit 1\ncase "$*" in *knowledge.md.replacement.*) kill -TERM "$PPID" ;; esac\n' "$real_mv" >"$TEST_HOME/interrupt-bin/mv"
        chmod +x "$TEST_HOME/interrupt-bin/mv"
        if env HOME="$TEST_HOME" PATH="$TEST_HOME/interrupt-bin:$PATH" MOCK_ACTION=save \
          MOCK_KNOWLEDGE_ACTION=replace MOCK_KNOWLEDGE_CONTENT=published-fact \
          "$LEMURS" maurice --new publisher >"$TEST_HOME/publisher-output" 2>&1; then
          fail "interrupted publication succeeded"; return 1
        fi
        find "$TEST_REPO/.lemurs" -name '.knowledge-publication-pending.*' | grep -q . || return 1
      elif [ "$scenario" != direct ]; then
        env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_KNOWLEDGE_ACTION=replace MOCK_KNOWLEDGE_CONTENT=published-fact \
          "$LEMURS" maurice --new publisher >"$TEST_HOME/publisher-output" 2>&1 || return 1
        assert_equals "$(cat "$knowledge_file")" published-fact || return 1
        assert_equals "$(cat "$snapshot")" original-fact || return 1
      fi
      case "$scenario" in
        direct|mixed) chmod 600 "$knowledge_file"; printf 'unrecorded\n' >>"$knowledge_file" ;;
        snapshot) chmod 600 "$snapshot"; printf 'tampered\n' >>"$snapshot"; chmod 400 "$snapshot" ;;
        snapshot-mode) chmod 600 "$snapshot" ;;
        prefix) sed '1s@/seed/@/publisher/@' "$journal" >"$TEST_HOME/tampered"; cat "$TEST_HOME/tampered" >"$journal" ;;
        malformed) printf 'partial' >>"$journal" ;;
        chain) cat "$TEST_HOME/journal-before" >>"$journal" ;;
        unsafe)
          hash=$(git hash-object "$knowledge_file")
          printf '%s\t%s\t.lemurs/plans/../config\n' "$hash" "$hash" >>"$journal"
          ;;
        source-link) mv "$TEST_REPO/.lemurs/plans/publisher" "$TEST_HOME/publisher-target"; ln -s "$TEST_HOME/publisher-target" "$TEST_REPO/.lemurs/plans/publisher" ;;
        journal-mode) chmod 644 "$journal" ;;
        journal-link) mv "$journal" "$TEST_HOME/journal-target"; ln -s "$TEST_HOME/journal-target" "$journal" ;;
      esac
      : >"$review_release"
      review_status=0
      wait "$review_pid" || review_status=$?
      review_pid=""
      case "$scenario" in
        task|clover|revision|final)
          [ "$review_status" -eq 0 ] || { cat "$TEST_HOME/review-output"; return 1; }
          if [ "$scenario" != revision ]; then
            python3 - "$TEST_REPO" "$snapshot" <<'PYCONTEXT' || return 1
import json, pathlib, sys
plan = pathlib.Path(sys.argv[1]) / '.lemurs/plans/reviewed'
context = pathlib.Path(sys.argv[2])
sets = [json.loads(p.read_text()) for p in (plan / 'history/approvals').glob('*.json')]
assert any(v['knowledge']['path'] == str(context) and len(v['reports']) == 2 for v in sets)
assert context.read_text().strip() == 'original-fact'
PYCONTEXT
          fi
          assert_contains "$TEST_REPO/.lemurs/plans/reviewed/plan.md" 'status: completed' || return 1
          assert_equals "$(cat "$knowledge_file")" published-fact || return 1
          ;;
        *)
          [ "$review_status" -ne 0 ] || fail "Julien accepted $scenario" || return 1
          assert_contains "$TEST_HOME/review-output" 'Protected repository or Lemurs control state changed during Julien review' || return 1
          ;;
      esac
      if [ "$scenario" = revision ]; then
        [ ! -e "$snapshot" ] || fail "session knowledge snapshot was not cleaned up" || return 1
      else
        [ -f "$snapshot" ] || fail "approval knowledge snapshot was removed" || return 1
      fi
      [ ! -d "$TEST_REPO/.lemurs/.knowledge.lock" ] || fail "publication lock was not released ($provider/$scenario)" || return 1
      trap - EXIT
    done
  done
}

test_julien_review_integrity() {
  for provider in codex claude; do
    for mutation in tracked untracked stage commit backend config identity-new identity-existing knowledge knowledge-mode plan evidence revision final quota; do
      [ "$provider" = codex ] || [ "$mutation" = tracked ] || continue
      new_repo "integrity-$provider-$mutation"
      cd "$TEST_REPO" || return 1
      init_repo || return 1
      prepare_commit_repo || return 1
      HOME="$TEST_HOME" "$LEMURS" config set julien-agent "$provider" >/dev/null || return 1
      HOME="$TEST_HOME" "$LEMURS" config set clover-agent "$provider" >/dev/null || return 1
      printf '%s\n' baseline >source.txt
      git add source.txt && git commit -qm baseline || return 1
      write_active_plan integrity || return 1
      baseline_head=$(git rev-parse HEAD)
      mutation_implementation=""
      mutation_file="$TEST_REPO/source.txt"
      mutation_action=append
      mutation_kind=task
      mutation_review=approve
      mutation_quota=none
      setup_quota_clock
      case "$mutation" in
        untracked|stage)
          mutation_file="$TEST_REPO/new source.txt"
          mutation_implementation=$mutation_file
          [ "$mutation" != stage ] || mutation_action=stage
          ;;
        commit) mutation_action=commit ;;
        backend)
          mutation_backend="$TEST_HOME/backend checkout"
          mkdir -p "$mutation_backend"
          git -C "$mutation_backend" init -q
          mutation_file="$mutation_backend/backend.txt"
          printf '%s\n' baseline >"$mutation_file"
          HOME="$TEST_HOME" "$LEMURS" config set writable-roots "$mutation_backend" >/dev/null || return 1
          ;;
        config) mutation_file="$TEST_REPO/.lemurs/config" ;;
        identity-new|identity-existing)
          mutation_file="$TEST_REPO/.lemurs/project.json"
          if [ "$mutation" = identity-existing ]; then
            printf '{"id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","path":"%s"}\n' "$(pwd -P)" >"$mutation_file"
          fi
          ;;
        knowledge) mutation_file="$TEST_REPO/.lemurs/knowledge.md" ;;
        knowledge-mode) mutation_file="$TEST_REPO/.lemurs/knowledge.md"; mutation_action=mode ;;
        plan) mutation_file="$TEST_REPO/.lemurs/plans/integrity/plan.md" ;;
        evidence) mutation_file="$TEST_REPO/.lemurs/plans/integrity/history/retained.md"; printf '%s\n' retained >"$mutation_file" ;;
        revision)
          mutation_kind=revision; mutation_review=replan
          mutation_file="$TEST_REPO/.lemurs/plans/integrity/revision.md"
          ;;
        final) mutation_kind=final ;;
        quota) mutation_quota=known,none ;;
      esac
      : >"$MOCK_LOG"
      if integrity_output=$(env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" MOCK_QUOTA_TEST=1 \
        MOCK_STATE_DIR="$TEST_HOME/state" MOCK_QUOTA_TASK="$mutation_quota" \
        MOCK_IMPLEMENT_FILE="$mutation_implementation" MOCK_JULIEN_FILE="$mutation_file" MOCK_JULIEN_ACTION="$mutation_action" MOCK_JULIEN_KIND="$mutation_kind" \
        MOCK_REVIEW="$mutation_review" "$LEMURS" mort integrity 2>&1); then
        fail "Julien accepted $provider $mutation mutation"; return 1
      fi
      assert_output_contains "$integrity_output" 'Protected repository or Lemurs control state changed during Julien review' || return 1
      assert_equals "$(grep -Fc "Review kind: $mutation_kind" "$MOCK_LOG")" 1 || return 1
      assert_not_contains "$QUOTA_SLEEP_LOG" 'SLEEP=' || return 1
      assert_not_contains "$TEST_REPO/.lemurs/plans/integrity/plan.md" 'status: completed' || return 1
      if [ "$mutation" != final ]; then
        assert_contains "$TEST_REPO/.lemurs/plans/integrity/plan.md" '### T001 [review]' || return 1
      fi
      if [ "$mutation" = commit ]; then
        assert_equals "$(git rev-list --count "$baseline_head..HEAD")" 1 || return 1
      else
        assert_equals "$(git rev-parse HEAD)" "$baseline_head" || return 1
      fi
      if [ "$mutation_action" = append ]; then
        assert_contains "$mutation_file" julien-mutation || return 1
      elif [ "$mutation_action" = stage ]; then
        git diff --cached --name-only | grep -Fq 'new source.txt' || return 1
      fi
    done

    new_repo "integrity-artifacts-$provider"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    prepare_commit_repo || return 1
    HOME="$TEST_HOME" "$LEMURS" config set julien-agent "$provider" >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set clover-agent "$provider" >/dev/null || return 1
    printf '/target/\n/.m2repo/\n' >>.gitignore
    mkdir target .m2repo
    printf '%s\n' pre-existing >source.txt
    git add source.txt .gitignore && git commit -qm baseline || return 1
    printf '%s\n' mort-dirty >>source.txt
    printf '%s\n' mort-untracked >new.txt
    git add source.txt new.txt && git commit -qm "Retained fixture content" || return 1
    for artifact_dir in "$TEST_REPO/target" "$TEST_REPO/.m2repo" "$TEST_HOME"; do
      [ "$provider" = codex ] || [ "$artifact_dir" = "$TEST_REPO/target" ] || continue
      write_active_plan "artifact-$(basename "$artifact_dir" | tr -cd 'a-z')" || return 1
      env HOME="$TEST_HOME" MOCK_EXPECT_ROOTS=none MOCK_JULIEN_ARTIFACT_DIR="$artifact_dir" \
        "$LEMURS" mort "artifact-$(basename "$artifact_dir" | tr -cd 'a-z')" >/dev/null || return 1
      assert_contains "$artifact_dir/check.txt" verification-artifact || return 1
      assert_contains source.txt mort-dirty || return 1
      assert_equals "$(cat new.txt)" mort-untracked || return 1
    done

    [ "$provider" = codex ] || continue
    write_active_plan no-auto-commit || return 1
    baseline_head=$(python3 -c 'import json; print(json.load(open(".lemurs/plans/no-auto-commit/delivery.json"))["start"])')
    if env HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/mort.txt" MOCK_JULIEN_FILE="$TEST_REPO/source.txt" \
      "$LEMURS" mort no-auto-commit >/dev/null 2>&1; then
      fail 'integrity failure allowed automatic commit'; return 1
    fi
    assert_equals "$(git rev-parse HEAD)" "$baseline_head" || return 1
    assert_contains "$TEST_REPO/.lemurs/plans/no-auto-commit/plan.md" '### T001 [review]' || return 1
  done
}

test_mort_model_default_and_validation() {
  new_repo "model default and validation"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  sed '/^mort_model=/d' "$TEST_REPO/.lemurs/config" >"$TEST_REPO/.lemurs/config.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/config.tmp" "$TEST_REPO/.lemurs/config" || return 1
  default_model=$(HOME="$TEST_HOME" "$LEMURS" config get mort-model) || return 1
  assert_equals "$default_model" default || return 1
  display=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
  case "$display" in *"mort_model=default (default)"*) ;; *) fail "provider-default model source was not displayed"; return 1 ;; esac

  write_active_plan provider-default 2026-07-17T10:00:00Z
  : >"$MOCK_LOG"
  default_output=$(launch_mort provider-default) || return 1
  assert_not_contains "$MOCK_LOG" "--model" || return 1
  case "$default_output" in *"model: provider default"*) ;; *) fail "provider default was not included in startup output"; return 1 ;; esac
  report_file=$(find "$TEST_REPO/.lemurs/plans/provider-default/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Model: `provider default`' || return 1

  HOME="$TEST_HOME" "$LEMURS" config set mort_model configured/model >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-model default >/dev/null || return 1
  write_active_plan invocation-default 2026-07-17T11:00:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    launch_mort invocation-default --interactive >/dev/null || return 1
  assert_not_contains "$MOCK_LOG" "--model" || return 1
  report_file=$(find "$TEST_REPO/.lemurs/plans/invocation-default/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Model: `provider default`' || return 1

  for invalid_command in mort-missing init-missing config-missing mort-empty init-empty config-empty config-multiline; do
    case "$invalid_command" in
      mort-missing) HOME="$TEST_HOME" "$LEMURS" mort validation-plan --model >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      init-missing) HOME="$TEST_HOME" "$LEMURS" init --mort-model >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      config-missing) HOME="$TEST_HOME" "$LEMURS" config set mort-model >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      mort-empty) HOME="$TEST_HOME" "$LEMURS" mort validation-plan --model "" >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      init-empty) HOME="$TEST_HOME" "$LEMURS" init --mort-model "" >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      config-empty) HOME="$TEST_HOME" "$LEMURS" config set mort-model "" >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      config-multiline) HOME="$TEST_HOME" "$LEMURS" config set mort-model $'bad\nmodel' >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
    esac
    if [ "$invalid_status" -eq 0 ]; then
      fail "invalid Mort model input was accepted: $invalid_command"
      return 1
    fi
  done

  init_help=$(HOME="$TEST_HOME" "$LEMURS" init --help) || return 1
  mort_help=$(HOME="$TEST_HOME" "$LEMURS" mort --help) || return 1
  config_help=$(HOME="$TEST_HOME" "$LEMURS" config --help) || return 1
  assert_output_not_contains "$init_help" "--mort-model" || return 1
  assert_output_contains "$mort_help" "--fast" || return 1
  assert_output_contains "$config_help" "mort_model, mort-model" || return 1
  assert_output_contains "$mort_help" "provider model name or default"
}

test_mort_reasoning_effort_config_and_precedence() {
  new_repo "reasoning effort precedence"
  cd "$TEST_REPO" || return 1
  HOME="$TEST_HOME" "$LEMURS" config --global set mort_reasoning_effort xhigh >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" init >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort high >/dev/null || return 1
  init_output=$(HOME="$TEST_HOME" "$LEMURS" init) || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set julien-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set clover-agent codex >/dev/null || return 1
  case "$init_output" in *"mort_reasoning_effort=high"*) ;; *) fail "init did not report Mort reasoning effort"; return 1 ;; esac
  assert_contains "$TEST_REPO/.lemurs/config" "mort_reasoning_effort=high" || return 1
  configured_global=$(HOME="$TEST_HOME" "$LEMURS" config --global get mort-reasoning-effort) || return 1
  assert_equals "$configured_global" xhigh || return 1

  sed '/^mort_reasoning_effort=/d' "$TEST_REPO/.lemurs/config" >"$TEST_REPO/.lemurs/config.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/config.tmp" "$TEST_REPO/.lemurs/config" || return 1
  inherited_effort=$(HOME="$TEST_HOME" "$LEMURS" config get mort-reasoning-effort) || return 1
  assert_equals "$inherited_effort" xhigh || return 1
  display=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
  case "$display" in *"mort_reasoning_effort=xhigh (global)"*) ;; *) fail "global Mort reasoning-effort source was not displayed"; return 1 ;; esac

  write_active_plan global-reasoning 2026-07-17T10:00:00Z
  : >"$MOCK_LOG"
  global_output=$(launch_mort global-reasoning) || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json -c model_reasoning_effort=xhigh" || return 1
  case "$global_output" in *"reasoning effort: xhigh"*) ;; *) fail "global reasoning effort was not included in startup output"; return 1 ;; esac

  HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort medium >/dev/null || return 1
  project_effort=$(HOME="$TEST_HOME" "$LEMURS" config get mort_reasoning_effort) || return 1
  assert_equals "$project_effort" medium || return 1
  display=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
  case "$display" in *"mort_reasoning_effort=medium (project)"*) ;; *) fail "project Mort reasoning-effort source was not displayed"; return 1 ;; esac
  write_active_plan project-reasoning 2026-07-17T11:00:00Z
  : >"$MOCK_LOG"
  project_output=$(launch_mort project-reasoning) || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json -c model_reasoning_effort=medium" || return 1
  assert_output_contains "$project_output" 'reasoning effort: medium' || return 1
  report_file=$(find "$TEST_REPO/.lemurs/plans/project-reasoning/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Reasoning effort: `medium`'
}

test_mort_reasoning_effort_launch_paths_and_defaults() {
  new_repo "reasoning effort launch paths"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort high >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-reasoning-effort none >/dev/null || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new no-maurice-reasoning >/dev/null || return 1
  assert_contains "$MOCK_LOG" "model_reasoning_effort=none" || return 1
  assert_not_contains "$MOCK_LOG" "model_reasoning_effort=high" || return 1
  assert_not_contains "$MOCK_LOG" "--effort" || return 1

  HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort default >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent codex >/dev/null || return 1
  write_active_plan provider-default-reasoning 2026-07-17T14:00:00Z
  : >"$MOCK_LOG"
  default_output=$(launch_mort provider-default-reasoning) || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json -c model_reasoning_effort=low" || return 1
  assert_not_contains "$MOCK_LOG" "--effort" || return 1
  case "$default_output" in *"reasoning effort: model default (low)"*) ;; *) fail "model-default reasoning effort was not included in startup output"; return 1 ;; esac
  report_file=$(find "$TEST_REPO/.lemurs/plans/provider-default-reasoning/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Reasoning effort: `model default (low)`' || return 1

  write_active_plan interactive-model-default-reasoning 2026-07-17T14:15:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    launch_mort interactive-model-default-reasoning --interactive >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=--no-alt-screen -c model_reasoning_effort=low --profile lemurs-interactive-" || return 1

  HOME="$TEST_HOME" "$LEMURS" config set mort-model mock-high-model >/dev/null || return 1
  write_active_plan selected-model-default-reasoning 2026-07-17T14:30:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    launch_mort selected-model-default-reasoning --interactive >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=--no-alt-screen --model mock-high-model -c model_reasoning_effort=high --profile lemurs-interactive-" || return 1
  report_file=$(find "$TEST_REPO/.lemurs/plans/selected-model-default-reasoning/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Reasoning effort: `model default (high)`' || return 1

  HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort high >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort default >/dev/null || return 1
  write_active_plan invocation-default-reasoning 2026-07-17T15:00:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    launch_mort invocation-default-reasoning --interactive >/dev/null || return 1
  assert_not_contains "$MOCK_LOG" "--effort" || return 1
  report_file=$(find "$TEST_REPO/.lemurs/plans/invocation-default-reasoning/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Reasoning effort: `provider default`'
}

test_mort_reasoning_effort_validation_and_help() {
  new_repo "reasoning effort validation"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  for accepted_effort in default none minimal low medium high xhigh max ultra; do
    HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort "$accepted_effort" >/dev/null || {
      fail "valid Mort reasoning effort was rejected: $accepted_effort"
      return 1
    }
  done

  for invalid_command in mort-missing init-missing config-missing mort-empty init-empty config-empty mort-unknown config-multiline; do
    case "$invalid_command" in
      mort-missing) HOME="$TEST_HOME" "$LEMURS" mort validation-plan --reasoning-effort >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      init-missing) HOME="$TEST_HOME" "$LEMURS" init --mort-reasoning-effort >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      config-missing) HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      mort-empty) HOME="$TEST_HOME" "$LEMURS" mort validation-plan --reasoning-effort "" >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      init-empty) HOME="$TEST_HOME" "$LEMURS" init --mort-reasoning-effort "" >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      config-empty) HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort "" >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      mort-unknown) HOME="$TEST_HOME" "$LEMURS" mort validation-plan --reasoning-effort extreme >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
      config-multiline) HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort $'high\nlow' >/dev/null 2>&1 && invalid_status=0 || invalid_status=$? ;;
    esac
    if [ "$invalid_status" -eq 0 ]; then
      fail "invalid Mort reasoning effort was accepted: $invalid_command"
      return 1
    fi
  done

  init_help=$(HOME="$TEST_HOME" "$LEMURS" init --help) || return 1
  mort_help=$(HOME="$TEST_HOME" "$LEMURS" mort --help) || return 1
  config_help=$(HOME="$TEST_HOME" "$LEMURS" config --help) || return 1
  assert_output_not_contains "$init_help" "--mort-reasoning-effort" || return 1
  assert_output_not_contains "$mort_help" "--no-fast" || return 1
  assert_output_contains "$config_help" "mort_reasoning_effort, mort-reasoning-effort" || return 1
  assert_output_contains "$mort_help" "default, none, minimal, low, medium, high, xhigh, max, ultra"
}

test_unsafe_names_and_noninteractive_selector() {
  new_repo "selection"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  if HOME="$TEST_HOME" "$LEMURS" maurice --new '../escape' >/dev/null 2>&1; then
    fail "unsafe plan name was accepted"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" delete-plan '../escape' --yes >/dev/null 2>&1; then
    fail "unsafe plan name was accepted for deletion"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" maurice </dev/null >/dev/null 2>&1; then
    fail "non-interactive Maurice selector was accepted"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" delete-plan </dev/null >/dev/null 2>&1; then
    fail "non-interactive delete selector was accepted"
    return 1
  fi
  [ ! -e "$TEST_REPO/escape" ] || fail "unsafe plan escaped state directory"
}

test_retained_execution_followup_lineage() {
  new_repo "restart-lineage"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  complete_plan restart-root || return 1
  archive_plan_retrospective restart-root || return 1
  root_retrospective=${ARCHIVED_RETROSPECTIVE#"$TEST_REPO"/}
  env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_ORIGIN_CANDIDATE_ACTION=source \
    MOCK_FOLLOWUP_SOURCE="$root_retrospective" "$LEMURS" maurice restart-root --follow-up >/dev/null || return 1
  child_dir="$TEST_REPO/.lemurs/plans/restart-root-followup-1"
  child_origin="$child_dir/history/origin.md"
  cp "$child_origin" "$TEST_TMP/restart-child-origin.md" || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort restart-root-followup-1 >/dev/null || return 1

  python3 "$PROJECT_DIR/tests/retained_execution.py" restart-root >/dev/null 2>&1 || return 1
  root_dir="$TEST_REPO/.lemurs/plans/restart-root"
  [ ! -e "$root_dir/retrospectives" ] || fail "root retrospective remained live after restart" || return 1
  archived_source="$root_dir/executions/1/retrospectives/$(basename -- "$root_retrospective")"
  assert_file "$archived_source" || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort restart-root >/dev/null || return 1

  python3 "$PROJECT_DIR/tests/retained_execution.py" restart-root-followup-1 >/dev/null 2>&1 || return 1
  cmp -s "$TEST_TMP/restart-child-origin.md" "$child_origin" ||
    fail "restart changed authoritative follow-up origin" || return 1
  assert_file "$child_dir/executions/1/history/origin.md" || return 1
  assert_contains "$child_origin" "source_retrospective: $root_retrospective" || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=approve_existing "$LEMURS" maurice restart-root-followup-1 >/dev/null || return 1
  assert_contains "$MOCK_LOG" '# Retrospective: restart-root' || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort restart-root-followup-1 >/dev/null || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice restart-root-followup-1 --follow-up >/dev/null || return 1
  grandchild="$TEST_REPO/.lemurs/plans/restart-root-followup-2"
  assert_contains "$grandchild/history/origin-candidate.md" 'root_plan: restart-root' || return 1
  assert_contains "$grandchild/history/origin-candidate.md" 'parent_plan: restart-root-followup-1' || return 1
  assert_contains "$grandchild/history/origin-candidate.md" 'generation: 2' || return 1
}

create_cleanup_test_worktree() {
  python3 - "$PROJECT_DIR" "$TEST_REPO" "$1" <<'PYTEST'
import sys
from pathlib import Path
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(sys.argv[1]) / 'lib'))
import delivery as d
root = Path(sys.argv[2])
path = d.new_worktree(root, root / '.lemurs/plans' / sys.argv[3], 'draft')
d.git(root, 'worktree', 'add', '--detach', str(path), 'HEAD')
print(path)
PYTEST
}

test_delete_plan_force() {
  new_repo "delete-plan-force"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan abandon-me 2026-07-17T11:00:00Z
  archive="$TEST_REPO/.lemurs/plans/abandon-me/executions/1"
  mkdir -p "$archive"
  python3 - "$TEST_REPO" "$archive" <<'PYTHON'
import json, sys
from pathlib import Path
root, archive = map(Path, sys.argv[1:])
(archive / 'delivery.json').write_text(json.dumps(dict(format=1, checkout=str(root), repository='example/project', prs={'draft': {'number': 1}})))
PYTHON
  # No mock PR exists, so lookup fails without accessing GitHub.
  if output=$(HOME="$TEST_HOME" "$LEMURS" delete-plan abandon-me --yes 2>&1); then
    fail "unverifiable archived PR allowed deletion"; return 1
  fi
  assert_output_contains "$output" 'lemurs delete-plan abandon-me --force' || return 1
  output=$(printf 'n\n' | HOME="$TEST_HOME" "$LEMURS" delete-plan abandon-me --force) || return 1
  assert_output_contains "$output" 'Plan kept: abandon-me' || return 1
  assert_file "$archive/delivery.json" || return 1
  if output=$(printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=request_delete "$LEMURS" maurice abandon-me 2>&1); then
    fail "Maurice deleted an unmerged archived delivery"; return 1
  fi
  assert_output_contains "$output" 'lemurs delete-plan abandon-me --force' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/abandon-me/revision.md" 'status: draft' || return 1
  assert_file "$archive/delivery.json" || return 1
  HOME="$TEST_HOME" "$LEMURS" delete-plan --latest --force --yes >/dev/null || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/abandon-me" ] || fail "forced latest deletion retained plan" || return 1
  write_active_plan named-force 2026-07-17T12:00:00Z
  HOME="$TEST_HOME" "$LEMURS" delete-plan named-force --force --yes >/dev/null || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/named-force" ] || fail "forced named deletion retained plan"
}

test_delete_plans() {
  new_repo "delete-plans"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan delete-me 2026-07-17T11:00:00Z
  if HOME="$TEST_HOME" "$LEMURS" delete delete-me --yes >/dev/null 2>&1; then
    fail "legacy delete command was still accepted"
    return 1
  fi
  deletion_worktree=$(create_cleanup_test_worktree delete-me) || return 1
  printf '%s\n' retained >"$TEST_REPO/.lemurs/plans/delete-me/revision.md"
  printf '%s\n' retained >"$TEST_REPO/.lemurs/plans/delete-me/runs/report.md"
  cancel_output=$(printf 'n\n' | HOME="$TEST_HOME" "$LEMURS" delete-plan delete-me) || return 1
  assert_dir "$TEST_REPO/.lemurs/plans/delete-me" || return 1
  case "$cancel_output" in *"Plan kept: delete-me"*) ;; *) fail "delete cancellation was not reported"; return 1 ;; esac
  assert_dir "$deletion_worktree" || return 1
  printf '%s\n' keep >"$deletion_worktree/unexpected.txt"
  if HOME="$TEST_HOME" "$LEMURS" delete-plan delete-me --yes >/dev/null 2>&1; then
    fail "unsafe worktree did not block deletion"; return 1
  fi
  assert_dir "$TEST_REPO/.lemurs/plans/delete-me" || return 1
  rm "$deletion_worktree/unexpected.txt"
  delete_output=$(printf 'y\n' | HOME="$TEST_HOME" "$LEMURS" delete-plan delete-me) || return 1
  [ ! -e "$deletion_worktree" ] || fail "deletion retained associated worktree" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/delete-me" ] || fail "confirmed plan deletion retained plan data" || return 1
  case "$delete_output" in *"Plan deleted: delete-me"*) ;; *) fail "confirmed deletion was not reported"; return 1 ;; esac

  write_active_plan keep-me 2026-07-17T12:00:00Z
  write_list_plan completed-latest completed 2026-07-17T13:00:00Z 2026-07-17T13:00:00Z
  write_list_plan unsupported-newer active missing 2099-01-01T00:00:00Z
  HOME="$TEST_HOME" "$LEMURS" delete-plan --latest --yes >/dev/null || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/completed-latest" ] || fail "--latest did not include completed plans" || return 1
  assert_dir "$TEST_REPO/.lemurs/plans/unsupported-newer" || fail "--latest selected an unsupported plan" || return 1
  HOME="$TEST_HOME" "$LEMURS" delete-plan unsupported-newer --yes >/dev/null || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/unsupported-newer" ] || fail "explicit deletion retained an unsupported plan" || return 1
  assert_dir "$TEST_REPO/.lemurs/plans/keep-me" || return 1
  HOME="$TEST_HOME" "$LEMURS" delete-plan keep-me -y >/dev/null || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/keep-me" ] || fail "-y did not delete the selected plan" || return 1

  write_list_plan chooser-supported draft 2026-07-17T14:00:00Z 2026-07-17T14:00:00Z
  write_list_plan chooser-unsupported active missing 2026-07-17T15:00:00Z
  if command -v script >/dev/null 2>&1; then
    if script --help >/dev/null 2>&1; then
      (sleep 0.2; printf 'chooser-unsupported\ny\n'; sleep 0.2) |
        script -q -c "env HOME=$TEST_HOME $LEMURS delete-plan" /dev/null >/dev/null || return 1
    else
      (sleep 0.2; printf 'chooser-unsupported\ny\n'; sleep 0.2) |
        script -q /dev/null env HOME="$TEST_HOME" "$LEMURS" delete-plan >/dev/null || return 1
    fi
    [ ! -e "$TEST_REPO/.lemurs/plans/chooser-unsupported" ] ||
      fail "delete chooser did not expose the unsupported plan" || return 1
    assert_dir "$TEST_REPO/.lemurs/plans/chooser-supported" || return 1
  else
    HOME="$TEST_HOME" "$LEMURS" delete-plan chooser-unsupported --yes >/dev/null || return 1
  fi
  HOME="$TEST_HOME" "$LEMURS" delete-plan chooser-supported --yes >/dev/null || return 1
  if HOME="$TEST_HOME" "$LEMURS" delete-plan --latest --yes >/dev/null 2>&1; then
    fail "--latest succeeded without any plans"
    return 1
  fi
}

test_maurice_activation_and_instruction_order() {
  new_repo "maurice-instructions"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  printf '%s\n' ROOT_AGENTS >AGENTS.md
  printf '%s\n' ROOT_CLAUDE >CLAUDE.md
  mkdir -p src
  printf '%s\n' CHILD_AGENTS >src/AGENTS.md
  printf '%s\n' CHILD_CLAUDE >src/CLAUDE.md
  git add AGENTS.md CLAUDE.md src && git commit -qm 'Pinned scoped instructions' || return 1
  setup_delivery_remote || return 1
  printf '%s\n' UNRELATED_ROOT_GUIDANCE >AGENTS.md
  cd src || return 1
  maurice_output=$(env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new instructed) || return 1
  plan_file="$TEST_REPO/.lemurs/plans/instructed/plan.md"
  assert_contains "$plan_file" "status: active" || return 1
  assert_not_contains "$plan_file" "## Open Questions" || return 1
  assert_contains "$MOCK_LOG" "Supplemental CLAUDE.md (repository-root)" || return 1
  assert_contains "$MOCK_LOG" "Primary AGENTS.md (repository-root)" || return 1
  assert_contains "$MOCK_LOG" "Supplemental CLAUDE.md (src)" || return 1
  assert_contains "$MOCK_LOG" "Primary AGENTS.md (src)" || return 1
  assert_not_contains "$MOCK_LOG" UNRELATED_ROOT_GUIDANCE || return 1
  grep -Fqx "VISIBLE=" "$MOCK_LOG" || fail "Maurice received a synthetic visible prompt" || return 1
  assert_contains "$MOCK_LOG" "--profile lemurs-interactive-" || return 1
  assert_contains "$MOCK_LOG" "validate-plan instructed" || return 1
  assert_contains "$MOCK_LOG" "Correct reported errors and rerun after any content changes" || return 1
  assert_contains "$MOCK_LOG" "plan name is only an identifier" || return 1
  assert_contains "$MOCK_LOG" "refer to yourself as Maurice" || return 1
  assert_contains "$MOCK_LOG" "This naming rule applies only to you" || return 1
  assert_contains "$MOCK_LOG" "Do not assign or enforce a persona" || return 1
  assert_contains "$MOCK_LOG" "exhaust relevant code, tests, configuration" || return 1
  assert_contains "$MOCK_LOG" "remaining uncertainty could materially change behavior" || return 1
  assert_contains "$MOCK_LOG" "viable choices and their consequences" || return 1
  assert_contains "$MOCK_LOG" "single request for approval of the complete plan" || return 1
  assert_contains "$MOCK_LOG" "walk through scope, shared decisions, task order, implementation approaches" || return 1
  assert_contains "$MOCK_LOG" 'At Slice, write every task header in the exact form `### TNNN [pending|review|done|blocked] Title`' || return 1
  assert_contains "$MOCK_LOG" "At Review, check every level-three heading against this contract before requesting activation." || return 1
  assert_output_not_contains "$maurice_output" "Approve and activate this plan?" || return 1
  assert_output_not_contains "$maurice_output" "Approve and apply this revision?" || return 1
  case "$maurice_output" in *"Starting the meeting with Maurice for instructed..."*) ;; *) fail "Maurice start message was not reported naturally"; return 1 ;; esac
  supplemental_line=$(grep -n 'Supplemental CLAUDE.md (src)' "$MOCK_LOG" | sed -n '1s/:.*//p')
  primary_line=$(grep -n 'Primary AGENTS.md (src)' "$MOCK_LOG" | sed -n '1s/:.*//p')
  [ "$supplemental_line" -lt "$primary_line" ] || fail "native instructions were not primary at the same scope"
}

test_private_instructions_prompts_and_protection() {
  new_repo "private-instructions-prompts"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  printf '%s\n' 'CHECKED_REPOSITORY_GUIDANCE' >AGENTS.md
  git add AGENTS.md && git commit -qm 'Repository guidance' || return 1
  private_file="$TEST_REPO/.lemurs/instructions.md"

  : >"$MOCK_LOG"
  activate_plan private-empty 2 || return 1
  assert_not_contains "$MOCK_LOG" "Private repository guidance (.lemurs/instructions.md)" || return 1
  assert_contains "$MOCK_LOG" "--- Repository knowledge (.lemurs/knowledge.md) ---" || return 1

  rm -f "$private_file" || return 1
  : >"$MOCK_LOG"
  if private_missing_output=$(env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new private-absent 2>&1); then
    fail "Maurice accepted missing private guidance"; return 1
  fi
  assert_output_contains "$private_missing_output" "run lemurs init" || return 1
  [ ! -s "$MOCK_LOG" ] || fail "missing private guidance launched a provider" || return 1
  env HOME="$TEST_HOME" "$LEMURS" init >/dev/null || return 1
  assert_file "$private_file" || return 1
  [ ! -s "$private_file" ] || fail "init did not restore empty private guidance" || return 1
  assert_equals "$(file_mode "$private_file")" 600 || return 1

  mv "$private_file" "$TEST_HOME/private-symlink-target" || return 1
  ln -s "$TEST_HOME/private-symlink-target" "$private_file" || return 1
  if private_unsafe_output=$(env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new private-symlink 2>&1); then
    fail "Maurice accepted symlinked private guidance"; return 1
  fi
  assert_output_contains "$private_unsafe_output" "not a symlink" || return 1
  [ ! -s "$MOCK_LOG" ] || fail "symlinked private guidance launched a provider" || return 1
  rm "$private_file" || return 1
  mv "$TEST_HOME/private-symlink-target" "$private_file" || return 1

  printf '%s\n' 'PRIVATE_REPOSITORY_GUIDANCE_MARKER' >"$private_file"
  printf '%s\n' 'REPOSITORY_KNOWLEDGE_MARKER' >"$TEST_REPO/.lemurs/knowledge.md"
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new private-maurice >/dev/null || return 1
  assert_contains "$MOCK_LOG" "PRIVATE_REPOSITORY_GUIDANCE_MARKER" || return 1
  assert_contains "$MOCK_LOG" "REPOSITORY_KNOWLEDGE_MARKER" || return 1
  assert_contains "$MOCK_LOG" "Lemurs workflow and format contracts are authoritative" || return 1
  assert_contains "$MOCK_LOG" "checked-in AGENTS.md and CLAUDE.md repository instructions come next" || return 1
  built_in_line=$(grep -n -- '--- Lemurs maurice instructions ---' "$MOCK_LOG" | sed -n '1s/:.*//p')
  checked_line=$(grep -n -- '--- Primary AGENTS.md (repository-root) ---' "$MOCK_LOG" | sed -n '1s/:.*//p')
  private_line=$(grep -n -- '--- Private repository guidance (.lemurs/instructions.md) ---' "$MOCK_LOG" | sed -n '1s/:.*//p')
  knowledge_line=$(grep -n -- '--- Repository knowledge (.lemurs/knowledge.md) ---' "$MOCK_LOG" | sed -n '1s/:.*//p')
  [ "$built_in_line" -lt "$checked_line" ] || fail "checked-in guidance preceded Lemurs workflow rules" || return 1
  [ "$checked_line" -lt "$private_line" ] || fail "private guidance preceded checked-in repository instructions" || return 1
  [ "$private_line" -lt "$knowledge_line" ] || fail "repository knowledge was not the lowest-priority prompt layer" || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort private-empty --one-task >/dev/null || return 1
  assert_contains "$MOCK_LOG" "--- Lemurs mort instructions ---" || return 1
  assert_contains "$MOCK_LOG" "PRIVATE_REPOSITORY_GUIDANCE_MARKER" || return 1
  assert_contains "$MOCK_LOG" "REPOSITORY_KNOWLEDGE_MARKER" || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort private-empty >/dev/null || return 1
  assert_contains "$MOCK_LOG" "--- Lemurs mort instructions ---" || return 1
  assert_contains "$MOCK_LOG" "PRIVATE_REPOSITORY_GUIDANCE_MARKER" || return 1

  activate_plan private-julien-review || return 1
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_REVIEW=replan MOCK_REPLAN_RESULT=escalate \
    "$LEMURS" mort private-julien-review >/dev/null 2>&1; then
    fail "private-guidance Julien review fixture unexpectedly completed"
    return 1
  fi
  assert_contains "$MOCK_LOG" "--- Lemurs maurice instructions ---" || return 1
  assert_contains "$MOCK_LOG" "--- Lemurs julien instructions ---" || return 1
  assert_contains "$MOCK_LOG" "REPOSITORY_KNOWLEDGE_MARKER" || return 1
  private_prompt_count=$(grep -Fc -- '--- Private repository guidance (.lemurs/instructions.md) ---' "$MOCK_LOG")
  [ "$private_prompt_count" -ge 3 ] || fail "private guidance did not reach Mort, Maurice, and Julien" || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice private-empty --retro >/dev/null || return 1
  assert_contains "$MOCK_LOG" "--- Lemurs retrospective instructions ---" || return 1
  assert_contains "$MOCK_LOG" "PRIVATE_REPOSITORY_GUIDANCE_MARKER" || return 1
  assert_contains "$MOCK_LOG" "REPOSITORY_KNOWLEDGE_MARKER" || return 1
}

test_interactive_private_instructions_confirmation() {
  new_repo "private-instructions-confirmation"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  private_file="$TEST_REPO/.lemurs/instructions.md"
  printf '%s\n' 'PRIVATE_BASELINE' >"$private_file"
  chmod 640 "$private_file" || return 1

  private_no_change_output=$(env HOME="$TEST_HOME" MOCK_ACTION=save \
    "$LEMURS" maurice --new private-no-change 2>&1) || return 1
  assert_output_not_contains "$private_no_change_output" "Keep changes to .lemurs/instructions.md?" || return 1
  assert_equals "$(file_mode "$private_file")" 640 || return 1

  private_yes_output=$(printf 'yes\n' | env HOME="$TEST_HOME" MOCK_ACTION=activate \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=append \
    "$LEMURS" maurice --new private-yes 2>&1) || return 1
  assert_output_contains "$private_yes_output" "Proposed changes to .lemurs/instructions.md:" || return 1
  assert_output_contains "$private_yes_output" "+PROPOSED_PRIVATE_GUIDANCE" || return 1
  assert_output_contains "$private_yes_output" "Keep changes to .lemurs/instructions.md? [y/N]" || return 1
  assert_contains "$private_file" "PROPOSED_PRIVATE_GUIDANCE" || return 1
  assert_equals "$(file_mode "$private_file")" 600 || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/private-yes/plan.md" "status: active" || return 1

  printf 'yes\n' | env HOME="$TEST_HOME" MOCK_ACTION=save \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=clear \
    "$LEMURS" maurice --new private-clear >/dev/null || return 1
  assert_file "$private_file" || return 1
  [ ! -s "$private_file" ] || fail "accepted clearing left private guidance contents" || return 1
  assert_equals "$(file_mode "$private_file")" 600 || return 1
  : >"$MOCK_LOG"

  printf 'yes\n' | env HOME="$TEST_HOME" MOCK_ACTION=save \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=replace \
    "$LEMURS" maurice --new private-replace >/dev/null || return 1
  assert_not_contains "$MOCK_LOG" "Private repository guidance (.lemurs/instructions.md)" || return 1
  assert_contains "$private_file" "PROPOSED_PRIVATE_GUIDANCE" || return 1
  assert_equals "$(file_mode "$private_file")" 600 || return 1

  chmod 640 "$private_file" || return 1
  cp "$private_file" "$TEST_HOME/private-delete-before" || return 1
  if private_delete_output=$(printf 'yes\n' | env HOME="$TEST_HOME" MOCK_ACTION=activate \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=delete \
    "$LEMURS" maurice --new private-delete 2>&1); then
    fail "Maurice accepted private-guidance deletion"; return 1
  fi
  assert_output_contains "$private_delete_output" "deleting .lemurs/instructions.md is invalid" || return 1
  assert_output_not_contains "$private_delete_output" "Keep changes to .lemurs/instructions.md?" || return 1
  cmp -s "$TEST_HOME/private-delete-before" "$private_file" ||
    fail "deleted private guidance was not restored" || return 1
  assert_equals "$(file_mode "$private_file")" 640 || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/private-delete/plan.md" "status: draft" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/private-delete/history/activation.md" ] ||
    fail "deletion session activated its plan" || return 1

  complete_plan private-retro-delete || return 1
  if private_delete_output=$(printf 'yes\n' | env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=2 MOCK_RETROSPECTIVE_PARTIAL=0 \
    MOCK_RETROSPECTIVE_MISSED=0 MOCK_RETROSPECTIVE_UNCLEAR=0 \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=delete \
    "$LEMURS" maurice private-retro-delete --retro 2>&1); then
    fail "retrospective accepted private-guidance deletion"; return 1
  fi
  assert_output_contains "$private_delete_output" "deleting .lemurs/instructions.md is invalid" || return 1
  assert_output_not_contains "$private_delete_output" "Keep changes to .lemurs/instructions.md?" || return 1
  cmp -s "$TEST_HOME/private-delete-before" "$private_file" ||
    fail "retrospective did not restore deleted private guidance" || return 1
  assert_equals "$(file_mode "$private_file")" 640 || return 1
  assert_file "$TEST_REPO/.lemurs/plans/private-retro-delete/retrospective.md" || return 1
  if find "$TEST_REPO/.lemurs/plans/private-retro-delete/retrospectives" -type f -name '*.md' 2>/dev/null | grep -q .; then
    fail "deletion session archived its retrospective"; return 1
  fi

  printf '%s\n' 'PRIVATE_REJECTION_BASELINE' >"$private_file"
  chmod 600 "$private_file" || return 1
  cp "$private_file" "$TEST_HOME/private-rejection-before" || return 1
  printf 'no\n' | env HOME="$TEST_HOME" MOCK_ACTION=activate \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=append \
    "$LEMURS" maurice --new private-no >/dev/null || return 1
  cmp -s "$TEST_HOME/private-rejection-before" "$private_file" ||
    fail "rejected private-guidance edit was not restored" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/private-no/plan.md" "status: active" || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=activate \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=append \
    "$LEMURS" maurice --new private-eof </dev/null >/dev/null || return 1
  cmp -s "$TEST_HOME/private-rejection-before" "$private_file" ||
    fail "EOF did not restore private guidance" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/private-eof/plan.md" "status: active" || return 1

  complete_plan private-retro-yes || return 1
  printf 'yes\n' | env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=2 MOCK_RETROSPECTIVE_PARTIAL=0 \
    MOCK_RETROSPECTIVE_MISSED=0 MOCK_RETROSPECTIVE_UNCLEAR=0 \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=append \
    "$LEMURS" maurice private-retro-yes --retro >/dev/null || return 1
  find "$TEST_REPO/.lemurs/plans/private-retro-yes/retrospectives" -type f -name '*.md' |
    grep -q . || fail "accepted private-guidance edit retained an approved retrospective" || return 1
  assert_contains "$private_file" "PROPOSED_PRIVATE_GUIDANCE" || return 1

  complete_plan private-retro-no || return 1
  cp "$private_file" "$TEST_HOME/private-retro-no-before" || return 1
  printf 'no\n' | env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=2 MOCK_RETROSPECTIVE_PARTIAL=0 \
    MOCK_RETROSPECTIVE_MISSED=0 MOCK_RETROSPECTIVE_UNCLEAR=0 \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=append \
    "$LEMURS" maurice private-retro-no --retro >/dev/null || return 1
  find "$TEST_REPO/.lemurs/plans/private-retro-no/retrospectives" -type f -name '*.md' |
    grep -q . || fail "restored private-guidance edit retained an approved retrospective" || return 1
  cmp -s "$TEST_HOME/private-retro-no-before" "$private_file" ||
    fail "retrospective rejection did not restore private guidance" || return 1

  cp "$private_file" "$TEST_HOME/private-provider-failure-before" || return 1
  if printf 'no\n' | env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_EXIT=7 \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=append \
    "$LEMURS" maurice --new private-provider-failure >/dev/null 2>&1; then
    fail "provider failure was hidden by private-guidance restoration"
    return 1
  else
    private_provider_status=$?
  fi
  assert_equals "$private_provider_status" 7 || return 1
  cmp -s "$TEST_HOME/private-provider-failure-before" "$private_file" ||
    fail "provider failure did not restore rejected private guidance" || return 1

  private_interrupt_ready="$TEST_HOME/private-interrupt-ready"
  private_interrupt_release="$TEST_HOME/private-interrupt-release"
  private_interrupt_output="$TEST_REPO/private-interrupt-output"
  cp "$private_file" "$TEST_HOME/private-interrupt-before" || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=save \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=append \
    MOCK_PRIVATE_READY_FILE="$private_interrupt_ready" MOCK_PRIVATE_RELEASE_FILE="$private_interrupt_release" \
    "$LEMURS" maurice --new private-interrupt </dev/null >"$private_interrupt_output" 2>&1 &
  private_interrupt_pid=$!
  wait_for_file "$private_interrupt_ready" || return 1
  kill -TERM "$private_interrupt_pid" || return 1
  : >"$private_interrupt_release"
  if wait "$private_interrupt_pid"; then
    fail "interrupted Maurice session exited successfully"
    return 1
  else
    private_interrupt_status=$?
  fi
  assert_equals "$private_interrupt_status" 130 || return 1
  cmp -s "$TEST_HOME/private-interrupt-before" "$private_file" ||
    fail "interruption did not restore private guidance" || return 1

  if printf 'no\n' | env HOME="$TEST_HOME" MOCK_ACTION=save \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=directory MOCK_PRIVATE_DIRECT=1 \
    "$LEMURS" maurice --new private-restore-failure >/dev/null 2>&1; then
    fail "private-guidance restoration failure was accepted"
    return 1
  fi
  assert_dir "$private_file" || return 1
  rmdir "$private_file" || return 1
  printf '%s\n' 'PRIVATE_BASELINE_RECOVERED' >"$private_file"
  chmod 600 "$private_file" || return 1
}

test_autonomous_private_instructions_restoration() {
  new_repo "private-instructions-autonomous"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  private_file="$TEST_REPO/.lemurs/instructions.md"
  printf '%s\n' 'PRIVATE_AUTONOMOUS_BASELINE' >"$private_file"
  cp "$private_file" "$TEST_HOME/private-autonomous-before" || return 1

  activate_plan private-auto-mort || return 1
  private_mort_output=$(
    env HOME="$TEST_HOME" MOCK_OUTCOME=done \
      MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=append MOCK_PRIVATE_MUTATE_ROLE=mort \
      "$LEMURS" mort private-auto-mort 2>&1
  ) && {
    fail "autonomous Mort retained a private-guidance edit"
    return 1
  }
  assert_output_not_contains "$private_mort_output" "Keep changes to .lemurs/instructions.md?" || return 1
  cmp -s "$TEST_HOME/private-autonomous-before" "$private_file" ||
    fail "autonomous Mort did not restore private guidance" || return 1

  activate_plan private-auto-maurice || return 1
  private_maurice_output=$(
    env HOME="$TEST_HOME" MOCK_OUTCOME=blocked \
      MOCK_REVIEW=replan MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=append MOCK_PRIVATE_MUTATE_ROLE=maurice-replan \
      "$LEMURS" mort private-auto-maurice --max-retries 1 2>&1
  ) && {
    fail "autonomous Maurice retained a private-guidance edit"
    return 1
  }
  assert_output_not_contains "$private_maurice_output" "Keep changes to .lemurs/instructions.md?" || return 1
  cmp -s "$TEST_HOME/private-autonomous-before" "$private_file" ||
    fail "autonomous Maurice did not restore private guidance" || return 1

  activate_plan private-auto-julien || return 1
  private_julien_output=$(
    env HOME="$TEST_HOME" MOCK_OUTCOME=done \
      MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=append MOCK_PRIVATE_MUTATE_ROLE=julien \
      "$LEMURS" mort private-auto-julien --max-retries 0 2>&1
  ) && {
    fail "Julien review retained a private-guidance edit"
    return 1
  }
  assert_output_not_contains "$private_julien_output" "Keep changes to .lemurs/instructions.md?" || return 1
  cmp -s "$TEST_HOME/private-autonomous-before" "$private_file" ||
    fail "Julien review did not restore private guidance" || return 1
}

test_task_header_contract_and_activation_validation() {
  new_repo "task header contract"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  for header_defect in stray id status empty; do
    defect_plan="header-$header_defect"
    if header_output=$(env HOME="$TEST_HOME" MOCK_ACTION=activate \
      MOCK_TASK_HEADER_DEFECT="$header_defect" "$LEMURS" maurice --new "$defect_plan" 2>&1); then
      fail "activation accepted the $header_defect task-header defect"
      return 1
    fi
    defect_file="$TEST_REPO/.lemurs/plans/$defect_plan/plan.md"
    assert_contains "$defect_file" "status: draft" || return 1
    [ ! -e "$TEST_REPO/.lemurs/plans/$defect_plan/history/activation.md" ] ||
      fail "invalid $header_defect candidate received an activation snapshot" || return 1
    assert_output_contains "$header_output" "expected: ### TNNN [pending|review|done|blocked] Title" || return 1
    assert_output_contains "$header_output" "level-three headings are reserved for task" || return 1
    assert_output_contains "$header_output" "candidate was retained for the next Maurice session" || return 1
  done

  assert_contains "$TEST_REPO/.lemurs/plans/header-stray/plan.md" "### Implementation Notes" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/header-id/plan.md" "### T01 [pending]" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/header-status/plan.md" "### T001 [ready]" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/header-empty/plan.md" "### T001 [pending]" || return 1
}

test_plan_field_preflight() {
  new_repo "plan field preflight"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan preflight 2026-07-17T12:00:00Z
  local candidate="$TEST_REPO/.lemurs/plans/preflight/plan.md"
  local baseline="$TEST_HOME/preflight-base" schema field style output before provider_before defect
  cp "$candidate" "$baseline"
  for schema in 5; do
    for field in Change 'Done when' Verify; do
      for style in inline nested both missing whitespace empty field task section; do
        awk -v schema="$schema" -v field="$field" -v style="$style" '
          /^lemurs:/ { print "lemurs: " schema; next }
          /^status:/ { print "status: draft"; next }
          /^### T[0-9]/ { in_task = 1 }
          in_task && index($0, "- " field ":") == 1 {
            if (style == "inline") { print; next }
            if (style == "both") print $0
            else if (style != "missing") print "- " field ":   "
            if (style == "nested" || style == "both") {
              print "  - Run the integration tests."
              print "  - Confirm the regression test fails before the fix."
              print "  - Inspect the diff."
            }
            if (style == "empty") print "  -   "
            if (style == "field") print "- Notes: unrelated field\n  - Unrelated content."
            if (style == "task") print "### T002 [pending] Other task\n  - Unrelated content."
            if (style == "section") print "## Other section\n  - Unrelated content."
            next
          }
          { print }
        ' "$baseline" >"$candidate"
        before=$(lemurs_state_snapshot)
        provider_before=$(cat "$MOCK_LOG")
        if output=$(HOME="$TEST_HOME" "$LEMURS" validate-plan preflight 2>&1); then
          case "$style" in inline|nested|both) ;; *) fail "accepted $schema $field $style"; return 1 ;; esac
        else
          case "$style" in
            inline|nested|both) fail "$schema $field $style: $output"; return 1 ;;
            missing) assert_output_contains "$output" "T001 is missing $field" || return 1 ;;
            *) assert_output_contains "$output" "T001 $field needs non-empty" || return 1 ;;
          esac
        fi
        assert_equals "$(lemurs_state_snapshot)" "$before" || return 1
        assert_equals "$(cat "$MOCK_LOG")" "$provider_before" || return 1
      done
    done
  done

  for defect in questions timestamp duplicate status completed approach; do
    awk -v defect="$defect" '
      /^status:/ { print "status: " (defect == "completed" ? "completed" : defect == "status" ? "broken" : "draft"); next }
      /^updated:/ && defect == "timestamp" { print "updated: not-a-date"; next }
      /^name:/ && defect == "duplicate" { print }
      /^- Approach:/ && defect == "approach" { print "- Approach: inline only"; skip = 1; next }
      skip && /^  / { next }
      { skip = 0; print }
      END { if (defect == "questions") print "## Open Questions\n- Unresolved?" }
    ' "$baseline" >"$candidate"
    if HOME="$TEST_HOME" "$LEMURS" validate-plan preflight >/dev/null 2>&1; then
      fail "preflight accepted $defect"; return 1
    fi
  done
  sed -e 's/status: active/status: completed/' -e 's/\[pending\]/[done]/' "$baseline" >"$candidate"
  HOME="$TEST_HOME" "$LEMURS" validate-plan preflight >/dev/null || return 1
  cp "$baseline" "$candidate"
  if HOME="$TEST_HOME" "$LEMURS" validate-plan preflight --revision >/dev/null 2>&1; then
    fail "missing revision fell back to plan.md"; return 1
  fi
  sed 's/status: active/status: draft/' "$baseline" >"${candidate%/*}/revision.md"
  # Validation remains read-only even while a plan is locked.
  mkdir -p "$TEST_REPO/.lemurs/.locks/plans/preflight"
  printf '%s\n' "$$" >"$TEST_REPO/.lemurs/.locks/plans/preflight/pid"
  before=$(lemurs_state_snapshot)
  provider_before=$(cat "$MOCK_LOG")
  env HOME="$TEST_HOME" "$LEMURS" validate-plan preflight --revision >/dev/null || return 1
  assert_equals "$(lemurs_state_snapshot)" "$before" || return 1
  assert_equals "$(cat "$MOCK_LOG")" "$provider_before" || return 1
  printf '\n- Requires:\n  - backend/0123456789abcdef0123456789abcdef/source/api@1 reviewed\n' >>"${candidate%/*}/revision.md"
  before=$(lemurs_state_snapshot)
  output=$(HOME="$TEST_HOME" "$LEMURS" validate-plan preflight --revision) || return 1
  assert_output_contains "$output" 'schema 5' || return 1
  assert_equals "$(lemurs_state_snapshot)" "$before" || return 1
  printf '\n## Open Questions\n- Unresolved?\n' >>"${candidate%/*}/revision.md"
  if HOME="$TEST_HOME" "$LEMURS" validate-plan preflight --revision >/dev/null 2>&1; then
    fail "accepted unresolved revision"; return 1
  fi
  for name in ../preflight missing; do
    if HOME="$TEST_HOME" "$LEMURS" validate-plan "$name" >/dev/null 2>&1; then
      fail "accepted unsafe or missing plan"; return 1
    fi
  done
  for component in "$candidate" "${candidate%/*}" "$TEST_REPO/.lemurs/plans" "$TEST_REPO/.lemurs"; do
    mv "$component" "$component.saved"
    ln -s "$component.saved" "$component"
    output=$(HOME="$TEST_HOME" "$LEMURS" validate-plan preflight 2>&1)
    local result=$?
    rm "$component"
    mv "$component.saved" "$component"
    [ "$result" -ne 0 ] || { fail "accepted symlink $component"; return 1; }
    assert_output_contains "$output" 'symlinked plan storage' || return 1
  done
  cd "$TEST_HOME" || return 1
  HOME="$TEST_HOME" "$LEMURS" validate-plan --help >/dev/null || return 1
}

test_revision_preflight_safety() {
  new_repo "revision preflight safety"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan retire 2026-07-17T12:00:00Z 2 || return 1
  local plan="$TEST_REPO/.lemurs/plans/retire" output before variant
  HOME="$TEST_HOME" python3 -B "$PROJECT_DIR/lib/delivery.py" "$TEST_REPO" tdd-enter retire T001 >/dev/null || return 1
  # Write revision.md as a draft variant of plan.md.
  revise() {
    python3 -B - "$plan/plan.md" "$plan/revision.md" "$1" <<'PYREVISE'
import sys
s = open(sys.argv[1]).read().replace('status: active', 'status: draft')
variant = sys.argv[3]
if variant == 'move':
    s = s.replace('#### C001 ', '#### C002 ')
elif variant == 'kind':
    s = s.replace('- TDD: exception', '- TDD: tests', 1).replace('- TDD: exception', '- TDD: implementation T001', 1)
elif variant == 'remove':
    s = s[:s.index('### T002')].replace('- Tasks: T001 T002', '- Tasks: T001')
elif variant == 'noop':
    s = s.replace('Implement the first objective', 'Make no change: the user no longer wants it')
    s = s.replace('- Change: Implement the selected behavior.', '- Change: None. Retired because the user no longer wants it.', 1)
open(sys.argv[2], 'w').write(s)
PYREVISE
  }
  for variant in move kind remove; do
    revise "$variant" || return 1
    before=$(lemurs_state_snapshot)
    if output=$(HOME="$TEST_HOME" "$LEMURS" validate-plan retire --revision 2>&1); then
      fail "preflight accepted unsafe $variant revision"; return 1
    fi
    case "$variant" in
      remove) assert_output_contains "$output" 'revision removed or duplicated stable task ID T002' || return 1 ;;
      *) assert_output_contains "$output" 'T001 already started as TDD exception in C001; keep its TDD field and Review Commits group' || return 1 ;;
    esac
    assert_equals "$(lemurs_state_snapshot)" "$before" || return 1
  done
  revise move || return 1
  for action in save approve_existing; do
    if output=$(HOME="$TEST_HOME" MOCK_ACTION=$action "$LEMURS" maurice retire </dev/null 2>&1); then
      fail "meeting applied a moved started task ($action)"; return 1
    fi
    assert_output_contains "$output" 'T001 already started as TDD exception in C001' || return 1
    assert_output_contains "$output" 'unsafe revision was retained and not applied' || return 1
    assert_not_contains "$plan/plan.md" 'C002' || return 1
  done
  revise noop || return 1
  before=$(lemurs_state_snapshot)
  HOME="$TEST_HOME" "$LEMURS" validate-plan retire --revision >/dev/null || return 1
  assert_equals "$(lemurs_state_snapshot)" "$before" || return 1
  HOME="$TEST_HOME" MOCK_ACTION=approve_existing "$LEMURS" maurice retire </dev/null >/dev/null 2>&1 || return 1
  assert_contains "$plan/plan.md" 'Make no change: the user no longer wants it' || return 1
}

test_plan_field_activation() {
  new_repo "plan field activation"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan template 2026-07-17T12:00:00Z
  local schema mode name file output
  for schema in 5; do
    for mode in nested empty; do
      name="fields-$schema-$mode"
      env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new "$name" >/dev/null || return 1
      file="$TEST_REPO/.lemurs/plans/$name/plan.md"
      awk -v schema="$schema" -v name="$name" -v mode="$mode" '
        /^lemurs:/ { print "lemurs: " schema; next }
        /^name:/ { print "name: " name; next }
        /^status:/ { print "status: draft"; next }
        /^### T[0-9]/ { in_task = 1 }
        in_task && /^- (Change|Done when|Verify):/ {
          sub(/:.*/, ":")
          print
          if (mode == "nested") print "  - Concrete task content."
          else print "  -   "
          next
        }
        { print }
      ' "$TEST_REPO/.lemurs/plans/template/plan.md" >"$file"
      if output=$(env HOME="$TEST_HOME" MOCK_ACTION=approve_existing "$LEMURS" maurice "$name" 2>&1); then
        [ "$mode" = nested ] || { fail "activation accepted empty fields"; return 1; }
        assert_contains "$file" 'status: active' || return 1
      else
        [ "$mode" = empty ] || { fail "$output"; return 1; }
        assert_contains "$file" 'status: draft' || return 1
        assert_output_contains "$output" 'T001 Verify needs non-empty' || return 1
        [ ! -e "${file%/*}/history/activation.md" ] || return 1
      fi
    done
  done
}

test_schema5_approach_contract_and_execution_prompts() {
  new_repo "schema 5 approach contract"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new structured-draft >/dev/null || return 1
  structured_draft="$TEST_REPO/.lemurs/plans/structured-draft/plan.md"
  assert_contains "$structured_draft" "lemurs: 5" || return 1
  assert_contains "$structured_draft" "- Approach:" || return 1
  assert_contains "$structured_draft" "  - Identify the relevant components or interfaces and the implementation sequence." || return 1

  for approach_defect in missing empty malformed; do
    defect_plan="approach-$approach_defect"
    if env HOME="$TEST_HOME" MOCK_ACTION=approve_existing MOCK_APPROACH_DEFECT="$approach_defect" \
      "$LEMURS" maurice --new "$defect_plan" >/dev/null 2>&1; then
      fail "schema-5 activation accepted a $approach_defect approach"
      return 1
    fi
    defect_file="$TEST_REPO/.lemurs/plans/$defect_plan/plan.md"
    assert_contains "$defect_file" "lemurs: 5" || return 1
    assert_contains "$defect_file" "status: draft" || return 1
  done

  activate_plan approach-prompts 2 || return 1
  prompt_plan="$TEST_REPO/.lemurs/plans/approach-prompts/plan.md"
  assert_contains "$prompt_plan" "lemurs: 5" || return 1
  assert_contains "$prompt_plan" "  - Extend the existing component boundary, then connect the dependent behavior." || return 1
  assert_contains "$prompt_plan" "  - Preserve compatibility and cover success and expected failure paths with focused tests." || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort approach-prompts --one-task >/dev/null || return 1
  assert_contains "$MOCK_LOG" "--- Selected task ---" || return 1
  assert_contains "$MOCK_LOG" "  - Extend the existing component boundary, then connect the dependent behavior." || return 1
  assert_contains "$MOCK_LOG" "  - Preserve compatibility and cover success and expected failure paths with focused tests." || return 1
  assert_contains "$MOCK_LOG" "Treat the selected task's required Approach as binding for behavior, architecture, interfaces, and constraints." || return 1
  assert_contains "$MOCK_LOG" "Treat the supplied Approach as binding for behavior, architecture, interfaces, and constraints" || return 1
  assert_contains "$MOCK_LOG" "adapt stale names, paths, or local mechanics" || return 1
  assert_contains "$MOCK_LOG" "report any such adaptation in the implementation summary" || return 1
  assert_contains "$MOCK_LOG" 'report `blocked` rather than silently replanning' || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort approach-prompts >/dev/null || return 1
  assert_contains "$prompt_plan" "status: completed" || return 1
  assert_contains "$MOCK_LOG" "Treat the selected task's required Approach as binding for behavior, architecture, interfaces, and constraints." || return 1
  assert_contains "$MOCK_LOG" "Treat the supplied Approach as binding for behavior, architecture, interfaces, and constraints" || return 1
}

test_unsupported_schemas() {
  new_repo schema-cutoff
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan current 2026-07-17T10:00:00Z || return 1
  HOME="$TEST_HOME" python3 "$PROJECT_DIR/tests/schemas.py" "$LEMURS" "$TEST_REPO"
}

test_current_contract_rejections_before_execution() {
  new_repo "current contract rejections"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  write_active_plan schema-one-cutoff 2026-07-17T10:00:00Z
  sed 's/^lemurs: 5$/lemurs: 1/' "$TEST_REPO/.lemurs/plans/schema-one-cutoff/plan.md" \
    >"$TEST_REPO/.lemurs/plans/schema-one-cutoff/plan.md.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/plans/schema-one-cutoff/plan.md.tmp" \
    "$TEST_REPO/.lemurs/plans/schema-one-cutoff/plan.md"
  assert_unsupported_without_mutation_or_provider schema-one-cutoff maurice schema-one-cutoff || return 1

  for metadata_field in created updated; do
    metadata_plan="missing-${metadata_field//_/-}"
    write_active_plan "$metadata_plan" 2026-07-17T11:00:00Z
    sed "/^$metadata_field:/d" "$TEST_REPO/.lemurs/plans/$metadata_plan/plan.md" \
      >"$TEST_REPO/.lemurs/plans/$metadata_plan/plan.md.tmp" || return 1
    mv -f "$TEST_REPO/.lemurs/plans/$metadata_plan/plan.md.tmp" \
      "$TEST_REPO/.lemurs/plans/$metadata_plan/plan.md"
    assert_unsupported_without_mutation_or_provider "$metadata_plan" mort "$metadata_plan" || return 1
  done

  write_active_plan missing-approach 2026-07-17T12:00:00Z
  awk '
    /^-[[:space:]]*Approach:/ { skip = 1; next }
    skip && /^[[:space:]][[:space:]]+-/ { next }
    { skip = 0; print }
  ' "$TEST_REPO/.lemurs/plans/missing-approach/plan.md" \
    >"$TEST_REPO/.lemurs/plans/missing-approach/plan.md.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/plans/missing-approach/plan.md.tmp" \
    "$TEST_REPO/.lemurs/plans/missing-approach/plan.md"
  if julien_output=$(HOME="$TEST_HOME" "$LEMURS" julien missing-approach 2>&1); then
    fail "removed Julien command was accepted"
    return 1
  fi
  assert_output_contains "$julien_output" 'unknown command: julien' || return 1

  write_active_plan missing-activation 2026-07-17T13:00:00Z
  rm -f "$TEST_REPO/.lemurs/plans/missing-activation/history/activation.md"

  write_active_plan old-revision 2026-07-17T13:30:00Z
  cp "$TEST_REPO/.lemurs/plans/old-revision/plan.md" \
    "$TEST_REPO/.lemurs/plans/old-revision/revision.md" || return 1
  sed 's/^lemurs: 5$/lemurs: 1/' "$TEST_REPO/.lemurs/plans/old-revision/revision.md" \
    >"$TEST_REPO/.lemurs/plans/old-revision/revision.md.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/plans/old-revision/revision.md.tmp" \
    "$TEST_REPO/.lemurs/plans/old-revision/revision.md"
  assert_unsupported_without_mutation_or_provider old-revision maurice old-revision || return 1

  complete_plan completed-missing-approach || return 1
  completed_file="$TEST_REPO/.lemurs/plans/completed-missing-approach/plan.md"
  awk '
    /^-[[:space:]]*Approach:/ { skip = 1; next }
    skip && /^[[:space:]][[:space:]]+-/ { next }
    { skip = 0; print }
  ' "$completed_file" >"$completed_file.tmp" || return 1
  mv -f "$completed_file.tmp" "$completed_file"
  assert_unsupported_without_mutation_or_provider completed-missing-approach \
    maurice completed-missing-approach --retro || return 1

  complete_plan missing-completion || return 1
  rm -f "$TEST_REPO/.lemurs/plans/missing-completion/history/completion.md"
  assert_unsupported_without_mutation_or_provider missing-completion \
    maurice missing-completion --follow-up || return 1
}


test_claude_starts_maurice_without_synthetic_prompt() {
  new_repo "claude-maurice-opener"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent claude >/dev/null || return 1
  printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new claude-plan >/dev/null || return 1
  assert_contains "$MOCK_LOG" "PROVIDER=claude" || return 1
  assert_contains "$MOCK_LOG" "ARGS=--permission-mode auto --append-system-prompt-file" || return 1
  grep -Fqx "VISIBLE=" "$MOCK_LOG" || fail "Claude Maurice received a synthetic visible prompt"
}

setup_quota_clock() {
  quota_bin="$TEST_HOME/quota-bin"
  mkdir -p "$quota_bin"
  export QUOTA_CLOCK="$TEST_HOME/quota-clock" QUOTA_SLEEP_LOG="$TEST_HOME/quota-sleep.log"
  export QUOTA_REAL_DATE=$(command -v date)
  printf '%s\n' 1800000000 >"$QUOTA_CLOCK"
  : >"$QUOTA_SLEEP_LOG"
  cat >"$quota_bin/date" <<'EOF'
#!/usr/bin/env bash
if [ "$*" = +%s ]; then
  cat "$QUOTA_CLOCK"
else
  exec "$QUOTA_REAL_DATE" "$@"
fi
EOF
  cat >"$quota_bin/sleep" <<'EOF'
#!/usr/bin/env bash
printf 'SLEEP=%s\nSLEEP_PID=%s\n' "$1" "$$" >>"$QUOTA_SLEEP_LOG"
if [ -n "${QUOTA_SLEEP_READY:-}" ]; then
  : >"$QUOTA_SLEEP_READY"
  while [ ! -e "$QUOTA_SLEEP_RELEASE" ]; do /bin/sleep 0.05; done
fi
now=$(cat "$QUOTA_CLOCK")
if [ -f "$QUOTA_CLOCK.wake" ]; then
  mv "$QUOTA_CLOCK.wake" "$QUOTA_CLOCK"
else
  printf '%s\n' "$((now + $1))" >"$QUOTA_CLOCK"
fi
EOF
  cat >"$quota_bin/uname" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${MOCK_UNAME_PLATFORM:-Linux}"
EOF
  cat >"$quota_bin/caffeinate" <<'EOF'
#!/usr/bin/env bash
printf 'CAFFEINATE=%s\nCAFFEINATE_PID=%s\n' "$*" "$$" >>"$QUOTA_SLEEP_LOG"
shift
"$@" <&0 &
child=$!
trap 'kill "$child" 2>/dev/null; wait "$child" 2>/dev/null; exit 130' TERM INT HUP
wait "$child"
EOF
  chmod +x "$quota_bin/"*
}

test_quota_decoder_signals() {
  quota_fixture="$TEST_TMP/quota.jsonl"
  # Each row is an independent provider session; ~ separates its events.
  while IFS='|' read -r expected events; do
    printf '%s\n' "$events" | tr '~' '\n' >"$quota_fixture"
    quota_decoded=$(awk -f "$PROJECT_DIR/lib/jsonl-decode.awk" "$quota_fixture" | awk -F '\t' '$1 == "quota" { print $2 }')
    assert_equals "${quota_decoded:-none}" "$expected" || return 1
  done <<'EOF'
1800000120|{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1800000120}}~{"type":"assistant","error":"rate_limit"}~{"type":"result","subtype":"success","is_error":true}
unavailable|{"type":"assistant","error":"rate_limit"}
unavailable|{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":"tomorrow"}}
unavailable|{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1800000120.5}}
unavailable|{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1800000120000}}
unavailable|{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1e999}}
unavailable|{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","extra":{"resetsAt":1800000120}}}
1800000120|{"type":"error","code":"usage_limit_reached","reset_at":1800000120}~{"type":"turn.failed","error":{"code":"usage_limit_reached"}}
1800000120|{"type":"turn.failed","error":{"code":"usage_limit_exceeded","resets_at":1800000120}}
unavailable|{"type":"error","message":"You've hit your usage limit. Buy more credits or try again tomorrow."}
unavailable|{"type":"turn.failed","error":{"message":"You have reached your usage limit"}}
unavailable|{"type":"error","code":"rate_limit_exceeded"}
unavailable|{"type":"turn.failed","message":"Usage limit reached"}
unavailable|{"type":"error","codex_error_info":"UsageLimitExceeded"}
none|{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","resetsAt":1800000120}}
none|{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1800000120}}
none|{"type":"assistant","message":"You've hit your usage limit"}~{"type":"item.completed","item":{"type":"command_execution","error":{"code":"usage_limit_reached"}}}
none|{"type":"error","message":"Tool output says: You've hit your usage limit"}
none|{"type":"error","error":{"code":"insufficient_quota","message":"You have reached your usage limit. Billing required."}}
none|{"type":"turn.failed","error":{"code":"context_length_exceeded","message":"context exhausted"}}
none|{"type":"error","error":{"code":"authentication_error","message":"You have reached your usage limit"}}
none|{"type":"error","error":{"code":"credits_required","message":"Credits required"}}
none|{"type":"error","message":"connection failed"}
none|{"type":"error","code":"usage_limit_reached"}~{"type":"turn.completed"}
none|{"type":"rate_limit_event","rate_limit_info":{"status":"rejected"}}~{"type":"result","subtype":"success","is_error":false}
none|{"type":"rate_limit_event","rate_limit_info":{"status":"rejected"}}~{"type":"assistant","error":"billing_error"}~{"type":"result","is_error":true}
none|{"type":"error","code":"usage_limit_reached"}~{"type":"turn.failed","error":{"code":"context_length_exceeded"}}
none|{"type":"error","code":"usage_limit_reached"}~{"type":"broken"
EOF
}

test_quota_mort_waits() {
  new_repo quota-mort
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  setup_quota_clock
  mkdir "$TEST_REPO/quota-writable"
  HOME="$TEST_HOME" "$LEMURS" config set mort-writable-roots "$TEST_REPO/quota-writable" >/dev/null || return 1
  for provider in codex claude; do
    HOME="$TEST_HOME" "$LEMURS" config set mort-agent "$provider" >/dev/null || return 1
    activate_plan "quota-$provider" || return 1
    : >"$MOCK_LOG"
    : >"$QUOTA_SLEEP_LOG"
    HOME="$TEST_HOME" "$LEMURS" config set mort-model mock-high-model >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort high >/dev/null || return 1
    quota_output=$(env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" MOCK_QUOTA_TEST=1 \
      MOCK_STATE_DIR="$TEST_HOME/state-$provider" MOCK_COMPACTIONS=1 MOCK_QUOTA_MORT=known,weekly,fallback,invalid,expired,assistant,none \
      MOCK_QUOTA_PARTIAL_FILE="$TEST_REPO/partial-$provider.txt" \
      MOCK_QUOTA_EXIT=0 \
      "$LEMURS" mort "quota-$provider" --fast --max-retries 0) || return 1
    assert_equals "$(grep -c '^SLEEP=60$' "$QUOTA_SLEEP_LOG")" 64 || return 1
    assert_launch_speed fast || return 1
    assert_output_contains "$quota_output" "Mort ($provider) usage limit; waiting until" || return 1
    assert_output_contains "$quota_output" "Mort ($provider) resuming after usage limit" || return 1
    assert_output_contains "$quota_output" 'sessions: 13;' || return 1
    assert_equals "$(grep -c 'Mort session finished \[' <<<"$quota_output")" 7 || return 1
    assert_equals "$(grep -c '^QUOTA_SESSION=MORT:' "$MOCK_LOG")" 7 || return 1
    assert_equals "$(grep -c '^QUOTA_SESSION=TASK:' "$MOCK_LOG")" 1 || return 1
    assert_equals "$(grep -c '^QUOTA_SESSION=FINAL:' "$MOCK_LOG")" 1 || return 1
    if [ "$provider" = codex ]; then
      quota_args="ARGS=exec --json --model mock-high-model -c model_reasoning_effort=high -c sandbox_workspace_write.network_access=true --approve-for-me -c approval_policy=on-request --add-dir $TEST_REPO/quota-writable"
    else
      quota_args="ARGS=--output-format stream-json --verbose --permission-mode auto --model mock-high-model --effort high --add-dir $TEST_REPO/quota-writable"
    fi
    assert_equals "$(grep -Fc "$quota_args" "$MOCK_LOG")" 7 || return 1
    assert_contains "$MOCK_LOG" '--- Usage-limit continuation ---' || return 1
    assert_contains "$MOCK_LOG" '--- Refreshed worktree status ---' || return 1
    assert_contains "$MOCK_LOG" "?? partial-$provider.txt" || return 1
    assert_contains "$TEST_REPO/partial-$provider.txt" retained-quota-work || return 1
    quota_report=$(find "$TEST_REPO/.lemurs/plans/quota-$provider/runs" -name '*.md' | head -1)
    assert_contains "$quota_report" 'Context compactions observed: `7`' || return 1
    assert_contains "$quota_report" 'Compaction telemetry coverage: `complete`' || return 1
    assert_contains "$quota_report" '## Quota waits' || return 1
    assert_equals "$(grep -c 'Interrupted session:' "$quota_report")" 6 || return 1
    assert_contains "$quota_report" 'elapsed seconds: 604865;' || return 1
    assert_contains "$quota_report" '- Elapsed seconds: `0`' || return 1
    assert_contains "$quota_report" '- Provider status: `success`' || return 1
    assert_contains "$quota_report" 'Session status: usage_limit; elapsed seconds: 0' || return 1
    assert_contains "$quota_report" 'cached 2; output 3;' || return 1
    assert_not_contains "$quota_report" 'stale quota result' || return 1
    assert_contains "$TEST_REPO/.lemurs/plans/quota-$provider/plan.md" 'status: completed' || return 1
  done
}

test_quota_reviews_and_replan() {
  new_repo quota-reviews
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  setup_quota_clock
  mkdir -p "$TEST_HOME/shared cache"
  HOME="$TEST_HOME" "$LEMURS" config set writable-roots "$TEST_HOME/shared cache" >/dev/null || return 1
  export MOCK_EXPECT_ROOTS="$TEST_HOME/shared cache"
  for provider in codex claude; do
    HOME="$TEST_HOME" "$LEMURS" config set julien-agent "$provider" >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set clover-agent "$provider" >/dev/null || return 1
    if [ "$provider" = codex ]; then maurice_provider=claude; else maurice_provider=codex; fi
    HOME="$TEST_HOME" "$LEMURS" config set maurice-agent "$maurice_provider" >/dev/null || return 1
    activate_plan "review-quota-$provider" || return 1
    : >"$MOCK_LOG"
    quota_output=$(env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" MOCK_QUOTA_TEST=1 \
      MOCK_COMPACTIONS=1 MOCK_STATE_DIR="$TEST_HOME/review-state-$provider" MOCK_QUOTA_TASK=known,none MOCK_QUOTA_FINAL=fallback,none \
      "$LEMURS" mort "review-quota-$provider" --fast --max-retries 0) || return 1
    assert_launch_speed fast || return 1
    assert_output_contains "$quota_output" 'sessions: 9;' || return 1
    assert_equals "$(grep -c '^QUOTA_SESSION=MORT:' "$MOCK_LOG")" 1 || return 1
    for review in "$TEST_REPO/.lemurs/plans/review-quota-$provider/reviews/"*.md; do
      grep -Eq '^# Julien (task|final) review' "$review" || continue
      assert_contains "$review" 'Context compactions observed: `2`' || return 1
      assert_contains "$review" 'Compaction telemetry coverage: `complete`' || return 1
      assert_contains "$review" '## Quota waits' || return 1
      assert_not_contains "$review" 'stale feedback' || return 1
    done
    activate_plan "replan-quota-$provider" || return 1
    : >"$MOCK_LOG"
    quota_output=$(env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" MOCK_QUOTA_TEST=1 \
      MOCK_STATE_DIR="$TEST_HOME/replan-state-$provider" MOCK_REVIEW_SEQUENCE=replan,approve MOCK_QUOTA_MAURICE=known,none \
      MOCK_QUOTA_REVISION=weekly,none MOCK_QUOTA_RETAIN_REVISION=1 \
      "$LEMURS" mort "replan-quota-$provider" --fast --max-retries 1) || return 1
    assert_launch_speed fast || return 1
    assert_output_contains "$quota_output" 'sessions: 13;' || return 1
    assert_equals "$(grep -c '^QUOTA_SESSION=MORT:' "$MOCK_LOG")" 1 || return 1
    assert_equals "$(grep -c '^QUOTA_SESSION=MAURICE:' "$MOCK_LOG")" 2 || return 1
    assert_equals "$(grep -c '^QUOTA_SESSION=REVISION:' "$MOCK_LOG")" 2 || return 1
    assert_contains "$TEST_REPO/.lemurs/plans/replan-quota-$provider/plan.md" 'retained quota work' || return 1
    quota_record=$(find "$TEST_REPO/.lemurs/plans/replan-quota-$provider/history/revisions" -name record.md | head -1)
    assert_contains "$quota_record" "Interrupted session: Maurice ($maurice_provider)" || return 1
    assert_contains "$quota_record" '## Quota waits' || return 1
  done
}

test_interrupted_blocker_replan() {
  new_repo interrupted-replan
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan recovery "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  setup_quota_clock
  export HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/state"
  export MOCK_QUOTA_TEST=1 MOCK_QUOTA_MAURICE=known,none MOCK_BLOCKER_REVIEW=replan
  export MOCK_OUTCOME_SEQUENCE_T001=blocked,done MOCK_REPLAN_ACTION=pending
  export QUOTA_SLEEP_READY="$TEST_HOME/ready" QUOTA_SLEEP_RELEASE="$TEST_HOME/release"
  PATH="$quota_bin:$PATH" "$LEMURS" mort recovery --one-task --max-retries 1 >"$TEST_HOME/interrupted.out" 2>&1 &
  local pid=$!
  trap 'touch "$QUOTA_SLEEP_RELEASE"' EXIT
  wait_for_file "$QUOTA_SLEEP_READY" || return 1
  kill -TERM "$pid" || return 1
  wait "$pid" && return 1
  local attempt
  for attempt in 1 2; do
    "$LEMURS" mort recovery --interactive --max-retries 1 >"$TEST_HOME/blocked.out" 2>&1 && return 1
    assert_contains "$TEST_HOME/blocked.out" 'Mort outcome: blocked' || return 1
  done
  "$LEMURS" mort recovery --one-task --max-retries 1 >"$TEST_HOME/resumed.out" 2>&1 ||
    { cat "$TEST_HOME/resumed.out"; return 1; }
  assert_contains "$TEST_HOME/resumed.out" 'Resuming interrupted Maurice replan: T001' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/recovery/plan.md" '### T001 [done]' || return 1
  assert_equals "$(grep -c '^QUOTA_SESSION=BLOCKER:' "$MOCK_LOG")" 1 || return 1
  assert_equals "$(grep -c '^QUOTA_SESSION=REVISION:' "$MOCK_LOG")" 1
}

test_quota_failure_boundaries() {
  new_repo quota-failures
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  setup_quota_clock
  for role in MORT TASK FINAL MAURICE REVISION; do
    quota_plan="quota-malformed-$(printf '%s' "$role" | tr A-Z a-z)"
    activate_plan "$quota_plan" || return 1
    : >"$MOCK_LOG"
    : >"$QUOTA_SLEEP_LOG"
    quota_review=approve
    quota_retries=0
    case "$role" in MAURICE|REVISION) quota_review=replan; quota_retries=1 ;; esac
    if env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" MOCK_QUOTA_TEST=1 \
      MOCK_STATE_DIR="$TEST_HOME/$quota_plan-state" "MOCK_QUOTA_$role=known,malformed" MOCK_REVIEW="$quota_review" \
      "$LEMURS" mort "$quota_plan" --max-retries "$quota_retries" >"$TEST_HOME/$quota_plan.out" 2>&1; then
      fail "old $role output satisfied a new result contract"; return 1
    fi
    assert_equals "$(grep -c '^SLEEP=' "$QUOTA_SLEEP_LOG")" 3 || return 1
    assert_equals "$(grep -c "^QUOTA_SESSION=$role:" "$MOCK_LOG")" 2 || return 1
    assert_not_contains "$TEST_REPO/.lemurs/plans/$quota_plan/plan.md" 'status: completed' || return 1
  done
  for retries in 0 1; do
    activate_plan "quota-error-$retries" || return 1
    : >"$MOCK_LOG"
    quota_output=$(env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" MOCK_QUOTA_TEST=1 \
      MOCK_COMPACTIONS=1 MOCK_STATE_DIR="$TEST_HOME/error-$retries-state" MOCK_QUOTA_MORT=known,auth,none \
      "$LEMURS" mort "quota-error-$retries" --max-retries "$retries")
    quota_status=$?
    assert_equals "$quota_status" "$((5 - 5 * retries))" || return 1
    assert_equals "$(grep -c '^QUOTA_SESSION=MORT:' "$MOCK_LOG")" "$((2 + retries))" || return 1
    if [ "$retries" = 1 ]; then
      grep -Fq -- 'Context compactions observed: `2`' "$TEST_REPO/.lemurs/plans/quota-error-$retries/runs/"*.md || return 1
      grep -Fq -- 'Context compactions observed: `1`' "$TEST_REPO/.lemurs/plans/quota-error-$retries/runs/"*.md || return 1
      assert_output_contains "$quota_output" 'Mort attempt 2/2' || return 1
      assert_output_contains "$quota_output" 'sessions: 9;' || return 1
    fi
  done
  for scenario in recovered warning; do
    HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null || return 1
    activate_plan "quota-$scenario" || return 1
    : >"$QUOTA_SLEEP_LOG"
    env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" MOCK_QUOTA_TEST=1 \
      MOCK_STATE_DIR="$TEST_HOME/$scenario-state" "MOCK_QUOTA_MORT=$scenario,none" \
      "$LEMURS" mort "quota-$scenario" --max-retries 0 >/dev/null || return 1
    [ ! -s "$QUOTA_SLEEP_LOG" ] || fail "$scenario triggered a quota wait" || return 1
  done
  activate_plan quota-private || return 1
  printf '%s\n' private-original >"$TEST_REPO/.lemurs/instructions.md"
  : >"$QUOTA_SLEEP_LOG"
  if env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" MOCK_QUOTA_TEST=1 \
    MOCK_STATE_DIR="$TEST_HOME/private-state" MOCK_QUOTA_MORT=known,none \
    MOCK_PRIVATE_FILE="$TEST_REPO/.lemurs/instructions.md" MOCK_PRIVATE_MUTATE_ROLE=mort \
    MOCK_PRIVATE_ACTION_SEQUENCE=none,append \
    "$LEMURS" mort quota-private --max-retries 0 >/dev/null 2>&1; then
    fail "quota relaunch allowed private guidance mutation"; return 1
  fi
  assert_equals "$(cat "$TEST_REPO/.lemurs/instructions.md")" private-original || return 1
  assert_equals "$(grep -c '^SLEEP=' "$QUOTA_SLEEP_LOG")" 3 || return 1
}

test_quota_wait_cancellation_and_follow() {
  new_repo quota-cancellation
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  setup_quota_clock
  quota_mort_pid=""
  quota_follow_pid=""
  quota_release="$TEST_HOME/quota-release"
  quota_signal_cleanup() {
    touch "$quota_release"
    if [ -n "$quota_mort_pid" ]; then
      kill -TERM "$quota_mort_pid" 2>/dev/null || true
      wait "$quota_mort_pid" 2>/dev/null || true
    fi
    if [ -n "$quota_follow_pid" ]; then
      kill -TERM "$quota_follow_pid" 2>/dev/null || true
      wait "$quota_follow_pid" 2>/dev/null || true
    fi
  }
  trap quota_signal_cleanup EXIT
  HOME="$TEST_HOME" "$LEMURS" follow >"$TEST_HOME/quota-follow.out" 2>"$TEST_HOME/quota-follow.err" &
  quota_follow_pid=$!
  wait_for_contains "$TEST_HOME/quota-follow.err" 'waiting for autonomous runs' || return 1
  for scenario in resume mort review; do
    activate_plan "quota-signal-$scenario" || return 1
    quota_ready="$TEST_HOME/quota-ready-$scenario"
    quota_release="$TEST_HOME/quota-release-$scenario"
    quota_role=MORT
    [ "$scenario" != review ] || quota_role=TASK
    : >"$QUOTA_SLEEP_LOG"
    : >"$TEST_HOME/quota-follow.out"
    env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" MOCK_QUOTA_TEST=1 MOCK_UNAME_PLATFORM=Darwin \
      MOCK_STATE_DIR="$TEST_HOME/signal-$scenario-state" "MOCK_QUOTA_$quota_role=weekly,none" \
      QUOTA_SLEEP_READY="$quota_ready" QUOTA_SLEEP_RELEASE="$quota_release" \
      "$LEMURS" mort "quota-signal-$scenario" --max-retries 0 >"$TEST_HOME/signal-$scenario.out" 2>&1 &
    quota_mort_pid=$!
    wait_for_file "$quota_ready" || return 1
    wait_for_contains "$TEST_HOME/quota-follow.out" 'usage limit; waiting until' || return 1
    assert_file "$TEST_REPO/.lemurs/.lock/pid" || return 1
    assert_file "$TEST_REPO/.lemurs/.locks/plans/quota-signal-$scenario/pid" || return 1
    assert_file "$TEST_REPO/.lemurs/.run-events.autonomous.$quota_mort_pid" || return 1
    assert_contains "$QUOTA_SLEEP_LOG" 'CAFFEINATE=-i sleep 60' || return 1
    if HOME="$TEST_HOME" "$LEMURS" mort "quota-signal-$scenario" >"$TEST_HOME/contender.out" 2>&1; then
      fail "another Mort acquired a waiting run's lock"; return 1
    fi
    assert_contains "$TEST_HOME/contender.out" 'state is locked' || return 1
    HOME="$TEST_HOME" "$LEMURS" stop "quota-signal-$scenario" >"$TEST_HOME/stop-$scenario" 2>&1 &
    local stop_waiter=$!
    wait_for_contains "$TEST_HOME/stop-$scenario" 'usage limit; waiting until' || return 1
    if [ "$scenario" = resume ]; then
      touch "$quota_release"
      wait "$quota_mort_pid" && wait "$stop_waiter" || return 1
      wait_for_contains "$TEST_HOME/quota-follow.out" 'resuming after usage limit' || return 1
    else
      kill -TERM "$quota_mort_pid"
      wait "$quota_mort_pid"
      quota_exit=$?
      wait "$stop_waiter" && return 1
      [ "$quota_exit" -ne 0 ] || fail "cancelled quota wait succeeded" || return 1
      if [ "$scenario" = mort ]; then expected_state=pending; else expected_state=review; fi
      assert_contains "$TEST_REPO/.lemurs/plans/quota-signal-$scenario/plan.md" "### T001 [$expected_state]" || return 1
      assert_not_contains "$TEST_HOME/signal-$scenario.out" 'resuming after usage limit' || return 1
    fi
    quota_mort_pid=""
    [ ! -d "$TEST_REPO/.lemurs/.lock" ] || fail "quota wait retained repository lock" || return 1
    [ ! -d "$TEST_REPO/.lemurs/.locks/plans/quota-signal-$scenario" ] || fail "quota wait retained plan lock" || return 1
    while IFS= read -r quota_child; do
      if kill -0 "$quota_child" 2>/dev/null; then
        ps -p "$quota_child" -o pid= -o ppid= -o stat= -o command= >&2
        fail "quota wait left child $quota_child running"; return 1
      fi
    done < <(sed -n 's/^[A-Z_]*_PID=//p' "$QUOTA_SLEEP_LOG")
    wait_for_contains "$TEST_HOME/quota-follow.err" 'autonomous run finished; waiting for the next run' || return 1
  done
  activate_plan quota-cancel-refresh || return 1
  cat >"$quota_bin/git" <<'EOF'
#!/usr/bin/env bash
if [ -s "$QUOTA_SLEEP_LOG" ] && [ ! -e "$QUOTA_CANCELLED" ]; then
  case "$*" in *'status --short --untracked-files=all'*)
    touch "$QUOTA_CANCELLED"
    kill -TERM "$(cat .lemurs/.lock/pid)"
    ;;
  esac
fi
exec "$REAL_GIT" "$@"
EOF
  chmod +x "$quota_bin/git"
  : >"$QUOTA_SLEEP_LOG"
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" MOCK_QUOTA_TEST=1 \
    MOCK_STATE_DIR="$TEST_HOME/cancel-refresh-state" MOCK_QUOTA_MORT=known,none \
    QUOTA_CANCELLED="$TEST_HOME/refresh-cancelled" \
    "$LEMURS" mort quota-cancel-refresh --max-retries 0 >/dev/null 2>&1; then
    fail "cancellation during continuation refresh succeeded"; return 1
  fi
  assert_file "$TEST_HOME/refresh-cancelled" || return 1
  assert_equals "$(grep -c '^QUOTA_SESSION=MORT:' "$MOCK_LOG")" 1 || return 1
}

test_compaction_metadata() {
  python3 "$PROJECT_DIR/tests/compactions.py" || return 1
  new_repo compaction
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  for provider in claude codex; do
    HOME="$TEST_HOME" "$LEMURS" config set mort-agent "$provider" >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set julien-agent "$provider" >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set clover-agent "$provider" >/dev/null || return 1
    write_active_plan "compaction-$provider" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
    compaction_output=$(env HOME="$TEST_HOME" CODEX_HOME="$TEST_HOME/custom-codex" MOCK_COMPACTIONS=1 \
      "$LEMURS" mort "compaction-$provider" --one-task) || return 1
    assert_output_not_contains "$compaction_output" "Mort ($provider) context compaction:" || return 1
    assert_output_not_contains "$compaction_output" "Julien ($provider) context compaction:" || return 1
    assert_output_not_contains "$compaction_output" 'SECRET COMPACTED CONTENT' || return 1
    for compaction_report in "$TEST_REPO/.lemurs/plans/compaction-$provider/"{runs,reviews}/*.md; do
      assert_contains "$compaction_report" 'Context compactions observed: `1`' || return 1
      assert_contains "$compaction_report" 'Compaction telemetry coverage: `complete`' || return 1
      assert_contains "$compaction_report" '## Context compactions' || return 1
      assert_contains "$compaction_report" "provider: $provider; session:" || return 1
      assert_not_contains "$compaction_report" 'SECRET COMPACTED CONTENT' || return 1
    done
    write_active_plan "compaction-concise-$provider" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
    compaction_output=$(env HOME="$TEST_HOME" MOCK_COMPACTIONS=1 \
      "$LEMURS" mort "compaction-concise-$provider" --one-task) || return 1
    assert_output_not_contains "$compaction_output" 'context compaction:' || return 1
    write_active_plan "compaction-absent-$provider" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
    env HOME="$TEST_HOME" "$LEMURS" mort "compaction-absent-$provider" --one-task >/dev/null || return 1
    for compaction_report in "$TEST_REPO/.lemurs/plans/compaction-absent-$provider/"{runs,reviews}/*.md; do
      if [ "$provider" = claude ] && [[ "$compaction_report" == */runs/* ]]; then
        assert_contains "$compaction_report" 'Context compactions observed: `0`' || return 1
        assert_contains "$compaction_report" 'Compaction telemetry coverage: `complete`' || return 1
      else
        assert_contains "$compaction_report" 'Context compactions observed: `unavailable`' || return 1
        assert_contains "$compaction_report" 'Compaction telemetry coverage: `unavailable`' || return 1
      fi
    done
  done
}

test_jsonl_decoder_provider_fixtures() {
  decoder="$PROJECT_DIR/lib/jsonl-decode.awk"
  fixture="$TEST_TMP/jsonl-provider-fixtures.jsonl"
  decoded="$TEST_TMP/jsonl-provider-fixtures.out"
  cat >"$fixture" <<'EOF'
{"type":"item.completed","item":{"type":"reasoning","text":"hidden thought"}}
{"type":"item.completed","item":{"type":"agent_message","text":"First caf\u00e9 \u03bb literal\\nline\nnext"}}
{"usage":{"item":{"type":"wrong"},"input_tokens":77},"type":"item.completed","item":{"type":"agent_message","content":[{"type":"output_text","text":"Second message with snowman \u2603"}]}}
{"type":"item.started","item":{"type":"command_execution","status":"in_progress","command":"printf hi"}}
{"type":"item.completed","item":{"type":"command_execution","status":"completed","command":"printf hi"}}
{"type":"item.started","item":{"type":"function_call","status":"in_progress","name":"apply_patch"}}
{"type":"item.completed","item":{"type":"exec_command","status":"failed","error":{"message":"command failed cleanly"}}}
{"type":"item.completed","item":{"type":"file_change","status":"completed","changes":[{"path":"lib/jsonl-decode.awk","kind":"update"}]}}
{"input_tokens":999,"item":{"status":"completed","input_tokens":888},"type":"turn.completed","usage":{"input_tokens":2,"output_tokens":1},"status":"success"}
{"type":"item.completed","item":{"type":"agent_message","text":"Finished normally.\nLEMURS_OUTCOME: done\nLEMURS_SUMMARY: final message\nLEMURS_VERIFICATION: ok\nLEMURS_DETAILS: none"}}
{"type":"turn.completed","status":"success","usage":{"input_tokens":12,"cached_input_tokens":3,"output_tokens":4},"item":{"status":"completed"}}
{"item":{"status":"completed","error":{"message":"nested item error must not win"}},"type":"turn.failed","status":"failed","error":{"message":"provider failed"}}
{"type":"assistant","message":"Claude narration with tab\tand quote \"ok\""}
{"type":"assistant","message":{"type":"message","role":"assistant","content":[{"type":"text","text":"Claude nested narration literal\\nline\nnext"}]}}
{"type":"assistant","message":{"type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"bash -n bin/lemurs"}}]}}
{"type":"result","subtype":"success","result":"Claude final","total_cost_usd":0,"usage":{"input_tokens":5,"cache_creation_input_tokens":6,"cache_read_input_tokens":7,"output_tokens":8,"context_window":20}}
not json
{"type":"item.completed","item":{"type":"agent_message","text":"unterminated"}
{"type":"unknown.event","message":"raw json should not leak"}
EOF
  awk -f "$decoder" "$fixture" >"$decoded" || return 1
  assert_contains "$decoded" 'narration	First café λ literal\\nline\nnext' || return 1
  assert_contains "$decoded" "narration	Second message with snowman ☃" || return 1
  assert_contains "$decoded" "tool	printf hi" || return 1
  assert_contains "$decoded" "tool	apply_patch" || return 1
  assert_contains "$decoded" "tool	command failed cleanly" || return 1
  assert_contains "$decoded" "tool	update lib/jsonl-decode.awk" || return 1
  assert_contains "$decoded" "final	Finished normally.\nLEMURS_OUTCOME: done" || return 1
  assert_contains "$decoded" "status	success" || return 1
  assert_contains "$decoded" "status	failed" || return 1
  assert_contains "$decoded" "usage	2		1" || return 1
  assert_contains "$decoded" "usage	12	3	4" || return 1
  assert_contains "$decoded" "provider_error	provider failed" || return 1
  assert_contains "$decoded" 'narration	Claude narration with tab\tand quote "ok"' || return 1
  assert_contains "$decoded" 'narration	Claude nested narration literal\\nline\nnext' || return 1
  assert_contains "$decoded" "tool	bash -n bin/lemurs" || return 1
  assert_contains "$decoded" "final	Claude final" || return 1
  assert_contains "$decoded" "usage	5		8	6	7	20" || return 1
  assert_contains "$decoded" "malformed	line 17" || return 1
  assert_contains "$decoded" "malformed	line 18" || return 1
  assert_not_contains "$decoded" "hidden thought" || return 1
  assert_not_contains "$decoded" "raw json should not leak" || return 1
  assert_not_contains "$decoded" "usage	999" || return 1
  assert_not_contains "$decoded" "usage	77" || return 1
  assert_not_contains "$decoded" "status	completed" || return 1
  assert_not_contains "$decoded" "nested item error must not win" || return 1

  large_fixture="$TEST_TMP/jsonl-large-command.jsonl"
  large_decoded="$TEST_TMP/jsonl-large-command.out"
  awk 'BEGIN {
    block = ""
    for (block_index = 0; block_index < 4096; block_index++) block = block "x"
    printf "{\"type\":\"item.completed\",\"item\":{\"type\":\"command_execution\",\"command\":\"printf large\",\"aggregated_output\":\""
    for (block_index = 0; block_index < 1024; block_index++) printf "%s", block
    print "\",\"exit_code\":0,\"status\":\"completed\"}}"
  }' >"$large_fixture" || return 1
  decoder_started=$(date +%s)
  awk -f "$decoder" "$large_fixture" >"$large_decoded" || return 1
  decoder_elapsed=$(($(date +%s) - decoder_started))
  assert_contains "$large_decoded" "tool	printf large" || return 1
  [ "$(wc -c <"$large_decoded" | tr -d ' ')" -lt 1024 ] || fail "large command output leaked into decoded events" || return 1
  [ "$decoder_elapsed" -le 15 ] || fail "large command event took ${decoder_elapsed}s to decode" || return 1

  large_fixture="$TEST_TMP/jsonl-large-claude-image.jsonl"
  large_decoded="$TEST_TMP/jsonl-large-claude-image.out"
  awk 'BEGIN {
    block = ""
    for (block_index = 0; block_index < 1024; block_index++) block = block "x"
    printf "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_image\",\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\""
    for (block_index = 0; block_index < 320; block_index++) printf "%s", block
    print "\"}}]}]}}"
    print "{\"type\":\"result\",\"subtype\":\"success\",\"result\":\"LEMURS_OUTCOME: done\\nLEMURS_SUMMARY: image transcript decoded\\nLEMURS_VERIFICATION: focused fixture passed\\nLEMURS_DETAILS: none\\nLEMURS_LEARNINGS: none\",\"usage\":{\"input_tokens\":5,\"cache_creation_input_tokens\":6,\"cache_read_input_tokens\":7,\"output_tokens\":8,\"context_window\":20}}"
  }' >"$large_fixture" || return 1
  decoder_started=$(date +%s)
  awk -f "$decoder" "$large_fixture" >"$large_decoded" || return 1
  decoder_elapsed=$(($(date +%s) - decoder_started))
  assert_contains "$large_decoded" "LEMURS_OUTCOME: done" || return 1
  assert_contains "$large_decoded" "LEMURS_SUMMARY: image transcript decoded" || return 1
  assert_contains "$large_decoded" "LEMURS_VERIFICATION: focused fixture passed" || return 1
  assert_contains "$large_decoded" "LEMURS_DETAILS: none" || return 1
  assert_contains "$large_decoded" "LEMURS_LEARNINGS: none" || return 1
  assert_contains "$large_decoded" "usage	5		8	6	7	20" || return 1
  assert_equals "$(wc -l <"$large_decoded" | tr -d ' ')" 3 || return 1
  [ "$decoder_elapsed" -le 15 ] || fail "large Claude image event took ${decoder_elapsed}s to skip" || return 1
}

test_mort_retry_prompt_handoffs() {
  new_repo "standalone retry handoff"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  printf '%s\n' original >invocation-user.txt
  git add invocation-user.txt && git commit -qm "Add user fixture" || return 1
  write_active_plan standalone-retry-handoff || return 1
  if env HOME="$TEST_HOME" MOCK_OUTCOME=retry MOCK_IMPLEMENT_FILE="$TEST_REPO/invocation-user.txt" \
    MOCK_IMPLEMENT_CONTENT=user-change MOCK_MORT_FILE="$TEST_REPO/invocation-scratch.txt" \
    "$LEMURS" mort standalone-retry-handoff --max-retries 0 >/dev/null 2>&1; then
    fail 'retained-work setup unexpectedly completed'; return 1
  fi
  retained_file="$TEST_REPO/retained-retry.txt"
  retry_state="$TEST_HOME/retry-state"
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$retry_state" MOCK_OUTCOME_SEQUENCE_T001=retry,done \
    MOCK_IMPLEMENT_FILE="$retained_file" MOCK_SUMMARY='created retained-retry.txt' \
    "$LEMURS" mort standalone-retry-handoff --max-retries 2 >/dev/null || return 1
  assert_equals "$(grep -Fc -- '--- Previous Mort report ---' "$MOCK_LOG")" 2 || return 1
  assert_contains "$MOCK_LOG" '--- Invocation-start worktree status (pre-existing work) ---' || return 1
  assert_contains "$MOCK_LOG" ' M invocation-user.txt' || return 1
  assert_contains "$MOCK_LOG" '?? invocation-scratch.txt' || return 1
  assert_contains "$MOCK_LOG" '--- Retained retry worktree status (new since invocation start) ---' || return 1
  assert_contains "$MOCK_LOG" '?? retained-retry.txt' || return 1
  assert_contains "$MOCK_LOG" 'created retained-retry.txt' || return 1
  assert_contains "$MOCK_LOG" 'Do not return retry while a command you started is still running.' || return 1

}

test_review_rule_correction() (
  new_repo review-rule-correction
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  printf '%s\n' 'Use single-word status labels.' >>.lemurs/instructions.md
  printf '%s\n' ready >tracked.txt
  printf '%s\n' mort-mutation >legacy.txt
  git add tracked.txt legacy.txt && git commit -qm 'Seed status labels' || return 1
  write_active_plan correction || return 1
  local prompts="$TEST_HOME/mort-prompts"
  local clover_prompt="$TEST_HOME/clover-task.txt"
  HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/state" MOCK_REVIEW_SEQUENCE=revise,approve \
    MOCK_REVIEW_FEEDBACK='Use single-word status labels in tracked.txt.' \
    MOCK_CLOVER_TASK_PROMPT="$clover_prompt" \
    MOCK_IMPLEMENT_FILE="$TEST_REPO/tracked.txt" MOCK_IMPLEMENT_CONTENT=mort-mutation \
    MOCK_MORT_FILE="$TEST_REPO/new.txt" MOCK_MORT_PROMPTS="$prompts" \
    "$LEMURS" mort correction --one-task >/dev/null || return 1
  assert_contains "$prompts/2.txt" 'Use single-word status labels in tracked.txt.' || return 1
  assert_contains "$prompts/2.txt" 'verify the rule against current repository guidance' || return 1
  assert_contains "$prompts/2.txt" 'record the rule, the scope inspected, and any additional occurrences' || return 1
  assert_contains "$prompts/2.txt" 'inspect the complete task diff, including new files' || return 1
  assert_contains "$clover_prompt" 'added and modified content, including new files' || return 1
  assert_contains "$clover_prompt" 'group all confirmed occurrences into one finding' || return 1
  assert_contains "$clover_prompt" 'name every affected file and give representative locations' || return 1
)

test_large_autonomous_prompts() {
  for provider in codex claude; do
    new_repo "large-prompt-$provider"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    HOME="$TEST_HOME" "$LEMURS" config set mort-agent "$provider" >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set julien-agent "$provider" >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set clover-agent "$provider" >/dev/null || return 1
    write_active_plan large-context "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
    python3 - "$TEST_REPO/.lemurs/knowledge.md" <<'PYCONTEXT'
from pathlib import Path
import sys
Path(sys.argv[1]).write_text('CONTEXT_START\n' + 'Retained repository evidence.\n' * 5000 + 'CONTEXT_END\n')
PYCONTEXT
    : >"$MOCK_LOG"
    HOME="$TEST_HOME" MOCK_EXPECT_STDIN=1 "$LEMURS" mort large-context --one-task >/dev/null || return 1
    assert_contains .lemurs/plans/large-context/plan.md 'T001 [done]' || return 1
    assert_contains "$MOCK_LOG" CONTEXT_START || return 1
    assert_contains "$MOCK_LOG" CONTEXT_END || return 1
  done
}

test_interactive_prompt_files() {
  new_repo interactive-prompt-files
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan large-context 2026-07-17T10:00:00Z || return 1
  HOME="$TEST_HOME" python3 "$PROJECT_DIR/tests/interactive_prompts.py" "$LEMURS" "$TEST_REPO" "$TEST_HOME"
}

test_autonomous_provider_idle_sleep_prevention() {
  new_repo "autonomous idle sleep"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  platform_bin="$TEST_HOME/platform-bin"
  caffeinate_log="$TEST_HOME/caffeinate.log"
  mkdir -p "$platform_bin"
  cat >"$platform_bin/uname" <<'MOCK_UNAME'
#!/usr/bin/env bash
printf '%s\n' "${MOCK_UNAME_PLATFORM:-Linux}"
MOCK_UNAME
  cat >"$platform_bin/caffeinate" <<'MOCK_CAFFEINATE'
#!/usr/bin/env bash
printf 'CAFFEINATE=%s\n' "$*" >>"${CAFFEINATE_LOG:?}"
[ "${1:-}" = -i ] || exit 91
shift
exec "$@"
MOCK_CAFFEINATE
  chmod +x "$platform_bin/uname" "$platform_bin/caffeinate"

  write_active_plan macos-idle-sleep || return 1
  env HOME="$TEST_HOME" PATH="$platform_bin:$PATH" MOCK_UNAME_PLATFORM=Darwin \
    CAFFEINATE_LOG="$caffeinate_log" "$LEMURS" mort macos-idle-sleep >/dev/null || return 1
  assert_contains "$caffeinate_log" 'CAFFEINATE=-i codex exec --json' || return 1

  write_active_plan linux-direct-launch || return 1
  caffeinate_count=$(wc -l <"$caffeinate_log" | tr -d ' ')
  env HOME="$TEST_HOME" PATH="$platform_bin:$PATH" MOCK_UNAME_PLATFORM=Linux \
    CAFFEINATE_LOG="$caffeinate_log" "$LEMURS" mort linux-direct-launch >/dev/null || return 1
  assert_equals "$(wc -l <"$caffeinate_log" | tr -d ' ')" "$caffeinate_count"
}

test_codex_nested_autonomous_session_normalization() {
  new_repo "codex-nested-session"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan codex-nested-session || return 1
  output=$(env HOME="$TEST_HOME" MOCK_CODEX_NESTED=1 "$LEMURS" mort codex-nested-session) || return 1
  assert_output_not_contains "$output" "Mort nested narration with café and λ" || return 1
  assert_output_not_contains "$output" "bash -n bin/lemurs" || return 1
  assert_output_contains "$output" "Mort outcome: done" || return 1
  outcome_count=$(printf '%s\n' "$output" | grep -Foc "LEMURS_OUTCOME: done")
  assert_equals "$outcome_count" 0 || return 1
  assert_output_not_contains "$output" "hidden reasoning" || return 1
  assert_output_not_contains "$output" '{"type":' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/codex-nested-session/plan.md" "### T001 [done]" || return 1
  report_file=$(find "$TEST_REPO/.lemurs/plans/codex-nested-session/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" "nested codex contract" || return 1
  assert_contains "$report_file" 'Input tokens: `42`' || return 1
  assert_contains "$report_file" 'Cached input tokens: `7`' || return 1
  assert_contains "$report_file" 'Output tokens: `9`' || return 1

  new_repo "codex-nested-blocked"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan codex-nested-blocked || return 1
  if blocked_output=$(env HOME="$TEST_HOME" MOCK_CODEX_NESTED=1 MOCK_OUTCOME=blocked MOCK_DETAILS='nested blocker' "$LEMURS" mort codex-nested-blocked 2>&1); then
    fail "nested Codex blocked outcome completed the plan"
    return 1
  fi
  assert_output_contains "$blocked_output" "Mort outcome: blocked" || return 1
  assert_output_not_contains "$blocked_output" "malformed or missing outcome data" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/codex-nested-blocked/plan.md" "### T001 [blocked]" || return 1

  new_repo "codex-nested-retry"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan codex-nested-retry || return 1
  if retry_output=$(env HOME="$TEST_HOME" MOCK_CODEX_NESTED=1 MOCK_OUTCOME=retry MOCK_DETAILS='nested retry' "$LEMURS" mort codex-nested-retry --max-retries 0 2>&1); then
    fail "nested Codex retry outcome completed the plan"
    return 1
  fi
  assert_output_contains "$retry_output" "Mort outcome: retry" || return 1
  assert_output_not_contains "$retry_output" "malformed or missing outcome data" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/codex-nested-retry/plan.md" "### T001 [pending]" || return 1
}

test_maurice_plan_deletion_request() {
  new_repo "maurice-delete"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  cancelled_output=$(printf 'n\n' | env HOME="$TEST_HOME" MOCK_ACTION=request_delete "$LEMURS" maurice --new keep-draft) || return 1
  assert_dir "$TEST_REPO/.lemurs/plans/keep-draft" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/keep-draft/plan.md" "status: draft" || return 1
  assert_not_contains "$TEST_REPO/.lemurs/plans/keep-draft/plan.md" "status: delete-requested" || return 1
  case "$cancelled_output" in *"Plan kept: keep-draft"*) ;; *) fail "cancelled Maurice deletion was not reported"; return 1 ;; esac

  maurice_worktree=$(create_cleanup_test_worktree keep-draft) || return 1
  printf '%s\n' keep >"$maurice_worktree/unexpected.txt"
  if printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=request_delete "$LEMURS" maurice keep-draft >/dev/null 2>&1; then
    fail "Maurice deleted a plan with unsafe worktree contents"; return 1
  fi
  assert_dir "$TEST_REPO/.lemurs/plans/keep-draft" || return 1
  assert_file "$maurice_worktree/unexpected.txt" || return 1
  rm "$maurice_worktree/unexpected.txt"
  local deletion_head
  printf '%s\n' published >"$maurice_worktree/published.txt"
  git -C "$maurice_worktree" add published.txt || return 1
  git -C "$maurice_worktree" commit -qm published || return 1
  deletion_head=$(git -C "$maurice_worktree" rev-parse HEAD)
  git -C "$maurice_worktree" push -q origin HEAD:refs/heads/main || return 1
  git update-ref -d refs/remotes/origin/main || return 1
  cancelled_output=$(printf 'n\n' | env HOME="$TEST_HOME" MOCK_ACTION=request_delete "$LEMURS" maurice keep-draft) || return 1
  [ -z "$(git for-each-ref --format='%(refname)' --contains="$deletion_head" refs/remotes)" ] || {
    fail "cancelled Maurice deletion refreshed origin"; return 1;
  }
  deleted_output=$(printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=request_delete "$LEMURS" maurice keep-draft) || return 1
  assert_output_contains "$deleted_output" "Origin refreshed; restarting deletion preflight." || return 1
  [ ! -e "$maurice_worktree" ] || fail "Maurice retained associated worktree" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/keep-draft" ] || fail "Maurice deletion request retained the draft" || return 1
  case "$deleted_output" in *"Plan deleted: keep-draft"*) ;; *) fail "confirmed Maurice deletion was not reported"; return 1 ;; esac

  activate_plan remove-active || return 1
  printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=request_delete "$LEMURS" maurice remove-active >/dev/null || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/remove-active" ] || fail "Maurice deletion request retained the active plan"
}

test_mort_order_reports_and_completion() {
  new_repo "mort-order"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan ordered "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  plan_file="$TEST_REPO/.lemurs/plans/ordered/plan.md"
  assert_contains "$plan_file" "status: active" || return 1
  ordered_task_ids=$(awk '/^### T[0-9][0-9][0-9] \[(pending|review|done|blocked)\] / { print $2 }' "$plan_file")
  assert_equals "$ordered_task_ids" "$(printf 'T001\nT002')" || return 1
  : >"$MOCK_LOG"
  mkdir -p "$TEST_REPO/mort-tmp"
  printf "/mort-tmp/\n" >>.git/info/exclude
  mort_output=$(env HOME="$TEST_HOME" TMPDIR="$TEST_REPO/mort-tmp" MOCK_OUTCOME=done MOCK_ECHO_CONTRACT=1 MOCK_IMPLEMENT_FILE="$TEST_REPO/implementation.txt" "$LEMURS" mort ordered) || return 1
  assert_contains "$plan_file" "status: completed" || return 1
  assert_contains "$plan_file" "### T001 [done]" || return 1
  assert_contains "$plan_file" "### T002 [done]" || return 1
  assert_contains "$MOCK_LOG" "Selected task" || return 1
  assert_contains "$MOCK_LOG" "### T001 [pending]" || return 1
  assert_contains "$MOCK_LOG" "### T001 [done]" || return 1
  assert_contains "$MOCK_LOG" "### T002 [pending]" || return 1
  assert_contains "$MOCK_LOG" "refer to yourself as Mort" || return 1
  assert_contains "$MOCK_LOG" "This naming rule applies only to you" || return 1
  assert_contains "$MOCK_LOG" "Do not assign or enforce a persona" || return 1
  assert_contains "$MOCK_LOG" 'Lemurs recognizes tasks only from headers in the exact form `### TNNN [pending|review|done|blocked] Title`' || return 1
  assert_file "$TEST_REPO/implementation.txt" || return 1
  task_sessions=$(grep -Fc 'End your final response with exactly these five fields.' "$MOCK_LOG")
  assert_equals "$task_sessions" 2 || return 1
  report_count=$(find "$TEST_REPO/.lemurs/plans/ordered/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$report_count" 2 || return 1
  assert_output_contains "$mort_output" "Mort outcome: done" || return 1
  assert_output_contains "$mort_output" "Implementation approved; preparing delivery." || return 1
  assert_output_contains "$mort_output" "Plan: ordered" || return 1
  assert_output_contains "$mort_output" "Mort attempt 1/6 for task 1/2: T001 - Implement the first objective" || return 1
  assert_output_contains "$mort_output" "Mort attempt 1/6 for task 2/2: T002 - Implement the second objective" || return 1
  assert_output_contains "$(sed -E 's/ \[[0-9]{2}:[0-9]{2}:[0-9]{2}\]//' <<<"$mort_output")" "Mort session finished: status success, elapsed" || return 1
  assert_output_contains "$mort_output" "Run summary: completed in" || return 1
  assert_output_contains "$mort_output" "sessions: 10; input tokens: unavailable; cached input tokens: unavailable; output tokens: unavailable" || return 1
  assert_output_not_contains "$mort_output" "context remaining unavailable" || return 1
  grep -Fq -- 'Input tokens: `1234`' "$TEST_REPO/.lemurs/plans/ordered/runs/"*.md || fail "autonomous input tokens were not retained exactly" || return 1
  grep -Fq -- 'Cached input tokens: `200`' "$TEST_REPO/.lemurs/plans/ordered/runs/"*.md || fail "autonomous cached tokens were not retained exactly" || return 1
  grep -Fq -- 'Output tokens: `56`' "$TEST_REPO/.lemurs/plans/ordered/runs/"*.md || fail "autonomous output tokens were not retained exactly" || return 1
  grep -Fq -- 'Context remaining: `unavailable`' "$TEST_REPO/.lemurs/plans/ordered/runs/"*.md || fail "autonomous unavailable context was not retained" || return 1
  grep -Fq -- '## Automatic Commit' "$TEST_REPO/.lemurs/plans/ordered/runs/"*.md || fail "automatic commit metadata missing" || return 1
  remaining_captures=$(find "$TEST_REPO/.lemurs" -maxdepth 1 -type f -name '.mort-output.*' | wc -l | tr -d ' ')
  if [ "$remaining_captures" -ne 0 ]; then
    find "$TEST_REPO/.lemurs" -maxdepth 1 -type f -name '.mort-output.*' >&2
    fail "Mort follower output stream was not cleaned up"
    return 1
  fi
  remaining_event_streams=$(find "$TEST_REPO/.lemurs" -maxdepth 1 -type f -name '.run-events.*' | wc -l | tr -d ' ')
  if [ "$remaining_event_streams" -ne 0 ]; then
    find "$TEST_REPO/.lemurs" -maxdepth 1 -type f -name '.run-events.*' >&2
    fail "autonomous run event stream was not cleaned up"
    return 1
  fi
  remaining_task_temps=$(find "$TEST_REPO/mort-tmp" -type f -name 'lemurs-mort-task.*' | wc -l | tr -d ' ')
  if [ "$remaining_task_temps" -ne 0 ]; then
    find "$TEST_REPO/mort-tmp" -type f -name 'lemurs-mort-task.*' >&2
    fail "Mort task output capture was not cleaned up"
    return 1
  fi
}

test_mort_report_integrity_multiline_summary_and_stuck_review() {
  new_repo "Mort report integrity"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  write_active_plan multiline-report || return 1
  multiline_summary=$(printf '%s\n' 'Checklist:' '1. Connect the iPhone.' '2. Run the focused probe.')
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_SUMMARY="$multiline_summary" \
    "$LEMURS" mort multiline-report >/dev/null || return 1
  multiline_report=$(find "$TEST_REPO/.lemurs/plans/multiline-report/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$multiline_report" 'Checklist:' || return 1
  assert_contains "$multiline_report" '1. Connect the iPhone.' || return 1
  assert_contains "$multiline_report" '2. Run the focused probe.' || return 1
  [ ! -w "$multiline_report" ] || fail "new Mort report remained writable" || return 1
  assert_contains "$MOCK_LOG" "Lemurs creates the retained run report after your session" || return 1
  assert_contains "$MOCK_LOG" "Mort report embedded above is Lemurs' authoritative snapshot" || return 1

  write_active_plan mutated-report || return 1
  if env HOME="$TEST_HOME" MOCK_OUTCOME=retry \
    "$LEMURS" mort mutated-report --max-retries 0 >/dev/null 2>&1; then
    fail "retry fixture unexpectedly completed"
    return 1
  fi
  retained_report=$(find "$TEST_REPO/.lemurs/plans/mutated-report/runs" -type f -name '*.md' | sed -n '1p')
  retained_count=$(find "$TEST_REPO/.lemurs/plans/mutated-report/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  if mutation_output=$(env HOME="$TEST_HOME" MOCK_MORT_FILE="$retained_report" \
    "$LEMURS" mort mutated-report 2>&1); then
    fail "Mort retained a control-state mutation"
    return 1
  fi
  assert_output_contains "$mutation_output" "Mort changed protected Lemurs control state" || return 1
  assert_contains "$retained_report" mort-mutation || return 1
  assert_equals "$(find "$TEST_REPO/.lemurs/plans/mutated-report/runs" -type f -name '*.md' | wc -l | tr -d ' ')" "$retained_count" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/mutated-report/plan.md" '### T001 [pending]' || return 1

  write_active_plan repeated-review || return 1
  : >"$MOCK_LOG"
  if repeated_output=$(env HOME="$TEST_HOME" MOCK_REVIEW=revise \
    MOCK_REVIEW_FEEDBACK=$'\n- Repair the parser.\n- Keep the report.' \
    MOCK_REVIEW_EVIDENCE=$'\n- **Merge state:** identical tree.\n- **Probes:** available.' \
    "$LEMURS" mort repeated-review 2>&1); then
    fail "identical revise feedback exhausted every retry"
    return 1
  fi
  repeated_dir="$TEST_REPO/.lemurs/plans/repeated-review"
  assert_output_contains "$repeated_output" "Julien review outcome: revise" || return 1
  assert_output_contains "$repeated_output" "Repeated identical Julien revise feedback; escalating instead of retrying Mort." || return 1
  assert_equals "$(find "$repeated_dir/runs" -type f -name '*.md' | wc -l | tr -d ' ')" 2 || return 1
  assert_equals "$(grep -l '^# Lemurs task review' "$repeated_dir/reviews/"*.md | wc -l | tr -d ' ')" 2 || return 1
  assert_equals "$(grep -l '^# Julien task review' "$repeated_dir/reviews/"*.md | wc -l | tr -d ' ')" 2 || return 1
  grep -l '^# Clover task review' "$repeated_dir/reviews/"*.md >/dev/null || return 1
  assert_contains "$repeated_dir/plan.md" '### T001 [blocked]' || return 1
  grep -Fl -- '- **Probes:** available.' "$repeated_dir/reviews/"*.md >/dev/null ||
    fail "multiline review evidence was not retained" || return 1
  grep -Fl -- 'Repeated identical revise feedback after one correction attempt.' "$repeated_dir/reviews/"*.md >/dev/null ||
    fail "stuck review escalation omitted its reason"
}

test_lifecycle_telemetry_readability() {
  new_repo "lifecycle-telemetry"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  write_active_plan telemetry-unavailable "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  unavailable_output=$(env HOME="$TEST_HOME" MOCK_INPUT_TOKENS=12345 \
    MOCK_CACHED_INPUT_TOKENS=2000 MOCK_OUTPUT_TOKENS=10000 \
    "$LEMURS" mort telemetry-unavailable) || return 1
  assert_output_contains "$unavailable_output" "input 12 345, cached 2 000, output 10 000" || return 1
  assert_output_contains "$unavailable_output" "sessions: 10; input tokens: unavailable; cached input tokens: unavailable; output tokens: unavailable" || return 1
  assert_output_not_contains "$unavailable_output" "context remaining unavailable" || return 1
  grep -Fq -- 'Input tokens: `12345`' "$TEST_REPO/.lemurs/plans/telemetry-unavailable/runs/"*.md || fail "reports grouped raw input telemetry" || return 1
  grep -Fq -- 'Context remaining: `unavailable`' "$TEST_REPO/.lemurs/plans/telemetry-unavailable/runs/"*.md || fail "reports omitted unavailable context" || return 1

  write_active_plan telemetry-available || return 1
  available_output=$(env HOME="$TEST_HOME" MOCK_INPUT_TOKENS=12345 \
    MOCK_CACHED_INPUT_TOKENS=2000 MOCK_OUTPUT_TOKENS=10000 MOCK_CONTEXT_WINDOW=24690 \
    "$LEMURS" mort telemetry-available) || return 1
  assert_output_contains "$available_output" "input 12 345, cached 2 000, output 10 000, context remaining 12 345" || return 1
  available_report=$(find "$TEST_REPO/.lemurs/plans/telemetry-available/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$available_report" 'Input tokens: `12345`' || return 1
  assert_contains "$available_report" 'Context remaining: `12345`' || return 1
}

test_mort_repository_learnings_contract_and_reports() {
  new_repo "mort-repository-learnings"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  write_active_plan learning-done || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done \
    MOCK_KNOWLEDGE_ACTION=reported MOCK_LEARNINGS='Run focused checks from the repository root with bash tests/run.sh.' \
    "$LEMURS" mort learning-done >/dev/null || return 1
  done_report=$(find "$TEST_REPO/.lemurs/plans/learning-done/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$done_report" "## Repository Learnings" || return 1
  assert_contains "$done_report" "Run focused checks from the repository root with bash tests/run.sh." || return 1
  assert_contains "$MOCK_LOG" "End your final response with exactly these five fields." || return 1
  assert_contains "$MOCK_LOG" "LEMURS_LEARNINGS: concise durable repository-specific execution facts" || return 1

  write_active_plan learning-resume || return 1
  resume_runs="$TEST_REPO/.lemurs/plans/learning-resume/runs"
  mkdir -p "$resume_runs" || return 1
  sed -e 's/learning-done/learning-resume/g' \
      -e 's/^Run focused checks.*$/## Teela port and Merman session smoke check/' \
      "$done_report" >"$resume_runs/20000101T000000Z-T001.md" || return 1
  env HOME="$TEST_HOME" MOCK_SUMMARY='## Verification' MOCK_KNOWLEDGE_ACTION=reported \
    MOCK_LEARNINGS='## Outcome' "$LEMURS" mort learning-resume >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/learning-resume/plan.md" "status: completed" || return 1
  assert_equals "$(find "$resume_runs" -name '*-T001.md' | wc -l | tr -d ' ')" 2 || return 1
  grep -Fxq ' ## Outcome' "$resume_runs/"*.md || fail "reserved learning heading was not escaped" || return 1

  write_active_plan learning-retry || return 1
  if env HOME="$TEST_HOME" MOCK_OUTCOME=retry \
    MOCK_KNOWLEDGE_ACTION=reported MOCK_LEARNINGS='The source executable is bin/lemurs; do not exercise an installed control-plane build.' \
    "$LEMURS" mort learning-retry --max-retries 0 >/dev/null 2>&1; then
    fail "repository-learning retry fixture unexpectedly completed"
    return 1
  fi
  retry_report=$(find "$TEST_REPO/.lemurs/plans/learning-retry/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$retry_report" "## Repository Learnings" || return 1
  assert_contains "$retry_report" "The source executable is bin/lemurs" || return 1

  write_active_plan learning-blocked || return 1
  if env HOME="$TEST_HOME" MOCK_OUTCOME=blocked \
    MOCK_KNOWLEDGE_ACTION=reported MOCK_LEARNINGS='Provider fixtures are controlled by environment variables in tests/run.sh.' \
    "$LEMURS" mort learning-blocked >/dev/null 2>&1; then
    fail "repository-learning blocked fixture unexpectedly completed"
    return 1
  fi
  blocked_report=$(find "$TEST_REPO/.lemurs/plans/learning-blocked/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$blocked_report" "## Repository Learnings" || return 1
  assert_contains "$blocked_report" "Provider fixtures are controlled by environment variables" || return 1

  write_active_plan learning-omitted || return 1
  if env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_OMIT_LEARNINGS=1 \
    "$LEMURS" mort learning-omitted --max-retries 0 >/dev/null 2>&1; then
    fail "four-field Mort result was accepted"
    return 1
  fi
  assert_contains "$TEST_REPO/.lemurs/plans/learning-omitted/plan.md" "status: active" || return 1
  omitted_report=$(find "$TEST_REPO/.lemurs/plans/learning-omitted/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$omitted_report" "## Repository Learnings" || return 1
  assert_contains "$omitted_report" "None reported" || return 1
  assert_contains "$omitted_report" "malformed or missing outcome data" || return 1

}

test_mort_stop_protocol() (
  new_repo stop-protocol
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  local record=.lemurs/.lock/mort-stop plan_lock=.lemurs/.locks/plans/protocol
  local helper="$PROJECT_DIR/lib/delivery.py" owner waiter
  mkdir -p .lemurs/.lock "$plan_lock" || return 1
  sleep 60 &
  owner=$!
  echo "$owner" >.lemurs/.lock/pid
  echo "$owner" >"$plan_lock/pid"
  HOME="$TEST_HOME" "$LEMURS" stop protocol >"$TEST_HOME/unsupported" 2>&1 && return 1
  python3 -B "$helper" "$PWD" mort-stop protocol start "$owner" || return 1
  HOME="$TEST_HOME" "$LEMURS" stop protocol >"$TEST_HOME/stale" 2>&1 &
  waiter=$!
  wait_for_contains "$TEST_HOME/stale" 'Stop requested' || return 1
  # Replace the lock record while the original waiter still has the old inode open.
  mv "$record" "$TEST_HOME/old"
  python3 -B "$helper" "$PWD" mort-stop protocol start "$$" || return 1
  echo "$$" >.lemurs/.lock/pid
  echo "$$" >"$plan_lock/pid"
  kill "$owner"
  wait "$owner" 2>/dev/null
  wait "$waiter" && return 1
  assert_contains "$TEST_HOME/stale" 'without confirming a clean handoff' || return 1
  assert_equals "$(python3 -B "$helper" "$PWD" mort-stop protocol boundary next)" '' || return 1
  HOME="$TEST_HOME" "$LEMURS" stop protocol >"$TEST_HOME/dirty" 2>&1 &
  waiter=$!
  wait_for_contains "$TEST_HOME/dirty" 'Stop requested' || return 1
  touch unexpected
  python3 -B "$helper" "$PWD" mort-stop protocol boundary next 2>/dev/null && return 1
  wait "$waiter" && return 1
  assert_contains "$TEST_HOME/dirty" 'Unexpected dirty checkout' || return 1
  python3 -B "$helper" "$PWD" mort-stop protocol closed || return 1
  HOME="$TEST_HOME" "$LEMURS" stop protocol >"$TEST_HOME/late" 2>&1 && return 1
  assert_contains "$TEST_HOME/late" 'last task boundary has passed' || return 1
  mv "$record" "$TEST_HOME/closed"
  python3 -B "$helper" "$PWD" mort-stop protocol start "$$" || return 1
  HOME="$TEST_HOME" "$LEMURS" stop protocol >"$TEST_HOME/bad-index" 2>&1 &
  waiter=$!
  wait_for_contains "$TEST_HOME/bad-index" 'Stop requested' || return 1
  echo invalid >"$TEST_HOME/index"
  GIT_INDEX_FILE="$TEST_HOME/index" python3 -B "$helper" "$PWD" mort-stop protocol boundary next 2>/dev/null && return 1
  wait "$waiter" && return 1
  assert_contains "$TEST_HOME/bad-index" 'git failed'
)

test_mort_stop_boundaries() (
  new_repo stop-boundaries
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan boundary || return 1
  export HOME="$TEST_HOME"
  local run waiter
  "$LEMURS" stop boundary >"$HOME/missing" 2>&1 && return 1
  assert_contains "$HOME/missing" 'no active Mort' || return 1
  "$LEMURS" mort boundary >"$HOME/run" 2>&1 &
  run=$!
  wait_for_file .lemurs/.lock/mort-stop || return 1
  "$LEMURS" stop boundary >"$HOME/between" 2>&1 || return 1
  wait "$run" || return 1
  assert_contains .lemurs/plans/boundary/plan.md 'T001 [pending]' || return 1
  MOCK_WAIT_ROLE=mort MOCK_READY_FILE="$HOME/ready" MOCK_RELEASE_FILE="$HOME/go" \
    MOCK_OUTCOME=blocked "$LEMURS" mort boundary --max-retries 0 >"$HOME/blocker" 2>&1 &
  run=$!
  wait_for_file "$HOME/ready" || return 1
  "$LEMURS" stop boundary >"$HOME/wait" 2>&1 &
  waiter=$!
  wait_for_contains "$HOME/wait" 'Stop requested' || return 1
  touch "$HOME/go"
  wait "$run" && return 1
  wait "$waiter" && return 1
  assert_contains "$HOME/wait" 'without confirming a clean handoff'
)

test_mort_stop_handoff() {
  new_repo mort-stop
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan plan-two || return 1
  write_active_plan plan-one '2030-01-01T00:00:00Z' 2 || return 1
  export HOME="$TEST_HOME"
  local run waiter duplicate interrupted
  MOCK_WAIT_ROLE=clover-review MOCK_READY_FILE="$HOME/ready" MOCK_RELEASE_FILE="$HOME/go" \
    "$LEMURS" mort --latest >"$HOME/mort.log" 2>&1 &
  run=$!
  wait_for_file "$HOME/ready" || return 1
  "$LEMURS" stop plan-two >"$HOME/wrong" 2>&1 && return 1
  ("$LEMURS" stop plan-one && "$LEMURS" mort plan-two) >"$HOME/chain" 2>&1 &
  waiter=$!
  "$LEMURS" stop plan-one >"$HOME/duplicate" 2>&1 &
  duplicate=$!
  wait_for_contains "$HOME/chain" 'Stop requested' || return 1
  wait_for_contains "$HOME/duplicate" 'Stop requested' || return 1
  "$LEMURS" stop plan-one >"$HOME/interrupted" 2>&1 &
  interrupted=$!
  wait_for_contains "$HOME/interrupted" 'Stop requested' || return 1
  kill -INT "$interrupted"
  wait "$interrupted"
  assert_equals "$?" 130 || return 1
  touch "$HOME/go"
  wait "$run" || { cat "$HOME/mort.log"; return 1; }
  wait "$duplicate" && wait "$waiter" || { cat "$HOME/duplicate" "$HOME/chain"; return 1; }
  assert_contains .lemurs/plans/plan-one/plan.md '### T002 [pending]' || return 1
  assert_contains .lemurs/plans/plan-two/plan.md 'status: completed' || return 1
  local baseline
  baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$baseline" |
    env MOCK_WAIT_ROLE=clover-review MOCK_READY_FILE="$HOME/last" MOCK_RELEASE_FILE="$HOME/finish" \
      "$LEMURS" mort plan-one --interactive >"$HOME/interactive" 2>&1 &
  run=$!
  wait_for_file "$HOME/last" || return 1
  "$LEMURS" stop plan-one >"$HOME/final-stop" 2>&1 &
  waiter=$!
  wait_for_contains "$HOME/final-stop" 'Stop requested' || return 1
  touch "$HOME/finish"
  wait "$run" && wait "$waiter" || { cat "$HOME/interactive" "$HOME/final-stop"; return 1; }
  assert_contains .lemurs/plans/plan-one/plan.md '### T002 [done]' || return 1
  assert_contains .lemurs/plans/plan-one/plan.md 'status: active' || return 1
  "$LEMURS" mort plan-one >"$HOME/resume" 2>&1 || { cat "$HOME/resume"; return 1; }
  assert_contains .lemurs/plans/plan-one/plan.md 'status: completed' || return 1
  assert_output_not_contains "$(cat "$HOME/resume")" 'for task 1/2: T001'
}

test_mort_interrupt_survives_closed_output_pipe() (
  new_repo mort-interrupt-pipe
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan piped || return 1
  export HOME="$TEST_HOME"
  local run reader result
  mkfifo "$HOME/out" || return 1
  cat "$HOME/out" >/dev/null &
  reader=$!
  MOCK_WAIT_ROLE=mort MOCK_READY_FILE="$HOME/ready" MOCK_RELEASE_FILE="$HOME/go" \
    "$LEMURS" mort piped >"$HOME/out" 2>&1 &
  run=$!
  wait_for_file "$HOME/ready" || return 1
  # Ctrl-C in a terminal also ends a `| tee` reader; Lemurs must still record the attempt.
  # A background job ignores SIGINT, so TERM stands in for it (same trap).
  kill -TERM "$run" || return 1
  kill "$reader"
  wait "$reader" 2>/dev/null
  touch "$HOME/go"
  wait "$run"
  result=$?
  assert_equals "$result" 130 || return 1
  python3 - "$TEST_REPO/.lemurs/plans/piped/delivery.json" <<'PY' || { fail 'interrupted attempt left no reconstructable checkpoint'; return 1; }
import json, sys
working = json.load(open(sys.argv[1]))['working']
assert working.get('source') and working.get('content'), working
PY
  # A Maurice revision can freeze the interrupted attempt at once.
  python3 -B "$PROJECT_DIR/lib/delivery.py" "$TEST_REPO" revision-begin piped >/dev/null || return 1
)

test_mort_one_task_composes_with_execution_options() {
  new_repo "one-task"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan single-step "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null || return 1
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  HOME="$TEST_HOME" "$LEMURS" config set mort-model sonnet >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort high >/dev/null || return 1
  one_task_output=$(send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" "$LEMURS" mort --latest --one-task --interactive) || return 1
  plan_file="$TEST_REPO/.lemurs/plans/single-step/plan.md"
  assert_contains "$plan_file" "status: active" || return 1
  assert_contains "$plan_file" "### T001 [done]" || return 1
  assert_contains "$plan_file" "### T002 [pending]" || return 1
  assert_contains "$MOCK_LOG" "ARGS=--model sonnet --effort high --append-system-prompt-file" || return 1
  assert_contains "$MOCK_LOG" "VISIBLE=Work only on single-step T001" || return 1
  report_count=$(find "$TEST_REPO/.lemurs/plans/single-step/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$report_count" 1 || return 1
  assert_output_not_contains "$one_task_output" "Implementation completed:" || return 1

  completion_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_PROGRESS=visible-verbose-progress "$LEMURS" mort single-step --one-task) || return 1
  assert_contains "$plan_file" "status: completed" || return 1
  assert_output_contains "$completion_output" "Implementation completed: single-step" || return 1
  assert_output_not_contains "$completion_output" "visible-verbose-progress"
}

test_mort_default_commits() {
  new_repo mort-commit
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan commit-tasks "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  mkdir implementation
  env HOME="$TEST_HOME" MOCK_IMPLEMENT_DIR="$TEST_REPO/implementation" "$LEMURS" mort commit-tasks >/dev/null || return 1
  python3 - <<'PYCHECK' || return 1
import json, pathlib, subprocess
p = pathlib.Path('.lemurs/plans/commit-tasks')
s = json.loads((p / 'delivery.json').read_text())
assert [c['task'] for c in s['commits']] == ['T001', 'T002']
for task, title in [('T001', 'Implement the first objective'), ('T002', 'Implement the second objective')]:
    head = next(c['head'] for c in s['commits'] if c['task'] == task)
    assert subprocess.check_output(['git', 'show', '-s', '--format=%s', head], text=True).strip() == title
    reports = [r.read_text() for r in p.glob(f'reviews/*-{task}-review*.md')]
    assert any('Result: `created`' in r and f'Hash: `{head}`' in r for r in reports)
    assert pathlib.Path(f'implementation/{task}.txt').is_file()
assert not subprocess.check_output(['git', 'status', '--porcelain'])
PYCHECK
  git switch -q master || return 1
  write_active_plan commit-empty || return 1
  local output
  output=$(HOME="$TEST_HOME" "$LEMURS" mort commit-empty 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Automatic commit: not attempted; no changes' || return 1
  assert_output_contains "$output" 'No changes to publish.' || return 1
  local empty_state remote_heads
  empty_state=$(cat .lemurs/plans/commit-empty/delivery.json)
  remote_heads=$(git ls-remote --heads origin)
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" "$LEMURS" mort commit-empty 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'No changes to publish.' || return 1
  assert_equals "$(cat .lemurs/plans/commit-empty/delivery.json)" "$empty_state" || return 1
  assert_equals "$(git ls-remote --heads origin)" "$remote_heads" || return 1
  assert_not_contains "$MOCK_LOG" "--- Clover compact history review ---" || return 1
  assert_not_contains "$MOCK_LOG" "--- Selected task ---" || return 1
  output=$(HOME="$TEST_HOME" "$LEMURS" pr commit-empty 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Stage: no-changes' || return 1
  assert_status_json commit-empty || return 1
  python3 - <<'PYEMPTY' || return 1
import json, pathlib, subprocess
s = json.loads(pathlib.Path('.lemurs/plans/commit-empty/delivery.json').read_text())
assert not s['prs'] and s['pending'] is None
assert s['preparation']['review'] and s['preparation']['complete']
assert all(item['empty'] and pathlib.Path(item['evidence']).exists() for item in s['preparation']['verified'])
assert not subprocess.check_output(['git', 'ls-remote', '--heads', 'origin', s['branches']['draft']])
PYEMPTY
  local empty_report
  empty_report=$(grep -Fl '# Lemurs task review' .lemurs/plans/commit-empty/reviews/*.md)
  assert_contains "$empty_report" 'Reason: `no changes`' || return 1
  assert_not_contains "$empty_report" '- Hash:' || return 1
  assert_not_contains "$empty_report" '- Title:' || return 1
  assert_not_contains .lemurs/plans/commit-empty/history/completion.md '- Commit:' || return 1
  local empty_work
  empty_work=$(python3 -c 'import json; print(json.load(open(".lemurs/plans/commit-empty/delivery.json"))["branches"]["work"])')
  assert_equals "$(git rev-list --count "$empty_work")" 1 || return 1
  git switch -q master || return 1
  write_active_plan dirty-commit || return 1
  printf 'unrelated\n' >unrelated.txt
  : >"$MOCK_LOG"
  if output=$(HOME="$TEST_HOME" "$LEMURS" mort dirty-commit 2>&1); then return 1; fi
  assert_output_contains "$output" 'new delivery requires a clean working tree' || return 1
  [ ! -s "$MOCK_LOG" ] && [ "$(cat unrelated.txt)" = unrelated ]
}


test_mort_resumes_retained_commit_work() {
  new_repo "mort retained retry"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  write_active_plan retained-retry "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  mkdir -p "$TEST_REPO/implementation"
  retry_state="$TEST_HOME/retained-retry-state"
  if env HOME="$TEST_HOME" MOCK_STATE_DIR="$retry_state" MOCK_OUTCOME_SEQUENCE_T001=retry,done \
    MOCK_IMPLEMENT_DIR="$TEST_REPO/implementation" "$LEMURS" mort retained-retry --max-retries 0 >/dev/null 2>&1; then
    fail "retained retry fixture unexpectedly succeeded"
    return 1
  fi
  [ -n "$(git status --porcelain)" ] || fail "retry did not retain dirty task work" || return 1
  : >"$MOCK_LOG"
  resume_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$retry_state" MOCK_OUTCOME_SEQUENCE_T001=retry,done \
    MOCK_IMPLEMENT_DIR="$TEST_REPO/implementation" "$LEMURS" mort retained-retry 2>&1) || return 1
  assert_output_contains "$resume_output" "Mort will resume it and include it in the task's automatic commit" || return 1
  assert_contains "$MOCK_LOG" '--- Previous Mort report ---' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retained-retry/plan.md" 'status: completed' || return 1
  local work_branch
  work_branch=$(python3 -c 'import json; print(json.load(open(".lemurs/plans/retained-retry/delivery.json"))["branches"]["work"])')
  assert_equals "$(git log -1 --format=%s "$work_branch")" 'Implement the second objective' || return 1
  assert_equals "$(git log -2 --format=%s "$work_branch" | sed -n '2p')" 'Implement the first objective' || return 1
  [ -z "$(git status --porcelain)" ] || fail "resumed retry left task work uncommitted" || return 1

  new_repo "mort retained blocker"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  write_active_plan retained-blocker || return 1
  blocked_file="$TEST_REPO/blocked-implementation.txt"
  if env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_IMPLEMENT_FILE="$blocked_file" \
    "$LEMURS" mort retained-blocker >/dev/null 2>&1; then
    fail "retained blocker fixture unexpectedly succeeded"
    return 1
  fi
  env HOME="$TEST_HOME" MOCK_ACTION=unblock "$LEMURS" maurice retained-blocker >/dev/null || return 1
  blocked_resume_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_IMPLEMENT_FILE="$blocked_file" \
    "$LEMURS" mort retained-blocker 2>&1) || return 1
  assert_output_contains "$blocked_resume_output" "Mort will resume it and include it in the task's automatic commit" || return 1
  work_branch=$(python3 -c 'import json; print(json.load(open(".lemurs/plans/retained-blocker/delivery.json"))["branches"]["work"])')
  assert_equals "$(git log -1 --format=%s "$work_branch")" 'Implement the first objective' || return 1
  git ls-files --error-unmatch blocked-implementation.txt >/dev/null 2>&1 ||
    fail "resumed blocker work was not committed" || return 1
  [ -z "$(git status --porcelain)" ] || fail "resumed blocker left task work uncommitted"
}

test_mort_commit_nonattempts_and_failures() {
  local outcome phase output
  for outcome in blocked retry; do
    new_repo "commit-$outcome"
    cd "$TEST_REPO" || return 1
    init_repo && write_active_plan feature || return 1
    if output=$(HOME="$TEST_HOME" MOCK_OUTCOME="$outcome" "$LEMURS" mort feature --max-retries 0 2>&1); then return 1; fi
    grep -rq "Reason: \`$outcome\`" .lemurs/plans/feature/runs || return 1
    assert_equals "$(git rev-list --count HEAD)" 1 || return 1
  done
  for phase in staging inspection commit; do
    new_repo "commit-failure-$phase"
    cd "$TEST_REPO" || return 1
    init_repo && write_active_plan feature || return 1
    if output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_GIT_FAIL_PHASE="$phase" \
        "$LEMURS" mort feature --max-retries 0 2>&1); then return 1; fi
    assert_contains .lemurs/plans/feature/plan.md 'T001 [blocked]' || return 1
    assert_output_contains "$output" "mock git $phase diagnostic" || return 1
    grep -rq 'Result: `failed`' .lemurs/plans/feature/reviews || return 1
    grep -rq "Phase: \`$phase\`" .lemurs/plans/feature/reviews || return 1
    assert_equals "$(git rev-list --count HEAD)" 1 || return 1
    [ -n "$(git status --porcelain)" ] || return 1
    [ "$phase" = staging ] || [ -n "$(git diff --cached --name-only)" ] || return 1
    # Exhaustion blocks the task; an approved revision preserves staged work for recovery.
    HOME="$TEST_HOME" MOCK_ACTION=unblock "$LEMURS" maurice feature >/dev/null || return 1
    output=$(HOME="$TEST_HOME" "$LEMURS" mort feature --max-retries 1 2>&1) || { fail "$output"; return 1; }
    assert_contains .lemurs/plans/feature/plan.md 'status: completed' || return 1
  done
}


test_latest_uses_updated_time() {
  new_repo "latest"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan older 2026-07-17T10:00:00Z
  write_active_plan newer 2026-07-17T11:00:00Z
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort --latest >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/newer/plan.md" "status: completed" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/older/plan.md" "status: active"
}

test_created_metadata_is_immutable() {
  new_repo "created-metadata"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  if env HOME="$TEST_HOME" MOCK_EXIT=1 "$LEMURS" maurice --new creation-time >/dev/null 2>&1; then
    fail "failed Maurice session unexpectedly succeeded"
    return 1
  fi
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/creation-time" ] || fail "failed Maurice retained its plan lock" || return 1
  plan_file="$TEST_REPO/.lemurs/plans/creation-time/plan.md"
  created=$(sed -n 's/^created:[[:space:]]*//p' "$plan_file")
  updated=$(sed -n 's/^updated:[[:space:]]*//p' "$plan_file")
  [ -n "$created" ] || fail "new plan is missing created timestamp" || return 1
  [ -n "$updated" ] || fail "failed Maurice session removed the updated timestamp" || return 1
  [[ "$updated" < "$created" ]] && fail "updated timestamp precedes plan creation" && return 1

  printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice creation-time >/dev/null || return 1
  assert_contains "$plan_file" "created: $created" || return 1
  printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice creation-time >/dev/null || return 1
  assert_contains "$plan_file" "created: $created" || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=abandon_revision "$LEMURS" maurice creation-time >/dev/null || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort creation-time >/dev/null || return 1
  assert_contains "$plan_file" "created: $created" || return 1

  activate_plan immutable-created || return 1
  immutable_file="$TEST_REPO/.lemurs/plans/immutable-created/plan.md"
  immutable_created=$(sed -n 's/^created:[[:space:]]*//p' "$immutable_file")
  if printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=mutate_created "$LEMURS" maurice immutable-created >/dev/null 2>&1; then
    fail "Maurice revision changed the created timestamp"
    return 1
  fi
  assert_contains "$immutable_file" "created: $immutable_created"
}

maurice_terminal() {
  TERMINAL_PROMPT='[y/N]' python3 "$PROJECT_DIR/tests/feedback-terminal.py" "$@"
}

test_maurice_one_message_answer() (
  local output provider name
  new_repo "maurice-one-message"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  # --new accepts a one-message first turn; open questions retain the new draft.
  local new_status=0
  output=$(HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new first-answer --message 'answer' </dev/null 2>&1) || new_status=$?
  assert_equals "$new_status" 3 || { fail "$output"; return 1; }
  assert_contains .lemurs/plans/first-answer/plan.md 'status: draft' || return 1
  for provider in codex claude; do
    name="answer-$provider"
    HOME="$TEST_HOME" "$LEMURS" config set maurice-agent "$provider" >/dev/null || return 1
    HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new "$name" >/dev/null || return 1
    : >"$MOCK_LOG"
    local question_status=0
    output=$(HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --latest --message 'I choose A' 2>&1) || question_status=$?
    assert_equals "$question_status" 3 || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Maurice needs more input to continue.' || { fail "$output"; return 1; }
    assert_file ".lemurs/plans/$name/message-followup" || return 1
    assert_contains "$MOCK_LOG" "--- One-message meeting ---" || return 1
    assert_contains "$MOCK_LOG" 'I choose A' || return 1
    : >"$MOCK_LOG"
    output=$(maurice_terminal yes env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice "$name" 2>&1) || return 1
    assert_output_contains "$output" "Draft saved: $name" || return 1
    assert_contains "$MOCK_LOG" 'VISIBLE=Read the saved decisions and remaining questions' || return 1
    if [ "$provider" = claude ]; then
      assert_contains "$MOCK_LOG" "--add-dir $TEST_REPO -- Read the saved decisions and remaining questions" || return 1
    fi
  done
  output=$(HOME="$TEST_HOME" "$LEMURS" maurice --latest --message '   ' 2>&1) && return 1
  assert_output_contains "$output" '--message must not be blank' || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new auto-answer >/dev/null || return 1
  delegate plan
  output=$(HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice auto-answer --message 'Approve the completed plan' 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Mort session started' || { fail "$output"; return 1; }
  local failure_status=0
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new failed-answer >/dev/null || return 1
  output=$(HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_EXIT=17 "$LEMURS" maurice failed-answer --message 'Approve' 2>&1) || failure_status=$?
  # A failed Maurice provider is transient under the exit-code contract.
  assert_equals "$failure_status" 4 || { fail "$output"; return 1; }
  assert_output_not_contains "$output" 'Mort session started:' || return 1
  for args in 'invalid --message x --retro' 'invalid --message x --follow-up'; do
    if HOME="$TEST_HOME" "$LEMURS" maurice $args >/dev/null 2>&1; then return 1; fi
  done
)

test_maurice_terminal_continuations() (
  local reply kind name output status expected count=0
  new_repo "maurice-terminal"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  complete_plan parent || return 1
  for kind in new resumed revision followup; do
    for reply in yes no '' eof; do
      count=$((count + 1))
      name="continue-$count"
      case "$kind" in
        new) args=(--new "$name") ;;
        resumed)
          HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new "$name" >/dev/null || return 1
          args=("$name") ;;
        revision) activate_plan "$name" || return 1; args=("$name") ;;
        followup) name="parent-followup-$((count - 12))"; args=(parent --follow-up) ;;
      esac
      output=$(HOME="$TEST_HOME" MOCK_ACTION=activate TERMINAL_QUEUED_ARROWS=1 TERMINAL_CHECK_MAURICE_RELEASE=1 \
        maurice_terminal "$reply" "$LEMURS" maurice "${args[@]}" 2>&1) || { fail "$output"; return 1; }
      assert_output_contains "$output" "Proposed command: lemurs mort $name" || return 1
      assert_file ".lemurs/plans/$name/history/activation.md" || return 1
      assert_contains ".lemurs/plans/$name/plan.md" 'lemurs: 5' || return 1
      assert_not_contains ".lemurs/plans/$name/plan.md" 'task_complexity:' || return 1
      assert_not_contains ".lemurs/plans/$name/history/activation.md" 'task_complexity:' || return 1
      expected=active
      [ "$reply" != yes ] || expected=completed
      assert_contains ".lemurs/plans/$name/plan.md" "status: $expected" || return 1
      if [ "$kind" = revision ]; then
        [ ! -e ".lemurs/plans/$name/revision.md" ] || return 1
        [ -n "$(find ".lemurs/plans/$name/history" -name applied.md)" ] || return 1
      fi
      if [ "$kind" = followup ]; then
        assert_file ".lemurs/plans/$name/history/origin.md" || return 1
      fi
    done
  done

  # --no-start: an approved meeting never offers Mort, even when the answer would be yes.
  for kind in new resumed revision latest; do
    name="no-start-$kind"
    case "$kind" in
      new) args=(--new "$name") ;;
      resumed)
        HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new "$name" >/dev/null || return 1
        args=("$name") ;;
      revision) activate_plan "$name" || return 1; args=("$name") ;;
      latest)
        HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new "$name" >/dev/null || return 1
        args=(--latest) ;;
    esac
    output=$(HOME="$TEST_HOME" MOCK_ACTION=activate maurice_terminal yes "$LEMURS" maurice "${args[@]}" --no-start 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" "Mort not started (--no-start). Run: lemurs mort $name" || return 1
    assert_output_not_contains "$output" 'Start Mort now' || return 1
    assert_contains ".lemurs/plans/$name/plan.md" 'status: active' || return 1
  done
  # --no-start leaves the draft deletion offer as it is.
  output=$(HOME="$TEST_HOME" MOCK_ACTION=save maurice_terminal no "$LEMURS" maurice --new no-start-draft --no-start 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Proposed command: lemurs delete-plan' || return 1
  assert_contains .lemurs/plans/no-start-draft/plan.md 'status: draft' || return 1

  for kind in new resumed followup; do
    for reply in yes no '' eof; do
      count=$((count + 1))
      name="draft-$count"
      case "$kind" in
        new) args=(--new "$name") ;;
        resumed)
          HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new "$name" >/dev/null || return 1
          args=("$name") ;;
        followup)
          # Deleting a draft makes its first-unused follow-up name reusable.
          name="parent-followup-$((count - 21))"
          [ "$reply" != yes ] || name=parent-followup-5
          args=(parent --follow-up) ;;
      esac
      output=$(HOME="$TEST_HOME" MOCK_ACTION=save maurice_terminal "$reply" "$LEMURS" maurice "${args[@]}" 2>&1) || { fail "$output"; return 1; }
      assert_output_contains "$output" 'Proposed command: lemurs delete-plan' || return 1
      assert_output_contains "$output" 'all of its retained data? This cannot be undone. [y/N]' || return 1
      if [ "$reply" = yes ]; then
        [ ! -e ".lemurs/plans/$name" ] || { fail "draft was not deleted: $name"; return 1; }
      else
        assert_contains ".lemurs/plans/$name/plan.md" 'status: draft' || return 1
      fi
    done
  done
)

test_maurice_terminal_recovery() (
  local scenario output status name
  new_repo "maurice-terminal-recovery"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  for scenario in revision failure interrupt invalid invalid-draft retrospective; do
    name="retain-$scenario"
    args=(MOCK_ACTION=save)
    command=(--new "$name")
    expected=0
    case "$scenario" in
      revision) activate_plan "$name" || return 1; command=("$name") ;;
      failure) args=(MOCK_ACTION=activate MOCK_EXIT=17); expected=17 ;;
      interrupt) args=(MOCK_ACTION=activate MOCK_EXIT=130); expected=130 ;;
      invalid) activate_plan "$name" || return 1; command=("$name"); args=(MOCK_ACTION=approve_existing MOCK_APPROACH_DEFECT=missing); expected=1 ;;
      invalid-draft) args=(MOCK_ACTION=mutate_created); expected=1 ;;
      retrospective) complete_plan "$name" || return 1; command=("$name" --retro) ;;
    esac
    status=0
    output=$(HOME="$TEST_HOME" maurice_terminal yes env "${args[@]}" "$LEMURS" maurice "${command[@]}" 2>&1) || status=$?
    assert_equals "$status" "$expected" || { fail "$output"; return 1; }
    assert_output_not_contains "$output" 'Proposed command:' || return 1
    assert_file ".lemurs/plans/$name/plan.md" || return 1
    if [ "$scenario" = revision ]; then
      assert_contains ".lemurs/plans/$name/plan.md" 'status: active' || return 1
      assert_contains ".lemurs/plans/$name/revision.md" 'status: draft' || return 1
    fi
  done
  mkdir .lemurs/.lock || return 1
  printf '%s\n' "$$" >.lemurs/.lock/pid
  status=0
  output=$(HOME="$TEST_HOME" MOCK_ACTION=save maurice_terminal yes "$LEMURS" maurice --new locked-draft 2>&1) || status=$?
  assert_equals "$status" 1 || return 1
  assert_output_contains "$output" 'while repository execution is locked' || return 1
  assert_contains .lemurs/plans/locked-draft/plan.md 'status: draft' || return 1
  assert_equals "$(cat .lemurs/.lock/pid)" "$$" || return 1
  rm .lemurs/.lock/pid && rmdir .lemurs/.lock || return 1

  status=0
  output=$(HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_EXIT_T001=130 TERMINAL_CHECK_MAURICE_RELEASE=1 \
    maurice_terminal yes "$LEMURS" maurice --new mort-failure 2>&1) || status=$?
  assert_equals "$status" 5   || { fail "$output"; return 1; }
  assert_contains .lemurs/plans/mort-failure/plan.md 'status: active' || return 1
  assert_file .lemurs/plans/mort-failure/history/activation.md || return 1
  [ ! -e .lemurs/.lock ] || return 1

  for scenario in stdin stdout neither; do
    status=0
    case "$scenario" in
      stdin) output=$(HOME="$TEST_HOME" MOCK_ACTION=activate maurice_terminal yes bash -c '"$@" >nonterminal-output; status=$?; cat nonterminal-output; exit "$status"' _ "$LEMURS" maurice --new "nonterminal-$scenario" 2>&1) || status=$? ;;
      stdout) output=$(HOME="$TEST_HOME" MOCK_ACTION=activate maurice_terminal yes bash -c 'exec "$@" </dev/null' _ "$LEMURS" maurice --new "nonterminal-$scenario" 2>&1) || status=$? ;;
      neither) output=$(HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new "nonterminal-$scenario" </dev/null 2>&1) || status=$? ;;
    esac
    assert_equals "$status" 0 || { fail "$output"; return 1; }
    assert_output_not_contains "$output" 'Proposed command:' || return 1
    assert_file ".lemurs/plans/nonterminal-$scenario/plan.md" || return 1
  done
)

test_removed_planning_configuration() (
  local output option mode
  new_repo "removed-planning-config"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  assert_not_contains .lemurs/config 'mort_mode=' || return 1
  mkdir -p "$TEST_HOME/.config/lemurs"
  printf 'mort_mode=interactive\n' >>.lemurs/config
  printf 'mort_mode=invalid-legacy-value\n' >"$TEST_HOME/.config/lemurs/config"
  cp .lemurs/config "$TEST_HOME/project-before"
  cp "$TEST_HOME/.config/lemurs/config" "$TEST_HOME/global-before"
  output=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
  assert_output_not_contains "$output" 'mort_mode=' || return 1
  for option in 'init --mort-mode interactive' 'init --mort-mode=interactive' \
      'config set mort-mode interactive' 'config get mort_mode' \
      'config --global set mort_mode autonomous' 'config --global get mort-mode'; do
    if output=$(HOME="$TEST_HOME" "$LEMURS" $option 2>&1); then fail "removed option accepted: $option"; return 1; fi
    assert_output_contains "$output" 'use lemurs mort PLAN --interactive' || return 1
  done
  for mode in autonomous interactive; do
    activate_plan "mode-$mode" || return 1
    : >"$MOCK_LOG"
    args=(--one-task)
    [ "$mode" != interactive ] || args+=(--interactive)
    if [ "$mode" = interactive ]; then
      output=$(send_interactive_confirmations 1 0 | HOME="$TEST_HOME" "$LEMURS" mort "mode-$mode" "${args[@]}" 2>&1) || { fail "$output"; return 1; }
    else
      output=$(HOME="$TEST_HOME" "$LEMURS" mort "mode-$mode" "${args[@]}" 2>&1) || { fail "$output"; return 1; }
    fi
    if [ "$mode" = autonomous ]; then
      assert_contains "$MOCK_LOG" 'ARGS=exec ' || return 1
    else
      assert_output_contains "$output" 'interactive' || return 1
    fi
  done
  cmp .lemurs/config "$TEST_HOME/project-before" || return 1
  cmp "$TEST_HOME/.config/lemurs/config" "$TEST_HOME/global-before" || return 1
  sed '/^mort_mode=/d' .lemurs/config >"$TEST_HOME/project-no-mode"
  cp "$TEST_HOME/project-no-mode" .lemurs/config || return 1
  activate_plan mode-global || return 1
  HOME="$TEST_HOME" "$LEMURS" mort mode-global >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" init >/dev/null || return 1
  assert_not_contains .lemurs/config 'mort_mode=' || return 1
  cmp "$TEST_HOME/.config/lemurs/config" "$TEST_HOME/global-before" || return 1

  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new plain-draft >/dev/null || return 1
  assert_not_contains .lemurs/plans/plain-draft/plan.md 'task_complexity:' || return 1
  if output=$(HOME="$TEST_HOME" "$LEMURS" maurice --new removed-profile --task-complexity low 2>&1); then return 1; fi
  assert_output_contains "$output" 'unknown Maurice option: --task-complexity' || return 1
  [ ! -e .lemurs/plans/removed-profile ] || return 1
  assert_output_not_contains "$("$LEMURS" maurice --help)" '--task-complexity' || return 1
)


test_list_plans_order_filters_and_errors() {
  new_repo "list-plans"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  empty_output=$(HOME="$TEST_HOME" "$LEMURS" list-plans) || return 1
  assert_equals "$empty_output" "No plans found." || return 1

  write_list_plan newest-active active 2026-07-17T12:00:00Z 2020-01-01T00:00:00Z
  write_list_plan tied-alpha draft 2026-07-17T11:00:00Z 2026-07-17T11:00:00Z
  write_list_plan tied-bravo completed 2026-07-17T11:00:00Z 2026-07-17T11:00:00Z
  write_list_plan malformed-status paused 2026-07-17T10:30:00Z 2026-07-17T10:30:00Z
  write_list_plan legacy-active active missing 2026-07-17T10:00:00Z
  write_list_plan invalid-created draft not-a-timestamp 2026-07-17T09:00:00Z
  write_list_plan missing-everything missing missing missing

  expected_output='newest-active [active]
tied-alpha [draft]
tied-bravo [completed]
invalid-created [unsupported]
legacy-active [unsupported]
malformed-status [unsupported]
missing-everything [unsupported]'
  list_output=$(HOME="$TEST_HOME" "$LEMURS" list-plans --all) || return 1
  assert_equals "$list_output" "$expected_output" || return 1

  active_output=$(HOME="$TEST_HOME" "$LEMURS" list-plans --status active) || return 1
  assert_equals "$active_output" 'newest-active [active]' || return 1
  combined_output=$(HOME="$TEST_HOME" "$LEMURS" list-plans --status draft --status completed) || return 1
  assert_equals "$combined_output" 'tied-alpha [draft]
tied-bravo [completed]' || return 1

  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" list-plans)" 'newest-active [active]
tied-alpha [draft]
tied-bravo [completed]' || return 1
  for index in $(seq 1 12); do
    name=$(printf 'extra-%02d' "$index")
    stamp=$(printf '2026-08-%02dT00:00:00Z' "$index")
    write_list_plan "$name" draft "$stamp" "$stamp" || return 1
  done
  limited=$(HOME="$TEST_HOME" "$LEMURS" list-plans) || return 1
  assert_equals "$(printf '%s\n' "$limited" | wc -l | tr -d ' ')" 10 || return 1
  assert_equals "$(printf '%s\n' "$limited" | head -1)" 'extra-12 [draft]' || return 1
  assert_equals "$(printf '%s\n' "$limited" | tail -1)" 'extra-03 [draft]' || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" list-plans --status active)" 'newest-active [active]' || return 1
  all_supported=$(HOME="$TEST_HOME" "$LEMURS" list-plans --all --status draft --status active --status completed) || return 1
  assert_equals "$(printf '%s\n' "$all_supported" | wc -l | tr -d ' ')" 15 || return 1
  assert_output_not_contains "$all_supported" unsupported || return 1
  all_rows=$(HOME="$TEST_HOME" "$LEMURS" list-plans --all) || return 1
  assert_equals "$(printf '%s\n' "$all_rows" | wc -l | tr -d ' ')" 19 || return 1
  list_source=$TEST_REPO
  list_home=$TEST_HOME
  new_repo list-peer
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  HOME="$TEST_HOME" "$LEMURS" config connect "$list_source" --as source --self-as peer >/dev/null || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" list-plans --connected source)" "$limited" || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" list-plans --connected source --all)" "$all_rows" || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" list-plans --all --connected source)" "$all_rows" || return 1
  if HOME="$TEST_HOME" "$LEMURS" list-plans --connected source --all --status active >/dev/null 2>&1; then
    fail 'connected status filtering accepted'; return 1
  fi
  TEST_REPO=$list_source
  TEST_HOME=$list_home
  cd "$TEST_REPO" || return 1

  mkdir "$TEST_REPO/.lemurs/.lock" || return 1
  HOME="$TEST_HOME" "$LEMURS" list-plans >/dev/null || return 1
  rmdir "$TEST_REPO/.lemurs/.lock"

  for invalid_arguments in '--status' '--status paused' 'positional' '--unknown' '--connected'; do
    if HOME="$TEST_HOME" "$LEMURS" list-plans $invalid_arguments >/dev/null 2>&1; then
      fail "invalid list-plans arguments were accepted: $invalid_arguments"
      return 1
    fi
  done

  new_repo "list-no-matches"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_list_plan only-draft draft 2026-07-17T10:00:00Z 2026-07-17T10:00:00Z
  no_match_output=$(HOME="$TEST_HOME" "$LEMURS" list-plans --status completed) || return 1
  assert_equals "$no_match_output" "No plans match the selected status filters." || return 1
  help_output=$(HOME="$TEST_HOME" "$LEMURS" list-plans --help) || return 1
  assert_output_contains "$help_output" "lemurs list-plans [--all] [--status STATUS]... [--json]" || return 1
  assert_output_contains "$help_output" "draft, active, completed" || return 1
  new_repo list-only-unsupported
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_list_plan old active missing 2026-07-17T10:00:00Z || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" list-plans)" 'No supported plans found.' || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" list-plans --all)" 'old [unsupported]' || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" list-plans --all --status active)" 'No plans match the selected status filters.' || return 1
}

test_autonomous_blocker_recovery() {
  for provider in codex claude; do
    for recovery in revise replan; do
      new_repo "blocker-recovery-$provider-$recovery"
      cd "$TEST_REPO" || return 1
      init_repo "$provider" || return 1
      write_active_plan recovery "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
      recovery_dir="$TEST_REPO/.lemurs/plans/recovery"
      : >"$MOCK_LOG"
      recovery_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/state" \
        MOCK_OUTCOME_SEQUENCE_T001=blocked,done MOCK_BLOCKER_REVIEW="$recovery" MOCK_REPLAN_ACTION=pending \
        MOCK_IMPLEMENT_FILE="$TEST_REPO/retained.txt" MOCK_DETAILS='original blocker evidence' \
        "$LEMURS" mort recovery --one-task --max-retries 1 2>&1) || { fail "$recovery_output"; return 1; }
      assert_contains "$recovery_dir/plan.md" '### T001 [done]' || return 1
      assert_contains "$recovery_dir/plan.md" '### T002 [pending]' || return 1
      assert_contains "$recovery_dir/plan.md" 'status: active' || return 1
      assert_equals "$(grep -Fc 'Execute exactly this one task in a fresh' "$MOCK_LOG")" 2 || return 1
      assert_equals "$(grep -Fc 'Review kind: blocker' "$MOCK_LOG")" 1 || return 1
      assert_equals "$(grep -Fc 'Review kind: task' "$MOCK_LOG")" 2 || return 1
      assert_contains "$MOCK_LOG" '--- Previous Julien review ---' || return 1
      assert_contains "$MOCK_LOG" 'original blocker evidence' || return 1
      assert_contains "$TEST_REPO/retained.txt" implemented || return 1
      assert_output_contains "$recovery_output" 'Mort attempt 2/2' || return 1
      assert_output_contains "$recovery_output" 'Review:' || return 1
      blocker_report=$(grep -Fl '# Julien blocker review' "$recovery_dir/reviews/"*.md)
      blocker_run=$(grep -Fl '## Blocked Details' "$recovery_dir/runs/"*.md | head -1)
      assert_contains "$blocker_report" "runs/$(basename "$blocker_run")" || return 1
      assert_not_contains "$blocker_report" 'Result: `created`' || return 1
      task_review=$(grep -Fl '# Lemurs task review' "$recovery_dir/reviews/"*.md)
      assert_contains "$task_review" '- Previous review:' || return 1
      if [ "$recovery" = replan ]; then
        assert_equals "$(git rev-list --count HEAD)" 2 || return 1
        assert_contains "$blocker_report" '## Automatic Commit' || return 1
        record=$(find "$recovery_dir/history/revisions" -name record.md)
        assert_contains "$record" "../../../reviews/$(basename "$blocker_report")" || return 1
        assert_contains "$record" 'Result: `applied`' || return 1
        assert_output_contains "$recovery_output" 'Blocker recovery approved: resume Mort' || return 1
        applied=$(find "$recovery_dir/history/revisions" -name applied.md)
        assert_contains "$applied" '### T001 [pending]' || return 1
      else
        assert_equals "$(git rev-list --count HEAD)" 2 || return 1
        [ -z "$(git status --porcelain)" ] || fail 'recovered task was not committed cleanly' || return 1
        assert_output_contains "$recovery_output" 'Blocker recovery guidance: resume Mort' || return 1
      fi
    done
  done
}

test_autonomous_blocker_budget() {
  for provider in codex claude; do
    new_repo "blocker-budget-$provider"
    cd "$TEST_REPO" || return 1
    init_repo "$provider" || return 1
    for scenario in malformed approve repeated shared replan replan-rejected replan-twice zero-revise zero-replan recovered; do
      case "$provider:$scenario" in claude:malformed|claude:replan-twice) ;; claude:*) continue ;; esac
      write_active_plan "$scenario" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
      budget_dir="$TEST_REPO/.lemurs/plans/$scenario"
      budget=1
      outcomes=blocked,done
      reviews=revise
      normal_review=approve
      candidate_review=approve
      expected_mort=1
      expected_review=1
      case "$scenario" in
        malformed|approve) reviews=$scenario; expected_review=2 ;;
        repeated) outcomes=blocked; expected_mort=2; expected_review=2 ;;
        shared) outcomes=retry,blocked ; expected_mort=2 ;;
        replan) reviews=replan; normal_review=revise; expected_mort=2 ;;
        replan-rejected) reviews=replan; candidate_review=malformed ;;
        replan-twice) budget=2; outcomes=blocked,blocked,done; reviews=replan; expected_mort=3; expected_review=2 ;;
        zero-revise) budget=0 ;;
        zero-replan) budget=0; reviews=replan ;;
        recovered) budget=2; reviews=malformed,revise; expected_review=2; expected_mort=2 ;;
      esac
      : >"$MOCK_LOG"
      budget_status=0
      budget_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/$scenario" \
        MOCK_OUTCOME_SEQUENCE_T001="$outcomes" MOCK_BLOCKER_REVIEW_SEQUENCE="$reviews" \
        MOCK_REPLAN_ACTION=pending MOCK_REVIEW="$normal_review" MOCK_REVISION_REVIEW="$candidate_review" \
        "$LEMURS" mort "$scenario" --one-task --max-retries "$budget" 2>&1) || budget_status=$?
      if [ "$scenario" = recovered ] || [ "$scenario" = replan-twice ]; then
        assert_equals "$budget_status" 0 || { fail "$budget_output"; return 1; }
        assert_contains "$budget_dir/plan.md" '### T001 [done]' || return 1
        grep -Fq -- '- Previous review:' "$budget_dir/reviews/"*.md || return 1
        if [ "$scenario" = replan-twice ]; then
          assert_equals "$(find "$budget_dir/history/revisions" -name applied.md | wc -l | tr -d ' ')" 2 || return 1
        fi
      else
        [ "$budget_status" -ne 0 ] || fail "unbounded blocker recovery: $scenario" || return 1
        assert_contains "$budget_dir/plan.md" '### T001 [blocked]' || return 1
        assert_output_contains "$budget_output" 'Review retry limit exhausted' || return 1
        grep -Fq -- "resume with --max-retries $((budget + 1)) or more" "$budget_dir/reviews/"*.md || { fail "$scenario: exhausted decision names no --max-retries"; return 1; }
        grep -Fq -- "$((budget + 1)) gives one more attempt with no review retry" "$budget_dir/reviews/"*.md || { fail "$scenario: exhausted decision hides that the minimum gives no retry"; return 1; }
      fi
      assert_contains "$budget_dir/plan.md" '### T002 [pending]' || return 1
      assert_equals "$(grep -Fc 'Execute exactly this one task in a fresh' "$MOCK_LOG")" "$expected_mort" || return 1
      assert_equals "$(grep -Fc 'Review kind: blocker' "$MOCK_LOG")" "$expected_review" || return 1
      if [ "$scenario" != replan ] && [ "$scenario" != replan-rejected ] && [ "$scenario" != replan-twice ]; then
        assert_not_contains "$MOCK_LOG" '--- Review-driven Maurice replan ---' || return 1
      fi
      if [ "$scenario" = approve ]; then
        assert_output_contains "$budget_output" 'Blocker review cannot approve a task' || return 1
        assert_not_contains "$MOCK_LOG" 'Review kind: task' || return 1
      fi
    done
  done
}

test_autonomous_blocker_stops() {
  for provider in codex claude; do
    new_repo "blocker-stops-$provider"
    cd "$TEST_REPO" || return 1
    init_repo "$provider" || return 1
    for scenario in decision permission review done preserve cancel-blocker cancel-maurice cancel-revision integrity; do
      rm -f "$TEST_REPO/retained.txt" || return 1
      write_active_plan "$scenario" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
      stop_dir="$TEST_REPO/.lemurs/plans/$scenario"
      stop_args=(MOCK_BLOCKER_REVIEW=replan MOCK_REPLAN_ACTION=pending)
      case "$scenario" in
        decision) stop_args=(MOCK_BLOCKER_REVIEW=escalate 'MOCK_BLOCKER_DECISION=Choose the required compatibility policy.') ;;
        permission) stop_args=(MOCK_EXIT=1 MOCK_BLOCKER_EXIT=1 MOCK_BLOCKER_REVIEW=escalate
          'MOCK_DETAILS=Automatic approval review rejected osascript (-1743); screenshot missing.'
          'MOCK_BLOCKER_DECISION=Grant macOS Automation permission for the required screenshot.') ;;
        review|done|preserve) stop_args+=(MOCK_REPLAN_ACTION="$scenario") ;;
        cancel-blocker) stop_args=(MOCK_BLOCKER_REVIEW=revise MOCK_BLOCKER_EXIT=130) ;;
        cancel-maurice) stop_args+=(MOCK_REPLAN_EXIT=130) ;;
        cancel-revision) stop_args+=(MOCK_REVISION_REVIEW_EXIT=130) ;;
        integrity) stop_args=(MOCK_BLOCKER_REVIEW=revise MOCK_JULIEN_KIND=blocker "MOCK_JULIEN_FILE=$TEST_REPO/retained.txt") ;;
      esac
      : >"$MOCK_LOG"
      if stop_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=blocked "${stop_args[@]}" \
        MOCK_IMPLEMENT_FILE="$TEST_REPO/retained.txt" \
        "$LEMURS" mort "$scenario" --max-retries 1 2>&1); then
        fail "blocker recovery ignored $scenario"; return 1
      fi
      assert_contains "$stop_dir/plan.md" '### T001 [blocked]' || return 1
      assert_contains "$stop_dir/plan.md" '### T002 [pending]' || return 1
      assert_contains "$TEST_REPO/retained.txt" implemented || return 1
      assert_equals "$(git rev-list --count HEAD)" 1 || return 1
      assert_equals "$(grep -Fc 'Execute exactly this one task in a fresh' "$MOCK_LOG")" 1 || return 1
      assert_equals "$(grep -Fc 'Review kind: blocker' "$MOCK_LOG")" 1 || return 1
      assert_not_contains "$MOCK_LOG" 'Review kind: task' || return 1
      case "$scenario" in
        decision) assert_output_contains "$stop_output" 'Choose the required compatibility policy.' || return 1 ;;
        permission)
          assert_output_contains "$stop_output" 'Grant macOS Automation permission' || return 1
          assert_not_contains "$MOCK_LOG" '--- Review-driven Maurice replan ---' || return 1
          assert_contains "$MOCK_LOG" 'Respect explicit prohibitions and final approval rejections' || return 1
          ;;
        review|done|preserve) assert_not_contains "$MOCK_LOG" 'Review kind: revision' || return 1 ;;
        cancel-*) assert_output_contains "$stop_output" 'cancelled' || return 1 ;;
        integrity)
          assert_output_contains "$stop_output" 'Protected repository or Lemurs control state changed' || return 1
          assert_contains "$TEST_REPO/retained.txt" julien-mutation || return 1
          ;;
      esac
      [ ! -d "$TEST_REPO/.lemurs/.lock" ] || fail 'blocker stop retained the lock' || return 1
    done
  done
}

test_blocker_and_maurice_recovery() {
  new_repo "blocker"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan blocked-work "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_DETAILS='missing product decision' "$LEMURS" mort blocked-work >/dev/null 2>&1 || true
  plan_file="$TEST_REPO/.lemurs/plans/blocked-work/plan.md"
  assert_contains "$plan_file" "### T001 [blocked]" || return 1
  assert_contains "$plan_file" "### T002 [pending]" || return 1
  task_sessions=$(grep -c '^ARGS=exec ' "$MOCK_LOG")
  assert_equals "$task_sessions" 2 || return 1
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" "$LEMURS" mort blocked-work >/dev/null 2>&1; then
    fail "blocked Mort invocation succeeded"
    return 1
  fi
  assert_not_contains "$MOCK_LOG" "PROVIDER=" || return 1
  blocked_reports=$(find "$TEST_REPO/.lemurs/plans/blocked-work/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$blocked_reports" 2 || return 1
  grep -Fq -- 'Compaction telemetry coverage: `not run`' "$TEST_REPO/.lemurs/plans/blocked-work/runs/"*.md || return 1
  grep -Fq -- 'Started: `not run`' "$TEST_REPO/.lemurs/plans/blocked-work/runs/"*.md || fail "already-blocked task did not record not run telemetry" || return 1
  grep -Fq -- 'Input tokens: `not run`' "$TEST_REPO/.lemurs/plans/blocked-work/runs/"*.md || fail "already-blocked task did not record not run tokens" || return 1
  revision_output=$(env HOME="$TEST_HOME" MOCK_ACTION=unblock "$LEMURS" maurice blocked-work) || return 1
  assert_output_not_contains "$revision_output" "Approve and apply this revision?" || return 1
  assert_output_not_contains "$revision_output" "Approve and activate this plan?" || return 1
  assert_contains "$plan_file" "### T001 [pending]" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/blocked-work/revision.md" ] || fail "approved revision was not removed"
}

test_mort_stops_on_later_blocker_and_retry() {
  new_repo "later-stop"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan later-blocker "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 3 || return 1
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" MOCK_OUTCOME_T002=blocked "$LEMURS" mort later-blocker >/dev/null 2>&1; then
    fail "Mort succeeded after a later task blocked"
    return 1
  fi
  blocker_file="$TEST_REPO/.lemurs/plans/later-blocker/plan.md"
  assert_contains "$blocker_file" "### T001 [done]" || return 1
  assert_contains "$blocker_file" "### T002 [blocked]" || return 1
  assert_contains "$blocker_file" "### T003 [pending]" || return 1
  blocker_sessions=$(grep -c '^ARGS=exec ' "$MOCK_LOG")
  assert_equals "$blocker_sessions" 5 || return 1

  write_active_plan later-retry "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 3 || return 1
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" MOCK_OUTCOME_T002=retry "$LEMURS" mort later-retry --max-retries 0 >/dev/null 2>&1; then
    fail "Mort succeeded after a later task requested retry"
    return 1
  fi
  retry_file="$TEST_REPO/.lemurs/plans/later-retry/plan.md"
  assert_contains "$retry_file" "### T001 [done]" || return 1
  assert_contains "$retry_file" "### T002 [pending]" || return 1
  assert_contains "$retry_file" "### T003 [pending]" || return 1
  retry_sessions=$(grep -c '^ARGS=exec ' "$MOCK_LOG")
  assert_equals "$retry_sessions" 4 || return 1
  retry_reports=$(find "$TEST_REPO/.lemurs/plans/later-retry/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$retry_reports" 2
}

test_mort_autonomous_retries_and_limits() {
  new_repo "mort-autonomous-retries"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  write_active_plan retry-flow "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  retry_state="$TEST_HOME/retry-flow-state"
  : >"$MOCK_LOG"
  retry_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$retry_state" \
    MOCK_OUTCOME_SEQUENCE_T001=retry,done MOCK_OUTCOME_T002=done \
    "$LEMURS" mort retry-flow --max-retries 1) || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-flow/plan.md" 'status: completed' || return 1
  assert_output_contains "$retry_output" "Mort attempt 1/2 for task 1/2: T001" || return 1
  assert_output_contains "$retry_output" "Next: retry Mort for T001 (2/2)" || return 1
  assert_output_contains "$retry_output" "Mort attempt 2/2 for task 1/2: T001" || return 1
  assert_output_contains "$retry_output" "Mort attempt 1/2 for task 2/2: T002" || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 11 || return 1
  assert_equals "$(find "$TEST_REPO/.lemurs/plans/retry-flow/runs" -type f -name '*.md' | wc -l | tr -d ' ')" 3 || return 1

  write_active_plan retry-one-task "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  one_task_state="$TEST_HOME/retry-one-task-state"
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$one_task_state" MOCK_OUTCOME_SEQUENCE_T001=retry,done \
    "$LEMURS" mort retry-one-task --one-task >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-one-task/plan.md" '### T001 [done]' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-one-task/plan.md" '### T002 [pending]' || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 4 || return 1

  write_active_plan retry-default-limit || return 1
  : >"$MOCK_LOG"
  if default_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=retry \
    "$LEMURS" mort retry-default-limit 2>&1); then
    fail "Mort succeeded after exhausting its default retry limit"
    return 1
  fi
  assert_output_contains "$default_output" "Mort attempt 6/6 for task 1/1: T001" || return 1
  assert_output_contains "$default_output" "Mort retry limit exhausted for T001 at attempt 6/6." || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-default-limit/plan.md" '### T001 [pending]' || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 6 || return 1
  assert_equals "$(find "$TEST_REPO/.lemurs/plans/retry-default-limit/runs" -type f -name '*.md' | wc -l | tr -d ' ')" 6 || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "exhausted Mort retained the repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/retry-default-limit" ] || fail "exhausted Mort retained its plan lock" || return 1

  write_active_plan retry-zero || return 1
  : >"$MOCK_LOG"
  if zero_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=retry \
    "$LEMURS" mort retry-zero --max-retries 0 2>&1); then
    fail "Mort exceeded a zero retry limit"
    return 1
  fi
  assert_output_contains "$zero_output" "Mort attempt 1/1 for task 1/1: T001" || return 1
  assert_output_contains "$zero_output" "Mort retry limit exhausted for T001 at attempt 1/1." || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 1 || return 1

  write_active_plan retry-malformed || return 1
  malformed_state="$TEST_HOME/retry-malformed-state"
  : >"$MOCK_LOG"
  malformed_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$malformed_state" \
    MOCK_MALFORMED_SEQUENCE_T001=1,0 "$LEMURS" mort retry-malformed \
    --max-retries 1) || return 1
  assert_output_contains "$malformed_output" "Next: retry Mort for T001 (2/2)" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-malformed/plan.md" 'status: completed' || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 8 || return 1

  write_active_plan retry-provider-failure || return 1
  provider_state="$TEST_HOME/retry-provider-state"
  : >"$MOCK_LOG"
  provider_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$provider_state" \
    MOCK_EXIT_SEQUENCE_T001=17,0 "$LEMURS" mort retry-provider-failure \
    --max-retries 1) || return 1
  grep -Fq -- 'The coding agent exited with status 17.' "$TEST_REPO/.lemurs/plans/retry-provider-failure/runs/"*.md || fail "provider failure report omitted its status" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-provider-failure/plan.md" 'status: completed' || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 8 || return 1

  write_active_plan retry-interrupted || return 1
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" MOCK_EXIT=130 \
    "$LEMURS" mort retry-interrupted >/dev/null 2>&1; then
    fail "interrupted Mort succeeded"
    return 1
  fi
  assert_contains "$TEST_REPO/.lemurs/plans/retry-interrupted/plan.md" '### T001 [pending]' || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 1 || return 1

  if HOME="$TEST_HOME" "$LEMURS" mort retry-interrupted --max-retries -1 >/dev/null 2>&1; then
    fail "Mort accepted a negative retry limit"
    return 1
  fi
}

test_retry_malformed_and_interruption() {
  new_repo "retry"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan retryable 2026-07-17T10:00:00Z
  if env HOME="$TEST_HOME" MOCK_MALFORMED=1 "$LEMURS" mort retryable --max-retries 0 >/dev/null 2>&1; then
    fail "malformed agent result succeeded"
    return 1
  fi
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "failed Mort retained the repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/retryable" ] || fail "failed Mort retained its plan lock" || return 1
  plan_file="$TEST_REPO/.lemurs/plans/retryable/plan.md"
  assert_contains "$plan_file" "### T001 [pending]" || return 1
  first_report=$(find "$TEST_REPO/.lemurs/plans/retryable/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$first_report" "## Retry Details" || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-model unavailable/model >/dev/null || return 1
  if env HOME="$TEST_HOME" MOCK_EXIT=130 "$LEMURS" mort retryable >/dev/null 2>&1; then
    fail "interrupted agent result succeeded"
    return 1
  fi
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "provider failure retained Mort's repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/retryable" ] || fail "provider failure retained Mort's plan lock" || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json --model unavailable/model" || return 1
  assert_contains "$plan_file" "### T001 [pending]" || return 1
  report_count=$(find "$TEST_REPO/.lemurs/plans/retryable/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$report_count" 2 || return 1
  grep -Fq -- 'Model: `unavailable/model`' "$TEST_REPO/.lemurs/plans/retryable/runs/"*.md || fail "failed provider model was not retained in a retry report"
}

test_interactive_confirmation() {
  new_repo "interactive"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan hands-on "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  if ! interactive_output=$(send_interactive_confirmations 2 "$confirmation_baseline" |
    env HOME="$TEST_HOME" MOCK_REJECT_PIPE_STDOUT=1 "$LEMURS" mort hands-on --interactive 2>&1); then
    fail "interactive Mort failed: $interactive_output"
    return 1
  fi
  assert_contains "$TEST_REPO/.lemurs/plans/hands-on/plan.md" "status: completed" || return 1
  assert_equals "$(printf '%s\n' "$interactive_output" | grep -Fc 'Confirm task outcome (done/blocked/pending) [done]:')" 2 || return 1
  assert_contains "$MOCK_LOG" "VISIBLE=Work only on hands-on T001" || return 1
  assert_contains "$MOCK_LOG" "VISIBLE=Work only on hands-on T002" || return 1
  report_count=$(find "$TEST_REPO/.lemurs/plans/hands-on/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$report_count" 2 || return 1
  grep -Fq -- 'Mode: `interactive`' "$TEST_REPO/.lemurs/plans/hands-on/runs/"*.md || return 1
  grep -Fq -- 'Compaction telemetry coverage: `unavailable`' "$TEST_REPO/.lemurs/plans/hands-on/runs/"*.md || return 1
  grep -Fq -- 'Input tokens: `unavailable`' "$TEST_REPO/.lemurs/plans/hands-on/runs/"*.md || fail "interactive telemetry did not remain unavailable" || return 1

  write_active_plan interactive-blocked || return 1
  confirmation_baseline=$(mock_provider_done_count)
  if blocked_output=$(send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" MOCK_OUTCOME=blocked "$LEMURS" mort interactive-blocked --interactive 2>&1); then
    fail "interactive Mort ignored the reported blocked default"
    return 1
  fi
  assert_output_contains "$blocked_output" 'Confirm task outcome (done/blocked/pending) [blocked]:' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/interactive-blocked/plan.md" "### T001 [blocked]" || return 1
  assert_output_not_contains "$blocked_output" 'Julien blocker review' || return 1

  write_active_plan interactive-retry || return 1
  confirmation_baseline=$(mock_provider_done_count)
  if retry_output=$(send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" MOCK_OUTCOME=retry "$LEMURS" mort interactive-retry --interactive --max-retries 0 2>&1); then
    fail "interactive Mort ignored the reported retry default"
    return 1
  fi
  assert_output_contains "$retry_output" 'Confirm task outcome (done/blocked/pending) [pending]:' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/interactive-retry/plan.md" "### T001 [pending]" || return 1

  write_active_plan interactive-corrected || return 1
  confirmation_baseline=$(mock_provider_done_count)
  corrected_output=$(send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" MOCK_OUTCOME=retry MOCK_REPLACEMENT_OUTCOME=done \
    "$LEMURS" mort interactive-corrected --interactive 2>&1) || return 1
  assert_output_contains "$corrected_output" 'Confirm task outcome (done/blocked/pending) [done]:' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/interactive-corrected/plan.md" "### T001 [done]" || return 1
  corrected_report=$(find "$TEST_REPO/.lemurs/plans/interactive-corrected/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$corrected_report" "corrected selected task" || return 1

  write_active_plan interactive-override || return 1
  confirmation_baseline=$(mock_provider_done_count)
  override_output=$(send_interactive_confirmations 1 "$confirmation_baseline" done |
    env HOME="$TEST_HOME" MOCK_OUTCOME=blocked "$LEMURS" mort interactive-override --interactive 2>&1) || return 1
  assert_output_contains "$override_output" 'Confirm task outcome (done/blocked/pending) [blocked]:' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/interactive-override/plan.md" "### T001 [done]" || return 1

  write_active_plan interactive-four-field || return 1
  if malformed_output=$(env HOME="$TEST_HOME" MOCK_OMIT_LEARNINGS=1 \
    "$LEMURS" mort interactive-four-field --interactive </dev/null 2>&1); then
    fail "interactive Mort accepted a four-field result"
    return 1
  fi
  assert_output_not_contains "$malformed_output" "Confirm task outcome" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/interactive-four-field/plan.md" "status: active" || return 1
  four_field_report=$(find "$TEST_REPO/.lemurs/plans/interactive-four-field/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$four_field_report" "## Retry Details" || return 1
  assert_contains "$four_field_report" "malformed or missing outcome data" || return 1

  write_active_plan interactive-invalid-outcome || return 1
  if invalid_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=invalid \
    "$LEMURS" mort interactive-invalid-outcome --interactive </dev/null 2>&1); then
    fail "interactive Mort accepted an invalid outcome"
    return 1
  fi
  assert_output_not_contains "$invalid_output" "Confirm task outcome" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/interactive-invalid-outcome/plan.md" "### T001 [pending]" || return 1

  if env HOME="$TEST_HOME" "$LEMURS" mort hands-on --interactive --verbose </dev/null >/dev/null 2>&1; then
    fail "interactive Mort accepted --verbose"
    return 1
  fi

}

test_interactive_result_files() {
  for provider in codex claude; do
    new_repo "interactive result $provider"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    prepare_commit_repo || return 1
    HOME="$TEST_HOME" "$LEMURS" config set mort-agent "$provider" >/dev/null || return 1
    write_active_plan file-result || return 1
    : >"$MOCK_LOG"
    summary=$(printf 'Implemented Markdown unchanged.\n\n#### Evidence\n\n- Unicode: café λ\n- Literal LEMURS_SUMMARY: remains text\n\n    LEMURS_DETAILS: indented example\n\n```sh\nprintf "checked"\n```')
    long_field=$(awk 'BEGIN { for (i = 0; i < 1500; i++) printf "verified-%d ", i; print "LEMURS_DETAILS: literal marker and final suffix" }')
    output=$(send_interactive_confirmations 1 0 |
      env HOME="$TEST_HOME" MOCK_SUMMARY="$summary" MOCK_VERIFICATION="$long_field" MOCK_KNOWLEDGE_ACTION=reported MOCK_LEARNINGS="$long_field" \
      MOCK_TERMINAL_NOISE=1 MOCK_REJECT_PIPE_STDOUT=1 MOCK_IMPLEMENT_FILE="$TEST_REPO/task.txt" \
      "$LEMURS" mort file-result --interactive 2>&1) || { fail "$output"; return 1; }
    report=$(find .lemurs/plans/file-result/runs -name '*.md' | head -1)
    actual_summary=$(awk '/^## Implementation Summary$/ { capture=1; next } /^## Verification$/ { exit } capture { print }' "$report")
    assert_equals "$actual_summary" "
$summary" || return 1
    assert_equals "$(grep -Fxc "$long_field" "$report")" 2 || return 1
    assert_output_contains "$output" 'Automatic commit: created' || return 1
    assert_contains .lemurs/plans/file-result/plan.md 'status: completed' || return 1
    assert_equals "$(find .lemurs/plans/file-result -name '.mort-result.*' | wc -l | tr -d ' ')" 0 || return 1

    # Both explicit retry and reviewer corrections keep fresh-session semantics.
    for flow in retry correction stale; do
      write_active_plan "file-$flow" || return 1
      : >"$MOCK_LOG"
      flow_args=("MOCK_STATE_DIR=$TEST_HOME/$flow" MOCK_TERMINAL_NOISE=1)
      case "$flow" in
        retry) flow_args+=(MOCK_OUTCOME_SEQUENCE_T001=retry,done); confirmations=2 ;;
        correction) flow_args+=(MOCK_REVIEW_SEQUENCE=revise,approve); confirmations=2 ;;
        stale) flow_args+=(MOCK_OUTCOME_SEQUENCE_T001=retry,done MOCK_RESULT_DEFECT_SEQUENCE=none,empty); confirmations=1 ;;
      esac
      flow_status=0
      output=$(send_interactive_confirmations "$confirmations" 0 |
        env HOME="$TEST_HOME" "${flow_args[@]}" "$LEMURS" mort "file-$flow" --interactive --max-retries 3 2>&1) || flow_status=$?
      if [ "$flow" = stale ]; then
        assert_equals "$flow_status" 5 || return 1
        assert_contains ".lemurs/plans/file-$flow/plan.md" '### T001 [pending]' || return 1
      else
        assert_equals "$flow_status" 0 || { fail "$output"; return 1; }
        assert_contains ".lemurs/plans/file-$flow/plan.md" 'status: completed' || return 1
      fi
      assert_equals "$(grep -c '^RESULT_FILE=' "$MOCK_LOG")" 2 || return 1
      assert_equals "$(grep '^RESULT_FILE=' "$MOCK_LOG" | sort -u | wc -l | tr -d ' ')" 2 || return 1
      while IFS= read -r result_path; do
        [ ! -e "$result_path" ] || fail "result file survived processing: $result_path" || return 1
      done < <(sed -n 's/^RESULT_FILE=//p' "$MOCK_LOG")
    done

    write_active_plan corrected-file || return 1
    : >"$MOCK_LOG"
    output=$(send_interactive_confirmations 1 0 |
      env HOME="$TEST_HOME" MOCK_OUTCOME=retry MOCK_REPLACEMENT_OUTCOME=done MOCK_TERMINAL_NOISE=1 \
      "$LEMURS" mort corrected-file --interactive 2>&1) || return 1
    report=$(find .lemurs/plans/corrected-file/runs -name '*.md' | head -1)
    assert_contains "$report" 'corrected selected task' || return 1
    assert_contains .lemurs/plans/corrected-file/plan.md 'status: completed' || return 1
  done
}

test_interactive_result_failures() {
  for provider in codex claude; do
    new_repo "interactive failures $provider"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    prepare_commit_repo || return 1
    HOME="$TEST_HOME" "$LEMURS" config set mort-agent "$provider" >/dev/null || return 1
    mkdir "$TEST_HOME/captures"
    printf '%s\n' 'private symlink target must never be read' >"$TEST_HOME/secret"
    for failure in missing empty missing-field duplicate order empty-field invalid control trailing symlink fifo directory unreadable provider cancel signal eof integrity; do
      case "$provider:$failure" in claude:provider|claude:cancel|claude:signal|claude:eof) ;; claude:*) continue ;; esac
      [ "$failure" != unreadable ] || [ "$(id -u)" -ne 0 ] || continue
      rm -f "$TEST_REPO/retained.txt" || return 1
      write_active_plan "failure-$failure" || return 1
      : >"$MOCK_LOG"
      before_head=$(git rev-parse HEAD)
      args=("MOCK_RESULT_DEFECT=$failure")
      expected_status=5
      provider_status=0
      case "$failure" in
        invalid) args=(MOCK_OUTCOME=invalid); reason='Invalid LEMURS_OUTCOME' ;;
        missing) reason='Result file is missing' ;;
        empty) reason='Missing LEMURS_OUTCOME' ;;
        missing-field|order) reason='Expected LEMURS_VERIFICATION' ;;
        duplicate) reason='found duplicate, unknown, or out-of-order field' ;;
        empty-field) reason='Empty LEMURS_DETAILS' ;;
        control) reason='contains control characters' ;;
        trailing) reason='Unexpected text outside LEMURS_SUMMARY' ;;
        symlink) args+=("MOCK_LINK_TARGET=$TEST_HOME/secret"); reason='Result file is a symlink' ;;
        fifo|directory|unreadable) reason='not a readable regular file' ;;
        provider) args=(MOCK_EXIT=7 MOCK_OUTCOME=blocked); expected_status=4; provider_status=7; reason='exited with status 7' ;;
        cancel) args=(MOCK_EXIT=130); expected_status=130; provider_status=130; reason='exited with status 130' ;;
        signal) args=(MOCK_CANCEL_PARENT=1); expected_status=130; provider_status=130; reason='was cancelled' ;;
        eof) args=(); reason='Confirmation ended without an answer' ;;
        integrity) args=("MOCK_MORT_FILE=$TEST_REPO/.lemurs/plans/failure-integrity/plan.md"); reason='changed protected Lemurs control state' ;;
      esac
      status=0
      output=$(env HOME="$TEST_HOME" TMPDIR="$TEST_HOME/captures" ${args[@]+"${args[@]}"} \
        MOCK_IMPLEMENT_FILE="$TEST_REPO/retained.txt" MOCK_TERMINAL_NOISE=1 \
        "$LEMURS" mort "failure-$failure" --interactive --max-retries 3 </dev/null 2>&1) || status=$?
      assert_equals "$status" "$expected_status" || { fail "$output"; return 1; }
      assert_equals "$(grep -c '^RESULT_FILE=' "$MOCK_LOG")" 1 || return 1
      assert_output_not_contains "$output" 'Julien' || return 1
      if [ "$failure" != eof ]; then
        assert_output_not_contains "$output" 'Confirm task outcome' || return 1
      fi
      assert_contains ".lemurs/plans/failure-$failure/plan.md" '### T001 [pending]' || return 1
      assert_contains retained.txt implemented || return 1
      assert_equals "$(git rev-parse HEAD)" "$before_head" || return 1
      assert_equals "$(git diff --cached --name-only)" '' || return 1
      [ ! -e .lemurs/.lock ] || fail 'repository lock leaked' || return 1
      [ ! -e ".lemurs/.locks/plans/failure-$failure" ] || fail 'plan lock leaked' || return 1
      assert_equals "$(find .lemurs/plans -name '.mort-result.*' | wc -l | tr -d ' ')" 0 || return 1
      assert_equals "$(find "$TEST_HOME/captures" -name 'lemurs-mort-task.*' -o -name 'lemurs-mort-result.*' | wc -l | tr -d ' ')" 0 || return 1
      if [ "$failure" = integrity ]; then
        assert_output_contains "$output" "$reason" || return 1
        continue
      fi
      report=$(find ".lemurs/plans/failure-$failure/runs" -name '*.md' | head -1)
      assert_contains "$report" "$reason" || return 1
      assert_contains "$report" "Provider exit status: $provider_status." || return 1
      diagnostics=$(sed -n 's/^Diagnostics: //p' "$report")
      assert_file "$diagnostics/terminal.txt" || return 1
      case "$(ls -ld "$diagnostics")" in drwx------*) ;; *) fail 'diagnostics are not private'; return 1 ;; esac
      assert_contains "$diagnostics/terminal.txt" 'misleading' || return 1
      if [ "$failure" = symlink ]; then
        [ ! -L "$diagnostics/result.txt" ] || fail 'unsafe diagnostic symlink' || return 1
        assert_not_contains "$diagnostics/result.txt" 'private symlink target' || return 1
        assert_contains "$TEST_HOME/secret" 'private symlink target' || return 1
      elif [ "$failure" != missing ] && [ "$failure" != fifo ]; then
        assert_file "$diagnostics/result.txt" || return 1
      fi
    done
  done
}

test_removed_execution_options_and_follow_validation() {
  new_repo "removed-options"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  if mort_follow_output=$(HOME="$TEST_HOME" "$LEMURS" mort --follow 2>&1); then
    fail "removed Mort --follow alias was accepted"
    return 1
  fi
  assert_output_contains "$mort_follow_output" "unknown Mort option: --follow" || return 1
  assert_output_not_contains "$mort_follow_output" "deprecated" || return 1

  if mort_commit_output=$(HOME="$TEST_HOME" "$LEMURS" mort --commit 2>&1); then
    fail "removed Mort --commit option was accepted"
    return 1
  fi
  assert_output_contains "$mort_commit_output" "unknown Mort option: --commit" || return 1

  if julien_commit_output=$(HOME="$TEST_HOME" "$LEMURS" julien --commit 2>&1); then
    fail "removed Julien --commit option was accepted"
    return 1
  fi
  assert_output_contains "$julien_commit_output" "unknown command: julien" || return 1

  if follow_invalid_output=$(HOME="$TEST_HOME" "$LEMURS" follow selected-plan 2>&1); then
    fail "lemurs follow accepted a plan argument"
    return 1
  fi
  assert_output_contains "$follow_invalid_output" "lemurs follow does not accept a plan or execution arguments" || return 1
}

test_plan_event_log() {
  new_repo plan-event-log
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  printf '%s\n' ready >tracked.txt
  git add tracked.txt && git commit -qm 'Seed tracked file' && git push -q origin master || return 1
  write_active_plan events || return 1
  local output log=.lemurs/plans/events/events.jsonl
  output=$(HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/state" MOCK_OUTCOME_SEQUENCE_T001=retry,done,done \
    MOCK_REVIEW_SEQUENCE=revise,approve MOCK_REVIEW_FEEDBACK='Use "quoted" labels.' \
    MOCK_IMPLEMENT_FILE="$TEST_REPO/tracked.txt" MOCK_IMPLEMENT_CONTENT=changed \
    "$LEMURS" mort events 2>&1) || { fail "$output"; return 1; }
  assert_output_not_contains "$output" 'worktree is dirty before' || return 1
  assert_output_contains "$output" 'Retained work from attempt 1: 1 file(s)' || return 1
  python3 - "$log" <<'PYEVENTS' || return 1
import json, sys
events = [json.loads(line) for line in open(sys.argv[1])]
assert [e['seq'] for e in events] == list(range(1, len(events) + 1)), events
assert all(e['plan'] == 'events' and e['run'] == events[0]['run'] and e['run'] for e in events)
types = [e['type'] for e in events]
for kind in ('run_started', 'attempt_started', 'session_started', 'session_finished', 'failure',
             'retained_work', 'review_verdict', 'commit', 'completed', 'run_ended'):
    assert kind in types, (kind, types)
assert types[0] == 'run_started' and types[-1] == 'run_ended', types
by = lambda kind: [e['data'] for e in events if e['type'] == kind]
assert by('run_ended')[-1] == {'status': 0, 'outcome': 'completed'}, by('run_ended')
assert [d['attempt'] for d in by('attempt_started')] == [1, 2, 3], by('attempt_started')
assert by('retained_work')[0]['files'] == ['tracked.txt'] and by('retained_work')[0]['task'] == 'T001', by('retained_work')
assert by('failure')[0]['outcome'] == 'retry' and by('failure')[0]['report'].startswith('.lemurs/plans/events/runs/')
revise = [d for d in by('review_verdict') if d['result'] == 'revise']
assert revise and revise[0]['feedback'] == 'Use "quoted" labels.' and revise[0]['task'] == 'T001', by('review_verdict')
assert by('commit')[0]['task'] == 'T001' and len(by('commit')[0]['sha']) == 40, by('commit')
assert {'role', 'agent', 'model', 'effort', 'task'} <= set(by('session_started')[0]), by('session_started')
assert isinstance(by('session_finished')[0]['input_tokens'], (int, str)), by('session_finished')
PYEVENTS
  local total
  total=$(wc -l <"$log" | tr -d ' ')
  output=$(HOME="$TEST_HOME" "$LEMURS" follow events --json --since 3) || return 1
  assert_equals "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" "$((total - 3))" || return 1
  assert_equals "$(printf '%s\n' "$output" | head -n 1)" "$(sed -n 4p "$log")" || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" follow events --json)" "$(cat "$log")" || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" follow events --json --since "$total")" "" || return 1
}

test_plan_event_log_crash_safety() {
  new_repo plan-event-crash
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan crash || return 1
  local log=.lemurs/plans/crash/events.jsonl events="$PROJECT_DIR/lib/events.py" output
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" follow crash --json)" "" || return 1
  python3 -B "$events" "$TEST_REPO" append crash first || return 1
  python3 -B "$events" "$TEST_REPO" append crash second 'text=a "b"
c' 'files[]=x' n:=7 || return 1
  printf '{"seq":3,"at":"torn' >>"$log"
  output=$(HOME="$TEST_HOME" "$LEMURS" follow crash --json) || return 1
  assert_equals "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" 2 || return 1
  LEMURS_RUN_ID=r1 python3 -B "$events" "$TEST_REPO" append crash third || return 1
  python3 - "$log" <<'PYCRASH' || return 1
import json, sys
lines = open(sys.argv[1]).read().split('\n')
assert lines[2] == '{"seq":3,"at":"torn' and lines[-1] == '', lines
third = json.loads(lines[3])
assert third['seq'] == 3 and third['type'] == 'third' and third['run'] == 'r1', third
assert json.loads(lines[1])['data'] == {'text': 'a "b"\nc', 'files': ['x'], 'n': 7}
PYCRASH
  output=$(HOME="$TEST_HOME" "$LEMURS" follow crash --json --since 2) || return 1
  assert_equals "$(printf '%s\n' "$output" | python3 -c 'import json,sys; print([json.loads(l)["seq"] for l in sys.stdin])')" '[3]' || return 1
  if output=$(HOME="$TEST_HOME" "$LEMURS" follow --json 2>&1); then fail 'follow --json without a plan'; return 1; fi
  assert_output_contains "$output" 'lemurs follow --json requires a plan' || return 1
  if output=$(HOME="$TEST_HOME" "$LEMURS" follow crash 2>&1); then fail 'follow PLAN without --json'; return 1; fi
  assert_output_contains "$output" 'lemurs follow PLAN --json' || return 1
  if output=$(HOME="$TEST_HOME" "$LEMURS" follow missing --json 2>&1); then fail 'unknown plan'; return 1; fi
  assert_output_contains "$output" 'plan not found: missing' || return 1
  for invalid in -1 x 01; do
    if output=$(HOME="$TEST_HOME" "$LEMURS" follow crash --json --since "$invalid" 2>&1); then fail "since $invalid"; return 1; fi
  done
  if output=$(HOME="$TEST_HOME" "$LEMURS" follow crash --json --since 2>&1); then fail 'since without value'; return 1; fi
  assert_output_contains "$output" '--since requires a value' || return 1
  if output=$(HOME="$TEST_HOME" "$LEMURS" follow crash --json --verbose 2>&1); then fail 'json with verbose'; return 1; fi
}

# Pins the exit-code contract (docs/execution.md#exit-codes) and run_ended.
test_exit_codes() (
  local output status sleeper
  exit_code_repo() { new_repo "exit-codes-$1" && cd "$TEST_REPO" && init_repo; }
  expect_code() {
    local code=$1; shift
    status=0
    output=$(env HOME="$TEST_HOME" "$@" 2>&1) || status=$?
    assert_equals "$status" "$code" || { fail "$*: $output"; return 1; }
  }

  # 0: a --one-task step stops cleanly, then the rest finishes.
  exit_code_repo finished || return 1
  write_active_plan steps 2026-07-17T09:00:00Z 2 || return 1
  expect_code 0 MOCK_OUTCOME=done "$LEMURS" mort steps --one-task || return 1
  assert_run_ended steps 0 stopped || return 1
  expect_code 0 MOCK_OUTCOME=done "$LEMURS" mort steps || return 1
  assert_run_ended steps 0 completed || return 1

  # 3: a reviewer escalation, and a rerun on the already blocked task.
  exit_code_repo escalated || return 1
  write_active_plan esc || return 1
  expect_code 3 MOCK_REVIEW=escalate MOCK_USER_DECISION='choose the API shape' "$LEMURS" mort esc || return 1
  assert_run_ended esc 3 escalated || return 1
  assert_output_contains "$output" 'Run summary: escalated' || return 1
  assert_status_json esc 'choose the API shape' || return 1
  expect_code 3 "$LEMURS" mort esc || return 1
  assert_run_ended esc 3 escalated || return 1

  # 4: another live Lemurs process holds the lock; 5: the lock owner is unreadable.
  sleep 60 &
  sleeper=$!
  mkdir .lemurs/.lock && printf '%s\n' "$sleeper" >.lemurs/.lock/pid || return 1
  expect_code 4 "$LEMURS" mort esc || { kill "$sleeper"; return 1; }
  assert_output_contains "$output" 'locked by another Lemurs process' || { kill "$sleeper"; return 1; }
  kill "$sleeper"; wait "$sleeper" 2>/dev/null
  printf 'not-a-pid\n' >.lemurs/.lock/pid
  expect_code 5 "$LEMURS" mort esc || return 1
  rm -r .lemurs/.lock || return 1

  # 5: malformed provider results exhaust the retry budget; unknown plans fail before a run.
  exit_code_repo permanent || return 1
  write_active_plan malformed || return 1
  expect_code 5 MOCK_OUTCOME=invalid "$LEMURS" mort malformed --max-retries 0 || return 1
  assert_run_ended malformed 5 failed-permanent || return 1
  expect_code 5 "$LEMURS" mort missing || return 1
  expect_code 5 "$LEMURS" pr missing --fix || return 1

  # maurice --message passes the code of the Mort run it starts.
  exit_code_repo message || return 1
  delegate plan
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new answer >/dev/null || return 1
  expect_code 3 MOCK_ACTION=activate MOCK_REVIEW=escalate "$LEMURS" maurice answer --message 'Approve the plan' || return 1
  assert_output_contains "$output" 'Mort session started' || return 1
  assert_run_ended answer 3 escalated || return 1

  # 64: invalid usage for every command, before any state changes.
  local before args
  before=$(find .lemurs -type f -exec cksum {} + | sort)
  while IFS= read -r args; do
    eval "set -- $args"
    expect_code 64 "$LEMURS" "$@" || return 1
  done <<'USAGE'
mort --bogus
mort one two
mort --max-retries x
mort answer --latest
pr
pr answer --fix --review
pr answer --json --fix
pr answer --fast
maurice --message
maurice answer --message x --retro
list-plans --connected peer --json
list-plans extra
follow answer --json --since 01
--version extra
bogus-command
stop
config get
config connect /tmp
messages bogus
messages show
delete-plan --bogus
validate-plan --bogus
USAGE
  assert_equals "$(find .lemurs -type f -exec cksum {} + | sort)" "$before" || return 1
)

test_structured_status() {
  new_repo structured-status
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  local output schema="$PROJECT_DIR/docs/schemas/status.schema.json" checker="$PROJECT_DIR/tests/status_json.py" filters
  # A draft without a delivery record reports planning; prose status still fails.
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new drafted >/dev/null || return 1
  rm -f .lemurs/plans/drafted/delivery.json
  if HOME="$TEST_HOME" "$LEMURS" pr drafted >/dev/null 2>&1; then fail 'prose status accepted a plan without delivery'; return 1; fi
  assert_status_json drafted || return 1
  python3 - "$TEST_HOME/status.json" <<'PYDRAFT' || return 1
import json, sys
s = json.load(open(sys.argv[1]))
assert s['interface'] == 1 and s['plan'] == 'drafted' and s['status'] == 'draft' and s['stage'] == 'planning', s
assert s['next_action'] == {'token': 'planning', 'text': 'approve the plan with Maurice'} and s['run'] is None, s
assert s['locks'] == {'holder': 'none', 'pid': None} and s['pr'] is None and s['open_requests'] == 0, s
PYDRAFT
  activate_plan implemented || return 1
  assert_status_json implemented || return 1
  output=$(HOME="$TEST_HOME" "$LEMURS" pr implemented 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Reviewed TDD: none' || return 1
  python3 - "$TEST_HOME/status.json" <<'PYIMPL' || return 1
import json, sys
s = json.load(open(sys.argv[1]))
assert s['stage'] == 'implementation' and s['next_action']['token'] == 'implementation' and s['status'] == 'active', s
assert s['task']['id'] == 'T001' and s['task']['index'] == 1 and s['task']['attempt'] is None and s['blocker'] is None, s
PYIMPL
  for action in --fix --handoff --review '--repair-verify implemented:C001'; do
    if output=$(HOME="$TEST_HOME" "$LEMURS" pr implemented --json $action 2>&1); then fail "--json accepted $action"; return 1; fi
    assert_output_contains "$output" "--json reports status only; it cannot be combined with ${action%% *}" || return 1
  done
  # A Julien escalation blocks the task; blocker.decision is the "User action required:" text.
  write_active_plan escalated || return 1
  if output=$(env HOME="$TEST_HOME" MOCK_REVIEW=escalate MOCK_USER_DECISION='choose compatibility behavior' \
    "$LEMURS" mort escalated 2>&1); then fail 'escalated task review succeeded'; return 1; fi
  assert_output_contains "$output" 'User action required: choose compatibility behavior' || return 1
  assert_status_json escalated 'choose compatibility behavior' || return 1
  output=$(HOME="$TEST_HOME" "$LEMURS" pr escalated 2>&1) || { fail "$output"; return 1; }
  [[ "$output" =~ $'\n'Reviewed\ TDD:\ [0-9]+\ tasks?\ \([^{}]*$'\n' ]] || { fail "$output"; return 1; }
  python3 - "$TEST_HOME/status.json" <<'PYBLOCKED' || return 1
import json, sys
s = json.load(open(sys.argv[1]))
assert s['task']['state'] == 'blocked' and s['blocker']['task'] == 'T001', s
assert s['task']['attempt'] == 1 and s['task']['max_attempts'] >= 1, s
assert s['run']['started_at'] and s['run']['alive'] is False and s['run']['last_event_seq'] > 1, s
assert s['tdd']['tasks']['T001']['kind'], s['tdd']
PYBLOCKED
  # A rerun of the already blocked task keeps the original decision.
  HOME="$TEST_HOME" "$LEMURS" mort escalated >/dev/null 2>&1 && { fail 'blocked task resumed'; return 1; }
  assert_status_json escalated 'choose compatibility behavior' || return 1
  write_active_plan final-escalation || return 1
  if output=$(env HOME="$TEST_HOME" MOCK_FINAL_REVIEW=escalate MOCK_FINAL_USER_DECISION='decide release acceptance' \
    "$LEMURS" mort final-escalation 2>&1); then fail 'final review escalation completed'; return 1; fi
  assert_output_contains "$output" 'User action required: decide release acceptance' || return 1
  assert_status_json final-escalation 'decide release acceptance' || return 1
  python3 -B - "$PROJECT_DIR/lib" <<'PYTDD' || return 1
import sys
sys.path.insert(0, sys.argv[1])
from delivery import tdd_summary
assert tdd_summary({'tasks': {}, 'budgets': {}}) == 'none'
state = {'tasks': {'T001': {'kind': 'tests'}, 'T002': {'kind': 'implementation'}, 'T003': {'kind': 'correction'}},
         'budgets': {'T002': 3, 'T001': 1, 'goal': 0}, 'limits': {'T002': 5}, 'inflight': {'owner': 'T002', 'role': 'mort'}}
assert tdd_summary(state) == '3 tasks (1 test, 1 implementation, 1 correction); retries used T001 1, T002 3/5; in flight: T002 mort', tdd_summary(state)
PYTDD
  # list-plans --json lists the prose plans in the same order with the same filters.
  for filters in '' '--status active' '--status draft --status completed' '--all'; do
    output=$(HOME="$TEST_HOME" "$LEMURS" list-plans $filters) || return 1
    HOME="$TEST_HOME" "$LEMURS" list-plans $filters --json >"$TEST_HOME/plans.json" || return 1
    python3 -B "$checker" "$schema" --listing "$TEST_HOME/plans.json" || return 1
    python3 - "$TEST_HOME/plans.json" "$output" <<'PYLIST' || return 1
import json, sys
data = json.load(open(sys.argv[1]))
rows = [f"{p['plan']} [{p['status']}]" for p in data['plans']]
expected = [] if sys.argv[2].startswith('No ') else sys.argv[2].splitlines()
assert rows == expected, (rows, expected)
stages = {p['plan']: p['stage'] for p in data['plans']}
assert stages.get('drafted', 'planning') == 'planning' and stages.get('implemented', 'implementation') == 'implementation', stages
assert all(p['updated_at'] for p in data['plans']), data
PYLIST
  done
  output=$(HOME="$TEST_HOME" "$LEMURS" list-plans --status completed --json) || return 1
  assert_equals "$output" '{"interface": 1, "plans": []}' || return 1
  if HOME="$TEST_HOME" "$LEMURS" list-plans --connected peer --json >/dev/null 2>&1; then fail 'connected --json accepted'; return 1; fi
}

test_plan_event_log_integrity() {
  new_repo plan-event-integrity
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  local plan output
  write_active_plan appended || return 1
  output=$(HOME="$TEST_HOME" MOCK_MORT_FILE="$TEST_REPO/.lemurs/plans/appended/events.jsonl" \
    "$LEMURS" mort appended --one-task 2>&1) || { fail "$output"; return 1; }
  assert_contains .lemurs/plans/appended/events.jsonl mort-mutation || return 1
  assert_contains .lemurs/plans/appended/events.jsonl '"type":"run_ended"' || return 1
  for plan in truncated edited; do
    git switch -q master || return 1
    write_active_plan "$plan" || return 1
    if [ "$plan" = truncated ]; then
      set -- MOCK_MORT_TRUNCATE="$TEST_REPO/.lemurs/plans/$plan/events.jsonl"
    else
      set -- MOCK_MORT_EDIT="$TEST_REPO/.lemurs/plans/$plan/events.jsonl"
    fi
    if output=$(env HOME="$TEST_HOME" "$@" "$LEMURS" mort "$plan" --one-task 2>&1); then
      fail "Mort accepted a $plan event log"; return 1
    fi
    assert_output_contains "$output" 'Mort changed protected Lemurs control state' || return 1
  done
}

test_mort_follow_streams_continuously() {
  new_repo "continuous-follow"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan interactive-follow 2026-07-17T09:00:00Z
  write_active_plan follow-first "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  write_active_plan follow-second 2026-07-17T11:00:00Z

  # Live follower logs must not mutate the repository Julien is auditing.
  follow_output="$TEST_HOME/follower.out"
  follow_status="$TEST_HOME/follower.err"
  tail_log="$TEST_HOME/tail.log"
  follow_bin="$TEST_TMP/follow-bin"
  system_tail=$(command -v tail)
  mkdir -p "$follow_bin"
  cat >"$follow_bin/tail" <<'EOF'
#!/usr/bin/env bash
printf '%s|%s\n' "$$" "$*" >>"${MOCK_TAIL_LOG:?}"
exec "${SYSTEM_TAIL:?}" "$@"
EOF
  chmod +x "$follow_bin/tail"
  : >"$follow_output"
  : >"$follow_status"
  : >"$tail_log"
  printf '%s\n' "transcript	stale-autonomous-output" >"$TEST_REPO/.lemurs/.run-events.autonomous.999999"
  printf '%s\n' stale-interactive-output >"$TEST_REPO/.lemurs/.mort-output.interactive.999999"

  interactive_release="$TEST_HOME/release-interactive"
  first_release="$TEST_HOME/release-first"
  second_release="$TEST_HOME/release-second"
  follow_pid=""
  active_mort_pid=""
  follow_test_cleanup() {
    : >"$interactive_release"
    : >"$first_release"
    : >"$second_release"
    if [ -n "$follow_pid" ]; then
      kill -TERM "$follow_pid" 2>/dev/null || true
      wait "$follow_pid" 2>/dev/null || true
    fi
    if [ -n "$active_mort_pid" ]; then
      wait "$active_mort_pid" 2>/dev/null || true
    fi
  }
  trap follow_test_cleanup EXIT

  (
    trap - INT
    exec env HOME="$TEST_HOME" PATH="$follow_bin:$PATH" SYSTEM_TAIL="$system_tail" MOCK_TAIL_LOG="$tail_log" \
      "$LEMURS" follow --verbose >"$follow_output" 2>"$follow_status"
  ) &
  follow_pid=$!
  wait_for_contains "$follow_status" "waiting for autonomous runs" || return 1
  [ ! -d "$TEST_REPO/.lemurs/.lock" ] || fail "the Mort follower acquired the repository lock" || return 1
  sleep 0.2
  assert_not_contains "$follow_output" stale-autonomous-output || return 1
  assert_not_contains "$follow_output" stale-interactive-output || return 1

  interactive_ready="$TEST_HOME/ready-interactive"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" MOCK_PROGRESS=interactive-only-progress \
    MOCK_READY_FILE="$interactive_ready" MOCK_RELEASE_FILE="$interactive_release" \
    "$LEMURS" mort interactive-follow --interactive >"$TEST_HOME/interactive.out" 2>"$TEST_HOME/interactive.err" &
  active_mort_pid=$!
  wait_for_file "$interactive_ready" || return 1
  sleep 0.2
  assert_not_contains "$follow_output" interactive-only-progress || return 1
  : >"$interactive_release"
  wait "$active_mort_pid" || return 1
  active_mort_pid=""

  first_ready="$TEST_HOME/ready-first"
  env HOME="$TEST_HOME" MOCK_COMPACTIONS=1 MOCK_PROGRESS=first-live-progress MOCK_FINISH_PROGRESS=first-final-progress \
    MOCK_READY_FILE="$first_ready" MOCK_RELEASE_FILE="$first_release" \
    "$LEMURS" mort follow-first >"$TEST_HOME/first.out" 2>"$TEST_HOME/first.err" &
  active_mort_pid=$!
  wait_for_file "$first_ready" || return 1
  wait_for_contains "$follow_output" first-live-progress || return 1
  kill -0 "$active_mort_pid" 2>/dev/null || fail "Mort exited before live progress was observed" || return 1
  : >"$first_release"
  wait "$active_mort_pid" || return 1
  active_mort_pid=""
  wait_for_contains "$follow_output" "Mort (codex) context compaction:" || return 1
  wait_for_contains "$follow_output" first-final-progress || return 1
  assert_not_contains "$TEST_HOME/first.out" first-live-progress || return 1
  assert_not_contains "$TEST_HOME/first.out" "context compaction:" || return 1
  wait_for_contains "$follow_output" "Julien task review" || return 1
  wait_for_contains "$follow_output" "Julien final review" || return 1
  first_live_count=$(grep -Fc -- first-live-progress "$follow_output")
  first_final_count=$(grep -Fc -- first-final-progress "$follow_output")
  assert_equals "$first_live_count" 2 || return 1
  assert_equals "$first_final_count" 2 || return 1

  HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null || return 1
  second_ready="$TEST_HOME/ready-second"
  env HOME="$TEST_HOME" MOCK_COMPACTIONS=1 MOCK_PROGRESS=second-live-progress MOCK_FINISH_PROGRESS=second-final-progress \
    MOCK_STATE_DIR="$TEST_HOME/follow-recovery" MOCK_OUTCOME_SEQUENCE_T001=blocked,done \
    MOCK_BLOCKER_REVIEW=replan MOCK_REPLAN_ACTION=pending \
    MOCK_READY_FILE="$second_ready" MOCK_RELEASE_FILE="$second_release" \
    "$LEMURS" mort follow-second >"$TEST_HOME/second.out" 2>"$TEST_HOME/second.err" &
  active_mort_pid=$!
  wait_for_file "$second_ready" || return 1
  wait_for_contains "$follow_output" "Mort (claude) context compaction:" || return 1
  wait_for_contains "$follow_output" second-live-progress || return 1
  : >"$second_release"
  wait "$active_mort_pid" || return 1
  active_mort_pid=""
  wait_for_contains "$follow_output" second-final-progress || return 1
  wait_for_contains "$follow_output" 'Julien blocker review' || return 1
  wait_for_contains "$follow_output" 'Maurice replan started' || return 1
  wait_for_contains "$follow_output" 'Blocker recovery approved: resume Mort for T001' || return 1

  kill -TERM "$follow_pid" || return 1
  wait "$follow_pid"
  follow_exit=$?
  follow_pid=""
  assert_equals "$follow_exit" 130 || return 1
  assert_contains "$follow_status" "following autonomous run" || return 1
  assert_contains "$follow_status" "autonomous run finished; waiting for the next run" || return 1
  followed_invocations=$(grep -c -- '-n +1 -f' "$tail_log")
  assert_equals "$followed_invocations" 2 || return 1
}

test_follow_dead_owner() {
  new_repo "follow-dead-owner"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  owner="" follower="" late_follower=""
  local first="$TEST_HOME/first" late="$TEST_HOME/late" events notice
  dead_owner_cleanup() {
    for pid in "$owner" "$follower" "$late_follower"; do
      if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
      fi
    done
  }
  trap dead_owner_cleanup EXIT
  mkdir .lemurs/.lock || return 1
  sleep 120 &
  owner=$!
  events=".lemurs/.run-events.autonomous.$owner"
  printf '%s\n' "$owner" >.lemurs/.lock/pid
  printf 'transcript\tattached-event\n' >"$events"
  HOME="$TEST_HOME" "$LEMURS" follow --verbose >"$first.out" 2>"$first.err" &
  follower=$!
  wait_for_contains "$first.out" attached-event || return 1
  printf 'transcript\tfinal-event\n' >>"$events"
  cp "$events" "$TEST_HOME/expected-events" || return 1
  notice="Run process PID $owner is no longer active; waiting for the next run..."
  kill "$owner" || return 1
  wait "$owner" 2>/dev/null || true
  owner=""
  wait_for_contains "$first.err" "$notice" || return 1
  HOME="$TEST_HOME" "$LEMURS" follow --verbose >"$late.out" 2>"$late.err" &
  late_follower=$!
  wait_for_contains "$late.err" "$notice" || return 1
  sleep 0.4
  assert_equals "$(cat .lemurs/.lock/pid)" "${events##*.}" || return 1
  cmp "$events" "$TEST_HOME/expected-events" || return 1

  sleep 120 &
  owner=$!
  printf 'transcript\tnext-run-event\n' >".lemurs/.run-events.autonomous.$owner"
  printf '%s\n' "$owner" >.lemurs/.lock/pid
  wait_for_contains "$first.out" next-run-event || return 1
  wait_for_contains "$late.out" next-run-event || return 1
  assert_equals "$(grep -Fc final-event "$first.out")" 1 || return 1
  assert_equals "$(grep -Fc "$notice" "$first.err")" 1 || return 1
  assert_equals "$(grep -Fc "$notice" "$late.err")" 1 || return 1
  assert_not_contains "$late.out" attached-event || return 1
  assert_not_contains "$late.out" final-event || return 1
}

test_follow_concise_suppresses_transcript() {
  new_repo "concise-follow"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan concise-follow || return 1
  follow_output="$TEST_HOME/concise-follower.out"
  follow_status="$TEST_HOME/concise-follower.err"
  ready_file="$TEST_HOME/concise-ready"
  release_file="$TEST_HOME/concise-release"
  : >"$follow_output"
  : >"$follow_status"
  follow_pid=""
  mort_pid=""
  concise_cleanup() {
    : >"$release_file"
    if [ -n "$follow_pid" ]; then
      kill -TERM "$follow_pid" 2>/dev/null || true
      wait "$follow_pid" 2>/dev/null || true
    fi
    if [ -n "$mort_pid" ]; then
      wait "$mort_pid" 2>/dev/null || true
    fi
  }
  trap concise_cleanup EXIT

  (
    trap - INT
    exec env HOME="$TEST_HOME" "$LEMURS" follow >"$follow_output" 2>"$follow_status"
  ) &
  follow_pid=$!
  wait_for_contains "$follow_status" "waiting for autonomous runs" || return 1
  env HOME="$TEST_HOME" MOCK_COMPACTIONS=1 MOCK_PROGRESS=concise-hidden-progress MOCK_READY_FILE="$ready_file" MOCK_RELEASE_FILE="$release_file" \
    "$LEMURS" mort concise-follow >"$TEST_HOME/mort.out" 2>"$TEST_HOME/mort.err" &
  mort_pid=$!
  wait_for_file "$ready_file" || return 1
  sleep 0.2
  assert_not_contains "$follow_output" "context compaction:" || return 1
  assert_not_contains "$follow_output" concise-hidden-progress || return 1
  : >"$release_file"
  wait "$mort_pid" || return 1
  mort_pid=""
  wait_for_contains "$follow_output" "Mort outcome: done" || return 1
  assert_not_contains "$follow_output" "context compaction:" || return 1
  assert_not_contains "$follow_output" concise-hidden-progress || return 1
  kill -TERM "$follow_pid" || return 1
  wait "$follow_pid"
  follow_exit=$?
  follow_pid=""
  assert_equals "$follow_exit" 130 || return 1
}

test_mort_follow_ctrl_c_cleanup() {
  new_repo "follow-ctrl-c"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  follow_output="$TEST_REPO/follower.out"
  follow_status="$TEST_REPO/follower.err"
  follower_pid_file="$TEST_REPO/follower.pid"
  tail_log="$TEST_REPO/tail.log"
  follow_bin="$TEST_TMP/follow-signal-bin"
  system_tail=$(command -v tail)
  mkdir -p "$follow_bin"
  cat >"$follow_bin/tail" <<'EOF'
#!/usr/bin/env bash
printf '%s|%s\n' "$$" "$*" >>"${MOCK_TAIL_LOG:?}"
exec "${SYSTEM_TAIL:?}" "$@"
EOF
  chmod +x "$follow_bin/tail"
  : >"$tail_log"

  owner_pid=""
  signal_helper_pid=""
  follow_signal_cleanup() {
    if [ -n "$signal_helper_pid" ]; then
      kill "$signal_helper_pid" 2>/dev/null || true
      wait "$signal_helper_pid" 2>/dev/null || true
    fi
    if [ -n "$owner_pid" ]; then
      kill "$owner_pid" 2>/dev/null || true
      wait "$owner_pid" 2>/dev/null || true
    fi
  }
  trap follow_signal_cleanup EXIT

  sleep 30 &
  owner_pid=$!
  mkdir "$TEST_REPO/.lemurs/.lock" || return 1
  printf '%s\n' "$owner_pid" >"$TEST_REPO/.lemurs/.lock/pid"
  printf '%s\n' "transcript	ctrl-c-live-progress" >"$TEST_REPO/.lemurs/.run-events.autonomous.$owner_pid"

  (
    wait_for_file "$follower_pid_file" || exit 1
    wait_for_contains "$tail_log" "-n +1 -f" || exit 1
    signal_follower_pid=$(sed -n '1p' "$follower_pid_file")
    kill -INT "$signal_follower_pid"
  ) &
  signal_helper_pid=$!

  bash -c 'printf "%s\n" "$$" >"$1"; shift; exec "$@"' signal-launcher "$follower_pid_file" \
    env HOME="$TEST_HOME" PATH="$follow_bin:$PATH" SYSTEM_TAIL="$system_tail" MOCK_TAIL_LOG="$tail_log" \
    "$LEMURS" follow --verbose >"$follow_output" 2>"$follow_status"
  follow_exit=$?
  wait "$signal_helper_pid" || return 1
  signal_helper_pid=""
  assert_equals "$follow_exit" 130 || return 1
  followed_tail_pid=$(awk -F'|' '$2 ~ /-n \+1 -f/ { pid=$1 } END { print pid }' "$tail_log")
  [ -n "$followed_tail_pid" ] || fail "the follower did not launch tail -f" || return 1
  if kill -0 "$followed_tail_pid" 2>/dev/null; then
    fail "the follower left its tail child running after Ctrl-C"
    return 1
  fi
  assert_dir "$TEST_REPO/.lemurs/.lock" || return 1
  finished_owner_pid=$owner_pid
  kill "$owner_pid" 2>/dev/null || true
  wait "$owner_pid" 2>/dev/null || true
  owner_pid=""
  rm -f "$TEST_REPO/.lemurs/.lock/pid" "$TEST_REPO/.lemurs/.run-events.autonomous.$finished_owner_pid"
  rmdir "$TEST_REPO/.lemurs/.lock" || return 1
}



test_revision_preserves_completed_tasks() {
  new_repo "immutable-revision"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan safe-revision 2 || return 1
  mkdir -p "$TEST_REPO/.lemurs/plans/safe-revision/runs" \
    "$TEST_REPO/.lemurs/plans/safe-revision/history"
  cat >"$TEST_REPO/.lemurs/plans/safe-revision/plan.md" <<'EOF'
---
lemurs: 5
name: safe-revision
status: active
task_complexity: normal
created: 2026-07-17T10:00:00Z
updated: 2026-07-17T10:00:00Z
---

# Safe revision

## Goal
Keep completed work immutable.

## Acceptance Criteria
- Completed behavior stays unchanged.

## Scope
- Includes: safe replanning.
- Excludes: rewriting completed work.

## Decisions
- Preserve task history.

## Review Commits

#### C001 Preserve completed behavior
- Tasks: T001 T002
- Verify: test -f .gitignore

## Tasks

### T001 [done] Preserve immutable completed behavior
- TDD: exception
- Change: Keep immutable completed behavior.
- Done when: Completed behavior remains.
- Verify: Compare the completed task section.
- Approach:
  - Retain the accepted implementation and its verification evidence.

### T002 [pending] Finish remaining work
- TDD: exception
- Change: Implement remaining behavior.
- Done when: Remaining behavior works.
- Verify: Run focused tests.
- Approach:
  - Complete only the remaining scoped behavior.
EOF
  chmod u+w "$TEST_REPO/.lemurs/plans/safe-revision/history/activation.md" || return 1
  cp "$TEST_REPO/.lemurs/plans/safe-revision/plan.md" \
    "$TEST_REPO/.lemurs/plans/safe-revision/history/activation.md" || return 1
  chmod a-w "$TEST_REPO/.lemurs/plans/safe-revision/history/activation.md" || return 1
  : >"$MOCK_LOG"
  if printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=mutate_done "$LEMURS" maurice safe-revision >/dev/null 2>&1; then
    fail "unsafe completed-task revision was approved"
    return 1
  fi
  assert_contains "$TEST_REPO/.lemurs/plans/safe-revision/plan.md" "immutable completed behavior" || return 1
  assert_not_contains "$TEST_REPO/.lemurs/plans/safe-revision/plan.md" "changed completed behavior" || return 1
  assert_contains "$MOCK_LOG" "PROVIDER=" || return 1
  assert_file "$TEST_REPO/.lemurs/plans/safe-revision/revision.md"
}

test_ui_design_meetings() (
  local provider=$1 name=ui-design plan reference output
  new_repo "UI design $provider"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent "$provider" >/dev/null || return 1
  plan="$TEST_REPO/.lemurs/plans/$name"
  HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_UI_DESIGN=draft "$LEMURS" maurice --new "$name" >/dev/null || return 1
  assert_contains "$plan/plan.md" 'status: draft' || return 1
  [ ! -d "$plan/design/snapshots" ] || return 1
  HOME="$TEST_HOME" "$LEMURS" validate-plan "$name" >/dev/null || return 1
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice "$name" >/dev/null || return 1
  [ -f "$plan/design/candidate/mockup with spaces.png" ] || return 1
  if HOME="$TEST_HOME" MOCK_ACTION=approve_existing MOCK_EXIT=7 "$LEMURS" maurice "$name" >/dev/null 2>&1; then return 1; fi
  assert_contains "$plan/plan.md" 'status: draft' || return 1
  [ ! -d "$plan/design/snapshots" ] || return 1
  if HOME="$TEST_HOME" MOCK_ACTION=approve_existing MOCK_EXIT=130 "$LEMURS" maurice "$name" >/dev/null 2>&1; then return 1; fi
  assert_contains "$plan/plan.md" 'status: draft' || return 1
  if HOME="$TEST_HOME" MOCK_ACTION=approve_existing MOCK_UI_DESIGN=changed "$LEMURS" maurice "$name" >/dev/null 2>&1; then return 1; fi
  assert_contains "$plan/plan.md" 'status: draft' || return 1
  HOME="$TEST_HOME" MOCK_ACTION=approve_existing MOCK_UI_DESIGN=approved "$LEMURS" maurice "$name" >/dev/null || return 1
  reference=$(sed -n 's/^- Artifacts: //p' "$plan/plan.md")
  cmp "$plan/design/candidate/index.html" "$plan/design/snapshots/$reference/files/index.html" || return 1
  printf 'later candidate' >"$plan/design/candidate/index.html"
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice "$name" >/dev/null || return 1
  assert_contains "$MOCK_LOG" "$plan/design/snapshots/$reference/files" || return 1
  assert_contains "$MOCK_LOG" 'mockup with spaces.png' || return 1
  HOME="$TEST_HOME" MOCK_ACTION=approve_existing "$LEMURS" maurice "$name" >/dev/null || return 1
  HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_REVIEW=approve "$LEMURS" mort "$name" >/dev/null || return 1
  assert_contains "$MOCK_LOG" 'Approved design artifacts' || return 1
  python3 - "$MOCK_LOG" "$plan/design/snapshots/$reference/files" <<'PYCONTEXT' || return 1
from pathlib import Path
import sys
sessions = Path(sys.argv[1]).read_text().split('PROVIDER=')
for role in ('mort', 'julien', 'clover'):
    matching = [session for session in sessions if 'Lemurs ' + role + ' instructions' in session]
    assert matching and all(sys.argv[2] in session and 'mockup with spaces.png' in session for session in matching), role
PYCONTEXT
  HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice "$name" --retro >/dev/null || return 1
  chmod u+w "$plan/design/snapshots/$reference/files/index.html"
  printf tampered >"$plan/design/snapshots/$reference/files/index.html"
  if output=$(HOME="$TEST_HOME" "$LEMURS" maurice "$name" --retro 2>&1); then return 1; fi
  assert_output_contains "$output" 'design' || return 1
)

test_revision_candidates_and_single_approval() {
  new_repo "single approval"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  draft_output=$(env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new retained-draft) || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retained-draft/plan.md" "status: draft" || return 1
  assert_output_not_contains "$draft_output" "Approve" || return 1

  activate_plan normalized-revision || return 1
  plan_dir="$TEST_REPO/.lemurs/plans/normalized-revision"
  cp "$plan_dir/plan.md" "$plan_dir/revision.md" || return 1
  assert_contains "$plan_dir/revision.md" "status: active" || return 1
  revision_output=$(env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice normalized-revision) || return 1
  assert_contains "$plan_dir/plan.md" "status: active" || return 1
  assert_contains "$plan_dir/revision.md" "status: draft" || return 1
  assert_contains "$MOCK_LOG" 'validate-plan normalized-revision --revision' || return 1
  assert_output_not_contains "$revision_output" "Approve" || return 1

  approved_output=$(env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice retained-draft) || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retained-draft/plan.md" "status: active" || return 1
  assert_output_not_contains "$approved_output" "[y/N]"
}

test_mort_allows_different_plan_maurice() {
  new_repo "Mort plan concurrency"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan execution-plan || return 1
  write_active_plan deletion-active || return 1
  execution_ready="$TEST_HOME/execution-ready"
  execution_release="$TEST_HOME/execution-release"
  interruption_ready="$TEST_HOME/interruption-ready"
  interruption_release="$TEST_HOME/interruption-release"
  active_pid=""
  mort_concurrency_cleanup() {
    : >"$execution_release"
    : >"$interruption_release"
    if [ -n "$active_pid" ]; then
      wait "$active_pid" 2>/dev/null || true
    fi
  }
  trap mort_concurrency_cleanup EXIT

  env HOME="$TEST_HOME" MOCK_READY_FILE="$execution_ready" MOCK_RELEASE_FILE="$execution_release" \
    MOCK_WAIT_ROLE=mort "$LEMURS" mort execution-plan >/dev/null 2>&1 &
  active_pid=$!
  wait_for_file "$execution_ready" || return 1
  assert_dir "$TEST_REPO/.lemurs/.lock" || return 1
  assert_dir "$TEST_REPO/.lemurs/.locks/plans/execution-plan" || return 1
  repository_owner=$(sed -n '1p' "$TEST_REPO/.lemurs/.lock/pid")
  plan_owner=$(sed -n '1p' "$TEST_REPO/.lemurs/.locks/plans/execution-plan/pid")
  assert_equals "$repository_owner" "$active_pid" || return 1
  assert_equals "$plan_owner" "$active_pid" || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new parallel-planning >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/parallel-planning/plan.md" "status: draft" || return 1
  local approval_output
  approval_output=$(printf 'yes\n' | env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_PRIVATE_FILE="$TEST_REPO/.lemurs/instructions.md" \
    "$LEMURS" maurice --new parallel-approved 2>&1) || { fail "$approval_output"; return 1; }
  assert_contains .lemurs/plans/parallel-approved/plan.md 'status: active' || return 1
  assert_output_contains "$approval_output" 'Instruction proposal retained' || return 1
  assert_output_contains "$approval_output" 'Run later: lemurs mort parallel-approved' || return 1
  assert_not_contains .lemurs/instructions.md PROPOSED_PRIVATE_GUIDANCE || return 1

  if same_plan_output=$(HOME="$TEST_HOME" "$LEMURS" maurice execution-plan 2>&1); then
    fail "Maurice opened the plan owned by Mort"
    return 1
  fi
  assert_output_contains "$same_plan_output" "plan 'execution-plan' is locked by another Lemurs process" || return 1
  if HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null 2>&1; then
    fail "project configuration ignored Mort's repository lock"
    return 1
  fi
  assert_equals "$(sed -n '1p' "$TEST_REPO/.lemurs/.lock/pid")" "$active_pid" || return 1
  if HOME="$TEST_HOME" "$LEMURS" delete-plan deletion-active --yes >/dev/null 2>&1; then
    fail "direct deletion ignored Mort's repository lock"
    return 1
  fi
  assert_dir "$TEST_REPO/.lemurs/plans/deletion-active" || return 1

  if deletion_output=$(printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=request_delete \
    "$LEMURS" maurice deletion-active 2>&1); then
    fail "Maurice deleted a plan without the repository lock"
    return 1
  fi
  assert_output_contains "$deletion_output" "cannot delete plan 'deletion-active' while repository execution is locked" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/deletion-active/plan.md" "status: active" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/deletion-active/revision.md" "status: draft" || return 1
  assert_not_contains "$TEST_REPO/.lemurs/plans/deletion-active/revision.md" "status: delete-requested" || return 1

  if draft_deletion_output=$(printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=request_delete \
    "$LEMURS" maurice --new deletion-draft 2>&1); then
    fail "Maurice deleted a new draft without the repository lock"
    return 1
  fi
  assert_output_contains "$draft_deletion_output" "Plan kept: deletion-draft" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/deletion-draft/plan.md" "status: draft" || return 1
  assert_not_contains "$TEST_REPO/.lemurs/plans/deletion-draft/plan.md" "status: delete-requested" || return 1

  : >"$execution_release"
  wait "$active_pid" || return 1
  active_pid=""
  assert_contains "$TEST_REPO/.lemurs/plans/execution-plan/plan.md" "status: completed" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "Mort retained the repository lock after completion" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/execution-plan" ] || fail "Mort retained its plan lock after completion" || return 1

  write_active_plan interrupted-execution || return 1
  env HOME="$TEST_HOME" MOCK_READY_FILE="$interruption_ready" MOCK_RELEASE_FILE="$interruption_release" \
    MOCK_WAIT_ROLE=mort "$LEMURS" mort interrupted-execution >/dev/null 2>&1 &
  active_pid=$!
  wait_for_file "$interruption_ready" || return 1
  kill -TERM "$active_pid" || return 1
  : >"$interruption_release"
  if wait "$active_pid"; then
    fail "interrupted Mort completed successfully"
    return 1
  fi
  active_pid=""
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "interrupted Mort retained the repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/interrupted-execution" ] || fail "interrupted Mort retained its plan lock" || return 1
  trap - EXIT
}


test_planning_publication_cleanup() (
  local ending output pid ready release
  for ending in save fail signal; do
    new_repo "planning-cleanup-$ending"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    ready="$TEST_HOME/ready" release="$TEST_HOME/release" pid=""
    trap ': >"$release"; [ -z "$pid" ] || wait "$pid" 2>/dev/null || true' EXIT
    local exit_status=0
    [ "$ending" != fail ] || exit_status=7
    env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_EXIT="$exit_status" MOCK_WAIT_ROLE=maurice \
      MOCK_READY_FILE="$ready" MOCK_RELEASE_FILE="$release" "$LEMURS" maurice --new waiting >"$TEST_HOME/waiting.log" 2>&1 &
    pid=$!
    wait_for_file "$ready" || return 1
    output=$(printf 'yes\n' | env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_PRIVATE_FILE="$TEST_REPO/.lemurs/instructions.md" \
      "$LEMURS" maurice --new publisher 2>&1) || { fail "$output"; return 1; }
    assert_contains .lemurs/instructions.md PROPOSED_PRIVATE_GUIDANCE || return 1
    [ ! -d .lemurs/.knowledge.lock ] || { fail "publisher exit retained guidance lock"; return 1; }
    [ "$ending" != signal ] || kill -TERM "$pid" || return 1
    : >"$release"
    local result=0
    wait "$pid" || result=$?
    pid=""
    case "$ending" in save) assert_equals "$result" 0 ;; fail) assert_equals "$result" 7 ;; signal) assert_equals "$result" 130 ;; esac || { cat "$TEST_HOME/waiting.log"; return 1; }
    assert_contains .lemurs/instructions.md PROPOSED_PRIVATE_GUIDANCE || return 1
    [ ! -d .lemurs/.locks/plans/waiting ] || { fail 'planning lock retained'; return 1; }
    trap - EXIT
  done
)

test_planning_publication_review_integrity() (
  new_repo planning-journal-integrity
  cd "$TEST_REPO" || return 1
  init_repo && write_active_plan guarded || return 1
  local output
  if output=$(env HOME="$TEST_HOME" MOCK_JULIEN_FILE="$TEST_REPO/.lemurs/.instructions-publications" \
    "$LEMURS" mort guarded 2>&1); then
    fail 'review accepted instruction journal tampering'; return 1
  fi
  assert_output_contains "$output" 'Protected repository or Lemurs control state changed during Julien review' || return 1
  assert_contains .lemurs/plans/guarded/plan.md 'status: active' || return 1
)

test_planning_compatibility_conflict() (
  new_repo "planning-compatibility-$1"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan waiting || return 1
  printf 'New consequential private rule.\n' >>.lemurs/instructions.md
  local output
  if output=$(env HOME="$TEST_HOME" MOCK_COMPATIBILITY_REVIEW="$1" "$LEMURS" mort waiting 2>&1); then
    fail 'conflicting guidance started implementation'; return 1
  fi
  assert_output_contains "$output" 'stopped before implementation' || return 1
  [ ! -f .lemurs/plans/waiting/tdd.json ] || { fail 'implementation began'; return 1; }
  : >"$MOCK_LOG"
  if output=$(env HOME="$TEST_HOME" "$LEMURS" mort waiting 2>&1); then return 1; fi
  [ ! -s "$MOCK_LOG" ] || { fail 'identical rejected compatibility review repeated'; return 1; }
  env HOME="$TEST_HOME" MOCK_ACTION=approve_existing "$LEMURS" maurice waiting >/dev/null || return 1
  assert_contains "$MOCK_LOG" '--- Rejected activation or guidance compatibility review ---' || return 1
  : >"$MOCK_LOG"
  output=$(env HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/approved.txt" "$LEMURS" mort waiting 2>&1) || { fail "$output"; return 1; }
  assert_not_contains "$MOCK_LOG" '--- Julien approved plan guidance compatibility review ---' || return 1
  assert_file approved.txt || return 1
)

test_maurice_meetings_lock_only_their_plan() {
  new_repo "Maurice plan concurrency"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  meeting_ready="$TEST_HOME/meeting-ready"
  meeting_release="$TEST_HOME/meeting-release"
  maurice_pid=""
  maurice_concurrency_cleanup() {
    : >"$meeting_release"
    if [ -n "$maurice_pid" ]; then
      wait "$maurice_pid" 2>/dev/null || true
    fi
  }
  trap maurice_concurrency_cleanup EXIT

  env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_READY_FILE="$meeting_ready" MOCK_RELEASE_FILE="$meeting_release" \
    MOCK_WAIT_ROLE=maurice "$LEMURS" maurice --new meeting-one >/dev/null 2>&1 &
  maurice_pid=$!
  wait_for_file "$meeting_ready" || return 1
  assert_dir "$TEST_REPO/.lemurs/.locks/plans/meeting-one" || return 1
  assert_equals "$(sed -n '1p' "$TEST_REPO/.lemurs/.locks/plans/meeting-one/pid")" "$maurice_pid" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "Maurice claimed the repository execution lock" || return 1

  local preflight_before preflight_providers preflight_output
  preflight_before=$(lemurs_state_snapshot)
  preflight_providers=$(cat "$MOCK_LOG")
  if preflight_output=$(HOME="$TEST_HOME" "$LEMURS" validate-plan meeting-one 2>&1); then
    fail "unfinished meeting passed preflight"; return 1
  fi
  assert_output_contains "$preflight_output" 'active plans may not contain Open Questions' || return 1
  assert_equals "$(lemurs_state_snapshot)" "$preflight_before" || return 1
  assert_equals "$(cat "$MOCK_LOG")" "$preflight_providers" || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new meeting-two >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/meeting-two/plan.md" "status: draft" || return 1
  if same_meeting_output=$(HOME="$TEST_HOME" "$LEMURS" maurice meeting-one 2>&1); then
    fail "a second Maurice meeting opened the locked plan"
    return 1
  fi
  assert_output_contains "$same_meeting_output" "plan 'meeting-one' is locked by another Lemurs process" || return 1
  if deletion_output=$(HOME="$TEST_HOME" "$LEMURS" delete-plan meeting-one --yes 2>&1); then
    fail "direct deletion ignored Maurice's plan lock"
    return 1
  fi
  assert_output_contains "$deletion_output" "plan 'meeting-one' is locked by another Lemurs process" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "failed deletion retained the repository lock" || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent claude >/dev/null || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "project configuration retained the repository lock" || return 1

  : >"$meeting_release"
  wait "$maurice_pid" || return 1
  maurice_pid=""
  trap - EXIT
  assert_contains "$TEST_REPO/.lemurs/plans/meeting-one/plan.md" "status: draft" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/meeting-one" ] || fail "Maurice retained its plan lock" || return 1
}

test_lock_rejects_concurrent_change() {
  new_repo "locking"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  mkdir "$TEST_REPO/.lemurs/.lock" || return 1
  if HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null 2>&1; then
    rmdir "$TEST_REPO/.lemurs/.lock"
    fail "concurrent state mutation ignored the lock"
    return 1
  fi
  write_active_plan locked-plan 2026-07-17T10:00:00Z
  if HOME="$TEST_HOME" "$LEMURS" delete-plan locked-plan --yes >/dev/null 2>&1; then
    rmdir "$TEST_REPO/.lemurs/.lock"
    fail "plan deletion ignored the lock"
    return 1
  fi
  assert_dir "$TEST_REPO/.lemurs/plans/locked-plan" || return 1
  assert_dir "$TEST_REPO/.lemurs/.lock" || return 1
  rmdir "$TEST_REPO/.lemurs/.lock"
  configured=$(HOME="$TEST_HOME" "$LEMURS" config get mort-agent)
  assert_equals "$configured" codex || return 1

  write_active_plan stale-locks || return 1
  stale_ready="$TEST_TMP/stale-ready"
  stale_release="$TEST_TMP/stale-release"
  env HOME="$TEST_HOME" MOCK_READY_FILE="$stale_ready" MOCK_RELEASE_FILE="$stale_release" \
    MOCK_WAIT_ROLE=mort "$LEMURS" mort stale-locks >/dev/null 2>&1 &
  stale_pid=$!
  wait_for_file "$stale_ready" || return 1
  kill -KILL "$stale_pid" || return 1
  if wait "$stale_pid" 2>/dev/null; then
    fail "SIGKILLed Mort exited successfully"
    return 1
  fi
  : >"$stale_release"
  assert_equals "$(sed -n '1p' "$TEST_REPO/.lemurs/.lock/pid")" "$stale_pid" || return 1
  assert_equals "$(sed -n '1p' "$TEST_REPO/.lemurs/.locks/plans/stale-locks/pid")" "$stale_pid" || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort stale-locks >/dev/null 2>&1 || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/stale-locks/plan.md" "status: completed" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "Mort retained a reclaimed repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/stale-locks" ] || fail "Mort retained a reclaimed plan lock" || return 1

  write_active_plan loop-locked "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  loop_ready="$TEST_HOME/loop-ready"
  loop_release="$TEST_HOME/loop-release"
  loop_mort_pid=""
  loop_lock_cleanup() {
    : >"$loop_release"
    if [ -n "$loop_mort_pid" ]; then
      wait "$loop_mort_pid" 2>/dev/null || true
    fi
  }
  trap loop_lock_cleanup EXIT
  env HOME="$TEST_HOME" MOCK_READY_FILE="$loop_ready" MOCK_RELEASE_FILE="$loop_release" MOCK_WAIT_TASK=T002 \
    "$LEMURS" mort loop-locked >/dev/null 2>&1 &
  loop_mort_pid=$!
  wait_for_file "$loop_ready" || return 1
  assert_dir "$TEST_REPO/.lemurs/.lock" || return 1
  if HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null 2>&1; then
    fail "Mort released the repository lock between task sessions"
    return 1
  fi
  : >"$loop_release"
  wait "$loop_mort_pid" || return 1
  loop_mort_pid=""
  trap - EXIT
  assert_contains "$TEST_REPO/.lemurs/plans/loop-locked/plan.md" "status: completed" || return 1
  [ ! -d "$TEST_REPO/.lemurs/.lock" ] || fail "Mort retained the repository lock after completion" || return 1
  leftover_streams=$(find "$TEST_REPO/.lemurs" -maxdepth 1 -type f -name '.mort-output.*' | wc -l | tr -d ' ')
  assert_equals "$leftover_streams" 0
}

test_retrospective_selection_options_and_prompt() {
  new_repo "retrospective-selection"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new draft-plan >/dev/null || return 1
  activate_plan active-plan || return 1
  complete_plan completed-old || return 1
  complete_plan completed-latest || return 1
  # A narrow task correction left another occurrence for a later review.
  local reviews="$TEST_REPO/.lemurs/plans/completed-latest/reviews"
  printf '%s\n' '# Julien task review' 'Use descriptive labels in tracked.txt.' >"$reviews/01-early.md"
  printf '%s\n' '# Lemurs task review' 'Julien: Use descriptive labels in tracked.txt.' >"$reviews/02-combined.md"
  printf '%s\n' '# Clover task review' 'new.txt also needs descriptive labels.' >"$reviews/03-later.md"
  printf '%s\n' '# Clover final review' 'The same label remains in report.txt.' >"$reviews/04-goal.md"
  # Older reports omit optional compaction metadata and remain valid evidence.
  for old_report in "$TEST_REPO/.lemurs/plans/completed-latest/"{runs,reviews}/*.md; do
    sed '/^- Context compactions observed:/d; /^- Compaction telemetry /d' "$old_report" >"$old_report.tmp" || return 1
    mv -f "$old_report.tmp" "$old_report" || return 1
  done
  sed 's/^updated: .*/updated: 2099-12-31T23:59:59Z/' "$TEST_REPO/.lemurs/plans/completed-latest/plan.md" >"$TEST_REPO/.lemurs/plans/completed-latest/plan.md.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/plans/completed-latest/plan.md.tmp" "$TEST_REPO/.lemurs/plans/completed-latest/plan.md"

  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent claude >/dev/null || return 1
  : >"$MOCK_LOG"
  HOME="$TEST_HOME" "$LEMURS" config set maurice-model retrospective/model >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-reasoning-effort high >/dev/null || return 1
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice --latest --retro >/dev/null || return 1
  assert_file "$TEST_REPO/.lemurs/plans/completed-latest/retrospective.md" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/completed-old/retrospective.md" ] || fail "retrospective --latest selected the wrong completed plan" || return 1
  assert_contains "$MOCK_LOG" "PROVIDER=claude" || return 1
  assert_contains "$MOCK_LOG" "ARGS=--permission-mode auto --model retrospective/model --effort high --append-system-prompt-file" || return 1
  assert_contains "$MOCK_LOG" 'Context compactions observed' || return 1
  assert_contains "$MOCK_LOG" 'Missing fields in older reports mean unknown, not zero' || return 1
  assert_contains "$MOCK_LOG" 'Compaction alone does not establish wasted work or poor planning' || return 1
  assert_contains "$MOCK_LOG" "Inspect evidence before asking the user questions" || return 1
  assert_contains "$MOCK_LOG" "Open the discussion with a provisional verdict" || return 1
  assert_contains "$MOCK_LOG" "Run only focused checks needed" || return 1
  assert_contains "$MOCK_LOG" "Never create, activate, or edit a follow-up plan" || return 1
  assert_contains "$MOCK_LOG" "ask the user explicitly to approve" || return 1
  assert_contains "$MOCK_LOG" "keep it exact and standalone even when the user also asks you to apply the candidate" || return 1

  for review in 01-early 02-combined 03-later 04-goal; do
    assert_contains "$MOCK_LOG" "archive link: \`../reviews/$review.md\`" || return 1
  done
  assert_contains "$MOCK_LOG" 'Before choosing the repository guidance candidate' || return 1
  assert_contains "$MOCK_LOG" 'individual Julien and Clover findings' || return 1
  assert_contains "$MOCK_LOG" 'Count combined summaries only through their underlying reviews' || return 1

  reviews="$TEST_REPO/.lemurs/plans/completed-old/reviews"
  printf '%s\n' '# Clover task review' 'Correct one misspelled label.' >"$reviews/isolated.md"
  : >"$MOCK_LOG"
  archive_plan_retrospective completed-old || return 1
  assert_contains "$MOCK_LOG" 'archive link: `../reviews/isolated.md`' || return 1
  assert_not_contains "$MOCK_LOG" 'reviews/03-later.md' || return 1
  assert_contains "$ARCHIVED_RETROSPECTIVE" 'Repository guidance candidate: none' || return 1

  if HOME="$TEST_HOME" "$LEMURS" maurice active-plan --retro >/dev/null 2>&1; then
    fail "retrospective accepted an active plan"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" maurice draft-plan --retro >/dev/null 2>&1; then
    fail "retrospective accepted a draft plan"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" maurice --new invalid-retro --retro >/dev/null 2>&1; then
    fail "retrospective accepted --new"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" maurice completed-old --retro --task-complexity low >/dev/null 2>&1; then
    fail "retrospective accepted --task-complexity"
    return 1
  fi

  if command -v script >/dev/null 2>&1; then
    rm -f "$TEST_REPO/.lemurs/plans/completed-old/retrospective.md"
    case "$(uname -s)" in
      Darwin)
        (sleep 0.2; printf 'completed-old\n'; sleep 0.2) | script -q /dev/null env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice --retro >/dev/null || return 1
        ;;
      *)
        (sleep 0.2; printf 'completed-old\n'; sleep 0.2) | script -q -c "env HOME=$TEST_HOME MOCK_RETROSPECTIVE_ACTION=save $LEMURS maurice --retro" /dev/null >/dev/null || return 1
        ;;
    esac
    assert_file "$TEST_REPO/.lemurs/plans/completed-old/retrospective.md" || return 1
  fi
}

test_retrospective_repository_friction_inventory_and_guidance() {
  new_repo "retrospective-friction-inventory"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  write_active_plan friction-selected || return 1
  if env HOME="$TEST_HOME" MOCK_MALFORMED=1 \
    "$LEMURS" mort friction-selected --max-retries 0 >/dev/null 2>&1; then
    fail "malformed provider result unexpectedly completed the friction fixture"
    return 1
  fi
  reusable_learning='Run the control-plane suite from the repository root with bash tests/run.sh.'
  env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=reported MOCK_LEARNINGS="$reusable_learning" \
    "$LEMURS" mort friction-selected >/dev/null || return 1
  python3 "$PROJECT_DIR/tests/retained_execution.py" friction-selected >/dev/null || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done \
    "$LEMURS" mort friction-selected >/dev/null || return 1

  write_active_plan friction-other || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=reported MOCK_LEARNINGS="$reusable_learning" \
    "$LEMURS" mort friction-other >/dev/null || return 1
  write_list_plan friction-unsupported active missing 2026-07-17T09:00:00Z
  mkdir -p "$TEST_REPO/.lemurs/plans/friction-unsupported/runs"
  printf '# Mort run T001\n\n## Outcome\n\ndone\n' \
    >"$TEST_REPO/.lemurs/plans/friction-unsupported/runs/old-report.md"

  cp "$TEST_REPO/.lemurs/instructions.md" "$TEST_HOME/friction-private-before" || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=2 \
    MOCK_RETROSPECTIVE_GUIDANCE='- Run `bash tests/run.sh` from the repository root after control-plane changes.' \
    "$LEMURS" maurice friction-selected --retro >/dev/null || return 1

  assert_contains "$MOCK_LOG" "--- Repository-wide execution friction inventory ---" || return 1
  assert_contains "$MOCK_LOG" "This inventory spans retained Mort reports from every live plan execution and archived restarted execution." || return 1
  assert_contains "$MOCK_LOG" "- Unsupported plans omitted: 1." || return 1
  assert_contains "$MOCK_LOG" "- Total reports: 4" || return 1
  assert_contains "$MOCK_LOG" "- done: 3" || return 1
  assert_contains "$MOCK_LOG" "- retry: 1" || return 1
  assert_contains "$MOCK_LOG" 'Plan `friction-selected`, execution `archived-1`, task `T001`: 2 reports' || return 1
  assert_contains "$MOCK_LOG" "### Provider-success retries with a missing result contract" || return 1
  assert_contains "$MOCK_LOG" "- Count: 1" || return 1
  assert_contains "$MOCK_LOG" ".lemurs/plans/friction-selected/executions/1/runs/" || return 1
  assert_contains "$MOCK_LOG" "$reusable_learning (count: 2)" || return 1
  assert_contains "$MOCK_LOG" ".lemurs/plans/friction-other/runs/" || return 1
  assert_contains "$MOCK_LOG" "selected plan's current live execution is the sole verdict boundary" || return 1
  assert_contains "$MOCK_LOG" "repeated evidence or one materially costly incident" || return 1

  friction_archive=$(find "$TEST_REPO/.lemurs/plans/friction-selected/retrospectives" -type f -name '*.md' | sed -n '1p')
  assert_contains "$friction_archive" "verdict: achieved" || return 1
  assert_contains "$friction_archive" "Repository guidance candidate:" || return 1
  assert_contains "$friction_archive" '```markdown' || return 1
  assert_contains "$friction_archive" 'Run `bash tests/run.sh` from the repository root' || return 1
  cmp -s "$TEST_HOME/friction-private-before" "$TEST_REPO/.lemurs/instructions.md" ||
    fail "retrospective guidance candidate modified the private instructions file" || return 1

  complete_plan friction-invalid-report || return 1
  invalid_report=$(find "$TEST_REPO/.lemurs/plans/friction-invalid-report/runs" -type f -name '*.md' | sed -n '1p')
  awk '
    $0 == "## Repository Learnings" { skip = 1; next }
    skip && /^## / { skip = 0 }
    !skip { print }
  ' "$invalid_report" >"$invalid_report.tmp" || return 1
  mv -f "$invalid_report.tmp" "$invalid_report" || return 1
  invalid_before=$(lemurs_state_snapshot)
  : >"$MOCK_LOG"
  if invalid_output=$(env HOME="$TEST_HOME" "$LEMURS" maurice friction-invalid-report --retro 2>&1); then
    fail "retrospective consumed an unsupported report inside a current plan"
    return 1
  fi
  assert_output_contains "$invalid_output" "unsupported Mort report contract" || return 1
  assert_equals "$(lemurs_state_snapshot)" "$invalid_before" || return 1
  [ ! -s "$MOCK_LOG" ] || fail "invalid current report launched the retrospective provider" || return 1
}

test_mort_report_current_contract_rejections() {
  new_repo report-contract
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  complete_plan report-contract || return 1
  report_file=$(find "$TEST_REPO/.lemurs/plans/report-contract/runs" -type f -name '*.md' | head -1)
  cp "$report_file" "$TEST_HOME/pristine-report" || return 1
  for report_defect in plan task outcome telemetry learnings; do
    cp "$TEST_HOME/pristine-report" "$report_file.tmp" && mv -f "$report_file.tmp" "$report_file" || return 1
    case "$report_defect" in
      plan) sed '/^- Plan: /d' "$report_file" >"$report_file.tmp" ;;
      task) sed '/^- Task: /d' "$report_file" >"$report_file.tmp" ;;
      outcome)
        awk '
          $0 == "## Outcome" { print; remove = 1; next }
          remove && $0 !~ /^[[:space:]]*$/ { remove = 0; next }
          { print }
        ' "$report_file" >"$report_file.tmp"
        ;;
      telemetry) sed '/^- Provider status: /d' "$report_file" >"$report_file.tmp" ;;
      learnings)
        awk '
          $0 == "## Repository Learnings" { skip = 1; next }
          skip && /^## / { skip = 0 }
          !skip { print }
        ' "$report_file" >"$report_file.tmp"
        ;;
    esac || return 1
    mv -f "$report_file.tmp" "$report_file" || return 1
    report_before=$(lemurs_state_snapshot)
    : >"$MOCK_LOG"
    if report_output=$(env HOME="$TEST_HOME" "$LEMURS" maurice report-contract --retro 2>&1); then
      fail "retrospective consumed a Mort report missing $report_defect"
      return 1
    fi
    assert_output_contains "$report_output" "unsupported Mort report contract" || return 1
    assert_equals "$(lemurs_state_snapshot)" "$report_before" || return 1
    [ ! -s "$MOCK_LOG" ] || fail "report missing $report_defect launched a provider" || return 1
  done
}

test_retrospective_drafts_verdicts_and_archives() {
  new_repo "retrospective-lifecycle"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  complete_plan audited-plan || return 1
  plan_file="$TEST_REPO/.lemurs/plans/audited-plan/plan.md"
  plan_before="$TEST_REPO/plan-before"
  cp "$plan_file" "$plan_before" || return 1

  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice audited-plan --retro >/dev/null || return 1
  draft="$TEST_REPO/.lemurs/plans/audited-plan/retrospective.md"
  assert_file "$draft" || return 1
  assert_contains "$draft" "status: draft" || return 1
  created_before=$(sed -n 's/^created: //p' "$draft")

  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=partially-achieved MOCK_RETROSPECTIVE_CONFIDENCE=medium \
    MOCK_RETROSPECTIVE_ACHIEVED=1 MOCK_RETROSPECTIVE_PARTIAL=1 MOCK_RETROSPECTIVE_MISSED=0 MOCK_RETROSPECTIVE_UNCLEAR=0 \
    MOCK_RETROSPECTIVE_EXCEPTIONS='One acceptance criterion remains partial; see [completion](../history/completion.md).' \
    MOCK_RETROSPECTIVE_NEXT_STEP='Create a separate plan to close the remaining verification gap.' \
    "$LEMURS" maurice audited-plan --retro >/dev/null || return 1
  [ ! -e "$draft" ] || fail "approved retrospective draft was not archived" || return 1
  first_archive=$(find "$TEST_REPO/.lemurs/plans/audited-plan/retrospectives" -type f -name '*.md' | sed -n '1p')
  assert_file "$first_archive" || return 1
  assert_contains "$first_archive" "verdict: partially-achieved" || return 1
  assert_contains "$first_archive" "1 achieved, 1 partial, 0 missed, 0 unclear." || return 1
  assert_contains "$first_archive" "../history/completion.md" || return 1
  assert_equals "$(sed -n 's/^created: //p' "$first_archive")" "$created_before" || return 1
  cmp -s "$plan_before" "$plan_file" || fail "retrospective changed the completed plan" || return 1

  for verdict_case in achieved not-achieved inconclusive; do
    case "$verdict_case" in
      achieved) confidence_case=high; achieved_case=2; partial_case=0; missed_case=0; unclear_case=0; acceptance_prefix_case='- Acceptance: ' ;;
      not-achieved) confidence_case=high; achieved_case=0; partial_case=0; missed_case=2; unclear_case=0; acceptance_prefix_case= ;;
      inconclusive) confidence_case=low; achieved_case=0; partial_case=0; missed_case=0; unclear_case=2; acceptance_prefix_case= ;;
    esac
    env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
      MOCK_RETROSPECTIVE_VERDICT="$verdict_case" MOCK_RETROSPECTIVE_CONFIDENCE="$confidence_case" \
      MOCK_RETROSPECTIVE_ACHIEVED="$achieved_case" MOCK_RETROSPECTIVE_PARTIAL="$partial_case" \
      MOCK_RETROSPECTIVE_MISSED="$missed_case" MOCK_RETROSPECTIVE_UNCLEAR="$unclear_case" \
      MOCK_RETROSPECTIVE_ACCEPTANCE_PREFIX="$acceptance_prefix_case" \
      "$LEMURS" maurice audited-plan --retro >/dev/null || return 1
  done
  archive_count=$(find "$TEST_REPO/.lemurs/plans/audited-plan/retrospectives" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$archive_count" 4 || return 1
  unique_archive_count=$(find "$TEST_REPO/.lemurs/plans/audited-plan/retrospectives" -type f -name '*.md' -exec basename {} \; | sort -u | wc -l | tr -d ' ')
  assert_equals "$unique_archive_count" 4 || return 1
  writable_archive_count=$(find "$TEST_REPO/.lemurs/plans/audited-plan/retrospectives" -type f -perm -200 | wc -l | tr -d ' ')
  assert_equals "$writable_archive_count" 0 || return 1

  local output action
  for action in omit-goal save; do
    if output=$(env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION="$action" "$LEMURS" maurice audited-plan --retro 2>&1); then
      fail "invalid retrospective accepted after $action"
      return 1
    fi
    assert_output_contains "$output" "Starting the retrospective with Maurice" || return 1
    assert_output_contains "$output" "missing - Goal result: under ## At a glance" || return 1
    assert_contains "$draft" "- Assessment in progress." || return 1
  done
  assert_contains "$draft" "status: draft" || return 1
  output=$(env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=repair-goal "$LEMURS" maurice audited-plan --retro 2>&1) || return 1
  assert_output_contains "$output" "Retrospective archived:" || return 1
  [ ! -e "$draft" ] || return 1

  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=malformed "$LEMURS" maurice audited-plan --retro >/dev/null 2>&1 && {
    fail "malformed retrospective was accepted"
    return 1
  }
  if output=$(env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete "$LEMURS" maurice audited-plan --retro 2>&1); then
    fail "invalid metadata allowed a new meeting"
    return 1
  fi
  assert_output_contains "$output" "retrospective verdict is invalid" || return 1
  [[ "$output" != *"Starting the retrospective with Maurice"* ]] || return 1
  assert_file "$draft" || return 1
}

test_retrospective_immutability_changes_and_locks() {
  new_repo "retrospective-safety"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  printf '%s\n' baseline >tracked.txt
  git config user.name "Lemurs Test" || return 1
  git config user.email "lemurs-test@example.invalid" || return 1
  git add .gitignore tracked.txt || return 1
  git commit -qm "Initialize retrospective safety fixture" || return 1
  complete_plan locked-retro || return 1
  activate_plan competing-active || return 1
  plan_file="$TEST_REPO/.lemurs/plans/locked-retro/plan.md"
  plan_before="$TEST_REPO/locked-plan-before"
  cp "$plan_file" "$plan_before" || return 1

  if env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save MOCK_RETROSPECTIVE_MUTATE_PLAN=1 \
    "$LEMURS" maurice locked-retro --retro >/dev/null 2>&1; then
    fail "retrospective plan mutation was accepted"
    return 1
  fi
  cmp -s "$plan_before" "$plan_file" || fail "mutated completed plan was not restored" || return 1
  assert_file "$TEST_REPO/.lemurs/plans/locked-retro/retrospective.md" || return 1

  if env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save MOCK_RETROSPECTIVE_MUTATE_FILE="tracked.txt" \
    "$LEMURS" maurice locked-retro --retro >/dev/null 2>&1; then
    fail "unexpected tracked-worktree mutation was accepted"
    return 1
  fi
  assert_equals "$(cat "$TEST_REPO/tracked.txt")" baseline || return 1

  followup_dir="$TEST_REPO/.lemurs/plans/unapproved-followup"
  local diagnostic_output diagnostic_dir
  if diagnostic_output=$(env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save MOCK_RETROSPECTIVE_FOLLOWUP_DIR="$followup_dir" \
    "$LEMURS" maurice locked-retro --retro 2>&1); then
    fail "unexpected follow-up plan creation was accepted"
    return 1
  fi
  assert_file "$followup_dir/plan.md" || return 1
  assert_output_contains "$diagnostic_output" 'Unexpected plan-data changes detected' || return 1
  assert_output_contains "$diagnostic_output" '.lemurs/plans/unapproved-followup/plan.md' || return 1
  diagnostic_dir=$(printf '%s\n' "$diagnostic_output" | sed -n 's/.*Before\/after integrity evidence retained: //p')
  assert_file "$diagnostic_dir/planning-audit.json" || return 1
  assert_contains "$diagnostic_dir/planning-audit.json" '"after"' || return 1
  assert_contains "$diagnostic_dir/planning-audit.json" '"baseline"' || return 1

  ready="$TEST_HOME/retrospective-ready"
  release="$TEST_HOME/retrospective-release"
  retrospective_pid=""
  retrospective_lock_cleanup() {
    : >"$release"
    [ -z "$retrospective_pid" ] || wait "$retrospective_pid" 2>/dev/null || true
  }
  trap retrospective_lock_cleanup EXIT
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save MOCK_READY_FILE="$ready" MOCK_RELEASE_FILE="$release" \
    MOCK_WAIT_ROLE=retrospective "$LEMURS" maurice locked-retro --retro >/dev/null 2>&1 &
  retrospective_pid=$!
  wait_for_file "$ready" || return 1
  assert_file "$TEST_REPO/.lemurs/.locks/plans/locked-retro/planning-audit.json" || return 1
  assert_dir "$TEST_REPO/.lemurs/.locks/plans/locked-retro" || return 1
  if HOME="$TEST_HOME" "$LEMURS" mort competing-active >/dev/null 2>&1; then
    fail "Mort ignored a retrospective repository lock"
    return 1
  fi
  : >"$release"
  wait "$retrospective_pid" || return 1
  retrospective_pid=""
  trap - EXIT
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "retrospective retained repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/locked-retro" ] || fail "retrospective retained plan lock" || return 1
  mkdir -p .lemurs/.locks/plans/stale-peer .lemurs/.lock
  printf '2147483647\n' >.lemurs/.locks/plans/stale-peer/pid
  printf '2147483647\n' >.lemurs/.lock/pid
  printf 'abandoned\n' >.lemurs/.locks/plans/stale-peer/planning-session.json
  printf 'abandoned\n' >.lemurs/.lock/planning-audit.json
  # Reclaim the execution lock first; the abandoned audit must not affect a new session.
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice locked-retro --retro >/dev/null 2>&1 && {
    fail "stale planning ownership received an exemption"; return 1;
  }
  # Meetings do not reclaim an unrelated stale execution lock; execution owns recovery.
  rm -f .lemurs/.lock/pid .lemurs/.lock/planning-audit.json
  rmdir .lemurs/.lock || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new stale-peer >/dev/null || return 1
  [ ! -d .lemurs/.locks/plans/stale-peer ] || fail "stale planning metadata retained" || return 1
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice locked-retro --retro >/dev/null || return 1
}

test_quiet_pr_preparation() (
  new_repo quiet-pr-preparation
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  for action in '' --fix --review --handoff; do
    if HOME="$TEST_HOME" "$LEMURS" pr --latest $action >"$TEST_HOME/stdout" 2>"$TEST_HOME/stderr"; then
      fail 'PR without a plan succeeded'; return 1
    fi
    assert_equals "$(head -n 1 "$TEST_HOME/stderr")" 'Preparing PR…' || return 1
    assert_equals "$(grep -c '^Preparing PR…$' "$TEST_HOME/stderr")" 1 || return 1
    assert_not_contains "$TEST_HOME/stderr" 'Preparing:' || return 1
    assert_not_contains "$TEST_HOME/stderr" 'Prepared:' || return 1
    [ ! -s "$TEST_HOME/stdout" ] || return 1
  done
)

test_draft_refresh_meeting() (
  local provider=$1
  new_repo "draft-refresh-$provider"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent "$provider" >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set julien-agent "$provider" >/dev/null || return 1
  printf 'original\n' >source-marker
  git add source-marker && git commit -qm original && git push -q origin master || return 1
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new refresh >"$TEST_HOME/first.log" 2>&1 || { cat "$TEST_HOME/first.log"; return 1; }
  local old=$(git rev-parse HEAD)
  printf 'latest\n' >source-marker
  git add source-marker && git commit -qm latest && git push -q origin master || return 1
  cp .git/index "$TEST_HOME/index-before"
  HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_DRAFT_REFRESH=latest MOCK_EXPECT_MEETING_SOURCE=latest \
    "$LEMURS" maurice refresh >"$TEST_HOME/refresh.log" 2>&1 || { cat "$TEST_HOME/refresh.log"; return 1; }
  for log in "$TEST_HOME/first.log" "$TEST_HOME/refresh.log"; do
    assert_equals "$(grep -c '^Preparing Maurice meeting…$' "$log")" 1 || return 1
    assert_not_contains "$log" 'Preparing:' || return 1
    assert_not_contains "$log" 'Prepared:' || return 1
    assert_not_contains "$log" 'Maurice preparation complete' || return 1
  done
  assert_contains "$MOCK_LOG" "REFRESH_CONTINUED=$provider" || return 1
  assert_contains .lemurs/plans/refresh/history/target.json "$old" || return 1
  cmp .git/index "$TEST_HOME/index-before" || return 1
  python3 -B - "$PROJECT_DIR/lib" "$TEST_REPO" <<'PYREFRESH' || return 1
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import delivery as d
root = Path(sys.argv[2]); plan = root / '.lemurs/plans/refresh'
state = d.load(root, plan / 'delivery.json')
assert state['start'] == d.git(root, 'rev-parse', 'HEAD')
assert d.refresh_records(root, plan)[-1]['status'] == 'complete'
assert 'status: active' in (plan / 'plan.md').read_text()
PYREFRESH
)

test_concurrent_meeting_sources() (
  local first="" second=""
  new_repo independent-meetings
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  complete_plan first-retro && complete_plan second-retro || return 1
  git switch master || return 1
  printf 'starting source\n' >source-marker
  git add source-marker && git commit -qm 'Source fixture' && git push -q origin master || return 1
  write_active_plan xp "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  mkdir "$TEST_HOME/peer"
  (cd "$TEST_HOME/peer" && git init -qb master && HOME="$TEST_HOME" "$LEMURS" init >/dev/null) || return 1
  HOME="$TEST_HOME" "$LEMURS" config connect "$TEST_HOME/peer" --as peer --self-as main >/dev/null || return 1
  python3 -B - "$PROJECT_DIR/lib" "$TEST_REPO" <<'PYSOURCE' || return 1
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import delivery as d
root = Path(sys.argv[2]); plan = root / '.lemurs/plans/xp'
d.start_delivery(root, plan)
d.work_checkpoint(root, plan, 'begin')
(root / 'source-marker').write_text('retained XP source\n')
d.work_checkpoint(root, plan, 'finish')
PYSOURCE
  git stash push -u && git switch -c unrelated || return 1
  printf 'unrelated staged source\n' >source-marker
  git add source-marker || return 1
  printf 'unrelated dirty source\n' >source-marker
  cp .git/index "$TEST_HOME/index-before"
  local release="$TEST_HOME/retro-release" second_release="$TEST_HOME/second-release"
  trap ': >"$release"; : >"$second_release"; [ -z "$first" ] || wait "$first" 2>/dev/null; [ -z "$second" ] || wait "$second" 2>/dev/null' EXIT
  HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save MOCK_WAIT_ROLE=retrospective \
    MOCK_READY_FILE="$TEST_HOME/first-ready" MOCK_RELEASE_FILE="$release" "$LEMURS" maurice first-retro --retro >"$TEST_HOME/first.log" 2>&1 &
  first=$!
  wait_for_file "$TEST_HOME/first-ready" || { cat "$TEST_HOME/first.log"; return 1; }
  HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save MOCK_WAIT_ROLE=retrospective \
    MOCK_READY_FILE="$TEST_HOME/second-ready" MOCK_RELEASE_FILE="$second_release" "$LEMURS" maurice second-retro --retro >"$TEST_HOME/second.log" 2>&1 &
  second=$!
  wait_for_file "$TEST_HOME/second-ready" || { cat "$TEST_HOME/second.log"; return 1; }
  if HOME="$TEST_HOME" "$LEMURS" mort xp >"$TEST_HOME/blocked.log" 2>&1; then fail 'Mort bypassed retrospective readers'; return 1; fi
  assert_contains "$TEST_HOME/blocked.log" 'retrospective readers are active' || return 1
  HOME="$TEST_HOME" MOCK_ACTION=approve_existing MOCK_EXPECT_MEETING_SOURCE='retained XP source' \
    "$LEMURS" maurice xp >"$TEST_HOME/revision.log" 2>&1 || { cat "$TEST_HOME/revision.log"; return 1; }
  assert_contains "$TEST_HOME/revision.log" 'Revision approved: xp' || return 1
  assert_equals "$(git branch --show-current)" unrelated || return 1
  cmp .git/index "$TEST_HOME/index-before" || return 1
  assert_equals "$(cat source-marker)" 'unrelated dirty source' || return 1
  assert_contains "$MOCK_LOG" 'SOURCE_VIEW=' || return 1
  : >"$release"
  wait "$first" || { cat "$TEST_HOME/first.log"; return 1; }; first=""
  if HOME="$TEST_HOME" "$LEMURS" mort xp >"$TEST_HOME/last-reader.log" 2>&1; then return 1; fi
  assert_contains "$TEST_HOME/last-reader.log" 'retrospective readers are active' || return 1
  : >"$second_release"
  wait "$second" || { cat "$TEST_HOME/second.log"; return 1; }; second=""
  [ ! -d .lemurs/.locks/plans/first-retro ] && [ ! -d .lemurs/.locks/plans/second-retro ] || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent claude >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set julien-agent claude >/dev/null || return 1
  HOME="$TEST_HOME" MOCK_ACTION=approve_existing MOCK_EXPECT_MEETING_SOURCE='retained XP source' \
    "$LEMURS" maurice xp >"$TEST_HOME/claude.log" 2>&1 || { cat "$TEST_HOME/claude.log"; return 1; }
  assert_contains "$TEST_HOME/claude.log" 'Revision approved: xp' || return 1
  cmp .git/index "$TEST_HOME/index-before" || return 1
  git stash push -u || return 1
  branch=$(python3 -c 'import json; print(json.load(open(".lemurs/plans/xp/delivery.json"))["branches"]["work"])') || return 1
  git switch "$branch" && git stash apply --index 'stash@{1}' || return 1
  HOME="$TEST_HOME" "$LEMURS" mort xp --one-task >"$TEST_HOME/resumed.log" 2>&1 || { cat "$TEST_HOME/resumed.log"; return 1; }
  assert_contains .lemurs/plans/xp/plan.md 'T001 [done]' || return 1
  trap - EXIT
)

test_python_bytecode_outside_source() (
  local provider=$1 location=$2 output
  new_repo "python-bytecode-$provider-$location"
  cd "$TEST_REPO" || return 1
  init_repo "$provider" || return 1
  printf 'VALUE = 1\n' >checked.py
  git add checked.py && git commit -qm 'Python fixture' && git push -q origin HEAD || return 1
  # Settings of the machine that runs the tests would hide bytecode in the source.
  unset PYTHONDONTWRITEBYTECODE PYTHONPYCACHEPREFIX
  export HOME="$TEST_HOME" TMPDIR="$TEST_HOME/tmp" MOCK_RUN_PYTHON="$LEMURS" MOCK_PYTHON_ROOT="$TEST_REPO"
  if [ "$location" = granted ]; then
    # Julien's audit covers a granted checkout too, and this one does not ignore its temporary directory.
    TMPDIR="$TEST_HOME/granted/tmp"
    git init -q "$TEST_HOME/granted" && "$LEMURS" config set writable-roots "$TEST_HOME/granted" >/dev/null || return 1
  fi
  mkdir "$TMPDIR"
  # An approved interactive meeting with Julien's prerequisite review, then a one-message meeting.
  output=$(MOCK_ACTION=activate "$LEMURS" maurice --new interactive 2>&1) || { fail "$output"; return 1; }
  assert_contains "$MOCK_LOG" 'PYTHON_RAN=0:' || return 1
  output=$(MOCK_ACTION=save "$LEMURS" maurice --new message --message 'Draft it' </dev/null 2>&1)
  assert_output_contains "$output" 'Maurice needs more input to continue.' || return 1
  assert_contains "$MOCK_LOG" 'PYTHON_RAN=1:' || return 1
  # Mort and Julien's task review in the checkout itself.
  output=$("$LEMURS" mort interactive --one-task 2>&1) || { fail "$output"; return 1; }
  assert_contains "$MOCK_LOG" "PYTHON_RAN=1:$(pwd -P)" || return 1
  ! grep '^PYTHON_RAN=' "$MOCK_LOG" | grep -v '/lemurs-python-cache\.[^/]*$' || { fail 'a provider started without the bytecode directory'; return 1; }
  assert_not_contains "$MOCK_LOG" PLANTED_BYTECODE_RAN || return 1
  [ ! -e __pycache__ ] || { fail 'bytecode was written to the checkout'; return 1; }
  for output in $(sed -n 's/^PYTHON_RAN=.*:\(.*\)$/\1/p' "$MOCK_LOG" | sort -u); do
    [ ! -e "$output" ] || { fail "bytecode cache was left behind: $output"; return 1; }
  done
)

test_retrospective_planning_overlap() (
  local timing=$1 ending=$2 retro_pid="" peer_pid="" result=0
  new_repo "retro-overlap-$timing-$ending"
  cd "$TEST_REPO" || return 1
  init_repo && complete_plan audited && complete_plan unrelated || return 1
  local rr="$TEST_HOME/retro-ready" rx="$TEST_HOME/retro-release"
  local pr="$TEST_HOME/peer-ready" px="$TEST_HOME/peer-release"
  trap ': >"$rx"; : >"$rx-interrupt"; : >"$px"; [ -z "$retro_pid" ] || wait "$retro_pid" 2>/dev/null; [ -z "$peer_pid" ] || wait "$peer_pid" 2>/dev/null' EXIT
  start_peer() {
    local -a args=(--new peer)
    [ "$ending" != followup ] || args=(unrelated --follow-up)
    local action=save code=0
    [ "$ending" != approve ] || action=activate
    [ "$ending" != fail ] || code=7
    env HOME="$TEST_HOME" MOCK_ACTION="$action" MOCK_EXIT="$code" MOCK_WAIT_ROLE=maurice \
      MOCK_READY_FILE="$pr" MOCK_RELEASE_FILE="$px" "$LEMURS" maurice "${args[@]}" >"$TEST_HOME/peer.log" 2>&1 &
    peer_pid=$!
    wait_for_file "$pr"
  }
  finish_peer() {
    [ "$ending" != signal ] || kill -TERM "$peer_pid" || return 1
    : >"$px"
    result=0
    wait "$peer_pid" || result=$?
    peer_pid=""
    case "$ending" in fail) assert_equals "$result" 7 ;; signal) assert_equals "$result" 130 ;; *) assert_equals "$result" 0 ;; esac || { cat "$TEST_HOME/peer.log"; return 1; }
  }
  if [ "$timing" = before ]; then start_peer || return 1; fi
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save MOCK_WAIT_ROLE=retrospective \
    MOCK_READY_FILE="$rr" MOCK_RELEASE_FILE="$rx" "$LEMURS" maurice audited --retro >"$TEST_HOME/retro.log" 2>&1 &
  retro_pid=$!
  wait_for_file "$rr" || return 1
  if [ "$timing" != before ]; then start_peer || return 1; fi
  if [ "$timing" != open ]; then
    finish_peer || return 1
    if [ "$ending" = save ]; then
      env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice peer >"$TEST_HOME/second.log" 2>&1 || { cat "$TEST_HOME/second.log"; return 1; }
    fi
  fi
  : >"$rx"
  wait "$retro_pid" || { cat "$TEST_HOME/retro.log"; return 1; }
  retro_pid=""
  if [ "$timing" = open ]; then
    env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save MOCK_WAIT_ROLE=retrospective \
      MOCK_READY_FILE="$rr-interrupt" MOCK_RELEASE_FILE="$rx-interrupt" "$LEMURS" maurice audited --retro >"$TEST_HOME/interrupted-retro.log" 2>&1 &
    retro_pid=$!
    wait_for_file "$rr-interrupt" || return 1
    kill -TERM "$retro_pid" || return 1
    : >"$rx-interrupt"
    result=0
    wait "$retro_pid" || result=$?
    retro_pid=""
    assert_equals "$result" 130 || return 1
    [ ! -d .lemurs/.lock ] || fail 'interrupted retrospective retained audit metadata' || return 1
    finish_peer || return 1
  fi
  [ ! -d .lemurs/.lock ] && [ ! -d .lemurs/.locks/plans/peer ] || return 1
  assert_contains .lemurs/plans/audited/retrospective.md 'status: draft' || return 1
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete "$LEMURS" maurice audited --retro >/dev/null || return 1
  trap - EXIT
)

test_maurice_followup_selection_and_prompt() {
  new_repo "maurice-followup-selection"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new follow-root >/dev/null || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort follow-root >/dev/null || return 1
  activate_plan active-parent || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new follow-root-followup-1 >/dev/null || return 1

  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent claude >/dev/null || return 1
  : >"$MOCK_LOG"
  HOME="$TEST_HOME" "$LEMURS" config set maurice-model follow/model >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-reasoning-effort high >/dev/null || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice follow-root --follow-up >/dev/null || return 1
  child_dir="$TEST_REPO/.lemurs/plans/follow-root-followup-2"
  assert_contains "$MOCK_LOG" 'validate-plan follow-root-followup-2' || return 1
  assert_contains "$child_dir/plan.md" 'status: draft' || return 1
  assert_not_contains "$child_dir/plan.md" 'task_complexity:' || return 1
  assert_contains "$child_dir/history/origin-candidate.md" 'root_plan: follow-root' || return 1
  assert_contains "$child_dir/history/origin-candidate.md" 'parent_plan: follow-root' || return 1
  assert_contains "$child_dir/history/origin-candidate.md" 'generation: 1' || return 1
  assert_contains "$child_dir/history/origin-candidate.md" 'source_retrospective: none' || return 1
  [ ! -e "$child_dir/history/origin.md" ] || fail "draft follow-up gained an authoritative origin" || return 1
  assert_contains "$MOCK_LOG" 'PROVIDER=claude' || return 1
  assert_contains "$MOCK_LOG" 'ARGS=--permission-mode auto --model follow/model --effort high --append-system-prompt-file' || return 1
  assert_contains "$MOCK_LOG" 'The lineage records structural ancestry only' || return 1
  assert_contains "$MOCK_LOG" "outside the immediate parent's criteria or the root's original scope" || return 1
  assert_contains "$MOCK_LOG" 'do not require a retrospective verdict' || return 1

  if HOME="$TEST_HOME" "$LEMURS" maurice active-parent --follow-up >/dev/null 2>&1; then
    fail "Maurice follow-up accepted an active parent"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" maurice --new invalid-child --follow-up >/dev/null 2>&1; then
    fail "Maurice follow-up accepted --new"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" maurice follow-root --follow-up --retro >/dev/null 2>&1; then
    fail "Maurice follow-up accepted --retro"
    return 1
  fi

  complete_plan latest-parent || return 1
  sed 's/^updated: .*/updated: 2099-12-31T23:59:59Z/' "$TEST_REPO/.lemurs/plans/latest-parent/plan.md" \
    >"$TEST_REPO/.lemurs/plans/latest-parent/plan.md.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/plans/latest-parent/plan.md.tmp" "$TEST_REPO/.lemurs/plans/latest-parent/plan.md"
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --latest --follow-up >/dev/null || return 1
  assert_not_contains "$TEST_REPO/.lemurs/plans/latest-parent-followup-1/plan.md" 'task_complexity:' || return 1

  HOME="$TEST_HOME" MOCK_ACTION=save TERMINAL_PLAN=follow-root \
    maurice_terminal no "$LEMURS" maurice --follow-up >/dev/null || return 1
  assert_dir "$TEST_REPO/.lemurs/plans/follow-root-followup-3" || return 1

}

test_maurice_followup_lineage_activation_and_resumption() {
  new_repo "maurice-followup-lineage"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  complete_plan lineage-root || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice lineage-root --follow-up >/dev/null || return 1
  first_child="$TEST_REPO/.lemurs/plans/lineage-root-followup-1"
  assert_contains "$first_child/plan.md" 'status: active' || return 1
  assert_file "$first_child/history/origin.md" || return 1
  [ ! -e "$first_child/history/origin-candidate.md" ] || fail "activated follow-up retained its origin candidate" || return 1
  assert_contains "$first_child/history/origin.md" 'source_retrospective: none' || return 1
  first_origin_mode=$(find "$first_child/history/origin.md" -type f -perm -200 | wc -l | tr -d ' ')
  assert_equals "$first_origin_mode" 0 || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort lineage-root-followup-1 >/dev/null || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice lineage-root-followup-1 --follow-up >/dev/null || return 1
  causal_child="$TEST_REPO/.lemurs/plans/lineage-root-followup-2"
  assert_contains "$causal_child/history/origin-candidate.md" 'root_plan: lineage-root' || return 1
  assert_contains "$causal_child/history/origin-candidate.md" 'parent_plan: lineage-root-followup-1' || return 1
  assert_contains "$causal_child/history/origin-candidate.md" 'generation: 2' || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice lineage-root --follow-up >/dev/null || return 1
  sibling_child="$TEST_REPO/.lemurs/plans/lineage-root-followup-3"
  assert_contains "$sibling_child/history/origin-candidate.md" 'parent_plan: lineage-root' || return 1
  assert_contains "$sibling_child/history/origin-candidate.md" 'generation: 1' || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice lineage-root-followup-2 >/dev/null || return 1
  assert_file "$causal_child/history/origin.md" || return 1
  [ ! -e "$causal_child/history/origin-candidate.md" ] || fail "resumed draft retained its promoted candidate" || return 1
  assert_contains "$MOCK_LOG" 'Immediate parent: lineage-root-followup-1' || return 1
  assert_contains "$MOCK_LOG" 'Generation: 2' || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new ordinary-plan >/dev/null || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/ordinary-plan/history/origin.md" ] || fail "ordinary plan gained an origin" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/ordinary-plan/history/origin-candidate.md" ] || fail "ordinary plan gained an origin candidate" || return 1

  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort lineage-root-followup-2 >/dev/null || return 1
  assert_contains "$causal_child/plan.md" 'status: completed' || return 1
}

test_maurice_followup_source_and_origin_protection() {
  new_repo "maurice-followup-evidence"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  complete_plan evidence-root || return 1
  archive_plan_retrospective evidence-root || return 1
  evidence_archive=${ARCHIVED_RETROSPECTIVE#"$TEST_REPO"/}
  complete_plan other-root || return 1
  archive_plan_retrospective other-root || return 1
  other_archive=${ARCHIVED_RETROSPECTIVE#"$TEST_REPO"/}

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_ORIGIN_CANDIDATE_ACTION=source \
    MOCK_FOLLOWUP_SOURCE="$evidence_archive" "$LEMURS" maurice evidence-root --follow-up >/dev/null || return 1
  valid_child="$TEST_REPO/.lemurs/plans/evidence-root-followup-1"
  assert_contains "$valid_child/history/origin.md" "source_retrospective: $evidence_archive" || return 1
  assert_contains "$MOCK_LOG" "--- Eligible source_retrospective values ---" || return 1
  assert_contains "$MOCK_LOG" "- \`$evidence_archive\`" || return 1

  cross_warning="$TEST_HOME/cross-source-warning"
  env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_ORIGIN_CANDIDATE_ACTION=source \
    MOCK_FOLLOWUP_SOURCE="$other_archive" "$LEMURS" maurice evidence-root --follow-up \
    > /dev/null 2>"$cross_warning" || return 1
  cross_child="$TEST_REPO/.lemurs/plans/evidence-root-followup-2"
  assert_contains "$cross_child/plan.md" 'status: active' || return 1
  assert_contains "$cross_child/history/origin.md" 'source_retrospective: none' || return 1
  [ ! -e "$cross_child/history/origin-candidate.md" ] || fail "restored cross-plan source was not promoted" || return 1
  assert_contains "$cross_warning" 'ignored an invalid follow-up source_retrospective edit' || return 1

  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice evidence-root --retro >/dev/null || return 1
  live_warning="$TEST_HOME/live-source-warning"
  env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_ORIGIN_CANDIDATE_ACTION=source \
    MOCK_FOLLOWUP_SOURCE='evidence-root/retrospective.md' \
    "$LEMURS" maurice evidence-root --follow-up > /dev/null 2>"$live_warning" || return 1
  draft_source_child="$TEST_REPO/.lemurs/plans/evidence-root-followup-3"
  assert_contains "$draft_source_child/plan.md" 'status: active' || return 1
  assert_contains "$draft_source_child/history/origin.md" 'source_retrospective: none' || return 1
  [ ! -e "$draft_source_child/history/origin-candidate.md" ] || fail "restored live retrospective source was not promoted" || return 1
  assert_contains "$live_warning" 'ignored an invalid follow-up source_retrospective edit' || return 1

  complete_plan no-archive-root || return 1
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice no-archive-root --retro >/dev/null || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice no-archive-root --follow-up >/dev/null || return 1
  assert_contains "$MOCK_LOG" 'No archived retrospective is eligible for this parent.' || return 1
  assert_contains "$MOCK_LOG" 'The live `.lemurs/plans/no-archive-root/retrospective.md` report is not an archived source and must not be selected.' || return 1

  if env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_ORIGIN_CANDIDATE_ACTION=mutate-root \
    "$LEMURS" maurice evidence-root --follow-up >/dev/null 2>&1; then
    fail "protected origin-candidate root was accepted"
    return 1
  fi
  protected_child="$TEST_REPO/.lemurs/plans/evidence-root-followup-4"
  assert_contains "$protected_child/history/origin-candidate.md" 'root_plan: evidence-root' || return 1
  assert_not_contains "$protected_child/history/origin-candidate.md" 'wrong-root' || return 1
  assert_contains "$protected_child/plan.md" 'status: draft' || return 1

  if env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_ORIGIN_CANDIDATE_ACTION=mutate-body \
    "$LEMURS" maurice evidence-root --follow-up >/dev/null 2>&1; then
    fail "origin-candidate body mutation was accepted"
    return 1
  fi
  body_child="$TEST_REPO/.lemurs/plans/evidence-root-followup-5"
  assert_not_contains "$body_child/history/origin-candidate.md" 'unauthorized candidate body change' || return 1
  assert_contains "$body_child/plan.md" 'status: draft' || return 1

  origin_before="$TEST_HOME/origin-before"
  cp "$valid_child/history/origin.md" "$origin_before" || return 1
  if env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_MUTATE_IMMUTABLE_ORIGIN=1 \
    "$LEMURS" maurice evidence-root-followup-1 >/dev/null 2>&1; then
    fail "immutable origin mutation was accepted"
    return 1
  fi
  cmp -s "$origin_before" "$valid_child/history/origin.md" || fail "immutable origin was not restored" || return 1
  assert_contains "$valid_child/revision.md" 'status: draft' || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_ORIGIN_CANDIDATE_ACTION=source \
    MOCK_FOLLOWUP_SOURCE="$evidence_archive" "$LEMURS" maurice evidence-root --follow-up \
    >/dev/null || return 1
  retrospective_child="$TEST_REPO/.lemurs/plans/evidence-root-followup-6"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort evidence-root-followup-6 \
    >/dev/null || return 1
  cp "$TEST_REPO/$evidence_archive" "$TEST_HOME/evidence-source-before" || return 1
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=2 "$LEMURS" maurice evidence-root-followup-6 --retro \
    >/dev/null || return 1
  child_archive=$(find "$retrospective_child/retrospectives" -type f -name '*.md' | sed -n '1p')
  assert_file "$child_archive" || return 1
  assert_contains "$child_archive" 'plan: evidence-root-followup-6' || return 1
  cmp -s "$TEST_HOME/evidence-source-before" "$TEST_REPO/$evidence_archive" ||
    fail "follow-up retrospective changed or removed its parent source" || return 1
  plans_output=$(HOME="$TEST_HOME" "$LEMURS" list-plans) || return 1
  assert_output_contains "$plans_output" 'evidence-root-followup-6 [completed]' || return 1
  assert_output_not_contains "$plans_output" 'evidence-root-followup-6 [unsupported]' || return 1
}

test_followup_lineage_requires_current_retrospective_contract() {
  new_repo "followup-lineage-current-retrospective"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  complete_plan legacy-root || return 1
  archive_plan_retrospective legacy-root || return 1
  legacy_source=$ARCHIVED_RETROSPECTIVE
  legacy_source_value=${legacy_source#"$TEST_REPO"/}

  env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_ORIGIN_CANDIDATE_ACTION=source \
    MOCK_FOLLOWUP_SOURCE="$legacy_source_value" \
    "$LEMURS" maurice legacy-root --follow-up >/dev/null || return 1
  authoritative_child="$TEST_REPO/.lemurs/plans/legacy-root-followup-1"
  assert_contains "$authoritative_child/history/origin.md" \
    "source_retrospective: $legacy_source_value" || return 1

  cp "$legacy_source" "$TEST_HOME/legacy-source-backup" || return 1
  sed '/^Repository guidance candidate: none$/d' "$legacy_source" >"$legacy_source.tmp" || return 1
  mv -f "$legacy_source.tmp" "$legacy_source" || return 1
  chmod 444 "$legacy_source" 2>/dev/null || true
  assert_not_contains "$legacy_source" "Repository guidance candidate:" || return 1
  assert_unsupported_without_mutation_or_provider legacy-root-followup-1 \
    mort legacy-root-followup-1 || return 1
  chmod 644 "$legacy_source" 2>/dev/null || true
  cp "$TEST_HOME/legacy-source-backup" "$legacy_source" || return 1
  chmod 444 "$legacy_source" 2>/dev/null || true

  mv "$legacy_source" "$legacy_source.missing" || return 1
  if HOME="$TEST_HOME" "$LEMURS" maurice legacy-root-followup-1 --follow-up >/dev/null 2>&1; then
    fail "promoted lineage accepted a missing retrospective archive"
    return 1
  fi
  mv "$legacy_source.missing" "$legacy_source" || return 1

  mkdir -p "$TEST_REPO/.lemurs/plans/legacy-root/executions/1/retrospectives" || return 1
  cp "$legacy_source" \
    "$TEST_REPO/.lemurs/plans/legacy-root/executions/1/retrospectives/$(basename -- "$legacy_source")" ||
    return 1
  if HOME="$TEST_HOME" "$LEMURS" maurice legacy-root-followup-1 --follow-up >/dev/null 2>&1; then
    fail "promoted lineage accepted an ambiguous retrospective archive"
    return 1
  fi
  rm -f "$TEST_REPO/.lemurs/plans/legacy-root/executions/1/retrospectives/$(basename -- "$legacy_source")"
  rmdir "$TEST_REPO/.lemurs/plans/legacy-root/executions/1/retrospectives" || return 1
  rmdir "$TEST_REPO/.lemurs/plans/legacy-root/executions/1" || return 1
  rmdir "$TEST_REPO/.lemurs/plans/legacy-root/executions" || return 1

  sed 's/^plan: legacy-root$/plan: another-parent/' "$TEST_HOME/legacy-source-backup" \
    >"$legacy_source.tmp" || return 1
  mv -f "$legacy_source.tmp" "$legacy_source" || return 1
  if HOME="$TEST_HOME" "$LEMURS" maurice legacy-root-followup-1 --follow-up >/dev/null 2>&1; then
    fail "promoted lineage accepted a cross-parent retrospective archive"
    return 1
  fi
  chmod 644 "$legacy_source" 2>/dev/null || true
  cp "$TEST_HOME/legacy-source-backup" "$legacy_source" || return 1

  sed 's/^status: completed$/status: draft/' "$TEST_HOME/legacy-source-backup" \
    >"$legacy_source.tmp" || return 1
  mv -f "$legacy_source.tmp" "$legacy_source" || return 1
  if HOME="$TEST_HOME" "$LEMURS" maurice legacy-root-followup-1 --follow-up >/dev/null 2>&1; then
    fail "promoted lineage accepted a non-completed retrospective archive"
    return 1
  fi
  chmod 644 "$legacy_source" 2>/dev/null || true
  cp "$TEST_HOME/legacy-source-backup" "$legacy_source" || return 1

  awk '
    /^plan: legacy-root$/ {
      print
      print
      next
    }
    { print }
  ' "$TEST_HOME/legacy-source-backup" >"$legacy_source.tmp" || return 1
  mv -f "$legacy_source.tmp" "$legacy_source" || return 1
  if HOME="$TEST_HOME" "$LEMURS" maurice legacy-root-followup-1 --follow-up >/dev/null 2>&1; then
    fail "promoted lineage accepted structurally corrupted retrospective evidence"
    return 1
  fi
  chmod 644 "$legacy_source" 2>/dev/null || true
  cp "$TEST_HOME/legacy-source-backup" "$legacy_source" || return 1
  chmod 444 "$legacy_source" 2>/dev/null || true

  mv "$legacy_source" "$legacy_source.real" || return 1
  ln -s "$(basename -- "$legacy_source.real")" "$legacy_source" || return 1
  if HOME="$TEST_HOME" "$LEMURS" maurice legacy-root-followup-1 --follow-up >/dev/null 2>&1; then
    fail "promoted lineage accepted a symlink retrospective archive"
    return 1
  fi
  rm -f "$legacy_source"
  mv "$legacy_source.real" "$legacy_source" || return 1
}

test_followup_lineage_rejects_malformed_and_missing_ancestors() {
  new_repo "followup-lineage-validation"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  complete_plan validation-root || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice validation-root --follow-up >/dev/null || return 1
  child_dir="$TEST_REPO/.lemurs/plans/validation-root-followup-1"
  origin_file="$child_dir/history/origin.md"
  origin_backup="$TEST_HOME/valid-origin"
  cp "$origin_file" "$origin_backup" || return 1

  sed 's/^generation: .*/generation: 2/' "$origin_backup" >"$origin_file.tmp" || return 1
  mv -f "$origin_file.tmp" "$origin_file" || return 1
  if HOME="$TEST_HOME" "$LEMURS" maurice validation-root-followup-1 >/dev/null 2>&1; then
    fail "Maurice accepted inconsistent follow-up generation"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" mort validation-root-followup-1 >/dev/null 2>&1; then
    fail "Mort accepted inconsistent follow-up generation"
    return 1
  fi

  sed -e 's/^root_plan: .*/root_plan: missing-root/' \
    -e 's/^parent_plan: .*/parent_plan: missing-root/' "$origin_backup" >"$origin_file.tmp" || return 1
  mv -f "$origin_file.tmp" "$origin_file" || return 1
  if HOME="$TEST_HOME" "$LEMURS" maurice validation-root-followup-1 >/dev/null 2>&1; then
    fail "Maurice accepted a missing follow-up root"
    return 1
  fi

  cp "$origin_backup" "$origin_file" || return 1
  chmod 444 "$origin_file" 2>/dev/null || true
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort validation-root-followup-1 >/dev/null || return 1
  assert_contains "$child_dir/plan.md" 'status: completed' || return 1
}

test_maurice_followup_family_locks_and_cleanup() {
  new_repo "maurice-followup-locks"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  complete_plan lock-root || return 1
  complete_plan other-family || return 1
  ready="$TEST_HOME/followup-ready"
  release="$TEST_HOME/followup-release"
  followup_pid=""
  followup_lock_cleanup() {
    : >"$release"
    [ -z "$followup_pid" ] || wait "$followup_pid" 2>/dev/null || true
  }
  trap followup_lock_cleanup EXIT

  env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_READY_FILE="$ready" MOCK_RELEASE_FILE="$release" \
    MOCK_WAIT_ROLE=maurice "$LEMURS" maurice lock-root --follow-up >/dev/null 2>&1 &
  followup_pid=$!
  wait_for_file "$ready" || return 1
  assert_dir "$TEST_REPO/.lemurs/.locks/plans/lock-root" || return 1
  assert_dir "$TEST_REPO/.lemurs/.locks/plans/lock-root-followup-1" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "interactive follow-up claimed the repository execution lock" || return 1
  if HOME="$TEST_HOME" "$LEMURS" maurice lock-root --follow-up >/dev/null 2>&1; then
    fail "same-family follow-up ignored the root plan lock"
    return 1
  fi
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice other-family --follow-up >/dev/null || return 1

  : >"$release"
  wait "$followup_pid" || return 1
  followup_pid=""
  trap - EXIT
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/lock-root" ] || fail "follow-up retained the root lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/lock-root-followup-1" ] || fail "follow-up retained the child lock" || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice lock-root-followup-1 >/dev/null || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort lock-root-followup-1 >/dev/null || return 1
  ready="$TEST_HOME/descendant-ready"
  release="$TEST_HOME/descendant-release"
  trap followup_lock_cleanup EXIT
  env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_READY_FILE="$ready" MOCK_RELEASE_FILE="$release" \
    MOCK_WAIT_ROLE=maurice "$LEMURS" maurice lock-root-followup-1 --follow-up >/dev/null 2>&1 &
  followup_pid=$!
  wait_for_file "$ready" || return 1
  assert_dir "$TEST_REPO/.lemurs/.locks/plans/lock-root" || return 1
  assert_dir "$TEST_REPO/.lemurs/.locks/plans/lock-root-followup-1" || return 1
  assert_dir "$TEST_REPO/.lemurs/.locks/plans/lock-root-followup-2" || return 1
  : >"$release"
  wait "$followup_pid" || return 1
  followup_pid=""
  trap - EXIT
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/lock-root" ] || fail "descendant meeting retained the root lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/lock-root-followup-1" ] || fail "descendant meeting retained the parent lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/lock-root-followup-2" ] || fail "descendant meeting retained the child lock" || return 1
}

test_connected_revision_and_completion_history() {
  new_repo "connected-history"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan interactive-history 2 || return 1
  activation="$TEST_REPO/.lemurs/plans/interactive-history/history/activation.md"
  assert_file "$activation" || return 1
  assert_contains "$activation" "### T001 [pending]" || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort interactive-history --one-task >/dev/null || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=unblock "$LEMURS" maurice interactive-history >/dev/null || return 1
  interactive_revision=$(find "$TEST_REPO/.lemurs/plans/interactive-history/history/revisions" -mindepth 1 -maxdepth 1 -type d | sed -n '1p')
  assert_file "$interactive_revision/before.md" || return 1
  assert_file "$interactive_revision/proposal-1.md" || return 1
  assert_file "$interactive_revision/applied.md" || return 1
  assert_contains "$interactive_revision/record.md" 'Source: `interactive-maurice`' || return 1
  assert_contains "$interactive_revision/record.md" "Maurice narrowed the unfinished recovery task." || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_IMPLEMENT_FILE="$TEST_REPO/uncommitted-delivery.txt" \
    "$LEMURS" mort interactive-history >/dev/null || return 1
  completion="$TEST_REPO/.lemurs/plans/interactive-history/history/completion.md"
  assert_file "$completion" || return 1
  assert_contains "$completion" 'Worktree: `clean`' || return 1
  assert_contains "$completion" "Completing review" || return 1

  git switch -q master || return 1
  activate_plan julien-history || return 1
  state_dir="$TEST_HOME/julien-history-state"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$state_dir" MOCK_OUTCOME=done \
    MOCK_REVIEW_SEQUENCE=replan,approve MOCK_REPLAN_ACTION=add-task MOCK_REVISION_REVIEW=approve \
    "$LEMURS" mort julien-history >/dev/null || return 1
  julien_revision=$(find "$TEST_REPO/.lemurs/plans/julien-history/history/revisions" -mindepth 1 -maxdepth 1 -type d | sed -n '1p')
  assert_file "$julien_revision/proposal-1.md" || return 1
  assert_file "$julien_revision/applied.md" || return 1
  assert_contains "$julien_revision/record.md" "Triggering Lemurs review" || return 1
  assert_contains "$julien_revision/record.md" "narrow in-scope plan revision" || return 1
  assert_contains "$julien_revision/record.md" 'Result: `applied`' || return 1

  activate_plan julien-escalation-history || return 1
  escalation_state="$TEST_HOME/julien-escalation-state"
  if env HOME="$TEST_HOME" MOCK_STATE_DIR="$escalation_state" MOCK_OUTCOME=done MOCK_REVIEW=replan \
    MOCK_REPLAN_RESULT=escalate MOCK_REPLAN_DETAILS='choose the required behavior' \
    "$LEMURS" mort julien-escalation-history >/dev/null 2>&1; then
    fail "Julien escalation history fixture unexpectedly completed"
    return 1
  fi
  escalation_revision=$(find "$TEST_REPO/.lemurs/plans/julien-escalation-history/history/revisions" -mindepth 1 -maxdepth 1 -type d | sed -n '1p')
  assert_file "$escalation_revision/proposal-1.md" || return 1
  [ ! -e "$escalation_revision/applied.md" ] || fail "escalated recovery recorded an applied snapshot" || return 1
  assert_contains "$escalation_revision/record.md" 'Result: `escalate`' || return 1
  grep -Fq '## Outcome' "$TEST_REPO/.lemurs/plans/julien-escalation-history/reviews/"*.md || return 1
}

test_recurring_review_findings() (
  local mode=$1 output dir=.lemurs/plans/repeat
  new_repo "repeat-$mode"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  export HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/review-sequence"
  write_active_plan repeat "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  export MOCK_REVIEW_FEEDBACK='Missing cross-task verification'
  MOCK_REVIEW_SEQUENCE=revise,approve MOCK_SUMMARY='Corrected the first task only.' "$LEMURS" mort repeat --one-task >/dev/null || return 1
  if [ "$mode" = interactive ]; then
    if MOCK_REVIEW=replan MOCK_REPLAN_RESULT=escalate "$LEMURS" mort repeat >/dev/null; then return 1; fi
    output=$(MOCK_REPEAT_CHECK=1 MOCK_ACTION=save "$LEMURS" maurice repeat) || { fail "$output"; return 1; }
    assert_contains "$dir/revision.md" 'Check the shared expectation.' || return 1
  else
    export MOCK_ANALYSIS='{"summary":"An existing rule covered the repeated finding.","findings":[{"finding":"The rule was applied only to the first task.","resolution":"The revision required checking unfinished tasks.","uncertainty":"The rerun also addressed other feedback.","evidence":["plan.md","history/completion.md"]}],"proposals":[]}'
    output=$(MOCK_REPEAT_CHECK=1 MOCK_REVIEW_SEQUENCE=approve,approve,replan,approve "$LEMURS" mort repeat) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Knowledge: unchanged. Human decision needed: No' || return 1
    assert_output_not_contains "$output" 'Review pending proposals with:' || return 1
    assert_contains "$dir/plan.md" '### T002 [done]' || return 1
    assert_contains "$dir/plan.md" 'Check the shared expectation.' || return 1
  fi
  assert_output_contains "$output" 'Check the shared expectation on every unfinished task.' || return 1
  grep -l 'Check the shared expectation.*reviews/.*T001.*runs/.*T002' "$dir"/history/revisions/*/record.md >/dev/null || return 1
  assert_contains "$dir/plan.md" '### T001 [done]' || return 1
  assert_contains "$dir/history/analysis.events" 'Check the shared expectation' || return 1
)

test_completion_invitation() (
  local reply=$1 output prompt='Open a retrospective with Maurice to review these proposals now?'
  new_repo "completion-invitation-${reply:-blank}"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan choices || return 1
  export HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save
  export MOCK_ANALYSIS='{"summary":"Two changes need decisions.","findings":[],"proposals":[{"wording":"Verify both reports.","gap":"Only one report was checked.","evidence":["plan.md"]},{"wording":"Record the check.","gap":"The result was missing.","evidence":["history/completion.md"]}]}'
  output=$(TERMINAL_CHECK_MAURICE_RELEASE=1 maurice_terminal "$reply" "$LEMURS" mort choices 2>&1) || { fail "$output"; return 1; }
  assert_equals "$(grep -Fc "$prompt" <<<"$output")" 1 || return 1
  assert_output_contains "$output" 'Wording: Verify both reports.' || return 1
  assert_output_contains "$output" 'Wording: Record the check.' || return 1
  if [ "$reply" = yes ]; then
    assert_contains "$MOCK_LOG" '--- Saved completion analysis ---' || return 1
    assert_file .lemurs/plans/choices/retrospective.md || return 1
  else
    assert_output_contains "$output" 'lemurs maurice choices --retro' || return 1
    [ ! -e .lemurs/plans/choices/retrospective.md ] || return 1
  fi
  [ ! -s .lemurs/instructions.md ] || return 1
  output=$(maurice_terminal no "$LEMURS" mort choices) || return 1
  assert_output_not_contains "$output" "$prompt"
)

test_completion_analysis() (
  local output history=.lemurs/plans/lessons/history
  new_repo completion-analysis
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan lessons || return 1
  export HOME="$TEST_HOME"
  sed -i.bak '/^maurice_agent=/d' .lemurs/config
  output=$("$LEMURS" mort lessons) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'analysis pending: Maurice provider is unconfigured. Resume with: lemurs mort lessons' || return 1
  assert_contains .lemurs/plans/lessons/plan.md 'status: completed' || return 1
  "$LEMURS" config set maurice-agent codex || return 1
  output=$(MOCK_ANALYSIS_EXIT=1 "$LEMURS" mort lessons) || return 1
  assert_output_contains "$output" 'analysis pending: Maurice provider exited with status 1' || return 1
  local interrupted=0
  output=$(MOCK_ANALYSIS_EXIT=130 "$LEMURS" mort lessons) || interrupted=$?
  assert_equals "$interrupted" 130 || return 1
  assert_output_contains "$output" 'analysis pending: Maurice provider exited with status 130' || return 1
  local -a controller=(python3 -B "$PROJECT_DIR/lib/delivery.py" "$PWD" completion-analysis lessons)
  local reviews=${history%/history}/reviews
  mkdir -p "$reviews" || return 1
  echo '# Julien task review' >"$reviews/individual.md"
  echo '# Lemurs task review' >"$reviews/task.md"
  echo '# Lemurs final review' >"$reviews/final.md"
  echo '# Lemurs task review draft' >"$reviews/draft.md"
  output=$("${controller[@]}" recurrence-evidence) || return 1
  assert_output_contains "$output" 'reviews/individual.md' || return 1
  assert_output_not_contains "$output" 'reviews/task.md' || return 1
  assert_output_not_contains "$output" 'reviews/final.md' || return 1
  output=$("${controller[@]}" evidence) || return 1
  assert_output_contains "$output" 'reviews/task.md' || return 1
  assert_output_contains "$output" 'reviews/final.md' || return 1
  assert_output_not_contains "$output" 'reviews/draft.md' || return 1
  export MOCK_ANALYSIS='{"summary":"Two corrections repeated the rule.","findings":[{"finding":"The existing rule covers the failure.","resolution":"Verified both tasks.","uncertainty":"The rerun also fixed a separate issue.","evidence":["plan.md","reviews/individual.md","reviews/task.md","reviews/final.md","history/completion.md"]}],"proposals":[{"wording":"Check both tasks.","gap":"The current check covers one task.","evidence":["plan.md"]},{"wording":"Record both results.","gap":"The existing record omits the second result.","evidence":["history/completion.md"]}]}'
  local fenced
  fenced=$(printf '```json\n%s\n```' "$MOCK_ANALYSIS")
  output=$(MOCK_ANALYSIS="$fenced" MOCK_ANALYSIS_FACT='Verified fact (plan.md).' "$LEMURS" mort lessons) || return 1
  assert_contains "$history/completion-analysis.md" 'Human decision needed: Yes' || return 1
  assert_contains "$history/analysis.events" 'Knowledge: published' || return 1
  assert_output_contains "$output" 'Wording: Record both results.' || return 1
  assert_output_contains "$output" 'lemurs maurice lessons --retro' || return 1
  assert_output_not_contains "$output" 'Open a retrospective' || return 1
  : >"$MOCK_LOG"
  "$LEMURS" mort lessons >/dev/null || return 1
  assert_not_contains "$MOCK_LOG" '--- Maurice completion analysis ---' || return 1
  assert_equals "$(grep -c 'Verified fact' .lemurs/knowledge.md)" 1 || return 1
  # Recover the crash window between replacing knowledge and appending its journal entry.
  local baseline="$TEST_HOME/facts-before" candidate=.lemurs/.knowledge-candidate.fixture
  cp .lemurs/knowledge.md "$baseline" || return 1
  cp "$baseline" "$candidate" || return 1
  printf '%s\n' 'Second fact (plan.md).' >>"$candidate"
  local journal=.lemurs/.knowledge-publications
  local invalid
  output=$("${controller[@]}" stage "$baseline" "$candidate" 0 <<<"$fenced"$'\nTrailing prose' 2>&1) && return 1
  invalid=$(sed 's@reviews/task.md@./reviews/task.md@' <<<"$fenced")
  output=$("${controller[@]}" stage "$baseline" "$candidate" 0 <<<"$invalid" 2>&1) && return 1
  assert_output_contains "$output" "finding 'The existing rule covers the failure.' cites unknown evidence path './reviews/task.md'" || return 1
  invalid=$(sed 's/\["plan.md"\]/[]/' <<<"$MOCK_ANALYSIS")
  output=$("${controller[@]}" stage "$baseline" "$candidate" 0 <<<"$invalid" 2>&1) && return 1
  assert_output_contains "$output" "proposal 'Check both tasks.' has an empty evidence list" || return 1
  "${controller[@]}" stage "$baseline" "$candidate" "$(wc -c <"$journal")" <<<"$MOCK_ANALYSIS" || return 1
  rm "$history/completion-analysis.md"
  printf '%s\t%s\t%s\n' "$(git hash-object "$baseline")" "$(git hash-object "$candidate")" "$history/completion-analysis.md" >.lemurs/.knowledge-publication-pending.fixture
  cp "$candidate" .lemurs/knowledge.md
  output=$(MOCK_ANALYSIS_EXIT=1 "$LEMURS" mort lessons) || return 1
  assert_output_contains "$output" 'Knowledge change: +Second fact' || return 1
  assert_not_contains "$MOCK_LOG" '--- Maurice completion analysis ---' || return 1
  [ ! -e .lemurs/.knowledge-publication-pending.fixture ] || return 1
  assert_equals "$(grep -c "$history/completion-analysis.md" "$journal")" 2 || return 1
  MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice lessons --retro >/dev/null || return 1
  assert_contains "$MOCK_LOG" 'Wording: Check both tasks.' || return 1
  assert_contains "$MOCK_LOG" 'Wording: Record both results.' || return 1
  # Model the retained layout of a restarted execution with an older live checkpoint.
  mkdir -p .lemurs/plans/lessons/executions/1 || return 1
  cp -R "$history" .lemurs/plans/lessons/executions/1/ || return 1
  rm -f "$history/completion-analysis.md"
  sed '/^- Automatic Maurice analysis:/d' "$history/completion.md" >"$history/legacy.tmp" && mv "$history/legacy.tmp" "$history/completion.md" || return 1
  : >"$MOCK_LOG"
  "$LEMURS" mort lessons >/dev/null || return 1
  MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice lessons --retro >/dev/null || return 1
  assert_not_contains "$MOCK_LOG" '--- Saved completion analysis ---' || return 1
  assert_not_contains "$MOCK_LOG" '--- Maurice completion analysis ---' || return 1
  assert_file .lemurs/plans/lessons/executions/1/history/completion-analysis.md || return 1
)

test_completion_commits_drift_and_current_retrospective() {
  new_repo "completion-evidence"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  write_active_plan committed-completion || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_IMPLEMENT_FILE="$TEST_REPO/completed-implementation.txt" \
    "$LEMURS" mort committed-completion >/dev/null || return 1
  checkpoint="$TEST_REPO/.lemurs/plans/committed-completion/history/completion.md"
  assert_contains "$checkpoint" 'Worktree: `clean`' || return 1
  assert_contains "$checkpoint" '- Commit: `' || return 1
  checkpoint_head=$(sed -n 's/^- Git HEAD: `\([^`]*\)`.*/\1/p' "$checkpoint")
  printf '%s\n' later >later.txt
  git add later.txt || return 1
  git commit -qm "Later repository drift" || return 1
  current_head=$(git rev-parse HEAD) || return 1
  [ "$checkpoint_head" != "$current_head" ] || fail "completion checkpoint moved with later Git drift" || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete MOCK_RETROSPECTIVE_VERDICT=achieved \
    MOCK_RETROSPECTIVE_CONFIDENCE=high MOCK_RETROSPECTIVE_ACHIEVED=2 \
    "$LEMURS" maurice committed-completion --retro >/dev/null || return 1
  assert_contains "$MOCK_LOG" "history/activation.md" || return 1
  assert_contains "$MOCK_LOG" "history/completion.md" || return 1
  assert_contains "$MOCK_LOG" "reviews/" || return 1
  assert_contains "$MOCK_LOG" "Distinguish the recorded completion checkpoint from later repository drift" || return 1
}

test_review_loop_approval_rework_and_final_review() {
  new_repo "review-loop"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  write_active_plan reviewed "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 2 || return 1
  review_state="$TEST_HOME/review-state"
  review_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$review_state" \
    MOCK_REVIEW_SEQUENCE=revise,approve,approve MOCK_IMPLEMENT_DIR="$TEST_REPO/implementation" \
    "$LEMURS" mort reviewed --max-retries 2) || return 1
  reviewed_dir="$TEST_REPO/.lemurs/plans/reviewed"
  assert_contains "$reviewed_dir/plan.md" 'status: completed' || return 1
  assert_contains "$reviewed_dir/plan.md" '### T001 [done]' || return 1
  assert_contains "$reviewed_dir/plan.md" '### T002 [done]' || return 1
  assert_equals "$(find "$reviewed_dir/runs" -type f -name '*-T001*.md' | wc -l | tr -d ' ')" 2 || return 1
  assert_contains "$MOCK_LOG" '--- Previous Lemurs review ---' || return 1
  grep -Fl -- 'Reason: `awaiting Julien review`' "$reviewed_dir/runs/"*.md >/dev/null || return 1
  grep -Fl -- 'Result: `created`' "$reviewed_dir/reviews/"*T001-review*.md >/dev/null || return 1
  assert_equals "$(find "$reviewed_dir/reviews" -type f -perm -200 | wc -l | tr -d ' ')" 0 || return 1
  assert_output_contains "$review_output" 'Julien task review' || return 1
  assert_output_contains "$review_output" 'Julien final review' || return 1
  assert_contains "$reviewed_dir/history/completion.md" 'Completing review:' || return 1
}

test_review_loop_replan_growth_and_candidate_review() {
  new_repo "review-replan"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan replanned || return 1
  replan_state="$TEST_HOME/replan-state"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$replan_state" \
    MOCK_REVIEW_SEQUENCE=replan,approve MOCK_REPLAN_ACTION=add-task \
    MOCK_REVISION_REVIEW_SEQUENCE=revise,approve \
    "$LEMURS" mort replanned --max-retries 3 >/dev/null || return 1
  replanned_dir="$TEST_REPO/.lemurs/plans/replanned"
  assert_contains "$replanned_dir/plan.md" 'status: completed' || return 1
  assert_contains "$replanned_dir/plan.md" '### T002 [done] Close the reviewed acceptance gap' || return 1
  assert_contains "$MOCK_LOG" 'validate-plan replanned --revision' || return 1
  assert_contains "$MOCK_LOG" '--- Review-driven Maurice replan ---' || return 1
  assert_contains "$MOCK_LOG" '--- Julien plan revision review ---' || return 1
  find "$replanned_dir/history/revisions" -type f -name 'proposal-2.md' | grep -q . || return 1
  find "$replanned_dir/reviews" -type f -name '*-review*.md' | grep -q . || return 1
}

test_review_loop_escalation_retry_exhaustion_and_resume() {
  new_repo "review-escalation"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan escalated || return 1
  if env HOME="$TEST_HOME" MOCK_REVIEW=escalate MOCK_USER_DECISION='choose compatibility behavior' \
    "$LEMURS" mort escalated >/dev/null 2>&1; then
    fail "escalated task review succeeded"
    return 1
  fi
  assert_contains "$TEST_REPO/.lemurs/plans/escalated/plan.md" '### T001 [blocked]' || return 1
  grep -Fl -- 'choose compatibility behavior' "$TEST_REPO/.lemurs/plans/escalated/reviews/"*.md >/dev/null || return 1

  write_active_plan exhausted || return 1
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" MOCK_REVIEW_MALFORMED=1 \
    "$LEMURS" mort exhausted >/dev/null 2>&1; then
    fail "malformed reviews exceeded their retry limit"
    return 1
  fi
  exhausted_dir="$TEST_REPO/.lemurs/plans/exhausted"
  assert_contains "$exhausted_dir/plan.md" '### T001 [blocked]' || return 1
  assert_equals "$(grep -Fc -- '--- Julien task review ---' "$MOCK_LOG")" 6 || return 1
  grep -Fl -- 'retry limit of 5 was exhausted' "$exhausted_dir/reviews/"*.md >/dev/null || return 1

  write_active_plan provider-failed-review || return 1
  if env HOME="$TEST_HOME" MOCK_REVIEW_EXIT=17 \
    "$LEMURS" mort provider-failed-review --max-retries 0 >/dev/null 2>&1; then
    fail "failed review provider completed the plan"
    return 1
  fi
  assert_contains "$TEST_REPO/.lemurs/plans/provider-failed-review/plan.md" '### T001 [blocked]' || return 1

  write_active_plan resumable || return 1
  resumable_dir="$TEST_REPO/.lemurs/plans/resumable"
  ready_file="$TEST_HOME/review-ready"
  release_file="$TEST_HOME/review-release"
  env HOME="$TEST_HOME" MOCK_WAIT_ROLE=julien-review MOCK_READY_FILE="$ready_file" \
    MOCK_RELEASE_FILE="$release_file" "$LEMURS" mort resumable >/dev/null 2>&1 &
  resumable_pid=$!
  wait_for_file "$ready_file" || return 1
  kill -TERM "$resumable_pid" 2>/dev/null || true
  touch "$release_file"
  wait "$resumable_pid" 2>/dev/null || true
  assert_contains "$resumable_dir/plan.md" '### T001 [review]' || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" "$LEMURS" mort resumable >/dev/null || return 1
  assert_contains "$resumable_dir/plan.md" 'status: completed' || return 1
  assert_not_contains "$MOCK_LOG" 'Work only on resumable T001' || return 1
  assert_contains "$MOCK_LOG" '--- Julien task review ---' || return 1
}

test_review_loop_final_replan_and_escalation() {
  new_repo "final-review"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan final-growth || return 1
  final_state="$TEST_HOME/final-state"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$final_state" MOCK_FINAL_REVIEW_SEQUENCE=replan,approve \
    MOCK_REPLAN_ACTION=add-task "$LEMURS" mort final-growth --max-retries 2 >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/final-growth/plan.md" '### T002 [done]' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/final-growth/plan.md" 'status: completed' || return 1

  write_active_plan final-escalation || return 1
  if env HOME="$TEST_HOME" MOCK_FINAL_REVIEW=escalate MOCK_FINAL_USER_DECISION='decide release acceptance' \
    "$LEMURS" mort final-escalation >/dev/null 2>&1; then
    fail "final review escalation completed the plan"
    return 1
  fi
  final_dir="$TEST_REPO/.lemurs/plans/final-escalation"
  assert_contains "$final_dir/plan.md" 'status: active' || return 1
  assert_contains "$final_dir/plan.md" '### T001 [done]' || return 1
  grep -Fl -- 'decide release acceptance' "$final_dir/reviews/"*.md >/dev/null || return 1
  [ ! -e "$final_dir/history/completion.md" ] || fail "escalated final review wrote completion" || return 1
}

test_final_replan_contract_changes() {
  local scenario
  for scenario in verification decisions preserve completed-edit; do
    new_repo "final-replan-$scenario"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    write_active_plan revised || return 1
    local actions=$scenario
    case "$scenario" in preserve|completed-edit) actions="$scenario,decisions" ;; esac
    local output
    output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/replan-state" \
      MOCK_FINAL_REVIEW_SEQUENCE=replan,approve MOCK_FINAL_REVIEW_FEEDBACK='Original finding: inspect committed verification.' \
      MOCK_REPLAN_ACTION_SEQUENCE="$actions" MOCK_REVISION_REVIEW_SEQUENCE=revise,approve \
      "$LEMURS" mort revised --max-retries 4 2>&1) || { fail "$output"; return 1; }
    local directory="$TEST_REPO/.lemurs/plans/revised"
    assert_contains "$directory/plan.md" 'status: completed' || return 1
    assert_not_contains "$directory/plan.md" 'T002' || return 1
    assert_contains "$MOCK_LOG" '--- Julien plan revision review ---' || return 1
    [ "$(grep -c -- '--- Julien final goal review ---' "$MOCK_LOG")" -ge 2 ] || return 1
    local latest_prompt="$TEST_HOME/last-replan-prompt"
    awk '/--- Review-driven Maurice replan ---/ { content="" } { content=content $0 "\n" } END { print content }' "$MOCK_LOG" >"$latest_prompt"
    assert_contains "$latest_prompt" 'Original finding: inspect committed verification.' || return 1
    case "$scenario" in
      preserve) expected='must change plan content, not only metadata' ;;
      completed-edit) expected='completed TDD tasks and groups are immutable' ;;
      *) continue ;;
    esac
    assert_contains "$MOCK_LOG" "$expected" || return 1
    grep -Fr "$expected" "$directory/reviews" "$directory/history/revisions" >/dev/null || return 1
    assert_not_contains "$MOCK_LOG" 'Traceback' || return 1
  done
}

setup_delivery_remote() {
  if git remote get-url origin >/dev/null 2>&1; then
    git push -q origin master || return 1
    return 0
  fi
  git branch -M master || return 1
  mkdir -p "$TEST_HOME/example" || return 1
  git init -q --bare "$TEST_HOME/example/project.git" || return 1
  git remote add origin "$TEST_HOME/example/project.git" || return 1
  git push -q origin master || return 1
}

test_revision_inputs_recovery() (
  local scenario output baseline first_head plan
  for scenario in before during pending; do
    new_repo "revision-inputs-$scenario"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    prepare_commit_repo || return 1
    setup_delivery_remote || return 1
    activate_plan recovery 2 || return 1
    plan="$TEST_REPO/.lemurs/plans/recovery"
    HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/first.txt" "$LEMURS" mort recovery --one-task >/dev/null 2>&1 || return 1
    first_head=$(git rev-parse HEAD)
    if HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_IMPLEMENT_FILE="$TEST_REPO/unfinished.txt" \
      "$LEMURS" mort recovery >/dev/null 2>&1; then return 1; fi
    assert_contains "$plan/plan.md" 'T001 [done]' || return 1
    assert_contains "$plan/plan.md" 'T002 [blocked]' || return 1
    if [ "$scenario" = pending ]; then
      HOME="$TEST_HOME" MOCK_ACTION=unblock "$LEMURS" maurice recovery >/dev/null || return 1
    fi
    baseline=$(cat "$plan/delivery.json")
    if [ "$scenario" != during ]; then printf 'user supplied mockup\n' >mockup; fi
    if [ "$scenario" = before ]; then
      # Draft, cancellation, provider failure and lock contention cannot advance the checkpoint.
      HOME="$TEST_HOME" MOCK_ACTION=save MOCK_REVISION_INPUT=mockup "$LEMURS" maurice recovery >/dev/null || return 1
      assert_equals "$(cat "$plan/delivery.json")" "$baseline" || return 1
      printf 'n\n' | HOME="$TEST_HOME" MOCK_ACTION=request_delete MOCK_REVISION_INPUT=mockup "$LEMURS" maurice recovery >/dev/null || return 1
      assert_equals "$(cat "$plan/delivery.json")" "$baseline" || return 1
      if HOME="$TEST_HOME" MOCK_ACTION=unblock MOCK_EXIT=7 MOCK_REVISION_INPUT=mockup "$LEMURS" maurice recovery >/dev/null 2>&1; then return 1; fi
      assert_equals "$(cat "$plan/delivery.json")" "$baseline" || return 1
    fi
    printf 'unapproved unrelated work\n' >extra
    output=$(HOME="$TEST_HOME" MOCK_ACTION=unblock MOCK_REVISION_INPUT=mockup \
      MOCK_INPUT_DURING="$([ "$scenario" = during ] && printf 1 || printf 0)" "$LEMURS" maurice recovery 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Revision approved: recovery' || return 1
    assert_equals "$(git rev-parse HEAD)" "$first_head" || return 1
    assert_file unfinished.txt || return 1
    assert_contains "$plan/plan.md" 'T001 [done]' || return 1
    if HOME="$TEST_HOME" "$LEMURS" mort recovery >/dev/null 2>&1; then fail 'Mort accepted unrelated dirty work'; return 1; fi
    assert_contains extra 'unapproved unrelated work' || return 1
    rm extra
    : >"$MOCK_LOG"
    output=$(HOME="$TEST_HOME" "$LEMURS" mort recovery 2>&1) || { fail "$output"; return 1; }
    assert_contains "$MOCK_LOG" '--- Julien task review ---' || return 1
    assert_contains "$MOCK_LOG" '--- Clover task review ---' || return 1
    assert_contains "$plan/plan.md" 'T002 [done]' || return 1
    local task_head
    task_head=$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); print(next(c["head"] for c in s["commits"] if c["task"] == "T002"))' "$plan/delivery.json") || return 1
    git cat-file -e "$task_head:mockup" || return 1
    git cat-file -e "$task_head:unfinished.txt" || return 1
    git cat-file -e HEAD:mockup || return 1
    git cat-file -e HEAD:unfinished.txt || return 1
    [ -z "$(git status --porcelain)" ] || return 1
  done
)

test_control_checkpoint_recovery() (
  new_repo control-checkpoint
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  git rm -q .gitignore || return 1
  echo base >README.md
  git add README.md && git commit -qm 'README only' && git push -q origin master || return 1
  git checkout HEAD^ -- .gitignore && git commit -qm 'Ignore local controls' || return 1
  export HOME="$TEST_HOME"
  echo 'plans/' >"$TEST_HOME/global-ignore"
  git config core.excludesFile "$TEST_HOME/global-ignore"
  printf 'existing-rule' >>.git/info/exclude
  MOCK_ACTION=activate MOCK_PLAN_TASKS=2 "$LEMURS" maurice --new recovery >/dev/null || return 1
  local plan=.lemurs/plans/recovery output pid
  MOCK_IMPLEMENT_FILE="$TEST_REPO/application" MOCK_WAIT_ROLE=julien-review MOCK_READY_FILE="$TEST_HOME/ready" \
    MOCK_RELEASE_FILE="$TEST_HOME/release" "$LEMURS" mort recovery >"$TEST_HOME/start.log" 2>&1 &
  pid=$!
  wait_for_file "$TEST_HOME/ready" || { cat "$TEST_HOME/start.log"; return 1; }
  kill -TERM "$pid"
  touch "$TEST_HOME/release"
  wait "$pid" 2>/dev/null || true
  assert_contains "$plan/plan.md" 'T001 [review]' || return 1
  [ ! -e .gitignore ] && git check-ignore -q .lemurs/ || return 1
  assert_contains .git/info/exclude existing-rule || return 1
  sed '/^\/\.lemurs\/$/d' .git/info/exclude >"$TEST_HOME/old-rules"
  cp "$TEST_HOME/old-rules" .git/info/exclude
  PYTHONPATH="$PROJECT_DIR/lib" python3 -B - "$TEST_REPO" <<'PYOLD' || return 1
import sys
from pathlib import Path
import delivery as d
root = Path(sys.argv[1])
plan = root / '.lemurs/plans/recovery'
parent, state = d.delivery_state(root, plan)
old = d.capture_source(root, parent)
assert d.git(root, 'ls-tree', old['tree'], '--', '.lemurs')
state['working'].update(source=old, content=old['content'])
d.store_delivery(root, parent, state)
PYOLD
  cp "$plan/delivery.json" "$TEST_HOME/legacy"
  cp application "$TEST_HOME/original"
  echo changed >>application
  if "$LEMURS" mort recovery >"$TEST_HOME/error" 2>&1; then return 1; fi
  assert_contains "$TEST_HOME/error" 'legacy checkpoint application files or Git state changed' || return 1
  cp "$TEST_HOME/original" application
  git add application || return 1
  if "$LEMURS" mort recovery >"$TEST_HOME/error" 2>&1; then return 1; fi
  assert_contains "$TEST_HOME/error" 'legacy checkpoint application files or Git state changed' || return 1
  git restore --staged application || return 1
  git add -f .lemurs/config || return 1
  if "$LEMURS" mort recovery >"$TEST_HOME/error" 2>&1; then return 1; fi
  assert_contains "$TEST_HOME/error" 'tracked or staged .lemurs' || return 1
  git restore --staged .lemurs/config || return 1
  cmp "$TEST_HOME/legacy" "$plan/delivery.json" || return 1
  python3 - "$plan/delivery.json" <<'PYBAD' || return 1
import json, sys
from pathlib import Path
path = Path(sys.argv[1])
state = json.loads(path.read_text())
state['working']['source']['content'] = 'damaged'
path.write_text(json.dumps(state))
PYBAD
  if "$LEMURS" mort recovery >"$TEST_HOME/error" 2>&1; then return 1; fi
  assert_contains "$TEST_HOME/error" 'legacy checkpoint content digest mismatch' || return 1
  cp "$TEST_HOME/legacy" "$plan/delivery.json"
  : >"$MOCK_LOG"
  output=$("$LEMURS" mort recovery --one-task 2>&1) || { fail "$output"; return 1; }
  assert_contains "$MOCK_LOG" '--- Julien task review ---' || return 1
  assert_contains "$MOCK_LOG" '--- Clover task review ---' || return 1
  assert_not_contains "$MOCK_LOG" 'Work only on recovery T001' || return 1
  assert_contains "$plan/plan.md" 'T001 [done]' || return 1
  assert_contains "$plan/plan.md" 'T002 [pending]' || return 1
  assert_equals "$(git rev-list --count origin/master..HEAD)" 1 || return 1
  assert_equals "$(git diff --name-only origin/master HEAD)" application || return 1
  "$LEMURS" mort recovery --one-task >"$TEST_HOME/next.log" 2>&1 || { cat "$TEST_HOME/next.log"; return 1; }
  assert_contains "$plan/plan.md" 'T002 [done]' || return 1
  python3 - "$TEST_HOME/legacy" "$plan"/history/legacy-checkpoint-*.json <<'PYARCHIVE'
import json, sys
from pathlib import Path
original, archived = map(Path, sys.argv[1:])
assert json.loads(original.read_text())['working'] == json.loads(archived.read_text())
PYARCHIVE
)

test_unrelated_branch_mort_resume() (
  new_repo unrelated-branch-resume
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan resume 2 || return 1
  HOME="$TEST_HOME" "$LEMURS" mort resume --one-task >"$TEST_HOME/first.log" 2>&1 || { cat "$TEST_HOME/first.log"; return 1; }
  local plan="$TEST_REPO/.lemurs/plans/resume" output
  cp "$plan/tdd.json" "$TEST_HOME/completed.json"
  python3 -B "$PROJECT_DIR/lib/delivery.py" "$TEST_REPO" work-checkpoint resume begin || return 1
  python3 -B "$PROJECT_DIR/lib/delivery.py" "$TEST_REPO" tdd-session resume T002 begin-mort || return 1
  printf 'retained partial work\n' >partial.txt
  git branch unrelated || return 1
  output=$(HOME="$TEST_HOME" "$LEMURS" mort resume --max-retries 0 2>&1) && return 1
  assert_output_contains "$output" 'recovery allowance exhausted' || { fail "$output"; return 1; }
  assert_output_contains "$output" 'recovery remaining 0.' || { fail "$output"; return 1; }
  assert_output_contains "$output" 'T002 used 1 of 0; rerun with --max-retries 1 or more' || { fail "$output"; return 1; }
  python3 - "$plan" "$TEST_HOME/completed.json" <<'PYRESUME' || return 1
import json, sys
from pathlib import Path
plan = Path(sys.argv[1])
old = json.loads(Path(sys.argv[2]).read_text())
state = json.loads((plan / 'tdd.json').read_text())
assert state['tasks']['T001'] == old['tasks']['T001']
assert state['budgets']['T002'] == old['budgets'].get('T002', 0) + 1
assert not state.get('inflight')
assert '### T001 [done]' in (plan / 'plan.md').read_text()
assert '### T002 [pending]' in (plan / 'plan.md').read_text()
assert json.loads((plan / 'delivery.json').read_text())['working']['source']['tree']
assert Path('partial.txt').read_text() == 'retained partial work\n'
PYRESUME
)

test_schema5_mort_recovery_context() (
  local output
  for scenario in retry resume; do
    new_repo "recovery-context-$scenario"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    prepare_commit_repo || return 1
    setup_delivery_remote || return 1
    activate_plan recovery-context 2 || return 1
    local plan_dir="$TEST_REPO/.lemurs/plans/recovery-context"
    mkdir -p "$plan_dir/runs" "$plan_dir/reviews" "$TEST_REPO/.lemurs/plans/other/runs"
    printf '%s\n' '- Plan: `recovery-context`' '- Task: `T0010` — other task' 'EXCLUDED_TASK' >"$plan_dir/runs/other-task.md"
    printf '%s\n' '- Plan: `other`' '- Target: `T001` — other plan' 'EXCLUDED_PLAN' >"$plan_dir/reviews/other-plan.md"
    printf '%s\n' '- Plan: `other`' '- Task: `T001` — other plan' 'EXCLUDED_DIRECTORY' >"$TEST_REPO/.lemurs/plans/other/runs/other.md"
    local prompts="$TEST_HOME/prompts" third_exit=0 implementation="$TEST_REPO/feature.txt"
    [ "$scenario" != resume ] || implementation=""
    [ "$scenario" != resume ] || third_exit=130
    output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/state" MOCK_MORT_PROMPTS="$prompts" \
      MOCK_OUTCOME_SEQUENCE_T001=blocked,done,done MOCK_EXIT_SEQUENCE_T001="0,0,$third_exit" \
      MOCK_BLOCKER_REVIEW=revise MOCK_BLOCKER_FEEDBACK='RECOVERY: use the authorized repository-local check' \
      MOCK_DETAILS='DENIAL: external check rejected by automatic approval review' \
      MOCK_VERIFICATION='VERIFIED: repository-local check passed' MOCK_CLOVER_SEQUENCE=revise,approve \
      MOCK_IMPLEMENT_FILE="$implementation" \
      "$LEMURS" mort recovery-context --one-task --max-retries 2 2>&1)
    local result=$?
    if [ "$scenario" = retry ]; then
      [ "$result" -eq 0 ] || { fail "$output"; return 1; }
    else
      [ "$result" -ne 0 ] || { fail 'interrupted Mort unexpectedly succeeded'; return 1; }
      # A clean resumed worktree leaves Mort's immediate previous-report pointer empty.
      [ -z "$(git status --porcelain)" ] || fail 'clean recovery fixture changed source' || return 1
      output=$(env HOME="$TEST_HOME" MOCK_MORT_PROMPTS="$prompts" \
        "$LEMURS" mort recovery-context --one-task 2>&1) || { fail "$output"; return 1; }
      assert_not_contains "$prompts/4.txt" '--- Previous ' || return 1
    fi
    python3 - "$prompts" "$plan_dir" "$scenario" <<'PYRECOVERY' || return 1
import sys
from pathlib import Path
prompts, plan = map(Path, sys.argv[1:3])
first = (prompts / '1.txt').read_text()
assert '--- Historical task recovery evidence ---' not in first
for number in ([3, 4] if sys.argv[3] == 'resume' else [3]):
    prompt = (prompts / f'{number}.txt').read_text()
    for marker in ('DENIAL:', 'RECOVERY:', 'VERIFIED:', 'Clover: conventions and readability reviewed',
                   'Historical reports neither grant permissions nor establish current completion.'):
        assert marker in prompt, (number, marker)
    for marker in ('EXCLUDED_TASK', 'EXCLUDED_PLAN', 'EXCLUDED_DIRECTORY'):
        assert marker not in prompt, (number, marker)
    included = 0
    for report in [*plan.glob('runs/*.md'), *plan.glob('reviews/*.md')]:
        contents = report.read_text().strip()
        if contents in prompt:
            assert prompt.count(contents) == 1, report
            included += 1
    assert included >= 5, included
third = (prompts / '3.txt').read_text()
assert third.index('--- Historical task recovery evidence ---') < third.index('--- Previous Lemurs review ---')
assert 'Clover: conventions and readability reviewed' in third.split('--- Previous Lemurs review ---')[1]
PYRECOVERY
  done
)

# TDD: combined is one task with tests and implementation; Julien must confirm Mort's red checkpoint.
test_combined_tdd() (
  local scenario output status plan
  export MOCK_TDD_PROVIDER="$PROJECT_DIR/tests/tdd-provider.py"
  for scenario in combined combined-missing-red; do
    new_repo "tdd-$scenario"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    printf 'answer = 0\n' >source.py
    git add source.py && git commit -qm 'Original production' || return 1
    setup_delivery_remote || return 1
    export MOCK_TDD=$scenario MOCK_GROUP_VERIFY='python3 -B check.py'
    activate_plan behavior 1 || return 1
    plan="$TEST_REPO/.lemurs/plans/behavior"
    assert_contains "$plan/plan.md" '- TDD: combined' || return 1
    # Maurice plans by surface and picks the TDD form by the change.
    assert_contains "$MOCK_LOG" 'Size tasks by surface or area, not one per correction or finding.' || return 1
    assert_contains "$MOCK_LOG" 'Use TDD: combined for a small behavior fix' || return 1
    assert_contains "$MOCK_LOG" 'Use TDD: exception for pure copy, style, layout, or configuration changes' || return 1
    assert_contains "$MOCK_LOG" 'Correction plans follow the same rules.' || return 1
    status=0
    output=$(HOME="$TEST_HOME" "$LEMURS" mort behavior --one-task --max-retries 0 2>&1) || status=$?
    assert_contains "$MOCK_LOG" 'red checkpoint' || return 1
    if [ "$scenario" = combined ]; then
      [ "$status" = 0 ] || { fail "$output"; return 1; }
      assert_contains "$plan/plan.md" 'T001 [done]' || return 1
      grep -Fq 'Reviewed red checkpoint: Red checkpoint: python3 -B check.py exit 1' "$plan"/reviews/*-T001-review.md || return 1
    else
      [ "$status" != 0 ] || { fail 'combined task approved without a red checkpoint'; return 1; }
      assert_not_contains "$plan/plan.md" 'T001 [done]' || return 1
      assert_output_contains "$output" 'red checkpoint is missing' || return 1
      ! grep -Fq 'Reviewed red checkpoint:' "$plan"/reviews/*-T001-review*.md || return 1
    fi
  done
)

test_reviewed_tdd() (
  local scenario output
  export MOCK_TDD_PROVIDER="$PROJECT_DIR/tests/tdd-provider.py"
  for scenario in "$@"; do
    new_repo "tdd-$scenario${STOP_DEFERRED_TEST:+-stop}"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    HOME="$TEST_HOME" "$LEMURS" config set clover-agent claude >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set clover-model clover-tdd >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set clover-reasoning-effort medium >/dev/null || return 1
    prepare_commit_repo || return 1
    printf 'answer = 0\n' >source.py
    git add source.py && git commit -qm 'Original production' || return 1
    setup_delivery_remote || return 1
    export MOCK_TDD=$scenario MOCK_GROUP_VERIFY='python3 -B check.py'
    activate_plan behavior 2 || return 1
    local plan="$TEST_REPO/.lemurs/plans/behavior"
    if [[ "$scenario" == png-* ]]; then
      HOME="$TEST_HOME" "$LEMURS" config set julien-agent claude >/dev/null || return 1
      HOME="$TEST_HOME" "$LEMURS" follow --verbose >"$TEST_HOME/transcript" 2>"$TEST_HOME/follow-status" &
      local follower=$!
      trap 'kill "$follower" 2>/dev/null || true' EXIT
      wait_for_contains "$TEST_HOME/follow-status" 'waiting for autonomous runs' || return 1
      local status=0
      output=$(HOME="$TEST_HOME" "$LEMURS" mort behavior --one-task --max-retries 0 2>&1) || status=$?
      wait_for_contains "$TEST_HOME/transcript" '\x89PNG' || return 1
      kill "$follower"
      wait "$follower" || true
      trap - EXIT
      assert_equals "$(printf '%s\n' "$output" | grep -c 'Julien task review [0-9]')" 1 || return 1
      assert_output_not_contains "$output" 'awk:' || return 1
      if [ "$scenario" = png-complete ]; then
        grep -Fq 'Reviewed red verification:' "$plan"/reviews/*-T001-review.md || return 1
        [ "$status" = 0 ] || { fail "$output"; return 1; }
        assert_contains "$plan/plan.md" 'T001 [done]' || return 1
      else
        [ "$status" != 0 ] || return 1
        assert_output_contains "$output" 'Julien review outcome: retry' || return 1
      fi
      continue
    fi
    if [ "$scenario" != correction ]; then
      if output=$(HOME="$TEST_HOME" "$LEMURS" mort behavior --one-task --max-retries 0 2>&1); then
        fail "unsafe TDD review completed: $scenario"; return 1
      fi
      assert_not_contains "$plan/plan.md" 'T001 [done]' || return 1
      if [ "$scenario" = cancel ] || [ "$scenario" = malformed ]; then
        if output=$(HOME="$TEST_HOME" MOCK_TDD=correction "$LEMURS" mort behavior --one-task --max-retries 0 2>&1); then
          fail 'resume replenished the recovery allowance'; return 1
        fi
        assert_output_contains "$output" 'recovery allowance exhausted' || return 1
        output=$(HOME="$TEST_HOME" MOCK_TDD=correction "$LEMURS" mort behavior --one-task --max-retries 1 2>&1) || { fail "$output"; return 1; }
        assert_contains "$plan/plan.md" 'T001 [done]' || return 1
      fi
      continue
    fi
    output=$(HOME="$TEST_HOME" "$LEMURS" mort behavior --one-task 2>&1) || { fail "$output"; return 1; }
    assert_contains "$plan/plan.md" 'T001 [done]' || return 1
    local checkpoint
    checkpoint=$(git rev-parse HEAD)
    local run waiter
    local correction_args=()
    [ -n "${STOP_DEFERRED_TEST:-}" ] || correction_args+=(--one-task)
    HOME="$TEST_HOME" "$LEMURS" mort behavior ${correction_args[@]+"${correction_args[@]}"} >"$TEST_HOME/correction" 2>&1 &
    run=$!
    wait_for_contains "$TEST_HOME/correction" 'Julien task review' || return 1
    HOME="$TEST_HOME" "$LEMURS" stop behavior >"$TEST_HOME/stop" 2>&1 &
    waiter=$!
    wait "$run" || { cat "$TEST_HOME/correction"; return 1; }
    if [ -n "${STOP_DEFERRED_TEST:-}" ]; then
      wait "$waiter" || { cat "$TEST_HOME/stop"; return 1; }
      assert_contains "$TEST_HOME/stop" 'deferred correction edits' || return 1
      assert_contains "$plan/plan.md" 'T002 [done]' || return 1
      assert_contains "$plan/plan.md" 'status: active' || return 1
      continue
    fi
    wait "$waiter" && return 1
    assert_contains "$TEST_HOME/stop" 'still dirty' || return 1
    output=$(cat "$TEST_HOME/correction")
    assert_contains "$plan/plan.md" 'T003 [done]' || return 1
    assert_contains "$plan/plan.md" 'T002 [pending]' || return 1
    assert_equals "$(git rev-parse HEAD)" "$checkpoint" || return 1
    assert_equals "$(cat source.py)" 'answer = 2' || return 1
    assert_equals "$(git diff --cached --name-only)" '' || return 1
    assert_output_contains "$output" 'commit deferred' || return 1
    output=$(HOME="$TEST_HOME" "$LEMURS" mort behavior --one-task 2>&1) || { fail "$output"; return 1; }
    assert_contains "$plan/plan.md" 'status: completed' || return 1
    python3 - "$plan" <<'PYTDD' || return 1
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
t = json.loads((p / 'tdd.json').read_text())
assert t['tasks']['T003']['covered_by'] == t['tasks']['T002']['head']
assert t['tasks']['T002']['corrections'] == ['T003']
assert t['budgets']['T002'] == 1
state = json.loads((p / 'delivery.json').read_text())
assert [c['task'] for c in state['commits']] == ['T001', 'T002']
assert state['preparations'][-1]['complete']
assert state['prs']['draft']
assert state['commits'][-1]['corrections'] == ['T003']
PYTDD
    HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice behavior --follow-up >/dev/null || return 1
    assert_contains "$TEST_REPO/.lemurs/plans/behavior-followup-1/plan.md" 'lemurs: 5' || return 1
    python3 "$PROJECT_DIR/tests/retained_execution.py" behavior >/dev/null || return 1
    [ ! -e "$plan/tdd.json" ] || { fail 'restart retained old recovery counters'; return 1; }
    assert_file "$plan/executions/1/tdd.json" || return 1
    HOME="$TEST_HOME" "$LEMURS" validate-plan behavior >/dev/null || return 1
  done
)

test_schema5_approval_gate() (
  for scenario in "$@"; do
    new_repo "schema5-${HANDOFF_PROVIDER:+$HANDOFF_PROVIDER-}$scenario"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    if [ -n "${HANDOFF_PROVIDER:-}" ]; then
      HOME="$TEST_HOME" "$LEMURS" config set julien-agent "$HANDOFF_PROVIDER" >/dev/null || return 1
      HOME="$TEST_HOME" "$LEMURS" config set clover-agent "$HANDOFF_PROVIDER" >/dev/null || return 1
    fi
    prepare_commit_repo || return 1
    setup_delivery_remote || return 1
    local task_count=1
    if [ -n "${HANDOFF_PROVIDER:-}" ] && [ "$scenario" = approve ]; then task_count=2; fi
    activate_plan "$scenario" "$task_count" || return 1
    : >"$MOCK_LOG"
    local output
    case "$scenario" in
      interrupted|source-change|guidance-change)
        if output=$(env HOME="$TEST_HOME" MOCK_CLOVER_EXIT=130 MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort "$scenario" 2>&1); then
          fail 'interrupted review unexpectedly completed'; return 1
        fi
        assert_contains "$TEST_REPO/.lemurs/plans/$scenario/plan.md" 'T001 [review]' || return 1
        local retained retained_hash
        retained=$(grep -l '^# Julien task review' "$TEST_REPO/.lemurs/plans/$scenario/reviews/"*.md)
        retained_hash=$(cksum "$retained")
        local context
        context=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["knowledge"]["path"])' ".lemurs/plans/$scenario/approval.json")
        for publication in 1 2; do
          env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_KNOWLEDGE_ACTION=replace MOCK_KNOWLEDGE_CONTENT="recovery-$publication" \
            "$LEMURS" maurice --new "publisher-$publication" >/dev/null || return 1
        done
        HOME="$TEST_HOME" "$LEMURS" config set julien-model subsequent-julien >/dev/null || return 1
        HOME="$TEST_HOME" "$LEMURS" config set clover-agent claude >/dev/null || return 1
        HOME="$TEST_HOME" "$LEMURS" config set clover-model subsequent-clover >/dev/null || return 1
        HOME="$TEST_HOME" "$LEMURS" config set clover-reasoning-effort medium >/dev/null || return 1
        case "$scenario" in
          source-change) printf 'changed source\n' >>feature.txt ;;
          guidance-change) printf 'Use descriptive names.\n' >>.lemurs/instructions.md ;;
        esac
        : >"$MOCK_LOG"
        if [ "$scenario" = source-change ]; then
          if output=$(HOME="$TEST_HOME" "$LEMURS" mort "$scenario" 2>&1); then
            fail 'unexplained source changes resumed review'; return 1
          fi
          assert_output_contains "$output" 'unexplained source changes block execution' || return 1
          assert_not_contains "$MOCK_LOG" '--- Clover task review ---' || return 1
          continue
        fi
        output=$(HOME="$TEST_HOME" "$LEMURS" mort "$scenario" 2>&1) || { fail "$output"; return 1; }
        if [ "$scenario" = interrupted ]; then
          assert_output_contains "$output" 'Julien approval reused for T001:' || return 1
          assert_not_contains "$MOCK_LOG" '--- Julien task review ---' || return 1
          assert_contains "$MOCK_LOG" "Repository knowledge file (read-only during this session): $context" || return 1
        else
          assert_contains "$MOCK_LOG" '--- Julien task review ---' || return 1
          assert_not_contains "$MOCK_LOG" "Source: $retained" || return 1
        fi
        assert_contains "$MOCK_LOG" 'recovery-2' || return 1
        assert_equals "$(cksum "$retained")" "$retained_hash" || return 1
        assert_output_contains "$(sed -E 's/ \[[0-9]{2}:[0-9]{2}:[0-9]{2}\]//' <<<"$output")" 'Clover session started: claude (model: subsequent-clover, reasoning effort: medium)' || return 1
        ;;
      commit-failure)
        if output=$(env HOME="$TEST_HOME" MOCK_GIT_FAIL_PHASE=commit MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" \
            "$LEMURS" mort "$scenario" --max-retries 0 2>&1); then
          fail 'failed commit completed schema-5 task'; return 1
        fi
        grep -rq 'Commit failed; task remains in review.' "$TEST_REPO/.lemurs/plans/$scenario/reviews" || { fail "$output"; return 1; }
        assert_not_contains "$TEST_REPO/.lemurs/plans/$scenario/plan.md" 'T001 [done]' || return 1
        ;;
      approve)
        output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort "$scenario" 2>&1) || { fail "$output"; return 1; }
        assert_output_contains "$output" 'Clover session started [' || return 1
        assert_contains "$TEST_REPO/.lemurs/plans/$scenario/plan.md" 'status: completed' || return 1
        ;;
      disagree)
        if output=$(env HOME="$TEST_HOME" MOCK_CLOVER_REVIEW=revise MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort "$scenario" --max-retries 0 2>&1); then
          fail 'one reviewer completed the task'; return 1
        fi
        assert_output_contains "$output" 'Julien review outcome: approve' || return 1
        assert_output_contains "$output" 'Clover review outcome: revise' || return 1
        assert_not_contains "$TEST_REPO/.lemurs/plans/$scenario/plan.md" 'T001 [done]' || return 1
        ;;
      replan)
        # Autonomous replanning must not interpret a leftover interactive input candidate.
        printf '%s\n' '{"format":1,"revision":"stale","files":[]}' >"$TEST_REPO/.lemurs/plans/$scenario/revision-inputs.json"
        output=$(env HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_STATE_DIR="$TEST_HOME/replan-state" MOCK_REVIEW_SEQUENCE=replan,approve \
          "$LEMURS" mort "$scenario" 2>&1) || { fail "$output"; return 1; }
        assert_equals "$(grep -Fc -- '--- Julien task review ---' "$MOCK_LOG")" 2 || return 1
        assert_contains "$TEST_REPO/.lemurs/plans/$scenario/plan.md" 'status: completed' || return 1
        ;;
    esac
  done
)

test_reviewer_evidence_handoff() (
  export MOCK_REVIEW_HANDOFF_CHECK="$PROJECT_DIR/tests/reviewer_evidence.py"
  export HANDOFF_PROVIDER=$1
  test_schema5_approval_gate "$2"
)

test_draft_delivery_recovery() (
  local output
  new_repo draft-recovery
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan feature || return 1
  printf '%s\n' unrelated >unrelated.txt
  if output=$(HOME="$TEST_HOME" "$LEMURS" mort feature 2>&1); then
    fail 'dirty delivery started'; return 1
  fi
  assert_output_contains "$output" 'new delivery requires a clean working tree' || return 1
  assert_equals "$(git branch --show-current)" master || return 1
  git diff --cached --quiet || return 1
  rm unrelated.txt
  if output=$(env HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_GH_LOST_CREATE=1 "$LEMURS" mort feature 2>&1); then
    fail 'lost response fixture unexpectedly succeeded'; return 1
  fi
  assert_output_contains "$output" 'lost create response' || return 1
  case "$output" in *'Run summary: completed'*) fail 'premature completion'; return 1 ;; esac
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Author draft ready:' || return 1
  assert_delivery_completion "$output" || return 1
  assert_not_contains "$MOCK_LOG" '--- Clover compact history review ---' || return 1
  assert_not_contains "$MOCK_LOG" '--- Selected task ---' || return 1
  python3 - "$TEST_REPO" "$TEST_HOME" <<'PYDRAFT'
import json, subprocess, sys
from pathlib import Path
root, home = map(Path, sys.argv[1:])
state = json.loads((root / '.lemurs/plans/feature/delivery.json').read_text())
remote = json.loads((home / 'mock-github.json').read_text())
assert len(remote['prs']) == 1 and remote['prs'][0]['isDraft']
assert state['stage'] == 'author-review'
def git(*args): return subprocess.check_output(['git', '-C', str(root), *args], text=True).strip()
assert git('branch', '--show-current') == state['branches']['draft']
assert git('rev-parse', state['branches']['work'] + '^{tree}') == git('rev-parse', 'HEAD^{tree}') == state['accepted']['tree']
assert git('rev-list', '--count', state['start'] + '..HEAD') == '1'
assert '## Goal' in remote['prs'][0]['body']
assert 'Commit reading order:' not in remote['prs'][0]['body']
PYDRAFT
)

test_final_context_limit() (
  local role=$1 mode=$2 output fixture
  new_repo "final-context-$role-$mode"
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  fixture="$TEST_HOME/size-error"
  if [ "$mode" = 1 ]; then
    printf '%s\n' 'ERROR: Your input exceeds the context window of this model.' 'Request id: full-size-diagnostic' >"$fixture"
  else
    printf '%s\n' '{"type":"turn.failed","error":{"code":"input_too_large","message":"Request id: full-size-diagnostic"}}' >"$fixture"
  fi
  if output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_SIZE_ROLE="$role" MOCK_SIZE_ERROR="$fixture" MOCK_SIZE_STDERR="$mode" "$LEMURS" mort feature --max-retries 2 2>&1); then
    fail 'size rejection published'; return 1
  fi
  assert_output_contains "$output" full-size-diagnostic || return 1
  assert_contains .lemurs/plans/feature/plan.md '### T001 [done]' || return 1
  python3 - "$role" <<'PYSIZE' || return 1
import json, sys
from pathlib import Path
plan = Path('.lemurs/plans/feature')
state = json.loads((plan / 'delivery.json').read_text())
assert not state['prs']
reports = [p.read_text() for p in (plan / 'reviews').glob('*.md') if p.read_text().startswith('# ' + sys.argv[1] + ' final review')]
assert len(reports) == 1, reports
assert 'full-size-diagnostic' in reports[0] and '## Outcome\n\nescalate' in reports[0]
assert not (plan / 'history/completion.md').exists()
PYSIZE
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" "$LEMURS" mort feature --max-retries 2 2>&1) || { fail "$output"; return 1; }
  assert_not_contains "$MOCK_LOG" 'Work only on feature T001' || return 1
  assert_contains .lemurs/plans/feature/plan.md 'status: completed' || return 1
)

test_mort_context_limit() (
  local provider=$1 output fixture diagnostic mode=0
  new_repo "mort-context-$provider"
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent "$provider" >/dev/null || return 1
  fixture="$TEST_HOME/size-error"
  if [ "$provider" = claude ]; then
    diagnostic="Prompt is too long: 250000 tokens"
    printf '{"type":"assistant","error":"invalid_request","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$diagnostic" >"$fixture"
  else
    diagnostic="input_too_large: Expected a string with maximum length 1048576, but got a string with length 2129788 instead."
    printf '%s\n' "$diagnostic" >"$fixture"
    mode=1
  fi
  if output=$(HOME="$TEST_HOME" MOCK_SIZE_ROLE=Mort MOCK_SIZE_ERROR="$fixture" MOCK_SIZE_STDERR="$mode" "$LEMURS" mort feature --max-retries 2 2>&1); then
    fail 'Mort accepted rejected input'; return 1
  fi
  assert_equals "$(printf '%s' "$output" | grep -c 'Mort session started')" 1 || return 1
  assert_contains .lemurs/plans/feature/runs/*-T001.md "$diagnostic" || return 1
  assert_contains .lemurs/plans/feature/plan.md '### T001 [pending]' || return 1
  assert_not_contains "$MOCK_LOG" '--- Julien blocker review ---' || return 1
  python3 -c 'import json; s=json.load(open(".lemurs/plans/feature/tdd.json")); assert not any(s["budgets"].values()) and not s.get("inflight") and not s.get("pending_recovery"), s' || return 1
  HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature --max-retries 0 >/dev/null || return 1
  assert_contains .lemurs/plans/feature/plan.md 'status: completed'
)

test_history_context_limit() (
  local provider=$1 output
  new_repo "history-context-$provider"
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  HOME="$TEST_HOME" "$LEMURS" config set clover-agent "$provider" >/dev/null || return 1
  local fixture="$TEST_HOME/context-error.jsonl"
  if [ "$provider" = claude ]; then
    printf '%s\n' '{"type":"assistant","error":"invalid_request","message":{"content":[{"type":"text","text":"Prompt is too long: 250000 tokens"}]}}' >"$fixture"
  else
    printf '%s\n' '{"type":"turn.failed","error":{"code":"context_length_exceeded","message":"Input exceeds the context window: 250000 tokens"}}' >"$fixture"
  fi
  if output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_HISTORY_ERROR="$fixture" "$LEMURS" mort feature 2>&1); then
    fail 'context rejection published'; return 1
  fi
  assert_output_contains "$output" '250000 tokens' || return 1
  assert_not_contains "$MOCK_LOG" '--- Logical commit grouping adjustment ---' || return 1
  case "$output" in *'four valid PR summary'*|*'Delivery preparation attempt 2.'*) fail "$output"; return 1 ;; esac
  python3 - <<'PYC' || return 1
import json
from pathlib import Path
state = json.loads(Path('.lemurs/plans/feature/delivery.json').read_text())
assert not state['prs'] and state['preparation']['complete']
reports = [p.read_text() for p in Path('.lemurs/plans/feature/reviews').glob('*.md') if p.read_text().startswith('# Clover history review')]
assert len(reports) == 1 and '250000 tokens' in reports[0] and '## Outcome\n\nescalate' in reports[0]
Path('.lemurs/retained-preparation.json').write_text(json.dumps(state['preparation']))
PYC
  # Resume must reuse both the worktree and completed verification records.
  rm -f "$fixture"
  output=$(HOME="$TEST_HOME" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  python3 - <<'PYC' || return 1
import json
from pathlib import Path
before = json.loads(Path('.lemurs/retained-preparation.json').read_text())
state = json.loads(Path('.lemurs/plans/feature/delivery.json').read_text())
after = next(p for p in state['preparations'] if p['path'] == before['path'])
assert before['path'] == after['path'] and before['verified'] == after['verified']
PYC
)

test_pr_summary_retry() (
  local output oversized
  new_repo pr-summary-retry
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  oversized=$(python3 -c 'print("word " * 151)')
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_STATE_DIR="$TEST_HOME/summary-sequence" \
    MOCK_PR_GOAL_SEQUENCE=",$oversized,Complete feature goal." "$LEMURS" mort feature --max-retries 2 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'PR summary exceeds 150 words: 1' || return 1
  assert_contains "$MOCK_LOG" 'History review needs four valid PR summary fields totaling at most 150 words. PR summary exceeds 150 words: 1' || return 1
  assert_not_contains "$MOCK_LOG" '--- Logical commit grouping adjustment ---' || return 1
  python3 - "$TEST_HOME/mock-github.json" <<'PYSUMMARY' || return 1
import json, pathlib
import sys
body = json.loads(pathlib.Path(sys.argv[1]).read_text())['prs'][0]['body']
assert '## Goal\n\nComplete feature goal.' in body
assert '## Solution' in body and '## Validation' in body
assert all(text not in body for text in ('## Limitations', 'Acceptance Criteria', 'reading order', 'final tree'))
reports = list(pathlib.Path('.lemurs/plans/feature/reviews').glob('*.md'))
history = [p for p in reports if p.read_text().startswith('# Clover history review')]
assert len(history) == 3
assert sum('## Outcome\n\nretry' in p.read_text() for p in history) == 2
assert all('LEMURS_PR_GOAL:' not in p.read_text() for p in reports if p not in history)
PYSUMMARY
)

test_clover_preflight() (
  new_repo clover-preflight
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan preflight 2026-09-28T10:00:00Z
  local output key value
  cp .lemurs/config "$TEST_HOME/config"
  for key in missing agent model reasoning_effort; do
    cp "$TEST_HOME/config" .lemurs/config
    case "$key" in
      missing) sed '/^clover_agent=/d' .lemurs/config >"$TEST_HOME/invalid" ;;
      *)
        case "$key" in model) value='' ;; *) value=unsupported ;; esac
        sed "s/^clover_$key=.*/clover_$key=$value/" .lemurs/config >"$TEST_HOME/invalid"
        ;;
    esac
    cp "$TEST_HOME/invalid" .lemurs/config
    : >"$MOCK_LOG"
    if output=$(HOME="$TEST_HOME" "$LEMURS" mort preflight 2>&1); then
      fail "invalid Clover $key started Mort"; return 1
    fi
    assert_output_contains "$output" 'clover_' || return 1
    [ ! -s "$MOCK_LOG" ] || fail 'preflight launched a provider' || return 1
  done
  # Direct Maurice remains independent of Clover.
  HOME="$TEST_HOME" "$LEMURS" config set maurice-model maurice/override >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-reasoning-effort low >/dev/null || return 1
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new independent >/dev/null || return 1
)

test_clover_config() (
  new_repo clover-config
  cd "$TEST_REPO" || return 1
  local output key value
  output=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
  assert_output_contains "$output" 'clover_agent=unconfigured (unconfigured)' || return 1
  assert_output_contains "$output" 'clover_model=default (default)' || return 1
  assert_output_contains "$output" 'clover_reasoning_effort=default (default)' || return 1
  for key in agent model reasoning_effort; do
    case "$key" in agent) value=claude ;; model) value=claude-opus-5-5 ;; *) value=medium ;; esac
    HOME="$TEST_HOME" "$LEMURS" config --global set "clover-${key//_/-}" "$value" >/dev/null || return 1
    assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config --global get "clover_$key")" "$value" || return 1
    output=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
    assert_output_contains "$output" "clover_$key=$value (global)" || return 1
  done
  HOME="$TEST_HOME" "$LEMURS" init >/dev/null || return 1
  for key in agent model reasoning_effort; do
    value=$(HOME="$TEST_HOME" "$LEMURS" config --global get "clover_$key") || return 1
    assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get "clover-${key//_/-}")" "$value" || return 1
    output=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
    assert_output_contains "$output" "clover_$key=$value (project)" || return 1
  done
  HOME="$TEST_HOME" "$LEMURS" config --global set clover-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set clover-model custom/model >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set clover-reasoning-effort high >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" init >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" init >/dev/null || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get clover_agent)" claude || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get clover_model)" custom/model || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get clover_reasoning_effort)" high || return 1
  for key in agent model reasoning-effort; do
    case "$key" in model) value=$'bad\nmodel' ;; *) value=unsupported ;; esac
    if HOME="$TEST_HOME" "$LEMURS" config set "clover-$key" "$value" >/dev/null 2>&1; then
      fail "invalid Clover $key accepted"; return 1
    fi
  done
  if HOME="$TEST_HOME" "$LEMURS" init --clover-model '' >/dev/null 2>&1; then return 1; fi
  if HOME="$TEST_HOME" "$LEMURS" init --clover-reasoning-effort invalid >/dev/null 2>&1; then return 1; fi
  output=$(HOME="$TEST_HOME" "$LEMURS" init --help) || return 1
  assert_output_not_contains "$output" '--clover-model' || return 1
  assert_output_not_contains "$output" '--clover-reasoning-effort' || return 1
  output=$(HOME="$TEST_HOME" "$LEMURS" config --help) || return 1
  assert_output_contains "$output" 'clover_agent, clover-agent' || return 1
)

test_clover_mixed_providers() (
  local provider julien output
  for provider in claude codex; do
    new_repo "clover-mixed-$provider"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    if [ "$provider" = claude ]; then julien=codex; else julien=claude; fi
    HOME="$TEST_HOME" "$LEMURS" config set clover-agent "$provider" >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set clover-model clover/custom >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set clover-reasoning-effort medium >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set julien-agent "$julien" >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set julien-model julien/custom >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set julien-reasoning-effort high >/dev/null || return 1
    printf 'CODEX_REPO_GUIDANCE\n' >AGENTS.md
    printf 'CLAUDE_REPO_GUIDANCE\n' >CLAUDE.md
    git add AGENTS.md CLAUDE.md && git commit -qm guidance || return 1
    write_active_plan mixed 2026-09-28T10:00:00Z
    : >"$MOCK_LOG"
    HOME="$TEST_HOME" "$LEMURS" config set mort-model mort/override >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort low >/dev/null || return 1
    output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort mixed 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$(sed -E 's/ \[[0-9]{2}:[0-9]{2}:[0-9]{2}\]//' <<<"$output")" "Clover session started: $provider (model: clover/custom, reasoning effort: medium)" || return 1
    python3 - "$MOCK_LOG" "$TEST_REPO/.lemurs/plans/mixed/reviews" "$provider" "$julien" <<'CHECK' || return 1
import re, sys
from pathlib import Path
seen = set()
for launch in re.split(r'^PROVIDER=', Path(sys.argv[1]).read_text(), flags=re.M):
    match = re.search(r'--- (Clover|Julien) (task|final goal|compact history) review ---', launch)
    if not match:
        continue
    role, kind = match.groups()
    kind = kind.replace('final goal', 'final')
    provider = sys.argv[3] if role == 'Clover' else sys.argv[4]
    effort = 'medium' if role == 'Clover' else 'high'
    args = launch.splitlines()[1]
    assert launch.startswith(provider + '\n'), launch[:200]
    assert '--model ' + role.lower() + '/custom' in args, args
    assert ('--effort ' + effort if provider == 'claude' else 'model_reasoning_effort=' + effort) in args, args
    assert ('CLAUDE_REPO_GUIDANCE' if provider == 'claude' else 'CODEX_REPO_GUIDANCE') in launch
    assert 'mort/override' not in args
    seen.add((role, kind))
assert {('Clover', 'task'), ('Clover', 'final'), ('Clover', 'compact history'), ('Julien', 'task'), ('Julien', 'final')} <= seen, seen
reports = set()
for path in Path(sys.argv[2]).glob('*.md'):
    body = path.read_text()
    role = body.split()[1]
    if role == 'Lemurs':
        assert 'see individual reports in Evidence' in body
        assert '- Agent:' not in body
    elif role in ('Clover', 'Julien'):
        provider = sys.argv[3] if role == 'Clover' else sys.argv[4]
        effort = 'medium' if role == 'Clover' else 'high'
        assert f'- Agent: `{provider}`' in body
        assert f'- Model: `{role.lower()}/custom`' in body
        assert f'- Reasoning effort: `{effort}`' in body
        reports.add((role, body.split()[2]))
assert {('Clover', 'task'), ('Clover', 'final'), ('Clover', 'history')} <= reports, reports
CHECK

  done
)

test_clover_role_foundation() (
  new_repo clover
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  write_active_plan clover 2026-09-28T10:00:00Z
  local output
  output=$(HOME="$TEST_HOME" "$LEMURS" mort clover 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Clover session started [' || return 1
  assert_contains "$MOCK_LOG" 'Lemurs clover instructions' || return 1
  assert_contains "$MOCK_LOG" 'Personal style preferences' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/clover/plan.md" 'status: completed' || return 1
  grep -rq '# Clover task review' "$TEST_REPO/.lemurs/plans/clover/reviews" || return 1
  write_active_plan clover-mutation 2026-09-28T10:00:00Z
  if output=$(env HOME="$TEST_HOME" MOCK_CLOVER_FILE="$TEST_REPO/source.txt" \
      "$LEMURS" mort clover-mutation 2>&1); then
    fail 'Clover mutation was accepted'; return 1
  fi
  assert_output_contains "$output" 'Protected repository or Lemurs control state changed during Clover review' || return 1
  assert_not_contains "$TEST_REPO/.lemurs/plans/clover-mutation/plan.md" 'status: completed'
)

feedback_terminal() {
  python3 "$PROJECT_DIR/tests/feedback-terminal.py" "$@"
}

test_pr_review() (
  local provider scenario output before branch
  for provider in "$1"; do
    new_repo "pr-review-$provider"
    cd "$TEST_REPO" || return 1
    init_repo && activate_plan feature || return 1
    HOME="$TEST_HOME" "$LEMURS" config set maurice-agent "$provider" >/dev/null || return 1
    HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature >/dev/null 2>&1 || return 1
    before=$(git rev-parse HEAD)
    for arguments in '--interactive' '--fix --interactive' '--handoff --interactive' '--review --fix' '--review --handoff' '--review'; do
      if HOME="$TEST_HOME" "$LEMURS" pr --latest $arguments </dev/null >/dev/null 2>&1; then fail "accepted invalid arguments $arguments"; return 1; fi
    done
    git switch -q master || return 1
    branch=$(git branch --show-current)
    for scenario in none unfinished abandon approved; do
      : >"$MOCK_LOG"
      output=$(HOME="$TEST_HOME" MOCK_PR_REVIEW_KNOWLEDGE=1 MOCK_PR_REVIEW_OUTCOME="$scenario" feedback_terminal eof "$LEMURS" pr --latest --review 2>&1) || { fail "$output"; return 1; }
      assert_equals "$(git branch --show-current)" "$branch" || return 1
      assert_contains "$MOCK_LOG" '--- PR review meeting ---' || return 1
      assert_not_contains "$MOCK_LOG" '--- Selected task ---' || return 1
      assert_not_contains "$MOCK_LOG" '--- Julien feedback planning review ---' || return 1
      assert_output_not_contains "$output" 'Continue autonomously' || return 1
      python3 - "$scenario" <<'PYRECORD' || return 1
import json, pathlib, sys
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert not s['rounds'], s['rounds']
assert s['pr_review']['status'] == {'none': 'closed', 'abandon': 'abandoned'}.get(sys.argv[1], sys.argv[1])
assert pathlib.Path(s['pr_review']['directory'], 'summary.md').exists()
PYRECORD
      if [ "$scenario" = unfinished ]; then
        if HOME="$TEST_HOME" "$LEMURS" pr feature --fix >/dev/null 2>&1; then fail 'unfinished proposal executed'; return 1; fi
        if HOME="$TEST_HOME" "$LEMURS" pr feature --handoff >/dev/null 2>&1; then fail 'unfinished proposal handed off'; return 1; fi
      fi
    done
    for order in before after; do
      local review_ready="$TEST_HOME/review-$order-ready" review_release="$TEST_HOME/review-$order-release"
      local planning_ready="$TEST_HOME/planning-$order-ready" planning_release="$TEST_HOME/planning-$order-release"
      local review_pid="" planning_pid=""
      pr_review_cleanup() {
        : >"$review_release"
        : >"$planning_release"
        [ -z "$review_pid" ] || wait "$review_pid" 2>/dev/null || true
        [ -z "$planning_pid" ] || wait "$planning_pid" 2>/dev/null || true
      }
      trap pr_review_cleanup EXIT
      : >"$MOCK_LOG"
      for participant in $( [ "$order" = before ] && echo 'planning review' || echo 'review planning' ); do
        if [ "$participant" = planning ]; then
          env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_WAIT_ROLE=maurice \
            MOCK_READY_FILE="$planning_ready" MOCK_RELEASE_FILE="$planning_release" \
            "$LEMURS" maurice --new "unrelated-$order" >"$TEST_HOME/planning-output" 2>&1 &
          planning_pid=$!
          wait_for_file "$planning_ready" || return 1
        else
          HOME="$TEST_HOME" MOCK_PR_REVIEW_INSTRUCTIONS="Deferred wording $order" MOCK_WAIT_ROLE=pr-review MOCK_READY_FILE="$review_ready" MOCK_RELEASE_FILE="$review_release" \
            feedback_terminal no "$LEMURS" pr feature --review >"$TEST_HOME/review-output" 2>&1 &
          review_pid=$!
          wait_for_file "$review_ready" || return 1
        fi
      done
      if output=$(HOME="$TEST_HOME" "$LEMURS" mort feature 2>&1); then fail 'execution overlapped PR review'; return 1; fi
      assert_output_contains "$output" 'state is locked by another Lemurs process' || return 1
      if output=$(HOME="$TEST_HOME" "$LEMURS" maurice feature 2>&1); then fail 'same-delivery meeting overlapped PR review'; return 1; fi
      assert_output_contains "$output" "plan 'feature' is locked by another Lemurs process" || return 1
      : >"$planning_release"
      wait "$planning_pid" || { cat "$TEST_HOME/planning-output"; return 1; }
      planning_pid=""
      : >"$review_release"
      wait "$review_pid" || { cat "$TEST_HOME/review-output"; return 1; }
      review_pid=""
      trap - EXIT
      assert_contains ".lemurs/plans/unrelated-$order/plan.md" 'status: draft' || return 1
      assert_not_contains "$MOCK_LOG" '--- Selected task ---' || return 1
      python3 - <<'PYOVERLAP' || return 1
import json, pathlib
state = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert state['pr_review']['status'] == 'approved'
assert not state['rounds']
assert pathlib.Path(state['pr_review']['directory'], 'summary.md').is_file()
assert not pathlib.Path('.lemurs/.lock').exists()
assert not list(pathlib.Path('.lemurs/.locks/plans').iterdir())
PYOVERLAP
    done
    assert_equals "$(cat .lemurs/instructions.md)" "Deferred wording after" || return 1
    : >"$MOCK_LOG"
    # An unusable first review repeats the review; Maurice has no finding to plan from.
    output=$(HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/feedback-review-state" MOCK_PREREQUISITE_SEQUENCE=malformed,approve \
      MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT=corrected "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
    assert_not_contains "$MOCK_LOG" '--- GitHub correction planning ---' || return 1
    assert_equals "$(grep -c -- '--- Julien feedback planning review ---' "$MOCK_LOG")" 2 || return 1
    # Julien reviews the approved proposal, not the provisional draft plan.md still holds.
    python3 - "$MOCK_LOG" <<'PYCANDIDATE' || return 1
import pathlib, sys
review = pathlib.Path(sys.argv[1]).read_text().split('--- Julien feedback planning review ---', 1)[1].split('LEMURS_REVIEW:', 1)[0]
assert 'Describe this group’s requested fixes' not in review and 'Address submitted review feedback' not in review, review
assert 'Corrective plan candidate under review: ' in review and 'Clarify feature behavior' in review, review
PYCANDIDATE
    assert_output_contains "$output" 'Reviewed corrections pushed:' || return 1
    git merge-base --is-ancestor "$before" HEAD || return 1
    # Assess the corrected head, then approve a contract revision through the same pipeline.
    output=$(HOME="$TEST_HOME" MOCK_PR_REVIEW_SCOPE=1 MOCK_PR_REVIEW_INSTRUCTIONS='Immediate wording' TERMINAL_CHECK_MAURICE_RELEASE=1 MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT=clarified feedback_terminal yes "$LEMURS" pr feature --review 2>&1) || { fail "$output"; return 1; }
    assert_equals "$(cat .lemurs/instructions.md)" 'Immediate wording' || return 1
    assert_output_contains "$output" 'Reviewed corrections pushed:' || return 1
    output=$(HOME="$TEST_HOME" MOCK_PR_REVIEW_DEFECT=linked-approval feedback_terminal no "$LEMURS" pr feature --review 2>&1) && { fail "accepted linked correction approval tampering: $output"; return 1; }
    assert_output_contains "$output" 'accepted review evidence changed' || return 1
    [ ! -e .lemurs/.lock ] && [ ! -e .lemurs/.locks/plans/feature ] || return 1
    HOME="$TEST_HOME" python3 - <<'PYRESTORE' || return 1
import os, pathlib
backup = pathlib.Path(os.environ['HOME'])
report = pathlib.Path((backup / 'report-path').read_text())
report.write_bytes((backup / 'report-backup').read_bytes())
report.chmod(int((backup / 'report-mode').read_text()))
PYRESTORE
    if [ "$provider" = codex ]; then
      python3 - "$TEST_HOME/mock-github.json" <<'PYNONACTION' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text())
s['feedback']['issues/1/comments'] = [[{'id': 19, 'body': 'Already addressed, thank you', 'user': {'login': 'author', 'type': 'User'}}]]
p.write_text(json.dumps(s))
PYNONACTION
      output=$(HOME="$TEST_HOME" MOCK_PR_REVIEW_OUTCOME=none feedback_terminal no "$LEMURS" pr feature --review 2>&1) || { fail "$output"; return 1; }
      : >"$MOCK_LOG"
      output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
      assert_contains "$MOCK_LOG" '--- Julien feedback planning review ---' || return 1
      assert_not_contains "$MOCK_LOG" '--- Selected task ---' || return 1
      output=$(HOME="$TEST_HOME" MOCK_GH_CI_SUCCESS=1 "$LEMURS" pr feature --handoff 2>&1) || { fail "$output"; return 1; }
      output=$(HOME="$TEST_HOME" feedback_terminal no "$LEMURS" pr feature --review 2>&1) || { fail "$output"; return 1; }
      python3 - <<'PYCOLLEAGUE' || return 1
import json, pathlib
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert s['pr_review']['inputs']['number'] == s['prs']['colleague']['number']
assert s['pr_review']['inputs']['source']['head'] == s['prs']['colleague']['headRefOid']
PYCOLLEAGUE
      output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT=colleague "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
      assert_output_contains "$output" 'Reviewed corrections pushed:' || return 1
      output=$(HOME="$TEST_HOME" MOCK_PR_REVIEW_INSTRUCTIONS='Explicitly requested private convention.' MOCK_PR_REVIEW_OUTCOME=none feedback_terminal yes "$LEMURS" pr feature --review 2>&1) || { fail "$output"; return 1; }
      assert_contains .lemurs/instructions.md 'Explicitly requested private convention.' || return 1
    fi
    assert_contains .lemurs/knowledge.md 'Verified: feature.txt records feature behavior.' || return 1
    for scenario in failure malformed questions symlink signal source control; do
      local defect=$scenario provider_exit=0
      [ "$scenario" != failure ] || { defect=""; provider_exit=1; }
      output=$(HOME="$TEST_HOME" MOCK_PR_REVIEW_DEFECT="$defect" MOCK_PR_REVIEW_EXIT="$provider_exit" feedback_terminal no "$LEMURS" pr feature --review 2>&1) && { fail "accepted failed review $scenario"; return 1; }
      assert_output_not_contains "$output" 'Continue autonomously' || return 1
      [ ! -e .lemurs/.lock ] || return 1
      if [ "$scenario" = symlink ]; then
        python3 - <<'PYSYMLINK' || return 1
import json, pathlib
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
p = pathlib.Path(s['pr_review']['directory']) / 'candidate/result.json'
p.unlink(); p.write_text('{}')
PYSYMLINK
      fi
      # Source/control tampering is intentionally retained; stop this disposable fixture.
      [ "$scenario" != control ] || break
    done
  done
)

test_handoff_ci_wait() (
  local output status scenario expected elapsed logs branch
  new_repo handoff-ci
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature >/dev/null 2>&1 || return 1
  if HOME="$TEST_HOME" MOCK_GH_CI_FAILURE=1 "$LEMURS" pr feature --handoff >"$TEST_HOME/setup.out" 2>&1; then return 1; fi
  branch=$(git branch --show-current)
  cp -R .lemurs "$TEST_HOME/baseline"
  cp "$TEST_HOME/mock-github.json" "$TEST_HOME/github-baseline"
  for scenario in transition absent deadline pending final-pending final-absent ready failure-first failure-last final-failure head state author-state reset interrupt; do
    printf '  handoff: %s\n' "$scenario"
    git switch -q "$branch" || return 1
    rm -rf .lemurs
    cp -R "$TEST_HOME/baseline" .lemurs
    cp "$TEST_HOME/github-baseline" "$TEST_HOME/mock-github.json"
    # Successful handoff removes its prepared worktree; restore the fixture registration too.
    python3 - <<'PYPREP' || return 1
import json, pathlib, shutil, subprocess
prep = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())['preparation']
directory = pathlib.Path(prep['path'])
if not (directory / '.git').exists() or not pathlib.Path((directory / '.git').read_text().strip().removeprefix('gitdir: ')).exists():
    shutil.rmtree(directory, ignore_errors=True)
    subprocess.run(['git', 'worktree', 'prune'], check=True)
    subprocess.run(['git', 'worktree', 'add', '--quiet', '--detach', str(directory), prep['head']], check=True)
PYPREP
    setup_quota_clock
    python3 - "$TEST_HOME/mock-github.json" "$scenario" <<'PYCI' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text()); case = sys.argv[2]
passed = {'statusCheckRollup': [{'name': 'test', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}]}
pending = {'statusCheckRollup': [{'name': 'test', 'status': 'IN_PROGRESS', 'conclusion': ''}]}
failed = {'name': 'failed', 'status': 'COMPLETED', 'conclusion': 'FAILURE'}
absent = {'statusCheckRollup': []}
s['prs'][1].update(passed)
sequences = {
    'transition': [absent, absent, pending, passed, passed],
    'absent': [absent], 'deadline': [absent],
    'pending': [pending] * 10 + [passed, passed],
    'final-pending': [passed, pending, passed, passed],
    'final-absent': [passed, absent, passed, passed],
    'failure-first': [{'statusCheckRollup': [failed] + pending['statusCheckRollup']}],
    'failure-last': [{'statusCheckRollup': pending['statusCheckRollup'] + [failed]}],
    'final-failure': [passed, {'statusCheckRollup': [failed]}],
    'head': [passed, dict(passed, headRefOid='changed')],
    'state': [passed, dict(passed, state='MERGED')],
    'reset': [absent] * 16 + [pending] + [absent] * 18,
    'interrupt': [pending],
}
s['ci_sequence'] = sequences.get(case, [])
if case == 'ready':
    s['prs'][1].update(absent)
    s['on_ready'] = passed
if case == 'deadline': s['ci_after'] = {'seconds': 120, 'checks': passed['statusCheckRollup']}
if case == 'author-state': s['prs'][0]['state'] = 'MERGED'
p.write_text(json.dumps(s))
PYCI
    status=0
    if [ "$scenario" = interrupt ]; then
      (
        for attempt in $(seq 1 400); do
          if [ -e "$TEST_HOME/sleep-ready" ]; then
            kill -INT "$(cat "$TEST_HOME/handoff-pid")"
            exit
          fi
          /bin/sleep 0.05
        done
        kill -TERM "$(cat "$TEST_HOME/handoff-pid")"
        exit 1
      ) &
      local signal_pid=$!
      bash -c 'printf "%s\n" "$$" >"$1"; shift; exec "$@"' signal-launcher "$TEST_HOME/handoff-pid" \
        env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" QUOTA_SLEEP_READY="$TEST_HOME/sleep-ready" QUOTA_SLEEP_RELEASE="$TEST_HOME/sleep-release" \
        "$LEMURS" pr feature --handoff >"$TEST_HOME/ci.out" 2>&1 || status=$?
      wait "$signal_pid" || { fail 'handoff never slept'; return 1; }
      local sleep_pid
      sleep_pid=$(sed -n 's/^SLEEP_PID=//p' "$QUOTA_SLEEP_LOG")
      ! kill -0 "$sleep_pid" 2>/dev/null || { fail 'handoff leaked sleep'; return 1; }
    else
      env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" "$LEMURS" pr feature --handoff >"$TEST_HOME/ci.out" 2>&1 || status=$?
    fi
    output=$(cat "$TEST_HOME/ci.out")
    expected=0; elapsed=0; logs=0
    case "$scenario" in
      transition) elapsed=30; logs=2 ;;
      absent) expected=4; elapsed=120; logs=2 ;;
      deadline) elapsed=120; logs=2 ;;
      pending) elapsed=150; logs=3 ;;
      final-pending|final-absent) elapsed=15; logs=1 ;;
      failure-*|final-failure|head|state|author-state) expected=5 ;;
      reset) expected=4; elapsed=255; logs=5 ;;
      interrupt) expected=130; logs=1 ;;
    esac
    assert_equals "$status" "$expected" || { fail "$output"; return 1; }
    assert_equals "$(cat "$QUOTA_CLOCK")" "$((1800000000 + elapsed))" || { fail "$output"; return 1; }
    assert_equals "$(grep -c 'Waiting for CI (' "$TEST_HOME/ci.out" || true)" "$logs" || return 1
    if [ "$scenario" != interrupt ]; then
      assert_equals "$(grep -c '^SLEEP=' "$QUOTA_SLEEP_LOG" || true)" "$((elapsed / 15))" || return 1
    fi
    ! grep '^SLEEP=' "$QUOTA_SLEEP_LOG" | grep -v '^SLEEP=15$' || return 1
    [ ! -d .lemurs/.lock ] && [ ! -d .lemurs/.locks/plans/feature ] || { fail 'handoff leaked locks'; return 1; }
    python3 - "$TEST_HOME/mock-github.json" "$expected" "$scenario" <<'PYASSERT' || return 1
import json, pathlib, sys
remote = json.loads(pathlib.Path(sys.argv[1]).read_text())
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert len(remote['prs']) == 2
if sys.argv[2] == '0':
    assert s['stage'] == 'colleague-review' and s['ci']['result'] == 'passed'
    assert remote['prs'][0]['state'] == 'CLOSED'
else:
    assert s['stage'] == 'colleague-preparation'
    assert remote['prs'][0]['state'] == ('MERGED' if sys.argv[3] == 'author-state' else 'OPEN')
if 'failure' in sys.argv[3]: assert 'CI failed:' in s['ci']['result']
if sys.argv[3] in ('head', 'state'): assert 'PR head or state changed' in s['ci']['result']
for pr in remote['prs']: assert pr['body'].count('Related ') <= 1
PYASSERT
    if [ "$scenario" = absent ]; then
      assert_output_contains "$output" 'pr feature --handoff' || return 1
      # A retry starts a fresh absence window, then recovers without duplicate PRs.
      status=0
      HOME="$TEST_HOME" PATH="$quota_bin:$PATH" "$LEMURS" pr feature --handoff >"$TEST_HOME/retry.out" 2>&1 || status=$?
      assert_equals "$status" 4 && assert_equals "$(cat "$QUOTA_CLOCK")" 1800000240 || return 1
      python3 - "$TEST_HOME/mock-github.json" <<'PYRETRY' || return 1
import json, pathlib, sys
p=pathlib.Path(sys.argv[1]); s=json.loads(p.read_text())
s['prs'][1]['statusCheckRollup']=[{'name':'test','status':'COMPLETED','conclusion':'SUCCESS'}]
p.write_text(json.dumps(s))
PYRETRY
      HOME="$TEST_HOME" PATH="$quota_bin:$PATH" "$LEMURS" pr feature --handoff >"$TEST_HOME/retry.out" 2>&1 || return 1
    fi
  done
)

# clover_reviews=final: tasks need Julien alone; Clover still reviews the complete goal.
test_clover_final_only() (
  new_repo clover-final-only
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  local status=0 output plan=.lemurs/plans/feature
  HOME="$TEST_HOME" "$LEMURS" config set clover-reviews sometimes >/dev/null 2>&1 || status=$?
  [ "$status" -ne 0 ] || { fail 'accepted an unknown clover_reviews value'; return 1; }
  status=0
  HOME="$TEST_HOME" "$LEMURS" config --global set clover-reviews final >/dev/null 2>&1 || status=$?
  [ "$status" -ne 0 ] || { fail 'clover_reviews is not project-only'; return 1; }
  assert_output_contains "$(HOME="$TEST_HOME" "$LEMURS" config)" 'clover_reviews=tasks (default)' || return 1
  HOME="$TEST_HOME" "$LEMURS" config set clover-reviews final >/dev/null || return 1
  assert_output_contains "$(HOME="$TEST_HOME" "$LEMURS" config)" 'clover_reviews=final (project)' || return 1
  activate_plan feature 2 || return 1
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/application" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  assert_contains "$plan/plan.md" 'T002 [done]' || return 1
  assert_contains "$MOCK_LOG" '--- Julien task review ---' || return 1
  assert_not_contains "$MOCK_LOG" '--- Clover task review ---' || return 1
  assert_contains "$MOCK_LOG" '--- Clover final goal review ---' || return 1
  assert_contains "$MOCK_LOG" 'Clover did not review tasks individually' || return 1
  python3 - "$plan" <<'PYSETS' || return 1
import json, pathlib, sys
sets = [json.loads(p.read_text()) for p in pathlib.Path(sys.argv[1], 'history/approvals').glob('*.json')]
kinds = {(s['kind'], tuple(s['required'])) for s in sets if s.get('reports')}
assert ('task', ('julien',)) in kinds and ('final', ('julien', 'clover')) in kinds, kinds
assert ('task', ('julien', 'clover')) not in kinds, kinds
PYSETS
)

# A repository without PR CI (pr_checks=none): handoff closes the author draft without waiting,
# also when rerun after an earlier handoff timed out on absent checks; reported checks still count.
# closed: after that timeout the author closed the draft by hand with a comment; once the colleague PR
# is published, --fix refuses, so that draft comment must not block resuming the handoff.
test_handoff_without_pr_checks() (
  local output status scenario
  for scenario in fresh rerun closed failing; do
    new_repo "handoff-no-checks-$scenario"
    cd "$TEST_REPO" || return 1
    init_repo && activate_plan feature || return 1
    HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature >/dev/null 2>&1 || return 1
    setup_quota_clock
    if [ "$scenario" = rerun ] || [ "$scenario" = closed ]; then
      status=0
      env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" "$LEMURS" pr feature --handoff >"$TEST_HOME/ci.out" 2>&1 || status=$?
      assert_equals "$status" 4 || { fail "$(cat "$TEST_HOME/ci.out")"; return 1; }
    fi
    if [ "$scenario" = closed ]; then
      python3 - "$TEST_HOME/mock-github.json" <<'PYCLOSE' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text())
s['prs'][0]['state'] = 'CLOSED'
s['feedback']['issues/1/comments'] = [[{'id': 11, 'body': 'Closed: superseded by #2', 'user': {'login': 'author', 'type': 'User'}}]]
p.write_text(json.dumps(s))
PYCLOSE
      status=0
      HOME="$TEST_HOME" "$LEMURS" pr feature --fix >"$TEST_HOME/fix.out" 2>&1 || status=$?
      assert_equals "$status" 5 || { fail "$(cat "$TEST_HOME/fix.out")"; return 1; }
      assert_output_contains "$(cat "$TEST_HOME/fix.out")" 'colleague publication has started' || return 1
    fi
    status=0
    HOME="$TEST_HOME" "$LEMURS" config --global set pr-checks none >/dev/null 2>&1 || status=$?
    assert_equals "$status" 64 || return 1
    HOME="$TEST_HOME" "$LEMURS" config set pr-checks none >/dev/null || return 1
    assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get pr_checks)" none || return 1
    assert_output_contains "$(HOME="$TEST_HOME" "$LEMURS" config)" 'pr_checks=none (project)' || return 1
    if [ "$scenario" = failing ]; then
      python3 - "$TEST_HOME/mock-github.json" <<'PYFAIL' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text())
s['on_ready'] = {'statusCheckRollup': [{'name': 'lint', 'status': 'COMPLETED', 'conclusion': 'FAILURE'}]}
p.write_text(json.dumps(s))
PYFAIL
    fi
    : >"$QUOTA_SLEEP_LOG"
    status=0
    env HOME="$TEST_HOME" PATH="$quota_bin:$PATH" "$LEMURS" pr feature --handoff >"$TEST_HOME/ci.out" 2>&1 || status=$?
    output=$(cat "$TEST_HOME/ci.out")
    if [ "$scenario" = failing ]; then
      assert_equals "$status" 5 || { fail "$output"; return 1; }
    else
      assert_equals "$status" 0 || { fail "$output"; return 1; }
      assert_output_contains "$output" 'Colleague PR checks: not required' || return 1
      assert_equals "$(grep -c '^SLEEP=' "$QUOTA_SLEEP_LOG" || true)" 0 || return 1
      assert_status_json feature || return 1
    fi
    python3 - "$TEST_HOME/mock-github.json" "$scenario" <<'PYASSERT' || return 1
import json, pathlib, sys
remote = json.loads(pathlib.Path(sys.argv[1]).read_text())
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert len(remote['prs']) == 2 and not remote['prs'][1]['isDraft'], remote['prs']
if sys.argv[2] == 'failing':
    assert remote['prs'][0]['state'] == 'OPEN' and 'CI failed: lint' in s['ci']['result'], s['ci']
else:
    assert remote['prs'][0]['state'] == 'CLOSED' and remote['prs'][1]['state'] == 'OPEN'
    assert s['stage'] == 'colleague-review' and s['ci']['result'].startswith('not required'), s
    status = json.loads(pathlib.Path(sys.argv[1]).with_name('status.json').read_text())
    assert status['pr']['role'] == 'colleague' and status['pr']['checks'] == 'unknown' and 'not required' in status['pr']['checks_detail'], status['pr']
PYASSERT
  done
)

test_pr_correction_maurice_recovery() (
  local provider output parent child published_head scenario protected ready release meeting_pid=""
  trap '[ -z "$meeting_pid" ] || { : >"$release"; wait "$meeting_pid" 2>/dev/null || true; }' EXIT
  for provider in codex claude; do
    new_repo "correction-maurice-$provider"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    git branch release || return 1
    git push -q origin release || return 1
    HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new feature --base release >/dev/null || return 1
    HOME="$TEST_HOME" "$LEMURS" config set maurice-agent "$provider" >/dev/null || return 1
    output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
    parent=.lemurs/plans/feature
    child=.lemurs/plans/feature-fix-001
    published_head=$(git rev-parse HEAD)
    cp "$parent/plan.md" "$TEST_HOME/original-plan"
    python3 - "$TEST_HOME/mock-github.json" <<'PYCOMMENT' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text())
s['feedback']['issues/1/comments'] = [[{'id': 10, 'body': 'Correct the feature', 'user': {'login': 'author', 'type': 'User'}}]]
p.write_text(json.dumps(s))
PYCOMMENT
    if output=$(HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_BLOCKER_REVIEW=escalate \
      MOCK_DETAILS='Process listing requires a user decision.' MOCK_BLOCKER_DECISION='Choose an authorized verification method.' \
      "$LEMURS" pr feature --fix 2>&1); then fail 'correction unexpectedly completed'; return 1; fi
    assert_contains "$child/plan.md" 'T001 [blocked]' || return 1
    cp "$child/plan.md" "$TEST_HOME/blocked-plan"
    cp "$parent/delivery.json" "$TEST_HOME/blocked-delivery"
    cp "$child/tdd.json" "$TEST_HOME/blocked-tdd"
    cp -R "$child/reviews" "$TEST_HOME/reviews"
    cp -R "$child/runs" "$TEST_HOME/runs"
    : >"$MOCK_LOG"
    if output=$(HOME="$TEST_HOME" "$LEMURS" maurice feature-fix-001 --base master 2>&1); then return 1; fi
    assert_output_contains "$output" 'approved target is pinned' || return 1
    assert_not_contains "$MOCK_LOG" '--- Living plan ---' || return 1

    # Invalid links and missing parent records must never manufacture a child delivery.
    for scenario in missing-link malformed-link missing-parent missing-record; do
      cp "$child/delivery-link.json" "$TEST_HOME/link-$scenario" || return 1
      case "$scenario" in
        missing-link) mv "$child/delivery-link.json" "$TEST_HOME/removed-link" ;;
        malformed-link) chmod u+w "$child/delivery-link.json"; printf '{}\n' >"$child/delivery-link.json" ;;
        missing-parent) chmod u+w "$child/delivery-link.json"; printf '{"format":1,"parent":"absent"}\n' >"$child/delivery-link.json" ;;
        missing-record) mv "$parent/delivery.json" "$TEST_HOME/removed-delivery" ;;
      esac
      if HOME="$TEST_HOME" "$LEMURS" maurice feature-fix-001 >/dev/null 2>&1; then fail "$scenario accepted"; return 1; fi
      assert_not_contains "$MOCK_LOG" '--- Living plan ---' || return 1
      [ ! -e "$child/delivery.json" ] || return 1
      [ ! -e "$child/delivery-link.json" ] || chmod u+w "$child/delivery-link.json"
      cp "$TEST_HOME/link-$scenario" "$child/delivery-link.json" || return 1
      chmod 444 "$child/delivery-link.json"
      [ "$scenario" != missing-record ] || mv "$TEST_HOME/removed-delivery" "$parent/delivery.json"
    done

    # A failed meeting retains its edited candidate without applying it.
    if output=$(HOME="$TEST_HOME" MOCK_ACTION=unblock MOCK_EXIT=7 "$LEMURS" maurice feature-fix-001 2>&1); then return 1; fi
    assert_output_contains "$output" 'revision was retained' || return 1
    assert_contains "$child/revision.md" 'T001 [pending]' || return 1
    assert_contains "$MOCK_LOG" 'Choose an authorized verification method.' || return 1
    assert_contains "$MOCK_LOG" 'example/project release at' || return 1
    output=$(HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice feature-fix-001 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Revision draft saved' || return 1
    cmp "$TEST_HOME/blocked-plan" "$child/plan.md" || return 1
    cmp "$TEST_HOME/blocked-delivery" "$parent/delivery.json" || return 1

    for protected in "$parent/delivery.json" "$parent/history/target.json" "$child/delivery-link.json"; do
      ready="$TEST_HOME/ready-${protected##*/}"
      release="$TEST_HOME/release-${protected##*/}"
      HOME="$TEST_HOME" MOCK_ACTION=save MOCK_WAIT_ROLE=maurice MOCK_READY_FILE="$ready" MOCK_RELEASE_FILE="$release" \
        "$LEMURS" maurice feature-fix-001 >"$TEST_HOME/meeting-output" 2>&1 &
      meeting_pid=$!
      wait_for_file "$ready" || return 1
      for scenario in feature feature-fix-001; do
        if output=$(HOME="$TEST_HOME" "$LEMURS" maurice "$scenario" 2>&1); then return 1; fi
        assert_output_contains "$output" "plan '$scenario' is locked" || return 1
      done
      cp "$protected" "$TEST_HOME/protected"
      chmod u+w "$protected"
      printf '\n' >>"$protected"
      : >"$release"
      if wait "$meeting_pid"; then fail 'protected mutation accepted'; return 1; fi
      meeting_pid=""
      assert_contains "$TEST_HOME/meeting-output" 'changed the protected delivery target' || return 1
      cp "$TEST_HOME/protected" "$protected"
      [ "$protected" = "$parent/delivery.json" ] || chmod 444 "$protected"
      cmp "$TEST_HOME/blocked-plan" "$child/plan.md" || return 1
      [ ! -d .lemurs/.locks/plans/feature ] && [ ! -d .lemurs/.locks/plans/feature-fix-001 ] || return 1
    done
    # A parent owner also prevents a child meeting from starting.
    mkdir .lemurs/.locks/plans/feature
    printf '%s\n' "$$" >.lemurs/.locks/plans/feature/pid
    : >"$MOCK_LOG"
    if output=$(HOME="$TEST_HOME" "$LEMURS" maurice feature-fix-001 2>&1); then return 1; fi
    assert_output_contains "$output" "plan 'feature' is locked" || return 1
    assert_not_contains "$MOCK_LOG" '--- Living plan ---' || return 1
    rm .lemurs/.locks/plans/feature/pid
    rmdir .lemurs/.locks/plans/feature

    output=$(HOME="$TEST_HOME" MOCK_ACTION=approve_existing "$LEMURS" maurice feature-fix-001 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Revision approved' || return 1
    assert_contains "$child/plan.md" 'T001 [pending]' || return 1
    diff -r "$TEST_HOME/reviews" "$child/reviews" || return 1
    diff -r "$TEST_HOME/runs" "$child/runs" || return 1
    cmp "$TEST_HOME/blocked-tdd" "$child/tdd.json" || return 1
    python3 - "$child" "$TEST_HOME/blocked-delivery" <<'PYRECOVERY' || return 1
import json, pathlib, sys
child = pathlib.Path(sys.argv[1])
old = json.loads(pathlib.Path(sys.argv[2]).read_text())
new = json.loads((child.parent / 'feature/delivery.json').read_text())
assert old['commits'] == new['commits'] and old['rounds'] == new['rounds']
records = list((child / 'history/revisions').glob('*/record.md'))
assert any('interactive-maurice' in p.read_text() and '- Outcome: `applied`' in p.read_text() for p in records)
assert list((child / 'history/revisions').glob('*/applied.md'))
PYRECOVERY
    output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT=corrected \
      "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Reviewed corrections pushed:' || return 1
    git merge-base --is-ancestor "$published_head" HEAD || return 1
    cmp "$TEST_HOME/original-plan" "$parent/plan.md" || return 1
    [ ! -e "$child/delivery.json" ] || { fail 'child delivery created'; return 1; }
    python3 - "$TEST_HOME/mock-github.json" <<'PYDONE' || return 1
import json, pathlib, sys
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
gh = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert len(gh['prs']) == 1 and s['rounds'][0]['status'] == 'completed'
assert s['base'] == 'release' and s['stage'] == 'author-review'
PYDONE
  done
)

test_delivery_revision() (
  local output parent=.lemurs/plans/feature child=.lemurs/plans/feature-fix-001
  new_repo delivery-revision
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan feature || return 1
  HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature >"$TEST_HOME/mort.log" 2>&1 ||
    { cat "$TEST_HOME/mort.log"; return 1; }
  cp "$parent/plan.md" "$TEST_HOME/completed"
  python3 - "$TEST_HOME/mock-github.json" <<'PYCLOSED' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text())
s['prs'][0]['state'] = 'CLOSED'
p.write_text(json.dumps(s))
PYCLOSED
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice feature >"$TEST_HOME/meeting.log" 2>&1 ||
    { cat "$TEST_HOME/meeting.log"; return 1; }
  [ -f "$child/plan.md" ] && [ -f "$parent/revision-session.json" ] || return 1
  cmp "$parent/plan.md" "$TEST_HOME/completed" || return 1
  for action in 'mort feature' 'pr feature --fix' 'pr feature --handoff'; do
    if output=$(HOME="$TEST_HOME" "$LEMURS" $action 2>&1); then fail 'pending revision resumed'; return 1; fi
    assert_output_contains "$output" 'pending delivery revision' || return 1
  done
  HOME="$TEST_HOME" MOCK_ACTION=approve_existing "$LEMURS" maurice feature >"$TEST_HOME/meeting.log" 2>&1 ||
    { cat "$TEST_HOME/meeting.log"; return 1; }
  [ ! -f "$parent/revision-session.json" ] || return 1
  export MOCK_PR_GOAL="Solve the revised requirement." MOCK_PR_SOLUTION="Implement the newly approved behavior."
  HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/revised.txt" "$LEMURS" mort feature >"$TEST_HOME/mort.log" 2>&1 ||
    { cat "$TEST_HOME/mort.log"; return 1; }
  HOME="$TEST_HOME" MOCK_GH_CI_SUCCESS=1 "$LEMURS" pr feature --handoff >"$TEST_HOME/handoff.log" 2>&1 ||
    { cat "$TEST_HOME/handoff.log"; return 1; }
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice feature >"$TEST_HOME/meeting.log" 2>&1 ||
    { cat "$TEST_HOME/meeting.log"; return 1; }
  python3 - "$TEST_HOME/mock-github.json" <<'PYDRAFT' || return 1
import json, pathlib, sys
s = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert len(s['prs']) == 2 and s['prs'][1]['isDraft']
PYDRAFT
  HOME="$TEST_HOME" MOCK_ACTION=approve_existing "$LEMURS" maurice feature >"$TEST_HOME/meeting.log" 2>&1 ||
    { cat "$TEST_HOME/meeting.log"; return 1; }
  HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/colleague-revision.txt" "$LEMURS" mort feature >"$TEST_HOME/mort.log" 2>&1 ||
    { cat "$TEST_HOME/mort.log"; return 1; }
  HOME="$TEST_HOME" "$LEMURS" pr feature --handoff >"$TEST_HOME/handoff.log" 2>&1 ||
    { cat "$TEST_HOME/handoff.log"; return 1; }
  python3 - "$TEST_HOME/mock-github.json" <<'PYREVISION' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
s = json.loads(p.read_text())
assert len(s['prs']) == 2 and not s['prs'][1]['isDraft']
assert 'Solve the revised requirement.' in s['prs'][1]['body']
assert 'Implement the newly approved behavior.' in s['prs'][1]['body']
assert 'Make the requested feature available.' not in s['prs'][1]['body']
assert s['prs'][1]['body'].count('Related author draft:') == 1
s['prs'][0]['state'] = 'MERGED'
p.write_text(json.dumps(s))
PYREVISION
  if output=$(HOME="$TEST_HOME" "$LEMURS" maurice feature 2>&1); then return 1; fi
  assert_output_contains "$output" 'was merged' || return 1
  cmp "$parent/plan.md" "$TEST_HOME/completed" || return 1
)

# A merge on GitHub ends delivery. Plain status takes it from its one GitHub read; pr PLAN --merged
# records it and retires a correction the merge left undeliverable. Closed without merging is not merged.
test_merged_delivery() (
  local output status parent=.lemurs/plans/feature child=.lemurs/plans/feature-fix-001
  set_pr_state() {
    python3 - "$TEST_HOME/mock-github.json" "$@" <<'PYSTATE'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text())
s['prs'][0].update(state=sys.argv[2], mergedAt=sys.argv[3] if len(sys.argv) > 3 else None)
if len(sys.argv) > 4:
    s['feedback']['issues/1/comments'] = [[{'id': 10, 'body': sys.argv[4], 'user': {'login': 'author', 'type': 'User'}}]]
p.write_text(json.dumps(s))
PYSTATE
  }
  # status_has EXPRESSION: a Python expression over the last pr --json record s.
  status_has() {
    python3 -c 'import json, sys; s = json.load(open(sys.argv[1])); assert eval(sys.argv[2]), (sys.argv[2], s)' \
      "$TEST_HOME/status.json" "$1"
  }
  listed_stages() {
    HOME="$TEST_HOME" "$LEMURS" list-plans --json >"$TEST_HOME/plans.json" || return 1
    python3 -B "$PROJECT_DIR/tests/status_json.py" "$PROJECT_DIR/docs/schemas/status.schema.json" --listing "$TEST_HOME/plans.json" || return 1
    python3 -c 'import json, sys; print(" ".join(p["plan"] + "=" + p["stage"] for p in json.load(open(sys.argv[1]))["plans"]))' "$TEST_HOME/plans.json"
  }
  new_repo merged-delivery
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan feature || return 1
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  assert_status_json feature || return 1
  status_has "s['stage'] == 'author-review' and s['pr']['state'] == 'open' and s['pr']['merged_at'] is None and s['obsolete_corrections'] == []" || return 1

  # Closed without merging pauses delivery: reopening the PR resumes it, so the stage and next action stay.
  set_pr_state CLOSED || return 1
  assert_status_json feature || return 1
  status_has "s['stage'] == 'author-review' and s['next_action']['token'] == 'author-review' and s['pr']['state'] == 'closed'" || return 1
  status_has "s['pr']['checks'] == 'unknown' and s['pr']['checks_detail'] == 'not verified: PR closed without merging'" || return 1
  assert_contains "$TEST_HOME/status-prose" 'PR state: closed without merging' || return 1
  cp "$parent/delivery.json" "$TEST_HOME/delivery-before"
  output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --merged 2>&1); status=$?
  assert_equals "$status" 5 || { fail "$output"; return 1; }
  assert_output_contains "$output" 'delivery PR #1 has not merged (CLOSED)' || return 1
  cmp "$parent/delivery.json" "$TEST_HOME/delivery-before" || return 1

  # An activated correction blocks, then the draft is merged on GitHub.
  set_pr_state OPEN '' 'Correct the feature' || return 1
  if output=$(HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_BLOCKER_REVIEW=escalate \
    MOCK_DETAILS='Process listing requires a user decision.' MOCK_BLOCKER_DECISION='Choose an authorized verification method.' \
    "$LEMURS" pr feature --fix 2>&1); then fail 'correction unexpectedly completed'; return 1; fi
  assert_contains "$child/plan.md" 'T001 [blocked]' || { fail "$output"; return 1; }
  assert_status_json feature 'Choose an authorized verification method.' || return 1
  status_has "s['stage'] == 'corrections' and s['active_plan'] == 'feature-fix-001' and s['task']['state'] == 'blocked'" || return 1
  set_pr_state MERGED 2026-10-08T07:00:00Z || return 1
  cp "$parent/plan.md" "$TEST_HOME/parent-plan"
  cp "$child/plan.md" "$TEST_HOME/child-plan"
  for output in feature feature-fix-001; do
    assert_status_json "$output" || return 1
    status_has "s['active_plan'] == 'feature' and s['status'] == 'completed' and s['stage'] == 'merged'" || return 1
    status_has "s['task'] is None and s['blocker'] is None and s['obsolete_corrections'] == ['feature-fix-001']" || return 1
    status_has "s['next_action'] == {'token': 'record-merge', 'text': 'lemurs pr feature --merged'}" || return 1
    status_has "s['pr']['state'] == 'merged' and s['pr']['merged_at'] == '2026-10-08T07:00:00Z' and s['pr']['role'] == 'draft'" || return 1
    status_has "s['pr']['checks'] == 'unknown' and s['pr']['checks_detail'] == 'not verified: PR merged'" || return 1
    assert_contains "$TEST_HOME/status-prose" 'PR state: merged 2026-10-08T07:00:00Z' || return 1
    assert_contains "$TEST_HOME/status-prose" 'Obsolete correction: feature-fix-001 (the delivery merged first)' || return 1
    assert_contains "$TEST_HOME/status-prose" 'Blocker: none recorded' || return 1
  done
  # The listing never asks GitHub: it reports the recorded stage until the merge is recorded.
  output=$(listed_stages) || return 1
  assert_equals "$output" 'feature-fix-001=corrections feature=corrections' || return 1
  for output in '--merged --json' '--merged --fix' '--merged --fast'; do
    HOME="$TEST_HOME" "$LEMURS" pr feature $output >/dev/null 2>&1; assert_equals "$?" 64 || { fail "accepted $output"; return 1; }
  done
  # Recording takes the delivery locks: a live holder is a transient refusal.
  mkdir .lemurs/.lock && printf '%s\n' "$$" >.lemurs/.lock/pid || return 1
  HOME="$TEST_HOME" "$LEMURS" pr feature --merged >/dev/null 2>&1; assert_equals "$?" 4 || return 1
  rm -r .lemurs/.lock || return 1
  "$LEMURS" --version --json | grep -q '"merged-status"' || { fail 'merged-status capability is not listed'; return 1; }

  output=$(HOME="$TEST_HOME" "$LEMURS" pr feature-fix-001 --merged 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Delivery merged: https://github.com/example/project/pull/1 (2026-10-08T07:00:00Z)' || return 1
  assert_output_contains "$output" 'Retired correction: feature-fix-001' || return 1
  python3 - "$parent/delivery.json" <<'PYRECORDED' || return 1
import json, sys
s = json.load(open(sys.argv[1]))
assert s['merged'] == {'role': 'draft', 'number': 1, 'at': '2026-10-08T07:00:00Z'}, s['merged']
round = s['rounds'][-1]
assert round['status'] == 'superseded' and round['retired']['reason'] == 'delivery merged' and round['retired']['from'] == 'active', round
assert s['stage'] == 'author-review' and not s.get('pending') and not s.get('blocker'), s
PYRECORDED
  # Retiring keeps the history of both plans.
  cmp "$parent/plan.md" "$TEST_HOME/parent-plan" && cmp "$child/plan.md" "$TEST_HOME/child-plan" || return 1
  [ -n "$(find "$child/reviews" "$child/runs" -type f | head -1)" ] || return 1
  # A recorded merge is final: status no longer asks GitHub.
  set_pr_state OPEN || return 1
  assert_status_json feature || return 1
  status_has "s['stage'] == 'merged' and s['next_action'] == {'token': 'merged', 'text': 'merged; new work: lemurs maurice feature --follow-up'}" || return 1
  status_has "s['pr']['state'] == 'merged' and s['task'] is None and s['blocker'] is None and s['obsolete_corrections'] == []" || return 1
  output=$(listed_stages) || return 1
  assert_equals "$output" 'feature-fix-001=merged feature=merged' || return 1
  cp "$parent/delivery.json" "$TEST_HOME/delivery-before"
  output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --merged 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Delivery merged: https://github.com/example/project/pull/1 (2026-10-08T07:00:00Z)' || return 1
  cmp "$parent/delivery.json" "$TEST_HOME/delivery-before" || return 1
)

test_delivery_revision_escalation() (
  local planner=${1:-0}
  new_repo "revision-escalation-$planner"
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  export MOCK_STATE_DIR="$TEST_HOME/base-sequence" MOCK_IMPLEMENT_SEQUENCE=initial,corrected
  HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature >"$TEST_HOME/initial.log" 2>&1 ||
    { cat "$TEST_HOME/initial.log"; return 1; }
  local draft
  draft=$(git branch --show-current)
  git switch -q master || return 1
  printf 'advanced\n' >base.txt
  git add base.txt && git commit -qm 'Advance base' && git push -q origin master || return 1
  git switch -q "$draft" || return 1
  export MOCK_BASE_CHECK='test "$(git show HEAD:feature.txt)" = corrected'
  export MOCK_BASE_CHECKS_AFTER_FIRST=escalate MOCK_BASE_DECISION='Choose whether the advanced-base behavior is required.'
  if [ "$planner" = 1 ]; then
    unset MOCK_BASE_CHECKS_AFTER_FIRST
    export MOCK_BASE_PLANNING_AFTER_FIRST=escalate MOCK_BASE_DETAILS="$MOCK_BASE_DECISION" MOCK_BASE_ESCALATION_REVIEW=escalate
  fi
  local parent=.lemurs/plans/feature prior=.lemurs/plans/feature-fix-001 child=.lemurs/plans/feature-fix-002 output target report
  if HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_GH_CI_SUCCESS=1 "$LEMURS" pr feature --handoff >"$TEST_HOME/mort.log" 2>&1; then
    fail 'expected base escalation'; return 1
  fi
  assert_contains "$prior/plan.md" 'status: completed' || { cat "$TEST_HOME/mort.log"; return 1; }
  cp "$prior/plan.md" "$TEST_HOME/completed"
  git rev-parse HEAD >"$TEST_HOME/completed-head"
  report=$(find "$prior/reviews" -name '*base-checks-review*.md' | sort | tail -1)
  if [ "$planner" = 1 ]; then
    report=$(python3 -c 'import json; print(json.load(open(".lemurs/plans/feature/delivery.json"))["compatibility"]["planning_result"]["path"])')
    output=$(HOME="$TEST_HOME" "$LEMURS" pr feature-fix-001 2>&1) || return 1
    assert_output_contains "$output" "$MOCK_BASE_DECISION" || return 1
    assert_output_contains "$output" 'Recovery: lemurs maurice feature' || return 1
    assert_status_json feature-fix-001 || return 1
  fi
  [ -n "$report" ] || { cat "$TEST_HOME/mort.log"; fail "missing correction base review"; return 1; }
  for target in feature feature-fix-001 feature-fix-002 --latest; do
    : >"$MOCK_LOG"
    output=$(HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice "$target" 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Activation has not occurred; delivery remains paused.' || return 1
    assert_output_contains "$output" 'Reopen with: lemurs maurice feature-fix-002' || return 1
    if [ "$planner" = 1 ]; then
      assert_contains "$MOCK_LOG" '--- Retained Maurice base compatibility escalation ---' || return 1
    else
      assert_contains "$MOCK_LOG" '--- Inherited base escalation ---' || return 1
    fi
    assert_contains "$MOCK_LOG" "$report" || return 1
    assert_contains "$MOCK_LOG" "$MOCK_BASE_DECISION" || return 1
    if [ "$planner" != 1 ]; then
      assert_contains "$MOCK_LOG" 'Correct the feature for the advanced base' || return 1
      assert_contains "$MOCK_LOG" 'Inspected retained merge checks' || return 1
    fi
    [ -f "$child/plan.md" ] && [ ! -e .lemurs/plans/feature-fix-003 ] || return 1
    cmp "$prior/plan.md" "$TEST_HOME/completed" || return 1
    [ "$(git rev-parse HEAD)" = "$(cat "$TEST_HOME/completed-head")" ] || return 1
  done
  if output=$(HOME="$TEST_HOME" "$LEMURS" mort feature 2>&1); then return 1; fi
  assert_output_contains "$output" 'pending delivery revision' || return 1
  HOME="$TEST_HOME" MOCK_ACTION=approve_existing "$LEMURS" maurice feature >"$TEST_HOME/meeting.log" 2>&1 ||
    { cat "$TEST_HOME/meeting.log"; return 1; }
  [ ! -f "$parent/revision-session.json" ] || return 1
  assert_contains "$child/plan.md" 'status: active' || return 1
  cmp "$prior/plan.md" "$TEST_HOME/completed" || return 1
)

test_delivery_revision_interrupt() (
  new_repo delivery-revision-interrupt
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan feature || return 1
  TEST_HOME="$TEST_HOME" python3 "$PROJECT_DIR/tests/revision_interrupt.py" "$LEMURS"
)

test_feedback_delivery() (
  local output
  new_repo feedback-delivery
  local beta_prefix="$TEST_HOME/lemurs-beta" stable_prefix="$TEST_HOME/stable"
  bash "$PROJECT_DIR/install.sh" --prefix "$stable_prefix" >/dev/null || return 1
  cp "$stable_prefix/bin/lemurs" "$TEST_HOME/stable-binary-before" || return 1
  bash "$PROJECT_DIR/install.sh" --prefix "$beta_prefix" >/dev/null || return 1
  assert_equals "$("$LEMURS" --version)" 'lemurs 3.5.25' || return 1
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  HOME="$TEST_HOME" "$LEMURS" config set clover-agent claude >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set clover-model clover-feedback >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set clover-reasoning-effort medium >/dev/null || return 1
  prepare_commit_repo || return 1
  setup_delivery_remote || return 1
  activate_plan feature || return 1
  cp .lemurs/config "$TEST_HOME/config-before" || return 1
  local planning_pid="" planning_ready="$TEST_HOME/planning-ready" planning_release="$TEST_HOME/planning-release"
  local correction_pid="" correction_ready="$TEST_HOME/correction-ready" correction_release="$TEST_HOME/correction-release"
  trap ': >"$planning_release"; : >"$correction_release"; [ -z "$correction_pid" ] || wait "$correction_pid" 2>/dev/null || true; [ -z "$planning_pid" ] || wait "$planning_pid" 2>/dev/null || true' EXIT
  env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_WAIT_ROLE=maurice MOCK_READY_FILE="$planning_ready" MOCK_RELEASE_FILE="$planning_release" \
    "$LEMURS" maurice --new plan-two >"$TEST_HOME/planning-output" 2>&1 &
  planning_pid=$!
  wait_for_file "$planning_ready" || return 1
  local plan_two_pin
  plan_two_pin=$(python3 -c 'import json; print(json.load(open(".lemurs/plans/plan-two/delivery.json"))["start"])')
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" "$LEMURS" pr --latest 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Stage: author-review' || return 1
  [ ! -s "$MOCK_LOG" ] || { fail 'status launched a provider'; return 1; }
  assert_status_json --latest || return 1
  cp .lemurs/plans/feature/plan.md "$TEST_HOME/original-plan"
  local round published_head
  export MOCK_PR_SOLUTION="The complete feature includes reviewed feedback corrections."
  for round in 1 2; do
    published_head=$(git rev-parse HEAD)
    for publication in 1 2; do
      env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_KNOWLEDGE_ACTION=replace MOCK_KNOWLEDGE_CONTENT="fix-$round-$publication" \
        "$LEMURS" maurice --new "publisher-$round-$publication" >/dev/null || return 1
    done
    python3 - "$TEST_HOME/mock-github.json" "$round" <<'PYCOMMENT' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text())
s['feedback']['issues/1/comments'] = [[], [{'id': 10, 'body': 'Correction round ' + sys.argv[2], 'user': {'login': 'author', 'type': 'User'}}]]
p.write_text(json.dumps(s))
PYCOMMENT
    : >"$MOCK_LOG"
    if [ "$round" -eq 1 ]; then
      env HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT="round-$round" MOCK_FEEDBACK_LESSON=convention \
        MOCK_WAIT_ROLE=feedback MOCK_READY_FILE="$correction_ready" MOCK_RELEASE_FILE="$correction_release" \
        "$LEMURS" pr feature --fix >"$TEST_HOME/correction-output" 2>&1 &
      correction_pid=$!
      wait_for_file "$correction_ready" 1200 || return 1
      env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_KNOWLEDGE_ACTION=replace MOCK_KNOWLEDGE_CONTENT=published-during-correction \
        "$LEMURS" maurice --new saved-during-correction >"$TEST_HOME/concurrent-approval" 2>&1 || return 1
      assert_contains "$TEST_HOME/concurrent-approval" 'Run later: lemurs mort saved-during-correction' || return 1
      assert_status_json feature || return 1
      python3 - "$TEST_HOME/status.json" <<'PYLIVE' || return 1
import json, sys
s = json.load(open(sys.argv[1]))
assert s['stage'] == 'corrections' and s['next_action']['token'] == 'corrections-fix', s
assert s['run']['alive'] and s['locks'] == {'holder': 'pr-fix', 'pid': s['run']['pid']}, s
assert s['pr']['role'] == 'draft' and s['pr']['draft'] and s['pr']['number'] == 1, s
PYLIVE
      : >"$correction_release"
      wait "$correction_pid" || { cat "$TEST_HOME/correction-output"; return 1; }
      correction_pid=""
      output=$(cat "$TEST_HOME/correction-output")
    else
      output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT="round-$round" MOCK_FEEDBACK_LESSON=fact "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
    fi
    git merge-base --is-ancestor "$published_head" HEAD || return 1
    assert_delivery_completion "$output" 'Reviewed corrections pushed:' || return 1
    assert_launch_speed unspecified || return 1
    cmp .lemurs/config "$TEST_HOME/config-before" || return 1
    assert_output_contains "$output" 'Preparing logical draft commits.' || return 1
    assert_output_contains "$output" 'Reviewed corrections pushed:' || return 1
    assert_contains "$MOCK_LOG" '--- Julien feedback planning review ---' || return 1
    assert_contains "$MOCK_LOG" '--- Clover task review ---' || return 1
    assert_contains "$MOCK_LOG" 'Reject provisional headings and misleading inherited feature titles' || return 1
    assert_contains "$MOCK_LOG" 'Compare each prepared commit title with its actual diff; a mismatch is blocking' || return 1
    assert_contains "$MOCK_LOG" '--- Current approved delivery contract ---' || return 1
    assert_contains "$MOCK_LOG" '--- Complete feature diff:' || return 1
    assert_contains "$MOCK_LOG" '--- Fixed proposed guidance before and after ---' || return 1
    assert_contains "$MOCK_LOG" 'unchanged; no proposed lessons.' || return 1
    assert_contains "$MOCK_LOG" 'exact proposed edit (unified diff):' || return 1
    assert_not_contains "$MOCK_LOG" '{"files":{"instructions.md":' || return 1
    python3 - "$TEST_HOME/mock-github.json" <<'PYSUMMARY' || return 1
import json, pathlib, sys
body = json.loads(pathlib.Path(sys.argv[1]).read_text())['prs'][0]['body']
assert 'The complete feature includes reviewed feedback corrections.' in body
PYSUMMARY
    cmp -s "$TEST_HOME/original-plan" .lemurs/plans/feature/plan.md || return 1
    output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
    assert_equals "$(printf '%s\n' "$output" | grep -c '^Preparing PR…$')" 1 || return 1
    case "$output" in *'Preparing:'*|*'Prepared:'*) fail "$output"; return 1 ;; esac
    assert_output_contains "$output" 'No new actionable feedback' || return 1
    if [ "$round" -eq 1 ]; then
      cp .lemurs/plans/feature/delivery.json "$TEST_HOME/delivery-before-upgrade" || return 1
      # Exercise replacement of a beta installation while persisted work is paused.
      printf '%s\n' stale >"$beta_prefix/share/lemurs/instructions/clover.md"
      bash "$PROJECT_DIR/install.sh" --prefix "$beta_prefix" >/dev/null || return 1
      cmp -s .lemurs/plans/feature/delivery.json "$TEST_HOME/delivery-before-upgrade" || return 1
      cmp -s "$stable_prefix/bin/lemurs" "$TEST_HOME/stable-binary-before" || return 1
    fi
  done
  python3 - <<'PYCHECK' || return 1
import json, pathlib, subprocess
s=json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert len(s['rounds']) == 2 and all(r['status']=='completed' for r in s['rounds'])
assert subprocess.check_output(['git','rev-list','--count',s['start']+'..HEAD'],text=True).strip() == '3'
subjects = subprocess.check_output(['git','log','--reverse','--format=%s',s['start']+'..HEAD'],text=True).splitlines()
assert subjects == [s['groups'][0]['title'], 'Correct feature behavior for feature-fix-001', 'Correct feature behavior for feature-fix-002'], subjects
assert subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip() == s['prs']['draft']['headRefOid']
assert s['stage'] == 'author-review'
assert pathlib.Path('.lemurs/instructions.md').read_text().count('Use descriptive public names.') == 1
assert sum(p.read_text().startswith('# Clover final review') for p in pathlib.Path('.lemurs/plans/feature-fix-001/reviews').glob('*.md')) == 2
PYCHECK
  for publication in 1 2; do
    env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_KNOWLEDGE_ACTION=replace MOCK_KNOWLEDGE_CONTENT="handoff-$publication" \
      "$LEMURS" maurice --new "handoff-publisher-$publication" >/dev/null || return 1
  done
  git switch -q master || return 1
  if output=$(HOME="$TEST_HOME" MOCK_GH_CI_FAILURE=1 "$LEMURS" pr feature --handoff 2>&1); then
    fail 'failed CI completed handoff'; return 1
  fi
  assert_output_contains "$output" 'CI failed:' || return 1
  assert_status_json feature || return 1
  python3 - "$TEST_HOME/status.json" <<'PYFAILED' || return 1
import json, sys
s = json.load(open(sys.argv[1]))
assert s['stage'] == 'colleague-preparation' and s['pr']['role'] == 'colleague' and s['pr']['checks'] == 'failing', s
assert s['run']['alive'] is False and s['locks'] == {'holder': 'none', 'pid': None}, s
PYFAILED
  python3 - "$TEST_HOME/mock-github.json" <<'PYCI' || return 1
import json, pathlib, sys
p=pathlib.Path(sys.argv[1]); s=json.loads(p.read_text())
assert len(s['prs']) == 2 and s['prs'][0]['state']=='OPEN' and s['prs'][1]['isDraft']
s['prs'][1]['statusCheckRollup']=[{'name':'focused','status':'COMPLETED','conclusion':'SUCCESS'}]
p.write_text(json.dumps(s))
PYCI
  if output=$(HOME="$TEST_HOME" MOCK_GH_LOST_CLOSE=1 "$LEMURS" pr feature --handoff 2>&1); then
    fail 'lost close response unexpectedly succeeded'; return 1
  fi
  output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --handoff 2>&1) || { fail "$output"; return 1; }
  assert_launch_speed unspecified || return 1
  cmp .lemurs/config "$TEST_HOME/config-before" || return 1
  assert_delivery_completion "$output" 'Colleague PR ready:' || return 1
  assert_output_contains "$output" 'Colleague PR ready:' || return 1
  assert_status_json feature || return 1
  python3 - "$TEST_HOME/status.json" <<'PYREADY' || return 1
import json, sys
s = json.load(open(sys.argv[1]))
assert s['stage'] == 'colleague-review' and s['pr']['checks'] == 'passing' and not s['pr']['draft'], s
PYREADY
  python3 - "$TEST_HOME/mock-github.json" <<'PYHANDOFF' || return 1
import json, pathlib, subprocess, sys
p=pathlib.Path(sys.argv[1]); gh=json.loads(p.read_text())
s=json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert s['stage']=='colleague-review' and s['ci']['result']=='passed'
assert gh['prs'][0]['state']=='CLOSED' and gh['prs'][1]['state']=='OPEN' and not gh['prs'][1]['isDraft']
assert s['author_approval']['tree']==subprocess.check_output(['git','rev-parse','HEAD^{tree}'],text=True).strip()
# Each correction selected a distinct approved group; handoff preserves all three.
assert subprocess.check_output(['git','rev-list','--count',s['start']+'..HEAD'],text=True).strip()=='3'
assert subprocess.check_output(['git','rev-parse',s['branches']['work']],text=True).strip()==s['commits'][0]['head']
assert gh['prs'][0]['url'] in gh['prs'][1]['body'] and gh['prs'][1]['url'] in gh['prs'][0]['body']
gh['feedback']['collaborators?affiliation=all']=[[],[{'login':'colleague'}]]
gh['feedback']['issues/2/comments']=[[{'id':20,'body':'Colleague correction','user':{'login':'colleague','type':'User'}}]]
p.write_text(json.dumps(gh))
PYHANDOFF
  published_head=$(git rev-parse HEAD)
  git switch -q master || return 1
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT=colleague "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
  assert_delivery_completion "$output" 'Reviewed corrections pushed:' || return 1
  git merge-base --is-ancestor "$published_head" HEAD || return 1
  assert_output_contains "$output" 'Preparing logical colleague commits.' || return 1
  assert_output_contains "$output" 'Reviewed corrections pushed:' || return 1
  cmp -s "$TEST_HOME/original-plan" .lemurs/plans/feature/plan.md || return 1
  python3 - <<'PYFINAL' || return 1
import json, pathlib, subprocess
s=json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
for report in pathlib.Path('.lemurs/plans').glob('*/reviews/*.md'):
    body = report.read_text()
    if body.startswith('# Clover '):
        assert '- Agent: `claude`' in body, report
        assert '- Model: `clover-feedback`' in body, report
        assert '- Reasoning effort: `medium`' in body, report
assert s['stage']=='colleague-review' and len(s['rounds'])==3
subjects = subprocess.check_output(['git','log','--reverse','--format=%s',s['start']+'..HEAD'],text=True).splitlines()
assert subjects == [s['groups'][0]['title']] + [f'Correct feature behavior for feature-fix-{n:03d}' for n in (1, 2, 3)], subjects
assert subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip() == s['prs']['colleague']['headRefOid']
assert subprocess.check_output(['git','rev-list','--count',s['start']+'..HEAD'],text=True).strip()=='4'
PYFINAL
  kill -0 "$planning_pid" || { fail 'Maurice exited before handoff'; return 1; }
  : >"$planning_release"
  wait "$planning_pid" || { cat "$TEST_HOME/planning-output"; return 1; }
  planning_pid=""
  assert_contains .lemurs/plans/plan-two/plan.md 'status: active' || return 1
  assert_contains .lemurs/instructions.md 'Use descriptive public names.' || return 1
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/second.txt" "$LEMURS" mort plan-two 2>&1) || { fail "$output"; return 1; }
  assert_contains "$MOCK_LOG" '--- Julien approved plan guidance compatibility review ---' || return 1
  assert_equals "$(python3 -c 'import json; print(json.load(open(".lemurs/plans/plan-two/delivery.json"))["start"])')" "$plan_two_pin" || return 1
  [ ! -f feature.txt ] || { fail 'Plan Two inherited unmerged Plan One'; return 1; }
  trap - EXIT
)

test_guidance_revalidation() (
  local output before scenario
  new_repo guidance-revalidation
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan feature || return 1
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  cp .lemurs/plans/feature/delivery.json "$TEST_HOME/before-guidance.json"
  # Another completed delivery publishes a reviewed lesson into shared instructions.
  git switch -q master || return 1
  activate_plan publisher || return 1
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/publisher.txt" "$LEMURS" mort publisher 2>&1) || { fail "$output"; return 1; }
  python3 - "$TEST_HOME/mock-github.json" <<'PYCOMMENT' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text())
s['feedback']['issues/2/comments'] = [[{'id': 10, 'body': 'Apply the convention', 'user': {'login': 'author', 'type': 'User'}}]]
p.write_text(json.dumps(s))
PYCOMMENT
  output=$(HOME="$TEST_HOME" MOCK_FEEDBACK_LESSON=1 MOCK_IMPLEMENT_FILE="$TEST_REPO/publisher.txt" MOCK_IMPLEMENT_CONTENT=corrected "$LEMURS" pr publisher --fix 2>&1) || { fail "$output"; return 1; }
  before=$(cksum .lemurs/plans/feature/delivery.json)
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" "$LEMURS" pr feature 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" '.lemurs/instructions.md changed; revalidation required' || return 1
  assert_equals "$(cksum .lemurs/plans/feature/delivery.json)" "$before" || return 1
  assert_status_json feature || return 1
  [ ! -s "$MOCK_LOG" ] || return 1
  output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Guidance approval renewed' || return 1
  assert_contains "$MOCK_LOG" 'Shared .lemurs/instructions.md changed' || return 1
  python3 - "$TEST_HOME/before-guidance.json" <<'PYRENEW' || return 1
import json, pathlib, sys
before = json.loads(pathlib.Path(sys.argv[1]).read_text())
after = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
for key in ('stage', 'branches', 'prs', 'commits', 'feedback', 'rounds'):
    assert before[key] == after[key], key
for key in ('head', 'tree', 'plan'):
    assert before['accepted'][key] == after['accepted'][key], key
assert after['acceptance_history'][-1] == before['accepted']
assert after['accepted']['approval'] != before['accepted']['approval']
assert after['guidance_revalidation']['status'] == 'complete'
PYRENEW
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
  assert_not_contains "$MOCK_LOG" 'PROMPT=' || return 1
  # Retain Julien across interruption, unless the instructions change again.
  for scenario in reuse changed; do
    printf '\nGuidance %s\n' "$scenario" >>.lemurs/instructions.md
    if output=$(HOME="$TEST_HOME" MOCK_CLOVER_EXIT=130 "$LEMURS" pr feature --fix 2>&1); then fail 'interruption accepted'; return 1; fi
    [ "$scenario" != changed ] || printf '\nFurther instructions\n' >>.lemurs/instructions.md
    : >"$MOCK_LOG"
    output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
    if [ "$scenario" = reuse ]; then
      assert_output_contains "$output" 'Julien approval reused for goal:' || return 1
    else
      assert_contains "$MOCK_LOG" '--- Julien final goal review ---' || return 1
    fi
  done
  # Findings append one reviewed round; a handoff must stop for author review.
  before=$(git rev-parse HEAD)
  printf '\nCorrect the feature\n' >>.lemurs/instructions.md
  output=$(HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/guidance-sequence" MOCK_CLOVER_SEQUENCE=replan,approve MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT=corrected "$LEMURS" pr feature --handoff 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Guidance corrections changed the author draft' || return 1
  git merge-base --is-ancestor "$before" HEAD || return 1
  python3 - <<'PYCORRECT' || return 1
import json, pathlib
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert s['stage'] == 'author-review' and len(s['rounds']) == 1
assert s['rounds'][0]['status'] == 'completed' and s['rounds'][0]['guidance']
assert 'colleague' not in s['prs'] and not s.get('author_approval')
assert s['accepted']['plan'] == 'feature-fix-001'
PYCORRECT
  # Revalidate the accepted correction, preserving its parent context, and continue handoff.
  printf '\nApproval-only handoff\n' >>.lemurs/instructions.md
  output=$(HOME="$TEST_HOME" MOCK_GH_CI_SUCCESS=1 "$LEMURS" pr feature --handoff 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'revalidating feature-fix-001' || return 1
  assert_output_contains "$output" 'Colleague PR ready:' || return 1
)

test_guidance_decision() (
  local output before scenario
  new_repo guidance-decision
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  printf '\nNew naming rules\n' >>.lemurs/instructions.md
  local status=0
  output=$(HOME="$TEST_HOME" MOCK_FINAL_REVIEW=escalate "$LEMURS" pr feature --fix 2>&1) || status=$?
  assert_equals "$status" 3 || { fail "$output"; return 1; }
  assert_run_ended feature 3 escalated || return 1
  assert_output_contains "$output" '--review' || { fail "$output"; return 1; }
  # Reproduce deliveries left by older controllers, without requiring user repair.
  python3 - <<'PYOLD' || return 1
import json, pathlib
p = pathlib.Path('.lemurs/plans/feature/delivery.json'); s = json.loads(p.read_text())
s['guidance_revalidation']['status'] = 'reviewing'
s['guidance_revalidation'].pop('escalation')
p.write_text(json.dumps(s))
PYOLD
  : >"$MOCK_LOG"
  for scenario in fix handoff mort; do
    if [ "$scenario" = mort ]; then
      output=$(HOME="$TEST_HOME" "$LEMURS" mort feature 2>&1) && return 1
    else
      output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --"$scenario" 2>&1) && return 1
    fi
    assert_output_contains "$output" '--review' || { fail "$output"; return 1; }
  done
  assert_not_contains "$MOCK_LOG" 'PROMPT=' || return 1
  python3 - <<'PYBLOCK' || return 1
import json
r = json.load(open('.lemurs/plans/feature/delivery.json'))['guidance_revalidation']
assert r['status'] == 'awaiting-decision' and r['attempts'] == 1
PYBLOCK
  for scenario in tag-move tag-delete unresolved failure no eof; do
    : >"$MOCK_LOG"
    if [[ "$scenario" == tag-* ]]; then
      git -c tag.gpgSign=false tag -f -a -m baseline meeting-baseline || return 1
      output=$(HOME="$TEST_HOME" MOCK_MEETING_TAG_CHANGE="$scenario" feedback_terminal no "$LEMURS" pr feature --review 2>&1) && return 1
      assert_output_contains "$output" 'checkpoint protected refs changed: refs/tags/meeting-baseline' || { fail "$output"; return 1; }
    elif [ "$scenario" = unresolved ]; then
      output=$(HOME="$TEST_HOME" MOCK_GUIDANCE_RESULT=unresolved feedback_terminal no "$LEMURS" pr feature --review 2>&1) && return 1
    elif [ "$scenario" = failure ]; then
      output=$(HOME="$TEST_HOME" MOCK_GUIDANCE_EXIT=130 feedback_terminal no "$LEMURS" pr feature --review 2>&1) && return 1
    else
      output=$(HOME="$TEST_HOME" feedback_terminal "$scenario" "$LEMURS" pr feature --review 2>&1) || { fail "$output"; return 1; }
    fi
    assert_contains "$MOCK_LOG" '--- Guidance decision meeting ---' || return 1
    assert_not_contains "$MOCK_LOG" '--- Julien final goal review ---' || return 1
    [ ! -e .lemurs/.lock ] && [ ! -e .lemurs/.locks/plans/feature ] || return 1
  done
  before=$(git rev-parse HEAD)
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Guidance approval renewed' || return 1
  assert_contains "$MOCK_LOG" '--- Julien final goal review ---' || return 1
  assert_contains "$MOCK_LOG" '--- Clover final goal review ---' || return 1
  assert_contains "$MOCK_LOG" 'User decision: apply verification rules' || return 1
  assert_equals "$(git rev-parse HEAD)" "$before" || return 1
  python3 - <<'PYDECISION' || return 1
import json, pathlib
s = json.load(open('.lemurs/plans/feature/delivery.json'))
a = json.load(open(s['accepted']['approval']))
assert a['decisions'] == s['guidance_decisions'] and not s['rounds']
p = pathlib.Path(a['decisions'][0]['path']); p.chmod(0o644); p.write_text('tampered')
PYDECISION
  if output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --handoff 2>&1); then return 1; fi
  assert_output_contains "$output" 'guidance decision evidence changed' || return 1
)

test_guidance_preparation() (
  local output scenario=$1
  new_repo "guidance-preparation-$scenario"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan feature || return 1
  if output=$(HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/prepare-sequence" MOCK_CLOVER_SEQUENCE=approve,approve,escalate MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1); then
    fail 'history escalation accepted'; return 1
  fi
  cp .lemurs/plans/feature/delivery.json "$TEST_HOME/prepared.json"
  printf '\nNew instructions during preparation\n' >>.lemurs/instructions.md
  if [ "$scenario" = corrections ]; then
    output=$(HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/recovery-sequence" MOCK_CLOVER_SEQUENCE=replan,approve MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT=corrected "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  else
    output=$(HOME="$TEST_HOME" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Resuming prepared draft history:' || return 1
  fi
  assert_output_contains "$output" 'Author draft ready:' || return 1
  python3 - "$TEST_HOME/prepared.json" "$scenario" <<'PYPREP' || return 1
import json, pathlib, sys
before = json.loads(pathlib.Path(sys.argv[1]).read_text())
after = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert after['stage'] == 'author-review' and after['preparation'] is None
retained = next(p for p in after['preparations'] if p['path'] == before['preparation']['path'])
assert retained['verified'] == before['preparation']['verified']
if sys.argv[2] == 'corrections':
    assert len(after['rounds']) == 1 and after['rounds'][0]['status'] == 'completed'
else:
    assert retained['review'] and not after['rounds']
PYPREP
)

test_guidance_accepted_correction() (
  local output before
  new_repo guidance-accepted-correction
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan feature || return 1
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  before=$(git rev-parse HEAD)
  python3 - "$TEST_HOME/mock-github.json" <<'PYCOMMENT' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text())
s['feedback']['issues/1/comments'] = [[{'id': 10, 'body': 'Correct the feature', 'user': {'login': 'author', 'type': 'User'}}]]
p.write_text(json.dumps(s))
PYCOMMENT
  if output=$(HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/correction-sequence" MOCK_CLOVER_SEQUENCE=approve,approve,escalate MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT=first-correction "$LEMURS" pr feature --fix 2>&1); then
    fail 'history escalation accepted'; return 1
  fi
  cp .lemurs/plans/feature-fix-001/plan.md "$TEST_HOME/completed-correction.md"
  printf '\nNew instructions before correction publication\n' >>.lemurs/instructions.md
  output=$(HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/revalidation-sequence" MOCK_CLOVER_SEQUENCE=replan,approve MOCK_REPLAN_ACTION=add-task MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT=renewed-correction "$LEMURS" pr feature --handoff 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'extending the unpublished correction through reviewed replanning' || return 1
  assert_output_contains "$output" 'Guidance corrections changed the author draft' || return 1
  git merge-base --is-ancestor "$before" HEAD || return 1
  python3 - "$TEST_HOME/completed-correction.md" <<'PYREVISED' || return 1
import json, pathlib, re, sys
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
before = pathlib.Path(sys.argv[1]).read_text()
after = pathlib.Path('.lemurs/plans/feature-fix-001/plan.md').read_text()
pattern = r'^### T001 .*?(?=^### |\Z)'
assert re.search(pattern, before, re.M | re.S)[0].strip() == re.search(pattern, after, re.M | re.S)[0].strip()
assert '### T002 [done]' in after
assert s['stage'] == 'author-review' and len(s['rounds']) == 1
assert s['rounds'][0]['status'] == 'completed' and s['rounds'][0]['guidance_revisions']
assert s['accepted']['plan'] == 'feature-fix-001' and 'colleague' not in s['prs']
assert s['guidance_revalidation']['status'] == 'complete'
PYREVISED
)

test_automatic_checkout() (
  local output name branch_one branch_two head_one head_two lock
  new_repo automatic-checkout
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  for name in plan-one plan-two; do
    git switch -q master || return 1
    activate_plan "$name" 2 || return 1
    output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT="$name" "$LEMURS" mort "$name" --one-task 2>&1) || { fail "$output"; return 1; }
    git switch -q master || return 1
    output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT="$name" "$LEMURS" mort --latest 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Switched to delivery branch' || return 1
  done
  branch_two=$(git branch --show-current)
  head_two=$(git rev-parse HEAD)
  branch_one=$(python3 -c 'import json; print(json.load(open(".lemurs/plans/plan-one/delivery.json"))["branches"]["draft"])')
  head_one=$(git rev-parse "$branch_one")
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" "$LEMURS" pr plan-one 2>&1) || { fail "$output"; return 1; }
  assert_equals "$(git branch --show-current)" "$branch_two" || return 1
  [ ! -s "$MOCK_LOG" ] || return 1
  assert_status_json plan-one || return 1
  for lock in .lemurs/.lock .lemurs/.locks/plans/plan-one; do
    mkdir -p "$lock"
    echo "$$" >"$lock/pid"
    if output=$(HOME="$TEST_HOME" "$LEMURS" pr plan-one --fix 2>&1); then fail 'lock allowed checkout'; return 1; fi
    assert_equals "$(git branch --show-current)" "$branch_two" || return 1
    rm -r "$lock"
  done
  python3 - "$TEST_HOME/mock-github.json" <<'PYCOMMENTS' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text())
for number in (1, 2):
    s['feedback'][f'issues/{number}/comments'] = [[{'id': number, 'body': 'Correct this plan', 'user': {'login': 'author', 'type': 'User'}}]]
p.write_text(json.dumps(s))
PYCOMMENTS
  for name in plan-one plan-two; do
    output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT="$name-corrected" "$LEMURS" pr "$name" --fix 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Switched to delivery branch' || return 1
    assert_output_contains "$output" 'Reviewed corrections pushed:' || return 1
    assert_equals "$(cat feature.txt)" "$name-corrected" || return 1
    if [ "$name" = plan-one ]; then
      assert_equals "$(git rev-parse "$branch_two")" "$head_two" || return 1
      head_one=$(git rev-parse HEAD)
    else
      assert_equals "$(git rev-parse "$branch_one")" "$head_one" || return 1
    fi
  done
  python3 - "$TEST_HOME/mock-github.json" <<'PYHEADS' || return 1
import json, pathlib, subprocess, sys
s = json.loads(pathlib.Path(sys.argv[1]).read_text())
for pr in s['prs']:
    branch = pr['headRefName']
    local = subprocess.check_output(['git', 'rev-parse', branch], text=True).strip()
    remote = subprocess.check_output(['git', 'ls-remote', 'origin', 'refs/heads/' + branch], text=True).split()[0]
    assert local == remote
    assert subprocess.check_output(['git', 'show', branch + ':feature.txt'], text=True).strip() == ('plan-one' if pr['number'] == 1 else 'plan-two') + '-corrected'
PYHEADS
  # A linked completed correction selects its parent's branch before publication recovery.
  output=$(HOME="$TEST_HOME" "$LEMURS" mort plan-one-fix-001 2>&1) || { fail "$output"; return 1; }
  assert_equals "$(git branch --show-current)" "$branch_one" || return 1
  # Remote drift still blocks after selecting the correct local branch.
  git --git-dir="$TEST_HOME/example/project.git" update-ref "refs/heads/$branch_one" "$head_two" || return 1
  git switch -q "$branch_two" || return 1
  if output=$(HOME="$TEST_HOME" "$LEMURS" pr plan-one --fix 2>&1); then fail 'remote drift accepted'; return 1; fi
  assert_output_contains "$output" 'review PR changed' || return 1
  assert_equals "$(git branch --show-current)" "$branch_one" || return 1
  git --git-dir="$TEST_HOME/example/project.git" update-ref "refs/heads/$branch_one" "$head_one" || return 1
  git commit --allow-empty -qm 'unexpected local commit' || return 1
  git switch -q "$branch_two" || return 1
  if output=$(HOME="$TEST_HOME" "$LEMURS" pr plan-one --fix 2>&1); then fail 'unexpected target commit accepted'; return 1; fi
  assert_output_contains "$output" 'source HEAD changed since internal approval' || return 1
  assert_equals "$(git branch --show-current)" "$branch_one" || return 1
)

assert_delivery_completion() {
  python3 - "$1" "${2:-Author draft ready:}" <<'PYCOMPLETION'
import re, sys
output = sys.argv[1]
summaries = re.findall(r'Run summary: completed in ([\d,]+)s; sessions: ([\d,]+);', output)
assert len(summaries) == 1, output
assert int(summaries[0][1].replace(',', '')) == output.count(' session finished ['), output
assert output.index(sys.argv[2]) < output.index('Run summary: completed'), output
PYCOMPLETION
}

test_delivery_live_progress() (
  new_repo "delivery-live-progress-${1:-verification}"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  export TEST_HOME
  local command='printf "stdout ready\n"; printf "stderr ready\n" >&2; echo $$ > "$TEST_HOME/check.pid"; while [ ! -f "$TEST_HOME/release-check" ]; do sleep 0.1; done'
  if [ "${1:-}" = setup ]; then
    printf '%s\n' "$command" >.lemurs/setup.sh
    HOME="$TEST_HOME" "$LEMURS" config set worktree-setup .lemurs/setup.sh >/dev/null || return 1
    command=true
  fi
  MOCK_GROUP_VERIFY="$command" activate_plan feature || return 1
  python3 "$PROJECT_DIR/tests/delivery_progress.py" "$LEMURS" "${1:-verification}" || return 1
)

test_preparation_corrections() (
  local output
  new_repo preparation-corrections
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan feature || return 1
  output=$(HOME="$TEST_HOME" MOCK_STATE_DIR="$TEST_HOME/sequence" MOCK_CLOVER_SEQUENCE=approve,approve,replan,approve \
    MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_SEQUENCE=initial,corrected "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  assert_delivery_completion "$output" || return 1
  assert_output_contains "$output" 'Preparation found a code defect' || return 1
  assert_output_contains "$output" 'Author draft ready:' || return 1
  assert_equals "$(cat feature.txt)" corrected || return 1
  python3 - <<'PYPREP' || return 1
import json, pathlib
s=json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert s['stage']=='author-review' and len(s['rounds'])==1 and s['rounds'][0]['internal']
assert s['rounds'][0]['status']=='completed'
assert pathlib.Path('.lemurs/plans/feature/plan.md').read_text().count('[done]')==1
PYPREP
)

test_worktree_setup_recovery() (
  local output status=0
  new_repo worktree-setup-recovery
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get worktree-setup)" none || return 1
  printf 'echo missing dependency >&2\nexit 26\n' >.lemurs/setup.sh
  for value in /tmp/setup.sh ../setup.sh .lemurs/../setup.sh missing; do
    if HOME="$TEST_HOME" "$LEMURS" config set worktree-setup "$value" >/dev/null 2>&1; then fail 'unsafe setup path accepted'; return 1; fi
  done
  if HOME="$TEST_HOME" "$LEMURS" config --global set worktree-setup none >/dev/null 2>&1; then fail 'global setup accepted'; return 1; fi
  HOME="$TEST_HOME" "$LEMURS" config set worktree-setup .lemurs/setup.sh >/dev/null || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get worktree_setup)" .lemurs/setup.sh || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get worktree-setup-keep)" none || return 1
  for value in ../node_modules /tmp/node_modules . 'node_*' 'a,,b'; do
    if HOME="$TEST_HOME" "$LEMURS" config set worktree-setup-keep "$value" >/dev/null 2>&1; then fail "unsafe kept path accepted: $value"; return 1; fi
  done
  if HOME="$TEST_HOME" "$LEMURS" config --global set worktree-setup-keep node_modules >/dev/null 2>&1; then fail 'global kept paths accepted'; return 1; fi
  HOME="$TEST_HOME" "$LEMURS" config set worktree-setup-keep node_modules,packages/app/node_modules >/dev/null || return 1
  assert_output_contains "$(HOME="$TEST_HOME" "$LEMURS" config)" 'worktree_setup_keep=node_modules,packages/app/node_modules (project)' || return 1
  activate_plan feature || return 1
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || status=$?
  [ "$status" -ne 0 ] || { fail 'failed setup published'; return 1; }
  assert_not_contains "$MOCK_LOG" '--- Logical commit grouping adjustment ---' || return 1
  assert_output_contains "$output" 'exit status 26' || return 1
  output=$(HOME="$TEST_HOME" "$LEMURS" pr feature 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Failed phase: setup' || return 1
  assert_output_contains "$output" 'Recovery: lemurs mort feature' || return 1
  assert_output_contains "$output" 'fresh worktrees' || return 1
  assert_status_json feature || return 1
  cp .lemurs/plans/feature/plan.md "$TEST_HOME/completed-plan"
  cp .lemurs/plans/feature/tdd.json "$TEST_HOME/tdd-before"
  output=$(HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --latest 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Revision draft saved' || return 1
  output=$(HOME="$TEST_HOME" MOCK_ACTION=abandon_revision "$LEMURS" maurice feature 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Revision abandoned' || return 1
  printf 'mkdir -p .lemurs\necho ready >.lemurs/dependency\n' >.lemurs/setup.sh
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort --latest 2>&1) || { fail "$output"; return 1; }
  assert_delivery_completion "$output" || return 1
  cmp .lemurs/plans/feature/plan.md "$TEST_HOME/completed-plan" || return 1
  cmp .lemurs/plans/feature/tdd.json "$TEST_HOME/tdd-before" || return 1
  python3 - <<'PYSETUP' || return 1
import json, pathlib
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert s['stage'] == 'author-review'
failed = s['preparations'][0]
assert failed['failure']['phase'] == 'setup'
assert pathlib.Path(failed['path']).is_dir() and pathlib.Path(failed['failure']['evidence']).is_file()
PYSETUP
  if output=$(HOME="$TEST_HOME" "$LEMURS" mort --latest 2>&1); then fail 'settled delivery selected'; return 1; fi
  assert_output_contains "$output" 'no active plans or unfinished deliveries' || return 1
)

test_correction_preparation_recovery() (
  local scenario=$1 output status=0 published
  new_repo "correction-preparation-$scenario"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan feature || return 1
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  published=$(git rev-parse HEAD)
  python3 - "$TEST_HOME/mock-github.json" <<'PYCOMMENT' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text())
s['feedback']['issues/1/comments'] = [[{'id': 10, 'body': 'Correct the feature', 'user': {'login': 'author', 'type': 'User'}}]]
p.write_text(json.dumps(s))
PYCOMMENT
  export MOCK_STATE_DIR="$TEST_HOME/correction-sequence" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt"
  export MOCK_IMPLEMENT_SEQUENCE=first-correction,second-correction
  case "$scenario" in
    history) export MOCK_CLOVER_SEQUENCE=approve,approve,revise,approve MOCK_GROUPING_ACTION=title ;;
    history-decision) export MOCK_CLOVER_SEQUENCE=approve,approve,revise,approve MOCK_GROUPING_RESULT=history ;;
    defect) export MOCK_CLOVER_SEQUENCE=approve,approve,replan,approve ;;
    grouping-defect)
      export MOCK_FEEDBACK_GROUP=C001
      export MOCK_FEEDBACK_VERIFY='test "$(cat feature.txt)" = second-correction'
      export MOCK_GROUPING_RESULT=blocked MOCK_GROUPING_DETAILS='Correct feature.txt before publication' ;;
    verification) export MOCK_FEEDBACK_VERIFY='echo correction-check-failed >&2; exit 23' MOCK_GROUPING_RESULT=escalate ;;
    setup)
      printf 'exit 28\n' >.lemurs/setup.sh
      HOME="$TEST_HOME" "$LEMURS" config set worktree-setup .lemurs/setup.sh >/dev/null || return 1 ;;
  esac
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --fix 2>&1) || status=$?
  if [ "$scenario" = history-decision ]; then
    [ "$status" -ne 0 ] || { fail 'history blocker published'; return 1; }
    assert_output_contains "$output" 'History decision required:' || return 1
    [ ! -d .lemurs/plans/feature-fix-002 ] || { fail 'history blocker created coding work'; return 1; }
    HOME="$TEST_HOME" python3 -B - "$PROJECT_DIR/lib" <<'PYBLOCKED' || return 1
import pathlib, sys
sys.path.insert(0, sys.argv[1])
import delivery as d
root = pathlib.Path.cwd()
parent = root / '.lemurs/plans/feature'
issue = {'id': 'history-blocker', 'hash': 'saved', 'body': 'Accept combined history', 'author': 'clover', 'source': 'preparation'}
assert d.feedback_begin(root, parent, internal=issue) == 'feature-fix-002'
PYBLOCKED
    output=$(HOME="$TEST_HOME" MOCK_PR_REVIEW_OUTCOME=history feedback_terminal eof "$LEMURS" pr feature --review 2>&1) || { fail "$output"; return 1; }
    : >"$MOCK_LOG"
    output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Reviewed corrections pushed:' || return 1
    assert_contains "$MOCK_LOG" 'Independently verify the retained history-only decision' || return 1
    assert_not_contains "$MOCK_LOG" '--- GitHub correction planning ---' || return 1
    assert_not_contains "$MOCK_LOG" '--- Selected task ---' || return 1
    assert_equals "$(git log -1 --format=%s)" 'Clarify correction behavior' || return 1
    git merge-base --is-ancestor "$published" HEAD || return 1
    python3 - <<'PYHISTORY' || return 1
import json, pathlib
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert [r['status'] for r in s['rounds']] == ['superseded', 'completed']
assert s['rounds'][-1]['preparation_only'] and s['history_decision']['confirmation']
draft = pathlib.Path('.lemurs/plans/feature-fix-002')
assert not (draft / 'history/activation.md').exists()
assert 'status: draft' in (draft / 'plan.md').read_text() and 'T001 [pending]' in (draft / 'plan.md').read_text()
assert s['delivery_grouping'][0]['title'] == 'Feature and corrected behavior'
PYHISTORY
    return 0
  fi
  case "$scenario" in
    history|defect|grouping-defect)
      [ "$status" -eq 0 ] || { fail "$output"; return 1; }
      assert_output_contains "$output" 'Reviewed corrections pushed:' || return 1
      git merge-base --is-ancestor "$published" HEAD || return 1
      if [ "$scenario" = history ]; then
        assert_contains "$TEST_HOME/grouping-prompt" 'Preparation feedback: conventions and readability reviewed' || return 1
        assert_equals "$(git log -1 --format=%s)" 'Clarify the delivered behavior' || return 1
      else
        assert_output_contains "$output" 'Preparation found a code defect' || return 1
        assert_equals "$(cat feature.txt)" second-correction || return 1
        python3 - <<'PYCARRY' || return 1
import json, pathlib
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert [r['status'] for r in s['rounds']] == ['superseded', 'completed']
assert s['rounds'][1]['carried'] == [s['rounds'][0]['plan']]
assert s['preparations'][-1]['specification']['scope'] == [r['plan'] for r in s['rounds']]
PYCARRY
      fi ;;
    *)
      [ "$status" -ne 0 ] || { fail 'failed correction published'; return 1; }
      if [ "$scenario" = verification ]; then
        assert_contains "$TEST_HOME/grouping-prompt" 'correction-check-failed' || return 1
      else
        [ ! -f "$TEST_HOME/grouping-prompt" ] || { fail 'setup failure reached regrouping'; return 1; }
      fi
      python3 - "$published" <<'PYHEAD' || return 1
import json, pathlib, sys
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert s['prs']['draft']['headRefOid'] == sys.argv[1]
PYHEAD
      ;;
  esac
)

test_handoff_recovery() (
  local scenario=$1 output draft
  new_repo "handoff-recovery-$scenario"
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  draft=$(git branch --show-current)
  git switch -q master || return 1
  printf 'advanced\n' >base.txt
  git add base.txt && git commit -qm 'Advance base after draft publication' && git push -q origin master || return 1
  git switch -q "$draft" || return 1
  unset REVIEW_FEEDBACK
  if [ "$scenario" = paused ]; then
    HOME="$TEST_HOME" python3 -B - "$PROJECT_DIR/lib" <<'PYPAUSE' || return 1
import pathlib, sys
sys.path.insert(0, sys.argv[1])
import delivery as d
root = pathlib.Path.cwd()
plan = root / '.lemurs/plans/feature'
d.author_approve(root, plan)
assert d.compatibility_begin(root, plan, '3') == 'selection'
s = d.delivery_state(root, plan)[1]
assert s['stage'] == 'colleague-preparation' and s['active_role'] == 'draft'
assert s['author_approval'] == s['accepted'] and not s['pending']
PYPAUSE
    cp .lemurs/plans/feature/delivery.json "$TEST_HOME/paused-delivery"
    output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'No new actionable feedback' || return 1
    cmp -s .lemurs/plans/feature/delivery.json "$TEST_HOME/paused-delivery" || { fail 'no-feedback recovery changed handoff'; return 1; }
    python3 - "$TEST_HOME/mock-github.json" <<'PYCOMMENT' || return 1
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = json.loads(p.read_text())
s['feedback']['issues/1/comments'] = [[{'id': 10, 'body': 'Test failure: correct feature.txt', 'user': {'login': 'author', 'type': 'User'}}]]
p.write_text(json.dumps(s))
PYCOMMENT
    if output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --handoff 2>&1); then
      fail 'handoff ignored outstanding feedback'; return 1
    fi
    assert_output_contains "$output" 'new submitted feedback requires classification' || return 1
    : >"$MOCK_LOG"
    output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_IMPLEMENT_CONTENT=corrected "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Reviewed corrections pushed:' || return 1
    assert_contains "$MOCK_LOG" '--- Julien feedback planning review ---' || return 1
    assert_contains "$MOCK_LOG" '--- Clover task review ---' || return 1
    assert_equals "$(cat feature.txt)" corrected || return 1
    python3 - <<'PYFIX' || return 1
import json, pathlib
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert s['stage'] == 'author-review' and s['rounds'][-1]['status'] == 'completed'
assert not s.get('author_approval') and not s.get('ci')
assert any(c['status'] == 'selection' for c in s['compatibilities'])
assert s['compatibility']['status'] == 'passed'
PYFIX
  fi
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" MOCK_GH_CI_SUCCESS=1 "$LEMURS" pr feature --handoff 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Colleague PR ready:' || return 1
  if [ "$scenario" = fresh ]; then
    assert_contains "$MOCK_LOG" '--- Base compatibility check selection ---' || return 1
    assert_contains "$MOCK_LOG" 'Prior review: none' || return 1
  fi
  python3 - <<'PYHANDOFF' || return 1
import json, pathlib
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert s['stage'] == 'colleague-review' and s['ci']['result'] == 'passed'
assert s['author_approval']['tree'] == s['accepted']['tree']
assert s['compatibility']['status'] == 'passed'
PYHANDOFF
)

test_base_integration_retained() (
  local output pin base i
  new_repo base-integration-retained
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  printf 'def old(): return 1\n' >api.py
  printf 'import api, pathlib\nassert api.new() == 2\nfor p in pathlib.Path(".").glob("caller*.py"): exec(p.read_text())\n' >check.py
  printf '__pycache__/\n' >>.gitignore
  git add -A && git commit -qm 'Initial API' && git push -q origin master || return 1
  export MOCK_GROUP_VERIFY='python3 check.py' MOCK_BASE_CHECK='python3 check.py'
  activate_plan feature || return 1
  pin=$(git rev-parse HEAD)
  for i in {1..14}; do
    printf 'import api\nassert api.old() == 1\n' >"caller$i.py"
    printf 'def old(): return 1\n# base change %s\n' "$i" >api.py
    git add -A && git commit -qm "Base change $i" || return 1
  done
  base=$(git rev-parse HEAD)
  git push -q origin master || return 1
  export MOCK_IMPLEMENT_FILE="$TEST_REPO/api.py" MOCK_IMPLEMENT_CONTENT='def new(): return 2'
  if output=$(HOME="$TEST_HOME" MOCK_FEEDBACK_RESULT=escalate "$LEMURS" mort feature 2>&1); then
    fail 'expected retained blocked correction'; return 1
  fi
  python3 - "$pin" <<'PYSAVED' || return 1
import json, pathlib, sys
p = pathlib.Path('.lemurs/plans/feature/delivery.json')
s = json.loads(p.read_text())
r = s['rounds'][-1]
assert s['start'] == sys.argv[1] and r['status'] == 'planning' and r['internal']
assert len(s['commits']) == 1
assert 'status: completed' in pathlib.Path('.lemurs/plans/feature/plan.md').read_text()
assert pathlib.Path('.lemurs/plans', r['plan'], 'feedback-candidate/revision.md').exists()
del r['base_integration']
p.write_text(json.dumps(s) + '\n')
PYSAVED
  # The draft has no activation snapshot. Review the advanced target against the accepted source.
  base=$(git commit-tree "$base^{tree}" -p "$base" -m 'Advance target before correction') || return 1
  git push -q origin "$base:refs/heads/master" || return 1
  output=$(HOME="$TEST_HOME" MOCK_RESOLVE_BASE_API=1 "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Author draft ready:' || return 1
  python3 - "$pin" "$base" <<'PYRESUMED' || return 1
import json, pathlib, subprocess, sys
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
r = s['rounds'][0]; m = r['base_integration']
assert len(s['rounds']) == 1 and r['status'] == 'completed' and m['phase'] == 'completed'
assert s['start'] == sys.argv[1] and m['base'] == sys.argv[2]
assert len(s['commits']) == 2 and s['commits'][0]['head'] == m['feature']
parents = subprocess.check_output(['git', 'rev-list', '--parents', '-n', '1', m['head']], text=True).split()
assert parents == [m['head'], m['feature'], m['base']]
assert s['compatibility']['status'] == 'passed' and not s['compatibility']['ancestral']
assert s['compatibility']['results'] and s['compatibility']['review']
assert s['prs']['draft']['headRefOid'] == subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
assert subprocess.check_output(['git', 'rev-parse', 'HEAD^2'], text=True).strip() == m['base']
subprocess.run(['python3', 'check.py'], check=True)
PYRESUMED
  local head
  head=$(git rev-parse HEAD)
  output=$(HOME="$TEST_HOME" "$LEMURS" pr feature --fix 2>&1) || { fail "$output"; return 1; }
  assert_equals "$(git rev-parse HEAD)" "$head" || return 1
)

test_base_planning_result() (
  local scenario=$1 output status=0
  new_repo "base-planning-$scenario"
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  printf 'advanced\n' >base.txt
  git add base.txt && git commit -qm 'Advance base' && git push -q origin master || return 1
  export MOCK_BASE_PLANNING=$scenario MOCK_BASE_DETAILS='Resolve the runbook convention conflict.'
  case "$scenario" in
    failed) export MOCK_BASE_STATUS=23 ;;
    escalate) export MOCK_BASE_ESCALATION_REVIEW=escalate ;;  # Julien confirms that the user decides.
    cancelled) export MOCK_BASE_STATUS=130 ;;
  esac
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || status=$?
  local expected=5
  case "$scenario" in escalate) expected=3 ;; failed) expected=4 ;; cancelled) expected=130 ;; esac
  assert_equals "$status" "$expected" || { fail "$output"; return 1; }
  case "$scenario" in
    escalate)
      assert_output_contains "$output" "$MOCK_BASE_DETAILS" || return 1
      assert_output_contains "$output" 'Recovery: lemurs maurice feature' || return 1
      assert_output_contains "$output" 'Run summary: escalated' || return 1 ;;
    cancelled) assert_equals "$status" 130 || return 1 ;;
    failed) assert_output_contains "$output" 'provider failed (exit status 23)' || return 1 ;;
    malformed) assert_output_contains "$output" 'invalid commands' || return 1 ;;
    *) assert_output_contains "$output" 'missing or invalid output' || return 1 ;;
  esac
  if [ "$scenario" != cancelled ]; then assert_output_contains "$output" 'Report:' || return 1; fi
  if [ "$scenario" = escalate ]; then
    assert_contains "$MOCK_LOG" 'Review kind: base-failure' || return 1
    assert_not_contains "$MOCK_LOG" 'Review kind: base-checks' || return 1
  else
    assert_not_contains "$MOCK_LOG" '--- Julien base compatibility review ---' || return 1
  fi
  python3 - "$scenario" <<'PYRESULT' || return 1
import hashlib, json, pathlib, sys
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
r = s['compatibility']; p = r['planning_result']
assert not s['prs'] and not r['results'] and r['status'] == 'selection'
assert p['outcome'] == (sys.argv[1] if sys.argv[1] in ('escalate', 'cancelled') else 'failed')
assert hashlib.sha256(pathlib.Path(p['path']).read_bytes()).hexdigest() == p['hash']
PYRESULT
  if [ "$scenario" = escalate ]; then
    output=$(HOME="$TEST_HOME" "$LEMURS" pr feature 2>&1) || return 1
    assert_output_contains "$output" "$MOCK_BASE_DETAILS" || return 1
    assert_status_json feature || return 1
    unset MOCK_BASE_PLANNING
    output=$(HOME="$TEST_HOME" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
    assert_output_contains "$output" 'Author draft ready:' || return 1
    output=$(HOME="$TEST_HOME" "$LEMURS" pr feature 2>&1) || return 1
    [[ "$output" != *'Retained Maurice base compatibility escalation'* ]] || return 1
    assert_status_json feature || return 1
  fi
)

# A base-checks revise past the shared goal recovery budget escalates; it never ends failed-permanent in silence.
test_base_checks_budget_exhausted() (
  local output status=0
  new_repo base-checks-budget
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  printf 'advanced\n' >base.txt
  git add base.txt && git commit -qm 'Advance base' && git push -q origin master || return 1
  export MOCK_BASE_CHECKS=revise
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature --max-retries 0 2>&1) || status=$?
  assert_equals "$status" 3 || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Base compatibility retry budget exhausted' || return 1
  python3 - <<'PYEVENTS' || return 1
import json
events = [json.loads(l) for l in open('.lemurs/plans/feature/events.jsonl')]
assert any(e['type'] == 'escalation' and 'base-checks-review' in e['data']['decision'] for e in events), events[-3:]
assert events[-1]['type'] == 'run_ended' and events[-1]['data']['status'] == 3, events[-1]
PYEVENTS
  report=$(find .lemurs/plans/feature/reviews -name '*base-checks-review.md' | tail -1)
  assert_contains "$report" 'TDD recovery owner: `goal`; remaining: 0' || return 1
  # The first selection had no base-checks review to answer, not the goal review's feedback.
  assert_contains "$TEST_HOME/base-planner-prompt" 'Prior review: none' || return 1
  # A rerun gives the retained revise to the selection and to Julien, so recovery converges.
  unset MOCK_BASE_CHECKS
  output=$(HOME="$TEST_HOME" "$LEMURS" mort feature --max-retries 3 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Author draft ready:' || return 1
  assert_contains "$TEST_HOME/base-planner-prompt" 'Prior review: Correct the feature for the advanced base' || return 1
  assert_contains "$TEST_HOME/base-reviewer-prompt" 'TDD recovery owner: `goal`; remaining: 0' || return 1
)

# An abandoned revision keeps its draft directory as evidence; the next correction takes the next free name.
test_correction_name_after_abandoned_revision() (
  local output draft
  new_repo correction-name-abandoned
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  export MOCK_STATE_DIR="$TEST_HOME/base-sequence" MOCK_IMPLEMENT_SEQUENCE=initial,corrected
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  output=$(HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice feature 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Revision draft saved' || return 1
  output=$(HOME="$TEST_HOME" MOCK_ACTION=abandon_revision "$LEMURS" maurice feature 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Revision abandoned' || return 1
  [ -f .lemurs/plans/feature-fix-001/plan.md ] || { fail 'abandoned draft not retained'; return 1; }
  cp .lemurs/plans/feature-fix-001/plan.md "$TEST_HOME/abandoned-plan"
  draft=$(git branch --show-current)
  git switch -q master || return 1
  printf 'advanced\n' >base.txt
  git add base.txt && git commit -qm 'Advance base' && git push -q origin master || return 1
  git switch -q "$draft" || return 1
  export MOCK_BASE_CHECK='test "$(git show HEAD:feature.txt)" = corrected'
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" MOCK_GH_CI_SUCCESS=1 "$LEMURS" pr feature --handoff 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Implementation completed: feature-fix-002' || return 1
  assert_output_contains "$output" 'Reviewed corrections pushed:' || return 1
  cmp .lemurs/plans/feature-fix-001/plan.md "$TEST_HOME/abandoned-plan" || return 1
  python3 - <<'PYNAME' || return 1
import json, pathlib
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
assert [(r['number'], r['plan'], r['status']) for r in s['rounds']] == [(2, 'feature-fix-002', 'completed')], s['rounds']
PYNAME
)

test_base_compatibility() (
  local scenario=$1 output original
  new_repo "base-compatibility-$scenario"
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  original=$(git rev-parse HEAD)
  printf 'advanced\n' >base.txt
  git add base.txt && git commit -qm 'Advance base' && git push -q origin master || return 1
  export MOCK_STATE_DIR="$TEST_HOME/base-sequence"
  if [ "$scenario" = correction ] || [ "$scenario" = escalated ]; then
    export MOCK_BASE_CHECK='test "$(git show HEAD:feature.txt)" = corrected'
    export MOCK_IMPLEMENT_SEQUENCE=initial,corrected
  fi
  # Maurice escalates a conflict a correction can fix: Julien's base-failure review decides, as for failed checks.
  if [ "$scenario" = escalated ]; then
    export MOCK_BASE_PLANNING=escalate MOCK_BASE_PLANNING_AFTER_FIRST=proposed
    export MOCK_BASE_DETAILS='Base script drives the old flow; needs a corrective task on the merged base.'
  fi
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Author draft ready:' || return 1
  if [ "$scenario" = escalated ]; then
    assert_contains "$MOCK_LOG" 'Review kind: base-failure' || return 1
    assert_contains "$MOCK_LOG" "$MOCK_BASE_DETAILS" || return 1
  fi
  assert_contains "$MOCK_LOG" '--- Base compatibility check selection ---' || return 1
  assert_contains "$MOCK_LOG" '--- Julien base compatibility review ---' || return 1
  for prompt in "$TEST_HOME/base-planner-prompt" "$TEST_HOME/base-reviewer-prompt"; do
    assert_contains "$prompt" 'Group checks run on their prepared logical commits' || return 1
    assert_contains "$prompt" 'Compatibility commands run on the merged snapshot' || return 1
    assert_contains "$prompt" 'does not alone invalidate its earlier check' || return 1
    assert_contains "$prompt" 'runbook/convention conflicts' || return 1
  done
  assert_not_contains "$MOCK_LOG" '--- Logical commit grouping adjustment ---' || return 1
  python3 - "$original" "$scenario" <<'PYBASE'
import json, pathlib, subprocess, sys
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
r = s['compatibility']
assert s['start'] == sys.argv[1] and r['status'] == 'passed' and r['review']
assert pathlib.Path('base.txt').exists() == (sys.argv[2] != 'clean'), 'base integration policy changed'
assert r['inputs']['base'] == subprocess.check_output(['git', 'rev-parse', 'master'], text=True).strip()
assert s['prs']['draft']['headRefOid'] == subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
if sys.argv[2] != 'clean':
    assert len(s['rounds']) == 1 and s['rounds'][0]['status'] == 'completed'
    assert any(r['status'] == 'failed' for r in s['compatibilities'])
if sys.argv[2] == 'escalated':
    assert s['rounds'][0]['base_integration']['phase'] == 'completed', s['rounds'][0]
    failed = [r for r in s['compatibilities'] if r['status'] == 'failed']
    assert failed[0]['failure']['phase'] == 'planning' and failed[0]['planning_result']['outcome'] == 'escalate', failed
PYBASE
)

test_preparation_recovery() (
  local scenario=$1 output status=0 command='printf "preparation diagnostic\n" >&2; exit 23'
  new_repo "preparation-$scenario"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  export TEST_HOME MOCK_STATE_DIR="$TEST_HOME/sequence"
  case "$scenario" in
    inherited)
      mkdir -p "$TEST_HOME/bin"
      cat >"$TEST_HOME/bin/preparation-check" <<'CHECK'
#!/bin/bash
[ "$PREPARATION_TOKEN" = inherited ] || exit 41
case "$PWD" in */lemurs/worktrees/*) ;; *) exit 42 ;; esac
test -f feature.txt
CHECK
      chmod +x "$TEST_HOME/bin/preparation-check"
      printf 'export PREPARATION_TOKEN=login-shell\ncd /\n' >"$TEST_HOME/.bash_profile"
      export PATH="$TEST_HOME/bin:$PATH" PREPARATION_TOKEN=inherited
      command=preparation-check ;;
    history)
      command='git diff --check'
      export MOCK_CLOVER_SEQUENCE=approve,approve,revise,approve MOCK_GROUPING_ACTION=title ;;
    title) export MOCK_GROUPING_ACTION=title ;;
    refused)
      # Mort's first proposal is refused by Lemurs; the refusal goes back to Mort instead of ending the run.
      command='git diff --check'
      export MOCK_CLOVER_SEQUENCE=approve,approve,revise,approve MOCK_GROUPING_ACTION_SEQUENCE=empty,title ;;
    escalate)
      export MOCK_GROUPING_RESULT=escalate MOCK_GROUPING_DETAILS='Required toolchain unavailable; restore the environment' ;;
    blocked)
      command='test "$(cat feature.txt)" = corrected'
      export MOCK_GROUPING_RESULT=blocked MOCK_GROUPING_DETAILS='Concrete code defect: feature.txt must contain corrected'
      export MOCK_IMPLEMENT_SEQUENCE=initial,corrected MOCK_FEEDBACK_GROUP=C001 ;;
  esac
  MOCK_GROUP_VERIFY="$command" activate_plan feature || return 1
  : >"$MOCK_LOG"
  output=$(HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature 2>&1) || status=$?
  assert_launch_speed unspecified || return 1
  case "$scenario" in
    inherited|history|refused|blocked)
      [ "$status" -eq 0 ] || { fail "$output"; return 1; }
      assert_delivery_completion "$output" || return 1
      assert_output_contains "$output" 'Author draft ready:' || return 1
      if [ "$scenario" = history ]; then
        assert_equals "$(git log -1 --format=%s)" 'Clarify the delivered behavior' || return 1
        assert_contains "$TEST_HOME/grouping-prompt" 'Preparation feedback: conventions and readability reviewed' || return 1
      elif [ "$scenario" = refused ]; then
        assert_equals "$(git log -1 --format=%s)" 'Clarify the delivered behavior' || return 1
        assert_output_contains "$output" 'Grouping refused: lemurs: delivery: grouping must be a nonempty list' || return 1
        assert_contains "$TEST_HOME/grouping-prompt" 'Lemurs refused the previous grouping proposal: lemurs: delivery: grouping must be a nonempty list' || return 1
        assert_contains "$TEST_HOME/grouping-prompt" 'Preparation feedback: conventions and readability reviewed' || return 1
        for prompt in "$TEST_HOME/grouping-prompt" "$TEST_HOME/history-prompt"; do
          assert_contains "$prompt" 'fixed history boundary' || return 1
        done
      elif [ "$scenario" = blocked ]; then
        assert_output_contains "$output" 'Preparation found a code defect' || return 1
        assert_equals "$(cat feature.txt)" corrected || return 1
      fi ;;
    *)
      [ "$status" -ne 0 ] || { fail 'failed preparation published'; return 1; }
      case "$output" in *'Run summary: completed'*) fail 'premature completion'; return 1 ;; esac
      assert_not_contains "$MOCK_LOG" '--- GitHub correction planning ---' || return 1
      assert_equals "$(printf '%s\n' "$output" | grep -c 'Preparing logical draft commits')" 1 || return 1
      if [ "$scenario" = evidence ]; then
        assert_contains "$TEST_HOME/grouping-prompt" 'Preparation feedback: lemurs: delivery: intermediate verification failed' || return 1
        assert_contains "$TEST_HOME/grouping-prompt" 'exit status 23' || return 1
        assert_not_contains "$TEST_HOME/grouping-prompt" 'Review feedback: task implementation' || return 1
      elif [ "$scenario" = escalate ]; then
        assert_contains "$TEST_HOME/grouping-prompt" 'LEMURS_GROUPING: proposed|blocked|escalate' || return 1
        assert_output_contains "$output" 'Required toolchain unavailable' || return 1
        [ ! -d .lemurs/plans/feature-fix-001 ] || return 1
      else
        assert_output_contains "$output" 'group membership or order' || return 1
      fi
      python3 - <<'PYPREPARATION' || return 1
import json, pathlib, subprocess
s = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())
p = s['preparation']; failure = p['failure']
assert not p['complete'] and pathlib.Path(p['path']).is_dir()
assert failure['exit_status'] == 23 and 'exit 23' in failure['command']
assert 'preparation diagnostic' in pathlib.Path(failure['evidence']).read_text()
assert s['stage'] == 'draft-preparation' and not s['rounds'] and not s['prs']
assert subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip() == s['accepted']['head']
assert not subprocess.check_output(['git', 'status', '--porcelain'], text=True).strip()
PYPREPARATION
      ;;
  esac
)

run_test() {
  test_name=$1
  shift
  grep -Fxq -- "$test_name" "$LEMURS_TEST_SELECTION" || return 0
  local started=$SECONDS outcome
  printf 'test: %s\n' "$test_name"
  if ( "$@" ); then
    outcome=passed
    PASS_COUNT=$((PASS_COUNT + 1))
    printf '  ok\n'
  else
    outcome=failed
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf '  FAIL\n'
  fi
  printf '%s\t%s\t%s\n' "$((SECONDS - started))" "$outcome" "$test_name" >>"$LEMURS_TEST_TIMINGS"
}

test_coordination() {
  python3 "$PROJECT_DIR/tests/coordination.py" "$LEMURS" "$TEST_TMP/coordination-$1" "$1"
}

test_principles() (
  local provider role
  export PRINCIPLES_RUNNER="$PROJECT_DIR/tests/principles.py"
  export PRINCIPLES_CAPTURE_DIR="${PRINCIPLES_CAPTURE_DIR:-$TEST_TMP/principles-capture}"
  mkdir -p "$PRINCIPLES_CAPTURE_DIR"
  for provider in codex claude; do
    new_repo "principles-$provider"
    cd "$TEST_REPO" || return 1
    init_repo "$provider" || return 1
    printf 'CHECKED_GUIDANCE\n' >AGENTS.md
    printf 'CHECKED_GUIDANCE\n' >CLAUDE.md
    printf 'PRIVATE_GUIDANCE\n' >.lemurs/instructions.md
    git add AGENTS.md CLAUDE.md && git commit -qm 'Synthetic guidance' || return 1
    git push -q origin master || return 1
    activate_plan principles || return 1
    send_interactive_confirmations 1 "$(mock_provider_done_count)" |
      HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort principles --interactive >/dev/null || return 1
    HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice principles --retro >/dev/null || return 1
    activate_plan replan || return 1
    if HOME="$TEST_HOME" MOCK_REVIEW=replan MOCK_REPLAN_RESULT=escalate "$LEMURS" mort replan >/dev/null 2>&1; then
      fail 'expected replan escalation'; return 1
    fi
    # Exercise instruction-directory selection without leaking default contents.
    mkdir -p "$TEST_HOME/custom"
    cp "$PROJECT_DIR"/instructions/*.md "$TEST_HOME/custom/"
    printf '# Custom principles\nCUSTOM_PRINCIPLES\n' >"$TEST_HOME/custom/principles.md"
    HOME="$TEST_HOME" LEMURS_INSTRUCTIONS_DIR="$TEST_HOME/custom" MOCK_ACTION=save \
      "$LEMURS" maurice --new custom >/dev/null || return 1
  done
  [ "${PRINCIPLES_BASELINE:-0}" != 1 ] || return 0
  python3 "$PRINCIPLES_RUNNER" check "$PRINCIPLES_CAPTURE_DIR" || return 1
)

test_external_worktree_launch_guard() (
  local output legacy
  new_repo external-launch-guard
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  legacy="$TEST_REPO/.lemurs/.delivery-worktrees/example/red-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  git worktree add --detach "$legacy" HEAD >/dev/null 2>&1 || return 1
  : >"$MOCK_LOG"
  if output=$(HOME="$TEST_HOME" "$LEMURS" maurice --new blocked 2>&1); then
    fail 'provider launched with legacy worktrees'; return 1
  fi
  assert_output_contains "$output" 'run: lemurs migrate-worktrees --yes' || return 1
  assert_not_contains "$MOCK_LOG" 'PROMPT=' || return 1
  [ ! -e .lemurs/plans/blocked ] || { fail 'refused meeting left a draft'; return 1; }
  assert_dir "$legacy" || return 1
  git worktree list --porcelain | grep -Fqx "worktree $legacy" || return 1
)

# maurice --message --no-start --json answers an escalation without a terminal (docs/planning.md).
test_maurice_message_json() (
  local status sleeper runs
  run_message() {
    status=0
    HOME="$TEST_HOME" "$@" </dev/null >"$TEST_HOME/out" 2>"$TEST_HOME/err" || status=$?
  }
  json_field() {
    python3 -c '
import json, sys
lines = open(sys.argv[1]).read().splitlines()
assert len(lines) == 1, lines
data = json.loads(lines[0])
assert list(data) == ["interface", "plan", "outcome", "questions", "reason", "next_command", "requests", "message", "waiting_for", "authority", "delegation"], data
assert data["requests"] == [], data
assert data["delegation"] == ["plan"] and data["authority"] == ("delegation:plan" if data["outcome"] == "approved" else None), data
assert data["waiting_for"] == ("question" if data["outcome"] == "questions_remain" else "nothing"), data
assert data["interface"] == 1, data
print(json.dumps(data[sys.argv[2]]))
' "$TEST_HOME/out" "$1"
  }
  run_started() { grep -c '"run_started"' ".lemurs/plans/$1/events.jsonl"; }
  new_repo "maurice-message-json"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  delegate plan

  # Escalate, answer with --no-start --json, then resume with a separate Mort run.
  write_active_plan esc || return 1
  run_message env MOCK_REVIEW=escalate MOCK_USER_DECISION='choose the API shape' "$LEMURS" mort esc
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_run_ended esc 3 escalated || return 1
  assert_status_json esc 'choose the API shape' || return 1
  assert_contains .lemurs/plans/esc/plan.md 'T001 [blocked]' || return 1
  runs=$(run_started esc)
  run_message env MOCK_ACTION=unblock "$LEMURS" maurice esc --message 'Use shape A' --no-start --json
  assert_equals "$status" 0 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field outcome)" '"approved"' || return 1
  assert_equals "$(json_field plan)" '"esc"' || return 1
  assert_equals "$(json_field questions)" '[]' || return 1
  assert_equals "$(json_field reason)" 'null' || return 1
  assert_equals "$(json_field next_command)" '"lemurs mort esc"' || return 1
  assert_contains "$TEST_HOME/err" 'Run: lemurs mort esc' || return 1
  assert_contains .lemurs/plans/esc/plan.md 'T001 [pending]' || return 1
  assert_equals "$(run_started esc)" "$runs" || { fail 'maurice --no-start started Mort'; return 1; }
  run_message "$LEMURS" mort esc
  assert_equals "$status" 0 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_run_ended esc 0 completed || return 1
  assert_contains .lemurs/plans/esc/plan.md 'T001 [done]' || return 1

  # Questions remain: exit 3 with the candidate's Open Questions.
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new open </dev/null >/dev/null 2>&1 || return 1
  run_message env MOCK_ACTION=save "$LEMURS" maurice open --message 'Not sure yet' --no-start --json
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field outcome)" '"questions_remain"' || return 1
  assert_equals "$(json_field questions)" '["Resolve product and architectural questions before activation."]' || return 1
  assert_equals "$(json_field next_command)" 'null' || return 1

  # Rejected: Lemurs refuses the candidate, exit 5 with the cause.
  run_message env MOCK_ACTION=mutate_created "$LEMURS" maurice open --message 'Approve' --no-start --json
  assert_equals "$status" 5 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field outcome)" '"rejected"' || return 1
  assert_equals "$(json_field reason)" '"candidate changed its created metadata"' || return 1
  # A deletion request never reads stdin under --message; the plan is kept.
  run_message env MOCK_ACTION=request_delete "$LEMURS" maurice open --message 'Delete it' --no-start --json
  assert_equals "$status" 5 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field reason)" '"deletion needs an interactive Maurice meeting"' || return 1
  assert_contains .lemurs/plans/open/plan.md 'status: draft' || return 1

  # Approved while another execution holds the repository lock: Mort is not started, exit 4.
  sleep 60 &
  sleeper=$!
  mkdir .lemurs/.lock && printf '%s\n' "$sleeper" >.lemurs/.lock/pid || { kill "$sleeper"; return 1; }
  run_message env MOCK_ACTION=activate "$LEMURS" maurice open --message 'Approve'
  kill "$sleeper"; wait "$sleeper" 2>/dev/null
  rm -r .lemurs/.lock || return 1
  assert_equals "$status" 4 || { fail "$(cat "$TEST_HOME/out" "$TEST_HOME/err")"; return 1; }
  assert_contains "$TEST_HOME/out" 'Plan approved; another execution is active.' || return 1
  [ ! -e .lemurs/plans/open/events.jsonl ] || ! grep -q run_started .lemurs/plans/open/events.jsonl ||
    { fail 'Mort started while locked'; return 1; }

  # Usage: --json needs --message and --no-start.
  for args in 'open --json''open --message x --json' 'open --json --no-start'; do
    run_message "$LEMURS" maurice $args
    assert_equals "$status" 64 || { fail "maurice $args: $(cat "$TEST_HOME/err")"; return 1; }
    [ ! -s "$TEST_HOME/out" ] || { fail "maurice $args wrote stdout"; return 1; }
  done
)

# The --json result says what Maurice last said and what it waits for (docs/planning.md).
test_maurice_message_closing() (
  local status
  run_message() {
    status=0
    HOME="$TEST_HOME" "$@" </dev/null >"$TEST_HOME/out" 2>"$TEST_HOME/err" || status=$?
  }
  json_field() {
    python3 -B "$PROJECT_DIR/tests/status_json.py" "$PROJECT_DIR/docs/schemas/meeting.schema.json" --record "$TEST_HOME/out" ||
      { fail "result disagrees with docs/schemas/meeting.schema.json: $(cat "$TEST_HOME/out")"; return 1; }
    python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1]))[sys.argv[2]]))' "$TEST_HOME/out" "$1"
  }
  new_repo "maurice-message-closing"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new ready </dev/null >/dev/null 2>&1 || return 1
  # The 2026-12-10 gap: a draft without Open Questions whose Maurice wants an approval.
  python3 - <<'PYREADY' || return 1
import pathlib, re
p = pathlib.Path('.lemurs/plans/ready/plan.md')
p.write_text(re.sub(r'## Open Questions\n.*?(?=## )', '', p.read_text(), flags=re.S))
PYREADY
  run_message env MOCK_ACTION=save MOCK_MEETING_RESULT='{"result":"approval"}' \
    MOCK_MEETING_MESSAGE=$'Walkthrough: two tasks.\nApprove the complete plan to activate it.' \
    "$LEMURS" maurice ready --message 'Draft it' --no-start --json
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field outcome)" '"questions_remain"' || return 1
  assert_equals "$(json_field waiting_for)" '"approval"' || return 1
  assert_equals "$(json_field message)" '"Walkthrough: two tasks.\nApprove the complete plan to activate it."' || return 1
  assert_equals "$(json_field questions)" '["Approve the complete plan: ready"]' || return 1
  assert_equals "$(json_field reason)" 'null' || return 1
  assert_contains "$TEST_HOME/err" 'Approve the complete plan to activate it.' || return 1
  [ ! -e .lemurs/plans/ready/meeting-result.json ] || { fail 'meeting result was retained'; return 1; }

  # A question Maurice asks outside Open Questions is still returned.
  run_message env MOCK_ACTION=save MOCK_MEETING_RESULT='{"result":"question","questions":["Which API shape?"]}' \
    "$LEMURS" maurice ready --message 'Continue' --no-start --json
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field waiting_for)" '"question"' || return 1
  assert_equals "$(json_field questions)" '["Which API shape?"]' || return 1
  assert_equals "$(json_field message)" 'null' || return 1

  # Maurice needs nothing and requested no approval: exit 5 with its reason, never an empty question list.
  run_message env MOCK_ACTION=save MOCK_MEETING_RESULT='{"result":"nothing"}' MOCK_MEETING_MESSAGE='Nothing needs fixing.' \
    "$LEMURS" maurice ready --message 'Investigate' --no-start --json
  assert_equals "$status" 5 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field outcome)" '"rejected"' || return 1
  assert_equals "$(json_field waiting_for)" '"nothing"' || return 1
  assert_equals "$(json_field reason)" '"Maurice kept the draft, asked nothing and requested no approval"' || return 1
  assert_equals "$(json_field message)" '"Nothing needs fixing."' || return 1

  # No result and no Open Questions: a provider contract failure, not a guess.
  for result in '' 'not JSON' '{"result":"later"}'; do
    run_message env MOCK_ACTION=save MOCK_MEETING_RESULT="$result" "$LEMURS" maurice ready --message 'Continue' --no-start --json
    assert_equals "$status" 5 || { fail "result '$result': $(cat "$TEST_HOME/err")"; return 1; }
    assert_equals "$(json_field reason)" '"Maurice returned no valid meeting result"' || return 1
    assert_equals "$(json_field questions)" '[]' || return 1
  done

  # Approved and refused results wait for nothing.
  delegate plan
  run_message env MOCK_ACTION=activate MOCK_MEETING_MESSAGE='Activated as approved.' \
    "$LEMURS" maurice ready --message 'Approve' --no-start --json
  assert_equals "$status" 0 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field outcome)" '"approved"' || return 1
  assert_equals "$(json_field waiting_for)" '"nothing"' || return 1
  assert_equals "$(json_field message)" '"Activated as approved."' || return 1
)

# Activation is Lemurs' act, and an approval nobody typed into a meeting needs an authority
# (docs/configuration.md#approval-delegation).
test_approval_delegation() (
  local status output
  run_message() {
    status=0
    HOME="$TEST_HOME" "$@" </dev/null >"$TEST_HOME/out" 2>"$TEST_HOME/err" || status=$?
  }
  json_field() {
    python3 -B "$PROJECT_DIR/tests/status_json.py" "$PROJECT_DIR/docs/schemas/meeting.schema.json" --record "$TEST_HOME/out" ||
      { fail "result disagrees with docs/schemas/meeting.schema.json: $(cat "$TEST_HOME/out")"; return 1; }
    python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1]))[sys.argv[2]]))' "$TEST_HOME/out" "$1"
  }
  approvals() {
    python3 -c 'import json, sys
print(json.dumps([json.loads(line)["data"] for line in open(sys.argv[1]) if "\"approval\"" in line]))' ".lemurs/plans/$1/events.jsonl"
  }
  new_repo "approval-delegation"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  # Off by default, project-only, and switched on only by the user at a terminal after a default-No confirmation.
  assert_output_contains "$(HOME="$TEST_HOME" "$LEMURS" config)" 'approval_delegation=none (default)' || return 1
  output=$(HOME="$TEST_HOME" "$LEMURS" config set approval-delegation plan </dev/null 2>&1) && { fail 'switched on without a terminal'; return 1; }
  assert_output_contains "$output" 'only by the user at a terminal' || return 1
  HOME="$TEST_HOME" "$LEMURS" config --global set approval-delegation none >/dev/null 2>&1; assert_equals "$?" 64 || return 1
  for output in '' plan,plan everything 'plan correction'; do
    if HOME="$TEST_HOME" TERMINAL_PROMPT='Delegate these approvals' feedback_terminal yes "$LEMURS" config set approval-delegation "$output" >/dev/null 2>&1; then
      fail "accepted approval_delegation '$output'"; return 1
    fi
  done
  HOME="$TEST_HOME" TERMINAL_PROMPT='Delegate these approvals' feedback_terminal no "$LEMURS" config set approval-delegation plan >/dev/null 2>&1 &&
    { fail 'a declined confirmation switched the delegation on'; return 1; }
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get approval-delegation)" none || return 1

  # A one-message approval without a terminal and without a delegation is not applied, in either form Maurice reports it.
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new ready >/dev/null 2>&1 || return 1
  for legacy in 0 1; do
    run_message env MOCK_ACTION=activate MOCK_LEGACY_ACTIVE="$legacy" "$LEMURS" maurice ready --message 'I approve the plan' --no-start --json
    assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
    assert_equals "$(json_field outcome)" '"questions_remain"' || return 1
    assert_equals "$(json_field waiting_for)" '"approval"' || return 1
    assert_equals "$(json_field reason)" "\"the approval was not applied: it needs the user at a terminal or approval_delegation 'plan'\"" || return 1
    assert_equals "$(json_field authority)" 'null' || return 1
    assert_equals "$(json_field delegation)" '[]' || return 1
    assert_contains .lemurs/plans/ready/plan.md 'status: draft' || return 1
    [ ! -e .lemurs/plans/ready/events.jsonl ] || { fail 'an unapplied approval was logged'; return 1; }
  done
  assert_contains "$MOCK_LOG" 'Never change the candidate status' || return 1
  assert_not_contains "$MOCK_LOG" "Treat the text above as the user's answer" || return 1

  # Maurice cannot switch the delegation on for itself: the value is restored and the approval is not applied.
  run_message env MOCK_ACTION=activate MOCK_SELF_DELEGATE=plan MOCK_SELF_DELEGATE_CONFIG="$TEST_REPO/.lemurs/config" \
    "$LEMURS" maurice ready --message 'I approve the plan' --no-start --json
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_contains "$TEST_HOME/err" "approval_delegation changed to 'plan' while this command ran; restored 'none'" || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get approval-delegation)" none || return 1

  # A delegation covers only its scopes; the one relied on is in the result, the output and the event log.
  HOME="$TEST_HOME" TERMINAL_PROMPT='Delegate these approvals' feedback_terminal yes "$LEMURS" config set approval-delegation correction,no-change >/dev/null 2>&1 || return 1
  assert_output_contains "$(HOME="$TEST_HOME" "$LEMURS" config)" 'approval_delegation=correction,no-change (project)' || return 1
  run_message env MOCK_ACTION=activate "$LEMURS" maurice ready --message 'I approve the plan' --no-start --json
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field delegation)" '["correction", "no-change"]' || return 1
  HOME="$TEST_HOME" "$LEMURS" config set approval-delegation none </dev/null >/dev/null 2>&1 || { fail 'switching off needed a terminal'; return 1; }
  delegate plan
  run_message env MOCK_ACTION=activate "$LEMURS" maurice ready --message 'I approve the plan' --no-start --json
  assert_equals "$status" 0 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field outcome)" '"approved"' || return 1
  assert_equals "$(json_field authority)" '"delegation:plan"' || return 1
  assert_contains "$TEST_HOME/err" 'Approval delegation in force: plan' || return 1
  assert_contains "$TEST_HOME/err" 'Authority relied on: delegation:plan' || return 1
  assert_contains .lemurs/plans/ready/plan.md 'status: active' || return 1
  assert_equals "$(approvals ready)" '[{"decision": "plan", "authority": "delegation", "scope": "plan"}]' || return 1

  # At the user's terminal a one-message approval is the user's own; no delegation is needed.
  delegate none
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new typed >/dev/null 2>&1 || return 1
  output=$(HOME="$TEST_HOME" MOCK_ACTION=activate feedback_terminal eof "$LEMURS" maurice typed --message 'I approve the plan' --no-start 2>&1) || { fail "$output"; return 1; }
  assert_output_contains "$output" 'Authority relied on: user' || return 1
  assert_equals "$(approvals typed)" '[{"decision": "plan", "authority": "user", "scope": null}]' || return 1

  # In a meeting the user is present: Lemurs activates on Maurice's report and logs no delegation.
  HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new met >/dev/null 2>&1 || return 1
  assert_contains .lemurs/plans/met/plan.md 'status: active' || return 1
  [ ! -e .lemurs/plans/met/meeting-result.json ] || { fail 'meeting result was retained'; return 1; }
)

# The user widens the delegation at the terminal while Lemurs commands run: a running command keeps the value
# it loaded and leaves the user's change in place; hand edits are still restored
# (docs/configuration.md#approval-delegation).
test_confirmed_delegation_widening() (
  local status output widen
  run_message() {
    status=0
    HOME="$TEST_HOME" "$@" </dev/null >"$TEST_HOME/out" 2>"$TEST_HOME/err" || status=$?
  }
  in_result() { python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1]))[sys.argv[2]]))' "$TEST_HOME/out" "$1"; }
  new_repo "confirmed-delegation-widening"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new ready >/dev/null 2>&1 || return 1
  HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new later >/dev/null 2>&1 || return 1

  # Confirmed at the terminal, a widening is applied while other Lemurs commands hold their locks.
  mkdir -p .lemurs/.lock .lemurs/.locks/plans/busy
  printf '%s\n' "$$" >.lemurs/.lock/pid; printf '%s\n' "$$" >.lemurs/.locks/plans/busy/pid
  output=$(HOME="$TEST_HOME" TERMINAL_PROMPT='Delegate these approvals' feedback_terminal yes "$LEMURS" config set approval-delegation no-change 2>&1) ||
    { fail "a confirmed widening was refused while a command ran: $output"; return 1; }
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get approval-delegation)" no-change || return 1
  output=$(HOME="$TEST_HOME" "$LEMURS" config set approval-delegation plan </dev/null 2>&1) && { fail 'widened without a terminal'; return 1; }
  rm -rf .lemurs/.lock .lemurs/.locks/plans/busy

  # A command running while the user confirms keeps its loaded value and does not write it back.
  widen="cd '$TEST_REPO' && HOME='$TEST_HOME' TERMINAL_PROMPT='Delegate these approvals' python3 '$PROJECT_DIR/tests/feedback-terminal.py' yes '$LEMURS' config set approval-delegation plan,no-change"
  run_message env MOCK_ACTION=activate MOCK_MEANWHILE="$widen" "$LEMURS" maurice ready --message 'I approve the plan' --no-start --json
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(in_result delegation)" '["no-change"]' || return 1
  assert_not_contains "$TEST_HOME/err" 'restored' || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get approval-delegation)" plan,no-change || return 1
  assert_contains .lemurs/plans/ready/plan.md 'status: draft' || return 1
  # The next command applies it.
  run_message env MOCK_ACTION=activate "$LEMURS" maurice ready --message 'I approve the plan' --no-start --json
  assert_equals "$status" 0 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(in_result authority)" '"delegation:plan"' || return 1

  # A hand edit is restored, also one that repeats a value the user confirmed before the command started.
  delegate none
  sleep 1
  run_message env MOCK_ACTION=activate MOCK_SELF_DELEGATE=plan,no-change MOCK_SELF_DELEGATE_CONFIG="$TEST_REPO/.lemurs/config" \
    "$LEMURS" maurice later --message 'I approve the plan' --no-start --json
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_contains "$TEST_HOME/err" "approval_delegation changed to 'plan,no-change' while this command ran; restored 'none'" || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get approval-delegation)" none || return 1
  assert_contains .lemurs/plans/later/plan.md 'status: draft' || return 1

  # A reviewer's control-state audit lets the user's confirmed change through and still stops on a hand edit.
  write_active_plan reviewed || return 1
  output=$(env HOME="$TEST_HOME" MOCK_JULIEN_MEANWHILE="${widen%plan,no-change}correction" "$LEMURS" mort reviewed 2>&1) ||
    { fail "a confirmed change failed the review audit: $output"; return 1; }
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get approval-delegation)" correction || return 1
  write_active_plan edited || return 1
  output=$(env HOME="$TEST_HOME" MOCK_JULIEN_MEANWHILE="printf 'approval_delegation=plan\n' >>'$TEST_REPO/.lemurs/config'" "$LEMURS" mort edited 2>&1) &&
    { fail 'a hand edit passed the review audit'; return 1; }
  assert_output_contains "$output" 'Protected repository or Lemurs control state changed during Julien review' || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get approval-delegation)" correction || return 1
)

# pr --review --message assesses without a terminal; pr --withdraw retires a correction without a meeting
# (docs/delivery.md).
test_pr_review_message() (
  local status output
  run_pr() {
    status=0
    HOME="$TEST_HOME" "$@" </dev/null >"$TEST_HOME/out" 2>"$TEST_HOME/err" || status=$?
  }
  json_field() {
    python3 -B "$PROJECT_DIR/tests/status_json.py" "$PROJECT_DIR/docs/schemas/review.schema.json" --record "$TEST_HOME/out" ${json_def:-} ||
      { fail "result disagrees with docs/schemas/review.schema.json: $(cat "$TEST_HOME/out")"; return 1; }
    python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1]))[sys.argv[2]]))' "$TEST_HOME/out" "$1"
  }
  state() {
    python3 -c 'import json, sys
value = json.load(open(".lemurs/plans/feature/delivery.json"))
for key in sys.argv[1:]:
    value = value[int(key) if key.lstrip("-").isdigit() else key]
print(json.dumps(value))' "$@"
  }
  local clear='[{"kind":"clear","title":"feature.txt lacks the clarification","evidence":"cat feature.txt"}]'
  new_repo "pr-review-message"
  cd "$TEST_REPO" || return 1
  init_repo && activate_plan feature || return 1
  HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/feature.txt" "$LEMURS" mort feature >/dev/null 2>&1 || return 1
  git switch -q master || return 1
  for arguments in '--review --message' '--fix --message x' '--message x' '--review --json' '--withdraw' '--withdraw --reason' '--review --reason x' '--fix --json'; do
    HOME="$TEST_HOME" "$LEMURS" pr feature $arguments </dev/null >/dev/null 2>&1
    assert_equals "$?" 64 || { fail "accepted invalid arguments $arguments"; return 1; }
  done
  HOME="$TEST_HOME" "$LEMURS" pr feature --review --message '  ' </dev/null >/dev/null 2>&1; assert_equals "$?" 64 || return 1
  run_pr "$LEMURS" pr feature --withdraw --reason 'nothing planned'
  assert_equals "$status" 5 || return 1
  assert_contains "$TEST_HOME/err" 'no correction is being planned; nothing to withdraw' || return 1

  # A result without findings is a malformed provider result.
  run_pr env MOCK_PR_REVIEW_OUTCOME=none "$LEMURS" pr feature --review --message 'Assess the PR' --json
  assert_equals "$status" 5 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_contains "$TEST_HOME/err" 'lists findings as {kind: clear|decision, title, evidence}' || return 1

  # A correction Maurice proposes is a decision: without an authority it stays unfinished and is returned.
  : >"$MOCK_LOG"
  run_pr env MOCK_PR_REVIEW_OUTCOME=approved MOCK_PR_REVIEW_FINDINGS="$clear" MOCK_MEETING_MESSAGE='One clear issue; approve the correction.' \
    "$LEMURS" pr feature --review --message 'Assess the PR' --json
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_contains "$MOCK_LOG" '--- One-message meeting ---' || return 1
  assert_contains "$MOCK_LOG" 'Assess the PR' || return 1
  assert_equals "$(json_field outcome)" '"unfinished"' || return 1
  assert_equals "$(json_field waiting_for)" '"approval"' || return 1
  assert_equals "$(json_field findings)" "$(python3 -c 'import json, sys; print(json.dumps(json.loads(sys.argv[1])))' "$clear")" || return 1
  assert_equals "$(json_field message)" '"One clear issue; approve the correction."' || return 1
  assert_equals "$(json_field reason)" "\"this decision needs the user at a terminal or approval_delegation 'correction'\"" || return 1
  assert_equals "$(json_field authority)" 'null' || return 1
  assert_equals "$(json_field next_command)" 'null' || return 1
  assert_equals "$(json_field correction | python3 -c 'import json, sys; print(json.load(sys.stdin)["plan"])')" feature-fix-001 || return 1
  assert_equals "$(state pr_review status)" '"unfinished"' || return 1
  HOME="$TEST_HOME" "$LEMURS" pr feature --handoff >/dev/null 2>&1 && { fail 'an unfinished review was handed off'; return 1; }

  # Maurice may leave a decision to the user itself.
  run_pr env MOCK_PR_REVIEW_OUTCOME=unfinished MOCK_PR_REVIEW_FINDINGS='[{"kind":"decision","title":"Rename the feature?","evidence":"README and feature.txt disagree"}]' \
    "$LEMURS" pr feature --review --message 'Assess the PR' --json
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field waiting_for)" '"decision"' || return 1
  assert_equals "$(json_field reason)" 'null' || return 1

  # Nothing found and nothing submitted: nothing to decide, and the plan is ready for handoff.
  run_pr env MOCK_PR_REVIEW_OUTCOME=none MOCK_PR_REVIEW_FINDINGS='[]' "$LEMURS" pr feature --review --message 'Assess the PR' --json
  assert_equals "$status" 0 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field outcome)" '"no_change"' || return 1
  assert_equals "$(json_field waiting_for)" '"nothing"' || return 1
  assert_equals "$(json_field authority)" 'null' || return 1
  assert_equals "$(json_field correction)" 'null' || return 1
  assert_equals "$(json_field next_command)" '"lemurs pr feature --handoff"' || return 1
  assert_equals "$(state pr_review status)" '"closed"' || return 1
  [ ! -e .lemurs/.lock ] || return 1

  # Closing a review that has findings without a change is a decision too (scope no-change).
  run_pr env MOCK_PR_REVIEW_OUTCOME=none MOCK_PR_REVIEW_FINDINGS="$clear" "$LEMURS" pr feature --review --message 'No change' --json
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field reason)" "\"this decision needs the user at a terminal or approval_delegation 'no-change'\"" || return 1

  # The delegation for corrections approves the proposal; the authority is in the result and the event log.
  delegate correction
  run_pr env MOCK_PR_REVIEW_OUTCOME=approved MOCK_PR_REVIEW_FINDINGS="$clear" "$LEMURS" pr feature --review --message 'Fix clear issues' --json
  assert_equals "$status" 0 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field outcome)" '"correction_approved"' || return 1
  assert_equals "$(json_field authority)" '"delegation:correction"' || return 1
  assert_equals "$(json_field delegation)" '["correction"]' || return 1
  assert_equals "$(json_field next_command)" '"lemurs pr feature --fix"' || return 1
  assert_contains .lemurs/plans/feature/events.jsonl '"type":"approval","data":{"decision":"correction","authority":"delegation","scope":"correction"}' || return 1
  python3 - <<'PYRESULT' || return 1
import json, pathlib
review = json.loads(pathlib.Path('.lemurs/plans/feature/delivery.json').read_text())['pr_review']
assert json.loads(pathlib.Path(review['directory'], 'result.json').read_text())['authority'] == 'delegation:correction'
PYRESULT

  # Julien's feedback review escalates the approved correction; it is still being planned.
  run_pr env MOCK_PREREQUISITE_REVIEW=escalate MOCK_PREREQUISITE_DECISION='withdraw or keep the correction' "$LEMURS" pr feature --fix
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/out" "$TEST_HOME/err")"; return 1; }
  assert_equals "$(state rounds -1 status)" '"planning"' || return 1

  # Withdrawal needs its own scope; without it nothing changes.
  local json_def=withdrawal before
  before=$(cksum .lemurs/plans/feature/delivery.json)
  run_pr "$LEMURS" pr feature --withdraw --reason 'The finding was false' --json
  assert_equals "$status" 3 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  assert_equals "$(json_field outcome)" '"needs_authority"' || return 1
  assert_equals "$(json_field correction)" '"feature-fix-001"' || return 1
  assert_equals "$(cksum .lemurs/plans/feature/delivery.json)" "$before" || return 1

  # A one-message meeting on the correction leaves a revision pending; withdrawal abandons it with the correction.
  delegate correction,no-change
  json_def= run_pr env MOCK_ACTION=save "$LEMURS" maurice feature-fix-001 --message 'Decision: withdraw' --no-start --json
  assert_file .lemurs/plans/feature/revision-session.json || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  : >"$MOCK_LOG"
  run_pr "$LEMURS" pr feature --withdraw --reason 'The finding was false' --json
  assert_equals "$status" 0 || { fail "$(cat "$TEST_HOME/err")"; return 1; }
  [ ! -s "$MOCK_LOG" ] || { fail 'withdrawal launched a provider'; return 1; }
  assert_equals "$(json_field outcome)" '"withdrawn"' || return 1
  assert_equals "$(json_field authority)" '"delegation:no-change"' || return 1
  assert_equals "$(json_field reason)" '"The finding was false"' || return 1
  assert_equals "$(json_field next_command)" '"lemurs pr feature --handoff"' || return 1
  assert_equals "$(state rounds -1 status)" '"superseded"' || return 1
  assert_equals "$(state rounds -1 withdrawn authority)" '"delegation:no-change"' || return 1
  assert_equals "$(state rounds -1 withdrawn reason)" '"The finding was false"' || return 1
  assert_equals "$(state stage)" '"author-review"' || return 1
  assert_equals "$(state pending)" 'null' || return 1
  [ ! -e .lemurs/plans/feature/revision-session.json ] || { fail 'the pending revision was kept'; return 1; }
  assert_contains .lemurs/plans/feature/events.jsonl '"decision":"withdrawal","authority":"delegation","scope":"no-change","correction":"feature-fix-001","reason":"The finding was false"' || return 1
  [ ! -e .lemurs/.lock ] || return 1
  assert_status_json feature || return 1
  run_pr "$LEMURS" pr feature --withdraw --reason 'again'
  assert_equals "$status" 5 || return 1

  # The delivery is ready for handoff again.
  output=$(HOME="$TEST_HOME" MOCK_GH_CI_SUCCESS=1 "$LEMURS" pr feature --handoff 2>&1) || { fail "$output"; return 1; }
)

run_test "external worktree provider launch guard preserves legacy storage" test_external_worktree_launch_guard

run_test "Maurice one-message answers hand off drafts and reopen with saved context" test_maurice_one_message_answer
run_test "Maurice one-message JSON answers escalations without starting Mort" test_maurice_message_json
run_test "Maurice one-message JSON carries the closing message and what Maurice waits for" test_maurice_message_closing
run_test "approval delegation gates one-message approvals and Lemurs activates" test_approval_delegation
run_test "a confirmed delegation widening applies while commands run" test_confirmed_delegation_widening
run_test "PR review by message and correction withdrawal run without a terminal" test_pr_review_message
run_test "withdrawal retires an activated correction without commits" python3 "$PROJECT_DIR/tests/correction_withdraw.py"
run_test "Maurice terminal continuations default to No and execute confirmed actions" test_maurice_terminal_continuations
run_test "Maurice terminal recovery retains revisions failures and locked drafts" test_maurice_terminal_recovery
run_test "removed planning configuration ignores stale Mort modes" test_removed_planning_configuration
run_test "principles installation ordering and every role prompt" test_principles
run_test "worktree setup live progress cancellation and recovery" test_delivery_live_progress setup
run_test "safe worktree cleanup receipts and deletion" python3 "$PROJECT_DIR/tests/worktree_cleanup.py"
run_test "external worktree migration and traversal isolation" python3 "$PROJECT_DIR/tests/external_worktrees.py"
run_test "worktree setup integrity TDD reuse and delivery eligibility" python3 "$PROJECT_DIR/tests/worktree_setup.py"
run_test "worktree setup CLI configuration failure and completed recovery" test_worktree_setup_recovery
run_test "completion evidence precedes status and resumes interruption" python3 "$PROJECT_DIR/tests/completion.py"
run_test "PNG command in Claude review transcript" test_reviewed_tdd png-complete png-incomplete
run_test "reviewed TDD contracts and evidence" python3 "$PROJECT_DIR/tests/reviewed_tdd.py"
run_test "combined TDD task records its red checkpoint in Julien's review" test_combined_tdd
run_test "reviewed TDD dirty correction, deferred commit, resume and delivery" test_reviewed_tdd correction
run_test "reviewed TDD red gates, disagreement, malformed and cancellation" test_reviewed_tdd missing-red unexpected-pass unrelated-failure disagree malformed cancel tamper
run_test "guidance revalidation integrity and recovery" python3 "$PROJECT_DIR/tests/guidance.py"
run_test "guidance revalidation decision recovery" test_guidance_decision
run_test "guidance revalidation delivery resumption" test_guidance_revalidation
run_test "guidance revalidation interrupted preparation" test_guidance_preparation approve
run_test "guidance revalidation preparation corrections" test_guidance_preparation corrections
run_test "guidance revalidation unpublished accepted corrections" test_guidance_accepted_correction
run_test "schema-5 automatic checkout across plans" test_automatic_checkout
run_test "schema-5 automatic checkout safety guards" python3 "$PROJECT_DIR/tests/checkout.py"
run_test "delivery preparation live progress cancellation and resumed completion" test_delivery_live_progress
run_test "schema-5 preparation defects return through reviewed corrective work" test_preparation_corrections
run_test "preparation inherits executable environment and working directory" test_preparation_recovery inherited
run_test "preparation failure evidence reaches Mort" test_preparation_recovery evidence
run_test "preparation unchanged grouping stops before retry" test_preparation_recovery unchanged
run_test "preparation title-only grouping stops before retry" test_preparation_recovery title
run_test "preparation history review may adjust titles" test_preparation_recovery history
run_test "preparation refused grouping returns to Mort" test_preparation_recovery refused
run_test "preparation environment escalation retains evidence" test_preparation_recovery escalate
run_test "preparation grouping code defects use reviewed corrections" test_preparation_recovery blocked
run_test "PR review meetings and approved correction consumption codex" test_pr_review codex
run_test "PR review meetings and approved correction consumption claude" test_pr_review claude
run_test "PR review evidence and state transitions" python3 "$PROJECT_DIR/tests/pr_review.py"
run_test "feedback candidate preflight" python3 "$PROJECT_DIR/tests/feedback.py" --preflight
run_test "schema-5 feedback provenance and guidance publication recovery" python3 "$PROJECT_DIR/tests/feedback.py"
run_test "handoff CI transitions timeout and cancellation" test_handoff_ci_wait
run_test "handoff without PR checks" test_handoff_without_pr_checks
run_test "Clover reviews only the final goal when clover_reviews is final" test_clover_final_only
run_test "PR correction Maurice recovery" test_pr_correction_maurice_recovery
run_test "delivery revision inherited base escalation" test_delivery_revision_escalation
run_test "delivery revision continuation and merge boundary" test_delivery_revision
run_test "merged delivery: status, obsolete corrections and pr --merged" test_merged_delivery
run_test "UI design storage integrity and recoverable publication" python3 "$PROJECT_DIR/tests/ui_design.py"
run_test "UI design meetings and retained provider contexts codex" test_ui_design_meetings codex
run_test "UI design meetings and retained provider contexts claude" test_ui_design_meetings claude
run_test "concurrent meeting sources reach both providers and prerequisite review" test_concurrent_meeting_sources
run_test "Python bytecode stays outside reviewed source codex" test_python_bytecode_outside_source codex home
run_test "Python bytecode stays outside reviewed source claude" test_python_bytecode_outside_source claude home
run_test "Python bytecode stays outside reviewed source TMPDIR in a granted checkout" test_python_bytecode_outside_source codex granted
run_test "quiet PR preparation before lookup and checks" test_quiet_pr_preparation
run_test "draft refresh same provider conversation codex" test_draft_refresh_meeting codex
run_test "draft refresh same provider conversation claude" test_draft_refresh_meeting claude
run_test "draft refresh and batched startup snapshots" python3 "$PROJECT_DIR/tests/draft_refresh.py"
run_test "meeting sources isolate revisions completion and concurrent audits" python3 "$PROJECT_DIR/tests/meeting_sources.py"
run_test "delivery revision dirty snapshots and approval guards" python3 "$PROJECT_DIR/tests/delivery_revisions.py"
run_test "legacy control checkpoint recovery" test_control_checkpoint_recovery
run_test "delivery revision stops execution children before checkpointing" test_delivery_revision_interrupt
run_test "schema-5 release acceptance: feedback learning and compact colleague handoff" test_feedback_delivery
run_test "correction preparation CLI history" test_correction_preparation_recovery history
run_test "correction preparation CLI history decision" test_correction_preparation_recovery history-decision
run_test "correction preparation CLI defect" test_correction_preparation_recovery defect
run_test "correction preparation CLI grouping-defect" test_correction_preparation_recovery grouping-defect
run_test "correction preparation CLI verification" test_correction_preparation_recovery verification
run_test "correction preparation CLI setup" test_correction_preparation_recovery setup
run_test "handoff recovery fresh process with advanced base" test_handoff_recovery fresh
run_test "handoff recovery paused selection corrections and handoff" test_handoff_recovery paused
run_test "handoff recovery boundaries retained preparation no-op and retry" python3 "$PROJECT_DIR/tests/feedback.py" handoff-recovery
run_test "base compatibility planning escalate" test_base_planning_result escalate
run_test "base compatibility planning failed" test_base_planning_result failed
run_test "base compatibility planning cancelled" test_base_planning_result cancelled
run_test "base compatibility planning missing" test_base_planning_result missing
run_test "base compatibility planning invalid" test_base_planning_result invalid
run_test "base compatibility planning malformed" test_base_planning_result malformed
run_test "base compatibility revision recovery Maurice" test_delivery_revision_escalation 1
run_test "base compatibility check review exhausted budget escalates" test_base_checks_budget_exhausted
run_test "base compatibility correction after an abandoned revision takes the next name" test_correction_name_after_abandoned_revision
run_test "base compatibility CLI clean merge" test_base_compatibility clean
run_test "base compatibility CLI reviewed correction" test_base_compatibility correction
run_test "base compatibility CLI planning escalation becomes reviewed integration" test_base_compatibility escalated
run_test "base integration CLI retained planning recovery" test_base_integration_retained
run_test "base integration retained correction and history" python3 "$PROJECT_DIR/tests/base_integration.py"
run_test "base compatibility isolated verification and recovery" python3 "$PROJECT_DIR/tests/base_compatibility.py"
run_test "verification cleanup preserves completed command exit status" python3 "$PROJECT_DIR/tests/verify_command.py"
run_test "verification command repair" python3 "$PROJECT_DIR/tests/verification_repair.py"
run_test "correction preparation ownership grouping and recovery" python3 "$PROJECT_DIR/tests/correction_preparation.py"
run_test "reviewed TDD and schema-5 native compaction preserves content and recovers failures" python3 "$PROJECT_DIR/tests/preparation.py"
run_test "schema-5 automatic draft recovers lost PR responses" test_draft_delivery_recovery
run_test "schema-5 targets precedence pinning and read-only status" python3 "$PROJECT_DIR/tests/targets.py" "$LEMURS"
run_test "schema-5 revision inputs checkpoint guards" python3 "$PROJECT_DIR/tests/revision_inputs.py"
run_test "schema-5 revision inputs interactive recovery" test_revision_inputs_recovery
run_test "final-review complete delivery context" python3 "$PROJECT_DIR/tests/final_review_context.py"
run_test "reviewer evidence handoff codex approve" test_reviewer_evidence_handoff codex approve
run_test "reviewer evidence handoff codex disagree" test_reviewer_evidence_handoff codex disagree
run_test "reviewer evidence handoff codex replan" test_reviewer_evidence_handoff codex replan
run_test "reviewer evidence handoff codex interrupted" test_reviewer_evidence_handoff codex interrupted
run_test "reviewer evidence handoff codex source-change" test_reviewer_evidence_handoff codex source-change
run_test "reviewer evidence handoff codex guidance-change" test_reviewer_evidence_handoff codex guidance-change
run_test "reviewer evidence handoff claude approve" test_reviewer_evidence_handoff claude approve
run_test "reviewer evidence handoff claude disagree" test_reviewer_evidence_handoff claude disagree
run_test "reviewer evidence handoff claude replan" test_reviewer_evidence_handoff claude replan
run_test "reviewer evidence handoff claude interrupted" test_reviewer_evidence_handoff claude interrupted
run_test "reviewer evidence handoff claude source-change" test_reviewer_evidence_handoff claude source-change
run_test "reviewer evidence handoff claude guidance-change" test_reviewer_evidence_handoff claude guidance-change
run_test "schema-5 snapshot persistence and invalidation" python3 "$PROJECT_DIR/tests/reviews.py"
run_test "schema-5 single-task approval" test_schema5_approval_gate approve
run_test "schema-5 Mort preserves task recovery context across retries and resumes" test_schema5_mort_recovery_context
run_test "reviewer evidence controller restart" python3 -B "$PROJECT_DIR/tests/reviewer_evidence.py" --restart "$LEMURS"
run_test "schema-5 commit failures prevent completion" test_schema5_approval_gate commit-failure
run_test "Clover preflight rejects missing and invalid settings before launch" test_clover_preflight
run_test "Clover configuration aliases defaults and precedence" test_clover_config
run_test "final review size rejection Julien structured" test_final_context_limit Julien 0
run_test "final review size rejection Clover stderr" test_final_context_limit Clover 1
run_test "PR summary context limit codex" test_history_context_limit codex
run_test "PR summary context limit claude" test_history_context_limit claude
run_test "PR summary malformed results retry without regrouping or session leakage" test_pr_summary_retry
run_test "Clover mixed providers route reviews reports and history" test_clover_mixed_providers
run_test "Clover independent reviewer execution rejects mutations" test_clover_role_foundation
run_test "coordination unsafe names use the same ASCII contract across locales" test_coordination plan_names
run_test "coordination uppercase follow-up drafts ancestry messages and handoffs" test_coordination uppercase
run_test "compact coordination evidence and retained review recovery" test_coordination compact
run_test "Mort prompt size rejection codex" test_mort_context_limit codex
run_test "Mort prompt size rejection claude" test_mort_context_limit claude
run_test "coordination activation prerequisite review" test_coordination activation
run_test "coordination default waiting resumes reviewed deployment chains" test_coordination live_waiting
run_test "coordination final replans preserve independent task order" test_coordination final_replan_order
run_test "coordination applied revision keeps pending spec publication" test_coordination revision_publication
run_test "coordination waiting survives restarts at every review boundary" test_coordination live_boundaries
run_test "coordination waiting survives blocker recovery and stops after escalation" test_coordination blocker_recovery
run_test "coordination blocker ownership validation and recovery races" test_coordination blocker_ownership
run_test "coordination connection aliases and argument validation" test_coordination connections
run_test "local guidance recovery and reviewed changes" test_coordination local_guidance_recovery
run_test "unplanned requests queue, adopt and dismiss" test_coordination unplanned_requests
run_test "unplanned requests record sources and list as JSON" test_coordination request_sources
run_test "plan from requests claims them and adopts them on approval" test_coordination plan_from_requests
run_test "local guidance in standalone execution" test_coordination local_guidance
run_test "coordination messaging identities concurrent meetings and durable role routing" test_coordination messaging
run_test "coordination handoffs retain backend pitfalls and gate chained execution" test_coordination handoffs
run_test "superseded consumer contract recovers while waiting" test_coordination superseded_recovery
run_test "superseded consumer rechecks replacement during revision review" test_coordination superseded_rereview
run_test "superseded consumer resumes interrupted replan" test_coordination superseded_interrupted
run_test "superseded consumer task discards review and escalates" test_coordination superseded_task_review
run_test "coordination corrections revisions and dependency cycles" test_coordination corrections
run_test "coordination rechecks task review and final boundaries after restart" test_coordination boundaries
run_test "coordination integrity permits messages and protects immutable evidence" test_coordination integrity
run_test "coordination schema defaults and provider ownership" test_coordination schema_defaults
run_test "coordination schema cutoff and missing essential context" test_coordination compatibility

run_test "installation and upgrades in paths with spaces" test_install_and_upgrade
run_test "remote test runner rejects unsafe snapshots and publishes only with explicit consent" test_remote_runner_preflight_and_publication
run_test "remote test runner selects the exact dispatch and propagates its result" test_remote_runner_discovery_and_results
run_test "root and command-specific help is detailed, safe, and repository-independent" test_command_specific_help
run_test "version reports plain text or interface JSON" test_version_json
run_test "initialization and configuration precedence" test_init_and_config_precedence
run_test "repository knowledge synchronizes reported facts and retains correction evidence" test_repository_knowledge_synchronization
run_test "repository knowledge initializes safely and appears lazily in existing projects" test_repository_knowledge_initialization_and_lazy_creation
run_test "repository knowledge supports add correction removal and unchanged candidates" test_repository_knowledge_add_correct_remove_and_noop
run_test "repository knowledge retains valid blocked and retry outcomes but rejects malformed sessions" test_repository_knowledge_valid_and_invalid_outcomes
run_test "repository knowledge rejects unsafe candidates and protects concurrent winners" test_repository_knowledge_unsafe_candidates_and_conflicts
run_test "repository knowledge publications during Julien task revision and final reviews" test_repository_knowledge_during_julien
run_test "repository knowledge spans direct and autonomous Maurice workflows" test_repository_knowledge_maurice_workflows
run_test "PR fast validation and help" test_pr_fast_validation
run_test "PR fast correction and handoff codex" test_pr_fast_delivery codex
run_test "PR fast correction and handoff claude" test_pr_fast_delivery claude
run_test "whole-run speed provider and execution matrix" test_whole_run_speed
run_test "removed CLI interfaces and runtime settings" test_removed_runtime_settings
run_test "Mort model configuration and precedence" test_mort_model_config_and_precedence
run_test "Mort launch matrix covers models reasoning roots and Maurice isolation" test_mort_model_launch_paths_and_maurice_isolation
run_test "shared writable roots are project-local and reach every role" test_mort_writable_roots_configuration_and_launch_paths
run_test "task commit ownership and path probe guidance reach planning execution and review" test_task_commit_ownership_and_path_probe_guidance
run_test "shared permissions distinguish sandbox recovery from final rejections" test_shared_permission_failures
run_test "Julien accepts independent planning in current and granted repositories" test_julien_independent_planning
run_test "Julien integrity protects implementation and control state while allowing verification artifacts" test_julien_review_integrity
run_test "Julien supports checkout-local TMPDIR without ignoring source changes" test_julien_local_tmpdir_integrity
run_test "Mort provider defaults and model validation" test_mort_model_default_and_validation
run_test "Mort reasoning-effort configuration and precedence" test_mort_reasoning_effort_config_and_precedence
run_test "Mort reasoning defaults and Maurice role isolation" test_mort_reasoning_effort_launch_paths_and_defaults
run_test "Mort reasoning-effort validation and help" test_mort_reasoning_effort_validation_and_help
run_test "unsafe names and non-interactive selectors" test_unsafe_names_and_noninteractive_selector
run_test "retained executions preserve follow-up lineage and archived retrospective sources" test_retained_execution_followup_lineage
run_test "forced plan deletion and blocked Maurice retention" test_delete_plan_force
run_test "confirmed, cancelled, and latest plan deletion" test_delete_plans
run_test "Maurice activation and repository instructions" test_maurice_activation_and_instruction_order
run_test "private repository guidance is idempotent, ordered, shared by every role, and protected" test_private_instructions_prompts_and_protection
run_test "interactive private repository guidance changes require post-session confirmation" test_interactive_private_instructions_confirmation
run_test "autonomous roles always restore private repository guidance changes" test_autonomous_private_instructions_restoration
run_test "task headers are explicit and malformed headings remain drafts" test_task_header_contract_and_activation_validation
run_test "plan field activation accepts nested fields and rejects empty fields" test_plan_field_activation
run_test "plan field preflight accepts nested content and rejects invalid candidates without writes" test_plan_field_preflight
run_test "revision preflight and meetings reject unsafe revisions and started TDD moves" test_revision_preflight_safety
run_test "schema-5 approaches validate and reach direct Mort and Julien prompts" test_schema5_approach_contract_and_execution_prompts
run_test "unsupported schema matrix rejects operations revisions and ancestors without mutation" test_unsupported_schemas
run_test "current-contract cutoff rejects old plans before mutation or provider launch" test_current_contract_rejections_before_execution
run_test "Claude Maurice uses Auto permissions and hidden guidance without a synthetic prompt" test_claude_starts_maurice_without_synthetic_prompt
run_test "provider quota decoder accepts only confirmed provider errors" test_quota_decoder_signals
run_test "provider quota Mort waits preserve retries work and telemetry" test_quota_mort_waits
run_test "provider quota reviews and replanning resume with mixed providers" test_quota_reviews_and_replan
run_test "interrupted blocker replans resume after quota cancellation" test_interrupted_blocker_replan
run_test "provider quota failures preserve result contracts and ordinary retry handling" test_quota_failure_boundaries
run_test "provider quota waits retain followers locks and clean up on cancellation" test_quota_wait_cancellation_and_follow
run_test "compaction metadata reports and role isolation" test_compaction_metadata
run_test "JSONL decoder context errors and session reset" python3 "$PROJECT_DIR/tests/context_errors.py"
run_test "JSONL decoder handles Codex nested and Claude fixtures" test_jsonl_decoder_provider_fixtures
run_test "Codex nested autonomous sessions normalize transcript, contract, and usage" test_codex_nested_autonomous_session_normalization
run_test "autonomous providers read large complete prompts through stdin" test_large_autonomous_prompts
run_test "interactive Maurice and Mort use private complete prompt files and clean up failures" test_interactive_prompt_files
run_test "autonomous providers prevent macOS idle sleep and launch directly elsewhere" test_autonomous_provider_idle_sleep_prevention
run_test "Maurice hands explicit plan deletion requests back to Lemurs" test_maurice_plan_deletion_request
run_test "Mort task ordering, retained reports, and completion" test_mort_order_reports_and_completion
run_test "Mort reports are immutable multiline snapshots and identical reviews short-circuit" test_mort_report_integrity_multiline_summary_and_stuck_review
run_test "restrained terminal colors and replay" env LEMURS="$LEMURS" python3 "$PROJECT_DIR/tests/colors.py"
run_test "lifecycle telemetry groups numbers and omits only unavailable context" test_lifecycle_telemetry_readability
run_test "Mort repository learnings are required and persist across reviewed outcomes" test_mort_repository_learnings_contract_and_reports
test_stop_deferred() { STOP_DEFERRED_TEST=1 test_reviewed_tdd correction; }
run_test "Mort stop waits for deferred correction ownership" test_stop_deferred
run_test "Mort stop rejects stale, dirty and late handoffs" test_mort_stop_protocol
run_test "Mort stop between tasks and at a blocker" test_mort_stop_boundaries
run_test "Mort stop hands the checkout to another plan" test_mort_stop_handoff
run_test "Mort interruption records its checkpoint after the output pipe closes" test_mort_interrupt_survives_closed_output_pipe
run_test "--one-task composes with Mort execution options" test_mort_one_task_composes_with_execution_options
run_test "Mort commits approved tasks and rejects unexplained work" test_mort_default_commits
run_test "Mort resumes retained commit-enabled retry and blocker work" test_mort_resumes_retained_commit_work
run_test "Mort automatic commits retain non-attempts and survive Git failures" test_mort_commit_nonattempts_and_failures
run_test "--latest uses updated timestamps" test_latest_uses_updated_time
run_test "created metadata is initialized and remains immutable" test_created_metadata_is_immutable
run_test "plan listing orders, filters, and validates arguments" test_list_plans_order_filters_and_errors
run_test "blockers stop execution and Maurice recovers" test_blocker_and_maurice_recovery
run_test "autonomous blocker recovery resumes guided and replanned work" test_autonomous_blocker_recovery
run_test "autonomous blocker recovery shares bounded retries" test_autonomous_blocker_budget
run_test "autonomous blocker recovery stops safely" test_autonomous_blocker_stops
run_test "later blockers and retries stop whole-plan execution" test_mort_stops_on_later_blocker_and_retry
run_test "autonomous Mort retries pending attempts and enforces per-task limits" test_mort_autonomous_retries_and_limits
run_test "review rule correction reaches Clover and the Mort retry" test_review_rule_correction
run_test "Mort retries hand off reports and worktree state" test_mort_retry_prompt_handoffs
run_test "malformed output and interruptions remain pending" test_retry_malformed_and_interruption
run_test "interactive Mort confirmation" test_interactive_confirmation
run_test "interactive Mort result files preserve text and fresh attempts" test_interactive_result_files
run_test "interactive Mort result failures stop and retain diagnostics" test_interactive_result_failures
run_test "removed execution options are unknown and standalone follow validates arguments" test_removed_execution_options_and_follow_validation
run_test "Mort follow streams sequential autonomous runs continuously" test_mort_follow_streams_continuously
run_test "plan event log records a reviewed retry run and polls with follow --json" test_plan_event_log
run_test "plan event log skips torn lines and validates follow --json arguments" test_plan_event_log_crash_safety
run_test "plan event log is append-only across audited sessions" test_plan_event_log_integrity
run_test "structured status: pr --json and list-plans --json agree with prose and the schema" test_structured_status
run_test "exit codes: finished, stopped, escalated, transient, permanent and usage" test_exit_codes
run_test "Follow recovers from a dead owner" test_follow_dead_owner
run_test "Follow concise suppresses provider transcript" test_follow_concise_suppresses_transcript
run_test "Ctrl-C stops Mort follow and its tail child" test_mort_follow_ctrl_c_cleanup
run_test "completed tasks are immutable during revision" test_revision_preserves_completed_tasks
run_test "Maurice uses one in-session approval and normalizes retained revisions" test_revision_candidates_and_single_approval
run_test "Mort permits different-plan Maurice and cleans repository and plan locks" test_mort_allows_different_plan_maurice
run_test "concurrent planning preserves published instructions on exit failure and interruption" test_planning_publication_cleanup
run_test "concurrent planning keeps instruction publication journal protected during review" test_planning_publication_review_integrity
run_test "concurrent planning guidance conflict stops execution and requires renewed approval" test_planning_compatibility_conflict revise
run_test "concurrent planning guidance escalation can be resolved with Maurice" test_planning_compatibility_conflict escalate
run_test "Maurice meetings lock only their target plans" test_maurice_meetings_lock_only_their_plan
run_test "directory lock rejects concurrent changes" test_lock_rejects_concurrent_change
run_test "retrospective selection, option conflicts, configuration, chooser, and evidence-first prompt" test_retrospective_selection_options_and_prompt
run_test "retrospectives inventory repository friction without crossing the selected execution verdict boundary" test_retrospective_repository_friction_inventory_and_guidance
run_test "Mort report consumers reject missing identity, outcome, telemetry, and learnings" test_mort_report_current_contract_rejections
run_test "retrospective drafts, verdicts, validation, and immutable collision-safe archives" test_retrospective_drafts_verdicts_and_archives
run_test "retrospective planning ownership transitions reject unowned writes" python3 "$PROJECT_DIR/tests/planning_ownership.py"
run_test "retrospective planning overlaps already running and consecutive sessions" test_retrospective_planning_overlap before save
run_test "retrospective planning overlaps new plan approval" test_retrospective_planning_overlap during approve
run_test "retrospective planning overlaps a peer remaining open" test_retrospective_planning_overlap open save
run_test "retrospective planning overlaps provider failure" test_retrospective_planning_overlap during fail
run_test "retrospective planning overlaps handled interruption" test_retrospective_planning_overlap during signal
run_test "retrospective planning overlaps unrelated follow-up creation" test_retrospective_planning_overlap during followup
run_test "retrospective restores plans, preserves unexpected changes, and holds reader and plan locks" test_retrospective_immutability_changes_and_locks
run_test "Maurice follow-up selects completed parents with standard task sizing" test_maurice_followup_selection_and_prompt
run_test "Maurice follow-up records siblings and causal children and resumes drafts" test_maurice_followup_lineage_activation_and_resumption
run_test "Maurice follow-up validates retrospective evidence and protects origin metadata" test_maurice_followup_source_and_origin_protection
run_test "promoted follow-up lineage requires current retrospective bodies" test_followup_lineage_requires_current_retrospective_contract
run_test "Maurice rejects malformed or broken follow-up lineage" test_followup_lineage_rejects_malformed_and_missing_ancestors
run_test "Maurice follow-up holds family locks without taking the repository lock" test_maurice_followup_family_locks_and_cleanup
run_test "activation, Maurice, review, escalation, and completion history stays connected" test_connected_revision_and_completion_history
run_test "Maurice recurring review findings during interactive revision" test_recurring_review_findings interactive
run_test "Maurice recurring review findings during autonomous replan" test_recurring_review_findings autonomous
run_test "Maurice completion invitation yes" test_completion_invitation "yes"
run_test "Maurice completion invitation no" test_completion_invitation "no"
run_test "Maurice completion invitation blank" test_completion_invitation ""
run_test "Maurice completion invitation eof" test_completion_invitation "eof"
run_test "Maurice completion analysis resumes without duplicate publication" test_completion_analysis
run_test "completion commits, later drift, and current retrospective evidence are explicit" test_completion_commits_drift_and_current_retrospective
run_test "review loop approves rework and completes only after final review" test_review_loop_approval_rework_and_final_review
run_test "review loop applies bounded replans after candidate review" test_review_loop_replan_growth_and_candidate_review
run_test "review loop escalates exhausts retries and resumes interrupted review" test_review_loop_escalation_retry_exhaustion_and_resume
run_test "final replan completed task safety and CLI errors" python3 "$PROJECT_DIR/tests/replan_safety.py"
run_test "final replan verification Decisions and retry feedback" test_final_replan_contract_changes
run_test "review loop final review adds in-scope tasks or leaves escalation resumable" test_review_loop_final_replan_and_escalation
run_test "test runner sharding validates settings and preserves filtering and failures" python3 -B "$PROJECT_DIR/tests/runner.py" "$PROJECT_DIR/tests/run.sh"

run_test "remote ref checkpoint protection and recovery" python3 "$PROJECT_DIR/tests/remote_refs.py"

run_test "unrelated branch Mort resume recovery accounting" test_unrelated_branch_mort_resume

printf '\n%s passed; %s failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
