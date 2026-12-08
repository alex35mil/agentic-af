import { randomUUID } from "node:crypto"
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"
import { type Static, Type } from "typebox"
import { compile, parse } from "../../../../extensions/__lib/schema.js"
import { workflowTools } from "../../__lib/tools.js"

import type { McpToolCatalog } from "../../../../extensions/__lib/mcp.js"
import * as project from "../../../../extensions/__lib/project.js"
import { type EntityStatus, planParts, readEntity, resolveEntityDirectory, saveEntity } from "../../__lib/entity.js"
import { entityRelations } from "../../__lib/entity-record.js"
import { assertAcceptedTaskList } from "../../__lib/plan-task-acceptance.js"
import { resolveAnnouncementOrigin, withPlanAnnouncement } from "./announcement-state.js"
import { assertArtifactPersistencePrepared } from "../../__lib/project-config.js"
import { loadIntegrationRoles, requireTracker } from "../config.js"
import type { GitHubApiOptions } from "../github/api.js"
import { assertEntityTracker } from "../policy.js"
import {
    type AnnouncementInput,
    AnnouncementInputSchema,
    comparablePlan,
    type PlanAnnouncement,
    planFingerprint,
    planSourceDiff,
    renderAnnouncement,
} from "./plan-announcement.js"
import { renderPlanParts } from "./projection.js"
import type { PublicationAdapter, PublicationIdentity } from "./plan-publication.js"
import { publishedPlanUrl, requireTrackerItem, type TrackerRecord } from "../records.js"
import { EvidenceSchema } from "../resource-ids/tool.js"
import { githubPublication, pinPlanComment } from "./github.js"
import { linearPublication } from "./linear.js"

const common = { entityDir: Type.String({ minLength: 1 }) }
const source = Type.String({
    minLength: 1,
    description: "The plan's full text (the contents of epic.md or plan.md), not its path",
})
const evidencePages = Type.Array(EvidenceSchema, { minItems: 1 })
export const TrackerPublicationSchema = Type.Union([
    Type.Object({ ...common, action: Type.Literal("prepare"), source }, { additionalProperties: false }),
    Type.Object(
        {
            ...common,
            action: Type.Literal("prepareUpdate"),
            source,
            reads: Type.Array(EvidenceSchema, {
                minItems: 1,
                description: "The exact reads that prepare returned in `lookups`, with their actual responses",
            }),
            announcement: Type.Optional(
                Type.Object(AnnouncementInputSchema.properties, {
                    additionalProperties: false,
                    description:
                        "The plan-update note for a change to the plan's source. Required when the source changed; leave it out when only the Task's finished parts changed",
                }),
            ),
        },
        { additionalProperties: false },
    ),
    Type.Object(
        { ...common, action: Type.Literal("record"), evidence: EvidenceSchema },
        { additionalProperties: false },
    ),
    Type.Object(
        { ...common, action: Type.Literal("recover"), source, pages: evidencePages },
        { additionalProperties: false },
    ),
])
export const TrackerPublicationValidator = compile(TrackerPublicationSchema)
export type TrackerPublicationInput = Static<typeof TrackerPublicationSchema>

interface PublicationContext<I, P, Q extends PublicationIdentity<I>> {
    adapter: PublicationAdapter<I, P, Q>
    status: EntityStatus
    announcement: PlanAnnouncement | undefined
    saveAnnouncement(state: PlanAnnouncement | undefined): void
    // The heading's Task marker for an Epic update made from one of its Tasks; rejects a Task origin otherwise.
    resolveOrigin(input: AnnouncementInput["origin"]): string | undefined
}

/**
 * Carried by every `recovery-required` result. Repeating a call whose earlier mutation may already have
 * run gets recovery instead of another create, because the tool can't tell a create that never ran from
 * one whose outcome was lost, and a duplicate would block recovery. It's the designed response, not a
 * workflow defect; session analysis excludes it unless the instructions invited the repeat.
 */
