# Parent Tasks

A Task can be a [parent](../plan-tasks.md), as an Epic is: its `plan.md` lists subtasks under `## Subtasks`. Accepting the list makes it a parent Task with no Task branch or PR of its own; its subtasks deliver the work. Everything a parent does with its Tasks (format, branch relation, acceptance, issue processing, designs, progress, completion) is in [parents and their Tasks](../plan-tasks.md); this file covers only what's specific to a Task.

- **Depth:** an Epic's Task or a standalone Task can become a parent. Subtasks are leaves: a subtask's plan never lists subtasks, and routing refuses a sub-issue of one (`depth`).
- **Base:** the parent Task's base is the branch the Task itself started from. Under `none`, a container, its subtasks start from and target it. Under `umbrella`, they use its umbrella branch ([branch relation](../plan-tasks.md#branch-relation)).

## Becoming a parent

1. **Plan:** write the subtask sections under `## Subtasks` in `plan.md`, with a `**Branch relation:**` line when it isn't `none`. The plan review checks them as an Epic review checks its Tasks.
2. **Wait:** a plan that lists subtasks always waits for the user's acceptance, whatever its gate label. Summarize the subtask list, its blockers, the relation, and open concerns, and keep Planning. Under `umbrella`, say that acceptance creates and pushes its branch.
3. **Accept:** on acceptance, call `accept_plan_tasks` with the Task directory. It returns `becameParent`: the unused Task branch is deleted, the base is recorded, and under `umbrella` the umbrella branch is created ([umbrella branches](../umbrella.md#creation)). It refuses a Task with commits of its own, a submitted Task, a local Task, and a subtask; report the refusal and stop.
4. **Issues:** call `set_activity` with `execution`, then `process_plan_tasks` with the Task directory until it completes ([Task issue processing](../plan-tasks.md#task-issue-processing)).
5. **Publish** `plan.md` with `publish_plan`, after issue processing.
6. **Report** the `startable` subtasks, one line each. Start one only when the user asks: follow the Task skill's Initialize with its `read`. Its work happens only on its own Task branch, after its own start, with its own plan and review.

## Resume

A parent Task has no Task branch: never switch to one. Without an umbrella branch, the PR and final review tools refuse it. An umbrella parent Task commits only as [umbrella branches](../umbrella.md#the-parents-own-commits) allows, and submits or ships only its umbrella branch ([shipping](../umbrella.md#shipping)).

1. Read the `entity` record `resume_integration` returns, `brief.md`, `notes.md`, and `plan.md`, and its lifecycle and Priority fresh.
2. Run `resume_integration`'s blocker step, then `process_plan_tasks` before any publication. With an umbrella branch, run `sync_umbrella_branch`.
3. Summarize each subtask's state ([progress](../plan-tasks.md#progress-and-replanning)). When the user asks to complete it, follow [completing a parent](../plan-tasks.md#completing-a-parent).
