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

**From a tracker issue:** read the issue (GitHub `issue_read` `get`, Linear `get_issue`) and call `start_task` with it as `reads.issue`. It decides the route and the parent; never infer them yourself. Handle each result:

| Result | Do |
| --- | --- |
| `readRequired` | Run every read in one script, put each response under its `as` key (`comments` and `parentPlan` collect pages), and call again. On Linear, also pass what `also` names |
| `intakeRequired` | Read `facts`: discussion comments are proposals; resolve material requirements with the maintainer first. Clean the title and Request ([intake](../../references/artifacts.md#intake-values)), derive the label groups from Project Policies, settle `ask` when present, and call again with `intake` |
| `started` | Run `next` in order in one script, then follow `then`. Report `skipped` in one line |
| `stop` | Tell the user the reason and wait |
| `handoff` | Follow the route below |

| Handoff | Start |
| --- | --- |
| `resume` | [Resume](#resume) |
| `restoreEpic` | [Restore the Epic](../../references/epic.md#restore-an-epic), then start again |
| `restoreParentTask` | Restore the parent's issue with `restore_task`, then start again |
| `restoreTask` | Call `restore_task` with the reads and the [recovery](../../references/integrations/recovery.md#pending-plan-publication) plan reads, running the fetch it asks for, then [resume](#resume). When In Review, record its PR with `find_pull_request` first |
| `trackerOff` | [Local Task](#local-task) |

**From a Task path or new work:** call `route_task` with the path or `new` and follow its route: `resume`, or [Standalone Task](#standalone-task) for new work.

### Standalone Task

New work, with no issue yet. Follow the intake in [artifacts](../../references/artifacts.md#initialization-inputs), then [initialize from the tracker object](../../references/integrations/shared.md#initialize-from-the-tracker-object):

1. **Create:** call `preflight_task`, then create the issue as the tracker reference describes.
2. **Initialize:** read the created issue and call `init_task` with the intake values and its reads.
3. **Before planning,** finish board setup.

#### Local Task

With the tracker off, or to keep a Task off it, call `init_local_task` instead. Every tracker step is skipped ([when a role is off](../../references/integrations/shared.md#when-a-role-is-off)); submission and shipping still use the forge.

### Planned Task

It starts from the queued issue its parent's [Task issue processing](../../references/plan-tasks.md#task-issue-processing) created or linked, never a new one. `start_task` checks the plan Task and its start ([branch relation](../../references/plan-tasks.md#branch-relation)), takes the plan's Kind, syncs an umbrella branch, and records the issue body as the design the Task follows.

## Parent synchronization

Only a planned Task has this step. Its [parent](../../references/plan-tasks.md)'s plan is the current state of the parent's work, so its Task keeps it true. Stay on the Task's stored branch; parent files live outside Git.

| Situation | Action |
| --- | --- |
| The parent's plan is still accurate | Keep implementation detail in Task artifacts. Progress comes from the Task's lifecycle. |
| A Task decision makes part of the parent's plan wrong, and the user decided it or it follows from their decision | Rewrite that text in place, then republish the parent's plan with a [plan-update note](../../references/integrations/shared.md#plan-update-notes) that names this Task as its `origin`. Don't ask. |
| A Task decision changes a Task's design (this Task's or a sibling's), and the user decided it or it follows from their decision | Rewrite that Task's issue body as [Task designs](../../references/plan-tasks.md#task-designs) describes, never the parent's section. Don't ask. |
| A mismatch the user hasn't decided on | Explain it and ask before touching the parent's plan. |
| The change adds, removes, cancels, retitles, or reorders a Task, or changes its blockers | Ask. It needs the parent's [Task list acceptance](../../references/plan-tasks.md#accepted-task-list). |

- Name each parent plan edit and each Task issue body rewrite in the Task's result message, in one line, so the user can object.
- A change to the Task's own published `plan.md` posts its note on the Task's issue, with no origin.
- Keep every Task marker (`[#N]` or `[ENG-N]`) through parent plan edits.
- Follow the shared delivery and cleanup. The Task's `done` lifecycle completes its plan Task without another commit.

A Task never changes its parent: a standalone Task never joins one, and a planned Task never leaves it. When the user asks to turn an unimplemented standalone Task into an Epic, read [Epic conversion](../../references/deliverable/epic-conversion.md).
