# Review

How to run and handle every Epic and Task review. The standalone `review` tool, for work outside a workflow entity, carries its own guidance. Incoming PR reviews use the same severities ([incoming PRs](./pr/incoming.md#adjudicating)).

## What blocks

A finding is `blocking` or a `note`; the report is `blocked` exactly when it has a blocking finding.

- **Blocking:** the work, shipped as it is, would contain a defect, break a stated requirement (the brief, the plan, user decisions, active rules, Project Policies), or needs a decision only the user can make. A result that claims behavior or verification the evidence doesn't support is blocking.
- **Note:** everything else. It never blocks or causes another round; apply one only when it's clearly worth it.

## Passes

Each category gets one review and, when that review blocked, one verification pass that checks only the fixes. Call the same tool both times; it chooses the pass from the saved rounds, and says when the cycle is finished.

- A finished `plan` or `final` cycle takes another review only with `newReview`, saying what changed in behavior, scope, or the Task list. Never for a second opinion on the same work.
- `interim`, `conflict-plan`, and `conflict-merge` start a new cycle on each call after a finished one.

## Handling a round

1. **Read the rendered findings.** Never show raw reviewer prose as the finding list.
2. **Check each blocking finding** against repository evidence, active rules, and the [credible-case bar](./planning.md#credible-cases):
   - **Accept:** evidence confirms it and established requirements decide the fix. Fix it at the owning abstraction and rerun the affected checks. Record nothing.
   - **Reject:** evidence disproves it, the bar doesn't justify it, or it conflicts with a user decision or a higher-priority rule. Record it with the reason.
   - **Needs the user's decision:** the fix needs an unsettled product, scope, or tradeoff decision. Record it, ask, and wait before editing.
3. **Record** rejected and undecided findings with `record_review_response`.
4. **After a blocked review,** call the tool again for the verification pass.
5. **After the cycle finishes,** continue. Tell the user each finding still open as an open concern, one line each, in your next message. Never run another review to clear it.

Keep the plan, result, or report in sync with accepted fixes. Never ask the user to interpret local review files.

## Failed reviews

A round fails when the reviewer errors or returns no valid report after the tool's one automatic correction. The next call runs the same pass again. Unvalidated output it returns is evidence for your own checks, never a review. After two failed rounds in a row, the tool pauses: report the failures and ask the user how to proceed.
