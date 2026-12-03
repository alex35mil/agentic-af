import * as fs from "node:fs"
import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile, describeErrors, parse } from "../../../extensions/__lib/schema.js"
import * as project from "../../../extensions/__lib/project.js"
import type { McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import {
    DeliverableKindSchema,
    EPIC_ROOT,
    entityName,
    formatBranchName,
    readyBranch,
    type ReadyBranchContract,
    slugify,
    TASK_ROOT,
    trackerReferenceLabel,
} from "../__lib/domain.js"
import {
    type ConvertedFrom,
    ENTITY_METADATA_FILE,
    LOCAL_DESIGNS_DIR,
    LOCAL_NOTES_FILE,
    LOCAL_PENDING_FILE,
    LOCAL_REVIEWS_DIR,
    LOCAL_SCRATCH_DIR,
    type EntityStatus,
    EntityStatusValidator,
    localParent,
    readEntityStatus,
    resolveEntityDirectory,
    writeEntityStatus,
} from "../__lib/entity.js"
import type { ResourceIds } from "../integrations/resource-ids/resource-ids.js"
import { stripPublicationSignature } from "../integrations/publication/signature.js"
import { resourceIdsFromTrackerObject } from "./resource-ids.js"
import { epicIssue } from "./route.js"
import { type Parent, parentStart, plannedChild, requireParent } from "../__lib/parent.js"
import { issueParent, type IssueReads, IssueReadsSchema } from "../integrations/issue-parent.js"
import * as Git from "../../../extensions/__lib/git.js"
import * as Branch from "../__lib/branch.js"
import {
    assertArtifactPersistencePrepared,
    assertWorkerArtifactsLinked,
    type ProjectConfig,
} from "../__lib/project-config.js"
import { loadIntegrationRoles, requireTracker, type TrackerConfig } from "../integrations/config.js"
import { LabelSelectionFailure, LabelSelectionSchema, selectedLabelNames } from "../integrations/labels/selection.js"
import {
    GitHubTrackerObjectSchema,
    GitHubTrackerObjectValidator,
    LinearProjectObjectSchema,
    LinearProjectObjectValidator,
    type TaskTrackerParent,
    type TrackerObject,
    trackerRecordFromObject,
    trackerReference,
} from "../integrations/records.js"

const OneLineSchema = Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" })

const baseProperties = {
    title: Type.String({
        minLength: 1,
        pattern: "^[^\\r\\n]+$",
        description:
            "User-approved cleaned title; correct accidental spelling, capitalization, punctuation, and formatting without changing meaning or exact technical literals",
    }),
    slug: OneLineSchema,
    request: Type.String({
        minLength: 1,
        description:
            "User-approved durable Request; preserve meaning while correcting grammar, spelling, capitalization, punctuation, and formatting; use the workflow command argument for new work or the tracker item's title/name and description for adopted work, plus agreed clarifications",
    }),
}
const epicProperties = { ...baseProperties, entity: Type.Literal("epic") }
const taskEntityProperties = { ...baseProperties, kind: DeliverableKindSchema, entity: Type.Literal("task") }
// Only new work picks labels before its tracker object exists; adopted work keeps its own.
const preflightLabels = { labels: Type.Optional(LabelSelectionSchema) }

// The read-only checks that run before a new Epic or standalone Task tracker object is created. An Epic
// Task never creates its object: its Epic's issue processing did.
export const EpicPreflightSchema = Type.Object(
    { ...epicProperties, ...preflightLabels },
    { additionalProperties: false },
)
export const TaskPreflightSchema = Type.Object(
    { ...taskEntityProperties, ...preflightLabels },
    { additionalProperties: false },
)
export const PreflightSchema = Type.Union([EpicPreflightSchema, TaskPreflightSchema])
export const PreflightValidator = compile(PreflightSchema)
export type PreflightInput = Static<typeof PreflightSchema>

/** The fields an Epic's init tool shares with its preflight, without the label selection. */
export const EpicInitializationPropertiesSchema = Type.Object(
    Type.Omit(Type.Object(epicProperties), ["entity"]).properties,
    { additionalProperties: false },
)
/**
 * A Task's init tool fields: its preflight's, without the labels, plus the issue's tracker reads. The reads,
 * never caller input, decide the tracker object and the parent: an Epic Task adopts the queued issue its Epic's
 * issue processing created, and the issue's marker selects the plan Task, whose Kind must match.
 */
export const TaskInitializationPropertiesSchema = Type.Object(
    {
        ...Type.Omit(Type.Object(taskEntityProperties), ["entity"]).properties,
        reads: IssueReadsSchema,
        projectItemId: Type.Optional(
            Type.Integer({
                minimum: 1,
                maximum: Number.MAX_SAFE_INTEGER,
                description:
                    "GitHub, adopted work only: the numeric Project item ID from the Project read, recorded with the issue",
            }),
        ),
    },
    { additionalProperties: false },
)

// Initialization records an existing tracker object, created or adopted, as the entity.
export const EntityInitializationSchema = Type.Union([
    Type.Object(
        {
            ...epicProperties,
            object: Type.Union([GitHubTrackerObjectSchema, LinearProjectObjectSchema]),
        },
        { additionalProperties: false },
    ),
    Type.Object(
        { ...TaskInitializationPropertiesSchema.properties, entity: Type.Literal("task") },
        { additionalProperties: false },
    ),
])
export const EntityInitializationValidator = compile(EntityInitializationSchema)
export type EntityInitialization = Static<typeof EntityInitializationSchema>

export interface InitializeEntityOptions {
    cwd: string
    now?: Date
    tools?: McpToolCatalog
    /** Runs the branch cleanup after a failed initialization (tests); piton's daemon in a sandboxed session. */
    runner?: Branch.ProgramRunner
}

/**
 * What initialization creates: an Epic, with its base and no branch, or a Task with its branch. A Task becomes a
 * parent only on acceptance. `E` follows the input's entity, so a caller gets the status it initialized.
 */
export type InitializedEntity<E extends "epic" | "task" = "epic" | "task"> = E extends unknown
    ? { directory: string; status: Extract<EntityStatus, { entity: E }>; resourceIds: ResourceIds[] }
    : never

function initializedStatus<E extends "epic" | "task">(
    directory: string,
    entity: E,
): Extract<EntityStatus, { entity: E }> {
    const status = readEntityStatus(directory)
    if (status.entity !== entity) throw new Error(`initialization wrote ${status.entity}, not ${entity}: ${directory}`)
    return status as Extract<EntityStatus, { entity: E }>
}

/**
 * A Task's parent, checked: a local parent (`__lib/parent.ts`) with the branch its children start from, or none. An
 * Epic has no parent.
 */
type PreparedParent = { kind: "parent"; parent: Parent; start: string } | { kind: "none" }

interface Prepared {
    root: string
    projectConfig: ProjectConfig
    tracker: TrackerConfig
    slug: string
    start: string
    parent: PreparedParent
}

/** A Task's tracker object and parent, as its issue reads decide them. */
interface ResolvedTaskIssue {
    object: TrackerObject
    parent: TaskTrackerParent
    prepared: PreparedParent
}

/** The local checks every initialization runs before anything is created. */
function prepareRepository(cwd: string) {
    const root = project.resolveRootDir(cwd)
    assertGitRepository(root)
    const projectConfig = assertArtifactPersistencePrepared(root)
    assertWorkerArtifactsLinked(root)
    return { root, projectConfig }
}

function prepare(
    input: PreflightInput | EntityInitialization,
    options: InitializeEntityOptions,
    resolveParent: (root: string, tracker: TrackerConfig) => PreparedParent = () => ({ kind: "none" }),
): Prepared {
    const { root, projectConfig } = prepareRepository(options.cwd)
    const tracker = requireTracker(loadIntegrationRoles(root), `${input.entity} initialization from a tracker item`)
    const slug = slugify(input.slug)
    const parent = resolveParent(root, tracker)
    const start = (() => {
        switch (parent.kind) {
            case "parent":
                return parent.start
            case "none":
                return resolveDefaultBranch(root)
        }
    })()
    assertCloneBranch(root, start)
    return { root, projectConfig, tracker, slug, start, parent }
}

/**
 * A Task issue's tracker object and parent, from its reads. A parent Epic must be local: restore it first
 * when it isn't. The reads must be complete; a missing read refuses with the call to run.
 */
function resolveTaskIssue(
    root: string,
    tracker: TrackerConfig,
    reads: IssueReads,
    tools: McpToolCatalog,
): ResolvedTaskIssue {
    const result = issueParent(tracker, reads, tools, (reference) => localParent(root, reference))
    switch (result.state) {
        case "readRequired":
            throw new Error(
                `Task initialization needs the issue's ${result.as} read first: ${result.read.operation} ${JSON.stringify(result.read.arguments)}`,
            )
        case "unclassified":
            throw new Error(
                `${result.facts.label} is a sub-issue of #${result.parentNumber}, and no Epic Kind label is configured to tell whether #${result.parentNumber} is an Epic`,
            )
        case "tooDeep":
            throw new Error(
                `${result.facts.label} is a sub-issue of the subtask ${result.parentLabel}; subtasks are leaves`,
            )
        case "resolved":
            break
    }
    const epic = epicIssue(root, tracker, result.facts)
    if (epic) throw new Error(`${epic}; it can't start as a Task`)
    const parent = result.parent
    switch (parent.kind) {
        case "none":
            return { object: result.facts.object, parent, prepared: { kind: "none" } }
        case "epic":
        case "task": {
            const local = requireParent(root, parent, result.facts.label)
            const start = parentStart(root, local)
            switch (start.state) {
                case "blocked":
                    throw new Error(start.detail)
                case "syncRequired":
                    throw new Error(
                        `the ${local.plan.noun}'s children start from its umbrella branch ${start.branch}, which this clone doesn't have; call sync_umbrella_branch with ${local.directory} first`,
                    )
                case "ready":
                    return {
                        object: result.facts.object,
                        parent,
                        prepared: { kind: "parent", parent: local, start: start.branch },
                    }
            }
        }
    }
}

// Runs every local check that doesn't need the tracker object, so a failure stops
// before anything is created on the tracker. Changes nothing.
export function preflightEntity(input: PreflightInput, options: InitializeEntityOptions) {
    parse(PreflightValidator, input)
    const prepared = prepare(input, options)
    const { tracker, projectConfig } = prepared
    if (projectConfig.branches.format === "tracker" && tracker.provider !== "linear")
        throw new Error("the tracker branch format requires a Linear tracker")
    const itemType = input.entity === "epic" ? "epic" : "deliverable"
    const kind = input.entity === "epic" ? "epic" : input.kind
    let labels: string[]
    try {
        labels = selectedLabelNames(tracker.labels, itemType, kind, input.labels ?? {})
    } catch (error) {
        if (error instanceof LabelSelectionFailure) throw new Error(`labels: ${error.message}`)
        throw error
    }
    return {
        state: "ready" as const,
        entity: input.entity,
        tracker: tracker.provider,
        resource: tracker.provider === "linear" && input.entity === "epic" ? ("project" as const) : ("issue" as const),
        start: prepared.start,
        labels,
        next: "Create only the tracker object with the approved title and Request and these labels, then call the matching init tool with its evidence.",
    }
}

/** What an Epic records beyond its tracker object: the Linear issue its Project replaced, when it was converted. */
export interface EpicOrigin {
    convertedFrom?: ConvertedFrom
}

/** Initializes an Epic or a Task from its tracker object; the result's status is the entity the input names. */
export function initializeEntity(
    input: Extract<EntityInitialization, { entity: "epic" }>,
    options: InitializeEntityOptions,
    origin?: EpicOrigin,
): Promise<InitializedEntity<"epic">>
export function initializeEntity(
    input: Extract<EntityInitialization, { entity: "task" }>,
    options: InitializeEntityOptions,
): Promise<InitializedEntity<"task">>
export function initializeEntity(
    input: EntityInitialization,
    options: InitializeEntityOptions,
    origin?: EpicOrigin,
): Promise<InitializedEntity>
export async function initializeEntity(
    input: EntityInitialization,
    options: InitializeEntityOptions,
    origin: EpicOrigin = {},
): Promise<InitializedEntity> {
    if (!EntityInitializationValidator.check(input)) {
        const details = describeErrors(EntityInitializationValidator.errors(input)).join("; ")
        throw new Error(`invalid entity initialization: ${details}`)
    }
    switch (input.entity) {
        case "epic":
            return initializeEpic(input, options, origin)
        case "task":
            return initializeTask(input, options)
    }
}

/** An Epic gets no branch: accepting a plan with the umbrella relation creates one from its base. */
function initializeEpic(
    input: Extract<EntityInitialization, { entity: "epic" }>,
    options: InitializeEntityOptions,
    origin: EpicOrigin,
): InitializedEntity<"epic"> {
    const { root, tracker: configured, slug, start } = prepare(input, options)
    const object = epicTrackerObject(input, configured)
    const name = entityName(trackerReference(object), slug)
    const relativeDirectory = path.join(EPIC_ROOT, name)
    const absoluteDirectory = path.join(root, relativeDirectory)
    if (fs.existsSync(absoluteDirectory)) throw new Error(`entity directory already exists: ${relativeDirectory}`)
    const tracker = trackerRecordFromObject(
        object,
        configured.provider === "github" ? configured.repository : undefined,
    )
    try {
        const status = parse(EntityStatusValidator, {
            slug,
            title: input.title.trim(),
            entity: "epic",
            tracker,
            base: start,
            ...origin,
        })
        createEntityArtifacts(absoluteDirectory, input, status)
        return {
            directory: relativeDirectory,
            status: initializedStatus(absoluteDirectory, "epic"),
            resourceIds: resourceIdsFromTrackerObject(object, configured, name),
        }
    } catch (error) {
        fs.rmSync(absoluteDirectory, { recursive: true, force: true })
        throw error
    }
}

async function initializeTask(
    input: Extract<EntityInitialization, { entity: "task" }>,
    options: InitializeEntityOptions,
): Promise<InitializedEntity<"task">> {
    let resolved: ResolvedTaskIssue | undefined
    const prepared = prepare(input, options, (root, tracker) => {
        resolved = resolveTaskIssue(root, tracker, input.reads, options.tools ?? new Map())
        if (input.projectItemId !== undefined) {
            if (resolved.object.provider !== "github")
                throw new Error("projectItemId is a GitHub Project item; a Linear issue has none")
            resolved = { ...resolved, object: { ...resolved.object, projectItemId: input.projectItemId } }
        }
        return resolved.prepared
    })
    const { root, tracker: configured, slug, start, parent } = prepared
    const object = resolved!.object
    const reference = trackerReference(object)
    const name = entityName(reference, slug)
    const relativeDirectory = (() => {
        switch (parent.kind) {
            case "parent": {
                // The marker selects the plan Task. Issue processing verified that the issue is a
                // queued child of this parent before it tagged the plan; adoption re-reads it.
                const marker = trackerReferenceLabel(reference)!
                const child = plannedChild(parent.parent, marker)
                if (child.state === "blocked") throw new Error(`${child.detail}; it can't be started`)
                if (child.task.kind !== input.kind)
                    throw new Error(
                        `the ${parent.parent.plan.noun}'s plan gives ${marker} the Kind ${child.task.kind}, not ${input.kind}; start it with the plan's Kind or change the plan first`,
                    )
                return path.join(parent.parent.directory, "tasks", name)
            }
            case "none":
                return path.join(TASK_ROOT, name)
        }
    })()
    const absoluteDirectory = path.join(root, relativeDirectory)
    if (fs.existsSync(absoluteDirectory)) throw new Error(`entity directory already exists: ${relativeDirectory}`)
    const tracker = trackerRecordFromObject(
        object,
        configured.provider === "github" ? configured.repository : undefined,
    )
    const branch = taskBranchName(prepared.projectConfig, name, object)
    assertBranchAvailable(root, branch, start)
    const contract = readyBranch(
        branch,
        start,
        prepared.projectConfig.branches.format === "tracker" ? "tracker" : "generated",
    )

    let createdBranch: CreatedBranch | undefined
    try {
        createdBranch = createBranch(root, contract)
        const status = parse(EntityStatusValidator, {
            slug,
            title: input.title.trim(),
            branch: contract,
            tracker,
            entity: "task",
            kind: input.kind,
            parent: resolved!.parent,
        })
        createEntityArtifacts(absoluteDirectory, input, status)
        return {
            directory: relativeDirectory,
            status: initializedStatus(absoluteDirectory, "task"),
            resourceIds: resourceIdsFromTrackerObject(object, configured, name),
        }
    } catch (error) {
        fs.rmSync(absoluteDirectory, { recursive: true, force: true })
        if (createdBranch) await deleteCreatedBranch(root, createdBranch, options.runner)
        throw error
    }
}

export const LocalTaskInitializationSchema = Type.Object(
    { ...baseProperties, kind: DeliverableKindSchema },
    { additionalProperties: false },
)
export const LocalTaskInitializationValidator = compile(LocalTaskInitializationSchema)
export type LocalTaskInitialization = Static<typeof LocalTaskInitializationSchema>

/**
 * Initializes a standalone Task with no tracker item, whether or not a tracker is configured. Its creation date
 * names it (`<YYYYMMDD>-<slug>`); it has no Phase and records no Resource IDs. Every tracker step refuses for it.
 */
export async function initializeLocalTask(
    input: LocalTaskInitialization,
    options: InitializeEntityOptions,
): Promise<InitializedEntity<"task">> {
    parse(LocalTaskInitializationValidator, input)
    const { root, projectConfig } = prepareRepository(options.cwd)
    const slug = slugify(input.slug)
    const start = resolveDefaultBranch(root)
    assertCloneBranch(root, start)
    const createdAt = (options.now ?? new Date()).toISOString()
    const tracker = { provider: "local" as const, createdAt }
    const name = entityName(trackerReference(tracker), slug)
    const relativeDirectory = path.join(TASK_ROOT, name)
    const absoluteDirectory = path.join(root, relativeDirectory)
    if (fs.existsSync(absoluteDirectory)) throw new Error(`entity directory already exists: ${relativeDirectory}`)
    // No tracker names its branch, so the `tracker` format falls back to the dated name, as a Linear Project Epic does.
    const format = projectConfig.branches.format
    const branch = format === "tracker" ? name : formatBranchName(name, format, projectConfig.branches.username)
    assertBranchAvailable(root, branch, start)
    const contract = readyBranch(branch, start, "generated")

    let createdBranch: CreatedBranch | undefined
    try {
        createdBranch = createBranch(root, contract)
        const status = parse(EntityStatusValidator, {
            slug,
            title: input.title.trim(),
            branch: contract,
            tracker,
            entity: "task",
            kind: input.kind,
            // No tracker item, so no tracker parent: a local Task is always standalone.
            parent: { kind: "none" },
        })
        createEntityArtifacts(absoluteDirectory, { entity: "task", request: input.request }, status)
        return { directory: relativeDirectory, status: initializedStatus(absoluteDirectory, "task"), resourceIds: [] }
    } catch (error) {
        fs.rmSync(absoluteDirectory, { recursive: true, force: true })
        if (createdBranch) await deleteCreatedBranch(root, createdBranch, options.runner)
        throw error
    }
}

type EpicInitialization = Extract<EntityInitialization, { entity: "epic" }>

/** An Epic's tracker object, as the caller gives it. A Task's comes from its reads (`resolveTaskIssue`). */
function epicTrackerObject(input: EpicInitialization, tracker: TrackerConfig): TrackerObject {
    const provider = tracker.provider
    if (provider === "github") {
        if (!GitHubTrackerObjectValidator.check(input.object))
            throw new Error("initialization requires a GitHub issue for the configured GitHub tracker")
        return { provider, ...input.object }
    }
    if (!LinearProjectObjectValidator.check(input.object))
        throw new Error("initialization requires a Linear Project for the configured Linear tracker")
    return { provider, resource: "project", ...input.object }
}

function taskBranchName(projectConfig: ProjectConfig, name: string, object: TrackerObject): string {
    const format = projectConfig.branches.format
    if (format !== "tracker") return formatBranchName(name, format, projectConfig.branches.username)
    // Linear names issue branches.
    if (object.provider !== "linear" || object.resource !== "issue" || !object.gitBranchName)
        throw new Error("the tracker branch format requires the Linear issue's gitBranchName")
    return object.gitBranchName
}

function createEntityArtifacts(
    absoluteDirectory: string,
    input: Pick<EntityInitialization, "entity" | "request">,
    status: EntityStatus,
): void {
    const directories =
        input.entity === "epic"
            ? [LOCAL_REVIEWS_DIR, LOCAL_SCRATCH_DIR, "tasks"]
            : [LOCAL_REVIEWS_DIR, LOCAL_SCRATCH_DIR, LOCAL_DESIGNS_DIR]
    // An adopted item's description can end with the signature publication added; it stays out of artifacts.
    const request = stripPublicationSignature(input.request).trim()
    if (!request) throw new Error("request is empty without its publication signature")
    fs.mkdirSync(path.dirname(absoluteDirectory), { recursive: true })
    fs.mkdirSync(absoluteDirectory, { recursive: false })
    for (const directory of directories) fs.mkdirSync(path.join(absoluteDirectory, directory))
    fs.writeFileSync(path.join(absoluteDirectory, "brief.md"), `# Brief\n\n${request}\n`)
    fs.writeFileSync(path.join(absoluteDirectory, LOCAL_NOTES_FILE), "# Notes\n")
    if (input.entity !== "epic") fs.writeFileSync(path.join(absoluteDirectory, LOCAL_PENDING_FILE), "# Pending\n")
    writeEntityStatus(absoluteDirectory, status)
}

export function resolveDefaultBranch(root: string): string {
    const remoteHead = Git.tryRun(root, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"])
    if (remoteHead) {
        const branch = remoteHead.replace(/^origin\//, "")
        assertCloneBranch(root, branch)
        return branch
    }

    const recorded = recordedDefaultBranches(root)
    if (recorded.length === 1) {
        assertCloneBranch(root, recorded[0])
        return recorded[0]
    }
    if (recorded.length > 1) {
        throw new Error(`initialized work records conflicting repository default branches: ${recorded.join(", ")}`)
    }

    const currentBranch = Git.tryRun(root, ["symbolic-ref", "--quiet", "--short", "HEAD"])
    if (currentBranch && cloneBranchExists(root, currentBranch)) return currentBranch

    const branches = Git.run(root, ["for-each-ref", "--format=%(refname:short)", "refs/heads"])
        .split(/\r?\n/)
        .filter(Boolean)
    if (branches.length === 1) return branches[0]
    if (branches.length === 0) {
        throw new Error("repository has no commits; create the initial commit before initializing workflow work")
    }
    throw new Error(
        "repository default branch is ambiguous; check out the intended local branch before initializing work",
    )
}

// Reads only the default branch an Epic or standalone Task records, without strict validation;
// readEntityStatus owns that for the entity being operated on.
function readRecordedDefaultBranch(entityDirectory: string): string | null {
    const metadataPath = path.join(entityDirectory, ENTITY_METADATA_FILE)
    if (!fs.existsSync(metadataPath)) return null
    let metadata: unknown
    try {
        metadata = JSON.parse(fs.readFileSync(metadataPath, "utf-8"))
    } catch (cause) {
        throw new Error(`cannot parse ${metadataPath}: ${String(cause)}`)
    }
    if (typeof metadata !== "object" || metadata === null) {
        throw new Error(`invalid entity metadata in ${metadataPath}`)
    }
    const record = metadata as Record<string, unknown>
    // Only top-level entities are read here, and each starts from the default: an Epic and a standalone parent Task
    // record it as their base, a standalone Task as its branch's start and target.
    switch (record.entity) {
        case "epic":
        case "parentTask":
            if (typeof record.base !== "string") throw new Error(`cannot read the recorded base in ${metadataPath}`)
            return record.base
        case "task": {
            const branch = (record.branch ?? {}) as Record<string, unknown>
            if (typeof branch.start !== "string" || typeof branch.target !== "string")
                throw new Error(`cannot read recorded branch in ${metadataPath}`)
            if (branch.start !== branch.target)
                throw new Error(`${path.basename(entityDirectory)} has inconsistent default-branch start and target`)
            return branch.start
        }
        default:
            // Unvalidated JSON: anything else is left to readEntityStatus.
            return null
    }
}

function recordedDefaultBranches(root: string): string[] {
    const branches = new Set<string>()
    for (const relativeRoot of [EPIC_ROOT, TASK_ROOT]) {
        const entityRoot = path.join(root, relativeRoot)
        if (!fs.existsSync(entityRoot)) continue
        for (const entry of fs.readdirSync(entityRoot, { withFileTypes: true })) {
            if (!entry.isDirectory()) continue
            const recorded = readRecordedDefaultBranch(path.join(entityRoot, entry.name))
            if (recorded) branches.add(recorded)
        }
    }
    return [...branches]
}

function assertGitRepository(root: string): void {
    Git.run(root, ["rev-parse", "--show-toplevel"])
}

function assertCloneBranch(root: string, branch: string): void {
    Git.run(root, ["show-ref", "--verify", `refs/heads/${branch}`])
}

function cloneBranchExists(root: string, branch: string): boolean {
    return Git.succeeds(root, ["show-ref", "--verify", `refs/heads/${branch}`])
}

export function assertBranchAvailable(root: string, branch: string, start: string): void {
    assertCloneBranch(root, start)
    if (cloneBranchExists(root, branch)) throw new Error(`workflow branch already exists: ${branch}`)
    Git.run(root, ["check-ref-format", "--branch", branch])
}

/** A branch this initialization created, and the commit it created it at. */
export interface CreatedBranch {
    name: string
    commit: string
}

export function createBranch(root: string, contract: ReadyBranchContract): CreatedBranch {
    Git.run(root, ["branch", contract.name, contract.start])
    return { name: contract.name, commit: Git.run(root, ["rev-parse", "--verify", `refs/heads/${contract.name}`]) }
}

/** Best effort: removes the branch a failed initialization created. The initialization's own error is what's reported. */
export async function deleteCreatedBranch(
    root: string,
    branch: CreatedBranch,
    runner?: Branch.ProgramRunner,
): Promise<void> {
    try {
        await Branch.deleteBranch(
            root,
            branch.name,
            branch.commit,
            `remove the settings of the branch ${branch.name} a failed initialization created from .git/config`,
            runner,
        )
    } catch {
        // Left in place (it moved, or is checked out); the next initialization reports it as an existing branch.
    }
}
