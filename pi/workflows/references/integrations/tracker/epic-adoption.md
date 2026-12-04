# Adopt an Epic

Read this when an Epic adopts an explicitly selected Backlog or Todo item, under the explicit-selection approval in [intake](../../intake.md#values). A Task adopts through `start_task`, which runs these checks in code.

## GitHub

1. Call `inspect_adoption` with `entity: "epic"`. Read the issue (title, description, URL, labels, issue-scoped Priority) and every discussion page.
2. Find its Project item with one `list_project_items` read, requesting only Status and Priority, filtered by `repo:<owner>/<repo> is:issue #<N>`. When that returns nothing, page through the unfiltered list before concluding the issue isn't in the Project.
3. Check: the repository and number, the numeric Project-item ID, Status Backlog or Todo, and Priority a configured value or `not set`. The wrong repository or Project, another Status, ambiguity, or denied access stops adoption.
4. Call `init_github_epic` with the issue number, URL, and Project-item ID as `object`.
5. **Board setup:** call `get_me` and set its login as the only assignee with one `issue_write` update; call `set_activity` with `planning`; read the issue's labels and call `prepare_label_mutation` with the groups you derived ([labels](../shared.md#labels)).

A single `kind` group label becomes the Kind unless the user changes it. After initialization, workflow metadata owns Kind.

## Linear

1. Read the Project and require the configured team, a configured Project queue state, and native Priority.
2. Read its discussion with registered `list_comments` and the Project UUID as `projectId`, following cursors until `hasNextPage: false`.
3. Call `inspect_adoption`, then `init_linear_epic` with the Project UUID, URL, and creation time as `object`.
4. **Board setup:** set `me` as the Project lead, call `set_activity` with `planning` and the label facts, then `prepare_label_mutation` with the derived groups and that result's label IDs as its applied IDs ([labels](../shared.md#labels)); save the returned set in one write, so Planning survives.
