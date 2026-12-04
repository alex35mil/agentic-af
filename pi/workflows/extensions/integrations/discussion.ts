import {
    isMcpRecord,
    mcpResponsePayload,
    mcpResponseValue,
    type McpToolCatalog,
} from "../../../extensions/__lib/mcp.js"
import { requireProviderCall } from "./provider-evidence.js"
import type { ProviderEvidence } from "./resource-ids/operations.js"

// A tracker item's discussion: every comment, from complete pages. GitHub pages are numbered (`get_comments` with
// `page` and `perPage`; a short or empty page is the last); Linear pages follow cursors (`list_comments`, until
// `hasNextPage` is false). Plan publication, its recovery, and a Task's start read discussions through here.

/** The next comment page to read, or the complete pages. */
export type DiscussionPages =
    | { state: "complete"; comments: Record<string, unknown>[] }
    | { state: "readRequired"; read: { server: string; operation: string; arguments: Record<string, unknown> } }

export const GITHUB_COMMENT_PAGE_SIZE = 100
export const LINEAR_COMMENT_PAGE_SIZE = 250

/**
 * A GitHub issue's comments from its `get_comments` pages, in order. GitHub serves page 1 when `page` is left out, so
 * only the first read may omit it. With `next`, a short-of-complete set asks for the next page instead of failing.
 */
export function githubComments(
    server: string,
    address: { owner: string; repo: string; issue_number: number },
    pages: readonly ProviderEvidence[],
    tools: McpToolCatalog,
    options: { next?: boolean } = {},
): DiscussionPages {
    const first = { method: "get_comments", ...address, page: 1, perPage: GITHUB_COMMENT_PAGE_SIZE }
    const hint = `run the returned lookups as given (${JSON.stringify(first)}), then the next page until a short or empty one`
    const request = (page: number, perPage: number) => ({
        state: "readRequired" as const,
        read: { server, operation: "issue_read", arguments: { ...first, page, perPage } },
    })
    if (pages.length === 0) {
        if (options.next) return request(1, GITHUB_COMMENT_PAGE_SIZE)
        throw new Error(`comment reads are missing; ${hint}`)
    }
    const perPage = pages[0].arguments.perPage
    if (typeof perPage !== "number" || !Number.isInteger(perPage) || perPage < 1 || perPage > 100)
        throw new Error(`comment reads require explicit perPage between 1 and 100; ${hint}`)
    const all: Record<string, unknown>[] = []
    for (const [index, evidence] of pages.entries()) {
        const page = index === 0 && evidence.arguments.page === undefined ? {} : { page: index + 1 }
        requireProviderCall(
            evidence,
            { server, operation: "issue_read", expected: { method: "get_comments", ...address, ...page, perPage } },
            tools,
            "comment",
        )
        const response = mcpResponseValue(evidence.response)
        if (!Array.isArray(response) || response.length > perPage || !response.every(isMcpRecord))
            throw new Error("comment reads require native comment-array pages")
        const last = index === pages.length - 1
        if (!last && response.length !== perPage)
            throw new Error(`comment pagination is inconsistent: only the last page may be short; ${hint}`)
        if (last && response.length === perPage) {
            if (options.next) return request(index + 2, perPage)
            throw new Error(`comment pagination is incomplete; include a terminal short or empty page; ${hint}`)
        }
        all.push(...response)
    }
    return { state: "complete", comments: all }
}

/**
 * A Linear issue's or Project's comments from its `list_comments` cursor pages, in order. With `next`, a set that
 * still has a next page asks for it instead of failing.
 */
export function linearComments(
    server: string,
    parent: { issueId: string } | { projectId: string },
    pages: readonly ProviderEvidence[],
    tools: McpToolCatalog,
    options: { next?: boolean } = {},
): DiscussionPages {
    const listing = { ...parent, limit: LINEAR_COMMENT_PAGE_SIZE }
    const request = (cursor: string | undefined) => ({
        state: "readRequired" as const,
        read: { server, operation: "list_comments", arguments: { ...listing, ...(cursor ? { cursor } : {}) } },
    })
    if (pages.length === 0) {
        if (options.next) return request(undefined)
        throw new Error(
            "comment reads are missing: run list_comments, then follow its cursor until hasNextPage is false",
        )
    }
    const all: Record<string, unknown>[] = []
    let cursor: string | undefined
    const seen = new Set<string>()
    for (const [index, page] of pages.entries()) {
        requireProviderCall(
            page,
            { server, operation: "list_comments", expected: { ...listing, cursor } },
            tools,
            "comment",
        )
        const response = mcpResponsePayload(page.response)
        if (
            !Array.isArray(response.comments) ||
            !response.comments.every(isMcpRecord) ||
            typeof response.hasNextPage !== "boolean"
        )
            throw new Error("comment reads require native comment pages and explicit completion facts")
        all.push(...response.comments)
        const last = index === pages.length - 1
        if (!last && !response.hasNextPage)
            throw new Error("comment reads must follow cursors until hasNextPage is false, and stop there")
        if (response.hasNextPage) {
            if (typeof response.cursor !== "string" || !response.cursor || seen.has(response.cursor))
                throw new Error("comment reads require an advancing native cursor")
            cursor = response.cursor
            seen.add(cursor)
            if (last) {
                if (options.next) return request(cursor)
                throw new Error("comment reads must follow cursors until hasNextPage is false, and stop there")
            }
        }
    }
    return { state: "complete", comments: all }
}

/** A discussion comment as the agent reads it at intake: its author's login or name, and its body. */
export interface DiscussionComment {
    author?: string
    body: string
}

/** The comments' authors and bodies, for intake; none while pages are still to be read. */
export function discussionFacts(pages: DiscussionPages): DiscussionComment[] {
    if (pages.state !== "complete") return []
    return pages.comments.map((comment) => {
        const user = comment.user ?? comment.author
        const author =
            user && typeof user === "object"
                ? ((user as Record<string, unknown>).login ?? (user as Record<string, unknown>).name)
                : undefined
        return {
            ...(typeof author === "string" ? { author } : {}),
            body: typeof comment.body === "string" ? comment.body : "",
        }
    })
}

/** The complete comments, or the reads' failure when a caller needs every page. */
export function completeComments(pages: DiscussionPages): Record<string, unknown>[] {
    switch (pages.state) {
        case "complete":
            return pages.comments
        case "readRequired":
            throw new Error(`comment reads are incomplete: run ${JSON.stringify(pages.read.arguments)}`)
    }
}
