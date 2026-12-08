import * as fs from "node:fs"
import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile } from "../../../extensions/__lib/schema.js"
import type { LifecycleState } from "./domain.js"
import {
    entityLabel,
    type EntityStatus,
    findLocalEpic,
    findLocalTask,
    readEntityStatus,
    readPlanTaskDirectories,
} from "./entity.js"
import * as Git from "../../../extensions/__lib/git.js"
import {
    type BranchRelation,
    hasPlanTasksSection,
    parsePlanTasks,
    type PlanDocument,
    type PlanTask,
    planTaskMarker,
    readPlanTasksFile,
    tasksHeading,
} from "./plan-tasks.js"
import {
    describeTaskParent,
    type ParentTaskItem,
    type TaskTrackerParent,
    requireTrackerItem,
} from "../integrations/records.js"

// A parent is the entity that owns a planned list of Tasks: an Epic (`epic.md`, `## Tasks`) or a parent Task
// (`plan.md`, `## Subtasks`). Everything that works on a parent's Tasks (the format, acceptance, issue processing,
// starting and restoring a child, reviewing the list) goes through this model, and decides by matching its kind.

/** A parent's entity metadata. */
export type ParentStatus = Extract<EntityStatus, { entity: "epic" | "parentTask" }>

/** What kind of parent an entity is. */
export type ParentKind = ParentStatus["entity"]

/** Whether an entity is a parent, and which; a deliverable Task isn't one. */
export function asParent(status: EntityStatus): ParentStatus | undefined {
    switch (status.entity) {
        case "epic":
        case "parentTask":
            return status
        case "task":
            return undefined
    }
}

/** Where a parent keeps its Task list, and the review tool that reviews it. */
export interface ParentPlan {
    document: PlanDocument
    file: "epic.md" | "plan.md"
    /** The section that lists the Tasks. */
    heading: "## Tasks" | "## Subtasks"
    review: "review_epic" | "review_task"
    /** What messages call the parent. */
    noun: "Epic" | "parent Task"
}

export function parentPlan(kind: ParentKind): ParentPlan {
    switch (kind) {
        case "epic":
            return {
                document: "epic",
                file: "epic.md",
                heading: tasksHeading("epic"),
                review: "review_epic",
                noun: "Epic",
            }
        case "parentTask":
            return {
                document: "task",
                file: "plan.md",
                heading: tasksHeading("task"),
                review: "review_task",
                noun: "parent Task",
            }
    }
}

/** Whether a plan source lists a parent's Tasks: an Epic's `## Tasks`, or the `## Subtasks` that make a parent Task. */
export function listsParentTasks(source: string, kind: ParentKind): boolean {
    return hasPlanTasksSection(source, parentPlan(kind).document)
}

/**
 * Checks a plan's Task list parses, when it lists one, before a reviewer sees it: acceptance parses the reviewed copy,
 * so a list it can't parse would pass review and then fail to accept. Throws the parser's error.
 */
export function assertParentTasksParse(source: string, kind: ParentKind): void {
    const plan = parentPlan(kind)
    if (!hasPlanTasksSection(source, plan.document)) return
    try {
        parsePlanTasks(source, plan.document)
    } catch (error) {
        throw new Error(
            `${plan.file}'s ${plan.heading} doesn't parse, so it couldn't be accepted after review: ${error instanceof Error ? error.message : String(error)}`,
        )
    }
}

/** The parent's tracker item, as its children's creates and reads name it. */
export type ParentItem =
    | { provider: "github"; issueNumber: number }
    | { provider: "linear"; resource: "project"; projectId: string }
    | { provider: "linear"; resource: "issue"; issueId: string; identifier: string }

export function parentItem(status: ParentStatus): ParentItem {
    const tracker = requireTrackerItem(status.tracker, "a parent's Task issues")
    switch (tracker.provider) {
        case "github":
            return { provider: "github", issueNumber: tracker.external.issueNumber }
        case "linear":
            switch (tracker.resource) {
                case "project":
                    return { provider: "linear", resource: "project", projectId: tracker.external.projectId }
                case "issue":
                    return {
                        provider: "linear",
                        resource: "issue",
                        issueId: tracker.external.issueId,
                        identifier: tracker.external.identifier,
                    }
            }
    }
}

/** A local parent: its metadata, directory, and plan. */
export interface Parent {
    /** Repo-relative directory. */
    directory: string
    status: ParentStatus
    plan: ParentPlan
    /** Absolute path of the plan file. */
    planPath: string
}

/** Reads the parent at a directory; refuses an entity that isn't one. */
export async function readParent(root: string, directory: string): Promise<Parent> {
    const absolute = path.resolve(root, directory)
    const status = asParent(await readEntityStatus(absolute))
    if (!status) throw new Error(`${directory} is not a parent: an Epic, or a Task whose subtasks were accepted`)
    const plan = parentPlan(status.entity)
    return { directory: path.relative(root, absolute), status, plan, planPath: path.join(absolute, plan.file) }
}

