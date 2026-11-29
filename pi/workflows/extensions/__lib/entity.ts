import * as fs from "node:fs"
import * as path from "node:path"

import { type Static, type TProperties, Type } from "typebox"

import { compile, describeErrors } from "../../../extensions/__lib/schema.js"
import { PITON_DIR } from "../../../extensions/__lib/settings.js"
import {
    DeliverableKindSchema,
    ReadyBranchContractSchema,
    EPIC_ROOT,
    entityName,
    PROJECT_LOCAL_ROOT,
    TASK_ROOT,
    type LifecycleState,
    slugify,
    trackerReferenceLabel,
} from "./domain.js"
import { AcceptedTaskSchema, readEpicTasks } from "./plan-tasks.js"
import { writeTextAtomically } from "./files.js"
import {
    assertTrackerRecordInvariants,
    describeTaskParent,
    type EpicTrackerItem,
    EntityTrackerSchema,
    ForgeRecordSchema,
    isEpicTrackerItem,
    isParentTaskItem,
    LinearIdentifierSchema,
    type ParentTaskItem,
    parentTaskItem,
    ParentTaskParentSchema,
    TaskTrackerParentSchema,
    trackerReference,
    TrackerRecordSchema,
} from "../integrations/records.js"

const OneLineSchema = Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" })

/** The Linear Task issue a converted Epic's Project replaced. */
export const ConvertedFromSchema = Type.Object(
    { issueId: OneLineSchema, identifier: LinearIdentifierSchema },
    { additionalProperties: false },
)
export type ConvertedFrom = Static<typeof ConvertedFromSchema>

export function resolveEntityPath(root: string, cwd: string, raw: string): string {
    const resolved = path.isAbsolute(raw)
        ? path.resolve(raw)
        : raw === PITON_DIR || raw.startsWith(`${PITON_DIR}${path.sep}`)
          ? path.resolve(root, raw)
          : path.resolve(cwd, raw)
    const allowedRoots = [path.join(root, EPIC_ROOT), path.join(root, TASK_ROOT)]
    if (!allowedRoots.some((allowed) => resolved.startsWith(`${allowed}${path.sep}`))) {
        throw new Error(`entity directory must be inside ${EPIC_ROOT} or ${TASK_ROOT}`)
    }
    return resolved
}

/**
 * Where a Task belongs, from where its directory lives: under an Epic's `tasks/`, under a parent Task's `tasks/`,
 * or under the standalone `tasks/` root. Every decision that depends on a Task's parent matches on this.
 */
export type TaskParent = { kind: "epic"; directory: string } | { kind: "task"; directory: string } | { kind: "none" }

const pathEndsWith = (directory: string, relative: string) =>
    directory.endsWith(`${path.sep}${path.join(...relative.split("/"))}`)

/** The parent of a directory placed directly under a `tasks/` container, or undefined for any other place. */
function directParent(taskDirectory: string): Exclude<TaskParent, { kind: "task" }> | undefined {
    const container = path.dirname(path.resolve(taskDirectory))
    if (path.basename(container) !== "tasks") return undefined
    const owner = path.dirname(container)
    if (pathEndsWith(owner, PROJECT_LOCAL_ROOT)) return { kind: "none" }
    if (pathEndsWith(path.dirname(owner), EPIC_ROOT)) return { kind: "epic", directory: owner }
    return undefined
}

export function taskParent(taskDirectory: string): TaskParent {
    const direct = directParent(taskDirectory)
    if (direct) return direct
    // A subtask sits in a parent Task's `tasks/`, and that parent Task is standalone or an Epic's: one level only.
    const container = path.dirname(path.resolve(taskDirectory))
    if (path.basename(container) === "tasks") {
        const owner = path.dirname(container)
        if (directParent(owner)) return { kind: "task", directory: owner }
    }
    throw new Error(
        `a Task lives under ${TASK_ROOT}, ${EPIC_ROOT}/<epic>/tasks, or a parent Task's tasks/: ${taskDirectory}`,
    )
}

