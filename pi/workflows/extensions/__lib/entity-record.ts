import * as path from "node:path"

import { type Static, Type } from "typebox"

import {
    type WorkflowEntityFacts,
    type WorkflowEntityShape,
    type WorkflowEntityView,
    type TrackerItemId,
    type PullRequestView,
    type Relations,
    relations,
    type TrackerItem,
} from "../../../extensions/__lib/agent.js"
import { compile, describeErrors } from "../../../extensions/__lib/schema.js"
import { DeliverableKindSchema, PROJECT_LOCAL_ROOT, trackerReferenceLabel } from "./domain.js"
import { AcceptedPlanSchema } from "./plan-tasks.js"
import { CurrentPartSchema, type ShippedPart } from "./parts.js"
import { LinearIdentifierSchema, ForgeRecordSchema, trackerReference } from "../integrations/records.js"
import { PlanAnnouncementSchema } from "../integrations/publication/plan-announcement.js"
import { PlanCommentSchema } from "../integrations/publication/plan-comment.js"
import { PlanDocumentSchema } from "../integrations/publication/plan-document.js"
import { ResourceIdsSchema } from "../integrations/resource-ids/resource-ids.js"

// An entity as piton's daemon keeps it: its relations (item, title, branch contract, parent, children, pull requests)
// as typed relations, and the rest of the workflow's state as one value the daemon stores without reading inside it.
// This module is the one mapping between that record and the `EntityStatus` every tool matches on (`entity.ts`).

const OneLineSchema = Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" })
const TimestampSchema = Type.String({ pattern: "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[^\\r\\n]+$" })

// What a tracker item keeps beyond its identity: its plan publication's state, and for a Linear Project its creation
// time, which names the Epic's directory. A local Task has only its creation time.
const TrackerStateSchema = Type.Union([
    Type.Object(
        {
            provider: Type.Literal("github"),
            planComment: PlanCommentSchema,
            planAnnouncement: Type.Optional(PlanAnnouncementSchema),
        },
        { additionalProperties: false },
    ),
    Type.Object(
        {
            provider: Type.Literal("linear"),
            resource: Type.Literal("project"),
            createdAt: TimestampSchema,
            planDocument: PlanDocumentSchema,
            planAnnouncement: Type.Optional(PlanAnnouncementSchema),
        },
        { additionalProperties: false },
    ),
    Type.Object(
        {
            provider: Type.Literal("linear"),
            resource: Type.Literal("issue"),
            identifier: LinearIdentifierSchema,
            planDocument: PlanDocumentSchema,
            planAnnouncement: Type.Optional(PlanAnnouncementSchema),
        },
        { additionalProperties: false },
    ),
    Type.Object({ provider: Type.Literal("local"), createdAt: TimestampSchema }, { additionalProperties: false }),
])

const common = {
    slug: OneLineSchema,
    tracker: TrackerStateSchema,
    resourceIds: Type.Array(ResourceIdsSchema),
}
const design = { design: Type.Optional(Type.String({ pattern: "^[0-9a-f]{64}$" })) }
const parentState = { umbrellaForge: Type.Optional(ForgeRecordSchema) }

/** The workflow state the daemon stores for a started entity, per kind: everything its relations don't hold. */
export const WorkflowRecordSchema = Type.Union([
    Type.Object(
        {
            entity: Type.Literal("epic"),
            ...common,
            ...parentState,
            accepted: Type.Optional(AcceptedPlanSchema),
            convertedFrom: Type.Optional(
                Type.Object(
                    { issueId: OneLineSchema, identifier: LinearIdentifierSchema },
                    { additionalProperties: false },
                ),
            ),
        },
        { additionalProperties: false },
    ),
    Type.Object(
        {
            entity: Type.Literal("task"),
            ...common,
            kind: DeliverableKindSchema,
            ...design,
            branchSource: Type.Union([Type.Literal("generated"), Type.Literal("tracker")]),
            forge: Type.Optional(ForgeRecordSchema),
            // A Task that ships in parts: the current part, and each finished part's branch and outcome, in order. The
            // part PRs hold the rest (number, URL, title); the outcome stays here, since a PR's kept state follows the
            // forge.
            parts: Type.Optional(
                Type.Object(
                    {
                        current: CurrentPartSchema,
                        finished: Type.Array(
                            Type.Object(
                                {
                                    branch: OneLineSchema,
                                    outcome: Type.Enum(["merged", "dropped"], { type: "string" }),
                                },
                                { additionalProperties: false },
                            ),
                        ),
                    },
                    { additionalProperties: false },
                ),
            ),
        },
        { additionalProperties: false },
    ),
    Type.Object(
        {
            entity: Type.Literal("parentTask"),
            ...common,
            kind: DeliverableKindSchema,
            ...design,
            ...parentState,
            accepted: AcceptedPlanSchema,
        },
        { additionalProperties: false },
    ),
])
export const WorkflowRecordValidator = compile(WorkflowRecordSchema)
export type WorkflowRecord = Static<typeof WorkflowRecordSchema>

