# Configure Lemurs

Run `lemurs config` inside your project to see its settings. Use `lemurs config set maurice-agent claude`, for example, to plan with Claude Code.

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

Tools that drive Lemurs can run `lemurs --version --json` to get the version, the `interface` number and a list of `capabilities`. The interface number increases only on a breaking change to a JSON shape, an event type or an exit code. Capabilities: `events` (the plan event log and `follow PLAN --json`), `status-json` (`pr PLAN --json` and `list-plans --json`, see [delivery](delivery.md#status-as-json)), `exit-codes` (the [exit-code contract](execution.md#exit-codes) of `mort`, `maurice --message`, `pr --fix` and `pr --handoff`), `message-json` (`maurice --message --no-start --json`, see [planning](planning.md)), `request-sources` (`messages request --source` and `messages requests --json`, see [execution](execution.md#queue-an-unplanned-request)), `plan-from-requests` (`maurice --new PLAN --requests` and `--open-requests`, see [planning](planning.md#plan-from-requests)), `message-closing` (`message`, `waiting_for`, `authority` and `delegation` in the `maurice --message --json` result), `correction-withdraw` (`pr PLAN --withdraw --reason`, see [delivery](delivery.md#withdraw-a-correction)), `review-message` (`pr PLAN --review --message`, see [delivery](delivery.md#review-without-a-terminal)), `approval-delegation` (the setting below, and Lemurs activating plans itself), and `merged-status` (`pr.state`, stage `merged`, and `pr PLAN --merged`, see [delivery](delivery.md#after-the-merge)).

## Set defaults once for new projects

The installer copies the CLI and its resources. It leaves your global configuration alone. A simple starting setup uses whichever provider you already use for all four roles and leaves model selection to that provider. To save that choice for future projects, run this once:

```bash
provider=codex  # use claude for Claude Code
for role in maurice mort julien clover; do
  lemurs config --global set "$role-agent" "$provider"
done
```

In each new repository, run `lemurs init`, then `lemurs config` to see the effective settings. Init copies available global values and preserves existing project choices. With no saved model override, all four model settings resolve to `default`. To pin a model for one role, set that role’s model key to a model available in its provider CLI. To restore provider selection in a configured project, for example, run `lemurs config set mort-model default`.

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

Autonomous Mort uses `codex exec` or `claude -p`; interactive Mort starts each task separately and asks you to confirm its outcome before Julien review. Mort and review/replanning feedback retry five times after the initial attempt by default, for six total attempts; use `--max-retries N` in either mode to change the limit, including zero. Status 130 and blocked outcomes stop immediately. All roles share project-local tooling access. Configure extra writable directories with `lemurs config set writable-roots '/absolute/one,/absolute/two'`; every provider launch receives native `--add-dir` arguments. The comma-separated list accepts absolute paths containing spaces; `none` is the default and still permits workspace writes. Filesystem roots and relative paths are rejected, and the setting cannot be global. Maurice considers implementation and independent verification permissions, explains missing grants, and prints the complete replacement command without applying it. Use `lemurs mort PLAN --one-task` to retain the single-task workflow. By default, each role lets its selected provider choose its model. For reasoning effort, Codex uses the selected model's advertised default while Claude Code retains its provider-configured/default behavior.

## Private instructions and project knowledge

Use `.lemurs/instructions.md` for human-owned private policy, authorization, preferences, and guardrails that should reach Maurice, Mort, Julien, and retrospectives without being checked in:

```markdown
- Never publish a release from a local feature branch.
- Ask before replacing the developer-owned integration database.
```

`.lemurs/knowledge.md` is the self-maintaining factual counterpart. Every role receives it as fallible, lowest-priority context; current repository evidence and all instruction layers override it. Mort and Maurice planning, revision, review-driven replanning, follow-up, and retrospective sessions maintain an isolated candidate with concise Markdown facts backed by repository paths or repeatable commands. Lemurs promotes a changed candidate only after the provider result and its normal plan, report, or retrospective artifact validate, and never overwrites a concurrent knowledge update. Julien reads a fixed, read-only session snapshot. Maurice can publish knowledge immediately while Julien reviews another plan in the same checkout; Julien keeps its original context. A private, append-only `.lemurs/.knowledge-publications` journal records validated publications as previous hash, resulting hash, and source artifact path. It is created lazily and retained without compaction. Candidate collisions still discard the stale candidate; knowledge is not merged. `LEMURS_LEARNINGS` remains per-run retrospective evidence. Every sentence of newly generated non-`none` learnings must reproduce fact text in Mort’s candidate exactly, ignoring whitespace, line wrapping and a leading list marker; separate facts may be separate entries; unrelated edits do not satisfy synchronization. Valid `done`, `blocked`, and `retry` candidates can publish; failed providers and malformed or unsynchronized results cannot. A concurrent update discards the candidate without claiming it was saved; its report remains available.

The next Mort or Maurice session creates a missing knowledge file; the next Maurice Ground pass can seed foundational verified facts, and later work maintains them incrementally without an extra provider session or eager scan.

An empty private-instructions file adds nothing to role prompts. The file must remain a regular file, never a symlink; if it is missing, sessions stop before provider launch and ask you to rerun `lemurs init` to restore an empty file. When it is non-empty, instruction precedence is Lemurs workflow and format contracts first, applicable checked-in `AGENTS.md` and `CLAUDE.md` repository instructions second, and private guidance last. The private file cannot override higher-priority rules. Maurice never edits it automatically, including after a retrospective recommendation, and applies no size cap or size warning; the user owns its contents. Interactive Maurice proposes changes in an isolated candidate only after an explicit user request. Lemurs displays the candidate diff after the session and asks `Keep changes to .lemurs/instructions.md? [y/N]`; accepting publishes edited or cleared contents with mode `600` only when execution is idle and the baseline is unchanged; otherwise the proposal is retained. Rejecting or reaching EOF leaves shared guidance unchanged without discarding otherwise valid planning or retrospective output. Deletion is invalid: Lemurs restores the original contents and permissions without offering confirmation, fails the session, and retains meeting artifacts without activating the plan or archiving the retrospective. Autonomous roles always restore private-guidance changes without confirmation.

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

The underscore aliases `mort_agent`, `maurice_agent`, `julien_agent`, and `clover_agent` are equivalent. Each provider resolves project configuration, then global configuration, and is otherwise unconfigured. Mort requires `mort_agent`, `julien_agent`, and `clover_agent`; `maurice_agent` is required only when Julien requests replanning. Direct Maurice planning, retrospective, and follow-up work requires `maurice_agent`. There is no provider detection, cross-role fallback, or provider invocation flag.

## Models and reasoning effort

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

Configure Clover explicitly with its own provider setting.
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

## Approval delegation

Approving a plan, approving a correction and deciding that a correction is not needed are the user's decisions. In a Maurice meeting the user is present. A command that carries the decision in an argument (`maurice PLAN --message`, `pr PLAN --review --message`, `pr PLAN --withdraw`) counts as the user's only when it runs at the user's terminal, with standard input and output both terminals. `approval_delegation` says what such a command may decide when it runs without a terminal, for example when an orchestrating agent drives Lemurs:

| Scope | Lets a command without a terminal |
| --- | --- |
| `no-change` | withdraw a correction that is still being planned (`pr PLAN --withdraw`), and close or abandon a PR review without a correction |
| `correction` | approve a correction: the proposal of `pr PLAN --review --message`, and a correction plan or its revision through `maurice CHILD --message` |
| `plan` | approve a new plan, or the revision of a plan, through `maurice PLAN --message` |

```bash
lemurs config set approval-delegation no-change,correction   # at your terminal; asks for confirmation, default No
lemurs config set approval-delegation none                   # off, the default
lemurs config                                                # shows approval_delegation=… and its source
```

Only the user sets it:

- It is project-only and lives in the ignored `.lemurs/config`; there is no global value, command-line option or environment variable.
- `config set` switches it on or widens it only at a terminal, after an explicit confirmation that defaults to No. Switching it off needs neither. Both work while other Lemurs commands run in the project.
- No message, plan, review comment or role instruction can set it, and Maurice is told never to edit configuration. Every command that starts a provider session reads the value first and keeps it for its own decisions: a wider value that appears while the command runs is not honoured by it, a narrower one is. A wider value you set with `config set` meanwhile stays for the commands started afterwards; any other wider value is put back with a warning.
- To tell the two apart, `config set approval-delegation` also writes the value and the time to a record outside the project, `$XDG_STATE_HOME/lemurs/approval-delegation/` (default `~/.local/state`), which a hand edit of `.lemurs/config` does not touch. A running command leaves a wider value in place only when that record names it and was written after the command started, and a reviewer's control-state audit ignores a change of the setting only when the record names the new value (or it is `none`). The record is not signed: a process with your file permissions that writes it as well as `.lemurs/config` passes for your `config set`.
- This is a control of procedure, not of cryptography: Lemurs runs as you, so a process with your file permissions can still edit `.lemurs/config` between commands. `lemurs config` always prints the value, and while it is on every Mort run, meeting, review and withdrawal starts with `Approval delegation in force: …`.

Every decision applied without a meeting names its authority: the JSON result carries `authority` (`user` or `delegation:SCOPE`) and `delegation` (the scopes in force), the command prints `Authority relied on: …`, and the plan event log gets an [`approval` event](execution.md#plan-event-log). Without an authority the command changes nothing, reports what is missing and exits 3.

Lemurs, not Maurice, activates a plan. Maurice writes a meeting result that reports the approval it received; Lemurs validates the candidate, decides whose authority the approval carries and sets the status. No agent session has to judge whether an approval is genuine in order to edit a plan's status.

## Pull request checks

`pr_checks` (`pr-checks`) is project-only: `required` (default) or `none`. Set `none` in a repository that runs no CI on pull requests, so `lemurs pr PLAN --handoff` closes the author draft without waiting for checks; see [delivery](delivery.md#a-repository-without-pull-request-checks).

```bash
lemurs config set pr-checks none
```

## Clover reviews

`clover_reviews` (`clover-reviews`) is project-only: `tasks` (default) or `final`. With `final`, Clover reviews only the complete delivery diff at the plan's final review; each task is committed after Julien's approval alone. Final acceptance still needs both Julien and Clover on the same snapshot. Use it where Clover's per-task reviews rarely change the outcome, for example many small UI tasks.

```bash
lemurs config set clover-reviews final
```

Change it between runs. A task approval begun under the other value is not reused: its reviews start again with the reviewers the current value requires. Approvals already sealed for completed tasks keep the reviewers of their time.

## Provider permissions

All Codex launches use workspace-write and network access. Autonomous Mort, Maurice replanning, and every Julien review use `--approve-for-me` with `approval_policy=on-request`, so native automatic review can evaluate escalation requests. That flag selects workspace-write itself and must not be combined with `--sandbox`. Interactive Codex sessions retain the provider's configured approval policy. An initial sandbox failure permits native escalation for necessary authorized work, or an equivalent permitted evidence path. Final approval rejection and explicit prohibitions remain terminal for the operation. An automatic review that timed out or could not run is not a final rejection; the session requests the operation once more. Failed optional diagnostics do not block implementation, while explicit prerequisites such as Maven exclusivity still require evidence. See [Codex automatic review](https://learn.chatgpt.com/docs/sandboxing/auto-review).

Claude Maurice meetings/replanning and autonomous Mort and Julien use `--permission-mode auto`; interactive Mort retains its provider-selected mode. Auto requires a supported provider/model and can reject actions, retains explicit ask/deny rules, and may disregard broad interpreter allow rules. User/project rules and managed restrictions remain loaded; Lemurs never retries with bypass flags or broader permissions. See [Claude permission modes](https://code.claude.com/docs/en/permission-modes).

Every role prompt includes resolved roots, their source, and the launch permission mode. Roots grant directory access; provider-specific command grants, local service availability, and OS Automation/Accessibility permissions remain separate. Before expensive work, probe only the paths, commands, services, and devices required by the task. Report required checks still unavailable after permitted recovery as Mort `blocked` or autonomous Maurice/Julien `escalate`, with the operation, provider diagnostic, missing evidence, and applicable remedy. Never repeat rejected approval requests, violate explicit prohibitions, or claim unperformed verification passed.

Julien can run tests, builds, screenshots, emulator interactions, and explicitly authorized local fixture operations, writing generated artifacts to temporary or existing ignored build/output directories. Role responsibilities and project restrictions still apply: Julien cannot edit implementation, tests, configuration, plans, instructions, knowledge, retained evidence, Git staging/history, or permissions; Maurice keeps its document-editing boundaries. Lemurs points `PYTHONPYCACHEPREFIX` at a private temporary directory for each provider session and removes it afterwards, so Python that an agent runs leaves no `__pycache__` in audited source; isolated runs (`python3 -I` or `-E`) ignore the variable. The directory is created under `/tmp` when `TMPDIR` is inside a checkout. Lemurs commands that an agent runs do not load bytecode from it. Existing mobile writable roots and backend-local caches need no guessed additional grants. Backend lifecycle and data changes require explicit task scope. Tooling access does not establish a plan dependency: unrelated planning may continue in either repository during review. Agents share cross-repository plan context through coordination commands, messages, and supplied handoff evidence rather than opening another repository’s plan files. Lemurs still internally validates referenced source plans for declared handoffs.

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
