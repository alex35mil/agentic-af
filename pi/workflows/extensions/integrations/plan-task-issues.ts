import * as fs from "node:fs"
import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile } from "../../../extensions/__lib/schema.js"
import {
    getMcpToolName,
    mcpResponsePayload,
    requireMcpTool,
    type McpToolCatalog,
} from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import { type LifecycleState, PRIORITY_NOT_SET } from "../__lib/domain.js"
import {
    readEntityStatus,
    readEpicTaskDirectories,
    resolveEntityDirectory,
    type EntityStatus,
} from "../__lib/entity.js"
import { assertAcceptedTaskList, type ParentPlan, parentPlan } from "../__lib/plan-task-acceptance.js"
import { type EpicTask, epicTaskMarker, readEpicTasks, tagEpicTask } from "../__lib/plan-tasks.js"
import { assertArtifactPersistencePrepared } from "../__lib/project-config.js"
import {
    assertConfiguredPriority,
    type GitHubTracker,
    lifecycleFromStatus,
    type LinearTracker,
    loadIntegrationRoles,
    requireTracker,
    type TrackerConfig,
} from "./config.js"
import { registeredCredentialEnvironment } from "./mcp.js"
import { assertEntityTracker } from "./policy.js"
import { linearPriorityNumber, requireTrackerItem } from "./records.js"
import { linearClientFor, type LinearClient } from "./tracker/linear.js"
import { LabelSelectionFailure, selectedLabelNames } from "./label-selection.js"
import { EvidenceSchema } from "./resource-id-tool.js"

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
export const GitHubEpicChildSchema = Type.Object(
    {
        marker: Type.String({ pattern: "^#[1-9][0-9]*$", description: "`#N`" }),
        issueId: Type.Integer({ minimum: 1, description: "The numeric issue ID (`id`), not the number" }),
        ...childFacts,
        onBoard: Type.Boolean({ description: "The issue has an item in the configured Project" }),
        closed: Type.Boolean({ description: "The issue state is closed" }),
    },
    { additionalProperties: false },
)
export type GitHubEpicChild = Static<typeof GitHubEpicChildSchema>

// A Linear issue in the Epic's Project, or a sub-issue of the parent Task. Linear puts a parent Task's sub-issues in
// its Project too, so the parent tells an Epic's Tasks (no parent) from their subtasks.
export const LinearEpicChildSchema = Type.Object(
    {
        marker: Type.String({ pattern: "^[A-Z][A-Z0-9]*-[1-9][0-9]*$", description: "`ENG-N`" }),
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
export type LinearEpicChild = Static<typeof LinearEpicChildSchema>

export const EpicChildrenSchema = Type.Union([
    Type.Object(
        {
            provider: Type.Enum(["github"], { type: "string" }),
            issues: Type.Array(GitHubEpicChildSchema, {
                description:
                    "Every sub-issue of the parent's issue, in `get_sub_issues` order across all pages, with its configured Project Status and Priority",
            }),
        },
        { additionalProperties: false },
    ),
    Type.Object(
        {
            provider: Type.Enum(["linear"], { type: "string" }),
            issues: Type.Array(LinearEpicChildSchema, {
                description:
                    "An Epic: every issue in its Project. A parent Task: every sub-issue (`list_issues` with `parentId`). Complete pagination, any order",
            }),
        },
        { additionalProperties: false },
    ),
])
export type EpicChildren = Static<typeof EpicChildrenSchema>

type ChildFacts = GitHubEpicChild | LinearEpicChild

export const ReconcilePlanTaskIssuesSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1, description: "The parent's directory: an Epic or a parent Task" }),
        parentPriority: Type.String({
            minLength: 1,
            description: "The parent's native Priority, read fresh, or `not set`",
        }),
        children: EpicChildrenSchema,
    },
    { additionalProperties: false },
)
export const ReconcilePlanTaskIssuesValidator = compile(ReconcilePlanTaskIssuesSchema)
export type ReconcilePlanTaskIssuesInput = Static<typeof ReconcilePlanTaskIssuesSchema>

export const RecordPlanTaskIssueSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1 }),
        title: OneLineSchema,
        marker: Type.String({ minLength: 1 }),
        // The clear-success create call; omitted when tagging a matched existing child.
        evidence: Type.Optional(EvidenceSchema),
    },
    { additionalProperties: false },
)
export const RecordPlanTaskIssueValidator = compile(RecordPlanTaskIssueSchema)
export type RecordPlanTaskIssueInput = Static<typeof RecordPlanTaskIssueSchema>

