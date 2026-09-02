# Lemurs

Lemurs is a Bash CLI for collaborative planning and isolated coding-agent execution. It wraps the installed Codex or Claude Code CLI; it does not use provider APIs.

Maurice runs structured planning meetings inside a Git repository. Every task records a concrete implementation approach as well as its objective, completion condition, and verification. Mort executes every remaining task in order by default, opening a fresh coding-agent session and recording a separate result for each task. Julien can start from an exact user-supplied goal, have Maurice create the plan autonomously, review it independently, and launch Mort only after approval. During execution, Julien also asks Maurice for a narrow recovery revision when a task blocks, reviews that proposal independently, and resumes only after an evidence-backed approval. Plans and retained reports live in the gitignored `.lemurs/` directory.

After a plan completes, `lemurs maurice PLAN --retro` runs an evidence-led review of whether the goal was actually achieved. The completed plan stays immutable regardless of the verdict.

For an opt-in autonomous closure loop, `lemurs julien PLAN --retro` audits each completed plan and may create, independently review, activate, execute, and audit a bounded follow-up plan when the evidence shows an in-scope shortfall.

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

### Upgrading to 2.0

Lemurs 2.0 is a deliberate current-contract cutoff. Operational workflows accept only schema-2 plans with valid `created`, `updated`, and `task_complexity` metadata, an `Approach` on every task, an activation snapshot for active and completed plans, and a completion checkpoint for completed plans. Older plans and referenced artifacts are unsupported. Lemurs provides no migration command and never rewrites them automatically; recreate any work that must continue as a new current plan.

Explicitly selecting an unsupported plan for Maurice, Mort, Julien, restart, or retrospective work fails before plan mutation or provider launch. `--latest` and operational choosers ignore unsupported plans. `list-plans` identifies them as `[unsupported]`, while an explicit `delete-plan PLAN` can still remove them.

## Start a repository

```bash
cd path/to/git-repository
lemurs init --mort-mode autonomous \
  --mort-model default --mort-reasoning-effort default
lemurs config set mort-agent codex
lemurs config set maurice-agent claude
lemurs config set julien-agent claude
lemurs julien --new email-registration \
  --prompt "Add verified email registration" --task-complexity normal
```

`init` is idempotent and adds `/.lemurs/` to the repository root `.gitignore`. It creates empty mode-`600` `.lemurs/instructions.md` and `.lemurs/knowledge.md` files when absent and never replaces either existing file. Providers are required configuration rather than `init` or command options: `mort_agent`, `maurice_agent`, and `julien_agent` each accept `codex` or `claude`. Init retains existing project values, copies available global values into the project, and finishes successfully while reporting any missing roles as `unconfigured`; it never detects a provider or borrows another role's value.

Autonomous Mort uses `codex exec` or `claude -p`; interactive Mort starts each task separately and asks you to confirm its outcome before advancing. Autonomous Mort retries retry outcomes, malformed results, and provider failures three times after the initial attempt by default; use `--max-retries N` to change the per-task limit, including zero. Status 130, blocked outcomes, and interactive Mort stop immediately, and interactive Mort rejects `--max-retries`. Codex Mort and autonomous Maurice recovery sessions receive outbound network access within the workspace-write sandbox. Mort can receive additional project-local writable directories with `lemurs config set mort-writable-roots '/absolute/one,/absolute/two'`; Lemurs passes each directory through the provider's native `--add-dir` option. The default is `none`, filesystem roots and relative paths are rejected, and the setting cannot be global. Maurice identifies missing roots during planning, explains them, and prints the command without applying it. Interactive Maurice retains the provider's normal network policy, while Julien review is launched read-only where the provider supports enforcement. Use `lemurs mort PLAN --one-task` to retain the single-task workflow. By default, each role lets its selected provider choose its model. For reasoning effort, Codex uses the selected model's advertised default while Claude Code retains its provider-configured/default behavior.

Use `.lemurs/instructions.md` for human-owned private policy, authorization, preferences, and guardrails that should reach Maurice, Mort, Julien, and retrospectives without being checked in:

