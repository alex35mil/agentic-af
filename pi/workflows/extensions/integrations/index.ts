import * as path from "node:path"

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent"
import { type Static, Type } from "typebox"
import { compile, parse } from "../../../extensions/__lib/schema.js"
import { workflowTools } from "../__lib/tools.js"

import * as project from "../../../extensions/__lib/project.js"
import { getMcpToolName, observeMcpTools, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import { acceptPlanTasks } from "../__lib/plan-task-acceptance.js"
import {
    type EntityStatus,
    planParts,
    prDelivery,
    readEntity,
    readEntityStatus,
    requireDelivery,
    resolveEntityDirectory,
    startEntity,
} from "../__lib/entity.js"
import { partsDoneRefusal } from "../__lib/parts.js"
import { type EntityTracker, requireTrackerItem } from "./records.js"
import type { PlanComment } from "./publication/plan-comment.js"
import type { PlanDocument } from "./publication/plan-document.js"
import {
    forgeAddress,
    loadIntegrationRoles,
    requireForge,
    requireTracker,
    type Role,
    roleAddress,
    roleContext,
    trackerAddress,
    type TrackerConfig,
} from "./config.js"
import { GateSchema, labelItemType, type WorkflowKind } from "./labels/labels.js"
import {
    LabelFactsSchema,
    LabelSelectionFailure,
    LabelSelectionSchema,
    labelGroupSummary,
    type LabelFacts,
    type LabelSelection,
    linearLabelFacts,
    planGitHubLabelUpdate,
    planLinearLabelUpdate,
    selectedLabelNames,
} from "./labels/selection.js"
import { type LifecycleState, LifecycleStateSchema, projectedPhase } from "../__lib/domain.js"
import { reportItemState } from "./kept-state.js"
import {
    type NativePhaseFacts,
    NativePhaseFactsSchema,
    LinearPhaseInputSchema,
    LinearPhaseInputValidator,
    linearPhaseFacts,
    linearPhaseGroup,
    phaseSummary,
    planPhaseMutation,
    type TargetPhase,
    TargetPhaseSchema,
    targetPhase,
} from "./phase.js"
import { GitHubPhaseInputSchema, GitHubPhaseInputValidator, githubPhaseFacts } from "./tracker/github/phase-evidence.js"
import { type McpToolResolver, planLifecycleMutation, planPriorityMutation, trackerItem } from "./tracker-fields.js"
import { gateOutcome } from "./gate.js"
import {
    LinearIssueRetirementSchema,
    LinearIssueRetirementValidator,
    prepareLinearIssueRetirement,
} from "./issue-retirement.js"
import {
    assertArtifactPersistencePrepared,
    assertWorkerArtifactsLinked,
    developmentCheckout,
    loadSessionAnalysis,
} from "../__lib/project-config.js"
import * as Git from "../../../extensions/__lib/git.js"
import { assertEntityForge, assertEntityTracker } from "./policy.js"
import { pullRequestIssueReference } from "./forge/github/issue-link.js"
import { renderProviderBody, verifyMarkdownProjection } from "./publication/projection.js"
import { renderEntityProviderBody } from "./publication/provider-body.js"
import { publishPlan, PublishPlanSchema, PublishPlanValidator } from "./publication/publish-plan.js"
import { setActivity, SetActivitySchema, SetActivityValidator } from "./activity.js"
import { processPlanTasks, ProcessPlanTasksSchema, ProcessPlanTasksValidator } from "./plan-tasks/process.js"
import { isResourceIdsKind, OperationResourceIdsMemo, readCachedResourceIds } from "./resource-ids/resource-ids.js"
import { shippingReadDecision, resolveResourceIdsContext } from "./resource-ids/operations.js"
import type { GitHubMergeDecision } from "./forge/github/merge.js"
import { EvidenceSchema, registerResourceIds } from "./resource-ids/tool.js"
import { registerWorkflowPublication } from "./publication/signature-mcp.js"
import { registerTrackerPublication } from "./publication/tracker-publication.js"
import { registerWorkflowContext } from "./workflow-context.js"
import { inspectTaskDesign, recordTaskDesign, TaskDesignSchema, TaskDesignValidator } from "./plan-tasks/task-design.js"
import {
    addBlocker,
    blockerStep,
    BlockerRelationSchema,
    BlockerRelationValidator,
    readBlockedItems,
    ReadBlockedItemsSchema,
    ReadBlockedItemsValidator,
    readBlockers,
    ReadBlockersSchema,
    ReadBlockersValidator,
    removeBlocker,
} from "./blockers/index.js"
import {
    orderLinearPlanTaskIssues,
    OrderLinearPlanTaskIssuesSchema,
    OrderLinearPlanTaskIssuesValidator,
    reconcilePlanTaskIssues,
    ReconcilePlanTaskIssuesSchema,
    ReconcilePlanTaskIssuesValidator,
    recordPlanTaskIssue,
    RecordPlanTaskIssueSchema,
    RecordPlanTaskIssueValidator,
} from "./plan-tasks/issues.js"
import {
    syncPlanTaskBlockers,
    SyncPlanTaskBlockersSchema,
    SyncPlanTaskBlockersValidator,
} from "./plan-tasks/blockers.js"
import { incomingPullRequestContext } from "./forge/github/incoming-pr-context.js"
import {
    IncomingMergeContextSchema,
    incomingMergeContext,
    type IncomingMergeContextInput,
} from "./forge/github/incoming-pr-merge.js"
import {
    IncomingProjectContextSchema,
    incomingProjectContext,
    type IncomingProjectContextInput,
} from "./forge/github/incoming-pr-project.js"

const ProjectionVerificationSchema = Type.Object(
    {
        expected: Type.String(),
        actual: Type.String(),
    },
    { additionalProperties: false },
)
const ProjectionVerificationValidator = compile(ProjectionVerificationSchema)

export const RenderProviderBodySchema = Type.Object(
    {
        entityDir: Type.Optional(
            Type.String({
                minLength: 1,
                description:
                    "The entity whose plan or result this is. Required for a tracker body; optional for a PR body, which then has no closing reference.",
            }),
        ),
        destination: Type.Enum(["tracker", "pullRequest"], { type: "string" }),
        source: Type.String(),
    },
    { additionalProperties: false },
)
export const RenderProviderBodyValidator = compile(RenderProviderBodySchema)

export const AcceptPlanTasksSchema = Type.Object(
    {
        entityDir: Type.String({
            minLength: 1,
            description: "The parent's directory: an Epic, or a Task whose plan.md lists `## Subtasks`",
        }),
    },
    { additionalProperties: false },
)
const AcceptPlanTasksValidator = compile(AcceptPlanTasksSchema)

export const InspectGateSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1, description: "The Task directory" }),
        gate: Type.Union([GateSchema], { description: "The stop point to check" }),
        current: LabelFactsSchema,
    },
    { additionalProperties: false },
)
const InspectGateValidator = compile(InspectGateSchema)