/** The local parent a Task's tracker parent names, or the parent to restore first. */
export type LocalParentLookup =
    | { state: "found"; parent: Parent }
    | { state: "missing"; restore: { kind: "epic"; epic: Extract<TaskTrackerParent, { kind: "epic" }>["epic"] } }
    | { state: "missing"; restore: { kind: "parentTask"; task: ParentTaskItem } }

export async function findParent(
    root: string,
    parent: Exclude<TaskTrackerParent, { kind: "none" }>,
): Promise<LocalParentLookup> {
    switch (parent.kind) {
        case "epic": {
            const directory = await findLocalEpic(root, parent.epic)
            return directory
                ? { state: "found", parent: await readParent(root, directory) }
                : { state: "missing", restore: { kind: "epic", epic: parent.epic } }
        }
        case "task": {
            const found = await findLocalTask(root, parentTaskLabel(parent.task))
            return found
                ? { state: "found", parent: await readParent(root, found.directory) }
                : { state: "missing", restore: { kind: "parentTask", task: parent.task } }
        }
    }
}

/** A local parent, or an error naming what to restore first. */
export async function requireParent(
    root: string,
    parent: Exclude<TaskTrackerParent, { kind: "none" }>,
    label: string,
): Promise<Parent> {
    const lookup = await findParent(root, parent)
    switch (lookup.state) {
        case "found":
            return lookup.parent
        case "missing":
            throw new Error(
                `${label} belongs to ${describeTaskParent(parent)}, which this clone doesn't have; restore the ${lookup.restore.kind === "epic" ? "Epic" : "parent Task"} first`,
            )
    }
}

/** `#12` or `ENG-12`: a parent Task's tracker reference. */
export function parentTaskLabel(task: ParentTaskItem): string {
    switch (task.provider) {
        case "github":
            return `#${task.issueNumber}`
        case "linear":
            return task.identifier
    }
}

/** The parent's planned Tasks, from its plan file. */
export function readParentTasks(parent: Parent): PlanTask[] {
    if (!fs.existsSync(parent.planPath))
        throw new Error(`${parent.directory} has no ${parent.plan.file} yet; resume the ${parent.plan.noun} first`)
    return readPlanTasksFile(parent.planPath, parent.plan.document)
}

/** The branch relation the user accepted for a parent's children: `none` before an Epic's first acceptance. */
export function acceptedRelation(status: ParentStatus): BranchRelation {
    switch (status.entity) {
        case "epic":
            return status.accepted?.relation ?? "none"
        case "parentTask":
            return status.accepted.relation
    }
}

/**
 * Where a parent's children start from and deliver to, by its accepted relation: its base under `none`, its umbrella
 * branch under `umbrella`, or nothing yet when an `umbrella` was accepted but its branch is missing from metadata.
 */
export type ChildBase =
    | { kind: "base"; branch: string }
    | { kind: "umbrella"; branch: string }
    | { kind: "umbrellaMissing"; detail: string }

export function childBase(parent: Parent): ChildBase {
    const status = parent.status
    const relation = acceptedRelation(status)
    switch (relation) {
        case "none":
            return { kind: "base", branch: status.base }
        case "umbrella":
            return status.umbrella
                ? { kind: "umbrella", branch: status.umbrella.name }
                : {
                      kind: "umbrellaMissing",
                      detail: `the ${parent.plan.noun} accepted the umbrella relation but records no umbrella branch; accept its plan again (accept_plan_tasks) to create it`,
                  }
    }
}

/** Why a parent can't start a child now, or the branch its children start from. */
export type ParentStart =
    | { state: "ready"; branch: string; startsFrom: "base" | "umbrella" }
    /** The umbrella branch isn't in this clone yet: `sync_umbrella_branch` creates it from `origin`. */
    | { state: "syncRequired"; branch: string }
    | { state: "blocked"; reason: "routing"; detail: string }

/** The branch a parent's children start from and target, which must exist locally to start one. */
export function parentStart(root: string, parent: Parent): ParentStart {
    const base = childBase(parent)
    switch (base.kind) {
        case "umbrellaMissing":
            return { state: "blocked", reason: "routing", detail: base.detail }
        case "base":
            if (!localBranchExists(root, base.branch))
                return {
                    state: "blocked",
                    reason: "routing",
                    detail: `the ${parent.plan.noun}'s children start from ${base.branch}, which this clone doesn't have; fetch or create it first`,
                }
            return { state: "ready", branch: base.branch, startsFrom: "base" }
        case "umbrella":
            return localBranchExists(root, base.branch)
                ? { state: "ready", branch: base.branch, startsFrom: "umbrella" }
                : { state: "syncRequired", branch: base.branch }
    }
}

/**
 * The start a child restored from another clone records: the same branch `parentStart` gives, without requiring it
 * locally, since restore tracks the child's own pushed branch.
 */
export function restoredChildStart(parent: Parent): string {
    const base = childBase(parent)
    switch (base.kind) {
        case "base":
        case "umbrella":
            return base.branch
        case "umbrellaMissing":
            throw new Error(base.detail)
    }
}

function localBranchExists(root: string, branch: string): boolean {
    return Git.succeeds(root, ["show-ref", "--verify", "--quiet", `refs/heads/${branch}`])
}