```markdown
- Never publish a release from a local feature branch.
- Ask before replacing the developer-owned integration database.
```

`.lemurs/knowledge.md` is the self-maintaining factual counterpart. Every role receives it as fallible, lowest-priority context; current repository evidence and all instruction layers override it. Mort and every Maurice planning, revision, recovery, follow-up, and retrospective session maintain an isolated candidate with concise Markdown facts backed by repository paths or repeatable commands. Lemurs promotes a changed candidate only after the provider result and its normal plan, report, or retrospective artifact validate, and never overwrites a concurrent knowledge update. Julien's independent reviews are read-only. `LEMURS_LEARNINGS` remains per-run retrospective evidence rather than the knowledge store.

Existing initialized projects need no migration or new `init` run. The next Mort or Maurice session creates a missing knowledge file; the next Maurice Ground pass can seed foundational verified facts, and later work maintains them incrementally without an extra provider session or eager scan.

An absent or empty private-instructions file adds nothing to role prompts. When it is non-empty, instruction precedence is Lemurs workflow and format contracts first, applicable checked-in `AGENTS.md` and `CLAUDE.md` repository instructions second, and private guidance last. The private file cannot override higher-priority rules. Lemurs never edits it automatically, including after a retrospective recommendation, and applies no size cap or size warning; the user owns its contents and lifecycle. Interactive Maurice may edit it only after an explicit user request. If the file changes, Lemurs displays the proposed diff after the session and asks `Keep changes to .lemurs/instructions.md? [y/N]`; accepting keeps creation, modification, or deletion and protects an existing file with mode `600`, while rejecting or reaching EOF restores the prior state without discarding otherwise valid planning or retrospective output. Autonomous roles always restore private-guidance changes without confirmation.

Maurice stores a per-plan task-complexity upper bound that controls how aggressively implementation work is split. New plans default to `normal`; choose `low`, `normal`, or `high` for a new or existing draft or active plan:

```bash
lemurs maurice --new email-registration --task-complexity low
lemurs maurice email-registration --task-complexity normal
lemurs maurice --latest --task-complexity high
lemurs julien --new email-registration \
  --prompt "Add verified email registration" --task-complexity low
```

`low` limits tasks to one targeted behavior or mechanism and requires splitting at independently testable seams. `normal` permits a cohesive objective with limited interacting mechanisms that fits one fresh Mort session. `high` permits broader tightly coupled work, but every task must still fit one fresh session with settled decisions and concrete verification. The value is a maximum, not a target, and is independent of Mort, Maurice, or Julien provider models and reasoning effort. Every task, including a completed task, requires at least one nested `Approach` item regardless of profile. Existing current plans preserve their required profile when the option is omitted.

New Maurice drafts use plan schema 2. Maurice inspects relevant code, tests, configuration, instructions, documentation, and focused non-mutating checks before interrupting the user only for consequential uncertainty. Each task approach captures stable implementation intent, meaningful component or interface anchors, sequencing, compatibility and failure constraints, and testing—not line numbers or an exhaustive file list. Shared architecture belongs under `Decisions`; task-specific implementation belongs under `Approach`. Before one final approval request, Maurice walks through scope, decisions, task order, approaches, risks, and verification.

Under `## Tasks`, every task header uses exactly `### TNNN [pending|done|blocked] Title`, with three digits, a non-empty title, and file order matching execution order. Level-three headings are reserved for tasks and are invalid everywhere else; use task fields, nested bullets, or lower-level headings for task details.

Schema 2 is the only supported plan contract. Schema-1 plans and candidates are not executable, retrospectable, restartable, or eligible for follow-up creation, and opening them never triggers migration.

## Interactive follow-up plans

Create a related plan from an explicit completed parent, the most recently updated completed plan, or the completed-plan chooser:

```bash
lemurs maurice email-registration --follow-up
lemurs maurice --latest --follow-up
lemurs maurice --follow-up
```

