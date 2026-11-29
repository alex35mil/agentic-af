import type { McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import type { TrackerConfig } from "./config.js"
import type { RecoveryReads } from "./plan-publication.js"
import type { TrackerRecord } from "./records.js"
import type { ProviderEvidence } from "./resource-id-operations.js"
import { githubPublication } from "./tracker-publication-github.js"
import { linearPublication } from "./tracker-publication-linear.js"

// Reads a tracker item's published plan from the same reads publication recovery uses. Restore rebuilds an
// entity's plan file from it, and routing reads it to tell a parent Task from an ordinary issue.

/**
 * The entity's published plan from the recovery reads, as source with the record marked published, or
 * `none` when there's no plan. Several plans, or reads that need more pages, refuse.
 */
export function restorePublishedPlan(
    tracker: TrackerConfig,
    record: TrackerRecord,
    title: string,
    pages: ProviderEvidence[],
    tools: McpToolCatalog,
): { state: "none" } | { state: "found"; source: string; tracker: TrackerRecord } {
    const server = tracker.mcpServer
    const noop = () => {
        throw new Error("plan restore never saves publication state")
    }
    // The tracker record with its plan published as found, and the restored source.
    const restore = <Q>(
        candidates: { published: Q; body: string }[] | RecoveryReads,
        source: (body: string) => string,
        published: (state: Q) => TrackerRecord,
    ) => {
        if (!Array.isArray(candidates))
            throw new Error(
                `read the remaining candidate documents first: ${candidates.lookups.map((call) => JSON.stringify(call.arguments)).join(", ")}`,
            )
        if (candidates.length > 1)
            throw new Error(
                `found ${candidates.length} published plans; restore needs at most one, so investigate with the maintainer`,
            )
        if (candidates.length === 0) return { state: "none" as const }
        return {
            state: "found" as const,
            source: source(candidates[0].body),
            tracker: published(candidates[0].published),
        }
    }
    if (record.provider === "github") {
        const adapter = githubPublication(record, server, tools, noop)
        return restore(
            adapter.restoreCandidates(pages),
            (body) => adapter.restore(body, title),
            (planComment) => ({ ...record, planComment }),
        )
    }
    const adapter = linearPublication(record, server, tools, noop)
    return restore(
        adapter.restoreCandidates(pages),
        (body) => adapter.restore(body, title),
        (planDocument) => ({ ...record, planDocument }),
    )
}

/** The first reads that find a tracker item's published plan: its first comment page, or its document listing. */
export function publishedPlanLookups(record: TrackerRecord, server: string, tools: McpToolCatalog) {
    const noop = () => {
        throw new Error("plan lookups never save publication state")
    }
    return record.provider === "github"
        ? githubPublication(record, server, tools, noop).recoveryLookups()
        : linearPublication(record, server, tools, noop).recoveryLookups()
}
