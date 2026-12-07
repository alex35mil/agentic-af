# Linear tracker

An Epic is a Linear Project; a Task is an issue. Read configuration through the context tools, then call registered Linear tools directly. Don't rediscover the workspace, teams, or statuses during ordinary work.

| Workflow entity | Linear object | Relationship | Branch |
| --- | --- | --- | --- |
| Epic | Project | configured team | umbrella branch only: static format; with `tracker`, the Epic's dated name |
| Epic Task | issue | `project` equals the parent Epic's Project; no `parentId` | static format, or the issue's exact `gitBranchName` for `tracker` |
| Subtask | issue | `parentId` names the parent Task's issue; Linear also puts it in that issue's Project | static format, or the issue's exact `gitBranchName` for `tracker` |
| standalone Task | issue | no Project | static format, or the issue's exact `gitBranchName` for `tracker` |

- With a configured `kind` group, Tasks carry a `kind` issue label. Epics carry none: a Project is always an Epic.
- Phase is a label from the configured single-select group: Project labels for Epics, issue labels for Tasks. `set_activity` asks for the label facts it needs ([Phase](../../phase.md#fresh-native-facts)).
- Native Priority is fixed: `Urgent=1`, `High=2`, `Medium=3`, `Low=4`, `not set=0`.
- An issue's `id` is its display identifier and `uuid` its identity.
- A Task issue can't become a Project. Turning Task work into an Epic creates a Project and cancels the issue ([Epic conversion](../../deliverable/epic-conversion.md)).

## New work

After [intake](../../intake.md) and preflight, one registered `save_project` (Epic) or `save_issue` (Task), with no search first:

- the intake title and Request, the configured team, native In Progress, and Priority;
- the Planning label from the Phase group when configured, and the labels preflight returned;
- `me` as the issue assignee, or as the Project lead for an Epic.

An Epic reads the new Project with `get_project` and calls `start_epic` with it as `reads.item` and the create call as `reads.created`; a Linear Epic's name depends on its creation date, so initialization catches its rare name collision. A Task reads the new issue with `get_issue` and calls `start_task` with it as `reads.issue` and the create call as `reads.created`. The create already set the board, so the start returns only the blocker check. When its outcome is uncertain, read [recovery](../recovery.md#uncertain-tracker-creation).

## Plan publication

`publish_plan` attaches one document titled Plan to the Project or issue, and updates it by document ID only, never with title or parent arguments. A published plan's update first reads the document and its parent, which proves the identifier maps to the stored UUID. A note goes out as a Project or issue comment. A missing, moved, archived, or conflicting document stops for maintainer direction. A pending creation or an uncertain update: read [recovery](../recovery.md#linear-document).

A line starting with `>>>` is a fold boundary in Linear, so a plan or note with one fails locally. Verify live rendering of folds separately ([API documentation](https://linear.app/developers/graphql#adding-collapsible-sections-in-markdown)).

## Setup

During `/project-setup`, `inspect_linear_workspace` reads the workspace, teams, and statuses through Linear's GraphQL API, read-only. Select exact team and status names; don't infer meaning from them. For status setup and branch naming, read [Linear tracker configuration](../../setup/linear-tracker.md); setup creates and checks the label groups ([setup](../../setup.md#label-groups)).
