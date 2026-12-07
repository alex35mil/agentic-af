import { type Static, Type } from "typebox"

import { compile, parse } from "../../../../extensions/__lib/schema.js"
import {
    mcpResponsePayload,
    mcpResponseValue,
    resolveMcpTool,
    type McpToolCatalog,
} from "../../../../extensions/__lib/mcp.js"
import { PRIORITY_NOT_SET } from "../../__lib/domain.js"
import { planTaskMarker } from "../../__lib/plan-tasks.js"
import type { ReadRequired, Ready, Step, Stop } from "../../__lib/steps.js"
import type { GitHubTracker, LinearTracker } from "../config.js"
import { issueProjectItem, issueProjectItemQuery } from "../github/project-reads.js"
import { requireProviderCall } from "../provider-evidence.js"
import { EvidenceSchema } from "../resource-ids/tool.js"
import {
    type GitHubPlanChild,
    type LinearPlanChild,
    type LinkCandidate,
    parentContext,
    type ParentContext,
    type PlanChildren,
    readPlanTasks,
    reconcilePlanTaskIssues,
    type StartableTask,
} from "./issues.js"

// `process_plan_tasks`: Task issue processing for a parent (an Epic or a parent Task) as one step. It asks for the
// parent's Priority and its children, builds their facts itself, and returns reconcile_plan_task_issues' next steps
// ready to run: each create with its record, each tag record, board repair, and reorder, or the follow-up tools once
// complete. The agent calls it again after running them, until it completes. It calls no provider. A tagged existing
// issue that isn't a child yet is read under `links`, then linked before its board is repaired.

const PAGE = 100
const LINEAR_PAGE = 250

const ReadsSchema = Type.Object(
    {
        parent: Type.Optional(EvidenceSchema),
        children: Type.Optional(Type.Array(EvidenceSchema)),
        items: Type.Optional(Type.Array(EvidenceSchema)),
        links: Type.Optional(Type.Array(EvidenceSchema)),
    },
    { additionalProperties: false },
)
const ReadsValidator = compile(ReadsSchema)

export const ProcessPlanTasksSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1 }),
        reads: Type.Optional(
            Type.Unknown({
                description:
                    "Every read so far: { parent, children: [pages], items: [one per child], links: [one per linked issue] }",
            }),
        ),
    },
    { additionalProperties: false },
)
export const ProcessPlanTasksValidator = compile(ProcessPlanTasksSchema)

type Reads = Static<typeof ReadsSchema>
type ReadKey = "parent" | "children" | "items" | "links"

export type ProcessPlanTasks =
    | ReadRequired<ReadKey>
    | Stop
    | Ready<{ open: { title: string; marker: string; lifecycle: string }[]; startable: StartableTask[] }>

const AGAIN =
    "Run next in order, in one script, then call process_plan_tasks again with fresh reads (omit reads to be asked for them)."

export function processPlanTasks(
    cwd: string,
    input: Static<typeof ProcessPlanTasksSchema>,
    tools: McpToolCatalog,
): ProcessPlanTasks {
    const ctx = parentContext(cwd, input.entityDir, tools)
    const reads: Reads = input.reads === undefined ? {} : parse(ReadsValidator, input.reads)
    assertEarlierReads(reads)
    const tracker = ctx.tracker
    const gathered =
        tracker.provider === "github"
            ? githubChildren(tracker, ctx.item, reads, tools)
            : linearChildren(tracker, ctx.item, reads, tools)
    if (gathered.state !== "ready") return gathered
    const links = linkCandidates(ctx, gathered.children, reads, tools)
    if (links.state !== "ready") return links

    const plan = reconcilePlanTaskIssues(
        cwd,
        {
            entityDir: input.entityDir,
            parentPriority: gathered.parentPriority,
            children: gathered.children,
            candidates: links.candidates,
        },
        tools,
    )
    switch (plan.state) {
        case "blocked":
            return { state: "stop", reason: `${plan.task}: ${plan.reason}` }
        case "steps-needed": {
            const next: Step[] = plan.steps.map((step) => {
                switch (step.effect) {
                    case "create":
                        return {
                            ...step.mutation,
                            record: {
                                tool: "record_plan_task_issue",
                                arguments: { entityDir: input.entityDir, title: step.title },
                            },
                        }
                    case "tag":
                        return {
                            tool: "record_plan_task_issue",
                            arguments: {
                                entityDir: input.entityDir,
                                title: step.title,
                                marker: step.marker,
                                item: step.item,
                            },
                        }
                    case "addToProject":
                    case "setStatus":
                    case "setPriority":
                    case "cancel":
                    case "close":
                    case "reorder":
                    case "link":
                        return step.mutation
                }
            })
            return {
                state: "ready",
                next,
                then: AGAIN,
            }
        }
        case "complete":
            return {
                state: "ready",
                next: plan.next.map((step) => ({ tool: step.tool, arguments: { entityDir: step.entityDir } })),
                then: "Run next. Every Task has its issue; report the startable ones in one line each.",
                facts: { open: plan.open, startable: plan.startable },
            }
    }
}