/** An entity directory relative to the source's `.piton/.local/`, as the daemon names it. */
export function localDirectory(directory: string): string {
    const resolved = path.resolve(directory)
    const marker = `${path.sep}${path.join(...PROJECT_LOCAL_ROOT.split("/"))}${path.sep}`
    const at = resolved.lastIndexOf(marker)
    if (at < 0) throw new Error(`not an entity directory under ${PROJECT_LOCAL_ROOT}: ${directory}`)
    return resolved.slice(at + marker.length)
}

/** A tracker item's stable ID, as the daemon keys items. */
export function githubItemId(repository: { owner: string; repo: string }, number: number): TrackerItemId {
    return `github:${repository.owner.toLowerCase()}/${repository.repo.toLowerCase()}#${number}`
}
export const linearIssueId = (uuid: string): TrackerItemId => `linear:issue:${uuid}`
export const linearProjectId = (uuid: string): TrackerItemId => `linear:project:${uuid}`

/** The parts of a stable ID: a GitHub issue, a Linear issue, or a Linear Project. */
export type ParsedItemId =
    | { provider: "github"; owner: string; repo: string; number: number }
    | { provider: "linear"; resource: "issue" | "project"; id: string }

export function parseItemId(id: TrackerItemId): ParsedItemId {
    const github = /^github:([^/#\s]+)\/([^/#\s]+)#([1-9][0-9]*)$/.exec(id)
    if (github) return { provider: "github", owner: github[1], repo: github[2], number: Number(github[3]) }
    const linear = /^linear:(issue|project):(\S+)$/.exec(id)
    if (linear) return { provider: "linear", resource: linear[1] as "issue" | "project", id: linear[2] }
    throw new Error(`${JSON.stringify(id)} isn't a tracker item ID`)
}

/** The daemon's view of a started entity, with its workflow state checked against the schema. */
export interface StartedView {
    view: Extract<WorkflowEntityView, { state: "started" }>
    workflow: WorkflowRecord
    revision: number
}

/** Checks a view is a started entity's and its workflow state is this package's. */
export function startedView(view: WorkflowEntityView, directory: string): StartedView {
    switch (view.state) {
        case "planned":
            throw new Error(`${directory} is planned by its parent but not started`)
        case "started":
            if (!WorkflowRecordValidator.check(view.workflow)) {
                const details = describeErrors(WorkflowRecordValidator.errors(view.workflow)).join("; ")
                throw new Error(`invalid entity workflow state for ${directory}: ${details}`)
            }
            return { view, workflow: view.workflow, revision: view.revision }
    }
}

/** What a write to the daemon sends: the entity's relations and its workflow state. */
export interface EntityWrite {
    owner: WorkflowEntityFacts["owner"]
    shape: WorkflowEntityShape
    parent?: TrackerItemId
    workflow: WorkflowRecord
}

/** The relations client for the entities under `directory`'s source checkout. */
export function entityRelations(directory: string): Relations {
    return relations(sourceOf(directory), "workflow tools")
}

/** The checkout whose `.piton/.local/` holds `directory`. */
export function sourceOf(directory: string): string {
    const resolved = path.resolve(directory)
    const marker = `${path.sep}${path.join(...PROJECT_LOCAL_ROOT.split("/"))}`
    const at = resolved.lastIndexOf(`${marker}${path.sep}`)
    if (at >= 0) return resolved.slice(0, at)
    if (resolved.endsWith(marker)) return resolved.slice(0, -marker.length)
    return resolved
}

/** A finished part, from its PR and what the parts record keeps for it. */
export function shippedPart(
    pull: PullRequestView,
    finished: { branch: string; outcome: ShippedPart["outcome"] },
): ShippedPart {
    if (!pull.part) throw new Error(`pull request #${pull.number} isn't a part`)
    return {
        branch: finished.branch,
        title: pull.part.title,
        pullRequest: { number: pull.number, url: pull.url },
        outcome: finished.outcome,
    }
}

/** A tracker item's facts, for the daemon. */
export function trackerItemFacts(
    id: TrackerItemId,
    title: string,
    reference: string | undefined,
    url?: string,
): TrackerItem {
    return { id, title, ...(reference ? { reference } : {}), ...(url ? { url } : {}) }
}

export { trackerReference, trackerReferenceLabel }
