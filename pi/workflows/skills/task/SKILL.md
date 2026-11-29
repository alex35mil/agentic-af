---
name: task
description: "Use for Deliverable work: a standalone Task under <repo>/.piton/.local/tasks/, or one Epic's Task under <repo>/.piton/.local/epics/<epic>/tasks/. Initializes or resumes it, then follows the shared Deliverable lifecycle."
allowed-tools:
    - "inspect_session_analysis"
    - "route_task"
    - "preflight_task"
    - "init_local_task"
    - "init_task"
    - "preflight_task_conversion"
    - "convert_github_task_to_epic"
    - "convert_linear_task_to_epic"
    - "prepare_linear_issue_retirement"
    - "check_task_parent"
    - "restore_task"
    - "restore_epic"
    - "restore_epic_plan_source"
    - "review_task"
    - "review_epic"
    - "record_review_response"
    - "accept_plan_tasks"
    - "reconcile_plan_task_issues"
    - "record_plan_task_issue"
    - "order_linear_plan_task_issues"
    - "sync_plan_task_blockers"
    - "read_blockers"
    - "read_blocked_items"
    - "add_blocker"
    - "remove_blocker"
    - "inspect_task_design"
    - "record_task_design"
    - "prepare_artifacts"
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
    - "prepare_tracker_mutation"
    - "prepare_label_mutation"
    - "inspect_gate"
    - "prepare_github_phase_mutation"
    - "prepare_linear_phase_mutation"
    - "begin_resource_creation"
    - "record_resource_creation"
    - "resolve_resource_ids"
    - "record_resource_ids"
    - "invalidate_resource_ids"
    - "select_pull_request_resource"
    - "find_pull_request"
    - "mark_task_in_parts"
    - "record_task_part"
    - "drop_task_part"
    - "discard_task_part"
    - "start_next_task_part"
    - "cleanup_delivery_branch"
    - "prepare_merge_resolution_comment"
    - "begin_user_review"
    - "end_user_review"
    - "sync_umbrella_branch"
    - "push_umbrella_branch"
    - "read(.piton/*)"
    - "write(.piton/*)"
    - "edit(.piton/*)"
---

# Task

A Task is a Deliverable whose parent is an Epic, a parent Task, or nothing. A planned Task is an Epic's Task or a subtask. When a plan lists `## Subtasks`, or a parent Task resumes, read [parent Tasks](../../references/deliverable/parent-task.md).

## Read first

- [Core rules](../../references/core.md)
- [Deliverable lifecycle](../../references/deliverable.md)
- [Artifacts](../../references/artifacts.md)

## Resume

Follow the Deliverable resume steps. The tracker decides the parent; the Task recorded it at start.

- **Parent check:** with a tracker item, call `check_task_parent` with the issue's fresh reads. On `changed`, stop and tell the user what moved; never move the Task.

For a planned Task, also:

1. **Read the parent:** its `brief.md`, `metadata.json`, `notes.md` when present, and its plan (`epic.md` or `plan.md`). The Task's stored start and target never change.
2. **Design:** read the Task's issue fresh and follow [a started Task follows its issue](../../references/plan-tasks.md#task-designs).

Then continue through the Deliverable lifecycle.

## Initialize

Call `route_task` with the Task path, the issue's reads and native Status, or `new`, and run the reads it asks for. Keep the reads for `init_task`. Follow its route; never infer the parent yourself:

| Route               | Start                                                                                                                                                                                                                                                     |
| ------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `resume`            | [Resume](#resume)                                                                                                                                                                                                                                         |
| `planTask`          | [Planned Task](#planned-task), with its parent and Kind                                                                                                                                                                                                   |
| `restoreEpic`       | [Restore the Epic](../../references/epic.md#restore-an-epic), then route again                                                                                                                                                                            |
| `restoreParentTask` | Restore the parent's issue with `restore_task`, then route again                                                                                                                                                                                          |
| `restoreTask`       | Call `restore_task` with the reads and the [recovery](../../references/integrations/recovery.md#pending-plan-publication) plan reads, running the fetch it asks for, then [resume](#resume). When In Review, record its PR with `find_pull_request` first |
| `standalone`, `new` | [Standalone Task](#standalone-task)                                                                                                                                                                                                                       |
| `blocked`           | Stop and tell the user the reason; ask on `unclassified`. On `epic`, the issue is an Epic now: offer `/epic`                                                                                                                                              |

### Standalone Task

Follow the intake in [artifacts](../../references/artifacts.md#initialization-inputs), then [initialize from the tracker object](../../references/integrations/shared.md#initialize-from-the-tracker-object):

1. **New work:** call `preflight_task`, then create the issue as the tracker reference describes.
2. **Adoption:** read the tracker reference ([GitHub](../../references/integrations/tracker/github.md#adopt-selected-queued-work) or [Linear](../../references/integrations/tracker/linear.md#queue-intake-and-explicit-adoption)) and the [discussion rules](../../references/integrations/shared.md#provider-bodies), and complete its preflight.
3. **Initialize:** call `init_task` with the intake values and the issue's reads. For new work, read the created issue first.
4. **Before planning,** finish board setup.

#### Local Task

With the tracker off, or to keep a Task off it, call `init_local_task` instead. Every tracker step is skipped ([when a role is off](../../references/integrations/shared.md#when-a-role-is-off)); submission and shipping still use the forge.

### Planned Task

It starts from the queued issue its parent's [Task issue processing](../../references/plan-tasks.md#task-issue-processing) created or linked, never a new one. `route_task` has checked the plan Task and its start ([branch relation](../../references/plan-tasks.md#branch-relation)).

1. **Adopt the issue:** read the tracker reference ([GitHub](../../references/integrations/tracker/github.md#adopt-selected-queued-work) or [Linear](../../references/integrations/tracker/linear.md#queue-intake-and-explicit-adoption)) and the [discussion rules](../../references/integrations/shared.md#provider-bodies). Complete its Task adoption preflight, including the parent check, then follow the adopted intake in [artifacts](../../references/artifacts.md#initialization-inputs). The Kind is the route's plan Kind; a conflicting `kind` label stops for a user choice.
2. **Initialize:** call `init_task` with the route's Kind, the title, Request, and slug, and the issue's reads. It copies the start into the Task's immutable `start` and `target` and never rewrites the plan.
3. **Design:** call `record_task_design` with the adopted issue read: the issue body is the design the Task follows.

Finish board setup before planning.

## Parent synchronization

Only a planned Task has this step. Its [parent](../../references/plan-tasks.md)'s plan is the current state of the parent's work, so its Task keeps it true. Stay on the Task's stored branch; parent files live outside Git.

| Situation                                                                                                                       | Action                                                                                                                                                                                             |
| ------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| The parent's plan is still accurate                                                                                             | Keep implementation detail in Task artifacts. Progress comes from the Task's lifecycle.                                                                                                            |
| A Task decision makes part of the parent's plan wrong, and the user decided it or it follows from their decision                | Rewrite that text in place, then republish the parent's plan with a [plan-update note](../../references/integrations/shared.md#plan-update-notes) that names this Task as its `origin`. Don't ask. |
| A Task decision changes a Task's design (this Task's or a sibling's), and the user decided it or it follows from their decision | Rewrite that Task's issue body as [Task designs](../../references/plan-tasks.md#task-designs) describes, never the parent's section. Don't ask.                                                    |
| A mismatch the user hasn't decided on                                                                                           | Explain it and ask before touching the parent's plan.                                                                                                                                              |
| The change adds, removes, cancels, retitles, or reorders a Task, or changes its blockers                                        | Ask. It needs the parent's [Task list acceptance](../../references/plan-tasks.md#accepted-task-list).                                                                                              |

- Name each parent plan edit and each Task issue body rewrite in the Task's result message, in one line, so the user can object.
- A change to the Task's own published `plan.md` posts its note on the Task's issue, with no origin.
- Keep every Task marker (`[#N]` or `[ENG-N]`) through parent plan edits.
- Follow the shared delivery and cleanup. The Task's `done` lifecycle completes its plan Task without another commit.

A Task never changes its parent: a standalone Task never joins one, and a planned Task never leaves it. When the user asks to turn an unimplemented standalone Task into an Epic, read [Epic conversion](../../references/deliverable/epic-conversion.md).