/** One of a parent's planned Tasks a child issue can start as, or why it can't. */
export type PlannedChild =
    | { state: "ready"; task: Extract<PlanTask, { issue: "tagged" }> }
    | { state: "blocked"; reason: "untagged" | "canceled" | "started"; detail: string }

/** The tagged plan Task for a child marker, when it can start: not canceled, and not started in this clone. */
export async function plannedChild(parent: Parent, marker: string): Promise<PlannedChild> {
    const task = readParentTasks(parent).find((candidate) => planTaskMarker(candidate) === marker)
    if (!task || task.issue !== "tagged")
        return {
            state: "blocked",
            reason: "untagged",
            detail: `the ${parent.plan.noun}'s plan has no Task tagged ${marker}; resume the ${parent.plan.noun} to finish its issue processing`,
        }
    if (task.canceled)
        return { state: "blocked", reason: "canceled", detail: `${parent.plan.noun} Task ${marker} is canceled` }
    if ((await readPlanTaskDirectories(path.resolve(parent.planPath, ".."))).has(marker))
        return { state: "blocked", reason: "started", detail: `${marker} already has a local Task directory` }
    return { state: "ready", task }
}

const OneLineSchema = Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" })
// A tagged Task's issue and, once started, its local Task directory.
const ProgressTaskSchema = Type.Object(
    {
        marker: OneLineSchema,
        directory: Type.Optional(OneLineSchema),
    },
    { additionalProperties: false },
)
const strict = { additionalProperties: false } as const
export const PlanTaskProgressSchema = Type.Object(
    {
        // The parent's reference, `#12` or `ENG-12`, or a Linear Epic's slug.
        parent: OneLineSchema,
        items: Type.Array(
            Type.Union([
                // Issue processing hasn't created or linked this Task's issue yet.
                Type.Object({ state: Type.Literal("unpublished"), title: OneLineSchema }, strict),
                Type.Object(
                    {
                        state: Type.Literal("queued"),
                        title: OneLineSchema,
                        lifecycle: Type.Union([Type.Literal("backlog"), Type.Literal("todo")]),
                        task: ProgressTaskSchema,
                    },
                    strict,
                ),
                Type.Object(
                    {
                        state: Type.Literal("initialized"),
                        title: OneLineSchema,
                        lifecycle: Type.Union([Type.Literal("inProgress"), Type.Literal("inReview")]),
                        task: ProgressTaskSchema,
                    },
                    strict,
                ),
                Type.Object(
                    { state: Type.Literal("complete"), title: OneLineSchema, task: ProgressTaskSchema },
                    strict,
                ),
                Type.Object(
                    { state: Type.Literal("canceled"), title: OneLineSchema, task: ProgressTaskSchema },
                    strict,
                ),
            ]),
        ),
    },
    { additionalProperties: false },
)
export const PlanTaskProgressValidator = compile(PlanTaskProgressSchema)
export type PlanTaskProgress = Static<typeof PlanTaskProgressSchema>

// Progress for every planned Task of a parent, from its plan and fresh tracker lifecycle for every tagged marker. A
// local Task directory is optional detail: a Task may have started in another clone.
export async function readPlanTaskProgress(
    parent: Parent,
    trackerLifecycle: Readonly<Record<string, LifecycleState>> = {},
): Promise<PlanTaskProgress> {
    const planTasks = readParentTasks(parent)
    const directories = await readPlanTaskDirectories(path.dirname(parent.planPath))

    const progress: PlanTaskProgress = {
        parent: entityLabel(parent.status),
        items: planTasks.map((planTask) => {
            if (planTask.issue === "pending") return { state: "unpublished" as const, title: planTask.title }
            const marker = planTask.marker
            const lifecycle =
                trackerLifecycle[marker] ??
                (() => {
                    throw new Error(`tracker lifecycle is required for ${marker}`)
                })()
            const directory = directories.get(marker)
            const task = { marker, ...(directory ? { directory } : {}) }
            const title = planTask.title
            switch (lifecycle) {
                case "backlog":
                case "todo":
                    if (directory) throw new Error(`${planTask.marker} has a Task directory but is still queued`)
                    return { state: "queued" as const, title, lifecycle, task }
                case "inProgress":
                case "inReview":
                    return { state: "initialized" as const, title, lifecycle, task }
                case "done":
                    return { state: "complete" as const, title, task }
                case "canceled":
                    return { state: "canceled" as const, title, task }
            }
        }),
    }
    if (!PlanTaskProgressValidator.check(progress))
        throw new Error(`generated invalid Task progress for ${parent.directory}`)
    return progress
}

/** The tagged plan Task for a child marker, whatever its state: a restored child was started in another clone. */
export function plannedTask(parent: Parent, marker: string): Extract<PlanTask, { issue: "tagged" }> {
    const task = readParentTasks(parent).find((candidate) => planTaskMarker(candidate) === marker)
    if (!task || task.issue !== "tagged") throw new Error(`the ${parent.plan.noun}'s plan has no Task tagged ${marker}`)
    return task
}
