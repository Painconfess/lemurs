# Plan and review work

Start with `lemurs maurice --new my-change --base main` if your target branch is `main`. Describe the outcome you want and how you’ll know it works.

`lemurs maurice PLAN --message TEXT` answers one meeting without an interactive turn, including the decision behind an escalated task: when Maurice settles it and the revision is approved, the blocked task returns to pending and the next `lemurs mort PLAN` resumes it. The revision keeps the task's consumed recovery allowance; when the escalation was an exhausted review budget, use `--no-start` and resume with the `--max-retries` value the escalation names, because a Mort started with the default stops at once (exit 5). It never waits on standard input that is not a terminal; prompts answer No. It follows the [exit-code contract](execution.md#exit-codes):

| Result | Exit |
| --- | --- |
| Approved with `--no-start` (prints `Mort not started (--no-start). Run: lemurs mort PLAN`) | 0 |
| Approved, Mort started | Mort's exit code |
| Approved, another execution is active (Mort not started) | 4 |
| Questions remain, or Maurice requests an approval, or an approval in the message was not applied (draft retained) | 3 |
| Candidate refused (validation, unsafe revision, invalid status, deletion request), revision abandoned, or Maurice kept the draft without asking for anything | 5 |
| Lock held by a live process / provider failure | 4 |
| Invalid usage | 64 |

`--no-start` never starts Mort after approval. `--json` (requires `--message` and `--no-start`) prints exactly one JSON line on stdout, validated by [`schemas/meeting.schema.json`](schemas/meeting.schema.json), and sends progress to stderr; `--version --json` lists `message-json`, and `message-closing` for the fields `message`, `waiting_for`, `authority` and `delegation`:

```json
{"interface":1,"plan":"PLAN","outcome":"approved","questions":[],"reason":null,"next_command":"lemurs mort PLAN","requests":[],"message":"Activated as approved.","waiting_for":"nothing","authority":"delegation:plan","delegation":["plan"]}
{"interface":1,"plan":"PLAN","outcome":"questions_remain","questions":["Which API shape?"],"reason":null,"next_command":null,"requests":[],"message":"I need the API shape before I can finish the plan.","waiting_for":"question","authority":null,"delegation":[]}
{"interface":1,"plan":"PLAN","outcome":"questions_remain","questions":["Approve the complete plan: PLAN"],"reason":null,"next_command":null,"requests":[],"message":"Walkthrough: … Approve the complete plan to activate it.","waiting_for":"approval","authority":null,"delegation":[]}
{"interface":1,"plan":"PLAN","outcome":"rejected","questions":[],"reason":"unsafe revision","next_command":null,"requests":[],"message":null,"waiting_for":"nothing","authority":null,"delegation":[]}
```

`message` is Maurice's closing message of this meeting, verbatim. `waiting_for` says what Maurice needs next: `question` (answers to `questions`), `approval` (of the complete plan) or `nothing`. `questions` is never empty for `questions_remain`: it lists the top-level items under the candidate's `## Open Questions`, else the questions Maurice stated in its meeting result, or the one approval it requests. A draft that Maurice keeps while asking for nothing is `rejected` with exit 5, as is a meeting that ends without a valid meeting result; `reason` says which.

Maurice never activates a plan. It writes a meeting result (`approved` with the words that approved the plan, `approval`, `question` or `nothing`), and Lemurs validates the candidate and activates it. In a meeting the user is present, so the approval is the user's. An approval that arrives in `--message` is applied only on an authority: the command runs at the user's terminal (standard input and output are terminals), or the project's [approval delegation](configuration.md#approval-delegation) covers it (`plan` for a new plan or the revision of a plan, `correction` for a correction plan). Otherwise the draft is kept, the result is `questions_remain` with `waiting_for` `approval`, and `reason` names the missing scope. `authority` names what an `approved` result relied on (`user` or `delegation:SCOPE`), `delegation` lists the scopes in force, and the plan event log records an [`approval` event](execution.md#plan-event-log). `requests` lists the [requests](#plan-from-requests) this meeting's plan claims, each `{"id":"<sha256>","state":"claimed"}`, or `"adopted"` for those this approval adopted. Other failures (lock, provider, unexpected errors) print no JSON; use the exit code.

## Plan from requests

