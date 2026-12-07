# Turn a Task into an Epic

A standalone Task that hasn't been implemented can become an Epic when the user asks for it. On GitHub it keeps its issue; on Linear, where an Epic is a Project, a Project replaces the issue. An Epic's Task never converts: an Epic can't sit inside an Epic.

## A queued GitHub issue

Call `start_epic` with the issue's read, as for any Epic. It runs the conversion checks first and stops either with a refusal or once they pass. Confirm once with the user: the issue keeps its number, its Kind label becomes the Epic's, and gates that don't apply to an Epic drop. On yes, call `start_epic` again with `convert: true` and continue as for any adopted Epic.

## A started Task, or a Linear issue

1. **Check** before anything is created on the tracker:
   - A started Task: call `preflight_task_conversion` with its directory.
   - A queued Linear issue (Backlog or Todo, no local Task): call `preflight_issue_conversion` with the reads and Status that `route_task` takes.

   A refusal names the reason; report it and stop. Implemented or submitted work stays a Task.
2. **Confirm once.** Name what moves into `scratch/`, what's removed, the branch, the gate labels the Epic drops (such as `Gate: Plan`), and, on Linear, that the issue will be canceled. On yes, run every step below without asking again ([approvals](../core.md#approvals)).
3. **Convert:**

   | Tracker | Started Task | Queued issue |
   | --- | --- | --- |
   | GitHub | `convert_github_task_to_epic` | `start_epic` (above) |
   | Linear | Create the Project, then `convert_linear_task_to_epic` | Create the Project, then `convert_linear_issue_to_epic` |

- **GitHub, started Task:** the Epic keeps the issue, its plan comment, Status, Priority, Phase, assignee, directory name, and branch. Call `prepare_label_mutation` on the Epic without a selection; it replaces the Deliverable `kind` label with the Epic one and drops gates that don't apply to Epics. Every other label stays.
- **Linear Project:** create it with one `save_project`, as for a new Epic ([Linear tracker](../integrations/tracker/linear.md#new-work)): the issue's title as name, its description, Priority, In Progress, Planning when Phase is configured, and `me` as lead. It starts as new work with `start_epic`.
- **Linear issue:** read it fresh with its label facts, call `prepare_linear_issue_retirement`, and run the returned calls. They cancel it, drop its Phase label, and comment a link to the Project. Its plan document stays on it. Then list its blocked-by relations with `read_blockers` and `read_blocked_items`; Linear can't move them to a Project.

A started Task's conversion builds the Epic from copies, then removes the Task directory and, on Linear, its empty branch. When that last step fails, the Epic is complete; report the `leftOver` it returns.

## Continue as an Epic

1. Report in one line what moved, what was removed, and the tracker changes.
2. Read the [Epic skill](../../skills/epic/SKILL.md) and resume the Epic. Shape `epic.md` from the brief and the carried `scratch/` context.
3. On GitHub, a published Task plan comment becomes the Epic plan through the ordinary update, with its plan-update note ([provider bodies](../integrations/shared.md#provider-bodies)).