export function resolveEntityDirectory(root: string, cwd: string, raw: string): string {
    const resolved = resolveEntityPath(root, cwd, raw)
    if (!fs.existsSync(resolved)) throw new Error(`entity directory does not exist: ${path.relative(root, resolved)}`)
    return resolved
}

// Entity directories live under the never-committed local root, so their files are flat:
// no inner .local/ directory.
export const ENTITY_METADATA_FILE = "metadata.json"
export const LOCAL_NOTES_FILE = "notes.md"
export const LOCAL_PENDING_FILE = "pending.md"
export const LOCAL_REVIEWS_DIR = "reviews"
export const LOCAL_SCRATCH_DIR = "scratch"
export const LOCAL_DESIGNS_DIR = "designs"

export interface PendingEntry {
    line: number
    text: string
}

export function readPendingEntries(entityDirectory: string): PendingEntry[] {
    const pendingPath = path.join(entityDirectory, LOCAL_PENDING_FILE)
    if (!fs.existsSync(pendingPath)) return []
    return fs
        .readFileSync(pendingPath, "utf-8")
        .split(/\r?\n/)
        .flatMap((line, index) =>
            /^\s*(?:[-*+]|\d+[.)])\s+\[\s\](?:\s+.*)?$/.test(line) ? [{ line: index + 1, text: line.trim() }] : [],
        )
}

// Lifecycle, Priority, and Phase always live on the tracker; metadata never caches them.
const baseMetadataProperties = {
    slug: OneLineSchema,
    title: OneLineSchema,
}
// An Epic and a deliverable Task each own one branch; a parent Task owns none.
const branchProperties = {
    // The tracker item, or `local` for a standalone Task kept off the tracker.
    tracker: EntityTrackerSchema,
    branch: ReadyBranchContractSchema,
    forge: Type.Optional(ForgeRecordSchema),
}
// Routing lives in the published plan (`**Task target:**` and `**Epic branch:**` in epic.md). The accepted
// Task list is absent until the user first accepts the Epic plan.
const epicProperties = {
    ...branchProperties,
    entity: Type.Literal("epic"),
    acceptedTasks: Type.Optional(Type.Array(AcceptedTaskSchema)),
    // Linear only: the Task issue this Epic's Project replaced. A GitHub conversion keeps the same issue.
    convertedFrom: Type.Optional(ConvertedFromSchema),
}
// The tracker decides a Task's parent, read at init and checked again on resume; `parent` records it, and the
// directory (`taskParent`) mirrors it.
const designProperty = {
    // Planned Tasks only (an Epic's Task or a subtask): a fingerprint of the Task issue body (its design) the Task
    // last synced from. Absent until `record_task_design` first runs. A standalone Task's issue body is its Request.
    design: Type.Optional(Type.String({ pattern: "^[0-9a-f]{64}$" })),
}
const taskProperties = {
    ...branchProperties,
    entity: Type.Literal("task"),
    kind: DeliverableKindSchema,
    parent: TaskTrackerParentSchema,
    ...designProperty,
}
// A Task whose accepted plan lists subtasks. It has no branch or PR: `base` is the branch its subtasks start from
// and target, the Task's own start before it became a parent. It always has a tracker item, since its subtasks
// are issues, and its own parent is an Epic or none.
const parentTaskProperties = {
    entity: Type.Literal("parentTask"),
    tracker: TrackerRecordSchema,
    kind: DeliverableKindSchema,
    parent: ParentTaskParentSchema,
    ...designProperty,
    base: OneLineSchema,
    acceptedTasks: Type.Array(AcceptedTaskSchema),
}

function entitySchema<P extends TProperties>(properties: P) {
    return Type.Object({ ...baseMetadataProperties, ...properties }, { additionalProperties: false })
}

export const EntityStatusSchema = Type.Union([
    entitySchema(epicProperties),
    entitySchema(taskProperties),
    entitySchema(parentTaskProperties),
])
export const EntityStatusValidator = compile(EntityStatusSchema)
export type EntityStatus = Static<typeof EntityStatusSchema>

/** A Task with its own branch and, once submitted, PR: the only entity that delivers work through Git. */
export type DeliverableStatus = Extract<EntityStatus, { entity: "task" }>

