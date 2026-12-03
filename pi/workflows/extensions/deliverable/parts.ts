import * as fs from "node:fs"
import * as path from "node:path"

import { withFileMutationQueue } from "@earendil-works/pi-coding-agent"
import { Type } from "typebox"

import type { McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import { compile } from "../../../extensions/__lib/schema.js"
import * as project from "../../../extensions/__lib/project.js"
import { completionArtifact, slugify } from "../__lib/domain.js"
import {
    type DeliverableStatus,
    ENTITY_METADATA_FILE,
    LOCAL_REVIEWS_DIR,
    readEntityStatus,
    requireDeliverable,
    resolveEntityDirectory,
    writeEntityStatus,
} from "../__lib/entity.js"
import * as Git from "../../../extensions/__lib/git.js"
import * as Branch from "../__lib/branch.js"
import {
    nextParts,
    partArchiveName,
    partBranchPrefix,
    PARTS_DIR,
    partsStarted,
    type ShippedPart,
    type TaskParts,
} from "../__lib/parts.js"
import { assertArtifactPersistencePrepared } from "../__lib/project-config.js"
import { REVIEW_PHASES, type ReviewPhase } from "../__lib/review-rounds.js"
import { loadIntegrationRoles, requireForge } from "../integrations/config.js"
import { partComment, partsPlanStep } from "../integrations/part-comment.js"
import { trackerReference } from "../integrations/records.js"
import {
    invalidateResourceIds,
    isResourceIdsKind,
    readCachedResourceIds,
    type ResourceIdsScope,
} from "../integrations/resource-ids/resource-ids.js"
import { resolveResourceIdsContext } from "../integrations/resource-ids/operations.js"

// The tools that move a Task that ships in parts through its states: mark it, record a merged or dropped part, discard
// an unsubmitted part branch, and start the next part. Each reads metadata, applies one transition from `parts.ts`,
// and does the Git and file work that transition implies.

export const PartTaskInputSchema = Type.Object(
    { entityDir: Type.String({ minLength: 1, description: "Task directory" }) },
    { additionalProperties: false },
)
export const PartTaskInputValidator = compile(PartTaskInputSchema)

export const PartEvidenceInputSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1, description: "Task directory" }),
        evidence: Type.Object(
            {
                tool: Type.String({ minLength: 1 }),
                arguments: Type.Record(Type.String(), Type.Unknown()),
                response: Type.Unknown({ description: "Actual provider JSON or complete native MCP result." }),
            },
            {
                additionalProperties: false,
                description: "Exact configured pull_request_read get evidence for the current part's recorded PR.",
            },
        ),
    },
    { additionalProperties: false },
)
export const PartEvidenceInputValidator = compile(PartEvidenceInputSchema)

export const NextPartInputSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1, description: "Task directory" }),
        slug: Type.String({
            minLength: 1,
            pattern: "^[^\\r\\n]+$",
            description:
                "What the next part does, as a short kebab-case slug; the branch is the Task's prefix plus this slug",
        }),
    },
    { additionalProperties: false },
)
export const NextPartInputValidator = compile(NextPartInputSchema)

interface PartContext {
    root: string
    directory: string
    status: DeliverableStatus
    prefix: string
}

function partContext(cwd: string, entityDir: string, operation: string): PartContext {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const directory = resolveEntityDirectory(root, cwd, entityDir)
    const status = requireDeliverable(readEntityStatus(directory), operation)
    return { root, directory, status, prefix: partBranchPrefix(status.branch.name, trackerReference(status.tracker)) }
}

function requireParts(status: DeliverableStatus, operation: string): TaskParts {
    if (!status.parts)
        throw new Error(`${operation} is for a Task that ships in parts; mark it first with mark_task_in_parts`)
    return status.parts
}

function withMetadata<T>(directory: string, run: () => Promise<T> | T): Promise<T> {
    return withFileMutationQueue(path.join(directory, ENTITY_METADATA_FILE), async () => run())
}

/**
 * Marks a Task as shipping in parts, before its first PR intent exists. Its first part works on the Task's branch.
 * Parts are PRs, so it needs the forge; a local Task with the forge on can ship in parts.
 */
