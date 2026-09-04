#!/usr/bin/env bash

set -u

PROJECT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." 2>/dev/null && pwd -P)
LEMURS="$PROJECT_DIR/bin/lemurs"
REMOTE_RUNNER="$PROJECT_DIR/tests/remote.sh"
REAL_GIT=$(command -v git)
TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/lemurs-tests.XXXXXX") || exit 1
MOCK_BIN="$TEST_TMP/mock bin"
MOCK_LOG="$TEST_TMP/provider.log"
REMOTE_MOCK_BIN="$TEST_TMP/remote mock bin"
REMOTE_MOCK_LOG="$TEST_TMP/remote-runner.log"
REMOTE_MOCK_STATE="$TEST_TMP/remote-runner-state"
PASS_COUNT=0
FAIL_COUNT=0

# Keep per-test HOME directories authoritative even when the caller exports an
# XDG configuration root. Tests that exercise XDG_CONFIG_HOME set it explicitly.
unset XDG_CONFIG_HOME

cleanup() {
  rm -rf "$TEST_TMP"
}
trap cleanup EXIT HUP INT TERM

mkdir -p "$MOCK_BIN" "$REMOTE_MOCK_BIN"

cat >"$MOCK_BIN/provider-mock" <<'MOCK'
#!/usr/bin/env bash
set -u

provider=$(basename -- "$0")
printf 'PROVIDER=%s\n' "$provider" >>"${MOCK_LOG:?}"
printf 'ARGS=%s\n' "$*" >>"$MOCK_LOG"

if [ "$provider" = codex ] && [ "${1:-}" = doctor ] && [ "${2:-}" = --json ]; then
  printf '{"checks":{"config.load":{"details":{"model":"%s"}}}}\n' "${MOCK_CODEX_MODEL:-mock-default-model}"
  exit 0
fi

if [ "$provider" = codex ] && [ "${1:-}" = debug ] && [ "${2:-}" = models ]; then
  printf '%s\n' '{"models":[{"slug":"mock-default-model","default_reasoning_level":"low"},{"slug":"mock-medium-model","default_reasoning_level":"medium"},{"slug":"mock-high-model","default_reasoning_level":"high"}]}'
  exit 0
fi

if [ "${MOCK_REJECT_PIPE_STDOUT:-0}" = 1 ] && [ -p /dev/fd/1 ]; then
  printf '%s\n' 'interactive provider stdout was piped' >&2
  exit 92
fi

prompt=""
visible_prompt=""
hidden_prompt_next=0
hidden_prompt_option=""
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
    else
      case "$argument" in developer_instructions=*) prompt=${argument#developer_instructions=} ;; esac
    fi
    hidden_prompt_next=0
    hidden_prompt_option=""
    continue
  fi
  case "$argument" in
    --permission-mode) permission_mode_next=1; continue ;;
    -c|--append-system-prompt)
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
[ -n "$prompt" ] || prompt=$visible_prompt
printf 'VISIBLE=%s\n' "$visible_prompt" >>"$MOCK_LOG"
selected_task=$(printf '%s\n' "$prompt" | awk '
  /^--- Selected task ---$/ { selected = 1; next }
  selected && /^### T[0-9][0-9][0-9] / { print $2; exit }
')

mock_pause() {
  pause_role=$1
  [ -z "${MOCK_WAIT_ROLE:-}" ] || [ "$MOCK_WAIT_ROLE" = "$pause_role" ] || return 0
  [ -z "${MOCK_WAIT_TASK:-}" ] || [ "$MOCK_WAIT_TASK" = "$selected_task" ] || return 0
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

mutate_private_guidance() {
  [ -n "${MOCK_PRIVATE_FILE:-}" ] || return 0
  private_mock_role=mort
  case "$prompt" in
    *"--- Autonomous Julien retrospective ---"*) private_mock_role=maurice-retrospective ;;
    *"--- Autonomous initial planning ---"*) private_mock_role=maurice-initial ;;
    *"--- Autonomous follow-up planning ---"*) private_mock_role=maurice-followup ;;
    *"--- Julien recovery ---"*) private_mock_role=maurice-recovery ;;
    *"--- Julien independent review ---"*|*"--- Julien initial planning review ---"*|*"--- Julien follow-up creation review ---"*) private_mock_role=julien ;;
    *"--- Retrospective draft ---"*) private_mock_role=maurice-retrospective ;;
    *"--- Living plan ---"*) private_mock_role=maurice ;;
  esac
  [ -z "${MOCK_PRIVATE_MUTATE_ROLE:-}" ] ||
    [ "$MOCK_PRIVATE_MUTATE_ROLE" = "$private_mock_role" ] || return 0
  case "${MOCK_PRIVATE_ACTION:-append}" in
    append) printf '%s\n' 'PROPOSED_PRIVATE_GUIDANCE' >>"$MOCK_PRIVATE_FILE" ;;
    replace) printf '%s\n' 'PROPOSED_PRIVATE_GUIDANCE' >"$MOCK_PRIVATE_FILE" ;;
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

mutate_private_guidance

mutate_repository_knowledge() {
  [ -n "${MOCK_KNOWLEDGE_ACTION:-}" ] || return 0
  knowledge_mock_role=mort
  case "$prompt" in
    *"--- Autonomous Julien retrospective ---"*) knowledge_mock_role=maurice-retrospective ;;
    *"--- Autonomous initial planning ---"*) knowledge_mock_role=maurice-initial ;;
    *"--- Autonomous follow-up planning ---"*) knowledge_mock_role=maurice-followup ;;
    *"--- Julien recovery ---"*) knowledge_mock_role=maurice-recovery ;;
    *"--- Julien independent review ---"*|*"--- Julien initial planning review ---"*|*"--- Julien follow-up creation review ---"*) knowledge_mock_role=julien ;;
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
    /^### T[0-9][0-9][0-9] \[(pending|done|blocked)\] / {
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

case "$prompt" in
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
        case "$prompt" in *"--- Autonomous Julien retrospective ---"*) retrospective_status=draft ;; esac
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
    case "$prompt" in
      *"--- Autonomous Julien retrospective ---"*)
        printf 'LEMURS_RETROSPECTIVE: %s\n' "${MOCK_RETROSPECTIVE_RESULT:-complete}"
        printf 'LEMURS_SUMMARY: %s\n' "${MOCK_RETROSPECTIVE_SUMMARY:-evidence audit complete}"
        printf 'LEMURS_DETAILS: %s\n' "${MOCK_RETROSPECTIVE_DETAILS:-none}"
        ;;
    esac
    exit "${MOCK_RETROSPECTIVE_EXIT:-0}"
    ;;
  *"--- Julien follow-up creation review ---"*)
    mock_pause followup-review
    mock_review=$(sequence_value MOCK_FOLLOWUP_REVIEW_SEQUENCE "${MOCK_FOLLOWUP_REVIEW:-approve}")
    printf 'LEMURS_REVIEW: %s\n' "$mock_review"
    printf 'LEMURS_FEEDBACK: %s\n' "${MOCK_FOLLOWUP_REVIEW_FEEDBACK:-follow-up completely covers the evidenced exceptions}"
    if [ "$mock_review" = escalate ]; then
      printf 'LEMURS_USER_DECISION: %s\n' "${MOCK_FOLLOWUP_USER_DECISION:-choose the unresolved product behavior}"
    else
      printf 'LEMURS_USER_DECISION: none\n'
    fi
    exit "${MOCK_FOLLOWUP_REVIEW_EXIT:-0}"
    ;;
  *"--- Julien initial planning review ---"*)
    mock_pause initial-review
    initial_review=$(sequence_value MOCK_INITIAL_REVIEW_SEQUENCE "${MOCK_INITIAL_REVIEW:-approve}")
    if [ "${MOCK_INITIAL_REVIEW_MUTATE:-0}" = 1 ]; then
      initial_review_file=$(printf '%s\n' "$prompt" | sed -n 's/^Initial plan file: //p' | sed -n '1p')
      printf '%s\n' 'unauthorized Julien review mutation' >>"$initial_review_file"
    fi
    printf 'LEMURS_REVIEW: %s\n' "$initial_review"
    printf 'LEMURS_FEEDBACK: %s\n' "${MOCK_INITIAL_REVIEW_FEEDBACK:-initial plan completely and safely covers the exact request}"
    if [ "$initial_review" = escalate ]; then
      printf 'LEMURS_USER_DECISION: %s\n' "${MOCK_INITIAL_USER_DECISION:-choose the unresolved product behavior}"
    else
      printf 'LEMURS_USER_DECISION: none\n'
    fi
    exit "${MOCK_INITIAL_REVIEW_EXIT:-0}"
    ;;
  *"--- Julien independent review ---"*)
    mock_pause julien-review
    mock_review=$(sequence_value MOCK_REVIEW_SEQUENCE "${MOCK_REVIEW:-approve}")
    printf 'LEMURS_REVIEW: %s\n' "$mock_review"
    printf 'LEMURS_FEEDBACK: %s\n' "${MOCK_REVIEW_FEEDBACK:-proposal is evidence-backed and in scope}"
    if [ "$mock_review" = escalate ]; then
      printf 'LEMURS_USER_DECISION: %s\n' "${MOCK_USER_DECISION:-choose the required product behavior}"
    else
      printf 'LEMURS_USER_DECISION: none\n'
    fi
    exit "${MOCK_REVIEW_EXIT:-0}"
    ;;
  *"--- Autonomous follow-up planning ---"*)
    mock_pause followup-planning
    plan_file=$(printf '%s\n' "$prompt" | sed -n 's/^Edit this file directly: //p' | sed -n '1p')
    plan_name=$(printf '%s\n' "$prompt" | sed -n 's/^Follow-up plan name: //p' | sed -n '1p')
    followup_result=$(sequence_value MOCK_FOLLOWUP_RESULT_SEQUENCE "${MOCK_FOLLOWUP_RESULT:-proposed}")
    case "${MOCK_FOLLOWUP_ACTION:-propose}" in
      propose)
        plan_schema=$(sed -n 's/^lemurs:[[:space:]]*//p' "$plan_file" | sed -n '1p')
        plan_created=$(sed -n 's/^created:[[:space:]]*//p' "$plan_file" | sed -n '1p')
        plan_task_complexity=$(sed -n 's/^task_complexity:[[:space:]]*//p' "$plan_file" | sed -n '1p')
        cat >"$plan_file" <<EOF
---
lemurs: $plan_schema
name: $plan_name
status: draft
task_complexity: $plan_task_complexity
created: $plan_created
updated: 2026-07-22T11:00:00Z
---

# Follow-up plan

## Goal
Close the evidenced acceptance shortfall within the approved root goal.

## Acceptance Criteria
- The previously partial behavior is achieved.
- Existing behavior remains unchanged.

## Scope
- Includes: the evidenced remaining work only.
- Excludes: new product behavior and unrelated changes.

## Decisions
- Preserve the root plan's approved behavior and verification strength.

## Tasks

### T001 [pending] Close the evidenced shortfall
- Change: Implement the bounded behavior identified by the retrospective.
- Approach:
  - Follow the existing component boundaries and implement the evidenced shortfall in dependency order.
  - Preserve current behavior and cover the changed success and failure paths with focused tests.
- Done when: The unresolved acceptance criterion is fully achieved.
- Verify: Run the focused and regression checks required by the root plan.
EOF
        ;;
      invalid) ;;
      mutate_complexity)
        sed 's/^task_complexity: .*/task_complexity: high/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
    esac
    printf 'LEMURS_FOLLOWUP: %s\n' "$followup_result"
    printf 'LEMURS_SUMMARY: %s\n' "${MOCK_FOLLOWUP_SUMMARY:-bounded follow-up proposal}"
    printf 'LEMURS_DETAILS: %s\n' "${MOCK_FOLLOWUP_DETAILS:-none}"
    exit "${MOCK_FOLLOWUP_EXIT:-0}"
    ;;
  *"--- Autonomous initial planning ---"*)
    mock_pause initial-planning
    plan_file=$(printf '%s\n' "$prompt" | sed -n 's/^Edit this file directly: //p' | sed -n '1p')
    plan_name=$(printf '%s\n' "$prompt" | sed -n 's/^Plan name: //p' | sed -n '1p')
    request_file=$(printf '%s\n' "$prompt" | sed -n 's/^Retained request file: //p' | sed -n '1p')
    initial_result=$(sequence_value MOCK_INITIAL_RESULT_SEQUENCE "${MOCK_INITIAL_RESULT:-proposed}")
    case "${MOCK_INITIAL_ACTION:-propose}" in
      propose)
        plan_schema=$(sed -n 's/^lemurs:[[:space:]]*//p' "$plan_file" | sed -n '1p')
        plan_created=$(sed -n 's/^created:[[:space:]]*//p' "$plan_file" | sed -n '1p')
        plan_task_complexity=$(sed -n 's/^task_complexity:[[:space:]]*//p' "$plan_file" | sed -n '1p')
        cat >"$plan_file" <<EOF
---
lemurs: $plan_schema
name: $plan_name
status: draft
task_complexity: $plan_task_complexity
created: $plan_created
updated: 2026-07-30T10:00:00Z
---

# Autonomous initial plan

## Goal
Deliver the exact user-authorized outcome.

## Acceptance Criteria
- The requested behavior is observable.
- Existing behavior remains unchanged.

## Scope
- Includes: the exact requested implementation and focused verification.
- Excludes: unrelated product behavior and unrequested changes.

## Decisions
- Follow repository evidence and preserve current interfaces.

## Tasks

### T001 [pending] Implement the authorized outcome
- Change: Add the exact requested behavior.
- Approach:
  - Extend the existing component boundary in dependency order without broadening scope.
  - Preserve compatibility and cover success and expected failure paths with focused tests.
- Done when: The requested behavior works without regressions.
- Verify: Run focused tests and the relevant regression checks.
EOF
        ;;
      invalid) ;;
      mutate_complexity)
        sed 's/^task_complexity: .*/task_complexity: extreme/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      mutate_created)
        sed 's/^created: .*/created: 2000-01-01T00:00:00Z/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      remove) rm -f "$plan_file" ;;
    esac
    if [ "${MOCK_INITIAL_MUTATE_REQUEST:-0}" = 1 ]; then
      chmod 644 "$request_file" 2>/dev/null || true
      printf '%s\n' 'unauthorized request mutation' >>"$request_file"
    fi
    if [ -n "${MOCK_INITIAL_MUTATE_FILE:-}" ]; then
      printf '%s\n' 'unauthorized initial planning mutation' >>"$MOCK_INITIAL_MUTATE_FILE"
    fi
    printf 'LEMURS_PLANNING: %s\n' "$initial_result"
    printf 'LEMURS_SUMMARY: %s\n' "${MOCK_INITIAL_SUMMARY:-complete executable initial plan}"
    printf 'LEMURS_DETAILS: %s\n' "${MOCK_INITIAL_DETAILS:-none}"
    exit "${MOCK_INITIAL_EXIT:-0}"
    ;;
  *"--- Julien recovery ---"*)
    mock_pause maurice-recovery
    if [ -n "${MOCK_FORBIDDEN_RECOVERY_MODEL:-}" ]; then
      case "$prompt" in
        *"- Model: \`${MOCK_FORBIDDEN_RECOVERY_MODEL}\`"*)
          printf '%s\n' 'Mort model leaked into Maurice recovery prompt' >&2
          exit 93
          ;;
      esac
    fi
    if [ -n "${MOCK_FORBIDDEN_RECOVERY_EFFORT:-}" ]; then
      case "$prompt" in
        *"- Reasoning effort: \`${MOCK_FORBIDDEN_RECOVERY_EFFORT}\`"*)
          printf '%s\n' 'Mort reasoning effort leaked into Maurice recovery prompt' >&2
          exit 94
          ;;
      esac
    fi
    plan_file=$(printf '%s\n' "$prompt" | sed -n 's/^Edit this file directly: //p' | sed -n '1p')
    case "${MOCK_RECOVERY_ACTION:-unblock}" in
      unblock)
        sed -e 's/^status: .*/status: draft/' -e 's/### T001 \[blocked\]/### T001 [pending]/' -e 's/### T002 \[blocked\]/### T002 [pending]/' -e 's/### T003 \[blocked\]/### T003 [pending]/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      remove_approach)
        awk '
          /^-[[:space:]]*Approach:[[:space:]]*$/ { removing = 1; next }
          removing && /^[[:space:]][[:space:]]+-[[:space:]]/ { next }
          { removing = 0; print }
        ' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      broaden_scope)
        sed -e 's/^status: .*/status: draft/' -e 's/- Includes:/- Includes: unrelated product expansion and/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      malformed)
        printf '%s\n' 'not a plan' >"$plan_file"
        ;;
      mutate_created)
        sed -e 's/^status: .*/status: draft/' -e 's/^created: .*/created: 2000-01-01T00:00:00Z/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      mutate_task_complexity)
        sed -e 's/^status: .*/status: draft/' -e 's/^task_complexity: .*/task_complexity: extreme/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
    esac
    printf 'LEMURS_RECOVERY: %s\n' "${MOCK_RECOVERY_RESULT:-proposed}"
    printf 'LEMURS_SUMMARY: %s\n' "${MOCK_RECOVERY_SUMMARY:-narrow recovery proposal}"
    printf 'LEMURS_DETAILS: %s\n' "${MOCK_RECOVERY_DETAILS:-none}"
    exit "${MOCK_RECOVERY_EXIT:-0}"
    ;;
  *"--- Living plan ---"*)
    mock_pause maurice
    plan_file=$(printf '%s\n' "$prompt" | sed -n 's/^Edit this file directly: //p' | sed -n '1p')
    plan_name=$(printf '%s\n' "$prompt" | sed -n 's/^Plan name: //p' | sed -n '1p')
    revision_summary=$(printf '%s\n' "$prompt" | sed -n 's/^Maintain a concise change summary and rationale in: //p' | sed -n '1p')
    origin_candidate=$(printf '%s\n' "$prompt" | sed -n 's/^Editable origin candidate: //p' | sed -n '1p')
    immutable_origin=$(printf '%s\n' "$prompt" | sed -n 's/^Immutable origin: //p' | sed -n '1p')
    if [ -n "$revision_summary" ]; then
      cat >"$revision_summary" <<'EOF'
## Change summary

Maurice narrowed the unfinished recovery task.

## Rationale

The retained blocker evidence required a smaller implementation seam.
EOF
    fi
    case "${MOCK_ACTION:-save}" in
      activate)
        plan_title=$(printf '%s\n' "$plan_name" | awk -F- '{ for (i=1;i<=NF;i++) printf "%s%s", (i==1?"":" "), (i==1?toupper(substr($i,1,1)) substr($i,2):$i); print "" }')
        plan_created=$(sed -n 's/^created:[[:space:]]*//p' "$plan_file" | sed -n '1p')
        plan_task_complexity_line=$(sed -n 's/^task_complexity:[[:space:]]*/task_complexity: /p' "$plan_file" | sed -n '1p')
        cat >"$plan_file" <<EOF
---
lemurs: 2
name: $plan_name
status: active
$plan_task_complexity_line
created: $plan_created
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
- Excludes: unrelated features and automatic commits.

## Decisions
- Reuse repository conventions to limit drift.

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
        sed -e 's/^status: .*/status: active/' -e 's/### T001 \[blocked\]/### T001 [pending]/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        enrich_unfinished_approaches "$plan_file"
        ;;
      mutate_done)
        sed 's/immutable completed behavior/changed completed behavior/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      mutate_created)
        sed 's/^created: .*/created: 2000-01-01T00:00:00Z/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      mutate_task_complexity)
        sed 's/^task_complexity: .*/task_complexity: extreme/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      lower_profile)
        sed -e 's/^status: .*/status: active/' \
          -e 's/### T002 \[pending\] Finish remaining work/### T002 [pending] Finish the targeted mechanism/' \
          -e 's/- Change: Implement remaining behavior\./- Change: Implement only the targeted mechanism./' \
          -e 's/- Done when: Remaining behavior works\./- Done when: The targeted mechanism works./' \
          -e 's/- Verify: Run focused tests\./- Verify: Run the mechanism-focused tests./' \
          "$plan_file" >"$plan_file.tmp"
        cat >>"$plan_file.tmp" <<'EOF'

### T003 [pending] Verify the independent integration seam
- Change: Cover the separately testable integration behavior.
- Approach:
  - Exercise the integration boundary independently while preserving the narrowed mechanism.
- Done when: The integration seam behaves as specified.
- Verify: Run the focused integration tests.
EOF
        mv -f "$plan_file.tmp" "$plan_file"
        enrich_unfinished_approaches "$plan_file"
        ;;
      request_delete)
        sed 's/^status: .*/status: delete-requested/' "$plan_file" >"$plan_file.tmp"
        mv -f "$plan_file.tmp" "$plan_file"
        ;;
      save) ;;
    esac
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
    if [ -n "$immutable_origin" ] && [ "${MOCK_MUTATE_IMMUTABLE_ORIGIN:-0}" = 1 ]; then
      chmod 644 "$immutable_origin" 2>/dev/null || true
      printf '%s\n' 'unauthorized immutable origin change' >>"$immutable_origin"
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
  printf '%s\n' implemented >"$MOCK_IMPLEMENT_FILE"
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
    if [ -n "${MOCK_REPLACEMENT_OUTCOME:-}" ]; then
      printf '\rLEMURS_OUTCOME: %s\rLEMURS_SUMMARY: corrected selected task\rLEMURS_VERIFICATION: corrected verification passed\rLEMURS_DETAILS: none\rLEMURS_LEARNINGS: none' "$MOCK_REPLACEMENT_OUTCOME"
      printf '\033]9;LEMURS_OUTCOME: %s LEMURS_SUMMARY: corrected selected task...\007' "$MOCK_REPLACEMENT_OUTCOME"
    fi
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
  staging:add|inspection:diff|commit:commit) mock_git_should_fail=1 ;;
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
    [ "$waited_count" -lt 200 ] || fail "timed out waiting for file: $waited_file" || return 1
    sleep 0.05
    waited_count=$((waited_count + 1))
  done
}

wait_for_contains() {
  waited_output=$1
  waited_text=$2
  waited_count=0
  while ! grep -Fq -- "$waited_text" "$waited_output" 2>/dev/null; do
    [ "$waited_count" -lt 200 ] || fail "timed out waiting for '$waited_text' in $waited_output" || return 1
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
      [ "$confirmation_waited" -lt 200 ] ||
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
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set julien-agent codex >/dev/null
}

prepare_commit_repo() {
  git config user.name "Lemurs Test" || return 1
  git config user.email "lemurs-test@example.invalid" || return 1
  git add .gitignore || return 1
  git commit -qm "Initialize repository" || return 1
}

activate_plan() {
  activate_name=$1
  activate_tasks=${2:-1}
  env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_PLAN_TASKS="$activate_tasks" "$LEMURS" maurice --new "$activate_name" >/dev/null
}

complete_plan() {
  complete_name=$1
  complete_tasks=${2:-1}
  activate_plan "$complete_name" "$complete_tasks" || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort "$complete_name" --autonomous --no-commit >/dev/null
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
  manual_name=$1
  manual_time=$2
  mkdir -p "$TEST_REPO/.lemurs/plans/$manual_name/runs" "$TEST_REPO/.lemurs/plans/$manual_name/history"
  cat >"$TEST_REPO/.lemurs/plans/$manual_name/plan.md" <<EOF
---
lemurs: 2
name: $manual_name
status: active
task_complexity: normal
created: $manual_time
updated: $manual_time
---

# Manual plan

## Goal
Exercise Mort.

## Acceptance Criteria
- The task result is observable.

## Scope
- Includes: one test task.
- Excludes: unrelated work.

## Decisions
- Keep the fixture small.

## Tasks

### T001 [pending] Run the manual task
- Change: Implement the selected behavior.
- Approach:
  - Use the existing fixture boundary and verify the selected success and failure behavior.
- Done when: The behavior is present.
- Verify: Run the focused check.
EOF
  cp "$TEST_REPO/.lemurs/plans/$manual_name/plan.md" \
    "$TEST_REPO/.lemurs/plans/$manual_name/history/activation.md"
  chmod 444 "$TEST_REPO/.lemurs/plans/$manual_name/history/activation.md" 2>/dev/null || true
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
lemurs: 2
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

## Tasks

### T001 [$list_task_status] List the plan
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
  assert_output_contains "$root_help" "julien       Create or execute a plan with autonomous planning and recovery." || return 1
  assert_output_contains "$root_help" "follow       Follow autonomous Mort and Julien runs." || return 1
  assert_output_contains "$root_help" "list-plans   List plans and optionally filter them by status." || return 1
  assert_output_contains "$root_help" "restart-plan Restart an active or completed plan with fresh task state." || return 1
  assert_output_contains "$root_help" "delete-plan  Permanently delete a plan and its retained data." || return 1
  assert_output_contains "$root_help" "-h, --help" || return 1
  assert_output_contains "$root_help" "-V, --version" || return 1
  assert_output_contains "$root_help" "lemurs COMMAND --help" || return 1
  assert_output_not_contains "$root_help" "--mort-model" || return 1
  assert_output_not_contains "$root_help" "Configuration keys" || return 1

  for help_command in init config maurice mort julien follow list-plans restart-plan delete-plan; do
    case "$help_command" in
      init)
        help_purpose="Initialize Lemurs in a Git repository."
        help_usage="lemurs init [--mort-mode MODE]"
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
      julien)
        help_purpose="Create or execute a plan with autonomous planning and blocker recovery."
        help_usage="lemurs julien [PLAN] [OPTIONS]"
        ;;
      follow)
        help_purpose="Follow autonomous Mort and Julien runs."
        help_usage="lemurs follow [--verbose]"
        ;;
      list-plans)
        help_purpose="List plans and optionally filter them by status."
        help_usage="lemurs list-plans [--status STATUS]..."
        ;;
      restart-plan)
        help_purpose="Restart an active or completed plan with fresh task state."
        help_usage="lemurs restart-plan [PLAN] [--yes]"
        ;;
      delete-plan)
        help_purpose="Permanently delete a plan and its retained data."
        help_usage="lemurs delete-plan [PLAN] [--yes]"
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
  julien_help=$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" julien --help) || return 1
  follow_help=$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" follow --help) || return 1
  config_help=$(env HOME="$help_home" XDG_CONFIG_HOME="$help_xdg" "$LEMURS" config --help) || return 1
  effort_values="default, none, minimal, low, medium, high, xhigh, max, ultra"
  assert_output_contains "$init_help" "$effort_values" || return 1
  assert_output_contains "$mort_help" "$effort_values" || return 1
  assert_output_contains "$julien_help" "$effort_values" || return 1
  assert_output_contains "$julien_help" "--review-rounds N" || return 1
  assert_output_contains "$julien_help" "--max-blocker-cycles N" || return 1
  assert_output_contains "$julien_help" "--retro" || return 1
  assert_output_contains "$julien_help" "--max-followups N" || return 1
  assert_output_contains "$julien_help" "--no-commit" || return 1
  assert_output_not_contains "$julien_help" "--commit" || return 1
  assert_output_contains "$julien_help" "requires a clean worktree" || return 1
  assert_output_contains "$julien_help" "best-effort task-title commits" || return 1
  assert_output_contains "$julien_help" "current/(max-retries + 1)" || return 1
  assert_output_contains "$julien_help" "response current/review-rounds" || return 1
  assert_output_contains "$julien_help" "current/(review-rounds + 1)" || return 1
  assert_output_not_contains "$init_help" "--agent" || return 1
  assert_output_not_contains "$mort_help" "--agent" || return 1
  assert_output_not_contains "$julien_help" "--agent" || return 1
  assert_output_contains "$init_help" "default uses the selected model's advertised default" || return 1
  assert_output_contains "$mort_help" "default uses the selected model's advertised default" || return 1
  assert_output_contains "$init_help" "selected provider and model" || return 1
  assert_output_contains "$mort_help" "selected provider and model" || return 1
  assert_output_not_contains "$mort_help" "lemurs mort --follow" || return 1
  assert_output_contains "$mort_help" "--one-task" || return 1
  assert_output_contains "$mort_help" "--max-retries N" || return 1
  assert_output_contains "$mort_help" "default 3, autonomous only" || return 1
  assert_output_contains "$mort_help" "--no-commit" || return 1
  assert_output_not_contains "$mort_help" "--commit" || return 1
  assert_output_contains "$mort_help" "creating a task-title" || return 1
  assert_output_contains "$mort_help" "executes every remaining task in order" || return 1
  assert_output_contains "$mort_help" "requires a clean worktree" || return 1
  assert_output_contains "$follow_help" "replays the active autonomous run from its first event" || return 1
  assert_output_contains "$follow_help" "JSON events, hidden reasoning, and thinking content are never" || return 1
  assert_output_contains "$follow_help" "messages are written to stderr" || return 1

  assert_output_contains "$config_help" "mort_agent, mort-agent" || return 1
  assert_output_contains "$config_help" "maurice_agent, maurice-agent" || return 1
  assert_output_contains "$config_help" "julien_agent, julien-agent" || return 1
  assert_output_contains "$config_help" "codex, claude" || return 1
  assert_output_contains "$config_help" "is no provider detection, cross-role fallback, or invocation override." || return 1
  assert_output_contains "$config_help" "mort_mode, mort-mode" || return 1
  assert_output_contains "$config_help" "autonomous, interactive" || return 1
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
  assert_file "$install_prefix/share/lemurs/lib/jsonl-decode.awk" || return 1
  installed_version=$("$install_prefix/bin/lemurs" --version)
  assert_equals "$installed_version" "lemurs 2.0.2" || return 1
  printf '%s\n' stale >"$install_prefix/share/lemurs/instructions/mort.md"
  printf '%s\n' stale >"$install_prefix/share/lemurs/lib/jsonl-decode.awk"
  HOME="$TEST_TMP/install-home" bash "$PROJECT_DIR/install.sh" --prefix "$install_prefix" >/dev/null || return 1
  assert_contains "$install_prefix/share/lemurs/instructions/mort.md" "isolated task execution"
  assert_contains "$install_prefix/share/lemurs/instructions/mort.md" "Treat acceptance criteria as desired outcomes, not predefined test cases."
  assert_contains "$install_prefix/share/lemurs/lib/jsonl-decode.awk" "function json_string"
}

