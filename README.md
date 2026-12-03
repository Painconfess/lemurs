# Lemurs

Lemurs is a Bash CLI for collaborative planning and isolated coding-agent execution. It wraps the installed Codex or Claude Code CLI; it does not use provider APIs.

Maurice runs structured planning meetings inside a Git repository. Every task records a concrete implementation approach as well as its objective, completion condition, and verification. Mort executes every remaining task in order by default, opening a fresh coding-agent session and recording a separate result for each task. After Mort reports success, independent Julien (correctness and acceptance) and Clover (agreed conventions and readability) review schema-5 tasks and the full goal before completion. Julien can return work to Mort or request a narrow Maurice plan revision. Clover uses its own provider, model, and reasoning-effort configuration. Plans and retained reports live in the gitignored `.lemurs/` directory.

After a plan completes, `lemurs maurice PLAN --retro` runs an evidence-led review of whether the goal was actually achieved. The completed plan stays immutable regardless of the verdict.

## Install

Lemurs supports Bash 3.2 (including the Bash shipped with macOS) and is designed to remain portable to Windows Git Bash.

```bash
./install.sh
export PATH="$HOME/.local/bin:$PATH"
lemurs --version
```

Choose another installation root with `./install.sh --prefix DIR`. An update replaces the executable and built-in instructions without touching project plans:

```bash
git pull --ff-only
./install.sh
lemurs --version
```

### Reviewed tests-first development

New feature and bug-fix plans use **tests → Julien and Clover → implementation → Julien and Clover**, with a fresh Mort session for each task. Schema 5 requires one `TDD` field per task:

| Field | Task contract |
| --- | --- |
| `TDD: tests` | Write tests and demonstrate the intended behavioral failure. |
| `TDD: implementation T001` | Implement the behavior specified by tests task T001. |
| `TDD: correction T002` | Correct approved tests for unfinished implementation T002. |
| `TDD: exception` | Use Maurice's documented rationale and concrete alternative verification. |

Write these as task fields, for example `- TDD: tests`. Keep each tests/implementation pair together and in the same `Review Commits` group. Specify concrete commands in `Verify` and the intended failure in `Done when`. Julien evaluates behavioral adequacy, red-to-green evidence, exceptions, and regressions. Clover evaluates readable scenarios, assertions, fixtures, isolation, determinism, and maintainability. Existing code is context, not an automatic convention.

If approved tests are wrong, the existing blocker/replanning flow inserts a correction immediately before its implementation owner. Lemurs retains unfinished production work and captures the correction-only patch with a private Git index. Julien verifies the intended failure in a detached checkout of the owner's starting commit, with previously approved corrections and the current correction applied. Patch conflicts, tooling failures, skipped tests, unrelated failures, and unexpected passes cannot establish red.

Entry and task/correction patches, including binary additions and deletions, have no fixed size cap; every retained patch is checked against its SHA-256 hash. Approval records, review reports, and other metadata retain the 4 MiB read limit. If review preparation stopped with a retained patch and a red-checkout error, the next review attempt rebuilds the checkout and clears the error after success, preserving approvals, task state, working changes, and retry counts. Patch generation and application still use memory proportional to patch size.

Both reviews complete a correction without staging or committing. `--one-task` stops at that completion. The owner's later reviewed implementation commit includes its deferred corrections; unresolved owners block publication. Initial tests remain reviewed red checkpoint commits, while logical delivery commits combine tests and implementation and pass the planned group checks. Approved tests and supporting behavior are protected through instructions and review; independent regression additions are allowed.

Tests and implementation tasks each have five recovery retries by default. Corrections share their owner's remaining allowance across switches, interruptions, and resumes. Increase `--max-retries` explicitly to allow more recovery.. Retained reports and `lemurs pr PLAN` show ownership, deferred commits, evidence, and consumed recovery. PR-feedback correction plans inherit their parent's schema. Schema-5 feedback appends verified logical commits to the published head, preserving published history and retaining the physical task commits locally.

## Upgrading to 3.1.0

New plans use schema 5 with reviewed tests-first development. Only `lemurs: 5` is supported, including ancestors and handoff sources. Operational workflows require plans with valid `created` and `updated` metadata, an `Approach` on every task, an activation snapshot for active and completed plans, and a completion checkpoint for completed plans. Older plans and referenced artifacts are unsupported. Lemurs provides no migration command and never rewrites them automatically; recreate any work that must continue as a new current plan. Keep the old plan as reference, ensure completed work is committed in the new plan’s pinned starting point, then run `lemurs maurice --new NEW-NAME` and approve a fresh plan for the remaining work. Do not change the old schema number. `list-plans --all` shows old plans as `[unsupported]`; explicit deletion remains available.

Explicitly selecting an unsupported plan for Maurice, Mort, or retrospective work fails before plan mutation or provider launch. `--latest` and operational choosers ignore unsupported plans. `list-plans --all` identifies them as `[unsupported]`, while an explicit `delete-plan PLAN` can still remove them.

## Start a repository

```bash
cd path/to/git-repository
lemurs init
lemurs config set mort-agent codex
lemurs config set maurice-agent claude
lemurs config set julien-agent claude
lemurs config set clover-agent claude
lemurs maurice --new email-registration
lemurs mort email-registration
```

`init` is idempotent and adds `/.lemurs/` to the repository root `.gitignore`. It creates empty mode-`600` `.lemurs/instructions.md` and `.lemurs/knowledge.md` files when absent and never replaces either existing file. Providers are required configuration rather than `init` or command options: `mort_agent`, `maurice_agent`, `julien_agent`, and `clover_agent` each accept `codex` or `claude`. Init retains existing project values, copies available global values into the project, and finishes successfully while reporting any missing roles as `unconfigured`; it never detects a provider or borrows another role's value.

Mort defaults directly to autonomous execution; use `lemurs mort PLAN --interactive` for an interactive run. Legacy project/global `mort_mode` entries are ignored without rewriting configuration files. `mort_mode`/`mort-mode` configuration commands and `init --mort-mode` are no longer supported.

From a second terminal, run `lemurs stop plan-one && lemurs mort plan-two` to switch priorities. Stop waits for the current task’s approval, report, clean checkout, and lock release. Deferred correction edits can extend the wait until their owning task commits. Interrupting the waiter leaves its request pending. A blocker, failed handoff, or request after goal review begins returns nonzero. Resume with `lemurs mort plan-one`. Another process can acquire the released checkout before plan two.

Autonomous Mort uses `codex exec` or `claude -p`; interactive Mort starts each task separately and asks you to confirm its outcome before Julien review. Mort and review/replanning feedback retry five times after the initial attempt by default, for six total attempts; use `--max-retries N` in either mode to change the limit, including zero. Status 130 and blocked outcomes stop immediately. All roles share project-local tooling access. Configure extra writable directories with `lemurs config set writable-roots '/absolute/one,/absolute/two'`; every provider launch receives native `--add-dir` arguments. The comma-separated list accepts absolute paths containing spaces; `none` is the default and still permits workspace writes. Filesystem roots and relative paths are rejected, and the setting cannot be global. `mort_writable_roots` and `mort-writable-roots` remain compatibility aliases. Reads prefer stored `writable_roots`, then legacy `mort_writable_roots`, without rewriting configuration. Setting either spelling atomically writes the canonical key and removes the legacy entry. Maurice considers implementation and independent verification permissions, explains missing grants, and prints the complete replacement command without applying it. Use `lemurs mort PLAN --one-task` to retain the single-task workflow. By default, each role lets its selected provider choose its model. For reasoning effort, Codex uses the selected model's advertised default while Claude Code retains its provider-configured/default behavior.

Use `.lemurs/instructions.md` for human-owned private policy, authorization, preferences, and guardrails that should reach Maurice, Mort, Julien, and retrospectives without being checked in:

```markdown
- Never publish a release from a local feature branch.
- Ask before replacing the developer-owned integration database.
```

`.lemurs/knowledge.md` is the self-maintaining factual counterpart. Every role receives it as fallible, lowest-priority context; current repository evidence and all instruction layers override it. Mort and Maurice planning, revision, review-driven replanning, follow-up, and retrospective sessions maintain an isolated candidate with concise Markdown facts backed by repository paths or repeatable commands. Lemurs promotes a changed candidate only after the provider result and its normal plan, report, or retrospective artifact validate, and never overwrites a concurrent knowledge update. Julien reads a fixed, read-only session snapshot. Maurice can publish knowledge immediately while Julien reviews another plan in the same checkout; Julien keeps its original context. A private, append-only `.lemurs/.knowledge-publications` journal records validated publications as previous hash, resulting hash, and source artifact path. It is created lazily and retained without compaction. Candidate collisions still discard the stale candidate; knowledge is not merged. `LEMURS_LEARNINGS` remains per-run retrospective evidence. Newly generated non-`none` learnings must reproduce fact text in Mort’s candidate exactly, ignoring whitespace and line wrapping; unrelated edits do not satisfy synchronization. Valid `done`, `blocked`, and `retry` candidates can publish; failed providers and malformed or unsynchronized results cannot. A concurrent update discards the candidate without claiming it was saved; its report remains available.

