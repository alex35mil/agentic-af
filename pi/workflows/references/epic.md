# Epic restore

This file owns how a clone without an Epic's local files recreates it. The Epic's branch relation, and where its Tasks start, are in [branch relation](./plan-tasks.md#branch-relation).

## Restore an Epic

When a clone has no local directory for an Epic, recreate it before resuming the Epic or starting one of its Tasks:

1. Read the Epic: GitHub `issue_read` `get`, or Linear `get_project`.
2. Read its published plan with the same reads as [publication recovery](./integrations/recovery.md#pending-plan-publication): every comment page on GitHub; on Linear, the parent read, every document page, and full reads of the Plan documents.
3. Call `restore_epic` with a slug and that evidence. It requires exactly one published plan, rebuilds `epic.md` from it, and writes the directory, metadata, and brief, with the plan's relation and Task list as accepted. It records the plan's umbrella branch, but creates no branch: `sync_umbrella_branch` does.

## Compare with the published plan

The local `epic.md` is a working copy. Another clone may republish the plan, and a Task may change it locally. Both are normal.

On Epic resume, best effort:

1. Read the published plan as in restore, and call `restore_epic_plan_source` to get it as `epic.md` source.
2. Compare its Tasks, markers, Kinds, and branch lines with the local copy.
3. When they differ, show the difference and ask the user which to keep. Write the published source, or publish the local copy.
