import * as fs from "node:fs"
import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile } from "../../../../extensions/__lib/schema.js"
import {
    getMcpToolName,
    mcpResponsePayload,
    requireMcpTool,
    type McpToolCatalog,
} from "../../../../extensions/__lib/mcp.js"
import * as project from "../../../../extensions/__lib/project.js"
import { type LifecycleState, PRIORITY_NOT_SET } from "../../__lib/domain.js"
import type { TrackerItem } from "../../../../extensions/__lib/agent.js"
import {
    entityItem,
    readPlanTaskDirectories,
    resolveEntityDirectory,
    type TaskIssue,
    TaskIssueSchema,
} from "../../__lib/entity.js"
import { entityRelations, githubItemId, linearIssueId } from "../../__lib/entity-record.js"
import { type Parent, type ParentItem, parentItem, readParent, readParentTasks } from "../../__lib/parent.js"
import { assertAcceptedTaskList } from "../../__lib/plan-task-acceptance.js"
import { type PlanTask, planTaskMarker, tagPlanTask } from "../../__lib/plan-tasks.js"
import { assertArtifactPersistencePrepared } from "../../__lib/project-config.js"
import {
    assertConfiguredPriority,
    type GitHubTracker,
    lifecycleFromStatus,
    type LinearTracker,
    loadIntegrationRoles,
    requireTracker,
    type TrackerConfig,
} from "../config.js"
import { registeredCredentialEnvironment } from "../mcp.js"
import { assertEntityTracker } from "../policy.js"
import { linearPriorityNumber } from "../records.js"
import { githubProjectFieldWrite, githubPriorityWrite } from "../tracker-fields.js"
import { linearClientFor, type LinearClient } from "../linear/client.js"
import { LabelSelectionFailure, selectedLabelNames } from "../labels/selection.js"
import { EvidenceSchema } from "../resource-ids/tool.js"

const OneLineSchema = Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" })

// Fresh native facts shared by a child issue on either tracker. Omit status or priority
// only for an observed empty leaf.
const childFacts = {
    title: OneLineSchema,
    status: Type.Optional(
        Type.String({
            minLength: 1,
            pattern: "^[^\\r\\n]+$",
            description: "Native Status name; omit when empty or off the board",
        }),
    ),
    priority: Type.Optional(
        Type.String({
            minLength: 1,
            pattern: "^[^\\r\\n]+$",
            description: "Native Priority name; omit when empty",
        }),
    ),
}

// A GitHub sub-issue of the parent (an Epic or a parent Task) with its configured Project item fields.
export const GitHubPlanChildSchema = Type.Object(
    {
        marker: Type.String({ pattern: "^#[1-9][0-9]*$", description: "`#N`" }),
        issueId: Type.Integer({ minimum: 1, description: "The numeric issue ID (`id`), not the number" }),
        ...childFacts,
        onBoard: Type.Boolean({ description: "The issue has an item in the configured Project" }),
        closed: Type.Boolean({ description: "The issue state is closed" }),
    },
    { additionalProperties: false },
)
export type GitHubPlanChild = Static<typeof GitHubPlanChildSchema>

// A Linear issue in the Epic's Project, or a sub-issue of the parent Task. Linear puts a parent Task's sub-issues in
// its Project too, so the parent tells an Epic's Tasks (no parent) from their subtasks.
export const LinearPlanChildSchema = Type.Object(
    {
        marker: Type.String({ pattern: "^[A-Z][A-Z0-9]*-[1-9][0-9]*$", description: "`ENG-N`" }),
        uuid: Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$", description: "The issue's `uuid` from the read" }),
        ...childFacts,
        parent: Type.Optional(
            Type.String({
                pattern: "^[A-Z][A-Z0-9]*-[1-9][0-9]*$",
                description: "The issue's `parentId` identifier from the read; omit when it has none",
            }),
        ),
    },
    { additionalProperties: false },
)
export type LinearPlanChild = Static<typeof LinearPlanChildSchema>

export const PlanChildrenSchema = Type.Union([
    Type.Object(
        {
            provider: Type.Enum(["github"], { type: "string" }),
            issues: Type.Array(GitHubPlanChildSchema, {
                description:
                    "Every sub-issue of the parent's issue, in `get_sub_issues` order across all pages, with its configured Project Status and Priority",
            }),
        },
        { additionalProperties: false },
    ),
    Type.Object(
        {
            provider: Type.Enum(["linear"], { type: "string" }),
            issues: Type.Array(LinearPlanChildSchema, {
                description:
                    "An Epic: every issue in its Project. A parent Task: every sub-issue (`list_issues` with `parentId`). Complete pagination, any order",
            }),
        },
        { additionalProperties: false },
    ),
])
export type PlanChildren = Static<typeof PlanChildrenSchema>

type ChildFacts = GitHubPlanChild | LinearPlanChild

/**
 * An existing issue the plan tags that isn't a child of the parent yet, from its own read: what linking it needs. A
 * GitHub issue's numeric ID comes from its Project item, so an off-board issue has none until it's added.
 */
export type LinkCandidate =
    | { provider: "github"; marker: string; issueId?: number; status?: string }
    | { provider: "linear"; marker: string; uuid: string; status?: string; project?: string; parent?: string }

export const ReconcilePlanTaskIssuesSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1, description: "The parent's directory: an Epic or a parent Task" }),
        parentPriority: Type.String({
            minLength: 1,
            description: "The parent's native Priority, read fresh, or `not set`",
        }),
        children: PlanChildrenSchema,
    },
    { additionalProperties: false },
)
export const ReconcilePlanTaskIssuesValidator = compile(ReconcilePlanTaskIssuesSchema)
export type ReconcilePlanTaskIssuesInput = Static<typeof ReconcilePlanTaskIssuesSchema>

export const RecordPlanTaskIssueSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1 }),
        title: OneLineSchema,
        // The issue's marker; with create evidence, code takes it from the response, so it may be left out.
        marker: Type.Optional(Type.String({ minLength: 1 })),
        // The clear-success create call; omitted when tagging a matched existing child.
        evidence: Type.Optional(EvidenceSchema),
        // A tag step's `item`, passed on as returned: the matched issue's identity.
        item: Type.Optional(TaskIssueSchema.properties.item),
    },
    { additionalProperties: false },
)
export const RecordPlanTaskIssueValidator = compile(RecordPlanTaskIssueSchema)
export type RecordPlanTaskIssueInput = Static<typeof RecordPlanTaskIssueSchema>

type Mutation = { tool: string; arguments: Record<string, unknown> }
type PendingTask = Extract<PlanTask, { issue: "pending" }>
export type PlanTaskIssueStep =
    | { title: string; effect: "create"; mutation: Mutation }
    | { title: string; marker: string; effect: "tag"; item: TaskIssue["item"] }
    | {
          title: string
          marker: string
          effect: "addToProject" | "setStatus" | "setPriority" | "cancel" | "close" | "reorder" | "link"
          mutation: Mutation
      }
/** A tool to run once every Task has its issue, in order. */
export interface PlanTaskIssueNextStep {
    tool: "order_linear_plan_task_issues" | "sync_plan_task_blockers"
    entityDir: string
}
/** A planned Task whose issue isn't Done or Canceled yet: the parent can't ship its umbrella branch until none is. */
export interface OpenPlanTask {
    title: string
    marker: string
    lifecycle: Exclude<LifecycleState, "done" | "canceled">
}
/**
 * A queued planned Task whose plan blockers are all Done: it can start now, from any session. `read` is the issue read
 * `start_task` takes; blockers outside the plan are `start_task`'s own check.
 */
export interface StartableTask {
    title: string
    marker: string
    read: Mutation
}
export type PlanTaskIssuePlan =
    | { state: "complete"; next: PlanTaskIssueNextStep[]; open: OpenPlanTask[]; startable: StartableTask[] }
    | { state: "steps-needed"; steps: PlanTaskIssueStep[] }
    | { state: "blocked"; steps: PlanTaskIssueStep[]; task: string; reason: string }

/** A parent (`__lib/parent.ts`) on the configured tracker, with its accepted Task list matching its plan. */
export interface ParentContext {
    root: string
    /** Absolute directory. */
    directory: string
    parent: Parent
    item: ParentItem
    tracker: TrackerConfig
    tools: McpToolCatalog
}
type Context = ParentContext

export async function parentContext(cwd: string, entityDir: string, tools: McpToolCatalog): Promise<ParentContext> {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const tracker = requireTracker(loadIntegrationRoles(root), "Task issue processing")
    const directory = resolveEntityDirectory(root, cwd, entityDir)
    const parent = await readParent(root, directory)
    assertEntityTracker(parent.status, tracker)
    if (!fs.existsSync(parent.planPath)) throw new Error(`the parent has no ${parent.plan.file}`)
    // Only an accepted Task list creates, links, or cancels issues.
    assertAcceptedTaskList(parent.status, fs.readFileSync(parent.planPath, "utf-8"))
    return { root, directory, parent, item: parentItem(parent.status), tracker, tools }
}

/** The parent's planned Tasks, from its plan file. */
export function readPlanTasks(ctx: ParentContext): PlanTask[] {
    return readParentTasks(ctx.parent)
}

// Reconciles the whole accepted plan against fresh tracker facts. It keeps no saved
// progress, so a first run and every retry apply the same rules to each Task in order.
export async function reconcilePlanTaskIssues(
    cwd: string,
    input: ReconcilePlanTaskIssuesInput & { candidates?: LinkCandidate[] },
    tools: McpToolCatalog,
): Promise<PlanTaskIssuePlan> {
    const ctx = await parentContext(cwd, input.entityDir, tools)
    const candidates = new Map((input.candidates ?? []).map((candidate) => [candidate.marker, candidate]))
    assertConfiguredPriority(ctx.tracker, input.parentPriority)
    const tasks = readPlanTasks(ctx)
    const children = input.children
    const tracker = ctx.tracker
    const mismatch = () => new Error(`children are ${children.provider} issues, but the tracker is ${tracker.provider}`)
    switch (tracker.provider) {
        case "github":
            if (children.provider !== "github") throw mismatch()
            return reconcile(ctx, tasks, children.issues, githubCalls(ctx, tracker, input.parentPriority), candidates)
        case "linear":
            if (children.provider !== "linear") throw mismatch()
            return reconcile(
                ctx,
                tasks,
                linearChildren(ctx.item, children.issues),
                linearCalls(ctx, tracker, input.parentPriority),
                candidates,
            )
    }
}

/**
 * A Linear parent's own children. An Epic's Project also holds its Tasks' subtasks, which Linear puts in the Project
 * with their parent Task, so an Epic keeps only the issues with no parent; a parent Task keeps its own sub-issues.
 */