export const PUBLICATION_SAFEGUARD =
    "Intended safeguard, not a workflow defect: an earlier mutation may have run, so this returns recovery instead of a duplicate create. Run `lookups` exactly as returned and pass the responses to recover_tracker_publication."

function runPublication<I, P, Q extends PublicationIdentity<I>>(
    input: TrackerPublicationInput,
    context: PublicationContext<I, P, Q>,
) {
    const { adapter, status, announcement } = context
    const saved = adapter.state
    const plan = (source: string) => ({ source, parts: planParts(status) })
    const announcements = () => adapter.announcements()
    const announcementPending = (pending: Extract<PlanAnnouncement, { state: "announcing" }>) => ({
        state: "recovery-required" as const,
        reason: "the plan update landed but its announcement isn't confirmed; post or recover it first",
        safeguard: PUBLICATION_SAFEGUARD,
        mutation: announcements().create(pending.body),
        lookups: announcements().lookups(),
    })

    if (input.action === "prepare") {
        if (saved.state === "pending")
            return {
                state: "recovery-required" as const,
                reason: "first publication creation is pending; recover before another publication",
                safeguard: PUBLICATION_SAFEGUARD,
                lookups: adapter.recoveryLookups(),
            }
        if (announcement?.state === "announcing") return announcementPending(announcement)
        assertAcceptedTaskList(status, input.source)
        if (saved.state === "unpublished") {
            // Resolve the native tool before consuming the first-publication state.
            const { mutation, pending } = adapter.create(plan(input.source))
            adapter.save(pending)
            return { state: "mutation-needed" as const, mutation }
        }
        // Every update to a published plan compares with it, to announce the change.
        return { state: "reads-required" as const, lookups: adapter.currentReads(saved) }
    }

    if (input.action === "prepareUpdate") {
        if (saved.state !== "published") throw new Error("prepareUpdate requires a published plan")
        if (announcement?.state === "announcing") return announcementPending(announcement)
        assertAcceptedTaskList(status, input.source)
        const current = adapter.currentBody(input.reads, saved)
        const update = adapter.update(saved, plan(input.source))
        const published = adapter.restore(current, status.title)
        // An earlier update landed without being recorded; finish its announcement.
        if (announcement?.state === "plan-update" && planFingerprint(published) === announcement.after) {
            const { token, body } = announcement
            context.saveAnnouncement({ state: "announcing", token, body })
            return { state: "mutation-needed" as const, mutation: announcements().create(body) }
        }
        const diff = planSourceDiff(published, input.source)
        if (!diff) {
            if (announcement) context.saveAnnouncement(undefined)
            // The Parts section is code-rendered from the Task's metadata: a change to it alone updates the plan
            // without a note, and nothing is saved, so there's nothing to record.
            const parts = renderPlanParts(planParts(status))
            return comparablePlan(adapter.publishedParts(current)) === comparablePlan(parts)
                ? { state: "unchanged" as const }
                : {
                      state: "parts-update" as const,
                      mutation: update,
                      next: "Run the mutation. It changes only the plan's Parts section: no plan-update note, and nothing to record.",
                  }
        }
        if (!input.announcement)
            throw new Error(
                "the plan's source changed: pass announcement.summary, a one-line summary of what changed and why",
            )
        const token = randomUUID()
        const body = renderAnnouncement({
            fromTask: context.resolveOrigin(input.announcement.origin),
            summary: input.announcement.summary,
            plan: adapter.announcementPlan(saved),
            diff,
            token,
        })
        // Resolve the native tool before saving, so an unavailable tool changes nothing.
        announcements().create(body)
        context.saveAnnouncement({ state: "plan-update", token, body, after: planFingerprint(input.source) })
        return { state: "mutation-needed" as const, mutation: update, announcement: body }
    }

    if (saved.state === "unpublished") throw new Error("plan publication has no creation attempt to record or recover")

    if (input.action === "record") {
        if (announcement?.state === "plan-update" || announcement?.state === "announcing") {
            if (saved.state !== "published") throw new Error("a plan announcement requires a published plan")
            if (announcement.state === "plan-update") {
                const { token, body, after } = announcement
                const content = adapter.recordUpdate(input.evidence, saved)
                if (planFingerprint(adapter.restore(content, status.title)) !== after)
                    throw new Error("the recorded plan update isn't the prepared one")
                context.saveAnnouncement({ state: "announcing", token, body })
                return { state: "mutation-needed" as const, mutation: announcements().create(body) }
            }
            announcements().record(input.evidence, announcement.token)
            context.saveAnnouncement(undefined)
            return { state: "announced" as const }
        }
        if (saved.state !== "pending") throw new Error("record requires a pending first-publication creation")
        const published = adapter.record(input.evidence, saved)
        adapter.save(published)
        return { state: "published" as const, id: published.id, url: published.url }
    }

    if (announcement?.state === "announcing") {
        const matches = announcements().matching(input.pages, announcement.token)
        if (matches.length === 1) {
            context.saveAnnouncement(undefined)
            return { state: "announced" as const }
        }
        // A complete read without it proves the announcement never landed; the same create is safe.
        if (matches.length === 0)
            return { state: "mutation-needed" as const, mutation: announcements().create(announcement.body) }
        return {
            state: "blocked" as const,
            reason: `found ${matches.length} matching announcements; preserve state and investigate with the maintainer`,
        }
    }
    const recovered = adapter.recover(input.pages, saved)
    switch (recovered.state) {
        case "recovery-read-required":
        case "blocked":
            return recovered
        case "absent": {
            if (saved.state !== "pending")
                return {
                    state: "blocked" as const,
                    reason: "the published plan is missing; investigate with the maintainer",
                }
            // A complete read without the pending publication proves its create never landed, so a
            // create is safe to send. The provider decides what it keeps from the pending state.
            assertAcceptedTaskList(status, input.source)
            const { mutation, pending } = adapter.create(plan(input.source), saved)
            adapter.save(pending)
            return { state: "mutation-needed" as const, mutation }
        }
        case "found": {
            const { published, body } = recovered
            if (saved.state === "pending") adapter.save(published)
            return { state: "identified" as const, id: published.id, url: published.url, body }
        }
    }
}

