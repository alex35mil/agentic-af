import type { GitHubForge, TrackerConfig } from "../../config.js"
import { githubApi, type GitHubApiOptions } from "../../github/api.js"
import { registeredCredentialEnvironment } from "../../mcp.js"
import { hasPartOfLine } from "../../publication/projection.js"
import type { TrackerRecord } from "../../records.js"
import { linearClientFor } from "../../linear/client.js"
import { partOfReference } from "./issue-link.js"

// A Task's parts, from what's shared: the PRs that name the Task's issue as `Part of` it. On GitHub that's a
// cross-reference on the issue's timeline from a PR whose body has the exact rendered line; on Linear, a GitHub PR
// attachment whose link doesn't close the issue. Titles and branch names never decide.

/** A part PR as the forge has it. */
export interface PartPullRequest {
    number: number
    url: string
    title: string
    head: string
    base: string
    state: "open" | "merged" | "closed"
    /** When it merged or closed; ordering for finished parts. */
    closedAt?: string
}

interface TimelinePage {
    repository: {
        issue: {
            timelineItems: {
                nodes: Array<{
                    source?: {
                        __typename: string
                        number?: number
                        url?: string
                        title?: string
                        body?: string
                        state?: "OPEN" | "CLOSED" | "MERGED"
                        headRefName?: string
                        baseRefName?: string
                        mergedAt?: string | null
                        closedAt?: string | null
                        repository?: { nameWithOwner: string }
                    }
                }>
                pageInfo: { hasNextPage: boolean; endCursor: string | null }
            }
        } | null
    }
}

const STATES = { OPEN: "open", MERGED: "merged", CLOSED: "closed" } as const

/** Every part PR of a Task's issue, read from the tracker's native link. Read-only. */
export async function readTaskPartPullRequests(
    cwd: string,
    tracker: TrackerConfig,
    record: TrackerRecord,
    forge: GitHubForge,
    options: GitHubApiOptions,
): Promise<PartPullRequest[]> {
    const reference = partOfReference(record, forge.repository)
    if (reference === undefined) return []
    switch (record.provider) {
        case "github":
            return githubParts(cwd, forge, record, reference, options)
        case "linear":
            if (tracker.provider !== "linear") throw new Error("the Task's Linear issue needs the Linear tracker")
            if (record.resource !== "issue") return []
            return linearParts(cwd, tracker.mcpServer, forge, record.external.issueId, options)
    }
}

async function githubParts(
    cwd: string,
    forge: GitHubForge,
    record: Extract<TrackerRecord, { provider: "github" }>,
    reference: string,
    options: GitHubApiOptions,
): Promise<PartPullRequest[]> {
    const { graphql } = githubApi(cwd, forge.mcpServer, options)
    const forgeName = `${forge.repository.owner}/${forge.repository.repo}`.toLowerCase()
    const parts: PartPullRequest[] = []
    let after: string | null = null
    do {
        const data: TimelinePage = await graphql<TimelinePage>(
            `
                query ($owner: String!, $repo: String!, $issue: Int!, $after: String) {
                    repository(owner: $owner, name: $repo) {
                        issue(number: $issue) {
                            timelineItems(first: 100, after: $after, itemTypes: [CROSS_REFERENCED_EVENT]) {
                                nodes {
                                    ... on CrossReferencedEvent {
                                        source {
                                            __typename
                                            ... on PullRequest {
                                                number
                                                url
                                                title
                                                body
                                                state
                                                headRefName
                                                baseRefName
                                                mergedAt
                                                closedAt
                                                repository {
                                                    nameWithOwner
                                                }
                                            }
                                        }
                                    }
                                }
                                pageInfo {
                                    hasNextPage
                                    endCursor
                                }
                            }
                        }
                    }
                }
            `,
            { ...record.repository, issue: record.external.issueNumber, after },
        )
        const timeline = data.repository.issue?.timelineItems
        if (!timeline) throw new Error(`issue #${record.external.issueNumber} doesn't exist in the tracker repository`)
        for (const { source } of timeline.nodes) {
            if (source?.__typename !== "PullRequest") continue
            if (source.repository?.nameWithOwner.toLowerCase() !== forgeName) continue
            if (!hasPartOfLine(source.body ?? "", reference)) continue
            parts.push(pullRequest(source))
        }
        after = timeline.pageInfo.hasNextPage ? timeline.pageInfo.endCursor : null
    } while (after)
    // A PR that references the issue twice shows up twice on the timeline.
    return [...new Map(parts.map((part) => [part.number, part])).values()]
}

