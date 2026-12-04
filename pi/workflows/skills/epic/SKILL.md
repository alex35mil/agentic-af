---
name: epic
description: "Use to initialize, shape, review, resume, and complete an Epic under <repo>/.piton/.local/epics/. Never implements Task work."
allowed-tools:
    - "inspect_session_analysis"
    - "preflight_epic"
    - "init_github_epic"
    - "init_linear_epic"
    - "preflight_issue_conversion"
    - "convert_linear_issue_to_epic"
    - "prepare_linear_issue_retirement"
    - "review_epic"
    - "record_review_response"
    - "accept_plan_tasks"
    - "prepare_artifacts"
    - "restore_epic"
    - "restore_epic_plan_source"
    - "reconcile_plan_task_issues"
    - "record_plan_task_issue"
    - "order_linear_plan_task_issues"
    - "sync_plan_task_blockers"
    - "read_blockers"
    - "read_blocked_items"
    - "add_blocker"
    - "remove_blocker"
    - "render_provider_body"
    - "prepare_tracker_publication"
    - "prepare_tracker_publication_update"
    - "record_tracker_publication"
    - "recover_tracker_publication"
    - "verify_artifact_projection"
    - "inspect_integrations"
    - "inspect_adoption"
    - "initialize_integration"
    - "resume_integration"
    - "prepare_integration_projection"
    - "prepare_integration_pull_request"
    - "prepare_integration_shipping"
    - "prepare_integration_merge"
    - "begin_resource_creation"
    - "record_resource_creation"
    - "find_pull_request"
    - "cleanup_delivery_branch"
    - "prepare_merge_resolution_comment"
    - "begin_user_review"
    - "end_user_review"
    - "sync_umbrella_branch"
    - "push_umbrella_branch"
    - "prepare_lifecycle_mutation"
    - "prepare_priority_mutation"
    - "prepare_label_mutation"
    - "prepare_github_phase_mutation"
    - "prepare_linear_phase_mutation"
    - "resolve_resource_ids"
    - "record_resource_ids"
    - "invalidate_resource_ids"
    - "select_pull_request_resource"
    - "read(.piton/*)"
    - "write(.piton/*)"
    - "edit(.piton/*)"
---

# Epic

An Epic is an initiative and an ordered plan of Tasks. `epic.md` is its current state: the goal and the Task list, kept true as Tasks deliver. Epic work shapes and maintains that plan and keeps one tracker issue per planned Task; only its Tasks implement it.

## Read first

- [Core rules](../../references/core.md)
- [Artifacts](../../references/artifacts.md)
- [Planning](../../references/planning.md)

When reviewing, read [review](../../references/review.md). When writing human-facing text or prose artifacts, read [communication](../../references/communication.md).

**Commits:** use the available `commit` skill for any explicitly authorized Epic commit, such as a fix straight on its umbrella branch.

## Start or resume

