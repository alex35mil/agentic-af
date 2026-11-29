# Umbrella branches

Read this when a parent (an Epic or a parent Task) has accepted the `umbrella` [branch relation](./plan-tasks.md#branch-relation), or has an umbrella branch from an earlier one.

The parent's umbrella branch starts from its base. Its children branch from it and deliver into it, and it merges into the base at the end. The parent's metadata records the branch, and its plan's `**Umbrella branch:**` line names it for every clone. Never delete it while a child targets it.

## Creation

`accept_plan_tasks` creates the branch from the parent's base when the parent has none, and writes its plan line. It exists only in this clone:

1. Ask the user to push it, as its result's `umbrella.next` says.
2. On yes, call `push_umbrella_branch`. It pushes without force and records its upstream; the `.git/config` write asks the user once.
3. Say where it lives: the branch name and the remote URL it returned.

## Other checkouts

`sync_umbrella_branch` fetches the branch and brings the local copy up to date with `origin`. It creates a missing local branch from `origin`, with its upstream. Run it:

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
