# Recovery after uncertain outcomes

Read this only when a provider outcome is uncertain or partial, or a tool returns `recovery-required`. The general rule is in [core](../core.md#outcomes-and-recovery). This file owns the specific procedures.

## Pending plan publication

With `publish_plan`, call it again: it asks for these reads itself and returns the create, nothing to run, or a stop. The rest of this section is for the separate publication tools.

The first `prepare_tracker_publication` call for an unpublished plan saves pending state before returning its non-idempotent create: a token on GitHub, the sent plan's fingerprint on Linear. Any later call returns `recovery-required` instead of another create, labelled with `safeguard` as the intended response. Run its `lookups` as returned. Recovery then reads the provider and decides from what it finds; never create a replacement on your own.

Call `recover_tracker_publication` with the `source` and the complete reads below:

- **One matching publication:** the create landed. The tool records it as published.
- **None, after a complete read:** the create never landed. The tool returns a create for the given source. Run it and record it as usual. GitHub keeps the saved token, so a late copy of the earlier create shows up as a second match.
- **Anything else:** stop for maintainer direction.

Still run every prepared mutation in the same step and never call prepare just to look at its output; recovery costs extra reads.

### GitHub comment

1. Read every page of the bound issue's comments with the registered `issue_read` `get_comments`. Number every page after the first, use one consistent `perPage` (1–100), and continue until a short or empty page.
2. Call `recover_tracker_publication` with all pages.
3. Only one comment containing the saved marker establishes identity. For a pending plan, no match returns the create; duplicate matches, a missing published comment, or conflicting identity stop for maintainer direction.
4. The tool returns the identified comment body; use it to compare an uncertain update.

### Linear document

1. Call `recover_tracker_publication` with `pages` in this order: the exact bound parent read, then every registered `list_documents` page, then any full `get_document` reads the tool requests.
2. Use the prepared listing arguments (explicit fields and limit, `createdAt` order, archived included). Follow cursors until `hasNextPage: false`.
3. Epic listings use the exact Project filter. Issue listings have no issue filter, so scan the complete accessible listing. Never narrow by title, query, or team as a substitute.
4. Listings truncate content. A `recovery-read-required` result (distinct from the pending publication's `recovery-required`) returns full-read lookups for every document titled Plan on the bound parent. Run them and resubmit all prior evidence plus those reads.
5. The parent has no Plan document before its first publication. For a pending plan, no Plan document returns the create; one whose content matches the saved fingerprint is recorded. For a published plan, the one Plan document must have the saved ID and URL.
6. Anything else stops without another create: a Plan document that doesn't match, several, an archived one, missing parent or content, errors, or incomplete pages.
7. Compare an uncertain update against full `get_document` content, never against list or create previews.

## Uncertain updates

For a published comment, document, or PR body, read the exact saved body and compare it with the complete intended content. Retry only confirmed non-application.

A `parts-update` saves nothing, so publish the plan again: `prepare_tracker_publication_update` returns `unchanged` when it landed, and the same update otherwise.

## Pending plan-update note

A [plan-update note](../planning.md#plan-update-notes) carries an opaque token: a hidden marker on GitHub, the plan link's query on Linear. Its saved state decides recovery:

- **Uncertain plan update:** call `prepare_tracker_publication`, run the calls in its `lookups`, and pass them as `reads` to `prepare_tracker_publication_update` with the same source and `announcement`. When the update landed, it returns the saved note to post. Otherwise it prepares the update again.
- **Uncertain note:** `prepare_tracker_publication` returns `recovery-required` with the comment reads in `lookups`. Read every page, GitHub `issue_read` `get_comments` or Linear `list_comments` with cursors until `hasNextPage: false`, and pass them to `recover_tracker_publication`. One match is recorded; none returns the same comment to post; several stop for the maintainer.

## Uncertain tracker creation

A returned error can follow creation or partial application. Nothing local exists yet, so the intake is the only record.

- **GitHub:** list the configured repository's issues with registered `list_issues`, since just before the create attempt and newest first, with complete pagination. Compare titles locally and require exactly one exact match with the required relationship. Don't use `search_issues`: its free-text matching can return an empty result for issues that exist.
- **Linear:** search the exact intake title or name, configured team, and exact Project relationship, or none for a standalone Task.

Initialize from the object when exactly one is confirmed. Retry the create only after confirmed absence. Never add markers, choose the first result, or create a replacement on ambiguous or denied evidence.

## Uncertain PR operations

- **Creation:** the first PR create is non-idempotent. After an uncertain result, or when intent exists without IDs, call `submit_task` again. It lists the PRs on the intent's head and target, then returns the same create when there are none, the found PR's record when one matches, or a stop naming the others; report a stop to the user. Without `submit_task` (an Epic), call `find_pull_request` and record a `found` open PR from its `pull_request_read` `get` with `record_resource_ids`. Never create a replacement on your own.
- **Merge:** reconcile an uncertain merge through an exact PR get before retrying. Never merge twice to repair a board or cleanup failure.

## Queue intake

Queued Backlog or Todo work has no saved recovery state. Read provider state, continue from confirmed presence, and retry only after confirmed absence.