Existing initialized projects need no migration or new `init` run. The next Mort or Maurice session creates a missing knowledge file; the next Maurice Ground pass can seed foundational verified facts, and later work maintains them incrementally without an extra provider session or eager scan.

An empty private-instructions file adds nothing to role prompts. The file must remain a regular file, never a symlink; if it is missing, sessions stop before provider launch and ask you to rerun `lemurs init` to restore an empty file. When it is non-empty, instruction precedence is Lemurs workflow and format contracts first, applicable checked-in `AGENTS.md` and `CLAUDE.md` repository instructions second, and private guidance last. The private file cannot override higher-priority rules. Maurice never edits it automatically, including after a retrospective recommendation, and applies no size cap or size warning; the user owns its contents. Interactive Maurice proposes changes in an isolated candidate only after an explicit user request. Lemurs displays the candidate diff after the session and asks `Keep changes to .lemurs/instructions.md? [y/N]`; accepting publishes edited or cleared contents with mode `600` only when execution is idle and the baseline is unchanged; otherwise the proposal is retained. Rejecting or reaching EOF leaves shared guidance unchanged without discarding otherwise valid planning or retrospective output. Deletion is invalid: Lemurs restores the original contents and permissions without offering confirmation, fails the session, and retains meeting artifacts without activating the plan or archiving the retrospective. Autonomous roles always restore private-guidance changes without confirmation.

Each task has one cohesive objective feasible in a fresh Mort session, with explicit approach, completion criteria, and verification. Existing `task_complexity` fields are ignored; new plans omit them. `--task-complexity` is no longer supported.

Maurice's Design checkpoint can produce written design, mockups, standalone interactive prototypes, or a combination, chosen through conversation. UI work does not automatically require a prototype. Optional `## Design` records layout, states, interactions, responsive behavior, entry points, and verification. Artifacts stay private in the plan's `.lemurs/plans/PLAN/design/candidate/`; Maurice receives an internal read-only fingerprint command and records `- Artifacts: <sha256>`. Remove discarded alternatives before the single complete-plan approval. Prototypes use local assets and sample data without dependencies, a backend, or a build pipeline; their code is disposable unless reuse is explicitly planned.

Approval retains exact bytes in `design/snapshots/<digest>/`. Mort, Julien, Clover, delivery corrections, and retrospectives receive verified absolute paths and inventories; later candidate edits cannot change requirements. Changed or missing bytes block approval or execution. Interactive revisions preserve earlier snapshots and completed history; autonomous replanning cannot change Design. Follow-up plans receive historical context only. Julien checks material fidelity and required screens, states, interactions, and viewport sizes using available visual tooling. Required visual inspection cannot be replaced by functional tests. Private artifacts are not available to remote PR reviewers unless explicitly published; Lemurs does not publish them automatically or manage preview servers.

After a successful terminal meeting, Lemurs offers `lemurs mort PLAN` for activated plans and approved revisions. It finishes validation, history, knowledge handling, and handoff publication, then releases planning locks before starting Mort. A saved draft instead offers `lemurs delete-plan PLAN --yes`, permanently deleting the draft and all retained data. Both prompts default to **No**; blank input or EOF keeps the plan. Unfinished revisions and failed or invalid meetings retain their recovery data without either prompt. Nonterminal invocations and retrospectives receive no new prompt. Investigations that find nothing to fix may end as drafts without invented implementation tasks.

New Maurice drafts, including follow-ups, use plan schema 5 and require Python 3. Standalone plans need no connections or coordination declarations. Lemurs owns the schema metadata; providers must preserve it. Maurice inspects relevant code, tests, configuration, instructions, documentation, and focused non-mutating checks before interrupting the user only for consequential uncertainty. Each task approach captures stable implementation intent, meaningful component or interface anchors, sequencing, compatibility and failure constraints, and testing—not line numbers or an exhaustive file list. Shared architecture belongs under `Decisions`; task-specific implementation belongs under `Approach`. Before one final approval request, Maurice walks through scope, decisions, task order, approaches, risks, and verification.

Under `## Tasks`, every task header uses exactly `### TNNN [pending|review|done|blocked] Title`, with three digits, a non-empty title, and file order matching execution order. Mort moves `pending` work to `review`; tasks require both Julien and Clover approval to move to `done`. Level-three headings are reserved for tasks and are invalid everywhere else; use task fields, nested bullets, or lower-level headings for task details.

Only plan schema 5 is supported. Other plans and candidates are not executable, retrospectable, or eligible for follow-up creation, and opening them never triggers migration.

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

Sessions opened with older binaries must be closed and reopened before receiving this exemption. Missing, mismatched, or abandoned ownership records retain the retrospective draft with a recovery diagnostic. Resolve the identified planning session, then reopen `lemurs maurice PLAN --retro`. Unexpected changes list affected paths and retain before/after fingerprints in the printed diagnostic directory. Normal completion and handled interruption remove temporary audit records.

At active-plan revisions Maurice checks the current execution’s individual Julien and Clover reviews against intervening Mort reports and earlier revisions. A repeated finding can change verification for unfinished tasks through revision approval. Ordinary Mort corrections proceed directly until a revision or completion.

Each new completion checkpoint triggers one autonomous Maurice analysis using the configured Maurice provider, model and reasoning effort. Its findings, evidence, knowledge publication outcome and proposed instructions appear in lifecycle output, in `history/completion-analysis.md`, and in the retained `history/analysis.events` log. If analysis is pending, resume with `lemurs mort PLAN`. Delivery can proceed independently. Older checkpoints retain their manual retrospective workflow.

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

## Retained executions and worktrees

Existing execution archives, reports, retrospective records, follow-up lineage,
worktrees, and configuration remain intact. Historical execution archives remain
readable; their evidence does not establish current execution completion.

New verification and delivery worktrees live outside the checkout under
`${XDG_STATE_HOME:-$HOME/.local/state}/lemurs/worktrees/<checkout-key>/<plan>/`.
The key hashes the canonical checkout path; `.lemurs/worktree-storage.json` pins
the absolute location so later environment changes do not strand retained work.
Storage inside any Git checkout is rejected.

Unmigrated or partially migrated worktrees block provider launches. Finish migration
using an earlier supporting Lemurs release before upgrading. Already-migrated
worktrees keep their historical paths and sealed evidence; Lemurs resolves them
through the pinned migration record and validates their ownership.

Reviewers receive temporary tooling access to their selected external checkout,
with the existing source-integrity audit. Bulk edits must still use explicit paths
or Git-selected source files: relocation protects against accidental repository
traversal, not explicit writes elsewhere on the filesystem.

Verification worktrees can prepare ignored dependencies and local artifacts with
`lemurs config set worktree-setup .lemurs/worktree-setup.sh`. This project-only
setting defaults to `none` and also accepts `worktree_setup`. Supply a readable,
repository-relative Bash script; absolute paths, traversal, and symlinks (including
parent directories) are rejected. Lemurs resolves the script in the original
checkout and runs `bash <resolved-script-path>` with the verification worktree as
the working directory and `LEMURS_SOURCE_ROOT` set to the original checkout. Configuration is never
executed as shell code.

The script must be idempotent: setup runs after each assembled logical group,
including empty groups and correction/colleague delivery, and before exposing
new or reused TDD red checkouts to reviewers. Group manifests can change between
runs. Only ignored dependencies and artifacts may change; Lemurs stops if HEAD,
the staged index entries, tracked content, or nonignored files change in either
checkout. This is a post-execution integrity check, not a sandbox or rollback.
The repository owns dependency installation/copy policy and prerequisite checks.
Setup output, script path and hash, exit status, and retained worktree location
are recorded under the plan's `worktree-setup/` directory separately from approved
TDD evidence.

Setup failures stop before regrouping or agent retries. Use `lemurs pr PLAN` for
the failed phase, command, status, evidence, and recovery command. Repair the
script for **fresh** worktrees, then run `lemurs mort PLAN`; retries preserve the
failed checkout and logs but assemble another checkout. Genuine verification
failures still use grouping or reviewed corrections. Mort's chooser and `--latest`
include completed plans with unfinished delivery, while settled author/colleague
review and no-change deliveries are excluded. Maurice keeps completed plans
immutable; resume their delivery through Mort.

Mort commits each task with staged changes after Julien and Clover approve it, using the task title as the commit message. It never commits before review approval. A new delivery requires a clean worktree. Mort preserves retained task changes and includes them in the approved task commit. When the same task has retained retry, review, or requested-rework evidence, Mort also supplies that evidence to the next fresh session. Lemurs stages with `git add -A`, inspects the staged diff, and records the full commit hash when it creates a commit. Tasks without staged changes complete without a commit.

Commit failures retain the task in review and preserve its work for recovery. Reports record `created`, `failed`, or `not attempted`, including the reason and Git diagnostic. Tasks with no staged changes record `not attempted` with reason `no changes`.