export async function markTaskInParts(cwd: string, entityDir: string) {
    const context = partContext(cwd, entityDir, "Shipping in parts")
    requireForge(loadIntegrationRoles(context.root), "Shipping in parts")
    return withMetadata(context.directory, () => {
        const status = requireDeliverable(readEntityStatus(context.directory), "Shipping in parts")
        if (status.parts) return { state: "unchanged" as const, branch: currentBranch(status.parts) }
        if (status.forge)
            throw new Error(
                "the Task already has PR intent for its whole work: a Task ships in parts only when that's decided before its first PR",
            )
        writeEntityStatus(context.directory, { ...status, parts: partsStarted(status.branch.name) })
        return {
            state: "marked" as const,
            branch: status.branch.name,
            prefix: context.prefix,
            next: "Each part's PR takes partTitle in begin_resource_creation, and its body says Part of the issue, never Closes.",
        }
    })
}

function currentBranch(parts: TaskParts): string | undefined {
    switch (parts.current.state) {
        case "working":
            return parts.current.branch
        case "between":
            return undefined
    }
}

/** The PR the current part recorded, checked against a fresh PR read: merged, or closed without merging. */
function closedPart(
    context: PartContext,
    parts: TaskParts,
    evidence: { tool: string; arguments: Record<string, unknown>; response: unknown },
    expected: "merged" | "dropped",
    readPullRequest: PullRequestReader,
): { pullRequest: ShippedPart["pullRequest"]; headSha: string; branch: string; scope: PullRequestScope } {
    const current = parts.current
    switch (current.state) {
        case "between":
            throw new Error("the Task is between parts: no part PR is open to record")
        case "working":
            break
    }
    if (!current.forge) throw new Error("the current part has no PR intent, so no PR to record")
    const scoped = resolveResourceIdsContext(context.root, context.directory, "github-pull-request")
    if (scoped.scope.kind !== "github-pull-request") throw new Error("recording a part requires PR addressing")
    const saved = readCachedResourceIds(context.directory, scoped.scope)
    if (!saved || !isResourceIdsKind(saved, "github-pull-request"))
        throw new Error("recording a part requires its locally recorded PR; investigate and record the exact PR first")
    const read = readPullRequest(scoped.scope, evidence, saved.value.number)
    switch (expected) {
        case "merged":
            if (read.state !== "merged") throw new Error(`the part's PR #${saved.value.number} isn't merged`)
            break
        case "dropped":
            if (read.state !== "closed")
                throw new Error(
                    `the part's PR #${saved.value.number} is ${read.state}; close it unmerged first, with the user's approval`,
                )
            break
    }
    return { pullRequest: { ...saved.value }, headSha: read.headSha, branch: current.branch, scope: scoped.scope }
}

type PullRequestScope = Extract<ResourceIdsScope, { kind: "github-pull-request" }>

/** A validated read of the current part's PR: its state and head commit. */
export type PullRequestReader = (
    scope: PullRequestScope,
    evidence: { tool: string; arguments: Record<string, unknown>; response: unknown },
    number: number,
) => { state: "open" | "merged" | "closed"; headSha: string }

/** Moves the part's completion artifact and its delivery review rounds into `parts/<NN>-<slug>/`. */
function archivePart(context: PartContext, position: number, branch: string): string {
    const name = partArchiveName(position, branch, context.prefix)
    const archive = path.join(context.directory, PARTS_DIR, name)
    if (fs.existsSync(archive)) throw new Error(`the part archive ${path.join(PARTS_DIR, name)} already exists`)
    fs.mkdirSync(path.join(archive, LOCAL_REVIEWS_DIR), { recursive: true })
    const artifact = completionArtifact(context.status.kind)
    const artifactPath = path.join(context.directory, artifact)
    if (fs.existsSync(artifactPath)) fs.renameSync(artifactPath, path.join(archive, artifact))
    // Plan rounds belong to the whole Task; every other round reviewed this part's branch.
    const reviews = path.join(context.directory, LOCAL_REVIEWS_DIR)
    const partPhases = REVIEW_PHASES.filter((phase): phase is Exclude<ReviewPhase, "plan"> => phase !== "plan")
    for (const entry of fs.existsSync(reviews) ? fs.readdirSync(reviews) : [])
        if (partPhases.some((phase) => entry.startsWith(`${phase}-`)))
            fs.renameSync(path.join(reviews, entry), path.join(archive, LOCAL_REVIEWS_DIR, entry))
    return path.join(PARTS_DIR, name)
}

