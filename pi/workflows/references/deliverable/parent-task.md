# Parent Tasks

A Task can split into subtasks, as an Epic splits into Tasks. Its `plan.md` lists them under `## Subtasks` in the [plan Task format](../plan-tasks.md#epic-task-format), dependency graph included. Accepting the list makes it a parent Task: a container with no branch or PR of its own. Its subtasks deliver the work.

- **Depth:** an Epic's Task or a standalone Task can become a parent. Subtasks are leaves: a subtask's plan never lists subtasks, and routing refuses a sub-issue of one (`depth`).
- **Tracker shape:** subtasks are sub-issues of the parent's issue, on GitHub and on Linear (`parentId`). Linear puts a sub-issue in its parent's Project, so an Epic's Tasks are only its Project's issues without a parent.
- **Base:** subtasks start from and target the parent Task's base, the branch the Task itself started from.

## Becoming a parent

1. **Plan:** write the subtask sections under `## Subtasks` in `plan.md`. The plan review checks them as an Epic review checks its Tasks.
2. **Wait:** a plan that lists subtasks always waits for the user's acceptance, whatever its gate label. Summarize the subtask list, its blockers, and open concerns, and keep Planning.
3. **Accept:** on acceptance, call `accept_plan_tasks` with the Task directory. It returns `becameParent`: the unused Task branch is deleted, and the base is recorded. It refuses a Task with commits of its own, a submitted Task, a local Task, and a subtask; report the refusal and stop.
4. **Issues:** set Execution when Phase is configured, then run [Task issue processing](../plan-tasks.md#task-issue-processing) with the Task directory. Read its children as the parent's sub-issues: GitHub `get_sub_issues`, or Linear `list_issues` with `parentId`. Accepting the list approves the creates, cancellations, and relation changes.
5. **Publish** `plan.md` as usual, after issue processing.
6. **Stop** without starting a subtask. Each subtask starts as its own Task.

## Resume

A parent Task has no branch: never switch, commit, submit, or ship it. Branch, PR, and final review tools refuse it.

1. Read `brief.md`, `metadata.json`, `notes.md`, and `plan.md`, and its lifecycle and Priority fresh.
2. Run `resume_integration`'s blocker step, then Task issue processing before any publication.
3. Summarize each subtask's state from its issue's lifecycle ([progress](../plan-tasks.md#progress-and-replanning)).

**Changing the list:** add, cancel, retitle, reorder, or change blockers only through `review_task` with `newReview`, the user's acceptance, and `accept_plan_tasks`. A subtask's design changes in its issue ([Task designs](../plan-tasks.md#task-designs)).

## Completing a parent Task

When the user resumes the parent Task and asks to complete it:

1. When any subtask is untagged, queued, or started but neither Done nor Canceled, report them and stop.
2. Set native Status from In Progress to Done with `prepare_tracker_mutation`, and clear native Phase when configured ([Phase](../phase.md)).
3. Run the `afterDone` step it returns and list what the parent Task unblocked. Completion creates no commit, push, or PR.