/**
 * Runs one publication step. When it confirms a GitHub plan comment's first publication (recorded, or identified by
 * recovery), it then pins that comment, after the entity's state is saved, and reports the outcome as `pin`. A failed
 * pin leaves the publication as it is.
 */
export async function trackerPublication(
    cwd: string,
    raw: TrackerPublicationInput,
    tools: McpToolCatalog,
    github: GitHubApiOptions,
) {
    const input = parse(TrackerPublicationValidator, raw)
    const root = project.resolveRootDir(cwd)
    const directory = resolveEntityDirectory(root, cwd, input.entityDir)
    const { result, firstPublication } = await publish(root, cwd, directory, input, tools)
    if (!firstPublication) return result
    const { server, repository, commentId } = firstPublication
    return { ...result, pin: await pinPlanComment(root, server, repository, commentId, github) }
}

async function publish(
    root: string,
    cwd: string,
    directory: string,
    input: TrackerPublicationInput,
    tools: McpToolCatalog,
) {
    assertArtifactPersistencePrepared(root)
    const configured = requireTracker(loadIntegrationRoles(root), "plan publication")
    const entity = await readEntity(directory)
    const status = entity.status
    assertEntityTracker(status, configured)
    const tracker = requireTrackerItem(status.tracker, "plan publication")
    const server = configured.mcpServer
    // Publication and announcement saves can follow each other in one step; each builds on the latest record, and the
    // last is saved once the step ends, over the revision read (also when a later part of the step throws).
    let current = tracker
    let saved = false
    const save = (record: TrackerRecord) => {
        current = record
        saved = true
    }
    const persist = async () => {
        if (!saved) return
        await saveEntity(entity, { ...status, tracker: current })
        const url = publishedPlanUrl(tracker) === undefined ? publishedPlanUrl(current) : undefined
        if (url) await entityRelations(directory).planPublished(directory, url)
    }
    // Only an update's announcement names an origin; it's resolved before the step, which runs without waiting.
    const origin =
        input.action === "prepareUpdate" && input.announcement?.origin
            ? await resolveAnnouncementOrigin(root, cwd, directory, status, input.announcement.origin)
            : undefined
    const context = {
        status,
        resolveOrigin: (requested: AnnouncementInput["origin"]) => (requested === undefined ? undefined : origin),
        announcement: tracker.planAnnouncement,
        saveAnnouncement: (state: PlanAnnouncement | undefined) => save(withPlanAnnouncement(current, state)),
    }
    try {
        if (tracker.provider === "github") {
            let published: number | undefined
            const result = runPublication(input, {
                ...context,
                adapter: githubPublication(tracker, server, tools, (planComment) => {
                    // Only the pending-to-published step pins: later edits keep the comment pinned.
                    if (tracker.planComment.state === "pending" && planComment.state === "published")
                        published = planComment.id
                    save({ ...(current as typeof tracker), planComment })
                }),
            })
            return {
                result,
                firstPublication:
                    published === undefined
                        ? undefined
                        : { server, repository: tracker.repository, commentId: published },
            }
        }
        const result = runPublication(input, {
            ...context,
            adapter: linearPublication(tracker, server, tools, (planDocument) =>
                save({ ...(current as typeof tracker), planDocument }),
            ),
        })
        return { result, firstPublication: undefined }
    } finally {
        await persist()
    }
}