```bash
lemurs mort email-registration
```

## Commands

`lemurs --help` prints a compact catalog of the top-level commands. Use
command-specific help for complete usage forms, arguments, options, accepted
values, defaults, and examples:

```bash
lemurs init --help
lemurs config --help
lemurs maurice --help
lemurs mort --help
lemurs follow --help
lemurs list-plans --help
lemurs delete-plan --help
```

Global configuration is stored under `$XDG_CONFIG_HOME/lemurs/config`, falling back to `$HOME/.config/lemurs/config`.

Provider selection is configuration-only and role-specific:

```bash
lemurs config set mort-agent codex
lemurs config set maurice-agent claude
lemurs config set julien-agent claude
lemurs config set clover-agent claude
```

The underscore aliases `mort_agent`, `maurice_agent`, `julien_agent`, and `clover_agent` are equivalent. Each provider resolves project configuration, then global configuration, and is otherwise unconfigured. Mort requires `mort_agent`, `julien_agent`, and `clover_agent`; `maurice_agent` is required only when Julien requests replanning. Direct Maurice planning, retrospective, and follow-up work requires `maurice_agent`. There is no provider detection, cross-role fallback, or provider invocation flag. The removed `agent` key and `--agent` options fail with migration guidance. Existing `agent=...` lines are ignored and left untouched.

Model and reasoning settings use project configuration, global configuration, then their applicable built-in or provider-aware default. Mort defaults to autonomous execution; use `--interactive` for an interactive run.

Mort has one model setting shared by both providers. Set it for one project with either accepted key spelling, or globally for all projects:

```bash
lemurs config set mort-model gpt-5.4
lemurs config set mort_model claude-sonnet-4-5
lemurs config --global set mort-model provider/model-name
```

For a Mort run, model precedence is project `mort_model`, global `mort_model`, then the provider default. `lemurs init` retains project settings and inherits global settings when absent. Model names are passed through unchanged for Codex or Claude Code to validate, so changing `mort_agent` while retaining an incompatible model uses that provider's normal failure handling (autonomous Mort retries; interactive Mort stops). Use `default` to restore provider-selected behavior; Lemurs then omits the provider's `--model` flag:

```bash
lemurs config set mort-model default
lemurs mort email-registration
```

Mort also has one reasoning-effort setting shared by both providers. Configure it for the project or globally with either key spelling:

```bash
lemurs config set mort-reasoning-effort high
lemurs config set mort_reasoning_effort xhigh
lemurs config --global set mort-reasoning-effort medium
```

Reasoning-effort precedence is project `mort_reasoning_effort`, global `mort_reasoning_effort`, then `default`. `lemurs init` uses the same project/global/default resolution. Supported values are `default`, `none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`, and `ultra`; availability still depends on the selected provider and model. Lemurs sends an explicit effort to Codex as the invocation-scoped `model_reasoning_effort` setting and to Claude Code with `--effort`.

