import { type Static, Type } from "typebox"

import { compile } from "../../../../extensions/__lib/schema.js"
import * as project from "../../../../extensions/__lib/project.js"
import { LINEAR_IDENTIFIER_PATTERN, type LifecycleState } from "../../__lib/domain.js"
import { loadIntegrationRoles, requireTracker, type TrackerConfig } from "../config.js"
import type { EntityTracker } from "../records.js"
import { githubBlockers } from "./github.js"
import { linearBlockers } from "./linear.js"

const OneLineSchema = Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" })

// A work item by its tracker reference, never a local directory: queued work has none.
export const WorkItemSchema = Type.Union([
    Type.Object(
        {
            issue: Type.String({
                minLength: 1,
                pattern: "^[^\\r\\n]+$",
                description: "A GitHub issue as `#12`, or a Linear issue identifier such as `ENG-12`",
            }),
        },
        { additionalProperties: false },
    ),
    Type.Object(
        { project: Type.Union([OneLineSchema], { description: "A Linear Epic: its Project UUID. Linear only." }) },
        { additionalProperties: false },
    ),
])
export type WorkItemInput = Static<typeof WorkItemSchema>

export const ReadBlockersSchema = Type.Object(
    { item: Type.Union([WorkItemSchema], { description: "The work item whose blockers to read" }) },
    { additionalProperties: false },
)
export const ReadBlockersValidator = compile(ReadBlockersSchema)
export const ReadBlockedItemsSchema = Type.Object(
    { item: Type.Union([WorkItemSchema], { description: "The work item whose blocked items to read" }) },
    { additionalProperties: false },
)
export const ReadBlockedItemsValidator = compile(ReadBlockedItemsSchema)
export const BlockerRelationSchema = Type.Object(
    {
        item: Type.Union([WorkItemSchema], { description: "The blocked work item" }),
        blocker: Type.Union([WorkItemSchema], { description: "The work item that blocks it" }),
    },
    { additionalProperties: false },
)
export const BlockerRelationValidator = compile(BlockerRelationSchema)
export type BlockerRelationInput = Static<typeof BlockerRelationSchema>

/** A work item on the configured tracker. */
export type WorkItem =
    | { provider: "github"; issueNumber: number }
    | { provider: "linear"; kind: "issue"; identifier: string }
    | { provider: "linear"; kind: "project"; projectId: string }

/**
 * Where a related item stands, read fresh. `board`: its tracker Status maps to a configured lifecycle value.
 * `native`: it's off the board (not in the GitHub Project, or a Status the configuration doesn't name), so the
 * provider's own state decides.
 */
export type ItemProgress =
    | { kind: "board"; lifecycle: LifecycleState }
    | { kind: "native"; status: string | null; resolution: "open" | "completed" | "canceled" }

/** A related item: its address (null when it's outside the configured repository), and what it shows. */
export interface RelatedItem {
    item: WorkItemInput | null
    reference: string
    title: string
    url: string
    progress: ItemProgress
}

/** The one definition of an open blocker: anything not Done or Canceled. */
export function blockerState(progress: ItemProgress): "open" | "closed" {
    switch (progress.kind) {
        case "board":
            switch (progress.lifecycle) {
                case "done":
                case "canceled":
                    return "closed"
                case "backlog":
                case "todo":
                case "inProgress":
                case "inReview":
                    return "open"
            }
            break
        case "native":
            switch (progress.resolution) {
                case "completed":
                case "canceled":
                    return "closed"
                case "open":
                    return "open"
            }
    }
    throw new Error("unreachable: every progress has a state")
}

export type BlockerRefusal = "self" | "projectOnGitHub" | "mixedLinear" | "conflict"

/** A relation the tracker can't hold, or one that would replace another relation. */
export class BlockerRelationError extends Error {
    constructor(
        readonly reason: BlockerRefusal,
        message: string,
    ) {
        super(message)
        this.name = "BlockerRelationError"
    }
}

