import * as fs from "node:fs"
import * as path from "node:path"
import { isDeepStrictEqual } from "node:util"

import { type Static, type TProperties, Type } from "typebox"

import {
    type WorkflowEntityView,
    type TrackerItemId,
    type ParentBranches,
    type PullRequestView,
    RelationRefused,
    relations,
    type TrackerItem,
} from "../../../extensions/__lib/agent.js"
import { compile, describeErrors } from "../../../extensions/__lib/schema.js"
import { PITON_DIR } from "../../../extensions/__lib/settings.js"
import {
    DeliverableKindSchema,
    ReadyBranchContractSchema,
    EPIC_ROOT,
    entityName,
    PROJECT_LOCAL_ROOT,
    TASK_ROOT,
    slugify,
    trackerReferenceLabel,
} from "./domain.js"
import {
    type EntityWrite,
    entityRelations,
    sourceOf,
    githubItemId,
    linearIssueId,
    linearProjectId,
    localDirectory,
    parseItemId,
    shippedPart,
    type StartedView,
    startedView,
    trackerItemFacts,
    type WorkflowRecord,
} from "./entity-record.js"
import { AcceptedPlanSchema } from "./plan-tasks.js"
import {
    nextParts,
    type PartIntent,
    partBranchPrefix,
    partsProblems,
    type ShippedPart,
    type TaskParts,
    TaskPartsSchema,
} from "./parts.js"
import {
    assertTrackerRecordInvariants,
    describeTaskParent,
    type EpicTrackerItem,
    type EntityTracker,
    EntityTrackerSchema,
    type ForgeRecord,
    ForgeRecordSchema,
    isEpicTrackerItem,
    isParentTaskItem,
    LinearIdentifierSchema,
    type ParentTaskItem,
    parentTaskItem,
    ParentTaskParentSchema,
    type TaskTrackerParent,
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
// no inner .local/ directory. An entity's structured data lives in piton's daemon, never in a file here.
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
// A deliverable Task owns one branch and, once submitted, one PR. A Task that ships in parts keeps `branch` as its
// contract (the first part's branch, and the base every part starts from and targets) and records its parts and the
// current part's PR intent in `parts`; it never has a top-level `forge`.
const branchProperties = {
    // The tracker item, or `local` for a standalone Task kept off the tracker.
    tracker: EntityTrackerSchema,
    branch: ReadyBranchContractSchema,
    forge: Type.Optional(ForgeRecordSchema),
    parts: Type.Optional(TaskPartsSchema),
}
// A parent (an Epic or a parent Task) has a base: the branch it starts from, and its children's start under the
// `none` relation. Under `umbrella`, acceptance creates its umbrella branch from the base, and its children start
// from that; the branch stays recorded after the relation returns to `none`, until it ships. Shipping it saves the
// PR intent here, since a parent's PR exists only with its umbrella branch.
const UmbrellaBranchSchema = Type.Object(
    { name: OneLineSchema, forge: Type.Optional(ForgeRecordSchema) },
    { additionalProperties: false },
)
// Which tracker issue each tagged planned Task is: its plan marker and the issue's stable identity. Task issue
// processing records it as the parent's planned children (`children_planned`), so piton's core can tell a worker's
// base from the work item it's for (`State::work_base`, with the parent's branches and a Task's `branch.start`).
export const TaskIssueSchema = Type.Object(
    {
        marker: OneLineSchema,
        // String enums, not literals: the schema reaches models through `record_plan_task_issue`.
        item: Type.Union([
            Type.Object(
                { provider: Type.Enum(["github"], { type: "string" }), issueNumber: Type.Integer({ minimum: 1 }) },
                { additionalProperties: false },
            ),
            Type.Object(
                { provider: Type.Enum(["linear"], { type: "string" }), issueId: OneLineSchema },
                { additionalProperties: false },
            ),
        ]),
    },
    { additionalProperties: false },
)
export type TaskIssue = Static<typeof TaskIssueSchema>
const parentProperties = {
    base: OneLineSchema,
    umbrella: Type.Optional(UmbrellaBranchSchema),
    taskIssues: Type.Optional(Type.Array(TaskIssueSchema)),
}
// The accepted plan (relation and Task list) is absent until the user first accepts the Epic plan.
const epicProperties = {
    tracker: TrackerRecordSchema,
    entity: Type.Literal("epic"),
    ...parentProperties,
    accepted: Type.Optional(AcceptedPlanSchema),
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
// A Task whose accepted plan lists subtasks. It has no Task branch or PR: `base` is the Task's own start before it
// became a parent, and an umbrella branch, when it has one, starts there. It always has a tracker item, since its
// subtasks are issues, and its own parent is an Epic or none.
const parentTaskProperties = {
    entity: Type.Literal("parentTask"),
    tracker: TrackerRecordSchema,
    kind: DeliverableKindSchema,
    parent: ParentTaskParentSchema,
    ...designProperty,
    ...parentProperties,
    accepted: AcceptedPlanSchema,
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

/** A Task with its own branch and, once submitted, PR. */
export type DeliverableStatus = Extract<EntityStatus, { entity: "task" }>

/** A parent's metadata: an Epic or a parent Task. */
export type ParentEntityStatus = Extract<EntityStatus, { entity: "epic" | "parentTask" }>

/** The finished parts an entity's published plan lists: a Task's that ships in parts, and none otherwise. */
export function planParts(status: EntityStatus): readonly ShippedPart[] {
    switch (status.entity) {
        case "task":
            return status.parts?.shipped ?? []
        case "epic":
        case "parentTask":
            return []
    }
}

/**
 * A branch being delivered through a PR: a whole Task's branch into its target, the current part of a Task that ships
 * in parts, or a parent's umbrella branch into its base. Every PR, shipping, cleanup, and user-review operation works
 * on one.
 */
export type Delivery =
    | { kind: "task"; status: DeliverableStatus; branch: string; target: string; forge?: ForgeRecord }
    | { kind: "part"; status: DeliverableStatus; parts: TaskParts; branch: string; target: string; forge?: PartIntent }
    | { kind: "umbrella"; status: ParentEntityStatus; branch: string; target: string; forge?: ForgeRecord }

/**
 * The delivery an entity has: a Task's branch, the current part's, or a parent's umbrella branch. A parent without
 * one, and a Task between parts, have none.
 */
export function requireDelivery(status: EntityStatus, operation: string): Delivery {
    switch (status.entity) {
        case "task": {
            const parts = status.parts
            if (!parts)
                return {
                    kind: "task",
                    status,
                    branch: status.branch.name,
                    target: status.branch.target,
                    ...(status.forge ? { forge: status.forge } : {}),
                }
            const current = parts.current
            switch (current.state) {
                case "working":
                    return {
                        kind: "part",
                        status,
                        parts,
                        branch: current.branch,
                        target: status.branch.target,
                        ...(current.forge ? { forge: current.forge } : {}),
                    }
                case "between":
                    throw new Error(
                        `${operation} needs a part branch, and this Task is between parts: start the next part with start_next_task_part, or set it Done`,
                    )
            }
        }
        case "epic":
        case "parentTask": {
            const umbrella = status.umbrella
            if (!umbrella)
                throw new Error(
                    `${operation} needs a branch to deliver; this ${status.entity === "epic" ? "Epic" : "parent Task"} has no umbrella branch, so its children deliver to its base ${status.base}`,
                )
            return {
                kind: "umbrella",
                status,
                branch: umbrella.name,
                target: status.base,
                ...(umbrella.forge ? { forge: umbrella.forge } : {}),
            }
        }
    }
}

/**
 * The entity's metadata with the delivery's PR intent and PR title saved where its kind keeps them: a whole Task's and
 * an umbrella's title is the entity's, which follows its tracker item; a part's is its own.
 */
export function withForgeIntent(delivery: Delivery, forge: ForgeRecord, title: string): EntityStatus {
    switch (delivery.kind) {
        case "task":
            return { ...delivery.status, forge, title }
        case "part":
            return {
                ...delivery.status,
                parts: nextParts(delivery.parts, { kind: "intentSaved", intent: { ...forge, title } }),
            }
        case "umbrella":
            return { ...delivery.status, umbrella: { name: delivery.branch, forge }, title }
    }
}

/**
 * What an entity's PRs deliver: the `whole` entity (a Task's one PR, or a parent's umbrella branch), or one `part` of a
 * Task that ships in parts. It decides how a PR refers to the issue, and holds between parts too.
 */
export function prDelivery(status: EntityStatus): "whole" | "part" {
    switch (status.entity) {
        case "task":
            return status.parts ? "part" : "whole"
        case "epic":
        case "parentTask":
            return "whole"
    }
}

/** The PR title a delivery's saved intent was created with. */
export function deliveryTitle(delivery: Delivery): string {
    switch (delivery.kind) {
        case "task":
        case "umbrella":
            return delivery.status.title
        case "part":
            if (!delivery.forge) throw new Error("the current part has no PR intent, so no PR title")
            return delivery.forge.title
    }
}

/** The Task whose own branch an operation needs: a Task's branch review. A parent has no Task branch. */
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

/** An entity read from piton's daemon: its status, and the revision every write of it names. */
export interface Entity {
    /** Absolute directory. */
    directory: string
    status: EntityStatus
    revision: number
    /** Provider IDs recorded from evidence (a Project item, Linear IDs): a cache under exact scopes. */
    resourceIds: WorkflowRecord["resourceIds"]
    /** Its pull requests, in the order they were recorded. */
    pullRequests: PullRequestView[]
}

/** The entity at `entityDirectory`, from piton's daemon, with its invariants checked. */
export async function readEntity(entityDirectory: string): Promise<Entity> {
    const directory = path.resolve(entityDirectory)
    const entity = readBack(directory, await entityRelations(directory).byDirectory(directory))
    if (!EntityStatusValidator.check(entity.status)) {
        const details = describeErrors(EntityStatusValidator.errors(entity.status)).join("; ")
        throw new Error(`invalid entity ${localDirectory(directory)}: ${details}`)
    }
    await assertEntityStatusInvariants(entity.status, directory)
    return entity
}

/** The entity's status; for a step that doesn't write it back. */
export async function readEntityStatus(entityDirectory: string): Promise<EntityStatus> {
    return (await readEntity(entityDirectory)).status
}

/**
 * Records an entity this session starts (or starts again: a restore, a resume) in piton's daemon, which has the
 * session take its item up. A new entity names no revision; one already started names the revision it was read at.
 * A new Task that ships in parts (a restore) records its finished parts' PRs first, since its status lists them.
 */
export async function startEntity(
    directory: string,
    status: EntityStatus,
    current?: Pick<Entity, "revision" | "resourceIds">,
): Promise<Entity> {
    if (!EntityStatusValidator.check(status)) throw new Error(`cannot record invalid entity: ${directory}`)
    const client = entityRelations(directory)
    const write = decomposeStatus(status, current?.resourceIds ?? [])
    const revision = current?.revision ?? (await orphanRevision(directory, write.owner))
    if (!current && status.entity === "task" && status.parts?.shipped.length) {
        // The PRs need the entity, and the entity's state lists the parts: start it as its first part, record the
        // finished parts' PRs, then save the full state over that first revision.
        const { parts, ...rest } = status
        const first = startedView(
            await client.workflowEntityStarted({
                directory,
                ...decomposeStatus({ ...rest, parts: { shipped: [], current: parts.current } }, []),
                ...(revision !== undefined ? { revision } : {}),
            }),
            directory,
        )
        await recordShippedParts(directory, status)
        return readBack(directory, await client.workflowEntityWorkflow(directory, first.revision, write.workflow))
    }
    const view = await client.workflowEntityStarted({
        directory,
        ...write,
        ...(revision !== undefined ? { revision } : {}),
    })
    // A parent that lists its Task issues (a restore) records them as its planned children, in order.
    const listed = status.entity === "task" ? [] : (status.taskIssues ?? [])
    if (!listed.length || !write.owner || write.owner.kind !== "tracked") return readBack(directory, view)
    const repository = status.tracker.provider === "github" ? status.tracker.repository : undefined
    const children = listed.map((issue) => taskIssueItem(issue, repository))
    const known = new Set(view.children.map((child) => child.id))
    const kept = view.children
        .filter((child) => !children.some((item) => item.id === child.id))
        .map((child) => trackerItemFacts(child.id, child.title, child.reference))
    if (children.every((child) => known.has(child.id)) && !kept.length) return readBack(directory, view)
    await client.childrenPlanned(write.owner.item.id, [...children, ...kept])
    return readBack(directory, await client.byDirectory(directory))
}

/**
 * The revision of the record an entity started fresh in this clone takes over: the record at its directory, which the
 * caller just created, or its item's record at a directory that's gone. A user who deletes an entity's directory
 * deletes the entity, but piton's daemon still has its record. A record whose directory still exists is another live
 * entity's, so the start names no revision and the daemon refuses it.
 */
async function orphanRevision(directory: string, owner: EntityWrite["owner"]): Promise<number | undefined> {
    const client = entityRelations(directory)
    const root = sourceOf(directory)
    const atDirectory = await client.byDirectory(directory).catch((error: unknown) => {
        if (error instanceof RelationRefused && error.refusal.why === "unknown_workflow_entity") return undefined
        throw error
    })
    const views = [atDirectory, owner?.kind === "tracked" ? await client.byTrackerItem(owner.item.id) : undefined]
    for (const view of views) {
        if (view?.state !== "started") continue
        const at = path.join(root, PROJECT_LOCAL_ROOT, view.directory)
        if (path.resolve(at) === path.resolve(directory) || !fs.existsSync(at)) return view.revision
    }
    return undefined
}

/** A planned Task issue as the daemon's item facts; its title is its marker until a read names it. */
function taskIssueItem(issue: TaskIssue, repository: GitHubRepository | undefined): TrackerItem {
    switch (issue.item.provider) {
        case "github":
            if (!repository) throw new Error("a GitHub Task issue needs the parent's repository")
            return trackerItemFacts(githubItemId(repository, issue.item.issueNumber), issue.marker, issue.marker)
        case "linear":
            return trackerItemFacts(linearIssueId(issue.item.issueId), issue.marker, issue.marker)
    }
}

/** A restored Task's finished parts, as its PRs: each with its part title, and its outcome as the PR's state. */
async function recordShippedParts(directory: string, status: DeliverableStatus): Promise<void> {
    const client = entityRelations(directory)
    for (const part of status.parts?.shipped ?? []) {
        const repository = pullRepository(part.pullRequest.url)
        await client.pullRequestRecorded({
            directory,
            repository,
            number: part.pullRequest.number,
            url: part.pullRequest.url,
            head: part.branch,
            target: status.branch.target,
            part: { title: part.title },
        })
        await client.pullRequestState(
            repository,
            part.pullRequest.number,
            part.outcome === "merged" ? "merged" : "closed",
        )
    }
}

/** `owner/repo` from a GitHub pull request URL. */
function pullRepository(url: string): string {
    const match = /^https:\/\/github\.com\/([^/]+)\/([^/]+)\/pull\/[1-9][0-9]*$/.exec(url)
    if (!match) throw new Error(`${url} isn't a GitHub pull request URL`)
    return `${match[1]}/${match[2]}`
}

/**
 * Saves a read entity's new status over the revision it was read at: its relations (branch, kind, parent, title)
 * through `workflow_entity_changed` when they changed, else only its workflow state. A write landed since the read is
 * refused (`stale_state`), and nothing changes. Returns the entity as stored.
 */
export async function saveEntity(
    entity: Entity,
    next: EntityStatus,
    resourceIds: WorkflowRecord["resourceIds"] = entity.resourceIds,
): Promise<Entity> {
    if (!EntityStatusValidator.check(next)) throw new Error(`cannot write invalid entity: ${entity.directory}`)
    const before = decomposeStatus(entity.status, entity.resourceIds)
    const after = decomposeStatus(next, resourceIds)
    const client = entityRelations(entity.directory)
    const relationsChanged =
        !isDeepStrictEqual(before.owner, after.owner) ||
        !isDeepStrictEqual(before.shape, after.shape) ||
        before.parent !== after.parent
    if (!relationsChanged && isDeepStrictEqual(before.workflow, after.workflow)) return { ...entity, status: next }
    const view = relationsChanged
        ? await client.workflowEntityChanged({ directory: entity.directory, ...after, revision: entity.revision })
        : await client.workflowEntityWorkflow(entity.directory, entity.revision, after.workflow)
    return readBack(entity.directory, view)
}

/**
 * Moves a read entity to `directory` with its new status (a Task converted to an Epic): one `workflow_entity_changed`
 * over the revision read, so the record keeps its sessions, plan page, and relations.
 */
export async function moveEntity(entity: Entity, directory: string, next: EntityStatus): Promise<Entity> {
    if (!EntityStatusValidator.check(next)) throw new Error(`cannot write invalid entity: ${directory}`)
    const view = await entityRelations(directory).workflowEntityChanged({
        directory,
        ...decomposeStatus(next, entity.resourceIds),
        revision: entity.revision,
        from: entity.directory,
    })
    return readBack(directory, view)
}

/** Reads `directory` and saves what `change` makes of its status, in one step. */
export async function updateEntity(
    directory: string,
    change: (status: EntityStatus) => EntityStatus | Promise<EntityStatus>,
): Promise<Entity> {
    const entity = await readEntity(directory)
    return saveEntity(entity, await change(entity.status))
}

function readBack(directory: string, view: WorkflowEntityView): Entity {
    const started = startedView(view, directory)
    return {
        directory: path.resolve(directory),
        status: composeStatus(started, directory),
        revision: started.revision,
        resourceIds: started.workflow.resourceIds,
        pullRequests: view.pull_requests,
    }
}

/** The tracker item an entity's status names, as the daemon's facts. */
export function entityItem(status: EntityStatus): TrackerItem | undefined {
    const tracker = status.tracker
    const reference = trackerReferenceLabel(trackerReference(tracker))
    switch (tracker.provider) {
        case "local":
            return undefined
        case "github":
            return trackerItemFacts(
                githubItemId(tracker.repository, tracker.external.issueNumber),
                status.title,
                reference,
            )
        case "linear":
            switch (tracker.resource) {
                case "project":
                    return trackerItemFacts(linearProjectId(tracker.external.projectId), status.title, reference)
                case "issue":
                    return trackerItemFacts(linearIssueId(tracker.external.issueId), status.title, reference)
            }
    }
}

/** The item ID of a Task's tracker parent. */
export function parentItemId(
    parent: TaskTrackerParent,
    repository: GitHubRepository | undefined,
): TrackerItemId | undefined {
    switch (parent.kind) {
        case "none":
            return undefined
        case "epic":
            switch (parent.epic.provider) {
                case "github":
                    if (!repository) throw new Error("a GitHub parent needs the tracker's repository")
                    return githubItemId(repository, parent.epic.issueNumber)
                case "linear":
                    return linearProjectId(parent.epic.projectId)
            }
        case "task":
            switch (parent.task.provider) {
                case "github":
                    if (!repository) throw new Error("a GitHub parent needs the tracker's repository")
                    return githubItemId(repository, parent.task.issueNumber)
                case "linear":
                    return linearIssueId(parent.task.issueId)
            }
    }
}

type GitHubRepository = { owner: string; repo: string }

function trackerRepository(tracker: EntityTracker): GitHubRepository | undefined {
    return tracker.provider === "github" ? tracker.repository : undefined
}

/** The daemon's relations and workflow state for an entity's status. */
export function decomposeStatus(status: EntityStatus, resourceIds: WorkflowRecord["resourceIds"]): EntityWrite {
    const item = entityItem(status)
    const owner: EntityWrite["owner"] = item ? { kind: "tracked", item } : { kind: "local", title: status.title }
    const tracker = trackerState(status.tracker)
    switch (status.entity) {
        case "epic":
            return {
                owner,
                shape: { kind: "epic", branches: parentBranches(status) },
                workflow: {
                    entity: "epic",
                    slug: status.slug,
                    tracker,
                    resourceIds,
                    ...(status.umbrella?.forge ? { umbrellaForge: status.umbrella.forge } : {}),
                    ...(status.accepted ? { accepted: status.accepted } : {}),
                    ...(status.convertedFrom ? { convertedFrom: status.convertedFrom } : {}),
                },
            }
        case "parentTask": {
            const parent = parentItemId(status.parent, trackerRepository(status.tracker))
            return {
                owner,
                shape: { kind: "parent_task", branches: parentBranches(status) },
                ...(parent ? { parent } : {}),
                workflow: {
                    entity: "parentTask",
                    slug: status.slug,
                    tracker,
                    resourceIds,
                    kind: status.kind,
                    ...(status.design ? { design: status.design } : {}),
                    ...(status.umbrella?.forge ? { umbrellaForge: status.umbrella.forge } : {}),
                    accepted: status.accepted,
                },
            }
        }
        case "task": {
            const parent = parentItemId(status.parent, trackerRepository(status.tracker))
            return {
                owner,
                shape: {
                    kind: "task",
                    branch: { name: status.branch.name, start: status.branch.start, target: status.branch.target },
                },
                ...(parent ? { parent } : {}),
                workflow: {
                    entity: "task",
                    slug: status.slug,
                    tracker,
                    resourceIds,
                    kind: status.kind,
                    ...(status.design ? { design: status.design } : {}),
                    branchSource: status.branch.source,
                    ...(status.forge ? { forge: status.forge } : {}),
                    ...(status.parts
                        ? {
                              parts: {
                                  current: status.parts.current,
                                  finished: status.parts.shipped.map((part) => ({
                                      branch: part.branch,
                                      outcome: part.outcome,
                                  })),
                              },
                          }
                        : {}),
                },
            }
        }
    }
}

function parentBranches(status: ParentEntityStatus): ParentBranches {
    return {
        base: status.base,
        ...(status.umbrella ? { umbrella: status.umbrella.name } : {}),
        relation: status.accepted?.relation ?? "none",
    }
}

function trackerState(tracker: EntityTracker): WorkflowRecord["tracker"] {
    switch (tracker.provider) {
        case "local":
            return { provider: "local", createdAt: tracker.createdAt }
        case "github":
            return {
                provider: "github",
                planComment: tracker.planComment,
                ...(tracker.planAnnouncement ? { planAnnouncement: tracker.planAnnouncement } : {}),
            }
        case "linear":
            switch (tracker.resource) {
                case "project":
                    return {
                        provider: "linear",
                        resource: "project",
                        createdAt: tracker.external.createdAt,
                        planDocument: tracker.planDocument,
                        ...(tracker.planAnnouncement ? { planAnnouncement: tracker.planAnnouncement } : {}),
                    }
                case "issue":
                    return {
                        provider: "linear",
                        resource: "issue",
                        identifier: tracker.external.identifier,
                        planDocument: tracker.planDocument,
                        ...(tracker.planAnnouncement ? { planAnnouncement: tracker.planAnnouncement } : {}),
                    }
            }
    }
}

/** The status an entity's relations and workflow state make. */
function composeStatus({ view, workflow }: StartedView, directory: string): EntityStatus {
    const title = view.owner.kind === "tracked" ? view.owner.item.title : view.owner.title
    const tracker = composeTracker(view, workflow, directory)
    const parent = composeParent(view)
    switch (workflow.entity) {
        case "epic": {
            if (view.shape.kind !== "epic") throw new Error(`${directory}'s shape isn't an Epic's`)
            const branches = view.shape.branches
            if (tracker.provider === "local") throw new Error(`${directory}: an Epic needs a tracker item`)
            return {
                slug: workflow.slug,
                title,
                tracker,
                entity: "epic",
                base: branches.base,
                ...umbrella(branches, workflow.umbrellaForge),
                ...taskIssues(view),
                ...(workflow.accepted ? { accepted: workflow.accepted } : {}),
                ...(workflow.convertedFrom ? { convertedFrom: workflow.convertedFrom } : {}),
            }
        }
        case "parentTask": {
            if (view.shape.kind !== "parent_task") throw new Error(`${directory}'s shape isn't a parent Task's`)
            const branches = view.shape.branches
            if (tracker.provider === "local") throw new Error(`${directory}: a parent Task needs a tracker item`)
            if (parent.kind === "task") throw new Error(`${directory}: a parent Task can't be a subtask`)
            return {
                slug: workflow.slug,
                title,
                tracker,
                entity: "parentTask",
                kind: workflow.kind,
                parent,
                ...(workflow.design ? { design: workflow.design } : {}),
                base: branches.base,
                ...umbrella(branches, workflow.umbrellaForge),
                ...taskIssues(view),
                accepted: workflow.accepted,
            }
        }
        case "task": {
            if (view.shape.kind !== "task") throw new Error(`${directory}'s shape isn't a Task's`)
            const branch = view.shape.branch
            return {
                slug: workflow.slug,
                title,
                tracker,
                entity: "task",
                kind: workflow.kind,
                parent,
                ...(workflow.design ? { design: workflow.design } : {}),
                branch: { state: "ready", ...branch, source: workflow.branchSource },
                ...(workflow.forge ? { forge: workflow.forge } : {}),
                ...(workflow.parts ? { parts: composeParts(view, workflow.parts, directory) } : {}),
            }
        }
    }
}

function umbrella(branches: ParentBranches, forge: ForgeRecord | undefined) {
    return branches.umbrella ? { umbrella: { name: branches.umbrella, ...(forge ? { forge } : {}) } } : {}
}

/** A parent's planned children, as the plan markers and stable identities the workflows match on. */
function taskIssues(view: WorkflowEntityView): { taskIssues?: TaskIssue[] } {
    const issues = view.children.flatMap((child): TaskIssue[] => {
        if (!child.reference) return []
        const item = parseItemId(child.id)
        switch (item.provider) {
            case "github":
                return [{ marker: child.reference, item: { provider: "github", issueNumber: item.number } }]
            case "linear":
                return item.resource === "issue"
                    ? [{ marker: child.reference, item: { provider: "linear", issueId: item.id } }]
                    : []
        }
    })
    return issues.length ? { taskIssues: issues } : {}
}

function composeParts(
    view: WorkflowEntityView,
    parts: NonNullable<Extract<WorkflowRecord, { entity: "task" }>["parts"]>,
    directory: string,
): TaskParts {
    // Each part has its own branch, so a finished part's PR is the part PR from its branch (the first recorded, when the
    // forge has two). The daemon also records part PRs it finds on the forge (a part shipped from another checkout),
    // which the workflow's own list may not have: order alone can't pair them.
    const pulls = view.pull_requests.filter((pull) => pull.part).sort((a, b) => a.part!.order - b.part!.order)
    const shipped = parts.finished.map((part) => {
        const pull = pulls.find((candidate) => candidate.head === part.branch)
        if (!pull) throw new Error(`${directory} records a finished part on ${part.branch} but has no part PR from it`)
        return shippedPart(pull, part)
    })
    return { shipped, current: parts.current }
}

function composeTracker(view: WorkflowEntityView, workflow: WorkflowRecord, directory: string): EntityTracker {
    const state = workflow.tracker
    if (state.provider === "local") {
        if (view.owner.kind !== "local") throw new Error(`${directory}: a local Task has no tracker item`)
        return { provider: "local", createdAt: state.createdAt }
    }
    if (view.owner.kind !== "tracked") throw new Error(`${directory} has no tracker item`)
    const item = parseItemId(view.owner.item.id)
    const announcement = state.planAnnouncement ? { planAnnouncement: state.planAnnouncement } : {}
    switch (state.provider) {
        case "github":
            if (item.provider !== "github") throw new Error(`${directory}'s item isn't a GitHub issue`)
            return {
                provider: "github",
                repository: { owner: item.owner, repo: item.repo },
                external: { issueNumber: item.number },
                planComment: state.planComment,
                ...announcement,
            }
        case "linear":
            if (item.provider !== "linear" || item.resource !== state.resource)
                throw new Error(`${directory}'s item isn't a Linear ${state.resource}`)
            switch (state.resource) {
                case "project":
                    return {
                        provider: "linear",
                        resource: "project",
                        external: { projectId: item.id, createdAt: state.createdAt },
                        planDocument: state.planDocument,
                        ...announcement,
                    }
                case "issue":
                    return {
                        provider: "linear",
                        resource: "issue",
                        external: { issueId: item.id, identifier: state.identifier },
                        planDocument: state.planDocument,
                        ...announcement,
                    }
            }
    }
}

function composeParent(view: WorkflowEntityView): TaskTrackerParent {
    const parent = view.parent
    if (!parent) return { kind: "none" }
    const item = parseItemId(parent.item)
    switch (parent.kind) {
        case "epic":
            switch (item.provider) {
                case "github":
                    return { kind: "epic", epic: { provider: "github", issueNumber: item.number } }
                case "linear":
                    return { kind: "epic", epic: { provider: "linear", projectId: item.id } }
            }
        case "parent_task":
            switch (item.provider) {
                case "github":
                    return { kind: "task", task: { provider: "github", issueNumber: item.number } }
                case "linear":
                    if (!parent.reference) throw new Error(`the parent Task ${parent.item} has no identifier`)
                    return {
                        kind: "task",
                        task: { provider: "linear", issueId: item.id, identifier: parent.reference },
                    }
            }
    }
}

async function assertEntityStatusInvariants(status: EntityStatus, entityDirectory: string): Promise<void> {
    const fail = (message: string): never => {
        throw new Error(`invalid entity ${localDirectory(entityDirectory)}: ${message}`)
    }
    if (slugify(status.slug) !== status.slug) fail("slug is not normalized")
    if (path.basename(entityDirectory) !== expectedEntityDirectoryName(status))
        fail("directory name does not match the tracker identity and slug")
    assertTrackerRecordInvariants(status.entity, status.tracker, fail)
    switch (status.entity) {
        case "epic":
            assertUmbrellaInvariants(status, fail)
            if (status.convertedFrom && (status.tracker.provider !== "linear" || status.tracker.resource !== "project"))
                fail("only a Linear Epic records the issue it was converted from")
            return
        case "task":
            assertBranchInvariants(status, fail)
            return assertTaskParentInvariants(status, status.branch.start, entityDirectory, fail)
        case "parentTask":
            assertUmbrellaInvariants(status, fail)
            // The schema already keeps its parent to an Epic or none: subtasks are leaves.
            return assertTaskParentInvariants(status, status.base, entityDirectory, fail)
    }
}

function assertUmbrellaInvariants(status: ParentEntityStatus, fail: (message: string) => never): void {
    const umbrella = status.umbrella
    if (!umbrella) return
    if (umbrella.name === status.base) fail(`the umbrella branch ${umbrella.name} can't be its own base`)
    if (umbrella.forge && (umbrella.forge.head !== umbrella.name || umbrella.forge.target !== status.base))
        fail("the umbrella branch's PR intent must run from the umbrella branch to the base")
}

/** The branches a parent's children may start from: its base, and its umbrella branch once it exists. */
export function childStarts(parent: ParentEntityStatus): string[] {
    return [parent.base, ...(parent.umbrella ? [parent.umbrella.name] : [])]
}

function assertBranchInvariants(status: DeliverableStatus, fail: (message: string) => never): void {
    if (status.forge && (status.forge.head !== status.branch.name || status.forge.target !== status.branch.target))
        fail("forge association must match the branch contract")
    // Every branch entity starts from and delivers to one branch.
    if (status.branch.start !== status.branch.target)
        fail("branch start/target do not match the entity branch contract: both name the same branch")
    const parts = status.parts
    if (!parts) return
    // A Task in parts keeps each part's PR intent in `parts`, never a whole-Task intent.
    if (status.forge) fail("a Task that ships in parts keeps its PR intent in parts, not in forge")
    let prefix: string
    try {
        prefix = partBranchPrefix(status.branch.name, trackerReference(status.tracker))
    } catch (error) {
        return fail(error instanceof Error ? error.message : String(error))
    }
    for (const problem of partsProblems(parts, status.branch.name, status.branch.target, prefix)) fail(problem)
}

type TaskStatus = Extract<EntityStatus, { entity: "task" | "parentTask" }>

/** `start` is the branch the Task starts from: a deliverable Task's branch start, or a parent Task's `base`. */
async function assertTaskParentInvariants(
    task: TaskStatus,
    start: string,
    entityDirectory: string,
    fail: (message: string) => never,
): Promise<void> {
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
            const epic = await readEntityStatus(parent.directory)
            if (epic.entity !== "epic") return fail("Task container is not an Epic")
            if (tracker.provider === "local") return fail("an Epic Task can't be local; its Epic created its issue")
            if (tracker.provider !== epic.tracker.provider) fail("Task and parent Epic use different trackers")
            if (recorded.kind !== "epic" || !isEpicTrackerItem(epic.tracker, recorded.epic))
                fail(`the Task's parent is ${describeTaskParent(recorded)}, not the Epic it lives under`)
            // The relation may change after a Task starts, so either start stays valid.
            if (!childStarts(epic).includes(start))
                fail(`Task start ${start} is neither the containing Epic's base nor its umbrella branch`)
            return
        }
        case "task": {
            if (task.entity === "parentTask") return fail("subtasks are leaves: a parent Task can't be a subtask")
            const owner = await readEntityStatus(parent.directory)
            if (owner.entity !== "parentTask") return fail("subtask container is not a parent Task")
            if (tracker.provider === "local") return fail("a subtask can't be local; its parent Task created its issue")
            if (tracker.provider !== owner.tracker.provider) fail("subtask and parent Task use different trackers")
            if (recorded.kind !== "task" || !isParentTaskItem(owner.tracker, recorded.task))
                fail(`the Task's parent is ${describeTaskParent(recorded)}, not the parent Task it lives under`)
            if (!childStarts(owner).includes(start))
                fail(`subtask start ${start} is neither its parent Task's base nor its umbrella branch`)
            return
        }
    }
}

/** An entity directory's path relative to the repository: from the local root on. */
export function repoRelativeEntityDirectory(directory: string): string {
    const resolved = path.resolve(directory)
    const marker = `${path.sep}${path.join(...PROJECT_LOCAL_ROOT.split("/"))}${path.sep}`
    const at = resolved.lastIndexOf(marker)
    if (at < 0) throw new Error(`not an entity directory under ${PROJECT_LOCAL_ROOT}: ${directory}`)
    return resolved.slice(at + 1)
}

/** The repo-relative directory of every started Task of a parent (an Epic or a parent Task), keyed by its marker. */
export async function readPlanTaskDirectories(parentDirectory: string): Promise<Map<string, string>> {
    const view = await entityRelations(parentDirectory).byDirectory(parentDirectory)
    const tasks = new Map<string, string>()
    for (const child of view.children) {
        if (!child.directory || !child.reference) continue
        if (tasks.has(child.reference)) throw new Error(`multiple Task directories use ${child.reference}`)
        tasks.set(child.reference, path.join(PROJECT_LOCAL_ROOT, child.directory))
    }
    return tasks
}

/** The started entity for `item` in `root`'s source, repo-relative, when there's one. */
async function entityForItem(
    root: string,
    item: TrackerItemId,
): Promise<{ directory: string; status: EntityStatus } | undefined> {
    const view = await relations(root, "workflow tools").byTrackerItem(item)
    if (!view || view.state !== "started") return undefined
    const directory = path.join(root, PROJECT_LOCAL_ROOT, view.directory)
    if (!fs.existsSync(directory)) return undefined
    return { directory: path.relative(root, directory), status: await readEntityStatus(directory) }
}

/** The local Epic directory for a tracker item, when this clone has one. */
export async function findLocalEpic(root: string, epic: EpicTrackerItem): Promise<string | undefined> {
    const repository = epic.provider === "github" ? await trackerRepositoryOf(root) : undefined
    const id =
        epic.provider === "github" ? githubItemId(repository!, epic.issueNumber) : linearProjectId(epic.projectId)
    const found = await entityForItem(root, id)
    return found?.status.entity === "epic" ? found.directory : undefined
}

/** A Task issue as the Epic lookup needs it: a GitHub issue by number, a Linear issue by UUID. */
export type TaskIssueIdentity = { provider: "github"; issueNumber: number } | { provider: "linear"; issueId: string }

/**
 * The local Epic a Task issue now is, when this clone has one: on GitHub the Epic on the same issue (a converted
 * Task keeps it), on Linear the Epic whose Project replaced the issue (`convertedFrom`).
 */
export async function findLocalEpicForIssue(root: string, issue: TaskIssueIdentity): Promise<string | undefined> {
    switch (issue.provider) {
        case "github":
            return findLocalEpic(root, issue)
        case "linear":
            for (const summary of await relations(root, "workflow tools").workflowEntities()) {
                if (summary.shape.kind !== "epic") continue
                const directory = path.join(root, PROJECT_LOCAL_ROOT, summary.directory)
                if (!fs.existsSync(directory)) continue
                const status = await readEntityStatus(directory)
                if (status.entity === "epic" && status.convertedFrom?.issueId === issue.issueId)
                    return path.relative(root, directory)
            }
            return undefined
    }
}

/** The configured GitHub tracker repository, for building a GitHub item's stable ID. */
async function trackerRepositoryOf(root: string): Promise<GitHubRepository> {
    const { loadIntegrationRoles } = await import("../integrations/config.js")
    const roles = loadIntegrationRoles(root)
    const tracker = roles.tracker.state === "on" ? roles.tracker.config : undefined
    if (tracker?.provider !== "github") throw new Error("a GitHub item lookup needs the configured GitHub tracker")
    return tracker.repository
}

/**
 * The local Task (deliverable or parent) whose tracker reference is `label` (`#12`, `ENG-12`), repo-relative.
 */
export async function findLocalTask(
    root: string,
    label: string,
): Promise<{ directory: string; status: EntityStatus } | undefined> {
    for (const summary of await relations(root, "workflow tools").workflowEntities()) {
        if (summary.reference !== label) continue
        switch (summary.shape.kind) {
            case "epic":
                continue
            case "task":
            case "parent_task": {
                const directory = path.join(root, PROJECT_LOCAL_ROOT, summary.directory)
                if (!fs.existsSync(directory)) continue
                return { directory: path.relative(root, directory), status: await readEntityStatus(directory) }
            }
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
export async function localParent(root: string, parent: ParentIssueReference): Promise<LocalParent> {
    switch (parent.provider) {
        case "github":
            if ((await findLocalEpic(root, parent)) !== undefined) return { kind: "epic" }
            break
        case "linear":
            break
    }
    const label = parent.provider === "github" ? `#${parent.issueNumber}` : parent.identifier
    const task = await findLocalTask(root, label)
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
