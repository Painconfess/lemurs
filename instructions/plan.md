# Lemurs plan format contract (schema 2)

Plans are concise Markdown with YAML-like frontmatter. Lemurs 2.0 accepts only the current schema `lemurs: 2` contract. Older plans are unsupported and are not migrated or rewritten automatically. The machine-readable field names, plan statuses, and task headers below override conflicting repository guidance.

```markdown
---
lemurs: 2
name: email-registration
status: active
task_complexity: normal
created: 2026-07-17T10:00:00Z
updated: 2026-07-17T10:30:00Z
---

# Email registration

## Goal
Add the first account-creation path to the mobile application.

## Acceptance Criteria
- As a mobile application user, I can register with my email and password.
- Existing sign-in behavior remains unchanged.

## Scope
- Includes: registration UI, backend integration, validation, and tests.
- Excludes: social login, email verification, and password reset.

## Decisions
- Reuse the existing authentication client.

## Tasks

### T001 [pending] Add the registration service operation
- Change: Add the service contract and expected error mapping.
- Approach:
  - Extend the existing authentication client contract, then connect the registration service to its result types.
  - Preserve sign-in behavior, map expected remote failures at the service boundary, and cover success and failure paths in the service tests.
- Done when: Success and expected failures work through the service layer.
- Verify: Run the authentication service tests.
```

Persistent plan statuses are `draft`, `active`, and `completed`. During a Maurice meeting only, `delete-requested` is allowed as a transient control signal after the user explicitly asks to delete the current plan; Lemurs must never retain that status. Task statuses are `pending`, `review`, `done`, and `blocked`. Mort moves successful work to `review`; only Julien approval moves it to `done`. Drafts may contain `## Open Questions`; active plans may not.

Every task header must use exactly `### TNNN [pending|review|done|blocked] Title`: `NNN` is exactly three digits and `Title` is non-empty. Task headers may appear only beneath `## Tasks` and must appear in execution order. Level-three headings are reserved for task headers, so every other `###` heading is invalid; express task detail with fields, nested bullets, or lower-level headings instead.

`task_complexity` is required Lemurs-owned metadata with one of three values: `low`, `normal`, or `high`. It is a per-plan upper bound on implementation-task size and is independent of provider models and reasoning effort. New plans default to `normal`. Maurice and autonomous review-driven replanning must preserve the approved value unless Lemurs has already applied a user-requested profile change to the living candidate.

For an active plan, `revision.md` is a schema-2 candidate and normally remains in `draft` status. Interactive Maurice may set it to `active` only after user approval in the meeting. Autonomous Maurice leaves it as `draft`; a structured Julien approval authorizes Lemurs to activate, validate, and apply it.

Every plan has a required `created` UTC timestamp that is immutable and a required `updated` UTC timestamp that changes with accepted plan-state updates. Preserve `created` exactly during Maurice revisions and Mort execution.

Lemurs may restart an approved active or completed plan outside a Maurice meeting. A restart archives the replaced live execution under `executions/N/`, resets every task in the new live `plan.md`, including review tasks, to pending, and creates a fresh activation snapshot. Archived executions are read-only evidence, never living plan candidates. Do not edit them or use their task states, reports, reviews, revisions, or retrospectives as current execution state. Immutable `history/origin.md` may remain live because follow-up lineage is plan identity across executions.

Acceptance criteria describe observable behavior or preserved engineering outcomes. Scope is brief and always includes both an `Includes` and an `Excludes` item. Decisions include rationale or a “do not” constraint only when it prevents likely drift.

Tasks are cohesive objectives, not file inventories or arbitrary layer splits. Each task has non-empty `Change`, `Done when`, and `Verify` items. Every task, including a completed task, also has an `Approach` field with at least one non-empty nested list item. The approach identifies relevant components or interfaces and the implementation sequence, and records material data-flow, failure, compatibility, preservation, and testing details. Keep it concise and concrete rather than producing an exhaustive file inventory or line-level edit script.

Plan-level `Decisions` record choices shared across tasks. A task's `Approach` records how that specific objective will be implemented. File order is execution order. Task IDs remain stable, and completed task headers and bodies are immutable.
