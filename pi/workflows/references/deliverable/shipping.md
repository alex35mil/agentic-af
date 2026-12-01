# Ship a Deliverable

Read this when the user explicitly asks to ship a Task: "ship it", "ship this", "finish it", or equivalent.

## What shipping authorizes

A request to ship authorizes the whole remaining sequence without another merge or cleanup question:

commit the work → push the stored branch → create or update the PR → merge → set Done → clean up the local branch.

- Carry shipping intent through [submission](./submission.md) even when no PR exists yet.
- A ship request covers the current work and the head that shipping builds from it. Any head produced afterward, such as by resolving a conflict, needs new approval.
- Complete every required verification, review, and merge-protection gate first.
- An ordinary resume or an externally changed tracker status is not a request to ship.
- Shipping a Task never authorizes merging its parent's umbrella branch, choosing a different target or merge method, or deleting remote or umbrella branches. A parent ships its own umbrella branch as [umbrella branches](../umbrella.md#shipping) describes.
- When the Task ships in parts, read [parts](./parts.md): a merged part isn't Done, and `record_task_part` replaces cleanup.

## Merge and clean up

Follow the [repository merge contract](../integrations/forge/merge.md).

1. Call `prepare_integration_shipping`, then read the PR once with `pull_request_read` `get`. Reuse a matching read already made in this operation.
2. Call `prepare_integration_merge` with that read as `evidence`. Branch on the returned `roles.forge.shipping.state`:
   - `merge-needed`: prepare `commit_title` with the `commit` skill's message rules, using `metadata.title` as the summary. Call `merge_pull_request` with `roles.forge.shipping.arguments` unchanged plus that `commit_title`. Keep the PR title unchanged. When the tool reports failed checks, stop.
   - `merged`: reuse `roles.forge.shipping.merge` as delivery proof.
   - `blocked`: report `roles.forge.shipping.reason` and stop.
3. Before setting Done, confirm with a fresh PR get that the PR is merged, with the expected repository, head, base, head SHA, and `merged_at`. After a new merge, read only the missing facts.
4. When the Deliverable has a tracker item, set native Status to Done with `prepare_lifecycle_mutation`. When Phase is configured ([Phase](../phase.md#when-phase-isnt-configured)), clear native Phase from an item read taken after the Status write ([fresh native facts](../phase.md#fresh-native-facts)). The lifecycle update never creates a commit.
5. Run the `afterDone` step that `prepare_integration_shipping` returned: list the items the Task [unblocked](../integrations/shared.md#blocked-by-relations). A failed read is reported in one line and doesn't undo shipping.
6. Call `cleanup_delivery_branch` once with the merged PR read as `evidence`.
7. After cleanup succeeds, call `inspect_session_analysis`. When it returns `enabled`, read [session analysis](../session-analysis.md).

Never merge locally.

## Merge conflicts

When GitHub rejects the merge because the PR conflicts with its target, stop shipping and read [conflict resolution](./conflicts.md). The resolution is a new head: pushing it needs explicit approval, and merging it needs a new request to ship.

## What cleanup does

The cleanup tool:

- checks out only the stored target;
- fast-forwards it to freshly fetched origin;
- requires exact equality with origin, the recorded PR and head, and safe worktree state. It doesn't check lifecycle; setting Done comes first;
- deletes only the local delivered branch. The remote head branch is left to GitHub's automatic head-branch deletion setting, which setup offers.

A Task that targets an umbrella branch ends on that branch and leaves the default branch untouched. A shipped umbrella branch ends on the parent's base.

## When something blocks

A blocked merge, missing evidence, unavailable origin, ahead or diverged target, head mismatch, or worktree failure stops shipping and preserves the Deliverable branch. Report what completed and the exact blocker. Claim it fully shipped only when the clone is on the synchronized target and the local branch is deleted.

Never stash, reset, clean unrelated files, force checkout, push the target to hide divergence, delete remote or umbrella branches, or revert a confirmed `done`. The one allowed reset is the approved `git reset --keep` of an unpushed conflict merge in [conflict resolution](./conflicts.md#review-the-merge).