/** What a provider adapter does. Each write reads first, so a rerun after an uncertain outcome finishes. */
export interface BlockerProvider {
    /** The items that block `item`. */
    blockers(item: WorkItem): Promise<RelatedItem[]>
    /** The items `item` blocks. */
    blocked(item: WorkItem): Promise<RelatedItem[]>
    add(item: WorkItem, blocker: WorkItem): Promise<"added" | "exists">
    remove(item: WorkItem, blocker: WorkItem): Promise<"removed" | "absent">
}

export interface BlockerOptions {
    projectTrusted: boolean
    fetch?: typeof fetch
    env?: NodeJS.ProcessEnv
}

export type BlockersRead =
    | { state: "clear"; closed: RelatedItem[] }
    | { state: "blocked"; open: RelatedItem[]; closed: RelatedItem[] }

export interface BlockedItemsRead {
    // Open items this one blocks whose blockers are all closed now.
    unblocked: RelatedItem[]
    // Open items this one blocks that still wait on something.
    stillBlocked: Array<{ item: RelatedItem; open: RelatedItem[] }>
}

export async function readBlockers(cwd: string, item: WorkItemInput, options: BlockerOptions): Promise<BlockersRead> {
    const { tracker, provider } = connect(cwd, "read_blockers", options)
    return splitBlockers(await provider.blockers(workItem(tracker, item)))
}

export async function readBlockedItems(
    cwd: string,
    item: WorkItemInput,
    options: BlockerOptions,
): Promise<BlockedItemsRead> {
    const { tracker, provider } = connect(cwd, "read_blocked_items", options)
    const result: BlockedItemsRead = { unblocked: [], stillBlocked: [] }
    for (const blocked of await provider.blocked(workItem(tracker, item))) {
        // A finished item waits on nothing, and an item outside the repository isn't this workflow's.
        if (blockerState(blocked.progress) === "closed" || !blocked.item) continue
        const read = splitBlockers(await provider.blockers(workItem(tracker, blocked.item)))
        switch (read.state) {
            case "clear":
                result.unblocked.push(blocked)
                break
            case "blocked":
                result.stillBlocked.push({ item: blocked, open: read.open })
                break
        }
    }
    return result
}

export async function addBlocker(cwd: string, input: BlockerRelationInput, options: BlockerOptions) {
    const { tracker, provider } = connect(cwd, "add_blocker", options)
    const [item, blocker] = pair(tracker, input)
    return { state: await provider.add(item, blocker) }
}

export async function removeBlocker(cwd: string, input: BlockerRelationInput, options: BlockerOptions) {
    const { tracker, provider } = connect(cwd, "remove_blocker", options)
    const [item, blocker] = pair(tracker, input)
    return { state: await provider.remove(item, blocker) }
}

function splitBlockers(blockers: RelatedItem[]): BlockersRead {
    const open = blockers.filter((blocker) => blockerState(blocker.progress) === "open")
    const closed = blockers.filter((blocker) => blockerState(blocker.progress) === "closed")
    return open.length ? { state: "blocked", open, closed } : { state: "clear", closed }
}

function connect(cwd: string, operation: string, options: BlockerOptions) {
    const root = project.resolveRootDir(cwd)
    const tracker = requireTracker(loadIntegrationRoles(root), operation)
    return { tracker, provider: blockerProvider(root, tracker, options) }
}

/** The relation adapter for the configured tracker. */
export function blockerProvider(root: string, tracker: TrackerConfig, options: BlockerOptions): BlockerProvider {
    switch (tracker.provider) {
        case "github":
            return githubBlockers(root, tracker, options)
        case "linear":
            return linearBlockers(root, tracker, options)
    }
}

function pair(tracker: TrackerConfig, input: BlockerRelationInput): [WorkItem, WorkItem] {
    const item = workItem(tracker, input.item)
    const blocker = workItem(tracker, input.blocker)
    if (sameItem(item, blocker)) throw new BlockerRelationError("self", "an item can't block itself")
    if (item.provider === "linear" && blocker.provider === "linear" && item.kind !== blocker.kind)
        throw new BlockerRelationError(
            "mixedLinear",
            "Linear relates issues to issues and Projects to Projects; a Task issue and an Epic Project can't block each other",
        )
    return [item, blocker]
}

