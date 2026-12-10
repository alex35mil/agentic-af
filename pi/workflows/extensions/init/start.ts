import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile, parse, type Validator } from "../../../extensions/__lib/schema.js"
import { mcpResponsePayload, resolveMcpTool, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import { DeliverableKindSchema, type DeliverableKind, PRIORITY_NOT_SET } from "../__lib/domain.js"
import { assertArtifactPersistencePrepared } from "../__lib/project-config.js"
import { syncUmbrellaBranch } from "../__lib/umbrella.js"
import { blockerCheckCall } from "../integrations/blockers/index.js"
import {
    inConfiguredTeam,
    loadIntegrationRoles,
    type GitHubTracker,
    type LinearTracker,
    type TrackerConfig,
} from "../integrations/config.js"
import { discussionFacts, githubComments, linearComments, type DiscussionComment } from "../integrations/discussion.js"
import { issueProjectItem, issueProjectItemQuery, projectAddress } from "../integrations/github/project-reads.js"
import { issueParent, type ReadRequest } from "../integrations/issue-parent.js"
import { KIND_GROUP_KEY } from "../integrations/labels/labels.js"
import {
    labelUpdateOutcome,
    LabelSelectionSchema,
    planGitHubLabelUpdate,
    planLinearLabelUpdate,
} from "../integrations/labels/selection.js"
import { type GateOutcome, linearGateLabels, planGate } from "../integrations/gate.js"
import {
    LinearPhaseInputSchema,
    linearPhaseFacts,
    linearPhaseGroup,
    activityState,
    planActivityWrites,
} from "../integrations/phase.js"
import { type KeptStateReport, reportItemState } from "../integrations/kept-state.js"
import { recordTaskDesign } from "../integrations/plan-tasks/task-design.js"
import { requireProviderCall } from "../integrations/provider-evidence.js"
import { EvidenceSchema } from "../integrations/resource-ids/tool.js"
import type { Read as StepRead, ReadRequired, Stop } from "../__lib/steps.js"
import { planPriorityMutation, type ProviderMutation } from "../integrations/tracker-fields.js"
import { createdTrackerItem } from "./created.js"
import { initializeEntity } from "./entity.js"
import { seedInitializedEntityResourceIds } from "./resource-ids.js"
import { localParent } from "../__lib/entity.js"
import { NEXT, routeIssue } from "./route.js"

// Starts a Task from its tracker issue in one call: routes it, checks adoption, initializes it, and returns every
// remaining board call in order, so the agent runs the start as one script. New work passes its create as
// `reads.created`, as start_epic takes it: the issue is then new, not queued, and the create already set what it could.
// It decides from the reads it's given and local artifacts; it calls no provider. The tools it folds (route_task,
// inspect_adoption, init_task, initialize_integration, the board's prepare tools, record_task_design) stay for the
// cases this doesn't cover.

// The declaration is listed in the Codemode description and sent with every request, so it stays small: reads are
// one map keyed by the `as` each `readRequired` read names, checked here against the shapes below.
const ReadsSchema = Type.Object(
    {
        issue: EvidenceSchema,
        created: Type.Optional(EvidenceSchema),
        hierarchy: Type.Optional(EvidenceSchema),
        parent: Type.Optional(EvidenceSchema),
        parentPlan: Type.Optional(Type.Array(EvidenceSchema)),
        projectItem: Type.Optional(EvidenceSchema),
        comments: Type.Optional(Type.Array(EvidenceSchema)),
        me: Type.Optional(EvidenceSchema),
    },
    { additionalProperties: false },
)
const ReadsValidator = compile(ReadsSchema)
const IntakeSchema = Type.Object(
    {
        title: Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" }),
        request: Type.String({ minLength: 1 }),
        slug: Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" }),
        kind: Type.Optional(DeliverableKindSchema),
        labels: Type.Optional(LabelSelectionSchema),
        // New work on GitHub with a Project-scoped Priority: the Priority to set. Adopted work keeps the board's.
        priority: Type.Optional(Type.String({ minLength: 1 })),
    },
    { additionalProperties: false },
)
const IntakeValidator = compile(IntakeSchema)
const LabelFactsValidator = compile(LinearPhaseInputSchema)

export const StartTaskSchema = Type.Object(
    {
        reads: Type.Record(Type.String(), Type.Unknown(), {
            description:
                "{ issue: <GitHub issue_read get or Linear get_issue> }, then each read readRequired returns under its `as`",
        }),
        status: Type.Optional(Type.String({ minLength: 1, description: "Linear: the issue's status name" })),
        labels: Type.Optional(
            Type.Unknown({ description: "Linear: { catalog, applied }, as prepare_linear_phase_mutation's native" }),
        ),
        intake: Type.Optional(
            Type.Unknown({
                description:
                    "{ title, request, slug, kind?, labels? }: cleaned title and Request; labels as { group: [value keys] }, never kind",
            }),
        ),
    },
    { additionalProperties: false },
)
export const StartTaskValidator = compile(StartTaskSchema)

/** The input once its reads, labels, and intake are checked against their shapes. */
export type StartTaskInput = {
    reads: Static<typeof ReadsSchema>
    status?: string
    labels?: Static<typeof LinearPhaseInputSchema>
    intake?: Static<typeof IntakeSchema>
}

/** Checks the loosely declared parts of `start_task`'s input against their shapes; errors name the failing field. */
export function parseStartTask(input: Static<typeof StartTaskSchema>): StartTaskInput {
    const part = <T>(validator: Validator<T>, value: unknown, name: string): T => {
        try {
            return parse(validator, value)
        } catch (error) {
            throw new Error(`start_task ${name}: ${error instanceof Error ? error.message : String(error)}`)
        }
    }
    return {
        reads: part(ReadsValidator, input.reads, "reads"),
        ...(input.status !== undefined ? { status: input.status } : {}),
        ...(input.labels !== undefined ? { labels: part(LabelFactsValidator, input.labels, "labels") } : {}),
        ...(input.intake !== undefined ? { intake: part(IntakeValidator, input.intake, "intake") } : {}),
    }
}

/** The key of `reads` a read's evidence goes under; `comments` and `parentPlan` collect every page. */
type Read = StepRead<"hierarchy" | "parent" | "parentPlan" | "projectItem" | "comments" | "me">

export type StartTask =
    /** Reads to run, all independent of each other, then call start_task again with them added. */
    | ReadRequired<Read["as"]>
    /** A route this step doesn't start: run the named tool or tell the user, as `next` says. */
    | { state: "handoff"; route: string; next: string; detail?: string }
    /** Stop and ask or tell the user. */
    | Stop
    /** Everything checks out: clean the title and Request and call again with `intake`. */
    | { state: "intakeRequired"; facts: StartFacts; ask?: string }
    | ({
          state: "started"
          directory: string
          branch: { name: string; start: string; target: string }
          facts: StartFacts
          next: ProviderMutation[]
          then: string
          skipped?: string[]
      } & KeptStateReport)

export interface StartFacts {
    issue: string
    url: string
    title: string
    description: string
    labels: string[]
    route: "standalone" | "planTask"
    /** New work the agent just created (its create passed as `reads.created`), or a queued issue it adopts. */
    origin: "new" | "adopted"
    parent?: string
    kind?: DeliverableKind
    priority?: string
    comments: DiscussionComment[]
    /** Whether the plan waits for approval, when the project has a plan gate: a marked Task takes the Planned path. */
    gate?: GateOutcome
}

/** What follows a start: the board and blockers, then the branch, which the start already created. */
const then = (branch: string) =>
    `Run next in order, in one script, recording the add_project_item with record_resource_ids when it's there. On read_blockers blocked, name each open blocker and ask whether to continue anyway. Then report the start in one line and run \`git switch ${branch}\` before implementation: start_task created the branch.`

export async function startTask(cwd: string, input: StartTaskInput, tools: McpToolCatalog): Promise<StartTask> {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const roles = loadIntegrationRoles(root)
    if (roles.tracker.state !== "on")
        return {
            state: "handoff",
            route: "trackerOff",
            next: "The tracker is off: start a local Task with init_local_task.",
            detail: roles.tracker.reason,
        }
    const tracker = roles.tracker.config
    const missing = missingOperations(tracker, tools)
    if (missing.length)
        throw new Error(
            `starting a Task needs ${missing.join(", ")} from the "${tracker.mcpServer}" MCP server, which isn't connected; run /mcp reconnect ${tracker.mcpServer}`,
        )
    assertEarlierReads(tracker, input.reads)
    switch (tracker.provider) {
        case "github":
            return startGitHub(root, cwd, tracker, input, tools)
        case "linear":
            return startLinear(root, cwd, tracker, input, tools)
    }
}

/**
 * Reads accumulate: the parent's reads build on the ones before them, so they come together. The parent's plan needs
 * the parent read; on GitHub the parent read needs the hierarchy read. Linear's `parentId` replaces `hierarchy`.
 */
function assertEarlierReads(tracker: TrackerConfig, reads: StartTaskInput["reads"]): void {
    const missing = [
        reads.parentPlan !== undefined && reads.parent === undefined && "parent (for parentPlan)",
        tracker.provider === "github" &&
            reads.parent !== undefined &&
            reads.hierarchy === undefined &&
            "hierarchy (for parent)",
    ].filter((entry): entry is string => typeof entry === "string")
    if (missing.length)
        throw new Error(`reads need the earlier rounds' ${missing.join(", ")} too: pass every read so far`)
}

/** The operations a start can't do without. `get_me` isn't one: without it, the start skips the assignee. */
function missingOperations(tracker: TrackerConfig, tools: McpToolCatalog): string[] {
    const needed =
        tracker.provider === "github"
            ? ["issue_read", "projects_list", "projects_write", "issue_write"]
            : ["get_issue", "list_comments", "save_issue"]
    return needed.filter((operation) => resolveMcpTool(tracker.mcpServer, operation, tools).state === "unavailable")
}

const call = (
    server: string,
    operation: string,
    args: Record<string, unknown>,
    tools: McpToolCatalog,
): ProviderMutation => {
    const address = resolveMcpTool(server, operation, tools)
    if (address.state === "unavailable") throw new Error(address.reason)
    return { tool: address.tool, arguments: args }
}
const asCall = (request: ReadRequest, tools: McpToolCatalog) =>
    call(request.server, request.operation, request.arguments, tools)

/** What the route and the reads give before initialization, or the step that comes first. */
type Routed =
    | {
          state: "ready"
          facts: StartFacts
          kind: DeliverableKind | undefined
          planKind: DeliverableKind | undefined
          umbrella?: string
      }
    | Exclude<StartTask, { state: "intakeRequired" | "started" }>

async function route(
    root: string,
    tracker: TrackerConfig,
    input: StartTaskInput,
    status: string,
    tools: McpToolCatalog,
): Promise<Routed> {
    const { issue, hierarchy, parent, parentPlan } = input.reads
    const decided = await routeIssue(root, tracker, { issue, hierarchy, parent, parentPlan, status }, tools)
    const facts = (
        await issueParent(tracker, { issue, hierarchy, parent, parentPlan }, tools, (reference) =>
            localParent(root, reference),
        )
    ).facts
    switch (decided.route) {
        case "readRequired":
            return {
                state: "readRequired",
                reads: [
                    {
                        ...asCall(decided.call, tools),
                        as: decided.as,
                        ...(decided.as === "parentPlan" ? { list: true as const } : {}),
                    },
                ],
            }
        case "standalone":
        case "planTask":
            break
        case "blocked":
            return { state: "stop", reason: decided.detail }
        case "resume":
            return { state: "handoff", route: "resume", next: NEXT.resume, detail: decided.entityDir }
        case "restoreEpic":
        case "restoreParentTask":
        case "restoreTask":
        case "new":
            return { state: "handoff", route: decided.route, next: NEXT[decided.route] }
    }
    const kindLabels = configuredKinds(tracker, facts.labels)
    const base: StartFacts = {
        issue: facts.label,
        url: facts.object.issueUrl,
        title: facts.title,
        description: facts.body,
        labels: facts.labels,
        route: decided.route,
        origin: input.reads.created ? "new" : "adopted",
        comments: [],
    }
    switch (decided.route) {
        case "planTask":
            return {
                state: "ready",
                facts: { ...base, parent: decided.parentDir, kind: decided.kind },
                kind: decided.kind,
                planKind: decided.kind,
                ...(decided.startsFrom === "umbrella" ? { umbrella: decided.start } : {}),
            }
        case "standalone":
            return {
                state: "ready",
                facts: { ...base, ...(kindLabels.length === 1 ? { kind: kindLabels[0] } : {}) },
                kind: kindLabels.length === 1 ? kindLabels[0] : undefined,
                planKind: undefined,
            }
    }
}

/** The Deliverable Kinds whose configured `kind` label the issue carries. */
function configuredKinds(tracker: TrackerConfig, labels: string[]): DeliverableKind[] {
    const values = tracker.labels?.groups?.[KIND_GROUP_KEY]?.values ?? {}
    const present = new Set(labels.map((name) => name.toLowerCase()))
    return Object.entries(values).flatMap(([kind, label]) =>
        kind !== "epic" && present.has(label.name.toLowerCase()) ? [kind as DeliverableKind] : [],
    )
}

/** The Kind the Task starts with, or the question that settles it. */
function decideKind(
    routed: Extract<Routed, { state: "ready" }>,
    tracker: TrackerConfig,
    intake: StartTaskInput["intake"],
): { kind: DeliverableKind } | { ask: string } {
    if (routed.planKind) {
        if (intake?.kind && intake.kind !== routed.planKind)
            return {
                ask: `The plan gives this Task the Kind ${routed.planKind}; start it with that Kind or change the plan first.`,
            }
        return { kind: routed.planKind }
    }
    if (intake?.kind) return { kind: intake.kind }
    if (routed.kind) return { kind: routed.kind }
    const labelled = configuredKinds(tracker, routed.facts.labels)
    return {
        ask:
            labelled.length > 1
                ? `The issue carries several Kind labels (${labelled.join(", ")}); ask the user which Kind it is, then pass intake.kind.`
                : "The issue has no Kind label; derive the Kind from the request, or ask the user when you can't, then pass intake.kind.",
    }
}

async function initialize(
    cwd: string,
    input: StartTaskInput,
    kind: DeliverableKind,
    projectItemId: number | undefined,
    planned: boolean,
    tools: McpToolCatalog,
) {
    const { issue, hierarchy, parent, parentPlan } = input.reads
    const intake = input.intake!
    const initialized = await initializeEntity(
        {
            entity: "task",
            title: intake.title,
            request: intake.request,
            slug: intake.slug,
            kind,
            reads: {
                issue,
                ...(hierarchy ? { hierarchy } : {}),
                ...(parent ? { parent } : {}),
                ...(parentPlan ? { parentPlan } : {}),
            },
            ...(projectItemId === undefined ? {} : { projectItemId }),
        },
        { cwd, tools },
    )
    await seedInitializedEntityResourceIds(initialized, cwd)
    // A planned Task follows its issue's design from the start.
    if (planned) await recordTaskDesign(cwd, { entityDir: initialized.directory, evidence: issue }, tools)
    return initialized
}

// GitHub ------------------------------------------------------------------------------------------------------------

async function startGitHub(
    root: string,
    cwd: string,
    tracker: GitHubTracker,
    input: StartTaskInput,
    tools: McpToolCatalog,
): Promise<StartTask> {
    const server = tracker.mcpServer
    const number = input.reads.issue.arguments.issue_number
    if (typeof number !== "number") throw new Error("the issue read must name its issue_number")
    const address = { ...tracker.repository, issue_number: number }
    // New work: the create set the assignee and labels, and the issue isn't on the board yet.
    const created = input.reads.created
    if (created) createdTrackerItem(server, created, { provider: "github", tracker, issueNumber: number }, tools)
    if (created) return startNewGitHub(root, cwd, tracker, input, address, tools)

    // Every read the start needs that doesn't depend on another, asked for together.
    const reads: Read[] = []
    if (!input.reads.hierarchy)
        reads.push({ ...call(server, "issue_read", { method: "get_parent", ...address }, tools), as: "hierarchy" })
    if (!input.reads.projectItem)
        reads.push({
            ...call(server, "projects_list", issueProjectItemQuery(tracker, number), tools),
            as: "projectItem",
        })
    const discussion = githubComments(server, address, input.reads.comments ?? [], tools, { next: true })
    if (discussion.state === "readRequired")
        reads.push({ ...asCall(discussion.read, tools), as: "comments", list: true })
    // get_me is asked for with the first batch only, so a start whose get_me failed isn't asked again.
    const meTool = resolveMcpTool(server, "get_me", tools)
    if (!input.reads.me && meTool.state === "available" && !input.reads.projectItem)
        reads.push({ tool: meTool.tool, arguments: {}, as: "me" })
    if (reads.length) return { state: "readRequired", reads }

    const item = issueProjectItem(tracker, input.reads.projectItem!, number, tools)
    if (item.state === "missing")
        return {
            state: "stop",
            reason: `#${number} has no item in the configured Project; add it to the Project, or ask the user how to proceed`,
        }
    const routed = await route(root, tracker, input, item.status, tools)
    if (routed.state !== "ready") return routed
    const priority = item.priority
    if (priority !== undefined && priority !== PRIORITY_NOT_SET && !tracker.fields.priority.values.includes(priority))
        return {
            state: "stop",
            reason: `#${number} has the Priority "${priority}", which isn't configured; ask the user which to use`,
        }
    // Issue-scoped Priority lives on the issue, not the Project item; adoption keeps it as it is.
    const facts: StartFacts = {
        ...routed.facts,
        ...(tracker.fields.priority.scope === "project" ? { priority: priority ?? PRIORITY_NOT_SET } : {}),
        comments: discussionFacts(discussion),
    }

    const kind = decideKind(routed, tracker, input.intake)
    if (!input.intake || "ask" in kind)
        return { state: "intakeRequired", facts, ...("ask" in kind ? { ask: kind.ask } : {}) }
    const umbrella = syncUmbrella(root, routed.umbrella)
    if (umbrella) return umbrella

    const initialized = await initialize(cwd, input, kind.kind, item.itemId, routed.planKind !== undefined, tools)
    const record = initialized.status.tracker
    if (record.provider !== "github") throw new Error("unreachable: a GitHub start records a GitHub issue")
    const resolveTool = (s: string, operation: string) => call(s, operation, {}, tools).tool
    const entity = { entity: "task" as const, tracker: record }
    // In Progress and Planning, written together as absolute values; the item read checked the Phase field already.
    const next: ProviderMutation[] = planActivityWrites(tracker, entity, "inProgress", "planning", resolveTool)
    const skipped: string[] = []
    const update: Record<string, unknown> = {}
    const login = meLogin(server, input.reads.me, tools)
    if (login) update.assignees = [login]
    else skipped.push("assignee: get_me isn't available or failed; the GitHub registration needs the `context` toolset")
    const labels = labelUpdateOutcome(() =>
        planGitHubLabelUpdate(tracker.labels, "deliverable", kind.kind, input.intake?.labels, facts.labels),
    )
    if ("reason" in labels) return { state: "stop", reason: labels.reason }
    if (labels.changed) update.labels = labels.labels
    if (Object.keys(update).length)
        next.push(call(server, "issue_write", { method: "update", ...address, ...update }, tools))
    next.push(blockerCheckCall(record))
    const gate = planGate(tracker, { provider: "github", names: facts.labels })
    return started(tracker, root, initialized, { ...facts, ...(gate ? { gate } : {}) }, next, skipped)
}

/**
 * A GitHub issue the agent just created: the create set its assignee and labels, so the start adds it to the Project
 * (recorded with record_resource_ids), sets the intake's Priority, then In Progress and Planning, and the blocker
 * check. It counts as queued for routing, since it isn't on the board yet.
 */
async function startNewGitHub(
    root: string,
    cwd: string,
    tracker: GitHubTracker,
    input: StartTaskInput,
    address: { owner: string; repo: string; issue_number: number },
    tools: McpToolCatalog,
): Promise<StartTask> {
    const server = tracker.mcpServer
    const reads: Read[] = []
    if (!input.reads.hierarchy)
        reads.push({ ...call(server, "issue_read", { method: "get_parent", ...address }, tools), as: "hierarchy" })
    const discussion = githubComments(server, address, input.reads.comments ?? [], tools, { next: true })
    if (discussion.state === "readRequired")
        reads.push({ ...asCall(discussion.read, tools), as: "comments", list: true })
    if (reads.length) return { state: "readRequired", reads }

    const routed = await route(root, tracker, input, tracker.fields.status.values.todo, tools)
    if (routed.state !== "ready") return routed
    const facts: StartFacts = { ...routed.facts, comments: discussionFacts(discussion) }
    const kind = decideKind(routed, tracker, input.intake)
    if (!input.intake || "ask" in kind)
        return { state: "intakeRequired", facts, ...("ask" in kind ? { ask: kind.ask } : {}) }
    const wanted = input.intake.priority ?? PRIORITY_NOT_SET
    if (tracker.fields.priority.scope === "project" && !input.intake.priority)
        return {
            state: "intakeRequired",
            facts,
            ask: "pass intake.priority: the new Task's Priority, or `not set`",
        }

    const initialized = await initialize(cwd, input, kind.kind, undefined, routed.planKind !== undefined, tools)
    const record = initialized.status.tracker
    if (record.provider !== "github") throw new Error("unreachable: a GitHub start records a GitHub issue")
    const resolveTool = (s: string, operation: string) => call(s, operation, {}, tools).tool
    const entity = { entity: "task" as const, tracker: record }
    const next: ProviderMutation[] = [
        call(
            server,
            "projects_write",
            {
                method: "add_project_item",
                ...projectAddress({ mcpServer: server, ...tracker.project }),
                item_owner: tracker.repository.owner,
                item_repo: tracker.repository.repo,
                item_type: "issue",
                issue_number: address.issue_number,
            },
            tools,
        ),
    ]
    if (tracker.fields.priority.scope === "project" && wanted !== PRIORITY_NOT_SET)
        next.push(planPriorityMutation(tracker, entity, wanted, resolveTool))
    next.push(...planActivityWrites(tracker, entity, "inProgress", "planning", resolveTool))
    next.push(blockerCheckCall(record))
    const gate = planGate(tracker, { provider: "github", names: facts.labels })
    return started(tracker, root, initialized, { ...facts, ...(gate ? { gate } : {}) }, next, [])
}

function meLogin(server: string, evidence: Static<typeof EvidenceSchema> | undefined, tools: McpToolCatalog) {
    if (!evidence) return undefined
    try {
        requireProviderCall(evidence, { server, operation: "get_me", expected: {} }, tools, "get_me")
        const login = mcpResponsePayload(evidence.response).login
        return typeof login === "string" && login ? login : undefined
    } catch {
        return undefined
    }
}

// Linear ------------------------------------------------------------------------------------------------------------

async function startLinear(
    root: string,
    cwd: string,
    tracker: LinearTracker,
    input: StartTaskInput,
    tools: McpToolCatalog,
): Promise<StartTask> {
    const server = tracker.mcpServer
    const issue = mcpResponsePayload(input.reads.issue.response)
    const issueId = typeof issue.uuid === "string" ? issue.uuid : undefined
    if (!issueId) throw new Error("the Linear issue read lacks its UUID")
    if (!inConfiguredTeam(tracker, issue))
        return { state: "stop", reason: `the issue isn't in the configured team ${tracker.team}; it can't start here` }
    // New work: the create set In Progress, Planning, labels, and the assignee, so only the blocker check is left.
    const created = input.reads.created
    if (created) {
        const ids = [issueId, ...(typeof issue.id === "string" ? [issue.id] : [])]
        createdTrackerItem(server, created, { provider: "linear", operation: "save_issue", ids }, tools)
    }
    const reads: Read[] = []
    const also: string[] = []
    const discussion = linearComments(server, { issueId }, input.reads.comments ?? [], tools, { next: true })
    if (discussion.state === "readRequired")
        reads.push({ ...asCall(discussion.read, tools), as: "comments", list: true })
    if (!created && !input.status) also.push("status: the issue's status name")
    if ((tracker.labels || tracker.phase) && !input.labels)
        also.push("labels: the issue label catalog and the issue's applied label IDs, with complete pagination")
    if (reads.length || also.length) return { state: "readRequired", reads, ...(also.length ? { also } : {}) }

    // A new issue counts as queued: its create already set In Progress, which routes started work elsewhere.
    const routed = await route(root, tracker, input, created ? tracker.statuses.issues.todo : input.status!, tools)
    if (routed.state !== "ready") return routed
    const facts: StartFacts = { ...routed.facts, comments: discussionFacts(discussion) }
    const kind = decideKind(routed, tracker, input.intake)
    if (!input.intake || "ask" in kind)
        return { state: "intakeRequired", facts, ...("ask" in kind ? { ask: kind.ask } : {}) }
    const umbrella = syncUmbrella(root, routed.umbrella)
    if (umbrella) return umbrella

    const initialized = await initialize(cwd, input, kind.kind, undefined, routed.planKind !== undefined, tools)
    const record = initialized.status.tracker
    if (record.provider !== "linear" || record.resource !== "issue")
        throw new Error("unreachable: a Linear start records a Linear issue")
    const gate = input.labels ? planGate(tracker, linearGateLabels(input.labels)) : undefined
    if (created)
        return started(
            tracker,
            root,
            initialized,
            { ...facts, ...(gate ? { gate } : {}) },
            [blockerCheckCall(record)],
            [],
        )
    // One save: In Progress with Planning (one write with the item's labels), the assignee, and the derived labels.
    const native = input.labels ? linearPhaseFacts(input.labels) : undefined
    const labelFacts = native?.provider === "linear" ? native : undefined
    const [activity] = planActivityWrites(
        tracker,
        { entity: "task", tracker: record },
        "inProgress",
        "planning",
        (s, operation) => call(s, operation, {}, tools).tool,
        labelFacts,
    )
    const fields: Record<string, unknown> = { ...activity.arguments, assignee: "me" }
    if (labelFacts && (tracker.labels || tracker.phase)) {
        const applied = Array.isArray(fields.labels) ? (fields.labels as string[]) : labelFacts.applied
        const labels = labelUpdateOutcome(() =>
            planLinearLabelUpdate(
                tracker.labels,
                linearPhaseGroup(tracker.phase, "task"),
                tracker.team,
                "deliverable",
                kind.kind,
                input.intake?.labels,
                { catalog: labelFacts.catalog, applied },
            ),
        )
        if ("reason" in labels) return { state: "stop", reason: labels.reason }
        fields.labels = labels.labels
    }
    const next: ProviderMutation[] = [{ tool: activity.tool, arguments: fields }, blockerCheckCall(record)]
    // The label facts are the ones read before this start's writes, so they show a gate the user set.
    return started(tracker, root, initialized, { ...facts, ...(gate ? { gate } : {}) }, next, [])
}

// Shared ------------------------------------------------------------------------------------------------------------

/** The umbrella branch a planned Task starts from, brought up to date; a result only when it can't be used. */
function syncUmbrella(root: string, branch: string | undefined): StartTask | undefined {
    if (!branch) return undefined
    const sync = syncUmbrellaBranch(root, branch)
    switch (sync.state) {
        case "current":
        case "fastForwarded":
        case "created":
            return undefined
        case "checkedOut":
        case "unpushed":
        case "ahead":
        case "diverged":
        case "missing":
            return {
                state: "stop",
                reason: `the umbrella branch ${branch} can't be used as the start (${sync.state}); run sync_umbrella_branch and follow its result`,
            }
    }
}

async function started(
    tracker: TrackerConfig,
    root: string,
    initialized: Awaited<ReturnType<typeof initializeEntity>>,
    facts: StartFacts,
    next: ProviderMutation[],
    skipped: string[],
): Promise<StartTask> {
    const status = initialized.status
    if (status.entity !== "task") throw new Error("unreachable: start_task initializes a Task")
    // Every start leaves the issue In Progress, with Planning when the tracker shows Phase (its writes, or a new Linear
    // issue's create): kept now.
    const kept = await reportItemState(
        path.join(root, initialized.directory),
        status,
        activityState(tracker, "inProgress", "planning"),
    )
    return {
        ...kept,
        state: "started",
        directory: path.relative(root, path.join(root, initialized.directory)),
        branch: { name: status.branch.name, start: status.branch.start, target: status.branch.target },
        facts,
        next,
        then:
            facts.gate?.gate === "awaitApproval"
                ? `${then(status.branch.name)} The issue carries ${facts.gate.label}: take the Planned path and wait for the user's approval after publish_plan, unless they said "just do it".`
                : then(status.branch.name),
        ...(skipped.length ? { skipped } : {}),
    }
}