Use `default` to select the model's advertised default reasoning effort with Codex, independently of `model_reasoning_effort` in Codex configuration. Lemurs reads the effective Codex model only to resolve that model-default effort; it does not change Codex's own [default model configuration](https://learn.chatgpt.com/docs/config-file/config-basic). Claude Code receives no reasoning-effort override and retains its own configured/default behavior. If the installed Codex CLI cannot identify the model or its default effort, Mort warns and falls back to Codex's configured/default behavior:

```bash
lemurs config set mort-reasoning-effort default
lemurs mort email-registration
```

Maurice, Julien, and Clover have equivalent per-role model and reasoning-effort settings:

```bash
lemurs config set maurice-model default
lemurs config set maurice-reasoning-effort high
lemurs config set julien-model default
lemurs config set julien-reasoning-effort high
```

Existing projects must configure Clover explicitly; there is no fallback to Julien.
For example, to retain a Claude Opus selection:

```bash
lemurs config set clover-agent claude
lemurs config set clover-model claude-opus-5-5
lemurs config set clover-reasoning-effort medium
```

These are examples, not built-in defaults. Clover's model and effort default to
`default`. `lemurs config set clover-model MODEL` and `lemurs config set clover-reasoning-effort EFFORT`
sets those project values. Configuration changes affect subsequent sessions;
retained reviewer reports and reused approvals keep their original settings.
Combined review summaries reference those individual reports.

Mort and Maurice accept model and reasoning effort only through configuration, including follow-ups and retrospectives. Use `lemurs config set ROLE-model MODEL` and `lemurs config set ROLE-reasoning-effort EFFORT`; each role resolves project configuration, then global configuration, then defaults. Internally, review-driven replanning uses Maurice's configured model and effort, while each Julien or Clover review uses that reviewer's configured model and effort. Each role resolves its model-default reasoning against its own provider and preserves that provider's argument syntax.

Use `lemurs mort PLAN --fast` to request fast speed for the whole invocation.
This applies to Mort, Julien, Clover, and Maurice sessions in autonomous and
interactive execution, including retries, quota continuation, replanning, history
reviews, and nested correction runs. Omitted speed inherits provider settings.
The flag never changes saved configuration. Lifecycle output reports requested
speed, not verified effective speed. Codex receives `service_tier="fast"` and
`features.fast_mode=true`; Claude receives `--settings '{"fastMode":true}'`.
Native providers handle availability, model changes, fallbacks, and errors.
Fast mode increases usage charges; Claude may switch an unsupported model to Opus.

All Codex launches use workspace-write and network access. Autonomous Mort, Maurice replanning, and every Julien review use `--approve-for-me` with `approval_policy=on-request`, so native automatic review can evaluate escalation requests. That flag selects workspace-write itself and must not be combined with `--sandbox`. Interactive Codex sessions retain the provider's configured approval policy. An initial sandbox failure permits native escalation for necessary authorized work, or an equivalent permitted evidence path. Final approval rejection and explicit prohibitions remain terminal for the operation. Failed optional diagnostics do not block implementation, while explicit prerequisites such as Maven exclusivity still require evidence. See [Codex automatic review](https://learn.chatgpt.com/docs/sandboxing/auto-review).

Claude Maurice meetings/replanning and autonomous Mort and Julien use `--permission-mode auto`; interactive Mort retains its provider-selected mode. Auto requires a supported provider/model and can reject actions, retains explicit ask/deny rules, and may disregard broad interpreter allow rules. User/project rules and managed restrictions remain loaded; Lemurs never retries with bypass flags or broader permissions. See [Claude permission modes](https://code.claude.com/docs/en/permission-modes).

Every role prompt includes resolved roots, their source, and the launch permission mode. Roots grant directory access; provider-specific command grants, local service availability, and OS Automation/Accessibility permissions remain separate. Before expensive work, probe only the paths, commands, services, and devices required by the task. Report required checks still unavailable after permitted recovery as Mort `blocked` or autonomous Maurice/Julien `escalate`, with the operation, provider diagnostic, missing evidence, and applicable remedy. Never repeat rejected approval requests, violate explicit prohibitions, or claim unperformed verification passed.

Julien can run tests, builds, screenshots, emulator interactions, and explicitly authorized local fixture operations, writing generated artifacts to temporary or existing ignored build/output directories. Role responsibilities and project restrictions still apply: Julien cannot edit implementation, tests, configuration, plans, instructions, knowledge, retained evidence, Git staging/history, or permissions; Maurice keeps its document-editing boundaries. Existing mobile writable roots and backend-local caches need no guessed additional grants. Backend lifecycle and data changes require explicit task scope. Tooling access does not establish a plan dependency: unrelated planning may continue in either repository during review. Agents share cross-repository plan context through coordination commands, messages, and supplied handoff evidence rather than opening another repository’s plan files. Lemurs still internally validates referenced source plans for declared handoffs.

For execution reviews, including an interrupted quota session, Lemurs compares HEAD, staging, tracked changes, and nonignored untracked contents against the session's baseline, preserving Mort's existing dirty work. It checks the primary checkout and granted directories that are themselves Git checkout roots, without scanning cache trees. The current repository’s shared `.lemurs` configuration, instructions, knowledge contents, identity, and connections, plus the reviewed plan and its retained evidence, are checked separately. Other plans and persistent `.lemurs` state in extra writable repositories are outside this audit. Lemurs-owned locks, temporary knowledge candidates, normal knowledge-file `400`/`600` permission transitions, event streams, and the current session’s output/audit captures are excluded, including when `TMPDIR` is inside a checkout. The knowledge snapshot and its permissions remain protected. Live knowledge is audited under a short publication lock: the captured journal prefix must remain unchanged, and later records must form a continuous hash chain to the current file. Unrecorded edits, unsafe or malformed records, unexpected permissions, and incomplete publications stop review. Failed publications retain `.lemurs/.knowledge-publication-pending.*` diagnostics; inspect these and the journal before manually resolving the interruption. Other permission changes remain checked. An unexpected change stops execution before commits, plan updates, revision application, or retries. Diagnostics and unexpected source changes remain available for inspection; existing private-guidance restoration still applies. Concurrent activation prerequisite reviews instead protect the candidate and pinned source identity, allowing another execution to change the shared checkout; recorded guidance publications are audited separately. This detects changes after execution, provides no filesystem isolation, and does not reverse emulator or database state.

A Mort run can therefore use Codex for implementation and Claude Code for review and any requested replanning:

```bash
lemurs config set mort-agent codex
lemurs config set mort-model gpt-5.4
lemurs config set mort-reasoning-effort high
lemurs config set maurice-agent claude
lemurs config set maurice-model sonnet
lemurs config set julien-agent claude
lemurs config set clover-agent claude
lemurs config set julien-model opus
```

## Interactive Mort results

Interactive Maurice and Mort deliver complete instructions through private temporary files, keeping large prompts out of arguments and the environment. Claude uses `--append-system-prompt-file`, preserving its default system instructions. Codex requires **CLI 0.134.0 or later** for [file-based profiles](https://learn.chatgpt.com/docs/config-file/config-advanced#profiles). Lemurs writes only `developer_instructions` in a unique profile under the existing `CODEX_HOME` (or `~/.codex`), preserving configuration and credentials. Before launching Codex, `debug prompt-input` must show the complete instructions in a developer message; unavailable inspection or conflicting project configuration stops the session with a diagnostic. Temporary files are removed after success, provider failure, and handled interruption.

Interactive Codex and Claude keep their live terminals and existing approval behavior. Before each launch, Lemurs creates a private `.mort-result.XXXXXX` file in the selected plan directory and supplies its absolute path. Mort must replace its contents with exactly one complete contract before responding: `LEMURS_OUTCOME`, `LEMURS_SUMMARY`, `LEMURS_VERIFICATION`, `LEMURS_DETAILS`, and `LEMURS_LEARNINGS`, in that order. All values must be nonempty; the outcome must be `done`, `blocked`, or `retry`. Only the summary may span multiple Markdown lines. Corrections replace the file rather than append another result.

Lemurs accepts only a regular, non-symlink result file after a successful provider exit. Terminal output is diagnostic evidence only, never a fallback result source. Missing, malformed, unsafe, or unreadable results and provider failures stop immediately, preserve work, leave the task pending, and skip confirmation, Julien, and automatic commits—even when retries remain. Handled cancellation exits 130. The failure report links a private diagnostic directory under the plan’s `runs/`, containing the terminal capture and safely captured result contents, and records the provider exit status and validation failure. Diagnostics survive temporary-file cleanup and are not automatically supplied to another model.

For valid results, explicit Enter accepts the displayed outcome default; EOF stops with the task pending and retains diagnostics. Valid `retry` results confirmed as pending and Julien correction requests still use the existing retry budget. Each attempt gets a fresh result file, and all other protected plan files remain audited.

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
compactions; missing fields in older reports mean unknown. Missing Python 3,
missing or ambiguous Codex session files, and unreadable telemetry retain an
availability reason without affecting the task outcome. Interactive telemetry is
unavailable. There is no background watcher; telemetry written after the final
session-file read is not observed. Retrospectives use the selected plan's reports
under Lessons to relate compaction to scope, exploration, retries, and tokens;
compaction alone does not show wasted work or poor planning.

Mort's structured result includes `LEMURS_LEARNINGS` for concise, durable repository-specific execution facts and corrected setup or verification paths discovered after avoidable detours. Generic advice and task-specific implementation details do not belong there; `none` is valid. All five Mort result fields are required in autonomous and interactive execution, so omitting `LEMURS_LEARNINGS` invalidates the result. Autonomous Mort retries malformed or knowledge-mismatched results within the existing retry budget, retaining implementation, verification, and missing fact text for correction. Interactive Mort stops with diagnostics and the task pending. Mort searches relevant retained live run and review reports across plans before environment probes and by exact diagnostic after unfamiliar failures, excluding restarted execution archives. It reads source-qualified excerpts and reverifies applicable facts before adding them to knowledge. History cannot establish current completion, waive prerequisites, or grant permissions. Existing reports remain readable without migration. Every new run report contains `## Repository Learnings` for `done`, `retry`, and `blocked` outcomes. Reports missing this or any other required identity, outcome, telemetry, summary, or verification field are unsupported when consumed.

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
the executable, built-in instructions, and bundled JSONL decoder under
`share/lemurs/`.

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

## Mort review loop

Run an active plan through implementation and review:

```bash
lemurs mort email-registration
lemurs mort --latest --max-retries 5
lemurs mort email-registration --one-task
```

Each pending task receives a fresh Mort session. An accepted `done` result stores the Mort report, moves the task to `review`, and starts a fresh independent Julien session before any automatic commit. Julien returns one structured outcome:

- `approve` proceeds to Clover review for schema 5; both approvals are required to commit and mark the task `done`.
- `revise` returns the task to `pending` and supplies the retained review to fresh Mort.
- `replan` starts fresh Maurice on the narrowest in-scope revision. Maurice may change unfinished work or add ordered tasks but cannot alter completed tasks. Fresh Julien reviews the candidate before Lemurs applies it.
- `escalate` retains the evidence, blocks a task-level issue, and stops for a user decision through `lemurs maurice PLAN`.

A new autonomous Mort `blocked` result also starts Julien review by default. Julien returns `revise` with concrete guidance under the existing task contract, `replan` for a narrow Maurice revision and independent Julien candidate review, or `escalate` with the exact user decision or action required. Blocker review rejects `approve` and cannot complete or commit a task. A recovery revision must return the blocked task to `pending`; fresh Mort must report `done` and pass the normal code reviews before completion. Denied operations must escalate without repeating the denial or expanding permissions.

For a started schema-5 delivery blocked on a missing prerequisite file, supply the new file and reopen `lemurs maurice PLAN`. Ask Maurice to inspect and explicitly include it as a revision input in the normal approval walkthrough; it may also be supplied during the meeting, and the task may already be pending. After approval, resume `lemurs mort PLAN`. Lemurs preserves completed tasks and retained work, archives the selected paths, modes, hashes, and old/new checkpoint fingerprints, and requires fresh code review. Extra files, existing-file edits, deletions, ignored files, unexpected branches or commits, and initial dirty checkouts remain unsupported. Interrupted application retains evidence and requires a fresh Maurice approval; never manually rewrite a checkpoint.

For `zoar-prettify`, after installing the verified fix, reopen Maurice for the affected plan, explicitly approve the existing mockup as a revision input, then resume Mort. No manual checkpoint repair or project modification is part of this fix.

Correction entry snapshots remain immutable and identify the paths the correction changed. Red verification starts at the implementation owner's starting commit and replays approved earlier corrections. When a correction edits a file with inherited changes outside the approved test and correction paths, Lemurs applies only the edits since correction entry. If a hunk cannot apply, red verification retains the attempted patch and Git diagnostic. For all other touched paths, Lemurs uses the diff from the red baseline to the current file, including the corrected contents of dirty approved tests. On its next review, an unapproved correction can rebuild failed red evidence from its saved entry snapshot. Changed evidence requires fresh approvals. To recover a blocked correction, reopen `lemurs maurice PLAN`, approve the in-scope revision, then resume `lemurs mort PLAN`. Completed tasks, retained evidence, working files, the index, and consumed retry allowances are preserved; no restart or controller-state editing is needed.

Each blocker-review retry, guided Mort retry, or Maurice revision cycle consumes the same task retry budget. The initial blocker review runs even with `--max-retries 0`, but cannot launch corrective work. Malformed reviewer results consume bounded review retries; escalation, cancellation, integrity rejection, and exhausted recovery stop execution while retaining work and reports. Original Mort reports remain linked through blocker reviews and revision history. Recovery progress and report paths appear in lifecycle output and `lemurs follow`. If an autonomous run stops during the first Maurice proposal for a blocker, rerun the same Mort command. Mort resumes the charged attempt from the retained draft and Julien review when the revision history matches the active plan. Other pre-existing blockers require interactive Maurice recovery.

The `--max-retries` value bounds Mort retries and review/replanning feedback cycles; the default of five permits six total attempts. Interrupted `review` tasks resume the required reviews rather than rerunning Mort. Retained uncommitted task work is allowed while review or requested rework is pending. `--one-task` stops after one task is approved, except that approval of the final task proceeds to the required goal review.

Each schema-5 approval set retains immutable repository knowledge under the plan's `history/approvals/`, with its path and hash in `approval.json`. Julien and Clover receive the same retained content, including after interruption. Unrelated knowledge publications do not invalidate active reviews or accepted deliveries; new approval sets use current knowledge. Source, requirements, instructions, prerequisites, and retained evidence must still match. Live publication audits remain separate from reviewer context. Legacy accepted deliveries use the knowledge hash recorded at acceptance without rewriting sealed evidence; unfinished legacy reviews are retained only when their original snapshot still matches. A correction that publishes reviewed lessons still requires fresh code approvals.

After every task is done, Lemurs keeps the plan active and starts a fresh Julien review of the complete goal and acceptance criteria. Clover also must approve the same snapshot. Required approvals write the completion checkpoint and mark the plan completed. A replan can add reviewed in-scope work before completion; escalation leaves the active plan and immutable review evidence resumable. Task, blocker, revision, and final-review reports live under `.lemurs/plans/PLAN/reviews/` and are included in lifecycle output, completion checkpoints, retrospectives, and restart archives.

Without a plan argument, Maurice, Mort, and `delete-plan` show an interactive plan chooser. `maurice --follow-up` limits that chooser to completed parents. In scripts and other non-terminal contexts, supply a plan name or `--latest`.

Lock contention is fail-fast. Normal Maurice planning locks only its target plan, so meetings for different plans may overlap each other and may run while Mort works on another plan. Interactive follow-up planning holds the validated root, immediate-parent, and generated-child plan locks in stable ancestry order without taking the repository execution lock, so unrelated plan families remain available. A Maurice retrospective holds both the repository execution lock and its target plan lock so the audited repository state cannot change through Mort during the meeting. Mort holds both locks for its complete implementation and review run, and Maurice cannot open the plan it is executing. Initialization and project configuration require the repository lock. Direct restart and deletion require both the repository lock and their target plan lock. The repository execution owner remains available at `.lemurs/.lock/pid` for `lemurs follow`, while per-plan owners are recorded under `.lemurs/.locks/plans/PLAN/pid`. Maurice-requested deletion still asks for confirmation; if execution owns the repository lock, Lemurs restores a valid draft candidate and retains the plan.

`lemurs validate-plan PLAN` checks `plan.md` before approval; add `--revision` to check exactly `revision.md`. Use `--feedback` to check exactly `feedback-candidate/revision.md` and its candidate classification against the real delivery context, including comment coverage, lessons, preserved approved sections and metadata, pending tasks, resolved questions, and task/group structure. Selectors cannot be combined or repeated. It validates drafts as prospective active plans and previews schema normalization without editing files, acquiring locks, or launching providers. Maurice runs it after resolving questions and before requesting approval. Preflight does not replace final activation, revision-safety, lineage, or Julien checks. Task `Change`, `Done when`, and `Verify` fields accept inline text, non-empty nested bullets, or both; `Approach` requires nested bullets.

`list-plans` shows ten supported plans, newest-created first, with alphabetical name ordering for timestamp ties. Repeat `--status` to filter before limiting, for example `lemurs list-plans --status draft --status completed`. `--all` removes the limit and appends unsupported plans alphabetically; status filters always exclude unsupported plans. `lemurs list-plans --connected PEER --all` requests a complete connected inventory; connected listings do not accept status filters. Interactive choosers and `--latest` remain independent of the display limit.

Mort checkpoints and feedback/guidance meetings tolerate updates under `refs/remotes/` and newly added tags, including lightweight and annotated tags fetched during execution. Tags present in the captured baseline cannot move or disappear; annotated tags are compared by tag object ID, even when their target commit is unchanged. Newly accepted tags become protected when captured in the next baseline. Local branches named by the delivery (including a correction plan’s parent delivery) and its base branch remain protected, as do stash refs, Lemurs refs, and other nonremote namespaces. Unrelated local branches may be created, moved, or deleted, including by another worktree. Mort also requires unchanged HEAD and the recorded execution branch, including during interrupted-run recovery. After installing this fix, resume a run stopped only by new tags or unrelated branch changes with `lemurs mort PLAN`; old checkpoints work unchanged; no checkpoint edits, branch resets, or tag deletion are needed. Recovery preserves staged, unstaged, and untracked work and uses normal recovery-budget accounting. Validation compares baseline and final snapshots, not intermediate ref activity; tag additions are allowed regardless of who created them.

Maurice can remain open on a different plan throughout implementation, repeated PR corrections, CI, and handoff. Save or approve that plan at any time; execute it later with an explicit `lemurs mort PLAN`. New-plan meetings inspect a detached view of their pinned base commit, even if the shared checkout switches branches or the base advances. Started revisions inspect their recorded execution checkpoint; unmerged changes from another plan are not part of its starting code. For an unactivated draft, explicitly ask Maurice to refresh onto the latest recorded base in the same conversation. Approved or implemented plans retain their original-pin compatibility workflow.

Planning captures private instructions and knowledge before building its prompt. Explicit instruction edits use an isolated candidate and retain confirmation; publication requires an unchanged baseline and idle repository execution. Otherwise the proposal is retained with a resumption message. A correction's recorded guidance publication cannot be overwritten by a concurrent meeting's cleanup. Stale knowledge lessons retain their original evidence and require fresh review against current content within the recovery budget; conflicting guidance still needs a decision.

Before first implementation, Mort compares approved private guidance under the execution lock. Unchanged guidance starts directly; changed guidance (or an older approval without a snapshot) requires a read-only Julien compatibility review of the unchanged plan and pinned source. Required plan changes return to Maurice for renewed approval. Evidence is reused only for the same plan, source pin, and guidance revision. Knowledge-only changes do not invalidate approval.

New meetings advertise support for concurrent publication. Reopen older live Maurice sessions once after upgrading; their saved plans remain intact, but their old cleanup behavior requires a conservative publication barrier. Corrections stopped at that barrier resume with `lemurs pr PLAN --fix`. Repository execution remains exclusive and same-plan meetings remain locked; there is no automatic scheduling or stacked-PR behavior.

The underlying coding agent identifies itself as Maurice during planning and replanning, Mort during implementation, and Julien or Clover during review; Lemurs does not assign a role name or persona to the user. Maurice opens without a synthetic user message while its workflow and plan context remain in the provider's session instructions. A new placeholder draft asks you for the problem and desired outcome before inspecting the repository; the plan name is never treated as the goal. Maurice saves unfinished meetings as drafts and asks for approval inside the meeting. Once Maurice marks a plan or interactive revision active, Lemurs validates and applies it without a duplicate CLI approval prompt. Active-plan candidates use `revision.md`, retained candidates are normalized to draft, and completed task sections remain immutable. Mort treats each approved approach as binding for behavior, architecture, interfaces, and constraints, while adapting harmless repository drift in names, paths, or local mechanics and reporting that adaptation. Material divergence requiring a consequential decision is a blocker. Review-driven Maurice proposals remain drafts until Julien approves them. If you explicitly ask Maurice to delete the current plan, Lemurs retains the separate destructive confirmation. Mort accepts active plans only and never skips a blocked task.

`delete-plan` removes a plan created in collaboration with Maurice. Explicit names may identify supported or unsupported plans, and its chooser exposes both; `delete-plan --latest` considers current-contract plans only. Deletion asks for confirmation before permanently removing the plan, its live data, and every archived execution; pass `--yes` (or `-y`) to skip confirmation in scripts. Recorded delivery PRs, including archived executions and correction-parent deliveries, must be verified as merged. Open, closed-but-unmerged, or unverifiable PRs block deletion; use `lemurs delete-plan PLAN --force` to abandon them, or add `--yes` for scripts. Plans without recorded PRs need no GitHub API access, but may still need Git access to `origin` for the retention check below. Follow-up plans remain independently named plans, so delete a lineage in the order you intend.

## Test

Use the mocked local suite for focused checks; it does not require either
provider. `TEST_FILTER` matches the displayed test name:

```bash
TEST_FILTER="Mort model" bash tests/run.sh
```

Local runs are sequential by default (`TEST_JOBS=1`). Opt in to isolated workers
with `TEST_JOBS=4 bash tests/run.sh`; this also supports `TEST_FILTER`. Concurrent
output is prefixed by worker, and any worker failure fails the run.

GitHub Actions runs 20 sequential shards in parallel with `TEST_JOBS=1`. Locally,
`TEST_SHARD_INDEX` is zero-based (default `0`) and `TEST_SHARD_COUNT` defaults
to `1`, which runs every group. Groups are assigned longest-first to the least-loaded shard, with
deterministic ties, before substring `TEST_FILTER` is applied. Explicit shard
settings cannot be combined with multiple local workers:

```bash
TEST_SHARD_INDEX=0 TEST_SHARD_COUNT=20 TEST_FILTER="Mort model" bash tests/run.sh
```

Shard settings must be decimal integers without leading zeros, within the shell
integer range; the count must be positive and the index smaller than the count.

Every run writes elapsed seconds and outcome per completed group to
`test-timings.json` (override with `TEST_TIMING_REPORT`). CI uploads each shard's
report even after failures. Estimates in `tests/durations.json` were seeded from
successful November 6 run [42278425995](https://github.com/painconfess/lemurs/actions/runs/42278425995);
split groups share their former estimate. Unmeasured groups use the median known
duration. Refresh estimates from downloaded reports with:

```bash
python3 tests/schedule.py refresh path/to/shard-*/test-timings.json
```

Only passing measurements update estimates; repeated samples use their median.
Historical balancing suggested roughly 43% shorter CI elapsed time; that is a
simulation, not a measured speedup or a prediction of local runtime.

For repository changes, push a descriptive feature branch and open a pull request against `master`. Its 20 CI shards provide full-suite verification; wait for that exact PR's checks before merging. Do not manually dispatch the full suite for this workflow.

Keep local checks focused. If GitHub explicitly reports that jobs could not start because of exhausted Actions minutes, failed account payments, or a billing/spending limit, record the evidence, exact PR head SHA, and passing focused local check commands and results in the PR. No local full-suite run is required for this billing-blocked exception. Ordinary test failures and other CI errors do not qualify.

When this exception applies and no other checks fail, merge the PR without waiting for user confirmation, delete its feature branch locally and remotely, switch to `master`, and run `git pull --ff-only`. Do not leave the PR open solely because of the billing block. Respect branch protection and report any protection blocker without bypassing it. State that only focused local checks passed; claim full-suite verification only when a full suite actually passed, identifying the run.

### Shared engineering methodology

[Shared principles](instructions/principles.md) connect intent, investigation, simple complete solutions, meaningful verification, evidence-led review, recovery, and precise claims. Ordinary role prompts and completed-plan retrospectives load them once, before role and repository guidance, using the existing instruction-directory selection. They do not grant permissions or change plan schemas, approval flows, result fields, or controller ownership.

The methodology draws on Superpowers' [causal investigation](https://github.com/obra/superpowers/blob/main/skills/systematic-debugging/SKILL.md) and [evidence before completion claims](https://github.com/obra/superpowers/blob/main/skills/verification-before-completion/SKILL.md), adapted to Lemurs' role boundaries and retained evidence. Superpowers is not a runtime dependency.

An ordinary bug report is sufficient for Maurice to begin read-only investigation. He traces the relevant condition and affected callers, checks consequential planning assumptions, and separates observations from reports and hypotheses. He never implements a fix. If diagnosis needs mutation, he plans bounded Mort investigation using existing task fields and a justified `TDD: exception`. Completion means answering the investigation question with evidence, possibly unresolved alternatives or a supported limitation; it does not mean the bug is fixed. Consequential implementation choices follow the normal planning/revision process.

Mort preserves useful work across retries and evaluates feedback against the approved contract. Julien independently checks behavioral evidence and the integrated goal; Clover checks agreed conventions and concrete readability, keeping personal preferences advisory. Retrospectives preserve successful practices and supported prevention lessons while separating repository facts from human-owned policy. Reviewed TDD and its correction flow retain unfinished implementation. Verification is proportionate: no universal full-suite rule or automatic repetition of still-applicable evidence after a session change.

`TEST_FILTER=principles bash tests/run.sh` deterministically checks instruction overrides, single inclusion, and precedence across both providers, all roles, and completed-plan retrospectives. Installation/upgrades have a separate test group. These mocked tests establish prompt delivery and compatibility, not model compliance.

`tests/principles.py live` is an opt-in, standard-library behavioral runner. Capture prompts with `PRINCIPLES_CAPTURE_DIR=/tmp/candidate-prompts TEST_FILTER=principles bash tests/run.sh`. For a pinned baseline source checkout, use the same test harness and runner with `PRINCIPLES_BASELINE=1`; this suppresses candidate-only assertions while retaining source-built provider capture. Live fixtures reuse those captured instruction prefixes with fixed synthetic session contexts; they do not exercise the entire interactive controller.

```bash
python3 tests/principles.py live \
  --baseline BASELINE_REVISION --candidate CANDIDATE_REVISION \
  --baseline-prompts /tmp/baseline-prompts --candidate-prompts /tmp/candidate-prompts \
  --codex-model PINNED_CODEX_MODEL --claude-model PINNED_CLAUDE_MODEL \
  --effort medium --output /tmp/principles-comparison
```

The matrix is eight fixed scenarios × two providers × two instruction versions × two repetitions (64 runs), in disposable repositories with no original project data or services. Four independent calls may run concurrently. Keep provider settings/customizations identical across each comparison. The manifest pins revisions, CLI versions, models, effort, prompt hashes, fixtures and rubrics. Raw prompts, tool events, artifacts, timing, available usage, deterministic checks and initially unscored judgment criteria remain local. Inspect recorded actions and artifacts against every rubric before recording judgment; a provider exit or a green automated check alone cannot establish acceptance. Investigate failures and record additional affected comparisons after correction. Commit only a sanitized summary, describe the evidence's limits, and report equally successful baseline behavior honestly. Live calls never run in normal CI.

The [engineering principles comparison](tests/principles-results.md) records the evaluated revisions, outcomes, corrections, overhead and limitations.

Run relevant focused checks manually in Windows Git Bash after installation
changes or Windows-specific work. Linux compatibility is best-effort; no
multi-platform CI matrix is maintained.


## Guide a running plan

From a second terminal in the controller checkout, send a hint or request a change to the current execution.

```bash
lemurs messages guide registration "The seed task generates the failing fixture."
lemurs messages guide registration --body-file guidance.md
lemurs messages inbox registration
```

Use `--body-file -` to read stdin. The command prints the immutable message ID and `queued` once saved. The current command can finish before the agent checks its inbox. Follow the run or read its retained reports for the ID and disposition. In-scope changes to unfinished work go through reviewed replanning. Scope changes require an interactive Maurice decision. Final code approval closes intake for that execution.

## Connected local projects

Coordination supports initialized Git checkouts on the same machine and requires Python 3 (standard library only). Connect once from either project; the command explicitly records both directions, pins stable checkout identities, and rejects ambiguous aliases:

```bash
lemurs config connect /path/to/backend --as backend --self-as client
lemurs config connections
lemurs list-plans --connected backend
```

`--as backend` names the target in this checkout. `--self-as client` names this checkout at the target. One command initializes both checkout identities and connects both directions. `lemurs config connections` is read-only: it lists existing identities and connection status, or prints `This checkout: uninitialized <root>` without creating files when no identity or connections exist. The local alias defaults to this checkout's directory basename; use `--self-as` when it is unsuitable or ambiguous. Aliases use lowercase letters, digits, and interior hyphens (no leading, trailing, or consecutive hyphens). Quote paths containing spaces. Run `lemurs config connect --help` for focused help. Connections live under `.lemurs/connections/`, with the checkout identity in `.lemurs/project.json`; copying or moving these identity records to a different root is rejected. Connecting grants no new permissions. `lemurs config disconnect backend` removes the local edge, disabling delivery in both directions while preserving history. A partly configured pair is inactive until an explicit reconnect completes both directions. On non-POSIX systems, recover a stale mailbox lock only after confirming its recorded owner has exited.

```bash
lemurs messages send backend accounts maurice --from-plan registration \
  --subject 'Account setup question' --body-file question.md --evidence client-check.md
lemurs messages inbox registration maurice --summary
lemurs messages show MESSAGE-ID
lemurs messages reply MESSAGE-ID --body-file answer.md --evidence local-check.md
lemurs messages reply HANDOFF-MESSAGE-ID --correction \
  --body-file correction.md --evidence reproduction.md
```

Address an exact peer, plan, and role (`maurice`, `mort`, `julien`, or `all`). Agent sessions supply their sender plan, role, and session identity; manual sends use `--from-plan`. Evidence paths are relative to the sender checkout, and `--evidence` can be repeated. `--body-file -` reads standard input. Messages are immutable Markdown records with IDs derived from the SHA256 of their canonical records under `.lemurs/messages/outbox/`. Publication uses a separate short mailbox lock and an atomic link; sending writes only to the sender repository and works while execution or planning locks are held. A message including embedded evidence may be at most 4 MiB; provide focused evidence files when a source is larger.

Inbox copies addressed messages into `.lemurs/plans/PLAN/messages/` and labels them as attention for the selected role or retained evidence for other roles. Each new role session reads those copies and current peer outboxes. Maurice refreshes at planning checkpoints and before approval, so parallel conversations can exchange context. Idle recipients can read messages later. Copies survive in restart archives and retain the message body, original provenance, and source evidence even if a knowledge candidate is discarded or an upstream document changes. Messages remain fallible context; they cannot approve work, grant permissions, or expand a plan's scope. Julien's integrity check permits only valid immutable message additions and exact incoming copies; existing evidence and control state remain protected.

For execution dependencies, ask Maurice to declare prerequisites in the plan or an approved revision. Deployment prerequisites require reviewed readiness from the task that performs and verifies deployment; specifications and messages cannot release that gate. The [coordination format](instructions/plan.md#project-coordination) defines `## Handoffs`, task `Produces`, and task `Requires` entries such as:

```markdown
- Requires:
  - backend/0123456789abcdef0123456789abcdef/accounts/account-api@1 reviewed
```

After normal user approval, connected checkouts and candidates declaring coordination receive an independent Julien prerequisite review before activation or revision application. Julien reviews the complete candidate, current messages, connection identities, and referenced source contracts. Valid unfinished producers may activate; missing contracts or producers, wrong recipients, and prose-only or implementation-only deployment substitutes cannot. Rejection, provider failure, or missing Julien configuration retains the draft and review feedback for the next Maurice meeting; revisions preserve the active plan. Mock tests verify this orchestration and prompt content, not model interpretation.

Use the exact checkout ID from `config connections`. `spec` requires an approved specification; `reviewed` requires a Julien-approved producing task in the current source execution. Lemurs publishes these readiness handoffs from approved snapshots and reviews; an ordinary message or proposal cannot satisfy a prerequisite. Handoffs carry the contract, prerequisites, pitfalls, environment and commands, verification limits, and frozen source-qualified evidence. Implementation handoffs include execution reports and the independent review. Julien checks whether the declared recipient can use the complete handoff, including setup pitfalls known only to the source project.

Mort waits for valid unfinished prerequisites by default, including `--latest`: it polls every five seconds without a timeout, provider calls, or retry consumption. The consumer keeps its execution locks; source execution and messages remain independent. The affected unfinished task stays pending with its work and reports retained, then resumes its execution or review boundary automatically. Completed tasks stay done during final-completion waits. Ctrl-C cancels promptly, releases locks, and exits **130**. Invalid contracts also exit **2**, with actionable diagnostics. Independent earlier tasks may run in existing file order. Checks repeat at task/review boundaries and final completion. A source restart invalidates its old implementation readiness; dependency cycles, stale identities, missing sources, malformed evidence, and superseded revisions produce diagnostics. Direct output and `lemurs follow` show each changed waiting reason and resumption. Changed readiness evidence during a Julien session invalidates that result and starts fresh review without consuming a retry. Users launch each project explicitly; Lemurs does not start another project's agents or infrastructure.

Blocked work at or before a producer also waits while the source holds both repository and exact plan execution locks with the same live owner, including Julien blocker review and Maurice replanning. Once that execution stops, a remaining blocker exits **2** so the user can resolve it with Maurice. Active recovery only permits waiting; resumption still requires the validated reviewed handoff. Consumers that already exited need a fresh invocation.

Material corrections, including prerequisite changes with an unchanged API, supersede the handoff. Preserve old definitions and introduce a higher handoff revision through Maurice/Julien replanning; new consequential decisions require user approval. Completed tasks stay immutable. Add an approved corrective task when completed work needs a newer prerequisite; its later requirement for the same source handoff at the same or stronger readiness level governs final completion while the historical task and evidence remain available. When an unfinished consumer task directly requires an older definition for the same recipient, autonomous Mort retains the work. Julien reviews the controller’s blocker, and Maurice can revise all affected unfinished tasks within the shared retry budget. Julien reviews that revision before adoption. Consumer execution waits for the replacement at the required readiness level and retained work receives fresh code review. Consequential choices go to the user. An upstream task’s owner handles its own superseded prerequisites. Recipients verify applicability locally, and Maurice/Mort may retain verified durable local implications through their existing knowledge candidates. Reviewed implementation does not imply deployment or a running backend: those need explicit deliverables and verification.

## Pull request delivery

Release `3.1.0` prunes the CLI and caps default plan listings at ten. It removes `retro`, `restart-plan`, `migrate-worktrees`, Mort’s `--autonomous`, `--no-fast`, `--no-wait`, and `--verbose`, and the eight `init` model/effort overrides. Scripts using these interfaces must switch to supported commands and configuration. Maurice options, including `maurice PLAN --retro`, remain available. `validate-plan` and `messages` remain callable with direct help but are hidden from the top-level catalog. The release tag is `v3.1.0`. Development PRs target `master` and must pass their exact checks before merge.

New v3 plans pin a GitHub repository, target branch, and starting commit:

```bash
lemurs config set default-base develop
lemurs config --global set default-base main
lemurs maurice --new feature --base develop
lemurs pr feature
```

Use `--latest` instead of a plan name for the most recently updated supported v3 plan, including drafts, active plans, and completed plans with or without a PR. Timestamp ties use descending plan-name order. A linked correction selects its owning delivery; action prerequisites still apply to that delivery.

```bash
lemurs pr --latest
lemurs pr --latest --fix --fast
lemurs pr --latest --review
lemurs pr --latest --handoff --fast
```

Use `--fast` with `--fix` or `--handoff` (for example, `lemurs pr PLAN --fix --fast`) to request fast mode for every agent session in that invocation, including retries and nested corrections. The flag is not saved; omitting it preserves provider defaults. Plain status and `--review` reject it.

Base precedence is explicit `--base`, project `default-base`, global `default-base`, then `master`. Missing branches fail before planning. Status is read-only, works while execution is active, and never migrates state. Other plan schemas are unsupported and require manual recreation.

`lemurs mort PLAN` now creates a dedicated execution branch from the pinned start, requires both reviewers, and automatically prepares an author draft. Each nonempty logical group is committed before its planned focused checks run, so HEAD, index, and working tree describe the same snapshot. Commit hooks and checks may not change that snapshot; Clover reviews the history, and publication requires exact final-tree equality. Task history and failed preparations remain available locally. Published history is never amended or force-pushed. Correction drafts use the next unused group ID; deliberately reusing an ID folds corrections into that indivisible group. Distinct contributing titles and all verification commands are preserved. For history-only disagreements, `lemurs pr PLAN --review` can inspect approved unpublished corrections and a pending revision, record acceptance of combined history and accurate correction/handoff outlines, and resume preparation with `--fix`. Julien confirms that no implementation findings remain; Clover still verifies the history. Unexecuted draft tasks remain pending, and ordinary revision abandonment still restores its baseline. Rerunning Mort resumes preparation or reconciles an interrupted push/PR creation. Delivery requires a clean starting tree. Every logical group runs its checks, including groups with no changes or changes that cancel out. Empty groups retain verification evidence but create no commit and add no commit to the prepared history. If preparation creates no commits, delivery finishes with “No changes to publish.” and creates no branch push or PR; reruns retain that outcome. Empty feedback corrections complete and record processed feedback without changing the existing PR head.

`lemurs mort PLAN`, `pr PLAN --fix`, and `pr PLAN --handoff` automatically select a started delivery's recorded local branch, including `--latest` and resumed corrections. The selected branch stays checked out, even if later validation fails. Switching requires a clean index and working tree, including nonignored untracked files; ignored-file collisions also block checkout. Lemurs never stashes, forces checkout, or fetches a missing branch. Same-branch retained-work recovery and all source, approval, commit, and remote PR checks still apply. Plain `pr PLAN` status remains read-only.

PR descriptions contain a one-sentence Goal, a short Solution paragraph, a Validation line naming observed passing checks, and Limitations only when material. Clover supplies this narrative during history review, within 150 words excluding headings and related-PR links. It describes the complete feature under the current approved contract, including after corrections. Lemurs validates and retains the summary for that contract and prepared head, refreshes it on publication, handoff and completed corrections, and preserves related-PR links. Older preparations receive a fresh history review when a description is needed; existing published PRs change only during normal delivery activity.

Verification belongs to the plan that contributed it. An approved revision replaces only that plan’s current checks; parent and other correction checks remain, deduplicated within each prepared commit. Preparation diagnostics show ownership and the effective outline. On resume, legacy accumulated checks are reconstructed from activation snapshots and applied revision history; missing or ambiguous evidence stops recovery without discarding checks. Status remains read-only.

Delivery fetches the recorded target branch’s exact SHA without changing the original plan pin. When that base is outside the feature ancestry, Lemurs verifies an isolated merge before preparing history. Maurice proposes focused compatibility commands and their rationale; Julien approves them before execution, including explicit justification for a no-test decision. These checks have separate retained evidence and do not replace or extend permanent group checks. Corrections and changed base, scope, setup, or guidance require fresh evidence. Publication rechecks the base and requires the prepared candidate to produce the verified merged tree. Compatibility defects go directly through reviewed corrective planning; environment failures stop for intervention, and conflicts outside the approved scope or original pin require a user decision. Failed worktrees, logs, approvals, and unpublished corrections remain available. Resume with the existing `mort`, `pr --fix`, or `pr --handoff` command; plain status never fetches.

Before initial PR publication, `lemurs pr PLAN --repair-verify OWNER:C001` can remove exactly one enclosing Markdown backtick pair from that owner's saved Verify command; commands containing additional backticks are ambiguous and rejected. The terminal previews the old/new command and any unused preparation recovery to close, then requires explicit default-No approval under execution and plan locks. It preserves plan history, failed logs, and other owners' checks; it runs no commands or providers. An interrupted repair resumes with the same command. Run Mort afterward to prepare and verify again. Activated corrections, stale inputs, unrelated recovery, and published delivery are excluded. Write Review Commits Verify fields as raw executable commands without enclosing Markdown formatting.

Correction preparation orders carried rounds chronologically before the current round, keeping each group’s first occurrence. Mort can reorder or combine exactly those selected groups after intermediate check failures or Clover history revisions. Combined groups replay physical commits once in recorded execution order and run all effective checks. Correction regrouping is scoped to those rounds, so later handoff retains the full-delivery outline. Setup and environment blockers stop for repair; code defects return through reviewed corrective planning, carrying unpublished work into the next round. Resume rebuilds stale unpublished preparations while retaining their logs and worktrees. Published history is never rebuilt.

`lemurs pr PLAN --fix` reads submitted review bodies, inline comments, and ordinary PR comments across all pages. Author review processes the recorded author's feedback; colleague review also processes repository collaborators. Bots and unpublished reviews are excluded. Comment IDs and body hashes make unchanged reruns a no-op while edited feedback starts a new round. Maurice proposes a linked corrective plan, Julien reviews that plan, and Mort implements it with fresh Julien and Clover code approval. Original completed tasks stay immutable. To answer a paused feedback decision, submit clarification on the current PR and rerun `--fix`; a fresh planning round retains the superseded proposal. Changes beyond the current approved scope require an explicitly approved Maurice revision before further correction work. Correction plans reuse Cnnn IDs to associate fixes with original groups, but their titles describe the current fixes: the accurate task title for one task, or a combined summary for multiple tasks. Maurice replaces the provisional heading, Julien rejects misleading titles during planning, and Clover checks each prepared title against its diff. Appended commits use the correction plan’s titles; later handoff retains the parent’s logical grouping. Corrections use new commits on the current PR branch; Lemurs does not reply to comments or resolve threads.

Clear general lessons may update private `.lemurs/instructions.md` or verified facts in `.lemurs/knowledge.md`. Clover validates conventions and readability rules, Julien validates verification guidance, and Mort supplies repository evidence. One-off requests stay on their corrective tasks. Conflicts and consequential scope choices stop for a user decision. Publication retains the source comments and before/after evidence, detects concurrent edits, and runs between sessions. The controller then obtains fresh code approvals against the updated guidance. Checked-in team guidance and installed role instructions are never changed automatically.

Use `lemurs pr PLAN --review` (or `--latest --review`) for an interactive Maurice assessment of the complete current implementation against the latest approved contract. Comments are optional. Before handoff it reviews the author PR; afterward it reviews the colleague PR, including all correction rounds. Maurice opens with findings and evidence, discusses your questions and verdict, and retains the assessment, decisions, unresolved questions, and any proposal. This is separate from a formal retrospective, which still uses completion evidence.

Review uses a detached view of the exact recorded open PR head and preserves your checkout, staging, PR readiness, and published history. Unrelated Maurice meetings may save their plans during review; repository execution and meetings editing the same delivery remain locked out. No-change assessments create no correction round when there are no comments. Agreed nonactionable comments still pass independent Julien classification before being marked processed. Verified durable facts can be published through the isolated knowledge candidate without code changes. Private policy or convention edits require an explicit request and approval of the exact wording alongside the corrections.

Maurice presents the complete correction proposal, including any requested goal, scope, or acceptance revision, and obtains one explicit in-session approval. After meeting cleanup, the CLI offers to run the approved corrections immediately. No, Enter, or EOF leaves them ready for later. Run `lemurs pr PLAN --fix` to consume the approved proposal through independent planning review and the normal implementation, verification, and publication pipeline. Unfinished proposals block correction execution and handoff until approved or explicitly abandoned in `--review`. Changed heads, contracts, governing instructions, or captured comments require renewed review; later additional comments remain pending. Published learning does not renew code approval. The removed `pr --interactive` option is rejected; `--review`, `--fix`, and `--handoff` are mutually exclusive.

Autonomous feedback replanning may edit only `revision.md` and `classification.json`; saved meeting summaries and results remain historical evidence. Later factual corrections belong in the proposal. Preflight rejects protected evidence changes before review. If evidence changes, Lemurs lists the affected paths, including unsealed proposal edits that would block reopening. When retained copies match their recorded hashes, the diagnostic supplies backup, restore, and `lemurs pr PARENT --review` commands. Keep the backup and discuss its corrections in the reopened meeting. Nothing is restored automatically. If any required copy cannot be verified, investigate the retained evidence manually; do not change recorded hashes or restore corrupted copies.

If Mort blocks an activated correction and Julien escalates it, run `lemurs maurice CHILD` to review the retained evidence and approve recovery. An unapproved revision leaves the task blocked. After approval, run `lemurs pr PARENT --fix` to resume the correction on the same PR. Maurice inherits the parent’s pinned target; an explicit conflicting `--base` is rejected. `pr --review` requires recovery of activated corrections before a fresh whole-PR assessment.

Guidance escalation is retained as `awaiting-decision`. Run `lemurs pr PLAN --review` to open Maurice with both reviewers’ findings before any further code review. Maurice records the affected rules and locations, corrective work, exceptions, and unresolved questions. Exceptions apply only to this delivery and instructions revision; shared guidance stays unchanged. A resolved decision is saved without starting execution. Resume with plain `--fix`; `--review` reopens the discussion. Unresolved or failed meetings cannot authorize work. Approved decisions are immutable review evidence, and fresh Julien and Clover reviews determine whether to renew approval or use the existing correction workflow.

`lemurs pr PLAN --handoff` approves the current reviewed source snapshot. It rejects unfinished corrections, unexplained changes, and unprocessed feedback (run `--fix` to classify it first). Lemurs folds author corrections into a fresh colleague branch, verifies every intermediate logical commit and exact final-tree equality, and has Clover review the history. It creates a colleague draft, cross-links both PRs, and waits for checks on the exact colleague head. Failed preparation or CI preserves the author draft; rerunning resumes and reconciles operations. Lemurs marks the colleague PR ready so readiness-triggered workflows can start, then requires fresh, nonempty passing checks before closing the author draft **without merging**. It polls every 15 seconds; pending checks have no timeout. If checks remain absent for two continuous minutes, it exits with an error and retains the author draft and prepared delivery. Inspect CI on the PR, then resume with `pr PLAN --handoff`; each invocation gets a fresh two-minute absence window. Later `--fix` rounds add commits to the colleague PR. Final merge belongs to the user or repository automation.

Manually marking the author draft ready or merging it does not invalidate its reviewed code, but Lemurs remains in author-review mode: `--fix` ignores colleague feedback, separately created PRs are untracked, and merging the draft prevents later `--fix` or `--handoff`. Check the PR’s CI yourself when bypassing handoff.

`lemurs follow` includes correction, preparation, and delivery events. Plain `pr PLAN` stays read-only and shows live GitHub checks when a PR exists. Guidance publication can proceed during compatible different-plan Maurice meetings; unknown or older live sessions retain the conservative barrier. Source work and publication evidence remain available for a later resume. New unexplained edits are never silently included in a resumed delivery.

### Resuming beta work after upgrading

Install 3.2.0 from the release checkout using `bash install.sh` (or the same `--prefix DIR` used previously). Use `lemurs --version` to confirm `lemurs 3.2.0`; if you used a beta-only prefix or shell alias, point `lemurs` at the upgraded executable. Installation does not rewrite project state.

Resume schema-5 work in its existing project checkout with `lemurs mort PLAN`, `lemurs pr PLAN --fix`, or `lemurs pr PLAN --handoff` as appropriate. Preserve its `.lemurs/` directory and recorded local branches; do not copy plans, delivery records, connections, or execution locks into another checkout. No new `init` or state migration is required. Delivery format 1 remains supported. Only plan schema 5 with reviewed TDD is supported. Plan schemas are independent of the software version. Unknown newer formats are rejected without mutation. Active v3 work is not supported by older binaries.

Initial delivery requires a GitHub repository where the configured Git/`gh` identity can push branches to the target repository. Fork automation, migration of an existing delivery to another checkout, and arbitrary VCS platforms are unsupported. Additional review sessions increase execution time and provider cost. Logical commits improve review structure; they do not make an oversized feature small.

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
surviving Git refs. Other execution and planning sessions must be idle. Complete
legacy worktree migration first. There is no automatic cleanup or broad Git pruning.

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

### Resume corrections that need an advanced base

Run `lemurs pr dependabot-prs --fix` to resume the existing delivery after installing
this build. Lemurs validates retained structured compatibility findings and the
reviewed failure report, then replans in the same correction round. The original
plan pin and completed tasks remain unchanged. Missing or contradictory evidence
stops recovery without changing source.

When Julien approves integration, the controller merges the exact reviewed base
into the recorded execution branch. Mort resolves conflicts and repairs incoming
callers; Julien and Clover review the result before the controller commits it.
The integration is a dedicated first correction group and a fixed history boundary.
Its two-parent commit is preserved through preparation, draft corrections and
colleague handoff. Published history remains append-only.

Interrupted merges retain working files, index stages and expected parents. Resume
with the same `--fix` command; do not abort, reset or manually commit the merge.
A changed base before planning approval requires fresh compatibility findings.
After integration, fresh compatibility commands and approval are required even
though the updated base is already an ancestor. Further base movement never
silently changes an in-progress merge's parents. Backend correction execution is
a separate action from installing this Lemurs update.