/**
 * The Deliverable Task a branch or PR operation works on. An Epic never delivers through its own PR here, and a
 * parent Task has no branch: its subtasks deliver.
 */
export function requireDeliverable(status: EntityStatus, operation: string): DeliverableStatus {
    switch (status.entity) {
        case "task":
            return status
        case "epic":
            throw new Error(`${operation} is for a Task branch; an Epic has no Task branch`)
        case "parentTask":
            throw new Error(`${operation} is for a Task branch; a parent Task has none, its subtasks deliver`)
    }
}

// Display reference for messages: `#12`, `ENG-7`, or the slug for a Linear Project.
export function entityLabel(status: EntityStatus): string {
    return trackerReferenceLabel(trackerReference(status.tracker)) ?? status.slug
}

// The directory name every entity must have, derived from its tracker identity.
export function expectedEntityDirectoryName(status: EntityStatus): string {
    return entityName(trackerReference(status.tracker), status.slug)
}

// The plan marker that relates a Task (deliverable or parent) to its section in its parent's plan.
export function taskMarker(status: EntityStatus): string {
    const label = trackerReferenceLabel(trackerReference(status.tracker))
    switch (status.entity) {
        case "epic":
            throw new Error("only a Task has a plan marker")
        case "task":
        case "parentTask":
            if (!label) throw new Error("only a Task with a tracker item has a plan marker")
            return label
    }
}

