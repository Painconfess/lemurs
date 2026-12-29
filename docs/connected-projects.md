# Coordinate work across projects

Use `lemurs config connections` to inspect the peers registered in the current project.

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

For execution dependencies, ask Maurice to declare prerequisites in the plan or an approved revision. Deployment prerequisites require reviewed readiness from the task that performs and verifies deployment; specifications and messages cannot release that gate. The [coordination format](../instructions/plan.md#project-coordination) defines `## Handoffs`, task `Produces`, and task `Requires` entries such as:

```markdown
- Requires:
  - backend/0123456789abcdef0123456789abcdef/accounts/account-api@1 reviewed
```

After normal user approval, connected checkouts and candidates declaring coordination receive an independent Julien prerequisite review before activation or revision application. Julien reviews the complete candidate, current messages, connection identities, and referenced source contracts. Valid unfinished producers may activate; missing contracts or producers, wrong recipients, and prose-only or implementation-only deployment substitutes cannot. Rejection, provider failure, or missing Julien configuration retains the draft and review feedback for the next Maurice meeting; revisions preserve the active plan. Mock tests verify this orchestration and prompt content, not model interpretation.

Use the exact checkout ID from `config connections`. `spec` requires an approved specification; `reviewed` requires a Julien-approved producing task in the current source execution. Lemurs publishes these readiness handoffs from approved snapshots and reviews; an ordinary message or proposal cannot satisfy a prerequisite. A specification handoff embeds its `Evidence` files, so they must exist when the specification is approved; if publication fails after a review-driven revision was applied (for example because evidence is missing), the revision stays applied and Mort warns that publication is pending instead of asking Maurice for another proposal. Handoffs carry the contract, prerequisites, pitfalls, environment and commands, verification limits, and frozen source-qualified evidence. Implementation handoffs include execution reports and the independent review. Julien checks whether the declared recipient can use the complete handoff, including setup pitfalls known only to the source project.

To reuse a reviewed handoff for another plan in the same recipient checkout, run the following command in the producer checkout, manually or from the producing plan’s Maurice session. A completed producer can authorize reuse. The command binds the exact review to the target plan’s current identity. Repeating it returns the same authorization ID. The target uses the original `Requires` entry. A producer restart, a superseding revision, or a material correction invalidates reuse.

```bash
lemurs messages authorize-reuse REVIEWED-MESSAGE-ID TARGET-PLAN
```

Mort waits for valid unfinished prerequisites by default, including `--latest`: it polls every five seconds without a timeout, provider calls, or retry consumption. The consumer keeps its execution locks; source execution and messages remain independent. The affected unfinished task stays pending with its work and reports retained, then resumes its execution or review boundary automatically. Completed tasks stay done during final-completion waits. Ctrl-C cancels promptly, releases locks, and exits **130**. Invalid contracts also exit **2**, with actionable diagnostics. Independent earlier tasks may run in existing file order. Checks repeat at task/review boundaries and final completion. A source restart invalidates its old implementation readiness; dependency cycles, stale identities, missing sources, malformed evidence, and superseded revisions produce diagnostics. Direct output and `lemurs follow` show each changed waiting reason and resumption. Changed readiness evidence during a Julien session invalidates that result and starts fresh review without consuming a retry. Users launch each project explicitly; Lemurs does not start another project's agents or infrastructure.

Blocked work at or before a producer also waits while the source holds both repository and exact plan execution locks with the same live owner, including Julien blocker review and Maurice replanning. Once that execution stops, a remaining blocker exits **2** so the user can resolve it with Maurice. Active recovery only permits waiting; resumption still requires the validated reviewed handoff. Consumers that already exited need a fresh invocation.

Material corrections, including prerequisite changes with an unchanged API, supersede the handoff. Preserve old definitions and introduce a higher handoff revision through Maurice/Julien replanning; new consequential decisions require user approval. Completed tasks stay immutable. Add an approved corrective task when completed work needs a newer prerequisite; its later requirement for the same source handoff at the same or stronger readiness level governs final completion while the historical task and evidence remain available. When an unfinished consumer task directly requires an older definition for the same recipient, autonomous Mort retains the work. Julien reviews the controller’s blocker, and Maurice can revise all affected unfinished tasks within the shared retry budget. Julien reviews that revision before adoption. Consumer execution waits for the replacement at the required readiness level and retained work receives fresh code review. Consequential choices go to the user. An upstream task’s owner handles its own superseded prerequisites. Recipients verify applicability locally, and Maurice/Mort may retain verified durable local implications through their existing knowledge candidates. Reviewed implementation does not imply deployment or a running backend: those need explicit deliverables and verification.