function linearChildren(item: ParentItem, issues: LinearPlanChild[]): LinearPlanChild[] {
    switch (item.provider) {
        case "github":
            throw new Error("Linear children need a Linear parent")
        case "linear":
            switch (item.resource) {
                case "project":
                    return issues.filter((issue) => issue.parent === undefined)
                case "issue":
                    for (const issue of issues)
                        if (issue.parent !== item.identifier)
                            throw new Error(`${issue.marker} isn't a sub-issue of ${item.identifier}`)
                    return issues
            }
    }
}

async function reconcile<C extends ChildFacts>(
    ctx: Context,
    tasks: PlanTask[],
    issues: C[],
    native: NativeCalls<C>,
    candidates: Map<string, LinkCandidate> = new Map(),
): Promise<PlanTaskIssuePlan> {
    const children = new Map<string, C>()
    for (const child of issues) {
        if (children.has(child.marker)) throw new Error(`children list repeats ${child.marker}`)
        children.set(child.marker, child)
    }
    const r: Reconciliation<C> = {
        children,
        planned: new Set(tasks.flatMap((task) => planTaskMarker(task) ?? [])),
        started: await readPlanTaskDirectories(ctx.directory),
        native,
        lifecycle: lifecycleOf(ctx),
        candidates,
    }
    const steps: PlanTaskIssueStep[] = []
    for (const task of tasks) {
        try {
            steps.push(...reconcileTask(task, r))
        } catch (error) {
            const reason = error instanceof Error ? error.message : String(error)
            return { state: "blocked", steps, task: task.title, reason }
        }
    }
    // Creates append new children, so the order is settled only once every Task is.
    if (steps.length === 0) steps.push(...native.order(tasks, issues))
    if (steps.length) return { state: "steps-needed", steps }
    await recordPlannedChildren(
        ctx,
        tasks.flatMap((task) => {
            const marker = planTaskMarker(task)
            if (!marker) return []
            const child = requireChild(marker, r)
            return [{ marker, item: native.item(child), title: child.title }]
        }),
    )
    return {
        state: "complete",
        next: nextSteps(ctx),
        open: openTasks(tasks, r),
        startable: startableTasks(tasks, r),
    }
}

/** A tagged Task's issue as the parent's children name it: its marker, stable identity, and title. */
type PlannedChild = TaskIssue & { title: string }

/**
 * Records the parent's planned children in piton's daemon (`children_planned`), in plan order, when they changed. Every
 * child recorded before stays listed (the daemon refuses a dropped one): one the plan no longer tags keeps its place
 * after the tagged ones.
 */
async function recordPlannedChildren(ctx: Context, planned: PlannedChild[]): Promise<void> {
    const view = await entityRelations(ctx.directory).byDirectory(ctx.directory)
    const items = planned.map((child) => plannedItem(ctx, child))
    const listed = new Set(items.map((item) => item.id))
    const kept = view.children
        .filter((child) => !listed.has(child.id))
        .map((child) => ({
            id: child.id,
            title: child.title,
            ...(child.reference ? { reference: child.reference } : {}),
        }))
    const next = [...items, ...kept]
    const same =
        next.length === view.children.length &&
        next.every((item, index) => {
            const child = view.children[index]
            return child.id === item.id && child.title === item.title && child.reference === item.reference
        })
    if (same) return
    await entityRelations(ctx.directory).childrenPlanned(parentItemId(ctx), next)
}

/** Adds or replaces one Task's issue among the parent's recorded children, keeping the rest in their order. */
async function recordTaskIssue(ctx: Context, child: PlannedChild): Promise<void> {
    const view = await entityRelations(ctx.directory).byDirectory(ctx.directory)
    const item = plannedItem(ctx, child)
    const others = view.children
        .filter((existing) => existing.id !== item.id)
        .map((existing) => ({
            id: existing.id,
            title: existing.title,
            ...(existing.reference ? { reference: existing.reference } : {}),
        }))
    await entityRelations(ctx.directory).childrenPlanned(parentItemId(ctx), [...others, item])
}

function plannedItem(ctx: Context, child: PlannedChild): TrackerItem {
    switch (child.item.provider) {
        case "github": {
            if (ctx.tracker.provider !== "github") throw new Error("a GitHub child needs the GitHub tracker")
            const id = githubItemId(ctx.tracker.repository, child.item.issueNumber)
            return { id, reference: child.marker, title: child.title }
        }
        case "linear":
            return { id: linearIssueId(child.item.issueId), reference: child.marker, title: child.title }
    }
}

/** The parent's own item ID. */
function parentItemId(ctx: Context): string {
    const item = entityItem(ctx.parent.status)
    if (!item) throw new Error("a parent has a tracker item")
    return item.id
}

/**
 * The planned Tasks still open once processing is complete. Every Task then has its issue on the board, and every
 * canceled one is Canceled, so only the lifecycles of the others decide.
 */
function openTasks<C extends ChildFacts>(tasks: PlanTask[], r: Reconciliation<C>): OpenPlanTask[] {
    return tasks.flatMap((task) => {
        if (task.issue === "pending" || task.canceled) return []
        const lifecycle = r.lifecycle(requireChild(task.marker, r).status)
        switch (lifecycle) {
            case "done":
            case "canceled":
                return []
            case "backlog":
            case "todo":
            case "inProgress":
            case "inReview":
                return [{ title: task.title, marker: task.marker, lifecycle }]
            case undefined:
                throw new Error(`${task.marker} is off the board after processing completed`)
        }
    })
}

