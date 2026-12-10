# Lemurs

Lemurs helps you take a change from idea to draft pull request using your installed Codex or Claude Code CLI. You plan the work with Maurice and approve it when it’s ready. Mort implements the tasks, Julien checks that the result meets the plan, and Clover reviews the code for readability and project conventions. You decide when to start execution and when to merge.

## Install

You’ll need Bash 3.2+, Git, Python 3, the GitHub CLI (`gh`), and one signed-in coding CLI. Choose Codex CLI 0.134.0+ or Claude Code. The same provider can handle all four roles.

```bash
git clone https://github.com/painconfess/lemurs.git
cd lemurs
./install.sh
export PATH="$HOME/.local/bin:$PATH"
lemurs --version
```

If your shell doesn’t already include that directory, add the export line to your shell startup file.

## Try one change

Switch from the Lemurs clone to **your own project**. Choose a clean checkout with an existing branch on GitHub and an `origin` pointing to a repository where you have push access. Maurice checks the target before planning.

```bash
cd /path/to/your/project
gh auth status
lemurs init
```

Lemurs keeps plans and reports in a private project directory, `.lemurs/`. If initialization adds its ignore rule to `.gitignore`, review and commit that change so execution can start from a clean checkout.

You can [save provider defaults once for future projects](docs/configuration.md#set-defaults-once-for-new-projects). Model names are optional.

For a new project without saved defaults, configure the four roles and check the result. Change the first line to `provider=claude` for Claude Code.

```bash
provider=codex
for role in maurice mort julien clover; do
  lemurs config set "$role-agent" "$provider"
done
lemurs config
```

**Optional worktree setup.** Mort verifies changes in fresh Git worktrees. If your checks need ignored dependencies or a local test fixture, [create a setup script](docs/execution.md#prepare-a-fresh-worktree) after `lemurs init` and register it before your first run:

```bash
lemurs config set worktree-setup .lemurs/worktree-setup.sh
```

Skip this step if your checks already run in a fresh checkout.

Start a meeting. Replace `main` with the remote branch you want the change to build on.

```bash
lemurs maurice --new document-test-command --base main
```

For a single answer, use `lemurs maurice PLAN --message "…"` or
`lemurs maurice --latest --message "…"`. Maurice runs once. A resolved plan
that your message approves uses the normal approval checks and starts Mort
automatically; if questions remain, Lemurs keeps the draft and offers to reopen
Maurice, or prints the command to continue later. Run without a terminal, the
approval counts only under an
[approval delegation](docs/configuration.md#approval-delegation).

Try asking “Find the command this project uses to run its tests and add it to the README.” Review Maurice’s proposed scope and verification, then approve the plan when you’re satisfied. At the prompt to start Mort, press Enter to leave execution for later.

When you’re ready, run Mort. It works on a dedicated branch and, after successful review and verification of changes, pushes a branch and opens a draft PR. The second command shows its status.

```bash
lemurs mort document-test-command
lemurs pr document-test-command
```

## Set up with a coding agent

Paste this into your coding agent from the project you want to use:

> Help me set up Lemurs using https://github.com/painconfess/lemurs#install. Check prerequisites, GitHub access, the remote base branch, and available providers. Initialize this project and fill any unconfigured roles with my working provider. Check whether verification needs ignored dependencies or fixtures in a fresh worktree. If so, help me configure the worktree setup script before my first Mort run. Show me what changed, the effective configuration, and the command to start my first Maurice meeting. I’ll lead the meeting and decide when to run Mort.

## Guides

- [Configure providers, permissions, and project instructions](docs/configuration.md)
- [Plan, revise, or follow up on work](docs/planning.md)
- [Run tasks, follow progress, and recover interrupted work](docs/execution.md)
- [Review a draft PR and hand it off](docs/delivery.md)
- [Coordinate work across projects](docs/connected-projects.md)
- [Develop and test Lemurs](docs/development.md)

For command syntax and examples, run `lemurs --help` or `lemurs COMMAND --help`.
