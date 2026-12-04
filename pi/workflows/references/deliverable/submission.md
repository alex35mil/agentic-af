# Deliverable submission

Read this when the user explicitly asks to submit or ship the work.

## What authorizes submission

Submission means committing the work, pushing the stored branch, creating or recovering the PR for the stored head and target, setting In Review, and stopping. It's the path for team review.

- Submission starts only on an explicit request, such as "submit" or "commit and open the PR". It needs no prior acceptance of `result.md` or `report.md`. Once requested, don't ask again about delivery, title, or body.
- An explicit request to ship ("ship it", "ship this", "finish it") covers submission and then shipping. When you reach that point, read [shipping](./shipping.md).
- When the user asks for commit-only, no push, or no PR, stop after committing.
- When the Task ships in parts, read [parts](./parts.md): a part's PR has its own title and never closes the issue.

## Commits

These rules apply to every Deliverable commit, including a local commit step before final review.

- A Deliverable may have several commits. Each must stay within the plan's scope.
- When the plan defines commit steps, commit each locally once its checks pass, in order. Nothing is pushed before submission.
- Use the available `commit` skill for selection and message rules. Without one, use plain Git and follow repository conventions.
- Stage only the reviewed implementation. Workflow artifacts under `.piton/.local/` are never committed. Preserve every unrelated staged change and every unrelated path, in Git or outside it. Never amend another commit unless the user asks.
- **No repository changes:** when the branch has no commits ahead of its target at submission (typically research or audit), make one empty commit (`git commit --allow-empty`) with the commit skill's message rules, so GitHub can open the PR. The completion artifact is the PR body.

## Open the PR

Every Deliverable ships through a merged PR. Without a forge, submission stops after the local commits ([when a role is off](../integrations/shared.md#when-a-role-is-off)).

After the last Deliverable commit, call `submit_task` and run its `next` in one script: the push, the PR create and its record, and In Review with Phase cleared.

- It checks the final review, saves the PR intent, renders the body from the completion artifact, and takes the PR title from the fresh tracker read it asks for, so a retitle since initialization is kept. The intent is a local checkpoint and authorizes no push or PR.
- Run the create once and record it; a rejected record changes nothing, so correct the evidence and record again, never create again.
- When it stops on existing intent or missing IDs, investigate through the configured tools. Never prepare a replacement creation.
- A local commit or push without a reviewable PR is not submission.

An Epic still submits with `prepare_integration_pull_request`, `begin_resource_creation` (with its `get_project` read), `render_provider_body`, the push, the create, `record_resource_creation`, and `prepare_lifecycle_mutation` for In Review.

## Revisions on an open PR

- Return to In Progress and Execution for corrections, then Self-Review for any final review. Stop with the result again, as after the first final review.
- Resubmit only on an explicit request.
- When resubmitting after a change to `result.md` or `report.md`, render and publish the complete PR body again.
- Return to In Review after successful resubmission. Reuse native automation outcomes and skip writes that are already applied.
- When resolving a merge conflict with the target, read [conflict resolution](./conflicts.md) instead.

## Choosing an existing PR

When investigation finds an existing PR that might be the right one, ask the user. Pass the chosen PR's exact read to `select_pull_request_resource`. Never replace an ambiguous or closed PR.

When an outcome is uncertain, see [core](../core.md#outcomes-and-recovery) and [recovery](../integrations/recovery.md#uncertain-pr-operations).
