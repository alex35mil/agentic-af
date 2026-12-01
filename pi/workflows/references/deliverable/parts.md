# Ship a Task in parts

Read this when a plan expects a Task to ship in several PRs, when the user asks to ship work as a part, or when a Task's metadata has `parts`.

A Task in parts ships several PRs from one issue, one after another. The issue stays open until the user says the Task is done. A Task with one PR never needs this file.

## Mark it

- **When:** before the Task's first PR intent exists, call `mark_task_in_parts` when the plan has a `**Delivery:** in parts` line or the user says to ship the work as a part.
- **After the first PR exists,** the Task is whole: it ships as today with `Closes`. Never mark it then.
- **No undo:** a marked Task whose first part is the whole job ships it as a part, then "done".

## Each part

- **Branch:** the first part works on the Task's branch. `start_next_task_part` names each later one from the Task's prefix and a slug that says what the part does.
- **Scope:** every part serves the Task's goal. A change to what the Task delivers updates `plan.md` with a plan-update note; work beyond the issue becomes a new Task.
- **Review and result:** write the part's own `result.md` and run its own final review; both cover only the part's branch against the Task's base.
- **Submit:** follow [submission](./submission.md), with one difference: pass `begin_resource_creation` the part's PR title as `partTitle`, saying what this part does, and no tracker read. The rendered body ends in `Part of` the issue, never `Closes`.
- **Conflicts and user review:** as for any Task, on the part's branch.

## States

| State | Means | Next |
| --- | --- | --- |
| working | a part branch exists, with PR intent once submitted | ship it; drop its PR; or discard a branch with no PR |
| between | the last part merged or was dropped; no branch | "more" or "done" |

### After a part merges

[Shipping](./shipping.md) runs as for a Task through the merge proof (steps 1 to 3), with one difference: the squash `commit_title` summarizes the part's PR title, not `metadata.title`. Then `prepare_integration_shipping` returns `afterMerge` instead of `afterDone`:

1. Call `record_task_part` with the merged PR read. It archives the part's `result.md` and review rounds under `parts/`, returns to the updated base, and deletes the local part branch. Never call `cleanup_delivery_branch` for a part.
2. [Show the part on the issue](#show-parts-on-the-issue).
3. Set native Status to In Progress with `prepare_lifecycle_mutation` and, when Phase is configured, Phase to Execution. When the fresh read showed Done, a tracker integration closed the issue on merge: report it in one line.
4. Ask the user: another part, or is the Task done? "Ship it and finish" already answered done; the user can also answer later.

### More

Call `start_next_task_part` with a slug for what the next part does. It branches from the base freshly fetched from origin. Then plan or implement the part as the Task's plan says.

### Done

Only when the user says the Task is done:

1. When the Task is working on a branch with no PR, ask to discard it, then call `discard_task_part`. It reports any commits it drops.
2. Call `prepare_lifecycle_mutation` with `done`. On `partsCompletion` `blocked`, report the reason and stop.
3. Run its `mutation`, then its `closeIssue` call when present, clear Phase, and run the `afterDone` report.
4. Call `inspect_session_analysis`. When it returns `enabled`, read [session analysis](../session-analysis.md).

## Drop a part

An unmerged part with a PR can be dropped. Closing its PR is a separate approval of the close. After the close, call `drop_task_part` with the closed PR read; the Task is between parts. Then [show it on the issue](#show-parts-on-the-issue). A merged part can't be dropped.

## Show parts on the issue

`Part of` doesn't show a part on a GitHub issue beyond a timeline mention, so the issue shows its parts itself. Both are workflow publications ([approvals](../core.md#approvals)):

- **`partComment`:** on `post`, run its mutation. On `unposted`, report the reason in one line.
- **`plan`:** on `republish`, publish `plan.md` again ([publishing](../integrations/shared.md#publishing)). Its Parts section lists every finished part. When `plan.md` didn't change, the update returns `parts-update`: run it, with no note.

## Another checkout

`restore_task` rebuilds a Task in parts from its part PRs: merged and dropped parts, and the one open part's branch, or none between parts. Several open parts stop for the user.
