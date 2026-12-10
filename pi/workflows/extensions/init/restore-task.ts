import * as fs from "node:fs"
import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import type { McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import {
    type DeliverableKind,
    DeliverableKindValidator,
    formatBranchName,
    readyBranch,
    slugify,
    TASK_ROOT,
} from "../__lib/domain.js"
import {
    EntityStatusValidator,
    localParent,
    LOCAL_DESIGNS_DIR,
    LOCAL_NOTES_FILE,
    LOCAL_PENDING_FILE,
    LOCAL_REVIEWS_DIR,
    LOCAL_SCRATCH_DIR,
    readEntityStatus,
    startEntity,
} from "../__lib/entity.js"
import { entityRelations } from "../__lib/entity-record.js"
import { parsePlanBranching, planAcceptance } from "../__lib/plan-tasks.js"
import { writeTextAtomically } from "../__lib/files.js"
import * as Git from "../../../extensions/__lib/git.js"
import { assertArtifactPersistencePrepared, assertWorkerArtifactsLinked } from "../__lib/project-config.js"
import { loadIntegrationRoles, requireTracker, type TrackerConfig } from "../integrations/config.js"
import { type IssueFacts, issueParent, IssueReadsSchema } from "../integrations/issue-parent.js"
import { stripPublicationSignature } from "../integrations/publication/signature.js"
import {
    type ParentTaskParent,
    type TaskTrackerParent,
    trackerRecordFromObject,
    type TrackerRecord,
} from "../integrations/records.js"
import { EvidenceSchema } from "../integrations/resource-ids/tool.js"
import { resolveDefaultBranch } from "./entity.js"
import { restorePublishedPlan } from "../integrations/publication/published-plan.js"
import { resourceIdsFromTrackerObject } from "./resource-ids.js"
import { epicIssue, startedTask } from "./route.js"
import { partBranchPrefix } from "../__lib/parts.js"
import type { PartPullRequest } from "../integrations/forge/github/task-parts.js"
import { type EntityTracker, publishedPlanUrl, trackerReference } from "../integrations/records.js"
import { parseResourceIds, type ResourceIds } from "../integrations/resource-ids/resource-ids.js"
import { listsParentTasks, parentPlan, plannedTask, requireParent, restoredChildStart } from "../__lib/parent.js"

// Rebuilds a Task started in another clone from what's shared: the tracker issue decides identity, parent,
// and Kind; the published plan becomes plan.md; the pushed branch is the work. Review rounds and notes stay
// in the clone that wrote them.

export const RestoreTaskSchema = Type.Object(
    {
        reads: IssueReadsSchema,
        fetched: Type.Boolean({
            description:
                "True once you ran the `git fetch origin` restore asked for: a branch still missing then means the other clone never pushed it",
        }),
        pages: Type.Array(EvidenceSchema, {
            description:
                "The plan reads publication recovery uses: every GitHub get_comments page of the issue; or the Linear issue read, every list_documents page, and full get_document reads of matching candidates. A Task with no published plan passes the complete reads that show none.",
        }),
    },
    { additionalProperties: false },
)
export const RestoreTaskValidator = compile(RestoreTaskSchema)
export type RestoreTaskInput = Static<typeof RestoreTaskSchema>

export type RestoreTaskResult =
    | { state: "restored"; directory: string; branch: string; plan: "restored" | "none" }
    /** A Task that ships in parts: its shipped parts, and its open part's branch, or between parts with none. */
    | {
          state: "restoredParts"
          directory: string
          shipped: number
          current: { state: "working"; branch: string; pullRequest: number } | { state: "between" }
          plan: "restored" | "none"
      }
    /** A parent Task: rebuilt from its published plan alone, with its accepted subtasks and no branch. */
    | { state: "restoredParent"; directory: string; base: string; subtasks: number }
    /** The remote branch isn't known locally yet: run the fetch, then restore again. */
    | { state: "fetchRequired"; command: string[] }

/** Reads a Task's part PRs from the forge, by the tracker's native link; absent when the forge is off. */
export type PartsReader = (record: TrackerRecord) => Promise<PartPullRequest[]>

export async function restoreTask(
    cwd: string,
    input: RestoreTaskInput,
    tools: McpToolCatalog,
    readParts?: PartsReader,
): Promise<RestoreTaskResult & { resourceIds?: ResourceIds[] }> {
    parse(RestoreTaskValidator, input)
    const root = project.resolveRootDir(cwd)
    const projectConfig = assertArtifactPersistencePrepared(root)
    assertWorkerArtifactsLinked(root)
    const tracker = requireTracker(loadIntegrationRoles(root), "Task restore")

    const resolved = await issueParent(tracker, input.reads, tools, (reference) => localParent(root, reference))
    switch (resolved.state) {
        case "readRequired":
            throw new Error(
                `Task restore needs the issue's ${resolved.as} read first: ${resolved.read.operation} ${JSON.stringify(resolved.read.arguments)}`,
            )
        case "unclassified":
            throw new Error(
                `${resolved.facts.label} is a sub-issue of #${resolved.parentNumber}, and no Epic Kind label is configured to tell whether #${resolved.parentNumber} is an Epic`,
            )
        case "tooDeep":
            throw new Error(
                `${resolved.facts.label} is a sub-issue of the subtask ${resolved.parentLabel}; subtasks are leaves`,
            )
        case "resolved":
            break
    }
    const { facts, parent } = resolved
    const existing = await startedTask(root, facts.label)
    if (existing) throw new Error(`${facts.label} already has a local Task: ${existing}`)
    const epic = await epicIssue(root, tracker, facts)
    if (epic) throw new Error(`${epic}; it can't be restored as a Task`)

    // The parent decides where the Task lives, its Kind's source, and where its branch starts.
    const owner = await ownerFor(root, parent, facts.label)
    const kind = owner.kind ?? kindFromLabels(tracker.labels?.groups?.kind?.values, facts.labels, facts.label)

    // A published plan that lists subtasks is a parent Task: it has no branch to find, so it restores from the tracker.
    const record = trackerRecordFromObject(facts.object, tracker.provider === "github" ? tracker.repository : undefined)
    const plan = restorePublishedPlan(tracker, record, facts.title, input.pages, tools)
    if (plan.state === "found" && listsParentTasks(plan.source, "parentTask")) {
        const ownParent = (() => {
            switch (parent.kind) {
                case "task":
                    throw new Error(`${facts.label} is a subtask whose plan lists subtasks; subtasks are leaves`)
                case "epic":
                case "none":
                    return parent
            }
        })()
        return restoreParentTask(root, { facts, kind, owner, parent: ownParent, plan, tracker, tools })
    }

    // The branch is a shared fact: find it on the remote, never by a guessed slug.
    if (!Git.succeeds(root, ["remote", "get-url", "origin"]))
        throw new Error("Task restore needs the `origin` remote, where the other clone pushed the branch")
    // A Task that ships in parts is known by its part PRs, not by one remote branch: merged parts' branches may be gone.
    const partPullRequests = readParts ? await readParts(record) : []
    if (partPullRequests.length)
        return restoreTaskInParts(root, {
            facts,
            kind,
            owner,
            parent,
            tracker,
            record: plan.state === "found" ? plan.tracker : record,
            plan: plan.state === "found" ? plan.source : undefined,
            source: projectConfig.branches.format === "tracker" ? "tracker" : "generated",
            branches: projectConfig.branches,
            fetched: input.fetched,
            pullRequests: partPullRequests,
            forge: loadIntegrationRoles(root).forge,
        })
    const branch = remoteBranch(root, projectConfig.branches, facts)
    if (branch.state === "fetchRequired") {
        if (input.fetched)
            throw new Error(
                `origin has no branch for ${facts.label}: the clone that started it never pushed its work, so there's nothing to restore`,
            )
        return { state: "fetchRequired", command: ["git", "fetch", "origin"] }
    }
    const name = branch.name
    const slug = slugFromBranch(name, projectConfig.branches, facts.label)

    const directoryName = `${facts.label.replace(/^#/, "")}-${slug}`
    const relativeDirectory = path.join(owner.directory, directoryName)
    const directory = path.join(root, relativeDirectory)
    if (fs.existsSync(directory)) throw new Error(`target directory already exists: ${relativeDirectory}`)
    if (Git.succeeds(root, ["show-ref", "--verify", `refs/heads/${name}`]))
        throw new Error(`a local branch ${name} already exists; restore never reuses or overwrites one`)

    const status = parse(EntityStatusValidator, {
        entity: "task",
        slug,
        title: facts.title.trim(),
        kind,
        parent,
        branch: readyBranch(name, owner.start, projectConfig.branches.format === "tracker" ? "tracker" : "generated"),
        tracker: plan.state === "found" ? plan.tracker : record,
    })
    fs.mkdirSync(path.dirname(directory), { recursive: true })
    fs.mkdirSync(directory)
    let createdBranch = false
    try {
        for (const entry of [LOCAL_REVIEWS_DIR, LOCAL_SCRATCH_DIR, LOCAL_DESIGNS_DIR])
            fs.mkdirSync(path.join(directory, entry))
        // An Epic Task's issue body is its design; the request lived in the Epic. A standalone Task's is its Request.
        const request = stripPublicationSignature(facts.body).trim() || facts.title
        fs.writeFileSync(path.join(directory, "brief.md"), `# Brief\n\n${request}\n`)
        fs.writeFileSync(
            path.join(directory, LOCAL_NOTES_FILE),
            "# Notes\n\nRestored from the tracker and the remote branch. Review rounds and earlier notes stay in the clone that wrote them.\n",
        )
        fs.writeFileSync(path.join(directory, LOCAL_PENDING_FILE), "# Pending\n")
        if (plan.state === "found") writeTextAtomically(path.join(directory, "plan.md"), plan.source)
        await startEntity(directory, status)
        await recordPublishedPlan(directory, status.tracker)
        // The local branch tracks the pushed one; nothing is checked out or changed in the working tree.
        Git.run(root, ["branch", "--track", name, `origin/${name}`])
        createdBranch = true
        await readEntityStatus(directory)
    } catch (error) {
        fs.rmSync(directory, { recursive: true, force: true })
        if (createdBranch) Git.tryRun(root, ["branch", "-D", name])
        throw error
    }
    return {
        state: "restored",
        directory: relativeDirectory,
        branch: name,
        plan: plan.state === "found" ? "restored" : "none",
        resourceIds: resourceIdsFromTrackerObject(facts.object, tracker, directoryName),
    }
}

interface Owner {
    directory: string
    start: string
    /** A planned Task's Kind comes from its plan section. */
    kind?: DeliverableKind
}

interface ParentTaskRestore {
    facts: IssueFacts
    kind: DeliverableKind
    owner: Owner
    parent: ParentTaskParent
    plan: { source: string; tracker: TrackerRecord }
    tracker: TrackerConfig
    tools: McpToolCatalog
}

/**
 * Rebuilds a parent Task started in another clone from its issue and published plan alone: the plan's relation and
 * subtask list are the accepted ones, its base is where it would have started, and its umbrella branch, when the
 * plan names one, is recorded but not fetched (sync_umbrella_branch does that). Its slug comes from its title, as the
 * clone that started it had no branch name to keep.
 */
async function restoreParentTask(
    root: string,
    input: ParentTaskRestore,
): Promise<RestoreTaskResult & { resourceIds: ReturnType<typeof resourceIdsFromTrackerObject> }> {
    const { facts, kind, owner, parent, plan, tracker } = input
    const document = parentPlan("parentTask").document
    const accepted = planAcceptance(plan.source, document)
    const branching = parsePlanBranching(plan.source, document)
    const slug = slugify(facts.title)
    const directoryName = `${facts.label.replace(/^#/, "")}-${slug}`
    const relativeDirectory = path.join(owner.directory, directoryName)
    const directory = path.join(root, relativeDirectory)
    if (fs.existsSync(directory)) throw new Error(`target directory already exists: ${relativeDirectory}`)
    const status = parse(EntityStatusValidator, {
        entity: "parentTask",
        slug,
        title: facts.title.trim(),
        kind,
        parent,
        tracker: plan.tracker,
        base: owner.start,
        ...(branching.umbrella ? { umbrella: { name: branching.umbrella } } : {}),
        accepted,
    })
    fs.mkdirSync(path.dirname(directory), { recursive: true })
    fs.mkdirSync(directory)
    try {
        for (const entry of [LOCAL_REVIEWS_DIR, LOCAL_SCRATCH_DIR, "tasks"]) fs.mkdirSync(path.join(directory, entry))
        const request = stripPublicationSignature(facts.body).trim() || facts.title
        fs.writeFileSync(path.join(directory, "brief.md"), `# Brief\n\n${request}\n`)
        fs.writeFileSync(
            path.join(directory, LOCAL_NOTES_FILE),
            "# Notes\n\nRestored from the tracker and its published plan. Review rounds and earlier notes stay in the clone that wrote them.\n",
        )
        writeTextAtomically(path.join(directory, "plan.md"), plan.source)
        await startEntity(directory, status)
        await recordPublishedPlan(directory, status.tracker)
        await readEntityStatus(directory)
    } catch (error) {
        fs.rmSync(directory, { recursive: true, force: true })
        throw error
    }
    return {
        state: "restoredParent",
        directory: relativeDirectory,
        base: owner.start,
        subtasks: accepted.tasks.length,
        resourceIds: resourceIdsFromTrackerObject(facts.object, tracker, directoryName),
    }
}

interface PartsRestore {
    facts: IssueFacts
    kind: DeliverableKind
    owner: Owner
    parent: TaskTrackerParent
    tracker: TrackerConfig
    record: TrackerRecord
    plan: string | undefined
    source: "generated" | "tracker"
    branches: Branches
    fetched: boolean
    pullRequests: PartPullRequest[]
    forge: ReturnType<typeof loadIntegrationRoles>["forge"]
}

/**
 * Rebuilds a Task that ships in parts from its part PRs. Finished parts, in the order they closed, become the shipped
 * list; the first part's branch is the Task's. One open part is the current one, with a local branch tracking origin
 * and its PR's intent and IDs; with none open, the Task is between parts and needs no branch at all.
 */
async function restoreTaskInParts(
    root: string,
    input: PartsRestore,
): Promise<RestoreTaskResult & { resourceIds: ResourceIds[] }> {
    const { facts, owner, pullRequests } = input
    const forge = input.forge.state === "on" ? input.forge.config : undefined
    if (!forge) throw new Error("restoring a Task in parts needs the forge its PRs live on")
    const open = pullRequests.filter((pr) => pr.state === "open")
    if (open.length > 1)
        throw new Error(
            `${facts.label} has ${open.length} open part PRs (${open.map((pr) => `#${pr.number}`).join(", ")}); a Task ships one part at a time, so ask the user which one is current`,
        )
    const finished = pullRequests
        .filter((pr) => pr.state !== "open")
        .sort((left, right) => (left.closedAt ?? "").localeCompare(right.closedAt ?? "") || left.number - right.number)
    const ordered = [...finished, ...open]
    for (const pr of ordered)
        if (pr.base !== owner.start)
            throw new Error(
                `${facts.label}'s part PR #${pr.number} targets ${pr.base}, not the Task's base ${owner.start}; ask the user`,
            )
    const taskBranch = ordered[0].head
    const prefix = partBranchPrefix(taskBranch, trackerReference(input.record))
    for (const pr of ordered)
        if (pr.head !== taskBranch && !pr.head.startsWith(prefix))
            throw new Error(
                `${facts.label}'s part PR #${pr.number} comes from ${pr.head}, which doesn't start with the Task's prefix ${prefix}; ask the user`,
            )
    const current = open[0]
    if (current && !Git.succeeds(root, ["show-ref", "--verify", "--quiet", `refs/remotes/origin/${current.head}`])) {
        if (input.fetched)
            throw new Error(`origin has no branch ${current.head} for the open part PR #${current.number}`)
        return { state: "fetchRequired", command: ["git", "fetch", "origin"], resourceIds: [] }
    }

    const slug = slugFromBranch(taskBranch, input.branches, facts.label)
    const directoryName = `${facts.label.replace(/^#/, "")}-${slug}`
    const relativeDirectory = path.join(owner.directory, directoryName)
    const directory = path.join(root, relativeDirectory)
    if (fs.existsSync(directory)) throw new Error(`target directory already exists: ${relativeDirectory}`)
    if (current && Git.succeeds(root, ["show-ref", "--verify", `refs/heads/${current.head}`]))
        throw new Error(`a local branch ${current.head} already exists; restore never reuses or overwrites one`)

    const repository = { ...forge.repository }
    const status = parse(EntityStatusValidator, {
        entity: "task",
        slug,
        title: facts.title.trim(),
        kind: input.kind,
        parent: input.parent,
        branch: readyBranch(taskBranch, owner.start, input.source),
        tracker: input.record,
        parts: {
            shipped: finished.map((pr) => ({
                branch: pr.head,
                title: pr.title,
                pullRequest: { number: pr.number, url: pr.url },
                outcome: pr.state === "merged" ? "merged" : "dropped",
            })),
            current: current
                ? {
                      state: "working",
                      branch: current.head,
                      forge: {
                          provider: "github",
                          repository,
                          head: current.head,
                          target: owner.start,
                          title: current.title,
                      },
                  }
                : { state: "between" },
        },
    })
    fs.mkdirSync(path.dirname(directory), { recursive: true })
    fs.mkdirSync(directory)
    let createdBranch: string | undefined
    try {
        for (const entry of [LOCAL_REVIEWS_DIR, LOCAL_SCRATCH_DIR, LOCAL_DESIGNS_DIR])
            fs.mkdirSync(path.join(directory, entry))
        const request = stripPublicationSignature(facts.body).trim() || facts.title
        fs.writeFileSync(path.join(directory, "brief.md"), `# Brief\n\n${request}\n`)
        fs.writeFileSync(
            path.join(directory, LOCAL_NOTES_FILE),
            "# Notes\n\nRestored from the tracker and the Task's part PRs. Review rounds, earlier notes, and finished parts' results stay in the clone that wrote them.\n",
        )
        fs.writeFileSync(path.join(directory, LOCAL_PENDING_FILE), "# Pending\n")
        if (input.plan !== undefined) writeTextAtomically(path.join(directory, "plan.md"), input.plan)
        await startEntity(directory, status)
        await recordPublishedPlan(directory, status.tracker)
        if (current) {
            Git.run(root, ["branch", "--track", current.head, `origin/${current.head}`])
            createdBranch = current.head
        }
        await readEntityStatus(directory)
    } catch (error) {
        fs.rmSync(directory, { recursive: true, force: true })
        if (createdBranch) Git.tryRun(root, ["branch", "-D", createdBranch])
        throw error
    }
    const pullRequestIds = current
        ? [
              parseResourceIds({
                  scope: {
                      entity: directoryName,
                      kind: "github-pull-request",
                      mcpServer: forge.mcpServer,
                      repository,
                      head: current.head,
                      target: owner.start,
                  },
                  value: { number: current.number, url: current.url },
              }),
          ]
        : []
    return {
        state: "restoredParts",
        directory: relativeDirectory,
        shipped: finished.length,
        current: current
            ? { state: "working", branch: current.head, pullRequest: current.number }
            : { state: "between" },
        plan: input.plan === undefined ? "none" : "restored",
        resourceIds: [...resourceIdsFromTrackerObject(facts.object, input.tracker, directoryName), ...pullRequestIds],
    }
}

/** A restored entity's published plan, as the daemon keeps it: its page. */
async function recordPublishedPlan(directory: string, tracker: EntityTracker): Promise<void> {
    if (tracker.provider === "local") return
    const url = publishedPlanUrl(tracker)
    if (url) await entityRelations(directory).planPublished(directory, url)
}

async function ownerFor(root: string, parent: TaskTrackerParent, label: string): Promise<Owner> {
    switch (parent.kind) {
        case "none":
            return { directory: TASK_ROOT, start: await resolveDefaultBranch(root) }
        case "epic":
        case "task": {
            const local = await requireParent(root, parent, label)
            // The planned Task's Kind and start come from its parent; it started in another clone, so the start
            // needn't be a local branch.
            return {
                directory: path.join(local.directory, "tasks"),
                start: restoredChildStart(local),
                kind: plannedTask(local, label).kind,
            }
        }
    }
}

function kindFromLabels(
    values: Record<string, { name: string }> | undefined,
    labels: string[],
    label: string,
): DeliverableKind {
    const kinds = Object.entries(values ?? {})
        .filter(([key, value]) => key !== "epic" && labels.includes(value.name))
        .map(([key]) => key)
    const [kind] = kinds
    if (kinds.length !== 1 || !DeliverableKindValidator.check(kind))
        throw new Error(
            `${label} needs exactly one Kind label to be restored; it has ${kinds.length}. Ask the user for its Kind and set the label first`,
        )
    return kind
}

type Branches = ReturnType<typeof assertArtifactPersistencePrepared>["branches"]

function remoteBranch(
    root: string,
    branches: Branches,
    facts: { label: string; object: { provider: string; gitBranchName?: string } },
): { state: "found"; name: string } | { state: "fetchRequired" } {
    const remote = Git.tryRun(root, ["for-each-ref", "--format=%(refname:strip=3)", "refs/remotes/origin"])
        .split(/\r?\n/)
        .filter((name) => name && name !== "HEAD")
    if (branches.format === "tracker") {
        const name = facts.object.gitBranchName
        if (!name) throw new Error("the tracker branch format needs the Linear issue's gitBranchName in the issue read")
        return remote.includes(name) ? { state: "found", name } : { state: "fetchRequired" }
    }
    const prefix = branchPrefix(branches, facts.label)
    const matches = remote.filter((name) => name.startsWith(prefix))
    if (matches.length > 1)
        throw new Error(
            `several remote branches match ${prefix}: ${matches.join(", ")}; ask the user which one is this Task's`,
        )
    return matches.length === 1 ? { state: "found", name: matches[0] } : { state: "fetchRequired" }
}

/** The branch name the configured format renders for this reference, up to the slug. */
function branchPrefix(branches: Branches, label: string): string {
    const format = branches.format
    if (format === "tracker") throw new Error("unreachable: the tracker format names branches itself")
    // `formatBranchName` lowercases and adds the username; a placeholder slug keeps the prefix exact.
    const sample = formatBranchName(`${label.replace(/^#/, "")}-x`, format, branches.username)
    return sample.slice(0, -1)
}

function slugFromBranch(name: string, branches: Branches, label: string): string {
    if (branches.format === "tracker") {
        // Linear branch names are `<user>/<identifier>-<title>`; the slug is the part after the identifier.
        const base = name.split("/").pop() ?? name
        const prefix = `${label.toLowerCase()}-`
        return base.toLowerCase().startsWith(prefix) ? base.slice(prefix.length) : base
    }
    return name.slice(branchPrefix(branches, label).length)
}