/**
 * Reads accumulate: a later round's reads build on the first round's, so they come together. Without this, a call that
 * drops `parent` and `children` gets asked for them again, round after round.
 */
function assertEarlierReads(reads: Reads): void {
    const later = (["items", "links"] as const).filter((key) => reads[key] !== undefined)
    const missing = (["parent", "children"] as const).filter((key) => reads[key] === undefined)
    if (later.length && missing.length)
        throw new Error(
            `reads ${later.join(", ")} need the earlier rounds' ${missing.join(", ")} too: pass every read so far`,
        )
}

type Gathered = { state: "ready"; parentPriority: string; children: PlanChildren } | ReadRequired<ReadKey> | Stop

/**
 * The tagged, uncanceled Tasks whose issue isn't a child yet: one read each under `links`, in plan order, then their
 * facts. GitHub reads the Project item (its `content.id` is the issue ID linking needs); Linear reads the issue.
 */
function linkCandidates(
    ctx: ParentContext,
    children: PlanChildren,
    reads: Reads,
    tools: McpToolCatalog,
): { state: "ready"; candidates: LinkCandidate[] } | ReadRequired<ReadKey> {
    const known = new Set(children.issues.map((issue) => issue.marker))
    const markers = readPlanTasks(ctx).flatMap((task) => {
        const marker = planTaskMarker(task)
        return marker && !(task.issue === "tagged" && task.canceled) && !known.has(marker) ? [marker] : []
    })
    if (markers.length === 0) return { state: "ready", candidates: [] }
    const tracker = ctx.tracker
    const server = tracker.mcpServer
    const request = (marker: string) =>
        tracker.provider === "github"
            ? call(server, "projects_list", issueProjectItemQuery(tracker, Number(marker.slice(1))), tools)
            : call(server, "get_issue", { id: marker }, tools)
    const given = reads.links ?? []
    if (given.length < markers.length)
        return {
            state: "readRequired",
            reads: markers
                .slice(given.length)
                .map((marker) => ({ ...request(marker), as: "links" as const, list: true as const })),
        }
    const candidates = markers.map((marker, index): LinkCandidate => {
        const evidence = given[index]
        const expected = request(marker)
        requireProviderCall(
            evidence,
            {
                server,
                operation: tracker.provider === "github" ? "projects_list" : "get_issue",
                expected: expected.arguments,
            },
            tools,
            "linked issue",
        )
        switch (tracker.provider) {
            case "github": {
                const item = issueProjectItem(tracker, evidence, Number(marker.slice(1)), tools)
                if (item.state === "missing") return { provider: "github", marker }
                const entries = (mcpResponsePayload(evidence.response).items ?? []) as Record<string, unknown>[]
                const content = entries
                    .map((entry) => entry.content as Record<string, unknown> | undefined)
                    .find((value) => value?.number === Number(marker.slice(1)))
                if (typeof content?.id !== "number") throw new Error(`${marker}'s Project item has no issue ID`)
                return { provider: "github", marker, issueId: content.id, status: item.status }
            }
            case "linear": {
                const issue = mcpResponsePayload(evidence.response)
                if (issue.id !== marker || typeof issue.uuid !== "string")
                    throw new Error(`the linked issue read isn't ${marker}`)
                const text = (value: unknown) => (typeof value === "string" && value ? value : undefined)
                const status = text(issue.status)
                const project = text(issue.projectId)
                const parent = text(issue.parentId)
                return {
                    provider: "linear",
                    marker,
                    uuid: issue.uuid,
                    ...(status ? { status } : {}),
                    ...(project ? { project } : {}),
                    ...(parent ? { parent } : {}),
                }
            }
        }
    })
    return { state: "ready", candidates }
}

