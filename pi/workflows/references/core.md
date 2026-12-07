# Core workflow rules

These rules apply to every workflow.

## Reading instructions

Read every file a skill lists under `## Read first` before starting. Read any other linked file only when its situation comes up. To find a workflow tool by purpose, read the [tool catalog](./tools.md).

## Tool calls

- **Discovery.** Before the first call to a deferred workflow tool, call `describeTool()` for its input schema; a tool the `codemode` description lists needs none. When a call fails validation, correct the input from the error.
- **Evidence.** Tools that take provider results take `evidence: { tool, arguments, response }`: the registered tool name, the exact arguments, and the actual response, unmodified.
- **Step tools.** Run a `ready` reply's `next` in order in one script, each `record` right after its call (and any `mutation` it returns, recorded too), stopping at the first failure. On `readRequired`, call again with every read so far under its `as` key (an array when it says `list`), plus what `also` names. Run the reply you got; never call a step again just to see it. A retry checks the provider first.
- **Proportional checks.** Run cheap local checks freely, batched in Codemode. Once scope and approval are settled, call remote operations directly and let them validate. Add a costly preflight only when it prevents concrete harm that handling the error can't.
- **Ordering.** A step that writes metadata or an artifact finishes before the step that depends on it, such as `result.md` before a final review.

## MCP boundary

Call providers only through the configured registered MCP tools, under normal permissions. Never replace a denied or failed MCP call with HTTP, `gh`, another client, or a provider SDK. A failure in one role (tracker or forge) never changes the other.

## Outcomes and recovery

- **Clear success.** Trust it. Don't re-read merely to confirm it or to fill a cache.
- **Uncertain or partial outcome.** Read the provider state first. Continue from what is confirmed applied, retry only what is confirmed not applied, and report ambiguity. Never blindly repeat a non-idempotent create; when a publication or creation outcome is uncertain, read [recovery](./integrations/recovery.md).
- **Failure.** Preserve work, stop dependent steps, continue only independent work, and report the error, what's confirmed, and the blocker. Never bypass a denial or change the approved operation.

## Working with the user

Ask the user only for clarifications and decisions. Do everything else and report it in one line; they can object or interrupt at any time.

- **Chat decisions are final.** Record one where it belongs and act on it. Never ask again once it's in a plan, an Epic, or a publication.
- **Name work by what it is,** with the reference in parentheses: "ship the fnox credential proxy (#229)", not "ship #229".

## Approvals

- An approval covers only the operations it names. Commit, push, PR creation, merge, branch deletion, and worktree operations each need approval unless an approved set includes them: "submit", "ship it", or accepting an `umbrella` plan (pushing its new branch).
- Sending or editing a message to people (an issue, PR, review, or Linear comment, body, description, document, or status update) needs approval of its text and destination. When sending one, read [sending messages](./communication.md#sending-messages).
- Workflow publications need no approval: the intake item, the plan and its update notes, Task designs, the PR body rendered from the result, and part comments.
- Discovering a tool, preparing arguments, or a passing review grants no approval.
- Precedence: the user's current instructions, `.piton/policies.md`, context files (`AGENTS.md`), these workflow files.