An Epic needs the tracker: accepting its plan creates the Task issues. When the tracker is off, say so and offer a standalone Task instead ([when a role is off](../../references/integrations/shared.md#when-a-role-is-off)).

Follow the preparation and entity-selection gates in [artifacts](../../references/artifacts.md#initialization-inputs) for an Epic under `.piton/.local/epics/`. When this clone has no local directory for the Epic, [restore it](../../references/epic.md#restore-an-epic) first.

1. **Read:**
   - `brief.md`, `metadata.json`, `notes.md` when present, and `epic.md`;
   - the relevant review round, when present;
   - applicable `.piton/policies.md`;
   - `scratch/` only when that context is relevant.

   Create missing notes when continuing local work.
2. **Lifecycle:** read lifecycle and Priority fresh from the tracker. Epic artifacts live outside Git, so no branch switch is needed. An Epic with an umbrella branch runs `sync_umbrella_branch` ([umbrella branches](../../references/umbrella.md)).
3. **Published plan:** [compare](../../references/epic.md#compare-with-the-published-plan) the local `epic.md` with it.
4. **Integrations:** reuse the `resume_integration` result from the artifact gate, and run its `blockers` step before continuing ([blocked-by relations](../../references/integrations/shared.md#blocked-by-relations)). Read [integration roles](../../references/integrations/shared.md), then the provider reference: [GitHub tracker](../../references/integrations/tracker/github.md) or [Linear tracker](../../references/integrations/tracker/linear.md), and [GitHub forge](../../references/integrations/forge/github.md).
5. **Task issues:** once the Task list is accepted, run [Task issue processing](../../references/plan-tasks.md#task-issue-processing) before any publication. It finishes interrupted runs and is safe to repeat.
6. **Publication:** after `epic.md` changes, call `prepare_integration_projection` and publish as described in [provider bodies](../../references/integrations/shared.md#provider-bodies). GitHub keeps one managed plan comment; Linear keeps one document attached to the Project. Every update to the published plan posts a plan-update note.
7. **Summarize** the current state and continue. Never create another Epic.

## Initialize

1. **Adoption preflight:** when adopting Backlog or Todo work, first read the tracker reference ([GitHub](../../references/integrations/tracker/github.md#adopt-selected-queued-work) or [Linear](../../references/integrations/tracker/linear.md#queue-intake-and-explicit-adoption)) and the [discussion rules](../../references/integrations/shared.md#provider-bodies). Complete its Epic preflight. An adopted Epic is a GitHub Backlog or Todo issue, or a Linear Backlog or Todo Project. When the selected item is queued Task work (a Linear issue, or a GitHub issue with a Deliverable Kind), read [Epic conversion](../../references/deliverable/epic-conversion.md) first.
2. **Create the entity:** follow the intake in [artifacts](../../references/artifacts.md#initialization-inputs), then [initialize from the tracker object](../../references/integrations/shared.md#initialize-from-the-tracker-object).
   - New work: call `preflight_epic`, then create the GitHub issue or Linear Project as the tracker reference describes.
   - Call `init_github_epic` or `init_linear_epic` with the intake values, the Request as `request`, the slug, and the issue or Project as `object`.

   The tool names the directory from the object (a Linear Epic is dated by its Project's creation) and records the repository default as its base. It creates no branch.
3. **Set up the board:** call `initialize_integration` with `entityDir`, and follow the provider reference. Run its `blockers` step before planning. A board failure is reconciled on resume and never rolls back working-tree work.

## Working state

[Artifacts](../../references/artifacts.md#brief-and-local-working-state) defines the brief, notes, and scratch.

When the Epic is the active workflow, write workflow artifacts only inside its directory and treat repository files outside it as read-only. Provider writes happen only through the integration steps above.

## Shape the Epic

After research and inquiry, write `epic.md` in the shape below. Apply Project Policies to planning, decomposition, review, and completion.

Each Task is a `### ` section under `## Tasks`, in the [Task format](../../references/plan-tasks.md#task-format). Accepting the Task list creates its tracker issue, but never a Task directory, branch, or artifact.

### Branch relation

1. **Recommend.** Before the first Task starts, explain the tradeoff:
   - `none`: independently shippable Tasks start from and ship to the default branch;
   - `umbrella`: intermediate work integrates on the Epic's branch, which merges into the default branch at the end.

   Recommend one from the decomposition and get explicit approval.
2. **Record.** Put the approved relation in `epic.md`'s `**Branch relation:**` line, the rationale in a Task delivery strategy section, and the choice in Plan highlights. [Branch relation](../../references/plan-tasks.md#branch-relation) owns the format and how Tasks apply it.

A relation change needs another plan review and the user's acceptance. Never retarget existing Tasks.

Minimum shape:

```markdown
# <Epic title>

## Overview

<Briefly explain the initiative, why it matters, and its user-visible or operational scope.>

### Plan highlights

- <A few concise highlights of settled scope, behavior, and important boundaries.>

## Task delivery strategy

<Rationale for the branch relation from the decomposition and delivery prerequisites.>

## Tasks

**Branch relation:** `<none | umbrella>` <omit for none>

### <Task-sized unit>

**Kind:** `<feature | bugfix | refactor | research | audit | chore>`
**Labels:** `<group=value>`, … <only with label groups configured>
**Blocked by:** `<sibling title>`, … <only when another Task must finish first>
**Summary:** <one line on what the Task is for>

<The Task's design: what it delivers and where it stops. Any Markdown. Becomes its issue body.>
```

- **Goal first:** the Overview states the initiative's outcome and why it matters, so a fresh reader understands it without the conversation.
- **A map, not a contract:** detail lives in Task plans, Task results, and shipped documentation. No implementation recipes, test plans, status tracking, or empty sections.
- **Good Tasks:** each has a Kind, a summary, and a design that stands alone. The design becomes the Task issue's body, and then the section keeps only the summary. Put prerequisites first and name them in `**Blocked by:**` ([format](../../references/plan-tasks.md#dependency-graph)); a Task without it can run in parallel. Avoid overlap. Never add Tasks just to lengthen the list.

## Review and acceptance

1. **Review.** Follow [Epic plans](../../references/planning.md#epic-plans) with `review_epic`. The reviewer checks the goal against the brief and user decisions, the Task decomposition, the branch relation, and that existing Task markers survive.
2. **Wait.** Summarize the plan and its Task list in chat, and wait for the user's acceptance. Under `umbrella`, say that acceptance creates and pushes the Epic's branch. Phase stays Planning until then.
3. **On acceptance:**
   - call `accept_plan_tasks`; under `umbrella`, it creates the Epic's branch: follow [umbrella branches](../../references/umbrella.md#creation);
   - set Execution when Phase is configured ([Phase](../../references/phase.md)); lifecycle stays `inProgress`;
   - run [Task issue processing](../../references/plan-tasks.md#task-issue-processing); accepting the Task list approves its creates, cancellations, and board updates;
   - publish `epic.md` through the same integration steps as on resume.
4. **Report** the `startable` Tasks. Start one only when the user asks, by following the Task skill's Initialize with its `read`.

## Ongoing synchronization and completion

### Task markers and progress

Issue processing tags each Task heading once with its issue's marker, `[#12]` on GitHub or `[ENG-12]` on Linear. The marker is the permanent relation. Every later edit keeps existing markers exactly. [Parents and their Tasks](../../references/plan-tasks.md#progress-and-replanning) defines progress states and how to remove a Task.

Changing the Task list needs another review and acceptance ([accepted Task list](../../references/plan-tasks.md#accepted-task-list)). Other `epic.md` edits, from the Epic or from a Task, are made in place and republished with a plan-update note. Redesigning a Task that has an issue rewrites that issue's body instead ([Task designs](../../references/plan-tasks.md#task-designs)).

### Completing the Epic

When the user explicitly resumes the Epic and asks to complete it, follow [completing a parent](../../references/plan-tasks.md#completing-a-parent). An Epic with an umbrella branch ships it there.

Task work happens only on that Task's own branch, after its own start, with its own plan and review. Don't push, create a PR, merge, delete branches, or use a worktree without explicit approval of that exact operation or set.