type Mutation = { tool: string; arguments: Record<string, unknown> }
type PendingTask = Extract<EpicTask, { issue: "pending" }>
export type EpicTaskIssueStep =
    | { title: string; effect: "create"; mutation: Mutation }
    | { title: string; marker: string; effect: "tag" }
    | {
          title: string
          marker: string
          effect: "addToProject" | "setStatus" | "setPriority" | "cancel" | "close" | "reorder"
          mutation: Mutation
      }
/** A tool to run once every Task has its issue, in order. */
export interface EpicTaskIssueNextStep {
    tool: "order_linear_plan_task_issues" | "sync_plan_task_blockers"
    entityDir: string
}
export type EpicTaskIssuePlan =
    | { state: "complete"; next: EpicTaskIssueNextStep[] }
    | { state: "steps-needed"; steps: EpicTaskIssueStep[] }
    | { state: "blocked"; steps: EpicTaskIssueStep[]; task: string; reason: string }

/** A parent with an accepted Task list: an Epic, or a parent Task. */
export type ParentStatus = Extract<EntityStatus, { entity: "epic" | "parentTask" }>

/** The parent's tracker item, as its children's creates and reads name it. */
export type ParentItem =
    | { provider: "github"; issueNumber: number }
    | { provider: "linear"; resource: "project"; projectId: string }
    | { provider: "linear"; resource: "issue"; issueId: string; identifier: string }

export interface EpicContext {
    root: string
    directory: string
    status: ParentStatus
    item: ParentItem
    plan: ParentPlan
    /** The plan file holding the Task list: epic.md or plan.md. */
    planPath: string
    tracker: TrackerConfig
    tools: McpToolCatalog
}
type Context = EpicContext

