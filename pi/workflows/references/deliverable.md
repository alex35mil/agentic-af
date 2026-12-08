# Deliverable

Every Task follows this lifecycle; a planned Task adds [parent synchronization](./deliverable/planned-task.md).

## Resume

**Finish only:** when the request is only to ship work already submitted (In Review with its PR recorded), call `ship_task` directly and skip these steps; it checks everything shipping needs.

1. Resume only an explicitly identified Task; never start replacement work during resume.
2. Call `resume_integration` with its `entityDir` before reading its files. On invalid configuration or unsafe Git membership, stop; for a missing preparation step, call `prepare_artifacts` and retry.
3. Read the `entity` record `resume_integration` returns, then `brief.md`, `notes.md`, `pending.md`, `plan.md`, any `result.md` or `report.md`, the newest review round, and `<repo>/.piton/policies.md` when present. Apply the policies throughout.
4. With a tracker item, read its Project membership and Priority fresh: add what board setup missed, and ask for Priority when it's unset. Run the `blockers` step `resume_integration` returns.
5. Switch to the stored branch `name`; its `start` and `target` never change. A Task whose record has `parts` works on its current part's branch, or none between parts: read [parts](./deliverable/parts.md).
6. Take the activity from where the work stands (no plan yet, implementing, or stopped after final review) and call `set_activity` with it.

## Working files

- `brief.md` holds only the approved Request. Change it only with the user's approval, or when the Task's [design changes](./plan-tasks.md#task-designs).
- `notes.md`: transient context, findings, and open questions for resume.
- `pending.md`: task-list entries for current-scope work found during execution. Final review needs no unchecked entry; out-of-scope work goes to the queue instead.
- `scratch/`: research, probes, and data. A probe Git repository goes under `$TMPDIR`: the sandbox blocks Git control files in the checkout.
- Never stage, commit, or push anything under `.piton/.local/`, or link to it from published text.

## Integrations

- A step whose role is off, or a tracker step for a local Task, refuses and names why. Report it in one line and continue with what doesn't need it ([when a role is off](./integrations/shared.md#when-a-role-is-off)).
- **Blockers:** when the `blockers` step finds open ones, name each and ask whether to continue anyway; the answer holds for this run only. When work turns out to need other work first, call `add_blocker` and report it in one line.
- After every `plan.md` change, call `publish_plan`; once published, each change takes a one-line [plan-update note](./planning.md#plan-update-notes), without asking.

## Kind strategy

Every Deliverable has exactly one kind. Follow only the matching strategy, with the shared [planning](./planning.md) protocol and its choice of the direct or planned path.

| Kind | Plan defines | Execution | Final review checks |
| --- | --- | --- | --- |
| `feature` | behavior and interfaces, ownership, affected files, [code layout](./planning.md#code-layout), docs, verification | implement the plan | delivered behavior, integration, code layout, regressions, verification |
| `refactor` | structural goal, unchanged behavior and interfaces, invariants, migration boundary, [code layout](./planning.md#code-layout), verification | only behavior-preserving structural work | stated invariants hold; code layout; no unintended behavior change |
| `research` | question, required evidence, method, boundaries, intended output | read the repo and external sources; probes only under `scratch/`; no product changes | evidence supports conclusions; uncertainty is explicit |
| `audit` | scope, criteria, evidence sources, boundaries, report expectations | inspect without remediating; use an implementation kind for approved fixes | findings are evidenced, complete against scope, actionable |
| `chore` | maintenance outcome, affected config, docs, tooling, or code, constraints, verification | only that maintenance scope | requested outcome and practical verification |
| `bugfix` | see below | apply only the planned fix and run its verification | the evidenced cause is fixed without regressions |

**Bugfix:** ask only for context inspection can't recover. Investigate the symptom and evidence before editing product code, and stop to ask when investigation exposes an unresolved product decision. Once the cause is evidenced, write `plan.md` with Root cause, Symptom, Evidence, Cause, Proposed fix, and Verify, and follow the [Task plan](./planning.md#task-plans) steps; edit product code only after its review. When the report makes the cause evident, take the direct path.

**Research and audit:** `report.md` is the result, not a transcript. Its Overview states the question or scope, the key conclusion, and material uncertainty; the rest keeps the evidence, findings, and next steps.

When the user asks to change kind, read [kind changes](./deliverable/extras.md#changing-kind).

## Implementation and verification

1. Call `set_activity` with `execution` whenever implementation begins or resumes after Self-Review.
2. Implement the complete change at its owning abstraction. Leave unrelated working-tree changes untouched.
3. Run focused checks while developing, and all plan and Project Policy verification before final review.
4. A planned Task keeps its parent's plan true ([parent synchronization](./deliverable/planned-task.md#parent-synchronization)).
5. Write or update the [completion artifact](#completion-artifact). Never claim verification that didn't run.
6. Resolve every unchecked `pending.md` entry, or move it to separately queued work.
7. Call `set_activity` with `selfReview`, then `review_task` with `phase: "final"`, and handle the cycle ([review](./review.md)).
8. **Stop with one message:** the completion artifact's Overview and unhandled cases; open concerns from the review; any edit to the parent's plan; that nothing is pushed, and whether commit steps were committed locally. Each one line. Then wait for "submit" or "ship it". After commit steps, or on "show me the diff", read [user review](./deliverable/user-review.md).
9. **A change the user asks for now:** set Execution, apply it, rerun the affected checks, and update the completion artifact. Set Self-Review; run a new final review (`newReview`) only when it changes behavior. To take in a moved target, read [conflict resolution](./deliverable/conflicts.md).
10. When they ask to submit, read [submission](./deliverable/submission.md); to ship, read [shipping](./deliverable/shipping.md).

**When the plan defines commit steps:** run steps 1 to 6 for each, then commit it locally once its checks pass, by [commits](./deliverable/submission.md#commits). Run an interim review (`phase: "interim"`) first only when the step is risky or the user asks. After the last step, continue with step 7; the final review covers the whole branch.

## Completion artifact

`result.md` for feature, bugfix, refactor, and chore; `report.md` for research and audit, in the [document shape](./planning.md#document-shape). Write it before final review, so the reviewer can check its claims. A result has `## Overview` (the delivered behavior, why it matters, material limitations), an optional `## Implementation walkthrough`, `## Unhandled cases` when there are any ([credible cases](./planning.md#credible-cases)), and `## Verification` (each check and its actual result, then **Not run:** with each skipped check and why, when any was).

- Describe actual outcomes, not plans or a transcript.
- Leave out workflow housekeeping: tracker or forge state, labels, review state, and branch, PR, or merge steps.
- Keep it current after every change or rerun. Research or audit work that continues into implementation keeps `report.md` and adds `result.md`.

When the output is a UI mockup, layout, or visual concept, read [design artifacts](./deliverable/extras.md#design-artifacts).