export function registerTrackerPublication(pi: ExtensionAPI, tools: McpToolCatalog): void {
    const toolsApi = workflowTools(pi, "integrations")
    const [prepare, update, record, recover] = TrackerPublicationSchema.anyOf
    // Plan publications need no approval of their text; each tool says what it takes and returns.
    const operations = [
        [
            "prepare_tracker_publication",
            "prepare",
            prepare,
            "Publish an entity's plan from its complete current epic.md or plan.md. For an unpublished plan, saves pending state, then returns the create as `mutation`: run it at once and record it with record_tracker_publication. For a published plan, returns `reads-required` with the `lookups` to run for prepare_tracker_publication_update. A pending plan returns `recovery-required`. Never calls a provider.",
        ],
        [
            "prepare_tracker_publication_update",
            "prepareUpdate",
            update,
            "Update a published plan: takes the complete source, the reads its prepare asked for as `reads`, and a one-line `announcement.summary` of what changed. Returns the update as `mutation` (record it with record_tracker_publication, which returns the plan-update note), `unchanged`, or, when only a Task's finished parts changed, `parts-update` to run with nothing to record. Never calls a provider.",
        ],
        [
            "record_tracker_publication",
            "record",
            record,
            "Record a publication call's clear success: takes the call as `evidence` (tool, arguments, response). After a plan update, returns the plan-update note as `mutation`: run it and record it the same way. A recorded first GitHub publication also pins the plan comment through GitHub's API and reports `pin` as pinned, or failed with the reason (not retried).",
        ],
        [
            "recover_tracker_publication",
            "recover",
            recover,
            "Recover a pending or uncertain plan publication or plan-update note: takes the source and every comment page on GitHub, or the Linear parent read, every document page, and the full document reads it asks for. One match is recorded; no match returns the same create to run; several stop for the maintainer.",
        ],
    ] as const
    for (const [name, action, schema, description] of operations) {
        // Omit drops `additionalProperties: false`; keep it, so an input this tool doesn't take fails here, naming only
        // this tool's inputs, instead of in the check over every operation.
        const parameters = Type.Object(Type.Omit(schema, ["action"]).properties, { additionalProperties: false })
        const validator = compile(parameters)
        toolsApi.registerTool({
            name,
            label: name,
            description,
            parameters,
            async execute(_id, input, _signal, _onUpdate, ctx) {
                const result = await trackerPublication(
                    ctx.cwd,
                    parse(TrackerPublicationValidator, { ...parse(validator, input), action }),
                    tools,
                    { projectTrusted: ctx.isProjectTrusted() },
                )
                return { content: [{ type: "text", text: JSON.stringify(result) }], details: result }
            },
        })
    }
}
