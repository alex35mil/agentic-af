import type { Static } from "typebox"

import { mcpResponsePayload, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import type { GitHubTracker } from "../integrations/config.js"
import { requireProviderCall } from "../integrations/provider-evidence.js"
import type { EvidenceSchema } from "../integrations/resource-ids/tool.js"

// The create that made a start's tracker item: what marks it as new work, not an adoption. `start_task` and
// `start_epic` both take it as `reads.created` and check it the same way: the registered create for this very item.

/** The item a create must have made. */
export type CreatedItem =
    | { provider: "github"; tracker: GitHubTracker; issueNumber: number }
    | { provider: "linear"; operation: "save_issue" | "save_project"; ids: string[] }

/**
 * Checks that `created` is the registered create of this item: GitHub `issue_write` `create` naming the issue, or a
 * Linear `save_issue` or `save_project` without an `id` (which would make it an update) whose response is the item.
 * Throws when it isn't.
 */
export function createdTrackerItem(
    server: string,
    created: Static<typeof EvidenceSchema>,
    item: CreatedItem,
    tools: McpToolCatalog,
): void {
    switch (item.provider) {
        case "github": {
            requireProviderCall(
                created,
                { server, operation: "issue_write", expected: { method: "create", ...item.tracker.repository } },
                tools,
                "create",
            )
            const response = mcpResponsePayload(created.response)
            const url =
                typeof response.url === "string"
                    ? response.url
                    : typeof response.html_url === "string"
                      ? response.html_url
                      : ""
            const made = typeof response.number === "number" ? response.number : Number(url.split("/").pop())
            if (made !== item.issueNumber)
                throw new Error(`the create evidence made a different issue than #${item.issueNumber}`)
            return
        }
        case "linear": {
            requireProviderCall(created, { server, operation: item.operation, expected: {} }, tools, "create")
            const noun = item.operation === "save_project" ? "Project" : "issue"
            if (created.arguments.id !== undefined)
                throw new Error(`the create evidence updates a ${noun} instead of creating one`)
            const response = mcpResponsePayload(created.response)
            const made = [response.uuid, response.id, response.identifier].filter(
                (value): value is string => typeof value === "string",
            )
            if (!made.some((value) => item.ids.includes(value)))
                throw new Error(`the create evidence made a different ${noun}`)
            return
        }
    }
}