function sameItem(left: WorkItem, right: WorkItem): boolean {
    switch (left.provider) {
        case "github":
            return right.provider === "github" && left.issueNumber === right.issueNumber
        case "linear":
            if (right.provider !== "linear") return false
            switch (left.kind) {
                case "issue":
                    return right.kind === "issue" && left.identifier === right.identifier
                case "project":
                    return right.kind === "project" && left.projectId === right.projectId
            }
    }
}

/** Validates an item against the configured tracker at the boundary. */
export function workItem(tracker: TrackerConfig, input: WorkItemInput): WorkItem {
    if ("project" in input) {
        switch (tracker.provider) {
            case "github":
                throw new BlockerRelationError(
                    "projectOnGitHub",
                    "a GitHub Epic is an issue; address it as `#N`, not as a project",
                )
            case "linear":
                return { provider: "linear", kind: "project", projectId: input.project }
        }
    }
    switch (tracker.provider) {
        case "github": {
            const number = /^#([1-9][0-9]*)$/.exec(input.issue)?.[1]
            if (!number) throw new Error(`a GitHub issue is \`#N\` in the configured repository, not ${input.issue}`)
            return { provider: "github", issueNumber: Number(number) }
        }
        case "linear":
            if (!new RegExp(LINEAR_IDENTIFIER_PATTERN).test(input.issue))
                throw new Error(`a Linear issue is its identifier, such as ENG-12, not ${input.issue}`)
            return { provider: "linear", kind: "issue", identifier: input.issue }
    }
}

/**
 * The blocker step a lifecycle point needs, returned by the tool the agent already calls there, so the check doesn't
 * depend on prose the agent may skim. `none` for a local Task or with the tracker off: there are no relations.
 */
export type BlockerStep =
    | { state: "check"; tool: "read_blockers"; item: WorkItemInput; then: string }
    | { state: "report"; tool: "read_blocked_items"; item: WorkItemInput; then: string }
    | { state: "none"; reason: string }

/** An initialized entity's own work item, from its tracker record; none for a local Task. */
export function entityWorkItem(tracker: EntityTracker): WorkItemInput | undefined {
    switch (tracker.provider) {
        case "local":
            return undefined
        case "github":
            return { issue: `#${tracker.external.issueNumber}` }
        case "linear":
            switch (tracker.resource) {
                case "issue":
                    return { issue: tracker.external.identifier }
                case "project":
                    return { project: tracker.external.projectId }
            }
    }
}

/** The `read_blockers` call for a started entity's own item, as a step tool's `next` runs it. */
export function blockerCheckCall(tracker: EntityTracker): {
    tool: "read_blockers"
    arguments: { item: WorkItemInput }
} {
    const item = entityWorkItem(tracker)
    if (!item) throw new Error("unreachable: a started entity on the tracker has a tracker item")
    return { tool: "read_blockers", arguments: { item } }
}

export function blockerStep(point: "start" | "finish", tracker: EntityTracker | "trackerOff"): BlockerStep {
    if (tracker === "trackerOff") return { state: "none", reason: "The tracker is off: there are no relations." }
    const item = entityWorkItem(tracker)
    if (!item) return { state: "none", reason: "This Task is local: it has no tracker relations." }
    switch (point) {
        case "start":
            return {
                state: "check",
                tool: "read_blockers",
                item,
                then: "Before planning or implementing: on `blocked`, name each open blocker and ask whether to continue anyway. The answer holds for this run only.",
            }
        case "finish":
            return {
                state: "report",
                tool: "read_blocked_items",
                item,
                then: "Once the item is Done, list its `unblocked` items in your report. A failed read is reported in one line and undoes nothing.",
            }
    }
}

/** A configured lifecycle value with this Status name, or none. */
export function configuredLifecycle(
    values: Record<LifecycleState, string>,
    status: string,
): LifecycleState | undefined {
    return (Object.entries(values) as Array<[LifecycleState, string]>).find(([, name]) => name === status)?.[0]
}