`--follow-up` cannot be combined with `--new` or `--retro`. It uses `maurice_agent`, retains the normal Maurice model and reasoning-effort options, and inherits the parent's effective task-complexity profile unless `--task-complexity` overrides it. Generated names share Julien's first-unused `ROOT-followup-N` namespace. Selecting the root creates another first-generation sibling; selecting a completed follow-up creates a causal child whose name still uses the root.

Follow-up ancestry is structural, not a failure verdict. Interactive Maurice receives the validated root, completed immediate parent, lineage, and selected source retrospective, but the human may approve related work beyond the parent's acceptance criteria or the root's original scope. Bug fixes, enhancements, acceptance shortfalls, and other related work therefore use the same `--follow-up` workflow rather than a separate bug-fix mode.

New interactive drafts retain editable `history/origin-candidate.md` metadata. Maurice may change only `source_retrospective`, either leaving it `none` or choosing one exact value from the supplied inventory of archived, completed retrospectives belonging to the immediate parent and materially supporting the work. A live `retrospective.md` report is not eligible. No verdict gate applies. Activation validates the candidate under the current retrospective rules and atomically promotes it to read-only `history/origin.md`; an invalid edit to the optional source is discarded so an otherwise valid, explicitly approved transition can continue, while any structural lineage mutation restores the last valid candidate and leaves the plan in draft. Later lineage checks fully validate that an authoritative origin's unique, non-symlink archived retrospective still satisfies the current report contract and belongs to its recorded completed parent. Julien-created origins remain immutable and require their archived retrospective, while retained Julien follow-up drafts can be resumed with ordinary `lemurs maurice PLAN`.

## Completed-plan retrospectives

Run Maurice in retrospective mode with an explicit completed plan or the most recently updated completed plan:

```bash
lemurs maurice email-registration --retro
lemurs maurice --latest --retro --model default --reasoning-effort high
```

Retrospective selection is completed-only. This mode rejects `--new` and `--task-complexity`, holds both the repository execution lock and target plan lock, and uses `maurice_agent` plus the normal Maurice model and reasoning-effort configuration and override precedence.

Maurice inspects the plan history and implementation before opening with a provisional verdict. It focuses discussion on acceptance exceptions, consequential revisions, blockers, uncertain decisions, and evidence gaps; focused checks are run only when retained evidence is missing, stale, or contradictory. It distinguishes the completion checkpoint from later Git drift and asks for explicit approval before finalizing. A draft is resumable at `.lemurs/plans/PLAN/retrospective.md`. After approval, Lemurs validates it and archives a read-only, collision-safe timestamped report under `.lemurs/plans/PLAN/retrospectives/`. A later invocation starts an independent retrospective.

Each retrospective also receives a compact repository-wide operational inventory of retained live and restarted-execution Mort reports. Entire unsupported plans are omitted and their count is disclosed. Every report inside an otherwise current plan must satisfy the current Mort report structure; an unsupported report stops the retrospective instead of being partially interpreted. The inventory totals outcomes, groups repeated attempts by plan, execution, and task, identifies provider-success attempts that became retries because the result contract was missing, and groups structured repository learnings with counts and evidence paths. This wider evidence may inform `Lessons` only. The selected plan's current live execution remains the sole boundary for its verdict, confidence, acceptance classifications, and next step.

Under `Lessons`, Maurice must keep the literal field `Repository guidance candidate: none` or provide a copy-ready fenced Markdown candidate for human policy, authorization, preferences, or guardrails. Repository facts update `.lemurs/knowledge.md` instead. A guidance candidate is allowed only when current repository inspection confirms it is still applicable and it has repeated evidence or one materially costly incident. Maurice never applies the recommendation automatically. In an interactive retrospective, the user may explicitly ask Maurice to edit `.lemurs/instructions.md`, and Lemurs separately confirms the resulting diff after the session; autonomous retrospectives never retain such edits.

Verdicts are `achieved`, `partially-achieved`, `not-achieved`, or `inconclusive`, with `high`, `medium`, or `low` confidence. A partial or failed verdict never reopens the completed plan and never creates a follow-up plan automatically; remaining work is only a brief for a separately requested plan.

