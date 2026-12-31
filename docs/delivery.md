# Deliver and review a pull request

Run `lemurs pr PLAN` to inspect delivery status. Once the draft is available, review its changes before handing it to colleagues.

Initial delivery requires a GitHub repository where the configured Git/`gh` identity can push branches to the target repository. Additional review sessions increase execution time and provider cost. Logical commits improve review structure; they do not make an oversized feature small.

Plans pin a GitHub repository, target branch, and starting commit:

```bash
lemurs config set default-base develop
lemurs config --global set default-base main
lemurs maurice --new feature --base develop
lemurs pr feature
```

`pr PLAN --fix` and `pr PLAN --handoff` exit with the [Mort exit codes](execution.md#exit-codes): 0 done, 3 escalated, 4 transient failure, 5 permanent failure.

Use `--latest` instead of a plan name for the most recently updated supported plan, including drafts, active plans, and completed plans with or without a PR. Timestamp ties use descending plan-name order. A linked correction selects its owning delivery; action prerequisites still apply to that delivery.

```bash
lemurs pr --latest
lemurs pr --latest --fix --fast
lemurs pr --latest --review
lemurs pr --latest --handoff --fast
```

Use `--fast` with `--fix` or `--handoff` (for example, `lemurs pr PLAN --fix --fast`) to request fast mode for every agent session in that invocation, including retries and nested corrections. The flag is not saved; omitting it preserves provider defaults. Plain status and `--review` reject it.

Base precedence is explicit `--base`, project `default-base`, global `default-base`, then `master`. Missing branches fail before planning. Status is read-only and works while execution is active.

### Status as JSON

`lemurs pr PLAN --json` (or `--latest --json`) prints the same status as one JSON object on stdout, validated by [`schemas/status.schema.json`](schemas/status.schema.json). Prose status renders the same record, so `stage`, `task`, and the `Next:` text (`next_action.text`, with a stable `next_action.token`) always agree. It is read-only and takes no locks; it cannot be combined with `--review`, `--fix`, `--handoff`, `--merged`, or `--repair-verify`. A plan without a delivery record reports `stage: "planning"` instead of failing.

- `task` adds the task's position and the latest attempt from the [plan event log](execution.md#plan-event-log).
- `blocker.kind` is `escalation` when the event log records the decision Lemurs printed after `User action required:` (for the blocked task, or a goal-level escalation in the latest run when that run is still going or ended `escalated`). It is `blocked`, `environment`, `delivery`, or `pending-operation` when only the delivery record explains the stop.
- `pr.checks` is `pending`, `passing`, `failing`, or `unknown`; a `gh` failure reports `unknown` and never fails the command.
- `pr.state` is `open`, `merged`, `closed` (closed without merging), or `unknown` after a `gh` failure. It comes from the GitHub read that reports the checks. Once it is `merged`, `stage` is `merged`, `task` and `blocker` are null, and `obsolete_corrections` names the corrections the merge left undelivered; see [After the merge](#after-the-merge). `pr.draft` is the PR's role (the author draft), not GitHub's draft flag.
- `run` reports the plan lock's PID and whether it is alive, the latest `run_started` time, and the last event. `locks.holder` is derived, because locks record only a PID: a live lock that holds a planning session is `maurice-meeting`; otherwise the `run_started` command with the same PID gives `mort`, `pr-fix`, or `pr-handoff`; anything else is `other`.
- `tdd` is the complete retained reviewed-TDD state; prose shows a one-line summary.

New fields may be added without changing `interface`; ignore fields you do not know. Removing or changing a field increases `interface`.

Prose status also prints the full retained base-compatibility escalation report after confirming the base is current, which fetches the target branch; JSON reports only `compatibility.escalation` and never fetches.

## Prepare a draft pull request

`lemurs mort PLAN` creates a dedicated execution branch from the pinned start, requires both reviewers, and automatically prepares an author draft. Each nonempty logical group is committed before its planned focused checks run, so HEAD, index, and working tree describe the same snapshot. Commit hooks and checks may not change that snapshot; Clover reviews the history, and publication requires exact final-tree equality. Task history and failed preparations remain available locally. Published history is never amended or force-pushed. Correction drafts use the next unused group ID; deliberately reusing an ID folds corrections into that indivisible group. Distinct contributing titles and all verification commands are preserved. For history-only disagreements, `lemurs pr PLAN --review` can inspect approved unpublished corrections and a pending revision, record acceptance of combined history and accurate correction/handoff outlines, and resume preparation with `--fix`. Julien confirms that no implementation findings remain; Clover still verifies the history. Unexecuted draft tasks remain pending, and ordinary revision abandonment still restores its baseline. Rerunning Mort resumes preparation or reconciles an interrupted push/PR creation. Delivery requires a clean starting tree. Every logical group runs its checks, including groups with no changes or changes that cancel out. A check that fails runs once more in the same worktree before Mort is asked to regroup; only a second failure counts, and the group's evidence log records both results. Empty groups retain verification evidence but create no commit and add no commit to the prepared history. If preparation creates no commits, delivery finishes with “No changes to publish.” and creates no branch push or PR; reruns retain that outcome. Empty feedback corrections complete and record processed feedback without changing the existing PR head.

`lemurs mort PLAN`, `pr PLAN --fix`, and `pr PLAN --handoff` automatically select a started delivery's recorded local branch, including `--latest` and resumed corrections. The selected branch stays checked out, even if later validation fails. Switching requires a clean index and working tree, including nonignored untracked files; ignored-file collisions also block checkout. Lemurs never stashes, forces checkout, or fetches a missing branch. Same-branch retained-work recovery and all source, approval, commit, and remote PR checks still apply. Plain `pr PLAN` status remains read-only.

PR descriptions contain a one-sentence Goal, a short Solution paragraph, a Validation line naming observed passing checks, and Limitations only when material. Clover supplies this narrative during history review, within 150 words excluding headings and related-PR links. It describes the complete feature under the current approved contract, including after corrections. Lemurs validates and retains the summary for that contract and prepared head, refreshes it on publication, handoff and completed corrections, and preserves related-PR links.

Verification belongs to the plan that contributed it. An approved revision replaces only that plan’s current checks; parent and other correction checks remain, deduplicated within each prepared commit. A correction that reuses a group ID can instead replace the checks earlier plans gave that group: add `- Replace earlier checks: yes` under the group's `Verify`. Approval of the correction approves the replacement; later corrections add their checks as usual. Use it when an earlier check cannot pass for a reason outside the code, such as a test runner limit, and the new check keeps its coverage. Preparation diagnostics show ownership and the effective outline. Status remains read-only.

Delivery fetches the recorded target branch’s exact SHA without changing the original plan pin. When that base is outside the feature ancestry, Lemurs verifies an isolated merge before preparing history. Maurice proposes focused compatibility commands and their rationale; Julien approves them before execution, including explicit justification for a no-test decision. These checks have separate retained evidence and do not replace or extend permanent group checks. Corrections and changed base, scope, setup, or guidance require fresh evidence. Publication rechecks the base and requires the prepared candidate to produce the verified merged tree. Compatibility defects go directly through reviewed corrective planning; environment failures stop for intervention, and conflicts outside the approved scope or original pin require a user decision. Failed worktrees, logs, approvals, and unpublished corrections remain available. Resume with the existing `mort`, `pr --fix`, or `pr --handoff` command; plain status never fetches.

Before initial PR publication, `lemurs pr PLAN --repair-verify OWNER:C001` can remove exactly one enclosing Markdown backtick pair from that owner's saved Verify command; commands containing additional backticks are ambiguous and rejected. The terminal previews the old/new command and any unused preparation recovery to close, then requires explicit default-No approval under execution and plan locks. It preserves plan history, failed logs, and other owners' checks; it runs no commands or providers. An interrupted repair resumes with the same command. Run Mort afterward to prepare and verify again. Activated corrections, stale inputs, unrelated recovery, and published delivery are excluded. Write Review Commits Verify fields as raw executable commands without enclosing Markdown formatting.

Correction preparation orders carried rounds chronologically before the current round, keeping each group’s first occurrence. Mort can reorder or combine exactly those selected groups after intermediate check failures or Clover history revisions. Lemurs refuses a proposal that breaks these rules or an integration boundary and returns the refusal to Mort within the retry budget. Combined groups replay physical commits once in recorded execution order and run all effective checks. Correction regrouping is scoped to those rounds, so later handoff retains the full-delivery outline. Setup and environment blockers stop for repair; code defects return through reviewed corrective planning, carrying unpublished work into the next round. Resume rebuilds stale unpublished preparations while retaining their logs and worktrees. Published history is never rebuilt.

## Respond to review feedback

`lemurs pr PLAN --fix` reads submitted review bodies, inline comments, and ordinary PR comments across all pages. Author review processes the recorded author's feedback; colleague review also processes repository collaborators. Bots and unpublished reviews are excluded. Comment IDs and body hashes make unchanged reruns a no-op while edited feedback starts a new round. Maurice proposes a linked corrective plan, Julien reviews that plan (the candidate itself, also when an approved `--review` proposal supplied it; the correction's `plan.md` holds only a provisional draft until approval), and Mort implements it with fresh Julien and Clover code approval. Original completed tasks stay immutable. To answer a paused feedback decision, submit clarification on the current PR and rerun `--fix`; a fresh planning round retains the superseded proposal. Changes beyond the current approved scope require an explicitly approved Maurice revision before further correction work. Correction plans reuse Cnnn IDs to associate fixes with original groups, but their titles describe the current fixes: the accurate task title for one task, or a combined summary for multiple tasks. Maurice replaces the provisional heading, Julien rejects misleading titles during planning, and Clover checks each prepared title against its diff. Appended commits use the correction plan’s titles; later handoff retains the parent’s logical grouping. Corrections use new commits on the current PR branch; Lemurs does not reply to comments or resolve threads.

Clear general lessons may update private `.lemurs/instructions.md` or verified facts in `.lemurs/knowledge.md`. Clover validates conventions and readability rules, Julien validates verification guidance, and Mort supplies repository evidence. One-off requests stay on their corrective tasks. Conflicts and consequential scope choices stop for a user decision. Publication retains the source comments and before/after evidence, detects concurrent edits, and runs between sessions. The controller then obtains fresh code approvals against the updated guidance. Checked-in team guidance and installed role instructions are never changed automatically.

Use `lemurs pr PLAN --review` (or `--latest --review`) for an interactive Maurice assessment of the complete current implementation against the latest approved contract. Comments are optional. Before handoff it reviews the author PR; afterward it reviews the colleague PR, including all correction rounds. Maurice opens with findings and evidence, discusses your questions and verdict, and retains the assessment, decisions, unresolved questions, and any proposal. This is separate from a formal retrospective, which still uses completion evidence.

Review uses a detached view of the exact recorded open PR head and preserves your checkout, staging, PR readiness, and published history. Unrelated Maurice meetings may save their plans during review; repository execution and meetings editing the same delivery remain locked out. No-change assessments create no correction round when there are no comments. Agreed nonactionable comments still pass independent Julien classification before being marked processed. Verified durable facts can be published through the isolated knowledge candidate without code changes. Private policy or convention edits require an explicit request and approval of the exact wording alongside the corrections.

Maurice presents the complete correction proposal, including any requested goal, scope, or acceptance revision, and obtains one explicit in-session approval. After meeting cleanup, the CLI offers to run the approved corrections immediately. No, Enter, or EOF leaves them ready for later. Run `lemurs pr PLAN --fix` to consume the approved proposal through independent planning review and the normal implementation, verification, and publication pipeline. Unfinished proposals block correction execution and handoff until approved or explicitly abandoned in `--review`. Changed heads, contracts, governing instructions, or captured comments require renewed review; later additional comments remain pending. Published learning does not renew code approval. The removed `pr --interactive` option is rejected; `--review`, `--fix`, and `--handoff` are mutually exclusive.

Autonomous feedback replanning may edit only `revision.md` and `classification.json`; saved meeting summaries and results remain historical evidence. Later factual corrections belong in the proposal. Preflight rejects protected evidence changes before review. If evidence changes, Lemurs lists the affected paths, including unsealed proposal edits that would block reopening. When retained copies match their recorded hashes, the diagnostic supplies backup, restore, and `lemurs pr PARENT --review` commands. Keep the backup and discuss its corrections in the reopened meeting. Nothing is restored automatically. If any required copy cannot be verified, investigate the retained evidence manually; do not change recorded hashes or restore corrupted copies.

If Mort blocks an activated correction and Julien escalates it, run `lemurs maurice CHILD` to review the retained evidence and approve recovery. An unapproved revision leaves the task blocked. After approval, run `lemurs pr PARENT --fix` to resume the correction on the same PR. Maurice inherits the parent’s pinned target; an explicit conflicting `--base` is rejected. `pr --review` requires recovery of activated corrections before a fresh whole-PR assessment.

Guidance escalation is retained as `awaiting-decision`. Run `lemurs pr PLAN --review` to open Maurice with both reviewers’ findings before any further code review. Maurice records the affected rules and locations, corrective work, exceptions, and unresolved questions. Exceptions apply only to this delivery and instructions revision; shared guidance stays unchanged. A resolved decision is saved without starting execution. Resume with plain `--fix`; `--review` reopens the discussion. Unresolved or failed meetings cannot authorize work. Approved decisions are immutable review evidence, and fresh Julien and Clover reviews determine whether to renew approval or use the existing correction workflow.

### Review without a terminal

`lemurs pr PLAN --review --message TEXT` runs the same assessment once, without a terminal; TEXT is Maurice's only input. Add `--json` for one result object on stdout, validated by [`schemas/review.schema.json`](schemas/review.schema.json) (`lemurs --version --json` lists `review-message`):

```bash
lemurs pr registration --review --message "Assess the PR against the approved contract." --json </dev/null
```

```json
{"interface":1,"plan":"registration","outcome":"unfinished","findings":[{"kind":"clear","title":"Retry ignores the timeout","evidence":"ran test_retry_timeout: fails on the PR head"}],"correction":{"plan":"registration-fix-001","proposal":"/repo/.lemurs/plans/registration/history/pr-review-…/revision.md"},"message":"One clear issue; approve the correction to fix it.","waiting_for":"approval","authority":null,"delegation":[],"reason":"this decision needs the user at a terminal or approval_delegation 'correction'","next_command":null,"review":"/repo/.lemurs/plans/registration/history/pr-review-…"}
```

Maurice marks each finding `clear` (a defect it verified against the code or a test run, with one defensible correction) or `decision` (a change of goal or scope, a choice between defensible answers, or a claim it could not verify), and says in `evidence` what it verified. `correction` is the correction it proposes, if any.

| Result | `outcome` | Exit | `next_command` |
| --- | --- | --- | --- |
| Nothing found and no submitted comments: nothing to decide, the review is closed | `no_change` | 0 | `lemurs pr PLAN --handoff` during author review |
| The proposed correction is approved | `correction_approved` | 0 | `lemurs pr PLAN --fix` |
| Closed without a change although there are findings or comments | `no_change` | 0 | `--handoff`, or `--fix` to answer the comments |
| The message asked to abandon the review | `abandoned` | 0 | `--handoff` during author review |
| Maurice leaves a decision to the user (`waiting_for` `decision`), or no authority covers its conclusion (`waiting_for` `approval`, see `reason`) | `unfinished` | 3 | none |

Every row but the first is a decision. It is applied when the command runs at the user's terminal, or when the project's [approval delegation](configuration.md#approval-delegation) covers it: `correction` to approve the proposed correction, `no-change` to close or abandon without one. `authority` names what was relied on, and the plan event log records an `approval` event. An unfinished review blocks `--fix` and `--handoff` like an unfinished meeting; decide it with another `--review --message`, or in a meeting with `--review`. History recovery and retained guidance decisions always need the meeting. A provider failure exits 4 and a malformed result exits 5; both leave the review unfinished, and no JSON is printed.

### Withdraw a correction

`lemurs pr PLAN --withdraw --reason TEXT` retires the correction that is still being planned: the round a review approved but whose plan has not been activated, for example because Julien's feedback review escalated it, or an activated correction that has committed nothing, for example one whose first task blocked. It starts no provider and needs no meeting. The round is recorded as superseded with `withdrawn` (time, authority, reason), a revision meeting pending on that correction is abandoned with it, and delivery returns to where the correction started: author or colleague review, or draft preparation before any PR (`next_command` `lemurs mort PLAN`). Comments the correction answered are open again, so the next step is `lemurs pr PLAN --review`; without any, an author draft is ready for `--handoff`. Knowledge and source are untouched.

```bash
lemurs pr registration --withdraw --reason "The finding rested on an untested claim about the library." --json </dev/null
```

```json
{"interface":1,"plan":"registration","outcome":"withdrawn","correction":"registration-fix-001","authority":"delegation:no-change","delegation":["no-change"],"reason":"The finding rested on an untested claim about the library.","next_command":"lemurs pr registration --handoff"}
```

A withdrawal is a decision of the user: it applies when the command runs at the user's terminal or the approval delegation includes `no-change`. Without either it changes nothing, prints `"outcome":"needs_authority"` and exits 3. Exit 5 means there is nothing to withdraw: no correction is being planned, it already committed work (revise it with `lemurs maurice CHILD`), or it answers a Lemurs finding (preparation, guidance or base integration) and belongs in `--review`. The object is [`schemas/review.schema.json#/$defs/withdrawal`](schemas/review.schema.json); `lemurs --version --json` lists `correction-withdraw`.

## Hand off for colleague review

`lemurs pr PLAN --handoff` approves the current reviewed source snapshot. It rejects unfinished corrections, unexplained changes, and unprocessed feedback (run `--fix` to classify it first). Lemurs folds author corrections into a fresh colleague branch, verifies every intermediate logical commit and exact final-tree equality, and has Clover review the history. It creates a colleague draft, cross-links both PRs, and waits for checks on the exact colleague head. Failed preparation or CI preserves the author draft; rerunning resumes and reconciles operations. Lemurs marks the colleague PR ready so readiness-triggered workflows can start, then requires fresh, nonempty passing checks before closing the author draft **without merging**. It polls every 15 seconds; pending checks have no timeout. If checks remain absent for two continuous minutes, it exits with an error and retains the author draft and prepared delivery. Inspect CI on the PR, then resume with `pr PLAN --handoff`; each invocation gets a fresh two-minute absence window. Later `--fix` rounds add commits to the colleague PR. Final merge belongs to the user or repository automation.

### A repository without pull request checks

If the repository runs no CI on pull requests, say so once in the checkout:

```bash
lemurs config set pr-checks none        # project-only; required (the default) restores the wait
```

Handoff then does not wait for checks that will never come. After the colleague PR is published, cross-linked and marked ready, and every other handoff requirement holds, an empty check list on its exact head counts as done: Lemurs closes the author draft **without merging**, prints `Colleague PR checks: not required: no CI checks reported and pr_checks is none`, records that result, moves to colleague review and exits 0. Checks GitHub does report still apply: pending checks are waited for and a failing check fails the handoff and keeps the draft. Plain status shows such a PR with `checks` `unknown` and that text in `checks_detail`. A plan whose earlier handoff stopped on the two-minute absence window, with the colleague PR open and the author draft still open, is tidied by setting `pr-checks none` and running `lemurs pr PLAN --handoff` again: it resumes, closes the draft and finishes the handoff. The same holds when the author draft was already closed by hand: once the colleague PR is published, comments on the author draft (such as a closing note) no longer block resuming the handoff, because `--fix` cannot run until it finishes. Feedback from then on belongs on the colleague PR. Without the setting nothing changes: absent checks still stop the handoff after two minutes and keep the draft.

Manually marking the author draft ready or merging it does not invalidate its reviewed code, but Lemurs remains in author-review mode: `--fix` ignores colleague feedback, separately created PRs are untracked, and merging the draft prevents later `--fix` or `--handoff`. Check the PR’s CI yourself when bypassing handoff. Once the draft is merged, status reads `merged`; see [After the merge](#after-the-merge).

`lemurs follow` includes correction, preparation, and delivery events. Plain `pr PLAN` stays read-only and shows live GitHub checks when a PR exists. Guidance publication can proceed during compatible different-plan Maurice meetings. Source work and publication evidence remain available for a later resume. New unexplained edits are never silently included in a resumed delivery.

## After the merge

Lemurs never merges; it reads the merge from GitHub. Plain `lemurs pr PLAN` already asks GitHub for the PR's checks, and that read returns the PR's state as well, so status makes no extra request and still never fetches. Once the delivery PR (the colleague PR after handoff, else the author draft) is merged:

- `Stage` is `merged`, with no task and no blocker, and `PR state: merged <time>` follows the `PR:` line. In JSON, `pr.state` is `merged` and `pr.merged_at` is GitHub's merge time.
- A correction that was still unfinished can no longer be delivered: Mort, `--fix`, and `--handoff` refuse a merged PR. Status lists it as `Obsolete correction: CHILD (the delivery merged first)`, `obsolete_corrections` in JSON, instead of reporting its task or blocker.
- `Next:` is `lemurs pr PLAN --merged`.

`lemurs pr PLAN --merged` records the merge. It takes the repository and plan locks, verifies with GitHub that the PR is merged, and writes the PR's role, number, and merge time to the delivery record. Every unfinished correction round is marked superseded with `retired` (reason, time, previous status), and its pending operation and recorded blocker are cleared with it. Nothing is deleted: both plans, their reviews, runs, and retained work stay, and the correction's `plan.md` is unchanged, so `list-plans` still prints its own status. The command starts no provider and needs no terminal. It exits 0, also when the merge was already recorded, 4 while another Lemurs process holds a lock, and 5 when the PR is not merged.

Afterwards status reads `merged` without asking GitHub, `Next:` names `lemurs maurice PLAN --follow-up` for new work, and `lemurs list-plans --json` reports `stage: merged` for the delivery and its corrections. Until then the listing, which never asks GitHub, reports the recorded stage. `lemurs --version --json` lists `merged-status`.

A PR closed without merging is not finished work, because it can be reopened. Status keeps the recorded stage, task, blocker, and next action, adds `PR state: closed without merging` (`pr.state` `closed`), and `--merged` refuses it.

## Resume corrections that need an advanced base

When Maurice escalates during check selection instead of proposing checks, Julien's base-failure review judges the escalation like a failed check. `replan` (a conflict a correction can fix, such as a script the base added that the feature breaks) records the compatibility as failed with phase `planning` and starts the reviewed base-integration correction below. `escalate` leaves the decision to the user, as before (`Recovery: lemurs maurice PLAN`).

Run `lemurs pr PLAN --fix` to resume the correction. Lemurs validates retained structured compatibility findings and the
reviewed failure report, then replans in the same correction round. The original
plan pin and completed tasks remain unchanged. Missing or contradictory evidence
stops recovery without changing source.

When Julien approves integration, the controller merges the exact reviewed base
into the recorded execution branch. Mort resolves conflicts and repairs incoming
callers; Julien and Clover review the result before the controller commits it.
The integration is a dedicated first correction group and a fixed history boundary:
it follows the groups committed before it, whatever group order the contract lists,
and regrouping never combines it or moves work across it. Clover's history review and
Mort's grouping adjustment are told so. Its two-parent commit is preserved through
preparation, draft corrections and colleague handoff. Published history remains append-only.

A user decision on an escalated integration plan before any PR goes through `lemurs maurice PLAN`;
approving that revision ties the merge to the plan's first task the same way, so the controller still
starts and commits it.

Interrupted merges retain working files, index stages and expected parents. Resume
with the same `--fix` command; do not abort, reset or manually commit the merge.
A changed base before planning approval requires fresh compatibility findings.
After integration, fresh compatibility commands and approval are required even
though the updated base is already an ancestor. Further base movement never
silently changes an in-progress merge's parents. Backend correction execution is
a separate action from installing this Lemurs update.