/**
 * Brings the base up to date with origin and checks it out, then deletes the finished part branch at its expected
 * commit. Nothing moves when the base can't fast-forward to origin.
 */
async function returnToBase(
    context: PartContext,
    branch: string,
    commit: string | undefined,
    runner: Branch.ProgramRunner | undefined,
) {
    const { root } = context
    const base = context.status.branch.target
    Git.run(root, ["remote", "get-url", "origin"])
    Git.run(root, ["fetch", "--no-tags", "origin", `refs/heads/${base}`])
    const origin = Git.run(root, ["rev-parse", "FETCH_HEAD"])
    Git.run(root, ["switch", base])
    Git.run(root, ["merge", "--ff-only", "--no-edit", origin])
    const baseCommit = Git.run(root, ["rev-parse", `refs/heads/${base}`])
    if (baseCommit !== origin) throw new Error(`the base ${base} doesn't match freshly fetched origin`)
    const local = Git.tryRun(root, ["rev-parse", "--verify", "--quiet", `refs/heads/${branch}`])
    if (!local) return { base, baseCommit, deletedBranch: undefined, branchSettings: { kind: "none" as const } }
    if (commit && local.toLowerCase() !== commit.toLowerCase())
        throw new Error(`the local part branch ${branch} has moved past its PR's head; nothing was deleted`)
    const branchSettings = await Branch.deleteBranch(
        root,
        branch,
        local,
        `remove the settings of the finished part branch ${branch} from .git/config`,
        runner,
    )
    return { base, baseCommit, deletedBranch: branch, branchSettings }
}

/**
 * Records the current part as merged or dropped from a fresh read of its PR: archives its result and review rounds,
 * puts the Task between parts, returns to the updated base, and deletes the local part branch. Returns what the
 * Task's issue then shows: a merged part's comment, and the republish of a published plan for its Parts section.
 */
export async function recordClosedPart(
    cwd: string,
    input: {
        entityDir: string
        evidence: { tool: string; arguments: Record<string, unknown>; response: unknown }
        outcome: "merged" | "dropped"
    },
    readPullRequest: PullRequestReader,
    tools: McpToolCatalog,
    runner?: Branch.ProgramRunner,
) {
    const context = partContext(cwd, input.entityDir, "Recording a part")
    const recorded = await withMetadata(context.directory, async () => {
        const status = requireDeliverable(readEntityStatus(context.directory), "Recording a part")
        const parts = requireParts(status, "Recording a part")
        const closed = closedPart({ ...context, status }, parts, input.evidence, input.outcome, readPullRequest)
        const next = nextParts(parts, { kind: "closed", pullRequest: closed.pullRequest, outcome: input.outcome })
        const archive = archivePart({ ...context, status }, next.shipped.length, closed.branch)
        const updated = { ...status, parts: next }
        writeEntityStatus(context.directory, updated)
        return { ...closed, archive, status: updated, parts: next }
    })
    // The part's PR is recorded in `shipped`; its cached IDs addressed the part that no longer has a branch.
    await invalidateResourceIds(context.directory, recorded.scope)
    const git = await returnToBase(context, recorded.branch, recorded.headSha, runner)
    const part = recorded.parts.shipped.at(-1)!
    const roles = loadIntegrationRoles(context.root)
    const comment = (() => {
        switch (part.outcome) {
            case "merged": {
                const result = path.join(context.directory, recorded.archive, completionArtifact(context.status.kind))
                const source = fs.existsSync(result) ? fs.readFileSync(result, "utf-8") : undefined
                return partComment(roles, recorded.status, recorded.parts.shipped.length, part, source, tools)
            }
            case "dropped":
                return { state: "none" as const, reason: "a dropped part posts no comment" }
        }
    })()
    return {
        entity: path.basename(context.directory),
        state: "between" as const,
        recorded: { ...part, archive: recorded.archive },
        ...git,
        remoteBranchDeleted: false as const,
        partComment: comment,
        plan: partsPlanStep(roles, recorded.status),
        next: "Post partComment when it's post (a workflow publication, sent without approval) and report an unposted one, then follow plan. Set native Status to In Progress and Phase to Execution, then ask the user: another part, or is the Task done? 'More' runs start_next_task_part; 'done' sets Done with prepare_lifecycle_mutation.",
    }
}

