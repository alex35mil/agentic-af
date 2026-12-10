import * as fs from "node:fs"
import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import type { McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import { EPIC_ROOT, entityName, type LifecycleState, slugify } from "../__lib/domain.js"
import {
    type ConvertedFrom,
    type Entity,
    type EntityStatus,
    LOCAL_DESIGNS_DIR,
    LOCAL_NOTES_FILE,
    LOCAL_PENDING_FILE,
    LOCAL_REVIEWS_DIR,
    LOCAL_SCRATCH_DIR,
    localParent,
    moveEntity,
    readEntity,
    readEntityStatus,
    resolveEntityDirectory,
} from "../__lib/entity.js"
import * as Git from "../../../extensions/__lib/git.js"
import * as Branch from "../__lib/branch.js"
import { assertArtifactPersistencePrepared, assertWorkerArtifactsLinked } from "../__lib/project-config.js"
import {
    lifecycleFromStatus,
    loadIntegrationRoles,
    requireTracker,
    type TrackerConfig,
} from "../integrations/config.js"
import { issueParent, IssueReadsSchema, type ReadRequest } from "../integrations/issue-parent.js"
import {
    LinearProjectObjectSchema,
    LinearProjectObjectValidator,
    trackerPlanPublication,
    trackerRecordFromObject,
    type TrackerRecord,
} from "../integrations/records.js"
import type { ResourceIds } from "../integrations/resource-ids/resource-ids.js"
import { initializeEntity, type InitializedEntity } from "./entity.js"
import { resourceIdsFromTrackerObject } from "./resource-ids.js"
import { epicIssue, startedTask } from "./route.js"

// Turns a standalone Task that hasn't been implemented into an Epic. A started Task converts from its local
// directory; a queued issue has none, so it converts through Epic initialization after `preflightIssueConversion`.
// The Task directory holds the only copy of its artifacts, so a conversion builds the Epic from copies first and
// removes the Task only once the Epic is complete.

const OneLineSchema = Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" })
const TaskDirSchema = Type.Union([OneLineSchema], { description: "The standalone Task's directory" })

/** Where each Task artifact goes. An Epic has no plan, pending list, or designs, so those become planning context. */
const INTO_SCRATCH: Readonly<Record<string, string>> = {
    "plan.md": "task-plan.md",
    [LOCAL_PENDING_FILE]: "task-pending.md",
    [LOCAL_DESIGNS_DIR]: "task-designs",
}
const CARRIED = new Set(["brief.md", LOCAL_NOTES_FILE, LOCAL_SCRATCH_DIR])
// The Task's review rounds reviewed a Task plan the Epic doesn't have.
const REMOVED = new Set([LOCAL_REVIEWS_DIR])

export const TaskConversionPreflightSchema = Type.Object({ entityDir: TaskDirSchema }, { additionalProperties: false })
export const TaskConversionPreflightValidator = compile(TaskConversionPreflightSchema)

export const GitHubTaskConversionSchema = Type.Object({ entityDir: TaskDirSchema }, { additionalProperties: false })
export const GitHubTaskConversionValidator = compile(GitHubTaskConversionSchema)

export const LinearTaskConversionSchema = Type.Object(
    {
        entityDir: TaskDirSchema,
        object: Type.Union([LinearProjectObjectSchema], {
            description: "The Linear Project created from the Task's issue",
        }),
    },
    { additionalProperties: false },
)
export const LinearTaskConversionValidator = compile(LinearTaskConversionSchema)

const StatusSchema = Type.Union([OneLineSchema], {
    description:
        "The issue's native Status name: the configured Project's Status field on GitHub, the issue's status on Linear",
})

export const IssueConversionPreflightSchema = Type.Object(
    { ...IssueReadsSchema.properties, status: StatusSchema },
    { additionalProperties: false },
)
export const IssueConversionPreflightValidator = compile(IssueConversionPreflightSchema)
export type IssueConversionPreflightInput = Static<typeof IssueConversionPreflightSchema>

export const LinearIssueConversionSchema = Type.Object(
    {
        title: OneLineSchema,
        slug: OneLineSchema,
        request: Type.String({
            minLength: 1,
            description: "The issue's title and description, as Epic adoption takes them",
        }),
        object: Type.Union([LinearProjectObjectSchema], {
            description: "The Linear Project created from the issue",
        }),
        reads: IssueReadsSchema,
        status: StatusSchema,
    },
    { additionalProperties: false },
)
export const LinearIssueConversionValidator = compile(LinearIssueConversionSchema)
export type LinearIssueConversionInput = Static<typeof LinearIssueConversionSchema>

export interface ConversionOptions {
    cwd: string
    tools?: McpToolCatalog
    /** Runs branch deletion (tests); piton's daemon in a sandboxed session. */
    runner?: Branch.ProgramRunner
}

/** What a conversion does to the Task's artifacts, by path relative to the Task and Epic directories. */
export interface ConversionPlan {
    carried: string[]
    movedToScratch: { from: string; to: string }[]
    removed: string[]
}

type TaskStatus = Extract<EntityStatus, { entity: "task" }>

interface Convertible {
    root: string
    directory: string
    entity: Entity
    status: TaskStatus
    tracker: TrackerRecord
    /** The Task branch's commit, for deleting it only if it hasn't moved. */
    branchCommit: string
    artifacts: ConversionPlan
}

/** Every check a started Task must pass to become an Epic. Changes nothing. */
async function convertible(cwd: string, entityDir: string): Promise<Convertible> {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    assertWorkerArtifactsLinked(root)
    const directory = resolveEntityDirectory(root, cwd, entityDir)
    const entity = await readEntity(directory)
    const read = entity.status
    const status = (() => {
        switch (read.entity) {
            case "epic":
                throw new Error(`${entityDir} is an Epic already`)
            case "parentTask":
                throw new Error(`${entityDir} is a parent Task: its subtasks already split the work`)
            case "task":
                return read
        }
    })()
    switch (status.parent.kind) {
        case "epic":
            throw new Error("an Epic's Task can't become an Epic: an Epic can't sit inside an Epic")
        case "task":
            throw new Error("a subtask can't become an Epic: an Epic can't sit inside a Task")
        case "none":
            break
    }
    const tracker = (() => {
        switch (status.tracker.provider) {
            case "local":
                throw new Error("a local Task can't become an Epic: an Epic needs a tracker item")
            case "github":
            case "linear":
                return status.tracker
        }
    })()
    if (status.forge) throw new Error("the Task has a PR intent: it's submitted, so it can't become an Epic")
    if (status.parts) throw new Error("the Task ships in parts: it delivers its own PRs, so it can't become an Epic")
    const publication = trackerPlanPublication(tracker)
    if (publication.state === "pending" || tracker.planAnnouncement)
        throw new Error("the Task's plan publication is in flight; recover it before converting")

    const branch = status.branch
    const branchRef = `refs/heads/${branch.name}`
    if (!Git.succeeds(root, ["show-ref", "--verify", branchRef]))
        throw new Error(`the Task's branch ${branch.name} doesn't exist in this clone`)
    const commits = Git.run(root, ["rev-list", "--count", `${branch.start}..${branchRef}`])
    if (commits !== "0")
        throw new Error(
            `the Task's branch ${branch.name} has ${commits} commit(s): it's implemented, so it stays a Task`,
        )
    // Changes to tracked files are implementation; untracked files (local tooling, notes) aren't.
    if (
        Git.tryRun(root, ["symbolic-ref", "--quiet", "HEAD"]) === branchRef &&
        Git.run(root, ["status", "--porcelain", "--untracked-files=no"])
    )
        throw new Error(`the Task's branch ${branch.name} has uncommitted changes: implementation is in progress`)
    return {
        root,
        directory,
        entity,
        status,
        tracker,
        branchCommit: Git.run(root, ["rev-parse", "--verify", branchRef]),
        artifacts: conversionPlan(directory),
    }
}

function conversionPlan(directory: string): ConversionPlan {
    const plan: ConversionPlan = { carried: [], movedToScratch: [], removed: [] }
    const scratch = path.join(directory, LOCAL_SCRATCH_DIR)
    for (const entry of fs.readdirSync(directory).sort()) {
        if (CARRIED.has(entry)) plan.carried.push(entry)
        else if (REMOVED.has(entry)) plan.removed.push(...listed(directory, entry))
        else {
            // Anything else the Task holds is context too; nothing is dropped without a name.
            if (entry === LOCAL_DESIGNS_DIR && fs.readdirSync(path.join(directory, entry)).length === 0) {
                plan.removed.push(entry)
                continue
            }
            const to = path.join(LOCAL_SCRATCH_DIR, INTO_SCRATCH[entry] ?? `task-${entry}`)
            if (fs.existsSync(path.join(scratch, path.basename(to))))
                throw new Error(`the Task's scratch already has ${path.basename(to)}; rename it before converting`)
            plan.movedToScratch.push({ from: entry, to })
        }
    }
    return plan
}

function listed(directory: string, entry: string): string[] {
    const children = fs.readdirSync(path.join(directory, entry)).sort()
    return children.length ? children.map((child) => path.join(entry, child)) : []
}

/** The conversion a started Task would get, for the user's confirmation. Changes nothing. */
export async function preflightTaskConversion(cwd: string, entityDir: string) {
    const task = await convertible(cwd, entityDir)
    const { status, tracker } = task
    const epicDirectory = (() => {
        switch (tracker.provider) {
            case "github":
                return path.join(EPIC_ROOT, path.basename(task.directory))
            case "linear":
                return undefined
        }
    })()
    if (epicDirectory && fs.existsSync(path.join(task.root, epicDirectory)))
        throw new Error(`entity directory already exists: ${epicDirectory}`)
    return {
        state: "ready" as const,
        provider: tracker.provider,
        task: path.relative(task.root, task.directory),
        ...task.artifacts,
        ...(() => {
            switch (tracker.provider) {
                case "github":
                    return {
                        epic: epicDirectory!,
                        branch: { deleted: status.branch.name },
                        next: "Name these moves and removals and the deleted branch, and ask once to convert. On yes, call convert_github_task_to_epic, then prepare_label_mutation on the Epic without a selection.",
                    }
                case "linear":
                    return {
                        branch: { deleted: status.branch.name },
                        next: "Name these moves and removals, the deleted branch, and that the issue will be canceled, and ask once to convert. On yes, create the Project from the issue, then call convert_linear_task_to_epic with it.",
                    }
            }
        })(),
    }
}

export interface ConvertedTask {
    directory: string
    status: EntityStatus
    artifacts: ConversionPlan
    /** What step 2 couldn't remove; the Epic is complete either way. */
    leftOver: string[]
    resourceIds: ResourceIds[]
}

/**
 * A GitHub Task becomes the Epic on the same issue: same name and plan comment. An Epic has no branch until a plan
 * with the umbrella relation is accepted, so the Task's branch, empty by the checks, is deleted.
 */
export async function convertGitHubTask(entityDir: string, options: ConversionOptions): Promise<ConvertedTask> {
    const task = await convertible(options.cwd, entityDir)
    if (task.tracker.provider !== "github") throw new Error("convert_github_task_to_epic needs a GitHub Task")
    assertBranchNotCheckedOut(task)
    const name = path.basename(task.directory)
    const epic = epicStatus(task.status, task.tracker, {})
    const relative = path.join(EPIC_ROOT, name)
    await buildEpic(task, relative, epic)
    const leftOver = await removeTask(task, options.runner)
    return { directory: relative, status: epic, artifacts: task.artifacts, leftOver, resourceIds: [] }
}

/** The Task's branch is deleted by conversion, so it can't be checked out anywhere. */
function assertBranchNotCheckedOut(task: Convertible): void {
    const checkedOut = Git.run(task.root, ["worktree", "list", "--porcelain"])
        .split(/\r?\n/)
        .includes(`branch refs/heads/${task.status.branch.name}`)
    if (checkedOut)
        throw new Error(
            `the Task's branch ${task.status.branch.name} is checked out; switch to ${task.status.branch.start} first`,
        )
}

/**
 * A Linear Task becomes an Epic on the Project created from its issue: a dated directory and no branch. The
 * Task's branch, empty by the checks, is deleted; the issue is retired separately.
 */
export async function convertLinearTask(
    input: Static<typeof LinearTaskConversionSchema>,
    options: ConversionOptions,
): Promise<ConvertedTask> {
    parse(LinearTaskConversionValidator, input)
    const task = await convertible(options.cwd, input.entityDir)
    const record = task.tracker
    if (record.provider !== "linear" || record.resource !== "issue")
        throw new Error("convert_linear_task_to_epic needs a Linear Task")
    if (!LinearProjectObjectValidator.check(input.object)) throw new Error("object must be a Linear Project")
    const configured = requireTracker(loadIntegrationRoles(task.root), "Task conversion")
    if (configured.provider !== "linear") throw new Error("the configured tracker isn't Linear")
    assertBranchNotCheckedOut(task)

    const object = { provider: "linear" as const, resource: "project" as const, ...input.object }
    const name = entityName({ provider: "linear", projectCreatedAt: object.createdAt }, task.status.slug)
    const relative = path.join(EPIC_ROOT, name)
    const convertedFrom: ConvertedFrom = { issueId: record.external.issueId, identifier: record.external.identifier }
    const epic = epicStatus(task.status, trackerRecordFromObject(object, undefined), { convertedFrom })
    await buildEpic(task, relative, epic)
    const leftOver = await removeTask(task, options.runner)
    return {
        directory: relative,
        status: epic,
        artifacts: task.artifacts,
        leftOver,
        resourceIds: resourceIdsFromTrackerObject(object, configured, name),
    }
}

/** The Epic a Task becomes: its base is the branch the Task started from, the default for a standalone Task. */
function epicStatus(task: TaskStatus, tracker: TrackerRecord, origin: { convertedFrom?: ConvertedFrom }): EntityStatus {
    return { slug: task.slug, title: task.title, tracker, entity: "epic", base: task.branch.start, ...origin }
}

/**
 * Step 1: the complete Epic from copies, then the entity's record moved to it in piton's daemon (one record, its
 * sessions and relations kept), or nothing. The Task's files stay untouched either way.
 */
async function buildEpic(task: Convertible, relative: string, status: EntityStatus): Promise<void> {
    const target = path.join(task.root, relative)
    if (fs.existsSync(target)) throw new Error(`entity directory already exists: ${relative}`)
    try {
        fs.mkdirSync(path.dirname(target), { recursive: true })
        fs.mkdirSync(target, { recursive: false })
        for (const entry of task.artifacts.carried)
            fs.cpSync(path.join(task.directory, entry), path.join(target, entry), { recursive: true })
        for (const directory of [LOCAL_SCRATCH_DIR, LOCAL_REVIEWS_DIR, "tasks"])
            fs.mkdirSync(path.join(target, directory), { recursive: true })
        if (!fs.existsSync(path.join(target, LOCAL_NOTES_FILE)))
            fs.writeFileSync(path.join(target, LOCAL_NOTES_FILE), "# Notes\n")
        for (const { from, to } of task.artifacts.movedToScratch)
            fs.cpSync(path.join(task.directory, from), path.join(target, to), { recursive: true })
        await moveEntity(task.entity, target, status)
        await readEntityStatus(target)
    } catch (error) {
        fs.rmSync(target, { recursive: true, force: true })
        throw error
    }
}

/** Step 2: the Task goes. A failure here leaves a complete Epic, so it's reported, never rolled back. */
async function removeTask(task: Convertible, runner?: Branch.ProgramRunner): Promise<string[]> {
    const leftOver: string[] = []
    try {
        fs.rmSync(task.directory, { recursive: true })
    } catch (error) {
        leftOver.push(`${path.relative(task.root, task.directory)}: ${message(error)}`)
    }
    const branch = task.status.branch.name
    try {
        const settings = await Branch.deleteBranch(
            task.root,
            branch,
            task.branchCommit,
            `remove the settings of the branch ${branch}, whose Task became an Epic, from .git/config`,
            runner,
        )
        if (settings.kind === "kept") leftOver.push(`settings of the branch ${branch}: ${settings.reason}`)
    } catch (error) {
        leftOver.push(`branch ${branch}: ${message(error)}`)
    }
    return leftOver
}

const message = (error: unknown) => (error instanceof Error ? error.message : String(error))

/** What the conversion checks say about a queued issue; a refusal is an expected outcome, never an error. */
export type IssueConversionPreflight =
    | { state: "ready"; provider: TrackerConfig["provider"]; next: string }
    | { state: "readRequired"; as: "hierarchy" | "parent" | "parentPlan"; call: ReadRequest }
    | { state: "refused"; reason: string }

const ISSUE_NEXT: Record<TrackerConfig["provider"], string> = {
    github: "Confirm once, then call start_epic again with convert: true; it replaces the Kind label with the Epic's.",
    linear: "Confirm once (the issue will be canceled), create the Project from the issue, then call convert_linear_issue_to_epic with it and the same reads.",
}

/**
 * The checks a queued issue must pass to become an Epic, before anything is created on the tracker: no Epic parent,
 * a queue Status, and not already an Epic or a started Task. A failed check is `refused` with the reason; only invalid
 * evidence throws. Changes nothing.
 */
export async function preflightIssueConversion(
    cwd: string,
    input: IssueConversionPreflightInput,
    tools: McpToolCatalog,
): Promise<IssueConversionPreflight> {
    parse(IssueConversionPreflightValidator, input)
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const tracker = requireTracker(loadIntegrationRoles(root), "issue conversion")
    const { status, ...reads } = input
    const result = await issueParent(tracker, reads, tools, (reference) => localParent(root, reference))
    switch (result.state) {
        case "readRequired":
            return { state: "readRequired", as: result.as, call: result.read }
        case "unclassified":
            return {
                state: "refused",
                reason: `${result.facts.label} is a sub-issue of #${result.parentNumber}, and no Epic Kind label is configured to tell whether #${result.parentNumber} is an Epic`,
            }
        case "tooDeep":
            return {
                state: "refused",
                reason: `${result.facts.label} is a sub-issue of the subtask ${result.parentLabel}`,
            }
        case "resolved":
            break
    }
    const label = result.facts.label
    switch (result.parent.kind) {
        case "epic":
            return { state: "refused", reason: `${label} is an Epic's Task: an Epic can't sit inside an Epic` }
        case "task":
            return { state: "refused", reason: `${label} is a subtask: an Epic can't sit inside a Task` }
        case "none":
            break
    }
    const epic = await epicIssue(root, tracker, result.facts)
    if (epic) return { state: "refused", reason: epic }
    const started = await startedTask(root, label)
    if (started)
        return {
            state: "refused",
            reason: `${label} has started as ${started}: convert it with preflight_task_conversion`,
        }
    const lifecycle: LifecycleState = lifecycleFromStatus(
        tracker.provider === "github" ? tracker.fields.status.values : tracker.statuses.issues,
        status,
    )
    switch (lifecycle) {
        case "backlog":
        case "todo":
            return { state: "ready", provider: tracker.provider, next: ISSUE_NEXT[tracker.provider] }
        case "inProgress":
        case "inReview":
            return {
                state: "refused",
                reason: `${label} is ${status}: started work converts from its Task directory, in its clone`,
            }
        case "done":
        case "canceled":
            return { state: "refused", reason: `${label} is ${status}; finished work can't become an Epic` }
    }
}

/** A queued Linear issue becomes an Epic on the Project created from it; the issue is retired separately. */
export async function convertLinearIssue(
    input: LinearIssueConversionInput,
    options: ConversionOptions,
): Promise<InitializedEntity> {
    parse(LinearIssueConversionValidator, input)
    const tools = options.tools ?? new Map()
    const checked = await preflightIssueConversion(options.cwd, { ...input.reads, status: input.status }, tools)
    switch (checked.state) {
        case "readRequired":
            throw new Error(`issue conversion needs the ${checked.as} read first`)
        case "refused":
            throw new Error(checked.reason)
        case "ready":
            if (checked.provider !== "linear") throw new Error("convert_linear_issue_to_epic needs a Linear tracker")
    }
    const root = project.resolveRootDir(options.cwd)
    const tracker = requireTracker(loadIntegrationRoles(root), "issue conversion")
    const facts = (await issueParent(tracker, input.reads, tools, () => ({ kind: "none" }))).facts
    if (facts.object.provider !== "linear") throw new Error("convert_linear_issue_to_epic needs a Linear issue")
    return initializeEntity(
        { entity: "epic", title: input.title, slug: slugify(input.slug), request: input.request, object: input.object },
        { cwd: options.cwd, tools, runner: options.runner },
        { convertedFrom: { issueId: facts.object.issueId, identifier: facts.object.identifier } },
    )
}
