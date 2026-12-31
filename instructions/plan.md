# Lemurs plan format contract (schema 5)

Plans are concise Markdown with YAML-like frontmatter. Only `lemurs: 5` is supported, including revisions, ancestors, and handoff sources. Lemurs owns the schema number. Unsupported plans are left untouched; ongoing work needs a new plan. Keep the old plan as reference, include completed work in the new plan’s pinned starting commit, and ask Maurice to plan only the remaining work; never relabel an old schema. The machine-readable field names, plan statuses, and task headers below override conflicting repository guidance.

```markdown
---
lemurs: 5
name: email-registration
status: active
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

## Review Commits

#### C001 Add the registration service operation
- Tasks: T001 T002
- Verify: npm test -- auth-service

## Tasks

### T001 [pending] Specify registration service behavior
- TDD: tests
- Change: Cover successful registration and expected remote errors through the public client interface.
- Approach:
  - Add behavioral tests, plus the unimplemented client declaration needed to exercise the missing operation.
- Done when: Assertions fail because registration behavior is missing, rather than because tooling or imports fail.
- Verify: Run `npm test -- auth-service` and record the intended assertion failures.

### T002 [pending] Add the registration service operation
- TDD: implementation T001
- Change: Add the service contract and expected error mapping.
- Approach:
  - Extend the existing authentication client contract, then connect the registration service to its result types.
  - Preserve sign-in behavior, map expected remote failures at the service boundary, and make the approved success and failure tests pass.
- Done when: Success and expected failures work through the service layer.
- Verify: Run the authentication service tests.
```

Persistent plan statuses are `draft`, `active`, and `completed`. During a Maurice meeting only, `delete-requested` is allowed as a transient control signal after the user explicitly asks to delete the current plan; Lemurs must never retain that status. Task statuses are `pending`, `review`, `done`, and `blocked`. Mort moves successful work to `review`; tasks require Julien and Clover approval to move to `done`. Drafts may contain `## Open Questions`; active plans may not.

Lemurs creates task commits after the required code approvals, including new non-ignored files, and prepares schema-5 logical review commits for delivery. Task approaches must not instruct Mort to commit; a same-commit requirement is met by leaving all required changes together in the working tree. Task `Done when` and `Verify` requirements must allow Mort and Julien to check those changes before the commit exists; defer commit-history checks such as `git log` or `git show` until after the automatic commit. A plan instruction to commit is not a blocker or a new user decision.

Every task header must use exactly `### TNNN [pending|review|done|blocked] Title`: `NNN` is exactly three digits and `Title` is non-empty. Task headers may appear only beneath `## Tasks` and must appear in execution order. Level-three headings are reserved for task headers, so every other `###` heading is invalid; express task detail with fields, nested bullets, or lower-level headings instead.

Existing `task_complexity` fields are ignored. New plans omit them.

For an active plan, `revision.md` is a candidate using the approved schema and normally remains in `draft` status. Interactive Maurice may set it to `active` only after user approval in the meeting. Autonomous Maurice leaves it as `draft`; a structured Julien approval authorizes Lemurs to activate, validate, and apply it.

Every plan has a required `created` UTC timestamp that is immutable and a required `updated` UTC timestamp that changes with accepted plan-state updates. Preserve `created` exactly during Maurice revisions and Mort execution.

Lemurs may restart an approved active or completed plan outside a Maurice meeting. A restart archives the replaced live execution under `executions/N/`, resets every task in the new live `plan.md`, including review tasks, to pending, and creates a fresh activation snapshot. Archived executions are read-only evidence, never living plan candidates. Do not edit them or use their task states, reports, reviews, revisions, or retrospectives as current execution state. Immutable `history/origin.md` may remain live because follow-up lineage is plan identity across executions.

Acceptance criteria describe observable behavior or preserved engineering outcomes. Scope is brief and always includes both an `Includes` and an `Excludes` item. Decisions include rationale or a “do not” constraint only when it prevents likely drift.

Each task has one cohesive objective feasible in one fresh Mort session, with limited interacting mechanisms and a bounded regression surface. Avoid file inventories or arbitrary layer splits. Each task has non-empty `Change`, `Done when`, and `Verify` items. Each accepts inline text, nested bullets, or both, for example:

```markdown
- Verify:
  - Run the integration tests.
  - Confirm the regression test fails before the fix.
  - Inspect the diff.
```