/** The queued Tasks whose plan blockers are all Done, in plan order. */
function startableTasks<C extends ChildFacts>(tasks: PlanTask[], r: Reconciliation<C>): StartableTask[] {
    const done = new Set(
        tasks.flatMap((task) =>
            task.issue !== "pending" && r.lifecycle(requireChild(task.marker, r).status) === "done" ? [task.title] : [],
        ),
    )
    return tasks.flatMap((task) => {
        if (task.issue === "pending" || task.canceled) return []
        const child = requireChild(task.marker, r)
        const lifecycle = r.lifecycle(child.status)
        switch (lifecycle) {
            case "backlog":
            case "todo":
                break
            case "inProgress":
            case "inReview":
            case "done":
            case "canceled":
            case undefined:
                return []
        }
        if (!task.blockedBy.every((title) => done.has(title))) return []
        return [{ title: task.title, marker: task.marker, read: r.native.issueRead(child) }]
    })
}

// Linear orders its Project's issues through its own tool; every tracker then syncs the graph.
function nextSteps(ctx: Context): PlanTaskIssueNextStep[] {
    const entityDir = path.relative(ctx.root, ctx.directory)
    const sync = { tool: "sync_plan_task_blockers" as const, entityDir }
    switch (ctx.tracker.provider) {
        case "github":
            return [sync]
        case "linear":
            return [{ tool: "order_linear_plan_task_issues", entityDir }, sync]
    }
}

interface Reconciliation<C extends ChildFacts> {
    children: Map<string, C>
    planned: Set<string>
    started: Map<string, string>
    native: NativeCalls<C>
    lifecycle: (status: string | undefined) => LifecycleState | undefined
    /** Tagged issues that aren't children yet, read for linking. */
    candidates: Map<string, LinkCandidate>
}

function reconcileTask<C extends ChildFacts>(task: PlanTask, r: Reconciliation<C>): PlanTaskIssueStep[] {
    if (task.issue === "pending") {
        // A child whose marker the plan already carries belongs to another Task.
        const matches = [...r.children.values()].filter(
            (child) => !r.planned.has(child.marker) && child.title === task.title,
        )
        if (matches.length > 1)
            throw new Error(`several child issues match this title: ${matches.map((m) => m.marker).join(", ")}`)
        if (matches.length === 0) return [{ title: task.title, effect: "create", mutation: r.native.create(task) }]
        // Check the match before tagging, so a started issue is never linked.
        const marker = matches[0].marker
        const repairs = queuedChild(task.title, marker, r)
        r.planned.add(marker)
        return [{ title: task.title, marker, effect: "tag", item: r.native.item(matches[0]) }, ...repairs]
    }
    const marker = task.marker
    // A tagged existing issue that isn't a child yet is linked first; the next round repairs its board.
    if (!task.canceled && !r.children.has(marker)) return linkChild(task.title, marker, r)
    if (task.canceled) {
        const child = requireChild(marker, r)
        const lifecycle = r.lifecycle(child.status)
        // A started Task can be canceled too; its branch, PR, and local directory stay as they are.
        switch (lifecycle) {
            case "canceled":
                return r.native.closeIfOpen(task.title, child)
            case "backlog":
            case "todo":
            case "inProgress":
            case "inReview":
                return r.native.cancel(task.title, marker)
            case "done":
                throw new Error(`${marker} is ${child.status}; a Done Task can't be canceled`)
            case undefined:
                throw new Error(`${marker} is off the board; add it to the board before canceling it`)
        }
    }
    const child = requireChild(marker, r)
    // The tracker decides whether a Task has started; it may have started in another clone.
    const lifecycle = r.lifecycle(child.status)
    if (lifecycle === "inProgress" || lifecycle === "inReview" || lifecycle === "done") return []
    if (r.started.has(marker))
        throw new Error(`${marker} has a local Task directory but its issue is ${child.status ?? "off the board"}`)
    return queuedChild(task.title, marker, r)
}

// A tagged Task that hasn't started: a child of this parent, with its board setup
// completed, still queued or already canceled.
function queuedChild<C extends ChildFacts>(title: string, marker: string, r: Reconciliation<C>): PlanTaskIssueStep[] {
    const child = requireChild(marker, r)
    const lifecycle = r.lifecycle(child.status)
    // Canceled on the tracker is a terminal outcome; never pull it back into Todo.
    if (lifecycle === "canceled") return []
    if (lifecycle !== undefined && lifecycle !== "backlog" && lifecycle !== "todo")
        throw new Error(`${marker} is ${child.status} and can't be linked as a queued Task`)
    return r.native.repairBoard(title, child)
}

/**
 * Links a tagged issue that isn't a child yet, from its own read: only a queued issue that sits nowhere else. Without
 * the read, processing asks for it first (`process_plan_tasks`); nothing is written before it.
 */
function linkChild<C extends ChildFacts>(title: string, marker: string, r: Reconciliation<C>): PlanTaskIssueStep[] {
    const candidate = r.candidates.get(marker)
    if (!candidate)
        throw new Error(`${marker} is not a child issue of this parent: link it as a child first, then process again`)
    const lifecycle = r.lifecycle(candidate.status)
    if (lifecycle !== undefined && lifecycle !== "backlog" && lifecycle !== "todo")
        throw new Error(`${marker} is ${candidate.status} and can't be linked as a queued Task`)
    return r.native.link(title, candidate)
}

