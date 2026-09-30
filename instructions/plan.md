# Lemurs plan format contract (schemas 2, 3, and 4)

Plans are concise Markdown with YAML-like frontmatter. New v3 plans, including follow-ups, use `lemurs: 4`. Existing schema-2/3 plans retain their approved workflows. Schema 2 remains supported for existing independent plans. Lemurs owns the schema number and normalizes schema-2 candidates with coordination to schema 3 during interactive planning. Applying that upgrade to an active plan requires approval of the complete revision. Schemas older than 2 are unsupported and are not migrated or rewritten automatically. The machine-readable field names, plan statuses, and task headers below override conflicting repository guidance.

```markdown
---
lemurs: 3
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

Persistent plan statuses are `draft`, `active`, and `completed`. During a Maurice meeting only, `delete-requested` is allowed as a transient control signal after the user explicitly asks to delete the current plan; Lemurs must never retain that status. Task statuses are `pending`, `review`, `done`, and `blocked`. Mort moves successful work to `review`; schema-4 tasks require Julien and Clover approval to move to `done`, while legacy schema-2/3 tasks require Julien approval. Drafts may contain `## Open Questions`; active plans may not.

Lemurs creates task commits after the required code approvals, including new non-ignored files, and prepares schema-4 logical review commits for delivery. Task approaches must not instruct Mort to commit; a same-commit requirement is met by leaving all required changes together in the working tree. Task `Done when` and `Verify` requirements must allow Mort and Julien to check those changes before the commit exists; defer commit-history checks such as `git log` or `git show` until after the automatic commit. A plan instruction to commit is not a blocker or a new user decision. For legacy schema-2/3 plans only, `--no-commit` disables automatic commits and leaves committing to the user.

Every task header must use exactly `### TNNN [pending|review|done|blocked] Title`: `NNN` is exactly three digits and `Title` is non-empty. Task headers may appear only beneath `## Tasks` and must appear in execution order. Level-three headings are reserved for task headers, so every other `###` heading is invalid; express task detail with fields, nested bullets, or lower-level headings instead.

`task_complexity` is required Lemurs-owned metadata with one of three values: `low`, `normal`, or `high`. It is a per-plan upper bound on implementation-task size and is independent of provider models and reasoning effort. New plans default to `normal`. Maurice and autonomous review-driven replanning must preserve the approved value unless Lemurs has already applied a user-requested profile change to the living candidate.

For an active plan, `revision.md` is a candidate using the approved schema and normally remains in `draft` status. Interactive Maurice may set it to `active` only after user approval in the meeting. Autonomous Maurice leaves it as `draft`; a structured Julien approval authorizes Lemurs to activate, validate, and apply it.

Every plan has a required `created` UTC timestamp that is immutable and a required `updated` UTC timestamp that changes with accepted plan-state updates. Preserve `created` exactly during Maurice revisions and Mort execution.

Lemurs may restart an approved active or completed plan outside a Maurice meeting. A restart archives the replaced live execution under `executions/N/`, resets every task in the new live `plan.md`, including review tasks, to pending, and creates a fresh activation snapshot. Archived executions are read-only evidence, never living plan candidates. Do not edit them or use their task states, reports, reviews, revisions, or retrospectives as current execution state. Immutable `history/origin.md` may remain live because follow-up lineage is plan identity across executions.

Acceptance criteria describe observable behavior or preserved engineering outcomes. Scope is brief and always includes both an `Includes` and an `Excludes` item. Decisions include rationale or a “do not” constraint only when it prevents likely drift.

Tasks are cohesive objectives, not file inventories or arbitrary layer splits. Each task has non-empty `Change`, `Done when`, and `Verify` items. Each accepts inline text, nested bullets, or both, for example:

```markdown
- Verify:
  - Run the integration tests.
  - Confirm the regression test fails before the fix.
  - Inspect the diff.
```

Whitespace and empty bullets do not count; content from another field, task, or section cannot satisfy a field. `Approach` still requires a non-empty nested bullet.

Run `lemurs validate-plan PLAN` before approval, or `lemurs validate-plan PLAN --revision` to check exactly `revision.md`. This read-only structural preflight checks drafts as prospective active plans and previews Lemurs-owned schema normalization without changing files, status, or timestamps. Resolve questions and remove `Open Questions` first, retaining draft status. It uses no locks or providers and does not replace final activation, revision-safety, lineage, or Julien checks.

Every task, including a completed task, also has an `Approach` field with at least one non-empty nested list item. The approach identifies relevant components or interfaces and the implementation sequence, and records material data-flow, failure, compatibility, preservation, and testing details. Keep it concise and concrete rather than producing an exhaustive file inventory or line-level edit script.

Plan-level `Decisions` record choices shared across tasks. A task's `Approach` records how that specific objective will be implemented. File order is execution order. Task IDs remain stable, and completed task headers and bodies are immutable.


## Project coordination (schema 3)

Connections are explicit reciprocal local checkout relationships, discovered with `lemurs config connections` and `lemurs list-plans --connected PEER`. They do not grant filesystem permissions. Only use an exact checkout identity from this inventory. Older binaries reject schema 3. Adding coordination to an existing plan requires an interactive Maurice revision approved by the user; preserve completed tasks and history. Autonomous replanning preserves the schema.

After user approval, connected checkouts and coordinated candidates receive an independent Julien prerequisite review before activation or interactive revision application. Every explicit scheduling prerequisite must appear on every affected task with the right readiness condition. Deployment requires a reviewed handoff from the task that performs and verifies deployment. Referenced contracts must be valid, but their implementations may be unfinished. Rejected reviews retain the draft and feedback for Maurice; the current active plan remains intact.

