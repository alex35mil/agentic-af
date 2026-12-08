---
name: task
description: "Use for Deliverable work: a standalone Task under <repo>/.piton/.local/tasks/, or one Epic's Task under <repo>/.piton/.local/epics/<epic>/tasks/. Initializes or resumes it, then follows the shared Deliverable lifecycle."
allowed-tools:
    - "inspect_session_analysis"
    - "start_task"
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
    - "process_plan_tasks"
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
    - "publish_plan"
    - "set_activity"
    - "submit_task"
    - "ship_task"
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
    - "prepare_lifecycle_mutation"
    - "prepare_priority_mutation"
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
    - "set_task_kind"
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

A Task is a Deliverable whose parent is an Epic, a parent Task, or nothing; the tracker decides which. When the Task is planned (an Epic's Task or a subtask), read [planned Tasks](../../references/deliverable/planned-task.md). When a plan lists `## Subtasks`, or a parent Task resumes, read [parent Tasks](../../references/deliverable/parent-task.md).

## Read first

- [Core rules](../../references/core.md)
- [Deliverable lifecycle](../../references/deliverable.md)

## Resume

Follow the Deliverable resume steps. With a tracker item, first call `check_task_parent` with the issue's fresh reads; on `changed`, stop and tell the user what moved, and never move the Task.

## Initialize

**From a tracker issue:** read the issue (GitHub `issue_read` `get`, Linear `get_issue`) and call `start_task` with it as `reads.issue`. It decides the route and the parent; never infer them yourself.

- `readRequired`: run the reads and call again ([step tools](../../references/core.md#tool-calls)).
- `intakeRequired`: read [intake](../../references/intake.md) and `facts`, settle the values and `ask` when present, and call again with `intake`.
- `started`: run `next` in one script and follow `then`; report `skipped` in one line.
- `stop`: tell the user the reason and wait.
- `handoff`: follow its route below.

| Handoff | Start |
| --- | --- |
| `resume` | [Resume](#resume) |
| `restoreEpic` | [Restore the Epic](../../references/epic.md#restore-an-epic), then start again |
| `restoreParentTask` | Restore the parent's issue with `restore_task`, then start again |
| `restoreTask` | Call `restore_task` with the reads and the [recovery](../../references/integrations/recovery.md#pending-plan-publication) plan reads, running the fetch it asks for, then [resume](#resume). When In Review, record its PR with `find_pull_request` first |
| `trackerOff` | [Local Task](#local-task) |

**From a Task path or new work:** call `route_task` with the path or `new` and follow its route: `resume`, or [Standalone Task](#standalone-task) for new work.

### Standalone Task

New work, with no issue yet. Settle the [intake](../../references/intake.md), then:

1. **Create:** call `preflight_task`, then create the issue as the [GitHub](../../references/integrations/tracker/github.md#new-work) or [Linear](../../references/integrations/tracker/linear.md#new-work) tracker reference describes.
2. **Start:** read the created issue and call `start_task` with it as `reads.issue` and the create call as `reads.created`, and follow its replies as [Initialize](#initialize) describes.

#### Local Task

With the tracker off, or to keep a Task off it, call `init_local_task` instead. Tracker steps refuse and are skipped; submission and shipping still use the forge.

A Task never changes its parent: a standalone Task never joins one, and a planned Task never leaves it. When the user asks to turn an unimplemented standalone Task into an Epic, read [Epic conversion](../../references/deliverable/epic-conversion.md).
