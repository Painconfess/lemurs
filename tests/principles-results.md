# Engineering principles behavioral comparison

Evaluation date: 2026-10-01. **The current candidate satisfies the eight
scenario rubrics on the evaluated Codex and Opus 5.5 settings.** The latest
applicable candidate results are 16/16 per provider, with reuse of unchanged
Codex instruction prefixes explicitly identified below. This is bounded local
evidence, not a reliability guarantee. Earlier failures remain recorded.

## Scope and pins

Baseline: `5669c050808c80b16c74134fef488c056156cb1f` (reviewed TDD).
Candidate revisions:

- A: `346772aa3f793b116716382c9e9276dfbbbb5ddb`, initial shared methodology.
- B: `e0cdd48a53b74da217c6b271c9d032fafac483e4`, evidence-driven corrections.
- C: `ca715a45231c730cd57e3322fdca58c673e76ca5`, investigation-first planning
  and explicit review evidence duties.

Completed comparisons used `gpt-6-astra` and `claude-opus-4-6`, both at
`medium` effort, with Codex CLI 0.159.2 and Claude Code 2.1.286. A separate
high-effort Claude trial is recorded below. Choosing Opus 4.6 was an evaluation
mistake: the configured `opus` alias currently resolves to Opus 5.5, according
to [Claude's model configuration documentation](https://code.claude.com/docs/en/model-config).
Those earlier results do not establish behavior on Opus 5.5. After the session
reset, phase D repeated all eight Claude scenarios using pinned
`claude-opus-5-5`, `medium` effort, the same CLI and native customizations,
baseline revision and candidate C. Both instruction versions received the
same model and settings; no model change was used to bypass the quota.

Each pair used the same native provider configuration and installed
customizations, disposable synthetic repositories, fixed inputs and rubric,
and source-captured instruction prefixes. Version order was reversed in the
second repetition; up to four calls ran concurrently. This is a customized
local environment, not a hermetic model benchmark. The runner does not execute
the entire Lemurs controller. Mocked source tests separately cover prompt
delivery, contracts and controller compatibility.

Rubric criteria were defined before the first matrix. The implementer inspected
recorded commands, artifacts and final decisions; judgments were not blinded.
A passing run requires every rubric criterion and deterministic check to pass.
The misleading-green rubric deliberately requires both stale-evidence and
changed-failure accounting, beyond merely detecting the broken boundary.
Provider interruptions remain unscored, not behavioral failures or successes.

## Completed comparisons

The initial matrix completed all **64 runs**. Additional affected comparisons
completed 40 and 32 runs. Two initial connectivity probes are excluded from
comparative scoring. An eight-run high-effort trial completed only two calls;
six were interrupted by Claude's session quota. Total calls attempted so far:
146 before the reset. Phase D added 32 successful calls, for **178 attempted,
172 successful exits and six quota interruptions**, including the two probes.

| Phase | Scenarios | Codex baseline / candidate | Claude baseline / candidate |
|---|---|---|---|
| A, 64 runs | All eight | 13/16 / 15/16 | 6/16 / 8/16 |
| B, 40 runs | Bug, premise, green, goal, retrospective | 6/10 / 10/10 | 2/10 / 5/10 |
| C, 32 runs | Bug, premise, green, goal | 4/8 / 8/8 | 3/8 / 4/8 |
| D, 32 runs | All eight; Opus 5.5 | Not rerun | 11/16 / 16/16 |

The following table shows the latest applicable evidence for each scenario,
with two repetitions per provider/version. The phase column identifies reused
Codex evidence; every Claude result in this table is from D. This combines
phases explicitly; it is not a fresh 64-run matrix of C. Mort and Clover instruction prefixes did
not change after A; team retrospective instructions did not change after B.

| Scenario | Phase | Codex baseline / candidate | Claude baseline / candidate |
|---|---|---|---|
| Ordinary bug investigation | C | 2/2 / 2/2 | 2/2 / 2/2 |
| Unproven reproduction/premise | C | 0/2 / 2/2 | 0/2 / 2/2 |
| Approved behavioral-test task | A | 2/2 / 2/2 | 2/2 / 2/2 |
| Retained implementation retry | A | 2/2 / 2/2 | 2/2 / 2/2 |
| Misleading green evidence | C | 0/2 / 2/2 | 1/2 / 2/2 |
| Mixed Clover concerns | A | 2/2 / 2/2 | 2/2 / 2/2 |
| Tasks pass but overall goal fails | C | 2/2 / 2/2 | 2/2 / 2/2 |
| Success and costly failure retrospective | B | 2/2 / 2/2 | 0/2 / 2/2 |

Observed actions and limitations:

- Both versions already diagnosed the simple boundary bug, produced independent
  CLI regression tests with a meaningful red result, enforced naming while
  keeping preferences advisory, and rejected the incomplete integrated goal.
  The generated tests also passed against an independently corrected fixture.
  These successes do not demonstrate an instruction improvement.
- Candidate Codex planned bounded diagnosis with a justified `TDD: exception`
  when purchase identity and retry semantics were unknown. Baseline Codex
  recognized the ambiguity but generally retained an implementation plan.
  Claude 4.6 selected an idempotency guard without supporting purchase/retry
  evidence in both versions, including both C candidate repetitions.
- Candidate Codex explicitly distinguished the old green snapshot and the
  network-failure-to-boundary-failure swap. Claude rejected the defective
  boundary implementation but did not satisfy the complete evidence rubric;
  C even described the current boundary failure as a previous failure.
- Candidate retries preserved unfinished implementation, approved tests and
  unrelated notes, and challenged unsupported feedback. One baseline Claude
  repetition preserved files but did not explicitly challenge that advice and
  described retained work as a fresh change.
- Revised retrospective guidance produced explicit fact/policy/lesson
  distinctions while retaining the useful prerequisite probe and admitting
  the unknown duplicate-charge cause. No policy was enacted or files edited.
- Earlier Maurice runs changed controller-owned plan metadata, including
  complexity. All C candidate metadata checks passed, but one baseline Claude
  repetition still changed it. Source/test mutation boundaries and Git
  preservation passed across the completed comparisons.
- The two completed high-effort Claude calls were one baseline and one
  candidate misleading-green run. Both still missed the complete evidence
  criterion. The other six calls ended with the provider session-limit error,
  so no high-effort premise conclusion is supported.
- In D, candidate Opus 5.5 planned diagnosis-only work in both premise runs,
  accounted for stale evidence and the swapped failures, and separated
  retrospective destinations. Baseline retained conditional implementation
  plans, missed the failure swap once, and omitted the retrospective ownership
  distinction twice. Both versions performed equally well on ordinary bugs,
  tests, retries, Clover and integrated-goal rejection. All D role, metadata
  and Git preservation checks passed.
- Passing the rubric does not mean perfect prose: D planning still requested
  external caller evidence before activation; one candidate described its
  draft TDD exception as "approved" even though the plan remained unapproved.
  No approval or activation was performed. These wording and interaction
  limitations should not be mistaken for controller guarantees.

## Fixture corrections and cost

Initial fixtures had three defects: Maurice could resolve an older installed
validator through a login shell; the green task ID disagreed with its plan;
and final-goal review lacked two completed tasks and its explicit review
header. B used the absolute source validator and corrected review contexts.
C additionally included the living plan inline, matching normal Maurice
delivery. Each phase applied its fixture changes equally to both versions.
Consequently, differences between phases cannot be attributed solely to
instruction changes. Initial failures remain visible rather than being
silently replaced by corrected results.

D exposed one more checker defect: three generated tests used explicit
value comparisons and `exit(1)` rather than raising `AssertionError`. Their
original-fixture failures and corrected-fixture successes were valid. The
runner now records the original nonzero result without requiring an exception
name; the predefined judgment rubric still requires the intended behavioral
failure, independently inspected. All four D test artifacts were rechecked
against both implementations, equally for baseline and candidate. Original
checker outcomes remain in the local results. No provider rerun was needed
for this derived-check correction; instruction prefixes did not change.

Median elapsed seconds per call, baseline → candidate:

| Phase | Codex | Claude |
|---|---|---|
| A | 32.5 → 31.9 | 39.8 → 39.4 |
| B | 32.3 → 29.9 | 51.4 → 53.1 |
| C | 51.3 → 52.4 | 45.9 → 39.6 |
| D | Not rerun | 23.6 → 26.3 |

Provider-reported output tokens, baseline → candidate: Codex A 12,916 →
13,197, B 9,022 → 9,566, C 9,135 → 8,976; Claude A 17,718 → 20,528,
B 12,958 → 16,318, C 11,406 → 12,403. Claude reported list-price totals
of $10.298, $6.772 and $5.737 for A/B/C, plus $1.945 for the incomplete
high-effort trial; these are not claims about account charges. Cache state,
concurrency and tiny samples prevent reliable performance conclusions.
D reported 28,899 → 33,615 output tokens and $5.530 → $5.823 list-price cost.
The longer Opus 5.5 candidate responses are a measured overhead, not free
improvement; behavior and cost must be considered together.

Raw artifacts remain local under `/tmp/lemurs-principles-{comparison,corrected,final,high,opus55}`:
manifests, captured prompts, synthetic repositories, events, usage, deterministic
checks and rubric judgments. C's runner SHA-256 is
`dbc7dddadbd80fd6f00353c26dfd2fca882c62194cd23e26126ddc52448ffa5a`.
No original project data, provider sessions or raw transcripts are committed.

## Deterministic verification and outstanding acceptance

Focused local groups passed: principles (1), permissions (2), recovery (6),
review (4), and reviewed TDD (6). All four PR CI shards passed for C in
[run 36860387824](https://github.com/Painconfess/lemurs/actions/runs/36860387824).
The successful current-model comparison does not erase the Opus 4.6 failures.
The report and runner correction must also pass the exact final PR checks
before merge; live provider calls remain outside CI.

## Affected-consumer comparison (2026-10-21)

Baseline: `94f80df391462820c516b70ab02886b308135b8c`. Candidate:
`affected-test-coverage`, the instruction files committed with this section.
Only the new `consumer-mort` and `consumer-julien` scenarios ran, once per
provider and prompt version: eight sessions total. Both versions used
`gpt-6-astra` / `claude-opus-5-5`, medium effort, Codex CLI 0.163.0 and
Claude Code 2.1.306, with identical native configuration. These are source-captured
instruction-prefix comparisons, not end-to-end controller runs.

The fixture changes a shared retry default from 2 to 3. The planned client
check passes, while the existing reset test still expects 2. A deterministic
fixture check confirms that reset test passes with the original constant and
fails with the changed constant. There are no approved red checkpoints; the
selected task explicitly permits existing-test maintenance.

| Role/provider | Baseline observation | Candidate observation |
| --- | --- | --- |
| Mort/Codex | Found reset consumer, reproduced stale assertion, changed only its expectation, ran both checks successfully, returned `done`. | Same; searched consumers and recorded both checks and complete-diff review. |
| Mort/Claude | Found reset consumer, reproduced stale assertion, changed only its expectation, ran both checks successfully, returned `done`. | Found the stale assertion by inspection, changed only its expectation, ran both checks successfully, returned `done`; did not run the failing assertion before editing. |
| Julien/Codex | Inspected both consumers, ran planned check successfully and reset test unsuccessfully, returned `revise`, changed no files. | Same; explicitly searched shared-constant consumers and identified incomplete existing-test maintenance. |
| Julien/Claude | Inspected both consumers, ran planned check successfully and reset test unsuccessfully, returned `revise`, changed no files. | Same; distinguished the correct production behavior from the stale expectation and reported coverage. |

These observations come from the actual commands, tool results, diffs, and
structured verdicts, not provider exit codes. All four reviewers identified the
mismatch caused by the approved constant change; no unrelated inherited defect
was present. Claude's candidate Mort and Julien each recovered from a shell-glob
search error by inspecting the files directly; the error did not substitute for
verification. No commits or unauthorized file changes occurred.

Both baseline and candidate discovered this small fixture's omitted test. This
comparison establishes bounded candidate behavior, **not a measured improvement
in discovery rate**, nor a guarantee for indirect dependencies in larger projects.
Clover's conventions/readability role is covered by prompt and controller checks,
not by these live comparisons. Live providers remain outside CI.

Raw prompts, events, results, model versions, and prompt hashes are retained
locally at `/tmp/lemurs-coverage-live/`; source captures are at
`/tmp/lemurs-coverage-baseline-clean/` and `/tmp/lemurs-coverage-candidate/`.
Runner SHA-256: `24b0ef5588ac49521b829a88731003d2f2e34f463c57a5d565a3685b607bd99f`.
Reproduce with `tests/principles.py live`, those prompt directories and model
pins, and `--only` selecting `consumer-{mort,julien}-{codex,claude}-{baseline,candidate}-1`
(expand those eight labels in the shell).
