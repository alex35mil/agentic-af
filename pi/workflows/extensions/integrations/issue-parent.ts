import { type Static, Type } from "typebox"

import { mcpResponsePayload, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import type { LocalParent, ParentIssueReference } from "../__lib/entity.js"
import { listsParentTasks } from "../__lib/parent.js"
import type { TrackerConfig } from "./config.js"
import { requireProviderCall } from "./provider-evidence.js"
import { publishedPlanLookups, restorePublishedPlan } from "./publication/published-plan.js"
import { type ParentTaskItem, type TaskTrackerParent, type TrackerObject, trackerRecordFromObject } from "./records.js"
import type { ProviderEvidence } from "./resource-ids/operations.js"
import { EvidenceSchema } from "./resource-ids/tool.js"

// A Task's parent is a tracker fact. This module turns a Task issue's tracker reads into that fact, the
// tracker object, and the facts routing and restore need; every caller (route_task, init, resume, restore)
// uses it, so no caller can pass or infer a parent of its own.
//
// A parent is an Epic, a parent Task, or nothing. GitHub: a sub-issue of an Epic-labelled issue is an Epic's Task;
// a sub-issue of another issue is a subtask when that issue is a parent Task (a local one, or one whose published
// plan lists `## Subtasks`), and standalone otherwise. Linear: a sub-issue (`parentId`) is a subtask on the same
// rule, and a top-level issue in a Project is an Epic's Task. Linear puts a sub-issue in its parent's Project, so
// `parentId` decides before `projectId`.

/** The reads that decide a Task issue's parent. GitHub needs `hierarchy`, and `parent` when it has one. */
export const IssueReadsSchema = Type.Object(
    {
        issue: Type.Union([EvidenceSchema], {
            description: "The issue's read: GitHub issue_read get, or Linear get_issue",
        }),
        hierarchy: Type.Optional(
            Type.Union([EvidenceSchema], {
                description: "GitHub: issue_read get_parent for the same issue. Required on GitHub.",
            }),
        ),
        parent: Type.Optional(
            Type.Union([EvidenceSchema], {
                description:
                    "The parent issue's read when it isn't local: GitHub issue_read get, Linear get_issue by the parentId",
            }),
        ),
        parentPlan: Type.Optional(
            Type.Array(EvidenceSchema, {
                description:
                    "The parent issue's published-plan reads, when asked: every GitHub get_comments page, or the Linear parent read, every list_documents page, and the full get_document reads they ask for",
            }),
        ),
    },
    { additionalProperties: false },
)
export type IssueReads = Static<typeof IssueReadsSchema>

/** A provider read the caller still has to run. */
export interface ReadRequest {
    server: string
    operation: string
    arguments: Record<string, unknown>
}

/** What a Task issue's reads say about it. */
export interface IssueFacts {
    object: Extract<TrackerObject, { provider: "github" } | { provider: "linear"; resource: "issue" }>
    /** `#12` or `ENG-12`: the plan marker and directory prefix. */
    label: string
    title: string
    body: string
    labels: string[]
}

/** Looks up a parent issue, a GitHub one by number or a Linear one by identifier, in this clone. */
export type LocalParentLookup = (parent: ParentIssueReference) => LocalParent | Promise<LocalParent>

export type IssueParentResult =
    | { state: "resolved"; facts: IssueFacts; parent: TaskTrackerParent }
    | {
          state: "readRequired"
          facts: IssueFacts
          read: ReadRequest
          as: "hierarchy" | "parent" | "parentPlan"
      }
    /** A sub-issue of an issue that may or may not be an Epic, with no Epic Kind label configured to tell. */
    | { state: "unclassified"; facts: IssueFacts; parentNumber: number }
    /** A sub-issue of a subtask: subtasks are leaves, so the issue has no place in the workflow. */
    | { state: "tooDeep"; facts: IssueFacts; parentLabel: string }

/** The Task issue's parent from its reads. `localParent` says what this clone already has for the parent issue. */
export async function issueParent(
    tracker: TrackerConfig,
    reads: IssueReads,
    tools: McpToolCatalog,
    localParent: LocalParentLookup,
): Promise<IssueParentResult> {
    switch (tracker.provider) {
        case "github":
            return githubParent(tracker, reads, tools, localParent)
        case "linear":
            if (reads.hierarchy) throw new Error("the hierarchy read is for GitHub; a Linear issue's parentId decides")
            return linearParent(tracker, reads, tools, localParent)
    }
}

type GitHubTracker = Extract<TrackerConfig, { provider: "github" }>
type LinearTracker = Extract<TrackerConfig, { provider: "linear" }>

/**
 * Whether the parent issue's published plan lists subtasks: it's a parent Task this clone doesn't have yet. No plan,
 * or one without `## Subtasks`, makes it an ordinary issue. Returns the next read to run when the pages aren't
 * complete.
 */
function publishesSubtasks(
    tracker: TrackerConfig,
    object: TrackerObject,
    title: string,
    pages: ProviderEvidence[] | undefined,
    tools: McpToolCatalog,
): boolean | ReadRequest {
    const record = trackerRecordFromObject(object, tracker.provider === "github" ? tracker.repository : undefined)
    const first = () => {
        const [call] = publishedPlanLookups(record, tracker.mcpServer, tools)
        return { server: tracker.mcpServer, operation: operationOf(call.tool), arguments: call.arguments }
    }
    if (!pages || pages.length === 0) return first()
    const found = restorePublishedPlan(tracker, record, title, pages, tools)
    switch (found.state) {
        case "none":
            return false
        case "found":
            return listsParentTasks(found.source, "parentTask")
    }
}

/** `mcp__<server>__<operation>` → `<operation>`, for a read request the caller runs with its own registration. */
function operationOf(tool: string): string {
    const at = tool.lastIndexOf("__")
    return at < 0 ? tool : tool.slice(at + 2)
}

async function githubParent(
    tracker: GitHubTracker,
    reads: IssueReads,
    tools: McpToolCatalog,
    localParent: LocalParentLookup,
): Promise<IssueParentResult> {
    const repository = tracker.repository
    const number = reads.issue.arguments.issue_number
    if (typeof number !== "number") throw new Error("issue evidence must name its issue_number")
    const read = (evidence: ProviderEvidence, method: string, issueNumber: number, label: string) => {
        requireProviderCall(
            evidence,
            {
                server: tracker.mcpServer,
                operation: "issue_read",
                expected: { method, ...repository, issue_number: issueNumber },
            },
            tools,
            label,
        )
        return mcpResponsePayload(evidence.response)
    }
    const request = (method: string, issueNumber: number): ReadRequest => ({
        server: tracker.mcpServer,
        operation: "issue_read",
        arguments: { method, ...repository, issue_number: issueNumber },
    })
    const issue = read(reads.issue, "get", number, "issue")
    if (issue.number !== number) throw new Error("issue read is for another issue")
    // GitHub's issue read has no numeric ID; the number and URL are the issue.
    const url = issue.html_url ?? issue.url
    if (typeof url !== "string" || !url) throw new Error("issue read lacks its URL")
    const facts: IssueFacts = {
        object: { provider: "github", issueNumber: number, issueUrl: url },
        label: `#${number}`,
        title: text(issue.title, "title"),
        body: typeof issue.body === "string" ? issue.body : "",
        labels: labelNames(issue.labels),
    }

    if (!reads.hierarchy) return { state: "readRequired", facts, read: request("get_parent", number), as: "hierarchy" }
    const hierarchy = read(reads.hierarchy, "get_parent", number, "hierarchy")
    const parent = hierarchy.parent
    if (parent === null) return { state: "resolved", facts, parent: { kind: "none" } }
    const parentNumber = typeof parent === "object" && parent ? (parent as { number?: unknown }).number : undefined
    if (typeof parentNumber !== "number")
        throw new Error("hierarchy read has no parent: expected null or the parent issue")
    const epic = { kind: "epic" as const, epic: { provider: "github" as const, issueNumber: parentNumber } }
    const task: TaskTrackerParent = { kind: "task", task: { provider: "github", issueNumber: parentNumber } }
    const resolved = (found: TaskTrackerParent): IssueParentResult => ({ state: "resolved", facts, parent: found })
    const local = await localParent({ provider: "github", issueNumber: parentNumber })
    switch (local.kind) {
        case "epic":
            return resolved(epic)
        case "parentTask":
            return resolved({ kind: "task", task: local.task })
        case "subtask":
            return { state: "tooDeep", facts, parentLabel: `#${parentNumber}` }
        case "task":
            // A local deliverable Task's sub-issues are ordinary issues until it accepts subtasks.
            return resolved({ kind: "none" })
        case "none":
            break
    }

    if (!reads.parent) return { state: "readRequired", facts, read: request("get", parentNumber), as: "parent" }
    const parentIssue = read(reads.parent, "get", parentNumber, "parent issue")
    const epicLabel = tracker.labels?.groups?.kind?.values.epic?.name
    if (!epicLabel) return { state: "unclassified", facts, parentNumber }
    if (labelNames(parentIssue.labels).includes(epicLabel)) return resolved(epic)
    // Not an Epic: a parent Task when its published plan lists subtasks, otherwise an ordinary issue.
    const parentUrl = parentIssue.html_url ?? parentIssue.url
    if (typeof parentUrl !== "string" || !parentUrl) throw new Error("parent issue read lacks its URL")
    const subtasks = publishesSubtasks(
        tracker,
        { provider: "github", issueNumber: parentNumber, issueUrl: parentUrl },
        text(parentIssue.title, "parent title"),
        reads.parentPlan,
        tools,
    )
    if (typeof subtasks === "object") return { state: "readRequired", facts, read: subtasks, as: "parentPlan" }
    // Acceptance never lets a subtask list subtasks, so a parent Task's issue here is an Epic's Task or standalone.
    return resolved(subtasks ? task : { kind: "none" })
}

async function linearParent(
    tracker: LinearTracker,
    reads: IssueReads,
    tools: McpToolCatalog,
    localParent: LocalParentLookup,
): Promise<IssueParentResult> {
    const evidence = reads.issue
    requireProviderCall(evidence, { server: tracker.mcpServer, operation: "get_issue", expected: {} }, tools, "issue")
    const issue = mcpResponsePayload(evidence.response)
    const identifier = text(issue.id, "identifier")
    const uuid = text(issue.uuid, "UUID")
    const requested = evidence.arguments.id
    if (requested !== identifier && requested !== uuid)
        throw new Error("Linear issue evidence must be get_issue for this issue's identifier or UUID")
    const projectId = optionalText(issue.projectId, "projectId")
    const parentId = optionalText(issue.parentId, "parentId")
    const gitBranchName =
        typeof issue.gitBranchName === "string" && issue.gitBranchName ? issue.gitBranchName : undefined
    const facts: IssueFacts = {
        object: {
            provider: "linear",
            resource: "issue",
            issueId: uuid,
            identifier,
            issueUrl: text(issue.url, "URL"),
            ...(gitBranchName ? { gitBranchName } : {}),
            ...(projectId ? { projectId } : {}),
        },
        label: identifier,
        title: text(issue.title, "title"),
        body: typeof issue.description === "string" ? issue.description : "",
        labels: labelNames(issue.labels),
    }
    const resolved = (found: TaskTrackerParent): IssueParentResult => ({ state: "resolved", facts, parent: found })
    // A sub-issue that isn't a planned subtask is standalone: its Project came from its parent, and an Epic's Tasks are
    // only its Project's top-level issues.
    const standalone: TaskTrackerParent = { kind: "none" }
    if (!parentId) {
        if (reads.parent || reads.parentPlan) throw new Error("the issue has no parentId, so it takes no parent reads")
        // Every Linear Project is an Epic; a top-level issue in none is standalone.
        return resolved(projectId ? { kind: "epic", epic: { provider: "linear", projectId } } : standalone)
    }
    const request: ReadRequest = {
        server: tracker.mcpServer,
        operation: "get_issue",
        arguments: { id: parentId },
    }
    const parentRead = () => {
        if (!reads.parent) return undefined
        requireProviderCall(
            reads.parent,
            { server: tracker.mcpServer, operation: "get_issue", expected: { id: parentId } },
            tools,
            "parent issue",
        )
        return mcpResponsePayload(reads.parent.response)
    }
    const local = await localParent({ provider: "linear", identifier: parentId })
    switch (local.kind) {
        case "parentTask":
            return resolved({ kind: "task", task: local.task })
        case "epic":
            throw new Error(`${parentId} is a local Epic, but a Linear Epic is a Project, never an issue`)
        case "subtask":
            return { state: "tooDeep", facts, parentLabel: parentId }
        case "task":
            // A local deliverable Task's sub-issues are ordinary issues until it accepts subtasks.
            return resolved(standalone)
        case "none":
            break
    }
    const parent = parentRead()
    if (!parent) return { state: "readRequired", facts, read: request, as: "parent" }
    const item = parentTaskItem(parent, parentId)
    const subtasks = publishesSubtasks(
        tracker,
        {
            provider: "linear",
            resource: "issue",
            issueId: item.issueId,
            identifier: item.identifier,
            issueUrl: text(parent.url, "parent URL"),
        },
        text(parent.title, "parent title"),
        reads.parentPlan,
        tools,
    )
    if (typeof subtasks === "object") return { state: "readRequired", facts, read: subtasks, as: "parentPlan" }
    // Acceptance never lets a subtask list subtasks, so a parent Task's issue here is an Epic's Task or standalone.
    return resolved(subtasks ? { kind: "task", task: item } : standalone)
}

function parentTaskItem(
    parent: Record<string, unknown>,
    parentId: string,
): Extract<ParentTaskItem, { provider: "linear" }> {
    const identifier = text(parent.id, "parent identifier")
    if (identifier !== parentId) throw new Error("parent issue read is for another issue")
    return { provider: "linear", issueId: text(parent.uuid, "parent UUID"), identifier }
}

function text(value: unknown, name: string): string {
    if (typeof value !== "string" || !value.trim()) throw new Error(`issue read lacks its ${name}`)
    return value
}

function optionalText(value: unknown, name: string): string | undefined {
    if (value === null || value === undefined) return undefined
    if (typeof value !== "string" || !value) throw new Error(`issue read has an invalid ${name}`)
    return value
}

function labelNames(value: unknown): string[] {
    const nodes = Array.isArray(value)
        ? value
        : value && typeof value === "object" && Array.isArray((value as { nodes?: unknown }).nodes)
          ? (value as { nodes: unknown[] }).nodes
          : []
    return nodes.flatMap((label) =>
        typeof label === "string"
            ? [label]
            : label && typeof label === "object" && typeof (label as { name?: unknown }).name === "string"
              ? [(label as { name: string }).name]
              : [],
    )
}
