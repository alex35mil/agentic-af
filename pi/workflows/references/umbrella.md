# Umbrella branches

Read this when a parent (an Epic or a parent Task) has accepted the `umbrella` [branch relation](./plan-tasks.md#branch-relation), or has an umbrella branch from an earlier one.

The parent's umbrella branch starts from its base. Its children branch from it and deliver into it, and it merges into the base at the end. The parent's metadata records the branch, and its plan's `**Umbrella branch:**` line names it for every clone. Never delete it while a child targets it.

## Creation

`accept_plan_tasks` creates the branch from the parent's base when the parent has none, and writes its plan line. Accepting the plan approves pushing it ([approvals](./core.md#approvals)):

1. Call `push_umbrella_branch` right away, without asking. It pushes by name, without force.
2. Say where it lives: the branch name and the remote URL it returned.

## Other checkouts

`sync_umbrella_branch` fetches the branch and brings the local copy up to date with `origin`. It creates a missing local branch from `origin`. Run it:

- before a child starts, when `route_task` names it;
- when the parent resumes.

Report its result in one line, as its `next` says. On `unpushed`, ask to push it. On `ahead`, say which commits `origin` lacks and ask before pushing them. On `checkedOut`, `diverged`, or `missing`, nothing moved: report it and wait for the user.

## Keeping it current with its base

With the user's approval, merge the base into the umbrella branch: [conflict resolution](./deliverable/conflicts.md#merge-the-base-into-an-umbrella-branch) owns the steps. Push the merge after the user approves.

## The parent's own commits

With the user's approval, a parent may commit a small fix straight to its umbrella branch, without a child Task. Work that needs a plan or review becomes one more child instead.

1. Switch to the umbrella branch after a sync, make the fix, and run the affected checks.
2. Commit it with the `commit` skill's message rules, then push the branch with `push_umbrella_branch` after the user approves.
3. Add one line per commit to the parent's `notes.md`: the SHA, its subject, and why it didn't need a child. The final review of the branch reads these.

## Shipping

The parent ships its umbrella branch into its base like a Task ships its branch. Start when the user resumes the parent and asks to finish it.

1. **Children:** run [Task issue processing](./plan-tasks.md#task-issue-processing). When its `complete` result lists `open` children, name them and stop: every child must be Done or Canceled first.
2. **Branch:** run `sync_umbrella_branch`, then switch to the umbrella branch.
3. **Verify** the integrated branch with every check the Project Policies name, not only each child's. List host-only checks with their exact commands for the user.
4. **Fix** what verification finds as [the parent's own commits](#the-parents-own-commits). A finding that needs a plan or review becomes one more child, and shipping waits for it.
5. **Result:** write `result.md` in the parent's directory for the whole initiative, in the [completion artifact](./deliverable.md#completion-artifact) shape. It becomes the PR body.
6. **Review:** set Self-Review when Phase is configured, then call the parent's review tool with `phase: "final"`. It reviews `result.md` and the branch against the base. Handle the cycle as [review](./review.md) describes.
7. **Stop** with the result's Overview, its unhandled cases, and any open concerns, one line each. Wait for "submit" or "ship it".

On "submit", follow [submission](./deliverable/submission.md); on "ship it", submission then [shipping](./deliverable/shipping.md), with the parent's directory and these differences ([GitHub forge](./integrations/forge/github.md)):

- **Submit** with `prepare_integration_pull_request`, `begin_resource_creation`, `render_provider_body`, `push_umbrella_branch`, the create, `record_resource_creation`, and `prepare_lifecycle_mutation` for In Review.
- **Ship** with `prepare_integration_shipping`, `prepare_integration_merge`, and `prepare_lifecycle_mutation` for Done.
- **After the merge,** GitHub may already have closed the issue: still confirm Done and clear Phase. Cleanup ends on the synchronized base and deletes only the local umbrella branch.