function requireChild<C extends ChildFacts>(marker: string, r: Reconciliation<C>): C {
    const child = r.children.get(marker)
    if (!child) throw new Error(`${marker} is not a child issue of this parent`)
    return child
}

function lifecycleOf(ctx: Context) {
    const values = ctx.tracker.provider === "github" ? ctx.tracker.fields.status.values : ctx.tracker.statuses.issues
    return (status: string | undefined): LifecycleState | undefined =>
        status === undefined ? undefined : lifecycleFromStatus(values, status)
}

interface NativeCalls<C extends ChildFacts> {
    // The new issue's body is the Task's design; from then on the issue holds it.
    create(task: PendingTask): Mutation
    repairBoard(title: string, child: C): PlanTaskIssueStep[]
    cancel(title: string, marker: string): PlanTaskIssueStep[]
    closeIfOpen(title: string, child: C): PlanTaskIssueStep[]
    // Puts the children in plan order; runs only once every Task is settled.
    order(tasks: readonly PlanTask[], children: readonly C[]): PlanTaskIssueStep[]
    // The child's stable identity, as the parent records it in `taskIssues`.
    item(child: C): TaskIssue["item"]
    // The child's issue read, as `start_task` takes it.
    issueRead(child: C): Mutation
    // Makes a queued existing issue a child of the parent; `link` steps, or a board add first when it needs one.
    link(title: string, candidate: LinkCandidate): PlanTaskIssueStep[]
}

/** One move toward the target order: put `marker` directly before or after another child. */
export type ChildMove = { marker: string } & ({ before: string } | { after: string })

/**
 * The child order the plan asks for: its Tasks that aren't canceled, in section order, then every
 * other child (canceled Tasks and issues outside the plan) in its current relative order.
 */
export function planChildOrder(tasks: readonly PlanTask[], current: readonly string[]): string[] {
    const present = new Set(current)
    const leading = tasks.flatMap((task) => {
        switch (task.issue) {
            case "pending":
                return []
            case "tagged":
                return !task.canceled && present.has(task.marker) ? [task.marker] : []
        }
    })
    const placed = new Set(leading)
    return [...leading, ...current.filter((marker) => !placed.has(marker))]
}

/**
 * Moves that turn `current` into `target`, a permutation of it: walk the target and move each child
 * that isn't already in place, before the first child or after its predecessor. A matching order
 * needs none.
 */
export function childMoves(current: readonly string[], target: readonly string[]): ChildMove[] {
    const order = [...current]
    const moves: ChildMove[] = []
    target.forEach((marker, index) => {
        if (order[index] === marker) return
        const from = order.indexOf(marker)
        if (from < index) throw new Error(`target order repeats or adds ${marker}`)
        moves.push(index === 0 ? { marker, before: order[0] } : { marker, after: target[index - 1] })
        order.splice(from, 1)
        order.splice(index, 0, marker)
    })
    return moves
}

function mcpCall(ctx: Context, operation: string, args: Record<string, unknown>): Mutation {
    return { tool: getMcpToolName(ctx.tracker.mcpServer, operation, ctx.tools), arguments: args }
}

