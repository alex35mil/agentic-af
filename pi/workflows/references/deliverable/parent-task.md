# Parent Tasks

A Task can be a [parent](../plan-tasks.md), as an Epic is: its `plan.md` lists subtasks under `## Subtasks`. Accepting the list makes it a parent Task, a container with no branch or PR of its own. Its subtasks deliver the work. Everything a parent does with its Tasks (format, acceptance, issue processing, designs, progress, completion) is in [parents and their Tasks](../plan-tasks.md); this file covers only what's specific to a Task.

- **Depth:** an Epic's Task or a standalone Task can become a parent. Subtasks are leaves: a subtask's plan never lists subtasks, and routing refuses a sub-issue of one (`depth`).
- **Base:** subtasks start from and target the parent Task's base, the branch the Task itself started from.

## Becoming a parent

1. **Plan:** write the subtask sections under `## Subtasks` in `plan.md`. The plan review checks them as an Epic review checks its Tasks.
2. **Wait:** a plan that lists subtasks always waits for the user's acceptance, whatever its gate label. Summarize the subtask list, its blockers, and open concerns, and keep Planning.
3. **Accept:** on acceptance, call `accept_plan_tasks` with the Task directory. It returns `becameParent`: the unused Task branch is deleted, and the base is recorded. It refuses a Task with commits of its own, a submitted Task, a local Task, and a subtask; report the refusal and stop.
4. **Issues:** set Execution when Phase is configured, then run [Task issue processing](../plan-tasks.md#task-issue-processing) with the Task directory.
5. **Publish** `plan.md` as usual, after issue processing.
6. **Stop** without starting a subtask. Each subtask starts as its own Task.

## Resume

A parent Task has no branch: never switch, commit, submit, or ship it. Branch, PR, and final review tools refuse it.

1. Read `brief.md`, `metadata.json`, `notes.md`, and `plan.md`, and its lifecycle and Priority fresh.
2. Run `resume_integration`'s blocker step, then Task issue processing before any publication.
3. Summarize each subtask's state ([progress](../plan-tasks.md#progress-and-replanning)). When the user asks to complete it, follow [completing a parent](../plan-tasks.md#completing-a-parent).