Whitespace and empty bullets do not count; content from another field, task, or section cannot satisfy a field. `Approach` still requires a non-empty nested bullet.

Run `lemurs validate-plan PLAN` before approval, or `lemurs validate-plan PLAN --revision` to check exactly `revision.md`. This read-only structural preflight checks drafts as prospective active plans without changing files, status, or timestamps. Resolve questions and remove `Open Questions` first, retaining draft status. With `--revision` it also checks revision safety against the current plan. It uses no locks or providers and does not replace final activation, revision-safety, lineage, or Julien checks.

Every task, including a completed task, also has an `Approach` field with at least one non-empty nested list item. The approach identifies relevant components or interfaces and the implementation sequence, and records material data-flow, failure, compatibility, preservation, and testing details. Keep it concise and concrete rather than producing an exhaustive file inventory or line-level edit script.

Plan-level `Decisions` record choices shared across tasks. A task's `Approach` records how that specific objective will be implemented. File order is execution order. Task IDs remain stable, and completed task headers and bodies are immutable. A revision never removes or renumbers a task: retire unwanted unfinished work as a `pending` `Make no change: <reason>` no-op that keeps its ID, position, `TDD` field, and Review Commits group.


## Project coordination

Connections are explicit reciprocal local checkout relationships, discovered with `lemurs config connections` and `lemurs list-plans --connected PEER --all`. They do not grant filesystem permissions. Only use an exact checkout identity from this inventory. Adding coordination to an existing plan requires an interactive Maurice revision approved by the user; preserve completed tasks and history. Autonomous replanning preserves the schema.

After user approval, connected checkouts and coordinated candidates receive an independent Julien prerequisite review before activation or interactive revision application. Every explicit scheduling prerequisite must appear on every affected task with the right readiness condition. Deployment requires a reviewed handoff from the task that performs and verifies deployment. Referenced contracts must be valid, but their implementations may be unfinished. Rejected reviews retain the draft and feedback for Maurice; the current active plan remains intact.

Without dependencies, omit Handoffs, Produces, and Requires; standalone plans need no connection or project identity. All plan workflows require Python 3.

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

### T002 [pending] Implement the account endpoint
- TDD: implementation T001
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

Lemurs checks prerequisites before each selected task, at implementation/review boundaries, and before final completion. Valid unfinished handoffs wait by default, polling every five seconds without a timeout, provider calls, or retry consumption. Affected unfinished tasks stay pending, with work and reports retained; readiness resumes the saved execution or review boundary. Completed tasks remain done during final-completion waits. The consumer keeps its execution locks while source execution and message delivery remain independent. Ctrl-C releases locks and exits 130. Blocked work at or before a producer waits while the same live process owns both the source repository and exact source-plan execution locks, including automatic Julien/Maurice recovery. A remaining blocker exits 2 after that source execution stops. Resumption still requires the validated reviewed handoff. Invalid, stale, corrected, cyclic, or superseded contracts exit 2 with actionable diagnostics. Earlier independent tasks may run in file order. Source restarts invalidate prior implementation readiness. Changed readiness evidence during Julien review requires a fresh review without consuming a retry. Direct output and `lemurs follow` show changed waiting reasons and resumption. Users launch each project explicitly; Lemurs never launches another project. Resolve material changes using existing Maurice/Julien replanning; new consequential decisions return to the user.

## Code approval

Schema-5 tasks and final acceptance require both Julien and Clover to approve the same source, requirements, shared guidance, and prerequisite snapshot. Planning revision approval never completes a task. Lemurs retains reviewer identity and immutable approval evidence; corrections invalidate approvals.

## Delivery target and review commits

The controller resolves the GitHub repository, target branch, and starting commit before planning. Show the supplied pinned target in the approval walkthrough. Configuration changes affect future plans only. Never edit delivery records or change a plan’s schema.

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

## Reviewed tests-first development (schema 5)

Standalone, follow-up, and PR-feedback plans all use schema 5.

Every task requires exactly one inline field: `TDD: tests`, `TDD: implementation T001`, `TDD: correction T002`, `TDD: combined`, or `TDD: exception` (written as `- TDD: ...`). A combined task stands alone: for a small behavior fix it writes the tests and the implementation together, records the tests' intended failure before the implementation as its red checkpoint, and then passes them; Julien approves it only with that checkpoint. Pair every tests task with exactly one implementation referencing it. Keep the pair adjacent in execution order, except for corrections immediately before that implementation. Map tests, implementation, and all corrections to the same Review Commits group. Completed tasks, their grouping, and their pairing remain immutable.

