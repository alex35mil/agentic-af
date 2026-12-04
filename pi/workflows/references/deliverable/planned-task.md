# Planned Tasks

Read this when the Task is planned: an Epic's Task or a parent Task's subtask. It starts from the queued issue its parent's [Task issue processing](../plan-tasks.md#task-issue-processing) created, never a new one. `start_task` checks the plan Task and its start ([branch relation](../plan-tasks.md#branch-relation)), takes the plan's Kind, syncs an umbrella branch, and records the issue body as the design the Task follows.

## Resume

1. **Read the parent:** its `brief.md`, `metadata.json`, `notes.md` when present, and its plan (`epic.md` or `plan.md`). The Task's stored start and target never change.
2. **Design:** read the Task's issue fresh and follow [a started Task follows its issue](../plan-tasks.md#task-designs).

## Parent synchronization

The parent's plan is the current state of the parent's work, so its Task keeps it true. Stay on the Task's stored branch; parent files live outside Git.

| Situation | Action |
| --- | --- |
| The parent's plan is still accurate | Keep implementation detail in Task artifacts. Progress comes from the Task's lifecycle. |
| A Task decision makes part of the parent's plan wrong, and the user decided it or it follows from their decision | Rewrite that text in place, then republish the parent's plan with a [plan-update note](../planning.md#plan-update-notes) that names this Task as its `origin`. Don't ask. |
| A Task decision changes a Task's design (this Task's or a sibling's), and the user decided it or it follows from their decision | Rewrite that Task's issue body as [Task designs](../plan-tasks.md#task-designs) describes, never the parent's section. Don't ask. |
| A mismatch the user hasn't decided on | Explain it and ask before touching the parent's plan. |
| The change adds, removes, cancels, retitles, or reorders a Task, or changes its blockers | Ask. It needs the parent's [Task list acceptance](../plan-tasks.md#accepted-task-list). |

- Name each parent plan edit and each Task issue body rewrite in the Task's result message, in one line, so the user can object.
- A change to the Task's own published `plan.md` posts its note on the Task's issue, with no origin.
- Keep every Task marker (`[#N]` or `[ENG-N]`) through parent plan edits.
- The Task's Done completes its plan Task without another commit.