const call = (server: string, operation: string, args: Record<string, unknown>, tools: McpToolCatalog) => {
    const address = resolveMcpTool(server, operation, tools)
    if (address.state === "unavailable") throw new Error(address.reason)
    return { tool: address.tool, arguments: args }
}

// GitHub ------------------------------------------------------------------------------------------------------------

function githubChildren(
    tracker: GitHubTracker,
    item: ReturnType<typeof parentContext>["item"],
    reads: Reads,
    tools: McpToolCatalog,
): Gathered {
    if (item.provider !== "github") throw new Error("unreachable: a GitHub parent")
    // An issue-scoped Priority lives in each issue's Issue Fields, which no read here returns: without it, children
    // would look unprioritized and get the parent's Priority written over their own.
    if (tracker.fields.priority.scope === "issue")
        return {
            state: "stop",
            reason: "Priority is issue-scoped, which process_plan_tasks can't read: run Task issue processing with reconcile_plan_task_issues, reading each issue's Priority from its Issue Fields",
        }
    const server = tracker.mcpServer
    const parentNumber = item.issueNumber
    const subIssues = { method: "get_sub_issues", ...tracker.repository, issue_number: parentNumber, perPage: PAGE }

    // The parent's Project item (its Priority) and every sub-issue page come first, together.
    const first: ReadRequired<ReadKey>["reads"] = []
    if (!reads.parent)
        first.push({
            ...call(server, "projects_list", issueProjectItemQuery(tracker, parentNumber), tools),
            as: "parent",
        })
    const pages = reads.children ?? []
    const subs: Record<string, unknown>[] = []
    for (const [index, page] of pages.entries()) {
        requireProviderCall(
            page,
            { server, operation: "issue_read", expected: { ...subIssues, page: index + 1 } },
            tools,
            "sub-issue",
        )
        const value = mcpResponseValue(page.response)
        if (!Array.isArray(value)) throw new Error("a get_sub_issues page must be a list")
        subs.push(...(value as Record<string, unknown>[]))
    }
    const lastFull = pages.length > 0 && (mcpResponseValue(pages.at(-1)!.response) as unknown[]).length === PAGE
    if (pages.length === 0 || lastFull)
        first.push({
            ...call(server, "issue_read", { ...subIssues, page: pages.length + 1 }, tools),
            as: "children",
            list: true,
        })
    if (first.length) return { state: "readRequired", reads: first }

    const parent = issueProjectItem(tracker, reads.parent!, parentNumber, tools)
    if (parent.state === "missing")
        return { state: "stop", reason: `the parent #${parentNumber} has no item in the configured Project` }
    const parentPriority = parent.priority ?? PRIORITY_NOT_SET

    // Then one Project item read for each sub-issue, in order.
    const items = reads.items ?? []
    if (items.length < subs.length)
        return {
            state: "readRequired",
            reads: subs.slice(items.length).map((sub) => ({
                ...call(server, "projects_list", issueProjectItemQuery(tracker, number(sub)), tools),
                as: "items" as const,
                list: true as const,
            })),
        }
    const issues: GitHubPlanChild[] = subs.map((sub, index) => {
        const found = issueProjectItem(tracker, items[index], number(sub), tools)
        const id = sub.id
        if (typeof id !== "number") throw new Error(`#${number(sub)} has no numeric issue ID`)
        return {
            marker: `#${number(sub)}`,
            issueId: id,
            title: String(sub.title),
            onBoard: found.state === "found",
            closed: sub.state === "closed",
            ...(found.state === "found" ? { status: found.status } : {}),
            ...(found.state === "found" && found.priority ? { priority: found.priority } : {}),
        }
    })
    return { state: "ready", parentPriority, children: { provider: "github", issues } }
}

