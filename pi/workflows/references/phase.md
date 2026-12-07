# Phase

Phase is the current activity: Planning, Execution, or Self-Review; Status is the lifecycle. Both live only on the tracker. Phase is for visibility: nothing waits on it, and no tool requires one.

Every entity changes Phase through its steps: `set_activity` writes In Progress with the activity's Phase, `start_task` and `start_epic` set Planning, and `submit_task` and `ship_task` clear it with In Review or Done. Read this file for the transitions, a Phase on Linear, or a lifecycle the steps don't set.

## When Phase isn't configured

Phase is optional: a GitHub Project field, or Linear label groups, chosen at [setup](#setup). When a context reports `phase` with `state: notConfigured`, skip every Phase step; `set_activity` then writes Status alone, and the Phase tools refuse.

## Transitions

| Activity or event | Status | Phase |
| --- | --- | --- |
| Backlog or Todo queue | Backlog, Todo | absent |
| Initialization, investigation, planning, plan review | In Progress | Planning |
| Implementation and its corrections, including commit steps | In Progress | Execution |
| Final review, and the stop with the result | In Progress | Self-Review |
| Planning and reviewing a merge-conflict resolution | In Progress | Self-Review |
| PR created, or revisions published, for external human review | In Review | absent |
| Confirmed completion or cancellation | Done, Canceled | absent |

- A direct-path Task goes from Planning straight to Execution once it chose the path.
- An Epic stays in Planning until the user accepts it, then moves to Execution; its explicit completion goes from In Progress straight to Done. A Task whose plan [waits for approval](./planning.md#plan-approval) also stays in Planning.
- **In Review** starts only after real submission: a created or recovered reviewable PR, or published revisions. A local commit is not submission.
- **A failed Phase write** is reported in one line, and work continues; the next change or resume reconciles it.
- Provider automation can change Status, such as GitHub moving pushed work back to In Progress. Don't configure automation or infer Phase from Status.

## Without the step tools

A lifecycle outside In Progress that no step sets, such as a parent's or an umbrella's Done or In Review, clears Phase with the Phase tools:

1. **Lifecycle first:** call `prepare_lifecycle_mutation` and run its `mutation`.
2. **Prepare:** call `prepare_github_phase_mutation` or `prepare_linear_phase_mutation` with `entityDir`, `phase: none`, and fresh `native` facts (below); Linear also takes fresh `lifecycle`.
3. **Run the returned `mutation`** unchanged, when there is one. When Linear labels change in the same step, run only the combined label save.

### Fresh native facts

**GitHub:** one `projects_get` `get_project_item` read of the entity's item, with the Status and Phase fields in `field_names`, taken after any Status change in the same operation.

**Linear:** `{ catalog, applied }`, both required even when empty. Never omit a value you didn't read.

- `applied`: every currently applied label ID.
- `catalog`: the configured group, all its children, and any same-named groups needed to prove scope and identity, with complete pagination. Each entry has `id`, `name`, and `isGroup`, plus `team`, `parentId`, `groupType`, and `retiredAt` when present.
- Use Project-label reads for Projects and issue-label reads for issues.
- Replacing Phase removes every applied child of the managed group and changes no other label.

## Setup

Setup asks whether to track Phase. When the user declines, it provisions nothing. Otherwise GitHub setup provisions or validates the Project field and options, and Linear setup creates or checks one Project-label group and one issue-label group, each single-select with the three children, under the same approval ([label groups](./setup.md#label-groups)). Runtime never creates native metadata.