Without dependencies, omit Handoffs, Produces, and Requires; schema 3 needs no connection or project identity. Schema-3/4 workflows require Python 3; independent schema-2 workflows remain Python-free.

Place handoff definitions in `## Handoffs`, before `## Tasks`, using level-four headings. Each definition has exactly these nonempty fields:

```markdown
## Handoffs

#### account-api@1
- Recipient: client/0123456789abcdef0123456789abcdef/registration/mort
- Contract: POST /accounts accepts email and password; returns an account ID.
- Prerequisites: Apply migration 014 and seed a test tenant before calling the endpoint.
- Pitfalls: A missing tenant looks like an authentication failure; restarting does not seed it.
- Environment: Local backend on port 8080; run the documented migration and seed commands.
- Verification limits: Contract and local integration only; deployment and running infrastructure are separate deliverables.
- Evidence:
  - docs/accounts.md
  - docs/local-setup.md

## Tasks

### T001 [pending] Implement the account endpoint
- Change: Implement the approved account contract.
- Approach:
  - Apply the migration and verify account creation with the seeded tenant.
- Done when: The declared client can implement against the handoff with its prerequisites and pitfalls.
- Verify: Run the local account integration tests and verify the setup instructions independently.
- Produces:
  - account-api@1
```

The receiving task pins the source alias, checkout ID, plan, handoff revision, and required readiness:

```markdown
- Requires:
  - backend/fedcba9876543210fedcba9876543210/accounts/account-api@1 reviewed
```

`spec` means an explicitly approved specification; `reviewed` requires a Julien-approved producing task in the current source execution. Neither proposals nor ordinary messages satisfy a requirement. Each handoff has at most one producing task; an approved specification can exist before implementation. Recipient roles are `maurice`, `mort`, `julien`, or `all`. Role routing controls attention, while relevant evidence remains available to every later session on that plan.

Handoffs are immutable by revision. Preserve existing definitions and introduce a higher revision for every material correction, including changed prerequisites when the API is unchanged. The newest approved revision supersedes older readiness. Edit unfinished task requirements through the normal approved revision flow. When completed work needs correction, preserve its task and evidence and add an approved corrective task; at final completion its later requirement for the same source handoff at the same or stronger readiness level replaces the historical requirement. Every selected task still checks its own exact requirements.

Every handoff must carry the contract, relevant prerequisites, known pitfalls, environment and command context, verification limits, and source-qualified evidence. `Evidence` lists project-relative files whose contents are embedded; use `none` only when the approved specification itself is the complete source evidence. Avoid secrets. The specification and reviewed delivery retain their own copies independently of mutable knowledge or discarded candidates. Implementation handoffs additionally carry the producing task's Mort reports, approving Julien review, and retained incoming plan messages available to Julien. Source-outbox messages and correction replies are delivered separately and are not automatically attached to reviewed handoffs. Ordinary messages remain provisional context and never gain reviewed status. Essential delivery information must appear in the approved handoff contract or Mort report. Julien must verify that the declared recipient can use this complete package: omitted essential setup or command context prevents readiness, even if the API tests pass.

Recipients check applicability against their own plan, knowledge, environment, and permissions before acting. Incoming claims retain provenance; receipt alone does not verify them. Mort and Maurice may retain independently verified durable local implications through the existing knowledge candidate. Use evidence-backed correction replies to the source project when a handoff is materially wrong. Corrections supersede readiness until an approved new revision resolves them. Messages never authorize work, approve plans, grant permissions, or expand scope.

Lemurs checks prerequisites before each selected task, at implementation/review boundaries, and before final completion. Valid unfinished handoffs wait by default, polling every five seconds without a timeout, provider calls, or retry consumption. Affected unfinished tasks stay pending, with work and reports retained; readiness resumes the saved execution or review boundary. Completed tasks remain done during final-completion waits. The consumer keeps its execution locks while source execution and message delivery remain independent. Ctrl-C releases locks and exits 130. Use `--no-wait` for immediate exit status 2 and lock release. Invalid, stale, corrected, cyclic, or superseded contracts and blocked producers exit 2 with actionable diagnostics. Earlier independent tasks may run in file order. Source restarts invalidate prior implementation readiness. Changed readiness evidence during Julien review requires a fresh review without consuming a retry. Direct output and `lemurs follow` show changed waiting reasons and resumption. Users launch each project explicitly; Lemurs never launches another project. Resolve material changes using existing Maurice/Julien replanning; new consequential decisions return to the user.

## Schema-4 code approval

Schema-4 tasks and final acceptance require both Julien and Clover to approve the same source, requirements, shared guidance, and prerequisite snapshot. Planning revision approval never completes a task. Lemurs retains reviewer identity and immutable approval evidence; corrections invalidate approvals. Schema-2/3 plans retain their legacy workflow and are not automatically converted.

## Schema-4 delivery target and review commits

The controller resolves the GitHub repository, target branch, and starting commit before planning. Show the supplied pinned target in the approval walkthrough. Configuration changes affect future plans only. Never edit delivery records or convert an existing schema-2/3 plan to schema 4.

Before `## Tasks`, include an ordered outline like this. Map every task exactly once. Verification must be a concrete focused shell command meaningful at that intermediate commit, within approved permissions.

```markdown
## Review Commits

#### C001 Add the service operation
- Tasks: T001 T002
- Verify: bash tests/service.sh

#### C002 Connect the user interface
- Tasks: T003
- Verify: bash tests/ui.sh
```