function githubCalls(ctx: Context, tracker: GitHubTracker, parentPriority: string): NativeCalls<GitHubPlanChild> {
    const call = (operation: string, args: Record<string, unknown>) => mcpCall(ctx, operation, args)
    if (ctx.item.provider !== "github") throw new Error("the parent is not bound to a GitHub issue")
    // An Epic's or a parent Task's issue: its children are its sub-issues either way.
    const parentNumber = ctx.item.issueNumber
    const repository = tracker.repository
    const board = {
        owner: tracker.project.owner,
        owner_type: tracker.project.ownerType,
        project_number: tracker.project.number,
    }
    const issueNumber = (marker: string) => Number(marker.slice(1))
    const issue = (marker: string) => ({ repository, issueNumber: issueNumber(marker) })
    const resolveTool = (server: string, operation: string) => getMcpToolName(server, operation, ctx.tools)
    const setField = (marker: string, name: string, value: string) =>
        githubProjectFieldWrite(tracker, issue(marker), name, value, resolveTool)
    const setPriority = (marker: string): Mutation =>
        githubPriorityWrite(tracker, issue(marker), parentPriority, resolveTool)
    const close = (title: string, marker: string): PlanTaskIssueStep => ({
        title,
        marker,
        effect: "close",
        mutation: call("issue_write", {
            method: "update",
            ...repository,
            issue_number: issueNumber(marker),
            state: "closed",
            state_reason: "not_planned",
        }),
    })
    const addToProject = (title: string, marker: string): PlanTaskIssueStep => ({
        title,
        marker,
        effect: "addToProject",
        mutation: call("projects_write", {
            method: "add_project_item",
            ...board,
            item_owner: repository.owner,
            item_repo: repository.repo,
            item_type: "issue",
            issue_number: issueNumber(marker),
        }),
    })
    return {
        link(title, candidate) {
            if (candidate.provider !== "github") throw new Error("a GitHub parent links GitHub issues")
            // Only a Project item carries the issue's numeric ID: an off-board issue goes on the board first.
            if (candidate.issueId === undefined) return [addToProject(title, candidate.marker)]
            // Without replace_parent, GitHub refuses an issue that has another parent.
            return [
                {
                    title,
                    marker: candidate.marker,
                    effect: "link",
                    mutation: call("sub_issue_write", {
                        method: "add",
                        ...repository,
                        issue_number: parentNumber,
                        sub_issue_id: candidate.issueId,
                    }),
                },
            ]
        },
        item: (child) => ({ provider: "github", issueNumber: issueNumber(child.marker) }),
        issueRead: (child) =>
            call("issue_read", { method: "get", ...repository, issue_number: issueNumber(child.marker) }),
        create: (task) => {
            const labels = taskLabels(tracker, task)
            return call("issue_write", {
                method: "create",
                ...repository,
                title: task.title,
                body: task.design,
                ...(labels.length > 0 ? { labels } : {}),
                parent_issue_number: parentNumber,
            })
        },
        repairBoard(title, child) {
            const steps: PlanTaskIssueStep[] = []
            const marker = child.marker
            if (!child.onBoard) steps.push(addToProject(title, marker))
            // Automations may add the issue first, e.g. as Backlog with no Priority.
            if (child.status === undefined || child.status === tracker.fields.status.values.backlog)
                steps.push({
                    title,
                    marker,
                    effect: "setStatus",
                    mutation: setField(marker, tracker.fields.status.field, tracker.fields.status.values.todo),
                })
            if (child.priority === undefined && parentPriority !== PRIORITY_NOT_SET)
                steps.push({ title, marker, effect: "setPriority", mutation: setPriority(marker) })
            return steps
        },
        cancel: (title, marker) => [
            {
                title,
                marker,
                effect: "cancel",
                mutation: setField(marker, tracker.fields.status.field, tracker.fields.status.values.canceled),
            },
            // A closed sub-issue counts toward GitHub's sub-issue progress.
            close(title, marker),
        ],
        // Finishes an interrupted cancel whose Status write landed before the close.
        closeIfOpen: (title, child) => (child.closed ? [] : [close(title, child.marker)]),
        // GitHub lists sub-issues in link order until they are reprioritized.
        order(tasks, children) {
            const current = children.map((child) => child.marker)
            const byMarker = new Map(children.map((child) => [child.marker, child]))
            const titles = new Map(tasks.flatMap((task) => [[planTaskMarker(task), task.title] as const]))
            const issueId = (marker: string) => byMarker.get(marker)!.issueId
            return childMoves(current, planChildOrder(tasks, current)).map((move) => ({
                title: titles.get(move.marker) ?? byMarker.get(move.marker)!.title,
                marker: move.marker,
                effect: "reorder" as const,
                mutation: call("sub_issue_write", {
                    method: "reprioritize",
                    ...repository,
                    issue_number: parentNumber,
                    sub_issue_id: issueId(move.marker),
                    ...("before" in move ? { before_id: issueId(move.before) } : { after_id: issueId(move.after) }),
                }),
            }))
        },
    }
}

function linearCalls(ctx: Context, tracker: LinearTracker, parentPriority: string): NativeCalls<LinearPlanChild> {
    const call = (operation: string, args: Record<string, unknown>) => mcpCall(ctx, operation, args)
    const item = ctx.item
    if (item.provider !== "linear") throw new Error("the parent is not bound to Linear")
    // An Epic's Tasks are its Project's issues; a parent Task's subtasks are its sub-issues, which Linear puts in the
    // parent's Project, if any.
    const placement = item.resource === "project" ? { project: item.projectId } : { parentId: item.identifier }
    const statuses = tracker.statuses.issues
    return {
        link(title, candidate) {
            if (candidate.provider !== "linear") throw new Error("a Linear parent links Linear issues")
            // save_issue moves an issue silently, so only one that sits nowhere else, or already here, is placed. Under
            // a parent Task, an issue in any Project is already an Epic's Task (or its subtask): making it a sub-issue
            // would move it.
            const elsewhere =
                item.resource === "project"
                    ? candidate.parent !== undefined ||
                      (candidate.project !== undefined && candidate.project !== item.projectId)
                    : candidate.project !== undefined ||
                      (candidate.parent !== undefined && candidate.parent !== item.identifier)
            if (elsewhere)
                throw new Error(
                    `${candidate.marker} sits under ${candidate.parent ?? `Project ${candidate.project}`}; the workflow never moves an issue between parents`,
                )
            return [
                {
                    title,
                    marker: candidate.marker,
                    effect: "link",
                    mutation: call("save_issue", { id: candidate.marker, ...placement }),
                },
            ]
        },
        item: (child) => ({ provider: "linear", issueId: child.uuid }),
        issueRead: (child) => call("get_issue", { id: child.marker }),
        create: (task) => {
            const labels = taskLabels(tracker, task)
            return call("save_issue", {
                team: tracker.team,
                title: task.title,
                description: task.design,
                ...placement,
                state: statuses.todo,
                priority: linearPriorityNumber(parentPriority),
                ...(labels.length > 0 ? { labels } : {}),
            })
        },
        repairBoard(title, child) {
            const backlog = child.status === undefined || child.status === statuses.backlog
            const priority = child.priority === undefined && parentPriority !== PRIORITY_NOT_SET
            if (!backlog && !priority) return []
            return [
                {
                    title,
                    marker: child.marker,
                    effect: backlog ? "setStatus" : "setPriority",
                    mutation: call("save_issue", {
                        id: child.marker,
                        ...(backlog ? { state: statuses.todo } : {}),
                        ...(priority ? { priority: linearPriorityNumber(parentPriority) } : {}),
                    }),
                },
            ]
        },
        cancel: (title, marker) => [
            { title, marker, effect: "cancel", mutation: call("save_issue", { id: marker, state: statuses.canceled }) },
        ],
        closeIfOpen: () => [],
        // Linear's MCP tools have no way to order issues in a Project.
        order: () => [],
    }
}

