---
name: pr
description: "Use for /pr <URL>, /pr #NN, or an explicit request to inspect, review, or integrate an existing incoming GitHub pull request. Does not initialize an Epic or Task."
allowed-tools:
    - "inspect_session_analysis"
    - "inspect_integrations"
    - "inspect_incoming_pr_context"
    - "start_pr_review"
    - "prepare_incoming_pr_checkout"
    - "plan_incoming_pr_merge"
    - "plan_incoming_pr_intake"
    - "plan_incoming_pr_review"
    - "plan_incoming_pr_shipping"
    - "plan_incoming_pr_cancellation"
    - "review_pull_request"
    - "record_pull_request_review_response"
---

# Incoming pull request

Review an existing contribution privately, then publish, fix, push, or merge only with the maintainer's separate approvals. Never initialize an Epic or Task, or adopt the contribution into a workflow-created branch contract.

## Read first

- [Core rules](../../references/core.md)
- [Incoming PR handling](../../references/pr/incoming.md): the review, the safety score, the checkout boundary, and what each approval allows.

When changing board state, read [Project handling](../../references/pr/project.md). When moving to fixes, rebasing, fixing, committing, or pushing, read [rebase and fixes](../../references/pr/fixes.md). When publishing a GitHub review or comment, read [publishing](../../references/pr/publishing.md). When merging, shipping, or canceling, read [shipping](../../references/pr/shipping.md).

## Start

`/pr #N` (or the PR's URL) asks for a private review: start it without asking. Never infer a PR from a tracker issue or the checked-out branch; ask for a missing or ambiguous selection.

1. Call `start_pr_review` with the `reference`, run the PR read it asks for, and call it again with it as `reads.pullRequest`.
2. On `ready`, when `facts.project` is enabled, handle the board first by [Project handling](../../references/pr/project.md): ask Backlog or Todo only when the PR isn't on it, then set In Review. When it's disabled, say so in one line; never ask about a Project.
3. Run `next` in one script (the fetch, then the evidence reads) and follow `then` ([the review](../../references/pr/incoming.md#the-review)).

## Lifecycle on the board

- The review start moves the PR to In Review. It stays there through feedback, contributor updates, rebase, fixes, and testing, until a confirmed merge (Done) or close (Canceled).
- Never infer contributor activity, set In Progress, or project Phase.

## Local review

The review's message ends with the checkout safety score and one question: review it locally? On yes, call `checkout_incoming_pr`: that answer approves the checkout for this exact revision. It stages the contribution against its merge base for the maintainer's own review. On no, the review is done.

- **Where:** the current checkout, normally the PR's worker. Checkout refuses staged, unstaged, or untracked work, and never stashes. Tool and agent configuration stays at the checkout's starting version on disk unless its release is separately approved.
- **Tools:** `checkout_incoming_pr`, `inspect_incoming_pr_checkout`, `begin_incoming_pr_fixes` for the move to fixes, and `restore_incoming_pr_checkout` to go back to where it started. Never reconstruct their Git work in Bash, or fall back to manual Git after a refusal.
- Checkout and edit approval isn't permission to run contributor code or release its configuration.

## Approval scope

- `/pr #N`, or an explicit request to review, approves the private review: the fetch, the reads, the reviewer, and In Review on a configured board. Nothing it does writes outside `.git` and the PR's private directory.
- A Backlog or Todo choice approves only this PR's membership and initial Status.
- Checkout, publication, edits, Git writes, closing, and merging each keep their own approval.
- Keep remote mutation tools, Git writes, and checkout tools outside skill-derived allow rules. Never change permission settings automatically.