function number(sub: Record<string, unknown>): number {
    if (typeof sub.number !== "number") throw new Error("a sub-issue lacks its number")
    return sub.number
}

// Linear ------------------------------------------------------------------------------------------------------------

function linearChildren(
    tracker: LinearTracker,
    item: ReturnType<typeof parentContext>["item"],
    reads: Reads,
    tools: McpToolCatalog,
): Gathered {
    if (item.provider !== "linear") throw new Error("unreachable: a Linear parent")
    const server = tracker.mcpServer
    const scope = item.resource === "project" ? { project: item.projectId } : { parentId: item.identifier }
    const listing = {
        ...scope,
        limit: LINEAR_PAGE,
        fields: ["id", "uuid", "title", "status", "priority", "parentId"],
    }
    const parentRead =
        item.resource === "project"
            ? call(server, "get_project", { query: item.projectId }, tools)
            : call(server, "get_issue", { id: item.identifier }, tools)

    const first: ReadRequired<ReadKey>["reads"] = []
    if (!reads.parent) first.push({ ...parentRead, as: "parent" })
    const pages = reads.children ?? []
    const issues: LinearPlanChild[] = []
    let cursor: string | undefined
    for (const page of pages) {
        requireProviderCall(
            page,
            { server, operation: "list_issues", expected: { ...listing, ...(cursor ? { cursor } : {}) } },
            tools,
            "child issue",
        )
        const body = mcpResponsePayload(page.response)
        const list = Array.isArray(body.issues) ? (body.issues as Record<string, unknown>[]) : []
        for (const issue of list) issues.push(linearChild(issue))
        cursor = body.hasNextPage === true && typeof body.cursor === "string" ? body.cursor : undefined
        if (!cursor) break
    }
    if (pages.length === 0 || cursor)
        first.push({
            ...call(server, "list_issues", { ...listing, ...(cursor ? { cursor } : {}) }, tools),
            as: "children",
            list: true,
        })
    if (first.length) return { state: "readRequired", reads: first }

    requireProviderCall(
        reads.parent!,
        { server, operation: item.resource === "project" ? "get_project" : "get_issue", expected: {} },
        tools,
        "parent",
    )
    const priority = (mcpResponsePayload(reads.parent!.response).priority as Record<string, unknown> | undefined)?.value
    return { state: "ready", parentPriority: linearPriorityName(priority), children: { provider: "linear", issues } }
}

function linearChild(issue: Record<string, unknown>): LinearPlanChild {
    const marker = issue.id
    const uuid = issue.uuid
    if (typeof marker !== "string" || typeof uuid !== "string")
        throw new Error("a child issue lacks its identifier or UUID")
    const status = typeof issue.status === "string" ? issue.status : undefined
    const priority = (issue.priority as Record<string, unknown> | undefined)?.value
    const parent = typeof issue.parentId === "string" ? issue.parentId : undefined
    return {
        marker,
        uuid,
        title: String(issue.title),
        ...(status ? { status } : {}),
        ...(typeof priority === "number" && priority > 0 ? { priority: linearPriorityName(priority) } : {}),
        ...(parent ? { parent } : {}),
    }
}

/** Linear's native Priority number as the workflow's Priority name; 0 is `not set`. */
function linearPriorityName(value: unknown): string {
    switch (value) {
        case 1:
            return "Urgent"
        case 2:
            return "High"
        case 3:
            return "Medium"
        case 4:
            return "Low"
        default:
            return PRIORITY_NOT_SET
    }
}