/** A Task issue's labels: its `kind` label and its `**Labels:**` selection, checked against the configuration. */
function taskLabels(tracker: TrackerConfig, task: PlanTask): string[] {
    try {
        return selectedLabelNames(tracker.labels, "deliverable", task.kind, task.labels)
    } catch (error) {
        if (error instanceof LabelSelectionFailure)
            throw new Error(`Planned Task ${JSON.stringify(task.title)}: ${error.message}`)
        throw error
    }
}

export const OrderLinearPlanTaskIssuesSchema = Type.Object(
    { entityDir: Type.String({ minLength: 1 }) },
    { additionalProperties: false },
)
export const OrderLinearPlanTaskIssuesValidator = compile(OrderLinearPlanTaskIssuesSchema)
export type OrderLinearPlanTaskIssuesInput = Static<typeof OrderLinearPlanTaskIssuesSchema>

export type LinearPlanOrder = { state: "unchanged" } | { state: "ordered"; moved: string[] }

export interface LinearPlanOrderOptions {
    projectTrusted: boolean
    fetch?: typeof fetch
    env?: NodeJS.ProcessEnv
}

interface LinearProjectIssue {
    id: string
    marker: string
    sortOrder: number
}

/** Where a Linear parent's children sit in order: a Project's top-level issues, or an issue's sub-issues. */
type LinearOrderScope =
    | { kind: "project"; projectId: string; field: "sortOrder" }
    | { kind: "issue"; issueId: string; field: "subIssueSortOrder" }

/**
 * Puts a Linear parent's children in plan order: an Epic's Project issues by their Manual order (`sortOrder`), a
 * parent Task's sub-issues by their sub-issue order (`subIssueSortOrder`). Linear's MCP tools can't read or set
 * either, so this uses Linear's GraphQL API with the registered Linear MCP server's credential. It keeps no state:
 * a rerun reads fresh positions and finishes.
 */
export async function orderLinearPlanTaskIssues(
    cwd: string,
    input: OrderLinearPlanTaskIssuesInput,
    tools: McpToolCatalog,
    options: LinearPlanOrderOptions,
): Promise<LinearPlanOrder> {
    const ctx = await parentContext(cwd, input.entityDir, tools)
    const item = ctx.item
    if (ctx.tracker.provider !== "linear" || item.provider !== "linear")
        throw new Error(
            "order_linear_plan_task_issues orders only Linear parents; GitHub parents reorder through reconcile_plan_task_issues",
        )
    const scope: LinearOrderScope =
        item.resource === "project"
            ? { kind: "project", projectId: item.projectId, field: "sortOrder" }
            : { kind: "issue", issueId: item.issueId, field: "subIssueSortOrder" }
    const tasks = readPlanTasks(ctx)
    const credential = registeredCredentialEnvironment(cwd, ctx.tracker.mcpServer, "linear", options.projectTrusted)
    const client = linearClientFor(credential, options)
    const issues = await childIssues(client, scope)
    const order = issues.map((issue) => issue.marker)
    const moves = childMoves(order, planChildOrder(tasks, order))
    if (moves.length === 0) return { state: "unchanged" }
    const positions = new Map(issues.map((issue) => [issue.marker, issue.sortOrder]))
    const ids = new Map(issues.map((issue) => [issue.marker, issue.id]))
    for (const move of moves) {
        order.splice(order.indexOf(move.marker), 1)
        const at = "before" in move ? order.indexOf(move.before) : order.indexOf(move.after) + 1
        order.splice(at, 0, move.marker)
        const previous = at > 0 ? positions.get(order[at - 1])! : undefined
        const next = at < order.length - 1 ? positions.get(order[at + 1])! : undefined
        const sortOrder = previous === undefined ? next! - 1 : next === undefined ? previous + 1 : (previous + next) / 2
        await client.graphql(
            `mutation OrderPlanTaskIssue($id: String!, $sortOrder: Float!) {
                issueUpdate(id: $id, input: { ${scope.field}: $sortOrder }) { success }
            }`,
            { id: ids.get(move.marker)!, sortOrder },
        )
        positions.set(move.marker, sortOrder)
    }
    return { state: "ordered", moved: moves.map((move) => move.marker) }
}