test_init_and_config_precedence() {
  new_repo "config repo with spaces"
  cd "$TEST_REPO" || return 1
  HOME="$TEST_HOME" "$LEMURS" config --global set mort-agent claude >/dev/null || return 1
  init_output=$(HOME="$TEST_HOME" "$LEMURS" init) || return 1
  assert_output_contains "$init_output" "mort_agent=claude" || return 1
  assert_output_contains "$init_output" "maurice_agent=unconfigured" || return 1
  assert_output_contains "$init_output" "julien_agent=unconfigured" || return 1
  assert_output_contains "$init_output" "lemurs config set maurice-agent claude" || return 1
  assert_output_contains "$init_output" "lemurs config set julien-agent claude" || return 1
  assert_contains "$TEST_REPO/.lemurs/config" "mort_agent=claude" || return 1
  assert_not_contains "$TEST_REPO/.lemurs/config" "maurice_agent=" || return 1
  assert_not_contains "$TEST_REPO/.lemurs/config" "julien_agent=" || return 1
  private_instructions="$TEST_REPO/.lemurs/instructions.md"
  assert_file "$private_instructions" || return 1
  [ ! -s "$private_instructions" ] || fail "init created non-empty private guidance" || return 1
  assert_equals "$(file_mode "$private_instructions")" 600 || return 1

  write_active_plan mort-only 2026-07-17T09:00:00Z
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort mort-only --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "PROVIDER=claude" || return 1
  : >"$MOCK_LOG"
  if missing_maurice_output=$(HOME="$TEST_HOME" "$LEMURS" maurice --new missing-maurice 2>&1); then
    fail "Maurice ran without maurice_agent"
    return 1
  fi
  assert_output_contains "$missing_maurice_output" "maurice_agent is not configured" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/missing-maurice" ] || fail "missing Maurice provider mutated plan state" || return 1
  if missing_julien_output=$(HOME="$TEST_HOME" "$LEMURS" julien --new missing-julien --prompt "Do not mutate without all providers." --no-commit 2>&1); then
    fail "Julien ran without all role providers"
    return 1
  fi
  assert_output_contains "$missing_julien_output" "unconfigured: maurice_agent, julien_agent" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/missing-julien" ] || fail "missing Julien providers mutated plan state" || return 1
  [ ! -s "$MOCK_LOG" ] || fail "missing role providers launched a provider" || return 1

  printf 'private setup fact\nsecond line without replacement' >"$private_instructions" || return 1
  private_checksum_before=$(cksum "$private_instructions")
  printf '%s\n' 'agent=codex' >>"$TEST_REPO/.lemurs/config"
  HOME="$TEST_HOME" "$LEMURS" config --global set maurice_agent claude >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set julien-agent codex >/dev/null || return 1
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
  HOME="$TEST_HOME" "$LEMURS" config set mort-mode interactive >/dev/null || return 1
  effective_mode=$(HOME="$TEST_HOME" "$LEMURS" config get mort_mode)
  assert_equals "$effective_mode" interactive || return 1
  display=$(HOME="$TEST_HOME" "$LEMURS" config)
  case "$display" in
    *"mort_agent=claude (project)"*"maurice_agent=claude (project)"*"julien_agent=codex (project)"*"mort_mode=interactive (project)"*) ;;
    *) fail "effective role configuration did not report project sources"; return 1 ;;
  esac

  for invalid_role in mort-agent maurice_agent julien-agent; do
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
    "maurice --agent claude" \
    "julien --agent claude"; do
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
  rm -f "$knowledge_file" || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new lazy-maurice >/dev/null || return 1
  assert_file "$knowledge_file" || return 1
  assert_equals "$(file_mode "$knowledge_file")" 600 || return 1

  rm -f "$knowledge_file" || return 1
  write_active_plan lazy-mort 2026-08-13T10:00:00Z || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort lazy-mort --autonomous --no-commit >/dev/null || return 1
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
  activate_plan knowledge-add || return 1
  add_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_CONTENT='- Added fact (`bash tests/run.sh`).' \
    "$LEMURS" mort knowledge-add --autonomous --no-commit) || return 1
  assert_contains "$knowledge_file" '- Added fact (`bash tests/run.sh`).' || return 1
  assert_output_contains "$add_output" 'Knowledge updated: +1 -0 lines; source: .lemurs/plans/knowledge-add/runs/' || return 1
  assert_output_not_contains "$add_output" 'Existing fact' || return 1

  activate_plan knowledge-correct || return 1
  correction_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=replace \
    MOCK_KNOWLEDGE_CONTENT='- Corrected fact (`bin/lemurs`).' \
    "$LEMURS" mort knowledge-correct --autonomous --no-commit) || return 1
  assert_equals "$(sed -n '1p' "$knowledge_file")" '- Corrected fact (`bin/lemurs`).' || return 1
  assert_output_contains "$correction_output" 'Knowledge updated: +1 -2 lines; source: .lemurs/plans/knowledge-correct/runs/' || return 1
  assert_output_not_contains "$correction_output" 'old/path' || return 1

  activate_plan knowledge-remove || return 1
  removal_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=empty \
    "$LEMURS" mort knowledge-remove --autonomous --no-commit) || return 1
  [ ! -s "$knowledge_file" ] || fail "empty knowledge candidate did not remove stale facts" || return 1
  assert_output_contains "$removal_output" 'Knowledge updated: +0 -1 lines; source: .lemurs/plans/knowledge-remove/runs/' || return 1

  activate_plan knowledge-unchanged || return 1
  unchanged_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done \
    "$LEMURS" mort knowledge-unchanged --autonomous --no-commit) || return 1
  assert_output_not_contains "$unchanged_output" 'Knowledge updated:' || return 1
}

test_repository_knowledge_valid_and_invalid_outcomes() {
  new_repo "repository-knowledge-validation"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  knowledge_file="$TEST_REPO/.lemurs/knowledge.md"

  activate_plan knowledge-retry || return 1
  if retry_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=retry MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_CONTENT='- Retry fact (`tests/run.sh`).' \
    "$LEMURS" mort knowledge-retry --autonomous --max-retries 0 --no-commit 2>&1); then
    fail "knowledge retry fixture unexpectedly completed"
    return 1
  fi
  assert_contains "$knowledge_file" '- Retry fact (`tests/run.sh`).' || return 1
  assert_output_contains "$retry_output" 'Knowledge updated: +1 -0 lines;' || return 1

  activate_plan knowledge-blocked || return 1
  if blocked_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_CONTENT='- Blocked fact (`tests/run.sh`).' \
    "$LEMURS" mort knowledge-blocked --autonomous --no-commit 2>&1); then
    fail "knowledge blocked fixture unexpectedly completed"
    return 1
  fi
  assert_contains "$knowledge_file" '- Blocked fact (`tests/run.sh`).' || return 1
  assert_output_contains "$blocked_output" 'Knowledge updated: +1 -0 lines;' || return 1

  knowledge_before=$(cksum "$knowledge_file")
  activate_plan knowledge-malformed || return 1
  if env HOME="$TEST_HOME" MOCK_MALFORMED=1 MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_CONTENT='- Must be discarded (`bad`).' \
    "$LEMURS" mort knowledge-malformed --autonomous --max-retries 0 --no-commit >/dev/null 2>&1; then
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

  activate_plan knowledge-unsafe-candidate || return 1
  unsafe_candidate_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=directory \
    "$LEMURS" mort knowledge-unsafe-candidate --autonomous --no-commit 2>&1) || return 1
  assert_output_contains "$unsafe_candidate_output" 'discarded unsafe repository knowledge candidate' || return 1
  assert_equals "$(cksum "$knowledge_file")" "$knowledge_before" || return 1

  activate_plan knowledge-conflict || return 1
  conflict_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_CONTENT='- Losing fact (`candidate`).' \
    MOCK_KNOWLEDGE_CONCURRENT_CONTENT='- Concurrent fact (`bin/lemurs`).' \
    "$LEMURS" mort knowledge-conflict --autonomous --no-commit 2>&1) || return 1
  assert_equals "$(sed -n '1p' "$knowledge_file")" '- Concurrent fact (`bin/lemurs`).' || return 1
  assert_output_contains "$conflict_output" 'repository knowledge changed concurrently; discarded candidate for .lemurs/plans/knowledge-conflict/runs/' || return 1
  assert_output_contains "$conflict_output" 'Plan completed: knowledge-conflict' || return 1
  assert_equals "$(file_mode "$knowledge_file")" 600 || return 1
  [ "$(find "$TEST_REPO/.lemurs" -maxdepth 1 \( -name '.knowledge-candidate.*' -o -name '.knowledge.lock' \) | wc -l | tr -d ' ')" -eq 0 ] ||
    fail "repository knowledge temporary state was not cleaned up" || return 1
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
  if recovery_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_RECOVERY_RESULT=blocked \
    MOCK_RECOVERY_DETAILS='user decision required' MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_MUTATE_ROLE=maurice-recovery \
    MOCK_KNOWLEDGE_CONTENT='- Recovery fact (`.lemurs/plans/knowledge-recovery/runs`).' \
    "$LEMURS" julien knowledge-recovery --no-commit 2>&1); then
    fail "blocked recovery knowledge fixture unexpectedly completed"
    return 1
  fi
  assert_contains "$knowledge_file" '- Recovery fact (`.lemurs/plans/knowledge-recovery/runs`).' || return 1
  assert_output_contains "$recovery_output" 'source: .lemurs/plans/knowledge-recovery/revision.md' || return 1
}

test_repository_knowledge_julien_review_and_initial_planning() {
  new_repo "repository-knowledge-julien"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  knowledge_file="$TEST_REPO/.lemurs/knowledge.md"
  printf '%s\n' '- Baseline fact (`bin/lemurs`).' >"$knowledge_file" || return 1

  activate_plan knowledge-julien-read-only || return 1
  knowledge_checksum=$(cksum "$knowledge_file")
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_REVIEW=escalate \
    MOCK_KNOWLEDGE_ACTION=replace MOCK_KNOWLEDGE_MUTATE_ROLE=julien \
    MOCK_KNOWLEDGE_CONTENT='- Unauthorized Julien fact (`none`).' \
    "$LEMURS" julien knowledge-julien-read-only --no-commit >/dev/null 2>&1; then
    fail "Julien read-only fixture unexpectedly completed"
    return 1
  fi
  assert_equals "$(cksum "$knowledge_file")" "$knowledge_checksum" || return 1
  assert_contains "$MOCK_LOG" 'KNOWLEDGE_CANDIDATE=none ROLE=julien' || return 1
  assert_contains "$MOCK_LOG" '--sandbox read-only' || return 1

  initial_output=$(env HOME="$TEST_HOME" MOCK_KNOWLEDGE_ACTION=append \
    MOCK_KNOWLEDGE_MUTATE_ROLE=maurice-initial \
    MOCK_KNOWLEDGE_CONTENT='- Initial planning fact (`.lemurs/plans/knowledge-initial/history/creation/request.txt`).' \
    "$LEMURS" julien --new knowledge-initial --prompt 'Implement the verified behavior.' --no-commit) || return 1
  assert_contains "$knowledge_file" '- Initial planning fact (`.lemurs/plans/knowledge-initial/history/creation/request.txt`).' || return 1
  assert_output_contains "$initial_output" 'source: .lemurs/plans/knowledge-initial/plan.md' || return 1
}

test_repository_knowledge_julien_followup() {
  new_repo "repository-knowledge-followup"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  knowledge_file="$TEST_REPO/.lemurs/knowledge.md"

  complete_plan knowledge-followup-root || return 1
  followup_state="$TEST_HOME/knowledge-followup-state"
  followup_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$followup_state" \
    MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT_SEQUENCE=partially-achieved,achieved \
    MOCK_RETROSPECTIVE_CONFIDENCE_SEQUENCE=high,high \
    MOCK_RETROSPECTIVE_ACHIEVED_SEQUENCE=1,2 MOCK_RETROSPECTIVE_PARTIAL_SEQUENCE=1,0 \
    MOCK_RETROSPECTIVE_MISSED_SEQUENCE=0,0 MOCK_RETROSPECTIVE_UNCLEAR_SEQUENCE=0,0 \
    MOCK_KNOWLEDGE_ACTION=append MOCK_KNOWLEDGE_MUTATE_ROLE=maurice-followup \
    MOCK_KNOWLEDGE_CONTENT='- Follow-up fact (`.lemurs/plans/knowledge-followup-root-followup-1/history/origin.md`).' \
    "$LEMURS" julien knowledge-followup-root --retro --max-followups 1 --no-commit) || return 1
  assert_contains "$knowledge_file" '- Follow-up fact (`.lemurs/plans/knowledge-followup-root-followup-1/history/origin.md`).' || return 1
  assert_output_contains "$followup_output" 'source: .lemurs/plans/knowledge-followup-root-followup-1/plan.md' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/knowledge-followup-root-followup-1/history/origin.md" 'source_retrospective:' || return 1
}

test_mort_model_config_and_precedence() {
  new_repo "model precedence"
  cd "$TEST_REPO" || return 1
  HOME="$TEST_HOME" "$LEMURS" config --global set mort_model global/model >/dev/null || return 1
  init_output=$(HOME="$TEST_HOME" "$LEMURS" init --mort-model init/model) || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent codex >/dev/null || return 1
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
  global_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort global-model --no-commit) || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json --model global/model" || return 1
  case "$global_output" in *"model: global/model"*) ;; *) fail "global model was not included in startup output"; return 1 ;; esac

  HOME="$TEST_HOME" "$LEMURS" config set mort-model project/model >/dev/null || return 1
  project_model=$(HOME="$TEST_HOME" "$LEMURS" config get mort_model) || return 1
  assert_equals "$project_model" "project/model" || return 1
  display=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
  case "$display" in *"mort_model=project/model (project)"*) ;; *) fail "project Mort model source was not displayed"; return 1 ;; esac
  write_active_plan project-model 2026-07-17T11:00:00Z
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort project-model --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json --model project/model" || return 1

  write_active_plan invocation-model 2026-07-17T12:00:00Z
  : >"$MOCK_LOG"
  invocation_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort invocation-model --model invocation/model --no-commit) || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json --model invocation/model" || return 1
  case "$invocation_output" in *"model: invocation/model"*) ;; *) fail "invocation model was not included in startup output"; return 1 ;; esac
  report_file=$(find "$TEST_REPO/.lemurs/plans/invocation-model/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Model: `invocation/model`'
}

test_mort_model_launch_paths_and_maurice_isolation() {
  new_repo "model launch paths"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  write_active_plan codex-autonomous-model 2026-07-17T10:00:00Z
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort codex-autonomous-model --autonomous --model o3 --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json --model o3" || return 1
  assert_contains "$MOCK_LOG" "sandbox_workspace_write.network_access=true" || return 1

  write_active_plan codex-interactive-model 2026-07-17T11:00:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" "$LEMURS" mort codex-interactive-model --interactive --model openai/gpt-5.4 --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=--no-alt-screen --model openai/gpt-5.4 -c" || return 1
  assert_contains "$MOCK_LOG" "sandbox_workspace_write.network_access=true" || return 1
  report_file=$(find "$TEST_REPO/.lemurs/plans/codex-interactive-model/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Model: `openai/gpt-5.4`' || return 1

  write_active_plan claude-autonomous-model 2026-07-17T12:00:00Z
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort claude-autonomous-model --autonomous --model sonnet --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=--output-format stream-json --verbose --permission-mode acceptEdits --model sonnet -p" || return 1

  write_active_plan claude-interactive-model 2026-07-17T13:00:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" "$LEMURS" mort claude-interactive-model --interactive --model anthropic/claude-sonnet-4-5 --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=--model anthropic/claude-sonnet-4-5 --append-system-prompt" || return 1
  assert_not_contains "$MOCK_LOG" "--permission-mode" || return 1
  report_file=$(find "$TEST_REPO/.lemurs/plans/claude-interactive-model/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Model: `anthropic/claude-sonnet-4-5`' || return 1

  HOME="$TEST_HOME" "$LEMURS" config set mort-model configured-but-mort-only >/dev/null || return 1
  : >"$MOCK_LOG"
  printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new no-maurice-model >/dev/null || return 1
  assert_not_contains "$MOCK_LOG" "--model" || return 1
  assert_not_contains "$MOCK_LOG" "--permission-mode" || return 1
  assert_not_contains "$MOCK_LOG" "sandbox_workspace_write.network_access=true"
}

test_mort_writable_roots_configuration_and_launch_paths() {
  new_repo "Mort writable roots"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  writable_roots="$TEST_TMP/android state,$TEST_TMP/gradle cache,$TEST_TMP/android sdk"
  mkdir -p "$TEST_TMP/android state" "$TEST_TMP/gradle cache" "$TEST_TMP/android sdk" || return 1

  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get mort-writable-roots)" none || return 1
  if HOME="$TEST_HOME" "$LEMURS" config --global set mort-writable-roots "$writable_roots" >/dev/null 2>&1; then
    fail "project-only Mort writable roots were accepted globally"
    return 1
  fi
  for invalid_roots in relative / '/tmp,,/var/tmp'; do
    if HOME="$TEST_HOME" "$LEMURS" config set mort-writable-roots "$invalid_roots" >/dev/null 2>&1; then
      fail "invalid Mort writable roots were accepted: $invalid_roots"
      return 1
    fi
  done
  HOME="$TEST_HOME" "$LEMURS" config set mort-writable-roots "$writable_roots" >/dev/null || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get mort_writable_roots)" "$writable_roots" || return 1
  display=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
  case "$display" in *"mort_writable_roots=$writable_roots (project)"*) ;; *) fail "Mort writable roots were not displayed"; return 1 ;; esac

  write_active_plan codex-autonomous-roots 2026-07-17T10:00:00Z
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort codex-autonomous-roots --autonomous --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "--add-dir $TEST_TMP/android state --add-dir $TEST_TMP/gradle cache --add-dir $TEST_TMP/android sdk" || return 1
  assert_contains "$MOCK_LOG" "sandbox_workspace_write.network_access=true" || return 1

  write_active_plan codex-interactive-roots 2026-07-17T11:00:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" "$LEMURS" mort codex-interactive-roots --interactive --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "--add-dir $TEST_TMP/android state --add-dir $TEST_TMP/gradle cache --add-dir $TEST_TMP/android sdk" || return 1

  HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null || return 1
  write_active_plan claude-autonomous-roots 2026-07-17T12:00:00Z
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort claude-autonomous-roots --autonomous --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "--permission-mode acceptEdits --add-dir $TEST_TMP/android state --add-dir $TEST_TMP/gradle cache --add-dir $TEST_TMP/android sdk" || return 1

  write_active_plan claude-interactive-roots 2026-07-17T13:00:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" "$LEMURS" mort claude-interactive-roots --interactive --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "--add-dir $TEST_TMP/android state --add-dir $TEST_TMP/gradle cache --add-dir $TEST_TMP/android sdk" || return 1

  write_active_plan julien-roots 2026-07-17T14:00:00Z
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" julien julien-roots --no-commit >/dev/null || return 1
  root_launches=$(grep -c -- "--add-dir $TEST_TMP/android state" "$MOCK_LOG")
  assert_equals "$root_launches" 1 || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new permissions-guidance >/dev/null || return 1
  assert_contains "$MOCK_LOG" "identify commands that require Mort to write outside the repository" || return 1
  assert_contains "$MOCK_LOG" "lemurs config set mort-writable-roots '/absolute/one,/absolute/two'" || return 1
  assert_not_contains "$MOCK_LOG" "--add-dir $TEST_TMP/android state" || return 1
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
  default_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort provider-default --no-commit) || return 1
  assert_not_contains "$MOCK_LOG" "--model" || return 1
  case "$default_output" in *"model: provider default"*) ;; *) fail "provider default was not included in startup output"; return 1 ;; esac
  report_file=$(find "$TEST_REPO/.lemurs/plans/provider-default/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Model: `provider default`' || return 1

  HOME="$TEST_HOME" "$LEMURS" config set mort_model configured/model >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null || return 1
  write_active_plan invocation-default 2026-07-17T11:00:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" "$LEMURS" mort invocation-default --interactive --model default --no-commit >/dev/null || return 1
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
  assert_output_contains "$init_help" "--mort-model MODEL" || return 1
  assert_output_contains "$mort_help" "--model MODEL" || return 1
  assert_output_contains "$config_help" "mort_model, mort-model" || return 1
  assert_output_contains "$mort_help" "provider model name or default"
}

test_mort_reasoning_effort_config_and_precedence() {
  new_repo "reasoning effort precedence"
  cd "$TEST_REPO" || return 1
  HOME="$TEST_HOME" "$LEMURS" config --global set mort_reasoning_effort xhigh >/dev/null || return 1
  init_output=$(HOME="$TEST_HOME" "$LEMURS" init --mort-reasoning-effort high) || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent codex >/dev/null || return 1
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
  global_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort global-reasoning --no-commit) || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json -c model_reasoning_effort=xhigh" || return 1
  case "$global_output" in *"reasoning effort: xhigh"*) ;; *) fail "global reasoning effort was not included in startup output"; return 1 ;; esac

  HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort medium >/dev/null || return 1
  project_effort=$(HOME="$TEST_HOME" "$LEMURS" config get mort_reasoning_effort) || return 1
  assert_equals "$project_effort" medium || return 1
  display=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
  case "$display" in *"mort_reasoning_effort=medium (project)"*) ;; *) fail "project Mort reasoning-effort source was not displayed"; return 1 ;; esac
  write_active_plan project-reasoning 2026-07-17T11:00:00Z
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort project-reasoning --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json -c model_reasoning_effort=medium" || return 1

  write_active_plan invocation-reasoning 2026-07-17T12:00:00Z
  : >"$MOCK_LOG"
  invocation_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort invocation-reasoning --reasoning-effort low --no-commit) || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json -c model_reasoning_effort=low" || return 1
  case "$invocation_output" in *"reasoning effort: low"*) ;; *) fail "invocation reasoning effort was not included in startup output"; return 1 ;; esac
  report_file=$(find "$TEST_REPO/.lemurs/plans/invocation-reasoning/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Reasoning effort: `low`'
}

