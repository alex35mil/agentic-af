import { type EntityStatus, requireDelivery } from "../../../__lib/entity.js"
import * as project from "../../../../../extensions/__lib/project.js"
import * as Git from "../../../../../extensions/__lib/git.js"
import { loadIntegrationRoles } from "../../config.js"
import { githubApi, type GitHubApiOptions } from "../../github/api.js"
import { closingIssueNumber } from "./issue-link.js"

export interface PullRequestCandidate {
    number: number
    url: string
    state: "open" | "closed" | "merged"
}

export interface RejectedCandidate {
    pullRequest: PullRequestCandidate
    mismatches: string[]
}

/** Where a PR was opened: what the PR intent saves, and what a PR read shows. */
export interface PullRequestDelivery {
    repository: { owner: string; repo: string }
    head: string
    target: string
}

/** The fields a PR match reads, from a REST PR (`pull_request_read`, `list_pull_requests`) or a GraphQL node. */
export interface PullRequestShape {
    headRepository: string | undefined
    baseRepository: string | undefined
    head: string
    base: string
    /** Absent when the read leaves it out; a match that checks the commit then fails. */
    headCommit: string | undefined
}

/**
 * Every rule a PR breaks for the intent: the saved repository as both head and base repository, the saved head and
 * target branches, and, when `headCommit` is given, that commit as the PR's head. Recording leaves the commit out (a
 * recorded PR's head moves with every push); finding a lost create checks it. Empty when the PR matches.
 */
export function pullRequestMismatches(
    intent: PullRequestDelivery,
    pullRequest: PullRequestShape,
    headCommit?: string,
): string[] {
    const repository = `${intent.repository.owner}/${intent.repository.repo}`.toLowerCase()
    return [
        pullRequest.headRepository?.toLowerCase() !== repository && "head repository",
        pullRequest.baseRepository?.toLowerCase() !== repository && "base repository",
        pullRequest.head !== intent.head && "head",
        pullRequest.base !== intent.target && "base",
        headCommit !== undefined && pullRequest.headCommit?.toLowerCase() !== headCommit.toLowerCase() && "head commit",
    ].filter((mismatch): mismatch is string => typeof mismatch === "string")
}

/** A REST PR's match fields; throws on a response that lacks them. */
export function restPullRequestShape(response: Record<string, unknown>): PullRequestShape {
    const field = (value: unknown, label: string): Record<string, unknown> => {
        if (typeof value !== "object" || value === null || Array.isArray(value)) throw new Error(`PR lacks ${label}`)
        return value as Record<string, unknown>
    }
    const name = (value: unknown, label: string): string => {
        if (typeof value !== "string" || !value) throw new Error(`PR lacks ${label}`)
        return value
    }
    const head = field(response.head, "its head")
    const base = field(response.base, "its base")
    const repo = (side: Record<string, unknown>) =>
        side.repo === null ? undefined : name(field(side.repo, "a repository").full_name, "a repository name")
    return {
        headRepository: repo(head),
        baseRepository: repo(base),
        head: name(head.ref, "its head ref"),
        base: name(base.ref, "its base ref"),
        headCommit: typeof head.sha === "string" && head.sha ? head.sha : undefined,
    }
}

export type PullRequestSearch =
    | {
          state: "found"
          source: "linked" | "head-base"
          pullRequest: PullRequestCandidate
          rejected: RejectedCandidate[]
      }
    | { state: "ambiguous"; matches: PullRequestCandidate[]; rejected: RejectedCandidate[] }
    | { state: "none"; rejected: RejectedCandidate[] }

/**
 * What complete `list_pull_requests` pages for the intent's head and target say about its create. Only an empty list
 * proves the create never ran: any PR on that head and target, matching or not, may be it.
 */
export type PullRequestListing =
    | { state: "absent" }
    | { state: "found"; pullRequest: PullRequestCandidate }
    | { state: "conflict"; pullRequests: (PullRequestCandidate & { mismatches: string[] })[] }

/**
 * Decides from complete list pages (REST PRs, as `list_pull_requests` returns them) whether the intent's PR exists:
 * `found` for exactly one open PR that matches every rule, the head commit included; `absent` for no PR at all.
 */
export function pullRequestListing(
    intent: PullRequestDelivery,
    pullRequests: Record<string, unknown>[],
    headCommit: string,
): PullRequestListing {
    if (pullRequests.length === 0) return { state: "absent" }
    const candidates = pullRequests.map((response) => {
        const number = response.number
        const url = response.html_url
        if (typeof number !== "number" || typeof url !== "string")
            throw new Error("a listed PR lacks its number or URL")
        const state: PullRequestCandidate["state"] =
            response.merged === true || typeof response.merged_at === "string"
                ? "merged"
                : response.state === "open"
                  ? "open"
                  : "closed"
        return {
            number,
            url,
            state,
            mismatches: pullRequestMismatches(intent, restPullRequestShape(response), headCommit),
        }
    })
    const [only] = candidates
    if (candidates.length === 1 && only.state === "open" && only.mismatches.length === 0)
        return { state: "found", pullRequest: { number: only.number, url: only.url, state: only.state } }
    return { state: "conflict", pullRequests: candidates }
}