const ContextEntitySchema = Type.Enum(["epic", "task"], { type: "string" })
const ContextTargetSchema = Type.Enum(["current", "workflow"], { type: "string" })
export const IntegrationContextSchema = Type.Union([
    IncomingMergeContextSchema,
    IncomingProjectContextSchema,
    Type.Object(
        { operation: Type.Literal("incomingPullRequest"), reference: Type.String({ minLength: 1 }) },
        { additionalProperties: false },
    ),
    Type.Object({ operation: Type.Literal("inspect"), target: ContextTargetSchema }, { additionalProperties: false }),
    Type.Object(
        {
            operation: Type.Literal("queueIntake"),
            target: ContextTargetSchema,
            // `task` queues a standalone Task. An Epic's Tasks are never queued directly: accepted Epic plans
            // create their issues.
            entity: Type.Enum(["epic", "task"], {
                type: "string",
                description: "An Epic, or a standalone Task",
            }),
            priority: Type.String({ minLength: 1 }),
            kind: Type.Enum(["not set", "feature", "bugfix", "research", "refactor", "audit", "chore", "epic"], {
                type: "string",
                description: "Approved Kind, or not set. Applied as a label only when a `kind` label group covers it.",
            }),
            labels: Type.Optional(LabelSelectionSchema),
        },
        { additionalProperties: false },
    ),
    Type.Object({ operation: Type.Literal("adopt"), entity: ContextEntitySchema }, { additionalProperties: false }),
    Type.Object(
        {
            operation: Type.Literal("shippingMerge"),
            entityDir: Type.String({ minLength: 1 }),
            evidence: EvidenceSchema,
        },
        { additionalProperties: false },
    ),
    Type.Object(
        {
            operation: Type.Literal("lifecycleMutation"),
            entityDir: Type.String({ minLength: 1 }),
            lifecycle: Type.Union([LifecycleStateSchema], {
                description: "The lifecycle to set: its configured Status is written",
            }),
        },
        { additionalProperties: false },
    ),
    Type.Object(
        {
            operation: Type.Literal("priorityMutation"),
            entityDir: Type.String({ minLength: 1 }),
            priority: Type.String({
                minLength: 1,
                description: "A configured Priority value, or `not set` to clear it",
            }),
        },
        { additionalProperties: false },
    ),
    Type.Object(
        {
            operation: Type.Literal("labelMutation"),
            entityDir: Type.String({ minLength: 1 }),
            labels: Type.Optional(
                Type.Union([LabelSelectionSchema], {
                    description:
                        "The groups to change. Groups left out keep the item's labels; omit it entirely to change only the `kind` label, on a Kind change.",
                }),
            ),
            current: LabelFactsSchema,
        },
        { additionalProperties: false },
    ),
    Type.Object(
        {
            operation: Type.Literal("phaseMutation"),
            entityDir: Type.String({ minLength: 1 }),
            phase: TargetPhaseSchema,
            lifecycle: LifecycleStateSchema,
            native: NativePhaseFactsSchema,
        },
        { additionalProperties: false },
    ),
    Type.Object(
        {
            operation: Type.Enum(["initialize", "resume", "artifactProjection", "pullRequest", "shippingRead"], {
                type: "string",
            }),
            entityDir: Type.String({ minLength: 1 }),
        },
        { additionalProperties: false },
    ),
])
export const IntegrationContextValidator = compile(IntegrationContextSchema)

export type IntegrationContextInput = Static<typeof IntegrationContextSchema>

