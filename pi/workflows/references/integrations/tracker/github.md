# GitHub tracker

GitHub issues in the configured Project, through the configured registered tools. Never enumerate unrelated provider metadata.

## New work

After [intake](../../intake.md) and preflight (`preflight_task` or `preflight_epic`):

1. Call registered `get_me` once; its `login` is the authenticated user.
2. Create the issue with one registered `issue_write` create: the intake title and Request, the labels preflight returned, issue-scoped Priority, and that login as the only assignee. No duplicate, label, or option preflight. The returned URL ends in the issue's number.
3. Initialize: an Epic passes the number and URL to `init_github_epic` as `object`; a Task reads the new issue with `get` and `get_parent` and passes them to `init_task`.
4. **Board setup:** call `initialize_integration` with `entityDir`. Add the issue to the configured Project with `add_project_item` and record that evidence with `record_resource_ids` ([Project item IDs](#project-item-ids)). Set Priority with `prepare_priority_mutation` and `set_activity` with `planning`, and run what they return. Then run the `blockers` step `initialize_integration` returned.

When `get_me` is unavailable or fails, start without an assignee and report that the GitHub registration needs the `context` toolset. When the create's outcome is uncertain, read [recovery](../recovery.md#uncertain-tracker-creation).

## Project item IDs

- The `add_project_item` response's `id` is the GraphQL node ID (`PVTI_…`); its numeric Project item ID is `item_id`. Never pass `id` as `item_id`.
- Every other Project item response returns the numeric ID in `id`.
- Project writes address the item by issue (`item_owner`, `item_repo`, `issue_number`) and need no item ID.

