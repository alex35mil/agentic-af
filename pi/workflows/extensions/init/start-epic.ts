import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile, parse, type Validator } from "../../../extensions/__lib/schema.js"
import { mcpResponsePayload, resolveMcpTool, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import { PRIORITY_NOT_SET } from "../__lib/domain.js"
import { assertArtifactPersistencePrepared } from "../__lib/project-config.js"
import type { Read as StepRead, ReadRequired, Stop } from "../__lib/steps.js"
import { blockerCheckCall } from "../integrations/blockers/index.js"
import { loadIntegrationRoles, type GitHubTracker, type LinearTracker } from "../integrations/config.js"
import { discussionFacts, githubComments, linearComments, type DiscussionComment } from "../integrations/discussion.js"
import { issueProjectItem, issueProjectItemQuery, projectAddress } from "../integrations/github/project-reads.js"
import { KIND_GROUP_KEY } from "../integrations/labels/labels.js"
import {
    LabelSelectionSchema,
    labelUpdateOutcome,
    planGitHubLabelUpdate,
    planLinearLabelUpdate,
} from "../integrations/labels/selection.js"
import {
    LinearPhaseInputSchema,
    linearPhaseFacts,
    linearPhaseGroup,
    planActivityWrites,
} from "../integrations/phase.js"
import { requireProviderCall } from "../integrations/provider-evidence.js"
import { EvidenceSchema } from "../integrations/resource-ids/tool.js"
import { planPriorityMutation, type ProviderMutation } from "../integrations/tracker-fields.js"
import { preflightIssueConversion } from "./convert.js"
import { initializeEntity } from "./entity.js"
import { seedInitializedEntityResourceIds } from "./resource-ids.js"

// Starts an Epic from its tracker item in one call, as start_task starts a Task: asks for the reads it needs, checks
// adoption, returns the facts for intake, initializes the Epic, and returns the board writes and blocker check to run
// in one script. A new Epic passes its create call as `reads.created`, which marks the item as new, so an adopted
// item still has to be queued. A queued GitHub issue with a Task Kind converts: the conversion checks run first
// (`preflightIssueConversion`), and the user confirms before the call with `convert: true`. It calls no provider. The
// tools it folds (inspect_adoption, init_github_epic, init_linear_epic, initialize_integration, the board's prepare
// tools) stay for a started Task's conversion, Linear's, and recovery.

const ReadsSchema = Type.Object(
    {
        item: EvidenceSchema,
        created: Type.Optional(EvidenceSchema),
        projectItem: Type.Optional(EvidenceSchema),
        comments: Type.Optional(Type.Array(EvidenceSchema)),
        me: Type.Optional(EvidenceSchema),
        // A conversion's parent reads, as preflight_issue_conversion takes them.
        hierarchy: Type.Optional(EvidenceSchema),
        parent: Type.Optional(EvidenceSchema),
        parentPlan: Type.Optional(Type.Array(EvidenceSchema)),
    },
    { additionalProperties: false },
)
const ReadsValidator = compile(ReadsSchema)
const IntakeSchema = Type.Object(
    {
        title: Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" }),
        request: Type.String({ minLength: 1 }),
        slug: Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" }),
        priority: Type.Optional(Type.String({ minLength: 1 })),
        labels: Type.Optional(LabelSelectionSchema),
    },
    { additionalProperties: false },
)
const IntakeValidator = compile(IntakeSchema)
const LabelFactsValidator = compile(LinearPhaseInputSchema)

export const StartEpicSchema = Type.Object(
    {
        reads: Type.Record(Type.String(), Type.Unknown(), {
            description: "{ item, created? }, then each read under its `as`",
        }),
        labels: Type.Optional(Type.Unknown({ description: "Linear: { catalog, applied }" })),
        convert: Type.Optional(Type.Boolean({ description: "Convert a Task issue once confirmed" })),
        intake: Type.Optional(
            Type.Unknown({
                description: "{ title, request, slug, priority?, labels? }",
            }),
        ),
    },
    { additionalProperties: false },
)
export const StartEpicValidator = compile(StartEpicSchema)

export type StartEpicInput = {
    reads: Static<typeof ReadsSchema>
    labels?: Static<typeof LinearPhaseInputSchema>
    convert?: boolean
    intake?: Static<typeof IntakeSchema>
}

/** Checks the loosely declared parts of `start_epic`'s input against their shapes; errors name the failing field. */
export function parseStartEpic(input: Static<typeof StartEpicSchema>): StartEpicInput {
    const part = <T>(validator: Validator<T>, value: unknown, name: string): T => {
        try {
            return parse(validator, value)
        } catch (error) {
            throw new Error(`start_epic ${name}: ${error instanceof Error ? error.message : String(error)}`)
        }
    }
    return {
        reads: part(ReadsValidator, input.reads, "reads"),
        ...(input.labels !== undefined ? { labels: part(LabelFactsValidator, input.labels, "labels") } : {}),
        ...(input.convert !== undefined ? { convert: input.convert } : {}),
        ...(input.intake !== undefined ? { intake: part(IntakeValidator, input.intake, "intake") } : {}),
    }
}

type Read = StepRead<"projectItem" | "comments" | "me" | "hierarchy" | "parent" | "parentPlan">

export interface EpicFacts {
    item: string
    url: string
    title: string
    description: string
    labels: string[]
    /** New work the agent just created, a queued item it adopts, or a queued Task issue it converts. */
    origin: "new" | "adopted" | "converted"
    priority?: string
    comments: DiscussionComment[]
}

export type StartEpic =
    | ReadRequired<Read["as"]>
    | Stop
    /** Clean the title and Request (and settle `ask` when present), then call again with `intake`. */
    | { state: "intakeRequired"; facts: EpicFacts; ask?: string }
    | {
          state: "started"
          directory: string
          facts: EpicFacts
          next: ProviderMutation[]
          then: string
          skipped?: string[]
      }

const THEN =
    "Run next in order, in one script, recording the add_project_item with record_resource_ids when it's there. On read_blockers blocked, name each open blocker and ask whether to continue anyway. Then report the start in one line and plan the Epic."

/** What a converted Epic's reply says after the usual start. */
const CONVERTED =
    " Report the conversion in the same line: the issue's Kind label became the Epic's, and gates that don't apply to an Epic dropped."

export async function startEpic(cwd: string, input: StartEpicInput, tools: McpToolCatalog): Promise<StartEpic> {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const roles = loadIntegrationRoles(root)
    if (roles.tracker.state !== "on")
        return {
            state: "stop",
            reason: `an Epic needs the tracker, which is off (${roles.tracker.reason}): offer a standalone Task instead`,
        }
    const tracker = roles.tracker.config
    switch (tracker.provider) {
        case "github":
            return startGitHub(root, cwd, tracker, input, tools)
        case "linear":
            return startLinear(root, cwd, tracker, input, tools)
    }
}

const call = (server: string, operation: string, args: Record<string, unknown>, tools: McpToolCatalog) => {
    const address = resolveMcpTool(server, operation, tools)
    if (address.state === "unavailable") throw new Error(address.reason)
    return { tool: address.tool, arguments: args }
}

/** The Deliverable Kinds whose configured `kind` label the item carries: any of them makes it Task work. */
function deliverableKinds(tracker: GitHubTracker | LinearTracker, labels: string[]): string[] {
    const values = tracker.labels?.groups?.[KIND_GROUP_KEY]?.values ?? {}
    const present = new Set(labels.map((name) => name.toLowerCase()))
    return Object.entries(values).flatMap(([kind, label]) =>
        kind !== "epic" && present.has(label.name.toLowerCase()) ? [kind] : [],
    )
}

function text(value: unknown, name: string): string {
    if (typeof value !== "string" || !value.trim()) throw new Error(`the item read lacks its ${name}`)
    return value
}

// GitHub ------------------------------------------------------------------------------------------------------------

async function startGitHub(
    root: string,
    cwd: string,
    tracker: GitHubTracker,
    input: StartEpicInput,
    tools: McpToolCatalog,
): Promise<StartEpic> {
    const server = tracker.mcpServer
    const { item: read, created } = input.reads
    const number = read.arguments.issue_number
    if (typeof number !== "number") throw new Error("the item read must be issue_read get with its issue_number")
    const address = { ...tracker.repository, issue_number: number }
    requireProviderCall(
        read,
        { server, operation: "issue_read", expected: { method: "get", ...address } },
        tools,
        "Epic",
    )
    const issue = mcpResponsePayload(read.response)
    if (issue.number !== number) throw new Error("the item read is a different issue")
    const isNew = created !== undefined && createdIssue(server, tracker, created, number, tools)
    const labels = Array.isArray(issue.labels)
        ? issue.labels.flatMap((label) =>
              typeof label === "string" ? [label] : typeof label?.name === "string" ? [label.name as string] : [],
          )
        : []
    // A Task Kind label makes it Task work: an Epic only by conversion, which checks it first.
    const converting = deliverableKinds(tracker, labels).length > 0
    if (input.convert && !converting)
        return { state: "stop", reason: `#${number} has no Task Kind label: there's nothing to convert` }
    if (converting && isNew)
        return { state: "stop", reason: `#${number} was just created with a Task Kind label: create it as an Epic` }

    const reads: Read[] = []
    if (converting && !input.reads.hierarchy)
        reads.push({
            ...call(server, "issue_read", { method: "get_parent", ...address }, tools),
            as: "hierarchy",
        })
    if (!isNew && !input.reads.projectItem)
        reads.push({
            ...call(server, "projects_list", issueProjectItemQuery(tracker, number), tools),
            as: "projectItem",
        })
    const discussion = githubComments(server, address, input.reads.comments ?? [], tools, { next: true })
    if (!isNew && discussion.state === "readRequired")
        reads.push({
            ...call(discussion.read.server, discussion.read.operation, discussion.read.arguments, tools),
            as: "comments",
            list: true,
        })
    const meTool = resolveMcpTool(server, "get_me", tools)
    if (!isNew && !input.reads.me && meTool.state === "available" && !input.reads.projectItem)
        reads.push({ tool: meTool.tool, arguments: {}, as: "me" })
    if (reads.length) return { state: "readRequired", reads }

    let itemId: number | undefined
    let priority: string | undefined
    if (!isNew) {
        const item = issueProjectItem(tracker, input.reads.projectItem!, number, tools)
        if (item.state === "missing")
            return {
                state: "stop",
                reason: `#${number} has no item in the configured Project: add it to the Project, or ask the user how to proceed`,
            }
        const { backlog, todo } = tracker.fields.status.values
        if (item.status !== backlog && item.status !== todo)
            return {
                state: "stop",
                reason: `#${number} is ${item.status}, not queued (${backlog} or ${todo}): only queued work is adopted; resume it if it's a started Epic`,
            }
        if (item.priority !== undefined && !tracker.fields.priority.values.includes(item.priority))
            return {
                state: "stop",
                reason: `#${number} has the Priority "${item.priority}", which isn't configured; ask the user which to use`,
            }
        itemId = item.itemId
        priority = tracker.fields.priority.scope === "project" ? (item.priority ?? PRIORITY_NOT_SET) : undefined
        if (converting) {
            // The conversion checks, before the user confirms: Epic parent, local Task, already an Epic, queued.
            const { hierarchy, parent, parentPlan } = input.reads
            const checked = preflightIssueConversion(
                cwd,
                {
                    issue: read,
                    hierarchy,
                    ...(parent ? { parent } : {}),
                    ...(parentPlan ? { parentPlan } : {}),
                    status: item.status,
                },
                tools,
            )
            switch (checked.state) {
                case "readRequired":
                    return {
                        state: "readRequired",
                        reads: [
                            {
                                ...call(checked.call.server, checked.call.operation, checked.call.arguments, tools),
                                as: checked.as,
                                ...(checked.as === "parentPlan" ? { list: true as const } : {}),
                            },
                        ],
                    }
                case "refused":
                    return { state: "stop", reason: checked.reason }
                case "ready":
                    if (!input.convert)
                        return {
                            state: "stop",
                            reason: `#${number} carries a Task Kind label, so it's Task work, and it can become an Epic: confirm with the user (its Kind label becomes the Epic's, and gates that don't apply drop), then call start_epic again with convert: true`,
                        }
            }
        }
    }
    const facts: EpicFacts = {
        item: `#${number}`,
        url: text(issue.html_url ?? issue.url, "URL"),
        title: text(issue.title, "title"),
        description: typeof issue.body === "string" ? issue.body : "",
        labels,
        origin: isNew ? "new" : converting ? "converted" : "adopted",
        ...(priority ? { priority } : {}),
        comments: discussionFacts(discussion),
    }
    if (!input.intake) return { state: "intakeRequired", facts }
    if (isNew && tracker.fields.priority.scope === "project" && !input.intake.priority)
        return { state: "intakeRequired", facts, ask: "pass intake.priority: the new Epic's Priority, or `not set`" }

    const initialized = await initializeEntity(
        {
            entity: "epic",
            title: input.intake.title,
            request: input.intake.request,
            slug: input.intake.slug,
            object: { issueNumber: number, issueUrl: facts.url, ...(itemId ? { projectItemId: itemId } : {}) },
        },
        { cwd, tools },
    )
    await seedInitializedEntityResourceIds(initialized, cwd)
    const record = initialized.status.tracker
    if (record.provider !== "github") throw new Error("unreachable: a GitHub Epic records a GitHub issue")
    const resolveTool = (s: string, operation: string) => call(s, operation, {}, tools).tool
    const entity = { entity: "epic" as const, tracker: record }
    const next: ProviderMutation[] = []
    const skipped: string[] = []
    if (isNew) {
        // A new issue isn't on the Project yet: add it (recorded with record_resource_ids), then its Priority.
        next.push(
            call(
                server,
                "projects_write",
                {
                    method: "add_project_item",
                    ...projectAddress({ mcpServer: server, ...tracker.project }),
                    item_owner: tracker.repository.owner,
                    item_repo: tracker.repository.repo,
                    item_type: "issue",
                    issue_number: number,
                },
                tools,
            ),
        )
        const wanted = input.intake.priority ?? PRIORITY_NOT_SET
        if (tracker.fields.priority.scope === "project" && wanted !== PRIORITY_NOT_SET)
            next.push(planPriorityMutation(tracker, entity, wanted, resolveTool))
    }
    next.push(...planActivityWrites(tracker, entity, "inProgress", "planning", resolveTool))
    if (!isNew) {
        // The create already set the assignee and labels; an adopted issue gets them here, in one update.
        const update: Record<string, unknown> = {}
        const login = meLogin(server, input.reads.me, tools)
        if (login) update.assignees = [login]
        else
            skipped.push(
                "assignee: get_me isn't available or failed; the GitHub registration needs the `context` toolset",
            )
        const planned = labelUpdateOutcome(() =>
            planGitHubLabelUpdate(tracker.labels, "epic", "epic", input.intake?.labels, labels),
        )
        if ("reason" in planned) return { state: "stop", reason: planned.reason }
        if (planned.changed) update.labels = planned.labels
        if (Object.keys(update).length)
            next.push(call(server, "issue_write", { method: "update", ...address, ...update }, tools))
    }
    next.push(blockerCheckCall(record))
    return started(root, initialized.directory, facts, next, skipped)
}

/** Whether `created` is the registered issue create that made this issue: new work, not an adoption. */
function createdIssue(
    server: string,
    tracker: GitHubTracker,
    created: Static<typeof EvidenceSchema>,
    number: number,
    tools: McpToolCatalog,
): boolean {
    requireProviderCall(
        created,
        { server, operation: "issue_write", expected: { method: "create", ...tracker.repository } },
        tools,
        "create",
    )
    const response = mcpResponsePayload(created.response)
    const url =
        typeof response.url === "string" ? response.url : typeof response.html_url === "string" ? response.html_url : ""
    const madeNumber = typeof response.number === "number" ? response.number : Number(url.split("/").pop())
    if (madeNumber !== number) throw new Error(`the create evidence made a different issue than #${number}`)
    return true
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
    input: StartEpicInput,
    tools: McpToolCatalog,
): Promise<StartEpic> {
    const server = tracker.mcpServer
    const { item: read, created } = input.reads
    if (input.convert)
        return {
            state: "stop",
            reason: "convert is for a GitHub issue; a Linear issue becomes an Epic on a new Project: follow Epic conversion",
        }
    requireProviderCall(read, { server, operation: "get_project", expected: {} }, tools, "Epic")
    const projectRead = mcpResponsePayload(read.response)
    const projectId = text(projectRead.uuid, "UUID")
    const isNew = created !== undefined && createdProject(server, created, projectId, tools)
    const teams = [projectRead.leadTeam, ...(Array.isArray(projectRead.teams) ? projectRead.teams : [])]
        .map((team) => (team && typeof team === "object" ? (team as Record<string, unknown>).name : undefined))
        .filter((name): name is string => typeof name === "string")
    if (teams.length && !teams.includes(tracker.team))
        return {
            state: "stop",
            reason: `the Project isn't in the configured team ${tracker.team}; it can't start here`,
        }
    const labels = Array.isArray(projectRead.labels)
        ? projectRead.labels.flatMap((label) =>
              typeof label === "string" ? [label] : typeof label?.name === "string" ? [label.name as string] : [],
          )
        : []

    const reads: Read[] = []
    const also: string[] = []
    const discussion = linearComments(server, { projectId }, input.reads.comments ?? [], tools, { next: true })
    if (!isNew && discussion.state === "readRequired")
        reads.push({
            ...call(discussion.read.server, discussion.read.operation, discussion.read.arguments, tools),
            as: "comments",
            list: true,
        })
    if (!isNew && (tracker.labels || tracker.phase) && !input.labels)
        also.push("labels: the Project label catalog and the Project's applied label IDs, with complete pagination")
    if (reads.length || also.length) return { state: "readRequired", reads, ...(also.length ? { also } : {}) }

    const status = (projectRead.status as Record<string, unknown> | undefined)?.name
    const priority = (projectRead.priority as Record<string, unknown> | undefined)?.name
    if (!isNew) {
        const { backlog, todo } = tracker.statuses.projects
        if (status !== backlog && status !== todo)
            return {
                state: "stop",
                reason: `the Project is ${String(status)}, not queued (${backlog} or ${todo}): only queued work is adopted; resume it if it's a started Epic`,
            }
    }
    const facts: EpicFacts = {
        item: text(projectRead.name, "name"),
        url: text(projectRead.url, "URL"),
        title: text(projectRead.name, "name"),
        description: typeof projectRead.description === "string" ? projectRead.description : "",
        labels,
        origin: isNew ? "new" : "adopted",
        ...(typeof priority === "string" ? { priority } : {}),
        comments: discussionFacts(discussion),
    }
    if (!input.intake) return { state: "intakeRequired", facts }

    const initialized = await initializeEntity(
        {
            entity: "epic",
            title: input.intake.title,
            request: input.intake.request,
            slug: input.intake.slug,
            object: { projectId, projectUrl: facts.url, createdAt: text(projectRead.createdAt, "creation time") },
        },
        { cwd, tools },
    )
    await seedInitializedEntityResourceIds(initialized, cwd)
    const record = initialized.status.tracker
    if (record.provider !== "linear" || record.resource !== "project")
        throw new Error("unreachable: a Linear Epic records a Project")
    const next: ProviderMutation[] = []
    if (!isNew) {
        // One save: In Progress with Planning (with the Project's labels), the lead, and the derived labels.
        const native = input.labels ? linearPhaseFacts(input.labels) : undefined
        const labelFacts = native?.provider === "linear" ? native : undefined
        const [activity] = planActivityWrites(
            tracker,
            { entity: "epic", tracker: record },
            "inProgress",
            "planning",
            (s, operation) => call(s, operation, {}, tools).tool,
            labelFacts,
        )
        const fields: Record<string, unknown> = { ...activity.arguments, lead: "me" }
        if (labelFacts && (tracker.labels || tracker.phase)) {
            const applied = Array.isArray(fields.labels) ? (fields.labels as string[]) : labelFacts.applied
            const planned = labelUpdateOutcome(() =>
                planLinearLabelUpdate(
                    tracker.labels,
                    linearPhaseGroup(tracker.phase, "epic"),
                    tracker.team,
                    "epic",
                    "epic",
                    input.intake?.labels,
                    { catalog: labelFacts.catalog, applied },
                ),
            )
            if ("reason" in planned) return { state: "stop", reason: planned.reason }
            fields.labels = planned.labels
        }
        next.push({ tool: activity.tool, arguments: fields })
    }
    // A new Project's create already set In Progress, Planning, Priority, the lead, and labels.
    next.push(blockerCheckCall(record))
    return started(root, initialized.directory, facts, next, [])
}

/** Whether `created` is the registered Project create that made this Project: new work, not an adoption. */
function createdProject(
    server: string,
    created: Static<typeof EvidenceSchema>,
    projectId: string,
    tools: McpToolCatalog,
) {
    requireProviderCall(created, { server, operation: "save_project", expected: {} }, tools, "create")
    if (created.arguments.id !== undefined)
        throw new Error("the create evidence updates a Project instead of creating one")
    const response = mcpResponsePayload(created.response)
    const id = response.uuid ?? response.id
    if (id !== projectId) throw new Error("the create evidence made a different Project")
    return true
}

// Shared ------------------------------------------------------------------------------------------------------------

function started(
    root: string,
    directory: string,
    facts: EpicFacts,
    next: ProviderMutation[],
    skipped: string[],
): StartEpic {
    return {
        state: "started",
        directory: path.relative(root, path.join(root, directory)),
        facts,
        next,
        then: facts.origin === "converted" ? `${THEN}${CONVERTED}` : THEN,
        ...(skipped.length ? { skipped } : {}),
    }
}
