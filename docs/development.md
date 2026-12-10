# Develop and test Lemurs

For example, run `TEST_FILTER="Mort model" bash tests/run.sh` from the Lemurs source checkout to check model selection.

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

[Shared principles](../instructions/principles.md) connect intent, investigation, simple complete solutions, meaningful verification, evidence-led review, recovery, and precise claims. Ordinary role prompts and completed-plan retrospectives load them once, before role and repository guidance, using the existing instruction-directory selection. They do not grant permissions or change plan schemas, approval flows, result fields, or controller ownership.

The methodology draws on Superpowers' [causal investigation](https://github.com/obra/superpowers/blob/main/skills/systematic-debugging/SKILL.md) and [evidence before completion claims](https://github.com/obra/superpowers/blob/main/skills/verification-before-completion/SKILL.md), adapted to Lemurs' role boundaries and retained evidence. Superpowers is not a runtime dependency.

An ordinary bug report is sufficient for Maurice to begin investigating. He reproduces the defect with the repository's own tooling, traces it to a root cause and its affected callers, checks consequential planning assumptions, and separates observations from reports and hypotheses. He never edits tracked source or implements a fix. He plans no investigation task for Mort: every task changes behavior, tests, documentation, or tooling. When the meeting cannot reproduce or root-cause the defect, he reports what was tried, what is missing, and the remaining hypotheses, and asks the user how to proceed. Consequential implementation choices follow the normal planning/revision process.

Mort preserves useful work across retries and evaluates feedback against the approved contract. Julien independently checks behavioral evidence and the integrated goal; Clover checks agreed conventions and concrete readability, keeping personal preferences advisory. Retrospectives preserve successful practices and supported prevention lessons while separating repository facts from human-owned policy. Reviewed TDD and its correction flow retain unfinished implementation. Verification is proportionate: no universal full-suite rule or automatic repetition of still-applicable evidence after a session change.

`TEST_FILTER=principles bash tests/run.sh` deterministically checks instruction overrides, single inclusion, and precedence across both providers, all roles, and completed-plan retrospectives. Installation has a separate test group. These mocked tests establish prompt delivery and compatibility, not model compliance.

`tests/principles.py live` is an opt-in, standard-library behavioral runner. Capture prompts with `PRINCIPLES_CAPTURE_DIR=/tmp/candidate-prompts TEST_FILTER=principles bash tests/run.sh`. For a pinned baseline source checkout, use the same test harness and runner with `PRINCIPLES_BASELINE=1`; this suppresses candidate-only assertions while retaining source-built provider capture. Live fixtures reuse those captured instruction prefixes with fixed synthetic session contexts; they do not exercise the entire interactive controller.

```bash
python3 tests/principles.py live \
  --baseline BASELINE_REVISION --candidate CANDIDATE_REVISION \
  --baseline-prompts /tmp/baseline-prompts --candidate-prompts /tmp/candidate-prompts \
  --codex-model PINNED_CODEX_MODEL --claude-model PINNED_CLAUDE_MODEL \
  --effort medium --output /tmp/principles-comparison
```

The matrix is eight fixed scenarios × two providers × two instruction versions × two repetitions (64 runs), in disposable repositories with no original project data or services. Four independent calls may run concurrently. Keep provider settings/customizations identical across each comparison. The manifest pins revisions, CLI versions, models, effort, prompt hashes, fixtures and rubrics. Raw prompts, tool events, artifacts, timing, available usage, deterministic checks and initially unscored judgment criteria remain local. Inspect recorded actions and artifacts against every rubric before recording judgment; a provider exit or a green automated check alone cannot establish acceptance. Investigate failures and record additional affected comparisons after correction. Commit only a sanitized summary, describe the evidence's limits, and report equally successful baseline behavior honestly. Live calls never run in normal CI.

The [engineering principles comparison](../tests/principles-results.md) records the evaluated revisions, outcomes, corrections, overhead and limitations.

Run relevant focused checks manually in Windows Git Bash after installation
changes or Windows-specific work. Linux compatibility is best-effort; no
multi-platform CI matrix is maintained.