That last rule applies to interactive `maurice --retro`. With the explicit `julien --retro` option, Maurice instead leaves an autonomous audit in draft, Lemurs validates its structure, acceptance totals, and verdict coherence, and Lemurs archives it itself. High- or medium-confidence `achieved` closes successfully. High- or medium-confidence `partially-achieved` or `not-achieved` can enter the separately reviewed follow-up flow. Any low-confidence or `inconclusive` result escalates.

Connected plan evidence is mandatory from activation:

```text
history/activation.md
history/revisions/REVISION-ID/
  before.md
  proposal-N.md
  review-N.md
  applied.md
  record.md
history/completion.md
```

Interactive Maurice revisions retain a material change summary and rationale. Julien recovery records link the triggering Mort report and retain each Maurice proposal, Julien verdict and feedback item, and the applied snapshot or escalation outcome. Completion checkpoints record time, Git HEAD, worktree state, and relevant report and commit references. A dirty completion checkpoint explicitly notes that Git alone cannot reconstruct the exact uncommitted delivery. Active and completed plans without a valid activation snapshot are unsupported; completed plans also require a valid completion checkpoint.

## Restarting a plan

After restoring the repository and any external effects yourself, restart an active or completed plan from its latest approved `plan.md`:

```bash
lemurs restart-plan email-registration
lemurs restart-plan --latest
lemurs restart-plan email-registration --yes
```

Restarting always resets every task to `pending`, changes the live plan to `active`, updates its `updated` timestamp, and creates a fresh activation snapshot. It preserves the plan schema, name, `created` timestamp, task-complexity profile, approved content, and stable task IDs. An outstanding `revision.md`, retrospective draft, or other unapplied candidate is archived and is never applied by restart.

The replaced live execution is retained read-only under `.lemurs/plans/PLAN/executions/N/`. Restarts archive executions 1, 2, 3, and so on without nesting or overwriting earlier archives. Each archive keeps the prior plan, activation and revision history, Mort reports, Julien reviews, completion evidence, retrospectives, drafts, and their relative evidence links together. The new live execution contains only the reset plan, an empty run area, its fresh activation, immutable follow-up origin when applicable, and collision-safe restart records under `history/restarts/`.

Normal Maurice, Mort, and Julien work uses only the live execution. Prior reports, reviews, completion checkpoints, retrospectives, and drafts under `executions/N/` do not affect task selection, recovery, completion, or a new retrospective verdict. Retained Mort reports may appear only in the repository-wide retrospective friction inventory as operational lesson evidence. Follow-up origin is plan identity rather than execution evidence, so it remains live across restarts. Existing descendants can still resolve a source retrospective after the parent execution containing it is archived.

Restart holds both the repository execution lock and target plan lock. It allows a dirty worktree, warns without changing it, and records the exact Git HEAD and worktree status in the restart record. Lemurs does not restore, verify, or roll back Git, databases, deployments, services, or other external state. Without `--yes`, the command confirms these consequences before changing plan data.

Mort and Julien commit every successfully completed task with staged changes by default, using the task title as the commit message. A default invocation normally requires a clean worktree before any provider session starts. Mort accepts a dirty worktree when the same unfinished task's latest commit-enabled report ended in `retry` or `blocked`; after recovery, it supplies that report to the next Mort session and includes the retained work in the task's successful automatic commit. Other dirty worktrees remain rejected. Lemurs stages with `git add -A`, inspects the staged diff, and records the full commit hash when it creates a commit. Tasks without staged changes complete without a commit.

Automatic commits are best effort. A staging, inspection, or commit failure warns but leaves the task `done`, preserves the index and worktree, and does not stop later tasks or turn an otherwise successful command into a failure. A later successful automatic commit may therefore combine its task with retained edits from an earlier retry, blocker, or Git failure. Commit-enabled Mort reports include an `Automatic Commit` section recording `created`, `failed`, or `not attempted`; a successful task with no staged changes reports `not attempted` with reason `no changes` and emits `Automatic commit: not attempted; no changes`. Pass `--no-commit` to either command to preserve the existing warn-and-preserve dirty-tree behavior for the whole invocation; it creates no automatic commits and adds no automatic-commit report metadata. Detailed Git diagnostics go to stderr and the report, while lifecycle output and followers receive only the concise result.

