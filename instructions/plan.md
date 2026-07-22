# Lemurs plan format contract (schema 1)

Plans are concise Markdown with YAML-like frontmatter. Schema `lemurs: 1` must remain readable. The machine-readable field names, plan statuses, and task headers below override conflicting repository guidance.

```markdown
---
lemurs: 1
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
- Done when: Success and expected failures work through the service layer.
- Verify: Run the authentication service tests.
```

Persistent plan statuses are `draft`, `active`, and `completed`. During a Maurice meeting only, `delete-requested` is allowed as a transient control signal after the user explicitly asks to delete the current plan; Lemurs must never retain that status. Task statuses are `pending`, `done`, and `blocked`. Drafts may contain `## Open Questions`; active plans may not.

`task_complexity` is Lemurs-owned metadata with one of three values: `low`, `normal`, or `high`. It is a per-plan upper bound on implementation-task size and is independent of provider models and reasoning effort. New plans default to `normal`. Legacy schema-1 plans without the field remain valid and behave as `normal`; do not add the field merely while executing them. Maurice must preserve the supplied field exactly, including its absence on a legacy plan, unless Lemurs has already applied a user-requested profile change to the living candidate. Autonomous recovery must preserve the approved active plan's exact field.

For an active plan, `revision.md` is a candidate and normally remains in `draft` status. Interactive Maurice may set it to `active` only after user approval in the meeting. Autonomous Maurice leaves it as `draft`; a structured Julien approval authorizes Lemurs to activate, validate, and apply it. This candidate status does not change persistent schema 1.

New plans have a `created` UTC timestamp that is immutable and an `updated` UTC timestamp that changes with accepted plan-state updates. Preserve `created` exactly during Maurice revisions and Mort execution. Legacy plans without `created` remain valid and must not gain one during an update.

Acceptance criteria describe observable behavior or preserved engineering outcomes. Scope is brief and always includes both an `Includes` and an `Excludes` item. Decisions include rationale or a “do not” constraint only when it prevents likely drift.

Tasks are cohesive objectives, not file inventories or arbitrary layer splits. Each task has non-empty `Change`, `Done when`, and `Verify` items. File order is execution order. Task IDs remain stable. Completed task headers and bodies are immutable.
