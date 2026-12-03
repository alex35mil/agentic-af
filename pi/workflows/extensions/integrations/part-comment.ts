import { type McpToolCatalog, resolveMcpTool } from "../../../extensions/__lib/mcp.js"
import type { DeliverableStatus } from "../__lib/entity.js"
import type { ShippedPart } from "../__lib/parts.js"
import type { IntegrationRoles } from "./config.js"
import { hasLinearFoldLine, overviewText } from "./publication/projection.js"

// What the Task's issue says when a part ships. A part's `Part of` line doesn't show on a GitHub issue beyond a
// timeline mention, so each merged part posts a comment, and the published plan lists every finished part.

/** The comment a merged part posts on its Task's issue, or none when the Task has no tracker item to post on. */
export type PartComment =
    | { state: "post"; mutation: { tool: string; arguments: Record<string, unknown> } }
    | { state: "none"; reason: string }
    // The part is recorded either way: report the reason; the body can be posted once it's fixed.
    | { state: "unposted"; reason: string; body: string }

/**
 * The merged part's comment: its position, PR, and title, what it delivered (its result's Overview, when it has one),
 * and that the issue stays open until the Task is done.
 */
export function renderPartComment(position: number, part: ShippedPart, result: string | undefined): string {
    const overview = result === undefined ? undefined : overviewText(result)
    return [
        `**Part ${position} merged:** [#${part.pullRequest.number}](${part.pullRequest.url}) ${part.title}`,
        ...(overview ? [overview] : []),
        "The issue stays open until the Task is done.",
    ].join("\n\n")
}

/** The registered call that posts a merged part's comment on its Task's issue. */
export function partComment(
    roles: IntegrationRoles,
    status: DeliverableStatus,
    position: number,
    part: ShippedPart,
    result: string | undefined,
    tools: McpToolCatalog,
): PartComment {
    const tracker = roles.tracker
    if (tracker.state !== "on") return { state: "none", reason: "the tracker is off" }
    const record = status.tracker
    const body = renderPartComment(position, part, result)
    const post = (operation: string, args: Record<string, unknown>): PartComment => {
        const address = resolveMcpTool(tracker.config.mcpServer, operation, tools)
        switch (address.state) {
            case "available":
                return { state: "post", mutation: { tool: address.tool, arguments: { ...args, body } } }
            case "unavailable":
                return { state: "unposted", reason: address.reason, body }
        }
    }
    switch (record.provider) {
        case "local":
            return { state: "none", reason: "a local Task has no issue" }
        case "github":
            return post("add_issue_comment", {
                owner: record.repository.owner,
                repo: record.repository.repo,
                issue_number: record.external.issueNumber,
            })
        case "linear":
            switch (record.resource) {
                case "issue":
                    if (hasLinearFoldLine(body))
                        return {
                            state: "unposted",
                            reason: "the part's result Overview has a line starting with `>>>`, which Linear reads as a fold boundary",
                            body,
                        }
                    return post("save_comment", { issueId: record.external.issueId })
                case "project":
                    return { state: "none", reason: "a Linear Project isn't a Task's issue" }
            }
    }
}

/**
 * What a change to the Task's finished parts asks of its published plan: republish it, so its Parts section shows the
 * change, or nothing when no plan was ever published. A pending first publication republishes too; publication
 * recovers it first.
 */
export type PartsPlanStep = { state: "republish"; next: string } | { state: "none"; reason: string }

export function partsPlanStep(roles: IntegrationRoles, status: DeliverableStatus): PartsPlanStep {
    if (roles.tracker.state !== "on") return { state: "none", reason: "the tracker is off" }
    const record = status.tracker
    switch (record.provider) {
        case "local":
            return { state: "none", reason: "a local Task has no published plan" }
        case "github":
            return republishStep(record.planComment.state)
        case "linear":
            return republishStep(record.planDocument.state)
    }
}

function republishStep(publication: "unpublished" | "pending" | "published"): PartsPlanStep {
    switch (publication) {
        case "unpublished":
            return { state: "none", reason: "the Task's plan isn't published" }
        case "pending":
        case "published":
            return {
                state: "republish",
                next: "Republish plan.md with prepare_tracker_publication. When plan.md is unchanged, the update returns parts-update: run it, with no note.",
            }
    }
}