```bash
lemurs mort email-registration
lemurs julien email-registration
lemurs mort email-registration --no-commit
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
lemurs julien --help
lemurs follow --help
lemurs list-plans --help
lemurs restart-plan --help
lemurs delete-plan --help
```

Global configuration is stored under `$XDG_CONFIG_HOME/lemurs/config`, falling back to `$HOME/.config/lemurs/config`.

Provider selection is configuration-only and role-specific:

```bash
lemurs config set mort-agent codex
lemurs config set maurice-agent claude
lemurs config set julien-agent claude
```

The underscore aliases `mort_agent`, `maurice_agent`, and `julien_agent` are equivalent. Each provider resolves project configuration, then global configuration, and is otherwise unconfigured. Direct Mort requires only `mort_agent`; direct Maurice planning, retrospective, and follow-up work requires only `maurice_agent`; Julien requires all three before it creates, revises, or executes a plan. There is no provider detection, cross-role fallback, or provider invocation flag. The removed `agent` key and `--agent` options fail with migration guidance. Existing `agent=...` lines are ignored and left untouched.

Mode, model, and reasoning settings continue to use invocation option, project configuration, global configuration, then their applicable built-in or provider-aware default.

Mort has one model setting shared by both providers. Set it for one project with either accepted key spelling, or globally for all projects:

```bash
lemurs config set mort-model gpt-5.4
lemurs config set mort_model claude-sonnet-4-5
lemurs config --global set mort-model provider/model-name
```

For a Mort run, model precedence is `lemurs mort --model MODEL`, project `mort_model`, global `mort_model`, then the provider default. `lemurs init --mort-model MODEL` initializes or updates the project setting using the same project/global/default resolution. Model names are passed through unchanged for Codex or Claude Code to validate, so changing `mort_agent` while retaining an incompatible model uses that provider's normal failure and Mort retry flow. Use `default` to restore provider-selected behavior; Lemurs then omits the provider's `--model` flag:

```bash
lemurs config set mort-model default
lemurs mort email-registration --model default
```

Mort also has one reasoning-effort setting shared by both providers. Configure it for the project or globally with either key spelling:

```bash
lemurs config set mort-reasoning-effort high
lemurs config set mort_reasoning_effort xhigh
lemurs config --global set mort-reasoning-effort medium
```

Reasoning-effort precedence is `lemurs mort --reasoning-effort EFFORT`, project `mort_reasoning_effort`, global `mort_reasoning_effort`, then `default`. `lemurs init --mort-reasoning-effort EFFORT` initializes or updates the project setting with the same resolution. Supported values are `default`, `none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`, and `ultra`; availability still depends on the selected provider and model. Lemurs sends an explicit effort to Codex as the invocation-scoped `model_reasoning_effort` setting and to Claude Code with `--effort`.

