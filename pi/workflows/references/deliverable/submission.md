# Deliverable submission

Read this when the user explicitly asks to submit or ship the work.

## What authorizes submission

Submission commits the work, pushes the stored branch, creates or recovers the PR, sets In Review, and stops: the path for team review.

- It starts only on an explicit request, such as "submit" or "commit and open the PR", and needs no prior acceptance of the completion artifact. Once requested, don't ask again about delivery, title, or body.
- A request to ship ("ship it", "ship this", "finish it") covers submission and then shipping: when you reach that point, read [shipping](./shipping.md).
- When the user asks for commit-only, no push, or no PR, stop after committing.

## Commits

- Each commit stays within the plan's scope. Commit steps are committed locally in order; nothing is pushed before submission.
- Use the available `commit` skill for selection and message rules. Without one, use plain Git and the repository's conventions.
- Stage only the reviewed implementation. Preserve every unrelated staged change and path. Never amend another commit unless the user asks.
- **No repository changes** (typically research or audit): make one empty commit (`git commit --allow-empty`) so GitHub can open the PR. The completion artifact is the PR body.

## Open the PR

After the last commit, call `submit_task` and run its `next` in one script: the push, the PR create and its record, and In Review with Phase cleared. A part passes its own PR title as `partTitle` ([parts](./parts.md)).

- Run the create once and record it. A rejected record changes nothing: correct the evidence and record again, never create again.
- When it stops on existing intent or missing IDs, investigate through the configured tools; never prepare a replacement. When investigation finds a PR that might be the right one, ask the user, then pass its read to `select_pull_request_resource`.
- When an outcome is uncertain, read [recovery](../integrations/recovery.md#uncertain-pr-operations).

A parent's umbrella branch submits as [umbrella branches](../umbrella.md#shipping) describes.

## Revisions on an open PR

- Corrections return to In Progress and Execution, then Self-Review for any final review; stop with the result again.
- Resubmit only on an explicit request. After a change to the completion artifact, render and publish the PR body again. Return to In Review after a successful resubmission.
- When resolving a merge conflict with the target, read [conflict resolution](./conflicts.md).
