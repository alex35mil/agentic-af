# Parents and their Tasks

A parent is an entity that owns a planned list of Tasks: an Epic, or a [parent Task](./deliverable/parent-task.md). An accepted parent owns one tracker issue for every planned Task, so the tracker's progress reflects the whole plan. This file owns the Task format, the dependency graph, the branch relation, the accepted Task list, Task issue processing, Task designs, progress, removing Tasks, and completing a parent.

| Parent | Plan | Task list | Plan review | Children on the tracker |
| --- | --- | --- | --- | --- |
| Epic | `epic.md` | `## Tasks` | `review_epic` | GitHub sub-issues; Linear issues in its Project with no `parentId` |
| Parent Task | `plan.md` | `## Subtasks` | `review_task` | GitHub sub-issues; Linear sub-issues (`parentId`) |

A parent's Task is a planned Task: an Epic's Task, or a parent Task's subtask.

## Task format

The parent's plan lists Tasks as `### ` sections under its one Task list section. Section order is Task order.

```markdown
## Tasks

### [#12] Build the parser

**Kind:** `feature`
**Labels:** `area=backend`, `perf=perf`
**Summary:** Parse config files into typed settings.

### Wire the CLI

**Kind:** `chore`
**Blocked by:** `Build the parser`
**Summary:** Expose the parser through the CLI.

The Task's full design: its outcome and where it stops. Any Markdown: paragraphs, lists, code blocks.
```