Size tasks by surface or area, not one per correction or finding: batch small related corrections on one surface into one task, and keep each task to one surface and roughly a few hundred changed lines. Use tests-first pairs for real logic, `TDD: combined` for small behavior fixes, and `TDD: exception` for pure copy and style changes. Correction plans follow the same rules.

Tests, corrections, and combined tasks specify concrete verification commands in Verify and the intended behavioral assertion failure in Done when. Tests may add only tests and explicitly planned declarations or unimplemented stubs required to exercise behavior. Exceptions need Maurice's rationale in Approach and concrete alternative verification. Each behavior runs tests → Julien and Clover → implementation → Julien and Clover. Initial test commits are reviewed red checkpoints; logical delivery commits combine them with implementation and pass the group's verification.

Incorrect approved tests require a separate correction task inserted through an approved Maurice revision. The target must be a started, unfinished implementation. Preserve unfinished production work. Corrections cannot produce handoffs. Julien verifies corrections in the supplied detached checkout of the implementation's starting commit with only approved prior corrections and the current correction delta applied. Never import unfinished production code to resolve conflicts or prerequisites.

Both reviewers must approve corrections. Lemurs then marks them done with a deferred-commit owner; it neither stages nor commits. Resume the owner with corrected tests and retained evidence. Its approved implementation commit includes all deferred corrections. Unresolved owners prevent publication. --one-task stops after correction completion as well. Corrections share the owner's five-retry recovery allowance, persisted across task switches and resumes. Explicit --max-retries increases can provide more allowance; a new execution resets counters.

Planned `Verify` commands are the minimum required verification, not an exhaustive coverage list. When choosing them, trace affected consumers and existing tests, including shared constants, injected dependencies, configuration or seed consumers, and migration/reset fixtures when relevant. Keep findings in existing Approach and Verify fields. Implementation and independent review reassess coverage from actual changes beyond changed files and modules. Relevant focused checks and maintenance of existing tests for approved behavior are ordinary implementation work. Preserve approved TDD checkpoints and the correction flow for incorrect approved tests; consequential scope changes and unavailable required checks retain existing blocker/replan handling.

## Optional UI design

An optional `## Design` section records layout, relevant states and interactions, responsive behavior, artifact entry points, and intended verification. Written-only design needs no artifacts. For mockups, standalone prototypes, or mixed bundles, include exactly one inline `- Artifacts: <sha256>` field beneath Design, using the supplied internal fingerprint operation. The entire plan-local `design/candidate/` directory is the bundle; remove discarded alternatives before approval. Paths and file bytes determine the digest. Only regular files are supported; binary assets and spaces in names are allowed.

Approve the design in the existing single complete-plan approval. Unresolved design choices keep the plan draft. Lemurs freezes approved bytes in `design/snapshots/<digest>/`; execution and review use those immutable snapshots exclusively. Later candidate edits have no effect. Interactive revisions may replace the design while preserving old snapshots and completed tasks; add new tasks for corrections to completed behavior. Autonomous replanning must preserve the Design section. Follow-up ancestry is historical context, not inherited requirements.

Prototypes are disposable references unless the plan explicitly authorizes code reuse. Use standalone HTML/CSS/JavaScript, local assets, and sample data with no backend, installation, or build pipeline. Specify required screens, states, interactions, and viewport sizes in existing acceptance and Verify fields. Material fidelity is the default; pixel-perfect comparison requires an explicit request. Required visual inspection needs browser, screenshot, or emulator evidence; functional tests alone cannot substitute.

Review Commits Verify fields must contain raw executable shell commands, without enclosing Markdown backticks or code fences. Preserve shell quoting and substitutions within the command.

A correction plan's group that reuses an earlier group ID adds its Verify to the earlier plans' checks for that group. Only when the user approved replacing them, add `- Replace earlier checks: yes` on its own line under that group's Verify; Lemurs then runs only this Verify for the group. The replacement must keep the earlier checks' coverage (Julien verifies this), and the plan's Decisions must say why the earlier checks are replaced.