// A tagged Task's issue and, once started, its local Task directory.
const ProgressTaskSchema = Type.Object(
    {
        marker: OneLineSchema,
        directory: Type.Optional(OneLineSchema),
    },
    { additionalProperties: false },
)
const strict = { additionalProperties: false } as const
export const EpicTaskProgressSchema = Type.Object(
    {
        epic: OneLineSchema,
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
export const EpicTaskProgressValidator = compile(EpicTaskProgressSchema)
export type EpicTaskProgress = Static<typeof EpicTaskProgressSchema>

export function readEntityStatus(entityDirectory: string): EntityStatus {
    const metadataPath = path.join(entityDirectory, ENTITY_METADATA_FILE)
    const metadata = readJson(metadataPath, "entity metadata")
    if (!EntityStatusValidator.check(metadata)) {
        const details = describeErrors(EntityStatusValidator.errors(metadata)).join("; ")
        throw new Error(`invalid entity metadata in ${metadataPath}: ${details}`)
    }
    assertEntityStatusInvariants(metadata, entityDirectory)
    return metadata
}

function assertEntityStatusInvariants(status: EntityStatus, entityDirectory: string): void {
    const fail = (message: string): never => {
        throw new Error(`invalid entity metadata in ${path.join(entityDirectory, ENTITY_METADATA_FILE)}: ${message}`)
    }
    if (slugify(status.slug) !== status.slug) fail("slug is not normalized")
    if (path.basename(entityDirectory) !== expectedEntityDirectoryName(status))
        fail("directory name does not match the tracker identity and slug")
    assertTrackerRecordInvariants(status.entity, status.tracker, fail)
    switch (status.entity) {
        case "epic":
            assertBranchInvariants(status, fail)
            if (status.convertedFrom && (status.tracker.provider !== "linear" || status.tracker.resource !== "project"))
                fail("only a Linear Epic records the issue it was converted from")
            return
        case "task":
            assertBranchInvariants(status, fail)
            return assertTaskParentInvariants(status, status.branch.start, entityDirectory, fail)
        case "parentTask":
            // The schema already keeps its parent to an Epic or none: subtasks are leaves.
            return assertTaskParentInvariants(status, status.base, entityDirectory, fail)
    }
}

function assertBranchInvariants(
    status: Extract<EntityStatus, { entity: "epic" | "task" }>,
    fail: (message: string) => never,
): void {
    if (status.forge && (status.forge.head !== status.branch.name || status.forge.target !== status.branch.target))
        fail("forge association must match the branch contract")
    // Every branch entity starts from and delivers to one branch.
    if (status.branch.start !== status.branch.target)
        fail("branch start/target do not match the entity branch contract: both name the same branch")
}

type TaskStatus = Extract<EntityStatus, { entity: "task" | "parentTask" }>

/** `start` is the branch the Task starts from: a deliverable Task's branch start, or a parent Task's `base`. */
function assertTaskParentInvariants(
    task: TaskStatus,
    start: string,
    entityDirectory: string,
    fail: (message: string) => never,
) {
    let parent: TaskParent
    try {
        parent = taskParent(entityDirectory)
    } catch (error) {
        return fail(error instanceof Error ? error.message : String(error))
    }
    const tracker = task.tracker
    const recorded = task.parent
    switch (parent.kind) {
        case "none":
            if (recorded.kind !== "none")
                fail(`the Task's parent is ${describeTaskParent(recorded)}, but it lives under ${TASK_ROOT}`)
            if (task.design !== undefined) fail("a standalone Task has no design; its issue body is the Request")
            return
        case "epic": {
            const epic = readEntityStatus(parent.directory)
            if (epic.entity !== "epic") return fail("Task container is not an Epic")
            if (tracker.provider === "local") return fail("an Epic Task can't be local; its Epic created its issue")
            if (tracker.provider !== epic.tracker.provider) fail("Task and parent Epic use different trackers")
            if (recorded.kind !== "epic" || !isEpicTrackerItem(epic.tracker, recorded.epic))
                fail(`the Task's parent is ${describeTaskParent(recorded)}, not the Epic it lives under`)
            // The tracker owns the Task's relationship; the local plan copy may lag.
            if (start !== epic.branch.name && start !== epic.branch.target)
                fail("Task base is neither the containing Epic branch nor its default target")
            return
        }
        case "task": {
            if (task.entity === "parentTask") return fail("subtasks are leaves: a parent Task can't be a subtask")
            const owner = readEntityStatus(parent.directory)
            if (owner.entity !== "parentTask") return fail("subtask container is not a parent Task")
            if (tracker.provider === "local") return fail("a subtask can't be local; its parent Task created its issue")
            if (tracker.provider !== owner.tracker.provider) fail("subtask and parent Task use different trackers")
            if (recorded.kind !== "task" || !isParentTaskItem(owner.tracker, recorded.task))
                fail(`the Task's parent is ${describeTaskParent(recorded)}, not the parent Task it lives under`)
            if (start !== owner.base) fail(`a subtask starts from its parent Task's base ${owner.base}`)
            return
        }
    }
}

// Progress for every planned Task, from the plan and fresh tracker lifecycle for every
// tagged marker. A local Task directory is optional detail: a Task may have started in
// another clone.
export function readEpicTaskProgress(
    epicDirectory: string,
    trackerLifecycle: Readonly<Record<string, LifecycleState>> = {},
): EpicTaskProgress {
    const epic = readEntityStatus(epicDirectory)
    if (epic.entity !== "epic") throw new Error(`Task progress requires an Epic directory: ${epicDirectory}`)
    const epicPath = path.join(epicDirectory, "epic.md")
    if (!fs.existsSync(epicPath)) throw new Error(`Epic has no accepted epic.md: ${epicDirectory}`)
    const planTasks = readEpicTasks(epicPath)
    const directories = readEpicTaskDirectories(epicDirectory)

    const progress: EpicTaskProgress = {
        epic: entityLabel(epic),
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
    if (!EpicTaskProgressValidator.check(progress)) {
        throw new Error(`generated invalid Task progress for ${epicDirectory}`)
    }
    return progress
}

/** An entity directory's path relative to the repository: from the local root on. */
export function repoRelativeEntityDirectory(directory: string): string {
    const resolved = path.resolve(directory)
    const marker = `${path.sep}${path.join(...PROJECT_LOCAL_ROOT.split("/"))}${path.sep}`
    const at = resolved.lastIndexOf(marker)
    if (at < 0) throw new Error(`not an entity directory under ${PROJECT_LOCAL_ROOT}: ${directory}`)
    return resolved.slice(at + 1)
}

// The repo-relative directory of every started Task of a parent (an Epic or a parent Task), keyed by its marker.
export function readEpicTaskDirectories(epicDirectory: string): Map<string, string> {
    const tasks = new Map<string, string>()
    const tasksDirectory = path.join(epicDirectory, "tasks")
    const base = repoRelativeEntityDirectory(epicDirectory)
    const entries = fs.existsSync(tasksDirectory)
        ? fs
              .readdirSync(tasksDirectory, { withFileTypes: true })
              .filter((entry) => entry.isDirectory())
              .sort((left, right) => left.name.localeCompare(right.name))
        : []
    for (const entry of entries) {
        const taskDirectory = path.join(tasksDirectory, entry.name)
        const task = readEntityStatus(taskDirectory)
        const marker = taskMarker(task)
        if (tasks.has(marker)) throw new Error(`multiple Task directories use ${marker}`)
        tasks.set(marker, path.join(base, "tasks", entry.name))
    }
    return tasks
}

// Only the part of an Epic's metadata that names its tracker item. Other fields aren't checked here, so an
// unrelated Epic's outdated or broken metadata never stops a lookup for another Epic.
const EpicIdentityValidator = compile(
    Type.Union([
        Type.Object({
            entity: Type.Literal("epic"),
            tracker: Type.Object({
                provider: Type.Literal("github"),
                external: Type.Object({ issueNumber: Type.Integer({ minimum: 1 }) }),
            }),
        }),
        Type.Object({
            entity: Type.Literal("epic"),
            tracker: Type.Object({
                provider: Type.Literal("linear"),
                resource: Type.Literal("project"),
                external: Type.Object({ projectId: OneLineSchema }),
            }),
        }),
    ]),
)

function namesEpic(metadata: unknown, metadataPath: string, epic: EpicTrackerItem): boolean {
    // Metadata that names no tracker item could be this Epic's, so it stops the lookup.
    if (!EpicIdentityValidator.check(metadata))
        throw new Error(`invalid entity metadata in ${metadataPath}: it names no Epic tracker item`)
    const tracker = metadata.tracker
    switch (epic.provider) {
        case "github":
            return tracker.provider === "github" && tracker.external.issueNumber === epic.issueNumber
        case "linear":
            return tracker.provider === "linear" && tracker.external.projectId === epic.projectId
    }
}

/**
 * The local Epic directory for a tracker item, when this clone has one. Each Epic's metadata is read only
 * for the tracker item it names, and only the matching Epic is fully validated. A directory without metadata
 * is no Epic. Metadata that can't be read or names no tracker item could be the matching Epic's, so it stops
 * the lookup.
 */
export function findLocalEpic(root: string, epic: EpicTrackerItem): string | undefined {
    return findLocalEpicWhere(root, (metadata, metadataPath) => namesEpic(metadata, metadataPath, epic))
}

/** A Task issue as the Epic lookup needs it: a GitHub issue by number, a Linear issue by UUID. */
export type TaskIssueIdentity = { provider: "github"; issueNumber: number } | { provider: "linear"; issueId: string }

const ConvertedFromValidator = compile(Type.Object({ convertedFrom: Type.Object({ issueId: OneLineSchema }) }))

/**
 * The local Epic a Task issue now is, when this clone has one: on GitHub the Epic on the same issue (a converted
 * Task keeps it), on Linear the Epic whose Project replaced the issue (`convertedFrom`).
 */
export function findLocalEpicForIssue(root: string, issue: TaskIssueIdentity): string | undefined {
    switch (issue.provider) {
        case "github":
            return findLocalEpic(root, issue)
        case "linear":
            return findLocalEpicWhere(
                root,
                (metadata) =>
                    ConvertedFromValidator.check(metadata) && metadata.convertedFrom.issueId === issue.issueId,
            )
    }
}

function findLocalEpicWhere(
    root: string,
    matches: (metadata: unknown, metadataPath: string) => boolean,
): string | undefined {
    const epicsRoot = path.join(root, EPIC_ROOT)
    if (!fs.existsSync(epicsRoot)) return undefined
    for (const entry of fs
        .readdirSync(epicsRoot, { withFileTypes: true })
        .sort((a, b) => a.name.localeCompare(b.name))) {
        if (!entry.isDirectory()) continue
        const directory = path.join(epicsRoot, entry.name)
        const metadataPath = path.join(directory, ENTITY_METADATA_FILE)
        if (!fs.existsSync(metadataPath)) continue
        if (!matches(readJson(metadataPath, "entity metadata"), metadataPath)) continue
        readEntityStatus(directory)
        return path.relative(root, directory)
    }
    return undefined
}

function childDirectories(directory: string): string[] {
    if (!fs.existsSync(directory)) return []
    return fs
        .readdirSync(directory, { withFileTypes: true })
        .filter((entry) => entry.isDirectory())
        .map((entry) => path.join(directory, entry.name))
        .sort()
}

/**
 * Every local Task directory, standalone or an Epic's, and every subtask under one of them that became a parent Task.
 * Only names: nothing is read.
 */
export function localTaskDirectories(root: string): string[] {
    const top = [
        ...childDirectories(path.join(root, TASK_ROOT)),
        ...childDirectories(path.join(root, EPIC_ROOT)).flatMap((epic) => childDirectories(path.join(epic, "tasks"))),
    ]
    return [...top, ...top.flatMap((task) => childDirectories(path.join(task, "tasks")))]
}

/**
 * The local Task (deliverable or parent) whose tracker reference is `label` (`#12`, `ENG-12`), repo-relative. Only a
 * directory named `<reference>-<slug>` can be its, so only those are read.
 */
export function findLocalTask(root: string, label: string): { directory: string; status: EntityStatus } | undefined {
    for (const directory of localTaskDirectories(root)) {
        if (!path.basename(directory).startsWith(`${label.replace(/^#/, "")}-`)) continue
        const status = readEntityStatus(directory)
        // readEntityStatus already checked that the directory mirrors the recorded parent.
        switch (status.entity) {
            case "epic":
                continue
            case "task":
            case "parentTask":
                if (trackerReferenceLabel(trackerReference(status.tracker)) === label)
                    return { directory: path.relative(root, directory), status }
        }
    }
    return undefined
}

/** A parent issue as a Task issue's reads name it: a GitHub number, or a Linear identifier. */
export type ParentIssueReference =
    | { provider: "github"; issueNumber: number }
    | { provider: "linear"; identifier: string }

/**
 * What this clone already has for a parent issue: a local Epic, a local parent Task, a local subtask (a leaf), another
 * local deliverable Task, or nothing.
 */
export type LocalParent =
    | { kind: "epic" }
    | { kind: "parentTask"; task: ParentTaskItem }
    | { kind: "subtask" }
    | { kind: "task" }
    | { kind: "none" }

/** What this clone has for a Task issue's parent issue; the tracker reads decide the rest. */
export function localParent(root: string, parent: ParentIssueReference): LocalParent {
    switch (parent.provider) {
        case "github":
            if (findLocalEpic(root, parent) !== undefined) return { kind: "epic" }
            break
        case "linear":
            break
    }
    const label = parent.provider === "github" ? `#${parent.issueNumber}` : parent.identifier
    const task = findLocalTask(root, label)
    if (!task) return { kind: "none" }
    const status = task.status
    switch (status.entity) {
        case "epic":
            return { kind: "none" }
        case "parentTask":
            return { kind: "parentTask", task: parentTaskItem(status.tracker) }
        case "task":
            return status.parent.kind === "task" ? { kind: "subtask" } : { kind: "task" }
    }
}

export function writeEntityStatus(entityDirectory: string, status: EntityStatus): void {
    if (!EntityStatusValidator.check(status))
        throw new Error(`cannot write invalid entity metadata: ${entityDirectory}`)
    writeTextAtomically(path.join(entityDirectory, ENTITY_METADATA_FILE), `${JSON.stringify(status, null, 2)}\n`)
}

function readJson(filePath: string, label: string): unknown {
    try {
        return JSON.parse(fs.readFileSync(filePath, "utf-8"))
    } catch (error) {
        const message = error instanceof Error ? error.message : String(error)
        throw new Error(`invalid ${label} in ${filePath}: ${message}`)
    }
}