`lemurs maurice --new PLAN --requests ID[,ID...]` opens a new plan seeded with queued [requests](execution.md#queue-an-unplanned-request); `--open-requests` seeds it with every open request no other plan has claimed. IDs are the full 64-character IDs from `lemurs messages requests`. Maurice sees each request's ID, subject, body and `Source` lines as untrusted user notes. `lemurs --version --json` lists `plan-from-requests`.

The requests are claimed for the plan, not adopted: they stay open, marked as claimed, until the plan is approved. Approval adopts them. A retained draft keeps its claims, and deleting it releases them. The same rule covers `lemurs messages adopt` run in any meeting whose plan or revision awaits approval, and approving a revision adopts its claims; an abandoned revision releases them. Two plans cannot claim the same request.

`--message` works with `--new`, so a tool can make the first pass without a terminal:

```bash
lemurs maurice --new safari-login --requests "$A,$B" --message "Fix these; keep the API." --no-start --json </dev/null
```

The exit codes above apply: 0 when Maurice drafts a plan and it is approved (not started), 3 when questions remain and the draft is kept with its claims, so answer with `lemurs maurice safari-login --message TEXT --no-start --json`, and 5 when the candidate is refused. `--requests` or `--open-requests` without `--new`, both together, or a malformed ID exit 64. An unknown or closed request, one claimed by another plan, or no unclaimed open request for `--open-requests` exits 5. Both are checked before the plan is created, so nothing is written.

## Reviewed tests-first development

New feature and bug-fix plans use **tests → Julien and Clover → implementation → Julien and Clover**, with a fresh Mort session for each task. Schema 5 requires one `TDD` field per task:

| Field | Task contract |
| --- | --- |
| `TDD: tests` | Write tests and demonstrate the intended behavioral failure. |
| `TDD: implementation T001` | Implement the behavior specified by tests task T001. |
| `TDD: correction T002` | Correct approved tests for unfinished implementation T002. |
| `TDD: combined` | For a small behavior fix: write the tests and the implementation in one task, recording the tests' intended failure before the implementation as the red checkpoint. |
| `TDD: exception` | Use Maurice's documented rationale and concrete alternative verification. |

A combined task stands alone, like an exception. Mort records the red checkpoint in its verification; Julien approves only when that checkpoint shows the intended assertion failure, and Lemurs keeps it in the review evidence as `Reviewed red checkpoint:`. It is weaker evidence than a reviewed tests task, which Julien reruns in a separate red checkout, so Maurice keeps tests-first pairs for real logic and uses combined tasks for small behavior fixes and exceptions for pure copy and style.

Maurice sizes tasks by surface or area, not one per correction or finding: small related corrections on one surface (copy, padding, labels, one-line fixes) go into one task, and each task stays reviewable at one surface and roughly a few hundred changed lines. Correction plans follow the same rules.

Write these as task fields, for example `- TDD: tests`. Keep each tests/implementation pair together and in the same `Review Commits` group. Specify concrete commands in `Verify` and the intended failure in `Done when`. Julien evaluates behavioral adequacy, red-to-green evidence, exceptions, and regressions. Clover evaluates readable scenarios, assertions, fixtures, isolation, determinism, and maintainability. Existing code is context, not an automatic convention.

If approved tests are wrong, the existing blocker/replanning flow inserts a correction immediately before its implementation owner. Lemurs retains unfinished production work and captures the correction-only patch with a private Git index. Julien verifies the intended failure in a detached checkout of the owner's starting commit, with previously approved corrections and the current correction applied. Patch conflicts, tooling failures, skipped tests, unrelated failures, and unexpected passes cannot establish red.

Entry and task/correction patches, including binary additions and deletions, have no fixed size cap; every retained patch is checked against its SHA-256 hash. Approval records, review reports, and other metadata retain the 4 MiB read limit. If review preparation stopped with a retained patch and a red-checkout error, the next review attempt rebuilds the checkout and clears the error after success, preserving approvals, task state, working changes, and retry counts. Patch generation and application still use memory proportional to patch size.

Both reviews complete a correction without staging or committing. `--one-task` stops at that completion. The owner's later reviewed implementation commit includes its deferred corrections; unresolved owners block publication. Initial tests remain reviewed red checkpoint commits, while logical delivery commits combine tests and implementation and pass the planned group checks. Approved tests and supporting behavior are protected through instructions and review; independent regression additions are allowed.

Tests and implementation tasks each have five recovery retries by default. Corrections share their owner's remaining allowance across switches, interruptions, and resumes. Increase `--max-retries` explicitly to allow more recovery. Retained reports and `lemurs pr PLAN` show ownership, deferred commits, evidence, and consumed recovery. PR-feedback correction plans inherit their parent's schema. Schema-5 feedback appends verified logical commits to the published head, preserving published history and retaining the physical task commits locally.

Each task has one cohesive objective feasible in a fresh Mort session, with explicit approach, completion criteria, and verification.

Revisions never remove or renumber a task: retire unwanted unfinished work as a `pending` `Make no change: <reason>` no-op that keeps its ID, position, `TDD` field, and Review Commits group. `lemurs validate-plan PLAN --revision` also checks revision safety against the current plan, including that a started task keeps its `TDD` field and group.

Maurice's Design checkpoint can produce written design, mockups, standalone interactive prototypes, or a combination, chosen through conversation. UI work does not automatically require a prototype. Optional `## Design` records layout, states, interactions, responsive behavior, entry points, and verification. Artifacts stay private in the plan's `.lemurs/plans/PLAN/design/candidate/`; Maurice receives an internal read-only fingerprint command and records `- Artifacts: <sha256>`. Remove discarded alternatives before the single complete-plan approval. Prototypes use local assets and sample data without dependencies, a backend, or a build pipeline; their code is disposable unless reuse is explicitly planned.

Approval retains exact bytes in `design/snapshots/<digest>/`. Mort, Julien, Clover, delivery corrections, and retrospectives receive verified absolute paths and inventories; later candidate edits cannot change requirements. Changed or missing bytes block approval or execution. Interactive revisions preserve earlier snapshots and completed history; autonomous replanning cannot change Design. Follow-up plans receive historical context only. Julien checks material fidelity and required screens, states, interactions, and viewport sizes using available visual tooling. Required visual inspection cannot be replaced by functional tests. Private artifacts are not available to remote PR reviewers unless explicitly published; Lemurs does not publish them automatically or manage preview servers.

After a successful terminal meeting, Lemurs offers `lemurs mort PLAN` for activated plans and approved revisions. It finishes validation, history, knowledge handling, and handoff publication, then releases planning locks before starting Mort. With `--no-start` (for example `lemurs maurice PLAN --no-start` or `lemurs maurice --new PLAN --no-start`) the meeting never offers Mort and prints `Mort not started (--no-start). Run: lemurs mort PLAN` instead. A saved draft instead offers `lemurs delete-plan PLAN --yes`, permanently deleting the draft and all retained data. Both prompts default to **No**; blank input or EOF keeps the plan. Unfinished revisions and failed or invalid meetings retain their recovery data without either prompt. Nonterminal invocations and retrospectives receive no new prompt. Investigations that find nothing to fix may end as drafts without invented implementation tasks.

New Maurice drafts, including follow-ups, use plan schema 5 and require Python 3. Standalone plans need no connections or coordination declarations. Lemurs owns the schema metadata; providers must preserve it. Maurice inspects relevant code, tests, configuration, instructions, and documentation, and reproduces and root-causes a reported defect himself with the repository's tooling, before interrupting the user only for consequential uncertainty. He never plans an investigation-only task; when the meeting cannot reproduce or root-cause the defect, he reports what was tried and what is missing, and asks the user how to proceed. Each task approach captures stable implementation intent, meaningful component or interface anchors, sequencing, compatibility and failure constraints, and testing—not line numbers or an exhaustive file list. Shared architecture belongs under `Decisions`; task-specific implementation belongs under `Approach`. Before one final approval request, Maurice walks through scope, decisions, task order, approaches, risks, and verification.

Under `## Tasks`, every task header uses exactly `### TNNN [pending|review|done|blocked] Title`, with three digits, a non-empty title, and file order matching execution order. Mort moves `pending` work to `review`; tasks require both Julien and Clover approval to move to `done`. Level-three headings are reserved for tasks and are invalid everywhere else; use task fields, nested bullets, or lower-level headings for task details.

Only plan schema 5 is supported.

## Interactive follow-up plans

To revise an unfinished delivery, press Ctrl+C and wait for the current run to exit, then run `lemurs maurice PLAN`. Maurice resolves the owning delivery and any active correction. It uses a frozen snapshot of the recorded delivery commits and retained partial work, preserves staged changes and new files, and keeps completed tasks as history. If the plan is completed but its delivery is unfinished, Maurice creates a linked continuation on the same delivery.

Saving without approval pauses Mort, fixes, and handoff. Reopen Maurice to continue the discussion or abandon the proposal. After approval, run `lemurs mort PLAN`; revised work requires fresh code review. A ready PR returns to draft, and `lemurs pr PLAN --handoff` resumes readiness checks. Once either the author draft or colleague PR is merged into the recorded base, use `--follow-up` for further work.

Create a related plan from an explicit completed parent, the most recently updated completed plan, or the completed-plan chooser:

```bash
lemurs maurice email-registration --follow-up
lemurs maurice --latest --follow-up
lemurs maurice --follow-up
```

`--follow-up` cannot be combined with `--new` or `--retro`. It uses `maurice_agent`, retains the normal Maurice model and reasoning-effort options, and uses the same task sizing guidance as other plans. Generated names use the first-unused `ROOT-followup-N` sequence. Selecting the root creates another first-generation sibling; selecting a completed follow-up creates a causal child whose name still uses the root.

Follow-up ancestry is structural, not a failure verdict. Interactive Maurice receives the validated root, completed immediate parent, lineage, and selected source retrospective, but the human may approve related work beyond the parent's acceptance criteria or the root's original scope. Bug fixes, enhancements, acceptance shortfalls, and other related work therefore use the same `--follow-up` workflow rather than a separate bug-fix mode.

New interactive drafts retain editable `history/origin-candidate.md` metadata. Maurice may change only `source_retrospective`, either leaving it `none` or choosing one exact value from the supplied inventory of archived, completed retrospectives belonging to the immediate parent and materially supporting the work. A live `retrospective.md` report is not eligible. No verdict gate applies. Activation validates the candidate under the current retrospective rules and atomically promotes it to read-only `history/origin.md`; an invalid edit to the optional source is discarded so an otherwise valid, explicitly approved transition can continue, while any structural lineage mutation restores the last valid candidate and leaves the plan in draft. Later lineage checks fully validate that an authoritative origin's unique, non-symlink archived retrospective still satisfies the current report contract and belongs to its recorded completed parent. Historical autonomous origins remain immutable evidence.

During an unactivated draft meeting, ask Maurice to “refresh this draft onto the latest master” (or its recorded base branch). Maurice uses an internal controller operation and continues the same conversation at the same source path. The returned pin supersedes the meeting's initial pin; Maurice rereads affected code and guidance, revises tasks, and requests normal explicit approval. Refresh preserves plan content and the original target record, never activates a plan, and does nothing when the base is unchanged. Reopening does not refresh automatically. Interrupted refreshes block approval until their recorded checkpoints are recovered. Approved or implemented plans keep the existing compatibility and corrective-planning workflow.

Maurice and its Julien prerequisite review launch in the same detached, managed source view. New and unstarted plans use their pinned starting commit; follow-ups use their own pin. Started revisions use the recorded delivery branch and its last valid execution checkpoint, including retained staged, unstaged, binary, deleted, and untracked work. Retrospectives use the selected execution's completion snapshot and label later delivery-branch drift separately. The controller's original `.lemurs` directory remains authoritative; prompts supply absolute artifact paths and commands targeting that root.

Unrelated checkout changes do not invalidate meeting approval. Selected-branch drift, contract changes, or altered source views require renewed review. Failed or altered views remain available for diagnosis; successful audited views are removed while reconstruction evidence is retained. Missing historical partial-work evidence requires recovery, never substitution of the caller's checkout. Setup scripts that may access the controller checkout are deferred to exclusive execution. Explicitly approved prerequisite additions retain their bytes and hashes; Mort applies them after selecting the recorded delivery and refuses conflicting destinations. Publication recovery requiring a branch switch must finish in execution before the meeting can reopen.

## Completed-plan retrospectives

Run Maurice in retrospective mode with an explicit completed plan or the most recently updated completed plan:

```bash
lemurs maurice email-registration --retro
lemurs config set maurice-model default
lemurs config set maurice-reasoning-effort high
lemurs maurice --latest --retro
```

Retrospective selection is completed-only. This mode rejects `--new`, holds its target plan lock and registers as a shared retrospective reader, and uses `maurice_agent` plus the normal Maurice model and reasoning-effort configuration precedence.

Maurice inspects the plan history and implementation before opening with a provisional verdict. It focuses discussion on acceptance exceptions, consequential revisions, blockers, uncertain decisions, and evidence gaps; focused checks are run only when retained evidence is missing, stale, or contradictory. It distinguishes the completion checkpoint from later Git drift and asks for explicit approval before finalizing. A draft is resumable at `.lemurs/plans/PLAN/retrospective.md`. After approval, Lemurs validates it and archives a read-only, collision-safe timestamped report under `.lemurs/plans/PLAN/retrospectives/`. A later invocation starts an independent retrospective.

Multiple retrospectives and unrelated Maurice planning or revision meetings may overlap. Mort and checkout-changing operations wait until all retrospective readers finish. Same-plan and follow-up-family locks still apply. Other Maurice planning meetings may create, edit, approve, or save plans while a completed-plan retrospective runs. Controller-owned PID and session-token records account for overlapping meetings, including meetings that finish before the retrospective. The selected plan remains protected; changes to idle plans and unregistered follow-up creation still fail the audit. Writes inside a legitimately owned peer plan remain that planning session's responsibility; ownership cannot identify who wrote each file.

Missing, mismatched, or abandoned ownership records retain the retrospective draft with a recovery diagnostic. Resolve the identified planning session, then reopen `lemurs maurice PLAN --retro`. Unexpected changes list affected paths and retain before/after fingerprints in the printed diagnostic directory. Normal completion and handled interruption remove temporary audit records.

At active-plan revisions Maurice checks the current execution’s individual Julien and Clover reviews against intervening Mort reports and earlier revisions. A repeated finding can change verification for unfinished tasks through revision approval. Ordinary Mort corrections proceed directly until a revision or completion.

Each new completion checkpoint triggers one autonomous Maurice analysis using the configured Maurice provider, model and reasoning effort. Its findings, evidence, knowledge publication outcome and proposed instructions appear in lifecycle output, in `history/completion-analysis.md`, and in the retained `history/analysis.events` log. If analysis is pending, resume with `lemurs mort PLAN`. Delivery can proceed independently.

When a decision is needed, a terminal run offers to open `lemurs maurice PLAN --retro` after releasing the execution locks. Enter accepts the default No. Unattended runs print the reopen command. The retrospective loads all proposals, checks current guidance, and lets you accept, edit or decline each one. Publishing an instruction change still requires separate confirmation.

Each retrospective also receives a compact repository-wide operational inventory of retained live and restarted-execution Mort reports. Entire unsupported plans are omitted and their count is disclosed. Every report inside an otherwise current plan must satisfy the current Mort report structure; an unsupported report stops the retrospective instead of being partially interpreted. The inventory totals outcomes, groups repeated attempts by plan, execution, and task, identifies provider-success attempts that became retries because the result contract was missing, and groups structured repository learnings with counts and evidence paths. This wider evidence may inform `Lessons` only. The selected plan's current live execution remains the sole boundary for its verdict, confidence, acceptance classifications, and next step.

Under `Lessons`, Maurice must keep the literal field `Repository guidance candidate: none` or provide a copy-ready fenced Markdown candidate for human policy, authorization, preferences, or guardrails. Repository facts update `.lemurs/knowledge.md` instead. A guidance candidate is allowed only when current repository inspection confirms it is still applicable and it has repeated evidence or one materially costly incident. Maurice never applies the recommendation automatically. The user may explicitly ask Maurice to edit `.lemurs/instructions.md`, and Lemurs separately confirms the resulting diff after the session.

Verdicts are `achieved`, `partially-achieved`, `not-achieved`, or `inconclusive`, with `high`, `medium`, or `low` confidence. A partial or failed verdict never reopens the completed plan and never creates a follow-up plan automatically; remaining work is only a brief for a separately requested plan.

Connected plan evidence is mandatory from activation:

```text
history/activation.md
history/revisions/REVISION-ID/
  before.md
  proposal-N.md
  applied.md
  record.md
reviews/TIMESTAMP-TARGET-review.md
history/completion.md
```

Interactive Maurice revisions retain a material change summary and rationale. Review-driven revisions link the triggering Julien report and retain each Maurice proposal, Julien verdict, and applied snapshot or escalation outcome. Task and final-review reports are immutable. Completion checkpoints record time, Git HEAD, worktree state, and all relevant report, review, and commit references. A dirty completion checkpoint explicitly notes that Git alone cannot reconstruct the exact uncommitted delivery. Active and completed plans without a valid activation snapshot are unsupported; completed plans also require a valid completion checkpoint.