function parentItem(status: ParentStatus): ParentItem {
    const tracker = requireTrackerItem(status.tracker, "Task issue processing")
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

/** A parent (an Epic or a parent Task) whose accepted Task list matches its plan, on the configured tracker. */
export function epicContext(cwd: string, entityDir: string, tools: McpToolCatalog): EpicContext {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const tracker = requireTracker(loadIntegrationRoles(root), "Task issue processing")
    const directory = resolveEntityDirectory(root, cwd, entityDir)
    const read = readEntityStatus(directory)
    const status = (() => {
        switch (read.entity) {
            case "epic":
            case "parentTask":
                return read
            case "task":
                throw new Error(
                    "Task issue processing needs a parent: an Epic, or a Task whose subtasks were accepted with accept_plan_tasks",
                )
        }
    })()
    assertEntityTracker(status, tracker)
    const plan = parentPlan(status)
    const planPath = path.join(directory, plan.file)
    if (!fs.existsSync(planPath)) throw new Error(`the parent has no ${plan.file}`)
    // Only an accepted Task list creates, links, or cancels issues.
    assertAcceptedTaskList(status, fs.readFileSync(planPath, "utf-8"))
    return { root, directory, status, item: parentItem(status), plan, planPath, tracker, tools }
}

/** The parent's planned Tasks, from its plan file. */
export function readPlanTasks(ctx: EpicContext): EpicTask[] {
    return readEpicTasks(ctx.planPath, ctx.plan.document)
}

// Reconciles the whole accepted plan against fresh tracker facts. It keeps no saved
// progress, so a first run and every retry apply the same rules to each Task in order.
export function reconcilePlanTaskIssues(
    cwd: string,
    input: ReconcilePlanTaskIssuesInput,
    tools: McpToolCatalog,
): EpicTaskIssuePlan {
    const ctx = epicContext(cwd, input.entityDir, tools)
    assertConfiguredPriority(ctx.tracker, input.parentPriority)
    const tasks = readPlanTasks(ctx)
    const children = input.children
    const tracker = ctx.tracker
    const mismatch = () => new Error(`children are ${children.provider} issues, but the tracker is ${tracker.provider}`)
    switch (tracker.provider) {
        case "github":
            if (children.provider !== "github") throw mismatch()
            return reconcile(ctx, tasks, children.issues, githubCalls(ctx, tracker, input.parentPriority))
        case "linear":
            if (children.provider !== "linear") throw mismatch()
            return reconcile(
                ctx,
                tasks,
                linearChildren(ctx.item, children.issues),
                linearCalls(ctx, tracker, input.parentPriority),
            )
    }
}

/**
 * A Linear parent's own children. An Epic's Project also holds its Tasks' subtasks, which Linear puts in the Project
 * with their parent Task, so an Epic keeps only the issues with no parent; a parent Task keeps its own sub-issues.
 */
function linearChildren(item: ParentItem, issues: LinearEpicChild[]): LinearEpicChild[] {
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

function reconcile<C extends ChildFacts>(
    ctx: Context,
    tasks: EpicTask[],
    issues: C[],
    native: NativeCalls<C>,
): EpicTaskIssuePlan {
    const children = new Map<string, C>()
    for (const child of issues) {
        if (children.has(child.marker)) throw new Error(`children list repeats ${child.marker}`)
        children.set(child.marker, child)
    }
    const r: Reconciliation<C> = {
        children,
        planned: new Set(tasks.flatMap((task) => epicTaskMarker(task) ?? [])),
        started: readEpicTaskDirectories(ctx.directory),
        native,
        lifecycle: lifecycleOf(ctx),
    }
    const steps: EpicTaskIssueStep[] = []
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
    return steps.length ? { state: "steps-needed", steps } : { state: "complete", next: nextSteps(ctx) }
}

// Linear orders its Project's issues through its own tool; every tracker then syncs the graph.
function nextSteps(ctx: Context): EpicTaskIssueNextStep[] {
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
}

function reconcileTask<C extends ChildFacts>(task: EpicTask, r: Reconciliation<C>): EpicTaskIssueStep[] {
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
        return [{ title: task.title, marker, effect: "tag" }, ...repairs]
    }
    const marker = task.marker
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

// A tagged Task that hasn't started: a child of this Epic, with its board setup
// completed, still queued or already canceled.
function queuedChild<C extends ChildFacts>(title: string, marker: string, r: Reconciliation<C>): EpicTaskIssueStep[] {
    const child = requireChild(marker, r)
    const lifecycle = r.lifecycle(child.status)
    // Canceled on the tracker is a terminal outcome; never pull it back into Todo.
    if (lifecycle === "canceled") return []
    if (lifecycle !== undefined && lifecycle !== "backlog" && lifecycle !== "todo")
        throw new Error(`${marker} is ${child.status} and can't be linked as a queued Task`)
    return r.native.repairBoard(title, child)
}

function requireChild<C extends ChildFacts>(marker: string, r: Reconciliation<C>): C {
    const child = r.children.get(marker)
    if (!child) throw new Error(`${marker} is not a child issue of this Epic`)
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
    repairBoard(title: string, child: C): EpicTaskIssueStep[]
    cancel(title: string, marker: string): EpicTaskIssueStep[]
    closeIfOpen(title: string, child: C): EpicTaskIssueStep[]
    // Puts the children in plan order; runs only once every Task is settled.
    order(tasks: readonly EpicTask[], children: readonly C[]): EpicTaskIssueStep[]
}

/** One move toward the target order: put `marker` directly before or after another child. */
export type ChildMove = { marker: string } & ({ before: string } | { after: string })

/**
 * The child order the plan asks for: its Tasks that aren't canceled, in section order, then every
 * other child (canceled Tasks and issues outside the plan) in its current relative order.
 */
export function planChildOrder(tasks: readonly EpicTask[], current: readonly string[]): string[] {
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

function githubCalls(ctx: Context, tracker: GitHubTracker, epicPriority: string): NativeCalls<GitHubEpicChild> {
    const call = (operation: string, args: Record<string, unknown>) => mcpCall(ctx, operation, args)
    if (ctx.item.provider !== "github") throw new Error("the parent is not bound to a GitHub issue")
    // An Epic's or a parent Task's issue: its children are its sub-issues either way.
    const epicNumber = ctx.item.issueNumber
    const repository = tracker.repository
    const board = {
        owner: tracker.project.owner,
        owner_type: tracker.project.ownerType,
        project_number: tracker.project.number,
    }
    const issueNumber = (marker: string) => Number(marker.slice(1))
    const item = (marker: string) => ({
        ...board,
        item_owner: repository.owner,
        item_repo: repository.repo,
        issue_number: issueNumber(marker),
    })
    const setField = (marker: string, name: string, value: string) =>
        call("projects_write", { method: "update_project_item", ...item(marker), updated_field: { name, value } })
    const priority = tracker.fields.priority
    const setPriority = (marker: string): Mutation =>
        priority.scope === "project"
            ? setField(marker, priority.field, epicPriority)
            : call("issue_write", {
                  method: "update",
                  ...repository,
                  issue_number: issueNumber(marker),
                  issue_fields: [{ field_name: priority.field, field_option_name: epicPriority }],
              })
    const close = (title: string, marker: string): EpicTaskIssueStep => ({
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
    return {
        create: (task) => {
            const labels = taskLabels(tracker, task)
            return call("issue_write", {
                method: "create",
                ...repository,
                title: task.title,
                body: task.design,
                ...(labels.length > 0 ? { labels } : {}),
                parent_issue_number: epicNumber,
            })
        },
        repairBoard(title, child) {
            const steps: EpicTaskIssueStep[] = []
            const marker = child.marker
            if (!child.onBoard)
                steps.push({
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
            // Automations may add the issue first, e.g. as Backlog with no Priority.
            if (child.status === undefined || child.status === tracker.fields.status.values.backlog)
                steps.push({
                    title,
                    marker,
                    effect: "setStatus",
                    mutation: setField(marker, tracker.fields.status.field, tracker.fields.status.values.todo),
                })
            if (child.priority === undefined && epicPriority !== PRIORITY_NOT_SET)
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
            const titles = new Map(tasks.flatMap((task) => [[epicTaskMarker(task), task.title] as const]))
            const issueId = (marker: string) => byMarker.get(marker)!.issueId
            return childMoves(current, planChildOrder(tasks, current)).map((move) => ({
                title: titles.get(move.marker) ?? byMarker.get(move.marker)!.title,
                marker: move.marker,
                effect: "reorder" as const,
                mutation: call("sub_issue_write", {
                    method: "reprioritize",
                    ...repository,
                    issue_number: epicNumber,
                    sub_issue_id: issueId(move.marker),
                    ...("before" in move ? { before_id: issueId(move.before) } : { after_id: issueId(move.after) }),
                }),
            }))
        },
    }
}

function linearCalls(ctx: Context, tracker: LinearTracker, epicPriority: string): NativeCalls<LinearEpicChild> {
    const call = (operation: string, args: Record<string, unknown>) => mcpCall(ctx, operation, args)
    const item = ctx.item
    if (item.provider !== "linear") throw new Error("the parent is not bound to Linear")
    // An Epic's Tasks are its Project's issues; a parent Task's subtasks are its sub-issues, which Linear puts in the
    // parent's Project, if any.
    const placement = item.resource === "project" ? { project: item.projectId } : { parentId: item.identifier }
    const statuses = tracker.statuses.issues
    return {
        create: (task) => {
            const labels = taskLabels(tracker, task)
            return call("save_issue", {
                team: tracker.team,
                title: task.title,
                description: task.design,
                ...placement,
                state: statuses.todo,
                priority: linearPriorityNumber(epicPriority),
                ...(labels.length > 0 ? { labels } : {}),
            })
        },
        repairBoard(title, child) {
            const backlog = child.status === undefined || child.status === statuses.backlog
            const priority = child.priority === undefined && epicPriority !== PRIORITY_NOT_SET
            if (!backlog && !priority) return []
            return [
                {
                    title,
                    marker: child.marker,
                    effect: backlog ? "setStatus" : "setPriority",
                    mutation: call("save_issue", {
                        id: child.marker,
                        ...(backlog ? { state: statuses.todo } : {}),
                        ...(priority ? { priority: linearPriorityNumber(epicPriority) } : {}),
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
function taskLabels(tracker: TrackerConfig, task: EpicTask): string[] {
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

export type LinearEpicOrder = { state: "unchanged" } | { state: "ordered"; moved: string[] }

export interface LinearEpicOrderOptions {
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
    options: LinearEpicOrderOptions,
): Promise<LinearEpicOrder> {
    const ctx = epicContext(cwd, input.entityDir, tools)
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
export function recordPlanTaskIssue(cwd: string, input: RecordPlanTaskIssueInput, tools: McpToolCatalog) {
    const ctx = epicContext(cwd, input.entityDir, tools)
    const task = readPlanTasks(ctx).find((candidate) => candidate.title === input.title)
    if (!task) throw new Error(`the parent's ${ctx.plan.file} has no Task titled ${JSON.stringify(input.title)}`)
    if (input.evidence) {
        const created = createdMarker(ctx, task, input.evidence)
        if (created !== input.marker) throw new Error(`create evidence returned ${created}, not ${input.marker}`)
    }
    const result = tagEpicTask(ctx.planPath, input.title, input.marker, ctx.plan.document)
    return { state: result, title: input.title, marker: input.marker }
}

function createdMarker(ctx: Context, task: EpicTask, evidence: Static<typeof EvidenceSchema>): string {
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
        return `#${number}`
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
    return identifier
}