function pullRequest(
    source: NonNullable<TimelinePage["repository"]["issue"]>["timelineItems"]["nodes"][number]["source"],
) {
    if (!source?.number || !source.url || !source.title || !source.state || !source.headRefName || !source.baseRefName)
        throw new Error("GitHub returned a part PR without its number, URL, title, state, head, or base")
    const closedAt = source.mergedAt ?? source.closedAt ?? undefined
    return {
        number: source.number,
        url: source.url,
        title: source.title,
        head: source.headRefName,
        base: source.baseRefName,
        state: STATES[source.state],
        ...(closedAt ? { closedAt } : {}),
    }
}

interface LinearAttachmentsPage {
    issue: {
        attachments: {
            nodes: Array<{ url: string; sourceType?: string | null; metadata?: Record<string, unknown> | null }>
            pageInfo: { hasNextPage: boolean; endCursor: string | null }
        }
    } | null
}

/**
 * Linear records each GitHub PR linked to an issue as an attachment whose metadata says how it's linked: `closes` for
 * a closing magic word or a branch name alone, `contributes` for `Part of`. Only `contributes` links are parts.
 */
async function linearParts(
    cwd: string,
    mcpServer: string,
    forge: GitHubForge,
    issueId: string,
    options: GitHubApiOptions,
): Promise<PartPullRequest[]> {
    const credential = registeredCredentialEnvironment(cwd, mcpServer, "linear", options.projectTrusted)
    const client = linearClientFor(credential, options)
    const prefix = `https://github.com/${forge.repository.owner}/${forge.repository.repo}/pull/`.toLowerCase()
    const parts: PartPullRequest[] = []
    let after: string | null = null
    do {
        const data = (await client.graphql(
            `query ($id: String!, $after: String) {
                issue(id: $id) { attachments(first: 100, after: $after) { nodes { url sourceType metadata } pageInfo { hasNextPage endCursor } } }
            }`,
            { id: issueId, after },
        )) as unknown as LinearAttachmentsPage
        const page = data.issue?.attachments
        if (!page) throw new Error(`the Linear issue ${issueId} doesn't exist`)
        for (const node of page.nodes) {
            if (!node.url.toLowerCase().startsWith(prefix)) continue
            const metadata = node.metadata ?? {}
            if (metadata.linkKind !== "contributes") continue
            parts.push(linearPullRequest(node.url, metadata))
        }
        after = page.pageInfo.hasNextPage ? page.pageInfo.endCursor : null
    } while (after)
    return parts
}

function linearPullRequest(url: string, metadata: Record<string, unknown>): PartPullRequest {
    const string = (key: string) => {
        const value = metadata[key]
        if (typeof value !== "string" || !value) throw new Error(`Linear's attachment for ${url} has no ${key}`)
        return value
    }
    const number = metadata.number
    if (typeof number !== "number" || !Number.isSafeInteger(number) || number < 1)
        throw new Error(`Linear's attachment for ${url} has no PR number`)
    const status = string("status")
    if (status !== "open" && status !== "merged" && status !== "closed")
        throw new Error(`Linear's attachment for ${url} has an unknown PR status ${JSON.stringify(status)}`)
    const state = status
    const closedAt = (state === "merged" ? metadata.mergedAt : metadata.closedAt) as string | null | undefined
    return {
        number,
        url,
        title: string("title"),
        head: string("branch"),
        base: string("targetBranch"),
        state,
        ...(closedAt ? { closedAt } : {}),
    }
}