/** Discards the current part's branch when it has no PR, with the user's approval, and puts the Task between parts. */
export async function discardPart(cwd: string, entityDir: string, runner?: Branch.ProgramRunner) {
    const context = partContext(cwd, entityDir, "Discarding a part")
    const discarded = await withMetadata(context.directory, () => {
        const status = requireDeliverable(readEntityStatus(context.directory), "Discarding a part")
        const parts = requireParts(status, "Discarding a part")
        const branch = currentBranch(parts)
        const next = nextParts(parts, { kind: "discarded" })
        if (!branch) throw new Error("unreachable: discarding needs a working part")
        // Edits to tracked files on the checked-out part branch are its unsaved work; untracked files aren't the part's.
        if (
            Git.tryRun(context.root, ["symbolic-ref", "--quiet", "--short", "HEAD"]) === branch &&
            Git.tryRun(context.root, ["status", "--porcelain", "--untracked-files=no"])
        )
            throw new Error(`the part branch ${branch} has uncommitted changes; commit or remove them first`)
        // The part started from origin's base, which may be ahead of the local base: count its own commits from there.
        const base = status.branch.target
        Git.run(context.root, ["fetch", "--no-tags", "origin", `refs/heads/${base}`])
        const origin = Git.run(context.root, ["rev-parse", "FETCH_HEAD"])
        const local = Git.tryRun(context.root, ["rev-parse", "--verify", "--quiet", `refs/heads/${branch}`])
        const dropped = local
            ? Git.tryRun(context.root, ["log", "--format=%h %s", `${origin}..${branch}`])
                  .split(/\r?\n/)
                  .filter(Boolean)
            : []
        writeEntityStatus(context.directory, { ...status, parts: next })
        return { branch, droppedCommits: dropped }
    })
    const git = await returnToBase(context, discarded.branch, undefined, runner)
    return {
        entity: path.basename(context.directory),
        state: "between" as const,
        discarded: discarded.branch,
        droppedCommits: discarded.droppedCommits,
        ...git,
    }
}

/** Starts the next part from between parts: a new branch `<prefix><slug>` from the updated base, checked out. */
export async function startNextPart(cwd: string, input: { entityDir: string; slug: string }) {
    const context = partContext(cwd, input.entityDir, "Starting the next part")
    const slug = slugify(input.slug)
    const branch = `${context.prefix}${slug}`
    return withMetadata(context.directory, () => {
        const status = requireDeliverable(readEntityStatus(context.directory), "Starting the next part")
        const parts = requireParts(status, "Starting the next part")
        const next = nextParts(parts, { kind: "nextStarted", branch })
        const { root } = context
        const base = status.branch.target
        Git.run(root, ["check-ref-format", "--branch", branch])
        if (Git.succeeds(root, ["show-ref", "--verify", "--quiet", `refs/heads/${branch}`]))
            throw new Error(`a local branch ${branch} already exists; choose another slug`)
        Git.run(root, ["remote", "get-url", "origin"])
        Git.run(root, ["fetch", "--no-tags", "origin", `refs/heads/${base}`])
        const origin = Git.run(root, ["rev-parse", "FETCH_HEAD"])
        if (Git.succeeds(root, ["show-ref", "--verify", "--quiet", `refs/heads/${base}`])) {
            const local = Git.run(root, ["rev-parse", `refs/heads/${base}`])
            if (local !== origin && !Git.succeeds(root, ["merge-base", "--is-ancestor", local, origin]))
                throw new Error(`the local base ${base} has commits origin lacks; reconcile it first`)
        }
        Git.run(root, ["switch", "-c", branch, origin])
        writeEntityStatus(context.directory, { ...status, parts: next })
        return {
            entity: path.basename(context.directory),
            state: "working" as const,
            branch,
            start: origin,
            next: "Implement the part, write its result.md, and run its final review; its PR takes partTitle in begin_resource_creation.",
        }
    })
}