// The parent's children, ascending by their position: a Project's issues without a parent (its Tasks' subtasks sit in
// it too, ordered under their parent instead), or an issue's sub-issues.
async function childIssues(client: LinearClient, scope: LinearOrderScope): Promise<LinearProjectIssue[]> {
    const issues: LinearProjectIssue[] = []
    let after: string | null = null
    const query = (() => {
        switch (scope.kind) {
            case "project":
                return {
                    text: `query PlanTaskIssueOrder($id: String!, $after: String) {
                        parent: project(id: $id) {
                            issues(first: 100, after: $after, includeArchived: false) {
                                nodes { id identifier sortOrder parent { id } }
                                pageInfo { hasNextPage endCursor }
                            }
                        }
                    }`,
                    id: scope.projectId,
                    connection: "issues",
                }
            case "issue":
                return {
                    text: `query PlanTaskIssueOrder($id: String!, $after: String) {
                        parent: issue(id: $id) {
                            children(first: 100, after: $after, includeArchived: false) {
                                nodes { id identifier subIssueSortOrder parent { id } }
                                pageInfo { hasNextPage endCursor }
                            }
                        }
                    }`,
                    id: scope.issueId,
                    connection: "children",
                }
        }
    })()
    do {
        const data = await client.graphql(query.text, { id: query.id, after })
        const connection = (data.parent as Record<string, unknown> | null)?.[query.connection] as
            | { nodes?: unknown; pageInfo?: { hasNextPage?: unknown; endCursor?: unknown } }
            | undefined
        if (!connection || !Array.isArray(connection.nodes))
            throw new Error(`Linear returned no ${query.connection} for the parent`)
        for (const node of connection.nodes as Array<Record<string, unknown>>) {
            const sortOrder = node[scope.field]
            if (typeof node.id !== "string" || typeof node.identifier !== "string" || typeof sortOrder !== "number")
                throw new Error(`Linear returned an issue without id, identifier, or ${scope.field}`)
            if (scope.kind === "project" && node.parent !== null) continue
            issues.push({ id: node.id, marker: node.identifier, sortOrder })
        }
        const page = connection.pageInfo
        after = page?.hasNextPage === true && typeof page.endCursor === "string" ? page.endCursor : null
    } while (after)
    return issues.sort((left, right) => left.sortOrder - right.sortOrder)
}

// Tags one untagged plan Task with its issue's marker: a clear-success create, or the
// single matching existing child the plan reconciliation reported.
export async function recordPlanTaskIssue(cwd: string, input: RecordPlanTaskIssueInput, tools: McpToolCatalog) {
    const ctx = await parentContext(cwd, input.entityDir, tools)
    const task = readPlanTasks(ctx).find((candidate) => candidate.title === input.title)
    if (!task) throw new Error(`the parent's ${ctx.parent.plan.file} has no Task titled ${JSON.stringify(input.title)}`)
    let created: CreatedIssue | undefined
    if (input.evidence) {
        created = createdIssue(ctx, task, input.evidence)
        if (input.marker !== undefined && created.marker !== input.marker)
            throw new Error(`create evidence returned ${created.marker}, not ${input.marker}`)
    }
    const marker = created?.marker ?? input.marker
    if (marker === undefined) throw new Error("pass the issue's marker, or the create evidence it comes from")
    const result = tagPlanTask(ctx.parent.planPath, input.title, marker, ctx.parent.plan.document)
    // So a worker for the new Task finds its base before the next reconcile completes, which records every Task.
    const item = input.item ?? taskIssueItem(ctx, marker, created)
    if (item) await recordTaskIssue(ctx, { marker, item, title: input.title })
    return { state: result, title: input.title, marker }
}

/** A created Task issue: its marker, and on Linear its UUID when the create response returned one. */
type CreatedIssue = { marker: string; uuid?: string }

/** The issue's stable identity, when this call knows it: a GitHub marker is its number; Linear needs the UUID. */
function taskIssueItem(ctx: Context, marker: string, created: CreatedIssue | undefined): TaskIssue["item"] | undefined {
    switch (ctx.tracker.provider) {
        case "github":
            return { provider: "github", issueNumber: Number(marker.slice(1)) }
        case "linear":
            return created?.uuid ? { provider: "linear", issueId: created.uuid } : undefined
    }
}

function createdIssue(ctx: Context, task: PlanTask, evidence: Static<typeof EvidenceSchema>): CreatedIssue {
    const tracker = ctx.tracker
    const operation = tracker.provider === "github" ? "issue_write" : "save_issue"
    requireMcpTool(evidence.tool, tracker.mcpServer, operation, ctx.tools, "Task issue create evidence")
    const args = evidence.arguments
    if (args.title !== task.title) throw new Error("create evidence is for another Task title")
    const response = mcpResponsePayload(evidence.response)
    const item = ctx.item
    if (tracker.provider === "github") {
        const parent = item.provider === "github" ? item.issueNumber : undefined
        if (args.method !== "create" || args.parent_issue_number !== parent)
            throw new Error("create evidence is not a sub-issue create under this parent")
        const url = typeof response.url === "string" ? response.url : response.html_url
        const number = typeof url === "string" ? /\/issues\/([1-9][0-9]*)$/.exec(url)?.[1] : undefined
        if (!number) throw new Error("create response lacks the new issue's URL")
        return { marker: `#${number}` }
    }
    if (item.provider !== "linear") throw new Error("the parent is not bound to Linear")
    if (Object.hasOwn(args, "id")) throw new Error("create evidence is an update, not an issue create")
    switch (item.resource) {
        case "project":
            if (args.project !== item.projectId || Object.hasOwn(args, "parentId"))
                throw new Error("create evidence is not an issue create in this Epic's Project")
            break
        case "issue":
            if (args.parentId !== item.identifier && args.parentId !== item.issueId)
                throw new Error("create evidence is not a sub-issue create under this parent Task")
            break
    }
    const identifier = response.identifier ?? response.id
    if (typeof identifier !== "string" || !/^[A-Z][A-Z0-9]*-[1-9][0-9]*$/.test(identifier))
        throw new Error("create response lacks the new issue's identifier")
    const uuid = typeof response.uuid === "string" && response.uuid ? response.uuid : undefined
    return { marker: identifier, ...(uuid ? { uuid } : {}) }
}
