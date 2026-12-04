# Planning

The shared planning protocol for Epic and Task. When reviewing, read [review](./review.md); when writing prose for people, read [communication](./communication.md).

## Research and inquiry

- **Inspect first:** repository files, the parent's plan for a planned Task, Project Policies, and external sources when they materially inform the work.
- **Keep things in their place:** the Request stays unchanged in `brief.md`; findings and open questions go in `notes.md`; settled decisions go in the plan. Never leave required context only in chat.
- **Ask only what matters:** questions whose answers change behavior, scope, constraints, architecture, verification, or decomposition, in one batch. Record each answer before relying on it.

## Choose the path

Say which path in one line before continuing; "plan it" and "just do it" override the choice.

- **Direct:** the request already determines the change and leaves no design decision (documentation edits, version bumps, configuration changes, fixes whose cause is evident). It skips `plan.md`, plan review, and publication, and goes straight to [implementation](./deliverable.md#implementation-and-verification); its final review takes the brief as the requirement.
- **Planned:** everything else, every Epic, and work that [waits for plan approval](#plan-approval) unless the user says "just do it".

## Writing the plan

The plan is `epic.md` for an Epic and `plan.md` for a Task, written directly, with no separate draft.

- Write the smallest self-contained plan that carries every settled decision, for the smallest change that meets the Request. A new tool, module, mode, or setup decision the Request doesn't need is a scope question: ask first.
- When the Task should ship in several PRs from one issue, one after another, add a `**Delivery:** in parts` line and read [parts](./deliverable/parts.md).

### Document shape

`epic.md`, `plan.md`, `result.md`, and `report.md` are plain Markdown: a root H1 title, a nonempty `## Overview` first, then one or more nonempty level-two sections with the full supporting contract or evidence. A plan's Overview gives the brief and why the work matters, then a few settled scope and behavior bullets under `### Plan highlights`. Keep Overview and details in sync; publication keeps the Overview visible and folds the rest.

## Code layout

While the `code-structure` rule is active (it's in your rules), a Task plan that adds a concept, reshapes one, or extends one to a new case has a `## Code layout` section:

- **Pattern:** the pattern the area follows and where it's recorded, or the one the plan proposes (offer to record it as an area rule, in `AGENTS.md`, or in Project Policies).
- **Owner:** the module that owns the concept, its public surface, and what stays private; when extending a concept, its variants and the shared model.
- **Renames:** existing names that change.
- **New files:** each with its path, owning module, and purpose.

A direct-path change and a parent's plan have none. During implementation, a file or module outside the accepted layout is a [scope change](#changing-a-plan).

## Credible cases

Apply this bar when planning, implementing, and handling review findings. Reviewers get the same bar.

- Handle an edge case, race, or failure mode only when one line can state its real trigger in supported use, the harm, its likelihood, and why handling costs less than that harm.
- Base each part on the code path or documented behavior. Async code isn't proof of a race; overlapping operations aren't proof of harmful ordering.
- Security, data loss, and corrupted persisted data need only a reachable trigger. When that trigger is uncertain, ask the user.
- Handling that shapes the core design, such as new state, a queue, or a protocol change, goes in the plan highlights.
- When unsure, leave the case out and list it under `## Unhandled cases` in `plan.md`, or in `result.md` when found during implementation: one line with the case and why. List only cases you or a reviewer seriously considered.

## Task plans

1. Call `set_activity` with `planning` (start already set it for a new Task), then `review_task` with `phase: "plan"`, and handle the cycle.
2. Call `publish_plan`. A plan listing `## Subtasks` waits for acceptance first ([parent Tasks](./deliverable/parent-task.md)).
3. Send one message: about five highlights, any [unhandled cases](#credible-cases), open concerns from the review, and any questions.
4. When the plan [waits for approval](#plan-approval), keep Planning and ask for it. Otherwise call `set_activity` with `execution` and, with no question pending, continue into implementation in the same turn.

### Plan approval

A Task plan waits for approval when its tracker item carries the `plan` value of the configured `gate` label group. The user sets that label; never add or remove it.

- **Check** when the project has that gate: pass the item's fresh labels to `inspect_gate` as `current`, with `gate: "plan"`, before choosing the path and again after publication, and on resume while implementation hasn't started.
- "wait for my approval" makes any plan wait; "just do it" lets a marked plan continue. Both apply to this run only.
- While waiting, implement only after the user approves or a chat decision changes the plan.

## Changing a plan

- **A chat decision is final:** edit the plan, republish it with a plan-update note, and continue, with no new review.
- **When behavior or scope must differ from the plan,** ask; the answer is a chat decision. Implementation detail never changes the plan.
- Done work refuses changes. Submitted work returns to In Progress for corrections.
- **A parent's Task list** changes only through its plan review with `newReview`, the user's acceptance, and `accept_plan_tasks`.

### Plan-update notes

Every update to a published plan posts a one-line note on the entity's tracker item, so watchers hear about it; the first publication has none. Post it without asking.

- Write what changed and why, and say when the change is only editorial. Pass it to `publish_plan` as `summary`; code renders the note with a link and a folded diff.
- A planned Task that changes its parent's plan passes the note to `prepare_tracker_publication_update` instead, with its own directory as `announcement.origin`.
- Until the note is recorded, every publication of that entity returns it again. When an outcome is uncertain, read [recovery](./integrations/recovery.md#pending-plan-update-note).