test_mort_reasoning_effort_launch_paths_and_defaults() {
  new_repo "reasoning effort launch paths"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  write_active_plan codex-autonomous-reasoning 2026-07-17T10:00:00Z
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort codex-autonomous-reasoning --autonomous --model o3 --reasoning-effort high --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json --model o3 -c model_reasoning_effort=high" || return 1

  write_active_plan codex-interactive-reasoning 2026-07-17T11:00:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" "$LEMURS" mort codex-interactive-reasoning --interactive --reasoning-effort max --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=--no-alt-screen -c model_reasoning_effort=max -c developer_instructions=" || return 1

  write_active_plan claude-autonomous-reasoning 2026-07-17T12:00:00Z
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort claude-autonomous-reasoning --autonomous --model sonnet --reasoning-effort high --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=--output-format stream-json --verbose --permission-mode acceptEdits --model sonnet --effort high -p" || return 1

  write_active_plan claude-interactive-reasoning 2026-07-17T13:00:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" "$LEMURS" mort claude-interactive-reasoning --interactive --reasoning-effort xhigh --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=--effort xhigh --append-system-prompt" || return 1
  report_file=$(find "$TEST_REPO/.lemurs/plans/claude-interactive-reasoning/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Reasoning effort: `xhigh`' || return 1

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
  default_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort provider-default-reasoning --autonomous --no-commit) || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json -c model_reasoning_effort=low" || return 1
  assert_not_contains "$MOCK_LOG" "--effort" || return 1
  case "$default_output" in *"reasoning effort: model default (low)"*) ;; *) fail "model-default reasoning effort was not included in startup output"; return 1 ;; esac
  report_file=$(find "$TEST_REPO/.lemurs/plans/provider-default-reasoning/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Reasoning effort: `model default (low)`' || return 1

  write_active_plan interactive-model-default-reasoning 2026-07-17T14:15:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" "$LEMURS" mort interactive-model-default-reasoning --interactive --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=--no-alt-screen -c model_reasoning_effort=low -c developer_instructions=" || return 1

  write_active_plan selected-model-default-reasoning 2026-07-17T14:30:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" "$LEMURS" mort selected-model-default-reasoning --interactive --model mock-high-model --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "ARGS=--no-alt-screen --model mock-high-model -c model_reasoning_effort=high -c developer_instructions=" || return 1
  report_file=$(find "$TEST_REPO/.lemurs/plans/selected-model-default-reasoning/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$report_file" 'Reasoning effort: `model default (high)`' || return 1

  HOME="$TEST_HOME" "$LEMURS" config set mort-reasoning-effort high >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null || return 1
  write_active_plan invocation-default-reasoning 2026-07-17T15:00:00Z
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" "$LEMURS" mort invocation-default-reasoning --interactive --reasoning-effort default --no-commit >/dev/null || return 1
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
  assert_output_contains "$init_help" "--mort-reasoning-effort EFFORT" || return 1
  assert_output_contains "$mort_help" "--reasoning-effort EFFORT" || return 1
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
  if HOME="$TEST_HOME" "$LEMURS" restart-plan '../escape' --yes >/dev/null 2>&1; then
    fail "unsafe plan name was accepted for restart"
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
  if HOME="$TEST_HOME" "$LEMURS" restart-plan </dev/null >/dev/null 2>&1; then
    fail "non-interactive restart selector was accepted"
    return 1
  fi
  [ ! -e "$TEST_REPO/escape" ] || fail "unsafe plan escaped state directory"
}

test_restart_plan_archives_and_resets_executions() {
  new_repo "restart-plan"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  complete_plan completed-restart 2 || return 1
  archive_plan_retrospective completed-restart || return 1
  completed_dir="$TEST_REPO/.lemurs/plans/completed-restart"
  completed_created=$(sed -n 's/^created:[[:space:]]*//p' "$completed_dir/plan.md")
  printf '%s\n' 'retained unapplied revision' >"$completed_dir/revision.md"
  printf '%s\n' 'retained retrospective draft' >"$completed_dir/retrospective.md"
  printf '%s\n' 'dirty before restart' >"$TEST_REPO/dirty-restart.txt"
  cp "$completed_dir/plan.md" "$TEST_TMP/completed-before-cancel.md" || return 1

  cancel_output=$(printf 'n\n' | HOME="$TEST_HOME" "$LEMURS" restart-plan completed-restart 2>&1) || return 1
  assert_output_contains "$cancel_output" "every task to pending" || return 1
  assert_output_contains "$cancel_output" "Plan kept: completed-restart" || return 1
  cmp -s "$TEST_TMP/completed-before-cancel.md" "$completed_dir/plan.md" ||
    fail "cancelled restart changed the live plan" || return 1
  [ ! -e "$completed_dir/executions" ] || fail "cancelled restart created an archive" || return 1

  restart_output=$(HOME="$TEST_HOME" "$LEMURS" restart-plan completed-restart --yes 2>&1) || return 1
  assert_output_contains "$restart_output" "the Git worktree is dirty" || return 1
  assert_output_contains "$restart_output" "Plan restarted: completed-restart" || return 1
  assert_output_contains "$restart_output" "Archived execution: 1" || return 1
  assert_output_contains "$restart_output" "New execution: 2" || return 1
  assert_output_contains "$restart_output" "Archive: .lemurs/plans/completed-restart/executions/1" || return 1

  execution_one="$completed_dir/executions/1"
  assert_contains "$execution_one/plan.md" 'status: completed' || return 1
  assert_contains "$execution_one/plan.md" '### T001 [done]' || return 1
  assert_contains "$execution_one/plan.md" '### T002 [done]' || return 1
  assert_file "$execution_one/history/activation.md" || return 1
  assert_file "$execution_one/history/completion.md" || return 1
  assert_file "$execution_one/revision.md" || return 1
  assert_file "$execution_one/retrospective.md" || return 1
  assert_contains "$execution_one/revision.md" 'retained unapplied revision' || return 1
  assert_contains "$execution_one/retrospective.md" 'retained retrospective draft' || return 1
  execution_one_run_count=$(find "$execution_one/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$execution_one_run_count" 2 || return 1
  execution_one_retro_count=$(find "$execution_one/retrospectives" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$execution_one_retro_count" 1 || return 1
  assert_contains "$execution_one/history/completion.md" '../runs/' || return 1
  [ ! -e "$execution_one/executions" ] || fail "execution archive recursively nested prior archives" || return 1
  archived_writable=$(find "$execution_one" -type f -perm -200 | wc -l | tr -d ' ')
  assert_equals "$archived_writable" 0 || return 1

  assert_contains "$completed_dir/plan.md" 'status: active' || return 1
  live_created=$(sed -n 's/^created:[[:space:]]*//p' "$completed_dir/plan.md")
  assert_equals "$live_created" "$completed_created" || return 1
  live_pending=$(awk '/^### T[0-9][0-9][0-9] \[pending\] / { count++ } END { print count + 0 }' "$completed_dir/plan.md")
  assert_equals "$live_pending" 2 || return 1
  assert_contains "$completed_dir/history/activation.md" '### T001 [pending]' || return 1
  assert_contains "$completed_dir/history/activation.md" '### T002 [pending]' || return 1
  [ ! -e "$completed_dir/revision.md" ] || fail "unapplied revision leaked into new execution" || return 1
  [ ! -e "$completed_dir/retrospective.md" ] || fail "retrospective draft leaked into new execution" || return 1
  [ ! -e "$completed_dir/retrospectives" ] || fail "old retrospectives leaked into new execution" || return 1
  live_run_count=$(find "$completed_dir/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$live_run_count" 0 || return 1
  restart_record=$(find "$completed_dir/history/restarts" -type f -name '*.md' | sed -n '1p')
  assert_file "$restart_record" || return 1
  assert_contains "$restart_record" 'Source execution: `1`' || return 1
  assert_contains "$restart_record" 'New execution: `2`' || return 1
  assert_contains "$restart_record" 'Source status: `completed`' || return 1
  assert_contains "$restart_record" 'Worktree: `dirty`' || return 1
  assert_contains "$restart_record" '?? dirty-restart.txt' || return 1
  assert_contains "$restart_record" 'did not restore, roll back, or verify Git' || return 1

  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort completed-restart --one-task --autonomous --no-commit >/dev/null || return 1
  second_output=$(HOME="$TEST_HOME" "$LEMURS" restart-plan completed-restart --yes 2>&1) || return 1
  assert_output_contains "$second_output" "Archived execution: 2" || return 1
  assert_output_contains "$second_output" "New execution: 3" || return 1
  assert_contains "$completed_dir/executions/2/plan.md" '### T001 [done]' || return 1
  assert_contains "$completed_dir/executions/2/plan.md" '### T002 [pending]' || return 1
  assert_dir "$completed_dir/executions/1" || return 1
  restart_record_count=$(find "$completed_dir/history/restarts" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$restart_record_count" 2 || return 1
  archived_restart_count=$(find "$completed_dir/executions/2/history/restarts" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$archived_restart_count" 1 || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort completed-restart --autonomous --no-commit >/dev/null || return 1
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice completed-restart --retro >/dev/null || return 1
  assert_not_contains "$MOCK_LOG" 'executions/1' || return 1
  assert_not_contains "$MOCK_LOG" 'retained unapplied revision' || return 1
  assert_file "$completed_dir/history/completion.md" || return 1
  current_run_count=$(find "$completed_dir/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$current_run_count" 2 || return 1

  activate_plan partial-restart 3 || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort partial-restart --one-task --autonomous --no-commit >/dev/null || return 1
  if env HOME="$TEST_HOME" MOCK_OUTCOME=blocked "$LEMURS" mort partial-restart --one-task --autonomous --no-commit >/dev/null 2>&1; then
    fail "blocked partial restart fixture unexpectedly succeeded"
    return 1
  fi
  HOME="$TEST_HOME" "$LEMURS" restart-plan partial-restart --yes >/dev/null 2>&1 || return 1
  partial_dir="$TEST_REPO/.lemurs/plans/partial-restart"
  assert_contains "$partial_dir/executions/1/plan.md" '### T001 [done]' || return 1
  assert_contains "$partial_dir/executions/1/plan.md" '### T002 [blocked]' || return 1
  assert_contains "$partial_dir/executions/1/plan.md" '### T003 [pending]' || return 1
  partial_pending=$(awk '/^### T[0-9][0-9][0-9] \[pending\] / { count++ } END { print count + 0 }' "$partial_dir/plan.md")
  assert_equals "$partial_pending" 3 || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new restart-draft >/dev/null || return 1
  if HOME="$TEST_HOME" "$LEMURS" restart-plan restart-draft --yes >/dev/null 2>&1; then
    fail "restart-plan accepted a draft"
    return 1
  fi
  write_active_plan malformed-restart 2098-01-01T00:00:00Z
  sed '/^## Decisions$/d' "$TEST_REPO/.lemurs/plans/malformed-restart/plan.md" \
    >"$TEST_REPO/.lemurs/plans/malformed-restart/plan.md.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/plans/malformed-restart/plan.md.tmp" \
    "$TEST_REPO/.lemurs/plans/malformed-restart/plan.md"
  if HOME="$TEST_HOME" "$LEMURS" restart-plan malformed-restart --yes >/dev/null 2>&1; then
    fail "restart-plan accepted an invalid active plan"
    return 1
  fi

  write_active_plan staged-restart-failure 2098-02-01T00:00:00Z
  staged_dir="$TEST_REPO/.lemurs/plans/staged-restart-failure"
  cp "$staged_dir/plan.md" "$TEST_TMP/staged-restart-before.md" || return 1
  printf '%s\n' 'reserved archive collision' >"$staged_dir/executions"
  if HOME="$TEST_HOME" "$LEMURS" restart-plan staged-restart-failure --yes >/dev/null 2>&1; then
    fail "restart-plan unexpectedly survived an invalid archive path"
    return 1
  fi
  cmp -s "$TEST_TMP/staged-restart-before.md" "$staged_dir/plan.md" ||
    fail "failed staged restart changed the original plan" || return 1
  assert_contains "$staged_dir/executions" 'reserved archive collision' || return 1
  restart_stage_count=$(find "$TEST_REPO/.lemurs" -maxdepth 1 -type d -name '.restart-*' | wc -l | tr -d ' ')
  assert_equals "$restart_stage_count" 0 || return 1

  write_active_plan latest-restart 2099-12-31T23:59:59Z
  latest_output=$(HOME="$TEST_HOME" "$LEMURS" restart-plan --latest --yes 2>&1) || return 1
  assert_output_contains "$latest_output" "Plan restarted: latest-restart" || return 1

  HOME="$TEST_HOME" "$LEMURS" delete-plan completed-restart --yes >/dev/null || return 1
  [ ! -e "$completed_dir" ] || fail "delete-plan retained archived executions" || return 1
}

test_restart_plan_preserves_followup_lineage() {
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
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort restart-root-followup-1 --autonomous --no-commit >/dev/null || return 1

  HOME="$TEST_HOME" "$LEMURS" restart-plan restart-root --yes >/dev/null 2>&1 || return 1
  root_dir="$TEST_REPO/.lemurs/plans/restart-root"
  [ ! -e "$root_dir/retrospectives" ] || fail "root retrospective remained live after restart" || return 1
  archived_source="$root_dir/executions/1/retrospectives/$(basename -- "$root_retrospective")"
  assert_file "$archived_source" || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort restart-root --autonomous --no-commit >/dev/null || return 1

  HOME="$TEST_HOME" "$LEMURS" restart-plan restart-root-followup-1 --yes >/dev/null 2>&1 || return 1
  cmp -s "$TEST_TMP/restart-child-origin.md" "$child_origin" ||
    fail "restart changed authoritative follow-up origin" || return 1
  assert_file "$child_dir/executions/1/history/origin.md" || return 1
  assert_contains "$child_origin" "source_retrospective: $root_retrospective" || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice restart-root-followup-1 >/dev/null || return 1
  assert_contains "$MOCK_LOG" '# Retrospective: restart-root' || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort restart-root-followup-1 --autonomous --no-commit >/dev/null || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice restart-root-followup-1 --follow-up >/dev/null || return 1
  grandchild="$TEST_REPO/.lemurs/plans/restart-root-followup-2"
  assert_contains "$grandchild/history/origin-candidate.md" 'root_plan: restart-root' || return 1
  assert_contains "$grandchild/history/origin-candidate.md" 'parent_plan: restart-root-followup-1' || return 1
  assert_contains "$grandchild/history/origin-candidate.md" 'generation: 2' || return 1
}

test_restart_plan_respects_execution_lock() {
  new_repo "restart-lock"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan locked-restart || return 1
  restart_ready="$TEST_REPO/restart-ready"
  restart_release="$TEST_REPO/restart-release"
  restart_mort_pid=""
  restart_lock_cleanup() {
    [ -z "$restart_mort_pid" ] || kill "$restart_mort_pid" 2>/dev/null || true
    : >"$restart_release"
    [ -z "$restart_mort_pid" ] || wait "$restart_mort_pid" 2>/dev/null || true
  }
  trap restart_lock_cleanup EXIT
  env HOME="$TEST_HOME" MOCK_READY_FILE="$restart_ready" MOCK_RELEASE_FILE="$restart_release" \
    MOCK_WAIT_ROLE=mort "$LEMURS" mort locked-restart --autonomous --no-commit >/dev/null 2>&1 &
  restart_mort_pid=$!
  wait_for_file "$restart_ready" || return 1
  if HOME="$TEST_HOME" "$LEMURS" restart-plan locked-restart --yes >/dev/null 2>&1; then
    fail "restart-plan ignored the repository execution lock"
    return 1
  fi
  [ ! -e "$TEST_REPO/.lemurs/plans/locked-restart/executions" ] ||
    fail "locked restart created an execution archive" || return 1
  : >"$restart_release"
  wait "$restart_mort_pid" || return 1
  restart_mort_pid=""
  trap - EXIT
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
  printf '%s\n' retained >"$TEST_REPO/.lemurs/plans/delete-me/revision.md"
  printf '%s\n' retained >"$TEST_REPO/.lemurs/plans/delete-me/runs/report.md"
  cancel_output=$(printf 'n\n' | HOME="$TEST_HOME" "$LEMURS" delete-plan delete-me) || return 1
  assert_dir "$TEST_REPO/.lemurs/plans/delete-me" || return 1
  case "$cancel_output" in *"Plan kept: delete-me"*) ;; *) fail "delete cancellation was not reported"; return 1 ;; esac
  delete_output=$(printf 'y\n' | HOME="$TEST_HOME" "$LEMURS" delete-plan delete-me) || return 1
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
  cd src || return 1
  maurice_output=$(env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new instructed) || return 1
  plan_file="$TEST_REPO/.lemurs/plans/instructed/plan.md"
  assert_contains "$plan_file" "status: active" || return 1
  assert_not_contains "$plan_file" "## Open Questions" || return 1
  assert_contains "$MOCK_LOG" "Supplemental CLAUDE.md (repository-root)" || return 1
  assert_contains "$MOCK_LOG" "Primary AGENTS.md (repository-root)" || return 1
  assert_contains "$MOCK_LOG" "Supplemental CLAUDE.md (src)" || return 1
  assert_contains "$MOCK_LOG" "Primary AGENTS.md (src)" || return 1
  grep -Fqx "VISIBLE=" "$MOCK_LOG" || fail "Maurice received a synthetic visible prompt" || return 1
  assert_contains "$MOCK_LOG" "developer_instructions=" || return 1
  assert_contains "$MOCK_LOG" "plan name is only an identifier" || return 1
  assert_contains "$MOCK_LOG" "refer to yourself as Maurice" || return 1
  assert_contains "$MOCK_LOG" "This naming rule applies only to you" || return 1
  assert_contains "$MOCK_LOG" "Do not assign or enforce a persona" || return 1
  assert_contains "$MOCK_LOG" "exhaust relevant code, tests, configuration" || return 1
  assert_contains "$MOCK_LOG" "remaining uncertainty could materially change behavior" || return 1
  assert_contains "$MOCK_LOG" "viable choices and their consequences" || return 1
  assert_contains "$MOCK_LOG" "single request for approval of the complete plan" || return 1
  assert_contains "$MOCK_LOG" "walk through scope, shared decisions, task order, implementation approaches" || return 1
  assert_contains "$MOCK_LOG" 'At Slice, write every task header in the exact form `### TNNN [pending|done|blocked] Title`' || return 1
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
  private_file="$TEST_REPO/.lemurs/instructions.md"

  : >"$MOCK_LOG"
  activate_plan private-empty 2 || return 1
  assert_not_contains "$MOCK_LOG" "Private repository guidance (.lemurs/instructions.md)" || return 1
  assert_contains "$MOCK_LOG" "--- Repository knowledge (.lemurs/knowledge.md) ---" || return 1

  rm -f "$private_file" || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new private-absent >/dev/null || return 1
  assert_not_contains "$MOCK_LOG" "Private repository guidance (.lemurs/instructions.md)" || return 1

  printf '%s\n' 'CHECKED_REPOSITORY_GUIDANCE' >AGENTS.md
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
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort private-empty --one-task --autonomous --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "--- Lemurs mort instructions ---" || return 1
  assert_contains "$MOCK_LOG" "PRIVATE_REPOSITORY_GUIDANCE_MARKER" || return 1
  assert_contains "$MOCK_LOG" "REPOSITORY_KNOWLEDGE_MARKER" || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" julien private-empty --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "--- Lemurs mort instructions ---" || return 1
  assert_contains "$MOCK_LOG" "PRIVATE_REPOSITORY_GUIDANCE_MARKER" || return 1

  activate_plan private-julien-review || return 1
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_REVIEW=escalate \
    "$LEMURS" julien private-julien-review --no-commit >/dev/null 2>&1; then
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
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=delete \
    "$LEMURS" maurice --new private-delete >/dev/null || return 1
  [ ! -e "$private_file" ] || fail "accepted private-guidance deletion was restored" || return 1

  printf 'yes\n' | env HOME="$TEST_HOME" MOCK_ACTION=save \
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=replace \
    "$LEMURS" maurice --new private-create >/dev/null || return 1
  assert_contains "$private_file" "PROPOSED_PRIVATE_GUIDANCE" || return 1
  assert_equals "$(file_mode "$private_file")" 600 || return 1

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

  private_interrupt_ready="$TEST_REPO/private-interrupt-ready"
  private_interrupt_release="$TEST_REPO/private-interrupt-release"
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
    MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=directory \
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
      "$LEMURS" mort private-auto-mort --autonomous --no-commit 2>&1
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
      MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=append MOCK_PRIVATE_MUTATE_ROLE=maurice-recovery \
      "$LEMURS" julien private-auto-maurice --no-commit 2>&1
  ) && {
    fail "autonomous Maurice retained a private-guidance edit"
    return 1
  }
  assert_output_not_contains "$private_maurice_output" "Keep changes to .lemurs/instructions.md?" || return 1
  cmp -s "$TEST_HOME/private-autonomous-before" "$private_file" ||
    fail "autonomous Maurice did not restore private guidance" || return 1

  activate_plan private-auto-julien || return 1
  private_julien_output=$(
    env HOME="$TEST_HOME" MOCK_OUTCOME=blocked \
      MOCK_PRIVATE_FILE="$private_file" MOCK_PRIVATE_ACTION=append MOCK_PRIVATE_MUTATE_ROLE=julien \
      "$LEMURS" julien private-auto-julien --no-commit 2>&1
  ) && {
    fail "autonomous Julien retained a private-guidance edit"
    return 1
  }
  assert_output_not_contains "$private_julien_output" "Keep changes to .lemurs/instructions.md?" || return 1
  cmp -s "$TEST_HOME/private-autonomous-before" "$private_file" ||
    fail "autonomous Julien did not restore private guidance" || return 1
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
    assert_output_contains "$header_output" "expected: ### TNNN [pending|done|blocked] Title" || return 1
    assert_output_contains "$header_output" "level-three headings are reserved for task" || return 1
    assert_output_contains "$header_output" "candidate was retained for the next Maurice session" || return 1
  done

  assert_contains "$TEST_REPO/.lemurs/plans/header-stray/plan.md" "### Implementation Notes" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/header-id/plan.md" "### T01 [pending]" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/header-status/plan.md" "### T001 [ready]" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/header-empty/plan.md" "### T001 [pending]" || return 1
}

test_schema2_approach_contract_and_execution_prompts() {
  new_repo "schema 2 approach contract"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new structured-draft >/dev/null || return 1
  structured_draft="$TEST_REPO/.lemurs/plans/structured-draft/plan.md"
  assert_contains "$structured_draft" "lemurs: 2" || return 1
  assert_contains "$structured_draft" "- Approach:" || return 1
  assert_contains "$structured_draft" "  - Identify the relevant components or interfaces and the implementation sequence." || return 1

  for approach_defect in missing empty malformed; do
    defect_plan="approach-$approach_defect"
    if env HOME="$TEST_HOME" MOCK_ACTION=approve_existing MOCK_APPROACH_DEFECT="$approach_defect" \
      "$LEMURS" maurice --new "$defect_plan" >/dev/null 2>&1; then
      fail "schema-2 activation accepted a $approach_defect approach"
      return 1
    fi
    defect_file="$TEST_REPO/.lemurs/plans/$defect_plan/plan.md"
    assert_contains "$defect_file" "lemurs: 2" || return 1
    assert_contains "$defect_file" "status: draft" || return 1
  done

  activate_plan approach-prompts 2 || return 1
  prompt_plan="$TEST_REPO/.lemurs/plans/approach-prompts/plan.md"
  assert_contains "$prompt_plan" "lemurs: 2" || return 1
  assert_contains "$prompt_plan" "  - Extend the existing component boundary, then connect the dependent behavior." || return 1
  assert_contains "$prompt_plan" "  - Preserve compatibility and cover success and expected failure paths with focused tests." || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort approach-prompts --autonomous --one-task --no-commit >/dev/null || return 1
  assert_contains "$MOCK_LOG" "--- Selected task ---" || return 1
  assert_contains "$MOCK_LOG" "  - Extend the existing component boundary, then connect the dependent behavior." || return 1
  assert_contains "$MOCK_LOG" "  - Preserve compatibility and cover success and expected failure paths with focused tests." || return 1
  assert_contains "$MOCK_LOG" "Treat the selected task's required Approach as binding for behavior, architecture, interfaces, and constraints." || return 1
  assert_contains "$MOCK_LOG" "Treat the supplied Approach as binding for behavior, architecture, interfaces, and constraints" || return 1
  assert_contains "$MOCK_LOG" "adapt stale names, paths, or local mechanics" || return 1
  assert_contains "$MOCK_LOG" "report any such adaptation in the implementation summary" || return 1
  assert_contains "$MOCK_LOG" 'report `blocked` rather than silently replanning' || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" julien approach-prompts --no-commit >/dev/null || return 1
  assert_contains "$prompt_plan" "status: completed" || return 1
  assert_contains "$MOCK_LOG" "Treat the selected task's required Approach as binding for behavior, architecture, interfaces, and constraints." || return 1
  assert_contains "$MOCK_LOG" "Treat the supplied Approach as binding for behavior, architecture, interfaces, and constraints" || return 1
}

test_current_contract_rejections_before_execution() {
  new_repo "current contract rejections"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  write_active_plan schema-one-cutoff 2026-07-17T10:00:00Z
  sed 's/^lemurs: 2$/lemurs: 1/' "$TEST_REPO/.lemurs/plans/schema-one-cutoff/plan.md" \
    >"$TEST_REPO/.lemurs/plans/schema-one-cutoff/plan.md.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/plans/schema-one-cutoff/plan.md.tmp" \
    "$TEST_REPO/.lemurs/plans/schema-one-cutoff/plan.md"
  assert_unsupported_without_mutation_or_provider schema-one-cutoff maurice schema-one-cutoff || return 1

  for metadata_field in created updated task_complexity; do
    metadata_plan="missing-${metadata_field//_/-}"
    write_active_plan "$metadata_plan" 2026-07-17T11:00:00Z
    sed "/^$metadata_field:/d" "$TEST_REPO/.lemurs/plans/$metadata_plan/plan.md" \
      >"$TEST_REPO/.lemurs/plans/$metadata_plan/plan.md.tmp" || return 1
    mv -f "$TEST_REPO/.lemurs/plans/$metadata_plan/plan.md.tmp" \
      "$TEST_REPO/.lemurs/plans/$metadata_plan/plan.md"
    assert_unsupported_without_mutation_or_provider "$metadata_plan" mort "$metadata_plan" --no-commit || return 1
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
  assert_unsupported_without_mutation_or_provider missing-approach julien missing-approach --no-commit || return 1

  write_active_plan missing-activation 2026-07-17T13:00:00Z
  rm -f "$TEST_REPO/.lemurs/plans/missing-activation/history/activation.md"
  assert_unsupported_without_mutation_or_provider missing-activation restart-plan missing-activation --yes || return 1

  write_active_plan old-revision 2026-07-17T13:30:00Z
  cp "$TEST_REPO/.lemurs/plans/old-revision/plan.md" \
    "$TEST_REPO/.lemurs/plans/old-revision/revision.md" || return 1
  sed 's/^lemurs: 2$/lemurs: 1/' "$TEST_REPO/.lemurs/plans/old-revision/revision.md" \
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

test_recovery_current_contract_and_maurice_handoff() {
  new_repo "recovery current contract and Maurice handoff"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  write_active_plan current-schema-recovery 2026-07-17T10:00:00Z
  current_state="$TEST_HOME/current-schema-recovery-state"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$current_state" MOCK_OUTCOME_SEQUENCE_T001=blocked,done MOCK_REVIEW=approve \
    "$LEMURS" julien current-schema-recovery --no-commit >/dev/null || return 1
  current_plan="$TEST_REPO/.lemurs/plans/current-schema-recovery/plan.md"
  assert_contains "$current_plan" "lemurs: 2" || return 1
  assert_contains "$current_plan" "- Approach:" || return 1

  activate_plan schema2-recovery-handoff || return 1
  : >"$MOCK_LOG"
  if recovery_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_RECOVERY_ACTION=remove_approach \
    "$LEMURS" julien schema2-recovery-handoff --no-commit 2>&1); then
    fail "schema-2 recovery removed a required approach"
    return 1
  fi
  recovery_dir="$TEST_REPO/.lemurs/plans/schema2-recovery-handoff"
  assert_contains "$recovery_dir/plan.md" "lemurs: 2" || return 1
  assert_contains "$recovery_dir/revision.md" "lemurs: 2" || return 1
  assert_contains "$recovery_dir/revision.md" "- Approach:" || return 1
  assert_not_contains "$MOCK_LOG" "--- Julien independent review ---" || return 1
  assert_output_contains "$recovery_output" "lemurs maurice schema2-recovery-handoff" || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice schema2-recovery-handoff >/dev/null || return 1
  assert_contains "$MOCK_LOG" "--- Retained Julien escalation evidence ---" || return 1
  assert_contains "$MOCK_LOG" "--- Triggering Mort evidence ---" || return 1
  assert_contains "$MOCK_LOG" "User decision required" || return 1
  assert_contains "$MOCK_LOG" "ask rather than inventing the missing preference" || return 1

  activate_plan autonomous-preference-handoff || return 1
  : >"$MOCK_LOG"
  if preference_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_RECOVERY_RESULT=blocked \
    MOCK_RECOVERY_SUMMARY="a compatibility choice is not approved" \
    MOCK_RECOVERY_DETAILS="choose whether the legacy interface remains supported" \
    "$LEMURS" julien autonomous-preference-handoff --no-commit 2>&1); then
    fail "autonomous recovery resolved a new user preference"
    return 1
  fi
  assert_not_contains "$MOCK_LOG" "--- Julien independent review ---" || return 1
  assert_output_contains "$preference_output" "Maurice identified a consequential user decision." || return 1
  assert_output_contains "$preference_output" "lemurs maurice autonomous-preference-handoff" || return 1
  preference_review=$(find "$TEST_REPO/.lemurs/plans/autonomous-preference-handoff/reviews" -type f -name '*.md' | sed -n '1p')
  assert_contains "$preference_review" "choose whether the legacy interface remains supported" || return 1
}

test_claude_starts_maurice_without_synthetic_prompt() {
  new_repo "claude-maurice-opener"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent claude >/dev/null || return 1
  printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new claude-plan >/dev/null || return 1
  assert_contains "$MOCK_LOG" "PROVIDER=claude" || return 1
  assert_contains "$MOCK_LOG" "ARGS=--permission-mode auto --append-system-prompt" || return 1
  grep -Fqx "VISIBLE=" "$MOCK_LOG" || fail "Claude Maurice received a synthetic visible prompt"
}

test_jsonl_decoder_provider_fixtures() {
  decoder="$PROJECT_DIR/lib/jsonl-decode.awk"
  fixture="$TEST_TMP/jsonl-provider-fixtures.jsonl"
  decoded="$TEST_TMP/jsonl-provider-fixtures.out"
  cat >"$fixture" <<'EOF'
{"type":"item.completed","item":{"type":"reasoning","text":"hidden thought"}}
{"type":"item.completed","item":{"type":"agent_message","text":"First caf\u00e9 \u03bb"}}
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
{"type":"assistant","message":{"type":"message","role":"assistant","content":[{"type":"text","text":"Claude nested narration"}]}}
{"type":"assistant","message":{"type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"bash -n bin/lemurs"}}]}}
{"type":"result","subtype":"success","result":"Claude final","total_cost_usd":0,"usage":{"input_tokens":5,"cache_creation_input_tokens":6,"cache_read_input_tokens":7,"output_tokens":8,"context_window":20}}
not json
{"type":"item.completed","item":{"type":"agent_message","text":"unterminated"}
{"type":"unknown.event","message":"raw json should not leak"}
EOF
  awk -f "$decoder" "$fixture" >"$decoded" || return 1
  assert_contains "$decoded" "narration	First café λ" || return 1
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
  assert_contains "$decoded" "final	provider failed" || return 1
  assert_contains "$decoded" 'narration	Claude narration with tab\tand quote "ok"' || return 1
  assert_contains "$decoded" "narration	Claude nested narration" || return 1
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
  assert_equals "$(wc -l <"$large_decoded" | tr -d ' ')" 2 || return 1
  [ "$decoder_elapsed" -le 15 ] || fail "large Claude image event took ${decoder_elapsed}s to skip" || return 1
}

test_mort_retry_prompt_handoffs() {
  new_repo "standalone retry handoff"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  printf '%s\n' original >invocation-user.txt
  git add invocation-user.txt && git commit -qm "Add user fixture" || return 1
  activate_plan standalone-retry-handoff || return 1
  printf '%s\n' user-change >>invocation-user.txt
  printf '%s\n' user-scratch >invocation-scratch.txt
  retained_file="$TEST_REPO/retained-retry.txt"
  retry_state="$TEST_HOME/retry-state"
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$retry_state" MOCK_OUTCOME_SEQUENCE_T001=retry,done \
    MOCK_IMPLEMENT_FILE="$retained_file" MOCK_SUMMARY='created retained-retry.txt' \
    "$LEMURS" mort standalone-retry-handoff --max-retries 1 --no-commit >/dev/null || return 1
  assert_equals "$(grep -Fc -- '--- Previous Mort report ---' "$MOCK_LOG")" 1 || return 1
  assert_contains "$MOCK_LOG" '--- Invocation-start worktree status (pre-existing work) ---' || return 1
  assert_contains "$MOCK_LOG" ' M invocation-user.txt' || return 1
  assert_contains "$MOCK_LOG" '?? invocation-scratch.txt' || return 1
  assert_contains "$MOCK_LOG" '--- Retained retry worktree status (new since invocation start) ---' || return 1
  assert_contains "$MOCK_LOG" '?? retained-retry.txt' || return 1
  assert_contains "$MOCK_LOG" 'created retained-retry.txt' || return 1
  assert_contains "$MOCK_LOG" 'Do not return retry while a command you started is still running.' || return 1

  new_repo "julien retry handoff"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  printf '%s\n' original >invocation-user.txt
  git add invocation-user.txt && git commit -qm "Add user fixture" || return 1
  activate_plan julien-retry-handoff || return 1
  printf '%s\n' user-change >>invocation-user.txt
  printf '%s\n' user-scratch >invocation-scratch.txt
  retained_file="$TEST_REPO/retained-retry.txt"
  retry_state="$TEST_HOME/retry-state"
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$retry_state" MOCK_OUTCOME_SEQUENCE_T001=retry,done \
    MOCK_IMPLEMENT_FILE="$retained_file" MOCK_SUMMARY='created retained-retry.txt' \
    "$LEMURS" julien julien-retry-handoff --max-retries 1 --no-commit >/dev/null || return 1
  assert_equals "$(grep -Fc -- '--- Previous Mort report ---' "$MOCK_LOG")" 1 || return 1
  assert_contains "$MOCK_LOG" '--- Invocation-start worktree status (pre-existing work) ---' || return 1
  assert_contains "$MOCK_LOG" ' M invocation-user.txt' || return 1
  assert_contains "$MOCK_LOG" '?? invocation-scratch.txt' || return 1
  assert_contains "$MOCK_LOG" '--- Retained retry worktree status (new since invocation start) ---' || return 1
  assert_contains "$MOCK_LOG" '?? retained-retry.txt' || return 1
  assert_contains "$MOCK_LOG" 'created retained-retry.txt' || return 1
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

  activate_plan macos-idle-sleep || return 1
  env HOME="$TEST_HOME" PATH="$platform_bin:$PATH" MOCK_UNAME_PLATFORM=Darwin \
    CAFFEINATE_LOG="$caffeinate_log" "$LEMURS" mort macos-idle-sleep --autonomous --no-commit >/dev/null || return 1
  assert_contains "$caffeinate_log" 'CAFFEINATE=-i codex exec --json' || return 1

  activate_plan linux-direct-launch || return 1
  caffeinate_count=$(wc -l <"$caffeinate_log" | tr -d ' ')
  env HOME="$TEST_HOME" PATH="$platform_bin:$PATH" MOCK_UNAME_PLATFORM=Linux \
    CAFFEINATE_LOG="$caffeinate_log" "$LEMURS" mort linux-direct-launch --autonomous --no-commit >/dev/null || return 1
  assert_equals "$(wc -l <"$caffeinate_log" | tr -d ' ')" "$caffeinate_count"
}

test_codex_nested_autonomous_session_normalization() {
  new_repo "codex-nested-session"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan codex-nested-session || return 1
  output=$(env HOME="$TEST_HOME" MOCK_CODEX_NESTED=1 "$LEMURS" mort codex-nested-session --autonomous --verbose --no-commit) || return 1
  assert_output_contains "$output" "Mort nested narration with café and λ" || return 1
  assert_output_contains "$output" "bash -n bin/lemurs" || return 1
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
  activate_plan codex-nested-blocked || return 1
  if blocked_output=$(env HOME="$TEST_HOME" MOCK_CODEX_NESTED=1 MOCK_OUTCOME=blocked MOCK_DETAILS='nested blocker' "$LEMURS" mort codex-nested-blocked --autonomous --verbose --no-commit 2>&1); then
    fail "nested Codex blocked outcome completed the plan"
    return 1
  fi
  assert_output_contains "$blocked_output" "Mort outcome: blocked" || return 1
  assert_output_not_contains "$blocked_output" "malformed or missing outcome data" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/codex-nested-blocked/plan.md" "### T001 [blocked]" || return 1

  new_repo "codex-nested-retry"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan codex-nested-retry || return 1
  if retry_output=$(env HOME="$TEST_HOME" MOCK_CODEX_NESTED=1 MOCK_OUTCOME=retry MOCK_DETAILS='nested retry' "$LEMURS" mort codex-nested-retry --autonomous --verbose --max-retries 0 --no-commit 2>&1); then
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

  deleted_output=$(printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=request_delete "$LEMURS" maurice keep-draft) || return 1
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
  activate_plan ordered 2 || return 1
  plan_file="$TEST_REPO/.lemurs/plans/ordered/plan.md"
  assert_contains "$plan_file" "status: active" || return 1
  ordered_task_ids=$(awk '/^### T[0-9][0-9][0-9] \[(pending|done|blocked)\] / { print $2 }' "$plan_file")
  assert_equals "$ordered_task_ids" "$(printf 'T001\nT002')" || return 1
  : >"$MOCK_LOG"
  mkdir -p "$TEST_REPO/mort-tmp"
  mort_output=$(env HOME="$TEST_HOME" TMPDIR="$TEST_REPO/mort-tmp" MOCK_OUTCOME=done MOCK_ECHO_CONTRACT=1 MOCK_IMPLEMENT_FILE="$TEST_REPO/implementation.txt" "$LEMURS" mort ordered --no-commit) || return 1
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
  assert_contains "$MOCK_LOG" 'Lemurs recognizes tasks only from headers in the exact form `### TNNN [pending|done|blocked] Title`' || return 1
  assert_file "$TEST_REPO/implementation.txt" || return 1
  task_sessions=$(grep -c '^ARGS=exec ' "$MOCK_LOG")
  assert_equals "$task_sessions" 2 || return 1
  report_count=$(find "$TEST_REPO/.lemurs/plans/ordered/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$report_count" 2 || return 1
  assert_output_contains "$mort_output" "Mort outcome: done" || return 1
  assert_output_contains "$mort_output" "Plan completed: ordered" || return 1
  assert_output_contains "$mort_output" "Plan: ordered" || return 1
  assert_output_contains "$mort_output" "Mort attempt 1/4 for task 1/2: T001 - Implement the first objective" || return 1
  assert_output_contains "$mort_output" "Mort attempt 1/4 for task 2/2: T002 - Implement the second objective" || return 1
  assert_output_contains "$mort_output" "Mort session finished: status success, elapsed" || return 1
  assert_output_contains "$mort_output" "Run summary: completed in" || return 1
  assert_output_contains "$mort_output" "sessions: 2; input tokens: 2 468; cached input tokens: 400; output tokens: 112" || return 1
  assert_output_not_contains "$mort_output" "context remaining unavailable" || return 1
  grep -Fq -- 'Input tokens: `1234`' "$TEST_REPO/.lemurs/plans/ordered/runs/"*.md || fail "autonomous input tokens were not retained exactly" || return 1
  grep -Fq -- 'Cached input tokens: `200`' "$TEST_REPO/.lemurs/plans/ordered/runs/"*.md || fail "autonomous cached tokens were not retained exactly" || return 1
  grep -Fq -- 'Output tokens: `56`' "$TEST_REPO/.lemurs/plans/ordered/runs/"*.md || fail "autonomous output tokens were not retained exactly" || return 1
  grep -Fq -- 'Context remaining: `unavailable`' "$TEST_REPO/.lemurs/plans/ordered/runs/"*.md || fail "autonomous unavailable context was not retained" || return 1
  if grep -Fq -- '## Automatic Commit' "$TEST_REPO/.lemurs/plans/ordered/runs/"*.md; then
    fail "non-commit reports gained automatic commit metadata"
    return 1
  fi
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

test_lifecycle_telemetry_readability() {
  new_repo "lifecycle-telemetry"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  activate_plan telemetry-unavailable 2 || return 1
  unavailable_output=$(env HOME="$TEST_HOME" MOCK_INPUT_TOKENS=12345 \
    MOCK_CACHED_INPUT_TOKENS=2000 MOCK_OUTPUT_TOKENS=10000 \
    "$LEMURS" mort telemetry-unavailable --no-commit) || return 1
  assert_output_contains "$unavailable_output" "input 12 345, cached 2 000, output 10 000" || return 1
  assert_output_contains "$unavailable_output" "sessions: 2; input tokens: 24 690; cached input tokens: 4 000; output tokens: 20 000" || return 1
  assert_output_not_contains "$unavailable_output" "context remaining unavailable" || return 1
  grep -Fq -- 'Input tokens: `12345`' "$TEST_REPO/.lemurs/plans/telemetry-unavailable/runs/"*.md || fail "reports grouped raw input telemetry" || return 1
  grep -Fq -- 'Context remaining: `unavailable`' "$TEST_REPO/.lemurs/plans/telemetry-unavailable/runs/"*.md || fail "reports omitted unavailable context" || return 1

  activate_plan telemetry-available || return 1
  available_output=$(env HOME="$TEST_HOME" MOCK_INPUT_TOKENS=12345 \
    MOCK_CACHED_INPUT_TOKENS=2000 MOCK_OUTPUT_TOKENS=10000 MOCK_CONTEXT_WINDOW=24690 \
    "$LEMURS" julien telemetry-available --no-commit) || return 1
  assert_output_contains "$available_output" "input 12 345, cached 2 000, output 10 000, context remaining 12 345" || return 1
  available_report=$(find "$TEST_REPO/.lemurs/plans/telemetry-available/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$available_report" 'Input tokens: `12345`' || return 1
  assert_contains "$available_report" 'Context remaining: `12345`' || return 1
}

test_mort_repository_learnings_contract_and_reports() {
  new_repo "mort-repository-learnings"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  activate_plan learning-done || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done \
    MOCK_LEARNINGS='Run focused checks from the repository root with bash tests/run.sh.' \
    "$LEMURS" mort learning-done --autonomous --no-commit >/dev/null || return 1
  done_report=$(find "$TEST_REPO/.lemurs/plans/learning-done/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$done_report" "## Repository Learnings" || return 1
  assert_contains "$done_report" "Run focused checks from the repository root with bash tests/run.sh." || return 1
  assert_contains "$MOCK_LOG" "End your final response with exactly these five single-line fields:" || return 1
  assert_contains "$MOCK_LOG" "LEMURS_LEARNINGS: concise durable repository-specific execution facts" || return 1

  activate_plan learning-retry || return 1
  if env HOME="$TEST_HOME" MOCK_OUTCOME=retry \
    MOCK_LEARNINGS='The source executable is bin/lemurs; do not exercise an installed control-plane build.' \
    "$LEMURS" mort learning-retry --autonomous --max-retries 0 --no-commit >/dev/null 2>&1; then
    fail "repository-learning retry fixture unexpectedly completed"
    return 1
  fi
  retry_report=$(find "$TEST_REPO/.lemurs/plans/learning-retry/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$retry_report" "## Repository Learnings" || return 1
  assert_contains "$retry_report" "The source executable is bin/lemurs" || return 1

  activate_plan learning-blocked || return 1
  if env HOME="$TEST_HOME" MOCK_OUTCOME=blocked \
    MOCK_LEARNINGS='Provider fixtures are controlled by environment variables in tests/run.sh.' \
    "$LEMURS" mort learning-blocked --autonomous --no-commit >/dev/null 2>&1; then
    fail "repository-learning blocked fixture unexpectedly completed"
    return 1
  fi
  blocked_report=$(find "$TEST_REPO/.lemurs/plans/learning-blocked/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$blocked_report" "## Repository Learnings" || return 1
  assert_contains "$blocked_report" "Provider fixtures are controlled by environment variables" || return 1

  activate_plan learning-omitted || return 1
  if env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_OMIT_LEARNINGS=1 \
    "$LEMURS" mort learning-omitted --autonomous --max-retries 0 --no-commit >/dev/null 2>&1; then
    fail "four-field Mort result was accepted"
    return 1
  fi
  assert_contains "$TEST_REPO/.lemurs/plans/learning-omitted/plan.md" "status: active" || return 1
  omitted_report=$(find "$TEST_REPO/.lemurs/plans/learning-omitted/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$omitted_report" "## Repository Learnings" || return 1
  assert_contains "$omitted_report" "None reported" || return 1
  assert_contains "$omitted_report" "malformed or missing outcome data" || return 1

  activate_plan julien-learning-retry || return 1
  retry_state="$TEST_HOME/julien-learning-retry-state"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$retry_state" MOCK_OUTCOME_SEQUENCE_T001=retry,done \
    MOCK_LEARNINGS='Use the repository-owned mock provider for autonomous role-path verification.' \
    "$LEMURS" julien julien-learning-retry --no-commit >/dev/null || return 1
  julien_retry_reports="$TEST_REPO/.lemurs/plans/julien-learning-retry/runs"
  assert_equals "$(find "$julien_retry_reports" -type f -name '*.md' | wc -l | tr -d ' ')" 2 || return 1
  learning_count=$(grep -Fl -- 'Use the repository-owned mock provider' "$julien_retry_reports"/*.md | wc -l | tr -d ' ')
  assert_equals "$learning_count" 2 || return 1
  grep -Flx -- 'retry' "$julien_retry_reports"/*.md >/dev/null ||
    fail "Julien retry report did not retain its outcome" || return 1

  activate_plan julien-learning-blocked || return 1
  blocked_state="$TEST_HOME/julien-learning-blocked-state"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$blocked_state" MOCK_OUTCOME_SEQUENCE_T001=blocked,done \
    MOCK_REVIEW=approve \
    MOCK_LEARNINGS='Recovery fixtures retain each Mort attempt under the plan runs directory.' \
    "$LEMURS" julien julien-learning-blocked --no-commit >/dev/null || return 1
  julien_blocked_reports="$TEST_REPO/.lemurs/plans/julien-learning-blocked/runs"
  assert_equals "$(find "$julien_blocked_reports" -type f -name '*.md' | wc -l | tr -d ' ')" 2 || return 1
  learning_count=$(grep -Fl -- 'Recovery fixtures retain each Mort attempt' "$julien_blocked_reports"/*.md | wc -l | tr -d ' ')
  assert_equals "$learning_count" 2 || return 1
  grep -Flx -- 'blocked' "$julien_blocked_reports"/*.md >/dev/null ||
    fail "Julien blocked report did not retain its outcome" || return 1
}

test_mort_one_task_composes_with_execution_options() {
  new_repo "one-task"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan single-step 2 || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null || return 1
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  one_task_output=$(send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" "$LEMURS" mort --latest --one-task --interactive --model sonnet --reasoning-effort high --no-commit) || return 1
  plan_file="$TEST_REPO/.lemurs/plans/single-step/plan.md"
  assert_contains "$plan_file" "status: active" || return 1
  assert_contains "$plan_file" "### T001 [done]" || return 1
  assert_contains "$plan_file" "### T002 [pending]" || return 1
  assert_contains "$MOCK_LOG" "ARGS=--model sonnet --effort high --append-system-prompt" || return 1
  assert_contains "$MOCK_LOG" "VISIBLE=Work only on single-step T001" || return 1
  report_count=$(find "$TEST_REPO/.lemurs/plans/single-step/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$report_count" 1 || return 1
  assert_output_not_contains "$one_task_output" "Plan completed:" || return 1

  completion_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_PROGRESS=visible-verbose-progress "$LEMURS" mort single-step --one-task --autonomous --verbose --no-commit) || return 1
  assert_contains "$plan_file" "status: completed" || return 1
  assert_output_contains "$completion_output" "Plan completed: single-step"
  assert_output_contains "$completion_output" "visible-verbose-progress"
}

test_mort_default_commits_and_opt_out() {
  new_repo "mort-commit"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan commit-tasks 2 || return 1
  mkdir -p "$TEST_REPO/implementation"

  commit_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_IMPLEMENT_DIR="$TEST_REPO/implementation" "$LEMURS" mort commit-tasks) || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/commit-tasks/plan.md" "status: completed" || return 1
  assert_equals "$(git log -1 --format=%s)" "Implement the second objective" || return 1
  assert_equals "$(git log -2 --format=%s | sed -n '2p')" "Implement the first objective" || return 1
  assert_equals "$(git log --format=%s | wc -l | tr -d ' ')" 3 || return 1
  git ls-files --error-unmatch implementation/T001.txt >/dev/null 2>&1 || fail "the first task changes were not committed" || return 1
  git ls-files --error-unmatch implementation/T002.txt >/dev/null 2>&1 || fail "the second task changes were not committed" || return 1
  [ -z "$(git status --porcelain)" ] || fail "default commits left task changes uncommitted" || return 1
  assert_output_contains "$commit_output" "Automatic commit: created" || return 1
  assert_output_contains "$commit_output" "- Implement the first objective" || return 1
  assert_output_contains "$commit_output" "- Implement the second objective" || return 1
  first_hash=$(git log --format='%H|%s' | awk -F'|' '$2 == "Implement the first objective" { print $1; exit }')
  second_hash=$(git log --format='%H|%s' | awk -F'|' '$2 == "Implement the second objective" { print $1; exit }')
  first_report=$(find "$TEST_REPO/.lemurs/plans/commit-tasks/runs" -type f -name '*-T001*.md' | sed -n '1p')
  second_report=$(find "$TEST_REPO/.lemurs/plans/commit-tasks/runs" -type f -name '*-T002*.md' | sed -n '1p')
  assert_contains "$first_report" '## Automatic Commit' || return 1
  assert_contains "$first_report" 'Result: `created`' || return 1
  assert_contains "$first_report" "Hash: \`$first_hash\`" || return 1
  assert_contains "$first_report" 'Title: `Implement the first objective`' || return 1
  assert_contains "$second_report" "Hash: \`$second_hash\`" || return 1

  activate_plan commit-empty || return 1
  empty_before=$(git rev-list --count HEAD) || return 1
  empty_head=$(git rev-parse HEAD) || return 1
  empty_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort commit-empty) || return 1
  assert_equals "$(git rev-list --count HEAD)" "$empty_before" || return 1
  assert_output_contains "$empty_output" 'Automatic commit: not attempted; no changes' || return 1
  empty_report=$(find "$TEST_REPO/.lemurs/plans/commit-empty/runs" -type f -name '*-T001*.md' | sed -n '1p')
  assert_contains "$empty_report" 'Result: `not attempted`' || return 1
  assert_contains "$empty_report" 'Reason: `no changes`' || return 1
  assert_not_contains "$empty_report" '- Hash:' || return 1
  assert_not_contains "$empty_report" '- Title:' || return 1
  empty_checkpoint="$TEST_REPO/.lemurs/plans/commit-empty/history/completion.md"
  assert_contains "$empty_checkpoint" "Git HEAD: \`$empty_head\`" || return 1
  assert_contains "$empty_checkpoint" 'Completing report:' || return 1
  assert_not_contains "$empty_checkpoint" '- Commit:' || return 1

  activate_plan blocked-commit || return 1
  commit_count=$(git rev-list --count HEAD) || return 1
  if env HOME="$TEST_HOME" MOCK_OUTCOME=blocked "$LEMURS" mort blocked-commit >/dev/null 2>&1; then
    fail "default commit execution succeeded for a blocked task"
    return 1
  fi
  assert_equals "$(git rev-list --count HEAD)" "$commit_count" || return 1

  write_active_plan dirty-commit 2026-07-17T12:00:00Z
  printf '%s\n' unrelated >"$TEST_REPO/unrelated.txt"
  : >"$MOCK_LOG"
  if dirty_default_output=$(HOME="$TEST_HOME" "$LEMURS" mort dirty-commit 2>&1); then
    fail "default commits accepted a dirty worktree"
    return 1
  fi
  assert_output_contains "$dirty_default_output" "commit or stash changes, or use --no-commit" || return 1
  assert_not_contains "$MOCK_LOG" "PROVIDER="

  dirty_commit_count=$(git rev-list --count HEAD) || return 1
  dirty_opt_out_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort dirty-commit --no-commit 2>&1) || return 1
  assert_output_contains "$dirty_opt_out_output" "the Git worktree is dirty; Mort will preserve existing changes" || return 1
  assert_contains "$MOCK_LOG" "PROVIDER=" || return 1
  assert_equals "$(git rev-list --count HEAD)" "$dirty_commit_count" || return 1
  dirty_opt_out_report=$(find "$TEST_REPO/.lemurs/plans/dirty-commit/runs" -type f -name '*-T001*.md' | sed -n '1p')
  assert_not_contains "$dirty_opt_out_report" '## Automatic Commit'
}

test_mort_resumes_retained_commit_work() {
  new_repo "mort retained retry"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan retained-retry 2 || return 1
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
  assert_equals "$(git log -1 --format=%s)" 'Implement the second objective' || return 1
  assert_equals "$(git log -2 --format=%s | sed -n '2p')" 'Implement the first objective' || return 1
  [ -z "$(git status --porcelain)" ] || fail "resumed retry left task work uncommitted" || return 1

  new_repo "mort retained blocker"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan retained-blocker || return 1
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
  assert_equals "$(git log -1 --format=%s)" 'Implement the first objective' || return 1
  git ls-files --error-unmatch blocked-implementation.txt >/dev/null 2>&1 ||
    fail "resumed blocker work was not committed" || return 1
  [ -z "$(git status --porcelain)" ] || fail "resumed blocker left task work uncommitted"
}

test_mort_commit_nonattempts_and_failures() {
  new_repo "mort-commit-nonattempts"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1

  activate_plan commit-blocked || return 1
  if env HOME="$TEST_HOME" MOCK_OUTCOME=blocked "$LEMURS" mort commit-blocked >/dev/null 2>&1; then
    fail "commit-enabled blocked task succeeded"
    return 1
  fi
  blocked_report=$(find "$TEST_REPO/.lemurs/plans/commit-blocked/runs" -type f -name '*-T001*.md' | sed -n '1p')
  assert_contains "$blocked_report" 'Result: `not attempted`' || return 1
  assert_contains "$blocked_report" 'Reason: `blocked`' || return 1

  activate_plan commit-retry || return 1
  if env HOME="$TEST_HOME" MOCK_OUTCOME=retry "$LEMURS" mort commit-retry --max-retries 0 >/dev/null 2>&1; then
    fail "commit-enabled retry task succeeded"
    return 1
  fi
  retry_report=$(find "$TEST_REPO/.lemurs/plans/commit-retry/runs" -type f -name '*-T001*.md' | sed -n '1p')
  assert_contains "$retry_report" 'Result: `not attempted`' || return 1
  assert_contains "$retry_report" 'Reason: `retry`' || return 1
  assert_equals "$(git rev-list --count HEAD)" 1 || return 1

  activate_plan commit-retry-success || return 1
  retry_state="$TEST_HOME/mort-retry-state"
  retry_file="$TEST_REPO/retry-implementation.txt"
  retry_before=$(git rev-list --count HEAD)
  retry_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$retry_state" \
    MOCK_OUTCOME_SEQUENCE_T001=retry,done MOCK_IMPLEMENT_FILE="$retry_file" \
    "$LEMURS" mort commit-retry-success --max-retries 1) || return 1
  assert_equals "$(git rev-list --count HEAD)" "$((retry_before + 1))" || return 1
  assert_equals "$(printf '%s\n' "$retry_output" | grep -Fc -- 'Automatic commit: created')" 1 || return 1
  retry_reports="$TEST_REPO/.lemurs/plans/commit-retry-success/runs"
  grep -Fl -- 'Reason: `retry`' "$retry_reports"/*.md >/dev/null || fail "Mort retry report did not record a non-attempt" || return 1
  grep -Fl -- 'Result: `created`' "$retry_reports"/*.md >/dev/null || fail "eventual Mort success did not record its commit" || return 1

  activate_plan commit-interactive || return 1
  confirmation_baseline=$(mock_provider_done_count)
  interactive_output=$(send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/interactive-implementation.txt" \
      "$LEMURS" mort commit-interactive --interactive) || return 1
  assert_output_contains "$interactive_output" "Automatic commit: created" || return 1
  interactive_report=$(find "$TEST_REPO/.lemurs/plans/commit-interactive/runs" -type f -name '*-T001*.md' | sed -n '1p')
  assert_contains "$interactive_report" 'Result: `created`' || return 1

  activate_plan commit-one-task 2 || return 1
  one_task_before=$(git rev-list --count HEAD) || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_IMPLEMENT_FILE="$TEST_REPO/one-task-implementation.txt" \
    "$LEMURS" mort commit-one-task --one-task >/dev/null || return 1
  assert_equals "$(git rev-list --count HEAD)" "$((one_task_before + 1))" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/commit-one-task/plan.md" 'status: active' || return 1
  one_task_report=$(find "$TEST_REPO/.lemurs/plans/commit-one-task/runs" -type f -name '*-T001*.md' | sed -n '1p')
  assert_contains "$one_task_report" 'Result: `created`' || return 1

  new_repo "mort-staging-failure"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan staging-failure || return 1
  mkdir -p "$TEST_REPO/implementation"
  staging_stdout="$TEST_HOME/staging.out"
  staging_stderr="$TEST_HOME/staging.err"
  env HOME="$TEST_HOME" MOCK_IMPLEMENT_DIR="$TEST_REPO/implementation" MOCK_GIT_FAIL_PHASE=staging \
    "$LEMURS" mort staging-failure >"$staging_stdout" 2>"$staging_stderr" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/staging-failure/plan.md" 'status: completed' || return 1
  assert_contains "$staging_stdout" 'Automatic commit: failed during staging; task remains done' || return 1
  assert_not_contains "$staging_stdout" 'mock git staging' || return 1
  assert_contains "$staging_stderr" 'automatic commit failed during staging for T001; task remains done' || return 1
  assert_contains "$staging_stderr" 'mock git staging stdout' || return 1
  assert_contains "$staging_stderr" 'mock git staging diagnostic' || return 1
  assert_equals "$(git rev-list --count HEAD)" 1 || return 1
  [ -n "$(git status --porcelain)" ] || fail "staging failure did not retain worktree changes" || return 1
  staging_report=$(find "$TEST_REPO/.lemurs/plans/staging-failure/runs" -type f -name '*-T001*.md' | sed -n '1p')
  assert_contains "$staging_report" 'Result: `failed`' || return 1
  assert_contains "$staging_report" 'Phase: `staging`' || return 1
  assert_contains "$staging_report" '    mock git staging stdout' || return 1
  assert_contains "$staging_report" '    mock git staging diagnostic' || return 1

  new_repo "mort-inspection-failure"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan inspection-failure || return 1
  inspection_output="$TEST_HOME/inspection.out"
  env HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/implementation.txt" MOCK_GIT_FAIL_PHASE=inspection \
    "$LEMURS" mort inspection-failure >"$inspection_output" 2>&1 || return 1
  assert_contains "$inspection_output" 'Automatic commit: failed during inspection; task remains done' || return 1
  assert_equals "$(git rev-list --count HEAD)" 1 || return 1
  [ -n "$(git diff --cached --name-only)" ] || fail "inspection failure did not retain staged changes" || return 1
  inspection_report=$(find "$TEST_REPO/.lemurs/plans/inspection-failure/runs" -type f -name '*-T001*.md' | sed -n '1p')
  assert_contains "$inspection_report" 'Phase: `inspection`' || return 1
  assert_contains "$inspection_report" '    mock git inspection diagnostic' || return 1

  new_repo "mort-combined-commit"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan combined-commit 2 || return 1
  mkdir -p "$TEST_REPO/implementation"
  commit_once="$TEST_HOME/commit-failed"
  combined_stdout="$TEST_HOME/combined.out"
  combined_stderr="$TEST_HOME/combined.err"
  env HOME="$TEST_HOME" MOCK_IMPLEMENT_DIR="$TEST_REPO/implementation" MOCK_GIT_FAIL_PHASE=commit \
    MOCK_GIT_FAIL_ONCE_FILE="$commit_once" "$LEMURS" mort combined-commit >"$combined_stdout" 2>"$combined_stderr" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/combined-commit/plan.md" 'status: completed' || return 1
  assert_equals "$(git rev-list --count HEAD)" 2 || return 1
  assert_equals "$(git log -1 --format=%s)" 'Implement the second objective' || return 1
  git ls-files --error-unmatch implementation/T001.txt >/dev/null 2>&1 || fail "combined commit omitted retained T001 changes" || return 1
  git ls-files --error-unmatch implementation/T002.txt >/dev/null 2>&1 || fail "combined commit omitted T002 changes" || return 1
  [ -z "$(git status --porcelain)" ] || fail "later successful commit did not consume retained changes" || return 1
  assert_contains "$combined_stdout" 'Automatic commit: failed during commit; task remains done' || return 1
  assert_contains "$combined_stdout" 'Automatic commit: created' || return 1
  assert_not_contains "$combined_stdout" 'mock git commit' || return 1
  assert_contains "$combined_stderr" 'mock git commit diagnostic' || return 1
  assert_contains "$combined_stderr" 'the Git worktree is dirty before T002' || return 1
  failed_report=$(find "$TEST_REPO/.lemurs/plans/combined-commit/runs" -type f -name '*-T001*.md' | sed -n '1p')
  created_report=$(find "$TEST_REPO/.lemurs/plans/combined-commit/runs" -type f -name '*-T002*.md' | sed -n '1p')
  assert_contains "$failed_report" 'Phase: `commit`' || return 1
  assert_contains "$failed_report" '    mock git commit diagnostic' || return 1
  assert_contains "$created_report" 'Result: `created`'
}

test_latest_uses_updated_time() {
  new_repo "latest"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan older 2026-07-17T10:00:00Z
  write_active_plan newer 2026-07-17T11:00:00Z
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort --latest --no-commit >/dev/null || return 1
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
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort creation-time --no-commit >/dev/null || return 1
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

test_task_complexity_profiles_and_lifecycle() {
  new_repo "task complexity profiles"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  maurice_help=$(HOME="$TEST_HOME" "$LEMURS" maurice --help) || return 1
  init_help=$(HOME="$TEST_HOME" "$LEMURS" init --help) || return 1
  mort_help=$(HOME="$TEST_HOME" "$LEMURS" mort --help) || return 1
  julien_help=$(HOME="$TEST_HOME" "$LEMURS" julien --help) || return 1
  assert_output_contains "$maurice_help" "--task-complexity COMPLEXITY" || return 1
  assert_output_contains "$maurice_help" "--follow-up" || return 1
  assert_output_contains "$maurice_help" "--retro" || return 1
  assert_output_contains "$maurice_help" "completed plans only" || return 1
  assert_output_contains "$maurice_help" "low, normal, high" || return 1
  assert_output_contains "$maurice_help" "independent of provider models and reasoning" || return 1
  assert_output_not_contains "$init_help" "--task-complexity" || return 1
  assert_output_not_contains "$mort_help" "--task-complexity" || return 1
  assert_output_contains "$julien_help" "--task-complexity COMPLEXITY" || return 1
  assert_output_contains "$julien_help" "--new PLAN --prompt PROMPT" || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --task-complexity low --new profile-low >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/profile-low/plan.md" "task_complexity: low" || return 1
  assert_contains "$MOCK_LOG" "Effective task complexity profile: low" || return 1
  assert_contains "$MOCK_LOG" "Low upper bound: one targeted behavior or mechanism" || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new profile-normal --task-complexity normal >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/profile-normal/plan.md" "task_complexity: normal" || return 1
  assert_contains "$MOCK_LOG" "Normal upper bound: a cohesive implementation objective" || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new profile-high --task-complexity high >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/profile-high/plan.md" "task_complexity: high" || return 1
  assert_contains "$MOCK_LOG" "High upper bound: broader, tightly coupled work is allowed" || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new profile-default >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/profile-default/plan.md" "task_complexity: normal" || return 1

  sed 's/^updated: .*/updated: 2099-01-01T00:00:00Z/' "$TEST_REPO/.lemurs/plans/profile-normal/plan.md" >"$TEST_REPO/.lemurs/plans/profile-normal/plan.md.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/plans/profile-normal/plan.md.tmp" "$TEST_REPO/.lemurs/plans/profile-normal/plan.md"
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --latest --task-complexity high >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/profile-normal/plan.md" "task_complexity: high" || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice profile-low >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/profile-low/plan.md" "task_complexity: low" || return 1

  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" "$LEMURS" maurice --new invalid-profile --task-complexity extreme >/dev/null 2>&1; then
    fail "invalid task complexity created a plan"
    return 1
  fi
  [ ! -e "$TEST_REPO/.lemurs/plans/invalid-profile" ] || fail "invalid task complexity mutated plan storage" || return 1
  assert_not_contains "$MOCK_LOG" "PROVIDER=" || return 1
  cp "$TEST_REPO/.lemurs/plans/profile-default/plan.md" "$TEST_HOME/profile-default.before"
  if env HOME="$TEST_HOME" "$LEMURS" maurice profile-default --task-complexity >/dev/null 2>&1; then
    fail "missing task complexity value was accepted"
    return 1
  fi
  cmp -s "$TEST_HOME/profile-default.before" "$TEST_REPO/.lemurs/plans/profile-default/plan.md" || fail "missing task complexity value changed an existing plan" || return 1
  assert_not_contains "$MOCK_LOG" "PROVIDER=" || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice profile-low >/dev/null || return 1
  profile_plan="$TEST_REPO/.lemurs/plans/profile-low/plan.md"
  profile_revision="$TEST_REPO/.lemurs/plans/profile-low/revision.md"
  assert_contains "$profile_plan" "status: active" || return 1
  assert_contains "$profile_plan" "task_complexity: low" || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice profile-low --task-complexity normal >/dev/null || return 1
  assert_contains "$profile_plan" "task_complexity: low" || return 1
  assert_contains "$profile_revision" "task_complexity: normal" || return 1
  if env HOME="$TEST_HOME" MOCK_ACTION=save MOCK_EXIT=17 "$LEMURS" maurice --task-complexity high profile-low >/dev/null 2>&1; then
    fail "failed Maurice profile revision unexpectedly succeeded"
    return 1
  fi
  assert_contains "$profile_plan" "task_complexity: low" || return 1
  assert_contains "$profile_revision" "task_complexity: high" || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice profile-low >/dev/null || return 1
  assert_contains "$profile_revision" "task_complexity: high" || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice profile-low >/dev/null || return 1
  assert_contains "$profile_plan" "task_complexity: high" || return 1
  [ ! -e "$profile_revision" ] || fail "approved profile revision was retained" || return 1

  if env HOME="$TEST_HOME" MOCK_ACTION=mutate_task_complexity "$LEMURS" maurice profile-low --task-complexity low >/dev/null 2>&1; then
    fail "Maurice changed Lemurs-owned task complexity metadata"
    return 1
  fi
  assert_contains "$profile_plan" "task_complexity: high" || return 1
  assert_contains "$profile_revision" "task_complexity: low" || return 1
  assert_not_contains "$profile_revision" "task_complexity: extreme" || return 1

  write_active_plan invalid-active-complexity 2026-07-17T09:30:00Z
  invalid_active="$TEST_REPO/.lemurs/plans/invalid-active-complexity/plan.md"
  sed '/^status: active$/a\
task_complexity: extreme' "$invalid_active" >"$invalid_active.tmp" || return 1
  mv -f "$invalid_active.tmp" "$invalid_active"
  if env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort invalid-active-complexity --no-commit >/dev/null 2>&1; then
    fail "Mort accepted invalid task complexity metadata"
    return 1
  fi
  assert_contains "$invalid_active" "### T001 [pending]" || return 1
}

test_task_complexity_lowering_preserves_completed_tasks() {
  new_repo "task complexity lowering"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  plan_dir="$TEST_REPO/.lemurs/plans/lower-complexity"
  mkdir -p "$plan_dir/runs" "$plan_dir/history"
  cat >"$plan_dir/plan.md" <<'EOF'
---
lemurs: 2
name: lower-complexity
status: active
task_complexity: normal
created: 2026-07-17T10:00:00Z
updated: 2026-07-17T10:00:00Z
---

# Lower complexity

## Goal
Finish work while preserving completed behavior.

## Acceptance Criteria
- Completed and remaining behavior is covered.

## Scope
- Includes: narrowing unfinished work.
- Excludes: changing completed work.

## Decisions
- Preserve stable task history.

## Tasks

### T001 [done] Preserve immutable completed behavior
- Change: Keep immutable completed behavior.
- Approach:
  - Preserve the completed behavior through the existing boundary and its focused tests.
- Done when: Completed behavior remains.
- Verify: Compare the completed task section.

### T002 [pending] Finish remaining work
- Change: Implement remaining behavior.
- Approach:
  - Narrow the remaining behavior at its independently testable mechanism.
- Done when: Remaining behavior works.
- Verify: Run focused tests.
EOF
  cp "$plan_dir/plan.md" "$plan_dir/history/activation.md" || return 1
  awk '/^### T001 / { capture=1 } /^### T002 / { exit } capture { print }' "$plan_dir/plan.md" >"$TEST_HOME/completed.before"
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=lower_profile "$LEMURS" maurice lower-complexity --task-complexity low >/dev/null || return 1
  awk '/^### T001 / { capture=1 } /^### T002 / { exit } capture { print }' "$plan_dir/plan.md" >"$TEST_HOME/completed.after"
  cmp -s "$TEST_HOME/completed.before" "$TEST_HOME/completed.after" || fail "lowering changed a completed task section" || return 1
  assert_contains "$plan_dir/plan.md" "task_complexity: low" || return 1
  assert_contains "$plan_dir/plan.md" "### T002 [pending] Finish the targeted mechanism" || return 1
  assert_contains "$plan_dir/plan.md" "### T003 [pending] Verify the independent integration seam" || return 1
  assert_contains "$MOCK_LOG" "Review every unfinished task against the lower upper bound" || return 1
  assert_contains "$MOCK_LOG" "Completed task sections must remain byte-for-byte unchanged" || return 1

  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice lower-complexity --task-complexity high >/dev/null || return 1
  assert_contains "$plan_dir/revision.md" "task_complexity: high" || return 1
  assert_contains "$MOCK_LOG" "do not merge existing tasks merely because the profile is higher" || return 1
}

test_task_complexity_julien_recovery() {
  new_repo "task complexity recovery"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_PLAN_TASKS=2 "$LEMURS" maurice --new recovery-complexity --task-complexity low >/dev/null || return 1
  : >"$MOCK_LOG"
  recovery_state="$TEST_HOME/recovery-complexity-state"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$recovery_state" MOCK_OUTCOME_SEQUENCE_T001=blocked,done \
    MOCK_REVIEW=approve MOCK_FORBIDDEN_RECOVERY_MODEL=mort/private-model MOCK_FORBIDDEN_RECOVERY_EFFORT=high \
    "$LEMURS" julien recovery-complexity --mort-model mort/private-model --mort-reasoning-effort high --no-commit >/dev/null || return 1
  recovery_plan="$TEST_REPO/.lemurs/plans/recovery-complexity/plan.md"
  assert_contains "$recovery_plan" "status: completed" || return 1
  assert_contains "$recovery_plan" "task_complexity: low" || return 1
  assert_contains "$MOCK_LOG" "Effective task complexity profile: low" || return 1
  assert_contains "$MOCK_LOG" "Reject any recovery that exceeds or silently raises" || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new corrupted-recovery --task-complexity normal >/dev/null || return 1
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_RECOVERY_ACTION=mutate_task_complexity MOCK_REVIEW=approve \
    "$LEMURS" julien corrupted-recovery --no-commit >/dev/null 2>&1; then
    fail "Julien accepted changed task complexity metadata"
    return 1
  fi
  corrupted_dir="$TEST_REPO/.lemurs/plans/corrupted-recovery"
  assert_contains "$corrupted_dir/plan.md" "task_complexity: normal" || return 1
  assert_contains "$corrupted_dir/revision.md" "task_complexity: normal" || return 1
  assert_not_contains "$corrupted_dir/revision.md" "task_complexity: extreme" || return 1
  assert_not_contains "$MOCK_LOG" "--- Julien independent review ---" || return 1

}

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
  list_output=$(HOME="$TEST_HOME" "$LEMURS" list-plans) || return 1
  assert_equals "$list_output" "$expected_output" || return 1

  active_output=$(HOME="$TEST_HOME" "$LEMURS" list-plans --status active) || return 1
  assert_equals "$active_output" 'newest-active [active]' || return 1
  combined_output=$(HOME="$TEST_HOME" "$LEMURS" list-plans --status draft --status completed) || return 1
  assert_equals "$combined_output" 'tied-alpha [draft]
tied-bravo [completed]' || return 1

  mkdir "$TEST_REPO/.lemurs/.lock" || return 1
  HOME="$TEST_HOME" "$LEMURS" list-plans >/dev/null || return 1
  rmdir "$TEST_REPO/.lemurs/.lock"

  for invalid_arguments in '--status' '--status paused' 'positional' '--unknown'; do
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
  assert_output_contains "$help_output" "lemurs list-plans [--status STATUS]..." || return 1
  assert_output_contains "$help_output" "draft, active, completed"
}

test_blocker_and_maurice_recovery() {
  new_repo "blocker"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan blocked-work 2 || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_DETAILS='missing product decision' "$LEMURS" mort blocked-work --no-commit >/dev/null 2>&1 || true
  plan_file="$TEST_REPO/.lemurs/plans/blocked-work/plan.md"
  assert_contains "$plan_file" "### T001 [blocked]" || return 1
  assert_contains "$plan_file" "### T002 [pending]" || return 1
  task_sessions=$(grep -c '^ARGS=exec ' "$MOCK_LOG")
  assert_equals "$task_sessions" 1 || return 1
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" "$LEMURS" mort blocked-work --no-commit >/dev/null 2>&1; then
    fail "blocked Mort invocation succeeded"
    return 1
  fi
  assert_not_contains "$MOCK_LOG" "PROVIDER=" || return 1
  blocked_reports=$(find "$TEST_REPO/.lemurs/plans/blocked-work/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$blocked_reports" 2 || return 1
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
  activate_plan later-blocker 3 || return 1
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" MOCK_OUTCOME_T002=blocked "$LEMURS" mort later-blocker --no-commit >/dev/null 2>&1; then
    fail "Mort succeeded after a later task blocked"
    return 1
  fi
  blocker_file="$TEST_REPO/.lemurs/plans/later-blocker/plan.md"
  assert_contains "$blocker_file" "### T001 [done]" || return 1
  assert_contains "$blocker_file" "### T002 [blocked]" || return 1
  assert_contains "$blocker_file" "### T003 [pending]" || return 1
  blocker_sessions=$(grep -c '^ARGS=exec ' "$MOCK_LOG")
  assert_equals "$blocker_sessions" 2 || return 1

  activate_plan later-retry 3 || return 1
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" MOCK_OUTCOME_T002=retry "$LEMURS" mort later-retry --max-retries 0 --no-commit >/dev/null 2>&1; then
    fail "Mort succeeded after a later task requested retry"
    return 1
  fi
  retry_file="$TEST_REPO/.lemurs/plans/later-retry/plan.md"
  assert_contains "$retry_file" "### T001 [done]" || return 1
  assert_contains "$retry_file" "### T002 [pending]" || return 1
  assert_contains "$retry_file" "### T003 [pending]" || return 1
  retry_sessions=$(grep -c '^ARGS=exec ' "$MOCK_LOG")
  assert_equals "$retry_sessions" 2 || return 1
  retry_reports=$(find "$TEST_REPO/.lemurs/plans/later-retry/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$retry_reports" 2
}

test_mort_autonomous_retries_and_limits() {
  new_repo "mort-autonomous-retries"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  activate_plan retry-flow 2 || return 1
  retry_state="$TEST_REPO/retry-flow-state"
  : >"$MOCK_LOG"
  retry_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$retry_state" \
    MOCK_OUTCOME_SEQUENCE_T001=retry,done MOCK_OUTCOME_T002=done \
    "$LEMURS" mort retry-flow --max-retries 1 --no-commit) || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-flow/plan.md" 'status: completed' || return 1
  assert_output_contains "$retry_output" "Mort attempt 1/2 for task 1/2: T001" || return 1
  assert_output_contains "$retry_output" "Next: retry Mort for T001 (2/2)" || return 1
  assert_output_contains "$retry_output" "Mort attempt 2/2 for task 1/2: T001" || return 1
  assert_output_contains "$retry_output" "Mort attempt 1/2 for task 2/2: T002" || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 3 || return 1
  assert_equals "$(find "$TEST_REPO/.lemurs/plans/retry-flow/runs" -type f -name '*.md' | wc -l | tr -d ' ')" 3 || return 1

  activate_plan retry-one-task 2 || return 1
  one_task_state="$TEST_REPO/retry-one-task-state"
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$one_task_state" MOCK_OUTCOME_SEQUENCE_T001=retry,done \
    "$LEMURS" mort retry-one-task --one-task --no-commit >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-one-task/plan.md" '### T001 [done]' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-one-task/plan.md" '### T002 [pending]' || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 2 || return 1

  activate_plan retry-default-limit || return 1
  : >"$MOCK_LOG"
  if default_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=retry \
    "$LEMURS" mort retry-default-limit --no-commit 2>&1); then
    fail "Mort succeeded after exhausting its default retry limit"
    return 1
  fi
  assert_output_contains "$default_output" "Mort attempt 4/4 for task 1/1: T001" || return 1
  assert_output_contains "$default_output" "Mort retry limit exhausted for T001 at attempt 4/4." || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-default-limit/plan.md" '### T001 [pending]' || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 4 || return 1
  assert_equals "$(find "$TEST_REPO/.lemurs/plans/retry-default-limit/runs" -type f -name '*.md' | wc -l | tr -d ' ')" 4 || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "exhausted Mort retained the repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/retry-default-limit" ] || fail "exhausted Mort retained its plan lock" || return 1

  activate_plan retry-zero || return 1
  : >"$MOCK_LOG"
  if zero_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=retry \
    "$LEMURS" mort retry-zero --max-retries 0 --no-commit 2>&1); then
    fail "Mort exceeded a zero retry limit"
    return 1
  fi
  assert_output_contains "$zero_output" "Mort attempt 1/1 for task 1/1: T001" || return 1
  assert_output_contains "$zero_output" "Mort retry limit exhausted for T001 at attempt 1/1." || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 1 || return 1

  activate_plan retry-malformed || return 1
  malformed_state="$TEST_REPO/retry-malformed-state"
  : >"$MOCK_LOG"
  malformed_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$malformed_state" \
    MOCK_MALFORMED_SEQUENCE_T001=1,0 "$LEMURS" mort retry-malformed \
    --max-retries 1 --no-commit) || return 1
  assert_output_contains "$malformed_output" "Next: retry Mort for T001 (2/2)" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-malformed/plan.md" 'status: completed' || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 2 || return 1

  activate_plan retry-provider-failure || return 1
  provider_state="$TEST_REPO/retry-provider-state"
  : >"$MOCK_LOG"
  provider_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$provider_state" \
    MOCK_EXIT_SEQUENCE_T001=17,0 "$LEMURS" mort retry-provider-failure \
    --max-retries 1 --no-commit) || return 1
  grep -Fq -- 'The coding agent exited with status 17.' "$TEST_REPO/.lemurs/plans/retry-provider-failure/runs/"*.md || fail "provider failure report omitted its status" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-provider-failure/plan.md" 'status: completed' || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 2 || return 1

  activate_plan retry-interrupted || return 1
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" MOCK_EXIT=130 \
    "$LEMURS" mort retry-interrupted --no-commit >/dev/null 2>&1; then
    fail "interrupted Mort succeeded"
    return 1
  fi
  assert_contains "$TEST_REPO/.lemurs/plans/retry-interrupted/plan.md" '### T001 [pending]' || return 1
  assert_equals "$(grep -c '^ARGS=exec ' "$MOCK_LOG")" 1 || return 1

  if HOME="$TEST_HOME" "$LEMURS" mort retry-interrupted --max-retries -1 --no-commit >/dev/null 2>&1; then
    fail "Mort accepted a negative retry limit"
    return 1
  fi
}

test_retry_malformed_and_interruption() {
  new_repo "retry"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan retryable 2026-07-17T10:00:00Z
  if env HOME="$TEST_HOME" MOCK_MALFORMED=1 "$LEMURS" mort retryable --max-retries 0 --no-commit >/dev/null 2>&1; then
    fail "malformed agent result succeeded"
    return 1
  fi
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "failed Mort retained the repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/retryable" ] || fail "failed Mort retained its plan lock" || return 1
  plan_file="$TEST_REPO/.lemurs/plans/retryable/plan.md"
  assert_contains "$plan_file" "### T001 [pending]" || return 1
  first_report=$(find "$TEST_REPO/.lemurs/plans/retryable/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$first_report" "## Retry Details" || return 1
  if env HOME="$TEST_HOME" MOCK_EXIT=130 "$LEMURS" mort retryable --model unavailable/model --no-commit >/dev/null 2>&1; then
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
  activate_plan hands-on 2 || return 1
  : >"$MOCK_LOG"
  confirmation_baseline=$(mock_provider_done_count)
  if ! interactive_output=$(send_interactive_confirmations 2 "$confirmation_baseline" |
    env HOME="$TEST_HOME" MOCK_REJECT_PIPE_STDOUT=1 "$LEMURS" mort hands-on --interactive --no-commit 2>&1); then
    fail "interactive Mort failed: $interactive_output"
    return 1
  fi
  assert_contains "$TEST_REPO/.lemurs/plans/hands-on/plan.md" "status: completed" || return 1
  assert_equals "$(printf '%s\n' "$interactive_output" | grep -Fc 'Confirm task outcome (done/blocked/pending) [done]:')" 2 || return 1
  assert_contains "$MOCK_LOG" "VISIBLE=Work only on hands-on T001" || return 1
  assert_contains "$MOCK_LOG" "VISIBLE=Work only on hands-on T002" || return 1
  report_count=$(find "$TEST_REPO/.lemurs/plans/hands-on/runs" -type f -name '*.md' | wc -l | tr -d ' ')
  assert_equals "$report_count" 2 || return 1
  grep -Fq -- 'Mode: `interactive`' "$TEST_REPO/.lemurs/plans/hands-on/runs/"*.md
  grep -Fq -- 'Input tokens: `unavailable`' "$TEST_REPO/.lemurs/plans/hands-on/runs/"*.md || fail "interactive telemetry did not remain unavailable" || return 1

  activate_plan interactive-blocked || return 1
  confirmation_baseline=$(mock_provider_done_count)
  if blocked_output=$(send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" MOCK_OUTCOME=blocked "$LEMURS" mort interactive-blocked --interactive --no-commit 2>&1); then
    fail "interactive Mort ignored the reported blocked default"
    return 1
  fi
  assert_output_contains "$blocked_output" 'Confirm task outcome (done/blocked/pending) [blocked]:' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/interactive-blocked/plan.md" "### T001 [blocked]" || return 1

  activate_plan interactive-retry || return 1
  confirmation_baseline=$(mock_provider_done_count)
  if retry_output=$(send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" MOCK_OUTCOME=retry "$LEMURS" mort interactive-retry --interactive --no-commit 2>&1); then
    fail "interactive Mort ignored the reported retry default"
    return 1
  fi
  assert_output_contains "$retry_output" 'Confirm task outcome (done/blocked/pending) [pending]:' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/interactive-retry/plan.md" "### T001 [pending]" || return 1

  activate_plan interactive-corrected || return 1
  confirmation_baseline=$(mock_provider_done_count)
  corrected_output=$(send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" MOCK_OUTCOME=retry MOCK_REPLACEMENT_OUTCOME=done \
    "$LEMURS" mort interactive-corrected --interactive --no-commit 2>&1) || return 1
  assert_output_contains "$corrected_output" 'Confirm task outcome (done/blocked/pending) [done]:' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/interactive-corrected/plan.md" "### T001 [done]" || return 1
  corrected_report=$(find "$TEST_REPO/.lemurs/plans/interactive-corrected/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$corrected_report" "corrected selected task" || return 1

  activate_plan interactive-override || return 1
  confirmation_baseline=$(mock_provider_done_count)
  override_output=$(send_interactive_confirmations 1 "$confirmation_baseline" done |
    env HOME="$TEST_HOME" MOCK_OUTCOME=blocked "$LEMURS" mort interactive-override --interactive --no-commit 2>&1) || return 1
  assert_output_contains "$override_output" 'Confirm task outcome (done/blocked/pending) [blocked]:' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/interactive-override/plan.md" "### T001 [done]" || return 1

  activate_plan interactive-four-field || return 1
  if malformed_output=$(env HOME="$TEST_HOME" MOCK_OMIT_LEARNINGS=1 \
    "$LEMURS" mort interactive-four-field --interactive --no-commit </dev/null 2>&1); then
    fail "interactive Mort accepted a four-field result"
    return 1
  fi
  assert_output_not_contains "$malformed_output" "Confirm task outcome" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/interactive-four-field/plan.md" "status: active" || return 1
  four_field_report=$(find "$TEST_REPO/.lemurs/plans/interactive-four-field/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$four_field_report" "## Retry Details" || return 1
  assert_contains "$four_field_report" "malformed or missing outcome data" || return 1

  activate_plan interactive-invalid-outcome || return 1
  if invalid_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=invalid \
    "$LEMURS" mort interactive-invalid-outcome --interactive --no-commit </dev/null 2>&1); then
    fail "interactive Mort accepted an invalid outcome"
    return 1
  fi
  assert_output_not_contains "$invalid_output" "Confirm task outcome" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/interactive-invalid-outcome/plan.md" "### T001 [pending]" || return 1

  if env HOME="$TEST_HOME" "$LEMURS" mort hands-on --interactive --verbose --no-commit </dev/null >/dev/null 2>&1; then
    fail "interactive Mort accepted --verbose"
    return 1
  fi

  : >"$MOCK_LOG"
  if retry_limit_output=$(env HOME="$TEST_HOME" "$LEMURS" mort hands-on --interactive \
    --max-retries 0 --no-commit </dev/null 2>&1); then
    fail "interactive Mort accepted --max-retries"
    return 1
  fi
  assert_output_contains "$retry_limit_output" "--max-retries is only supported for autonomous Mort execution" || return 1
  assert_not_contains "$MOCK_LOG" "PROVIDER=" || return 1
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
  assert_output_contains "$julien_commit_output" "unknown Julien option: --commit" || return 1

  if follow_invalid_output=$(HOME="$TEST_HOME" "$LEMURS" follow selected-plan 2>&1); then
    fail "lemurs follow accepted a plan argument"
    return 1
  fi
  assert_output_contains "$follow_invalid_output" "lemurs follow does not accept a plan or execution arguments" || return 1
}

test_mort_follow_streams_continuously() {
  new_repo "continuous-follow"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  write_active_plan interactive-follow 2026-07-17T09:00:00Z
  activate_plan follow-first 2 || return 1
  write_active_plan follow-second 2026-07-17T11:00:00Z

  follow_output="$TEST_REPO/follower.out"
  follow_status="$TEST_REPO/follower.err"
  tail_log="$TEST_REPO/tail.log"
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

  interactive_release="$TEST_REPO/release-interactive"
  first_release="$TEST_REPO/release-first"
  second_release="$TEST_REPO/release-second"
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

  interactive_ready="$TEST_REPO/ready-interactive"
  confirmation_baseline=$(mock_provider_done_count)
  send_interactive_confirmations 1 "$confirmation_baseline" |
    env HOME="$TEST_HOME" MOCK_PROGRESS=interactive-only-progress \
    MOCK_READY_FILE="$interactive_ready" MOCK_RELEASE_FILE="$interactive_release" \
    "$LEMURS" mort interactive-follow --interactive --no-commit >"$TEST_REPO/interactive.out" 2>"$TEST_REPO/interactive.err" &
  active_mort_pid=$!
  wait_for_file "$interactive_ready" || return 1
  sleep 0.2
  assert_not_contains "$follow_output" interactive-only-progress || return 1
  : >"$interactive_release"
  wait "$active_mort_pid" || return 1
  active_mort_pid=""

  first_ready="$TEST_REPO/ready-first"
  env HOME="$TEST_HOME" MOCK_PROGRESS=first-live-progress MOCK_FINISH_PROGRESS=first-final-progress \
    MOCK_READY_FILE="$first_ready" MOCK_RELEASE_FILE="$first_release" \
    "$LEMURS" mort follow-first --autonomous --no-commit >"$TEST_REPO/first.out" 2>"$TEST_REPO/first.err" &
  active_mort_pid=$!
  wait_for_file "$first_ready" || return 1
  wait_for_contains "$follow_output" first-live-progress || return 1
  kill -0 "$active_mort_pid" 2>/dev/null || fail "Mort exited before live progress was observed" || return 1
  : >"$first_release"
  wait "$active_mort_pid" || return 1
  active_mort_pid=""
  wait_for_contains "$follow_output" first-final-progress || return 1
  first_live_count=$(grep -Fc -- first-live-progress "$follow_output")
  first_final_count=$(grep -Fc -- first-final-progress "$follow_output")
  assert_equals "$first_live_count" 2 || return 1
  assert_equals "$first_final_count" 2 || return 1

  HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null || return 1
  second_ready="$TEST_REPO/ready-second"
  env HOME="$TEST_HOME" MOCK_PROGRESS=second-live-progress MOCK_FINISH_PROGRESS=second-final-progress \
    MOCK_READY_FILE="$second_ready" MOCK_RELEASE_FILE="$second_release" \
    "$LEMURS" mort follow-second --autonomous --no-commit >"$TEST_REPO/second.out" 2>"$TEST_REPO/second.err" &
  active_mort_pid=$!
  wait_for_file "$second_ready" || return 1
  wait_for_contains "$follow_output" second-live-progress || return 1
  : >"$second_release"
  wait "$active_mort_pid" || return 1
  active_mort_pid=""
  wait_for_contains "$follow_output" second-final-progress || return 1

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

test_follow_concise_suppresses_transcript() {
  new_repo "concise-follow"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan concise-follow || return 1
  follow_output="$TEST_REPO/concise-follower.out"
  follow_status="$TEST_REPO/concise-follower.err"
  ready_file="$TEST_REPO/concise-ready"
  release_file="$TEST_REPO/concise-release"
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
  env HOME="$TEST_HOME" MOCK_PROGRESS=concise-hidden-progress MOCK_READY_FILE="$ready_file" MOCK_RELEASE_FILE="$release_file" \
    "$LEMURS" mort concise-follow --autonomous --no-commit >"$TEST_REPO/mort.out" 2>"$TEST_REPO/mort.err" &
  mort_pid=$!
  wait_for_file "$ready_file" || return 1
  sleep 0.2
  assert_not_contains "$follow_output" concise-hidden-progress || return 1
  : >"$release_file"
  wait "$mort_pid" || return 1
  mort_pid=""
  wait_for_contains "$follow_output" "Mort outcome: done" || return 1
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

test_mort_follow_spans_julien_recovery() {
  new_repo "follow julien recovery"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan followed-julien || return 1
  follow_output="$TEST_REPO/julien-follower.out"
  follow_status="$TEST_REPO/julien-follower.err"
  ready_file="$TEST_REPO/julien-ready"
  release_file="$TEST_REPO/julien-release"
  recovery_state="$TEST_REPO/julien-follow-state"
  : >"$follow_output"
  : >"$follow_status"
  follow_pid=""
  julien_pid=""
  follow_julien_cleanup() {
    : >"$release_file"
    if [ -n "$follow_pid" ]; then
      kill -TERM "$follow_pid" 2>/dev/null || true
      wait "$follow_pid" 2>/dev/null || true
    fi
    if [ -n "$julien_pid" ]; then
      wait "$julien_pid" 2>/dev/null || true
    fi
  }
  trap follow_julien_cleanup EXIT

  (
    trap - INT
    exec env HOME="$TEST_HOME" "$LEMURS" follow --verbose >"$follow_output" 2>"$follow_status"
  ) &
  follow_pid=$!
  wait_for_contains "$follow_status" "waiting for autonomous runs" || return 1
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$recovery_state" MOCK_OUTCOME_SEQUENCE_T001=blocked,done \
    MOCK_PROGRESS=julien-mort-progress MOCK_READY_FILE="$ready_file" MOCK_RELEASE_FILE="$release_file" \
    MOCK_REVIEW=approve "$LEMURS" julien followed-julien --no-commit >"$TEST_REPO/julien.out" 2>"$TEST_REPO/julien.err" &
  julien_pid=$!
  wait_for_file "$ready_file" || return 1
  wait_for_contains "$follow_output" julien-mort-progress || return 1
  : >"$release_file"
  wait "$julien_pid" || return 1
  julien_pid=""
  wait_for_contains "$follow_output" "Mort outcome: done" || return 1
  wait_for_contains "$follow_status" "autonomous run finished" || return 1
  assert_contains "$follow_output" "Mort outcome: blocked" || return 1
  assert_not_contains "$follow_output" "LEMURS_REVIEW:" || return 1
  kill -TERM "$follow_pid" || return 1
  wait "$follow_pid"
  follow_exit=$?
  follow_pid=""
  assert_equals "$follow_exit" 130
}

test_julien_first_follow_replays_nested_mort() {
  new_repo "julien-first-follow"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan julien-first-follow || return 1

  ready_file="$TEST_REPO/julien-first-ready"
  release_file="$TEST_REPO/julien-first-release"
  concise_output="$TEST_REPO/concise-follower.out"
  concise_status="$TEST_REPO/concise-follower.err"
  verbose_output="$TEST_REPO/verbose-follower.out"
  verbose_status="$TEST_REPO/verbose-follower.err"
  julien_output="$TEST_REPO/julien.out"
  julien_status="$TEST_REPO/julien.err"
  follow_tmp="$TEST_REPO/follow-tmp"
  mkdir -p "$follow_tmp"
  : >"$concise_output"
  : >"$concise_status"
  : >"$verbose_output"
  : >"$verbose_status"
  julien_pid=""
  concise_pid=""
  verbose_pid=""
  julien_first_cleanup() {
    : >"$release_file"
    if [ -n "$concise_pid" ]; then
      kill -TERM "$concise_pid" 2>/dev/null || true
      wait "$concise_pid" 2>/dev/null || true
    fi
    if [ -n "$verbose_pid" ]; then
      kill -TERM "$verbose_pid" 2>/dev/null || true
      wait "$verbose_pid" 2>/dev/null || true
    fi
    if [ -n "$julien_pid" ]; then
      wait "$julien_pid" 2>/dev/null || true
    fi
  }
  trap julien_first_cleanup EXIT

  env HOME="$TEST_HOME" TMPDIR="$follow_tmp" MOCK_CODEX_NESTED=1 MOCK_READY_FILE="$ready_file" \
    MOCK_RELEASE_FILE="$release_file" MOCK_WAIT_TASK=T001 \
    "$LEMURS" julien --latest --no-commit >"$julien_output" 2>"$julien_status" &
  julien_pid=$!
  wait_for_file "$ready_file" || return 1
  kill -0 "$julien_pid" 2>/dev/null || fail "Julien exited before followers attached" || return 1

  (
    trap - INT
    exec env HOME="$TEST_HOME" TMPDIR="$follow_tmp" "$LEMURS" follow >"$concise_output" 2>"$concise_status"
  ) &
  concise_pid=$!
  (
    trap - INT
    exec env HOME="$TEST_HOME" TMPDIR="$follow_tmp" "$LEMURS" follow --verbose >"$verbose_output" 2>"$verbose_status"
  ) &
  verbose_pid=$!

  wait_for_contains "$concise_status" "following autonomous run" || return 1
  wait_for_contains "$verbose_status" "following autonomous run" || return 1
  wait_for_contains "$concise_output" "Plan: julien-first-follow" || return 1
  wait_for_contains "$concise_output" "Mort session started:" || return 1
  wait_for_contains "$verbose_output" "Mort nested narration with café and λ" || return 1
  wait_for_contains "$verbose_output" "bash -n bin/lemurs" || return 1
  assert_not_contains "$concise_output" "Mort nested narration with café and λ" || return 1
  assert_not_contains "$concise_output" "bash -n bin/lemurs" || return 1

  : >"$release_file"
  wait "$julien_pid" || return 1
  julien_pid=""
  wait_for_contains "$concise_output" "Mort outcome: done" || return 1
  wait_for_contains "$verbose_output" "Mort outcome: done" || return 1
  wait_for_contains "$concise_status" "autonomous run finished" || return 1
  wait_for_contains "$verbose_status" "autonomous run finished" || return 1

  for followed_output in "$concise_output" "$verbose_output"; do
    assert_equals "$(grep -Fc -- "Plan: julien-first-follow" "$followed_output")" 1 || return 1
    assert_equals "$(grep -Fc -- "Mort attempt 1/4 for task 1/1" "$followed_output")" 1 || return 1
    assert_equals "$(grep -Fc -- "Mort session started:" "$followed_output")" 1 || return 1
    assert_equals "$(grep -Fc -- "Mort outcome: done" "$followed_output")" 1 || return 1
    assert_not_contains "$followed_output" 'LEMURS_OUTCOME:' || return 1
    assert_not_contains "$followed_output" 'hidden reasoning' || return 1
    assert_not_contains "$followed_output" '{"type":' || return 1
  done
  assert_equals "$(grep -Fc -- "Mort nested narration with café and λ" "$verbose_output")" 1 || return 1
  assert_equals "$(grep -Fc -- "bash -n bin/lemurs" "$verbose_output")" 2 || return 1
  assert_equals "$(grep -Fc -- "update lib/jsonl-decode.awk" "$verbose_output")" 2 || return 1
  assert_not_contains "$concise_output" "update lib/jsonl-decode.awk" || return 1

  kill -TERM "$concise_pid" || return 1
  wait "$concise_pid"
  concise_exit=$?
  concise_pid=""
  kill -TERM "$verbose_pid" || return 1
  wait "$verbose_pid"
  verbose_exit=$?
  verbose_pid=""
  assert_equals "$concise_exit" 130 || return 1
  assert_equals "$verbose_exit" 130 || return 1
  trap - EXIT

  assert_contains "$TEST_REPO/.lemurs/plans/julien-first-follow/plan.md" "status: completed" || return 1
  remaining_streams=$(find "$TEST_REPO/.lemurs" -maxdepth 1 -type f -name '.run-events.autonomous.*' | wc -l | tr -d ' ')
  assert_equals "$remaining_streams" 0 || return 1
  remaining_follow_dirs=$(find "$follow_tmp" -maxdepth 1 -type d -name 'lemurs-follow.*' | wc -l | tr -d ' ')
  assert_equals "$remaining_follow_dirs" 0
}

test_revision_preserves_completed_tasks() {
  new_repo "immutable-revision"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  mkdir -p "$TEST_REPO/.lemurs/plans/safe-revision/runs" \
    "$TEST_REPO/.lemurs/plans/safe-revision/history"
  cat >"$TEST_REPO/.lemurs/plans/safe-revision/plan.md" <<'EOF'
---
lemurs: 2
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

## Tasks

### T001 [done] Preserve immutable completed behavior
- Change: Keep immutable completed behavior.
- Done when: Completed behavior remains.
- Verify: Compare the completed task section.
- Approach:
  - Retain the accepted implementation and its verification evidence.

### T002 [pending] Finish remaining work
- Change: Implement remaining behavior.
- Done when: Remaining behavior works.
- Verify: Run focused tests.
- Approach:
  - Complete only the remaining scoped behavior.
EOF
  cp "$TEST_REPO/.lemurs/plans/safe-revision/plan.md" \
    "$TEST_REPO/.lemurs/plans/safe-revision/history/activation.md" || return 1
  if printf 'y\n' | env HOME="$TEST_HOME" MOCK_ACTION=mutate_done "$LEMURS" maurice safe-revision >/dev/null 2>&1; then
    fail "unsafe completed-task revision was approved"
    return 1
  fi
  assert_contains "$TEST_REPO/.lemurs/plans/safe-revision/plan.md" "immutable completed behavior" || return 1
  assert_not_contains "$TEST_REPO/.lemurs/plans/safe-revision/plan.md" "changed completed behavior" || return 1
  assert_file "$TEST_REPO/.lemurs/plans/safe-revision/revision.md"
}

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
  assert_output_not_contains "$revision_output" "Approve" || return 1

  approved_output=$(env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice retained-draft) || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retained-draft/plan.md" "status: active" || return 1
  assert_output_not_contains "$approved_output" "[y/N]"
}

test_julien_direct_completion_retries_and_limits() {
  new_repo "julien direct and retry"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  activate_plan julien-direct 2 || return 1
  : >"$MOCK_LOG"
  direct_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" julien julien-direct --no-commit) || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/julien-direct/plan.md" "status: completed" || return 1
  direct_sessions=$(grep -c '^ARGS=exec ' "$MOCK_LOG")
  assert_equals "$direct_sessions" 2 || return 1
  assert_output_contains "$direct_output" "Plan: julien-direct" || return 1
  assert_output_contains "$direct_output" "Mort attempt 1/4 for task 1/2: T001" || return 1
  assert_output_contains "$direct_output" "Mort attempt 1/4 for task 2/2: T002" || return 1
  assert_output_contains "$direct_output" "Run summary: completed in" || return 1
  assert_output_contains "$direct_output" "sessions: 2; input tokens: 2 468; cached input tokens: 400; output tokens: 112" || return 1
  assert_output_contains "$direct_output" "Plan completed: julien-direct" || return 1

  activate_plan julien-retry || return 1
  retry_state="$TEST_REPO/retry-state"
  : >"$MOCK_LOG"
  retry_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$retry_state" MOCK_OUTCOME_SEQUENCE_T001=retry,retry,done \
    "$LEMURS" julien julien-retry --max-retries 2 --no-commit) || return 1
  retry_sessions=$(grep -c '^ARGS=exec ' "$MOCK_LOG")
  assert_equals "$retry_sessions" 3 || return 1
  assert_output_contains "$retry_output" "Mort attempt 1/3 for task 1/1: T001" || return 1
  assert_output_contains "$retry_output" "Next: retry Mort for T001 (2/3)" || return 1
  assert_output_contains "$retry_output" "Mort attempt 3/3 for task 1/1: T001" || return 1
  assert_output_contains "$retry_output" "Run summary: completed in" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/julien-retry/plan.md" "status: completed" || return 1

  activate_plan retry-limit || return 1
  : >"$MOCK_LOG"
  limit_output="$TEST_REPO/retry-limit.out"
  if env HOME="$TEST_HOME" MOCK_OUTCOME=retry "$LEMURS" julien retry-limit --max-retries 0 --no-commit >"$limit_output" 2>&1; then
    fail "Julien succeeded after exhausting its retry limit"
    return 1
  fi
  assert_contains "$limit_output" "Mort attempt 1/1 for task 1/1: T001" || return 1
  assert_contains "$limit_output" "Julien escalation: Mort retry limit exhausted." || return 1
  assert_contains "$limit_output" "Run summary: escalated in" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/retry-limit/plan.md" "### T001 [pending]" || return 1
  limit_report=$(find "$TEST_REPO/.lemurs/plans/retry-limit/reviews" -type f -name '*.md' | sed -n '1p')
  assert_file "$limit_report" || return 1
  assert_contains "$limit_report" "Mort retry limit exhausted" || return 1
  assert_contains "$limit_report" "User decision required" || return 1

  activate_plan julien-verbose || return 1
  verbose_output=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_PROGRESS=julien-visible-progress "$LEMURS" julien julien-verbose --verbose --no-commit) || return 1
  assert_output_contains "$verbose_output" "julien-visible-progress" || return 1
  assert_output_contains "$verbose_output" "Mort session finished: status success" || return 1
  assert_output_not_contains "$verbose_output" '"type"' || return 1

  if HOME="$TEST_HOME" "$LEMURS" julien retry-limit --max-retries -1 >/dev/null 2>&1; then
    fail "Julien accepted a negative limit"
    return 1
  fi
}

test_julien_commit_workflows() {
  new_repo "julien-commit"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan julien-commit 2 || return 1
  mkdir -p "$TEST_REPO/implementation"

  direct_output=$(env HOME="$TEST_HOME" MOCK_IMPLEMENT_DIR="$TEST_REPO/implementation" "$LEMURS" julien julien-commit) || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/julien-commit/plan.md" 'status: completed' || return 1
  assert_equals "$(git rev-list --count HEAD)" 3 || return 1
  assert_equals "$(git log -1 --format=%s)" 'Implement the second objective' || return 1
  assert_output_contains "$direct_output" 'Automatic commit: created' || return 1
  assert_equals "$(printf '%s\n' "$direct_output" | grep -Fc -- 'Automatic commit: created')" 2 || return 1
  for julien_task in T001 T002; do
    julien_report=$(find "$TEST_REPO/.lemurs/plans/julien-commit/runs" -type f -name "*-$julien_task*.md" | sed -n '1p')
    assert_contains "$julien_report" 'Result: `created`' || return 1
    assert_contains "$julien_report" 'Title: `Implement the' || return 1
  done

  activate_plan julien-empty || return 1
  empty_before=$(git rev-list --count HEAD)
  empty_output=$(env HOME="$TEST_HOME" "$LEMURS" julien julien-empty) || return 1
  assert_equals "$(git rev-list --count HEAD)" "$empty_before" || return 1
  assert_output_contains "$empty_output" 'Automatic commit: not attempted; no changes' || return 1
  empty_report=$(find "$TEST_REPO/.lemurs/plans/julien-empty/runs" -type f -name '*-T001*.md' | sed -n '1p')
  assert_contains "$empty_report" 'Result: `not attempted`' || return 1
  assert_contains "$empty_report" 'Reason: `no changes`' || return 1
  assert_not_contains "$empty_report" '- Hash:' || return 1
  assert_not_contains "$empty_report" '- Title:' || return 1

  activate_plan julien-retry-commit || return 1
  retry_state="$TEST_HOME/julien-retry-state"
  retry_file="$TEST_REPO/retry-implementation.txt"
  retry_before=$(git rev-list --count HEAD)
  retry_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$retry_state" MOCK_OUTCOME_SEQUENCE_T001=retry,done \
    MOCK_IMPLEMENT_FILE="$retry_file" "$LEMURS" julien julien-retry-commit --max-retries 1) || return 1
  assert_equals "$(git rev-list --count HEAD)" "$((retry_before + 1))" || return 1
  assert_equals "$(printf '%s\n' "$retry_output" | grep -Fc -- 'Automatic commit: created')" 1 || return 1
  retry_reports="$TEST_REPO/.lemurs/plans/julien-retry-commit/runs"
  grep -Fl -- 'Reason: `retry`' "$retry_reports"/*.md >/dev/null || fail "Julien retry report did not record a non-attempt" || return 1
  grep -Fl -- 'Result: `created`' "$retry_reports"/*.md >/dev/null || fail "eventual Julien success did not record its commit" || return 1

  activate_plan julien-recovered-commit || return 1
  recovery_state="$TEST_HOME/julien-recovery-state"
  recovery_file="$TEST_REPO/recovery-implementation.txt"
  recovery_before=$(git rev-list --count HEAD)
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$recovery_state" MOCK_OUTCOME_SEQUENCE_T001=blocked,done \
    MOCK_IMPLEMENT_FILE="$recovery_file" MOCK_REVIEW=approve "$LEMURS" julien julien-recovered-commit >/dev/null || return 1
  assert_equals "$(git rev-list --count HEAD)" "$((recovery_before + 1))" || return 1
  recovery_reports="$TEST_REPO/.lemurs/plans/julien-recovered-commit/runs"
  grep -Fl -- 'Reason: `blocked`' "$recovery_reports"/*.md >/dev/null || fail "Julien blocker report did not record a non-attempt" || return 1
  grep -Fl -- 'Result: `created`' "$recovery_reports"/*.md >/dev/null || fail "recovered Julien task did not commit once" || return 1

  new_repo "julien-dirty-commit"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan julien-dirty-commit || return 1
  printf '%s\n' unrelated >"$TEST_REPO/unrelated.txt"
  : >"$MOCK_LOG"
  if dirty_julien_output=$(HOME="$TEST_HOME" "$LEMURS" julien julien-dirty-commit 2>&1); then
    fail "Julien default commits accepted a dirty worktree"
    return 1
  fi
  assert_output_contains "$dirty_julien_output" "commit or stash changes, or use --no-commit" || return 1
  assert_not_contains "$MOCK_LOG" 'PROVIDER=' || return 1

  dirty_julien_count=$(git rev-list --count HEAD) || return 1
  dirty_julien_opt_out=$(env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" julien julien-dirty-commit --no-commit 2>&1) || return 1
  assert_output_contains "$dirty_julien_opt_out" "the Git worktree is dirty; Mort will preserve existing changes" || return 1
  assert_contains "$MOCK_LOG" 'PROVIDER=' || return 1
  assert_equals "$(git rev-list --count HEAD)" "$dirty_julien_count" || return 1
  dirty_julien_report=$(find "$TEST_REPO/.lemurs/plans/julien-dirty-commit/runs" -type f -name '*-T001*.md' | sed -n '1p')
  assert_not_contains "$dirty_julien_report" '## Automatic Commit' || return 1

  new_repo "julien-escalated-commit"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan julien-escalated-commit || return 1
  escalation_before=$(git rev-list --count HEAD)
  if env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_REVIEW=escalate \
    MOCK_IMPLEMENT_FILE="$TEST_REPO/escalated-implementation.txt" "$LEMURS" julien julien-escalated-commit >/dev/null 2>&1; then
    fail "Julien commit escalation unexpectedly succeeded"
    return 1
  fi
  assert_equals "$(git rev-list --count HEAD)" "$escalation_before" || return 1
  escalation_report=$(find "$TEST_REPO/.lemurs/plans/julien-escalated-commit/runs" -type f -name '*-T001*.md' | sed -n '1p')
  assert_contains "$escalation_report" 'Reason: `blocked`' || return 1
  [ -n "$(git status --porcelain)" ] || fail "Julien escalation did not retain Mort edits"
}

test_julien_commit_failures_reach_followers() {
  new_repo "julien-commit-follow"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan julien-commit-follow 2 || return 1

  direct_output="$TEST_HOME/julien-direct.out"
  direct_status="$TEST_HOME/julien-direct.err"
  concise_output="$TEST_HOME/julien-concise.out"
  concise_status="$TEST_HOME/julien-concise.err"
  verbose_output="$TEST_HOME/julien-verbose.out"
  verbose_status="$TEST_HOME/julien-verbose.err"
  ready_file="$TEST_HOME/julien-ready"
  release_file="$TEST_HOME/julien-release"
  commit_once="$TEST_HOME/julien-commit-failed"
  concise_pid=""
  verbose_pid=""
  julien_pid=""
  julien_commit_follow_cleanup() {
    : >"$release_file"
    if [ -n "$concise_pid" ]; then
      kill -TERM "$concise_pid" 2>/dev/null || true
      wait "$concise_pid" 2>/dev/null || true
    fi
    if [ -n "$verbose_pid" ]; then
      kill -TERM "$verbose_pid" 2>/dev/null || true
      wait "$verbose_pid" 2>/dev/null || true
    fi
    if [ -n "$julien_pid" ]; then
      wait "$julien_pid" 2>/dev/null || true
    fi
  }
  trap julien_commit_follow_cleanup EXIT

  (
    trap - INT
    exec env HOME="$TEST_HOME" "$LEMURS" follow >"$concise_output" 2>"$concise_status"
  ) &
  concise_pid=$!
  (
    trap - INT
    exec env HOME="$TEST_HOME" "$LEMURS" follow --verbose >"$verbose_output" 2>"$verbose_status"
  ) &
  verbose_pid=$!
  wait_for_contains "$concise_status" 'waiting for autonomous runs' || return 1
  wait_for_contains "$verbose_status" 'waiting for autonomous runs' || return 1

  env HOME="$TEST_HOME" MOCK_IMPLEMENT_FILE="$TEST_REPO/followed-implementation.txt" \
    MOCK_READY_FILE="$ready_file" MOCK_RELEASE_FILE="$release_file" MOCK_WAIT_TASK=T001 \
    MOCK_GIT_FAIL_PHASE=commit MOCK_GIT_FAIL_ONCE_FILE="$commit_once" \
    "$LEMURS" julien julien-commit-follow >"$direct_output" 2>"$direct_status" &
  julien_pid=$!
  wait_for_file "$ready_file" || return 1
  wait_for_contains "$concise_output" 'Mort session started:' || return 1
  : >"$release_file"
  wait "$julien_pid" || return 1
  julien_pid=""
  wait_for_contains "$concise_output" 'Automatic commit: created' || return 1
  wait_for_contains "$verbose_output" 'Automatic commit: created' || return 1
  wait_for_contains "$concise_status" 'autonomous run finished' || return 1
  wait_for_contains "$verbose_status" 'autonomous run finished' || return 1

  kill -TERM "$concise_pid" "$verbose_pid" || return 1
  wait "$concise_pid"
  concise_exit=$?
  wait "$verbose_pid"
  verbose_exit=$?
  concise_pid=""
  verbose_pid=""
  assert_equals "$concise_exit" 130 || return 1
  assert_equals "$verbose_exit" 130 || return 1
  created_event=$(grep -F -- 'Automatic commit: created' "$direct_output" | sed -n '1p')
  failed_event='Automatic commit: failed during commit; task remains done'
  [ -n "$created_event" ] || fail "direct Julien output omitted the created commit event" || return 1
  for lifecycle_output in "$direct_output" "$concise_output" "$verbose_output"; do
    assert_equals "$(grep -Fxc -- "$failed_event" "$lifecycle_output")" 1 || return 1
    assert_equals "$(grep -Fxc -- "$created_event" "$lifecycle_output")" 1 || return 1
    assert_not_contains "$lifecycle_output" 'mock git commit' || return 1
  done
  assert_contains "$direct_status" 'mock git commit stdout' || return 1
  assert_contains "$direct_status" 'mock git commit diagnostic' || return 1
  assert_equals "$(git rev-list --count HEAD)" 2 || return 1
  git ls-files --error-unmatch followed-implementation.txt >/dev/null 2>&1 || fail "later Julien commit omitted retained changes" || return 1
  failed_report=$(find "$TEST_REPO/.lemurs/plans/julien-commit-follow/runs" -type f -name '*-T001*.md' | sed -n '1p')
  assert_contains "$failed_report" 'Phase: `commit`' || return 1
  assert_contains "$failed_report" '    mock git commit diagnostic'
}

test_julien_blocker_recovery_and_review_round() {
  new_repo "julien blocker recovery"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan recovered-plan 2 || return 1
  recovery_state="$TEST_REPO/recovery-state"
  : >"$MOCK_LOG"
  recovery_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$recovery_state" \
    MOCK_OUTCOME_SEQUENCE_T001=blocked,done MOCK_OUTCOME_T002=done \
    MOCK_REVIEW_SEQUENCE=revise,approve MOCK_RECOVERY_ACTION=unblock \
    MOCK_DETAILS='evidenced build blocker' "$LEMURS" julien recovered-plan --review-rounds 1 --no-commit) || return 1

  plan_file="$TEST_REPO/.lemurs/plans/recovered-plan/plan.md"
  assert_contains "$plan_file" "status: completed" || return 1
  assert_contains "$plan_file" "### T001 [done]" || return 1
  assert_contains "$plan_file" "### T002 [done]" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/recovered-plan/revision.md" ] || fail "approved Julien revision was retained" || return 1
  review_sessions=$(grep -c -- '--sandbox read-only' "$MOCK_LOG")
  assert_equals "$review_sessions" 2 || return 1
  maurice_sessions=$(grep -c -- 'sandbox_workspace_write.network_access=true' "$MOCK_LOG")
  assert_equals "$maurice_sessions" 5 || return 1
  assert_contains "$MOCK_LOG" "Prior Julien reviews" || return 1
  assert_contains "$MOCK_LOG" "Round 0: revise" || return 1
  assert_output_contains "$recovery_output" "Mort attempt 1/4 for task 1/2: T001" || return 1
  assert_output_contains "$recovery_output" "Blocker detected: T001" || return 1
  assert_output_contains "$recovery_output" "Blocker cycle 1/10: T001" || return 1
  assert_output_contains "$recovery_output" "Maurice proposal for blocker cycle 1/10: T001" || return 1
  assert_output_contains "$recovery_output" "Julien review 1/2 for blocker cycle 1/10: T001" || return 1
  assert_output_contains "$recovery_output" "Julien review outcome: revise" || return 1
  assert_output_contains "$recovery_output" "Next: request Maurice response 1/1" || return 1
  assert_output_contains "$recovery_output" "Maurice response 1/1 for blocker cycle 1/10: T001" || return 1
  assert_output_contains "$recovery_output" "Julien review 2/2 for blocker cycle 1/10: T001" || return 1
  assert_output_contains "$recovery_output" "Recovery revision approved: recovered-plan T001" || return 1
  assert_output_contains "$recovery_output" "Mort attempt 1/4 for task 2/2: T002" || return 1
  assert_output_contains "$recovery_output" "sessions: 7; input tokens: unavailable; cached input tokens: unavailable; output tokens: unavailable" || return 1
  assert_output_contains "$recovery_output" "Recovery revision approved: recovered-plan T001" || return 1
  grep -Fq -- 'Input tokens: `1234`' "$TEST_REPO/.lemurs/plans/recovered-plan/runs/"*.md || fail "Julien Mort reports did not retain exact input telemetry" || return 1
  grep -Fq -- 'Cached input tokens: `200`' "$TEST_REPO/.lemurs/plans/recovered-plan/runs/"*.md || fail "Julien Mort reports did not retain exact cached telemetry" || return 1
  grep -Fq -- 'Context remaining: `unavailable`' "$TEST_REPO/.lemurs/plans/recovered-plan/runs/"*.md || fail "Julien Mort reports did not retain context fallback" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "Julien retained the repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/recovered-plan" ] || fail "Julien retained the plan lock" || return 1
}

test_julien_escalation_and_existing_blocker() {
  new_repo "julien escalation"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan needs-decision || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_DETAILS='choose storage policy' "$LEMURS" mort needs-decision --no-commit >/dev/null 2>&1 || true
  : >"$MOCK_LOG"
  if env HOME="$TEST_HOME" MOCK_REVIEW=escalate MOCK_USER_DECISION='Choose local or remote storage.' \
    MOCK_RECOVERY_ACTION=broaden_scope "$LEMURS" julien needs-decision --no-commit >/dev/null 2>&1; then
    fail "Julien approved a scope decision"
    return 1
  fi
  plan_dir="$TEST_REPO/.lemurs/plans/needs-decision"
  assert_contains "$plan_dir/plan.md" "### T001 [blocked]" || return 1
  assert_contains "$plan_dir/revision.md" "status: draft" || return 1
  review_file=$(find "$plan_dir/reviews" -type f -name '*.md' | sed -n '1p')
  assert_file "$review_file" || return 1
  assert_contains "$review_file" "choose storage policy" || return 1
  assert_contains "$review_file" "unrelated product expansion" || return 1
  assert_contains "$review_file" "Choose local or remote storage." || return 1
  assert_contains "$MOCK_LOG" "--sandbox read-only" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "escalated Julien retained the repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/needs-decision" ] || fail "escalated Julien retained its plan lock" || return 1

  activate_plan no-review-round || return 1
  round_state="$TEST_REPO/round-state"
  if env HOME="$TEST_HOME" MOCK_STATE_DIR="$round_state" MOCK_OUTCOME_SEQUENCE_T001=blocked \
    MOCK_REVIEW=revise "$LEMURS" julien no-review-round --review-rounds 0 --no-commit >/dev/null 2>&1; then
    fail "Julien exceeded a zero review-round limit"
    return 1
  fi
  round_review=$(find "$TEST_REPO/.lemurs/plans/no-review-round/reviews" -type f -name '*.md' | sed -n '1p')
  assert_contains "$round_review" "review-round limit exhausted" || return 1

  activate_plan no-blocker-cycle || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=blocked MOCK_DETAILS='blocked immediately' "$LEMURS" mort no-blocker-cycle --no-commit >/dev/null 2>&1 || true
  : >"$MOCK_LOG"
  if HOME="$TEST_HOME" "$LEMURS" julien no-blocker-cycle --max-blocker-cycles 0 --no-commit >/dev/null 2>&1; then
    fail "Julien exceeded a zero blocker-cycle limit"
    return 1
  fi
  assert_not_contains "$MOCK_LOG" "--- Julien recovery ---"
}

test_julien_repeated_blocker_and_provider_failures() {
  new_repo "julien repeated blocker"
  cd "$TEST_REPO" || return 1
  init_repo || return 1

  activate_plan repeated-blocker || return 1
  repeat_state="$TEST_REPO/repeat-state"
  if env HOME="$TEST_HOME" MOCK_STATE_DIR="$repeat_state" MOCK_OUTCOME_SEQUENCE_T001=blocked,blocked \
    MOCK_DETAILS='same unresolved dependency' MOCK_REVIEW=approve "$LEMURS" julien repeated-blocker --no-commit >/dev/null 2>&1; then
    fail "Julien approved a repeated unresolved blocker"
    return 1
  fi
  repeated_dir="$TEST_REPO/.lemurs/plans/repeated-blocker"
  assert_contains "$repeated_dir/plan.md" "### T001 [blocked]" || return 1
  assert_contains "$repeated_dir/revision.md" "status: draft" || return 1
  repeated_review=$(find "$repeated_dir/reviews" -type f -name '*.md' | sed -n '1p')
  assert_contains "$repeated_review" "same blocker repeated" || return 1

  activate_plan failed-review || return 1
  failed_state="$TEST_REPO/failed-state"
  if env HOME="$TEST_HOME" MOCK_STATE_DIR="$failed_state" MOCK_OUTCOME_SEQUENCE_T001=blocked \
    MOCK_REVIEW_EXIT=17 "$LEMURS" julien failed-review --no-commit >/dev/null 2>&1; then
    fail "Julien ignored a failed review provider session"
    return 1
  fi
  failed_review=$(find "$TEST_REPO/.lemurs/plans/failed-review/reviews" -type f -name '*.md' | sed -n '1p')
  assert_contains "$failed_review" "failed or returned malformed" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "failed Julien review retained the lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/failed-review" ] || fail "failed Julien review retained the plan lock" || return 1

  activate_plan malformed-recovery || return 1
  malformed_state="$TEST_REPO/malformed-state"
  if env HOME="$TEST_HOME" MOCK_STATE_DIR="$malformed_state" MOCK_OUTCOME_SEQUENCE_T001=blocked \
    MOCK_RECOVERY_ACTION=malformed "$LEMURS" julien malformed-recovery --no-commit >/dev/null 2>&1; then
    fail "Julien accepted a malformed Maurice revision"
    return 1
  fi
  assert_file "$TEST_REPO/.lemurs/plans/malformed-recovery/revision.md" || return 1
  malformed_review=$(find "$TEST_REPO/.lemurs/plans/malformed-recovery/reviews" -type f -name '*.md' | sed -n '1p')
  assert_contains "$malformed_review" "Maurice recovery failed" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/malformed-recovery/plan.md" "### T001 [blocked]"

  activate_plan immutable-julien-created || return 1
  original_created=$(sed -n 's/^created: //p' "$TEST_REPO/.lemurs/plans/immutable-julien-created/plan.md")
  created_state="$TEST_REPO/created-state"
  if env HOME="$TEST_HOME" MOCK_STATE_DIR="$created_state" MOCK_OUTCOME_SEQUENCE_T001=blocked \
    MOCK_RECOVERY_ACTION=mutate_created "$LEMURS" julien immutable-julien-created --no-commit >/dev/null 2>&1; then
    fail "Julien accepted changed created metadata"
    return 1
  fi
  assert_equals "$(sed -n 's/^created: //p' "$TEST_REPO/.lemurs/plans/immutable-julien-created/plan.md")" "$original_created"
}

test_julien_role_configuration_and_overrides() {
  new_repo "julien role config"
  cd "$TEST_REPO" || return 1
  printf '%s\n' 'MIXED_AGENTS_GUIDANCE' >AGENTS.md
  printf '%s\n' 'MIXED_CLAUDE_GUIDANCE' >CLAUDE.md
  HOME="$TEST_HOME" "$LEMURS" config --global set mort-agent claude >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config --global set maurice_agent claude >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config --global set julien-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config --global set maurice-model global/maurice >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config --global set julien_reasoning_effort xhigh >/dev/null || return 1
  init_output=$(HOME="$TEST_HOME" "$LEMURS" init --maurice-model project/maurice \
    --maurice-reasoning-effort medium --julien-model project/julien --julien-reasoning-effort high) || return 1
  HOME="$TEST_HOME" "$LEMURS" config set mort-agent codex >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set julien_agent claude >/dev/null || return 1
  assert_output_contains "$init_output" "maurice_model=project/maurice" || return 1
  assert_contains "$TEST_REPO/.lemurs/config" "julien_model=project/julien" || return 1
  assert_equals "$(HOME="$TEST_HOME" "$LEMURS" config get maurice-model)" "project/maurice" || return 1
  config_output=$(HOME="$TEST_HOME" "$LEMURS" config) || return 1
  assert_output_contains "$config_output" "mort_agent=codex (project)" || return 1
  assert_output_contains "$config_output" "maurice_agent=claude (project)" || return 1
  assert_output_contains "$config_output" "julien_agent=claude (project)" || return 1
  assert_output_contains "$config_output" "julien_reasoning_effort=high (project)" || return 1

  activate_plan role-overrides || return 1
  role_state="$TEST_REPO/role-state"
  : >"$MOCK_LOG"
  role_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$role_state" MOCK_OUTCOME_SEQUENCE_T001=blocked,done \
    MOCK_REVIEW=approve "$LEMURS" julien role-overrides \
    --mort-model invocation/mort --mort-reasoning-effort high \
    --maurice-model invocation/maurice --maurice-reasoning-effort medium \
    --julien-model invocation/julien --julien-reasoning-effort low --no-commit) || return 1
  assert_contains "$MOCK_LOG" "ARGS=exec --json --model invocation/mort -c model_reasoning_effort=high" || return 1
  assert_contains "$MOCK_LOG" "ARGS=--output-format stream-json --verbose --permission-mode auto --model invocation/maurice --effort medium -p" || return 1
  assert_contains "$MOCK_LOG" "ARGS=--output-format stream-json --verbose --permission-mode plan --model invocation/julien --effort low -p" || return 1
  assert_output_contains "$role_output" "Mort session started: codex (model: invocation/mort, reasoning effort: high)" || return 1
  assert_output_contains "$role_output" "Maurice session started: claude (model: invocation/maurice, reasoning effort: medium)" || return 1
  assert_output_contains "$role_output" "Julien session started: claude (model: invocation/julien, reasoning effort: low)" || return 1
  assert_contains "$MOCK_LOG" "Primary AGENTS.md (repository-root)" || return 1
  assert_contains "$MOCK_LOG" "Primary CLAUDE.md (repository-root)" || return 1
  assert_contains "$MOCK_LOG" "MIXED_AGENTS_GUIDANCE" || return 1
  assert_contains "$MOCK_LOG" "MIXED_CLAUDE_GUIDANCE" || return 1
  assert_contains "$MOCK_LOG" "refer to yourself as Julien" || return 1
  assert_contains "$MOCK_LOG" "Do not modify any file" || return 1
  for role_report in "$TEST_REPO/.lemurs/plans/role-overrides/runs/"*.md; do
    assert_contains "$role_report" 'Agent: `codex`' || return 1
  done

  : >"$MOCK_LOG"
  initial_output=$(env HOME="$TEST_HOME" MOCK_REVIEW=approve "$LEMURS" julien \
    --new mixed-initial --prompt "Exercise mixed-provider initial planning." \
    --mort-model initial/mort --mort-reasoning-effort high \
    --maurice-model initial/maurice --maurice-reasoning-effort medium \
    --julien-model initial/julien --julien-reasoning-effort low --no-commit) || return 1
  assert_output_contains "$initial_output" "Maurice session started: claude (model: initial/maurice, reasoning effort: medium)" || return 1
  assert_output_contains "$initial_output" "Julien session started: claude (model: initial/julien, reasoning effort: low)" || return 1
  assert_output_contains "$initial_output" "Mort session started: codex (model: initial/mort, reasoning effort: high)" || return 1
  assert_contains "$MOCK_LOG" "ARGS=--output-format stream-json --verbose --permission-mode auto --model initial/maurice --effort medium -p" || return 1
  assert_contains "$MOCK_LOG" "--- Autonomous initial planning ---" || return 1
  assert_contains "$MOCK_LOG" "--- Julien initial planning review ---" || return 1
  initial_report=$(find "$TEST_REPO/.lemurs/plans/mixed-initial/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$initial_report" 'Agent: `codex`' || return 1

  activate_plan latest-julien || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" julien --latest --no-commit >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/latest-julien/plan.md" "status: completed" || return 1
  assert_contains "$MOCK_LOG" "PROVIDER=codex"
}

test_mort_allows_different_plan_maurice() {
  new_repo "Mort plan concurrency"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan execution-plan || return 1
  activate_plan deletion-active || return 1
  execution_ready="$TEST_REPO/execution-ready"
  execution_release="$TEST_REPO/execution-release"
  interruption_ready="$TEST_REPO/interruption-ready"
  interruption_release="$TEST_REPO/interruption-release"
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
    MOCK_WAIT_ROLE=mort "$LEMURS" mort execution-plan --no-commit >/dev/null 2>&1 &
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
  if same_plan_output=$(HOME="$TEST_HOME" "$LEMURS" maurice execution-plan 2>&1); then
    fail "Maurice opened the plan owned by Mort"
    return 1
  fi
  assert_output_contains "$same_plan_output" "plan 'execution-plan' is locked by another Lemurs process" || return 1
  if HOME="$TEST_HOME" "$LEMURS" config set mort-agent claude >/dev/null 2>&1; then
    fail "project configuration ignored Mort's repository lock"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" julien deletion-active --no-commit >/dev/null 2>&1; then
    fail "Julien ran concurrently with Mort"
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

  activate_plan interrupted-execution || return 1
  env HOME="$TEST_HOME" MOCK_READY_FILE="$interruption_ready" MOCK_RELEASE_FILE="$interruption_release" \
    MOCK_WAIT_ROLE=mort "$LEMURS" mort interrupted-execution --no-commit >/dev/null 2>&1 &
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

test_julien_allows_different_plan_maurice_during_recovery() {
  new_repo "Julien plan concurrency"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan recovery-plan || return 1
  activate_plan competing-execution || return 1
  recovery_ready="$TEST_REPO/recovery-ready"
  recovery_release="$TEST_REPO/recovery-release"
  recovery_state="$TEST_REPO/recovery-state"
  julien_pid=""
  julien_concurrency_cleanup() {
    : >"$recovery_release"
    if [ -n "$julien_pid" ]; then
      wait "$julien_pid" 2>/dev/null || true
    fi
  }
  trap julien_concurrency_cleanup EXIT

  env HOME="$TEST_HOME" MOCK_STATE_DIR="$recovery_state" MOCK_OUTCOME_SEQUENCE_T001=blocked,done \
    MOCK_REVIEW=approve MOCK_READY_FILE="$recovery_ready" MOCK_RELEASE_FILE="$recovery_release" \
    MOCK_WAIT_ROLE=maurice-recovery "$LEMURS" julien recovery-plan --no-commit >/dev/null 2>&1 &
  julien_pid=$!
  wait_for_file "$recovery_ready" || return 1
  assert_dir "$TEST_REPO/.lemurs/.lock" || return 1
  assert_dir "$TEST_REPO/.lemurs/.locks/plans/recovery-plan" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/recovery-plan/plan.md" "### T001 [blocked]" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/recovery-plan/revision.md" "status: draft" || return 1
  assert_equals "$(sed -n '1p' "$TEST_REPO/.lemurs/.lock/pid")" "$julien_pid" || return 1
  assert_equals "$(sed -n '1p' "$TEST_REPO/.lemurs/.locks/plans/recovery-plan/pid")" "$julien_pid" || return 1

  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new recovery-side-plan >/dev/null || return 1
  if same_plan_output=$(HOME="$TEST_HOME" "$LEMURS" maurice recovery-plan 2>&1); then
    fail "Maurice opened the plan owned by Julien"
    return 1
  fi
  assert_output_contains "$same_plan_output" "plan 'recovery-plan' is locked by another Lemurs process" || return 1
  if HOME="$TEST_HOME" "$LEMURS" config set julien-agent claude >/dev/null 2>&1; then
    fail "project configuration ignored Julien's repository lock"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" mort competing-execution --no-commit >/dev/null 2>&1; then
    fail "Mort ran concurrently with Julien"
    return 1
  fi
  assert_equals "$(sed -n '1p' "$TEST_REPO/.lemurs/.lock/pid")" "$julien_pid" || return 1

  : >"$recovery_release"
  wait "$julien_pid" || return 1
  julien_pid=""
  trap - EXIT
  assert_contains "$TEST_REPO/.lemurs/plans/recovery-plan/plan.md" "status: completed" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/recovery-plan/revision.md" ] || fail "Julien retained an applied recovery revision" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "Julien retained the repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/recovery-plan" ] || fail "Julien retained its plan lock" || return 1
}

test_maurice_meetings_lock_only_their_plan() {
  new_repo "Maurice plan concurrency"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  meeting_ready="$TEST_REPO/meeting-ready"
  meeting_release="$TEST_REPO/meeting-release"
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

  activate_plan stale-locks || return 1
  stale_ready="$TEST_TMP/stale-ready"
  stale_release="$TEST_TMP/stale-release"
  env HOME="$TEST_HOME" MOCK_READY_FILE="$stale_ready" MOCK_RELEASE_FILE="$stale_release" \
    MOCK_WAIT_ROLE=mort "$LEMURS" mort stale-locks --no-commit >/dev/null 2>&1 &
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
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort stale-locks --no-commit >/dev/null 2>&1 || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/stale-locks/plan.md" "status: completed" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "Mort retained a reclaimed repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/stale-locks" ] || fail "Mort retained a reclaimed plan lock" || return 1

  activate_plan loop-locked 2 || return 1
  loop_ready="$TEST_REPO/loop-ready"
  loop_release="$TEST_REPO/loop-release"
  loop_mort_pid=""
  loop_lock_cleanup() {
    : >"$loop_release"
    if [ -n "$loop_mort_pid" ]; then
      wait "$loop_mort_pid" 2>/dev/null || true
    fi
  }
  trap loop_lock_cleanup EXIT
  env HOME="$TEST_HOME" MOCK_READY_FILE="$loop_ready" MOCK_RELEASE_FILE="$loop_release" MOCK_WAIT_TASK=T002 \
    "$LEMURS" mort loop-locked --no-commit >/dev/null 2>&1 &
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
  sed 's/^updated: .*/updated: 2099-12-31T23:59:59Z/' "$TEST_REPO/.lemurs/plans/completed-latest/plan.md" >"$TEST_REPO/.lemurs/plans/completed-latest/plan.md.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/plans/completed-latest/plan.md.tmp" "$TEST_REPO/.lemurs/plans/completed-latest/plan.md"

  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent claude >/dev/null || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice --latest --retro \
    --model retrospective/model --reasoning-effort high >/dev/null || return 1
  assert_file "$TEST_REPO/.lemurs/plans/completed-latest/retrospective.md" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/completed-old/retrospective.md" ] || fail "retrospective --latest selected the wrong completed plan" || return 1
  assert_contains "$MOCK_LOG" "PROVIDER=claude" || return 1
  assert_contains "$MOCK_LOG" "ARGS=--permission-mode auto --model retrospective/model --effort high --append-system-prompt" || return 1
  assert_contains "$MOCK_LOG" "Inspect evidence before asking the user questions" || return 1
  assert_contains "$MOCK_LOG" "Open the discussion with a provisional verdict" || return 1
  assert_contains "$MOCK_LOG" "Run only focused checks needed" || return 1
  assert_contains "$MOCK_LOG" "Never create, activate, or edit a follow-up plan" || return 1
  assert_contains "$MOCK_LOG" "ask the user explicitly to approve" || return 1
  assert_contains "$MOCK_LOG" "keep it exact and standalone even when the user also asks you to apply the candidate" || return 1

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

  activate_plan friction-selected || return 1
  if env HOME="$TEST_HOME" MOCK_MALFORMED=1 \
    "$LEMURS" mort friction-selected --autonomous --max-retries 0 --no-commit >/dev/null 2>&1; then
    fail "malformed provider result unexpectedly completed the friction fixture"
    return 1
  fi
  reusable_learning='Run the control-plane suite from the repository root with bash tests/run.sh.'
  env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_LEARNINGS="$reusable_learning" \
    "$LEMURS" mort friction-selected --autonomous --no-commit >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" restart-plan friction-selected --yes >/dev/null || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done \
    "$LEMURS" mort friction-selected --autonomous --no-commit >/dev/null || return 1

  activate_plan friction-other || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_LEARNINGS="$reusable_learning" \
    "$LEMURS" mort friction-other --autonomous --no-commit >/dev/null || return 1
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
  for report_defect in plan task outcome telemetry learnings; do
    new_repo "report-contract-$report_defect"
    cd "$TEST_REPO" || return 1
    init_repo || return 1
    complete_plan "report-$report_defect" || return 1
    report_file=$(find "$TEST_REPO/.lemurs/plans/report-$report_defect/runs" \
      -type f -name '*.md' | sed -n '1p')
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
    if report_output=$(env HOME="$TEST_HOME" "$LEMURS" maurice "report-$report_defect" --retro 2>&1); then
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

  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=malformed "$LEMURS" maurice audited-plan --retro >/dev/null 2>&1 && {
    fail "malformed retrospective was accepted"
    return 1
  }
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

  if env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save MOCK_RETROSPECTIVE_MUTATE_FILE="$TEST_REPO/tracked.txt" \
    "$LEMURS" maurice locked-retro --retro >/dev/null 2>&1; then
    fail "unexpected tracked-worktree mutation was accepted"
    return 1
  fi
  assert_contains "$TEST_REPO/tracked.txt" "unexpected retrospective source mutation" || return 1

  followup_dir="$TEST_REPO/.lemurs/plans/unapproved-followup"
  if env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save MOCK_RETROSPECTIVE_FOLLOWUP_DIR="$followup_dir" \
    "$LEMURS" maurice locked-retro --retro >/dev/null 2>&1; then
    fail "unexpected follow-up plan creation was accepted"
    return 1
  fi
  assert_file "$followup_dir/plan.md" || return 1

  ready="$TEST_REPO/retrospective-ready"
  release="$TEST_REPO/retrospective-release"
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
  assert_dir "$TEST_REPO/.lemurs/.lock" || return 1
  assert_dir "$TEST_REPO/.lemurs/.locks/plans/locked-retro" || return 1
  if HOME="$TEST_HOME" "$LEMURS" mort competing-active --no-commit >/dev/null 2>&1; then
    fail "Mort ignored a retrospective repository lock"
    return 1
  fi
  : >"$release"
  wait "$retrospective_pid" || return 1
  retrospective_pid=""
  trap - EXIT
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "retrospective retained repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/locked-retro" ] || fail "retrospective retained plan lock" || return 1
}

test_maurice_followup_selection_complexity_and_prompt() {
  new_repo "maurice-followup-selection"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice --new follow-root \
    --task-complexity high >/dev/null || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort follow-root --autonomous --no-commit >/dev/null || return 1
  activate_plan active-parent || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --new follow-root-followup-1 >/dev/null || return 1

  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent claude >/dev/null || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice follow-root --follow-up \
    --model follow/model --reasoning-effort high >/dev/null || return 1
  child_dir="$TEST_REPO/.lemurs/plans/follow-root-followup-2"
  assert_contains "$child_dir/plan.md" 'status: draft' || return 1
  assert_contains "$child_dir/plan.md" 'task_complexity: high' || return 1
  assert_contains "$child_dir/history/origin-candidate.md" 'root_plan: follow-root' || return 1
  assert_contains "$child_dir/history/origin-candidate.md" 'parent_plan: follow-root' || return 1
  assert_contains "$child_dir/history/origin-candidate.md" 'generation: 1' || return 1
  assert_contains "$child_dir/history/origin-candidate.md" 'source_retrospective: none' || return 1
  [ ! -e "$child_dir/history/origin.md" ] || fail "draft follow-up gained an authoritative origin" || return 1
  assert_contains "$MOCK_LOG" 'PROVIDER=claude' || return 1
  assert_contains "$MOCK_LOG" 'ARGS=--permission-mode auto --model follow/model --effort high --append-system-prompt' || return 1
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
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --latest --follow-up \
    --task-complexity low >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/latest-parent-followup-1/plan.md" 'task_complexity: low' || return 1

  if command -v script >/dev/null 2>&1; then
    case "$(uname -s)" in
      Darwin)
        (sleep 0.2; printf 'follow-root\n'; sleep 0.2) |
          script -q /dev/null env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice --follow-up >/dev/null || return 1
        ;;
      *)
        (sleep 0.2; printf 'follow-root\n'; sleep 0.2) |
          script -q -c "env HOME=$TEST_HOME MOCK_ACTION=save $LEMURS maurice --follow-up" /dev/null >/dev/null || return 1
        ;;
    esac
    assert_dir "$TEST_REPO/.lemurs/plans/follow-root-followup-3" || return 1
  fi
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
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort lineage-root-followup-1 --autonomous --no-commit >/dev/null || return 1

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

  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" julien lineage-root-followup-2 --no-commit >/dev/null || return 1
  assert_contains "$causal_child/plan.md" 'status: completed' || return 1

  complete_plan julien-draft-root || return 1
  if env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=partially-achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=1 MOCK_RETROSPECTIVE_PARTIAL=1 \
    MOCK_FOLLOWUP_ACTION=invalid MOCK_FOLLOWUP_REVIEW=approve \
    "$LEMURS" julien julien-draft-root --retro --no-commit >/dev/null 2>&1; then
    fail "invalid autonomous follow-up unexpectedly activated"
    return 1
  fi
  julien_draft="$TEST_REPO/.lemurs/plans/julien-draft-root-followup-1"
  assert_contains "$julien_draft/plan.md" 'status: draft' || return 1
  assert_file "$julien_draft/history/origin.md" || return 1
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=activate "$LEMURS" maurice julien-draft-root-followup-1 >/dev/null || return 1
  assert_contains "$julien_draft/plan.md" 'status: active' || return 1
  assert_contains "$MOCK_LOG" 'Immutable origin:' || return 1
  assert_contains "$MOCK_LOG" '--- Selected source retrospective ---' || return 1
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

  cross_warning="$TEST_REPO/cross-source-warning"
  env HOME="$TEST_HOME" MOCK_ACTION=activate MOCK_ORIGIN_CANDIDATE_ACTION=source \
    MOCK_FOLLOWUP_SOURCE="$other_archive" "$LEMURS" maurice evidence-root --follow-up \
    > /dev/null 2>"$cross_warning" || return 1
  cross_child="$TEST_REPO/.lemurs/plans/evidence-root-followup-2"
  assert_contains "$cross_child/plan.md" 'status: active' || return 1
  assert_contains "$cross_child/history/origin.md" 'source_retrospective: none' || return 1
  [ ! -e "$cross_child/history/origin-candidate.md" ] || fail "restored cross-plan source was not promoted" || return 1
  assert_contains "$cross_warning" 'ignored an invalid follow-up source_retrospective edit' || return 1

  env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=save "$LEMURS" maurice evidence-root --retro >/dev/null || return 1
  live_warning="$TEST_REPO/live-source-warning"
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

  origin_before="$TEST_REPO/origin-before"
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
    --autonomous --no-commit >/dev/null || return 1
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
    mort legacy-root-followup-1 --autonomous --no-commit || return 1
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
  origin_backup="$TEST_REPO/valid-origin"
  cp "$origin_file" "$origin_backup" || return 1

  sed 's/^generation: .*/generation: 2/' "$origin_backup" >"$origin_file.tmp" || return 1
  mv -f "$origin_file.tmp" "$origin_file" || return 1
  if HOME="$TEST_HOME" "$LEMURS" maurice validation-root-followup-1 >/dev/null 2>&1; then
    fail "Maurice accepted inconsistent follow-up generation"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" julien validation-root-followup-1 --no-commit >/dev/null 2>&1; then
    fail "Julien accepted inconsistent follow-up generation"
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
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" julien validation-root-followup-1 --no-commit >/dev/null || return 1
  assert_contains "$child_dir/plan.md" 'status: completed' || return 1
}

test_maurice_followup_family_locks_and_cleanup() {
  new_repo "maurice-followup-locks"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  complete_plan lock-root || return 1
  complete_plan other-family || return 1
  ready="$TEST_REPO/followup-ready"
  release="$TEST_REPO/followup-release"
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
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort lock-root-followup-1 --autonomous --no-commit >/dev/null || return 1
  ready="$TEST_REPO/descendant-ready"
  release="$TEST_REPO/descendant-release"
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
  env HOME="$TEST_HOME" MOCK_OUTCOME=done "$LEMURS" mort interactive-history --one-task --autonomous --no-commit >/dev/null || return 1
  env HOME="$TEST_HOME" MOCK_ACTION=unblock "$LEMURS" maurice interactive-history >/dev/null || return 1
  interactive_revision=$(find "$TEST_REPO/.lemurs/plans/interactive-history/history/revisions" -mindepth 1 -maxdepth 1 -type d | sed -n '1p')
  assert_file "$interactive_revision/before.md" || return 1
  assert_file "$interactive_revision/proposal-1.md" || return 1
  assert_file "$interactive_revision/applied.md" || return 1
  assert_contains "$interactive_revision/record.md" 'Source: `interactive-maurice`' || return 1
  assert_contains "$interactive_revision/record.md" "Maurice narrowed the unfinished recovery task." || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_IMPLEMENT_FILE="$TEST_REPO/uncommitted-delivery.txt" \
    "$LEMURS" mort interactive-history --autonomous --no-commit >/dev/null || return 1
  completion="$TEST_REPO/.lemurs/plans/interactive-history/history/completion.md"
  assert_file "$completion" || return 1
  assert_contains "$completion" 'Worktree: `dirty`' || return 1
  assert_contains "$completion" "Exact uncommitted delivery cannot be reconstructed from Git alone" || return 1
  assert_contains "$completion" "Completing report" || return 1

  rm -f "$TEST_REPO/uncommitted-delivery.txt"
  complete_plan julien-history || return 1
  # Re-open this fixture only to exercise a full recovery trail.
  sed -e 's/status: completed/status: active/' -e 's/### T001 \[done\]/### T001 [pending]/' \
    "$TEST_REPO/.lemurs/plans/julien-history/plan.md" >"$TEST_REPO/.lemurs/plans/julien-history/plan.md.tmp" || return 1
  mv -f "$TEST_REPO/.lemurs/plans/julien-history/plan.md.tmp" "$TEST_REPO/.lemurs/plans/julien-history/plan.md"
  rm -f "$TEST_REPO/.lemurs/plans/julien-history/history/completion.md"
  state_dir="$TEST_REPO/julien-history-state"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$state_dir" MOCK_OUTCOME_SEQUENCE_T001=blocked,done \
    MOCK_REVIEW_SEQUENCE=revise,approve "$LEMURS" julien julien-history --review-rounds 1 --no-commit >/dev/null || return 1
  julien_revision=$(find "$TEST_REPO/.lemurs/plans/julien-history/history/revisions" -mindepth 1 -maxdepth 1 -type d | sed -n '1p')
  assert_file "$julien_revision/proposal-1.md" || return 1
  assert_file "$julien_revision/proposal-2.md" || return 1
  assert_file "$julien_revision/review-1.md" || return 1
  assert_file "$julien_revision/review-2.md" || return 1
  assert_file "$julien_revision/applied.md" || return 1
  assert_contains "$julien_revision/record.md" "Triggering Mort report" || return 1
  assert_contains "$julien_revision/record.md" "narrow recovery proposal" || return 1
  assert_contains "$julien_revision/record.md" 'Result: `applied`' || return 1

  activate_plan julien-escalation-history || return 1
  escalation_state="$TEST_REPO/julien-escalation-state"
  if env HOME="$TEST_HOME" MOCK_STATE_DIR="$escalation_state" MOCK_OUTCOME=blocked MOCK_REVIEW=escalate \
    "$LEMURS" julien julien-escalation-history --no-commit >/dev/null 2>&1; then
    fail "Julien escalation history fixture unexpectedly completed"
    return 1
  fi
  escalation_revision=$(find "$TEST_REPO/.lemurs/plans/julien-escalation-history/history/revisions" -mindepth 1 -maxdepth 1 -type d | sed -n '1p')
  assert_file "$escalation_revision/proposal-1.md" || return 1
  assert_file "$escalation_revision/review-1.md" || return 1
  [ ! -e "$escalation_revision/applied.md" ] || fail "escalated recovery recorded an applied snapshot" || return 1
  assert_contains "$escalation_revision/record.md" 'Result: `escalated`' || return 1
  assert_contains "$escalation_revision/record.md" ".lemurs/plans/julien-escalation-history/reviews/" || return 1
}

test_completion_commits_drift_and_current_retrospective() {
  new_repo "completion-evidence"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan committed-completion || return 1
  env HOME="$TEST_HOME" MOCK_OUTCOME=done MOCK_IMPLEMENT_FILE="$TEST_REPO/completed-implementation.txt" \
    "$LEMURS" mort committed-completion --autonomous >/dev/null || return 1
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
  assert_contains "$MOCK_LOG" "Distinguish the recorded completion checkpoint from later repository drift" || return 1
}

test_julien_autonomous_retrospective_achieved_and_options() {
  new_repo "julien-retro-achieved"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan achieved-root || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent claude >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set julien-agent claude >/dev/null || return 1
  : >"$MOCK_LOG"
  achieved_output=$(env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=achieved MOCK_RETROSPECTIVE_CONFIDENCE=medium \
    MOCK_RETROSPECTIVE_ACHIEVED=2 "$LEMURS" julien achieved-root --retro --no-commit) || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/achieved-root/plan.md" 'status: completed' || return 1
  achieved_archive=$(find "$TEST_REPO/.lemurs/plans/achieved-root/retrospectives" -type f -name '*.md' | sed -n '1p')
  assert_file "$achieved_archive" || return 1
  assert_contains "$achieved_archive" 'status: completed' || return 1
  assert_output_contains "$achieved_output" "Retrospective audit started: achieved-root" || return 1
  assert_output_contains "$achieved_output" "Mort session started: codex" || return 1
  assert_output_contains "$achieved_output" "Maurice session started: claude" || return 1
  assert_contains "$MOCK_LOG" "PROVIDER=codex" || return 1
  assert_contains "$MOCK_LOG" "PROVIDER=claude" || return 1
  assert_contains "$MOCK_LOG" "ARGS=--output-format stream-json --verbose --permission-mode auto -p" || return 1
  assert_output_contains "$achieved_output" "Retrospective result: achieved (medium confidence)" || return 1
  assert_output_contains "$achieved_output" "Achieved closure: achieved-root" || return 1
  assert_output_contains "$achieved_output" "sessions: 2; input tokens: unavailable; cached input tokens: unavailable; output tokens: unavailable" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/achieved-root/retrospective.md" ] || fail "autonomous retrospective draft was not archived" || return 1

  activate_plan option-root || return 1
  if HOME="$TEST_HOME" "$LEMURS" julien option-root --max-followups 1 --no-commit >/dev/null 2>&1; then
    fail "--max-followups was accepted without --retro"
    return 1
  fi
  assert_contains "$TEST_REPO/.lemurs/plans/option-root/plan.md" 'status: active' || return 1

  if env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=partially-achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=1 MOCK_RETROSPECTIVE_PARTIAL=1 \
    "$LEMURS" julien option-root --retro --max-followups 0 --no-commit >/dev/null 2>&1; then
    fail "zero follow-up limit did not escalate a partial audit"
    return 1
  fi
  [ ! -e "$TEST_REPO/.lemurs/plans/option-root-followup-1" ] || fail "zero follow-up limit created a plan" || return 1
  option_review=$(find "$TEST_REPO/.lemurs/plans/option-root/reviews" -type f -name '*completion-loop*.md' | sed -n '1p')
  assert_contains "$option_review" 'follow-up limit of 0' || return 1

  reset_state="$TEST_HOME/followup-reset-state"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$reset_state" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT_SEQUENCE=partially-achieved,achieved \
    MOCK_RETROSPECTIVE_CONFIDENCE_SEQUENCE=high,high \
    MOCK_RETROSPECTIVE_ACHIEVED_SEQUENCE=1,2 MOCK_RETROSPECTIVE_PARTIAL_SEQUENCE=1,0 \
    MOCK_RETROSPECTIVE_MISSED_SEQUENCE=0,0 MOCK_RETROSPECTIVE_UNCLEAR_SEQUENCE=0,0 \
    "$LEMURS" julien option-root --retro --max-followups 1 --no-commit >/dev/null || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/option-root-followup-1/plan.md" 'status: completed' || return 1
}

test_julien_followup_creation_activation_and_lineage() {
  new_repo "julien-followup"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan closure-root || return 1
  activate_plan closure-root-followup-1 || return 1
  HOME="$TEST_HOME" "$LEMURS" config set maurice-agent claude >/dev/null || return 1
  HOME="$TEST_HOME" "$LEMURS" config set julien-agent claude >/dev/null || return 1
  state_dir="$TEST_HOME/followup-state"
  : >"$MOCK_LOG"
  followup_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$state_dir" \
    MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT_SEQUENCE=partially-achieved,achieved \
    MOCK_RETROSPECTIVE_CONFIDENCE_SEQUENCE=high,high \
    MOCK_RETROSPECTIVE_ACHIEVED_SEQUENCE=1,2 \
    MOCK_RETROSPECTIVE_PARTIAL_SEQUENCE=1,0 \
    MOCK_RETROSPECTIVE_MISSED_SEQUENCE=0,0 \
    MOCK_RETROSPECTIVE_UNCLEAR_SEQUENCE=0,0 \
    "$LEMURS" julien closure-root --retro --no-commit) || return 1
  child_dir="$TEST_REPO/.lemurs/plans/closure-root-followup-2"
  assert_dir "$child_dir" || return 1
  assert_contains "$child_dir/plan.md" 'status: completed' || return 1
  assert_contains "$child_dir/plan.md" 'task_complexity: normal' || return 1
  assert_contains "$child_dir/history/origin.md" 'root_plan: closure-root' || return 1
  assert_contains "$child_dir/history/origin.md" 'parent_plan: closure-root' || return 1
  assert_contains "$child_dir/history/origin.md" 'generation: 1' || return 1
  assert_contains "$child_dir/history/origin.md" 'source_retrospective: .lemurs/plans/closure-root/retrospectives/' || return 1
  assert_file "$child_dir/history/creation/proposal-1.md" || return 1
  assert_file "$child_dir/history/creation/review-1.md" || return 1
  assert_file "$child_dir/history/activation.md" || return 1
  assert_contains "$child_dir/history/creation/record.md" 'Result: `activated`' || return 1
  assert_output_contains "$followup_output" "Follow-up proposal started: closure-root-followup-2" || return 1
  assert_output_contains "$followup_output" "Follow-up review 1/2: closure-root-followup-2" || return 1
  assert_output_contains "$followup_output" "Maurice session started: claude" || return 1
  assert_output_contains "$followup_output" "Julien session started: claude" || return 1
  assert_contains "$MOCK_LOG" "ARGS=--output-format stream-json --verbose --permission-mode auto -p" || return 1
  assert_output_contains "$followup_output" "Mort session started: codex" || return 1
  child_report=$(find "$child_dir/runs" -type f -name '*.md' | sed -n '1p')
  assert_contains "$child_report" 'Agent: `codex`' || return 1
  assert_output_contains "$followup_output" "Plan transition: closure-root -> closure-root-followup-2" || return 1
  assert_output_contains "$followup_output" "sessions: 6; input tokens: unavailable; cached input tokens: unavailable; output tokens: unavailable" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "follow-up chain retained repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/closure-root" ] || fail "follow-up chain retained root lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/closure-root-followup-2" ] || fail "follow-up chain retained child lock" || return 1
}

test_julien_recursive_followups_and_evidence_gate() {
  new_repo "julien-recursive-followups"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan recursive-root || return 1
  state_dir="$TEST_HOME/recursive-state"
  recursive_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$state_dir" \
    MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT_SEQUENCE=partially-achieved,not-achieved,achieved \
    MOCK_RETROSPECTIVE_CONFIDENCE_SEQUENCE=high,medium,high \
    MOCK_RETROSPECTIVE_ACHIEVED_SEQUENCE=1,0,2 \
    MOCK_RETROSPECTIVE_PARTIAL_SEQUENCE=1,0,0 \
    MOCK_RETROSPECTIVE_MISSED_SEQUENCE=0,2,0 \
    MOCK_RETROSPECTIVE_UNCLEAR_SEQUENCE=0,0,0 \
    "$LEMURS" julien recursive-root --retro --no-commit) || return 1
  first_child="$TEST_REPO/.lemurs/plans/recursive-root-followup-1"
  second_child="$TEST_REPO/.lemurs/plans/recursive-root-followup-2"
  assert_contains "$first_child/history/origin.md" 'generation: 1' || return 1
  assert_contains "$second_child/history/origin.md" 'parent_plan: recursive-root-followup-1' || return 1
  assert_contains "$second_child/history/origin.md" 'generation: 2' || return 1
  assert_contains "$second_child/plan.md" 'status: completed' || return 1
  assert_output_contains "$recursive_output" "sessions: 10; input tokens: unavailable; cached input tokens: unavailable; output tokens: unavailable" || return 1

  activate_plan confidence-root || return 1
  if env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=achieved MOCK_RETROSPECTIVE_CONFIDENCE=low \
    MOCK_RETROSPECTIVE_ACHIEVED=2 "$LEMURS" julien confidence-root --retro --no-commit >/dev/null 2>&1; then
    fail "low-confidence achieved audit closed autonomously"
    return 1
  fi
  confidence_review=$(find "$TEST_REPO/.lemurs/plans/confidence-root/reviews" -type f -name '*completion-loop*.md' | sed -n '1p')
  assert_contains "$confidence_review" 'Confidence: `low`' || return 1

  activate_plan inconclusive-root || return 1
  if env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=inconclusive MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=1 MOCK_RETROSPECTIVE_UNCLEAR=1 \
    "$LEMURS" julien inconclusive-root --retro --no-commit >/dev/null 2>&1; then
    fail "inconclusive audit closed autonomously"
    return 1
  fi
  inconclusive_review=$(find "$TEST_REPO/.lemurs/plans/inconclusive-root/reviews" -type f -name '*completion-loop*.md' | sed -n '1p')
  assert_contains "$inconclusive_review" 'verdict is inconclusive' || return 1

  activate_plan default-limit-root || return 1
  limit_state="$TEST_HOME/default-followup-limit-state"
  if env HOME="$TEST_HOME" MOCK_STATE_DIR="$limit_state" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=partially-achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=1 MOCK_RETROSPECTIVE_PARTIAL=1 \
    "$LEMURS" julien default-limit-root --retro --no-commit >/dev/null 2>&1; then
    fail "default follow-up limit did not escalate"
    return 1
  fi
  assert_dir "$TEST_REPO/.lemurs/plans/default-limit-root-followup-3" || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/default-limit-root-followup-4" ] || fail "default follow-up limit created a fourth child" || return 1
  limit_review=$(find "$TEST_REPO/.lemurs/plans/default-limit-root-followup-3/reviews" -type f -name '*completion-loop*.md' | sed -n '1p')
  assert_contains "$limit_review" 'follow-up limit of 3' || return 1
}

test_julien_followup_review_revisions_and_invalid_drafts() {
  new_repo "julien-followup-review"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan revised-root || return 1
  state_dir="$TEST_HOME/revised-state"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$state_dir" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT_SEQUENCE=partially-achieved,achieved \
    MOCK_RETROSPECTIVE_CONFIDENCE_SEQUENCE=high,high \
    MOCK_RETROSPECTIVE_ACHIEVED_SEQUENCE=1,2 MOCK_RETROSPECTIVE_PARTIAL_SEQUENCE=1,0 \
    MOCK_RETROSPECTIVE_MISSED_SEQUENCE=0,0 MOCK_RETROSPECTIVE_UNCLEAR_SEQUENCE=0,0 \
    MOCK_FOLLOWUP_REVIEW_SEQUENCE=revise,approve \
    "$LEMURS" julien revised-root --retro --review-rounds 1 --no-commit >/dev/null || return 1
  creation_dir="$TEST_REPO/.lemurs/plans/revised-root-followup-1/history/creation"
  assert_file "$creation_dir/proposal-1.md" || return 1
  assert_file "$creation_dir/proposal-2.md" || return 1
  assert_file "$creation_dir/review-1.md" || return 1
  assert_file "$creation_dir/review-2.md" || return 1

  activate_plan invalid-root || return 1
  if env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=partially-achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=1 MOCK_RETROSPECTIVE_PARTIAL=1 \
    MOCK_FOLLOWUP_ACTION=invalid MOCK_FOLLOWUP_REVIEW=approve \
    "$LEMURS" julien invalid-root --retro --no-commit >/dev/null 2>&1; then
    fail "invalid follow-up draft was activated"
    return 1
  fi
  invalid_child="$TEST_REPO/.lemurs/plans/invalid-root-followup-1"
  assert_contains "$invalid_child/plan.md" 'status: draft' || return 1
  invalid_review=$(find "$invalid_child/reviews" -type f -name '*completion-loop*.md' | sed -n '1p')
  assert_contains "$invalid_review" 'failed Lemurs plan validation' || return 1
  assert_contains "$invalid_review" 'Follow-up draft:' || return 1

  activate_plan contradictory-root || return 1
  if env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=1 MOCK_RETROSPECTIVE_PARTIAL=1 \
    "$LEMURS" julien contradictory-root --retro --no-commit >/dev/null 2>&1; then
    fail "contradictory autonomous retrospective was accepted"
    return 1
  fi
  assert_contains "$TEST_REPO/.lemurs/plans/contradictory-root/retrospective.md" 'status: draft' || return 1
  [ ! -e "$TEST_REPO/.lemurs/plans/contradictory-root-followup-1" ] || fail "contradictory retrospective created a follow-up" || return 1
}

test_julien_followup_carries_execution_options() {
  new_repo "julien-followup-options"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  activate_plan option-chain-root || return 1
  state_dir="$TEST_HOME/option-chain-state"
  : >"$MOCK_LOG"
  option_output=$(env HOME="$TEST_HOME" MOCK_STATE_DIR="$state_dir" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT_SEQUENCE=partially-achieved,achieved \
    MOCK_RETROSPECTIVE_CONFIDENCE_SEQUENCE=high,high \
    MOCK_RETROSPECTIVE_ACHIEVED_SEQUENCE=1,2 MOCK_RETROSPECTIVE_PARTIAL_SEQUENCE=1,0 \
    MOCK_RETROSPECTIVE_MISSED_SEQUENCE=0,0 MOCK_RETROSPECTIVE_UNCLEAR_SEQUENCE=0,0 \
    MOCK_IMPLEMENT_DIR="$TEST_REPO/implementation" MOCK_PROGRESS=option-chain-progress \
    "$LEMURS" julien option-chain-root --retro --verbose \
    --mort-model mort/chain --mort-reasoning-effort high \
    --maurice-model maurice/chain --maurice-reasoning-effort medium \
    --julien-model julien/chain --julien-reasoning-effort low) || return 1
  assert_output_contains "$option_output" 'option-chain-progress' || return 1
  assert_contains "$MOCK_LOG" 'ARGS=exec --json --model mort/chain -c model_reasoning_effort=high' || return 1
  assert_contains "$MOCK_LOG" 'ARGS=exec --json --model maurice/chain -c model_reasoning_effort=medium' || return 1
  assert_contains "$MOCK_LOG" 'ARGS=exec --json --model julien/chain -c model_reasoning_effort=low --sandbox read-only' || return 1
  commit_count=$(git rev-list --count HEAD) || return 1
  assert_equals "$commit_count" 3 || return 1
  for commit_plan in option-chain-root option-chain-root-followup-1; do
    commit_report=$(find "$TEST_REPO/.lemurs/plans/$commit_plan/runs" -type f -name '*-T001*.md' | sed -n '1p')
    assert_contains "$commit_report" 'Result: `created`' || return 1
  done
  assert_output_contains "$option_output" 'Automatic commit: created' || return 1
  assert_output_contains "$option_output" 'Plan transition: option-chain-root -> option-chain-root-followup-1' || return 1
}

test_julien_initial_planning_cli_validation() {
  new_repo "julien-initial-cli"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  activate_plan existing-initial-name || return 1
  : >"$MOCK_LOG"

  if HOME="$TEST_HOME" "$LEMURS" julien --new missing-prompt --no-commit >/dev/null 2>&1; then
    fail "Julien --new accepted a missing prompt"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" julien --new blank-prompt --prompt $' \n\t ' --no-commit >/dev/null 2>&1; then
    fail "Julien --new accepted a blank prompt"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" julien existing-initial-name --prompt goal --no-commit >/dev/null 2>&1; then
    fail "Julien accepted --prompt without --new"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" julien existing-initial-name --task-complexity low --no-commit >/dev/null 2>&1; then
    fail "Julien accepted --task-complexity without --new"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" julien --new latest-conflict --prompt goal --latest --no-commit >/dev/null 2>&1; then
    fail "Julien accepted --new with --latest"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" julien --new ../unsafe --prompt goal --no-commit >/dev/null 2>&1; then
    fail "Julien accepted an unsafe new-plan name"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" julien --new existing-initial-name --prompt goal --no-commit >/dev/null 2>&1; then
    fail "Julien overwrote an existing plan"
    return 1
  fi
  if HOME="$TEST_HOME" "$LEMURS" julien --new invalid-complexity --prompt goal \
    --task-complexity extreme --no-commit >/dev/null 2>&1; then
    fail "Julien accepted an invalid new-plan task complexity"
    return 1
  fi

  for rejected_plan in missing-prompt blank-prompt latest-conflict invalid-complexity; do
    [ ! -e "$TEST_REPO/.lemurs/plans/$rejected_plan" ] ||
      fail "rejected Julien invocation created $rejected_plan" || return 1
  done
  assert_not_contains "$MOCK_LOG" "PROVIDER=" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "rejected Julien invocation retained the repository lock" || return 1
}

test_julien_initial_planning_success_options_and_retrospective() {
  new_repo "julien-initial-success"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  initial_request=$'Add an exact parser behavior.\nPreserve existing public interfaces and failure messages.\n'
  printf '%s' "$initial_request" >"$TEST_HOME/expected-request"
  : >"$MOCK_LOG"
  initial_output=$(env HOME="$TEST_HOME" MOCK_IMPLEMENT_DIR="$TEST_REPO/implementation" \
    "$LEMURS" julien --new exact-initial --prompt "$initial_request" \
    --task-complexity high --mort-model mort/initial --mort-reasoning-effort high \
    --maurice-model maurice/initial --maurice-reasoning-effort medium \
    --julien-model julien/initial --julien-reasoning-effort low \
    --max-retries 2 --max-blocker-cycles 4 --no-commit --verbose) || return 1
  initial_dir="$TEST_REPO/.lemurs/plans/exact-initial"
  request_file="$initial_dir/history/creation/request.txt"
  assert_contains "$initial_dir/plan.md" 'status: completed' || return 1
  assert_contains "$initial_dir/plan.md" 'task_complexity: high' || return 1
  cmp -s "$TEST_HOME/expected-request" "$request_file" ||
    fail "Julien did not retain the exact prompt bytes" || return 1
  assert_equals "$(file_mode "$request_file")" 444 || return 1
  assert_file "$initial_dir/history/creation/proposal-1.md" || return 1
  assert_file "$initial_dir/history/creation/review-1.md" || return 1
  assert_file "$initial_dir/history/activation.md" || return 1
  assert_contains "$initial_dir/history/creation/record.md" 'Result: `activated`' || return 1
  assert_contains "$initial_dir/history/activation.md" 'status: active' || return 1
  assert_contains "$MOCK_LOG" 'Add an exact parser behavior.' || return 1
  assert_contains "$MOCK_LOG" 'Preserve existing public interfaces and failure messages.' || return 1
  assert_contains "$MOCK_LOG" 'Effective task complexity profile: high' || return 1
  assert_contains "$MOCK_LOG" 'ARGS=exec --json --model maurice/initial -c model_reasoning_effort=medium --sandbox workspace-write' || return 1
  assert_contains "$MOCK_LOG" 'ARGS=exec --json --model julien/initial -c model_reasoning_effort=low --sandbox read-only' || return 1
  assert_contains "$MOCK_LOG" 'ARGS=exec --json --model mort/initial -c model_reasoning_effort=high --sandbox workspace-write' || return 1
  assert_output_contains "$initial_output" 'Initial plan proposal started: exact-initial' || return 1
  assert_output_contains "$initial_output" 'Initial plan review 1/2: exact-initial' || return 1
  assert_output_contains "$initial_output" 'Initial plan activated: exact-initial' || return 1
  assert_output_contains "$initial_output" 'Mort attempt 1/3 for task 1/1' || return 1
  assert_output_contains "$initial_output" 'sessions: 3;' || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "successful initial plan retained the repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/exact-initial" ] ||
    fail "successful initial plan retained its plan lock" || return 1

  retro_output=$(env HOME="$TEST_HOME" MOCK_RETROSPECTIVE_ACTION=complete \
    MOCK_RETROSPECTIVE_VERDICT=achieved MOCK_RETROSPECTIVE_CONFIDENCE=high \
    MOCK_RETROSPECTIVE_ACHIEVED=2 "$LEMURS" julien --new initial-retro \
    --prompt "Deliver and audit the requested behavior." --retro --no-commit) || return 1
  retro_archive=$(find "$TEST_REPO/.lemurs/plans/initial-retro/retrospectives" -type f -name '*.md' | sed -n '1p')
  assert_file "$retro_archive" || return 1
  assert_contains "$retro_archive" 'verdict: achieved' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/initial-retro/plan.md" 'task_complexity: normal' || return 1
  assert_output_contains "$retro_output" 'Retrospective audit started: initial-retro' || return 1
  assert_output_contains "$retro_output" 'Goal achieved: initial-retro' || return 1
  assert_output_contains "$retro_output" 'sessions: 4;' || return 1
}

test_julien_initial_planning_revisions_escalation_and_maurice_handoff() {
  new_repo "julien-initial-revisions"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  revised_state="$TEST_HOME/initial-revised-state"
  env HOME="$TEST_HOME" MOCK_STATE_DIR="$revised_state" \
    MOCK_INITIAL_REVIEW_SEQUENCE=revise,approve "$LEMURS" julien \
    --new revised-initial --prompt "Implement the bounded revised behavior." \
    --review-rounds 1 --no-commit >/dev/null || return 1
  revised_history="$TEST_REPO/.lemurs/plans/revised-initial/history/creation"
  assert_file "$revised_history/proposal-1.md" || return 1
  assert_file "$revised_history/proposal-2.md" || return 1
  assert_file "$revised_history/review-1.md" || return 1
  assert_file "$revised_history/review-2.md" || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/revised-initial/plan.md" 'status: completed' || return 1

  escalation_request=$'Build the retained behavior.\nKeep compatibility evidence explicit.'
  if env HOME="$TEST_HOME" MOCK_INITIAL_REVIEW=revise "$LEMURS" julien \
    --new escalated-initial --prompt "$escalation_request" \
    --review-rounds 0 --no-commit >/dev/null 2>&1; then
    fail "exhausted initial planning review unexpectedly succeeded"
    return 1
  fi
  escalated_dir="$TEST_REPO/.lemurs/plans/escalated-initial"
  assert_contains "$escalated_dir/plan.md" 'status: draft' || return 1
  escalation_report=$(find "$escalated_dir/reviews" -type f -name '*initial-planning*.md' | sed -n '1p')
  assert_file "$escalation_report" || return 1
  assert_contains "$escalation_report" 'review-round limit was exhausted' || return 1
  assert_contains "$escalation_report" 'Run `lemurs maurice escalated-initial`' || return 1
  if find "$escalated_dir/runs" -type f -name '*.md' | grep -q .; then
    fail "Mort launched after initial planning escalation"
    return 1
  fi
  : >"$MOCK_LOG"
  env HOME="$TEST_HOME" MOCK_ACTION=save "$LEMURS" maurice escalated-initial >/dev/null || return 1
  assert_contains "$MOCK_LOG" 'Build the retained behavior.' || return 1
  assert_contains "$MOCK_LOG" 'Keep compatibility evidence explicit.' || return 1
  assert_contains "$MOCK_LOG" '# Julien initial planning review 1' || return 1
  assert_contains "$MOCK_LOG" 'Do not ask the user to restate the original goal.' || return 1

  if env HOME="$TEST_HOME" MOCK_INITIAL_RESULT=blocked \
    MOCK_INITIAL_DETAILS="choose whether compatibility may break" "$LEMURS" julien \
    --new blocked-initial --prompt "Change the behavior within authorized bounds." \
    --no-commit >/dev/null 2>&1; then
    fail "blocked initial planning unexpectedly launched execution"
    return 1
  fi
  blocked_dir="$TEST_REPO/.lemurs/plans/blocked-initial"
  assert_contains "$blocked_dir/plan.md" 'status: draft' || return 1
  blocked_report=$(find "$blocked_dir/reviews" -type f -name '*initial-planning*.md' | sed -n '1p')
  assert_contains "$blocked_report" 'choose whether compatibility may break' || return 1
  assert_contains "$blocked_dir/history/creation/record.md" 'Result: `escalated`' || return 1
}

test_julien_initial_planning_failures_protection_dirty_state_and_locks() {
  new_repo "julien-initial-invalid"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  if env HOME="$TEST_HOME" MOCK_INITIAL_ACTION=invalid "$LEMURS" julien \
    --new invalid-initial --prompt "Replace all scaffold content." --no-commit >/dev/null 2>&1; then
    fail "invalid initial draft was activated"
    return 1
  fi
  invalid_dir="$TEST_REPO/.lemurs/plans/invalid-initial"
  assert_contains "$invalid_dir/plan.md" 'status: draft' || return 1
  invalid_report=$(find "$invalid_dir/reviews" -type f -name '*initial-planning*.md' | sed -n '1p')
  assert_contains "$invalid_report" 'failed Lemurs identity, metadata, schema, task-approach, or active-plan validation' || return 1
  if find "$invalid_dir/runs" -type f -name '*.md' | grep -q .; then
    fail "Mort launched for an invalid initial draft"
    return 1
  fi

  if env HOME="$TEST_HOME" MOCK_INITIAL_EXIT=17 "$LEMURS" julien \
    --new failed-provider-initial --prompt "Plan despite a provider failure." \
    --no-commit >/dev/null 2>&1; then
    fail "failed initial planning provider was accepted"
    return 1
  fi
  provider_dir="$TEST_REPO/.lemurs/plans/failed-provider-initial"
  assert_contains "$provider_dir/plan.md" 'status: draft' || return 1
  provider_report=$(find "$provider_dir/reviews" -type f -name '*initial-planning*.md' | sed -n '1p')
  assert_contains "$provider_report" 'provider session failed with status 17' || return 1

  protected_request=$'Keep these exact bytes.\nDo not permit request mutation.'
  printf '%s' "$protected_request" >"$TEST_HOME/protected-request"
  if env HOME="$TEST_HOME" MOCK_INITIAL_MUTATE_REQUEST=1 "$LEMURS" julien \
    --new request-protected --prompt "$protected_request" --no-commit >/dev/null 2>&1; then
    fail "initial planning request mutation was accepted"
    return 1
  fi
  request_dir="$TEST_REPO/.lemurs/plans/request-protected"
  cmp -s "$TEST_HOME/protected-request" "$request_dir/history/creation/request.txt" ||
    fail "initial planning request mutation was not restored exactly" || return 1
  assert_equals "$(file_mode "$request_dir/history/creation/request.txt")" 444 || return 1

  new_repo "julien-initial-tracked-protection"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  printf '%s\n' protected >protected.txt
  git add protected.txt && git commit -qm "Add protected fixture" || return 1
  if env HOME="$TEST_HOME" MOCK_INITIAL_MUTATE_FILE="$TEST_REPO/protected.txt" \
    "$LEMURS" julien --new tracked-protected --prompt "Do not edit implementation yet." \
    --no-commit >/dev/null 2>&1; then
    fail "tracked mutation during initial planning was accepted"
    return 1
  fi
  tracked_report=$(find "$TEST_REPO/.lemurs/plans/tracked-protected/reviews" -type f -name '*initial-planning*.md' | sed -n '1p')
  assert_contains "$tracked_report" 'unauthorized tracked-worktree, request, or Lemurs control-state change' || return 1
  [ ! -e "$TEST_REPO/.lemurs/.lock" ] || fail "failed tracked-protection run retained repository lock" || return 1
  [ ! -e "$TEST_REPO/.lemurs/.locks/plans/tracked-protected" ] ||
    fail "failed tracked-protection run retained plan lock" || return 1

  new_repo "julien-initial-control-protection"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  printf '%s\n' retained-control >"$TEST_REPO/.lemurs/control-note"
  if env HOME="$TEST_HOME" MOCK_INITIAL_MUTATE_FILE="$TEST_REPO/.lemurs/control-note" \
    "$LEMURS" julien --new control-protected --prompt "Keep unrelated control state unchanged." \
    --no-commit >/dev/null 2>&1; then
    fail "Lemurs control-state mutation during initial planning was accepted"
    return 1
  fi
  control_report=$(find "$TEST_REPO/.lemurs/plans/control-protected/reviews" -type f -name '*initial-planning*.md' | sed -n '1p')
  assert_contains "$control_report" 'unauthorized tracked-worktree, request, or Lemurs control-state change' || return 1

  new_repo "julien-initial-review-protection"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  if env HOME="$TEST_HOME" MOCK_INITIAL_REVIEW_MUTATE=1 "$LEMURS" julien \
    --new review-protected --prompt "Julien must review read-only." --no-commit >/dev/null 2>&1; then
    fail "Julien review mutation was accepted"
    return 1
  fi
  assert_not_contains "$TEST_REPO/.lemurs/plans/review-protected/plan.md" \
    'unauthorized Julien review mutation' || return 1

  new_repo "julien-initial-private-protection"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  private_file="$TEST_REPO/.lemurs/instructions.md"
  printf '%s\n' 'retain private guidance' >"$private_file"
  chmod 600 "$private_file"
  if env HOME="$TEST_HOME" MOCK_PRIVATE_FILE="$private_file" \
    MOCK_PRIVATE_MUTATE_ROLE=maurice-initial "$LEMURS" julien \
    --new private-planning-protected --prompt "Keep private guidance unchanged." \
    --no-commit >/dev/null 2>&1; then
    fail "Maurice initial planning private-guidance mutation was accepted"
    return 1
  fi
  assert_equals "$(sed -n '1p' "$private_file")" 'retain private guidance' || return 1
  assert_equals "$(file_mode "$private_file")" 600 || return 1
  if env HOME="$TEST_HOME" MOCK_PRIVATE_FILE="$private_file" \
    MOCK_PRIVATE_MUTATE_ROLE=julien "$LEMURS" julien \
    --new private-review-protected --prompt "Keep private guidance unchanged during review." \
    --no-commit >/dev/null 2>&1; then
    fail "Julien initial review private-guidance mutation was accepted"
    return 1
  fi
  assert_equals "$(sed -n '1p' "$private_file")" 'retain private guidance' || return 1
  assert_equals "$(file_mode "$private_file")" 600 || return 1

  new_repo "julien-initial-dirty"
  cd "$TEST_REPO" || return 1
  init_repo || return 1
  prepare_commit_repo || return 1
  printf '%s\n' original >dirty.txt
  git add dirty.txt && git commit -qm "Add dirty fixture" || return 1
  printf '%s\n' user-change >>dirty.txt
  : >"$MOCK_LOG"
  if HOME="$TEST_HOME" "$LEMURS" julien --new dirty-rejected \
    --prompt "Respect the clean-worktree rule." >/dev/null 2>&1; then
    fail "commit-enabled initial planning accepted a dirty worktree"
    return 1
  fi
  [ ! -e "$TEST_REPO/.lemurs/plans/dirty-rejected" ] ||
    fail "dirty-worktree rejection created an initial plan" || return 1
  assert_not_contains "$MOCK_LOG" 'PROVIDER=' || return 1
  env HOME="$TEST_HOME" "$LEMURS" julien --new dirty-preserved \
    --prompt "Preserve the user's dirty change." --no-commit >/dev/null || return 1
  assert_contains "$TEST_REPO/dirty.txt" 'user-change' || return 1
  assert_contains "$TEST_REPO/.lemurs/plans/dirty-preserved/plan.md" 'status: completed' || return 1
}

run_test() {
  test_name=$1
  shift
  if [ -n "${TEST_FILTER:-}" ]; then
    case "$test_name" in *"$TEST_FILTER"*) ;; *) return ;; esac
  fi
  printf 'test: %s\n' "$test_name"
  if ( "$@" ); then
    PASS_COUNT=$((PASS_COUNT + 1))
    printf '  ok\n'
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf '  FAIL\n'
  fi
}

run_test "installation and upgrades in paths with spaces" test_install_and_upgrade
run_test "remote test runner rejects unsafe snapshots and publishes only with explicit consent" test_remote_runner_preflight_and_publication
run_test "remote test runner selects the exact dispatch and propagates its result" test_remote_runner_discovery_and_results
run_test "root and command-specific help is detailed, safe, and repository-independent" test_command_specific_help
run_test "initialization and configuration precedence" test_init_and_config_precedence
run_test "repository knowledge initializes safely and appears lazily in existing projects" test_repository_knowledge_initialization_and_lazy_creation
run_test "repository knowledge supports add correction removal and unchanged candidates" test_repository_knowledge_add_correct_remove_and_noop
run_test "repository knowledge retains valid blocked and retry outcomes but rejects malformed sessions" test_repository_knowledge_valid_and_invalid_outcomes
run_test "repository knowledge rejects unsafe candidates and protects concurrent winners" test_repository_knowledge_unsafe_candidates_and_conflicts
run_test "repository knowledge spans direct and autonomous Maurice workflows" test_repository_knowledge_maurice_workflows
run_test "repository knowledge reaches initial planning while Julien reviews remain read-only" test_repository_knowledge_julien_review_and_initial_planning
run_test "repository knowledge is maintained through autonomous follow-up planning" test_repository_knowledge_julien_followup
run_test "Mort model configuration and precedence" test_mort_model_config_and_precedence
run_test "Mort models reach every launch path without affecting Maurice" test_mort_model_launch_paths_and_maurice_isolation
run_test "Mort writable roots are project-local and reach every launch path" test_mort_writable_roots_configuration_and_launch_paths
run_test "Mort provider defaults and model validation" test_mort_model_default_and_validation
run_test "Mort reasoning-effort configuration and precedence" test_mort_reasoning_effort_config_and_precedence
run_test "Mort reasoning effort reaches every launch path and preserves defaults" test_mort_reasoning_effort_launch_paths_and_defaults
run_test "Mort reasoning-effort validation and help" test_mort_reasoning_effort_validation_and_help
run_test "unsafe names and non-interactive selectors" test_unsafe_names_and_noninteractive_selector
run_test "restart-plan archives immutable executions and resets current task state" test_restart_plan_archives_and_resets_executions
run_test "restart-plan preserves follow-up lineage and archived retrospective sources" test_restart_plan_preserves_followup_lineage
run_test "restart-plan respects repository execution locks" test_restart_plan_respects_execution_lock
run_test "confirmed, cancelled, and latest plan deletion" test_delete_plans
run_test "Maurice activation and repository instructions" test_maurice_activation_and_instruction_order
run_test "private repository guidance is idempotent, ordered, shared by every role, and protected" test_private_instructions_prompts_and_protection
run_test "interactive private repository guidance changes require post-session confirmation" test_interactive_private_instructions_confirmation
run_test "autonomous roles always restore private repository guidance changes" test_autonomous_private_instructions_restoration
run_test "task headers are explicit and malformed headings remain drafts" test_task_header_contract_and_activation_validation
run_test "schema-2 approaches validate and reach direct Mort and Julien prompts" test_schema2_approach_contract_and_execution_prompts
run_test "current-contract cutoff rejects old plans before mutation or provider launch" test_current_contract_rejections_before_execution
run_test "autonomous recovery preserves the current contract and hands decisions to Maurice" test_recovery_current_contract_and_maurice_handoff
run_test "Claude Maurice uses Auto permissions and hidden guidance without a synthetic prompt" test_claude_starts_maurice_without_synthetic_prompt
run_test "JSONL decoder handles Codex nested and Claude fixtures" test_jsonl_decoder_provider_fixtures
run_test "Codex nested autonomous sessions normalize transcript, contract, and usage" test_codex_nested_autonomous_session_normalization
run_test "autonomous providers prevent macOS idle sleep and launch directly elsewhere" test_autonomous_provider_idle_sleep_prevention
run_test "Maurice hands explicit plan deletion requests back to Lemurs" test_maurice_plan_deletion_request
run_test "Mort task ordering, retained reports, and completion" test_mort_order_reports_and_completion
run_test "lifecycle telemetry groups numbers and omits only unavailable context" test_lifecycle_telemetry_readability
run_test "Mort repository learnings are required and persist across direct and Julien outcomes" test_mort_repository_learnings_contract_and_reports
run_test "--one-task composes with Mort execution options" test_mort_one_task_composes_with_execution_options
run_test "Mort commits successful tasks by default and --no-commit opts out" test_mort_default_commits_and_opt_out
run_test "Mort resumes retained commit-enabled retry and blocker work" test_mort_resumes_retained_commit_work
run_test "Mort automatic commits retain non-attempts and survive Git failures" test_mort_commit_nonattempts_and_failures
run_test "--latest uses updated timestamps" test_latest_uses_updated_time
run_test "created metadata is initialized and remains immutable" test_created_metadata_is_immutable
run_test "Maurice task-complexity profiles validate and persist through the plan lifecycle" test_task_complexity_profiles_and_lifecycle
run_test "lowering task complexity narrows unfinished work and preserves completed tasks" test_task_complexity_lowering_preserves_completed_tasks
run_test "Julien recovery preserves and enforces approved task complexity" test_task_complexity_julien_recovery
run_test "plan listing orders, filters, and validates arguments" test_list_plans_order_filters_and_errors
run_test "blockers stop execution and Maurice recovers" test_blocker_and_maurice_recovery
run_test "later blockers and retries stop whole-plan execution" test_mort_stops_on_later_blocker_and_retry
run_test "autonomous Mort retries pending attempts and enforces per-task limits" test_mort_autonomous_retries_and_limits
run_test "standalone and Julien retries hand off reports and worktree state" test_mort_retry_prompt_handoffs
run_test "malformed output and interruptions remain pending" test_retry_malformed_and_interruption
run_test "interactive Mort confirmation" test_interactive_confirmation
run_test "removed execution options are unknown and standalone follow validates arguments" test_removed_execution_options_and_follow_validation
run_test "Mort follow streams sequential autonomous runs continuously" test_mort_follow_streams_continuously
run_test "Follow concise suppresses provider transcript" test_follow_concise_suppresses_transcript
run_test "Ctrl-C stops Mort follow and its tail child" test_mort_follow_ctrl_c_cleanup
run_test "Mort follow spans every Mort portion of a Julien recovery" test_mort_follow_spans_julien_recovery
run_test "Julien-first followers replay and follow nested Mort output" test_julien_first_follow_replays_nested_mort
run_test "completed tasks are immutable during revision" test_revision_preserves_completed_tasks
run_test "Maurice uses one in-session approval and normalizes retained revisions" test_revision_candidates_and_single_approval
run_test "Julien completes directly, retries, and enforces retry limits" test_julien_direct_completion_retries_and_limits
run_test "Julien commits only eventual successful Mort attempts" test_julien_commit_workflows
run_test "Julien automatic commit failures stream identically to followers" test_julien_commit_failures_reach_followers
run_test "Julien recovers blockers through one Maurice review response" test_julien_blocker_recovery_and_review_round
run_test "Julien escalates decisions and enforces recovery limits" test_julien_escalation_and_existing_blocker
run_test "Julien rejects repeated blockers and retains provider failures" test_julien_repeated_blocker_and_provider_failures
run_test "Julien role configuration, provider overrides, and latest selection" test_julien_role_configuration_and_overrides
run_test "Mort permits different-plan Maurice and cleans repository and plan locks" test_mort_allows_different_plan_maurice
run_test "Julien permits different-plan Maurice throughout blocker recovery" test_julien_allows_different_plan_maurice_during_recovery
run_test "Maurice meetings lock only their target plans" test_maurice_meetings_lock_only_their_plan
run_test "directory lock rejects concurrent changes" test_lock_rejects_concurrent_change
run_test "retrospective selection, option conflicts, overrides, chooser, and evidence-first prompt" test_retrospective_selection_options_and_prompt
run_test "retrospectives inventory repository friction without crossing the selected execution verdict boundary" test_retrospective_repository_friction_inventory_and_guidance
run_test "Mort report consumers reject missing identity, outcome, telemetry, and learnings" test_mort_report_current_contract_rejections
run_test "retrospective drafts, verdicts, validation, and immutable collision-safe archives" test_retrospective_drafts_verdicts_and_archives
run_test "retrospective restores plans, preserves unexpected changes, and holds both locks" test_retrospective_immutability_changes_and_locks
run_test "Maurice follow-up selects completed parents and inherits or overrides task complexity" test_maurice_followup_selection_complexity_and_prompt
run_test "Maurice follow-up records siblings and causal children and resumes drafts" test_maurice_followup_lineage_activation_and_resumption
run_test "Maurice follow-up validates retrospective evidence and protects origin metadata" test_maurice_followup_source_and_origin_protection
run_test "promoted follow-up lineage requires current retrospective bodies" test_followup_lineage_requires_current_retrospective_contract
run_test "Maurice and Julien reject malformed or broken follow-up lineage" test_followup_lineage_rejects_malformed_and_missing_ancestors
run_test "Maurice follow-up holds family locks without taking the repository lock" test_maurice_followup_family_locks_and_cleanup
run_test "activation, Maurice, Julien, escalation, and completion history stays connected" test_connected_revision_and_completion_history
run_test "completion commits, later drift, and current retrospective evidence are explicit" test_completion_commits_drift_and_current_retrospective
run_test "Julien autonomous retrospective closes achieved goals and validates follow-up options" test_julien_autonomous_retrospective_achieved_and_options
run_test "Julien creates collision-safe reviewed follow-ups with lineage and activation history" test_julien_followup_creation_activation_and_lineage
run_test "Julien recursively audits follow-ups and enforces confidence and verdict gates" test_julien_recursive_followups_and_evidence_gate
run_test "Julien follow-up creation supports bounded revisions and retains invalid drafts" test_julien_followup_review_revisions_and_invalid_drafts
run_test "Julien carries commit, model, reasoning, and verbose options across follow-ups" test_julien_followup_carries_execution_options
run_test "Julien initial planning validates CLI authority before provider launch" test_julien_initial_planning_cli_validation
run_test "Julien initial planning retains exact prompts and carries execution and retrospective options" test_julien_initial_planning_success_options_and_retrospective
run_test "Julien initial planning supports bounded revisions, escalation, and Maurice handoff" test_julien_initial_planning_revisions_escalation_and_maurice_handoff
run_test "Julien initial planning protects state, retains failures, enforces dirty rules, and cleans locks" test_julien_initial_planning_failures_protection_dirty_state_and_locks

printf '\n%s passed; %s failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
