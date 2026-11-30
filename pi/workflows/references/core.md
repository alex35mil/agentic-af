# Core workflow rules

These rules apply to every workflow.

## Reading instructions

- Read every file listed under a skill's `## Read first` before starting.
- Read any other linked file only when its step or situation is reached: "When <situation>, read <link>."
- Only skills have a `## Read first` section. References never chain up-front reads.
- When you need to find a workflow tool by purpose, read the [tool catalog](./tools.md).

## Tool calls

- **Discovery.** Workflow operations are deferred tools. Before the first call to a workflow tool in a session, call `describeTool()` for its exact input schema. When a call fails validation, correct the input from the error. Don't guess the shape again.
- **Evidence.** Tools that consume provider results take `evidence: { tool, arguments, response }`: the registered tool name, the exact arguments, and the actual response, unmodified.
- **Proportional checks.** Run cheap local checks freely, and batch independent ones in Codemode. Once scope and approval are settled, call remote operations directly and let them validate. Add a costly preflight only when it prevents concrete harm that handling the operation's error cannot, such as a wrong target, unauthorized side effects, or irreversible loss.
- **Ordering.** A step that writes workflow metadata or an artifact finishes before the next step that depends on it. For example, `begin_resource_creation` finishes before the PR create that depends on it, and a final review starts only after its `result.md` write finishes.
- **Prepare-then-run tools.** Some prepare tools save state before returning a mutation, notably the first `prepare_tracker_publication` call. Run the returned mutation in the same step, and never call such a tool again just to look at its output.

## MCP boundary

Call providers only through the configured registered MCP tools, under normal permissions. Never replace a denied or failed MCP call with HTTP, `gh`, another client, or a provider SDK. A failure in one integration role (tracker or forge) never changes the other.

## Outcomes and recovery

- **Clear success.** Trust a clear provider success. Don't re-read merely to confirm it or to populate a cache.
- **Uncertain or partial outcome.** Read the exact provider state first. Continue from what is confirmed applied, retry only what is confirmed not applied, and report ambiguity. Never blindly repeat a non-idempotent create.
- **Failure.** Preserve work, stop dependent steps, continue only independent work, and report the actual error, confirmed outcomes, and blocker. Never bypass a denial or change the approved operation.
- **Rare recovery procedures.** When a publication or creation outcome is uncertain, read [recovery](./integrations/recovery.md).

## Working with the user

Ask the user only for clarifications and decisions. Do everything else and report it in one line; they can object or interrupt at any time.

- **Chat decisions are final.** Record one where it belongs and act on it. Never ask again when it lands in a plan, an Epic, or a publication.
- **Name work by what it is.** In chat and in writing, name issues, Epics, Tasks, and PRs by what they are, with the reference in parentheses: "ship the fnox credential proxy (#229)", not "ship #229".

## Approvals

- An approval covers only the operations it names. Commit, push, PR creation, merge, branch deletion, and worktree operations each need approval unless an approved set includes them: "submit", "ship it", or accepting an `umbrella` plan (pushing its new branch).
- Sending or editing a message to people (an issue, PR, review, or Linear comment, body, description, document, or status update) needs approval of its text and destination. When sending one, read [sending messages](./communication.md#sending-messages).
- Workflow publications need no approval: the intake item, the plan and its update notes, Task designs, the PR body rendered from the result, and part comments.
- Discovering a tool, preparing arguments, or a passing review grants no approval.
- Precedence: the user's current instructions, `.piton/policies.md`, context files (`AGENTS.md`), these workflow files.