export default function (pi: ExtensionAPI): void {
    const toolsApi = workflowTools(pi, "integrations")
    registerWorkflowPublication(pi)
    const tools = observeMcpTools(pi)
    const resourceIdsMemo = new OperationResourceIdsMemo()
    registerResourceIds(pi, resourceIdsMemo, tools)
    registerTrackerPublication(pi, tools)
    registerWorkflowContext(pi)
    pi.on("session_shutdown", async () => resourceIdsMemo.reset())

    // Step tools, listed in the codemode description: each returns the calls to run in one script.
    toolsApi.registerTool(
        {
            name: "publish_plan",
            label: "publish_plan",
            description:
                "Publish the entity's current plan.md or epic.md; an update to a published plan takes summary, its one-line note.",
            parameters: PublishPlanSchema,
            async execute(_id, params, _signal, _onUpdate, ctx) {
                const result = await publishPlan(ctx.cwd, parse(PublishPlanValidator, params), tools, {
                    projectTrusted: ctx.isProjectTrusted(),
                })
                return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
            },
        },
        { listed: true },
    )
    toolsApi.registerTool(
        {
            name: "set_activity",
            label: "set_activity",
            description:
                "Show the current activity on the board: In Progress with the planning, execution, or selfReview Phase.",
            parameters: SetActivitySchema,
            async execute(_id, params, _signal, _onUpdate, ctx) {
                const result = await setActivity(ctx.cwd, parse(SetActivityValidator, params), tools)
                return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
            },
        },
        { listed: true },
    )
    toolsApi.registerTool(
        {
            name: "process_plan_tasks",
            label: "process_plan_tasks",
            description:
                "Task issue processing for an Epic or a parent Task; call again after each next until the reply has facts.",
            parameters: ProcessPlanTasksSchema,
            async execute(_id, params, _signal, _onUpdate, ctx) {
                const result = await processPlanTasks(ctx.cwd, parse(ProcessPlanTasksValidator, params), tools)
                return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
            },
        },
        { listed: true },
    )

    for (const queue of [
        {
            command: "backlog",
            label: "Backlog",
            usage: "potential work",
            skill: "backlog",
            description: "Add potential work to the configured external Backlog",
        },
        {
            command: "todo",
            label: "Todo",
            usage: "queued work",
            skill: "todo",
            description: "Add queued work to the configured external Todo queue",
        },
    ] as const) {
        pi.registerCommand(queue.command, {
            description: `${queue.description} without initializing workflow work`,
            handler: async (args, ctx) => {
                const request = args.trim()
                if (!request) {
                    ctx.ui.notify(`Usage: /${queue.command} <${queue.usage}>`, "error")
                    return
                }
                pi.sendUserMessage(
                    [
                        `${queue.label} intake:`,
                        "",
                        request,
                        "",
                        `Use the ${queue.skill} skill. This is external ${queue.label} intake, not Epic or Task initialization.`,
                    ].join("\n"),
                )
            },
        })
    }

    toolsApi.registerTool({
        name: "accept_plan_tasks",
        label: "accept_plan_tasks",
        description:
            "Call after the user accepts a parent's plan or a change to its branch relation or Task list: an Epic's epic.md `## Tasks`, or a Task's plan.md `## Subtasks`. Saves the relation and the Task list (titles, Kind, labels, blockers, status, order) as accepted. Refuses unless the newest plan review cycle finished and reviewed this exact relation and list. Under the umbrella relation, creates the parent's umbrella branch from its base when it has none, records it, and writes its `**Umbrella branch:**` line into the plan. It doesn't push: the acceptance approves the push, and `umbrella.next` has the agent call push_umbrella_branch without asking. A Task accepting its first subtasks becomes a parent Task: it needs no commits and no PR, its unused Task branch is deleted, and its start becomes the parent's base (`becameParent`). Task issue processing and plan publication refuse while the plan differs from the accepted one. Never calls providers.",
        parameters: AcceptPlanTasksSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const input = parse(AcceptPlanTasksValidator, params)
            const root = project.resolveRootDir(ctx.cwd)
            const projectConfig = assertArtifactPersistencePrepared(root)
            assertWorkerArtifactsLinked(root)
            const result = await acceptPlanTasks(resolveEntityDirectory(root, ctx.cwd, input.entityDir), {
                root,
                projectConfig,
            })
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    toolsApi.registerTool({
        name: "reconcile_plan_task_issues",
        label: "reconcile_plan_task_issues",
        description:
            "Reconcile a parent's accepted Tasks (an Epic's `## Tasks`, or a parent Task's `## Subtasks`) with fresh child-issue facts. Returns the next native creates, tags, board repairs, and cancellations in plan order, then, once every Task is settled, GitHub sub-issue reorders to the plan's Task order (Linear: order_linear_plan_task_issues); `complete` (with `open` Tasks and `startable`: queued Tasks whose plan blockers are Done, each with the issue read start_task takes), or `blocked` with the failing Task. Keeps no saved progress; rerun after applying steps. Never calls providers.",
        parameters: ReconcilePlanTaskIssuesSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const input = parse(ReconcilePlanTaskIssuesValidator, params)
            const result = await reconcilePlanTaskIssues(ctx.cwd, input, tools)
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    toolsApi.registerTool({
        name: "record_plan_task_issue",
        label: "record_plan_task_issue",
        description:
            "Tag one untagged plan Task of a parent (an Epic or a parent Task) with its issue's marker, from clear-success create evidence or a matched existing child, and drop the section's design, which now lives in the issue body. Refuses a marker the plan already carries; repeating the same tag is a no-op.",
        parameters: RecordPlanTaskIssueSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const input = parse(RecordPlanTaskIssueValidator, params)
            const result = await recordPlanTaskIssue(ctx.cwd, input, tools)
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    toolsApi.registerTool({
        name: "order_linear_plan_task_issues",
        label: "order_linear_plan_task_issues",
        description:
            "Put a Linear parent's children in the plan's Task order, after reconcile_plan_task_issues returns `complete`: an Epic's top-level Project issues (Manual ordering, sortOrder), or a parent Task's sub-issues (subIssueSortOrder). Linear's MCP tools can't order issues, so this reads and sets each position through Linear's GraphQL API with the registered Linear MCP server's credential. Returns `unchanged` or `ordered` with the moved markers; rerun after a failure. Linear only.",
        parameters: OrderLinearPlanTaskIssuesSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const input = parse(OrderLinearPlanTaskIssuesValidator, params)
            const result = await orderLinearPlanTaskIssues(ctx.cwd, input, tools, {
                projectTrusted: ctx.isProjectTrusted(),
            })
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    const blockerOptions = (ctx: ExtensionContext) => ({ projectTrusted: ctx.isProjectTrusted() })
    const BLOCKER_API =
        "The official MCP servers have no dependency methods, so this calls the tracker's GraphQL API with the registered tracker server's credential."
    toolsApi.registerTool({
        name: "read_blockers",
        label: "read_blockers",
        description: `Read a work item's blockers fresh, each with its lifecycle: \`blocked\` with the open ones (anything not Done or Canceled) and the closed ones, or \`clear\`. Before starting or continuing an Epic or Task. ${BLOCKER_API} Read-only.`,
        parameters: ReadBlockersSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const input = parse(ReadBlockersValidator, params)
            const result = await readBlockers(ctx.cwd, input.item, blockerOptions(ctx))
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })
    toolsApi.registerTool({
        name: "read_blocked_items",
        label: "read_blocked_items",
        description: `Read the open items a work item blocks, each with its own blockers: \`unblocked\` (no open blocker left) and \`stillBlocked\` (with the open ones). After shipping a Task or completing an Epic, and before removing a canceled item's relations. ${BLOCKER_API} Read-only.`,
        parameters: ReadBlockedItemsSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const input = parse(ReadBlockedItemsValidator, params)
            const result = await readBlockedItems(ctx.cwd, input.item, blockerOptions(ctx))
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })
    toolsApi.registerTool({
        name: "add_blocker",
        label: "add_blocker",
        description: `Record that a work item is blocked by another, as a native tracker relation: a GitHub issue dependency, a Linear \`blocks\` issue relation, or a Linear Project dependency. Returns \`added\`, or \`exists\` when it's already there, so a rerun is safe. Refuses an item blocking itself, a Linear issue paired with a Project, and a Linear pair that already has another relation. ${BLOCKER_API}`,
        parameters: BlockerRelationSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const input = parse(BlockerRelationValidator, params)
            const result = await addBlocker(ctx.cwd, input, blockerOptions(ctx))
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })
    toolsApi.registerTool({
        name: "sync_plan_task_blockers",
        label: "sync_plan_task_blockers",
        description: `Make the blocked-by relations among a parent's Tasks (an Epic's, or a parent Task's subtasks) equal its accepted \`**Blocked by:**\` graph, once reconcile_plan_task_issues returns \`complete\` and names it. Removes relations between its Tasks the plan doesn't have (a canceled Task's included), then adds the missing ones; relations to other issues stay. Returns \`unchanged\`, or \`synced\` with the \`removed\` and \`added\` relations by marker. Refuses while a Task has no issue. ${BLOCKER_API} Keeps no state; rerun after a failure.`,
        parameters: SyncPlanTaskBlockersSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const input = parse(SyncPlanTaskBlockersValidator, params)
            const result = await syncPlanTaskBlockers(ctx.cwd, input, tools, blockerOptions(ctx))
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })
    toolsApi.registerTool({
        name: "remove_blocker",
        label: "remove_blocker",
        description: `Remove a blocked-by relation, only when the user asks, or after the blocking work is canceled and the user confirms. Returns \`removed\`, or \`absent\` when there's none. ${BLOCKER_API}`,
        parameters: BlockerRelationSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const input = parse(BlockerRelationValidator, params)
            const result = await removeBlocker(ctx.cwd, input, blockerOptions(ctx))
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    toolsApi.registerTool({
        name: "prepare_linear_issue_retirement",
        label: "prepare_linear_issue_retirement",
        description:
            "After a Linear Task or queued issue became an Epic: the calls that cancel the issue the Epic records, drop its Phase label, keep its other labels, and comment a link to the Project. An issue already canceled without Phase gets only the comment. Takes a fresh get_issue read and its label facts; runs nothing.",
        parameters: LinearIssueRetirementSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const result = await prepareLinearIssueRetirement(
                ctx.cwd,
                parse(LinearIssueRetirementValidator, params),
                tools,
            )
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    toolsApi.registerTool({
        name: "inspect_task_design",
        label: "inspect_task_design",
        description:
            "Compare a started Task's issue body (its design), from a fresh issue read, with the design the Task last synced from. Returns `unchanged`, `unrecorded` (nothing synced yet), or `changed` with the new design. Ignores the publication signature and whitespace. Writes nothing.",
        parameters: TaskDesignSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const result = await inspectTaskDesign(ctx.cwd, parse(TaskDesignValidator, params), tools)
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    toolsApi.registerTool({
        name: "record_task_design",
        label: "record_task_design",
        description:
            "Record a Task issue's current body, from a fresh issue read, as the design the Task follows: at start, after taking in a changed design, and after the Task rewrites its own issue body. Never calls providers.",
        parameters: TaskDesignSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const result = await recordTaskDesign(ctx.cwd, parse(TaskDesignValidator, params), tools)
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    toolsApi.registerTool({
        name: "render_provider_body",
        label: "render_provider_body",
        description:
            "Render a reviewed ## Overview visibly and collapse the remaining accepted source using GitHub or Linear syntax for the configured destination. Preserves content and adds eligible GitHub PR closing references outside the fold. Returns the rendered Markdown itself, ready to publish unchanged. Reads local configuration and metadata without external mutation.",
        parameters: RenderProviderBodySchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(RenderProviderBodyValidator, params)
            const markdown = await renderEntityProviderBody(ctx.cwd, input)
            return { content: [{ type: "text" as const, text: markdown }], details: { markdown } }
        },
    })

    toolsApi.registerTool({
        name: "verify_artifact_projection",
        label: "verify_artifact_projection",
        description:
            "Compare expected and provider-returned Markdown byte-for-byte and explain how to follow up on repeated provider-only formatting differences. Performs no external operation.",
        parameters: ProjectionVerificationSchema,
        async execute(_toolCallId, params) {
            const input = parse(ProjectionVerificationValidator, params)
            const result = verifyMarkdownProjection(input.expected, input.actual)
            return {
                content: [{ type: "text" as const, text: JSON.stringify(result) }],
                details: result,
            }
        },
    })

    toolsApi.registerTool({
        name: "inspect_session_analysis",
        label: "inspect_session_analysis",
        description:
            "Read whether a finished Task, Epic, or incoming PR ends with the in-chat session analysis: on in a development install (the pi package running from a git checkout of piton) unless `[debugging] session_analysis = false` in the global config.host.toml, off otherwise. Reads local settings only; never calls providers or changes configuration.",
        parameters: Type.Object({}, { additionalProperties: false }),
        async execute() {
            const result = { sessionAnalysis: loadSessionAnalysis() }
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    toolsApi.registerTool({
        name: "inspect_gate",
        label: "inspect_gate",
        description:
            "Decide whether a Task waits for the user's approval at one gate, from the item's fresh labels: `awaitApproval` when it carries that gate's configured `gate` label, otherwise `continue`. Reads local configuration only; never calls providers or changes labels.",
        parameters: InspectGateSchema,
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const input = parse(InspectGateValidator, params)
            assertArtifactPersistencePrepared(ctx.cwd)
            const tracker = requireTracker(loadIntegrationRoles(ctx.cwd), "inspect_gate")
            const entity = await readWorkflowEntity(ctx.cwd, input.entityDir)
            assertEntityTracker(entity.status, tracker)
            switch (entity.status.entity) {
                case "epic":
                    throw new Error("gates apply to a Task; an Epic plan always waits for acceptance")
                case "parentTask":
                    throw new Error("gates apply to a Task; a parent Task's subtask list always waits for acceptance")
                case "task":
                    break
            }
            const result = gateOutcome(tracker, input.gate, input.current)
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    const [
        merge,
        ,
        incoming,
        inspect,
        queue,
        adopt,
        shippingMerge,
        lifecycleMutation,
        priorityMutation,
        labelMutation,
        phase,
        entity,
    ] = IntegrationContextSchema.anyOf
    const registerContextTool = (
        name: string,
        operation: IntegrationContextInput["operation"],
        schema: (typeof IntegrationContextSchema.anyOf)[number],
        description: string,
    ) => {
        const parameters = Type.Omit(schema, ["operation"])
        const validator = compile(parameters)
        toolsApi.registerTool({
            name,
            label: name,
            description,
            parameters,
            async execute(_id, params, _signal, _onUpdate, ctx) {
                const input = parse(IntegrationContextValidator, { ...parse(validator, params), operation })
                resourceIdsMemo.reset()
                const result = await buildIntegrationContext(ctx, input, tools)
                return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
            },
        })
    }
    // Field writes say what they return; the context tools share one description.
    const fieldWrites = [
        [
            "prepare_lifecycle_mutation",
            "lifecycleMutation",
            lifecycleMutation,
            "Set an entity's native lifecycle: returns `mutation`, the registered call that writes the configured Status (GitHub Project field, Linear issue or Project state), to run unchanged. Setting done on an Epic, a parent Task, or a Task in parts also returns its completion report (`afterDone`, and `partsCompletion` for a Task in parts, which has no `mutation` while blocked). Never executes a provider call.",
        ],
        [
            "prepare_priority_mutation",
            "priorityMutation",
            priorityMutation,
            "Set an entity's native Priority to a configured value, or clear it with `not set`: returns `mutation`, the registered call that writes it in the configured scope, to run unchanged. Never executes a provider call.",
        ],
    ] as const
    for (const [name, operation, schema, description] of fieldWrites)
        registerContextTool(name, operation, schema, description)
    // Each says what its reply holds. None calls a provider or changes configuration.
    const contexts = [
        [
            "inspect_integrations",
            "inspect",
            inspect,
            "The full tracker and forge configuration, label catalog included, for the current project or (`target: workflow`) the workflow source project. Each role is enabled with its config, or disabled with the reason.",
        ],
        [
            "inspect_queue_intake",
            "queueIntake",
            queue,
            "Queue new Backlog or Todo work: returns the labels to create the item with (or why the selection is invalid) and where the tracker's calls go. `target: workflow` files a workflow report in the workflow source project.",
        ],
        [
            "inspect_adoption",
            "adopt",
            adopt,
            "Adopt an explicitly selected queued item as an Epic or Task: returns the label groups that apply to it, where the tracker's calls go (server, repository, Project or team, field names), and the queue Statuses an adopted item must be in.",
        ],
        [
            "initialize_integration",
            "initialize",
            entity,
            "Set up the board for a newly initialized entity: returns where the tracker's and forge's calls go (or why a role is off), whether and where it shows Phase, and the blocker step to run before planning.",
        ],
        [
            "resume_integration",
            "resume",
            entity,
            "Resume an entity: checks its artifacts can be used here, and returns where the tracker's and forge's calls go (or why a role is off), whether and where it shows Phase, and the blocker step to run before continuing.",
        ],
        [
            "prepare_integration_projection",
            "artifactProjection",
            entity,
            "Before publishing epic.md or plan.md: returns the plan's publication state (unpublished, pending, or published with its URL) and the call that publishes it.",
        ],
        [
            "prepare_integration_pull_request",
            "pullRequest",
            entity,
            "Before opening a PR: returns where the forge's calls go and the delivery's branch and target (a Task, the current part, or an umbrella branch).",
        ],
        [
            "prepare_integration_shipping",
            "shippingRead",
            entity,
            "Before shipping a delivery: returns where the forge's calls go for the PR read, the delivery's branch and target, and what follows the merge (`afterDone`, or `afterMerge` for a part).",
        ],
        [
            "prepare_integration_merge",
            "shippingMerge",
            shippingMerge,
            "Check a fresh PR read against the recorded PR and the local branch: returns `shipping`, which is merge-needed with the squash-merge arguments pinned to the head, merged with the proof, or blocked with the reason.",
        ],
        [
            "prepare_label_mutation",
            "labelMutation",
            labelMutation,
            "Set an item's labels from a selection, or follow a Kind change: returns the complete label set and whether it changed, its unknown labels, or why the selection is invalid.",
        ],
        [
            "inspect_incoming_pr_context",
            "incomingPullRequest",
            incoming,
            "inspect incoming pr context: read the exact configured tracker/forge context and required evidence. Return context or approved-operation arguments only; never execute provider operations or change configuration.",
        ],
        [
            "plan_incoming_pr_merge",
            "incomingPullRequestMerge",
            merge,
            "plan incoming pr merge: read the exact configured tracker/forge context and required evidence. Return context or approved-operation arguments only; never execute provider operations or change configuration.",
        ],
    ] as const
    for (const [name, operation, schema, description] of contexts)
        registerContextTool(name, operation, schema, `${description} Never calls a provider or changes configuration.`)
    const phaseMutation = async (
        ctx: ExtensionContext,
        entityDir: string,
        phase: TargetPhase,
        lifecycle: LifecycleState,
        native: NativePhaseFacts,
    ) => {
        const input = parse(IntegrationContextValidator, {
            operation: "phaseMutation",
            entityDir,
            phase,
            lifecycle,
            native,
        })
        resourceIdsMemo.reset()
        const result = await buildIntegrationContext(ctx, input, tools)
        return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
    }
    const githubPhase = "prepare_github_phase_mutation"
    toolsApi.registerTool({
        name: githubPhase,
        label: githubPhase,
        description:
            "Set native Phase: a Phase while the item is In Progress, none to clear it otherwise. Checks the target against the actual Project item read, which gives both lifecycle (its Status) and the current Phase. A changed assignment carries the registered provider call as `mutation`, to run unchanged. Never execute a provider mutation or change lifecycle.",
        parameters: Type.Object(
            { entityDir: phase.properties.entityDir, phase: phase.properties.phase, native: GitHubPhaseInputSchema },
            { additionalProperties: false },
        ),
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const facts = githubPhaseFacts(
                requireTracker(loadIntegrationRoles(project.resolveRootDir(ctx.cwd)), githubPhase),
                entityName(await readWorkflowEntity(ctx.cwd, params.entityDir)),
                parse(GitHubPhaseInputValidator, params.native),
                tools,
            )
            return phaseMutation(ctx, params.entityDir, params.phase, facts.lifecycle, facts.native)
        },
    })
    const linearPhase = "prepare_linear_phase_mutation"
    toolsApi.registerTool({
        name: linearPhase,
        label: linearPhase,
        description:
            "Set native Phase: a Phase while the item is In Progress, none to clear it otherwise. Checks the target against fresh lifecycle and the label catalog and selection facts; omit only observed empty native leaves. A changed assignment carries the registered provider call as `mutation`, to run unchanged. Never execute a provider mutation or change lifecycle.",
        parameters: Type.Object(
            {
                entityDir: phase.properties.entityDir,
                phase: phase.properties.phase,
                lifecycle: phase.properties.lifecycle,
                native: LinearPhaseInputSchema,
            },
            { additionalProperties: false },
        ),
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const native = linearPhaseFacts(parse(LinearPhaseInputValidator, params.native))
            return phaseMutation(ctx, params.entityDir, params.phase, params.lifecycle, native)
        },
    })
    const [intake, projectAction] = IncomingProjectContextSchema.anyOf
    const projects = [
        ["plan_incoming_pr_intake", "intake", intake],
        ["plan_incoming_pr_review", "review", projectAction],
        ["plan_incoming_pr_shipping", "shipping", projectAction],
        ["plan_incoming_pr_cancellation", "cancellation", projectAction],
    ] as const
    for (const [name, action, schema] of projects) {
        const parameters = Type.Omit(schema, ["operation", "action"])
        const validator = compile(parameters)
        toolsApi.registerTool({
            name,
            label: name,
            description: `Plan scoped incoming-PR Project ${action} from complete exact native membership, field, and PR evidence. Return native operation arguments without executing them; preserve maintainer-controlled Status and separate approval requirements.`,
            parameters,
            async execute(_id, params, _signal, _onUpdate, ctx) {
                const input = parse(IntegrationContextValidator, {
                    ...parse(validator, params),
                    operation: "incomingPullRequestProject",
                    action,
                })
                resourceIdsMemo.reset()
                const result = buildIntegrationContext(ctx, input, tools)
                return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
            },
        })
    }
}

type IncomingContextInput = Extract<IntegrationContextInput, { operation: "incomingPullRequest" }>
type WorkflowContextInput = Exclude<
    IntegrationContextInput,
    IncomingContextInput | IncomingMergeContextInput | IncomingProjectContextInput
>
/** The context one workflow operation returns. */
type WorkflowContext<I extends WorkflowContextInput = WorkflowContextInput> = ContextFor<
    Awaited<ReturnType<typeof readProjectIntegrationContext>>,
    I["operation"]
> & { target?: "current" | "workflow"; projectRoot?: string }
/** The response members whose operation covers `O`; a shared case such as `initialize | resume` covers both. */
type ContextFor<C, O> = O extends unknown
    ? C extends { operation: infer P }
        ? O extends P
            ? C
            : never
        : never
    : never
type IncomingContext = ReturnType<typeof incomingPullRequestContext>
type IncomingMergeContext = ReturnType<typeof incomingMergeContext>
type IncomingProjectContext = ReturnType<typeof incomingProjectContext>

export function buildIntegrationContext(
    ctx: ExtensionContext,
    input: IncomingContextInput,
    tools: McpToolCatalog,
): IncomingContext
export function buildIntegrationContext(
    ctx: ExtensionContext,
    input: IncomingMergeContextInput,
    tools: McpToolCatalog,
): IncomingMergeContext
export function buildIntegrationContext(
    ctx: ExtensionContext,
    input: IncomingProjectContextInput,
    tools: McpToolCatalog,
): IncomingProjectContext
export function buildIntegrationContext<I extends WorkflowContextInput>(
    ctx: ExtensionContext,
    input: I,
    tools: McpToolCatalog,
): Promise<WorkflowContext<I>>
export function buildIntegrationContext(
    ctx: ExtensionContext,
    input: IntegrationContextInput,
    tools: McpToolCatalog,
): IncomingContext | IncomingMergeContext | IncomingProjectContext | Promise<WorkflowContext>
export function buildIntegrationContext(ctx: ExtensionContext, input: IntegrationContextInput, tools: McpToolCatalog) {
    if (!IntegrationContextValidator.check(input))
        throw new Error("invalid integration context request: select the exact operation and its required inputs")
    if (input.operation === "incomingPullRequest") return incomingPullRequestContext(ctx.cwd, input.reference, tools)
    if (input.operation === "incomingPullRequestMerge") return incomingMergeContext(ctx.cwd, input, tools)
    if (input.operation === "incomingPullRequestProject") return incomingProjectContext(ctx.cwd, input, tools)
    return buildWorkflowIntegrationContext(ctx, input, tools)
}

async function buildWorkflowIntegrationContext(
    ctx: ExtensionContext,
    input: WorkflowContextInput,
    tools: McpToolCatalog,
) {
    const selection =
        "target" in input
            ? {
                  target: input.target,
                  projectRoot: input.target === "workflow" ? developmentCheckout() : project.resolveRootDir(ctx.cwd),
              }
            : undefined
    const cwd = selection?.projectRoot ?? ctx.cwd
    try {
        const result = await readProjectIntegrationContext(cwd, input, tools)
        return { ...result, ...selection }
    } catch (error) {
        if (selection?.target !== "workflow") throw error
        const message = error instanceof Error ? error.message : String(error)
        throw new Error(`Workflow project ${cwd}: ${message}`)
    }
}

/**
 * Whether an operation starts, resumes, or addresses an entity whose artifacts a worker must
 * keep in its source checkout. Project inspection and queue intake create no entity or
 * artifacts, so the worker link guard doesn't apply to them.
 */
function persistsEntityArtifacts(operation: WorkflowContextInput["operation"]): boolean {
    switch (operation) {
        case "inspect":
        case "queueIntake":
            return false
        case "adopt":
        case "initialize":
        case "resume":
        case "artifactProjection":
        case "pullRequest":
        case "shippingRead":
        case "shippingMerge":
        case "lifecycleMutation":
        case "priorityMutation":
        case "phaseMutation":
        case "labelMutation":
            return true
    }
}

/** The integration role an operation works through; `both` reports each role as it is and needs neither. */
function operationRole(operation: WorkflowContextInput["operation"]): "tracker" | "forge" | "both" {
    switch (operation) {
        case "queueIntake":
        case "adopt":
        case "artifactProjection":
        case "lifecycleMutation":
        case "priorityMutation":
        case "phaseMutation":
        case "labelMutation":
            return "tracker"
        case "pullRequest":
        case "shippingRead":
        case "shippingMerge":
            return "forge"
        case "inspect":
        case "initialize":
        case "resume":
            return "both"
    }
}

async function readProjectIntegrationContext(cwd: string, input: WorkflowContextInput, tools: McpToolCatalog) {
    const operation = input.operation
    const entityDir = "entityDir" in input ? input.entityDir : undefined
    const role = operationRole(operation)
    const roles = loadIntegrationRoles(cwd)
    const name = `${operation} context`
    const resolveTool: McpToolResolver = (server, mcpOperation) => getMcpToolName(server, mcpOperation, tools)
    const configuredTracker =
        role === "tracker"
            ? requireTracker(roles, name)
            : roles.tracker.state === "on"
              ? roles.tracker.config
              : undefined
    const configuredForge =
        role === "forge" ? requireForge(roles, name) : roles.forge.state === "on" ? roles.forge.config : undefined
    assertArtifactPersistencePrepared(cwd)
    if (persistsEntityArtifacts(operation)) assertWorkerArtifactsLinked(cwd)
    const entity = entityDir ? await readWorkflowEntity(cwd, entityDir) : undefined
    // A local Task has no tracker item: tracker steps refuse for it, and others treat the tracker as off.
    const trackedEntity = entity?.status.tracker.provider !== "local"
    if (entity && role === "tracker") requireTrackerItem(entity.status.tracker, name)
    const entityTracker = trackedEntity ? configuredTracker : undefined
    if (entity && entityTracker && role !== "forge") assertEntityTracker(entity.status, entityTracker)
    if (entity && configuredForge && role !== "tracker") assertEntityForge(entity.status, configuredForge)
    if ((operation === "shippingRead" || operation === "shippingMerge") && entity)
        requireDelivery(entity.status, "Shipping")
    let shipping: GitHubMergeDecision | undefined
    if (input.operation === "shippingMerge") {
        const delivery = requireDelivery(entity!.status, "Shipping")
        const context = await resolveResourceIdsContext(cwd, input.entityDir, "github-pull-request")
        if (context.scope.kind !== "github-pull-request") throw new Error("shipping requires PR addressing")
        const saved = await readCachedResourceIds(context.directory, context.scope)
        shipping =
            saved && isResourceIdsKind(saved, "github-pull-request")
                ? shippingReadDecision(
                      context.scope,
                      input.evidence,
                      Git.run(cwd, ["rev-parse", `refs/heads/${delivery.branch}`]),
                      saved.value.number,
                      tools,
                  )
                : {
                      state: "blocked",
                      reason: "shipping requires locally recorded PR resource IDs; investigate and record the exact PR first",
                  }
    }
    // Compact roles: only where the agent's own provider calls go, never the value maps the prepare tools resolve.
    const trackerCalls = () =>
        trackedEntity
            ? roleAddress("tracker", roles.tracker, trackerAddress)
            : { state: "disabled" as const, reason: LOCAL_TASK_TRACKER }
    const forgeCalls = () => roleAddress("forge", roles.forge, forgeAddress)
    const base = <O extends WorkflowContextInput["operation"]>(operation: O) => ({
        state: "enabled" as const,
        operation,
    })

    // Each operation returns only what its next step reads. The full configuration, label catalog included, is
    // `inspect`'s alone; the others carry where the agent's own provider calls go and the facts their step decides on.
    switch (input.operation) {
        case "inspect":
            return {
                ...base(input.operation),
                roles: {
                    tracker: roleContext("tracker", roles.tracker, (config) => config.provider),
                    forge: roleContext("forge", roles.forge, (config) => config.provider),
                },
            }
        case "queueIntake":
            return {
                ...base(input.operation),
                labels: labelsOrFailure(() =>
                    selectedLabelNames(
                        configuredTracker!.labels,
                        input.entity === "epic" ? "epic" : "deliverable",
                        input.kind === "not set" ? undefined : input.kind,
                        input.labels ?? {},
                    ),
                ),
                tracker: trackerAddress(configuredTracker!),
            }
        case "adopt":
            return {
                ...base(input.operation),
                labelGroups: labelGroupSummary(configuredTracker!.labels, labelItemType(input.entity)),
                tracker: { ...trackerAddress(configuredTracker!), ...adoptionChecks(configuredTracker!, input.entity) },
            }
        case "initialize":
        case "resume": {
            // Resuming an entity in this session takes its item up, so the session's list shows it (#562); the daemon
            // adds nothing when it's already the session's current item. Initialization recorded it when it started.
            if (input.operation === "resume" && entity)
                await takeUp(path.join(project.resolveRootDir(cwd), entity.directory))
            return {
                ...base(input.operation),
                // The entity's record (Kind, parent, branch, parts, ...) as piton's daemon keeps it: resume reads it here.
                ...(input.operation === "resume" && entity ? { entity: entity.status } : {}),
                tracker: trackerCalls(),
                forge: forgeCalls(),
                ...(entityTracker ? { phase: phaseSummary(entityTracker, entity!.status.entity) } : {}),
                blockers: blockerStep("start", entityTracker ? entity!.status.tracker : "trackerOff"),
            }
        }
        case "artifactProjection":
            return {
                ...base(input.operation),
                publication: planPublication(entity!.status.tracker),
            }
        case "pullRequest": {
            const delivery = requireDelivery(entity!.status, name)
            return {
                ...base(input.operation),
                forge: forgeCalls(),
                delivery: { kind: delivery.kind, branch: delivery.branch, target: delivery.target },
            }
        }
        case "shippingRead": {
            const delivery = requireDelivery(entity!.status, name)
            return {
                ...base(input.operation),
                forge: forgeCalls(),
                delivery: { kind: delivery.kind, branch: delivery.branch, target: delivery.target },
                ...afterShippedMerge(entity!.status, entityTracker),
            }
        }
        case "shippingMerge":
            // A forge operation already required the forge, so shipping always comes with an enabled forge.
            return { ...base(input.operation), shipping: shipping! }
        case "lifecycleMutation": {
            const write = lifecycleWrite(entity!.status, configuredTracker!, input.lifecycle, name, resolveTool)
            // The Status this write sets is kept as intent now; a blocked Done has no write and nothing to keep.
            const kept =
                "mutation" in write
                    ? await reportItemState(entityPath(cwd, entity!), entity!.status, { lifecycle: input.lifecycle })
                    : {}
            return { ...base(input.operation), ...write, ...kept }
        }
        case "priorityMutation":
            return {
                ...base(input.operation),
                mutation: planPriorityMutation(
                    configuredTracker!,
                    trackerItem(entity!.status, name),
                    input.priority,
                    resolveTool,
                ),
            }
        case "phaseMutation": {
            const phase = targetPhase(input.phase)
            const write = planPhaseMutation(
                configuredTracker!,
                trackerItem(entity!.status, name),
                phase,
                input.lifecycle,
                input.native,
                resolveTool,
            )
            // The Phase this write sets is kept as intent now; an unchanged Phase has no write and nothing to keep.
            const kept = write.nativeChanged
                ? await reportItemState(entityPath(cwd, entity!), entity!.status, {
                      phase: projectedPhase(input.lifecycle, phase),
                  })
                : {}
            return { ...base(input.operation), ...write, ...kept }
        }
        case "labelMutation":
            return {
                ...base(input.operation),
                labelMutation: labelsOrFailure(() =>
                    planLabelMutation(configuredTracker!, entity!.status, input.labels, input.current),
                ),
            }
    }
}

const LOCAL_TASK_TRACKER = "This Task is local: it has no tracker item."

/**
 * What adoption checks an item against: the queue Statuses it must be in (a Linear Epic is a Project, with Project
 * states), and on GitHub the configured Priority values (Linear's Priority is native and fixed).
 */
function adoptionChecks(config: TrackerConfig, entity: "epic" | "task") {
    switch (config.provider) {
        case "github": {
            const { backlog, todo } = config.fields.status.values
            return { queue: { backlog, todo }, priorities: config.fields.priority.values }
        }
        case "linear": {
            const { backlog, todo } = entity === "epic" ? config.statuses.projects : config.statuses.issues
            return { queue: { backlog, todo } }
        }
    }
}

/**
 * What follows a delivery's merge. A whole Task or umbrella goes to Done, the unblocking report (after Done, before
 * cleanup, so a failed cleanup can't skip it), and cleanup. A part goes to `record_task_part` and the user's choice of
 * another part or Done, which reports through `prepare_lifecycle_mutation`.
 */
function afterShippedMerge(status: EntityStatus, tracker: TrackerConfig | undefined) {
    const finish = blockerStep("finish", tracker ? status.tracker : "trackerOff")
    switch (prDelivery(status)) {
        case "whole":
            return { afterDone: finish }
        case "part":
            return {
                afterMerge: {
                    tool: "record_task_part",
                    then: "Don't set Done or run cleanup_delivery_branch. Record the part with record_task_part, post its partComment, republish the plan when its plan step says so, set native Status to In Progress and Phase to Execution, and ask the user: another part, or is the Task done? 'Ship it and finish' already answered done.",
                },
            }
    }
}

/**
 * The Status write for a lifecycle target. Done completes a parent (an Epic or a parent Task) or a Task that ships in
 * parts, so its report comes with the write; a Task in parts must be between parts with a merged part, and gets no
 * write until it is. A whole Task's Done reports through shipping, and every other target carries no report.
 */
function lifecycleWrite(
    status: EntityStatus,
    tracker: TrackerConfig,
    lifecycle: LifecycleState,
    operation: string,
    resolveTool: McpToolResolver,
) {
    const mutation = () => planLifecycleMutation(tracker, trackerItem(status, operation), lifecycle, resolveTool)
    switch (lifecycle) {
        case "backlog":
        case "todo":
        case "inProgress":
        case "inReview":
        case "canceled":
            return { mutation: mutation() }
        case "done":
            break
    }
    const completion = doneCompletion(status, tracker, resolveTool)
    switch (completion.state) {
        case "none":
            return { mutation: mutation() }
        case "report":
            return { mutation: mutation(), ...completion.report }
        case "blocked":
            return { partsCompletion: { state: "blocked" as const, reason: completion.reason } }
    }
}

/**
 * What completing an entity reports: a parent's unblocking report, or a Task in parts' completion, which must be
 * between parts with a merged part. A GitHub issue is also closed as completed, since no PR of a Task in parts closes
 * it. A whole Task completes through shipping and reports nothing here.
 */
function doneCompletion(status: EntityStatus, tracker: TrackerConfig, resolveTool: McpToolResolver) {
    switch (status.entity) {
        case "epic":
        case "parentTask":
            return { state: "report" as const, report: { afterDone: blockerStep("finish", status.tracker) } }
        case "task": {
            const parts = status.parts
            if (!parts) return { state: "none" as const }
            const refusal = partsDoneRefusal(parts)
            if (refusal) return { state: "blocked" as const, reason: refusal }
            const record = status.tracker
            const close = (() => {
                switch (record.provider) {
                    case "github":
                        if (tracker.provider !== "github") return undefined
                        return {
                            tool: resolveTool(tracker.mcpServer, "issue_write"),
                            arguments: {
                                method: "update",
                                owner: record.repository.owner,
                                repo: record.repository.repo,
                                issue_number: record.external.issueNumber,
                                state: "closed",
                                state_reason: "completed",
                            },
                        }
                    // Linear's completed status closes the issue; there's nothing more to call.
                    case "linear":
                    case "local":
                        return undefined
                }
            })()
            return {
                state: "report" as const,
                report: {
                    partsCompletion: {
                        state: "ready" as const,
                        ...(close ? { closeIssue: close } : {}),
                        then: "Only when the user said the Task is done: run mutation, then closeIssue when present, clear Phase, then the afterDone report.",
                    },
                    afterDone: blockerStep("finish", record),
                },
            }
        }
    }
}

/**
 * The entity's saved plan publication state and the call that publishes it. How publication works (lossless source,
 * attribution, recovery) is the publication tools' and the guidance's to say; repeating it here only adds context.
 */
function planPublication(bound: EntityTracker) {
    const next = "prepare_tracker_publication with entityDir and the complete current epic.md or plan.md as source"
    switch (bound.provider) {
        case "github":
            return { planComment: publicationSummary(bound.planComment), next }
        case "linear":
            return { planDocument: publicationSummary(bound.planDocument), next }
        case "local":
            throw new Error("unreachable: plan publication requires a tracker item")
    }
}

/** A publication's state for the agent: its link once published, never the token or fingerprint code matches on. */
function publicationSummary(state: PlanComment | PlanDocument) {
    switch (state.state) {
        case "unpublished":
        case "pending":
            return { state: state.state }
        case "published":
            return { state: state.state, url: state.url }
    }
}

/** A label result, or the selection's typed failure for the agent to report or correct. */
function labelsOrFailure<T>(plan: () => T): T | { state: "invalid"; reason: string; error: unknown } {
    try {
        return plan()
    } catch (error) {
        if (error instanceof LabelSelectionFailure)
            return { state: "invalid", reason: error.message, error: error.reason }
        throw error
    }
}

/**
 * The complete label set for an item, from its fresh labels. The `kind` label follows the item's
 * workflow Kind; a group the selection leaves out keeps the item's current labels.
 */
function planLabelMutation(
    tracker: TrackerConfig,
    status: EntityStatus,
    selection: LabelSelection | undefined,
    current: LabelFacts,
) {
    const itemType = status.entity === "epic" ? "epic" : "deliverable"
    const kind: WorkflowKind = status.entity === "epic" ? "epic" : status.kind
    if (tracker.provider === "github") {
        if (current.provider !== "github") throw new Error("label facts don't match the configured GitHub tracker")
        return {
            provider: "github" as const,
            ...planGitHubLabelUpdate(tracker.labels, itemType, kind, selection, current.names),
        }
    }
    if (current.provider !== "linear") throw new Error("label facts don't match the configured Linear tracker")
    const update = planLinearLabelUpdate(
        tracker.labels,
        linearPhaseGroup(tracker.phase, status.entity),
        tracker.team,
        itemType,
        kind,
        selection,
        linearLabelFacts(current),
    )
    return { provider: "linear" as const, ...update }
}

async function readWorkflowEntity(cwd: string, raw: string) {
    const root = project.resolveRootDir(cwd)
    const resolved = resolveEntityDirectory(root, cwd, raw)
    return { directory: path.relative(root, resolved), status: await readEntityStatus(resolved) }
}

/** The entity's absolute directory. */
function entityPath(cwd: string, entity: { directory: string }): string {
    return path.join(project.resolveRootDir(cwd), entity.directory)
}

/** The entity, started again in this session: the session takes its item up. */
async function takeUp(directory: string): Promise<void> {
    const entity = await readEntity(directory)
    await startEntity(directory, entity.status, entity)
}
function entityName(entity: Awaited<ReturnType<typeof readWorkflowEntity>>) {
    return { name: path.basename(entity.directory), status: entity.status }
}
