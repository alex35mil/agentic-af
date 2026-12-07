# Incoming PR Project handling

Track the selected PR itself on the configured GitHub Project. Never create an issue or initialized workflow entity for it. The forge and Project MCP servers may differ; without a configured GitHub Project, keep forge-only work.

`start_pr_review` and `ship_incoming_pr` read the board and return its writes: In Review at the review start (adding a missing PR first), Done after a confirmed merge. This file covers what they don't: the transitions, queuing a PR without reviewing it, cancellation, and recovery.

## Maintainer-controlled transitions

| Action | Behavior |
| --- | --- |
| Review start (`/pr`, or a request to review) or continuation | Add the PR when missing, then In Review, or skip an assignment already applied. Never reopen terminal work implicitly. |
| An explicit request to queue a PR without reviewing it | Backlog or Todo, as the maintainer says, with `plan_incoming_pr_intake`; that choice approves only adding this PR and setting that Status. |
| Feedback, contributor updates, draft changes, rebase, fixes, or tests | Stay In Review. Never infer contributor activity or set In Progress or Phase. |
| Confirmed merge | Done. CI, approval, a commit, or a push alone isn't Done. |
| Explicit cancellation | Close the exact PR, confirm closed and unmerged, then Canceled. An already-merged PR is Done instead. |

The board writes change only the configured Status, never labels, Priority, Phase, linked issues, or unrelated items.

## Queuing and cancellation by hand

`plan_incoming_pr_intake` and `plan_incoming_pr_cancellation` take the same reads the steps gather: `reference` and the PR read as `evidence`; `fieldEvidence`, the Status field's `get_project_field` read; and `membership`:

- `absent`, with every `list_project_items` page;
- `present`, with the item's read;
- `added`, with the item's read and the add's evidence;
- intake only: `reconciled`, after an uncertain add, with a fresh item read and the attempted add's `tool` and `arguments`.

Intake also takes `choice`, `backlog` or `todo`. The planners call no provider and grant no approval. Run their native calls unchanged, on their configured servers. An open-PR cancellation first returns the close call; plan again after the closure is confirmed.

## Recovery and reporting

**Uncertain add:**

- After an uncertain add, read complete membership before another add. Skip matching absolute assignments.
- Once membership is confirmed, continue with the add's actual evidence (`added`), or for intake with `reconciled` and the maintainer's original choice.

**Failures:**

- Never fabricate evidence, or bypass a failed or denied tool. Reconcile uncertain closes and merges before repeating them.
- A confirmed remote step stays completed when a later board write fails; a failed board write after a merge stops before cleanup. Never undo a confirmed merge or Done.
- Report the board and forge outcomes separately.

**Automation:** the [fork-only Action](./automation.md) adds membership without Status writes, so the review start finds the card and only sets In Review. Never install broad native auto-add, change credentials, permissions, or Project rules, or turn contributor events into lifecycle updates; report user-owned conflicting settings as a blocker.
