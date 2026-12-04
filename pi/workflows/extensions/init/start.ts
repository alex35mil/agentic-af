import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile, parse, type Validator } from "../../../extensions/__lib/schema.js"
import { mcpResponsePayload, resolveMcpTool, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import { DeliverableKindSchema, type DeliverableKind, PRIORITY_NOT_SET } from "../__lib/domain.js"
import { assertArtifactPersistencePrepared } from "../__lib/project-config.js"
import { syncUmbrellaBranch } from "../__lib/umbrella.js"
import { entityWorkItem } from "../integrations/blockers/index.js"
import {
    inConfiguredTeam,
    loadIntegrationRoles,
    type GitHubTracker,
    type LinearTracker,
    type TrackerConfig,
} from "../integrations/config.js"
import { githubComments, linearComments, type DiscussionPages } from "../integrations/discussion.js"
import { itemFieldEntry, requireProjectCall } from "../integrations/github/project-reads.js"
import { issueParent, type ReadRequest } from "../integrations/issue-parent.js"
import { KIND_GROUP_KEY } from "../integrations/labels/labels.js"
import {
    LabelSelectionFailure,
    LabelSelectionSchema,
    type LabelSelection,
    planGitHubLabelUpdate,
    planLinearLabelUpdate,
} from "../integrations/labels/selection.js"
import {
    LinearPhaseInputSchema,
    linearPhaseFacts,
    linearPhaseGroup,
    planPhaseMutation,
    validateGitHubPhaseField,
} from "../integrations/phase.js"
import { recordTaskDesign } from "../integrations/plan-tasks/task-design.js"
import { requireProviderCall } from "../integrations/provider-evidence.js"
import type { EntityTracker } from "../integrations/records.js"
import { EvidenceSchema } from "../integrations/resource-ids/tool.js"
import { planLifecycleMutation, type ProviderMutation } from "../integrations/tracker-fields.js"
import { initializeEntity } from "./entity.js"
import { seedInitializedEntityResourceIds } from "./resource-ids.js"
import { localParent } from "../__lib/entity.js"
import { NEXT, routeIssue } from "./route.js"

// Starts a Task from its tracker issue in one call: routes it, checks adoption, initializes it, and returns every
// remaining board call in order, so the agent runs the start as one script. It decides from the reads it's given and
// local artifacts; it calls no provider. The tools it folds (route_task, inspect_adoption, init_task,
// initialize_integration, the board's prepare tools, record_task_design) stay for the cases this doesn't cover.

// The declaration is listed in the Codemode description and sent with every request, so it stays small: reads are
// one map keyed by the `as` each `readRequired` read names, checked here against the shapes below.
const ReadsSchema = Type.Object(
    {
        issue: EvidenceSchema,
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
                    "{ title, request, slug, kind?, labels? }: the cleaned title and Request; labels from Project Policies",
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

/** A call to run: a provider call through its registered MCP tool, or a workflow tool. */
export interface Call {
    tool: string
    arguments: Record<string, unknown>
}

/** A read to run, and the key of `reads` its evidence goes under; `comments` and `parentPlan` collect every page. */
export interface Read extends Call {
    as: "hierarchy" | "parent" | "parentPlan" | "projectItem" | "comments" | "me"
}

export type StartTask =
    /** Reads to run, all independent of each other, then call start_task again with them added. */
    | { state: "readRequired"; reads: Read[]; also?: string[] }
    /** A route this step doesn't start: run the named tool or tell the user, as `next` says. */
    | { state: "handoff"; route: string; next: string; detail?: string }
    /** Stop and ask or tell the user. */
    | { state: "stop"; reason: string }
    /** Everything checks out: clean the title and Request and call again with `intake`. */
    | { state: "intakeRequired"; facts: StartFacts; ask?: string }
    | {
          state: "started"
          directory: string
          branch: { name: string; start: string; target: string }
          facts: StartFacts
          next: Call[]
          then: string
          skipped?: string[]
      }

export interface StartFacts {
    issue: string
    url: string
    title: string
    description: string
    labels: string[]
    route: "standalone" | "planTask"
    parent?: string
    kind?: DeliverableKind
    priority?: string
    comments: { author?: string; body: string }[]
}

const THEN =
    "Run next in order, in one script. On read_blockers blocked, name each open blocker and ask whether to continue anyway. Then report the start in one line and switch to the branch before implementation."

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
    switch (tracker.provider) {
        case "github":
            return startGitHub(root, cwd, tracker, input, tools)
        case "linear":
            return startLinear(root, cwd, tracker, input, tools)
    }
}

/** The operations a start can't do without. `get_me` isn't one: without it, the start skips the assignee. */
function missingOperations(tracker: TrackerConfig, tools: McpToolCatalog): string[] {
    const needed =
        tracker.provider === "github"
            ? ["issue_read", "projects_list", "projects_write", "issue_write"]
            : ["get_issue", "list_comments", "save_issue"]
    return needed.filter((operation) => resolveMcpTool(tracker.mcpServer, operation, tools).state === "unavailable")
}

const call = (server: string, operation: string, args: Record<string, unknown>, tools: McpToolCatalog): Call => {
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

function route(
    root: string,
    tracker: TrackerConfig,
    input: StartTaskInput,
    status: string,
    tools: McpToolCatalog,
): Routed {
    const { issue, hierarchy, parent, parentPlan } = input.reads
    const decided = routeIssue(root, tracker, { issue, hierarchy, parent, parentPlan, status }, tools)
    const facts = issueParent(tracker, { issue, hierarchy, parent, parentPlan }, tools, (reference) =>
        localParent(root, reference),
    ).facts
    switch (decided.route) {
        case "readRequired":
            return { state: "readRequired", reads: [{ ...asCall(decided.call, tools), as: decided.as }] }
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

function commentFacts(pages: DiscussionPages): StartFacts["comments"] {
    if (pages.state !== "complete") return []
    return pages.comments.map((comment) => {
        const user = comment.user ?? comment.author
        const author =
            user && typeof user === "object"
                ? ((user as Record<string, unknown>).login ?? (user as Record<string, unknown>).name)
                : undefined
        return {
            ...(typeof author === "string" ? { author } : {}),
            body: typeof comment.body === "string" ? comment.body : "",
        }
    })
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
    if (planned) recordTaskDesign(cwd, { entityDir: initialized.directory, evidence: issue }, tools)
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
    const fieldNames = [
        tracker.fields.status.field,
        ...(tracker.fields.priority.scope === "project" ? [tracker.fields.priority.field] : []),
        ...(tracker.fields.phase ? [tracker.fields.phase.field] : []),
    ]

    // Every read the start needs that doesn't depend on another, asked for together.
    const reads: Read[] = []
    if (!input.reads.hierarchy)
        reads.push({ ...call(server, "issue_read", { method: "get_parent", ...address }, tools), as: "hierarchy" })
    if (!input.reads.projectItem)
        reads.push({
            ...call(
                server,
                "projects_list",
                {
                    method: "list_project_items",
                    owner: tracker.project.owner,
                    owner_type: tracker.project.ownerType,
                    project_number: tracker.project.number,
                    query: `repo:${tracker.repository.owner}/${tracker.repository.repo} is:issue #${number}`,
                    field_names: fieldNames,
                },
                tools,
            ),
            as: "projectItem",
        })
    const discussion = githubComments(server, address, input.reads.comments ?? [], tools, { next: true })
    if (discussion.state === "readRequired") reads.push({ ...asCall(discussion.read, tools), as: "comments" })
    // get_me is asked for with the first batch only, so a start whose get_me failed isn't asked again.
    const meTool = resolveMcpTool(server, "get_me", tools)
    if (!input.reads.me && meTool.state === "available" && !input.reads.projectItem)
        reads.push({ tool: meTool.tool, arguments: {}, as: "me" })
    if (reads.length) return { state: "readRequired", reads }

    const item = projectItem(tracker, input.reads.projectItem!, number, fieldNames, tools)
    if (item.state === "missing")
        return {
            state: "stop",
            reason: `#${number} has no item in the configured Project; add it to the Project, or ask the user how to proceed`,
        }
    const routed = route(root, tracker, input, item.status, tools)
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
        comments: commentFacts(discussion),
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
    const next: Call[] = [planLifecycleMutation(tracker, entity, "inProgress", resolveTool)]
    if (tracker.fields.phase) {
        // Status and Phase are set together, so the read taken before the Status write gives the current Phase.
        const phase = planPhaseMutation(
            tracker,
            entity,
            "planning",
            "inProgress",
            { provider: "github", field: item.phaseField!, current: item.phase ?? null },
            resolveTool,
        )
        if (phase.nativeChanged) next.push(phase.mutation)
    }
    const skipped: string[] = []
    const update: Record<string, unknown> = {}
    const login = meLogin(server, input.reads.me, tools)
    if (login) update.assignees = [login]
    else skipped.push("assignee: get_me isn't available or failed; the GitHub registration needs the `context` toolset")
    const labels = labelUpdate(() =>
        planGitHubLabelUpdate(tracker.labels, "deliverable", kind.kind, input.intake?.labels, facts.labels),
    )
    if ("reason" in labels) return { state: "stop", reason: labels.reason }
    if (labels.changed) update.labels = labels.labels
    if (Object.keys(update).length)
        next.push(call(server, "issue_write", { method: "update", ...address, ...update }, tools))
    next.push(blockerCheck(record))
    return started(root, initialized, facts, next, skipped)
}

type ProjectItem =
    | { state: "missing" }
    | {
          state: "found"
          itemId: number
          status: string
          priority?: string
          phase?: string | null
          phaseField?: { name: string; dataType: string }
      }

/** The issue's item in the configured Project, from a filtered `list_project_items` read. */
function projectItem(
    tracker: GitHubTracker,
    evidence: Static<typeof EvidenceSchema>,
    number: number,
    fieldNames: string[],
    tools: McpToolCatalog,
): ProjectItem {
    requireProjectCall(
        { mcpServer: tracker.mcpServer, ...tracker.project },
        evidence,
        "projects_list",
        { method: "list_project_items" },
        tools,
        "Project item",
    )
    const requested = evidence.arguments.field_names
    const absent = fieldNames.filter((name) => !Array.isArray(requested) || !requested.includes(name))
    if (absent.length) throw new Error(`read the Project item with field_names including ${absent.join(", ")}`)
    const response = mcpResponsePayload(evidence.response)
    const items = Array.isArray(response.items) ? response.items : []
    const repository = `${tracker.repository.owner}/${tracker.repository.repo}`.toLowerCase()
    const matches = items.filter((entry) => {
        const content = (entry as Record<string, unknown>)?.content as Record<string, unknown> | undefined
        return (
            content?.number === number &&
            typeof content.repository === "string" &&
            content.repository.toLowerCase() === repository
        )
    }) as Record<string, unknown>[]
    if (matches.length === 0) return { state: "missing" }
    if (matches.length > 1) throw new Error(`the Project has several items for #${number}`)
    const entry = matches[0]
    const field = (name: string) => itemFieldEntry(entry, name)
    const status = field(tracker.fields.status.field)
    if (status.state === "absent" || status.value === null) throw new Error(`#${number} has no Project Status`)
    const priority =
        tracker.fields.priority.scope === "project"
            ? field(tracker.fields.priority.field)
            : { state: "absent" as const }
    const phase = tracker.fields.phase ? field(tracker.fields.phase.field) : { state: "absent" as const }
    if (tracker.fields.phase) {
        if (phase.state === "absent")
            throw new Error(`the Project item read returned no ${tracker.fields.phase.field} entry`)
        validateGitHubPhaseField(tracker.fields.phase, {
            provider: "github",
            field: { name: tracker.fields.phase.field, dataType: phase.dataType },
            current: phase.value,
        })
    }
    const id = entry.id
    if (typeof id !== "number" || !Number.isSafeInteger(id) || id < 1)
        throw new Error("the Project item has no numeric ID")
    return {
        state: "found",
        itemId: id,
        status: status.value,
        ...(priority.state === "present" && priority.value !== null ? { priority: priority.value } : {}),
        ...(phase.state === "present"
            ? { phase: phase.value, phaseField: { name: tracker.fields.phase!.field, dataType: phase.dataType } }
            : {}),
    }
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
    const reads: Read[] = []
    const also: string[] = []
    const discussion = linearComments(server, { issueId }, input.reads.comments ?? [], tools, { next: true })
    if (discussion.state === "readRequired") reads.push({ ...asCall(discussion.read, tools), as: "comments" })
    if (!input.status) also.push("status: the issue's status name")
    if ((tracker.labels || tracker.phase) && !input.labels)
        also.push("labels: the issue label catalog and the issue's applied label IDs, with complete pagination")
    if (reads.length || also.length) return { state: "readRequired", reads, ...(also.length ? { also } : {}) }

    const routed = route(root, tracker, input, input.status!, tools)
    if (routed.state !== "ready") return routed
    const facts: StartFacts = { ...routed.facts, comments: commentFacts(discussion) }
    const kind = decideKind(routed, tracker, input.intake)
    if (!input.intake || "ask" in kind)
        return { state: "intakeRequired", facts, ...("ask" in kind ? { ask: kind.ask } : {}) }
    const umbrella = syncUmbrella(root, routed.umbrella)
    if (umbrella) return umbrella

    const initialized = await initialize(cwd, input, kind.kind, undefined, routed.planKind !== undefined, tools)
    const record = initialized.status.tracker
    if (record.provider !== "linear" || record.resource !== "issue")
        throw new Error("unreachable: a Linear start records a Linear issue")
    // One save: In Progress, the authenticated user as assignee, and the labels with Planning.
    const fields: Record<string, unknown> = { state: tracker.statuses.issues.inProgress, assignee: "me" }
    if (input.labels) {
        const native = linearPhaseFacts(input.labels)
        let applied = native.provider === "linear" ? native.applied : []
        if (tracker.phase) {
            const phase = planPhaseMutation(
                tracker,
                { entity: "task", tracker: record },
                "planning",
                "inProgress",
                native,
                (s, operation) => call(s, operation, {}, tools).tool,
            )
            if (phase.assignment.provider === "linear") applied = phase.assignment.labels
        }
        const labels = labelUpdate(() =>
            planLinearLabelUpdate(
                tracker.labels,
                linearPhaseGroup(tracker.phase, "task"),
                tracker.team,
                "deliverable",
                kind.kind,
                input.intake?.labels,
                { catalog: native.provider === "linear" ? native.catalog : [], applied },
            ),
        )
        if ("reason" in labels) return { state: "stop", reason: labels.reason }
        fields.labels = labels.labels
    }
    const next: Call[] = [
        call(server, "save_issue", { id: record.external.issueId, ...fields }, tools),
        blockerCheck(record),
    ]
    return started(root, initialized, facts, next, [])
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

function labelUpdate<T>(plan: () => { labels: T[]; changed: boolean }) {
    try {
        return plan()
    } catch (error) {
        if (error instanceof LabelSelectionFailure)
            return { reason: `labels: ${error.message}; correct intake.labels, or ask the user` }
        throw error
    }
}

function blockerCheck(record: EntityTracker): Call {
    const item = entityWorkItem(record)
    if (!item) throw new Error("unreachable: a started Task has a tracker item")
    return { tool: "read_blockers", arguments: { item } }
}

function started(
    root: string,
    initialized: Awaited<ReturnType<typeof initializeEntity>>,
    facts: StartFacts,
    next: Call[],
    skipped: string[],
): StartTask {
    const status = initialized.status
    if (status.entity !== "task") throw new Error("unreachable: start_task initializes a Task")
    return {
        state: "started",
        directory: path.relative(root, path.join(root, initialized.directory)),
        branch: { name: status.branch.name, start: status.branch.start, target: status.branch.target },
        facts,
        next,
        then: THEN,
        ...(skipped.length ? { skipped } : {}),
    }
}
