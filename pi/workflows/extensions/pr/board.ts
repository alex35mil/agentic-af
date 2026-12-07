import { type Static, Type } from "typebox"

import { mcpResponsePayload, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import type { Read, ReadRequired, Step } from "../__lib/steps.js"
import { incomingPullRequestContext } from "../integrations/forge/github/incoming-pr-context.js"
import { incomingProjectContext } from "../integrations/forge/github/incoming-pr-project.js"
import type { ProviderEvidence } from "../integrations/resource-ids/operations.js"
import { EvidenceSchema } from "../integrations/resource-ids/tool.js"

// An incoming PR's GitHub Project board, as steps: the reads a board decision needs, gathered in rounds, and the write
// the incoming Project planner returns for them. `start_pr_review` uses it for the review start (add when missing, then
// In Review) and `ship_incoming_pr` for Done. It calls no provider.

export const BoardReadsSchema = Type.Object(
    {
        /** Every page of the board's PR items, filtered to the repository. */
        membership: Type.Optional(Type.Array(EvidenceSchema)),
        /** Every page of the board's fields, for the Status field's ID. */
        fields: Type.Optional(Type.Array(EvidenceSchema)),
        /** The Status field's own read. */
        statusField: Type.Optional(EvidenceSchema),
        /** The PR item's read, with Status. */
        item: Type.Optional(EvidenceSchema),
        /** The add that put the PR on the board, when this step added it. */
        added: Type.Optional(EvidenceSchema),
    },
    { additionalProperties: false },
)
export type BoardReads = Static<typeof BoardReadsSchema>
export type BoardReadKey = "membership" | "fields" | "statusField" | "item" | "added"

/** Where the board stands for an action: reads still to run, the write to run (if any), or a blocker. */
export type BoardStep =
    | ReadRequired<BoardReadKey>
    | { state: "write"; next: Step[]; status: string }
    | { state: "settled"; status: string | null; item: ProviderEvidence; statusField: ProviderEvidence }
    | { state: "blocked"; reason: string }
    | { state: "none" }

type Action = "review" | "shipping"

export function boardStep(
    cwd: string,
    reference: string,
    pullRequest: ProviderEvidence,
    reads: BoardReads,
    action: Action,
    tools: McpToolCatalog,
): BoardStep {
    // Reads accumulate: the second round builds on the first, so they come together.
    const later = (["statusField", "item", "added"] as const).filter((key) => reads[key] !== undefined)
    const missing = (["membership", "fields"] as const).filter((key) => reads[key] === undefined)
    if (later.length && missing.length)
        throw new Error(
            `board reads ${later.join(", ")} need the earlier round's ${missing.join(", ")} too: pass every read so far`,
        )
    const context = incomingPullRequestContext(cwd, reference, tools)
    const board = context.project
    if (board.state !== "enabled") return { state: "none" }
    if (board.lookup.state === "unavailable") return { state: "blocked", reason: board.lookup.reason }
    const lookup = board.lookup
    const projectArgs = {
        owner: board.project.owner,
        owner_type: board.project.ownerType,
        project_number: board.project.number,
    }

    // Round 1: membership and the field list, every page.
    const round1: Read<BoardReadKey>[] = []
    const membershipNext = nextPage(reads.membership ?? [], { ...lookup.arguments })
    if (membershipNext) round1.push({ tool: lookup.tool, arguments: membershipNext, as: "membership", list: true })
    const fieldsNext = nextPage(reads.fields ?? [], { method: "list_project_fields", ...projectArgs, per_page: 50 })
    if (fieldsNext) round1.push({ tool: lookup.tool, arguments: fieldsNext, as: "fields", list: true })
    if (round1.length) return { state: "readRequired", reads: round1 }

    // Round 2: the Status field's own read, and the PR item's read when it's on the board.
    const statusId = fieldId(reads.fields!, board.status.field)
    const projectsGet = lookup.tool.replace(/projects_list$/, "projects_get")
    const onBoard = itemId(reads.membership!, pullRequest)
    const round2: Read<BoardReadKey>[] = []
    if (!reads.statusField)
        round2.push({
            tool: projectsGet,
            arguments: { method: "get_project_field", ...projectArgs, field_id: statusId },
            as: "statusField",
        })
    const id = onBoard ?? addedItemId(reads.added)
    if (id !== undefined && !reads.item)
        round2.push({
            tool: projectsGet,
            arguments: { method: "get_project_item", ...projectArgs, item_id: id, field_names: [board.status.field] },
            as: "item",
        })
    if (round2.length) return { state: "readRequired", reads: round2 }

    const membership =
        id === undefined
            ? { state: "absent" as const, lookup: reads.membership! }
            : reads.added && onBoard === undefined
              ? { state: "added" as const, evidence: reads.item!, creation: reads.added }
              : { state: "present" as const, evidence: reads.item! }
    const planned = incomingProjectContext(
        cwd,
        {
            operation: "incomingPullRequestProject",
            reference,
            evidence: pullRequest,
            fieldEvidence: reads.statusField!,
            membership,
            action,
        },
        tools,
    ).projectAction
    switch (planned.state) {
        case "blocked":
            return { state: "blocked", reason: planned.reason }
        case "unchanged":
            return { state: "settled", status: planned.status, item: reads.item!, statusField: reads.statusField! }
        case "mutation-needed":
            return { state: "write", next: [planned.mutation], status: planned.desiredStatus }
    }
}

/** The next page's arguments, or none when the pages read are complete (GitHub's `pageInfo.nextCursor`). */
function nextPage(pages: ProviderEvidence[], first: Record<string, unknown>): Record<string, unknown> | undefined {
    if (pages.length === 0) return first
    const info = mcpResponsePayload(pages.at(-1)!.response).pageInfo as Record<string, unknown> | undefined
    if (info?.hasNextPage === true && typeof info.nextCursor === "string") return { ...first, after: info.nextCursor }
    return undefined
}

function fieldId(pages: ProviderEvidence[], name: string): number {
    for (const page of pages) {
        const fields = mcpResponsePayload(page.response).fields
        for (const field of Array.isArray(fields) ? fields : []) {
            const entry = field as Record<string, unknown>
            if (entry.name === name && typeof entry.id === "number") return entry.id
        }
    }
    throw new Error(`The Project has no ${name} field`)
}

/** The PR's numeric item ID from the membership pages, when it's on the board. */
function itemId(pages: ProviderEvidence[], pullRequest: ProviderEvidence): number | undefined {
    const pr = mcpResponsePayload(pullRequest.response)
    for (const page of pages) {
        const items = mcpResponsePayload(page.response).items
        for (const item of Array.isArray(items) ? items : []) {
            const entry = item as Record<string, unknown>
            const content = entry.content as Record<string, unknown> | undefined
            if (entry.content_type === "PullRequest" && content?.number === pr.number && typeof entry.id === "number")
                return entry.id
        }
    }
    return undefined
}

/** The numeric item ID the add returned: its `item_id`, since its `id` is the GraphQL node ID. */
function addedItemId(added: ProviderEvidence | undefined): number | undefined {
    if (!added) return undefined
    const id = mcpResponsePayload(added.response).item_id
    return typeof id === "number" ? id : undefined
}
