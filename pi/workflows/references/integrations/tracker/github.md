# GitHub tracker

GitHub issues in the configured Project, through the configured registered tools. Never enumerate unrelated provider metadata.

## New work

After [intake](../../intake.md) and preflight (`preflight_task` or `preflight_epic`):

1. Call registered `get_me` once; its `login` is the authenticated user.
2. Create the issue with one registered `issue_write` create: the intake title and Request, the labels preflight returned, issue-scoped Priority, and that login as the only assignee. No duplicate, label, or option preflight. The returned URL ends in the issue's number.
3. **Start:** read the new issue with `get` and call `start_epic` (an Epic) or `start_task` (a Task) with it as `reads.item` or `reads.issue`, and the create call as `reads.created`. A Task passes the Priority as `intake.priority`. The start's `next` adds the issue to the Project (record it with `record_resource_ids`, [Project item IDs](#project-item-ids)), sets Priority, Status, and Phase, and checks blockers.

When `get_me` is unavailable or fails, start without an assignee and report that the GitHub registration needs the `context` toolset. When the create's outcome is uncertain, read [recovery](../recovery.md#uncertain-tracker-creation).

## Project item IDs

- The `add_project_item` response's `id` is the GraphQL node ID (`PVTI_…`); its numeric Project item ID is `item_id`. Never pass `id` as `item_id`.
- Every other Project item response returns the numeric ID in `id`.
- Project writes address the item by issue (`item_owner`, `item_repo`, `issue_number`) and need no item ID.

