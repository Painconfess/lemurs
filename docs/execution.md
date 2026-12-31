# Run, follow, and resume a plan

After approving a plan, run `lemurs mort PLAN` to execute it. Open a second terminal in the project and run `lemurs follow` to see progress.

Mort defaults directly to autonomous execution; use `lemurs mort PLAN --interactive` for an interactive run.

From a second terminal, run `lemurs stop plan-one && lemurs mort plan-two` to switch priorities. Stop waits for the current task’s approval, report, clean checkout, and lock release. Deferred correction edits can extend the wait until their owning task commits. Interrupting the waiter leaves its request pending. A blocker, failed handoff, or request after goal review begins returns nonzero. Resume with `lemurs mort plan-one`. Another process can acquire the released checkout before plan two.

## Mort review loop

Run an active plan through implementation and review:

```bash
lemurs mort email-registration
lemurs mort --latest --max-retries 5
lemurs mort email-registration --one-task
```

Each pending task receives a fresh Mort session. An accepted `done` result stores the Mort report, moves the task to `review`, and starts a fresh independent Julien session before any automatic commit. Julien returns one structured outcome:

- `approve` proceeds to Clover review for schema 5; both approvals are required to commit and mark the task `done`. With `clover_reviews=final` ([configuration](configuration.md#clover-reviews)) Julien's approval alone commits a task, and Clover reviews only the complete goal at final acceptance.
- `revise` returns the task to `pending` and supplies the retained review to fresh Mort.
- `replan` starts fresh Maurice on the narrowest in-scope revision. Maurice may change unfinished work or add ordered tasks but cannot alter completed tasks. Fresh Julien reviews the candidate before Lemurs applies it.
- `escalate` retains the evidence, blocks a task-level issue, and stops for a user decision through `lemurs maurice PLAN`.

A new autonomous Mort `blocked` result also starts Julien review by default. Julien returns `revise` with concrete guidance under the existing task contract, `replan` for a narrow Maurice revision and independent Julien candidate review, or `escalate` with the exact user decision or action required. Blocker review rejects `approve` and cannot complete or commit a task. A recovery revision must return the blocked task to `pending`; fresh Mort must report `done` and pass the normal code reviews before completion. Denied operations must escalate without repeating the denial or expanding permissions.

For a started schema-5 delivery blocked on a missing prerequisite file, supply the new file and reopen `lemurs maurice PLAN`. Ask Maurice to inspect and explicitly include it as a revision input in the normal approval walkthrough; it may also be supplied during the meeting, and the task may already be pending. After approval, resume `lemurs mort PLAN`. Lemurs preserves completed tasks and retained work, archives the selected paths, modes, hashes, and old/new checkpoint fingerprints, and requires fresh code review. Extra files, existing-file edits, deletions, ignored files, unexpected branches or commits, and initial dirty checkouts remain unsupported. Interrupted application retains evidence and requires a fresh Maurice approval; never manually rewrite a checkpoint.

Correction entry snapshots remain immutable and identify the paths the correction changed. Red verification starts at the implementation owner's starting commit and replays approved earlier corrections. When a correction edits a file with inherited changes outside the approved test and correction paths, Lemurs applies only the edits since correction entry. Edits that only undo inherited uncommitted work are already satisfied at the red baseline and change nothing there. If a hunk conflicts, red verification retains the attempted patch and Git diagnostic. An approved test file the implementation also changed is merged three-way: the red checkout gets the correction's edits, and where they overlap the implementation's, the corrected lines; the implementation's other uncommitted hunks stay out. For all other touched paths, and when Git cannot merge such a file (binary, added or deleted), Lemurs uses the diff from the red baseline to the current file. On its next review, an unapproved correction can rebuild failed red evidence from its saved entry snapshot. Changed evidence requires fresh approvals. To recover a blocked correction, reopen `lemurs maurice PLAN`, approve the in-scope revision, then resume `lemurs mort PLAN`. Completed tasks, retained evidence, working files, the index, and consumed retry allowances are preserved; no restart or controller-state editing is needed.

Each blocker-review retry, guided Mort retry, or Maurice revision cycle consumes the same task retry budget. The initial blocker review runs even with `--max-retries 0`, but cannot launch corrective work. Malformed reviewer results and failed reviewer sessions consume bounded review retries; in feedback planning the unchanged candidate is reviewed again without another Maurice session. Provider errors a session recovered from, such as reconnect notices before a completed turn, do not invalidate its result; escalation, cancellation, integrity rejection, and exhausted recovery stop execution while retaining work and reports. Original Mort reports remain linked through blocker reviews and revision history. Recovery progress and report paths appear in lifecycle output and `lemurs follow`. If an autonomous run stops during the first Maurice proposal for a blocker, rerun the same Mort command. Mort resumes the charged attempt from the retained draft and Julien review when the revision history matches the active plan. Other pre-existing blockers require interactive Maurice recovery.

The `--max-retries` value bounds Mort retries and review/replanning feedback cycles; the default of five permits six total attempts. Interrupted `review` tasks resume the required reviews rather than rerunning Mort. Retained uncommitted task work is allowed while review or requested rework is pending. `--one-task` stops after one task is approved, except that approval of the final task proceeds to the required goal review.

Each schema-5 approval set retains immutable repository knowledge under the plan's `history/approvals/`, with its path and hash in `approval.json`. Julien and Clover receive the same retained content, including after interruption. Unrelated knowledge publications do not invalidate active reviews or accepted deliveries; new approval sets use current knowledge. Source, requirements, instructions, prerequisites, and retained evidence must still match. Live publication audits remain separate from reviewer context. A correction that publishes reviewed lessons still requires fresh code approvals.

After every task is done, Lemurs keeps the plan active and starts a fresh Julien review of the complete goal and acceptance criteria. Clover also must approve the same snapshot. Required approvals write the completion checkpoint and mark the plan completed. A replan can add reviewed in-scope work before completion; escalation leaves the active plan and immutable review evidence resumable. Task, blocker, revision, and final-review reports live under `.lemurs/plans/PLAN/reviews/` and are included in lifecycle output, completion checkpoints, retrospectives, and restart archives.

Without a plan argument, Maurice, Mort, and `delete-plan` show an interactive plan chooser. `maurice --follow-up` limits that chooser to completed parents. In scripts and other non-terminal contexts, supply a plan name or `--latest`.

Lock contention is fail-fast. Normal Maurice planning locks only its target plan, so meetings for different plans may overlap each other and may run while Mort works on another plan. Interactive follow-up planning holds the validated root, immediate-parent, and generated-child plan locks in stable ancestry order without taking the repository execution lock, so unrelated plan families remain available. A Maurice retrospective holds both the repository execution lock and its target plan lock so the audited repository state cannot change through Mort during the meeting. Mort holds both locks for its complete implementation and review run, and Maurice cannot open the plan it is executing. Initialization and project configuration require the repository lock. Direct restart and deletion require both the repository lock and their target plan lock. The repository execution owner remains available at `.lemurs/.lock/pid` for `lemurs follow`, while per-plan owners are recorded under `.lemurs/.locks/plans/PLAN/pid`. Maurice-requested deletion still asks for confirmation; if execution owns the repository lock, Lemurs restores a valid draft candidate and retains the plan.

`lemurs validate-plan PLAN` checks `plan.md` before approval; add `--revision` to check exactly `revision.md`. Use `--feedback` to check exactly `feedback-candidate/revision.md` and its candidate classification against the real delivery context, including comment coverage, lessons, preserved approved sections and metadata, pending tasks, resolved questions, and task/group structure. Selectors cannot be combined or repeated. It validates drafts as prospective active plans and previews schema normalization without editing files, acquiring locks, or launching providers. Maurice runs it after resolving questions and before requesting approval. With `--revision` it also checks revision safety against the current plan. Preflight does not replace final activation, revision-safety, lineage, or Julien checks. Task `Change`, `Done when`, and `Verify` fields accept inline text, non-empty nested bullets, or both; `Approach` requires nested bullets.

`list-plans` shows ten supported plans, newest-created first, with alphabetical name ordering for timestamp ties. Repeat `--status` to filter before limiting, for example `lemurs list-plans --status draft --status completed`. `--all` removes the limit and appends unsupported plans alphabetically; status filters always exclude unsupported plans. `lemurs list-plans --connected PEER --all` requests a complete connected inventory; connected listings do not accept status filters. Interactive choosers and `--latest` remain independent of the display limit.

`lemurs list-plans --json` prints `{"interface": 1, "plans": [{"plan", "status", "updated_at", "stage"}]}` for the same plans and order as the prose listing, including filters and `--all` (unsupported plans have status `unsupported`). `stage` comes from the delivery record (a correction reports its delivery's stage), is `merged` once [`lemurs pr PLAN --merged`](delivery.md#after-the-merge) recorded the merge, is `planning` without a record, and is null when unreadable. The listing never asks GitHub. `updated_at` is the frontmatter `updated` value, else the last plan event, else the plan file's modification time. The schema is `$defs/listing` in [`schemas/status.schema.json`](schemas/status.schema.json). `--connected` does not support `--json` yet.

Mort checkpoints and feedback/guidance meetings tolerate updates under `refs/remotes/` and newly added tags, including lightweight and annotated tags fetched during execution. Tags present in the captured baseline cannot move or disappear; annotated tags are compared by tag object ID, even when their target commit is unchanged. Newly accepted tags become protected when captured in the next baseline. Local branches named by the delivery (including a correction plan’s parent delivery) and its base branch remain protected, as do stash refs, Lemurs refs, and other nonremote namespaces. Unrelated local branches may be created, moved, or deleted, including by another worktree. Mort also requires unchanged HEAD and the recorded execution branch, including during interrupted-run recovery. After installing this fix, resume a run stopped only by new tags or unrelated branch changes with `lemurs mort PLAN`; old checkpoints work unchanged; no checkpoint edits, branch resets, or tag deletion are needed. Recovery preserves staged, unstaged, and untracked work and uses normal recovery-budget accounting. Validation compares baseline and final snapshots, not intermediate ref activity; tag additions are allowed regardless of who created them.

Maurice can remain open on a different plan throughout implementation, repeated PR corrections, CI, and handoff. Save or approve that plan at any time; execute it later with an explicit `lemurs mort PLAN`. New-plan meetings inspect a detached view of their pinned base commit, even if the shared checkout switches branches or the base advances. Started revisions inspect their recorded execution checkpoint; unmerged changes from another plan are not part of its starting code. For an unactivated draft, explicitly ask Maurice to refresh onto the latest recorded base in the same conversation. Approved or implemented plans retain their original-pin compatibility workflow.

Planning captures private instructions and knowledge before building its prompt. Explicit instruction edits use an isolated candidate and retain confirmation; publication requires an unchanged baseline and idle repository execution. Otherwise the proposal is retained with a resumption message. A correction's recorded guidance publication cannot be overwritten by a concurrent meeting's cleanup. Stale knowledge lessons retain their original evidence and require fresh review against current content within the recovery budget; conflicting guidance still needs a decision.

Before first implementation, Mort compares approved private guidance under the execution lock. Unchanged guidance starts directly; changed guidance requires a read-only Julien compatibility review of the unchanged plan and pinned source. Required plan changes return to Maurice for renewed approval. Evidence is reused only for the same plan, source pin, and guidance revision. Knowledge-only changes do not invalidate approval.

Repository execution remains exclusive and same-plan meetings remain locked; there is no automatic scheduling or stacked-PR behavior.

The underlying coding agent identifies itself as Maurice during planning and replanning, Mort during implementation, and Julien or Clover during review; Lemurs does not assign a role name or persona to the user. Maurice opens without a synthetic user message while its workflow and plan context remain in the provider's session instructions. A new placeholder draft asks you for the problem and desired outcome before inspecting the repository; the plan name is never treated as the goal. Maurice saves unfinished meetings as drafts and asks for approval inside the meeting. Once Maurice marks a plan or interactive revision active, Lemurs validates and applies it without a duplicate CLI approval prompt. Active-plan candidates use `revision.md`, retained candidates are normalized to draft, and completed task sections remain immutable. Mort treats each approved approach as binding for behavior, architecture, interfaces, and constraints, while adapting harmless repository drift in names, paths, or local mechanics and reporting that adaptation. Material divergence requiring a consequential decision is a blocker. Review-driven Maurice proposals remain drafts until Julien approves them. If you explicitly ask Maurice to delete the current plan, Lemurs retains the separate destructive confirmation. Mort accepts active plans only and never skips a blocked task.

`delete-plan` removes a plan created in collaboration with Maurice. Explicit names may identify supported or unsupported plans, and its chooser exposes both; `delete-plan --latest` considers current-contract plans only. Deletion asks for confirmation before permanently removing the plan, its live data, and every archived execution; pass `--yes` (or `-y`) to skip confirmation in scripts. Recorded delivery PRs, including archived executions and correction-parent deliveries, must be verified as merged. Open, closed-but-unmerged, or unverifiable PRs block deletion; use `lemurs delete-plan PLAN --force` to abandon them, or add `--yes` for scripts. Plans without recorded PRs need no GitHub API access, but may still need Git access to `origin` for the retention check below. Follow-up plans remain independently named plans, so delete a lineage in the order you intend.

## Autonomous terminal output

Autonomous Mort writes lifecycle and transcript output for Mort, Julien, and any Maurice replan to stdout.
Connection, waiting, warning, and deprecation messages go to stderr. Concise
output is the default; it suppresses provider narration and tool progress while
showing plan and task ordinals, role boundaries, outcomes, session telemetry,
retained report paths, and a final run summary:

```text
Plan: email-registration
Mort attempt 1/6 for task 1/3: T001 - Add the registration service operation
Mort session started [14:08:47]: codex (model: provider default, reasoning effort: model default)
Mort session finished [14:08:52]: status success, elapsed 5s, input 12 345, cached 2 000, output 856
Mort outcome: done
Report: .lemurs/plans/email-registration/runs/20260719T223005Z-T001.md
Julien task review 1/6: T001
Julien review outcome: approve
Review: .lemurs/plans/email-registration/reviews/20260719T223010Z-T001-review.md
```

Session start and finish timestamps use local 24-hour time (`HH:MM:SS`) and
retain their original values when followed or replayed.

Use `lemurs follow --verbose` to see decoded provider narration, readable tool
progress, and compaction notices alongside lifecycle output. Detailed events are
recorded during ordinary Mort runs for following and replay. Hidden reasoning,
thinking content, and raw provider JSON are never printed. Direct Mort output
stays concise. `--max-retries` applies in autonomous and interactive modes.

Mort attempts and Julien reviews use `current/(max-retries + 1)`. The retry
budget also bounds blocker-review retries, guided Mort recovery, and review-driven
Maurice replanning and candidate-review cycles; recovery never resets it.

Autonomous Mort, Julien, and review-driven Maurice automatically wait through
temporary provider usage limits without spending retries, even with
`--max-retries 0`. Lemurs waits until a reported reset plus 60 seconds, or 15
minutes when the reset is missing, invalid, or expired. Repeated limits keep
waiting, including weekly limits. The same role resumes with its model,
permissions, retry count, and retained work; inspect-and-continue guidance includes
refreshed worktree status. Each launch has a fresh result capture.

Detection uses Claude's rejected
[`rate_limit_event` and assistant `rate_limit` errors](https://code.claude.com/docs/en/agent-sdk/typescript#sdkratelimitevent),
and explicit usage-limit codes or recognized messages in Codex's
[`error` and `turn.failed` events](https://learn.chatgpt.com/docs/non-interactive-mode).
Warnings, successful provider recovery, narration, and tool output do not trigger
waits. Authentication, billing, context exhaustion, and other failures keep their
normal handling. Quota waits recheck the retry deadline at least once per minute of awake time, including after system sleep. Locks and followers stay active, and macOS sleep prevention
covers the wait. Ctrl-C cancels it and releases its child processes and locks.
Keep Lemurs running; waits do not survive exiting Lemurs or rebooting.

Every fresh autonomous provider session records exact start and finish
timestamps, elapsed seconds, provider status, final response, total input tokens,
cached-input subset, output tokens, and current context remaining when the
provider exposes trustworthy fields. Lifecycle numbers use ASCII space grouping,
and lifecycle output omits context remaining when it is unavailable. Retained
reports keep raw numeric values and record unsupported, malformed, or older fields
as `unavailable`. Lemurs never infers context remaining from a model
window by subtracting cumulative processed input. A task that was already
blocked before Mort would launch a provider records `not run` in its retained
report instead. Successful run totals aggregate token categories only when every
started session provides that category; context remaining is not aggregated.
Each physical session is counted once, and its elapsed time excludes quota waits.
Retained reports include optional quota-wait history with interrupted-session
telemetry and wait timing; their usual session fields describe the final launch.

Compaction diagnostics cover directly launched autonomous Mort and Julien sessions,
excluding provider-created subagents. Claude `system` / `compact_boundary` notices
appear as completed compaction events arrive; Codex notices appear after each
provider session exits, using only the matching thread's local session file under
`${CODEX_HOME:-$HOME/.codex}/sessions`. `follow --verbose`
show role-labelled notices; concise output is unchanged.

Reports retain counts, timestamps, session identities, and supplied numeric metadata,
never compacted conversation content or summaries. Counts accumulate across quota
continuations and reset for each task attempt or review. Coverage is `complete`,
`partial`, `unavailable`, or `not run`. Zero requires complete observation with no
compactions; missing fields in reports mean unknown. Missing Python 3,
missing or ambiguous Codex session files, and unreadable telemetry retain an
availability reason without affecting the task outcome. Interactive telemetry is
unavailable. There is no background watcher; telemetry written after the final
session-file read is not observed. Retrospectives use the selected plan's reports
under Lessons to relate compaction to scope, exploration, retries, and tokens;
compaction alone does not show wasted work or poor planning.

Mort's structured result includes `LEMURS_LEARNINGS` for concise, durable repository-specific execution facts and corrected setup or verification paths discovered after avoidable detours. Generic advice and task-specific implementation details do not belong there; `none` is valid. All five Mort result fields are required in autonomous and interactive execution, so omitting `LEMURS_LEARNINGS` invalidates the result. Autonomous Mort retries malformed or knowledge-mismatched results within the existing retry budget, retaining implementation, verification, and missing fact text for correction. Interactive Mort stops with diagnostics and the task pending. Mort searches relevant retained live run and review reports across plans before environment probes and by exact diagnostic after unfamiliar failures, excluding restarted execution archives. It reads source-qualified excerpts and reverifies applicable facts before adding them to knowledge. History cannot establish current completion, waive prerequisites, or grant permissions. Every new run report contains `## Repository Learnings` for `done`, `retry`, and `blocked` outcomes. Reports missing this or any other required identity, outcome, telemetry, summary, or verification field are unsupported when consumed.

Terminal colors are restrained: bold plan/task headings, cyan Mort, blue Julien,
magenta Clover, and bold Maurice in the default foreground. Success is green;
waits, retries, and warnings are yellow; blocked outcomes, failures, and escalation
are red. Session timestamps are gray. Prerequisite waits stay yellow even when their explanation mentions
blocked work. Narration, tool text, telemetry, and paths keep the normal foreground.
Team retrospectives use the same participant palette, blank lines between turns,
bold headings and prompts, green done commitments, and yellow open or dropped
commitments. Approval prompts and draft notices are yellow; approval confirmation
is green. Reply content is unchanged, and `retro --list` stays plain.
Colors require a terminal, a nonempty `TERM` other than `dumb`, and an empty or
unset `NO_COLOR`; stdout and stderr are checked independently. Redirected output,
stored events, and reports remain plain. No locale or UTF-8 check is required. The
workflow uses Bash, awk, and Python 3. `install.sh` installs
the executable, and the built-in instructions and helper libraries under
`share/lemurs/` and `share/lemurs/versions/VERSION/`. A build reads its own
version's copies, so a run that is live during an upgrade keeps its own prompts and
helpers; the executable is replaced last.

## Following Runs

`lemurs follow` replays the active autonomous Mort run from its first event,
follows Mort, Julien and Clover reviews, and any Maurice replan live, stays open for later runs, and
supports multiple simultaneous followers:

```bash
# Terminal 1
lemurs follow --verbose

# Terminal 2
lemurs mort email-registration
```

If the runner exits while its lock remains, an attached follower prints any remaining events, reports the inactive PID once, and waits for the next run. A follower started after the runner exits skips the abandoned stream. Followers leave the lock and event file in place.

## Exit codes

`lemurs mort`, `lemurs pr PLAN --fix` and `lemurs pr PLAN --handoff` exit with one
of these codes, so a caller can decide what to do from the code alone. `lemurs
maurice PLAN --message` follows it too: it passes through the code of the Mort run
it starts, exits 0 for an approval with `--no-start`, 3 when questions remain or
an approval is still needed, 4 when another execution is active and Mort was not
started, and 5 when Lemurs refuses the candidate (see [planning](planning.md)).
Interactive `maurice` keeps exit 1 for errors. `lemurs pr PLAN --review --message`
and `lemurs pr PLAN --withdraw` follow it as well: 0 decided or withdrawn, 3 when
the review stays unfinished or no authority covers the decision (see
[delivery](delivery.md#review-without-a-terminal)).
`lemurs --version --json` lists `exit-codes` in `capabilities`.

| Code | Outcome | Caller action |
|---|---|---|
| 0 | Finished, or a clean stop (`--one-task` step done, `lemurs stop` checkpoint) | continue or done; the caller knows which it asked for |
| 2 | Coordination or prerequisite contract failure | fix the connected plans, then retry |
| 3 | Escalated: the next step needs a human decision | notify; see `lemurs pr PLAN --json` `blocker` |
| 4 | Failed, transient: the same command may succeed later | retry later |
| 5 | Failed, permanent: needs a fix before retrying | notify |
| 64 | Invalid usage (every `lemurs` command) | fix the invocation |
| 130 | Cancelled | none |

Ctrl-C (SIGINT, SIGTERM or SIGHUP) during a Mort session ends the provider, records the attempt's checkpoint and
report, leaves the task pending and exits 130, also when the signal ended the reader of Lemurs' output (such as
`lemurs mort PLAN | tee log`). `lemurs maurice PLAN` can then revise the plan from that checkpoint at once; a later
`lemurs mort PLAN` resumes with the attempt's work retained. A process killed outright (SIGKILL, power loss) records
no checkpoint: resume it with `lemurs mort PLAN` before a revision.

Waiting for a prerequisite or a provider usage limit is not an exit; Mort waits
in-process. Escalations include a reviewer `escalate` verdict, an interactive Mort `blocked` result, an exhausted
review or blocker-recovery budget that blocks a task, a first unfinished task
that is already blocked, and feedback, guidance, history or base-compatibility
decisions. A failure is transient only when Lemurs stops on something outside the
repository that clears by itself: an interactive Mort or base-compatibility
planning provider that exited nonzero, a guidance-compatibility review whose
provider failed, another live Lemurs process holding the lock, or colleague PR
checks that never reported during handoff. A provider error that mentions
authentication, credentials or permissions, or a prompt-size rejection, is
permanent. Everything else is permanent, including a dirty checkout, an invalid or
malformed provider result, protected-state violations, an unsupported plan
contract, setup or verification failures, and an exhausted Mort retry budget
(rerunning needs a larger `--max-retries`). Other commands keep exit 1 for errors.

## Plan event log

Every Mort run (including `pr --fix` and `--handoff`) appends JSON lines to
`.lemurs/plans/PLAN/events.jsonl`. Correction and feedback plans write to their
delivery parent's log; `plan` names the plan that produced the event. The log is
never pruned and is removed only with the plan.

```json
{"seq":7,"at":"2026-07-17T09:00:00Z","run":"2026-07-17T08:59:12Z-4242","plan":"registration","type":"commit","data":{"task":"T001","sha":"…","subject":"…"}}
```

| Type | Data |
|---|---|
| `run_started` | `pid`, `command`, `args`, `mode` |
| `run_ended` | `status` (exit code), `outcome`: `completed`, `stopped`, `escalated`, `failed-transient`, `failed-permanent`, `cancelled`, `coordination-failed`, or `usage` (see [Exit codes](#exit-codes)) |
| `attempt_started` | `task`, `attempt`, `max_attempts` |
| `session_started` | `role`, `agent`, `model`, `effort`, `task`, `kind` (reviews and Maurice only) |
| `session_finished` | `role`, `status`, `elapsed_seconds`, `input_tokens`, `cached_input_tokens`, `output_tokens` |
| `review_verdict` | `role` (`lemurs` for a combined gate), `kind`, `task`, `result`, `feedback` (first line, 300 characters), `report` |
| `failure` | `task`, `attempt`, `outcome` (`retry` or `blocked`), `cause`, `report` |
| `retained_work` | `task`, `attempt`, `files` |
| `commit` | `task`, `sha`, `subject` |
| `waiting` / `resumed` | `task`, `reason` |
| `escalation` | `task`, `decision` |
| `approval` | `decision` (`plan`, `correction`, `no-change` or `withdrawal`), `authority` (`user` or `delegation`), `scope` (the delegation scope relied on, else null); a withdrawal adds `correction` and `reason`. Written by `maurice --message`, `pr --review --message` and `pr --withdraw` when a decision is applied, outside any run (`run` is null) |
| `completed` | `draft_pr` (when published), `retro_needed` |

Token counts and elapsed seconds are numbers, or `"unavailable"`. Poll without
blocking:

```bash
lemurs follow registration --json --since 41
```

This prints every event with a greater `seq` and exits 0; a missing log prints
nothing. `seq` increases by one per appended event in each log. Writers hold an
exclusive lock and append each line with one write. Readers skip a torn or
unparseable line, and the next writer starts a fresh line and continues after the
highest valid `seq`. A failed append only warns; it never changes the run.
Session integrity audits allow the log only to grow: a truncated, rewritten,
replaced or deleted log stops the run like any other protected-file change.

## Interactive Mort results

Interactive Maurice and Mort deliver complete instructions through private temporary files, keeping large prompts out of arguments and the environment. Claude uses `--append-system-prompt-file`, preserving its default system instructions. Codex requires **CLI 0.134.0 or later** for [file-based profiles](https://learn.chatgpt.com/docs/config-file/config-advanced#profiles). Lemurs writes only `developer_instructions` in a unique profile under the existing `CODEX_HOME` (or `~/.codex`), preserving configuration and credentials. Before launching Codex, `debug prompt-input` must show the complete instructions in a developer message; unavailable inspection or conflicting project configuration stops the session with a diagnostic. Temporary files are removed after success, provider failure, and handled interruption.

Interactive Codex and Claude keep their live terminals and existing approval behavior. Before each launch, Lemurs creates a private `.mort-result.XXXXXX` file in the selected plan directory and supplies its absolute path. Mort must replace its contents with exactly one complete contract before responding: `LEMURS_OUTCOME`, `LEMURS_SUMMARY`, `LEMURS_VERIFICATION`, `LEMURS_DETAILS`, and `LEMURS_LEARNINGS`, in that order. All values must be nonempty; the outcome must be `done`, `blocked`, or `retry`. Only the summary may span multiple Markdown lines. Corrections replace the file rather than append another result.

Lemurs accepts only a regular, non-symlink result file after a successful provider exit. Terminal output is diagnostic evidence only, never a fallback result source. Missing, malformed, unsafe, or unreadable results and provider failures stop immediately, preserve work, leave the task pending, and skip confirmation, Julien, and automatic commits—even when retries remain. Handled cancellation exits 130. The failure report links a private diagnostic directory under the plan’s `runs/`, containing the terminal capture and safely captured result contents, and records the provider exit status and validation failure. Diagnostics survive temporary-file cleanup and are not automatically supplied to another model.

For valid results, explicit Enter accepts the displayed outcome default; EOF stops with the task pending and retains diagnostics. Valid `retry` results confirmed as pending and Julien correction requests still use the existing retry budget. Each attempt gets a fresh result file, and all other protected plan files remain audited.

## Guide a running plan

From a second terminal in the controller checkout, send a hint or request a change to the current execution.

```bash
lemurs messages guide registration "The seed task generates the failing fixture."
lemurs messages guide registration --body-file guidance.md
lemurs messages inbox registration
```

Use `--body-file -` to read stdin. The command prints the immutable message ID and `queued` once saved. The current command can finish before the agent checks its inbox. Follow the run or read its retained reports for the ID and disposition. In-scope changes to unfinished work go through reviewed replanning. Scope changes require an interactive Maurice decision. Final code approval closes intake for that execution.

## Queue an unplanned request

Write down a feature request or bug report for this checkout before any plan exists. Requests have no plan or base pin.

```bash
lemurs messages request "Login fails on Safari after the session expires."
lemurs messages request --subject 'Export to CSV' --body-file idea.md
lemurs messages request --source https://linear.app/acme/issue/PRO-219 \
  --source-label 'Linear PRO-219' "Login fails on Safari after the session expires."
lemurs messages requests
```

The subject defaults to the first body line. In a later meeting, Maurice is told how many requests are open and lists them when you ask. Choosing one runs `lemurs messages adopt REQUEST-ID PLAN`. To start a plan from requests directly, use `lemurs maurice --new PLAN --requests ID[,ID...]` or `--open-requests` (see [planning](planning.md#plan-from-requests)).

A request is adopted only when its plan is approved. While a plan is a draft, or has a revision awaiting approval, `adopt` only claims the request for it: the request stays `open`, the listing marks it `[claimed by PLAN]`, and `messages show` adds a `Claimed by:` line. Approving the plan or revision adopts every claimed request still open and clears the claims; one dismissed meanwhile is skipped with a warning. A retained draft keeps its claims; deleting the plan or abandoning the revision releases them. On an active plan with no revision awaiting approval, or a completed plan, `adopt` adopts at once. A request claimed by one plan cannot be claimed or adopted by another. Claims are stored in `.lemurs/plans/PLAN/request-claims.json`. `lemurs messages dismiss REQUEST-ID --reason TEXT` closes one without a plan. Adoption and dismissal are final; `requests --all` shows closed requests. Requests come from outside agent sessions: you, or a tool acting for you such as an orchestrator. Agent sessions cannot create them.

`--source URL` records where a request came from and may be repeated (up to 20). URLs must be `http` or `https` with a host, contain no spaces or control characters, and be at most 2048 characters. `--source-label TEXT` names the source in one line of at most 200 characters, such as `Linear PRO-219` or `Slack #mobile`, and requires at least one `--source`. Invalid provenance exits 64 and writes nothing. `requests` and `messages show REQUEST-ID` print the label as `Source:` and each URL as `Source URL:`, so Maurice can cite them.

With `--json`, stdout is exactly one JSON line:

```json
{"interface":1,"id":"<sha256>","subject":"Login fails on Safari after the session expires.","state":"open"}
{"interface":1,"requests":[{"id":"<sha256>","subject":"...","created_at":"2026-12-09T10:00:00Z","sources":["https://linear.app/acme/issue/PRO-219"],"source_label":"Linear PRO-219","state":"adopted","plan":"safari-login","reason":null,"claimed_by":null}]}
```

The first comes from `request --json`, the second from `requests [--all] --json`, which lists the same requests in the same order as the prose listing. `state` is `open`, `adopted` or `dismissed`; `plan` is set for adopted requests and `reason` for dismissed ones. `claimed_by` names the plan an open request is claimed by, otherwise `null`. Requests without provenance have `"sources":[]` and `"source_label":null`.

Each request is an immutable file `.lemurs/messages/requests/<id>.md` whose ID is the SHA256 of its canonical JSON record. A request without provenance keeps the original `lemurs_request: 1` record with exactly `subject`, `body` and `sent`, so older Lemurs versions still read it. A request with provenance is written as `lemurs_request: 2` and adds `sources` and, when given, `source_label`. Records with other fields, or that differ from their ID, are rejected as invalid or modified.

## Retained executions and worktrees

Existing execution archives, reports, retrospective records, follow-up lineage,
worktrees, and configuration remain intact. Historical execution archives remain
readable; their evidence does not establish current execution completion.

New verification and delivery worktrees live outside the checkout under
`${XDG_STATE_HOME:-$HOME/.local/state}/lemurs/worktrees/<checkout-key>/<plan>/`.
The key hashes the canonical checkout path; `.lemurs/worktree-storage.json` pins
the absolute location so later environment changes do not strand retained work.
Storage inside any Git checkout is rejected.

Reviewers receive temporary tooling access to their selected external checkout,
with the existing source-integrity audit. Bulk edits must still use explicit paths
or Git-selected source files: relocation protects against accidental repository
traversal, not explicit writes elsewhere on the filesystem.

## Prepare a fresh worktree

After `lemurs init`, create a Bash script in the original checkout if your verification command needs files that Git leaves out. For example, a Node project with a committed `package-lock.json` and ignored `node_modules/` could put the following in `.lemurs/worktree-setup.sh`:

```bash
set -e
npm ci
```

Use the setup command appropriate for your project. Register the script before starting Mort, then check the saved value:

```bash
lemurs config set worktree-setup .lemurs/worktree-setup.sh
lemurs config get worktree-setup
```

This project-only
setting defaults to `none` and also accepts `worktree_setup`. Supply a readable,
repository-relative Bash script; absolute paths, traversal, and symlinks (including
parent directories) are rejected. Lemurs resolves the script in the original
checkout and runs `bash <resolved-script-path>` with the verification worktree as
the working directory and `LEMURS_SOURCE_ROOT` set to the original checkout. Configuration is never
executed as shell code.

The script must be idempotent: setup runs after each assembled logical group,
including empty groups and correction/colleague delivery, and before exposing
new or reused TDD red checkouts to reviewers. Group manifests can change between
runs. Before each group's setup, preparation removes the worktree's ignored files
(`git clean -fdX`), so build output of an earlier group never reaches a later
group's checks; setup recreates the dependencies every group needs.

Paths the setup script owns and can reuse, such as a cloned `node_modules`, can be
kept between groups so setup need not recreate them each time:

```bash
lemurs config set worktree-setup-keep node_modules
```

The value is project-only: `none` (default) or comma-separated repository-relative
paths without glob characters. It applies only while `worktree_setup` is set, and
only to those paths: every other ignored file is still removed. A kept path is
not reset between groups, so name only paths the script itself checks and refreshes
(an idempotent script that reuses a copy only when its inputs match). Never name
build output such as `build/` or `target/`. Git cannot keep a path whose parent
directory is itself ignored; name the ignored directory instead. Only ignored dependencies and artifacts may change; Lemurs stops if HEAD,
the staged index entries, tracked content, or nonignored files change in either
checkout. This is a post-execution integrity check, not a sandbox or rollback.
The repository owns dependency installation/copy policy and prerequisite checks.
Setup output, script path and hash, exit status, and retained worktree location
are recorded under the plan's `worktree-setup/` directory separately from approved
TDD evidence.

Without a setup script, a TDD red checkout holds no ignored dependencies, and
Julien installs them there in every review. Anything a reviewer adds that Git
does not ignore in that checkout stops the run. That includes a `node_modules`
symlink when the ignore pattern is the directory-only `/node_modules/`.

Setup failures stop before regrouping or agent retries. Use `lemurs pr PLAN` for
the failed phase, command, status, evidence, and recovery command. Repair the
script for **fresh** worktrees, then run `lemurs mort PLAN`; retries preserve the
failed checkout and logs but assemble another checkout. A failed check is rerun
once before regrouping (a flaky check passes the second time); a check that fails
twice still uses grouping or reviewed corrections. Mort's chooser and `--latest`
include completed plans with unfinished delivery, while settled author/colleague
review and no-change deliveries are excluded. Maurice keeps completed plans
immutable; resume their delivery through Mort.

Mort commits each task with staged changes after Julien and Clover approve it, using the task title as the commit message. It never commits before review approval. A new delivery requires a clean worktree. Mort preserves retained task changes and includes them in the approved task commit. When the same task has retained retry, review, or requested-rework evidence, Mort also supplies that evidence to the next fresh session. Lemurs stages with `git add -A`, inspects the staged diff, and records the full commit hash when it creates a commit. Tasks without staged changes complete without a commit.

Commit failures retain the task in review and preserve its work for recovery. Reports record `created`, `failed`, or `not attempted`, including the reason and Git diagnostic. Tasks with no staged changes record `not attempted` with reason `no changes`.

```bash
lemurs mort email-registration
```

### Manual worktree cleanup

`lemurs cleanup-worktrees [PLAN]` previews eligible worktrees, estimated bytes,
and reasons for keeping others in the current repository. Add `--yes` to recheck
and remove them. The plan must be completed and GitHub must verify that its
colleague PR (or author draft PR when no colleague PR exists) merged. Correction
plans use their parent delivery. Open or closed unmerged PRs, unavailable GitHub,
unfinished corrections, pending preparation, and publication recovery block cleanup.

Cleanup retains plans, reports, approvals, patches, branches, and execution history.
Separate durable receipts allow historical evidence validation after removal without
rewriting approvals. Operations needing a checkout still require one. A missing
checkout without a receipt needs recovery; cleanup does not recreate or certify it.

Both cleanup and `delete-plan` preserve locked, foreign, unregistered, symlinked,
submodule, unexpectedly changed, or unverifiable worktrees, and commits without
surviving Git refs. Other execution and planning sessions must be idle. There is no automatic cleanup or broad Git pruning.

Repositories last run with Lemurs 3.0 keep worktrees inside `.lemurs/.delivery-worktrees`.
Lemurs refuses provider launches, meetings and cleanup there until
`lemurs migrate-worktrees` (preview) and `lemurs migrate-worktrees --yes` move them,
unchanged, to external storage; execution and planning must be idle.

`delete-plan` (including Maurice's deletion prompt) shows associated worktrees and
space during deletion preflight. `--force` explicitly abandons an unmerged plan and its
local recovery history without checking GitHub. PRs and local branches remain unchanged. `--yes`
accepts removal of those worktrees as well as plan history. Every worktree must
pass preflight before any removal. If a commit has no retaining local branch,
remote-tracking branch, or tag, confirmed deletion refreshes `origin` branches once
and restarts the complete preflight. This can require Git network/authentication
access even without recorded PRs; missing/offline `origin` or a still-unretained
commit blocks deletion, including with `--force`. The refresh does not fetch tags,
prune refs, recurse into submodules, update local branches, or write `FETCH_HEAD`.
Ordinary cleanup previews never fetch. Removal failures retain history and report
partial progress for retry. Branches are retained. Ignored dependencies, build
output, and generated images inside removed worktrees are permanently lost unless
another copy exists. Uncertain worktrees remain and may continue using storage.
