# Lemurs

Lemurs is a Bash CLI for collaborative planning and isolated coding-agent execution. It wraps the installed Codex or Claude Code CLI; it does not use provider APIs.

Morris runs structured planning meetings inside a Git repository. Mort executes every remaining task in order by default, opening a fresh coding-agent session and recording a separate result for each task. Plans and retained run reports live in the gitignored `.lemurs/` directory.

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

## Start a repository

```bash
cd path/to/git-repository
lemurs init --agent codex --mort-mode autonomous \
  --mort-model default --mort-reasoning-effort default
lemurs morris --new email-registration
lemurs mort email-registration
```

`init` is idempotent and adds `/.lemurs/` to the repository root `.gitignore`. With no configured agent, it detects Codex first and then Claude Code. Autonomous Mort uses `codex exec` or `claude -p`; interactive Mort starts each task separately and asks you to confirm its outcome before advancing. Codex Mort sessions receive outbound network access within the workspace-write sandbox, while Morris retains the provider's normal network policy. Use `lemurs mort PLAN --one-task` to retain the single-task workflow. By default, Mort lets the selected provider choose its model. For reasoning effort, Codex uses the selected model's advertised default while Claude Code retains its provider-configured/default behavior.

Pass `--commit` to create a commit after every successfully completed task, using the task title as the commit message. Mort requires a clean worktree with this option so unrelated changes cannot be included; it stages all changes produced by the task and creates an empty commit when the task has no file changes. Without `--commit`, Mort does not create commits.

```bash
lemurs mort email-registration --commit
```

## Commands

`lemurs --help` prints a compact catalog of the six top-level commands. Use
command-specific help for complete usage forms, arguments, options, accepted
values, defaults, and examples:

```bash
lemurs init --help
lemurs config --help
lemurs morris --help
lemurs mort --help
lemurs list-plans --help
lemurs delete-plan --help
```

Configuration precedence is invocation flag, project configuration, global configuration, then agent detection or the applicable default. Global configuration is stored under `$XDG_CONFIG_HOME/lemurs/config`, falling back to `$HOME/.config/lemurs/config`.

Mort has one model setting shared by both providers. Set it for one project with either accepted key spelling, or globally for all projects:

```bash
lemurs config set mort-model gpt-5.4
lemurs config set mort_model claude-sonnet-4-5
lemurs config --global set mort-model provider/model-name
```

For a Mort run, model precedence is `lemurs mort --model MODEL`, project `mort_model`, global `mort_model`, then the provider default. `lemurs init --mort-model MODEL` initializes or updates the project setting using the same project/global/default resolution. Model names are passed through unchanged for Codex or Claude Code to validate, so switching providers while retaining an incompatible model uses that provider's normal failure and Mort retry flow. Use `default` to restore provider-selected behavior; Lemurs then omits the provider's `--model` flag:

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

Use `default` to select the model's advertised default reasoning effort with Codex, independently of `model_reasoning_effort` in Codex configuration. Claude Code receives no reasoning-effort override and retains its own configured/default behavior. If the installed Codex CLI cannot identify the model or its default effort, Mort warns and falls back to Codex's configured/default behavior:

```bash
lemurs config set mort-reasoning-effort default
lemurs mort email-registration --reasoning-effort default
```

The model and reasoning-effort settings affect autonomous and interactive Mort sessions only. Morris selection remains provider-controlled and may still be changed interactively.

To watch autonomous Mort progress live, keep a follower open in a second terminal:

```bash
# Terminal 1: stays active until Ctrl-C
lemurs mort --follow

# Terminal 2: run all remaining tasks, each in a fresh session
lemurs mort email-registration
lemurs mort --latest
```

The follower waits when no task is running, streams the full autonomous invocation across all of its fresh task sessions, and then waits for the next repository-wide Mort run regardless of plan or provider. It does not acquire the repository lock, so Mort and multiple followers can run normally. Watcher status goes to stderr and Mort output goes to stdout. Interactive Mort sessions are excluded because they already display progress directly and their captured terminal output is unsuitable for following. `--follow` is standalone and cannot be combined with `--one-task` or other execution options.

Without a plan argument, Morris, Mort, and `delete-plan` show an interactive plan chooser. In scripts and other non-terminal contexts, supply a plan name or `--latest`.

`list-plans` prints plans from newest to oldest by creation time. Repeat `--status` to include any of several statuses, such as `lemurs list-plans --status draft --status completed`; without filters, it includes every plan. Legacy plans without creation metadata use their last-updated time for ordering.

The underlying coding agent identifies itself as Morris during planning and Mort during implementation; Lemurs does not assign a role name or persona to the user. Morris opens without a synthetic user message while its workflow and plan context remain in the provider's session instructions. A new placeholder draft asks you for the problem and desired outcome before inspecting the repository; the plan name is never treated as the goal. Morris saves unfinished meetings as drafts. Active-plan changes use `revision.md` and are applied only after validation and explicit approval; completed task sections remain immutable. If you explicitly ask Morris to delete the current plan, Lemurs confirms the request after the meeting before removing it. Mort accepts active plans only, never skips a blocked task, and allows dirty worktrees with a warning unless `--commit` is selected. The coding agent never commits or reverts changes; Lemurs creates task commits only when explicitly requested with `--commit`.

`delete-plan` removes a plan created in collaboration with Morris. It accepts draft, active, and completed plans and asks for confirmation before permanently removing the plan and all retained revisions and run reports; pass `--yes` (or `-y`) to skip confirmation in scripts.

## Test

The suite uses mocked Codex and Claude executables and does not require either provider:

```bash
bash tests/run.sh
```

Run the same command manually in Windows Git Bash after installation changes or Windows-specific work. Linux compatibility is best-effort in v1; no multi-platform CI matrix is maintained.