interface PullRequestNode {
    number: number
    url: string
    state: "OPEN" | "CLOSED" | "MERGED"
    headRefName: string
    baseRefName: string
    headRefOid: string
    headRepository: { nameWithOwner: string } | null
    baseRepository: { nameWithOwner: string } | null
}

interface Connection {
    nodes: PullRequestNode[]
    pageInfo: { hasNextPage: boolean; endCursor: string | null }
}

const FIELDS = `
    nodes {
        number
        url
        state
        headRefName
        baseRefName
        headRefOid
        headRepository { nameWithOwner }
        baseRepository { nameWithOwner }
    }
    pageInfo { hasNextPage endCursor }
`

/**
 * Finds the entity's PR after an uncertain create or lost IDs. The PRs linked to its GitHub issue come first; PRs with
 * the saved head and target branches are the fallback. A PR matches only with the saved repository as head and base
 * repository, the saved head and target, and the local branch head as its head commit. Read-only.
 */
export async function findPullRequest(
    cwd: string,
    status: EntityStatus,
    options: GitHubApiOptions,
): Promise<PullRequestSearch> {
    const intent = requireDelivery(status, "Finding the PR").forge
    if (!intent) throw new Error("finding the PR requires saved PR intent; prepare the PR with begin_resource_creation")
    const roles = loadIntegrationRoles(cwd)
    if (roles.forge.state !== "on") throw new Error("finding the PR requires the forge")
    const { graphql } = githubApi(cwd, roles.forge.config.mcpServer, options)
    const headSha = Git.run(project.resolveRootDir(cwd), [
        "rev-parse",
        "--verify",
        `refs/heads/${intent.head}^{commit}`,
    ]).toLowerCase()
    const issueNumber = closingIssueNumber(roles, status)

    const pages = async (
        query: string,
        variables: Record<string, unknown>,
        select: (data: { repository: Record<string, unknown> }) => Connection,
    ) => {
        const nodes: PullRequestNode[] = []
        let after: string | null = null
        do {
            const data = await graphql<{ repository: Record<string, unknown> }>(query, {
                ...intent.repository,
                ...variables,
                after,
            })
            const connection = select(data)
            nodes.push(...connection.nodes)
            after = connection.pageInfo.hasNextPage ? connection.pageInfo.endCursor : null
        } while (after)
        return nodes
    }
    const rejected = new Map<number, RejectedCandidate>()
    const matches = (nodes: PullRequestNode[]) =>
        nodes.flatMap((node) => {
            const pullRequest = {
                number: node.number,
                url: node.url,
                state: node.state === "OPEN" ? "open" : node.state === "MERGED" ? "merged" : "closed",
            } as const
            const mismatches = pullRequestMismatches(
                intent,
                {
                    headRepository: node.headRepository?.nameWithOwner,
                    baseRepository: node.baseRepository?.nameWithOwner,
                    head: node.headRefName,
                    base: node.baseRefName,
                    headCommit: node.headRefOid,
                },
                headSha,
            )
            if (mismatches.length) rejected.set(node.number, { pullRequest, mismatches })
            return mismatches.length ? [] : [pullRequest]
        })

    let source: "linked" | "head-base" = "linked"
    let found =
        issueNumber === undefined
            ? []
            : matches(
                  await pages(
                      `query ($owner: String!, $repo: String!, $issue: Int!, $after: String) {
                          repository(owner: $owner, name: $repo) {
                              issue(number: $issue) {
                                  closedByPullRequestsReferences(first: 50, after: $after, includeClosedPrs: true) { ${FIELDS} }
                              }
                          }
                      }`,
                      { issue: issueNumber },
                      (data) =>
                          (data.repository.issue as { closedByPullRequestsReferences: Connection })
                              .closedByPullRequestsReferences,
                  ),
              )
    if (!found.length) {
        source = "head-base"
        found = matches(
            await pages(
                `query ($owner: String!, $repo: String!, $head: String!, $base: String!, $after: String) {
                    repository(owner: $owner, name: $repo) {
                        pullRequests(first: 50, after: $after, headRefName: $head, baseRefName: $base) { ${FIELDS} }
                    }
                }`,
                { head: intent.head, base: intent.target },
                (data) => data.repository.pullRequests as Connection,
            ),
        )
    }
    const others = [...rejected.values()].filter(
        (entry) => !found.some((match) => match.number === entry.pullRequest.number),
    )
    if (found.length === 1) return { state: "found", source, pullRequest: found[0], rejected: others }
    if (found.length > 1) return { state: "ambiguous", matches: found, rejected: others }
    return { state: "none", rejected: others }
}
