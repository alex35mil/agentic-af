import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile } from "../../../extensions/__lib/schema.js"
import type { McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import { type DeliverableKind, type LifecycleState, trackerReferenceLabel } from "../__lib/domain.js"
import {
    findLocalEpicForIssue,
    findLocalTask,
    localParent,
    readEntityStatus,
    resolveEntityDirectory,
    type TaskIssueIdentity,
} from "../__lib/entity.js"
import { findParent, type Parent, parentStart, plannedChild, type PlannedChild } from "../__lib/parent.js"
import { assertArtifactPersistencePrepared } from "../__lib/project-config.js"
import { lifecycleFromStatus, loadIntegrationRoles, type TrackerConfig } from "../integrations/config.js"
import { type IssueFacts, issueParent, IssueReadsSchema, type ReadRequest } from "../integrations/issue-parent.js"
import {
    describeTaskParent,
    type EpicTrackerItem,
    type ParentTaskItem,
    sameTaskParent,
    type TaskTrackerParent,
    trackerReference,
} from "../integrations/records.js"

// Decides how a `/task` request starts, from the tracker reads it's given and local artifacts, so the model
// never infers whether work is standalone or an Epic's. The tracker decides the parent; local folders only
// say what this clone already has. Reads nothing remote and writes nothing.

const OneLineSchema = Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" })

export const RouteTaskSchema = Type.Object(
    {
        target: Type.Union(
            [
                Type.Object(
                    {
                        kind: Type.Enum(["path"], { type: "string" }),
                        path: Type.Union([OneLineSchema], { description: "An existing Task directory" }),
                    },
                    { additionalProperties: false },
                ),
                Type.Object(
                    {
                        kind: Type.Enum(["issue"], { type: "string" }),
                        ...IssueReadsSchema.properties,
                        status: Type.Union([OneLineSchema], {
                            description:
                                "The issue's native Status name: the configured Project's Status field on GitHub, the issue's status on Linear",
                        }),
                    },
                    { additionalProperties: false },
                ),
                Type.Object({ kind: Type.Enum(["new"], { type: "string" }) }, { additionalProperties: false }),
            ],
            { description: "What the request names: a Task path, a tracker issue, or new work with no issue" },
        ),
    },
    { additionalProperties: false },
)
export const RouteTaskValidator = compile(RouteTaskSchema)
export type RouteTaskInput = Static<typeof RouteTaskSchema>

export type TaskRouteBlock = "untagged" | "canceled" | "routing" | "unclassified" | "finished" | "epic" | "depth"

export type TaskRoute =
    | { route: "resume"; entityDir: string }
    /**
     * One of a parent's planned Tasks: an Epic's Task or a parent Task's subtask, started from `start`: the parent's
     * base, or its umbrella branch, which `sync_umbrella_branch` brings up to date (or creates) first.
     */
    | {
          route: "planTask"
          parentDir: string
          marker: string
          kind: DeliverableKind
          start: string
          startsFrom: "base" | "umbrella"
      }
    | { route: "restoreEpic"; epic: EpicTrackerItem }
    /** The issue's parent Task started in another clone: restore it first, from its own issue. */
    | { route: "restoreParentTask"; task: ParentTaskItem }
    | { route: "restoreTask"; parent: TaskTrackerParent }
    | { route: "readRequired"; as: "hierarchy" | "parent" | "parentPlan"; call: ReadRequest }
    | { route: "standalone" }
    | { route: "new"; tracker: "on" | "off" }
    | { route: "blocked"; reason: TaskRouteBlock; detail: string }

export const NEXT: Record<TaskRoute["route"], string> = {
    resume: "Resume this Task. resume_integration returns its blocker check; run it before continuing.",
    planTask:
        "Start this planned Task (an Epic's Task or a subtask): adopt its issue and call init_task with the same reads and the plan Kind.",
    restoreEpic: "Restore the Epic (restore_epic), then call route_task again with the same reads.",
    restoreParentTask:
        "The parent Task started in another clone: route its own issue (route_task), restore it with restore_task, then call route_task again with these reads.",
    restoreTask: "The Task started in another clone: call restore_task with the same reads.",
    readRequired:
        "Run this read, then call route_task again with it added under the named key. For parentPlan, pass every page and the follow-up reads it asks for, as an array.",
    standalone: "Start a standalone Task: adopt the issue and call init_task with the same reads.",
    new: "Start new standalone work: preflight_task and create the issue, or init_local_task with the tracker off.",
    blocked: "Stop and tell the user why.",
}

export async function routeTask(
    cwd: string,
    input: RouteTaskInput,
    tools: McpToolCatalog,
): Promise<TaskRoute & { next: string }> {
    const route = await decide(cwd, input, tools)
    return { ...route, next: nextStep(route) }
}

function nextStep(route: TaskRoute): string {
    switch (route.route) {
        case "planTask":
            switch (route.startsFrom) {
                case "base":
                    return NEXT.planTask
                case "umbrella":
                    return `Its parent uses an umbrella branch: call sync_umbrella_branch with parentDir first and report its result in one line (it fast-forwards the local ${route.start}, or creates it from origin). Then: ${NEXT.planTask}`
            }
            break
        case "resume":
        case "restoreEpic":
        case "restoreParentTask":
        case "restoreTask":
        case "readRequired":
        case "standalone":
        case "new":
        case "blocked":
            return NEXT[route.route]
    }
    throw new Error("unreachable: every route has a next step")
}

async function decide(cwd: string, input: RouteTaskInput, tools: McpToolCatalog): Promise<TaskRoute> {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const roles = loadIntegrationRoles(root)
    const target = input.target
    switch (target.kind) {
        case "path": {
            const directory = resolveEntityDirectory(root, cwd, target.path)
            const status = await readEntityStatus(directory)
            switch (status.entity) {
                case "epic":
                    throw new Error(`${target.path} is an Epic; resume it with /epic`)
                case "task":
                case "parentTask":
                    return { route: "resume", entityDir: path.relative(root, directory) }
            }
            break
        }
        case "new":
            return { route: "new", tracker: roles.tracker.state }
        case "issue":
            if (roles.tracker.state !== "on")
                throw new Error(`routing an issue needs the tracker, which is off: ${roles.tracker.reason}`)
            return routeIssue(root, roles.tracker.config, target, tools)
    }
    throw new Error("unreachable: every Task target routes")
}

type IssueTarget = Extract<RouteTaskInput["target"], { kind: "issue" }>

/**
 * How a Task issue starts, from its reads and its native Status name: the configured Project's Status on GitHub, the
 * issue's status on Linear. `route_task` and `start_task` both decide through it.
 */
export async function routeIssue(
    root: string,
    tracker: TrackerConfig,
    target: Pick<IssueTarget, "issue" | "hierarchy" | "parent" | "parentPlan" | "status">,
    tools: McpToolCatalog,
): Promise<TaskRoute> {
    const { issue, hierarchy, parent, parentPlan } = target
    const result = await issueParent(tracker, { issue, hierarchy, parent, parentPlan }, tools, (reference) =>
        localParent(root, reference),
    )
    const label = result.facts.label
    const started = await startedTask(root, label)
    if (started) return { route: "resume", entityDir: started }
    const epic = await epicIssue(root, tracker, result.facts)
    if (epic) return { route: "blocked", reason: "epic", detail: `${epic}; resume it with /epic` }
    switch (result.state) {
        case "readRequired":
            return { route: "readRequired", as: result.as, call: result.read }
        case "unclassified":
            return {
                route: "blocked",
                reason: "unclassified",
                detail: `${label} is a sub-issue of #${result.parentNumber}, and no Epic Kind label is configured to tell whether #${result.parentNumber} is an Epic; ask the user`,
            }
        case "tooDeep":
            return {
                route: "blocked",
                reason: "depth",
                detail: `${label} is a sub-issue of the subtask ${result.parentLabel}; subtasks are leaves, so it can't start as a Task under it`,
            }
        case "resolved":
            break
    }

    const lifecycle = lifecycleOf(tracker, target.status)
    switch (lifecycle) {
        case "backlog":
        case "todo":
            break
        case "inProgress":
        case "inReview":
            // Started in another clone: rebuild it from the tracker instead of starting it twice.
            return { route: "restoreTask", parent: result.parent }
        case "done":
        case "canceled":
            return { route: "blocked", reason: "finished", detail: `${label} is ${lifecycle}; it can't be started` }
    }

    const owner = result.parent
    switch (owner.kind) {
        case "none":
            return { route: "standalone" }
        case "epic":
        case "task": {
            const lookup = await findParent(root, owner)
            switch (lookup.state) {
                case "found":
                    return routePlanTask(root, lookup.parent, label)
                case "missing":
                    switch (lookup.restore.kind) {
                        case "epic":
                            return { route: "restoreEpic", epic: lookup.restore.epic }
                        case "parentTask":
                            return { route: "restoreParentTask", task: lookup.restore.task }
                    }
            }
        }
    }
}

function blockedChild(child: Extract<PlannedChild, { state: "blocked" }>): TaskRoute {
    switch (child.reason) {
        case "untagged":
        case "canceled":
            return { route: "blocked", reason: child.reason, detail: child.detail }
        case "started":
            // startedTask finds a started child first; a directory under another reference is a mismatch.
            throw new Error(child.detail)
    }
}

/** A queued planned Task of a local parent: tagged in its plan, not canceled, with a start the clone has. */
async function routePlanTask(root: string, parent: Parent, marker: string): Promise<TaskRoute> {
    const child = await plannedChild(parent, marker)
    if (child.state === "blocked") return blockedChild(child)
    const start = parentStart(root, parent)
    const planTask = (branch: string) => ({
        route: "planTask" as const,
        parentDir: parent.directory,
        marker,
        kind: child.task.kind,
        start: branch,
    })
    switch (start.state) {
        case "blocked":
            return { route: "blocked", reason: start.reason, detail: start.detail }
        case "ready":
            return { ...planTask(start.branch), startsFrom: start.startsFrom }
        case "syncRequired":
            return { ...planTask(start.branch), startsFrom: "umbrella" }
    }
}

function lifecycleOf(tracker: TrackerConfig, status: string): LifecycleState {
    switch (tracker.provider) {
        case "github":
            return lifecycleFromStatus(tracker.fields.status.values, status)
        case "linear":
            return lifecycleFromStatus(tracker.statuses.issues, status)
    }
}

/**
 * Why a Task issue is an Epic now, when it is: a local Epic is on it (or, on Linear, replaced it), or it carries the
 * Epic Kind label. Every path that would start or restore a Task from an issue refuses on it.
 */
export async function epicIssue(root: string, tracker: TrackerConfig, facts: IssueFacts): Promise<string | undefined> {
    const identity: TaskIssueIdentity =
        facts.object.provider === "github"
            ? { provider: "github", issueNumber: facts.object.issueNumber }
            : { provider: "linear", issueId: facts.object.issueId }
    const local = await findLocalEpicForIssue(root, identity)
    if (local) return `${facts.label} was converted to the Epic ${local}`
    const epicLabel = tracker.labels?.groups?.kind?.values.epic?.name
    if (epicLabel && facts.labels.includes(epicLabel)) return `${facts.label} carries ${epicLabel}, so it's an Epic`
    return undefined
}

/** The local Task directory (standalone, an Epic's, or a subtask; deliverable or parent) for `label`. */
export async function startedTask(root: string, label: string): Promise<string | undefined> {
    return (await findLocalTask(root, label))?.directory
}

export const CheckTaskParentSchema = Type.Object(
    { entityDir: OneLineSchema, reads: IssueReadsSchema },
    { additionalProperties: false },
)
export const CheckTaskParentValidator = compile(CheckTaskParentSchema)
export type CheckTaskParentInput = Static<typeof CheckTaskParentSchema>

export type TaskParentCheck =
    | { state: "unchanged"; parent: TaskTrackerParent }
    | { state: "readRequired"; as: "hierarchy" | "parent" | "parentPlan"; call: ReadRequest }
    | {
          state: "changed"
          recorded: TaskTrackerParent
          tracker: TaskTrackerParent | "unclassified" | "tooDeep"
          detail: string
      }

/**
 * Compares a resumed Task's recorded parent with the one its fresh tracker reads give. A Task never changes
 * its parent, so a difference stops the work; nothing here moves or rewrites the Task.
 */
export async function checkTaskParent(
    cwd: string,
    input: CheckTaskParentInput,
    tools: McpToolCatalog,
): Promise<TaskParentCheck> {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const roles = loadIntegrationRoles(root)
    if (roles.tracker.state !== "on")
        throw new Error(`a parent check needs the tracker, which is off: ${roles.tracker.reason}`)
    const directory = resolveEntityDirectory(root, cwd, input.entityDir)
    const status = await readEntityStatus(directory)
    switch (status.entity) {
        case "epic":
            throw new Error("a parent check needs a Task")
        case "task":
        case "parentTask":
            break
    }
    if (status.tracker.provider === "local") throw new Error("a local Task has no tracker item to check")
    const result = await issueParent(roles.tracker.config, input.reads, tools, (reference) =>
        localParent(root, reference),
    )
    if (result.facts.label !== trackerReferenceLabel(trackerReference(status.tracker)))
        throw new Error(`the reads are for ${result.facts.label}, not this Task's issue`)
    const recorded = status.parent
    switch (result.state) {
        case "readRequired":
            return { state: "readRequired", as: result.as, call: result.read }
        case "unclassified":
            return {
                state: "changed",
                recorded,
                tracker: "unclassified",
                detail: `the issue is now a sub-issue of #${result.parentNumber}, which no Epic Kind label classifies`,
            }
        case "tooDeep":
            return {
                state: "changed",
                recorded,
                tracker: "tooDeep",
                detail: `the issue is now a sub-issue of the subtask ${result.parentLabel}`,
            }
        case "resolved":
            return sameTaskParent(recorded, result.parent)
                ? { state: "unchanged", parent: recorded }
                : {
                      state: "changed",
                      recorded,
                      tracker: result.parent,
                      detail: `the Task started under ${describeTaskParent(recorded)}, but the tracker now shows ${describeTaskParent(result.parent)}`,
                  }
    }
}