- **Heading:** `<title>` before the Task's issue exists, then `[<marker>] <title>`. Titles are unique within the parent.
- **Fields:** each is a bold name, then the value. Values other than the summary are code spans. Code rejects the plain `Kind: feature` form.
- **Kind:** the first body line, one of `feature`, `bugfix`, `refactor`, `research`, `audit`, or `chore`. A Task starts with this Kind.
- **Labels:** an optional ``**Labels:** `group=value`, …`` line right after Kind, one code span per entry, with values for the label groups that apply to Deliverables, never `kind`. A group that needs a value and has none blocks the Task's issue processing.
- **Blocked by:** an optional ``**Blocked by:** `<title>`, …`` line after Labels, naming the sibling Tasks that must finish first, one title per code span. A Task without it can run in parallel with the others.
- **Status:** an optional ``**Status:** `canceled` `` line after Kind, Labels, and Blocked by, only on a tagged Task. It removes the Task from the plan.
- **Summary:** a required `**Summary:**` line after the other fields: one line of plain text on what the Task is for.
- **Design:** the rest of the section, only before the Task's issue exists. It must not be empty or start with a field line, and becomes the issue's body. Once tagged, a section has no design: the issue holds it ([Task designs](#task-designs)).

Code rejects anything else, including a Task section outside the Task list section.

### Dependency graph

The `**Blocked by:**` lines form the parent's dependency graph: A blocks B; B blocks C, D, and E; C, D, and E block F. Code rejects a title that isn't a Task of the parent, a Task blocking itself, a cycle, and a Task placed before one of its blockers. A canceled Task takes no part: it has no `**Blocked by:**` line, and no line names it.

## Branch relation

Every delivery has a base branch: the branch of its nearest `umbrella` ancestor, or the default branch. A parent records how its children branch in one line between its Task list heading and its first Task:

```markdown
## Tasks

**Branch relation:** `umbrella`
**Umbrella branch:** `21-rollout`
```

| Relation | The parent | Its children |
| --- | --- | --- |
| `none`, or no line | has no branch | start from and target the parent's base, once their blockers ship |
| `umbrella` | has a branch cut from its base, which merges into the base at the end | start from and target the umbrella branch |

- A parent's base is where it started: the default branch for an Epic or a standalone parent Task, and its own start for an Epic's parent Task. So a container parent Task inside an umbrella Epic hands its subtasks the Epic's umbrella branch.
- `accept_plan_tasks` writes the ``**Umbrella branch:** `<name>` `` line when it creates the branch. Never write or edit it by hand; it stays after the relation returns to `none`, until the branch ships.
- Choose `umbrella` when children must integrate before anything reaches the base. Otherwise keep `none`: each child ships on its own.
- When a plan uses `umbrella`, read [umbrella branches](./umbrella.md).

## Accepted Task list

The accepted plan is its branch relation and its Task list: each Task's title, Kind, labels, blockers, and status, in order. Markers, summaries, and designs aren't part of it.

- `accept_plan_tasks` saves it in the parent's metadata after the user accepts. It refuses unless the newest plan review cycle finished and reviewed this exact relation and list.
- Task issue processing and plan publication refuse while the plan's relation or list differs from the accepted one, and say what differs.
- So adding, removing, canceling, retitling, or reordering a Task, changing its blockers, or changing the relation needs the parent's plan review with `newReview`, the user's acceptance, then `accept_plan_tasks`. A relation change applies only to children started afterward.
- Any other plan edit, such as rewording a summary, a design, or the Overview, needs neither.
- Restoring a parent ([an Epic](./epic.md#restore-an-epic), or a parent Task with `restore_task`) records the published plan's relation and list as accepted, and its umbrella branch line.

## Task issue processing

Run it after `accept_plan_tasks` and on every parent resume, before any publication of the parent's plan:

1. Read the parent's Priority fresh, and every child issue with complete pagination, as the table above names them: GitHub sub-issues in their listed order, with their configured Project Status and Priority; on Linear, each with its `uuid` and `parentId`.
2. Call `reconcile_plan_task_issues`. It reconciles the whole plan against those facts and keeps no saved progress. When it completes, it records which issue each tagged Task is in the parent's metadata, so piton can start a worker for a Task from the right branch.
3. Apply its steps in order:
   - Run each `create`, then call `record_plan_task_issue` with that create as `evidence`. The create sends the design as the issue body, and recording trims the section to its fields and summary.
   - For a `tag`, call `record_plan_task_issue` with the step's `item` and no evidence. A tag links an existing queued child with the same title, such as one created before an interruption.
   - Run each board repair, cancellation, close, and reorder as returned.
4. Repeat from step 1 until it returns `complete`. On `blocked`, stop and report the Task and reason.
5. Run the `next` tools that `complete` names, in order: `order_linear_plan_task_issues` on Linear, then `sync_plan_task_blockers`. On failure, report it and rerun it later; both read fresh state.
6. `complete` also lists `startable`: queued Tasks whose plan blockers are Done, each with the `read` `start_task` takes.

**Rules:**

- Accepting the Task list approves these creates, cancellations, board updates, and relation changes, with no second confirmation. Rerunning after an interruption needs no new approval.
- Created issues are the parent's children, as the table above names them, with the Task's `kind` label and its Labels values.
- A tagged Task whose issue is In Progress, In Review, or Done has started, with or without a local Task directory; it may have started in another clone.
- A tagged Task that hasn't started must be a child of this parent in Backlog, Todo, or Canceled. A local Task directory on a queued issue is an error.
- Processing ensures every queued Task's board state itself, whatever Project automations did first: on the Project, Status Todo (Backlog or empty becomes Todo), and the parent's Priority when the Task has none. A Priority already set on the Task is kept, and a Canceled issue is left alone. To defer a Task, mark it canceled or replan; a manual Backlog move is reverted.
- A started Task (In Progress or In Review) marked canceled is set to Canceled and closed. Its branch, PR, and local directory stay as they are. A Done Task can't be canceled.
- `sync_plan_task_blockers` makes the relations between the parent's tagged Tasks equal the graph: it removes the ones the plan doesn't have, then adds the missing ones. Relations to other issues stay.
- A canceled Task's relations to sibling Tasks go with that sync: accepting the list that cancels it, with its title removed from every `**Blocked by:**` line, is the user's confirmation. Its relations to other issues stay until the user confirms removing them ([removing](./integrations/shared.md#blocked-by-relations)).
- Once every Task is settled, the parent's children are ordered to the plan: its Tasks first, in section order, then canceled Tasks and other children in their current order. GitHub gets reorder steps; Linear uses step 5.
- An uncertain create needs no separate recovery: the next run's title lookup finds the issue or confirms it's absent.
- Creating issues never initializes a Task. Task issues stay unassigned until the Task starts.

## Task designs

A Task issue's body is the Task's current design until the Task is Done or Canceled, queued or started. The parent's section keeps only the summary, so the design has one home.

**Changing a design:** whoever changes it updates the issue. That's a parent session that replans the Task, a sibling Task's [parent synchronization](../skills/task/SKILL.md#parent-synchronization), or the Task itself when a decision changes its own design.

1. Read the issue body fresh, then write the complete new body: `issue_write` `update` on GitHub, `save_issue` on Linear.
2. Post a one-line comment on that issue saying what changed and why.
3. When the change alters what the Task is for, update its `**Summary:**` line and republish the parent's plan.

The design change is the user's decision, so neither write needs approval of its text. A Task that rewrites its own body then calls `record_task_design` with a fresh issue read.

**A started Task follows its issue.** On every resume, read the issue fresh and call `inspect_task_design`:

| Result | Action |
| --- | --- |
| `unchanged` | Continue. |
| `unrecorded` | The Task started before designs were tracked. Call `record_task_design`; change nothing else. |
| `changed` | Replace the Request in `brief.md` with the returned design, update `plan.md` to match and republish it with a plan-update note, then call `record_task_design`. Name the change in one line. No approval is needed. |

Task initialization calls `record_task_design` with the adopted issue read, after creating the Task.

## Progress and replanning

Progress comes from the plan and each tagged Task's lifecycle, read fresh from the tracker.

| Plan Task | Tracker lifecycle | State |
| --- | --- | --- |
| untagged | — | unpublished; issue processing hasn't finished |
| tagged | Backlog or Todo | queued |
| tagged | In Progress or In Review | started |
| tagged | Done | complete |
| tagged | Canceled | canceled |

**Replanning:**

- New Tasks get issues through issue processing.
- To remove a queued or started Task, keep its section and marker and add ``**Status:** `canceled` ``. Never delete a tagged section.
- A complete or canceled Task can't be removed.
- To link an existing queued child issue of this parent, add its section already tagged with that issue's marker, its fields, and a summary.
- A Task's design changes in its issue ([Task designs](#task-designs)). Editing its title, Kind, or summary in the plan doesn't rewrite the issue.
- A tagged section that still holds a design (from before Task designs moved to issues) fails to parse. Move that text into the issue body, unless the body already matches, post the one-line note, and keep only the summary in the section.

## Completing a parent

When the user explicitly resumes the parent and asks to complete it, a parent with an umbrella branch completes by [shipping it](./umbrella.md#shipping). Without one:

1. Resolve every Task through its issue's lifecycle. When any Task is untagged, queued, or started but neither `done` nor `canceled`, report them and stop.
2. Set native Status straight from In Progress to Done: call `prepare_lifecycle_mutation` with `done` and run its `mutation`. When Phase is configured, clear native Phase ([Phase](./phase.md)).
3. Report the completion evidence, and run the `afterDone` step that `prepare_lifecycle_mutation` returned to list what the parent unblocked. Change no committed file; completion never creates a commit, push, PR, or CI run.
4. Call `inspect_session_analysis`. When it returns `enabled`, read [session analysis](./session-analysis.md).