Use `default` to select the model's advertised default reasoning effort with Codex, independently of `model_reasoning_effort` in Codex configuration. Lemurs reads the effective Codex model only to resolve that model-default effort; it does not change Codex's own [default model configuration](https://learn.chatgpt.com/docs/config-file/config-basic). Claude Code receives no reasoning-effort override and retains its own configured/default behavior. If the installed Codex CLI cannot identify the model or its default effort, Mort warns and falls back to Codex's configured/default behavior:

```bash
lemurs config set mort-reasoning-effort default
lemurs mort email-registration --reasoning-effort default
```

Maurice and Julien have equivalent per-role model and reasoning-effort settings:

```bash
lemurs config set maurice-model default
lemurs config set maurice-reasoning-effort high
lemurs config set julien-model default
lemurs config set julien-reasoning-effort high
```

`lemurs maurice --model` and `--reasoning-effort` override Maurice for one interactive meeting. `lemurs julien` accepts role-prefixed overrides such as `--mort-model`, `--maurice-model`, `--julien-model`, and their reasoning-effort counterparts. Julien routes Mort execution and reports through `mort_agent`, all Maurice planning, recovery, retrospective, and follow-up turns through `maurice_agent`, and every Julien review through `julien_agent`. Each role resolves its model-default reasoning against its own provider and preserves that provider's argument syntax.

Claude Maurice meetings, including Julien's autonomous Maurice turns, use Claude Code's Auto permission mode. They require a current Claude Code provider and model that support Auto; explicit `ask` rules and required human interaction may still prompt.

A mixed Julien run can therefore use Codex for implementation and Claude Code for both planning and review:

```bash
lemurs config set mort-agent codex
lemurs config set mort-model gpt-5.4
lemurs config set mort-reasoning-effort high
lemurs config set maurice-agent claude
lemurs config set maurice-model sonnet
lemurs config set julien-agent claude
lemurs config set julien-model opus
lemurs julien email-registration --no-commit
```

## Autonomous terminal output

Autonomous Mort and Julien write lifecycle and transcript output to stdout.
Connection, waiting, warning, and deprecation messages go to stderr. Concise
output is the default; it suppresses provider narration and tool progress while
showing plan and task ordinals, role boundaries, outcomes, session telemetry,
retained report paths, and a final run summary:

```text
Plan: email-registration
Mort attempt 1/4 for task 1/3: T001 - Add the registration service operation
Mort session started: codex (model: provider default, reasoning effort: model default)
Mort session finished: status success, elapsed 5s, input 12 345, cached 2 000, output 856
Automatic commit: created 0123456789abcdef0123456789abcdef01234567 - Add the registration service operation
Mort outcome: done
Report: .lemurs/plans/email-registration/runs/20260719T223005Z-T001.md
Run summary: completed in 5s; sessions: 1; input tokens: 12 345; cached input tokens: 2 000; output tokens: 856
```

Pass `--verbose` to autonomous Mort or Julien to add decoded provider narration
and readable tool progress to the same lifecycle output. Verbose output never
prints provider JSON events, hidden reasoning, or thinking content. Interactive
Mort rejects `--verbose` because the interactive provider terminal is already
live, and rejects the autonomous-only `--max-retries` option.

Autonomous Mort and Julien show Mort attempts as
`current/(max-retries + 1)`. Julien also adds collaboration counters at role
boundaries: blocker cycles use `current/max`, Maurice recovery starts with
`proposal` and then uses `response current/review-rounds`, and Julien reviews
use `current/(review-rounds + 1)`.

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

Mort's structured result includes `LEMURS_LEARNINGS` for concise, durable repository-specific execution facts and corrected setup or verification paths discovered after avoidable detours. Generic advice and task-specific implementation details do not belong there; `none` is valid. All five Mort result fields are required in autonomous and interactive execution, so omitting `LEMURS_LEARNINGS` makes the attempt a retry. Every new run report contains `## Repository Learnings` for `done`, `retry`, and `blocked` outcomes. Reports missing this or any other required identity, outcome, telemetry, summary, or verification field are unsupported when consumed.

TTY decoration is conservative. Capable UTF-8 terminals may receive restrained
color and status symbols; `NO_COLOR`, redirected output, `TERM=dumb`, and
non-UTF-8 locales use deterministic ASCII with no ANSI control sequences. The
installation remains dependency-free beyond Bash and awk: `install.sh` installs
the executable, built-in instructions, and bundled JSONL decoder under
`share/lemurs/`.

## Following Runs

`lemurs follow` replays the active autonomous Mort or Julien run from its first
event, follows Mort, Maurice, and Julien live, stays open for later runs, and
supports multiple simultaneous followers:

```bash
# Terminal 1
lemurs follow --verbose

# Terminal 2
lemurs julien email-registration
```

## Autonomous recovery with Julien

Create and execute a plan end to end from an exact user-authorized goal:

```bash
lemurs julien --new email-registration \
  --prompt "Add verified email registration without changing existing sign-in"
lemurs julien --new parser-hardening \
  --prompt $'Harden malformed-input handling.\nPreserve the public parser API.' \
  --task-complexity low --retro
```

`--prompt` and `--task-complexity` are new-plan-only, and a new plan requires a nonblank prompt. Maurice receives that exact prompt as its complete authority, inspects the repository, and may edit only the new schema-2 `plan.md`. It must produce a complete executable draft without asking questions or implementing code; a consequential choice that repository evidence cannot settle is reported as blocked. Julien then reviews the request, repository evidence, complexity profile, and draft read-only. `--review-rounds` bounds Maurice revise-and-review responses. Mort is never launched until Julien approves and Lemurs validates and atomically activates the plan.

The exact prompt bytes are retained read-only at `.lemurs/plans/PLAN/history/creation/request.txt`. The same creation directory records each Maurice proposal, each Julien review, the final activation or escalation, and links the activation snapshot. A provider failure, malformed or unsafe draft, unauthorized tracked or Lemurs-control mutation, unresolved decision, explicit escalation, or exhausted review limit exits nonzero, retains the draft and evidence, writes an actionable report under `reviews/`, and directs the user to `lemurs maurice PLAN`. That meeting receives the retained request and review record so the user does not need to restate the goal. Existing Julien options—including role model and reasoning overrides, retry and review limits, `--no-commit`, `--verbose`, and `--retro`—continue across planning and execution.

Run Julien on an existing active plan when implementation should continue through recoverable blockers without another interactive planning meeting:

```bash
lemurs julien email-registration
lemurs julien email-registration --no-commit
lemurs julien --latest --max-retries 3 --max-blocker-cycles 10 --review-rounds 1
lemurs julien email-registration --retro --max-followups 3
```

Julien always runs autonomously. Each Mort task attempt, Maurice recovery proposal, and Julien review gets a fresh provider session. On `retry`, Mort is retried up to the configured per-invocation limit. On `blocked`, Maurice receives the approved plan, task, latest report, retained draft revision, and prior Julien reviews. Maurice leaves a draft recovery revision; Julien reviews it read-only and may approve, request a bounded response, or escalate.

Approval is limited to evidenced changes within the approved goal and scope. New product preferences, broader scope, weakened acceptance or verification, unsupported proposals, repeated unresolved blockers, and exhausted limits are escalated to the user. Escalation exits nonzero, preserves `revision.md` as a draft, writes an actionable report under `.lemurs/plans/PLAN/reviews/`, and directs the user to `lemurs maurice PLAN`. That Maurice meeting receives the retained Julien and triggering Mort evidence and asks for the consequential decision. Autonomous Maurice and Julien never choose a new user preference. Limits reset whenever Julien is explicitly invoked again. By default, Julien commits only a Mort attempt that eventually returns `done`; retry and blocked attempts, Maurice recovery sessions, and Julien reviews never trigger a commit. A Git failure does not change retry counters, recovery policy, task progression, final status, or cleanup. With `--no-commit`, dirty worktrees retain the existing warn-and-preserve behavior and no automatic-commit report section is added.

With `--retro`, Julien accepts an active plan or resumes the closure loop from a completed plan. The default follow-up limit is three per invocation; use `--max-followups N` to change it. `--max-followups` is rejected without `--retro`, and zero performs the audit but creates no plan. A later explicit invocation receives a fresh allowance. Generated names use the first unused `ROOT-followup-N` sequence and never overwrite an existing plan. Each child inherits the completed parent's effective task-complexity profile and records machine-readable root, parent, generation, and source-retrospective lineage in `history/origin.md`. Maurice proposals, Julien creation reviews, and the activation snapshot remain under the child plan's `history/`. Review or planning failures retain the draft and write a completion-loop escalation under the relevant plan's `reviews/`.

The repository execution lock and every plan lock acquired along the chain remain held until the invocation ends. Lifecycle output and `lemurs follow` include audit, proposal, review, activation, transition, achieved-closure, and escalation events. Session and token totals cover Mort, Maurice, and Julien sessions across the entire chain. Retry, blocker, review, model, reasoning, commit, verbose, and follower settings carry across each transition.

Without a plan argument, Maurice, Mort, Julien, `restart-plan`, and `delete-plan` show an interactive plan chooser. `maurice --follow-up` limits that chooser to completed parents, while `restart-plan` includes active and completed plans. In scripts and other non-terminal contexts, supply a plan name or `--latest`.

Lock contention is fail-fast. Normal Maurice planning locks only its target plan, so meetings for different plans may overlap each other and may run while Mort or Julien works on another plan. Interactive follow-up planning holds the validated root, immediate-parent, and generated-child plan locks in stable ancestry order without taking the repository execution lock, so unrelated plan families remain available. A Maurice retrospective holds both the repository execution lock and its target plan lock so the audited repository state cannot change through Mort or Julien during the meeting. Mort and Julien also hold both locks for their complete run: they remain mutually exclusive across the repository, and Maurice cannot open the plan they are executing. Initialization and project configuration require the repository lock. Direct restart and deletion require both the repository lock and their target plan lock. The repository execution owner remains available at `.lemurs/.lock/pid` for `lemurs follow`, while per-plan owners are recorded under `.lemurs/.locks/plans/PLAN/pid`. Maurice-requested deletion still asks for confirmation; if execution owns the repository lock, Lemurs restores a valid draft candidate and retains the plan.

`list-plans` prints supported plans from newest to oldest by creation time as `NAME [STATUS]`, then prints unsupported plans alphabetically as `NAME [unsupported]`. Repeat `--status` to include any of several current statuses, such as `lemurs list-plans --status draft --status completed`; status filters apply only to supported plans.

The underlying coding agent identifies itself as Maurice during planning, Mort during implementation, and Julien during recovery review; Lemurs does not assign a role name or persona to the user. Maurice opens without a synthetic user message while its workflow and plan context remain in the provider's session instructions. A new placeholder draft asks you for the problem and desired outcome before inspecting the repository; the plan name is never treated as the goal. Maurice saves unfinished meetings as drafts and asks for approval inside the meeting. Once Maurice marks a plan or interactive revision active, Lemurs validates and applies it without a duplicate CLI approval prompt. Active-plan candidates use `revision.md`, retained candidates are normalized to draft, and completed task sections remain immutable. Mort treats each approved approach as binding for behavior, architecture, interfaces, and constraints, while adapting harmless repository drift in names, paths, or local mechanics and reporting that adaptation. Material divergence requiring a consequential decision is a blocker. Autonomous Maurice recovery proposals remain drafts until Julien approves them. If you explicitly ask Maurice to delete the current plan, Lemurs retains the separate destructive confirmation. Mort and Julien accept active plans only and never skip a blocked task.

`delete-plan` removes a plan created in collaboration with Maurice. Explicit names may identify supported or unsupported plans, and its chooser exposes both; `delete-plan --latest` considers current-contract plans only. Deletion asks for confirmation before permanently removing the plan, its live data, and every archived execution; pass `--yes` (or `-y`) to skip confirmation in scripts. Follow-up plans remain independently named plans, so delete a lineage in the order you intend.

## Test

Use the mocked local suite for focused checks; it does not require either
provider. `TEST_FILTER` matches the displayed test name:

```bash
TEST_FILTER="Mort model" bash tests/run.sh
```

Run the full suite for the current committed branch in GitHub Actions:

```bash
bash tests/remote.sh
```

The command requires a clean working tree and a same-named branch on `origin`
that already points to the current `HEAD`. To explicitly publish the branch
with a normal, non-force push before testing, use:

```bash
bash tests/remote.sh --push
```

Remote tests cover only that clean committed snapshot. Wait for the helper to
finish and return success before claiming full-suite verification; it prints
and watches the exact dispatched run and shows failed-step logs on failure.

Run relevant focused checks manually in Windows Git Bash after installation
changes or Windows-specific work. Linux compatibility is best-effort; no
multi-platform CI matrix is maintained.
