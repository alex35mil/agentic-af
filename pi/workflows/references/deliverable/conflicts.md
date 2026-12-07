# Resolve merge conflicts

Read this when a branch must take its target's changes:

- GitHub rejects a Task merge because the PR conflicts with its target;
- the user asks to bring a Task branch up to date with its target before it's submitted, such as after siblings merged into an umbrella branch;
- the user approves merging a parent's base into its umbrella branch.

The branch takes one ordinary merge commit of the target. History isn't rewritten, nothing is force-pushed, and the PR, when there is one, records exactly what the resolution changed. Two adversarial reviews check a conflicted resolution: one before it's made and one after.

| Branch | Target | Review tool | Before the merge | After the push |
| --- | --- | --- | --- | --- |
| a submitted Task's | its stored target | `review_task` | nothing | the PR comment, then In Review |
| an unsubmitted Task's | its stored target | `review_task` | commit the work locally | nothing: submission pushes it |
| a parent's umbrella branch | the parent's base | the parent's review tool | `sync_umbrella_branch` | nothing; once submitted, as a submitted Task's |

## Before the merge

1. **Fetch** the target and check for conflicts without changing the branch: `git merge-tree --write-tree --name-only --messages <branch> origin/<target>`.
2. **Unsubmitted Task:** commit the work locally first, with the [commit rules](./submission.md#commits). A merge never runs over uncommitted work.
3. **No conflicts:** merge with Git's default message (`git merge --no-ff origin/<target>`), run the plan and Project Policy verification, and skip to [push and record](#push-and-record). No resolution plan or review is needed.

## Plan the resolution

1. **Learn why the target changed.** List the target commits that touch a conflicting file: `git log <branch>..origin/<target> -- <files>`. For each, read its PR, the linked issues, the published plan, and any merge-resolution comments, following the [MCP boundary](../core.md#mcp-boundary).
2. **Check scope.** When resolving would change planned behavior, ask the user first; their answer is a [chat decision](../planning.md#changing-a-plan).
3. **Plan** in Self-Review: call `set_activity` with `selfReview` once, which also returns a submitted Task to In Progress. Write a plain-words resolution plan:
   - each conflicting file, what each side changed, and how each conflict is kept or combined;
   - a **Target changes to keep** section: for each of those commits, its SHA and PR, the fix or behavior that must survive, and how the resolution keeps it. A commit without a PR is described from its diff and message.
4. **Review the plan.** Call the review tool with `phase: "conflict-plan"` and the plan as `resolution`. Follow [review](../review.md) until it approves; the merge review requires an approved resolution plan.
5. **Present** the reviewed plan in chat; no file is written. Accepting it authorizes only the local merge commit.

## Resolve

1. **Merge** in Execution (`set_activity`) on the branch: `git merge --no-ff --no-commit origin/<target>`. Git stops before committing, even when it or rerere resolves everything.
2. **Apply** the approved resolution and stage only the conflicted paths.
3. **Verify** the staged result with the plan and Project Policy verification.
4. **Commit** with Git's default merge message only after verification passes.

When the resolution needs a different approach than the approved plan, run `git merge --abort` and plan again.

## Review the merge

1. Set Self-Review when Phase is configured, then call the review tool with `phase: "conflict-merge"` and the checks run in Resolve step 3, each with its result, as `checks`. It reviews the merge commit's `git show --remerge-diff` against the newest approved resolution plan.
2. Amend the unpushed merge commit for corrections within the approved plan. Rerun verification and the merge review after each one.
3. A correction outside the approved plan goes back to planning. Approving the revised plan also approves `git reset --keep <first-parent>` on the unpushed branch, then the merge runs again.
4. A change that doesn't touch the resolution, such as a reviewer's suggestion elsewhere, may be its own commit after the merge review approves. Verify it; it needs no merge review. Name it in the push summary.

## Push and record

An unsubmitted Task stops here: the merge stays local, and [submission](./submission.md) pushes it. Return to Execution, or to Self-Review for a final review when the merge changed behavior.

1. **Ask to push.** Show the final plain-words summary of the resolution, which becomes the PR comment. On request, show `git show --remerge-diff <merge>`.
2. **After approval,** push the branch once, without force, so CI runs once: the stored Task branch with `git push origin <branch>`, or an umbrella branch with `push_umbrella_branch`.
3. **Submitted Task only:**
   - **Record it.** Call `prepare_merge_resolution_comment` with the approved summary and run its returned `mutation` unchanged; the push approval covers it.
   - **In Review.** Return native Status to In Review with `prepare_lifecycle_mutation` and clear native Phase when configured ([Phase](../phase.md#fresh-native-facts)).

Merging the new head needs a new request to ship. When the comment's outcome is uncertain, read the PR's comments for its marker before retrying.

## Merge the base into an umbrella branch

A parent keeps its umbrella branch current with the same steps, on the umbrella branch, after `sync_umbrella_branch`, with the user's approval of the merge. The parent's own review tool runs both conflict rounds. Its Phase doesn't change. Report the merge in the parent's `notes.md` as one of its own commits ([umbrella branches](../umbrella.md#the-parents-own-commits)).

Once the umbrella branch is submitted, it's a submitted branch: GitHub rejecting its merge starts this procedure, and after the push it records the PR comment and returns to In Review, as a submitted Task does.
