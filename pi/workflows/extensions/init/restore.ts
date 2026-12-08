import * as fs from "node:fs"
import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import { mcpResponsePayload, requireMcpTool, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import { EPIC_ROOT, entityName, slugify } from "../__lib/domain.js"
import {
    EntityStatusValidator,
    findLocalEpic,
    LOCAL_NOTES_FILE,
    LOCAL_REVIEWS_DIR,
    LOCAL_SCRATCH_DIR,
    readEntityStatus,
    resolveEntityDirectory,
    startEntity,
} from "../__lib/entity.js"
import { listsParentTasks, parentPlan } from "../__lib/parent.js"
import { parsePlanBranching, planAcceptance } from "../__lib/plan-tasks.js"
import { entityRelations } from "../__lib/entity-record.js"
import { writeTextAtomically } from "../__lib/files.js"
import { assertArtifactPersistencePrepared, assertWorkerArtifactsLinked } from "../__lib/project-config.js"
import { loadIntegrationRoles, requireTracker, type TrackerConfig } from "../integrations/config.js"
import { stripPublicationSignature } from "../integrations/publication/signature.js"
import { restorePublishedPlan } from "../integrations/publication/published-plan.js"
import {
    type EpicTrackerItem,
    publishedPlanUrl,
    requireTrackerItem,
    trackerReference,
    type TrackerObject,
    type TrackerRecord,
} from "../integrations/records.js"
import type { ProviderEvidence } from "../integrations/resource-ids/operations.js"
import { EvidenceSchema } from "../integrations/resource-ids/tool.js"
import { resolveDefaultBranch } from "./entity.js"

const planPages = Type.Array(EvidenceSchema, {
    minItems: 1,
    description:
        "The plan reads publication recovery uses: every GitHub get_comments page; or the Linear parent read, every list_documents page, and full get_document reads of matching candidates",
})

export const RestoreEpicSchema = Type.Object(
    {
        slug: Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" }),
        epic: Type.Union([EvidenceSchema], {
            description: "The Epic's own read: GitHub issue_read get, or Linear get_project",
        }),
        pages: planPages,
    },
    { additionalProperties: false },
)
export const RestoreEpicValidator = compile(RestoreEpicSchema)
export type RestoreEpicInput = Static<typeof RestoreEpicSchema>

export const RestoreEpicPlanSourceSchema = Type.Object(
    { entityDir: Type.String({ minLength: 1 }), pages: planPages },
    { additionalProperties: false },
)
export const RestoreEpicPlanSourceValidator = compile(RestoreEpicPlanSourceSchema)
export type RestoreEpicPlanSourceInput = Static<typeof RestoreEpicPlanSourceSchema>

interface EpicFacts {
    object: TrackerObject
    title: string
    description: string
}

function epicFacts(tracker: TrackerConfig, evidence: ProviderEvidence, tools: McpToolCatalog): EpicFacts {
    const response = mcpResponsePayload(evidence.response)
    const text = (value: unknown, name: string) => {
        if (typeof value !== "string" || !value.trim()) throw new Error(`Epic read lacks its ${name}`)
        return value
    }
    if (tracker.provider === "github") {
        requireMcpTool(evidence.tool, tracker.mcpServer, "issue_read", tools, "Epic evidence")
        if (evidence.arguments.method !== "get") throw new Error("Epic evidence must be the configured issue_read get")
        const repository = `${tracker.repository.owner}/${tracker.repository.repo}`.toLowerCase()
        const args = `${evidence.arguments.owner}/${evidence.arguments.repo}`.toLowerCase()
        if (args !== repository || response.number !== evidence.arguments.issue_number)
            throw new Error("Epic read is not an issue in the configured repository")
        const issueNumber = response.number as number
        return {
            object: {
                provider: "github",
                issueNumber,
                issueUrl: text(response.html_url ?? response.url, "URL"),
            },
            title: text(response.title, "title"),
            description: typeof response.body === "string" ? response.body : "",
        }
    }
    requireMcpTool(evidence.tool, tracker.mcpServer, "get_project", tools, "Epic evidence")
    return {
        object: {
            provider: "linear",
            resource: "project",
            projectId: text(response.uuid, "UUID"),
            projectUrl: text(response.url, "URL"),
            createdAt: text(response.createdAt, "creation time"),
        },
        title: text(response.name, "name"),
        description: typeof response.description === "string" ? response.description : "",
    }
}

function publishedPlan(
    tracker: TrackerConfig,
    record: TrackerRecord,
    title: string,
    pages: ProviderEvidence[],
    tools: McpToolCatalog,
) {
    const found = restorePublishedPlan(tracker, record, title, pages, tools)
    if (found.state === "none")
        throw new Error("found 0 published plans; restore needs exactly one, so investigate with the maintainer")
    const restored = { source: found.source, tracker: found.tracker }
    // The restored plan must be usable before anything relies on it.
    const plan = parentPlan("epic")
    if (!listsParentTasks(restored.source, "epic")) throw new Error(`published plan has no \`${plan.heading}\` section`)
    return {
        ...restored,
        accepted: planAcceptance(restored.source, plan.document),
        branching: parsePlanBranching(restored.source, plan.document),
    }
}

function unpublishedRecord(object: TrackerObject, tracker: TrackerConfig): TrackerRecord {
    if (object.provider === "github") {
        if (tracker.provider !== "github") throw new Error("configured tracker is not GitHub")
        return {
            provider: "github",
            repository: { ...tracker.repository },
            external: { issueNumber: object.issueNumber },
            planComment: { state: "unpublished" },
        }
    }
    if (object.resource !== "project") throw new Error("a Linear Epic is a Project")
    return {
        provider: "linear",
        resource: "project",
        external: { projectId: object.projectId, createdAt: object.createdAt },
        planDocument: { state: "unpublished" },
    }
}

function epicTrackerItem(object: TrackerObject): EpicTrackerItem {
    switch (object.provider) {
        case "github":
            return { provider: "github", issueNumber: object.issueNumber }
        case "linear":
            switch (object.resource) {
                case "project":
                    return { provider: "linear", projectId: object.projectId }
                case "issue":
                    throw new Error("a Linear Epic is a Project")
            }
    }
}

// Recreates a missing local Epic from its tracker object and published plan.
export async function restoreEpic(cwd: string, input: RestoreEpicInput, tools: McpToolCatalog) {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    assertWorkerArtifactsLinked(root)
    const configured = requireTracker(loadIntegrationRoles(root), "Epic restore")
    const facts = epicFacts(configured, input.epic, tools)
    const unpublished = unpublishedRecord(facts.object, configured)
    const plan = publishedPlan(configured, unpublished, facts.title, input.pages, tools)

    const slug = slugify(input.slug)
    const name = entityName(trackerReference(facts.object), slug)
    const directory = path.join(root, EPIC_ROOT, name)
    // Restore never touches an existing directory, with or without metadata.
    if (fs.existsSync(directory)) throw new Error(`target directory already exists: ${path.join(EPIC_ROOT, name)}`)
    // Any local Epic for the same tracker item, under any slug, blocks restore.
    const existing = await findLocalEpic(root, epicTrackerItem(facts.object))
    if (existing) throw new Error(`a local Epic already exists for this tracker item: ${existing}`)

    const tracker = plan.tracker
    // Restore creates no branch: sync_umbrella_branch brings an umbrella branch in from origin.
    const status = parse(EntityStatusValidator, {
        entity: "epic",
        slug,
        title: facts.title.trim(),
        tracker,
        base: await resolveDefaultBranch(root),
        ...(plan.branching.umbrella ? { umbrella: { name: plan.branching.umbrella } } : {}),
        // The published plan's relation and Task list were accepted before it was published.
        accepted: plan.accepted,
    })
    fs.mkdirSync(path.join(root, EPIC_ROOT), { recursive: true })
    // Non-recursive, so a directory created concurrently fails here instead of being reused.
    fs.mkdirSync(directory)
    try {
        for (const entry of [LOCAL_REVIEWS_DIR, LOCAL_SCRATCH_DIR, "tasks"]) fs.mkdirSync(path.join(directory, entry))
        fs.writeFileSync(
            path.join(directory, "brief.md"),
            `# Brief\n\n${stripPublicationSignature(facts.description).trim() || facts.title}\n`,
        )
        fs.writeFileSync(path.join(directory, LOCAL_NOTES_FILE), "# Notes\n")
        writeTextAtomically(path.join(directory, "epic.md"), plan.source)
        // The daemon records the Epic and its published plan, as on the machine that started it.
        await startEntity(directory, status)
        const url = publishedPlanUrl(tracker)
        if (url) await entityRelations(directory).planPublished(directory, url)
        await readEntityStatus(directory)
    } catch (error) {
        fs.rmSync(directory, { recursive: true, force: true })
        throw error
    }
    return { directory: path.relative(root, directory), status }
}

// Returns the published plan as epic.md source for an existing local Epic; writes nothing.
export async function restoreEpicPlanSource(cwd: string, input: RestoreEpicPlanSourceInput, tools: McpToolCatalog) {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    assertWorkerArtifactsLinked(root)
    const configured = requireTracker(loadIntegrationRoles(root), "Epic plan restore")
    const directory = resolveEntityDirectory(root, cwd, input.entityDir)
    const status = await readEntityStatus(directory)
    if (status.entity !== "epic") throw new Error("plan source restore requires an Epic")
    const plan = publishedPlan(
        configured,
        requireTrackerItem(status.tracker, "Epic plan restore"),
        status.title,
        input.pages,
        tools,
    )
    return { source: plan.source, branching: plan.branching }
}
