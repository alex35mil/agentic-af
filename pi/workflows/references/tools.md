# Workflow tool catalog

Workflow operations are native deferred tools. In Codemode, find one with `searchTools()` and read its input schema with `describeTool()` before the first call ([core tool calls](./core.md#tool-calls)). Tools are grouped under `workflows_<group>` namespaces, for example `workflows_initialization` and `workflows_pull_requests`.

**Discovery:**

- Discovering a tool grants no approval. Calls still go through validation, permission hooks, scoped rules, editor review, and cancellation.
- Coding tools stay directly available. Transitions, reload, and resume keep discovery on demand rather than loading the whole catalog.

**Codemode and permissions:**

- The permissions-decorated Codemode is required. An explicit tool allowlist or Codemode exclusion still wins; use `--tools +codemode` or a suitable allowlist when workflows are wanted.
- The package never rewrites user settings or exposes all workflows as a fallback.
- Reviewer subprocesses keep their own read-only tool set.

**Input conventions:**

- Each tool takes only its own operation's fields; no `action`, `operation`, entity, or provider selector.
- Optional fact fields may be omitted only when they were read and found empty. GitHub Phase takes the provider reads as evidence instead ([Phase](./phase.md#fresh-native-facts)).

## Initialization

| Work | Before creating the tracker object                                          | Initialize                                                        |
| ---- | --------------------------------------------------------------------------- | ----------------------------------------------------------------- |
| Epic | `preflight_epic`                                                            | `init_github_epic` or `init_linear_epic`, with the tracker object |
| Task | `preflight_task`, for standalone work; an Epic Task adopts its queued issue | `init_task`, with the issue's tracker reads                       |

- The tracker decides a Task's parent. `route_task`, `init_task`, `check_task_parent`, and `restore_task` take the issue's reads (GitHub `issue_read` `get` and `get_parent`; Linear `get_issue`; plus the parent's read and its published-plan reads when asked) and derive the parent from them. None takes a parent as input. All read local artifacts and the given evidence only.
- `route_task` decides how a `/task` request starts, from a Task path, an issue's reads and Status, or new work.
- `check_task_parent` runs on every Task resume and stops a Task whose tracker parent changed.
- `restore_task` recreates a Task started in another clone from its reads, its published plan, and its pushed branch.
- Preflight runs the local checks and changes nothing.
- `init_local_task` starts a standalone Task with no tracker item ([local Task](../skills/task/SKILL.md#local-task)). It needs no tracker.
- `restore_epic` recreates a missing local Epic from its tracker read and published plan; `restore_epic_plan_source` returns an existing Epic's published plan as source without writing ([Epic restore](./epic.md#restore-an-epic)).
- `accept_plan_tasks` saves a parent's reviewed branch relation and Task list as accepted after the user accepts them, and creates its umbrella branch under `umbrella`; a Task accepting its first subtasks becomes a parent Task ([accepted Task list](./plan-tasks.md#accepted-task-list), [parent Tasks](./deliverable/parent-task.md)).
- `reconcile_plan_task_issues` reconciles a parent's accepted Tasks (an Epic's, or a parent Task's subtasks) with fresh child-issue facts into native steps, `record_plan_task_issue` tags a Task with its issue's marker, `order_linear_plan_task_issues` puts a Linear parent's issues in plan order, and `sync_plan_task_blockers` writes the plan's `**Blocked by:**` graph as relations between its Tasks ([plan Tasks](./plan-tasks.md#task-issue-processing)).
- `preflight_task_conversion`, `convert_github_task_to_epic`, and `convert_linear_task_to_epic` turn a started standalone Task that hasn't been implemented into an Epic; `preflight_issue_conversion` and `convert_linear_issue_to_epic` do the same for a queued issue. `prepare_linear_issue_retirement` returns the calls that cancel the Linear issue a Project replaced ([Epic conversion](./deliverable/epic-conversion.md)).
- `inspect_task_design` compares a started Task's issue body with the design it last synced from, and `record_task_design` records the current one ([Task designs](./plan-tasks.md#task-designs)).

## Integration context and state

| Purpose                                                      | Tool                                                             |
| ------------------------------------------------------------ | ---------------------------------------------------------------- |
| Inspect configuration (current or workflow source)           | `inspect_integrations`                                           |
| Prepare Backlog or Todo intake                               | `inspect_queue_intake`                                           |
| Prepare adoption of selected work                            | `inspect_adoption`                                               |
| Set up the board for a new entity, or resume one             | `initialize_integration`, `resume_integration`                   |
| Prepare plan publication                                     | `prepare_integration_projection`                                 |
| Prepare PR submission                                        | `prepare_integration_pull_request`                               |
| Prepare shipping; validate PR merge evidence                 | `prepare_integration_shipping`, `prepare_integration_merge`      |
| Prepare a lifecycle, Priority, or hierarchy change           | `prepare_tracker_mutation`                                       |
| Prepare an item's label change                               | `prepare_label_mutation`                                         |
| Decide whether a Task waits for approval at a gate           | `inspect_gate`                                                   |
| Check whether a finished workflow ends with session analysis | `inspect_session_analysis`                                       |
| Set or clear native Phase                                    | `prepare_github_phase_mutation`, `prepare_linear_phase_mutation` |

Context tools return configuration, addressing, evidence requirements, or native call arguments. They never call providers or grant approval.

## Blocked-by relations

`read_blockers`, `read_blocked_items`, `add_blocker`, and `remove_blocker` read and write native tracker relations between work items, addressed by tracker reference ([blocked-by relations](./integrations/shared.md#blocked-by-relations)). The official MCP servers have no dependency methods, so these call the tracker's API directly with the registered server's credential. Writes read first, so a rerun is safe.

## Resource identity and publication

- **PR creation:** `begin_resource_creation` takes a fresh tracker issue read for the title, saves the PR intent, and returns the PR create call, then `record_resource_creation` takes that call's evidence.
- **Resource IDs:** `resolve_resource_ids`, `record_resource_ids`, `invalidate_resource_ids`, and `select_pull_request_resource` for an approved choice of existing PR. `find_pull_request` finds a PR whose IDs are missing ([recovery](./integrations/recovery.md#uncertain-pr-operations)).
- **Plans:**
    - `prepare_tracker_publication`, and `prepare_tracker_publication_update` when it returns `reads-required`: always for a published plan, any entity and provider;
    - `record_tracker_publication` for a first creation, a plan update, and its note ([plan-update notes](./integrations/shared.md#plan-update-notes));
    - `recover_tracker_publication` for pending or uncertain identity, or a pending note ([recovery](./integrations/recovery.md)).
- **Bodies:** `render_provider_body`, `verify_artifact_projection`.

None of these turn identity, lifecycle, or merge facts into cache. They call providers only to pin a first GitHub plan comment and, when a PR is recorded, to link it to its issue or find it.

## Setup, review, and delivery

- **Setup:** `inspect_project_setup`, `prepare_artifacts`, `configure_mcp`, `configure_project`, `inspect_permissions`, `configure_permissions`, `inspect_linear_workspace`, `render_incoming_pr_intake`.
- **GitHub provisioning:** `inspect_github_repository_setup`, `inspect_github_project_setup`, `inspect_github_project`, `preview_github_project_setup`, `apply_github_project_setup`. Preview and apply keep the full specification, approval hash, and credential isolation.
- **Linear statuses:** `preview_linear_status_setup`, `apply_linear_status_setup`. Apply takes the approved `planHash` and only creates statuses.
- **Label catalog:** `inspect_label_setup`, `preview_label_setup`, `apply_label_setup`, for both trackers.
- **Standalone review:** `review` reviews uncommitted work, a commit, a range, a branch, or paths, with optional stated requirements. It needs no entity, tracker, or forge, and saves nothing ([review](./review.md#standalone-review)).
- **Reviews:** `review_epic`, `review_task`, and `record_review_response`. The review tool chooses between a review and a verification pass ([review](./review.md)). The reviewer uses an explicit model override or the configured startup default, not the current session's model, and loads only the selected Claude Code extension with rules and permissions.
    - Task reviews, and parent reviews for an umbrella branch, also have `conflict-plan` and `conflict-merge` categories for [conflict resolution](./deliverable/conflicts.md). A parent with an umbrella branch also has a `final` round before it ships ([umbrella branches](./umbrella.md#shipping)).
    - Epic and Task reviewers read files with `read`, `grep`, `find`, and `ls`, and Git with the read-only `git_read`. They run headless under your permission settings, so with `default_mode = "ask"` those tools must be allowed. Incoming-PR reviewers get file reads only.
- **Delivery:** PR creation, shipping, cleanup, and user review work on a delivered branch: a Task's branch into its target, the current part of a Task that ships in parts into the Task's base, or a parent's umbrella branch into its base. A parent without one has none, and a Task between parts has none; they refuse both.
- **Delivery cleanup:** `cleanup_delivery_branch` takes the merged PR read as `evidence`. It doesn't establish Done or authorize cleanup outside the shipping gates. It refuses a part.
- **Parts:** `mark_task_in_parts` marks a Task as shipping in parts before its first PR. `record_task_part` records a merged part and `drop_task_part` a closed one, each from the PR read; `discard_task_part` discards a part branch with no PR; `start_next_task_part` starts the next part.
- **Conflict resolution comment:** `prepare_merge_resolution_comment` returns the PR comment call that records a pushed conflict resolution.
- **Umbrella branches:** `sync_umbrella_branch` brings a parent's umbrella branch up to date with `origin`, or creates it from there, and `push_umbrella_branch` pushes it with its upstream ([umbrella branches](./umbrella.md)).
- **User review:** `begin_user_review` puts a delivered branch's diff in the worktree for the user, and `end_user_review` returns to the branch ([user review](./deliverable/user-review.md)).

## Incoming PRs

- **Context and merge:** `inspect_incoming_pr_context`, `plan_incoming_pr_merge`.
- **Board:** `plan_incoming_pr_intake`, `plan_incoming_pr_review`, `plan_incoming_pr_shipping`, `plan_incoming_pr_cancellation`. They return scoped native calls without running them.
- **Review:** `review_pull_request`, `record_pull_request_review_response`.
- **Checkout:**
    - `prepare_incoming_pr_checkout`, `checkout_incoming_pr`, `inspect_incoming_pr_checkout`, `begin_incoming_pr_fixes`;
    - `release_incoming_pr_configuration`, `hold_incoming_pr_configuration`;
    - `observe_incoming_pr_target`, `rebase_incoming_pr`, `continue_incoming_pr_rebase`, `publish_incoming_pr_rebase`;
    - `commit_incoming_pr_fixes`, `publish_incoming_pr_fixes`, `restore_incoming_pr_checkout`, `cleanup_incoming_pr_checkout`.

    The incoming context's `safety.checkout.tools` map supplies these names. Checkout, execution, Git writes, publication, and merge each keep their own approval; keep these tools outside PR skill-derived allow rules.
