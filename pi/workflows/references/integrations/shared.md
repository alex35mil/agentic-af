# Integration roles

A project has two optional integration roles:

- **tracker** (GitHub or Linear): work items, Backlog and Todo queues, lifecycle, Priority, hierarchy, and plan publication. Its object is the entity's identity.
- **forge** (GitHub): pull requests.

Local artifacts stay authoritative for everything else. Lifecycle, Priority, and Phase live only on the tracker, read fresh; nothing local replaces them.

## When a role is off

A role is off when its table is missing, or set to `provider = "none"` ([setup](../setup.md#integration-configuration)). Every context reports each role as `enabled` or `disabled` with the reason.

- **Steps that need an off role refuse** and name the role and why. Report it in one line and continue with the steps that don't need it. Never work around a refusal.
- **Tracker off:** no tracker item, board, Phase, labels, gates, or plan publication. Start standalone Tasks with `init_local_task` ([local Task](../../skills/task/SKILL.md#local-task)). Epics and planned Tasks need the tracker: say so and stop.
- **Forge off:** stop after the local commits. Submission and shipping need the forge.
- **A local Task** has no tracker item, so it treats the tracker as off even when one is configured.
- Reviews, verification, commits, and the standalone `review` need neither role.
- A configured role isn't proof its provider tools are available.

## Context tools

They read local configuration and entity state and never call providers. Each returns only what its operation uses; only `inspect_integrations` returns the full configuration, label definitions included.

- `target: "current"` covers ordinary work. `target: "workflow"` is only for workflow-problem reports through Todo and for [session analysis](../session-analysis.md); when reporting, read [queue](../queue.md#prepare-a-workflow-report).
- The returned local `projectRoot` is never report content.
- Evidence is the actual decoded provider object or the complete native MCP result; the MCP layer extracts it and rejects errors or ambiguous results.

**Resource IDs** (`resource-ids.json`) cache provider IDs under an exact scope, never lifecycle, Priority, labels, bodies, or merge state. When IDs are missing or proved stale, investigate through the configured tools and record the actual read with `record_resource_ids`; `invalidate_resource_ids` removes only IDs the provider proved stale. Never read just to fill the cache.

## Initialize an Epic

The tracker object comes first; the local entity is named from it. A Task starts with `start_task` (adopted) or by its tracker reference's new-work steps.

1. **Preflight new work** with `preflight_epic` and the approved values; it returns the labels to create with and changes nothing.
2. **Get the object:** create it as the [GitHub](./tracker/github.md#new-work) or [Linear](./tracker/linear.md#new-work) reference describes, with no search first, or use the explicitly selected one after its adoption checks.
3. **Initialize** with `init_github_epic` or `init_linear_epic`, with the object's identity as `object`.
4. **Board setup:** as the tracker reference describes. Whoever starts the work owns it: assign the authenticated user once and trust a clear success; queue intake and Task issue processing assign nobody.

**When something fails:**

- **Uncertain create:** before any new create, look up the exact approved title on the tracker ([recovery](./recovery.md#uncertain-tracker-creation)). One match continues at step 3; none allows a retry; several stop for the user.
- **Initialization fails after a clear create:** never create again. Report the object and the failure, fix the cause, and initialize again with the same object.
- **Board setup incomplete on resume:** read fresh membership, Status, Priority, and Phase, and apply what's missing. When Priority is unset, ask the user.

## Provider bodies

- The artifact owns the content; code adds the attribution footer.
- Discussion, feedback, screenshots, logs, and supporting links go in separate comments. Requirements and agreed decisions go in the artifact.
- Before adopting queued work, and whenever reconciling requirements, read the object's full discussion through registered tools, with complete pagination. Contributor comments don't authorize scope changes on their own.
- An Epic publishes `epic.md` with `prepare_integration_projection`, then `prepare_tracker_publication`, running its returned call at once and recording it with `record_tracker_publication`; a published plan returns `reads-required`: run its `lookups` and call `prepare_tracker_publication_update` with them and a [plan-update note](../planning.md#plan-update-notes) as `announcement.summary`.
- Publish the complete source; never summarize it or hand-edit rendered output. An incompatible source fails locally: fix the source.
- Trust a clear provider success without an echo or confirmation read. An uncertain update or a pending create: read [recovery](./recovery.md#pending-plan-publication).

### Attribution

- Code signs AI-assisted communication sent through the official GitHub and Linear MCP registrations. Never add a signature yourself, and keep signatures out of repository artifacts.
- When relaying a complete user-written message unchanged, set `__pi_authorship: "user-verbatim"`; code keeps the text byte-for-byte. Anything you compose, reword, or wrap uses the default `ai-assisted`.
- Edits need the complete text; signing never makes hidden provider calls.

## Blocked-by relations

Any work item can be blocked by others. The relation lives on the tracker; a blocked item keeps its lifecycle.

- An open blocker is one that isn't Done or Canceled, read fresh. The blocker tools decide this; never judge it from a title or an old read.
- **Recording:** when work needs other work first, call `add_blocker` on the blocked item and report it in one line.
- **Start and resume:** `initialize_integration` and `resume_integration` return a `blockers` step. When `read_blockers` returns `blocked`, name each open blocker and ask whether to continue anyway; the answer holds for this run only.
- **Unblocking:** shipping, and completing a parent, return a `read_blocked_items` step after Done: list the `unblocked` items in the report.
- **Removing:** call `remove_blocker` only when the user asks. A parent's own Task relations follow its accepted graph ([Task issue processing](../plan-tasks.md#task-issue-processing)). When other work is canceled, list what it blocks with `read_blocked_items` and remove those relations only if the user confirms.
- **Linear:** issues relate only to issues and Projects only to Projects.

## Changing values

- Status and Phase: `set_activity`, or `prepare_lifecycle_mutation` for a lifecycle outside In Progress. Priority: `prepare_priority_mutation`. Run what they return unchanged.
- A user's request to assign an issue or set a Project lead is an ordinary update; resume never reads or repairs assignees.

## Labels

- **Applying:** on GitHub, pass the issue's label names as `prepare_label_mutation`'s current facts and apply its set as one `issue_write` update. On Linear, pass the label catalog and applied IDs, and save the full ID set with `save_project` or `save_issue`; when Phase changes in the same step, pass the Phase result's set as the applied IDs and save the one combined set.
- Label groups live in `labels.groups`; each value maps to one tracker label, and the group's cardinality limits how many an item carries.
- The `kind` value always comes from the item's Kind. `gate` values are the user's: keep them as the item has them. A Task that becomes an Epic loses the gates that don't apply to Epics, such as `plan`.
- Existing work changes labels only through `prepare_label_mutation`, which returns the complete set; apply it only when `changed`. A selection names only the groups it sets, never `kind`; `[]` clears a group. On a Kind change, call it without a selection.
- An `invalid` result names the group and the problem: report it and ask; never fix a value on your own.
- Mention the `unknown` labels it returns and suggest `/project-setup`. Runtime never creates, edits, or removes catalog labels.
